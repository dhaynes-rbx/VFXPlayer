--[[
	VFXNumberMath

	Number helpers for the sequence editor's fields and plot grid. Ported from
	the subset of SliderMath the Superplugin's sequence editor uses.
]]

local VFXNumberMath = {}

--Drop float noise such as 0.30000000000000004 from stepped arithmetic.
function VFXNumberMath.tidy(value: number): number
	return math.round(value * 1e6) / 1e6
end

--Every edit lands on the nearest thousandth.
function VFXNumberMath.thousandths(value: number): number
	return VFXNumberMath.tidy(math.round(value * 1000) / 1000)
end

--A scrub step that suits a span: about a hundredth of it, on a 1-2-5 grid, so
--about a hundred notches cross the span and the numbers stay tidy.
function VFXNumberMath.niceStep(span: number): number
	local raw = math.max(span, 1e-4) / 10
	local power = 10 ^ math.floor(math.log10(raw))
	local mantissa = raw / power
	local nice = 1
	if mantissa >= 7.5 then
		nice = 10
	elseif mantissa >= 3.5 then
		nice = 5
	elseif mantissa >= 1.5 then
		nice = 2
	end
	return VFXNumberMath.tidy(nice * power)
end

local function trimDecimal(text: string): string
	text = string.gsub(text, "0+$", "")
	text = string.gsub(text, "%.$", "")
	return text
end

--Every number field shows the nearest thousandth. Trailing zeros drop, so 2
--stays "2" and 1.25 stays "1.25".
function VFXNumberMath.format(value: number): string
	local thousand = math.round(value * 1000) / 1000
	if thousand == 0 then
		return "0"
	end
	return trimDecimal(string.format("%.3f", thousand))
end

return VFXNumberMath
