--!strict
--[[
Lua implementation of HSLuv and HPLuv color spaces
Homepage: https://www.hsluv.org/

Copyright (C) 2019 Alexei Boronine

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and
associated documentation files (the "Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the
following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial
portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT
LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN
NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
]]

-- https://github.com/hsluv/hsluv-lua

local LuvUtils = {}

export type Tuple = { number }

local hexChars = "0123456789abcdef"

export type Line = {
	slope: number,
	intercept: number,
}

local M11, M12, M13 = 3.240969941904521, -1.537383177570093, -0.498610760293
local M21, M22, M23 = -0.96924363628087, 1.87596750150772, 0.041555057407175
local M31, M32, M33 = 0.055630079696993, -0.20397695888897, 1.056971514242878
local MINV11, MINV12, MINV13 = 0.41239079926595, 0.35758433938387, 0.18048078840183
local MINV21, MINV22, MINV23 = 0.21263900587151, 0.71516867876775, 0.072192315360733
local MINV31, MINV32, MINV33 = 0.019330818715591, 0.11919477979462, 0.95053215224966
local REF_Y = 1.0
local REF_U = 0.19783000664283
local REF_V = 0.46831999493879
local KAPPA = 903.2962962
local EPSILON = 0.0088564516

local B1_T1, B1_T2, B1_B =
	284517 * M11 - 94839 * M13, 838422 * M13 + 769860 * M12 + 731718 * M11, 632260 * M13 - 126452 * M12
local B2_T1, B2_T2, B2_B =
	284517 * M21 - 94839 * M23, 838422 * M23 + 769860 * M22 + 731718 * M21, 632260 * M23 - 126452 * M22
local B3_T1, B3_T2, B3_B =
	284517 * M31 - 94839 * M33, 838422 * M33 + 769860 * M32 + 731718 * M31, 632260 * M33 - 126452 * M32

local function boundSub2(l: number): number
	local lp = l + 16
	local sub1 = (lp * lp * lp) / 1560896
	return if sub1 > EPSILON then sub1 else l / KAPPA
end

local function fromLinearScalar(c: number): number
	if c <= 0.0031308 then
		return 12.92 * c
	end
	return 1.055 * (c ^ 0.416666666666666685) - 0.055
end

local function toLinearScalar(c: number): number
	if c > 0.04045 then
		return ((c + 0.055) / 1.055) ^ 2.4
	end
	return c / 12.92
end

function LuvUtils.get_bounds(l: number): { Line }
	local result: { Line } = table.create(6)
	local sub2 = boundSub2(l)

	for i = 1, 3 do
		local m1 = LuvUtils.m[i][1]
		local m2 = LuvUtils.m[i][2]
		local m3 = LuvUtils.m[i][3]
		local t1 = (284517 * m1 - 94839 * m3) * sub2
		local t2 = (838422 * m3 + 769860 * m2 + 731718 * m1) * l * sub2
		local b = (632260 * m3 - 126452 * m2) * sub2
		result[i * 2 - 1] = { slope = t1 / b, intercept = t2 / b }
		local b1 = b + 126452
		result[i * 2] = { slope = t1 / b1, intercept = (t2 - 769860 * l) / b1 }
	end
	return result
end

local function minDistLine(minVal: number, top1: number, top2: number, bottom: number): number
	local slope = top1 / bottom
	local intercept = top2 / bottom
	local length = math.abs(intercept) / math.sqrt(slope * slope + 1)
	return if length >= 0 and length < minVal then length else minVal
end

local function minRayLine(
	minVal: number,
	sinH: number,
	cosH: number,
	top1: number,
	top2: number,
	bottom: number
): number
	local slope = top1 / bottom
	local intercept = top2 / bottom
	local length = intercept / (sinH - slope * cosH)
	return if length >= 0 and length < minVal then length else minVal
end

function LuvUtils.max_safe_chroma_for_l(l: number): number
	local sub2 = boundSub2(l)
	local lsub2 = l * sub2
	local tl = 769860 * l
	local minVal = 1.7976931348623157e+308
	local t1, t2, b = B1_T1 * sub2, B1_T2 * lsub2, B1_B * sub2
	minVal = minDistLine(minVal, t1, t2, b)
	minVal = minDistLine(minVal, t1, t2 - tl, b + 126452)
	t1, t2, b = B2_T1 * sub2, B2_T2 * lsub2, B2_B * sub2
	minVal = minDistLine(minVal, t1, t2, b)
	minVal = minDistLine(minVal, t1, t2 - tl, b + 126452)
	t1, t2, b = B3_T1 * sub2, B3_T2 * lsub2, B3_B * sub2
	minVal = minDistLine(minVal, t1, t2, b)
	minVal = minDistLine(minVal, t1, t2 - tl, b + 126452)
	return minVal
end

function LuvUtils.max_safe_chroma_for_lh(l, h: number): number
	local hrad = h / 360 * math.pi * 2
	local sinH = math.sin(hrad)
	local cosH = math.cos(hrad)
	local sub2 = boundSub2(l)
	local lsub2 = l * sub2
	local tl = 769860 * l
	local minVal = 1.7976931348623157e+308
	local t1, t2, b = B1_T1 * sub2, B1_T2 * lsub2, B1_B * sub2
	minVal = minRayLine(minVal, sinH, cosH, t1, t2, b)
	minVal = minRayLine(minVal, sinH, cosH, t1, t2 - tl, b + 126452)
	t1, t2, b = B2_T1 * sub2, B2_T2 * lsub2, B2_B * sub2
	minVal = minRayLine(minVal, sinH, cosH, t1, t2, b)
	minVal = minRayLine(minVal, sinH, cosH, t1, t2 - tl, b + 126452)
	t1, t2, b = B3_T1 * sub2, B3_T2 * lsub2, B3_B * sub2
	minVal = minRayLine(minVal, sinH, cosH, t1, t2, b)
	minVal = minRayLine(minVal, sinH, cosH, t1, t2 - tl, b + 126452)
	return minVal
end

function LuvUtils.dot_product(a: Tuple, b: Tuple): number
	return a[1] * b[1] + a[2] * b[2] + a[3] * b[3]
end

LuvUtils.from_linear = fromLinearScalar
LuvUtils.to_linear = toLinearScalar

function LuvUtils.xyz_to_rgb(tuple: Tuple): Tuple
	local x, y, z = tuple[1], tuple[2], tuple[3]
	return {
		fromLinearScalar(M11 * x + M12 * y + M13 * z),
		fromLinearScalar(M21 * x + M22 * y + M23 * z),
		fromLinearScalar(M31 * x + M32 * y + M33 * z),
	}
end

function LuvUtils.rgb_to_xyz(tuple: Tuple): Tuple
	local r = toLinearScalar(tuple[1])
	local g = toLinearScalar(tuple[2])
	local b = toLinearScalar(tuple[3])
	return {
		MINV11 * r + MINV12 * g + MINV13 * b,
		MINV21 * r + MINV22 * g + MINV23 * b,
		MINV31 * r + MINV32 * g + MINV33 * b,
	}
end

function LuvUtils.y_to_l(Y: number): number
	if Y <= LuvUtils.epsilon then
		return Y / LuvUtils.refY * LuvUtils.kappa
	else
		return 116 * ((Y / LuvUtils.refY) ^ 0.333333333333333315) - 16
	end
end

function LuvUtils.l_to_y(L: number): number
	if L <= 8 then
		return LuvUtils.refY * L / LuvUtils.kappa
	else
		return LuvUtils.refY * (((L + 16) / 116) ^ 3)
	end
end

function LuvUtils.xyz_to_luv(tuple: Tuple): Tuple
	local X = tuple[1]
	local Y = tuple[2]
	local divider = X + 15 * Y + 3 * tuple[3]
	local varU = 4 * X
	local varV = 9 * Y
	if divider ~= 0 then
		varU = varU / divider
		varV = varV / divider
	else
		varU = 0
		varV = 0
	end
	local L = LuvUtils.y_to_l(Y)
	if L == 0 then
		return { 0, 0, 0 }
	end
	return { L, 13 * L * (varU - LuvUtils.refU), 13 * L * (varV - LuvUtils.refV) }
end

function LuvUtils.luv_to_xyz(tuple: Tuple): Tuple
	local L = tuple[1]
	local U = tuple[2]
	local V = tuple[3]
	if L == 0 then
		return { 0, 0, 0 }
	end
	local varU = U / (13 * L) + LuvUtils.refU
	local varV = V / (13 * L) + LuvUtils.refV
	local Y = LuvUtils.l_to_y(L)
	local X = 0 - (9 * Y * varU) / (((varU - 4) * varV) - varU * varV)
	return { X, Y, (9 * Y - 15 * varV * Y - varV * X) / (3 * varV) }
end

function LuvUtils.luv_to_lch(tuple: Tuple): Tuple
	local L = tuple[1]
	local U = tuple[2]
	local V = tuple[3]
	local C = math.sqrt(U * U + V * V)
	local H
	if C < 0.00000001 then
		H = 0
	else
		H = math.atan2(V, U) * 180.0 / 3.1415926535897932
		if H < 0 then
			H = 360 + H
		end
	end
	return { L, C, H }
end

function LuvUtils.lch_to_luv(tuple: Tuple): Tuple
	local L = tuple[1]
	local C = tuple[2]
	local Hrad = tuple[3] / 360.0 * 2 * math.pi
	return { L, math.cos(Hrad) * C, math.sin(Hrad) * C }
end

function LuvUtils.hsluv_to_lch(tuple: Tuple): Tuple
	local H = tuple[1]
	local S = tuple[2]
	local L = tuple[3]
	if L > 99.9999999 then
		return { 100, 0, H }
	end
	if L < 0.00000001 then
		return { 0, 0, H }
	end
	return { L, LuvUtils.max_safe_chroma_for_lh(L, H) / 100 * S, H }
end

function LuvUtils.lch_to_hsluv(tuple: Tuple): Tuple
	local L = tuple[1]
	local C = tuple[2]
	local H = tuple[3]
	if L > 99.9999999 then
		return { H, 0, 100 }
	end
	if L < 0.00000001 then
		return { H, 0, 0 }
	end
	return { H, C / LuvUtils.max_safe_chroma_for_lh(L, H) * 100, L }
end

function LuvUtils.hpluv_to_lch(tuple: Tuple): Tuple
	local H = tuple[1]
	local S = tuple[2]
	local L = tuple[3]
	if L > 99.9999999 then
		return { 100, 0, H }
	end
	if L < 0.00000001 then
		return { 0, 0, H }
	end
	return { L, LuvUtils.max_safe_chroma_for_l(L) / 100 * S, H }
end

function LuvUtils.lch_to_hpluv(tuple: Tuple): Tuple
	local L = tuple[1]
	local C = tuple[2]
	local H = tuple[3]
	if L > 99.9999999 then
		return { H, 0, 100 }
	end
	if L < 0.00000001 then
		return { H, 0, 0 }
	end
	return { H, C / LuvUtils.max_safe_chroma_for_l(L) * 100, L }
end

function LuvUtils.rgb_to_hex(tuple: Tuple): string
	local h: string = "#"
	for i = 1, 3 do
		local c = math.floor(tuple[i] * 255 + 0.5)
		local digit2 = math.fmod(c, 16)
		local x = (c - digit2) / 16
		local digit1 = math.floor(x)
		h ..= string.sub(hexChars, digit1 + 1, digit1 + 1)
		h ..= string.sub(hexChars, digit2 + 1, digit2 + 1)
	end
	return h
end

function LuvUtils.hex_to_rgb(hex: string): Tuple
	hex = string.lower(hex)
	local ret: Tuple = {}
	for i = 0, 2 do
		local char1 = string.sub(hex, i * 2 + 2, i * 2 + 2)
		local char2 = string.sub(hex, i * 2 + 3, i * 2 + 3)
		local digit1 = (string.find(hexChars, char1) :: number) - 1
		local digit2 = (string.find(hexChars, char2) :: number) - 1
		ret[i + 1] = (digit1 * 16 + digit2) / 255.0
	end
	return ret
end

local function lchScalarsToRgb(L: number, C: number, H: number): Tuple
	if L == 0 then
		return { 0, 0, 0 }
	end
	local hrad = H / 360.0 * 2 * math.pi
	local U = math.cos(hrad) * C
	local V = math.sin(hrad) * C
	local varU = U / (13 * L) + REF_U
	local varV = V / (13 * L) + REF_V
	local Y
	if L <= 8 then
		Y = REF_Y * L / KAPPA
	else
		local t = (L + 16) / 116
		Y = REF_Y * (t * t * t)
	end
	local X = 0 - (9 * Y * varU) / (((varU - 4) * varV) - varU * varV)
	local Z = (9 * Y - 15 * varV * Y - varV * X) / (3 * varV)
	return {
		fromLinearScalar(M11 * X + M12 * Y + M13 * Z),
		fromLinearScalar(M21 * X + M22 * Y + M23 * Z),
		fromLinearScalar(M31 * X + M32 * Y + M33 * Z),
	}
end

local function rgbToLchScalars(r0: number, g0: number, b0: number): (number, number, number)
	local r = toLinearScalar(r0)
	local g = toLinearScalar(g0)
	local b = toLinearScalar(b0)
	local X = MINV11 * r + MINV12 * g + MINV13 * b
	local Y = MINV21 * r + MINV22 * g + MINV23 * b
	local Z = MINV31 * r + MINV32 * g + MINV33 * b
	local L = if Y <= EPSILON then Y / REF_Y * KAPPA else 116 * ((Y / REF_Y) ^ 0.333333333333333315) - 16
	if L == 0 then
		return 0, 0, 0
	end
	local divider = X + 15 * Y + 3 * Z
	local varU, varV = 0, 0
	if divider ~= 0 then
		varU = 4 * X / divider
		varV = 9 * Y / divider
	end
	local U = 13 * L * (varU - REF_U)
	local V = 13 * L * (varV - REF_V)
	local C = math.sqrt(U * U + V * V)
	local H = 0
	if C >= 0.00000001 then
		H = math.atan2(V, U) * 180.0 / 3.1415926535897932
		if H < 0 then
			H = 360 + H
		end
	end
	return L, C, H
end

function LuvUtils.lch_to_rgb(tuple: Tuple): Tuple
	return lchScalarsToRgb(tuple[1], tuple[2], tuple[3])
end

function LuvUtils.rgb_to_lch(tuple: Tuple): Tuple
	local L, C, H = rgbToLchScalars(tuple[1], tuple[2], tuple[3])
	return { L, C, H }
end

function LuvUtils.hsluv_to_rgb(tuple: Tuple): Tuple
	local H, S, L = tuple[1], tuple[2], tuple[3]
	if L > 99.9999999 then
		return lchScalarsToRgb(100, 0, H)
	end
	if L < 0.00000001 then
		return { 0, 0, 0 }
	end
	return lchScalarsToRgb(L, LuvUtils.max_safe_chroma_for_lh(L, H) / 100 * S, H)
end

function LuvUtils.rgb_to_hsluv(tuple: Tuple): Tuple
	local L, C, H = rgbToLchScalars(tuple[1], tuple[2], tuple[3])
	if L > 99.9999999 then
		return { H, 0, 100 }
	end
	if L < 0.00000001 then
		return { H, 0, 0 }
	end
	return { H, C / LuvUtils.max_safe_chroma_for_lh(L, H) * 100, L }
end

function LuvUtils.hpluv_to_rgb(tuple: Tuple): Tuple
	local H, S, L = tuple[1], tuple[2], tuple[3]
	if L > 99.9999999 then
		return lchScalarsToRgb(100, 0, H)
	end
	if L < 0.00000001 then
		return { 0, 0, 0 }
	end
	return lchScalarsToRgb(L, LuvUtils.max_safe_chroma_for_l(L) / 100 * S, H)
end

function LuvUtils.rgb_to_hpluv(tuple: Tuple): Tuple
	local L, C, H = rgbToLchScalars(tuple[1], tuple[2], tuple[3])
	if L > 99.9999999 then
		return { H, 0, 100 }
	end
	if L < 0.00000001 then
		return { H, 0, 0 }
	end
	return { H, C / LuvUtils.max_safe_chroma_for_l(L) * 100, L }
end

function LuvUtils.hsluv_to_hex(tuple: Tuple): string
	return LuvUtils.rgb_to_hex(LuvUtils.hsluv_to_rgb(tuple))
end

function LuvUtils.hpluv_to_hex(tuple: Tuple): string
	return LuvUtils.rgb_to_hex(LuvUtils.hpluv_to_rgb(tuple))
end

function LuvUtils.hex_to_hsluv(s: string): Tuple
	return LuvUtils.rgb_to_hsluv(LuvUtils.hex_to_rgb(s))
end

function LuvUtils.hex_to_hpluv(s: string): Tuple
	return LuvUtils.rgb_to_hpluv(LuvUtils.hex_to_rgb(s))
end

LuvUtils.m = {
	{ 3.240969941904521, -1.537383177570093, -0.498610760293 },
	{ -0.96924363628087, 1.87596750150772, 0.041555057407175 },
	{ 0.055630079696993, -0.20397695888897, 1.056971514242878 },
}
LuvUtils.minv = {
	{ 0.41239079926595, 0.35758433938387, 0.18048078840183 },
	{ 0.21263900587151, 0.71516867876775, 0.072192315360733 },
	{ 0.019330818715591, 0.11919477979462, 0.95053215224966 },
}
LuvUtils.refY = 1.0
LuvUtils.refU = 0.19783000664283
LuvUtils.refV = 0.46831999493879
LuvUtils.kappa = 903.2962962
LuvUtils.epsilon = 0.0088564516

return LuvUtils
