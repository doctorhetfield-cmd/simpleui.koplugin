-- sui_topbar_battery.lua — Simple UI
-- Battery drawn for the status bar: an outline with a narrow tip on the
-- right, holding either a fill proportional to the charge, set off from the
-- outline by a gap ("fill"), or the charge number ("number"). Under LOW_LEVEL
-- the "number" battery turns solid with the number in the paper colour.
-- While charging, both styles show the fill with a solid bolt across the
-- body, cut out of the fill and outline by a paper-coloured halo.
-- Both styles share one size, set by the bar's text face; painted straight
-- into the target buffer with AAPaint.

local Device     = require("device")
local Font       = require("ui/font")
local Geom       = require("ui/geometry")
local RenderText = require("ui/rendertext")
local TextWidget = require("ui/widget/textwidget")
local Widget     = require("ui/widget/widget")

local AAPaint  = require("infra/sui_aa_paint")
local SUIStyle = require("features/sui_style")

local Screen = Device.screen

local _Core
local function _getCore()
    _Core = _Core or require("infra/sui_core")
    return _Core
end

local BatteryIcon = Widget:extend{
    style    = "fill",  -- "fill" | "number"
    level    = 0,       -- charge, 0-100
    charging = false,   -- fixed for the widget's lifetime
    face     = nil,     -- face of the bar's labels; sets the size
    fgcolor  = nil,
}

-- Proportions in units of the body height (9 units tall).
-- Bolt outline in its own 5.6 x 9 box, from its top point; HALO surrounds it.
local BOLT = { 2.6, 0,  5, 0,  3.6, 3.4,  5.6, 3.4,  1.6, 9,  2.4, 4.8,  0.4, 4.8 }
local BOLT_W, HALO   = 5.6, 0.8
local BODY_H, BODY_W = 9, 17
local STROKE, GAP    = 1, 1
local RADIUS         = 1
local TIP_W, TIP_H   = 2, 4
local NUMBER_PAD     = 1     -- side room left around the number
local NUMBER_PAD_Y   = 1.25  -- room left above and below the number
local LOW_LEVEL      = 20    -- at or under this, "number" turns solid
local WIDEST         = "100"
local DIGITS         = "0123456789"

function BatteryIcon:init()
    local em = self.face.size
    local u = em * 0.9 / BODY_H
    local function px(v) return math.max(1, math.floor(v * u + 0.5)) end
    self._stroke = px(STROKE)
    self._gap    = px(GAP)
    self._radius = px(RADIUS)
    self._body_w = px(BODY_W)
    self._body_h = px(BODY_H)
    self._tip_w  = px(TIP_W)
    self._tip_h  = px(TIP_H)
    self._pad    = px(NUMBER_PAD)
    self._pad_y  = px(NUMBER_PAD_Y)
    self.dimen = Geom:new{ x = 0, y = 0, w = self._body_w + self._tip_w, h = self._body_h }
end

function BatteryIcon:getSize()
    return self.dimen
end

function BatteryIcon:_isLow()
    return self.style == "number" and not self.charging and self.level <= LOW_LEVEL
end

-- Largest font size, in unscaled points, at which WIDEST fits inside the body
-- and the digits' ink leaves _pad_y above and below.
function BatteryIcon:_numberSize()
    local s = self._stroke
    local inner_w = self._body_w - 2 * (s + self._pad)
    local inner_h = self._body_h - 2 * s
    local size = math.max(6, math.floor(inner_h * 1.5 / Screen:scaleBySize(1)))
    while size > 6 do
        local face = Font:getFace(SUIStyle.FACE_BOLD, size)
        local ink = RenderText:sizeUtf8Text(0, nil, face, DIGITS, true)
        if ink.y_top + ink.y_bottom <= inner_h - 2 * self._pad_y then
            local probe = TextWidget:new{ text = WIDEST, face = face }
            local fits = probe:getWidth() <= inner_w
            probe:free()
            if fits then break end
        end
        size = size - 1
    end
    return size
end

-- Charge number widget in `color`, built on first paint and again after
-- free() or a change of colour: the bar is shared by several windows, so
-- closing one must not break the others.
function BatteryIcon:_numberWidget(color)
    if self._number and self._number_low ~= self:_isLow() then
        self._number:free()
        self._number = nil
    end
    if not self._number then
        self._number_low = self:_isLow()
        self._number = _getCore().makeColoredText{
            text    = tostring(self.level),
            face    = Font:getFace(SUIStyle.FACE_BOLD, self:_numberSize()),
            fgcolor = color,
        }
    end
    return self._number
