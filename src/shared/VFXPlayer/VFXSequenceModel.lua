--[[
	VFXSequenceModel

	The NumberSequence the sequence editor is working on, the part of it the
	plot is showing, and every edit that can be made to either. It holds no UI:
	the editor draws from it, calls into it, and redraws when it says it has
	changed.

	Keypoints are held as plain tables while being edited, since the Roblox
	sequence types are immutable and validate on construction -- which is exactly
	what a half-finished drag would fail. A finished edit is rebuilt into a
	NumberSequence and handed to the commit function the editor was opened with,
	one write per completed change, so each drag or typed value is one undo step.

	How tall the plot is in the values it plots is the author's to set, since VFX
	curves run anywhere from a few hundredths to a few hundred. It is framed to
	the curve when the editor opens, widens when a value is typed or scaled past
	an edge of it, and can be set outright, scrolled or panned. Changing it only
	changes what is on screen: nothing is written to the instance and nothing
	lands on the undo stack.

	Ported from SequenceModel in the Studio super plugin. Keep the behaviour in
	step with that file; this one only changes how the number helpers are required.
]]

local NumberMath = require(script.Parent.VFXNumberMath)

local VFXSequenceModel = {}
VFXSequenceModel.__index = VFXSequenceModel

-- Roblox rejects sequences outside these bounds, so the editor never lets the
-- keypoints leave them: at least two keypoints, at most twenty, strictly
-- increasing times pinned to 0 and 1 at the ends.
local MIN_KEYPOINTS = 2
local MAX_KEYPOINTS = 20
local MIN_GAP = 0.005
--How much of the plot's own height is added beyond a value typed past an edge of
--it, so that what has just been given that value ends up inside the plot rather
--than sitting on its border.
local RANGE_EPSILON = 0.05
--The span given to a curve that has no range of its own -- every keypoint at the
--same value -- since a plot of no height can be neither read nor dragged in.
local FLAT_RANGE_SPAN = 1
--and the floor under a range typed in by hand, for the same reason
local RANGE_FLOOR = 1e-4
--How much one notch of the scroll wheel narrows the plot.
local ZOOM_FACTOR = 0.85

--Time always runs from 0 to 1, so its scrub step does not follow the plot's height.
VFXSequenceModel.TIME_STEP = 0.01

export type Keypoint = {
	time: number,
	value: number,
	envelope: number,
}

--What a scale drag scales from: every keypoint as it was when the drag began,
--so the factor is applied to the original curve rather than accumulated.
export type ScaleSnapshot = {
	pivot: number,
	edgeValue: number,
	keypoints: { { value: number, envelope: number } },
}

local function readKeypoints(value: NumberSequence?): { Keypoint }
	local keypoints = {}

	if value ~= nil then
		for _, keypoint in value.Keypoints do
			--the envelope comes along whether or not it is being edited, so that
			--a curve authored with one does not lose it to an unrelated edit
			table.insert(keypoints, { time = keypoint.Time, value = keypoint.Value, envelope = keypoint.Envelope })
		end
	end

	if #keypoints < MIN_KEYPOINTS then
		keypoints = { { time = 0, value = 1, envelope = 0 }, { time = 1, value = 0, envelope = 0 } }
	end

	return keypoints
end

-- The lowest and highest values the keypoints actually reach, envelopes and all,
-- without any framing or padding. Returns nothing usable for an empty list.
local function reach(keypoints: { Keypoint }): (number, number)
	local low, high = math.huge, -math.huge
	for _, keypoint in keypoints do
		low = math.min(low, keypoint.value - keypoint.envelope)
		high = math.max(high, keypoint.value + keypoint.envelope)
	end
	return low, high
end

