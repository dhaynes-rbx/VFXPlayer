--Studio-only inspector window for the VFX in a place, reading top to bottom: a
--band of playback controls, then a button that takes the Studio selection as the
--effect and the picker for everything tagged "VFXSequence"; then a timeline with a
--row per emitter inside it; then a pane of parameters, headed by the effect's own
--and followed by the native properties and attributes of whichever timeline row is
--selected.
local VFXEditor = {}

local ChangeHistoryService = game:GetService("ChangeHistoryService")
local CollectionService = game:GetService("CollectionService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Selection = game:GetService("Selection")
local TextService = game:GetService("TextService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")
local Studio = settings().Studio

local Fields = require(script.Parent:WaitForChild("VFXEditorFields"))
local SequenceEditor = require(script.Parent:WaitForChild("VFXSequenceEditor"))
local TextureBrowser = require(script.Parent:WaitForChild("VFXTextureBrowser"))

--the runtime's own timeline builder, so the bar the editor draws is sequenced by
--the same code that plays it. The runtime lives in the place rather than in the
--plugin, so it is looked up when the timeline is drawn and not when this module
--loads: requiring it up front would stop the window from existing at all in a place
--that does not have it. Nil while it is not there.
local function findRuntimeUtility()
	local client = ReplicatedStorage:FindFirstChild("Client")
	local systems = client and client:FindFirstChild("Systems")
	local runtime = systems and systems:FindFirstChild("VFXPlayerClient")
	local module = runtime and runtime:FindFirstChild("Utility")
	if module == nil or not module:IsA("ModuleScript") then
		return nil
	end

	local ok, result = pcall(require, module)
	if not ok then
		return nil
	end
	return result
end

local VFX_SEQUENCE_TAG = "VFXSequence"
local MESH_EMITTER_TAG = "MeshEmitter"

--what an effect made from the picker is called until it is renamed
local NEW_SEQUENCE_NAME = "NewVFXSequence"

local HEADER_HEIGHT = 26
local ROW_HEIGHT = 22
local TEXT_SIZE = 14
local PADDING = 8
--the playback band above the panes, and the size of a button in it
local TOOLBAR_HEIGHT = 32
--the band under the buttons holding the control that takes the Studio selection
--as the effect, and the one that picks an effect by name. The inset and the gap
--are what keep the two the same height as a parameter row. The two bands together
--are what the timeline sits below.
local SELECTOR_INSET = 3
local SELECTOR_GAP = 4
local SELECTOR_HEIGHT = SELECTOR_INSET * 2 + ROW_HEIGHT * 2 + SELECTOR_GAP
local CONTROLS_HEIGHT = TOOLBAR_HEIGHT + SELECTOR_HEIGHT
--the buttons are square and carry nothing but their icon, with what each one does
--in a tooltip rather than on its face
local BUTTON_SIZE = 22
local ICON_SIZE = 16
--how long the mouse has to rest on a button before its tooltip appears, so that
--sweeping across the toolbar does not flash every one of them in turn
local TOOLTIP_DELAY = 0.4
local TOOLTIP_PADDING = 6
--The stage timeline below the buttons: one row per emitter, stacked on a shared
--time axis. The band grows with the emitter count up to MAX_ROWS and then
--scrolls, so a sequence with three emitters does not reserve room for thirty.
local TIMELINE_ROW_HEIGHT = 20
local TIMELINE_TRACK_HEIGHT = 14
local TIMELINE_NAME_WIDTH = 118
local TIMELINE_AXIS_HEIGHT = 16
local TIMELINE_MAX_ROWS = 10
local TIMELINE_SCROLLBAR = 6
--the room the parameters are always left with, which is what decides how many
--rows the band may take for itself
local TIMELINE_MIN_PANE = 140
--Where a row's bar starts and stops, which the lines drawn across every row
--share. The rows always reserve the scroll bar so this column is the same width
--whether the bar is showing or not, and the lines cannot drift out of step.
local TIMELINE_TRACK_LEFT = PADDING + TIMELINE_NAME_WIDTH
local TIMELINE_TRACK_RIGHT = PADDING + TIMELINE_SCROLLBAR
--How near a stage border counts as being on it, and the white line drawn over the
--border while the mouse is that near or is dragging it.
local BORDER_GRAB = 5
local BORDER_HIGHLIGHT_WIDTH = 3
--How soon after a click on an emitter's name a second one counts as a double
--click, which is what opens that name for editing.
local DOUBLE_CLICK_TIME = 0.4
--What a dragged length snaps to, so that a drag lands on a round number rather
--than on whatever pixel the mouse happened to be over.
local DRAG_SNAP = 0.1
--The shortest a stage can be dragged, which is one snap step: the step below it is
--nothing at all, and a stage of no length disappears from the timeline along with
--the border that would drag it back. Zeroing a stage out is what the parameters
--pane is for.
local MIN_DRAG_DURATION = DRAG_SNAP

--the icons these two buttons carried when they lived on the Studio ribbon
local PLAY_ICON = "rbxassetid://8215093320"
local STOP_ICON = "rbxassetid://579151508"

--Studio's own ribbon artwork for adding and deleting: a plus and a waste basket.
--It ships one copy of each per theme, so the name of the theme goes in the %s.
local ADD_ICON = "rbxasset://studio_svg_textures/Shared/Ribbon/%s/Standard/RibbonAddNoBorderSmall.png"
local DELETE_ICON = "rbxasset://studio_svg_textures/Shared/Ribbon/%s/Standard/RibbonDeleteSmall.png"
--and the reticle from Studio's own "Zoom to", which is the menu entry that does to
--the Explorer's selection what this button does to the effect being edited
local FOCUS_ICON = "rbxasset://studio_svg_textures/Shared/Navigation/%s/Standard/ZoomTo.png"

--The smallest box the viewport is framed on, in studs. An effect can be made of
--nothing that occupies space -- attachments hung off a part somewhere else, or a
--model that is only a container -- and framing a box of no size puts the camera
--inside it, seeing nothing at all.
local FOCUS_MIN_EXTENT = 4

--What Add Emitter offers: what the menu calls each one, the class it creates, and
--for the mesh emitter the tag the runtime knows it by, since that is an ordinary
--Attachment until it is tagged.
--`attachTo` is what the class needs above it to render at all: an emitter or a
--light will hang off either a part or an attachment and prefers an attachment,
--while an attachment itself can only go on a part.
local NEW_EMITTER_KINDS = {
	{ text = "Particle Emitter", className = "ParticleEmitter", attachTo = "Attachment" },
	{ text = "Mesh Emitter", className = "Attachment", tag = MESH_EMITTER_TAG, attachTo = "BasePart" },
	{ text = "Light", className = "PointLight", attachTo = "Attachment" },
}

--A fill per stage, and red for the delays between them. Fixed rather than drawn
--from the theme, since the point is to tell the four apart at a glance.
local STAGE_COLORS = {
	stand = Color3.fromRGB(74, 134, 204),
	hold = Color3.fromRGB(78, 158, 96),
	decay = Color3.fromRGB(198, 142, 60),
}
local DELAY_COLOR = Color3.fromRGB(188, 66, 66)

--the three animation stages, in playback order
local STAGES = { "Stand", "Hold", "Decay" }

--Snap a dragged length, then clear the floating point drift that multiplying the
--step count back out leaves behind, so that the number the parameters pane goes
--on to show is exactly the one an author would have typed themselves.
local function snapSeconds(value: number): number
	local snapped = math.floor(value / DRAG_SNAP + 0.5) * DRAG_SNAP
	return math.floor(snapped * 1000 + 0.5) / 1000
end

--The length given to an effect that names none, so that one loaded in the editor
--always has something to divide into stages and something to play for.
local DEFAULT_SEQUENCE_DURATION = 1

--Stage timings for one instance in playback order, shaped for
--Utility.BuildTimeline. `sequenceDuration` is what a Stand stage spans when it
--names no duration of its own.
--
--These attribute names mirror the runtime's own reader in Sequence.lua, and are
--read here rather than borrowed from it on purpose: this window is a plugin
--while that module belongs to the place, and Studio keeps the result of a module
--it has already required for the rest of the session. A function newly added
--over there is therefore absent from the copy a running session hands back,
--however many times the plugin itself reloads.
local function readStageTimings(inst: Instance, sequenceDuration: number)
	local stages = {}

	for _, stage in STAGES do
		local duration = inst:GetAttribute(stage .. "Duration")
		if duration == nil and stage == "Stand" then
			duration = sequenceDuration
		end

		table.insert(stages, {
			name = string.lower(stage),
			delay = inst:GetAttribute(stage .. "Delay") or 0,
			duration = duration or 0,
			loopCount = if stage == "Hold" then (inst:GetAttribute("HoldLoopCount") or 1) else 1,
		})
	end

	return stages
end
--how much of a parameter row the name takes, leaving the rest to the editor
local NAME_COLUMN = 0.45
--the small square buttons that live inside a row: the "+" on a stage's heading and
--the "-" on each of its parameters
local ROW_BUTTON_SIZE = ROW_HEIGHT - 6
--the colour a colour row shows in front of its numbers, and how far in from the
--field's edge it sits
local SWATCH_SIZE = ROW_HEIGHT - 10
local SWATCH_INSET = 3
--A texture needs enough area to read as artwork rather than as an icon. The
--parameter row grows to the preview while ordinary rows keep their compact
--single-line height.
local TEXTURE_PREVIEW_HEIGHT = 72

--Studio's own disclosure triangle, from the artwork its own collapsible sections
--use. Drawn in white, so unlike most of Studio's icons it ships once for both themes
--and takes whatever colour it is given -- here the heading's own text colour, so the
--triangle and the name it belongs to read as one thing.
local FOLD_ICON = "rbxasset://textures/collapsibleArrowRight.png"
--the triangle at the left-hand end of a section's heading, and the gap between it
--and the name
local FOLD_SIZE = ROW_BUTTON_SIZE
local FOLD_GAP = 4
--The quarter turn that tells the two states apart. The artwork points right, which is
--the folded one; a section standing open turns it clockwise to point down, into what
--it has opened onto.
local FOLD_TURN = 90

--Roblox exposes no property reflection to plugins, so the native properties
--worth showing for each driven class are enumerated here, in display order.
--Names that do not resolve on a given instance are skipped at read time.
local NATIVE_PROPERTIES = {
	ParticleEmitter = {
		"Enabled",
		"Rate",
		"Lifetime",
		"Speed",
		"SpreadAngle",
		"EmissionDirection",
		"Shape",
		"ShapeStyle",
		"ShapeInOut",
		"ShapePartial",
		"Size",
		"Squash",
		"Transparency",
		"Color",
		"Texture",
		"Brightness",
		"LightEmission",
		"LightInfluence",
		"Orientation",
		"Rotation",
		"RotSpeed",
		"ZOffset",
		"Acceleration",
		"Drag",
		"VelocityInheritance",
		"LockedToPart",
		"TimeScale",
	},
	PointLight = { "Enabled", "Brightness", "Color", "Range", "Shadows" },
	SpotLight = { "Enabled", "Brightness", "Color", "Range", "Angle", "Face", "Shadows" },
	Attachment = { "Visible", "Position", "Orientation", "WorldPosition" },
}

local function isMeshEmitter(inst)
	return inst:IsA("Attachment") and CollectionService:HasTag(inst, MESH_EMITTER_TAG)
end

--The mesh a mesh emitter throws and the effect it plays where a particle strikes
--something are each held by an ObjectValue child, an attribute being unable to hold
--a reference to an instance. They are told apart by name, and these must match the
--names the runtime reads; see Sequence.initMeshEmitter.
local MESH_TEMPLATE_NAME = "MeshTemplate"
local COLLISION_SEQUENCE_NAME = "CollisionSequence"

local function namedObjectValue(inst: Instance, name: string): ObjectValue?
	local found = inst:FindFirstChild(name)
	if found ~= nil and found:IsA("ObjectValue") then
		return found
	end
	return nil
end

--The mesh template, which an emitter authored before there was a second of these
--may hold under any name at all: back then there was nothing to tell it apart
--from, so anything that is not the impact effect still counts as one.
local function meshTemplateValue(inst: Instance): ObjectValue?
	local named = namedObjectValue(inst, MESH_TEMPLATE_NAME)
	if named ~= nil then
		return named
	end

	for _, child in inst:GetChildren() do
		if child:IsA("ObjectValue") and child.Name ~= COLLISION_SEQUENCE_NAME then
			return child
		end
	end

	return nil
end

--what an ObjectValue child is pointed at, if it is there and pointed anywhere
local function objectValueTarget(held: ObjectValue?): Instance?
	return if held ~= nil then held.Value else nil
end

--the label shown for an emitter's type; tagged attachments read as MeshEmitter
--rather than the less informative "Attachment"
local function emitterKind(inst)
	if isMeshEmitter(inst) then
		return MESH_EMITTER_TAG
	end
	return inst.ClassName
end

--every element of a sequence that the runtime animates, matching the classes
--Sequence:Init picks up
local function collectEmitters(sequence)
	local emitters = {}
	for _, d in sequence:GetDescendants() do
		if d:IsA("ParticleEmitter") or d:IsA("PointLight") or d:IsA("SpotLight") or isMeshEmitter(d) then
			table.insert(emitters, d)
		end
	end
	return emitters
end

--The box in the world that framing an effect frames: what it occupies, which for a
--model is the same extents Studio's own F frames for a selection. A model holding
--nothing solid reports a box of no size sitting at the world origin rather than an
--empty one, and flying the camera to the middle of the world is not what asking to
--see the effect means, so its pivot answers for it instead. Returns nil for an
--effect that is nowhere in particular, which has nothing to be framed on.
local function focusExtents(sequence: Instance): (CFrame?, Vector3?)
	if not sequence:IsA("PVInstance") then
		return nil, nil
	end

	if sequence:IsA("Model") then
		local box, size = sequence:GetBoundingBox()
		if size.Magnitude > 0 then
			return box, size
		end
	elseif sequence:IsA("BasePart") then
		return sequence.CFrame, sequence.Size
	end

	return sequence:GetPivot(), Vector3.zero
end

--How far back from a box of `size` the camera sits once the viewport is framed on
--it, which is the gap the Focus Viewport button leaves between the two.
--ZoomToExtents fits the box's bounding sphere into the field of view, so the same
--trigonometry says where a new effect goes: made at this distance from the camera,
--it is already as framed as pressing the button on it would have left it.
local function focusDistance(fieldOfView: number, size: Vector3): number
	return (size.Magnitude / 2) / math.tan(math.rad(fieldOfView) / 2)
end

--Somewhere inside `sequence` that a new emitter of `kind` can live. A sequence's
--root is a Model, and none of the three classes renders parented straight to one,
--so an emitter has to join whatever the effect already hangs its others off. The
--first suitable host in the hierarchy is taken; an attachment is preferred over a
--part where either would do, since that is where the emitters in these effects
--already sit. Returns nil for an effect with nothing suitable in it at all.
local function findEmitterHost(sequence: Instance, kind): Instance?
	local part = nil

	for _, d in sequence:GetDescendants() do
		--an attachment that is itself a mesh emitter is skipped: it is one of the
		--things being animated rather than somewhere to put another
		if kind.attachTo == "Attachment" and d:IsA("Attachment") and not isMeshEmitter(d) then
			return d
		elseif d:IsA("BasePart") then
			if kind.attachTo ~= "Attachment" then
				return d
			end
			part = part or d
		end
	end

	return part
end

--The host convention these effects already follow, for the one case where there
--is nothing to reuse: an anchored, invisible, collisionless part at the effect's
--own position, with an attachment inside it.
local function makeEmitterHost(sequence: Instance, kind): Instance
	local part = Instance.new("Part")
	part.Name = "EmitterPart"
	part.Size = Vector3.new(0.2, 0.2, 0.2)
	part.Transparency = 1
	part.Anchored = true
	part.CanCollide = false
	part.CanTouch = false
	part.CanQuery = false
	part.CastShadow = false
	part.TopSurface = Enum.SurfaceType.Smooth
	part.BottomSurface = Enum.SurfaceType.Smooth

	--so that a new emitter starts where the effect is rather than at the origin
	if sequence:IsA("PVInstance") then
		part.CFrame = sequence:GetPivot()
	end

	part.Parent = sequence

	if kind.attachTo ~= "Attachment" then
		return part
	end

	local attachment = Instance.new("Attachment")
	attachment.Name = "EmitterAttachment"
	attachment.Parent = part
	return attachment
end

--A "Base<Property>" attribute holds the authored value the runtime animates the
--matching native property away from and back to, so to an author the two are
--one parameter and the attribute is the half worth editing. Returns the
--property such an attribute stands in for, or nil if the name is not one.
local function baseAttributeTarget(attributeName: string): string?
	return string.match(attributeName, "^Base(.+)$")
end

--The sections the parameter pane is divided into, in the order it shows them: the
--effect's own parameters, then what the timeline is made of, then the emitter's plain
--parameters, then the ones that vary across a particle's life, then one section per
--stage for what that stage animates. The last three are built from STAGES so that
--they cannot fall out of step with it, and so that a section's index says which stage
--it is for.
--
--The first is the effect rather than an emitter, and is the one section always
--shown: everything under it is whatever the timeline has picked, and the effect's
--Duration -- the length every stage timing on every emitter is derived from -- would
--otherwise go off the screen for as long as one was picked.
--
--The plain parameters come before the animated ones because they are the ones read
--and edited most: an emitter's rate and speed and texture are what it is, and the
--curves are what it does once that is settled.
local SECTION_SEQUENCE = 1
local SECTION_TIMELINE = 2
local SECTION_BASE = 3
local SECTION_PARTICLE_AGE = 4
local SECTION_STAGE_FIRST = SECTION_PARTICLE_AGE + 1

local SECTION_TITLES = {
	"Sequence",
	"Timeline",
	"Base Parameters",
	"Animated Over Particle Age",
}

--A wash of colour behind each section, so that what kind of parameter a row is can
--be read without looking back up to the heading it sits under. These are hues to
--blend into the theme's own background rather than colours in their own right, so
--that the pane stays as readable in a light theme as in a dark one.
--These keep well clear of the blue, green and orange the stages have taken; a teal
--for the particle-age section read too close to Stand's blue to be worth having.
--
--The effect and the timeline share the one purple, because they are the two halves
--of the same thing: the effect's Duration is the span the timeline is drawn across,
--and the stage timings under it are where each block falls inside that span.
local SECTION_HUES = {
	Color3.fromRGB(146, 108, 204),
	Color3.fromRGB(146, 108, 204),
	Color3.fromRGB(148, 148, 158),
	Color3.fromRGB(190, 96, 150),
}

--Each stage's section is named and coloured exactly as its block in the timeline
--is, which is the whole reason for splitting them apart: the band above says when
--Hold plays, and the green section below says what it does while it is playing.
for _, stage in STAGES do
	table.insert(SECTION_TITLES, stage)
	table.insert(SECTION_HUES, STAGE_COLORS[string.lower(stage)])
end

local SECTION_COUNT = #SECTION_TITLES

--How far towards its hue a section's rows are taken, and its heading, which goes
--much further: the heading band is where the colour is meant to be read, and it
--carries the theme's full-strength text so it can afford one. The rows only have
--to look washed, and a wash costs contrast whichever way it goes, since it
--lightens a dark theme's background and darkens a light one's. At this weight the
--wash is still some ten values away from the plain background -- plainly visible
--across a row's width -- while costing a tenth of the contrast the row's name had.
local SECTION_TINT = 0.07
local SECTION_HEADING_TINT = 0.32

--Of a stage's attributes, the ones that decide where the stage sits on the
--timeline rather than what it does while it is there. `LoopCount` belongs to Hold
--alone, but naming it per stage is not worth the exception.
local TIMELINE_STAGE_PARTS = {
	Delay = true,
	Duration = true,
	LoopCount = true,
}

--Timings not named after any stage: how long the whole effect runs for and whether
--it starts again afterwards. These belong to the sequence root, whose own attributes
--are filed under the Sequence section without asking, so this catches an emitter
--that carries one of the names rather than the root itself.
local TIMELINE_ATTRIBUTES = {
	Duration = true,
	Looping = true,
}

--What can be authored per stage, listed by the kind of emitter whose driver reads
--it: each entry is the part of the attribute name that follows the stage. These
--are the names the drivers actually look up, so a light is not offered the size
--curve it would ignore, and a mesh emitter -- whose driver reads a burst and no
--curves at all -- is offered only the burst. Kept in alphabetical order, which is
--the order the rows they become are sorted into, so that what a stage's menu
--offers and what its section shows read the same way down the list.
local STAGE_ATTRIBUTE_PARTS = {
	ParticleEmitter = {
		"BrightnessScaleOverDuration",
		"BurstCount",
		"EmissionScaleOverDuration",
		"LightEmissionScaleOverDuration",
		"LightInfluenceScaleOverDuration",
		"SizeScaleOverDuration",
		"TintOverDuration",
		"TransparencyScaleOverDuration",
	},
	PointLight = {
		"BrightnessScaleOverDuration",
		"RangeScaleOverDuration",
		"TintOverDuration",
	},
	SpotLight = {
		"AngleScaleOverDuration",
		"BrightnessScaleOverDuration",
		"RangeScaleOverDuration",
		"TintOverDuration",
	},
	[MESH_EMITTER_TAG] = {
		"BurstCount",
	},
}

--Everything a mesh emitter is driven by, against the value its driver falls back to
--when the attribute is absent. A mesh emitter is nothing but its attributes: unlike
--a ParticleEmitter or a light, the Attachment it is built on has no rate or lifetime
--or rotation of its own for the pane to show, so a parameter that is not authored is
--one the author cannot see, let alone edit. Seeding each at its own fallback fills
--the pane in without changing anything about how the effect plays.
--
--The three curves are missing here because what they fall back to is not a constant:
--size answers to the multiplier as well, and colour and transparency to the mesh
--being emitted. They are seeded alongside this, where those can be read.
local MESH_EMITTER_DEFAULTS = {
	Anchored = false,
	BurstCount = 0,
	Collide = false,
	CollisionGroup = "Default",
	DestroyOnCollision = true,
	EmissionRate = 0,
	InitialVelocity = Vector3.zero,
	ParticleLifetime = NumberRange.new(1, 1),
	RotationMax = Vector3.zero,
	RotationMin = Vector3.zero,
	SizeMultiplier = 1,
	SpreadAngle = Vector2.zero,
}

--What a newly added stage attribute starts at: whatever leaves playback exactly as
--it was, so that adding one gives something to edit rather than an immediate change
--to the effect. A scale curve of 1 multiplies a base value by itself, a white tint
--multiplies a colour by itself, and a burst of none emits nothing.
local function defaultStageValue(part: string): any
	if part == "BurstCount" then
		return 0
	end
	if string.find(part, "Tint", 1, true) ~= nil then
		return ColorSequence.new(Color3.new(1, 1, 1))
	end
	return NumberSequence.new(1)
end

--Which stage an attribute belongs to and what it says about that stage:
--"HoldDelay" is the Hold stage's "Delay". Returns nil for a name that names no
--stage, which is every parameter that is not authored per stage.
local function stageAttribute(attributeName: string): (number?, string?)
	for index, stage in STAGES do
		if string.sub(attributeName, 1, #stage) == stage then
			return index, string.sub(attributeName, #stage + 1)
		end
	end
	return nil, nil
end

--Which of the pane's sections a parameter belongs in. The per-stage attributes
--are told apart by their names, since names are how the runtime reads them, and
--everything else by whether its value is a curve: a ParticleEmitter's
--sequence-typed properties are exactly the ones evaluated across a particle's
--life, which is why the test is the value's type rather than a list of names to
--keep up to date.
local function sectionFor(name: string, value: any): number
	local stage, part = stageAttribute(name)
	if stage ~= nil then
		if part ~= nil and TIMELINE_STAGE_PARTS[part] then
			return SECTION_TIMELINE
		end
		--everything else a stage names belongs to that stage's own section
		return SECTION_STAGE_FIRST + stage - 1
	end

	if TIMELINE_ATTRIBUTES[name] then
		return SECTION_TIMELINE
	end

	--a mesh emitter animates over particle age through attributes that say as much
	--in their names, since an Attachment has no curve properties of its own
	if string.find(name, "OverParticleLifetime", 1, true) ~= nil then
		return SECTION_PARTICLE_AGE
	end

	local kind = typeof(value)
	if kind == "NumberSequence" or kind == "ColorSequence" then
		return SECTION_PARTICLE_AGE
	end

	return SECTION_BASE
end

--read a property defensively: the enumerated lists above may name properties
--that do not exist on a given instance or are not readable by plugins
local function readProperty(inst: Instance, propertyName: string)
	local ok, value = pcall(function()
		return (inst :: any)[propertyName]
	end)
	if not ok then
		return nil, false
	end
	return value, true
end

--Whether a stage attribute part is listed for a given emitter kind, so the Copy To
--dropdown can offer to create it on a target that does not have it yet.
local function kindSupportsStagePart(kind: string, part: string): boolean
	local parts = STAGE_ATTRIBUTE_PARTS[kind]
	if parts == nil then
		return false
	end
	for _, entry in parts do
		if entry == part then
			return true
		end
	end
	return false
end

--How a copied value should land on `target`. Returns a function that performs the
--write, or nil when the target cannot accept the value at all.
--
--`name` is the row's real attribute name (e.g. "BaseSize" or "HoldTintOverDuration"),
--`label` is the display name the row was shortened to (e.g. "Size" or
--"TintOverDuration"), `value` is the NumberSequence or ColorSequence being copied,
--and `sourceKind` is the emitterKind of the source emitter.
local function copyDestination(target: Instance, name: string, label: string, value: any, sourceKind: string): (() -> ())?
	local valueType = typeof(value)

	--1. The target already has the attribute under the same name with the same type.
	local existing = target:GetAttribute(name)
	if existing ~= nil and typeof(existing) == valueType then
		return function()
			target:SetAttribute(name, value)
		end
	end

	--2. The target has a Base attribute for the display label (e.g. "BaseSize" for a
	--   row labelled "Size"), and the driver overwrites the native property, so the
	--   attribute is where the value must land.
	local baseName = "Base" .. label
	local baseExisting = target:GetAttribute(baseName)
	if baseExisting ~= nil and typeof(baseExisting) == valueType then
		return function()
			target:SetAttribute(baseName, value)
		end
	end

	--3. The target has a native property with the right type.
	local propValue, propOk = readProperty(target, label)
	if propOk and propValue ~= nil and typeof(propValue) == valueType then
		return function()
			(target :: any)[label] = value
		end
	end

	--4. A stage attribute whose part the target's kind supports: create it.
	local stage, part = stageAttribute(name)
	if stage ~= nil and part ~= nil and kindSupportsStagePart(emitterKind(target), part) then
		return function()
			target:SetAttribute(name, value)
		end
	end

	--5. A non-stage attribute (e.g. "ColorOverParticleLifetime") on the same kind of
	--   emitter: create it, since the driver that reads it is the same.
	if stage == nil and emitterKind(target) == sourceKind then
		return function()
			target:SetAttribute(name, value)
		end
	end

	return nil
end

--Studio's undo stack only records what happens between these calls, so every
--edit the pane makes has to run inside one. A write that throws -- a property
--that turns out not to be settable, a value the engine rejects -- cancels the
--recording rather than leaving half an edit on the stack.
local function recorded(name: string, edit: () -> ()): boolean
	local recording = ChangeHistoryService:TryBeginRecording(name)
	local ok, err = pcall(edit)

	if recording ~= nil then
		ChangeHistoryService:FinishRecording(
			recording,
			if ok then Enum.FinishRecordingOperation.Commit else Enum.FinishRecordingOperation.Cancel
		)
	end

	if not ok then
		warn("VFXEditor: " .. name .. " failed -- " .. tostring(err))
	end

	return ok
end

--Author every attribute the emitters of `sequence` are missing, so an effect loaded
--in the editor carries a full set to read and edit rather than leaving the runtime
--to fall back on values that are nowhere written down.
--
--Three kinds are seeded. The stage timings frame the timeline: a missing duration
--takes an even third of the sequence's own, and a missing delay is zero, so the
--three stages run back to back and fill the sequence exactly. Then a mesh emitter's
--own parameters, which have nowhere but an attribute to live. Then the references a
--mesh emitter holds, which are children rather than attributes.
--
--Nothing is recorded when nothing is missing, so clicking through sequences does
--not litter the undo history with empty waypoints.
local function ensureAttributes(sequence: Instance)
	local writes = {}
	local slots = {}

	local function want(inst: Instance, name: string, value: any)
		if inst:GetAttribute(name) == nil then
			table.insert(writes, { instance = inst, name = name, value = value })
		end
	end

	--A reference the emitter has nowhere to keep yet. It is a child instance and not
	--an attribute, an attribute being unable to hold a reference to an instance, and
	--it is made empty: what it points at is the author's to choose, and an empty one
	--reads exactly as an absent one does.
	local function wantSlot(inst: Instance, name: string)
		--Whatever is already under that name is left alone, ObjectValue or not.
		--Adding a second child of the same name would only be found by chance, and
		--would be added again every time the effect was loaded.
		if inst:FindFirstChild(name) == nil then
			table.insert(slots, { instance = inst, name = name })
		end
	end

	--The effect's own length, which everything below is derived from. An absent
	--one is a fault rather than a choice: the runtime compares elapsed time
	--against it directly, so a sequence without one cannot play at all.
	local duration = sequence:GetAttribute("Duration")
	if duration == nil then
		duration = DEFAULT_SEQUENCE_DURATION
		want(sequence, "Duration", duration)
	end

	want(sequence, "Looping", false)

	local emitters = collectEmitters(sequence)

	--A length that is present but unusable is left exactly as authored rather than
	--overwritten, which leaves nothing to divide into stages.
	if typeof(duration) == "number" and duration > 0 then
		local share = duration / #STAGES

		for _, emitter in emitters do
			for _, stage in STAGES do
				want(emitter, stage .. "Delay", 0)
				want(emitter, stage .. "Duration", share)
			end

			--not a timing, but how many times the hold window repeats; writing the
			--value it already falls back to changes nothing beyond making it editable
			want(emitter, "HoldLoopCount", 1)
		end
	end

	--A mesh emitter's parameters, which unlike the timings are worth authoring
	--whether or not the effect has a length it can be played at.
	for _, emitter in emitters do
		if not isMeshEmitter(emitter) then
			continue
		end

		for name, value in MESH_EMITTER_DEFAULTS do
			want(emitter, name, value)
		end

		--The two references a mesh emitter is built on: the mesh it throws, and the
		--effect played where a particle strikes something. Seeding them empty puts
		--both in the Explorer beside the parameters, so an author can see what an
		--emitter is made of rather than having to know a reference is possible.
		--
		--The template waits on there being no reference at all, whatever it is
		--named. An emitter authored before these had names of their own may keep its
		--template under any name, and an empty one called MeshTemplate would be
		--found first and leave that emitter throwing nothing.
		if meshTemplateValue(emitter) == nil then
			wantSlot(emitter, MESH_TEMPLATE_NAME)
		end

		wantSlot(emitter, COLLISION_SEQUENCE_NAME)

		--Size is a pair. The multiplier is only ever applied alongside the curve, so
		--an emitter carrying a multiplier but no curve is emitting at its template's
		--own size, and handing it a curve now would resize every particle by that
		--multiplier. The curve therefore waits until the multiplier is one, which is
		--what it has just been given wherever it was missing altogether.
		local multiplier = emitter:GetAttribute("SizeMultiplier")
		if multiplier == nil or multiplier == 1 then
			want(emitter, "SizeOverParticleLifetime", NumberSequence.new(1))
		end

		--Colour and transparency start where the mesh being emitted starts, since
		--that is exactly what a particle carries when neither attribute is there. An
		--emitter with no template wired up yet has nothing to read them off, and is
		--left until it has one -- which is why setting a template authors them too.
		local template = objectValueTarget(meshTemplateValue(emitter))
		if template ~= nil and template:IsA("BasePart") then
			want(emitter, "ColorOverParticleLifetime", ColorSequence.new(template.Color))
			want(emitter, "TransparencyOverParticleLifetime", NumberSequence.new(template.Transparency))
		end
	end

	if #writes == 0 and #slots == 0 then
		return
	end

	recorded("Add missing VFX parameters to " .. sequence.Name, function()
		for _, write in writes do
			write.instance:SetAttribute(write.name, write.value)
		end

		for _, slot in slots do
			local objectValue = Instance.new("ObjectValue")
			objectValue.Name = slot.name
			objectValue.Parent = slot.instance
		end
	end)
end

local function currentTheme()
	local theme = Studio.Theme
	return {
		background = theme:GetColor(Enum.StudioStyleGuideColor.MainBackground),
		header = theme:GetColor(Enum.StudioStyleGuideColor.Titlebar),
		border = theme:GetColor(Enum.StudioStyleGuideColor.Border),
		text = theme:GetColor(Enum.StudioStyleGuideColor.MainText),
		dimText = theme:GetColor(Enum.StudioStyleGuideColor.DimmedText),
		subText = theme:GetColor(Enum.StudioStyleGuideColor.SubText),
		rowHover = theme:GetColor(Enum.StudioStyleGuideColor.Item, Enum.StudioStyleGuideModifier.Hover),
		rowSelected = theme:GetColor(Enum.StudioStyleGuideColor.Item, Enum.StudioStyleGuideModifier.Selected),
		selectedText = theme:GetColor(Enum.StudioStyleGuideColor.MainText, Enum.StudioStyleGuideModifier.Selected),
		inputBackground = theme:GetColor(Enum.StudioStyleGuideColor.InputFieldBackground),
		inputBorder = theme:GetColor(Enum.StudioStyleGuideColor.InputFieldBorder),
		buttonBackground = theme:GetColor(Enum.StudioStyleGuideColor.Button),
		buttonBorder = theme:GetColor(Enum.StudioStyleGuideColor.ButtonBorder),
		buttonText = theme:GetColor(Enum.StudioStyleGuideColor.ButtonText),
	}
end

--Which copy of a two-tone Studio icon to use. The wrong one is artwork very
--nearly the colour of the button behind it, so it is picked by how dark the theme
--actually is rather than by what it happens to be called.
local function iconVariant(theme): string
	local fill = theme.buttonBackground
	local luminance = fill.R * 0.299 + fill.G * 0.587 + fill.B * 0.114
	return if luminance < 0.5 then "Dark" else "Light"
end

--Build the editor window and wire it to `plugin`. Returns a controller with
--Toggle/IsOpen/SetOpen/Destroy plus an OpenChanged signal-ish callback hook so
--the caller can keep its toolbar button's active state in sync.
function VFXEditor.Create(plugin: Plugin)
	local widgetInfo = DockWidgetPluginGuiInfo.new(
		Enum.InitialDockState.Float,
		false, -- start closed
		false, -- do not override the user's restored state
		900, -- default width
		480, -- default height
		520, -- minimum width
		--enough that the playback and timeline bands still leave the panes usable
		320 -- minimum height
	)

	local widget = plugin:CreateDockWidgetPluginGui("VFXEditor", widgetInfo)
	widget.Name = "VFXEditor"
	widget.Title = "VFX Editor"
	widget.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

	local theme = currentTheme()

	local selectedSequence: Instance? = nil
	local selectedEmitter: Instance? = nil

	--Which sections of the parameter pane are folded away, by section index. This is
	--how the window is being looked at rather than anything about the effect, so it
	--is not written anywhere and it outlives picking a different emitter: a section
	--put away stays put away while the author works through the ones they left open.
	local folded = {}

	--Picking a sequence or an emitter redraws the pane and the timeline, all of
	--which are built below, but the controls at the top of the window need to ask
	--for it, so they are named here and defined down there. The same goes for the
	--picker list, which the sequence control, the parameter rows and the Add
	--Emitter button all raise.
	local selectSequence
	local selectEmitter
	local openDropdown

	--the open picker list, if any, and whether a field is mid-edit
	local dropdown: GuiObject? = nil
	local fieldFocused = false

	--connections that track the currently inspected emitter, replaced whenever
	--the selection changes
	local emitterConnections = {}
	local connections = {}
	--Ancestry of whatever Studio has selected, so dragging a selection into or out
	--of an effect updates the button without the selection itself changing.
	local selectionWatchers = {}

	local root = Instance.new("Frame")
	root.Name = "Root"
	root.Size = UDim2.fromScale(1, 1)
	root.BorderSizePixel = 0
	root.BackgroundColor3 = theme.background
	root.Parent = widget

	--The playback band. It holds nothing but its buttons, because the layout
	--below arranges every child it can see -- the separating line underneath is
	--therefore a child of the root, not of the band it draws the edge of.
	local toolbar = Instance.new("Frame")
	toolbar.Name = "Playback"
	toolbar.Size = UDim2.new(1, 0, 0, TOOLBAR_HEIGHT)
	toolbar.BorderSizePixel = 0
	toolbar.BackgroundColor3 = theme.header
	--a window too narrow for the buttons cuts them off at its edge rather than
	--drawing them over the band below
	toolbar.ClipsDescendants = true
	toolbar.Parent = root

	local toolbarLayout = Instance.new("UIListLayout")
	toolbarLayout.FillDirection = Enum.FillDirection.Horizontal
	toolbarLayout.SortOrder = Enum.SortOrder.LayoutOrder
	toolbarLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	toolbarLayout.Padding = UDim.new(0, 6)
	toolbarLayout.Parent = toolbar

	local toolbarPadding = Instance.new("UIPadding")
	toolbarPadding.PaddingLeft = UDim.new(0, PADDING)
	toolbarPadding.PaddingRight = UDim.new(0, PADDING)
	toolbarPadding.Parent = toolbar

	local toolbarDivider = Instance.new("Frame")
	toolbarDivider.Name = "PlaybackDivider"
	--the timeline band sits between this and the buttons, and it is the one that
	--knows how tall it needs to be, so it places this line and the panes below it
	toolbarDivider.Position = UDim2.fromOffset(0, TOOLBAR_HEIGHT - 1)
	toolbarDivider.Size = UDim2.new(1, 0, 0, 1)
	toolbarDivider.BorderSizePixel = 0
	toolbarDivider.BackgroundColor3 = theme.border
	toolbarDivider.Parent = root

	--Roblox gives a plugin window no tooltips of its own, so the toolbar draws its
	--own: one label floated over the window, since only one button can be under the
	--mouse at a time. It hangs below the toolbar, so it is a child of the root and
	--not of the band -- and the root deliberately carries no layout that would
	--otherwise arrange it into a column of its own.
	local tooltip = Instance.new("TextLabel")
	tooltip.Name = "Tooltip"
	tooltip.BackgroundColor3 = theme.inputBackground
	tooltip.BorderColor3 = theme.border
	tooltip.Font = Enum.Font.SourceSans
	tooltip.TextSize = TEXT_SIZE
	tooltip.TextColor3 = theme.text
	tooltip.ZIndex = 20
	tooltip.Visible = false
	tooltip.Text = ""
	tooltip.Parent = root

	--Bumped on every show and hide, so that a tooltip still waiting out its delay
	--knows the mouse has moved on and drops itself instead of appearing.
	local tooltipToken = 0

	local function hideTooltip()
		tooltipToken += 1
		tooltip.Visible = false
	end

	local function showTooltip(anchor: GuiObject, text: string)
		tooltipToken += 1
		local token = tooltipToken

		task.delay(TOOLTIP_DELAY, function()
			if token ~= tooltipToken or not widget.Enabled then
				return
			end

			--Measured rather than grown into place, so it can be centred under the
			--button it belongs to and kept inside the window in one go.
			local text_size = TextService:GetTextSize(text, TEXT_SIZE, Enum.Font.SourceSans, Vector2.new(1000, 100))
			local width = text_size.X + TOOLTIP_PADDING * 2
			local origin = anchor.AbsolutePosition - root.AbsolutePosition
			local x = origin.X + anchor.AbsoluteSize.X / 2 - width / 2
			local room = math.max(PADDING, root.AbsoluteSize.X - width - PADDING)

			tooltip.Text = text
			tooltip.Size = UDim2.fromOffset(width, ROW_HEIGHT)
			tooltip.Position =
				UDim2.fromOffset(math.floor(math.clamp(x, PADDING, room)), origin.Y + anchor.AbsoluteSize.Y + 3)
			tooltip.Visible = true
		end)
	end

	--A square button holding nothing but its icon. What it does is named in the
	--tooltip, which is the only place it is written now.
	local function makeToolbarButton(text: string, order: number, icon: string)
		local button = Instance.new("TextButton")
		button.Name = (text:gsub("%s", ""))
		button.LayoutOrder = order
		button.Size = UDim2.fromOffset(BUTTON_SIZE, BUTTON_SIZE)
		button.BackgroundColor3 = theme.buttonBackground
		button.BorderColor3 = theme.buttonBorder
		button.Text = ""
		button.Parent = toolbar

		local image = Instance.new("ImageLabel")
		image.Name = "Icon"
		image.AnchorPoint = Vector2.new(0.5, 0.5)
		image.Position = UDim2.fromScale(0.5, 0.5)
		image.Size = UDim2.fromOffset(ICON_SIZE, ICON_SIZE)
		image.BackgroundTransparency = 1
		image.Image = icon
		--the ribbon icons are square artwork, so they are fitted rather than
		--stretched to whatever the button leaves them
		image.ScaleType = Enum.ScaleType.Fit
		image.Parent = button

		button.MouseEnter:Connect(function()
			showTooltip(button, text)
		end)
		button.MouseLeave:Connect(hideTooltip)
		--a tooltip left hanging over the menu a button just opened
		button.Activated:Connect(hideTooltip)

		return button, image
	end

	local playButton, playIcon = makeToolbarButton("Play VFX", 1, PLAY_ICON)
	local stopButton = makeToolbarButton("Stop All", 2, STOP_ICON)

	local variant = iconVariant(theme)
	local addButton, addIcon = makeToolbarButton("Add Emitter", 3, string.format(ADD_ICON, variant))
	local deleteButton, deleteIcon = makeToolbarButton("Delete Emitter", 4, string.format(DELETE_ICON, variant))
	local focusButton, focusIcon = makeToolbarButton("Focus Viewport", 5, string.format(FOCUS_ICON, variant))

	--The effect being edited, picked here because everything below shows this one
	--sequence and nothing else: the timeline is its emitters, the pane is their
	--parameters, and the buttons act on it. It replaces a column that listed every
	--tagged effect down the left of the window, which spent a third of the width
	--on names that were only ever read once, to choose from.
	local selectorBand = Instance.new("Frame")
	selectorBand.Name = "Sequence"
	selectorBand.Position = UDim2.fromOffset(0, TOOLBAR_HEIGHT)
	selectorBand.Size = UDim2.new(1, 0, 0, SELECTOR_HEIGHT)
	selectorBand.BorderSizePixel = 0
	selectorBand.BackgroundColor3 = theme.header
	selectorBand.Parent = root

	--Dressed as a field rather than a button, which is how the parameter rows that
	--drop a list of their own read.
	local function makeSelectorButton(name: string, y: number): TextButton
		local button = Instance.new("TextButton")
		button.Name = name
		button.Position = UDim2.fromOffset(PADDING, y)
		button.Size = UDim2.new(1, -PADDING * 2, 0, ROW_HEIGHT)
		button.BackgroundColor3 = theme.inputBackground
		button.BorderColor3 = theme.inputBorder
		button.Font = Enum.Font.SourceSans
		button.TextSize = TEXT_SIZE
		button.TextColor3 = theme.text
		button.TextXAlignment = Enum.TextXAlignment.Left
		button.TextTruncate = Enum.TextTruncate.AtEnd
		button.Text = ""
		button.Parent = selectorBand

		local padding = Instance.new("UIPadding")
		padding.PaddingLeft = UDim.new(0, 4)
		padding.PaddingRight = UDim.new(0, 4)
		padding.Parent = button

		return button
	end

	--Takes the effect the Studio selection is in, when the selection names exactly
	--one. It sits above the picker because it acts on whatever is already selected
	--rather than offering a list of everything tagged.
	local useSelectionButton = makeSelectorButton("UseSelection", SELECTOR_INSET)
	useSelectionButton.Text = "Choose selected VFX sequence"
	useSelectionButton.Active = false
	useSelectionButton.AutoButtonColor = false

	--Left where a title would be so that it names the window's subject as much as
	--it chooses it.
	local sequenceButton = makeSelectorButton("Picker", SELECTOR_INSET + ROW_HEIGHT + SELECTOR_GAP)

	--Where a new effect is put: out in front of the camera, at the distance the
	--viewport would be framed on it from, so that it is made in view rather than at
	--the world origin and however far from wherever the author is working. An effect
	--with nothing in it yet occupies no space, and framing one falls back on
	--FOCUS_MIN_EXTENT, so that is the box the distance is worked out from.
	--
	--Only the position is taken from the camera. The pivot is left square with the
	--world, since it is what an emitter added later is placed by, and an effect
	--tipped over to match whatever angle the camera happened to be at is not what
	--asking for one in front of it meant.
	local function newSequencePivot(): CFrame
		local camera = Workspace.CurrentCamera
		if camera == nil then
			return CFrame.new()
		end

		local distance = focusDistance(camera.FieldOfView, Vector3.one * FOCUS_MIN_EXTENT)
		return CFrame.new(camera.CFrame.Position + camera.CFrame.LookVector * distance)
	end

	--A new effect, which is the one thing the picker cannot offer from what is
	--already in the place: an effect is a tagged model, and a model nobody has
	--tagged yet is not one, so without this there is nothing in an empty list to
	--start an effect from.
	--
	--Made empty -- what it holds is what Add Emitter is for -- but not bare: the
	--attributes every effect needs are authored in the same recording, so making one
	--is a single thing to undo rather than two, and the panes have something to show
	--the moment it is picked.
	local function createSequence()
		local created = nil

		local ok = recorded("Create VFX sequence", function()
			created = Instance.new("Model")
			created.Name = NEW_SEQUENCE_NAME
			created.WorldPivot = newSequencePivot()
			--tagged before it is parented, so that it already counts as an effect by
			--the time anything watching the tag hears about it
			CollectionService:AddTag(created, VFX_SEQUENCE_TAG)
			created.Parent = Workspace
			ensureAttributes(created)
		end)

		if ok and created ~= nil then
			selectSequence(created)
		end
	end

	--Every tagged effect, by name, with its parent named after it so that two
	--effects called the same thing can still be told apart, which is what the old
	--column's dimmed second half was for. Gathered when the list is opened rather
	--than kept in step with the tag, since a list that only exists while it is
	--being read cannot go stale.
	local function sequenceItems()
		local sequences = CollectionService:GetTagged(VFX_SEQUENCE_TAG)
		table.sort(sequences, function(a, b)
			return a.Name < b.Name
		end)

		--Above the effects rather than below them, where it is in the same place
		--whatever the place holds: at the bottom of a list of thirty it would be off
		--the end of the menu, and it is the entry an empty list is opened for.
		local items = { { text = "Create New Sequence...", activate = createSequence } }

		for _, sequence in sequences do
			local parent = sequence.Parent
			table.insert(items, {
				text = if parent ~= nil then string.format("%s  (%s)", sequence.Name, parent.Name) else sequence.Name,
				activate = function()
					selectSequence(sequence)
				end,
			})
		end

		if #sequences == 0 then
			table.insert(items, { text = "Nothing is tagged 'VFXSequence'." })
		end

		return items
	end

	--The nearest effect an instance belongs to, which is itself when it carries the
	--tag and otherwise the first tagged ancestor.
	local function sequenceContaining(inst: Instance): Instance?
		local current: Instance? = inst
		while current ~= nil do
			if CollectionService:HasTag(current, VFX_SEQUENCE_TAG) then
				return current
			end
			current = current.Parent
		end
		return nil
	end

	--The Studio selection names one effect when every selected instance is that
	--effect or lives inside it.
	local function sequenceFromStudioSelection(): Instance?
		local chosen: Instance? = nil
		for _, inst in Selection:Get() do
			local sequence = sequenceContaining(inst)
			if sequence == nil then
				return nil
			end
			if chosen == nil then
				chosen = sequence
			elseif chosen ~= sequence then
				return nil
			end
		end
		return chosen
	end

	sequenceButton.Activated:Connect(function()
		openDropdown(sequenceButton, sequenceItems())
	end)

	useSelectionButton.Activated:Connect(function()
		local sequence = sequenceFromStudioSelection()
		if sequence == nil or sequence.Parent == nil or sequence == selectedSequence then
			return
		end

		selectSequence(sequence)
	end)

	--The window owns the buttons but not the playback engine, so what they
	--actually do is supplied by the caller.
	local playCallbacks = {}
	local stopCallbacks = {}

	playButton.Activated:Connect(function()
		local sequence = selectedSequence
		if sequence == nil then
			return
		end

		for _, callback in playCallbacks do
			callback(sequence)
		end
	end)

	stopButton.Activated:Connect(function()
		for _, callback in stopCallbacks do
			callback()
		end
	end)

	--A fresh emitter of the chosen kind, carrying nothing but its class defaults and
	--joining whatever the effect already hangs its emitters off. The host, the
	--emitter and its stage timings are all authored in one recording, so adding one
	--is a single thing to undo rather than three: a recording started inside another
	--simply joins it.
	local function addEmitter(kind)
		local sequence = selectedSequence
		if sequence == nil or sequence.Parent == nil then
			return
		end

		local added = nil
		local ok = recorded(string.format("Add %s to %s", kind.text, sequence.Name), function()
			local host = findEmitterHost(sequence, kind) or makeEmitterHost(sequence, kind)

			added = Instance.new(kind.className)
			--tagged before it is parented, so that it already counts as an emitter by
			--the time anything watching the sequence hears about it
			if kind.tag ~= nil then
				CollectionService:AddTag(added, kind.tag)
			end
			added.Parent = host
			ensureAttributes(sequence)
		end)

		if ok and added ~= nil then
			selectEmitter(added)
		end
	end

	--Which kind to add is asked rather than assumed, since the runtime animates
	--three different sorts of emitter and they are not interchangeable.
	addButton.Activated:Connect(function()
		local items = {}
		for _, kind in NEW_EMITTER_KINDS do
			table.insert(items, {
				text = kind.text,
				activate = function()
					addEmitter(kind)
				end,
			})
		end

		openDropdown(addButton, items)
	end)

	--Parented away rather than destroyed: a destroyed instance is locked, and an
	--undo cannot bring it back.
	deleteButton.Activated:Connect(function()
		local emitter = selectedEmitter
		if emitter == nil or emitter.Parent == nil then
			return
		end

		local ok = recorded("Delete " .. emitter.Name, function()
			emitter.Parent = nil
		end)

		if ok then
			selectEmitter(nil)
		end
	end)

	--Put the effect on screen, the way pressing F over the viewport puts the
	--selection there. It frames the effect's root rather than the emitter the
	--timeline has picked, since an emitter is a point inside the effect and framing
	--one would leave the rest of it off screen. The Explorer's selection is left
	--alone: this window has a selection of its own, and F is already there for the
	--other one.
	focusButton.Activated:Connect(function()
		local sequence = selectedSequence
		if sequence == nil or sequence.Parent == nil then
			return
		end

		local camera = Workspace.CurrentCamera
		if camera == nil then
			return
		end

		local box, size = focusExtents(sequence)
		if box == nil or size == nil then
			return
		end

		--ZoomToExtents answers for the field of view and the shape of the viewport
		--itself, which is what makes this frame the effect the way Studio would
		--rather than merely point at it.
		camera:ZoomToExtents(
			box,
			Vector3.new(
				math.max(size.X, FOCUS_MIN_EXTENT),
				math.max(size.Y, FOCUS_MIN_EXTENT),
				math.max(size.Z, FOCUS_MIN_EXTENT)
			)
		)
	end)

	--A button that cannot act says so: its icon fades and it stops lighting up
	--under the mouse.
	local function setButtonEnabled(button: TextButton, icon: ImageLabel, enabled: boolean)
		button.Active = enabled
		button.AutoButtonColor = enabled
		icon.ImageTransparency = if enabled then 0 else 0.6
	end

	local function updateToolbar()
		local sequence = selectedSequence
		local haveSequence = sequence ~= nil and sequence.Parent ~= nil

		setButtonEnabled(playButton, playIcon, sequence ~= nil)
		setButtonEnabled(addButton, addIcon, haveSequence)
		setButtonEnabled(deleteButton, deleteIcon, selectedEmitter ~= nil)
		--an effect that is nowhere in the world -- not a PVInstance at all -- has no
		--place for the camera to be pointed at
		setButtonEnabled(
			focusButton,
			focusIcon,
			sequence ~= nil and sequence.Parent ~= nil and sequence:IsA("PVInstance")
		)

		--The picker names what everything below it is showing, and what the buttons
		--beside it will act on, so with nothing picked it says to pick something
		--rather than sitting there empty.
		sequenceButton.Text = if sequence ~= nil then sequence.Name else "Choose a VFX sequence..."
		sequenceButton.TextColor3 = if sequence ~= nil then theme.text else theme.dimText

		--Active when the Studio selection is one effect, or lives entirely inside
		--one: the effect itself, an emitter, or any other descendant. A selection
		--that reaches outside that effect, or that reaches two of them, names none.
		local fromSelection = sequenceFromStudioSelection()
		local canChooseSelection = fromSelection ~= nil and fromSelection.Parent ~= nil
		useSelectionButton.Active = canChooseSelection
		useSelectionButton.AutoButtonColor = canChooseSelection
		useSelectionButton.TextColor3 = if canChooseSelection then theme.text else theme.dimText
	end

	--Whatever room is left under the timeline, which is where the parameters go.
	--The band above is the one that knows how tall it needs to be, so it is what
	--positions and sizes this.
	local paneHolder = Instance.new("Frame")
	paneHolder.Name = "Panes"
	paneHolder.BackgroundTransparency = 1
	paneHolder.BorderSizePixel = 0
	paneHolder.Parent = root

	--The stage timeline. One row per emitter in the selected sequence, each
	--showing stand, hold and decay laid end to end with their delays between
	--them. Every row shares one time axis, so the rows can be read against each
	--other and a single line marks where playback has reached across all of them.
	local timelineBand = Instance.new("Frame")
	timelineBand.Name = "Timeline"
	timelineBand.Position = UDim2.fromOffset(0, CONTROLS_HEIGHT)
	timelineBand.BorderSizePixel = 0
	timelineBand.BackgroundColor3 = theme.header
	timelineBand.Parent = root

	local rows = Instance.new("ScrollingFrame")
	rows.Name = "Rows"
	rows.Position = UDim2.fromOffset(0, 2)
	rows.BackgroundTransparency = 1
	rows.BorderSizePixel = 0
	rows.ScrollBarThickness = TIMELINE_SCROLLBAR
	rows.ScrollingDirection = Enum.ScrollingDirection.Y
	--always inset, so a row's bar is the same width whether the bar is showing or
	--not and the lines drawn over the rows stay aligned with it
	rows.VerticalScrollBarInset = Enum.ScrollBarInset.Always
	rows.CanvasSize = UDim2.new()
	rows.AutomaticCanvasSize = Enum.AutomaticSize.Y
	rows.Parent = timelineBand

	local rowLayout = Instance.new("UIListLayout")
	rowLayout.SortOrder = Enum.SortOrder.LayoutOrder
	rowLayout.Parent = rows

	--The two vertical lines are drawn across the rows rather than inside them, so
	--each is one continuous line down the whole stack. They live beside the
	--scrolling rows and share the bars' column, which is why that column reserves
	--the scroll bar whether or not it is showing.
	local overlay = Instance.new("Frame")
	overlay.Name = "Lines"
	overlay.Position = UDim2.fromOffset(TIMELINE_TRACK_LEFT, 2)
	overlay.Size = UDim2.new(1, -(TIMELINE_TRACK_LEFT + TIMELINE_TRACK_RIGHT), 1, -(2 + TIMELINE_AXIS_HEIGHT))
	overlay.BackgroundTransparency = 1
	overlay.BorderSizePixel = 0
	overlay.ClipsDescendants = true
	overlay.ZIndex = 4
	overlay.Parent = timelineBand

	--Where the sequence itself ends, which is not always where the stages do: a
	--stage can be authored to run past the sequence's Duration, and playback stops
	--at the Duration regardless. Only shown when the two differ.
	local durationMark = Instance.new("Frame")
	durationMark.Name = "DurationMark"
	durationMark.Size = UDim2.new(0, 1, 1, 0)
	durationMark.BorderSizePixel = 0
	durationMark.BackgroundColor3 = theme.text
	durationMark.BackgroundTransparency = 0.45
	durationMark.Visible = false
	durationMark.Parent = overlay

	--The only thing playback touches.
	local playhead = Instance.new("Frame")
	playhead.Name = "Playhead"
	playhead.Size = UDim2.new(0, 2, 1, 0)
	playhead.BorderSizePixel = 0
	playhead.BackgroundColor3 = theme.text
	playhead.ZIndex = 2
	playhead.Visible = false
	playhead.Parent = overlay

	--stands in for the rows when there is nothing to lay out
	local timelineHint = Instance.new("TextLabel")
	timelineHint.Name = "Hint"
	timelineHint.Position = UDim2.fromOffset(PADDING, 2)
	timelineHint.Size = UDim2.new(1, -PADDING * 2, 0, TIMELINE_ROW_HEIGHT)
	timelineHint.BackgroundTransparency = 1
	timelineHint.Font = Enum.Font.SourceSans
	timelineHint.TextSize = TEXT_SIZE
	timelineHint.TextXAlignment = Enum.TextXAlignment.Left
	timelineHint.TextTruncate = Enum.TextTruncate.AtEnd
	timelineHint.TextColor3 = theme.dimText
	timelineHint.Text = ""
	timelineHint.Parent = timelineBand

	--The shared axis, labelled once under the stack rather than per row.
	local function makeTimeLabel(alignment: Enum.TextXAlignment): TextLabel
		local label = Instance.new("TextLabel")
		label.AnchorPoint = Vector2.new(0, 1)
		label.Position = UDim2.fromScale(0, 1)
		label.Size = UDim2.new(0.5, -PADDING, 0, TIMELINE_AXIS_HEIGHT)
		label.BackgroundTransparency = 1
		label.Font = Enum.Font.SourceSans
		label.TextSize = 12
		label.TextXAlignment = alignment
		label.TextTruncate = Enum.TextTruncate.AtEnd
		label.TextColor3 = theme.dimText
		label.Text = ""
		label.Parent = timelineBand
		return label
	end

	local startLabel = makeTimeLabel(Enum.TextXAlignment.Left)
	startLabel.Name = "StartTime"
	startLabel.Position = UDim2.new(0, TIMELINE_TRACK_LEFT, 1, 0)

	local endLabel = makeTimeLabel(Enum.TextXAlignment.Right)
	endLabel.Name = "EndTime"
	endLabel.AnchorPoint = Vector2.new(1, 1)
	endLabel.Position = UDim2.new(1, -TIMELINE_TRACK_RIGHT, 1, 0)

	--how many seconds a row spans, and so what a playhead position means
	local timelineSpan = 0

	--what the last refresh laid out, so a resize can re-fit the band without
	--having to rebuild the rows in it
	local timelineRowCount = 1

	--The band is only as tall as it needs to be, and everything below it follows.
	--It shows as many rows as will fit before it starts scrolling, since rows are
	--there to be read against each other, but never so many that the panes below
	--are squeezed out of the window.
	local function setTimelineHeight(rowCount: number)
		timelineRowCount = rowCount

		--What is left for rows once everything that is not a row has been taken off:
		--the bands above, the axis below, the two pixels the rows are inset by, and
		--the room the pane is always left with. Counting the inset is what keeps that
		--last promise exact rather than a couple of pixels short.
		local spare = root.AbsoluteSize.Y - CONTROLS_HEIGHT - (2 + TIMELINE_AXIS_HEIGHT) - TIMELINE_MIN_PANE
		local allowed = math.clamp(spare // TIMELINE_ROW_HEIGHT, 1, TIMELINE_MAX_ROWS)
		local visibleRows = math.clamp(rowCount, 1, allowed)
		local height = 2 + visibleRows * TIMELINE_ROW_HEIGHT + TIMELINE_AXIS_HEIGHT

		timelineBand.Size = UDim2.new(1, 0, 0, height)
		rows.Size = UDim2.new(1, 0, 0, visibleRows * TIMELINE_ROW_HEIGHT)

		local top = CONTROLS_HEIGHT + height
		toolbarDivider.Position = UDim2.fromOffset(0, top - 1)
		paneHolder.Position = UDim2.fromOffset(0, top)
		paneHolder.Size = UDim2.new(1, 0, 1, -top)
	end

	local function showTimelineHint(text: string)
		rows.Visible = false
		overlay.Visible = false
		startLabel.Visible = false
		endLabel.Visible = false
		timelineHint.Visible = true
		timelineHint.Text = text
		setTimelineHeight(1)
	end

	--The stage border being dragged, if any: which attribute the block's length is
	--written to, where that block starts, and the bar it is being dragged along.
	local dragBoundary = nil

	local function showBorderHighlight(highlight: Frame, alpha: number)
		highlight.Position = UDim2.fromScale(math.clamp(alpha, 0, 1), 0)
		highlight.Visible = true
	end

	--The attribute is written when the button comes up rather than on every mouse
	--move: writing it rebuilds the rows, which would destroy the very handle being
	--dragged, and one drag should read back as one undo entry rather than hundreds.
	local function endBoundaryDrag()
		local drag = dragBoundary
		if drag == nil then
			return
		end

		dragBoundary = nil
		drag.highlight.Visible = false

		if drag.emitter.Parent == nil then
			return
		end

		--a press that never moved is a click on the row like any other
		if drag.value == nil then
			selectEmitter(drag.emitter)
			return
		end

		local attribute = drag.blocks[drag.index].attribute
		recorded("Set " .. attribute, function()
			drag.emitter:SetAttribute(attribute, drag.value)
		end)
	end

	local function endBoundaryDragOnRelease(input: InputObject)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			endBoundaryDrag()
		end
	end

	--Where a block and its border sit on the axis. Used to lay a row out to begin
	--with and to move it while one of its borders is being dragged.
	local function layoutBlock(block, from: number, to: number, span: number)
		block.frame.Position = UDim2.fromScale(from / span, 0)
		block.frame.Size = UDim2.fromScale((to - from) / span, 1)
		block.handle.Position = UDim2.fromScale(to / span, 0)
	end

	local function moveBoundaryDrag(input: InputObject)
		local drag = dragBoundary
		if drag == nil or input.UserInputType ~= Enum.UserInputType.MouseMovement then
			return
		end

		local width = drag.track.AbsoluteSize.X
		if width <= 0 then
			return
		end

		local block = drag.blocks[drag.index]

		--The block now runs from where it starts to wherever the mouse is, and its
		--attribute is that length shared between however many times it loops. The
		--floor is applied after the snap rather than before it, so that the nearest
		--step to a very short drag cannot fall through it.
		local at = (input.Position.X - drag.track.AbsolutePosition.X) / width * drag.span
		local value = math.max(snapSeconds((at - block.from) / block.loops), block.minimum)

		drag.value = value

		--The row is laid out again as it will be once the value is written, so the
		--rectangles follow the border rather than waiting for the button to come up.
		--Nothing before the border moves, and because the stages run in series the
		--blocks after it shift by whatever it gained or lost, keeping their own
		--lengths. The axis is deliberately left as it is: rescaling it under the
		--mouse would move the border away from the cursor dragging it, so a block
		--taken past the end simply runs off the edge until the drag is over.
		local shift = value * block.loops - (block.to - block.from)

		for index, other in drag.blocks do
			local from = other.from
			local to = other.to

			if index == drag.index then
				to += shift
			elseif index > drag.index then
				from += shift
				to += shift
			end

			layoutBlock(other, from, to, drag.span)
		end

		--the line sits where the border will land rather than under the mouse, so the
		--snap is something the drag shows rather than something it does afterwards
		showBorderHighlight(drag.highlight, (block.from + value * block.loops) / drag.span)
	end

	local function addTimelineBlock(track: Frame, text: string, fill: Color3, from: number, to: number, span: number)
		local block = Instance.new("TextLabel")
		block.Name = if text == "" then "Delay" else text
		block.Position = UDim2.fromScale(from / span, 0)
		block.Size = UDim2.fromScale((to - from) / span, 1)
		block.BackgroundColor3 = fill
		block.BorderSizePixel = 0
		block.Font = Enum.Font.SourceSans
		block.TextSize = 12
		--the fills are deep enough to read white off in either Studio theme
		block.TextColor3 = Color3.new(1, 1, 1)
		block.TextTruncate = Enum.TextTruncate.AtEnd
		block.Text = text
		block.Parent = track
		return block
	end

	--The right-hand border of a block, there to be grabbed: dragging it changes the
	--length of the block to its left, which for a stage window is that stage's
	--duration and for the gap before a stage is that stage's delay. The stages run
	--back to back, so everything to the right of the border shifts along with it.
	--
	--The handle draws nothing of its own -- it only shows the row's white line --
	--so the blocks are still drawn exactly as they were.
	local function addBoundaryHandle(
		track: Frame,
		highlight: Frame,
		emitter: Instance,
		blocks,
		index: number,
		span: number
	)
		local block = blocks[index]
		local alpha = block.to / span

		local handle = Instance.new("TextButton")
		handle.Name = block.attribute .. "Border"
		handle.AnchorPoint = Vector2.new(0.5, 0)
		handle.Position = UDim2.fromScale(alpha, 0)
		--wide enough to be worth aiming at: BORDER_GRAB either side of the border
		handle.Size = UDim2.new(0, BORDER_GRAB * 2 + 1, 1, 0)
		handle.BackgroundTransparency = 1
		handle.AutoButtonColor = false
		handle.Text = ""
		handle.ZIndex = 2
		handle.Parent = track

		handle.MouseEnter:Connect(function()
			if dragBoundary == nil then
				showBorderHighlight(highlight, alpha)
			end
		end)

		handle.MouseLeave:Connect(function()
			if dragBoundary == nil then
				highlight.Visible = false
			end
		end)

		handle.InputBegan:Connect(function(input)
			if input.UserInputType ~= Enum.UserInputType.MouseButton1 then
				return
			end

			--the whole row is carried, since dragging one border moves every block
			--after it as well
			dragBoundary = {
				emitter = emitter,
				blocks = blocks,
				index = index,
				track = track,
				span = span,
				highlight = highlight,
				--nothing is written unless the mouse actually moves
				value = nil,
			}
			showBorderHighlight(highlight, alpha)
		end)

		--the mouse leaves the handle almost at once when dragged, so the row and the
		--window carry the drag on from here
		handle.InputChanged:Connect(moveBoundaryDrag)
		handle.InputEnded:Connect(endBoundaryDragOnRelease)

		return handle
	end

	--One emitter's row: its name, then its stages on the shared axis. Clicking it
	--picks that emitter, so the rows are how an emitter is chosen and not only how
	--its timing is read.
	--Which name was clicked and when. Picking a row rebuilds every row, so the first
	--click of a double click destroys the very label the second one lands on, and
	--none of this can be remembered on the row itself.
	local lastNameClick: Instance? = nil
	local lastNameClickAt = 0

	--The name becomes a field over the top of itself: same place, same text, all of
	--it selected so that typing replaces the old name outright. Committing when the
	--field loses focus is how the parameter fields behave too, so a name is written
	--by pressing Return or by clicking away from it, while Escape puts the old one
	--back. A blank name is no name at all, so it counts as leaving it alone.
	local function beginRename(emitter: Instance, label: TextLabel)
		local holder = label.Parent
		if holder == nil or emitter.Parent == nil then
			return
		end

		local box = Instance.new("TextBox")
		box.Name = "Rename"
		box.Position = label.Position
		box.Size = label.Size
		box.BackgroundColor3 = theme.inputBackground
		box.BorderColor3 = theme.inputBorder
		box.Font = Enum.Font.SourceSans
		box.TextSize = TEXT_SIZE
		box.TextColor3 = theme.text
		box.TextXAlignment = Enum.TextXAlignment.Left
		box.ClearTextOnFocus = false
		box.Text = emitter.Name
		box.ZIndex = 2
		box.Parent = holder

		local padding = Instance.new("UIPadding")
		padding.PaddingLeft = UDim.new(0, 2)
		padding.PaddingRight = UDim.new(0, 2)
		padding.Parent = box

		label.Visible = false

		--a rebuild under a half-typed name would throw it away, which is the same
		--reason the parameter fields hold redraws off while they are being typed into
		fieldFocused = true

		box.FocusLost:Connect(function(_, cause)
			fieldFocused = false

			local wanted = Fields.Trim(box.Text)
			local cancelled = cause ~= nil and cause.KeyCode == Enum.KeyCode.Escape

			if not cancelled and wanted ~= "" and wanted ~= emitter.Name and emitter.Parent ~= nil then
				recorded(string.format("Rename %s to %s", emitter.Name, wanted), function()
					emitter.Name = wanted
				end)
			end

			box:Destroy()

			--The rows may have been rebuilt while the name was being typed, in which
			--case this label is gone and the one that replaced it is already showing
			--whatever the name now is.
			if label.Parent ~= nil then
				label.Text = emitter.Name
				label.Visible = true
			end
		end)

		box:CaptureFocus()
		box.CursorPosition = #box.Text + 1
		box.SelectionStart = 1
	end

	local function addTimelineRow(order: number, emitter: Instance, entries, span: number, selected: boolean)
		local row = Instance.new("TextButton")
		row.Name = "Row"
		row.LayoutOrder = order
		row.Size = UDim2.new(1, 0, 0, TIMELINE_ROW_HEIGHT)
		row.BorderSizePixel = 0
		row.AutoButtonColor = false
		--the row the panes are showing is picked out, so the two halves of the
		--window read as being about the same thing
		row.BackgroundColor3 = if selected then theme.rowSelected else theme.background
		row.BackgroundTransparency = if selected then 0 else 1
		row.Text = ""
		row.Parent = rows

		if not selected then
			row.MouseEnter:Connect(function()
				row.BackgroundTransparency = 0
				row.BackgroundColor3 = theme.rowHover
			end)
			row.MouseLeave:Connect(function()
				row.BackgroundTransparency = 1
			end)
		end

		--Whether the press about to activate the row landed on the name rather than on
		--the bar. It is read off the press because a label takes no clicks of its own,
		--and putting a button over the name instead would take the hover and the
		--border drags off the row along with them.
		local pressedName = false

		row.InputBegan:Connect(function(input)
			if input.UserInputType == Enum.UserInputType.MouseButton1 then
				pressedName = input.Position.X - row.AbsolutePosition.X < TIMELINE_TRACK_LEFT
			end
		end)

		--a border being dragged is almost always dragged across the row rather than
		--across the handle it started on, and the row takes the mouse before the
		--window behind it does
		row.InputChanged:Connect(moveBoundaryDrag)
		row.InputEnded:Connect(endBoundaryDragOnRelease)

		local nameLabel = Instance.new("TextLabel")
		nameLabel.Name = "Name"
		nameLabel.Position = UDim2.fromOffset(PADDING, 0)
		nameLabel.Size = UDim2.fromOffset(TIMELINE_NAME_WIDTH - PADDING, TIMELINE_ROW_HEIGHT)
		nameLabel.BackgroundTransparency = 1
		nameLabel.Font = if selected then Enum.Font.SourceSansBold else Enum.Font.SourceSans
		nameLabel.TextSize = TEXT_SIZE
		nameLabel.TextXAlignment = Enum.TextXAlignment.Left
		nameLabel.TextTruncate = Enum.TextTruncate.AtEnd
		nameLabel.TextColor3 = if selected then theme.selectedText else theme.subText
		nameLabel.Text = emitter.Name
		nameLabel.Parent = row

		row.Activated:Connect(function()
			local now = os.clock()
			local again = pressedName and lastNameClick == emitter and now - lastNameClickAt <= DOUBLE_CLICK_TIME

			--the first click has already picked the row, so a second one on the same
			--name has nothing left to do but open it
			if again then
				lastNameClick = nil
				beginRename(emitter, nameLabel)
				return
			end

			lastNameClick = if pressedName then emitter else nil
			lastNameClickAt = now
			selectEmitter(emitter)
		end)

		local track = Instance.new("Frame")
		track.Name = "Track"
		track.Position = UDim2.fromOffset(TIMELINE_TRACK_LEFT, (TIMELINE_ROW_HEIGHT - TIMELINE_TRACK_HEIGHT) // 2)
		track.Size = UDim2.new(1, -(TIMELINE_TRACK_LEFT + TIMELINE_TRACK_RIGHT), 0, TIMELINE_TRACK_HEIGHT)
		track.BackgroundColor3 = theme.inputBackground
		track.BorderColor3 = theme.border
		track.ClipsDescendants = true
		track.Parent = row

		--Every block is described before any is drawn, since each one's border has to
		--know which attribute its length belongs to and where the block begins.
		local blocks = {}
		local cursor = 0

		for _, entry in entries do
			local stage = entry.name:sub(1, 1):upper() .. entry.name:sub(2)

			--BuildTimeline drops the delays, keeping only the windows a stage is
			--actually playing, so each gap it left behind is that stage's delay
			if entry.start > cursor then
				table.insert(blocks, {
					text = "",
					fill = DELAY_COLOR,
					from = cursor,
					to = entry.start,
					attribute = stage .. "Delay",
					--no delay at all is a legitimate result; the block just goes away
					minimum = 0,
					loops = 1,
				})
			end

			table.insert(blocks, {
				text = if entry.loopCount > 1 then string.format("%s x%d", stage, entry.loopCount) else stage,
				fill = STAGE_COLORS[entry.name] or theme.buttonBackground,
				from = entry.start,
				to = entry.finish,
				attribute = stage .. "Duration",
				minimum = MIN_DRAG_DURATION,
				--a looping stage draws its window once per pass, so the attribute is a
				--fraction of the length on screen
				loops = entry.loopCount,
			})

			cursor = entry.finish
		end

		--the frames are kept on the descriptors so that a drag can move them without
		--rebuilding the row, which would destroy the handle being dragged
		for _, block in blocks do
			block.frame = addTimelineBlock(track, block.text, block.fill, block.from, block.to, span)
		end

		--One line shared by the row's borders, since only ever one of them is under
		--the mouse. Above the blocks, so the border reads as a line over them.
		local highlight = Instance.new("Frame")
		highlight.Name = "BorderHighlight"
		highlight.AnchorPoint = Vector2.new(0.5, 0)
		highlight.Size = UDim2.new(0, BORDER_HIGHLIGHT_WIDTH, 1, 0)
		highlight.BorderSizePixel = 0
		highlight.BackgroundColor3 = Color3.new(1, 1, 1)
		highlight.ZIndex = 3
		highlight.Visible = false
		highlight.Parent = track

		for index, block in blocks do
			block.handle = addBoundaryHandle(track, highlight, emitter, blocks, index, span)
		end
	end

	local function refreshTimeline()
		for _, child in rows:GetChildren() do
			if not child:IsA("UIListLayout") then
				child:Destroy()
			end
		end

		timelineSpan = 0
		playhead.Visible = false
		durationMark.Visible = false

		local sequence = selectedSequence
		if sequence == nil then
			showTimelineHint("Select a sequence to see its emitters' stages.")
			return
		end

		local emitters = collectEmitters(sequence)
		if #emitters == 0 then
			showTimelineHint("This sequence has no emitters.")
			return
		end

		local Utility = findRuntimeUtility()
		if Utility == nil then
			showTimelineHint("The VFX runtime is not in this place, so stages cannot be drawn.")
			return
		end

		--One pass to resolve every emitter's stages, so they can all be laid out
		--against the longest of them.
		local duration = sequence:GetAttribute("Duration") or 0
		local span = duration
		local resolved = {}

		for _, emitter in emitters do
			local entries = Utility.BuildTimeline(readStageTimings(emitter, duration))
			table.insert(resolved, { emitter = emitter, entries = entries })
			if #entries > 0 then
				--The sequence's length is what bounds playback, but a stage running
				--past the end is still drawn rather than quietly clipped away.
				span = math.max(span, entries[#entries].finish)
			end
		end

		rows.Visible = true
		overlay.Visible = true
		startLabel.Visible = true
		endLabel.Visible = true
		timelineHint.Visible = false

		--The rows are drawn even when there is no axis to lay them out against,
		--because they are also the only list of the sequence's emitters: an effect
		--with no duration authored anywhere would otherwise show nothing that could
		--be picked, and so could not be given one.
		local hasAxis = span > 0
		timelineSpan = if hasAxis then span else 0

		if not hasAxis then
			startLabel.Text = "No stage on any emitter has a duration."
			endLabel.Text = ""
		elseif span > duration + 1e-6 then
			--An axis longer than the sequence means stages that never get to finish,
			--so both numbers are named and the mark shows which is which.
			startLabel.Text = "0s"
			endLabel.Text = string.format("%.2fs  (sequence ends %.2fs)", span, duration)
			durationMark.Visible = duration > 0
			durationMark.Position = UDim2.fromScale(duration / span, 0)
		else
			startLabel.Text = "0s"
			endLabel.Text = string.format("%.2fs", span)
		end

		for index, item in resolved do
			--with no axis every row is empty, so the span is then only a divisor
			addTimelineRow(index, item.emitter, item.entries, math.max(span, 1), item.emitter == selectedEmitter)
		end

		setTimelineHeight(#resolved)
	end

	--Called every frame while an effect plays, so it moves the line and does
	--nothing else; the rows behind it are rebuilt only when a timing changes.
	local function setPlayhead(elapsed: number?)
		if elapsed == nil or timelineSpan <= 0 or not rows.Visible then
			playhead.Visible = false
			return
		end

		local alpha = math.clamp(elapsed / timelineSpan, 0, 1)
		playhead.Visible = true
		--centred on the instant rather than starting at it, so the line still
		--reads when playback is at either end of the axis
		playhead.Position = UDim2.new(alpha, -1, 0, 0)
	end

	--A titled, scrolling column filling the room below the timeline.
	local function buildPane(titleText: string)
		local pane = Instance.new("Frame")
		pane.Name = titleText:gsub("%s", "")
		pane.Size = UDim2.fromScale(1, 1)
		pane.BorderSizePixel = 0
		pane.BackgroundColor3 = theme.background
		pane.Parent = paneHolder

		local header = Instance.new("Frame")
		header.Name = "Header"
		header.Size = UDim2.new(1, 0, 0, HEADER_HEIGHT)
		header.BorderSizePixel = 0
		header.BackgroundColor3 = theme.header
		header.Parent = pane

		local title = Instance.new("TextLabel")
		title.Name = "Title"
		title.Size = UDim2.new(1, -PADDING * 2, 1, 0)
		title.Position = UDim2.fromOffset(PADDING, 0)
		title.BackgroundTransparency = 1
		title.Font = Enum.Font.SourceSansBold
		title.TextSize = TEXT_SIZE
		title.TextXAlignment = Enum.TextXAlignment.Left
		title.TextColor3 = theme.text
		title.Text = titleText
		title.Parent = header

		local content = Instance.new("ScrollingFrame")
		content.Name = "Content"
		content.Position = UDim2.fromOffset(0, HEADER_HEIGHT)
		content.Size = UDim2.new(1, 0, 1, -HEADER_HEIGHT)
		content.BackgroundTransparency = 1
		content.BorderSizePixel = 0
		content.ScrollBarThickness = 8
		content.ScrollingDirection = Enum.ScrollingDirection.Y
		content.CanvasSize = UDim2.new()
		content.AutomaticCanvasSize = Enum.AutomaticSize.Y
		content.Parent = pane

		local layout = Instance.new("UIListLayout")
		layout.SortOrder = Enum.SortOrder.LayoutOrder
		layout.Parent = content

		return {
			pane = pane,
			header = header,
			title = title,
			content = content,
		}
	end

	--One pane, holding the whole width. The other two are gone: the timeline's rows
	--are the list of emitters, and the band above names the effect, so neither a
	--column of emitters nor a column of effects has anything left to say.
	local parameterPane = buildPane("Parameters")

	--Takes the frame the rows are in rather than the pane around it, since the band
	--of the effect's own parameters holds its rows in a frame of its own with no
	--pane around it at all.
	local function clearRows(content: GuiObject)
		for _, child in content:GetChildren() do
			if not child:IsA("UIListLayout") then
				child:Destroy()
			end
		end
	end

	--a non-interactive line of text, used for empty states and section titles
	local function addLabelRow(content: GuiObject, order: number, text: string, color: Color3)
		local label = Instance.new("TextLabel")
		label.Name = "Label"
		label.LayoutOrder = order
		label.Size = UDim2.new(1, 0, 0, ROW_HEIGHT)
		label.BackgroundTransparency = 1
		label.Font = Enum.Font.SourceSans
		label.TextSize = TEXT_SIZE
		label.TextXAlignment = Enum.TextXAlignment.Left
		label.TextTruncate = Enum.TextTruncate.AtEnd
		label.TextColor3 = color
		label.Text = text
		label.Parent = content

		local padding = Instance.new("UIPadding")
		padding.PaddingLeft = UDim.new(0, PADDING)
		padding.PaddingRight = UDim.new(0, PADDING)
		padding.Parent = label

		return label
	end

	--A list floated over the window, on a backdrop that dismisses it when
	--clicked. Roblox provides no dropdown, so enum and instance pickers draw
	--their own.
	local function closeDropdown()
		if dropdown ~= nil then
			dropdown:Destroy()
			dropdown = nil
		end
	end

	function openDropdown(anchor: GuiObject, items)
		closeDropdown()

		local backdrop = Instance.new("TextButton")
		backdrop.Name = "DropdownBackdrop"
		backdrop.Size = UDim2.fromScale(1, 1)
		backdrop.BackgroundTransparency = 1
		backdrop.Text = ""
		backdrop.ZIndex = 10
		backdrop.AutoButtonColor = false
		backdrop.Parent = root
		dropdown = backdrop

		backdrop.Activated:Connect(closeDropdown)

		local windowSize = root.AbsoluteSize
		local height = math.min(#items * ROW_HEIGHT, windowSize.Y)
		local offset = anchor.AbsolutePosition - root.AbsolutePosition
		local below = offset.Y + anchor.AbsoluteSize.Y

		--flips above the anchor when there is no room beneath it, which near the
		--bottom of a short window there often is not
		local y = if below + height <= windowSize.Y then below else math.max(0, offset.Y - height)
		local width = math.clamp(anchor.AbsoluteSize.X, math.min(140, windowSize.X), windowSize.X)
		local x = math.clamp(offset.X, 0, math.max(0, windowSize.X - width))

		local list = Instance.new("ScrollingFrame")
		list.Name = "Dropdown"
		list.Position = UDim2.fromOffset(x, y)
		list.Size = UDim2.fromOffset(width, height)
		list.BackgroundColor3 = theme.background
		list.BorderColor3 = theme.border
		list.ScrollBarThickness = 6
		list.ScrollingDirection = Enum.ScrollingDirection.Y
		list.CanvasSize = UDim2.new()
		list.AutomaticCanvasSize = Enum.AutomaticSize.Y
		list.ZIndex = 11
		list.Parent = backdrop

		local layout = Instance.new("UIListLayout")
		layout.SortOrder = Enum.SortOrder.LayoutOrder
		layout.Parent = list

		for index, item in items do
			local option = Instance.new("TextButton")
			option.LayoutOrder = index
			option.Size = UDim2.new(1, 0, 0, ROW_HEIGHT)
			option.BackgroundColor3 = theme.rowHover
			option.BackgroundTransparency = 1
			option.BorderSizePixel = 0
			option.AutoButtonColor = false
			option.Font = Enum.Font.SourceSans
			option.TextSize = TEXT_SIZE
			option.TextXAlignment = Enum.TextXAlignment.Left
			option.TextTruncate = Enum.TextTruncate.AtEnd
			option.TextColor3 = if item.activate ~= nil then theme.text else theme.dimText
			option.Text = item.text
			option.ZIndex = 11
			option.Parent = list

			local optionPadding = Instance.new("UIPadding")
			optionPadding.PaddingLeft = UDim.new(0, PADDING)
			optionPadding.PaddingRight = UDim.new(0, PADDING)
			optionPadding.Parent = option

			if item.activate ~= nil then
				option.MouseEnter:Connect(function()
					option.BackgroundTransparency = 0
				end)
				option.MouseLeave:Connect(function()
					option.BackgroundTransparency = 1
				end)
				option.Activated:Connect(function()
					closeDropdown()
					item.activate()
				end)
			end
		end
	end

	local function makeInput(): TextBox
		local box = Instance.new("TextBox")
		box.Position = UDim2.fromOffset(0, 2)
		box.Size = UDim2.new(1, 0, 0, ROW_HEIGHT - 4)
		box.BackgroundColor3 = theme.inputBackground
		box.BorderColor3 = theme.inputBorder
		box.Font = Enum.Font.SourceSans
		box.TextSize = TEXT_SIZE
		box.TextColor3 = theme.text
		box.TextXAlignment = Enum.TextXAlignment.Left
		box.ClearTextOnFocus = false
		box.Text = ""

		local padding = Instance.new("UIPadding")
		padding.PaddingLeft = UDim.new(0, 4)
		padding.PaddingRight = UDim.new(0, 4)
		padding.Parent = box

		--a pane that rebuilt itself under a half-typed field would throw the edit
		--away, and the drivers rewrite emitter properties every frame while a
		--sequence plays, so redraws are held off until the field is done with
		box.Focused:Connect(function()
			fieldFocused = true
		end)
		box.FocusLost:Connect(function()
			fieldFocused = false
		end)

		return box
	end

	--`insetLeft` leaves room at the button's left-hand end for something drawn
	--over it, which is how a colour row fits its swatch in front of its text.
	local function makeValueButton(text: string, asField: boolean?, insetLeft: number?): TextButton
		local button = Instance.new("TextButton")
		button.Position = UDim2.fromOffset(0, 2)
		button.Size = UDim2.new(1, 0, 0, ROW_HEIGHT - 4)
		button.BackgroundColor3 = if asField then theme.inputBackground else theme.buttonBackground
		button.BorderColor3 = if asField then theme.inputBorder else theme.buttonBorder
		button.Font = Enum.Font.SourceSans
		button.TextSize = TEXT_SIZE
		button.TextColor3 = if asField then theme.text else theme.buttonText
		button.TextXAlignment = Enum.TextXAlignment.Left
		button.TextTruncate = Enum.TextTruncate.AtEnd
		button.Text = text

		local padding = Instance.new("UIPadding")
		padding.PaddingLeft = UDim.new(0, insetLeft or 4)
		padding.PaddingRight = UDim.new(0, 4)
		padding.Parent = button

		return button
	end

	--A value typed as text. Committing happens when the field loses focus, and
	--text that cannot be read back as the value's own type puts the old text
	--back rather than writing anything. Text that has not been touched commits
	--nothing at all, so merely clicking through a field cannot round it off.
	local function fillTextEditor(container: Frame, value: any, commit: (any) -> ())
		local box = makeInput()

		local original = Fields.ToText(value)
		box.Text = original
		box.Parent = container

		box.FocusLost:Connect(function()
			if box.Text == original then
				return
			end

			local parsed, ok = Fields.Parse(box.Text, value)
			if not ok then
				box.Text = original
				return
			end

			commit(parsed)
		end)
	end

	--A curve is not something to type, so the row shows its keypoints and opens
	--the sequence editor on click. That window writes back through the same
	--commit as any other field, so a dragged keypoint is one undo step like
	--everything else.
	local function fillSequenceEditor(container: Frame, value: any, commit: (any) -> (), title: string)
		local button = makeValueButton(Fields.ToText(value), true)
		button.Parent = container

		local kind = if typeof(value) == "ColorSequence" then "colorSequence" else "numberSequence"

		button.Activated:Connect(function()
			SequenceEditor.Open(plugin, title, kind, value, commit)
		end)
	end

	--A colour is chosen rather than typed, so the row carries the colour itself
	--and opens a picker: the same window the colour sequences use, with the
	--keypoints taken away. The numbers stay on the row beside the swatch, since
	--a tint of 128, 128, 128 is worth being able to read off at a glance and no
	--swatch says that on its own.
	local function fillColorEditor(container: Frame, value: Color3, commit: (any) -> (), title: string)
		local function open()
			SequenceEditor.Open(plugin, title, "color", value, commit)
		end

		local button = makeValueButton(Fields.ToText(value), true, SWATCH_SIZE + SWATCH_INSET * 2 + 4)
		button.Parent = container
		button.Activated:Connect(open)

		--Laid over the field rather than put inside it: the field's own padding is
		--what holds the text clear of the swatch, and a child of the field would
		--be held clear by it too. A button rather than a frame so that the colour
		--itself is the thing you click, which is where the eye goes.
		local swatch = Instance.new("TextButton")
		swatch.Name = "Swatch"
		swatch.AnchorPoint = Vector2.new(0, 0.5)
		swatch.Position = UDim2.fromOffset(SWATCH_INSET, 2 + (ROW_HEIGHT - 4) // 2)
		swatch.Size = UDim2.fromOffset(SWATCH_SIZE, SWATCH_SIZE)
		swatch.BackgroundColor3 = value
		swatch.BorderColor3 = theme.inputBorder
		swatch.AutoButtonColor = false
		swatch.Text = ""
		swatch.ZIndex = 2
		swatch.Parent = container
		swatch.Activated:Connect(open)
	end

	--Texture ContentIds are strings to Roblox, but typing an id says nothing
	--about the image it resolves to. Show the image itself and open a browser of
	--every texture already assigned to a ParticleEmitter in the place.
	local function fillTextureEditor(container: Frame, value: string, commit: (any) -> (), title: string)
		local preview = Instance.new("ImageButton")
		preview.Name = "TexturePreview"
		preview.Position = UDim2.fromOffset(0, 2)
		preview.Size = UDim2.new(1, 0, 0, TEXTURE_PREVIEW_HEIGHT)
		preview.BackgroundColor3 = theme.inputBackground
		preview.BorderColor3 = theme.inputBorder
		preview.AutoButtonColor = true
		preview.Image = value
		preview.ScaleType = Enum.ScaleType.Fit
		preview.Parent = container

		if value == "" then
			local empty = Instance.new("TextLabel")
			empty.Size = UDim2.fromScale(1, 1)
			empty.BackgroundTransparency = 1
			empty.Font = Enum.Font.SourceSans
			empty.TextSize = TEXT_SIZE
			empty.TextColor3 = theme.dimText
			empty.Text = "No texture"
			empty.Parent = preview
		end

		preview.Activated:Connect(function()
			TextureBrowser.Open(plugin, title, value, commit)
		end)

		--The uploaded name under the preview, with the id kept at the right-hand end
		--so two uploads sharing a name stay distinguishable. Until the marketplace
		--answers, and for good if it cannot, the id stands in for the name.
		local assetId = TextureBrowser.AssetId(value)
		if assetId == nil then
			return
		end

		local captionTop = 2 + TEXTURE_PREVIEW_HEIGHT + 2
		local idWidth = TextService:GetTextSize(assetId, TEXT_SIZE - 2, Enum.Font.SourceSans, Vector2.new(1000, 100)).X

		local nameLabel = Instance.new("TextLabel")
		nameLabel.Name = "TextureName"
		nameLabel.Position = UDim2.fromOffset(0, captionTop)
		nameLabel.Size = UDim2.new(1, -(idWidth + 6), 0, ROW_HEIGHT - 4)
		nameLabel.BackgroundTransparency = 1
		nameLabel.Font = Enum.Font.SourceSans
		nameLabel.TextSize = TEXT_SIZE
		nameLabel.TextXAlignment = Enum.TextXAlignment.Left
		nameLabel.TextTruncate = Enum.TextTruncate.AtEnd
		nameLabel.TextColor3 = theme.subText
		nameLabel.Text = assetId
		nameLabel.Parent = container

		local idLabel = Instance.new("TextLabel")
		idLabel.Name = "TextureId"
		idLabel.AnchorPoint = Vector2.new(1, 0)
		idLabel.Position = UDim2.new(1, 0, 0, captionTop)
		idLabel.Size = UDim2.fromOffset(idWidth, ROW_HEIGHT - 4)
		idLabel.BackgroundTransparency = 1
		idLabel.Font = Enum.Font.SourceSans
		idLabel.TextSize = TEXT_SIZE - 2
		idLabel.TextXAlignment = Enum.TextXAlignment.Right
		idLabel.TextColor3 = theme.dimText
		idLabel.Text = assetId
		idLabel.Visible = false
		idLabel.Parent = container

		TextureBrowser.ResolveAssetName(assetId, function(name)
			if nameLabel.Parent == nil then
				return
			end
			nameLabel.Text = name
			idLabel.Visible = true
		end)
	end

	local function fillBooleanEditor(container: Frame, value: boolean, commit: (any) -> ())
		local button = makeValueButton(tostring(value))
		button.Parent = container

		button.Activated:Connect(function()
			commit(not value)
		end)
	end

	local function fillEnumEditor(container: Frame, value: EnumItem, commit: (any) -> ())
		local button = makeValueButton(value.Name)
		button.Parent = container

		button.Activated:Connect(function()
			local items = {}
			for _, option in value.EnumType:GetEnumItems() do
				table.insert(items, {
					text = option.Name,
					activate = function()
						commit(option)
					end,
				})
			end
			openDropdown(button, items)
		end)
	end

	--Several numbers making up one value, typed a component at a time. `build`
	--puts an edited set back together into the value's own type.
	--
	--A commit reads every box rather than the value the row was drawn from:
	--redraws are held off while a field has focus, so tabbing from one
	--component straight into the next leaves the row showing an edit the
	--underlying value has not caught up with, and building from the older
	--reading would quietly put the first component back.
	local function fillComponentEditor(container: Frame, components, values, build, commit: (any) -> ())
		local count = #components
		local boxes = {}
		local originals = {}

		local function gather(): { number }?
			local parts = {}
			for index = 1, count do
				local number = Fields.ParseNumber(boxes[index].Text)
				if number == nil then
					return nil
				end
				parts[index] = number
			end
			return parts
		end

		for index = 1, count do
			local box = makeInput()
			box.Size = UDim2.new(1 / count, -3, 0, ROW_HEIGHT - 4)
			box.Position = UDim2.new((index - 1) / count, if index == 1 then 0 else 2, 0, 2)
			box.PlaceholderText = components[index]
			box.PlaceholderColor3 = theme.dimText

			originals[index] = Fields.FormatNumber(values[index])
			box.Text = originals[index]
			box.Parent = container
			boxes[index] = box

			box.FocusLost:Connect(function()
				if box.Text == originals[index] then
					return
				end

				local parts = gather()
				if parts == nil then
					box.Text = originals[index]
					return
				end

				commit(build(parts))
			end)
		end
	end

	--An instance cannot be typed, so it is set from the Studio selection, the
	--same gesture the Properties pane uses for an ObjectValue.
	local function fillInstanceEditor(container: Frame, value: Instance?, commit: (any) -> ())
		local button = makeValueButton(if value ~= nil then Fields.ToText(value) else "(not set)", true)
		button.Parent = container

		button.Activated:Connect(function()
			local items = {}

			if value ~= nil then
				table.insert(items, { text = value:GetFullName() })
			end

			local selected = Selection:Get()
			if #selected == 1 then
				table.insert(items, {
					text = "Set to " .. selected[1].Name,
					activate = function()
						commit(selected[1])
					end,
				})
			else
				table.insert(items, { text = "Select one instance in Studio to set" })
			end

			openDropdown(button, items)
		end)
	end

	local function fillReadOnly(container: Frame, value: any)
		local label = Instance.new("TextLabel")
		label.Size = UDim2.new(1, 0, 0, ROW_HEIGHT)
		label.AutomaticSize = Enum.AutomaticSize.Y
		label.BackgroundTransparency = 1
		label.Font = Enum.Font.SourceSans
		label.TextSize = TEXT_SIZE
		label.TextXAlignment = Enum.TextXAlignment.Left
		label.TextYAlignment = Enum.TextYAlignment.Top
		label.TextWrapped = true
		label.TextColor3 = theme.dimText
		label.Text = Fields.ToText(value)
		label.Parent = container
	end

	--Pick the control that suits the value's type. `kind` names the control
	--outright for a row whose type cannot carry it -- an unset instance
	--reference is just nil, and nothing about nil says "pick an instance".
	--Anything left without a control is shown dimmed and left alone.
	local function fillEditor(container: Frame, value: any, commit: ((any) -> ())?, kind: string?, title: string?)
		if commit == nil then
			fillReadOnly(container, value)
			return
		end

		if kind == "texture" then
			fillTextureEditor(container, value, commit, title or "Texture")
			return
		elseif kind == "instance" then
			fillInstanceEditor(container, value, commit)
			return
		end

		local valueType = typeof(value)

		if valueType == "NumberSequence" or valueType == "ColorSequence" then
			fillSequenceEditor(container, value, commit, title or "Sequence")
		elseif valueType == "Color3" then
			--ahead of the text field a colour would otherwise land in: a colour
			--can be typed, but choosing one by eye is the whole point of it
			fillColorEditor(container, value, commit, title or "Color")
		elseif Fields.IsTextEditable(value) then
			fillTextEditor(container, value, commit)
		elseif valueType == "boolean" then
			fillBooleanEditor(container, value, commit)
		elseif valueType == "EnumItem" then
			fillEnumEditor(container, value, commit)
		elseif valueType == "NumberRange" then
			--NumberRange rejects a Min above its Max, so a range typed in either
			--order is taken as the two ends of the same range
			fillComponentEditor(container, { "Min", "Max" }, { value.Min, value.Max }, function(parts)
				return NumberRange.new(math.min(parts[1], parts[2]), math.max(parts[1], parts[2]))
			end, commit)
		elseif valueType == "Vector2" then
			fillComponentEditor(container, { "X", "Y" }, { value.X, value.Y }, function(parts)
				return Vector2.new(parts[1], parts[2])
			end, commit)
		elseif valueType == "Vector3" then
			fillComponentEditor(container, { "X", "Y", "Z" }, { value.X, value.Y, value.Z }, function(parts)
				return Vector3.new(parts[1], parts[2], parts[3])
			end, commit)
		else
			fillReadOnly(container, value)
		end
	end

	--A button small enough to sit inside a row: the "+" that adds one of a stage's
	--attributes and the "-" that takes one away. Quiet until the mouse is on it, so
	--that a column of them does not compete with the values beside them.
	local function makeRowButton(text: string, color: Color3): TextButton
		local button = Instance.new("TextButton")
		button.Size = UDim2.fromOffset(ROW_BUTTON_SIZE, ROW_BUTTON_SIZE)
		button.BackgroundColor3 = theme.rowHover
		button.BackgroundTransparency = 1
		button.BorderSizePixel = 0
		button.AutoButtonColor = false
		button.Font = Enum.Font.SourceSansBold
		button.TextSize = TEXT_SIZE + 2
		button.TextColor3 = color
		button.Text = text

		button.MouseEnter:Connect(function()
			button.BackgroundTransparency = 0
			button.TextColor3 = theme.text
		end)
		button.MouseLeave:Connect(function()
			button.BackgroundTransparency = 1
			button.TextColor3 = color
		end)

		return button
	end

	--A "name    editor" parameter line. A value with no control of its own is
	--shown as wrapped text, so the row grows downward with its editor; the name
	--keeps a fixed height so the row's height depends only on the editor.
	--
	--`entry` describes the row:
	--  label     what to call it, which for a Base attribute or one of a stage's own
	--            is shorter than the attribute's real name
	--  value     what to show, and what kind of editor to show it with
	--  commit    what to do with an edited value; without one the row is read-only
	--  kind      names the editor outright for a value whose own type cannot
	--  fullName  the attribute's real name, when the label is a shortened one: the
	--            label is what fits in a column, but a window opened from the row has
	--            to say which attribute of which emitter it is editing
	--  remove    what to do when the row's "-" is clicked; without one there is none
	local function addParameterRow(content: GuiObject, order: number, entry)
		local row = Instance.new("Frame")
		row.Name = "Parameter"
		row.LayoutOrder = order
		row.Size = UDim2.new(1, 0, 0, ROW_HEIGHT)
		row.AutomaticSize = Enum.AutomaticSize.Y
		row.BackgroundTransparency = 1
		row.Parent = content

		local padding = Instance.new("UIPadding")
		padding.PaddingLeft = UDim.new(0, PADDING)
		padding.PaddingRight = UDim.new(0, PADDING)
		padding.PaddingBottom = UDim.new(0, 2)
		padding.Parent = row

		local nameLabel = Instance.new("TextLabel")
		nameLabel.Name = "Name"
		nameLabel.Size = UDim2.new(NAME_COLUMN, -4, 0, ROW_HEIGHT)
		nameLabel.BackgroundTransparency = 1
		nameLabel.Font = Enum.Font.SourceSans
		nameLabel.TextSize = TEXT_SIZE
		nameLabel.TextXAlignment = Enum.TextXAlignment.Left
		nameLabel.TextYAlignment = Enum.TextYAlignment.Top
		nameLabel.TextTruncate = Enum.TextTruncate.AtEnd
		nameLabel.TextColor3 = theme.subText
		nameLabel.Text = entry.label
		nameLabel.Parent = row

		--Each row button that is present gives up room at the editor's right-hand
		--end, so the editor and the buttons never overlap.
		local hasCopy = entry.copyTargets ~= nil
		local hasRemove = entry.remove ~= nil
		local buttonCount = (if hasCopy then 1 else 0) + (if hasRemove then 1 else 0)
		local buttonRoom = if buttonCount > 0 then buttonCount * (ROW_BUTTON_SIZE + 4) else 0

		local editor = Instance.new("Frame")
		editor.Name = "Editor"
		editor.AnchorPoint = Vector2.new(1, 0)
		editor.Position = UDim2.new(1, -buttonRoom, 0, 0)
		editor.Size = UDim2.new(1 - NAME_COLUMN, -buttonRoom, 0, ROW_HEIGHT)
		editor.AutomaticSize = Enum.AutomaticSize.Y
		editor.BackgroundTransparency = 1
		editor.Parent = row

		--What the sequence editor puts in its titlebar, fixed now rather than at
		--click time so a window opened from this row keeps naming this row. The
		--instance is the row's own and not whatever the timeline has picked: the
		--effect's parameters and one of its emitters' are on screen together, and a
		--row of the first would otherwise claim to belong to the second.
		local owner = entry.owner
		local qualified = entry.fullName or entry.label
		local title = if owner ~= nil then owner.Name .. "." .. qualified else qualified

		fillEditor(editor, entry.value, entry.commit, entry.kind, title)

		--The right-hand button slots are numbered from the edge inward: slot 0 is
		--flush right, slot 1 is one button further in. Remove always takes the
		--outermost slot, and copy sits beside it when both are present.
		local nextSlot = 0

		if hasRemove then
			local button = makeRowButton("-", theme.subText)
			button.Name = "Remove"
			button.AnchorPoint = Vector2.new(1, 0)
			button.Position = UDim2.new(1, 0, 0, (ROW_HEIGHT - ROW_BUTTON_SIZE) // 2)
			button.Parent = row

			button.Activated:Connect(entry.remove)
			nextSlot = 1
		end

		if hasCopy then
			local copyBtn = makeRowButton(">", theme.subText)
			copyBtn.Name = "CopyTo"
			copyBtn.AnchorPoint = Vector2.new(1, 0)
			copyBtn.Position = UDim2.new(1, -(nextSlot * (ROW_BUTTON_SIZE + 4)), 0, (ROW_HEIGHT - ROW_BUTTON_SIZE) // 2)
			copyBtn.Parent = row

			copyBtn.MouseEnter:Connect(function()
				showTooltip(copyBtn, "Copy to\u{2026}")
			end)
			copyBtn.MouseLeave:Connect(function()
				hideTooltip()
			end)

			copyBtn.Activated:Connect(function()
				hideTooltip()
				openDropdown(editor, entry.copyTargets())
			end)
		end

		return row
	end

	--The pane's rows sit flush against one another, so colouring each one reads as a
	--single band down the whole section rather than as stripes. That is why the
	--colour goes on the rows themselves rather than on a frame behind them, which
	--the pane's single list layout leaves no room for anyway: a frame among the rows
	--would be given a row's worth of space of its own.
	local function tintRow(row: GuiObject, hue: Color3, weight: number)
		row.BackgroundColor3 = theme.background:Lerp(hue, weight)
		row.BackgroundTransparency = 0
		--a border comes with the background it was hidden behind
		row.BorderSizePixel = 0
	end

	local refreshParameters, watchSelection

	local function disconnectEmitterConnections()
		for _, connection in emitterConnections do
			connection:Disconnect()
		end
		table.clear(emitterConnections)
	end

	--A redraw asked for by something that changed, rather than by the author.
	--Coalesced to one per frame, because playback rewrites every emitter
	--property on every heartbeat and each write reports itself separately, and
	--held off entirely while a field has focus so a half-typed edit survives.
	local refreshQueued = false

	local function requestParameterRefresh()
		if refreshQueued then
			return
		end

		refreshQueued = true
		task.defer(function()
			refreshQueued = false
			if not fieldFocused and widget.Enabled then
				refreshParameters()
			end
		end)
	end

	--Coalesced for the same reason as the parameter pane: a bulk edit reports each
	--attribute separately, and every one of them would otherwise rebuild every row.
	local timelineQueued = false

	local function requestTimelineRefresh()
		if timelineQueued then
			return
		end

		timelineQueued = true
		task.defer(function()
			timelineQueued = false
			if widget.Enabled then
				refreshTimeline()
			end
		end)
	end

	--Not one emitter's values but which emitters there are: a rebuild of the rows,
	--and a rewiring of the watchers so that an emitter just added is followed like
	--the rest.
	local emitterSetQueued = false

	local function requestEmitterSetRefresh()
		if emitterSetQueued then
			return
		end

		emitterSetQueued = true
		task.defer(function()
			emitterSetQueued = false
			if not widget.Enabled then
				return
			end

			--an emitter that has been deleted cannot stay selected
			if selectedEmitter ~= nil and selectedEmitter.Parent == nil then
				selectedEmitter = nil
				refreshParameters()
			end

			--an emitter just added to a loaded effect needs its timings filling in
			--the same as one that was already there when the effect was loaded
			local sequence = selectedSequence
			if sequence ~= nil and sequence.Parent ~= nil then
				ensureAttributes(sequence)
			end

			watchSelection()
			refreshTimeline()
		end)
	end

	--Whether an instance coming or going could change the emitter list. Attachments
	--count whether or not they are tagged yet, since a MeshEmitter is usually
	--parented first and tagged after, and an extra rebuild costs nothing.
	local function affectsEmitterSet(inst: Instance): boolean
		return inst:IsA("ParticleEmitter") or inst:IsA("PointLight") or inst:IsA("SpotLight") or inst:IsA("Attachment")
	end

	--Keep the parameter pane and the timeline live while a selection stands. The
	--drivers rewrite properties every heartbeat but never touch attributes, and
	--every stage timing is an attribute, so the timeline rebuilds only on a real
	--authoring change rather than on every frame of playback.
	function watchSelection()
		disconnectEmitterConnections()

		local sequence = selectedSequence
		if sequence == nil then
			return
		end

		--the sequence's Duration sets how long the shared axis spans, and the pane's
		--first section is showing that Duration whatever else it is showing
		table.insert(emitterConnections, sequence.AttributeChanged:Connect(requestTimelineRefresh))
		table.insert(emitterConnections, sequence.AttributeChanged:Connect(requestParameterRefresh))

		local function onDescendant(inst: Instance)
			if affectsEmitterSet(inst) then
				requestEmitterSetRefresh()
			end
		end

		table.insert(emitterConnections, sequence.DescendantAdded:Connect(onDescendant))
		table.insert(emitterConnections, sequence.DescendantRemoving:Connect(onDescendant))

		--every emitter has a row now, so every emitter's timings matter and not
		--just those of the one the panes are showing
		for _, emitter in collectEmitters(sequence) do
			table.insert(emitterConnections, emitter.AttributeChanged:Connect(requestTimelineRefresh))
		end

		local emitter = selectedEmitter
		if emitter == nil then
			return
		end

		table.insert(emitterConnections, emitter.AttributeChanged:Connect(requestParameterRefresh))
		table.insert(emitterConnections, emitter.Changed:Connect(requestParameterRefresh))
	end

	--Every write the pane makes goes through here, so each edit is one entry on
	--Studio's undo stack and reads back as "Set <name>" in the history.
	local function commitProperty(emitter: Instance, propertyName: string, value: any)
		if emitter.Parent == nil then
			return
		end

		recorded("Set " .. propertyName, function()
			(emitter :: any)[propertyName] = value
		end)

		requestParameterRefresh()
	end

	--`label` is what the pane called the row, which for a Base attribute is not
	--its real name; the undo entry reads back as the author saw it. Takes any
	--instance, since the pane edits the sequence's own attributes as well as an
	--emitter's.
	local function commitAttribute(inst: Instance, attributeName: string, label: string, value: any)
		if inst.Parent == nil then
			return
		end

		recorded("Set " .. label, function()
			inst:SetAttribute(attributeName, value)
		end)

		requestParameterRefresh()
	end

	--the mesh template is a child ObjectValue rather than a property, and is
	--created on demand so an emitter that never had one can still be pointed at
	--a mesh
	local function commitMeshTemplate(emitter: Instance, value: Instance?)
		if emitter.Parent == nil then
			return
		end

		recorded("Set " .. MESH_TEMPLATE_NAME, function()
			local objectValue = meshTemplateValue(emitter)
			if objectValue == nil then
				objectValue = Instance.new("ObjectValue")
				objectValue.Name = MESH_TEMPLATE_NAME
				objectValue.Parent = emitter
			end
			objectValue.Value = value
		end)

		--The colour and transparency a particle starts at are read off the mesh, so
		--an emitter that had no mesh to read could not be given them until now.
		local sequence = selectedSequence
		if sequence ~= nil and sequence.Parent ~= nil then
			ensureAttributes(sequence)
		end

		requestParameterRefresh()
	end

	--the effect played where a particle strikes something, held the same way the
	--mesh template is and created on demand alongside it
	local function commitCollisionSequence(emitter: Instance, value: Instance?)
		if emitter.Parent == nil then
			return
		end

		recorded("Set " .. COLLISION_SEQUENCE_NAME, function()
			local objectValue = namedObjectValue(emitter, COLLISION_SEQUENCE_NAME)
			if objectValue == nil then
				objectValue = Instance.new("ObjectValue")
				objectValue.Name = COLLISION_SEQUENCE_NAME
				objectValue.Parent = emitter
			end
			objectValue.Value = value
		end)

		requestParameterRefresh()
	end

	local function addStageAttribute(emitter: Instance, name: string, part: string)
		if emitter.Parent == nil then
			return
		end

		recorded("Add " .. name, function()
			emitter:SetAttribute(name, defaultStageValue(part))
		end)

		requestParameterRefresh()
	end

	--Taking a stage attribute away leaves the driver to fall back to whatever it does
	--when the attribute was never there, which is what the attribute's own neutral
	--value was standing in for anyway.
	local function removeStageAttribute(emitter: Instance, name: string)
		if emitter.Parent == nil then
			return
		end

		recorded("Remove " .. name, function()
			emitter:SetAttribute(name, nil)
		end)

		requestParameterRefresh()
	end

	--What `stage` can animate on this emitter and does not yet. The stage is left off
	--the entries, since the heading the menu drops from names it: under Hold, a
	--"SizeScaleOverDuration" can only be HoldSizeScaleOverDuration.
	local function stageAttributeMenu(emitter: Instance, stage: string)
		local kind = emitterKind(emitter)
		local parts = STAGE_ATTRIBUTE_PARTS[kind]

		if parts == nil then
			return { { text = "Nothing is animated per stage on a " .. kind .. "." } }
		end

		local items = {}

		for _, part in parts do
			if emitter:GetAttribute(stage .. part) == nil then
				table.insert(items, {
					text = part,
					activate = function()
						addStageAttribute(emitter, stage .. part, part)
					end,
				})
			end
		end

		if #items == 0 then
			table.insert(items, { text = string.format("%s animates everything it can already.", stage) })
		end

		return items
	end

	--A "+" at the right-hand end of a stage's heading. Its menu hangs off the
	--heading rather than off the button, so that it comes out as wide as the pane: a
	--menu the width of its anchor is what the other pickers want, but these names are
	--long enough that one the width of a 16-pixel button would truncate every single
	--one.
	local function addStageAttributeButton(heading: Frame, emitter: Instance, stage: string)
		local button = makeRowButton("+", theme.text)
		button.Name = "Add"
		button.AnchorPoint = Vector2.new(1, 0.5)
		--inset by hand, since a heading row carries no padding of its own: the
		--triangle at its other end has to be placed against the row's edge, and one
		--padding would hold both of them off it
		button.Position = UDim2.new(1, -PADDING, 0.5, 0)
		button.Parent = heading

		button.Activated:Connect(function()
			openDropdown(heading, stageAttributeMenu(emitter, stage))
		end)
	end

	--A section's heading: the triangle that folds the section away, its name, and how
	--many rows are inside. Built here rather than through addLabelRow because the
	--triangle goes to the left of the name, and a label cannot hold its own text clear
	--of something it contains -- its UIPadding insets its children by exactly as much
	--as it insets its text, so the two would land on top of each other.
	local function addSectionHeading(order: number, index: number, text: string): Frame
		local row = Instance.new("Frame")
		row.Name = "Section"
		row.LayoutOrder = order
		row.Size = UDim2.new(1, 0, 0, ROW_HEIGHT)
		row.BorderSizePixel = 0
		row.Parent = parameterPane.content

		--Turned rather than swapped for a second piece of artwork: one image cannot
		--point two ways, but it can point one way and be rotated, and a rotation is
		--also what the eye reads as the same thing having moved rather than as one
		--thing replacing another.
		local arrow = Instance.new("ImageButton")
		arrow.Name = "Fold"
		arrow.AnchorPoint = Vector2.new(0, 0.5)
		arrow.Position = UDim2.new(0, PADDING, 0.5, 0)
		arrow.Size = UDim2.fromOffset(FOLD_SIZE, FOLD_SIZE)
		arrow.BackgroundTransparency = 1
		arrow.AutoButtonColor = false
		arrow.Image = FOLD_ICON
		arrow.ImageColor3 = theme.text
		arrow.Rotation = if folded[index] then 0 else FOLD_TURN
		arrow.Parent = row

		local label = Instance.new("TextLabel")
		label.Name = "Title"
		label.Position = UDim2.fromOffset(PADDING + FOLD_SIZE + FOLD_GAP, 0)
		label.Size = UDim2.new(1, -(PADDING * 2 + FOLD_SIZE + FOLD_GAP), 1, 0)
		label.BackgroundTransparency = 1
		label.Font = Enum.Font.SourceSansBold
		label.TextSize = TEXT_SIZE
		label.TextXAlignment = Enum.TextXAlignment.Left
		label.TextTruncate = Enum.TextTruncate.AtEnd
		label.TextColor3 = theme.text
		label.Text = text
		label.Parent = row

		arrow.Activated:Connect(function()
			folded[index] = not folded[index]
			refreshParameters()
		end)

		return row
	end

	function refreshParameters()
		closeDropdown()
		clearRows(parameterPane.content)

		local order = 0
		local function nextOrder()
			order += 1
			return order
		end

		local emitter = selectedEmitter
		local sequence = selectedSequence

		--Every row is described before any is drawn, so that each can be filed under
		--the section it belongs to whether it came from a property or an attribute.
		local sections = {}
		for index = 1, SECTION_COUNT do
			sections[index] = {}
		end
		--sorts after anything a class names itself, which is where an attribute that
		--stands in for no property belongs
		local UNRANKED = math.huge

		--One section: its heading, then its rows, then the colour that ties the two
		--together. Drawn one section at a time rather than all at the end, because the
		--first of them is the effect's own and goes in whether or not there is an
		--emitter picked to fill the rest.
		--
		--An empty section is still named, since where a parameter would appear is
		--worth knowing before there is one there: an emitter with nothing in its last
		--section is one with no stage curves authored yet.
		local function drawSection(index: number)
			local entries = sections[index]

			table.sort(entries, function(a, b)
				if a.rank ~= b.rank then
					return a.rank < b.rank
				end
				return a.within < b.within
			end)

			local hue = SECTION_HUES[index]

			--full-strength text rather than the dimmed grey a heading would carry on
			--the plain background: a tint costs contrast whichever way it goes, since
			--it lightens a dark theme's background and darkens a light one's
			local heading =
				addSectionHeading(nextOrder(), index, string.format("%s (%d)", SECTION_TITLES[index], #entries))
			tintRow(heading, hue, SECTION_HEADING_TINT)

			--A folded section is its heading and nothing else. The count beside the
			--name is what says how much is folded away, so a section put away still
			--reports what is in it.
			if folded[index] then
				return
			end

			--The stage sections are the ones whose rows are authored rather than
			--inherent in the class, and so the ones worth hanging a button off. Only
			--while the section is open: a row added to a folded one would be added out
			--of sight.
			if index >= SECTION_STAGE_FIRST then
				addStageAttributeButton(heading, emitter, STAGES[index - SECTION_STAGE_FIRST + 1])
			end

			if #entries == 0 then
				tintRow(addLabelRow(parameterPane.content, nextOrder(), "None.", theme.dimText), hue, SECTION_TINT)
			end

			for _, entry in entries do
				tintRow(addParameterRow(parameterPane.content, nextOrder(), entry), hue, SECTION_TINT)
			end
		end

		if sequence == nil or sequence.Parent == nil then
			parameterPane.title.Text = "Parameters"
			addLabelRow(parameterPane.content, nextOrder(), "Select a VFX sequence.", theme.dimText)
			return
		end

		--The effect's own parameters, which head the pane whatever the timeline has
		--picked. Alphabetical, since a sequence root names nothing after a stage and
		--has no class list of properties to take an order from.
		for attributeName, value in sequence:GetAttributes() do
			table.insert(sections[SECTION_SEQUENCE], {
				label = attributeName,
				fullName = attributeName,
				value = value,
				rank = UNRANKED,
				within = attributeName,
				owner = sequence,
				commit = function(edited)
					commitAttribute(sequence, attributeName, attributeName, edited)
				end,
			})
		end

		drawSection(SECTION_SEQUENCE)

		if emitter == nil or emitter.Parent == nil then
			parameterPane.title.Text = string.format("Parameters - %s", sequence.Name)
			--emitters are picked in the timeline now that there is no column of them
			addLabelRow(
				parameterPane.content,
				nextOrder(),
				"Pick an emitter in the timeline to edit its parameters.",
				theme.dimText
			)
			return
		end

		--the class is named here because the column that used to name it is gone,
		--and a MeshEmitter is worth telling apart from a ParticleEmitter
		parameterPane.title.Text = string.format("Parameters - %s (%s)", emitter.Name, emitterKind(emitter))

		local attributes = emitter:GetAttributes()
		--what each attribute is called in the pane, and which native properties
		--a Base attribute is standing in for
		local displayNames = {}
		local shadowed = {}

		for attributeName in attributes do
			local shadows = baseAttributeTarget(attributeName)
			displayNames[attributeName] = shadows or attributeName
			if shadows ~= nil then
				shadowed[shadows] = true
			end
		end

		--Where a native property sits in its own class's list, so that a Base
		--attribute files under the property it stands in for rather than off on its
		--own, and so the familiar order of a class's properties survives being split
		--across two sections.
		local propertyNames = NATIVE_PROPERTIES[emitter.ClassName]
		local nativeRank = {}
		if propertyNames ~= nil then
			for index, propertyName in propertyNames do
				nativeRank[propertyName] = index
			end
		end

		local function fileRow(
			name: string,
			label: string,
			value: any,
			kind: string?,
			onCommit: (any) -> (),
			onRemove: (() -> ())?
		)
			local section = sectionFor(name, value)
			local stage, part = stageAttribute(name)
			local rank, within

			if stage ~= nil then
				--the stages read in playback order rather than alphabetically, so that
				--Decay does not come before Hold
				rank, within = stage, part or ""
			else
				rank, within = nativeRank[label] or UNRANKED, label
			end

			--A stage's own section names the stage, so its rows need not: under Hold, a
			--"BrightnessScaleOverDuration" can only be HoldBrightnessScaleOverDuration.
			--The timings are the exception and keep their full names, since all three
			--stages' delays and durations share the one Timeline section and would
			--otherwise come out as three rows called Delay and three called Duration.
			local isStage = section >= SECTION_STAGE_FIRST

			local shown = label
			if isStage and part ~= nil and part ~= "" then
				shown = part
			end

			--NumberSequence and ColorSequence rows on emitters get a "Copy To" button
			--that lists every other emitter in the sequence that can accept the value.
			local copyTargets = nil
			local valueType = typeof(value)
			if (valueType == "NumberSequence" or valueType == "ColorSequence") and onCommit ~= nil then
				local sourceKind = emitterKind(emitter)

				copyTargets = function()
					local allEmitters = collectEmitters(sequence)
					local items = {}

					for _, target in allEmitters do
						if target == emitter then
							continue
						end

						local writer = copyDestination(target, name, label, value, sourceKind)
						if writer == nil then
							continue
						end

						local targetName = target.Name
						local targetKind = emitterKind(target)

						table.insert(items, {
							text = string.format("%s (%s)", targetName, targetKind),
							activate = function()
								recorded("Copy " .. shown .. " to " .. targetName, writer)
								requestParameterRefresh()
								requestTimelineRefresh()
							end,
						})
					end

					if #items == 0 then
						if #allEmitters <= 1 then
							table.insert(items, { text = "This sequence has no other emitters." })
						else
							table.insert(items, { text = "No other emitter can accept " .. shown .. "." })
						end
					end

					return items
				end
			end

			table.insert(sections[section], {
				label = shown,
				fullName = name,
				value = value,
				kind = kind,
				rank = rank,
				within = within,
				owner = emitter,
				commit = onCommit,
				--Only a stage's own attributes are offered a "-". A timing is what the
				--timeline is drawn from and would be authored straight back the next
				--time the effect is loaded, and a native property is not an attribute
				--to be taken away at all.
				remove = if isStage then onRemove else nil,
				copyTargets = copyTargets,
			})
		end

		if propertyNames ~= nil then
			for _, propertyName in propertyNames do
				local value, ok = readProperty(emitter, propertyName)
				if ok and not shadowed[propertyName] then
					fileRow(propertyName, propertyName, value, if propertyName == "Texture" then "texture" else nil, function(edited)
						commitProperty(emitter, propertyName, edited)
					end)
				end
			end
		end

		--the mesh a particle is made of and the effect it plays on impact are wired
		--up through ObjectValue children rather than properties, so surface them
		--alongside the real properties
		if isMeshEmitter(emitter) then
			local template = objectValueTarget(meshTemplateValue(emitter))
			fileRow(MESH_TEMPLATE_NAME, MESH_TEMPLATE_NAME, template, "instance", function(edited)
				commitMeshTemplate(emitter, edited)
			end)

			local onCollision = objectValueTarget(namedObjectValue(emitter, COLLISION_SEQUENCE_NAME))
			fileRow(COLLISION_SEQUENCE_NAME, COLLISION_SEQUENCE_NAME, onCollision, "instance", function(edited)
				commitCollisionSequence(emitter, edited)
			end)
		end

		for attributeName, value in attributes do
			local label = displayNames[attributeName]
			fileRow(attributeName, label, value, nil, function(edited)
				commitAttribute(emitter, attributeName, label, edited)
			end, function()
				removeStageAttribute(emitter, attributeName)
			end)
		end

		--the effect's own section is already drawn, above whichever emitter these are
		for index = SECTION_TIMELINE, SECTION_COUNT do
			drawSection(index)
		end
	end

	--The timeline is redrawn as well as the parameters, since it is the rows that
	--show which emitter is picked, and the toolbar because Delete Emitter acts on
	--whatever that is.
	function selectEmitter(emitter: Instance?)
		selectedEmitter = emitter
		watchSelection()
		refreshParameters()
		refreshTimeline()
		updateToolbar()
	end

	function selectSequence(sequence: Instance?)
		selectedSequence = sequence
		selectedEmitter = nil

		--Loading an effect is what fills in the timings it is missing, and it
		--happens before the panes and the timeline are drawn so that what they show
		--is what is now authored on the emitters.
		if sequence ~= nil then
			ensureAttributes(sequence)
		end

		watchSelection()
		updateToolbar()
		refreshParameters()
		refreshTimeline()
	end

	--drop a selection whose instance was deleted or untagged, then redraw
	local function refreshAll()
		if selectedSequence ~= nil then
			local stillTagged = selectedSequence.Parent ~= nil
				and CollectionService:HasTag(selectedSequence, VFX_SEQUENCE_TAG)
			if not stillTagged then
				selectedSequence = nil
				selectedEmitter = nil
				watchSelection()
			end
		end

		if selectedEmitter ~= nil and selectedEmitter.Parent == nil then
			selectedEmitter = nil
			watchSelection()
		end

		updateToolbar()
		refreshParameters()
		refreshTimeline()
	end

	local function applyTheme()
		theme = currentTheme()

		root.BackgroundColor3 = theme.background
		toolbar.BackgroundColor3 = theme.header
		toolbarDivider.BackgroundColor3 = theme.border

		selectorBand.BackgroundColor3 = theme.header
		sequenceButton.BackgroundColor3 = theme.inputBackground
		sequenceButton.BorderColor3 = theme.inputBorder
		useSelectionButton.BackgroundColor3 = theme.inputBackground
		useSelectionButton.BorderColor3 = theme.inputBorder

		tooltip.BackgroundColor3 = theme.inputBackground
		tooltip.BorderColor3 = theme.border
		tooltip.TextColor3 = theme.text

		--the rows themselves carry their colours from creation, and refreshAll
		--below redraws them
		timelineBand.BackgroundColor3 = theme.header
		playhead.BackgroundColor3 = theme.text
		durationMark.BackgroundColor3 = theme.text
		timelineHint.TextColor3 = theme.dimText
		startLabel.TextColor3 = theme.dimText
		endLabel.TextColor3 = theme.dimText

		--Studio ships these icons once per theme rather than tinting one, so they are
		--re-pointed and not just recoloured.
		local themeVariant = iconVariant(theme)
		addIcon.Image = string.format(ADD_ICON, themeVariant)
		deleteIcon.Image = string.format(DELETE_ICON, themeVariant)
		focusIcon.Image = string.format(FOCUS_ICON, themeVariant)

		for _, button in { playButton, stopButton, addButton, deleteButton } do
			button.BackgroundColor3 = theme.buttonBackground
			button.BorderColor3 = theme.buttonBorder
		end

		parameterPane.pane.BackgroundColor3 = theme.background
		parameterPane.header.BackgroundColor3 = theme.header
		parameterPane.title.TextColor3 = theme.text

		--rows carry theme colours baked in at creation, so redraw them, and the
		--picker's own text is coloured by whether anything is picked
		refreshAll()
	end

	table.insert(connections, Studio.ThemeChanged:Connect(applyTheme))
	--a taller window can afford more timeline rows before scrolling, and a shorter
	--one has to give the room back to the pane
	table.insert(
		connections,
		root:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
			setTimelineHeight(timelineRowCount)
		end)
	)
	--A stage border keeps following the mouse anywhere in the window, and the drag
	--ends wherever the button comes up. That last one is watched globally as well
	--because a release outside the window is one the rows never hear about, and a
	--drag left open would commit itself on some unrelated later click.
	table.insert(connections, root.InputChanged:Connect(moveBoundaryDrag))
	table.insert(connections, root.InputEnded:Connect(endBoundaryDragOnRelease))
	table.insert(connections, UserInputService.InputEnded:Connect(endBoundaryDragOnRelease))
	table.insert(
		connections,
		CollectionService:GetInstanceAddedSignal(VFX_SEQUENCE_TAG):Connect(function()
			if widget.Enabled then
				refreshAll()
			end
		end)
	)
	table.insert(
		connections,
		CollectionService:GetInstanceRemovedSignal(VFX_SEQUENCE_TAG):Connect(function()
			if widget.Enabled then
				refreshAll()
			end
		end)
	)
	--A MeshEmitter is an Attachment that has been tagged, so tagging one that is
	--already in the selected sequence makes it an emitter without anything being
	--parented. The sequence's own descendant signals cannot see that.
	for _, signal in
		{
			CollectionService:GetInstanceAddedSignal(MESH_EMITTER_TAG),
			CollectionService:GetInstanceRemovedSignal(MESH_EMITTER_TAG),
		}
	do
		table.insert(
			connections,
			signal:Connect(function(inst)
				local sequence = selectedSequence
				if sequence ~= nil and inst:IsDescendantOf(sequence) then
					requestEmitterSetRefresh()
				end
			end)
		)
	end
	table.insert(
		connections,
		widget:GetPropertyChangedSignal("Enabled"):Connect(function()
			if widget.Enabled then
				refreshAll()
			end
		end)
	)

	local function bindStudioSelection()
		for _, connection in selectionWatchers do
			connection:Disconnect()
		end
		table.clear(selectionWatchers)

		for _, inst in Selection:Get() do
			table.insert(
				selectionWatchers,
				inst.AncestryChanged:Connect(function()
					if widget.Enabled then
						updateToolbar()
					end
				end)
			)
		end

		if widget.Enabled then
			updateToolbar()
		end
	end

	table.insert(connections, Selection.SelectionChanged:Connect(bindStudioSelection))

	refreshAll()
	bindStudioSelection()

	local controller = {}

	function controller:IsOpen(): boolean
		return widget.Enabled
	end

	function controller:SetOpen(open: boolean)
		widget.Enabled = open
	end

	function controller:Toggle()
		widget.Enabled = not widget.Enabled
	end

	--The playback buttons live in the window but the engine that drives a
	--sequence does not, so the caller says what they do. Play is handed the
	--sequence named in the picker, and is inert until one is chosen.
	function controller:OnPlay(callback)
		table.insert(playCallbacks, callback)
	end

	function controller:OnStop(callback)
		table.insert(stopCallbacks, callback)
	end

	--Where playback has reached, pushed in by whatever is running the effect:
	--the sequence being played and its elapsed time, or nil once nothing is.
	--Only the sequence the window is showing moves the line.
	function controller:SetPlayhead(sequence: Instance?, elapsed: number?)
		if sequence ~= nil and sequence == selectedSequence then
			setPlayhead(elapsed)
		else
			setPlayhead(nil)
		end
	end

	--fires whenever the window is opened or closed, including via its own close
	--button, so a toolbar button can mirror the state
	function controller:OnOpenChanged(callback)
		table.insert(
			connections,
			widget:GetPropertyChangedSignal("Enabled"):Connect(function()
				callback(widget.Enabled)
			end)
		)
	end

	function controller:Destroy()
		closeDropdown()
		SequenceEditor.Destroy()
		TextureBrowser.Destroy()
		disconnectEmitterConnections()
		for _, connection in selectionWatchers do
			connection:Disconnect()
		end
		table.clear(selectionWatchers)
		for _, connection in connections do
			connection:Disconnect()
		end
		table.clear(connections)
		widget:Destroy()
	end

	return controller
end

return VFXEditor