end

-- Stores a new charge level. Returns true when the drawing changes.
function BatteryIcon:setLevel(level)
    if level == self.level then return false end
    self.level = level
    if self._number then
        _getCore().updateColoredText(self._number, tostring(level))
    end
    return true
end

-- Box of the ink of TextWidget `tw`, relative to its top-left corner, as
-- x, y, w, h. Places each shaped glyph as TextWidget:paintTo does; a widget
-- not shaped by xtext gives its own box.
local function inkBox(tw)
    local size = tw:getSize()
    if not tw._xtext then return 0, 0, size.w, size.h end
    if not tw._xshaping then
        tw._xshaping = tw._xtext:shapeLine(tw._shape_start, tw._shape_end,
                                           tw._shape_idx_to_substitute_with_ellipsis)
    end
    local baseline = tw.forced_baseline or tw:getBaseline()
    local pen, x0, y0, x1, y1 = 0, math.huge, math.huge, -math.huge, -math.huge
    for _, xglyph in ipairs(tw._xshaping) do
        local face = tw.face.getFallbackFont(xglyph.font_num)
        local glyph = RenderText:getGlyphByIndex(face, xglyph.glyph, tw.bold)
        local gx = pen + glyph.l + xglyph.x_offset
        local gy = baseline - glyph.t - xglyph.y_offset
        x0, x1 = math.min(x0, gx), math.max(x1, gx + glyph.bb:getWidth())
        y0, y1 = math.min(y0, gy), math.max(y1, gy + glyph.bb:getHeight())
        pen = pen + xglyph.x_advance
    end
    if x1 < x0 then return 0, 0, size.w, size.h end
    return x0, y0, x1 - x0, y1 - y0
end

function BatteryIcon:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local color, s = self.fgcolor, self._stroke
    local bx, by = x, y
    local bw, bh = self._body_w, self._body_h
    -- Paper under the body, for the cut-outs: the bar's surface or wallpaper.
    local paper = bb:getPixel(bx + math.floor(bw / 2), by + math.floor(bh / 2)):getColorRGB32()

    AAPaint.fillRect(bb, bx + bw - s, by + math.floor((bh - self._tip_h) / 2),
                     self._tip_w + s, self._tip_h, color, 255)

    if self.style == "number" and not self.charging then
        local low = self:_isLow()
        if low then
            AAPaint.fillRoundedRect(bb, bx, by, bw, bh, self._radius, color, 255)
        else
            AAPaint.strokeRoundedRect(bb, bx, by, bw, bh, self._radius, s, color)
        end
        local number = self:_numberWidget(low and paper or color)
        -- Centred on the ink; a pixel left over goes right and below.
        local ix, iy, iw, ih = inkBox(number._inner or number)
        number:paintTo(bb, bx + math.floor((bw - iw) / 2) - ix,
                           by + math.floor((bh - ih) / 2) - iy)
        return
    end

    AAPaint.strokeRoundedRect(bb, bx, by, bw, bh, self._radius, s, color)
    local inset = s + self._gap
    local iw, ih = bw - 2 * inset, bh - 2 * inset
    local level = math.max(0, math.min(100, self.level))
    local fw = math.floor(iw * level / 100 + 0.5)
    -- Any charge left shows at least a sliver.
    if level > 0 then fw = math.max(fw, s) end
    if fw > 0 then
        AAPaint.fillRect(bb, bx + inset, by + inset, fw, ih, color, 255)
    end
    if self.charging then
        local k = bh / BODY_H
        local ox = bx + (bw - BOLT_W * k) / 2
        local pts = {}
        for i = 1, #BOLT, 2 do
            pts[i], pts[i + 1] = ox + BOLT[i] * k, by + BOLT[i + 1] * k
        end
        local x1, y1 = bx + bw - 1, by + bh - 1
        AAPaint.fillPolygon(bb, pts, HALO * k, paper, bx, by, x1, y1)
        AAPaint.fillPolygon(bb, pts, 0, color, bx, by, x1, y1)
    end
end

function BatteryIcon:free()
    if self._number then
        self._number:free()
        self._number = nil
    end
end

function BatteryIcon:onCloseWidget()
    self:free()
end

return BatteryIcon