-- What the plot is framed to when it opens. VFX curves are routinely well above
-- 1 -- a Size sequence is in studs -- and just as often well under it, so a fixed
-- 0 to 1 box would show one squeezed into a sliver and clip the other off the top.
local function framedRange(keypoints: { Keypoint }): (number, number)
	local low, high = reach(keypoints)

	if low > high then
		return 0, FLAT_RANGE_SPAN
	end

	local middle = (low + high) / 2

	-- Only a curve that is genuinely flat is padded, and flatness is judged
	-- against the size of the numbers involved rather than against 1: a curve
	-- running 0.02 to 0.11 has a real shape, and padding it out to a unit span
	-- would squash that shape into the bottom tenth of the plot.
	if high - low > math.max(RANGE_FLOOR, math.abs(middle) * RANGE_FLOOR) then
		return low, high
	end

	-- A flat curve is given a range sized to the value it holds, so that dragging
	-- it moves it by an amount worth something: a flat 240 wants a plot hundreds
	-- tall, not the unit plot that suits a flat 1.
	local span = math.max(FLAT_RANGE_SPAN, math.abs(middle) * 2)
	local padded = middle - span / 2

	-- A curve which never goes negative is not framed as though it might: a flat
	-- zero reads better along the bottom of the plot than through the middle of
	-- one that runs below it.
	if low >= 0 and padded < 0 then
		return 0, span
	end

	return padded, padded + span
end

function VFXSequenceModel.new(value: NumberSequence?, onCommit: (NumberSequence) -> ())
	local keypoints = readKeypoints(value)
	local rangeMin, rangeMax = framedRange(keypoints)

	return setmetatable({
		keypoints = keypoints,
		selected = 1,
		rangeMin = rangeMin,
		rangeMax = rangeMax,
		onCommit = onCommit,
		listeners = {},
	}, VFXSequenceModel)
end

--Call `listener` after every change. Returns the function that stops it.
function VFXSequenceModel:subscribe(listener: () -> ()): () -> ()
	self.listeners[listener] = true
	return function()
		self.listeners[listener] = nil
	end
end

function VFXSequenceModel:changed()
	for listener in self.listeners do
		listener()
	end
end

-- Times are pinned and forced apart as the points are built rather than trusted
-- from the working copy, since a constructor that throws mid-drag would take the
-- editor with it.
function VFXSequenceModel:buildValue(): NumberSequence
	local points = {}
	local last = #self.keypoints
	local time = 0

	for index, keypoint in self.keypoints do
		if index == last then
			time = 1
		elseif index > 1 then
			time = math.max(time + MIN_GAP, math.min(keypoint.time, 1 - MIN_GAP))
		end
		table.insert(points, NumberSequenceKeypoint.new(time, keypoint.value, keypoint.envelope))
	end

	return NumberSequence.new(points)
end

function VFXSequenceModel:normalize()
	local keypoints = self.keypoints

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

--Write the curve to the instance. One call is one undo step.
function VFXSequenceModel:commit()
	self:normalize()
	self.onCommit(self:buildValue())
	self:changed()
end

--The end of a drag: a press that never moved anything is not an edit, and
--should not leave an entry on the undo stack.
function VFXSequenceModel:finishDrag(moved: boolean)
	if moved then
		self:commit()
	else
		self:changed()
	end
end

-- The plot ------------------------------------------------------------------

function VFXSequenceModel:span(): number
	return math.max(self.rangeMax - self.rangeMin, RANGE_FLOOR)
end

function VFXSequenceModel:valueToAlpha(value: number): number
	return (value - self.rangeMin) / self:span()
end

function VFXSequenceModel:alphaToValue(alpha: number): number
	return self.rangeMin + alpha * self:span()
end

--A scrub step for the values on the plot, which follows how tall the plot is.
function VFXSequenceModel:step(): number
	return NumberMath.niceStep(self:span())
end

-- Widen the plot to take `value` in. Never narrows it, so what the author has
-- framed stays framed. The margin is what leaves the keypoint inside the plot
-- rather than on its border, where half its marker would be off the end.
function VFXSequenceModel:accommodate(value: number)
	local margin = self:span() * RANGE_EPSILON

	if value > self.rangeMax then
		self.rangeMax = value + margin
	elseif value < self.rangeMin then
		self.rangeMin = value - margin
	end
end

--Widen the plot to take in a keypoint's whole band.
function VFXSequenceModel:accommodateKeypoint(keypoint: Keypoint)
	self:accommodate(keypoint.value + keypoint.envelope)
	self:accommodate(keypoint.value - keypoint.envelope)
end

--Set the range outright, from the Min and Max fields.
function VFXSequenceModel:setRange(low: number, high: number)
	if high < low then
		low, high = high, low
	end
	self.rangeMin = low
	self.rangeMax = math.max(high, low + RANGE_FLOOR)
	self:changed()
