-- sui_page_nav.lua — Simple UI
-- Page-turn controls shared by every surface that paginates inline (section
-- labels, tab bars, bottom pagers): the chevrons, the pager row, the progress
-- bar, the indicator metrics and the swipe direction.
--
-- Chevron buttons are built as a pair so both share one geometry: `prev` is
-- dimmed and inert on the first page, `next` on the last, unless the caller
-- asks for the unavailable one to be left out. The chevrons are symbol-font
-- glyphs, so they blend with whatever surface they sit on. buildPager adds
-- the indicator text between them. buildProgressBar draws the current page
-- as a read-only bar.
--
-- Page dots: dotWindow picks the pages a row of dots stands for, paintDots draws
-- the row and dotAt finds the page under a tap. buildDots wraps them in a
-- read-only widget.

local BD              = require("ui/bidi")
local CenterContainer = require("ui/widget/container/centercontainer")
local Font            = require("ui/font")
local GestureRange    = require("ui/gesturerange")
local Geom            = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local InputContainer  = require("ui/widget/container/inputcontainer")
local Screen          = require("device").screen
local Size            = require("ui/size")
local Widget          = require("ui/widget/widget")

local AAPaint  = require("infra/sui_aa_paint")
local Focus    = require("engines/sui_focus")
local SUIStyle = require("features/sui_style")
local UI       = require("infra/sui_core")

local M = {}

-- Size of the chevron glyphs (base pixels, scaled at use time).
M.ICON_SIZE = 16

-- Face of the page indicator text: the detail size of a section label's right
-- text, at `scale`.
function M.indicatorFace(scale)
    return Font:getFace(SUIStyle.FACE_REGULAR, math.max(8, math.floor(SUIStyle.FS_DETAIL * scale)))
end

-- Height of a pager row whose indicator text uses `face`: the taller of the
-- text and the chevron glyphs.
function M.rowHeight(face)
    return math.max(SUIStyle.faceHeight(face), Screen:scaleBySize(M.ICON_SIZE))
end

-- Page turn that the horizontal swipe `ges` asks for: 1 for the next page, -1
-- for the previous one (reversed in a mirrored layout), nil for any other
-- direction.
function M.swipeDelta(ges)
    local dir = ges.direction
    if BD.mirroredUILayout() then
        if dir == "west" then dir = "east" elseif dir == "east" then dir = "west" end
    end
    if dir == "west" then return 1 end
    if dir == "east" then return -1 end
end

-- Most dots a row of page dots shows (see dotWindow).
local MAX_DOTS = 10

-- Pages that a row of at most MAX_DOTS page dots stands for when page `page` of
-- `total` is on display. Past the first pages the current one is the dot before
-- the last, until the last page is in the row.
-- Returns the page of the first dot, the number of dots, and whether there are
-- pages before the first dot and after the last one.
function M.dotWindow(page, total)
    local count = math.min(total, MAX_DOTS)
    local first = math.max(1, math.min(page - count + 2, total - count + 1))
    return first, count, first > 1, first + count - 1 < total
end

-- Paints the row of page dots inside the `h` pixels from `y`, its left edge at
-- `x`, along the reading direction. A dot at an end of the row is small when
-- there are more pages past it. `o`:
--   page, total    current page and page count (1-based)
--   dot, pitch     diameter of a dot and width of its slot
--   current, other colours of the current page's dot and of the rest
--   other_alpha    0-255 ink of the rest (default 255)
function M.paintDots(bb, x, y, h, o)
    local first, count, more_before, more_after = M.dotWindow(o.page, o.total)
    local mirrored = BD.mirroredUILayout()
    local inset    = math.max(1, math.floor(o.dot * 0.22 + 0.5))
    local left     = x + math.floor((o.pitch - o.dot) / 2)
    local top      = y + math.floor((h - o.dot) / 2)
    for i = 1, count do
        local slot    = mirrored and count - i or i - 1
        local small   = i == 1 and more_before or i == count and more_after
        local trim    = small and inset or 0
        local size    = o.dot - 2 * trim
        local on_page = first + i - 1 == o.page
        AAPaint.fillPill(bb, left + slot * o.pitch + trim, top + trim, size, size,
            on_page and o.current or o.other, on_page and 255 or o.other_alpha or 255)
    end
end

-- Page of the dot at offset `x` from the left edge of a row of dots `pitch`
-- apart, nil beside the row.
function M.dotAt(x, pitch, page, total)
    local first, count = M.dotWindow(page, total)
    local slot = math.floor(x / pitch)
    if slot < 0 or slot >= count then return nil end
    return first + (BD.mirroredUILayout() and count - 1 - slot or slot)
end

local PageDots = Widget:extend{
    height = 0,
    look   = nil, -- what to paint (see paintDots)
}

function PageDots:getSize()
    local _first, count = M.dotWindow(self.look.page, self.look.total)
    return Geom:new{ w = count * self.look.pitch, h = self.height }
end

function PageDots:paintTo(bb, x, y)
    M.paintDots(bb, x, y, self.height, self.look)
end

