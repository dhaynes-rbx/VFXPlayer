--[[
	VFXScrub

	Drag sessions and modifier keys for the number sequence editor.

	The editor is a dock widget, where a Scriptable UIDragDetector keeps the
	pointer for the whole drag, including once it leaves the window. Modifier
	keys are read off the InputObjects the widget does deliver, because
	UserInputService often sees neither the keyboard nor the mouse while a dock
	widget is focused.
]]

local UserInputService = game:GetService("UserInputService")

local RESIZE_CURSOR = "rbxasset://SystemCursors/SizeEW"
--Scrubbing moves one step per this many pixels. Shift slows that to a tenth,
--and Ctrl speeds it up tenfold. Holding both returns to the normal rate.
local PIXELS_PER_STEP = 4

export type DragOptions = {
	plugin: Plugin?,
	--East-west resize by default. Pass "" for no cursor change.
	cursor: string?,
	onStart: ((startX: number, startY: number) -> ())?,
	onMove: ((mouseX: number, mouseY: number, startX: number, startY: number) -> ())?,
	onEnd: (() -> ())?,
}

local VFXScrub = {}

--Widget-side flags, updated by report() and reset().
local widgetShift = false
local widgetCtrl = false

local function isShiftKeyCode(keyCode: Enum.KeyCode): boolean
	return keyCode == Enum.KeyCode.LeftShift or keyCode == Enum.KeyCode.RightShift
end

local function isCtrlKeyCode(keyCode: Enum.KeyCode): boolean
	return keyCode == Enum.KeyCode.LeftControl or keyCode == Enum.KeyCode.RightControl
end

--Feed every InputBegan, InputEnded, and InputChanged from the editor. Mouse
--movement carries modifier state and corrects a key released while the widget
--was not focused.
function VFXScrub.report(input: InputObject)
	local inputType = input.UserInputType

	if inputType == Enum.UserInputType.Keyboard then
		local keyCode = input.KeyCode
		if isShiftKeyCode(keyCode) then
			widgetShift = input.UserInputState ~= Enum.UserInputState.End
		end
		if isCtrlKeyCode(keyCode) then
			widgetCtrl = input.UserInputState ~= Enum.UserInputState.End
		end
	end

	if inputType == Enum.UserInputType.MouseMovement then
		local ok, shift = pcall(function()
			return input:IsModifierKeyDown(Enum.ModifierKey.Shift)
		end)
		if ok then
			widgetShift = shift
		end
		local okCtrl, ctrl = pcall(function()
			return input:IsModifierKeyDown(Enum.ModifierKey.Ctrl)
		end)
		if okCtrl then
			widgetCtrl = ctrl
		end
	end
end

--A shift released while another window had focus must not stay latched.
function VFXScrub.reset()
	widgetShift = false
	widgetCtrl = false
end

function VFXScrub.isShiftHeld(): boolean
	if widgetShift then
		return true
	end
	local ok, down = pcall(function()
		return UserInputService:IsKeyDown(Enum.KeyCode.LeftShift)
			or UserInputService:IsKeyDown(Enum.KeyCode.RightShift)
	end)
	return ok and down
end

function VFXScrub.isCtrlHeld(): boolean
	if widgetCtrl then
		return true
	end
	local ok, down = pcall(function()
		return UserInputService:IsKeyDown(Enum.KeyCode.LeftControl)
			or UserInputService:IsKeyDown(Enum.KeyCode.RightControl)
	end)
	return ok and down
end

--Steps scrubbed since the press, from horizontal mouse travel.
function VFXScrub.scrubSteps(startX: number, mouseX: number): number
	local rate = 1
	if VFXScrub.isShiftHeld() then
		rate *= 0.1
	end
	if VFXScrub.isCtrlHeld() then
		rate *= 10
	end
	return math.round((mouseX - startX) / PIXELS_PER_STEP * rate)
end

--Set the plugin mouse cursor without activating the plugin. Activate(true)
--gives the plugin exclusive mouse access, which steals the pointer from the
--UIDragDetector and prevents DragContinue and DragEnd from ever firing.
local function activatePlugin(plugin: Plugin?, cursorOverride: string?): string
	local previousIcon = ""
	if plugin then
		pcall(function()
			local mouse = plugin:GetMouse()
			previousIcon = mouse.Icon
			local cursor = if cursorOverride ~= nil then cursorOverride else RESIZE_CURSOR
			if cursor ~= "" then
				mouse.Icon = cursor
			end
		end)
	end
	return previousIcon
end

local function deactivatePlugin(plugin: Plugin?, previousIcon: string)
	if plugin then
		pcall(function()
			plugin:GetMouse().Icon = previousIcon
		end)
	end
end

--Parent a Scriptable UIDragDetector to `target`. Returns the function that
--ends a running drag and destroys the detector.
function VFXScrub.attach(target: GuiObject, options: DragOptions): () -> ()
	local active = false
	local start = Vector2.zero
	local previousIcon = ""

	local function endSession()
		if not active then
			return
		end
		active = false
		deactivatePlugin(options.plugin, previousIcon)
		if options.onEnd then
			options.onEnd()
		end
	end

	local detector = Instance.new("UIDragDetector")
	detector.DragStyle = Enum.UIDragDetectorDragStyle.Scriptable
	detector.SelectionModeDragSpeed = UDim2.new()

	detector.DragStart:Connect(function(position: Vector2)
		active = true
		start = position
		previousIcon = activatePlugin(options.plugin, options.cursor)
		if options.onStart then
			options.onStart(position.X, position.Y)
		end
	end)

	detector.DragContinue:Connect(function(position: Vector2)
		if active and options.onMove then
			options.onMove(position.X, position.Y, start.X, start.Y)
		end
	end)

	detector.DragEnd:Connect(endSession)
	detector.Parent = target

	return function()
		endSession()
		detector:Destroy()
	end
end

return VFXScrub