end

--Scrubbing one end is clamped rather than swapped, so the field under the
--cursor stays the one being dragged when the two ends meet.
function VFXSequenceModel:scrubRangeMin(value: number)
	self.rangeMin = math.min(value, self.rangeMax - RANGE_FLOOR)
	self:changed()
end

function VFXSequenceModel:scrubRangeMax(value: number)
	self.rangeMax = math.max(value, self.rangeMin + RANGE_FLOOR)
	self:changed()
end

--Zoom about the value at `alpha` up the plot, so the point under the cursor
--stays put.
function VFXSequenceModel:zoom(alpha: number, zoomIn: boolean)
	local anchor = self:alphaToValue(alpha)
	local factor = if zoomIn then ZOOM_FACTOR else 1 / ZOOM_FACTOR
	local span = math.max(self:span() * factor, RANGE_FLOOR)
	self.rangeMin = anchor - alpha * span
	self.rangeMax = anchor + (1 - alpha) * span
	self:changed()
end

--Shift the range from where a pan began by `fraction` of its height.
function VFXSequenceModel:pan(startMin: number, startMax: number, fraction: number)
	local delta = fraction * (startMax - startMin)
	self.rangeMin = startMin + delta
	self.rangeMax = startMax + delta
	self:changed()
end

-- Keypoints -------------------------------------------------------------------