-- Builds a read-only row of page dots `h` tall; `look` is the table of
-- paintDots.
function M.buildDots(h, look)
    return PageDots:new{ height = h, look = look }
end

-- Chevron `glyph` in a `w` x `h` tap area, dimmed and inert unless `enabled`;
-- a tap is acknowledged with the standard inversion flash; an enabled chevron
-- is a D-pad focus stop. `ink`, when given,
-- colours it for a tinted surface (see ModuleChrome.ink).
local function buildChevron(glyph, enabled, glyph_px, w, h, on_tap, ink)
    local tappable = InputContainer:new{
        dimen = Geom:new{ w = w, h = h },
        CenterContainer:new{
            dimen = Geom:new{ w = w, h = h },
            UI.makeColoredText{
                text    = glyph,
                face    = SUIStyle.glyphFace(glyph_px),
                fgcolor = enabled and ink and ink.blk
                    or not enabled and (ink and ink.bar_bg or SUIStyle.COLOR.disabled)
                    or nil,
                padding = 0,
            },
        },
    }
    if enabled then
        tappable.ges_events = {
            TapPageNav = { GestureRange:new{ ges = "tap", range = function() return tappable.dimen end } },
        }
        function tappable:onTapPageNav()
            UI.runWithTapFeedback(self, on_tap)
            return true
        end
        Focus.stop(tappable, { on_select = tappable.onTapPageNav })
    end
    return tappable
end

-- Builds the chevron pair for a row `row_h` pixels tall.
--   page, npages   current page and page count (1-based)
--   row_h          height of the row the buttons sit in; each button is
--                  padded vertically up to that height, never below the
--                  standard button padding
--   turn_page      function(delta) called on tap with -1 or 1
--   opts           optional table:
--     h_pad          horizontal padding on each side of the glyph, to widen
--                    the tap zone (default: standard button padding)
--     hide_disabled  a button that cannot turn the page is returned as nil
--                    instead of dimmed
--     ink            colours of a tinted surface (see ModuleChrome.ink)
--     allow_mirroring  false for a row that keeps its order in RTL layouts:
--                    the glyphs then keep their direction too
-- Returns prev_button, next_button.
function M.buildButtons(page, npages, row_h, turn_page, opts)
    opts = opts or {}
    local glyph_px = Screen:scaleBySize(M.ICON_SIZE)
    local w = glyph_px + 2 * (opts.h_pad or Size.padding.button)
    local h = glyph_px + 2 * math.max(Size.padding.button, math.floor((row_h - glyph_px) / 2))
    local function make(glyph, enabled, delta)
        if not enabled and opts.hide_disabled then return nil end
        return buildChevron(glyph, enabled, glyph_px, w, h, function() turn_page(delta) end, opts.ink)
    end
    local function glyph(name)
        return opts.allow_mirroring == false and SUIStyle.ICON[name] or SUIStyle.icon(name)
    end
    return make(glyph("chevron_left"), page > 1, -1),
           make(glyph("chevron"), page < npages, 1)
end

-- Builds a pager row: prev chevron, `text_widget` (the page indicator), next
-- chevron. Takes the buildButtons arguments, plus
--   text_widget    widget shown between the chevrons
--   gap            space between the chevrons and the text
--   ink            colours of a tinted surface (see ModuleChrome.ink)
-- Returns a HorizontalGroup `row_h` tall.
function M.buildPager(page, npages, row_h, text_widget, gap, turn_page, ink)
    local prev_btn, next_btn = M.buildButtons(page, npages, row_h, turn_page, { ink = ink })
    return HorizontalGroup:new{
        align = "center",
        prev_btn,
        HorizontalSpan:new{ width = gap },
        CenterContainer:new{
            dimen = Geom:new{ w = text_widget:getSize().w, h = row_h },
            text_widget,
        },
        HorizontalSpan:new{ width = gap },
        next_btn,
    }
end

-- ---------------------------------------------------------------------------
-- Progress bar
-- ---------------------------------------------------------------------------

-- Pill track with a pill filled from the left up to `fraction` of its width.
-- The fill is never narrower than the bar is tall, so it stays a full pill.
local ProgressBar = Widget:extend{
    width    = 0,
    height   = 0,
    fraction = 0,
    ink      = nil, -- colours of a tinted surface (see ModuleChrome.ink)
}

function ProgressBar:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
end

function ProgressBar:getSize()
    return self.dimen
end

function ProgressBar:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local fill_w = math.min(self.width, math.max(self.height, math.floor(self.width * self.fraction + 0.5)))
    local ink = self.ink
    AAPaint.fillPill(bb, x, y, self.width, self.height, ink and ink.bar_bg or SUIStyle.COLOR.track, 255)
    AAPaint.fillPill(bb, x, y, fill_w, self.height, ink and ink.bar_fg or SUIStyle.COLOR.text_primary, 255)
end

-- Builds a `w` x `h` bar showing page `page` of `npages` (1-based): full on
-- the last page.
function M.buildProgressBar(page, npages, w, h, ink)
    return ProgressBar:new{ width = w, height = h, fraction = page / npages, ink = ink }
end

return M
