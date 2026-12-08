--[[
	VFXSequenceEditor

	A popout editor for the NumberSequence and ColorSequence parameters, opened
	from the VFX Editor's parameter pane. It is a floating dock widget rather
	than an overlay inside the window that opened it, so it can be moved aside
	and resized while you work.

	Studio's own sequence editor cannot be opened by a plugin -- there is no API
	for it -- so this is a rebuild of the parts that matter: drag a keypoint to
	move it, click the surface to add one, right-click a keypoint to remove it,
	and type exact values into the fields underneath.

	Number sequences are drawn by the view further down this file, on top of
	VFXSequenceModel. That view is a port of the super plugin's sequence editor:
	an envelope band with drag handles, a gutter that scales the curve (Shift
	scales about the midpoint), scroll-wheel zoom, middle-button pan, and fields
	that can be typed or scrubbed. The model owns the curve and the view range.
	Changing the range only changes what is on screen.

	Colour sequences get a picker as well, for the same reason: Studio's colour
	dialog has no plugin API either. It is the usual saturation/value square
	beside a hue bar, and it edits whichever keypoint is selected.

	That picker is also what a plain Color3 parameter opens, as the "color" kind:
	the same window with the gradient, the keypoints and their times taken away,
	leaving the square, the hue bar and the hex field to edit the one colour.

	Edits are written straight back through the commit function the caller
	passes in, one write per completed change, so each drag or typed value is a
	single undo step.

	The colour half was adapted from the editor of the same name in the
	ScatterGraph plugin.
]]

local UserInputService = game:GetService("UserInputService")

local NumberMath = require(script.Parent.VFXNumberMath)
local SequenceModel = require(script.Parent.VFXSequenceModel)
local Scrub = require(script.Parent.VFXScrub)

local VFXSequenceEditor = {}

local PADDING = 8
local ROW_HEIGHT = 22
local TITLE_HEIGHT = 18
local HINT_HEIGHT = 16
local SURFACE_TOP = 30
local MARKER_SIZE = 10
local GRADIENT_HEIGHT = 44
local STRIP_HEIGHT = 20
local HUE_WIDTH = 18
--the gap between a field's label and the field, and between one field and the
--next label along
local LABEL_GAP = 2
local FIELD_GAP = 6
--the width of the Remove button at the right-hand end of the same row, which
--everything laid out from the left has to stop short of
local REMOVE_WIDTH = 66
--the colour the cursor shows in its middle, and the two rings around it that
--keep it visible against a colour of its own kind
local CURSOR_SIZE = 9
local RING_WIDTH = 1

-- Roblox rejects sequences outside these bounds, so the editor never lets the
-- keypoints leave them: at least two keypoints, at most twenty, strictly
-- increasing times pinned to 0 and 1 at the ends.
local MIN_KEYPOINTS = 2
local MAX_KEYPOINTS = 20
local MIN_GAP = 0.005

local widget = nil
--The plugin that created the widget. The number view's drag detectors use it to
--set the cursor, including after a theme change rebuilds them.
local hostPlugin = nil
local ui = nil
local state = nil
local dragIndex = nil
-- Which part of the colour picker the mouse is holding, if any: "plane" or
-- "hue". Mutually exclusive with dragIndex, since a press starts one or the
-- other.
local pickerDrag = nil
-- A press that selects a keypoint without moving it is not an edit, and should
-- not leave an entry on the undo stack.
local dragMoved = false
-- The session-long connections made the first time the widget is built, kept so
-- the plugin can let go of them when it unloads.
local connections = {}

local function color(guideColor: Enum.StudioStyleGuideColor, modifier: Enum.StudioStyleGuideModifier?): Color3
	return settings().Studio.Theme:GetColor(guideColor, modifier)
end

--Whether the value is a run of keypoints rather than a single colour. Only a
--sequence has a surface to drag them on, times to give them, and a keypoint to
--take away; a lone colour is held as one keypoint purely so that the picker,
--which edits the selected one, needs no second path through.
local function isSequenceKind(): boolean
	return state.kind ~= "color"
end

local function toHex(value: Color3): string
	return string.format(
		"%02X%02X%02X",
		math.round(value.R * 255),
		math.round(value.G * 255),
		math.round(value.B * 255)
	)
end

local function fromHex(text: string): Color3?
	local digits = text:gsub("#", ""):gsub("%s", "")
	if #digits ~= 6 then
		return nil
	end

	local number = tonumber(digits, 16)
	if number == nil then
		return nil
	end

	return Color3.fromRGB(bit32.extract(number, 16, 8), bit32.extract(number, 8, 8), bit32.extract(number, 0, 8))
end

-- Keypoints are held as plain tables while being edited, since the Roblox
-- sequence types are immutable and validate on construction -- which is exactly
-- what a half-finished drag would fail.
local function readKeypoints(kind: string, value: any)
	local keypoints = {}

	if kind == "color" then
		return { { time = 0, color = if typeof(value) == "Color3" then value else Color3.new(1, 1, 1) } }
	end

	if value ~= nil then
		for _, keypoint in value.Keypoints do
			table.insert(keypoints, { time = keypoint.Time, color = keypoint.Value })
		end
	end

	if #keypoints < MIN_KEYPOINTS then
		keypoints = { { time = 0, color = Color3.new(1, 1, 1) }, { time = 1, color = Color3.new(1, 1, 1) } }
	end

	return keypoints
end