function VFXSequenceModel:selectedKeypoint(): Keypoint
	self.selected = math.clamp(self.selected, 1, #self.keypoints)
	return self.keypoints[self.selected]
end

--The end keypoints hold the sequence's 0 and 1, so their times are not
--editable and they cannot be removed.
function VFXSequenceModel:isEnd(index: number): boolean
	return index == 1 or index == #self.keypoints
end

function VFXSequenceModel:canRemove(index: number): boolean
	return not self:isEnd(index) and #self.keypoints > MIN_KEYPOINTS
end

function VFXSequenceModel:selectKeypoint(index: number)
	self.selected = math.clamp(index, 1, #self.keypoints)
	self:changed()
end

-- The envelope the curve already has at `time`, for a keypoint being inserted
-- into a band: without this the band would pinch to nothing wherever a keypoint
-- was added, which is never what adding one was meant to do.
function VFXSequenceModel:sampleEnvelope(time: number): number
	local keypoints = self.keypoints

	for index = 1, #keypoints - 1 do
		local left, right = keypoints[index], keypoints[index + 1]
		if time >= left.time and time <= right.time then
			local span = right.time - left.time
			local alpha = if span > 0 then (time - left.time) / span else 0
			return left.envelope + (right.envelope - left.envelope) * alpha
		end
	end

	return keypoints[#keypoints].envelope
end

function VFXSequenceModel:addKeypoint(time: number, value: number)
	if #self.keypoints >= MAX_KEYPOINTS then
		return
	end

	time = math.clamp(time, MIN_GAP, 1 - MIN_GAP)
	local keypoint = { time = time, value = value, envelope = self:sampleEnvelope(time) }

	table.insert(self.keypoints, keypoint)
	table.sort(self.keypoints, function(a, b)
		return a.time < b.time
	end)
	self.selected = table.find(self.keypoints, keypoint) or 1

	self:commit()
end

function VFXSequenceModel:removeKeypoint(index: number)
	if not self:canRemove(index) then
		return
	end

	table.remove(self.keypoints, index)
	self.selected = math.clamp(self.selected, 1, #self.keypoints)
	self:commit()
end

--Reset an end keypoint to its default value and envelope. The first keypoint
--defaults to value 1 and the last to value 0, both with no envelope.
function VFXSequenceModel:resetKeypoint(index: number)
	if not self:isEnd(index) then
		return
	end
	local keypoint = self.keypoints[index]
	keypoint.value = if index == 1 then 1 else 0
	keypoint.envelope = 0
	self:commit()
end

-- Dragging is clamped between the neighbouring keypoints so the times stay
-- ordered, and the first and last keep their pinned times whatever the mouse
-- does horizontally. A drag reaches as far as the plot does and no further:
-- the range is the author's, so the value is bounded by the plot rather than
-- the plot by the value.
function VFXSequenceModel:dragTo(index: number, time: number, value: number?)
	local keypoints = self.keypoints
	local keypoint = keypoints[index]

	if index > 1 and index < #keypoints then
		local lower = keypoints[index - 1].time + MIN_GAP
		local upper = keypoints[index + 1].time - MIN_GAP
		keypoint.time = math.clamp(time, math.min(lower, upper), math.max(lower, upper))
	end

	if value ~= nil then
		keypoint.value = math.clamp(value, self.rangeMin, self.rangeMax)
	end

	self:changed()
end

-- How far either way a keypoint's value is allowed to land at runtime, set by
-- dragging an edge of the band to wherever it should reach. The band is
-- symmetrical, so the opposite edge may run off the plot; the range belongs to
-- the author, and Min, Max or the Env field bring the rest of it into view.
function VFXSequenceModel:dragEnvelopeTo(index: number, value: number)
	local keypoint = self.keypoints[index]
	keypoint.envelope = math.abs(value - keypoint.value)
	self:changed()
end

--The selected keypoint's time, typed or scrubbed. `final` writes it.
function VFXSequenceModel:setTime(time: number, final: boolean)
	self:dragTo(self.selected, math.clamp(time, 0, 1), nil)
	if final then
		self:commit()
	end
end

-- Squash and other curves run below zero, so a typed value is taken as given,
-- and the plot widens to show it rather than the keypoint going missing for
-- having been given an exact value.
function VFXSequenceModel:setValue(value: number, final: boolean)
	local keypoint = self:selectedKeypoint()
	keypoint.value = value
	self:accommodateKeypoint(keypoint)
	if final then
		self:commit()
	else
		self:changed()
	end
end

--An envelope is a distance either way, so it has no sign. A band wider than
--the plot brings the plot with it.
function VFXSequenceModel:setEnvelope(envelope: number, final: boolean)
	local keypoint = self:selectedKeypoint()
	keypoint.envelope = math.max(envelope, 0)
	self:accommodateKeypoint(keypoint)
	if final then
		self:commit()
	else
		self:changed()
	end
end

-- Scaling ---------------------------------------------------------------------

--The lowest and highest values the curve reaches, which bound where the gutter
--handles go.
function VFXSequenceModel:bounds(): (number, number)
	local low, high = reach(self.keypoints)
	if low > high then
		return 0, 0
	end
	return low, high
end

--Record the curve for a scale drag. `top` is which edge the mouse is holding.
--When `shiftHeld` is true, both edges move about the midpoint; otherwise the
--opposite edge stays put and is the pivot.
function VFXSequenceModel:beginScale(top: boolean, shiftHeld: boolean): ScaleSnapshot
	local low, high = self:bounds()
	local edgeValue = if top then high else low
	local pivot
	if shiftHeld then
		pivot = (low + high) / 2
	else
		pivot = if top then low else high
	end
	local snapshot = {
		pivot = pivot,
		edgeValue = edgeValue,
		keypoints = {},
	}
	for _, keypoint in self.keypoints do
		table.insert(snapshot.keypoints, { value = keypoint.value, envelope = keypoint.envelope })
	end
	return snapshot
end

--Stretch the curve about the pivot so the edge being dragged lands on `value`.
function VFXSequenceModel:applyScale(snapshot: ScaleSnapshot, value: number)
	local pivot = snapshot.pivot
	local denominator = snapshot.edgeValue - pivot
	if math.abs(denominator) <= 1e-8 then
		return
	end

	local factor = (value - pivot) / denominator
	for index, keypoint in self.keypoints do
		local before = snapshot.keypoints[index]
		keypoint.value = NumberMath.thousandths(pivot + (before.value - pivot) * factor)
		keypoint.envelope = math.max(NumberMath.thousandths(before.envelope * math.abs(factor)), 0)
	end
	self:changed()
end

--A scale can carry the curve past the plot's edges, which then widen to keep
--all of it in view.
function VFXSequenceModel:finishScale(moved: boolean)
	for _, keypoint in self.keypoints do
		self:accommodateKeypoint(keypoint)
	end
	self:finishDrag(moved)
end

return VFXSequenceModel