local function normalize()
	--one colour has no order to put itself in, and pinning its time would only
	--be pinning a time nothing reads
	if not isSequenceKind() then
		return
	end

	local keypoints = state.keypoints

	table.sort(keypoints, function(a, b)
		return a.time < b.time
	end)

	keypoints[1].time = 0
	keypoints[#keypoints].time = 1

	for index = 2, #keypoints - 1 do
		local previous = keypoints[index - 1].time
		if keypoints[index].time <= previous then
			keypoints[index].time = math.min(1 - MIN_GAP, previous + MIN_GAP)
		end
	end
end

-- Times are pinned and forced apart as the points are built rather than trusted
-- from the working copy: the colour preview rebuilds the sequence on every
-- mouse move, and a constructor that throws mid-drag would take the editor with
-- it.
local function buildValue(): any
	if not isSequenceKind() then
		return state.keypoints[1].color
	end

	local points = {}
	local last = #state.keypoints
	local time = 0

	for index, keypoint in state.keypoints do
		if index == last then
			time = 1
		elseif index > 1 then
			time = math.max(time + MIN_GAP, math.min(keypoint.time, 1 - MIN_GAP))
		end

		table.insert(points, ColorSequenceKeypoint.new(time, keypoint.color))
	end

	return ColorSequence.new(points)
end

local function sampleColor(time: number): Color3
	local keypoints = state.keypoints

	for index = 1, #keypoints - 1 do
		local left, right = keypoints[index], keypoints[index + 1]
		if time >= left.time and time <= right.time then
			local span = right.time - left.time
			local alpha = if span > 0 then (time - left.time) / span else 0
			return left.color:Lerp(right.color, alpha)
		end
	end

	return keypoints[#keypoints].color
end

-- The picker works in HSV while the keypoint holds RGB, and the two do not
-- round trip: black and white have no hue to convert back to, so a value dragged
-- to zero would throw away the hue on the way down and come back up grey. The
-- HSV the user is dragging is therefore kept as it was entered, and only read
-- back from the keypoint when the colour changed from somewhere else -- another
-- keypoint selected, a hex typed in.
local function syncPicker()
	local target = state.keypoints[state.selected].color
	local current = Color3.fromHSV(state.hue, state.sat, state.val)

	local matches = math.abs(current.R - target.R) < 1 / 512
		and math.abs(current.G - target.G) < 1 / 512
		and math.abs(current.B - target.B) < 1 / 512

	if not matches then
		state.hue, state.sat, state.val = target:ToHSV()
	end
end

local render

local function commit()
	normalize()
	state.commit(buildValue())
	render()
end

local function selectKeypoint(index: number)
	state.selected = math.clamp(index, 1, #state.keypoints)
	render()
end

local function addKeypoint(time: number)
	if #state.keypoints >= MAX_KEYPOINTS then
		return
	end

	time = math.clamp(time, MIN_GAP, 1 - MIN_GAP)

	local keypoint = { time = time, color = sampleColor(time) }

	table.insert(state.keypoints, keypoint)
	table.sort(state.keypoints, function(a, b)
		return a.time < b.time
	end)

	for index, candidate in state.keypoints do
		if candidate == keypoint then
			state.selected = index
		end
	end

	commit()
end

local function removeKeypoint(index: number)
	-- The ends anchor the sequence to 0 and 1; removing them has no meaning.
	if #state.keypoints <= MIN_KEYPOINTS or index == 1 or index == #state.keypoints then
		return
	end

	table.remove(state.keypoints, index)
	state.selected = math.clamp(state.selected, 1, #state.keypoints)
	commit()
end

-- Dragging is clamped between the neighbouring keypoints so the times stay
-- ordered, and the first and last keep their pinned times whatever the mouse
-- does horizontally.
local function dragTo(index: number, time: number)
	local keypoints = state.keypoints
	local keypoint = keypoints[index]

	if index > 1 and index < #keypoints then
		local lower = keypoints[index - 1].time + MIN_GAP
		local upper = keypoints[index + 1].time - MIN_GAP
		keypoint.time = math.clamp(time, math.min(lower, upper), math.max(lower, upper))
	end

	render()
end

local function makeLabel(text: string, dimmed: boolean): TextLabel
	local label = Instance.new("TextLabel")
	label.BackgroundTransparency = 1
	label.Font = Enum.Font.SourceSans
	label.TextSize = 14
	label.TextColor3 =
		color(if dimmed then Enum.StudioStyleGuideColor.DimmedText else Enum.StudioStyleGuideColor.MainText)
	label.TextXAlignment = Enum.TextXAlignment.Left
	label.TextTruncate = Enum.TextTruncate.AtEnd
	label.Text = text
	return label
end

local function makeTextBox(width: number, x: number): TextBox
	local box = Instance.new("TextBox")
	box.Size = UDim2.fromOffset(width, ROW_HEIGHT - 4)
	box.Position = UDim2.fromOffset(x, 2)
	box.BackgroundColor3 = color(Enum.StudioStyleGuideColor.InputFieldBackground)
	box.BorderColor3 = color(Enum.StudioStyleGuideColor.InputFieldBorder)
	box.Font = Enum.Font.SourceSans
	box.TextSize = 14
	box.TextColor3 = color(Enum.StudioStyleGuideColor.MainText)
	box.ClearTextOnFocus = false
	box.Text = ""
	return box
end

local function makeButton(text: string, width: number): TextButton
	local button = Instance.new("TextButton")
	button.Size = UDim2.fromOffset(width, ROW_HEIGHT - 4)
	button.BackgroundColor3 = color(Enum.StudioStyleGuideColor.Button)
	button.BorderSizePixel = 0
	button.Font = Enum.Font.SourceSans
	button.TextSize = 14
	button.TextColor3 = color(Enum.StudioStyleGuideColor.ButtonText)
	button.Text = text
	return button
end

-- The square that marks the colour in hand, and the square inside it that
-- carries that colour. It follows the mouse through the drag, since every move
-- writes the colour and renders again.
--
-- Built from filled squares nested inside one another rather than from one
-- square wearing a border, because a border is drawn at its own frame's
-- background transparency: a frame with nothing but a border on a transparent
-- background draws nothing whatsoever.
--
-- A white ring disappears against white and a black one against black, so the
-- cursor wears both, the dark one outside the light one. That is what keeps it
-- findable in the corners of the square, where the colour beneath it is one or
-- the other.
local function makeCursor(parent: Frame): (Frame, Frame)
	local cursor = Instance.new("Frame")
	cursor.AnchorPoint = Vector2.new(0.5, 0.5)
	cursor.Size = UDim2.fromOffset(CURSOR_SIZE + RING_WIDTH * 4, CURSOR_SIZE + RING_WIDTH * 4)
	cursor.BackgroundColor3 = Color3.new(0, 0, 0)
	cursor.BorderSizePixel = 0
	cursor.ZIndex = 3
	cursor.Parent = parent

	local ring = Instance.new("Frame")
	ring.AnchorPoint = Vector2.new(0.5, 0.5)
	ring.Position = UDim2.fromScale(0.5, 0.5)
	ring.Size = UDim2.new(1, -RING_WIDTH * 2, 1, -RING_WIDTH * 2)
	ring.BackgroundColor3 = Color3.new(1, 1, 1)
	ring.BorderSizePixel = 0
	ring.Parent = cursor

	local fill = Instance.new("Frame")
	fill.AnchorPoint = Vector2.new(0.5, 0.5)
	fill.Position = UDim2.fromScale(0.5, 0.5)
	fill.Size = UDim2.new(1, -RING_WIDTH * 2, 1, -RING_WIDTH * 2)
	fill.BorderSizePixel = 0
	fill.Parent = ring

	return cursor, fill
end

-- The saturation/value square is a hue-coloured panel under two gradients: white
-- fading out to the right, black fading in towards the bottom. Stacking them is
-- how a two-dimensional ramp is had from one-dimensional UIGradients.
local function buildPicker(container: Frame, top: number, bottom: number)
	local plane = Instance.new("Frame")
	plane.Position = UDim2.fromOffset(PADDING, top)
	plane.Size = UDim2.new(1, -(PADDING * 3 + HUE_WIDTH), 1, -(top + bottom))
	plane.BorderColor3 = color(Enum.StudioStyleGuideColor.Border)
	plane.Parent = container
	ui.plane = plane

	local saturation = Instance.new("Frame")
	saturation.Size = UDim2.fromScale(1, 1)
	saturation.BackgroundColor3 = Color3.new(1, 1, 1)
	saturation.BorderSizePixel = 0
	saturation.ZIndex = 1
	saturation.Parent = plane

	local saturationRamp = Instance.new("UIGradient")
	saturationRamp.Transparency = NumberSequence.new(0, 1)
	saturationRamp.Parent = saturation

	local brightness = Instance.new("Frame")
	brightness.Size = UDim2.fromScale(1, 1)
	brightness.BackgroundColor3 = Color3.new(0, 0, 0)
	brightness.BorderSizePixel = 0
	brightness.ZIndex = 2
	brightness.Parent = plane

	local brightnessRamp = Instance.new("UIGradient")
	brightnessRamp.Rotation = 90
	brightnessRamp.Transparency = NumberSequence.new(1, 0)
	brightnessRamp.Parent = brightness

	ui.planeCursor, ui.planeCursorFill = makeCursor(plane)

	local hue = Instance.new("Frame")
	hue.Position = UDim2.new(1, -(PADDING + HUE_WIDTH), 0, top)
	hue.Size = UDim2.new(0, HUE_WIDTH, 1, -(top + bottom))
	-- White for the same reason as the gradient above: the ramp is a multiplier,
	-- and a Frame's default grey would take a third off every hue.
	hue.BackgroundColor3 = Color3.new(1, 1, 1)
	hue.BorderColor3 = color(Enum.StudioStyleGuideColor.Border)
	hue.Parent = container
	ui.hue = hue

	local hueStops = {}
	for step = 0, 6 do
		local point = step / 6
		table.insert(hueStops, ColorSequenceKeypoint.new(point, Color3.fromHSV(point, 1, 1)))
	end

	local hueRamp = Instance.new("UIGradient")
	hueRamp.Rotation = 90
	hueRamp.Color = ColorSequence.new(hueStops)
	hueRamp.Parent = hue

	-- The hue cursor spans the bar it sits on, overhanging a little at both ends
	-- so that the ring reads as a band across it rather than a square on it.
	ui.hueCursor, ui.hueCursorFill = makeCursor(hue)
	ui.hueCursor.Size = UDim2.new(1, RING_WIDTH * 4, 0, CURSOR_SIZE + RING_WIDTH * 4)

	plane.InputBegan:Connect(function(input)
		if input.UserInputType ~= Enum.UserInputType.MouseButton1 then
			return
		end

		pickerDrag = "plane"
		ui.applyPicker(input)
	end)

	hue.InputBegan:Connect(function(input)
		if input.UserInputType ~= Enum.UserInputType.MouseButton1 then
			return
		end

		pickerDrag = "hue"
		ui.applyPicker(input)
	end)
end

local function surfaceLocalPosition(input: InputObject): Vector2
	local surface = ui.surface
	return Vector2.new(input.Position.X, input.Position.Y) - surface.AbsolutePosition
end

local function build()
	if ui ~= nil and ui.root ~= nil then
		ui.root:Destroy()
	end
	ui = {}

	function ui.endDrag()
		if dragIndex == nil and pickerDrag == nil then
			return
		end

		dragIndex = nil
		pickerDrag = nil

		if dragMoved then
			commit()
		else
			render()
		end
	end

	-- Applies wherever in the picker the mouse currently is. A press counts as a
	-- change, so a single click on the square is an edit in its own right rather
	-- than something that only takes effect once dragged.
	function ui.applyPicker(input: InputObject)
		local point = Vector2.new(input.Position.X, input.Position.Y)

		if pickerDrag == "plane" then
			local size = ui.plane.AbsoluteSize
			if size.X <= 0 or size.Y <= 0 then
				return
			end

			local position = point - ui.plane.AbsolutePosition
			state.sat = math.clamp(position.X / size.X, 0, 1)
			state.val = math.clamp(1 - position.Y / size.Y, 0, 1)
		else
			local size = ui.hue.AbsoluteSize
			if size.Y <= 0 then
				return
			end

			state.hue = math.clamp((point.Y - ui.hue.AbsolutePosition.Y) / size.Y, 0, 1)
		end

		state.keypoints[state.selected].color = Color3.fromHSV(state.hue, state.sat, state.val)
		dragMoved = true
		render()
	end

	function ui.onDragMove(input: InputObject)
		if input.UserInputType ~= Enum.UserInputType.MouseMovement then
			return
		end

		if pickerDrag ~= nil then
			ui.applyPicker(input)
			return
		end

		if dragIndex == nil then
			return
		end

		local size = ui.surface.AbsoluteSize
		if size.X <= 0 then
			return
		end

		local position = surfaceLocalPosition(input)
		local time = math.clamp(position.X / size.X, 0, 1)

		dragMoved = true
		dragTo(dragIndex, time)
	end

	function ui.onDragEnd(input: InputObject)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			ui.endDrag()
		end
	end

	local root = Instance.new("Frame")
	root.Size = UDim2.fromScale(1, 1)
	root.BackgroundColor3 = color(Enum.StudioStyleGuideColor.MainBackground)
	root.BorderSizePixel = 0
	root.Active = true
	root.Parent = widget
	ui.root = root

	local title = makeLabel(state.title, false)
	title.Font = Enum.Font.SourceSansBold
	title.Position = UDim2.fromOffset(PADDING, PADDING)
	title.Size = UDim2.new(1, -PADDING * 2, 0, TITLE_HEIGHT)
	title.Parent = root

	local bottomStack = PADDING + HINT_HEIGHT + 4 + ROW_HEIGHT + PADDING

	-- Where the picker starts. A lone colour has no keypoints to lay along
	-- anything, so nothing stands between the title and the square.
	local pickerTop = SURFACE_TOP

	if isSequenceKind() then
		-- A colour sequence is a gradient with its keypoints on a strip below it.
		local surface = Instance.new("Frame")
		surface.Position = UDim2.fromOffset(PADDING, SURFACE_TOP)
		surface.Size = UDim2.new(1, -PADDING * 2, 0, GRADIENT_HEIGHT)
		surface.BorderColor3 = color(Enum.StudioStyleGuideColor.Border)
		-- A UIGradient multiplies the frame's own colour rather than replacing
		-- it, so anything it is laid over has to be white or the whole ramp
		-- comes out dimmed by whatever the theme painted underneath.
		surface.BackgroundColor3 = Color3.new(1, 1, 1)
		surface.Parent = root
		ui.surface = surface

		local gradient = Instance.new("UIGradient")
		gradient.Parent = surface
		ui.gradient = gradient

		local strip = Instance.new("Frame")
		strip.Position = UDim2.fromOffset(PADDING, SURFACE_TOP + GRADIENT_HEIGHT)
		strip.Size = UDim2.new(1, -PADDING * 2, 0, STRIP_HEIGHT)
		strip.BackgroundTransparency = 1
		strip.Parent = root
		ui.markers = strip
		ui.markerButtons = {}

		pickerTop = SURFACE_TOP + GRADIENT_HEIGHT + STRIP_HEIGHT + PADDING
	end

	buildPicker(root, pickerTop, bottomStack)

	local fields = Instance.new("Frame")
	fields.Position = UDim2.new(0, PADDING, 1, -(PADDING + HINT_HEIGHT + 4 + ROW_HEIGHT))
	fields.Size = UDim2.new(1, -PADDING * 2, 0, ROW_HEIGHT)
	fields.BackgroundTransparency = 1
	fields.Parent = root

	-- The row is filled left to right rather than at written-out offsets, because
	-- a colour sequence has a time and a colour, and a lone colour has only the
	-- colour. Each piece takes the width it needs from where the last one ended.
	local fieldLeft = 0

	local function placeLabel(text: string, width: number)
		local label = makeLabel(text, true)
		label.Position = UDim2.fromOffset(fieldLeft, 0)
		label.Size = UDim2.fromOffset(width, ROW_HEIGHT)
		label.Parent = fields
		fieldLeft += width + LABEL_GAP
	end

	local function placeBox(width: number): TextBox
		local box = makeTextBox(width, fieldLeft)
		box.Parent = fields
		fieldLeft += width + FIELD_GAP
		return box
	end

	if isSequenceKind() then
		placeLabel("Time", 30)
		ui.timeBox = placeBox(48)
	end

	placeLabel("Color", 34)
	ui.valueBox = placeBox(72)

	local swatch = Instance.new("Frame")
	swatch.Position = UDim2.fromOffset(fieldLeft, 2)
	swatch.Size = UDim2.fromOffset(ROW_HEIGHT - 4, ROW_HEIGHT - 4)
	swatch.BorderColor3 = color(Enum.StudioStyleGuideColor.Border)
	swatch.Parent = fields
	ui.swatch = swatch

	if isSequenceKind() then
		ui.removeButton = makeButton("Remove", REMOVE_WIDTH)
		ui.removeButton.AnchorPoint = Vector2.new(1, 0)
		ui.removeButton.Position = UDim2.new(1, 0, 0, 2)
		ui.removeButton.Parent = fields
	end

	local hintText = if isSequenceKind()
		then "Click the gradient to add a keypoint, right-click one to remove it."
		else "Drag the square and the hue bar, or type a hex colour."

	local hint = makeLabel(hintText, true)
	hint.Position = UDim2.new(0, PADDING, 1, -(PADDING + HINT_HEIGHT))
	hint.Size = UDim2.new(1, -PADDING * 2, 0, HINT_HEIGHT)
	hint.Parent = root

	if isSequenceKind() then
		ui.timeBox.FocusLost:Connect(function()
			local time = tonumber(ui.timeBox.Text)
			if time ~= nil then
				dragTo(state.selected, math.clamp(time, 0, 1))
				commit()
			else
				render()
			end
		end)

		ui.removeButton.Activated:Connect(function()
			removeKeypoint(state.selected)
		end)
	end

	ui.valueBox.FocusLost:Connect(function()
		local parsed = fromHex(ui.valueBox.Text)
		if parsed ~= nil then
			state.keypoints[state.selected].color = parsed
			commit()
			return
		end

		render()
	end)

	if isSequenceKind() then
		-- Clicking anywhere on the surface that is not a keypoint adds one.
		-- Keypoints are buttons and take the click first, setting dragIndex on
		-- the way, which is what keeps a grab from also inserting a point
		-- underneath itself.
		ui.surface.InputBegan:Connect(function(input)
			if input.UserInputType ~= Enum.UserInputType.MouseButton1 or dragIndex ~= nil then
				return
			end

			local position = surfaceLocalPosition(input)
			local size = ui.surface.AbsoluteSize
			if size.X <= 0 or size.Y <= 0 then
				return
			end

			addKeypoint(position.X / size.X)
		end)

		-- A resize re-runs the render so the strip and its markers are laid out
		-- against the surface's new size.
		ui.surface:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
			if state ~= nil then
				render()
			end
		end)
	end

	-- Tracked on the root rather than the surface so a drag that wanders off the
	-- plot keeps working until the mouse comes back or is released. Keypoint
	-- buttons sink input, so they carry the same two handlers (see createMarker)
	-- and the drag survives passing over them.
	root.InputChanged:Connect(ui.onDragMove)
	root.InputEnded:Connect(ui.onDragEnd)
end

-- A marker always stands for the keypoint at its own index. Keypoints never
-- reorder while one is being dragged -- the drag is clamped between its
-- neighbours -- so that binding holds for as long as the button lives.
local function createMarker(index: number): TextButton
	local marker = Instance.new("TextButton")
	marker.AnchorPoint = Vector2.new(0.5, 0.5)
	marker.Size = UDim2.fromOffset(MARKER_SIZE, MARKER_SIZE)
	marker.Text = ""
	marker.AutoButtonColor = false
	marker.ZIndex = 3

	marker.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			dragIndex = index
			dragMoved = false
			selectKeypoint(index)
		elseif input.UserInputType == Enum.UserInputType.MouseButton2 then
			removeKeypoint(index)
		end
	end)

	marker.InputChanged:Connect(function(input)
		ui.onDragMove(input)
	end)

	marker.InputEnded:Connect(function(input)
		ui.onDragEnd(input)
	end)

	marker.Parent = ui.markers
	return marker
end

local function renderMarkers()
	local keypoints = state.keypoints
	local markers = ui.markerButtons

	-- Reused rather than rebuilt: destroying the button under the cursor part
	-- way through a drag takes its input connections with it, and the release
	-- that should end the drag is then never delivered anywhere.
	while #markers > #keypoints do
		markers[#markers]:Destroy()
		markers[#markers] = nil
	end

	for index, keypoint in keypoints do
		local marker = markers[index]
		if marker == nil then
			marker = createMarker(index)
			markers[index] = marker
		end

		marker.Position = UDim2.fromScale(keypoint.time, 0.5)
		marker.BackgroundColor3 = keypoint.color

		local isSelected = index == state.selected
		marker.BorderSizePixel = if isSelected then 2 else 1
		marker.BorderColor3 =
			color(if isSelected then Enum.StudioStyleGuideColor.BrightText else Enum.StudioStyleGuideColor.Border)
	end
end

render = function()
	if state == nil or ui == nil then
		return
	end

	state.selected = math.clamp(state.selected, 1, #state.keypoints)
	local keypoint = state.keypoints[state.selected]

	syncPicker()

	if isSequenceKind() then
		ui.gradient.Color = buildValue()
	end

	ui.swatch.BackgroundColor3 = keypoint.color
	ui.valueBox.Text = "#" .. toHex(keypoint.color)

	local pureHue = Color3.fromHSV(state.hue, 1, 1)

	ui.plane.BackgroundColor3 = pureHue
	ui.planeCursor.Position = UDim2.fromScale(state.sat, 1 - state.val)
	--the colour in hand, so the cursor reads as the swatch it is standing on
	ui.planeCursorFill.BackgroundColor3 = keypoint.color

	ui.hueCursor.Position = UDim2.fromScale(0.5, state.hue)
	--the hue alone, which is what this bar picks rather than the whole colour
	ui.hueCursorFill.BackgroundColor3 = pureHue

	--the rest of the window is the keypoints and what can be done to them, none
	--of which a lone colour has
	if not isSequenceKind() then
		return
	end

	ui.timeBox.Text = string.format("%g", keypoint.time)

	-- The end keypoints hold the sequence's 0 and 1, so their times are not
	-- editable and they cannot be removed.
	local isEnd = state.selected == 1 or state.selected == #state.keypoints
	ui.timeBox.TextEditable = not isEnd
	ui.timeBox.TextColor3 =
		color(if isEnd then Enum.StudioStyleGuideColor.DimmedText else Enum.StudioStyleGuideColor.MainText)

	local removable = not isEnd and #state.keypoints > MIN_KEYPOINTS
	ui.removeButton.Active = removable
	ui.removeButton.AutoButtonColor = removable
	ui.removeButton.TextColor3 =
		color(Enum.StudioStyleGuideColor.ButtonText, if removable then nil else Enum.StudioStyleGuideModifier.Disabled)

	renderMarkers()
end

-- Number sequences ----------------------------------------------------------
--
-- Drawn from VFXSequenceModel. One detector on the plot hit-tests keypoints and
-- envelope handles, so a redraw in the middle of a drag cannot drop the release.
-- The gutter handles scale the curve and are not on that list: they sit beside
-- the plot, where they cannot cover a keypoint.

local NUMBER_GAP = 4
local NUMBER_ROW = 18
local NUMBER_HINT_HEIGHT = 28
local NUMBER_REMOVE_WIDTH = 60
local NUMBER_MARKER = 10
local ENVELOPE_HANDLE_WIDTH = 5
local ENVELOPE_HANDLE_MIN_LENGTH = 12
local ENVELOPE_HANDLE_CLEARANCE = NUMBER_MARKER // 2 + 4
local ENVELOPE_FADE = 0.55
local SCALE_GUTTER_WIDTH = 14
local GRID = 20
local SCALE_HANDLE_HEIGHT = 8
local GUTTER_GAP = 8
local SIDE_PAD = 10
local FILL_STEP = 2
local FIELD_WIDTH = 56
local NUMBER_HINT = "Click the plot to add a keypoint, right-click one to remove it (or reset an end keypoint to its default). "
	.. "Drag the gutter handles to scale; hold Shift to scale from the midpoint. Scroll to zoom, middle-drag to pan."

local numberUi = nil
local numberUnsub = nil
local session = {
	model = nil,
	surface = nil,
	targets = {},
	cleanups = {},
	gesture = { moved = false, kind = nil :: string?, index = 0 },
	pan = { active = false, startY = 0, startMin = 0, startMax = 0 },
}

local renderNumber

local function track(cleanup: () -> ())
	table.insert(session.cleanups, cleanup)
end

local function destroyNumberUi()
	--Drop the references before destroying the frames. Destroying the root fires
	--AbsoluteSize, and a render that still pointed at the old frames would run
	--against instances that were already going away.
	local root = if numberUi ~= nil then numberUi.root else nil
	for _, cleanup in session.cleanups do
		cleanup()
	end
	table.clear(session.cleanups)
	session.surface = nil
	table.clear(session.targets)
	numberUi = nil
	if root ~= nil then
		root:Destroy()
	end
end

local function closeNumberView()
	session.pan.active = false
	if numberUnsub ~= nil then
		numberUnsub()
		numberUnsub = nil
	end
	session.model = nil
	session.gesture.kind = nil
	destroyNumberUi()
end

local function closeColorView()
	dragIndex = nil
	pickerDrag = nil
	dragMoved = false
	state = nil
	if ui ~= nil and ui.root ~= nil then
		ui.root:Destroy()
	end
	ui = nil
end

--Where a screen point lands on the plot, as 0-1 across and up it. Not clamped,
--so a drag carried past an edge can be held to it by the caller.
local function plotPoint(x: number, y: number): (number?, number?)
	local surface = session.surface
	if surface == nil then
		return nil, nil
	end
	local extent = surface.AbsoluteSize
	if extent.X <= 0 or extent.Y <= 0 then
		return nil, nil
	end
	local origin = surface.AbsolutePosition
	return (x - origin.X) / extent.X, 1 - (y - origin.Y) / extent.Y
end

local function findHit(mouseX: number, mouseY: number)
	local surface = session.surface
	if surface == nil then
		return nil
	end
	local point = Vector2.new(mouseX, mouseY) - surface.AbsolutePosition
	local best = nil
	for _, target in session.targets do
		local rect = target.rect
		if point.X >= rect.Min.X and point.X <= rect.Max.X and point.Y >= rect.Min.Y and point.Y <= rect.Max.Y then
			if best == nil or target.priority > best.priority then
				best = target
			end
		end
	end
	return best
end

local function showText(box: TextBox, value: number)
	if not box:IsFocused() then
		box.Text = NumberMath.format(value)
	end
end

--A label and a number box. Drag the hotspot on the box's left edge to scrub,
--or click the rest of the box to type. `commitOnScrubEnd` writes the sequence
--when a scrub finishes; the range fields leave it false, because the range is
--only the view.
local function makeScrubField(
	parent: Instance,
	layoutOrder: number,
	labelText: string,
	getValue: () -> number,
	getStep: () -> number,
	onCommit: (number) -> (),
	onScrub: (number) -> (),
	commitOnScrubEnd: boolean
): (TextBox, Frame, Frame)
	local holder = Instance.new("Frame")
	holder.AutomaticSize = Enum.AutomaticSize.X
	holder.BackgroundTransparency = 1
	holder.BorderSizePixel = 0
	holder.LayoutOrder = layoutOrder
	holder.Size = UDim2.fromOffset(0, NUMBER_ROW)
	holder.Parent = parent

	local layout = Instance.new("UIListLayout")
	layout.FillDirection = Enum.FillDirection.Horizontal
	layout.Padding = UDim.new(0, 2)
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.VerticalAlignment = Enum.VerticalAlignment.Center
	layout.Parent = holder

	local label = Instance.new("TextLabel")
	label.AutomaticSize = Enum.AutomaticSize.X
	label.BackgroundTransparency = 1
	label.BorderSizePixel = 0
	label.Font = Enum.Font.SourceSans
	label.LayoutOrder = 1
	label.Size = UDim2.fromOffset(0, NUMBER_ROW)
	label.Text = labelText
	label.TextColor3 = color(Enum.StudioStyleGuideColor.DimmedText)
	label.TextSize = 14
	label.Parent = holder

	local field = Instance.new("Frame")
	field.BackgroundColor3 = color(Enum.StudioStyleGuideColor.InputFieldBackground)
	field.BorderColor3 = color(Enum.StudioStyleGuideColor.InputFieldBorder)
	field.BorderSizePixel = 1
	field.LayoutOrder = 2
	field.Size = UDim2.fromOffset(FIELD_WIDTH, NUMBER_ROW)
	field.Parent = holder

	local box = Instance.new("TextBox")
	box.BackgroundTransparency = 1
	box.BorderSizePixel = 0
	box.ClearTextOnFocus = false
	box.Font = Enum.Font.SourceSans
	box.Size = UDim2.fromScale(1, 1)
	box.Text = "0"
	box.TextColor3 = color(Enum.StudioStyleGuideColor.MainText)
	box.TextSize = 14
	box.TextXAlignment = Enum.TextXAlignment.Right
	box.Parent = field

	local padding = Instance.new("UIPadding")
	padding.PaddingLeft = UDim.new(0, 10)
	padding.PaddingRight = UDim.new(0, 4)
	padding.Parent = box

	local hotspot = Instance.new("Frame")
	hotspot.Active = true
	hotspot.AnchorPoint = Vector2.new(0.5, 0.5)
	hotspot.BackgroundTransparency = 1
	hotspot.BorderSizePixel = 0
	hotspot.Position = UDim2.new(0, 4, 0.5, 0)
	hotspot.Size = UDim2.new(0, 8, 1, 0)
	hotspot.ZIndex = 5
	hotspot.Parent = field

	local mark = Instance.new("Frame")
	mark.Name = "Mark"
	mark.BackgroundColor3 = color(Enum.StudioStyleGuideColor.DialogMainButton)
	mark.BackgroundTransparency = 0.55
	mark.BorderSizePixel = 0
	mark.Size = UDim2.fromScale(1, 1)
	mark.Visible = false
	mark.Parent = hotspot

	hotspot.MouseEnter:Connect(function()
		mark.Visible = hotspot.Active
	end)
	hotspot.MouseLeave:Connect(function()
		mark.Visible = false
	end)

	local gesture = { start = 0, step = 1, last = 0, moved = false }
	track(Scrub.attach(hotspot, {
		plugin = hostPlugin,
		onStart = function()
			gesture.moved = false
			if not hotspot.Active or session.model == nil then
				return
			end
			local current = getValue()
			gesture.start = current
			gesture.step = getStep()
			gesture.last = current
		end,
		onMove = function(mouseX, _mouseY, startX)
			if not hotspot.Active or session.model == nil then
				return
			end
			local nextValue = NumberMath.thousandths(gesture.start + Scrub.scrubSteps(startX, mouseX) * gesture.step)
			if nextValue ~= gesture.last then
				gesture.last = nextValue
				gesture.moved = true
				onScrub(nextValue)
			end
		end,
		onEnd = function()
			if gesture.moved and commitOnScrubEnd and hotspot.Active and session.model ~= nil then
				session.model:commit()
			end
			gesture.moved = false
		end,
	}))

	box.FocusLost:Connect(function()
		local parsed = tonumber(box.Text)
		if parsed ~= nil and session.model ~= nil then
			local rounded = NumberMath.thousandths(parsed)
			if rounded ~= NumberMath.thousandths(getValue()) then
				onCommit(rounded)
			end
		end
		if session.model ~= nil then
			renderNumber()
		end
	end)

	return box, hotspot, mark
end

local function buildNumberUi()
	local root = Instance.new("Frame")
	root.Name = "NumberSequence"
	root.Active = true
	root.BackgroundColor3 = color(Enum.StudioStyleGuideColor.MainBackground)
	root.BorderSizePixel = 0
	root.Size = UDim2.fromScale(1, 1)
	root.Parent = widget

	local padding = Instance.new("UIPadding")
	padding.PaddingTop = UDim.new(0, NUMBER_GAP)
	padding.PaddingBottom = UDim.new(0, NUMBER_GAP)
	padding.PaddingLeft = UDim.new(0, SIDE_PAD)
	padding.PaddingRight = UDim.new(0, SIDE_PAD)
	padding.Parent = root

	local range = Instance.new("Frame")
	range.BackgroundTransparency = 1
	range.BorderSizePixel = 0
	range.Size = UDim2.new(1, 0, 0, NUMBER_ROW)
	range.Parent = root

	local rangeLayout = Instance.new("UIListLayout")
	rangeLayout.FillDirection = Enum.FillDirection.Horizontal
	rangeLayout.HorizontalAlignment = Enum.HorizontalAlignment.Right
	rangeLayout.Padding = UDim.new(0, 6)
	rangeLayout.SortOrder = Enum.SortOrder.LayoutOrder
	rangeLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	rangeLayout.Parent = range

	local plot = Instance.new("Frame")
	plot.BackgroundTransparency = 1
	plot.BorderSizePixel = 0
	plot.Position = UDim2.fromOffset(0, NUMBER_ROW + NUMBER_GAP)
	plot.Size = UDim2.new(1, 0, 1, -(NUMBER_ROW + NUMBER_GAP) * 2 - NUMBER_HINT_HEIGHT)
	plot.Parent = root

	local gutter = Instance.new("Frame")
	gutter.Active = false
	gutter.BackgroundTransparency = 1
	gutter.BorderSizePixel = 0
	gutter.Size = UDim2.new(0, SCALE_GUTTER_WIDTH, 1, 0)
	gutter.Parent = plot

	local surface = Instance.new("Frame")
	surface.Active = true
	surface.BackgroundColor3 = color(Enum.StudioStyleGuideColor.InputFieldBackground)
	surface.BorderSizePixel = 0
	surface.ClipsDescendants = false
	surface.Position = UDim2.fromOffset(SCALE_GUTTER_WIDTH + GUTTER_GAP, 0)
	surface.Size = UDim2.new(1, -(SCALE_GUTTER_WIDTH + GUTTER_GAP * 2), 1, 0)
	surface.Parent = plot
	session.surface = surface

	local drawing = Instance.new("Frame")
	drawing.Active = false
	drawing.BackgroundTransparency = 1
	drawing.BorderSizePixel = 0
	drawing.Size = UDim2.fromScale(1, 1)
	drawing.ZIndex = 1
	drawing.Parent = surface

	local function scaleHandle(isTop: boolean): Frame
		local handle = Instance.new("Frame")
		handle.Name = if isTop then "ScaleTop" else "ScaleBottom"
		handle.Active = true
		handle.AnchorPoint = Vector2.new(0.5, 0.5)
		handle.BackgroundColor3 = color(Enum.StudioStyleGuideColor.DialogMainButton)
		handle.BorderSizePixel = 0
		handle.Size = UDim2.new(1, 0, 0, SCALE_HANDLE_HEIGHT)
		handle.ZIndex = 4
		handle.Parent = gutter

		local moved = false
		local snapshot = nil
		track(Scrub.attach(handle, {
			plugin = hostPlugin,
			onStart = function()
				moved = false
				snapshot = nil
				if session.model == nil then
					return
				end
				snapshot = session.model:beginScale(isTop, Scrub.isShiftHeld())
			end,
			onMove = function(mouseX, mouseY)
				if snapshot == nil or session.model == nil then
					return
				end
				moved = true
				local _, alpha = plotPoint(mouseX, mouseY)
				if alpha ~= nil then
					session.model:applyScale(snapshot, session.model:alphaToValue(alpha))
				end
			end,
			onEnd = function()
				local didMove = moved
				snapshot = nil
				moved = false
				if session.model ~= nil then
					session.model:finishScale(didMove)
				end
			end,
		}))

		return handle
	end

	local fields = Instance.new("Frame")
	fields.AnchorPoint = Vector2.new(0, 1)
	fields.BackgroundTransparency = 1
	fields.BorderSizePixel = 0
	fields.Position = UDim2.new(0, 0, 1, -NUMBER_HINT_HEIGHT)
	fields.Size = UDim2.new(1, 0, 0, NUMBER_ROW)
	fields.Parent = root

	local keypointRow = Instance.new("Frame")
	keypointRow.BackgroundTransparency = 1
	keypointRow.BorderSizePixel = 0
	keypointRow.ClipsDescendants = true
	keypointRow.Size = UDim2.new(1, -(NUMBER_REMOVE_WIDTH + NUMBER_GAP), 1, 0)
	keypointRow.Parent = fields

	local rowLayout = Instance.new("UIListLayout")
	rowLayout.FillDirection = Enum.FillDirection.Horizontal
	rowLayout.Padding = UDim.new(0, 6)
	rowLayout.SortOrder = Enum.SortOrder.LayoutOrder
	rowLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	rowLayout.Parent = keypointRow

	local function step()
		return if session.model ~= nil then session.model:step() else 1
	end

	local minBox = makeScrubField(range, 1, "Min", function()
		return session.model.rangeMin
	end, step, function(value)
		session.model:setRange(value, session.model.rangeMax)
	end, function(value)
		session.model:scrubRangeMin(value)
	end, false)

	local maxBox = makeScrubField(range, 2, "Max", function()
		return session.model.rangeMax
	end, step, function(value)
		session.model:setRange(session.model.rangeMin, value)
	end, function(value)
		session.model:scrubRangeMax(value)
	end, false)

	local timeBox, timeHotspot, timeMark = makeScrubField(keypointRow, 1, "Time", function()
		return session.model:selectedKeypoint().time
	end, function()
		return SequenceModel.TIME_STEP
	end, function(value)
		session.model:setTime(value, true)
	end, function(value)
		session.model:setTime(value, false)
	end, true)

	local valueBox = makeScrubField(keypointRow, 2, "Value", function()
		return session.model:selectedKeypoint().value
	end, step, function(value)
		session.model:setValue(value, true)
	end, function(value)
		session.model:setValue(value, false)
	end, true)

	local envelopeBox = makeScrubField(keypointRow, 3, "Env", function()
		return session.model:selectedKeypoint().envelope
	end, step, function(value)
		session.model:setEnvelope(value, true)
	end, function(value)
		session.model:setEnvelope(value, false)
	end, true)

	local removeButton = Instance.new("TextButton")
	removeButton.AnchorPoint = Vector2.new(1, 0)
	removeButton.AutoButtonColor = true
	removeButton.BackgroundColor3 = color(Enum.StudioStyleGuideColor.Button)
	removeButton.BorderSizePixel = 0
	removeButton.Font = Enum.Font.SourceSans
	removeButton.Position = UDim2.fromScale(1, 0)
	removeButton.Size = UDim2.fromOffset(NUMBER_REMOVE_WIDTH, NUMBER_ROW)
	removeButton.Text = "Remove"
	removeButton.TextColor3 = color(Enum.StudioStyleGuideColor.ButtonText)
	removeButton.TextSize = 14
	removeButton.Parent = fields
	removeButton.Activated:Connect(function()
		if session.model ~= nil then
			session.model:removeKeypoint(session.model.selected)
		end
	end)

	local hint = Instance.new("TextLabel")
	hint.AnchorPoint = Vector2.new(0, 1)
	hint.BackgroundTransparency = 1
	hint.Font = Enum.Font.SourceSans
	hint.Position = UDim2.fromScale(0, 1)
	hint.Size = UDim2.new(1, 0, 0, NUMBER_HINT_HEIGHT)
	hint.Text = NUMBER_HINT
	hint.TextColor3 = color(Enum.StudioStyleGuideColor.DimmedText)
	hint.TextSize = 12
	hint.TextWrapped = true
	hint.TextXAlignment = Enum.TextXAlignment.Left
	hint.TextYAlignment = Enum.TextYAlignment.Top
	hint.Parent = root

	local function onPointerChanged(input: InputObject)
		Scrub.report(input)
		local pan = session.pan
		local plotSurface = session.surface
		if not pan.active or plotSurface == nil or session.model == nil then
			return
		end
		if input.UserInputType ~= Enum.UserInputType.MouseMovement then
			return
		end
		local height = plotSurface.AbsoluteSize.Y
		if height > 0 then
			session.model:pan(pan.startMin, pan.startMax, (input.Position.Y - pan.startY) / height)
		end
	end

	local function beginPan(input: InputObject)
		Scrub.report(input)
		if input.UserInputType == Enum.UserInputType.MouseButton3 and session.model ~= nil then
			session.pan = {
				active = true,
				startY = input.Position.Y,
				startMin = session.model.rangeMin,
				startMax = session.model.rangeMax,
			}
		end
	end

	local function endPan(input: InputObject)
		Scrub.report(input)
		if input.UserInputType == Enum.UserInputType.MouseButton3 then
			session.pan.active = false
		end
	end

	root.InputBegan:Connect(beginPan)
	root.InputChanged:Connect(onPointerChanged)
	root.InputEnded:Connect(endPan)

	surface.InputBegan:Connect(function(input)
		beginPan(input)
		if input.UserInputType ~= Enum.UserInputType.MouseButton2 or session.model == nil then
			return
		end
		local point = Vector2.new(input.Position.X, input.Position.Y) - surface.AbsolutePosition
		for _, target in session.targets do
			if target.kind == "keypoint" then
				local rect = target.rect
				if point.X >= rect.Min.X and point.X <= rect.Max.X and point.Y >= rect.Min.Y and point.Y <= rect.Max.Y then
					if session.model:canRemove(target.index) then
						session.model:removeKeypoint(target.index)
					else
						session.model:resetKeypoint(target.index)
					end
					return
				end
			end
		end
	end)
	surface.InputChanged:Connect(function(input)
		onPointerChanged(input)
		if input.UserInputType == Enum.UserInputType.MouseWheel and session.model ~= nil then
			local _, alpha = plotPoint(input.Position.X, input.Position.Y)
			if alpha ~= nil then
				session.model:zoom(math.clamp(alpha, 0, 1), input.Position.Z > 0)
			end
		end
	end)
	surface.InputEnded:Connect(function(input)
		endPan(input)
	end)
	surface:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
		if session.model ~= nil then
			renderNumber()
		end
	end)

	track(Scrub.attach(surface, {
		plugin = hostPlugin,
		cursor = "",
		onStart = function(mouseX, mouseY)
			local gesture = session.gesture
			gesture.moved = false
			gesture.kind = nil
			if session.model == nil then
				return
			end
			local hit = findHit(mouseX, mouseY)
			if hit ~= nil then
				gesture.kind = hit.kind
				gesture.index = hit.index
				if hit.kind == "keypoint" then
					session.model:selectKeypoint(hit.index)
				end
			else
				local time, alpha = plotPoint(mouseX, mouseY)
				if time ~= nil and alpha ~= nil then
					session.model:addKeypoint(time, session.model:alphaToValue(alpha))
				end
			end
		end,
		onMove = function(mouseX, mouseY)
			local gesture = session.gesture
			local model = session.model
			if gesture.kind == nil or model == nil then
				return
			end
			local time, alpha = plotPoint(mouseX, mouseY)
			if time == nil or alpha == nil then
				return
			end
			gesture.moved = true
			if gesture.kind == "keypoint" then
				model:dragTo(gesture.index, math.clamp(time, 0, 1), model:alphaToValue(math.clamp(alpha, 0, 1)))
			elseif gesture.kind == "envelope" then
				model:dragEnvelopeTo(gesture.index, model:alphaToValue(math.clamp(alpha, 0, 1)))
			end
		end,
		onEnd = function()
			local gesture = session.gesture
			if session.model ~= nil and (gesture.kind == "keypoint" or gesture.kind == "envelope") then
				session.model:finishDrag(gesture.moved)
			end
			gesture.kind = nil
			gesture.moved = false
		end,
	}))

	numberUi = {
		root = root,
		drawing = drawing,
		scaleTop = scaleHandle(true),
		scaleBottom = scaleHandle(false),
		timeBox = timeBox,
		timeHotspot = timeHotspot,
		timeMark = timeMark,
		valueBox = valueBox,
		envelopeBox = envelopeBox,
		minBox = minBox,
		maxBox = maxBox,
		removeButton = removeButton,
	}
end

local function drawLine(parent: Instance, x1: number, y1: number, x2: number, y2: number, thickness: number, transparency: number, zIndex: number)
	local dx, dy = x2 - x1, y2 - y1
	local segment = Instance.new("Frame")
	segment.Active = false
	segment.AnchorPoint = Vector2.new(0.5, 0.5)
	segment.BackgroundColor3 = color(Enum.StudioStyleGuideColor.DialogMainButton)
	segment.BackgroundTransparency = transparency
	segment.BorderSizePixel = 0
	segment.Position = UDim2.fromOffset((x1 + x2) * 0.5, (y1 + y2) * 0.5)
	segment.Rotation = math.deg(math.atan2(dy, dx))
	segment.Size = UDim2.fromOffset(math.max(math.sqrt(dx * dx + dy * dy), 1), thickness)
	segment.ZIndex = zIndex
	segment.Parent = parent
end

renderNumber = function()
	local model = session.model
	if model == nil or numberUi == nil then
		return
	end

	local keypoint = model:selectedKeypoint()
	local timeEditable = not model:isEnd(model.selected)
	numberUi.timeBox.TextEditable = timeEditable
	numberUi.timeHotspot.Active = timeEditable
	numberUi.timeBox.TextColor3 =
		color(if timeEditable then Enum.StudioStyleGuideColor.MainText else Enum.StudioStyleGuideColor.DimmedText)
	if not timeEditable then
		numberUi.timeMark.Visible = false
	end
	showText(numberUi.timeBox, keypoint.time)
	showText(numberUi.valueBox, keypoint.value)
	showText(numberUi.envelopeBox, keypoint.envelope)
	showText(numberUi.minBox, model.rangeMin)
	showText(numberUi.maxBox, model.rangeMax)

	local removable = model:canRemove(model.selected)
	numberUi.removeButton.Active = removable
	numberUi.removeButton.AutoButtonColor = removable
	numberUi.removeButton.TextColor3 = color(
		Enum.StudioStyleGuideColor.ButtonText,
		if removable then nil else Enum.StudioStyleGuideModifier.Disabled
	)

	local drawing = numberUi.drawing
	for _, child in drawing:GetChildren() do
		child:Destroy()
	end
	table.clear(session.targets)

	local surface = session.surface
	if surface == nil then
		return
	end
	local size = surface.AbsoluteSize
	if size.X <= 0 or size.Y <= 0 then
		numberUi.scaleTop.Visible = false
		numberUi.scaleBottom.Visible = false
		return
	end

	local curveColor = color(Enum.StudioStyleGuideColor.DialogMainButton)
	local function plotY(value: number): number
		return (1 - model:valueToAlpha(value)) * size.Y
	end

	for x = GRID, size.X - 1, GRID do
		local line = Instance.new("Frame")
		line.Active = false
		line.BackgroundColor3 = color(Enum.StudioStyleGuideColor.Border)
		line.BackgroundTransparency = 0.65
		line.BorderSizePixel = 0
		line.Position = UDim2.fromOffset(x, 0)
		line.Size = UDim2.new(0, 1, 1, 0)
		line.Parent = drawing
	end

	local gridStep = model:step()
	if gridStep > 0 then
		local v = math.ceil(model.rangeMin / gridStep) * gridStep
		while v <= model.rangeMax do
			local y = plotY(v)
			if y >= 0 and y <= size.Y then
				local line = Instance.new("Frame")
				line.Active = false
				line.BackgroundColor3 = color(Enum.StudioStyleGuideColor.Border)
				line.BackgroundTransparency = 0.65
				line.BorderSizePixel = 0
				line.Position = UDim2.fromOffset(0, y)
				line.Size = UDim2.new(1, 0, 0, 1)
				line.Parent = drawing
			end
			local nextValue = v + gridStep
			if nextValue <= v then
				break
			end
			v = nextValue
		end
	end

	local zeroY = plotY(0)
	if zeroY >= 0 and zeroY <= size.Y then
		local zero = Instance.new("Frame")
		zero.Active = false
		zero.AnchorPoint = Vector2.new(0, 0.5)
		zero.BackgroundColor3 = color(Enum.StudioStyleGuideColor.DimmedText)
		zero.BackgroundTransparency = 0.4
		zero.BorderSizePixel = 0
		zero.Position = UDim2.fromOffset(0, zeroY)
		zero.Size = UDim2.new(1, 0, 0, 2)
		zero.Parent = drawing
	end

	local keypoints = model.keypoints
	for index = 1, #keypoints - 1 do
		local left, right = keypoints[index], keypoints[index + 1]
		local x1, x2 = left.time * size.X, right.time * size.X

		if left.envelope > 0 or right.envelope > 0 then
			local startX = math.floor(x1)
			local endX = math.floor(x2)
			for x = startX, endX - 1, FILL_STEP do
				local span = x2 - x1
				local alpha = if span > 0 then math.clamp((x - x1) / span, 0, 1) else 0
				local value = left.value + (right.value - left.value) * alpha
				local envelope = left.envelope + (right.envelope - left.envelope) * alpha
				local yTop = plotY(value + envelope)
				local yBot = plotY(value - envelope)
				local column = Instance.new("Frame")
				column.Active = false
				column.BackgroundColor3 = curveColor
				column.BackgroundTransparency = ENVELOPE_FADE
				column.BorderSizePixel = 0
				column.Position = UDim2.fromOffset(x, yTop)
				column.Size = UDim2.fromOffset(FILL_STEP, math.max(yBot - yTop, 1))
				column.ZIndex = 1
				column.Parent = drawing
			end
		end

		drawLine(drawing, x1, plotY(left.value), x2, plotY(right.value), 2, 0, 2)
	end

	local selected = model:selectedKeypoint()
	local selectedIndex = model.selected
	local originX, originY = selected.time * size.X, plotY(selected.value)
	for _, side in { 1, -1 } do
		local near = originY - side * ENVELOPE_HANDLE_CLEARANCE
		local room = if side > 0 then near else size.Y - near
		local handleReach = math.abs(plotY(selected.value + side * selected.envelope) - originY)
		local length = math.clamp(
			math.max(handleReach - ENVELOPE_HANDLE_CLEARANCE, ENVELOPE_HANDLE_MIN_LENGTH),
			0,
			math.max(room, 0)
		)
		if length > 0 then
			local top = if side > 0 then near - length else near
			table.insert(session.targets, {
				rect = Rect.new(
					originX - ENVELOPE_HANDLE_WIDTH / 2,
					top,
					originX + ENVELOPE_HANDLE_WIDTH / 2,
					top + length
				),
				kind = "envelope",
				index = selectedIndex,
				priority = 2,
			})
		end

		local handle = Instance.new("Frame")
		handle.Active = false
		handle.AnchorPoint = Vector2.new(0.5, if side > 0 then 1 else 0)
		handle.BackgroundColor3 = curveColor
		handle.BackgroundTransparency = if selected.envelope > 0 then 0 else ENVELOPE_FADE
		handle.BorderSizePixel = 0
		handle.Position = UDim2.fromOffset(originX, near)
		handle.Size = UDim2.fromOffset(ENVELOPE_HANDLE_WIDTH, length)
		handle.Visible = length > 0
		handle.ZIndex = 3
		handle.Parent = drawing
	end

	local low, high = model:bounds()
	local hasRange = math.abs(high - low) > 1e-6
	local topY, bottomY = plotY(high), plotY(low)
	local function guide(y: number)
		local line = Instance.new("Frame")
		line.Active = false
		line.AnchorPoint = Vector2.new(0, 0.5)
		line.BackgroundColor3 = color(Enum.StudioStyleGuideColor.DimmedText)
		line.BackgroundTransparency = 0.4
		line.BorderSizePixel = 0
		line.Position = UDim2.fromOffset(0, y)
		line.Size = UDim2.new(1, 0, 0, 1)
		line.Visible = hasRange
		line.Parent = drawing
	end
	guide(topY)
	guide(bottomY)

	local scaleVisible = hasRange and math.abs(topY - bottomY) >= 3
	numberUi.scaleTop.Position = UDim2.new(0.5, 0, 0, topY)
	numberUi.scaleBottom.Position = UDim2.new(0.5, 0, 0, bottomY)
	numberUi.scaleTop.Visible = scaleVisible
	numberUi.scaleBottom.Visible = scaleVisible
	numberUi.scaleTop.Active = scaleVisible
	numberUi.scaleBottom.Active = scaleVisible
	numberUi.scaleTop.BackgroundColor3 = curveColor
	numberUi.scaleBottom.BackgroundColor3 = curveColor

	for index, point in keypoints do
		local alpha = model:valueToAlpha(point.value)
		local x, y = point.time * size.X, (1 - alpha) * size.Y
		local half = NUMBER_MARKER / 2 + 1
		table.insert(session.targets, {
			rect = Rect.new(x - half, y - half, x + half, y + half),
			kind = "keypoint",
			index = index,
			priority = 3,
		})

		local marker = Instance.new("Frame")
		marker.Active = false
		marker.AnchorPoint = Vector2.new(0.5, 0.5)
		marker.BackgroundColor3 = curveColor
		marker.BorderSizePixel = 0
		marker.Position = UDim2.fromScale(point.time, 1 - alpha)
		marker.Size = UDim2.fromOffset(NUMBER_MARKER, NUMBER_MARKER)
		marker.ZIndex = 4
		marker.Parent = drawing

		local stroke = Instance.new("UIStroke")
		stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
		stroke.Color = color(
			if index == selectedIndex then Enum.StudioStyleGuideColor.BrightText else Enum.StudioStyleGuideColor.Border
		)
		stroke.Thickness = if index == selectedIndex then 2 else 1
		stroke.Parent = marker
	end
end

local function openNumber(value: NumberSequence?, onCommit: (NumberSequence) -> ())
	if numberUnsub ~= nil then
		numberUnsub()
		numberUnsub = nil
	end
	session.model = SequenceModel.new(value, onCommit)
	numberUnsub = session.model:subscribe(function()
		renderNumber()
	end)
	if numberUi == nil then
		buildNumberUi()
	end
	renderNumber()
end

local function rebuildNumberUi()
	destroyNumberUi()
	buildNumberUi()
	renderNumber()
end

--[[
	Opens the editor on one parameter. `kind` is "numberSequence",
	"colorSequence" or "color", the last being a single Color3 rather than a
	sequence. `onCommit` is called with a rebuilt value of that same type after
	every completed edit; the caller owns how that reaches the instance, so undo
	history stays in one place.
]]
function VFXSequenceEditor.Open(pluginRef: Plugin, title: string, kind: string, value: any, onCommit: (any) -> ())
	hostPlugin = pluginRef
	if widget == nil then
		-- Tall enough that the colour picker gets a usable square underneath the
		-- gradient; the number plot simply grows into the same room.
		local info = DockWidgetPluginGuiInfo.new(Enum.InitialDockState.Float, false, true, 480, 400, 340, 300)
		widget = pluginRef:CreateDockWidgetPluginGui("VFXSequenceEditor", info)
		widget.Name = "VFXSequenceEditor"
		widget.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

		table.insert(
			connections,
			settings().Studio.ThemeChanged:Connect(function()
				if widget == nil or not widget.Enabled then
					return
				end
				if session.model ~= nil then
					rebuildNumberUi()
				elseif state ~= nil then
					build()
					render()
				end
			end)
		)

		-- Backstops for a release the widget's own handlers never see, because it
		-- happened outside the window or over something that swallowed it. A
		-- number drag ends itself through its UIDragDetector; this is the colour
		-- drag, and the middle-button pan.
		table.insert(
			connections,
			UserInputService.InputEnded:Connect(function(input)
				if input.UserInputType == Enum.UserInputType.MouseButton1 and ui ~= nil and state ~= nil then
					ui.endDrag()
				elseif input.UserInputType == Enum.UserInputType.MouseButton3 then
					session.pan.active = false
				end
			end)
		)

		table.insert(
			connections,
			widget.WindowFocusReleased:Connect(function()
				if ui ~= nil and state ~= nil then
					ui.endDrag()
				end
				session.pan.active = false
				Scrub.reset()
			end)
		)
	end

	widget.Title = title

	if kind == "numberSequence" then
		closeColorView()
		openNumber(value, onCommit)
	else
		closeNumberView()
		dragIndex = nil
		pickerDrag = nil

		state = {
			title = title,
			kind = kind,
			keypoints = readKeypoints(kind, value),
			selected = 1,
			commit = onCommit,
			-- White, until the first render reads the selected keypoint's colour.
			hue = 0,
			sat = 0,
			val = 1,
		}

		build()
		render()
	end

	widget.Enabled = true
end

--Let go of the widget and its session-long connections, for when the plugin
--unloads.
function VFXSequenceEditor.Destroy()
	for _, connection in connections do
		connection:Disconnect()
	end
	table.clear(connections)

	closeNumberView()
	state = nil
	ui = nil
	dragIndex = nil
	pickerDrag = nil
	hostPlugin = nil

	if widget ~= nil then
		widget:Destroy()
		widget = nil
	end
end

return VFXSequenceEditor
