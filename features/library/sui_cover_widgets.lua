-- sui_cover_widgets.lua — Simple UI
-- Pure rendering code for folder/book cover decoration: the progress
-- bookmark, the "New" corner ribbon, rounded-rectangle badges (pages,
-- series index, "New"), the book pile and classic spine, the folder-name
-- label overlay, the book-count circle badge, and 2×2 quad-cover assembly.
--
-- Nothing here touches FileChooser/MosaicMenuItem, and the only settings read
-- are the cover-shadow flags and the stack style (through SUIStyle) — every other
-- value arrives as a parameter. sui_mosaic_patches.lua reads its settings once
-- per update()/paintTo() cycle and passes them in. This means every function
-- below can be exercised and reasoned about in isolation from the settings
-- system and the monkeypatch machinery.
--
-- Cached state kept here: the raster cache (AA bookmark, checkmark and ribbon
-- masks, built once per shape and blitted on every paint), the shared badge
-- widgets (rectangle badges and bookmark labels, see sharedBadge) and the
-- label line-height memo. They are cleared via the public clear*Cache()
-- functions, which sui_foldercovers.lua calls from M.invalidateCache().
--
-- Public API
-- ----------
--   CoverWidgets.buildProgressBadgeDesc(eff_size, status, percent_finished, color)
--   CoverWidgets.drawProgressBadge(bb, ox, oy, desc)
--   CoverWidgets.progressBadgeSize(desc)  -- outer width, height (border included)
--   CoverWidgets.progressBadgeKey(desc)
--       -- Identifies the pixels drawProgressBadge paints, for caches that
--       -- bake the badge into a bitmap.
--   CoverWidgets.buildProgressBadgeWidget(desc)
--       -- Widget wrapper (getSize/paintTo) around drawProgressBadge, for
--       -- consumers that need it embedded in an OverlapGroup rather than
--       -- painted directly onto a Blitbuffer — see engines/sui_book_grid.lua.
--   CoverWidgets.paintCornerRibbon(bb, cover_left, cover_right, cover_top, cover_h,
--                                  span, band_thick, label, font_sz, color)
--   CoverWidgets.buildCornerRibbonWidget(cw, ch, color, badge_scale, label)
--       -- Widget wrapper (getSize/paintTo) around paintCornerRibbon, for the
--       -- same reason buildProgressBadgeWidget exists — see
--       -- engines/sui_book_grid.lua's "New" badge, mode = "ribbon".
--   CoverWidgets.buildBadgeFrame(inner_w, inner_h, radius, bg, fg, content)
--       -- Outlined badge body shared by the rectangular and the count badges.
--   CoverWidgets.buildRectBadgeWidget(text, bold, cell_min, color, new_badge, badge_scale)
--       -- Shared widget: holders drop it and never free it (see sharedBadge).
--   CoverWidgets.placeBadge(widget, x, y)
--       -- A shared badge at offset (x, y) of one OverlapGroup.
--   CoverWidgets.pileInset(scale)
--       -- Total px a cover gives up on the right and bottom for its pile
--       -- (layer steps plus the front cover's shadow).
--   CoverWidgets.buildPile(cover_w, cover_h, inset, shadowed)
--       -- Two shaded layers peeking out behind a cover of cover_w × cover_h;
--       -- the last one casts a shadow when `shadowed`.
--   CoverWidgets.buildSpine(cover_h, inset)
--       -- Classic spine: two vertical edge lines left of a cover.
--   CoverWidgets.backingInset(scope, hide_stack, scale)
--       -- { kind, left, right, bottom }: what is drawn behind a cover and the
--       -- px it takes. The pile or the classic spine, per the stack style
--       -- setting, or just the shadow when the stack is hidden.
--   CoverWidgets.buildBacking(cover_w, cover_h, inset)
--       -- The widget for that backing (nil when there is nothing to draw).
--   CoverWidgets.buildFolderNameWidget(item, available_w, font_size, fgcolor, bgcolor, text_style)
--   CoverWidgets.buildLabel(item, size, border, display)
--       -- display: { show_name, label_opacity, label_layout, label_pos, label_color, label_scale }
--   CoverWidgets.buildBadge(mandatory, cover_dimen, cv_scale, cell_dimen, opts)
--       -- opts: { hidden, scale, color, position }  ("bottom" | anything else = top)
--   CoverWidgets.computeCellGeometry(item, hide_stack)
--   CoverWidgets.assembleCoverWidget(item, content_widget, size, border, backing, display)
--   CoverWidgets.buildQuadGrid(img_list, w, h, border)
--       -- Pure 2×2 cover collage, no pile/label/badge/assembly — reusable
--       -- outside the library's mosaic context (e.g. sui_module_collections.lua).
--   CoverWidgets.buildQuadCover(item, img_list, border, backing, max_img_w, max_img_h, display)
--       -- Wraps buildQuadGrid with assembleCoverWidget (mosaic's pile/label/badge).
--   CoverWidgets.installWidget(item, widget, complete)
--   CoverWidgets.fitCover(bb, w, h, max_w, max_h, uniform, disposable)
--       -- Rendered cover image fitted in max_w × max_h; `uniform` fills a 2:3 box.
--   CoverWidgets.clearLabelMetricsCache()
--   CoverWidgets.clearBadgeCache()

local _  = require("infra/sui_i18n").translate
local BD = require("ui/bidi")

local Blitbuffer      = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Font            = require("ui/font")
local FrameContainer  = require("ui/widget/container/framecontainer")
local Geom            = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local ImageWidget     = require("ui/widget/imagewidget")
local LineWidget      = require("ui/widget/linewidget")
local OverlapGroup    = require("infra/sui_overlap_group")
local Screen          = require("device").screen
local TextBoxWidget   = require("ui/widget/textboxwidget")
local TextWidget      = require("ui/widget/textwidget")
local RenderText     = require("ui/rendertext")
local BottomContainer = require("ui/widget/container/bottomcontainer")
local TopContainer    = require("ui/widget/container/topcontainer")
local RightContainer  = require("ui/widget/container/rightcontainer")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local SUIStyle        = require("features/sui_style")
local Accent          = require("infra/sui_accent")
local UI              = require("infra/sui_core")
local AAPaint         = require("infra/sui_aa_paint")
local RasterCache     = require("infra/sui_raster_cache")
local LRU             = require("infra/sui_lru")
local Backdrop        = require("infra/sui_backdrop")
local Text            = require("infra/sui_text")
local CoverShadow     = require("engines/sui_cover_shadow")

local CoverWidgets = {}

-- ---------------------------------------------------------------------------
-- Shared geometry constants
-- ---------------------------------------------------------------------------

local _BASE_COVER_H = math.floor(Screen:scaleBySize(96))
local _BASE_DIR_FS  = SUIStyle.FS_DETAIL -- 15: folder-name label font size at 100% label scale

local _LATERAL_PAD        = Screen:scaleBySize(10)
local _VERTICAL_PAD        = Screen:scaleBySize(4)
local _BADGE_MARGIN_BASE   = Screen:scaleBySize(8)
local _BADGE_MARGIN_R_BASE = Screen:scaleBySize(4)

-- Folder-name label band: at most two lines, never thinner than this
-- fraction of the cover, and (at the bottom) lifted off the cover edge.
local _LABEL_MAX_LINES  = 2
local _LABEL_MIN_H_FRAC = 0.18
local _LABEL_GAP_FRAC   = 0.07

-- Label shapes (both framed like the cover):
--   band     — strap across the full cover width, flush with the top edge.
--   floating — square-cornered box inset from both sides and kept clear of
--              every edge.
-- inset_frac is the side margin as a fraction of the cover width.
local _LABEL_LAYOUTS = {
    band     = { inset_frac = 0,    lift_top = false },
    floating = { inset_frac = 0.05, lift_top = true  },
}
local _DEFAULT_LABEL_LAYOUT = "floating"

-- ── Shared badge widgets ─────────────────────────────────────────────────────
-- Badges with the same content, size and colour are built once and shared by
-- every cover showing them. The cache owns them: a shared widget's free() is a
-- no-op, so holders and the widget trees they sit in just drop the reference.
-- An evicted widget releases its text layout and lays it out again if still
-- painted.

local function _noop() end

local _badge_cache = LRU.new{
    max_entries = 128,
    free = function(widget)
        if not widget then return end
        widget.free = nil
        widget:free()
    end,
}

-- Key part of a badge colour choice: the choice, plus the accent stamp for
-- palette choices and the night mode, which both change the resolved colours.
local function colorKey(choice)
    return string.format("%s|%s|%s", tostring(choice),
        SUIStyle.isPaletteChoice(choice) and Accent.stamp() or "",
        tostring(G_reader_settings:isTrue("night_mode")))
end

-- Widget cached under `key`, built with build(...) on a miss; nil when build
-- returns nil.
local function sharedBadge(key, build, ...)
    local widget = _badge_cache:get(key)
    if widget == nil then
        widget = build(...) or false
        if widget then widget.free = _noop end
        _badge_cache:put(key, widget)
    end
    return widget or nil
end

function CoverWidgets.clearBadgeCache()
    _badge_cache:clear()
end

-- A shared badge placed in one OverlapGroup: the offset belongs to this
-- placement, so the shared widget itself is never changed.
local PlacedBadge = {}
PlacedBadge.__index = PlacedBadge

function PlacedBadge:getSize() return self.widget:getSize() end
function PlacedBadge:paintTo(bb, x, y) self.widget:paintTo(bb, x, y) end
function PlacedBadge:handleEvent() return false end
PlacedBadge.free = _noop

function CoverWidgets.placeBadge(widget, x, y)
    return setmetatable({ widget = widget, overlap_offset = { x, y } }, PlacedBadge)
end

-- ── Progress bookmark badge ──────────────────────────────────────────────────
-- Shape: a bookmark hanging from the top of the cover, with a V notch at its end.
-- States: "complete" → checkmark; percent_finished set → "42%"; otherwise bare.
--
-- Edges are coverage-AA'd via infra/sui_aa_paint into an 8-bit mask, built once
-- per size (see the raster cache) and composited with colorblitFromRGB32.
-- Uncovered mask pixels stay transparent, so cover art shows through the notch.

local _MARK_NOTCH = 0.2   -- depth of the notch, relative to the bookmark width
local _MARK_ROUND = 0.06  -- corner radius of its tails, relative to the bookmark width
local _MARK_PAD_X = 0.12  -- side padding of the content box, relative to the bookmark width
local _MARK_PAD_Y = 0.16  -- top/bottom padding of the content box, relative to its body
local _MARK_ICON_INK = 0.75 -- longer side of an icon's ink, relative to the content box (as the checkmark)

-- Body height above the tails, side padding and side of the square content box
-- shared by the checkmark and the icons.
local function bookmarkContentBox(bw, bh)
    local rect_h = math.floor(bh * 30 / 42)
    local pad_x  = math.floor(bw * _MARK_PAD_X)
    local pad_y  = math.floor(rect_h * _MARK_PAD_Y)
    return rect_h, pad_x, math.min(bw - 2 * pad_x, rect_h - 2 * pad_y)
end

-- Gap between the bookmark and the cover's right edge, relative to the cover's
-- shorter side.
CoverWidgets.PROGRESS_INSET = 0.09

local function buildBookmarkMask(w, h, radius, notch)
    return { bb = AAPaint.buildMask(w, h, function(mask)
        AAPaint.paintBookmarkFill(mask, 0, 0, w, h, radius, notch, 0, 0, w - 1, h - 1)
    end) }
end

-- Paints a filled AA bookmark of size (bw × bh) in `color` at (bx, by) on `bb`,
-- without its first `skip` rows.
local function paintBookmark(bb, bx, by, bw, bh, radius, notch, color, skip)
    if bw <= 0 or bh <= skip then return end
    local key  = string.format("%d:%d:%d:%d", bw, bh, radius, notch)
    local mask = RasterCache.get("bookmark", key, buildBookmarkMask, bw, bh, radius, notch).bb
    bb:colorblitFromRGB32(mask, bx, by + skip, 0, skip, bw, bh - skip, color)
end

-- AA checkmark of a sq × sq box via capsule strokes (same primitive as the
-- analogue clock hands). The mask overhangs the box by the stroke caps, so the
-- entry also holds its offset (dx, dy) from the box's top-left corner.
local function buildCheckMask(sq)
    local tk = math.max(2, math.floor(sq / 8))
    local lx0, ly0 = sq * 0.08, sq * 0.62
    local lx1, ly1 = sq * 0.30, sq * 0.82
    local rx1, ry1 = sq * 0.82, sq * 0.18
    local pad  = math.ceil(tk / 2) + 1
    local minx = math.floor(math.min(lx0, lx1, rx1) - pad)
    local maxx = math.ceil (math.max(lx0, lx1, rx1) + pad)
    local miny = math.floor(math.min(ly0, ly1, ry1) - pad)
    local maxy = math.ceil (math.max(ly0, ly1, ry1) + pad)
    local mw, mh = maxx - minx + 1, maxy - miny + 1
    local mask = AAPaint.buildMask(mw, mh, function(bb)
        AAPaint.paintCapsule(bb, lx0 - minx, ly0 - miny, lx1 - minx, ly1 - miny, tk, 0, 0, mw - 1, mh - 1)
        AAPaint.paintCapsule(bb, lx1 - minx, ly1 - miny, rx1 - minx, ry1 - miny, tk, 0, 0, mw - 1, mh - 1)
    end)
    return { bb = mask, dx = minx, dy = miny }
end

-- Paints the checkmark of the sq × sq box at (bx, by) in `color` on `bb`.
local function paintCheck(bb, bx, by, sq, color)
    if sq <= 0 then return end
    local check = RasterCache.get("check", sq, buildCheckMask, sq)
    local mask  = check.bb
    bb:colorblitFromRGB32(mask, bx + check.dx, by + check.dy,
        0, 0, mask:getWidth(), mask:getHeight(), color)
end

-- Largest font size, at most `start_sz` and at least 7, at which `text` fits
-- in `max_w`. Measured with RenderText (TextWidget:getSize can under-report
-- bold widths).
local function fitFontSize(text, face_name, start_sz, bold, max_w)
    local font_sz = math.max(7, start_sz)
    -- TextWidget bold uses FreeType embolden, which widens glyphs beyond the
    -- regular-face advance reported by sizeUtf8Text, so the measured width is
    -- scaled up to account for it.
    local bold_scale = bold and 1.10 or 1.0
    local screen_w = require("device").screen:getWidth()
    while font_sz > 7 do
        local face = Font:getFace(face_name, font_sz)
        -- sizeUtf8Text(x, width, face, text, kerning, bold)
        local measured = RenderText:sizeUtf8Text(0, screen_w, face, text, true, bold)
        if (measured and measured.x or 0) * bold_scale <= max_w then break end
        font_sz = font_sz - 1
    end
    return font_sz
end

-- Bookmark label: `text` in the largest size that fits max_w, in `color`.
local function buildFittedText(text, face_name, start_sz, bold, max_w, color)
    return TextWidget:new{
        text    = text,
        face    = Font:getFace(face_name, fitFontSize(text, face_name, start_sz, bold, max_w)),
        bold    = bold,
        fgcolor = color,
        padding = 0,
    }
end

-- Bookmark icon: `char` with an em in real pixels at which its ink spans
-- `ink_px` along its longer side, kept within `max_w`. Symbol glyphs leave
-- varying margins inside their em, so ink and advance are measured at a
-- reference size.
local _ICON_REF_PX = 100
local function buildIconText(char, ink_px, max_w, color)
    local ref = SUIStyle.pxFace(SUIStyle.FACE_ICONS, _ICON_REF_PX)
    local ok, glyph = pcall(RenderText.getGlyph, RenderText, ref,
        require("ffi/util").utf8charcode(char))
    local ink = ok and glyph and math.max(glyph.bb:getWidth(), glyph.bb:getHeight()) or 0
    local advance = RenderText:sizeUtf8Text(0, _ICON_REF_PX * 4, ref, char, true, false).x
    local em = ink > 0 and _ICON_REF_PX * ink_px / ink or ink_px
    if advance > 0 then em = math.min(em, _ICON_REF_PX * max_w / advance) end
    return TextWidget:new{
        text    = char,
        face    = SUIStyle.pxFace(SUIStyle.FACE_ICONS, math.max(7, math.floor(em))),
        fgcolor = color,
        padding = 0,
    }
end

-- Returns a descriptor table for the progress badge, or nil when too small.
-- No Blitbuffer is allocated here — drawing is deferred to paintTo().
function CoverWidgets.buildProgressBadgeDesc(eff_size, status, percent_finished, color)
    local bw = math.floor(eff_size * 1.3) + 2 * SUIStyle.BADGE_BORDER_SZ
    local bh = math.floor(eff_size * 1.4) + 2 * SUIStyle.BADGE_BORDER_SZ
    if bw < 4 or bh < 4 then return nil end

    local _, text_color = SUIStyle.badgeColors(color)
    local text_widget = nil
    -- Cap label width at 95% of the banner body so "100%" and wide icons
    -- stay inside the bookmark on small covers.
    local max_text_w  = math.max(1, math.floor(bw * 0.95))

    -- The label is a shared widget (see sharedBadge).
    local function fitTextWidget(text, face_name, start_sz, bold)
        local key = string.format("mark|%s|%d|%s|%d|%s|%s", face_name, start_sz, tostring(bold),
            max_text_w, text, colorKey(color))
        return sharedBadge(key, buildFittedText, text, face_name, start_sz, bold, max_text_w, text_color)
    end

    -- Icons fill the content box like the checkmark.
    local _, _, box = bookmarkContentBox(bw, bh)
    local ink_px = math.floor(box * _MARK_ICON_INK)
    local function fitIcon(char)
        local key = string.format("markicon|%d|%d|%s|%s", ink_px, max_text_w, char, colorKey(color))
        return sharedBadge(key, buildIconText, char, ink_px, max_text_w, text_color)
    end

    -- content: the end state, "reading" (icon), the rounded percentage, or "" (bare).
    local start_sz = math.max(7, math.floor(eff_size * 0.26))
    local content = ""
    if status == "complete" then
        content = "complete"
    elseif status == "abandoned" then
        content = "abandoned"
        text_widget = fitIcon(SUIStyle.ICON.on_hold)
    elseif status == "dnf" then
        content = "dnf"
        text_widget = fitIcon(SUIStyle.ICON.close)
    elseif require("features/sui_cover_elements").getProgressContent() == "icon" then
        content = "reading"
        text_widget = fitIcon(require("infra/sui_config").nerdIconChar("nerd:EB09"))
    elseif percent_finished ~= nil then
        content = math.floor(percent_finished * 100 + 0.5)
        text_widget = fitTextWidget(content .. "%", SUIStyle.FACE_REGULAR, start_sz, true)
    end

    return {
        bw               = bw,
        bh               = bh,
        border           = SUIStyle.BADGE_OUTLINE_SZ,
        status           = status,
        content          = content,
        eff_size         = eff_size,
        color            = color or "dark",
        text_widget      = text_widget,
    }
end

-- Draw the progress badge described by `desc` directly onto `bb` at (ox, oy).
-- The outline runs down the sides and around the tails. It is open at the top, where
-- the bookmark hangs from the cover's border, which stays uncovered.
function CoverWidgets.drawProgressBadge(bb, ox, oy, desc)
    local bw         = desc.bw
    local bh         = desc.bh
    local fr         = desc.border
    local fill_color, text_color = SUIStyle.badgeColors(desc.color)
    local frame      = SUIStyle.BADGE_BORDER_SZ
    -- The label widget is built once; follow the painted accent colour.
    if desc.text_widget then desc.text_widget.fgcolor = text_color end

    local radius     = math.max(1, math.floor(bw * _MARK_ROUND))
    local notch      = math.floor(bw * _MARK_NOTCH)
    paintBookmark(bb, ox,      oy, bw + 2 * fr, bh + fr, radius + fr, notch, text_color, frame)
    paintBookmark(bb, ox + fr, oy, bw,          bh,      radius,      notch, fill_color, frame)

    local rect_h, pad_x, sq = bookmarkContentBox(bw, bh)
    -- Shift content downward for visual balance with the tails below.
    local text_y_offset = math.floor(rect_h * 0.15)

    if desc.status == "complete" then
        local sq_x = ox + fr + pad_x + math.floor((bw - 2 * pad_x - sq) / 2)
        local sq_y = oy + math.floor((rect_h - sq) / 2) + text_y_offset
        paintCheck(bb, sq_x, sq_y, sq, text_color)
    elseif desc.text_widget then
        local tw_sz = desc.text_widget:getSize()
        desc.text_widget:paintTo(bb,
            ox + fr + math.floor((bw     - tw_sz.w) / 2),
            oy + math.floor((rect_h - tw_sz.h) / 2) + text_y_offset)
    end
    -- No label: bare bookmark.
end

-- Outer size of the badge `desc` describes: its body plus the outline, which is
-- open at the top.
function CoverWidgets.progressBadgeSize(desc)
    return desc.bw + 2 * desc.border, desc.bh + desc.border
end

-- Key of everything drawProgressBadge paints for `desc`: size, border, colour
-- and the content shown.
function CoverWidgets.progressBadgeKey(desc)
    return table.concat({ desc.eff_size, desc.border, desc.color, desc.content,
        SUIStyle.isPaletteChoice(desc.color) and Accent.stamp() or "" }, "|")
end

-- Widget wrapper around buildProgressBadgeDesc/drawProgressBadge, for
-- consumers that build a widget tree (OverlapGroup) instead of overriding
-- MosaicMenuItem:paintTo() directly (e.g. engines/sui_book_grid.lua's
-- GridRenderer cells). getSize()/paintTo() are enough to be laid out and
-- painted by a Group/OverlapGroup — the actual drawing still goes through
-- drawProgressBadge, so there is exactly one place that knows how to paint
-- the bookmark — but a no-op handleEvent() is also required below, since
-- this can end up nested inside an interactive (tappable) tree, not just a
-- passive one.
-- Returns nil when desc is nil (mirrors buildProgressBadgeDesc's own
-- "too small" guard).
local ProgressBadgeWidget = {}
ProgressBadgeWidget.__index = ProgressBadgeWidget

function ProgressBadgeWidget:getSize()
    local w, h = CoverWidgets.progressBadgeSize(self.desc)
    return Geom:new{ w = w, h = h }
end

function ProgressBadgeWidget:paintTo(bb, x, y)
    CoverWidgets.drawProgressBadge(bb, x, y, self.desc)
end

-- getSize()/paintTo() are enough for a Group/OverlapGroup to lay this out
-- and paint it, but this badge can also end up nested inside an
-- interactive tree (sui_book_grid.lua wraps the cover -- badges included --
-- in a tappable InputContainer). WidgetContainer:propagateEvent() calls
-- `child:handleEvent(event)` unconditionally on every child while walking
-- down to find a gesture handler, with no existence check first, so a bare
-- table without this method crashes with "attempt to call method
-- 'handleEvent' (a nil value)" the moment a gesture is routed through it.
-- This badge never wants to consume events itself, so just decline and let
-- propagation continue elsewhere.
function ProgressBadgeWidget:handleEvent()
    return false
end

function CoverWidgets.buildProgressBadgeWidget(desc)
    if not desc then return nil end
    return setmetatable({ desc = desc }, ProgressBadgeWidget)
end

-- ── Corner ribbon ("New" style) ───────────────────────────────────────────
-- A diagonal band across the cover's top-right corner at 45°, with the label
-- rotated inside it.
--
-- The band, its inside and the label are anti-aliased coverage masks, cached per
-- size and label; painting a ribbon composites the three in the badge colours,
-- clipped to the cover.

local _COS_45 = 0.70711  -- cos 45° = sin 45°
local _LABEL_OVERSAMPLE = 2  -- size at which the label is drawn before it is rotated

-- Coverage mask of `label` drawn upright at _LABEL_OVERSAMPLE times its size, in
-- the largest font, at most `font_sz` and at least 6, that fits max_w × max_h.
local function buildLabelMask(label, font_sz, max_w, max_h)
    local widget, size
    for fs = font_sz, math.min(6, font_sz), -1 do
        if widget then widget:free() end
        widget = TextWidget:new{
            text    = label,
            face    = Font:getFace(SUIStyle.FACE_REGULAR, fs * _LABEL_OVERSAMPLE),
            bold    = true,
            fgcolor = Blitbuffer.COLOR_BLACK,
            padding = 0,
        }
        size = widget:getSize()
        if size.w <= max_w * _LABEL_OVERSAMPLE and size.h <= max_h * _LABEL_OVERSAMPLE then break end
    end
    local mask = AAPaint.buildMask(size.w, size.h, function(bb) widget:paintTo(bb, 0, 0) end)
    widget:free()
    return mask
end

-- Square mask holding `upright` (drawn at _LABEL_OVERSAMPLE times its size)
-- turned 45° clockwise about its centre. Each pixel averages four bilinear samples.
local function rotateLabelMask(upright)
    local sw, sh = upright:getWidth(), upright:getHeight()
    local side   = math.ceil((sw + sh) / _LABEL_OVERSAMPLE * _COS_45) + 2
    local function at(x, y)
        if x < 0 or y < 0 or x >= sw or y >= sh then return 0 end
        return upright:getPixel(x, y):getColor8().a
    end
    local function sample(dx, dy)
        local sx = (dx + dy) * _COS_45 * _LABEL_OVERSAMPLE + sw / 2 - 0.5
        local sy = (dy - dx) * _COS_45 * _LABEL_OVERSAMPLE + sh / 2 - 0.5
        local x, y = math.floor(sx), math.floor(sy)
        if x < -1 or y < -1 or x >= sw or y >= sh then return 0 end
        local fx, fy = sx - x, sy - y
        return (at(x, y)     * (1 - fx) + at(x + 1, y)     * fx) * (1 - fy)
             + (at(x, y + 1) * (1 - fx) + at(x + 1, y + 1) * fx) * fy
    end
    local mask = Blitbuffer.new(side, side, Blitbuffer.TYPE_BB8)
    for j = 0, side - 1 do
        for i = 0, side - 1 do
            local dx, dy = i + 0.5 - side / 2, j + 0.5 - side / 2
            local sum = sample(dx - 0.25, dy - 0.25) + sample(dx + 0.25, dy - 0.25)
                      + sample(dx - 0.25, dy + 0.25) + sample(dx + 0.25, dy + 0.25)
            if sum > 0 then mask:setPixel(i, j, Blitbuffer.Color8(math.floor(sum / 4 + 0.5))) end
        end
    end
    return mask
end

-- Entry: { outline, fill, label }, the coverage masks of the band grown by its
-- outline, of the band and of the label. `outline` and `fill` share a square
-- whose top-right corner is the cover's; `label` is centred on the band.
local function buildRibbonMasks(span, band_thick, border, label, font_sz)
    local outer = band_thick + 2 * border
    local side  = span + math.ceil(outer * _COS_45) + 1
    local function band(thick)
        -- The stroke passes `span` px from the corner along both cover edges
        -- and ends outside the mask.
        return AAPaint.buildMask(side, side, function(mask)
            AAPaint.paintCapsule(mask, side - span - outer - 0.5, -outer - 0.5,
                side + outer - 0.5, span + outer - 0.5, thick, 0, 0, side - 1, side - 1)
        end)
    end
    local upright = buildLabelMask(label, font_sz,
        math.floor((span + band_thick * 2) / _COS_45 * 0.82), band_thick)
    local rotated = rotateLabelMask(upright)
    upright:free()
    return { outline = band(outer), fill = band(band_thick), label = rotated }
end

-- The ribbon leaves the cover's own border uncovered.
function CoverWidgets.paintCornerRibbon(bb, cover_left, cover_right, cover_top, cover_h,
                                        span, band_thick, label, font_sz, color)
    local border = SUIStyle.BADGE_OUTLINE_SZ
    if span <= 0 or band_thick <= 0 then return end
    local key = string.format("%d|%d|%d|%s|%d", span, band_thick, border, label, font_sz)
    local masks = RasterCache.get("ribbon", key, buildRibbonMasks, span, band_thick, border, label, font_sz)

    local frame = SUIStyle.BADGE_BORDER_SZ
    local clip_x0, clip_x1 = cover_left + frame, cover_right - frame
    local clip_y0, clip_y1 = cover_top + frame, cover_top + cover_h - frame
    local function paint(mask, x, y, ink)
        local x0, y0 = math.max(x, clip_x0), math.max(y, clip_y0)
        local w = math.min(x + mask:getWidth(),  clip_x1) - x0
        local h = math.min(y + mask:getHeight(), clip_y1) - y0
        if w > 0 and h > 0 then bb:colorblitFromRGB32(mask, x0, y0, x0 - x, y0 - y, w, h, ink) end
    end

    local fill_color, text_color = SUIStyle.badgeColors(color)
    local band_x = cover_right - masks.outline:getWidth()
    paint(masks.outline, band_x, cover_top, text_color)
    paint(masks.fill,    band_x, cover_top, fill_color)
    local label_off = math.floor((span - masks.label:getWidth()) / 2)
    paint(masks.label, cover_right - span + label_off, cover_top + label_off, text_color)
end

-- Widget wrapper around paintCornerRibbon, for the same reason
-- ProgressBadgeWidget exists above: engines/sui_book_grid.lua builds a
-- widget tree (OverlapGroup) instead of overriding MosaicMenuItem:paintTo()
-- directly like sui_mosaic_badges.lua does, so the ribbon needs a
-- getSize()/paintTo()/handleEvent() shell rather than being painted
-- straight onto an already-known bb/x/y/fw/fh.
--
-- Unlike the rounded-rect badges (which are a small widget placed at a
-- corner offset via overlap_offset), the ribbon has no bounding box of its
-- own — it's a diagonal band drawn across the cover's top-right corner
-- REGION. So this widget's getSize() reports the *entire* cover size
-- (cw × ch) and it must be the OverlapGroup's full-size layer, not offset —
-- callers add it to the overlap group directly, without an overlap_offset,
-- same as cover_widget itself.
local CornerRibbonWidget = {}
CornerRibbonWidget.__index = CornerRibbonWidget

function CornerRibbonWidget:getSize()
    return Geom:new{ w = self.cw, h = self.ch }
end

function CornerRibbonWidget:paintTo(bb, x, y)
    CoverWidgets.paintCornerRibbon(bb, x, x + self.cw, y, self.ch,
        self.span, self.band_thick, self.label, self.font_sz, self.color)
end

-- See ProgressBadgeWidget:handleEvent() above for why this is required —
-- same crash, same fix, same reasoning.
function CornerRibbonWidget:handleEvent()
    return false
end

-- cw/ch: full cover size, NOT an offset/inset — see the class doc comment
-- above for why. span/band_thick/font_sz derivation copied verbatim from
-- sui_mosaic_badges.lua's ribbon call site so both grids draw an
-- identically-proportioned ribbon for the same cover size.
function CoverWidgets.buildCornerRibbonWidget(cw, ch, color, badge_scale, label)
    if cw < 4 or ch < 4 then return nil end
    local cell_min   = math.min(cw, ch)
    local eff_size   = math.max(8, math.floor(cell_min * 0.1694 * (badge_scale or 1.0)))
    local span       = math.floor(eff_size * 2.5)
    local band_thick = math.floor(span * 0.40)
    local font_sz    = math.max(7, math.floor(eff_size * 0.26))
    return setmetatable({
        cw = cw, ch = ch, color = color,
        span = span, band_thick = band_thick,
        font_sz = font_sz, label = label or _("New"),
    }, CornerRibbonWidget)
end

-- Badge body of inner_w × inner_h with corners of `radius`, filled with `bg`,
-- with `content` centred in it and an outline in `fg` around it. The outline is a
-- fill under the body with concentric corners, so it is equally thick all round
-- and both edges blend once.
function CoverWidgets.buildBadgeFrame(inner_w, inner_h, radius, bg, fg, content)
    local border = SUIStyle.BADGE_OUTLINE_SZ
    return Backdrop.RoundedFrame:new{
        dimen      = Geom:new{ w = inner_w + 2 * border, h = inner_h + 2 * border },
        background = fg,
        radius     = radius + border,
        padding    = border,
        Backdrop.RoundedFrame:new{
            background = bg,
            radius     = radius,
            CenterContainer:new{
                dimen = Geom:new{ w = inner_w, h = inner_h },
                content,
            },
        },
    }
end

local function buildRectBadge(text, bold, eff_size, color)
    local font_sz  = math.max(7, math.floor(eff_size * 0.24))
    local pad_h    = math.max(1, math.floor(eff_size * 0.10))
    local pad_v    = math.max(1, math.floor(eff_size * 0.06))
    local corner   = math.max(1, math.floor(eff_size * 0.08))
    local border   = SUIStyle.BADGE_BORDER_SZ

    local bg, fg = SUIStyle.badgeColors(color)

    local tw = TextWidget:new{
        text    = text,
        face    = Font:getFace(SUIStyle.FACE_REGULAR, font_sz),
        bold    = bold or false,
        fgcolor = fg,
        padding = 0,
    }
    local tsz    = tw:getSize()
    local lateral = pad_h * 4
    local inner_h = tsz.h + pad_v * 2
    -- Enforce a square minimum so short labels like "#1" are not tiny slivers.
    local inner_w = math.max(tsz.w + lateral, inner_h)
    local w = inner_w + border * 2
    local h = inner_h + border * 2
    if w < 4 or h < 4 then tw:free(); return nil end
    -- Shared: the label keeps its layout when a tree holding the badge closes.
    tw.onCloseWidget = _noop

    return CoverWidgets.buildBadgeFrame(w, h, corner, bg, fg, tw)
end

function CoverWidgets.buildRectBadgeWidget(text, bold, cell_min, color, new_badge, badge_scale)
    local eff_size = math.max(8, math.floor((cell_min or 40) * 0.15 * (badge_scale or 1.0)))
    local key = string.format("rect|%s|%s|%d|%s", text, tostring(bold), eff_size, colorKey(color))
    return sharedBadge(key, buildRectBadge, text, bold, eff_size, color)
end

-- ── Book pile ─────────────────────────────────────────────────────────────────

-- The pile is a staircase of cards behind the front cover, each one offset
-- down-right by `step`. The visible strip of each card is its body, shaded
-- grey and outlined; the last card also casts the same soft shadow as a single
-- cover (see CoverShadow.paintRect). The shadow is `step` minus the outline,
-- so outline and shadow tile the staircase without gaps. Body and outline
-- fade with depth, so the pile recedes.

-- Body and outline share one fade ramp that drops by a fixed amount per layer,
-- so every card is a constant step lighter than the one in front of it. Depth 1
-- is the layer touching the front cover.
local _PILE_LAYERS    = 2
local _PILE_FADE_STEP = 0.45
local _PILE_STEP      = Screen:scaleBySize(5)

-- Blackness of the body and the outline at depth 1, before fading. Night mode
-- inverts the frame after painting, so the night body base is lower to keep the
-- body dark on screen.
local _PILE_BODY_BASE       = 0.38
local _PILE_BODY_BASE_NIGHT = 0.15
local _PILE_BORDER_BASE     = 0.64

-- Fade factor of a layer: 1 gives its full base colour, 0 gives none.
local function pileFade(depth)
    return 1 - (depth - 1) * _PILE_FADE_STEP
end

-- Interpolates two colours in painted space: t = 1 gives `a`, t = 0 gives `b`.
local function blend8(a, b, t)
    local av, bv = a:getColor8().a, b:getColor8().a
    return Blitbuffer.Color8(math.floor(bv + (av - bv) * t + 0.5))
end

local function pileBodyColor(depth)
    local base = Screen.night_mode and _PILE_BODY_BASE_NIGHT or _PILE_BODY_BASE
    return Blitbuffer.gray(base * pileFade(depth))
end

-- The cover's own outline colour, faded towards the page colour.
local function pileBorderColor(depth)
    return blend8(SUIStyle.COLOR.text_primary, SUIStyle.COLOR.surface,
        _PILE_BORDER_BASE * pileFade(depth))
end

-- Offset between consecutive cards. Always wider than the outline, so the
-- shadow strip has at least one pixel.
local function pileStep(scale)
    return math.max(SUIStyle.BADGE_BORDER_SZ + 1, math.floor(_PILE_STEP * (scale or 1)))
end

local PileWidget = {}
PileWidget.__index = PileWidget

function PileWidget:getSize()
    return Geom:new{ w = self.w, h = self.h }
end

-- The last card's shadow is painted first, then the cards farthest first so
-- nearer ones cover them. Each card is its body, then its outline; the front
-- cover itself is added on top by the caller.
function PileWidget:paintTo(bb, x, y)
    local step   = self.step
    local stroke = SUIStyle.BADGE_BORDER_SZ
    local last   = _PILE_LAYERS * step
    CoverShadow.paintRect(bb, x + last, y + last, self.card_w, self.card_h, self.shadow)
    for depth = _PILE_LAYERS, 1, -1 do
        local lx, ly = x + depth * step, y + depth * step
        bb:paintRect(lx, ly, self.card_w, self.card_h, pileBodyColor(depth))
        bb:paintBorder(lx, ly, self.card_w, self.card_h, stroke, pileBorderColor(depth))
    end
end

-- See ProgressBadgeWidget:handleEvent() above for why this is required —
-- same crash, same fix, same reasoning.
function PileWidget:handleEvent()
    return false
end

-- Total pixels a cover gives up on its right and bottom edges for the pile:
-- one step per layer plus the front cover's shadow.
-- `scale` follows the cover's own scale (1 when omitted).
function CoverWidgets.pileInset(scale)
    return (_PILE_LAYERS + 1) * pileStep(scale) - SUIStyle.BADGE_BORDER_SZ
end

-- Cards behind a cover of cover_w × cover_h. `inset` comes from pileInset();
-- the widget is (cover_w + inset) × (cover_h + inset) and the caller draws
-- the cover at its top-left corner. Without `shadowed` the last card casts no
-- shadow and its room stays empty.
function CoverWidgets.buildPile(cover_w, cover_h, inset, shadowed)
    local stroke = SUIStyle.BADGE_BORDER_SZ
    local step   = math.floor((inset + stroke) / (_PILE_LAYERS + 1))
    if step <= stroke then return nil end
    return setmetatable({
        w = cover_w + inset, h = cover_h + inset,
        card_w = cover_w,    card_h = cover_h,
        step = step,         shadow = shadowed and step - stroke or 0,
    }, PileWidget)
end

-- ── Classic spine ─────────────────────────────────────────────────────────────

-- Two vertical edge lines to the left of the cover, the outer one shorter.
-- Line heights are fractions of the cover's, outermost first, centred on it.
local _SPINE_LINE_H  = { 0.94, 0.97 }
local _SPINE_THICK   = Screen:scaleBySize(3)
local _SPINE_GAP     = Screen:scaleBySize(1)

local SpineWidget = {}
SpineWidget.__index = SpineWidget

function SpineWidget:getSize()
    return Geom:new{ w = self.w, h = self.h }
end

function SpineWidget:paintTo(bb, x, y)
    local color = SUIStyle.COLOR.gray
    local step  = self.thick + self.gap
    for i, frac in ipairs(_SPINE_LINE_H) do
        local line_h = math.floor(self.h * frac)
        bb:paintRect(x + (i - 1) * step, y + math.floor((self.h - line_h) / 2),
            self.thick, line_h, color)
    end
end

-- See ProgressBadgeWidget:handleEvent() above for why this is required —
-- same crash, same fix, same reasoning.
function SpineWidget:handleEvent()
    return false
end

-- Backing descriptor of the classic spine: it takes room on the left only.
-- `scale` follows the cover's own scale (1 when omitted).
local function spineInset(scale)
    scale = scale or 1
    local thick = math.max(1, math.floor(_SPINE_THICK * scale))
    local gap   = math.max(1, math.floor(_SPINE_GAP   * scale))
    return {
        kind = "spine", left = 2 * (thick + gap), right = 0, bottom = 0,
        thick = thick, gap = gap,
    }
end

-- Spine widget for a cover `cover_h` tall; `inset` is a spine descriptor.
-- The cover is drawn to the right of the widget.
function CoverWidgets.buildSpine(cover_h, inset)
    return setmetatable({
        w = inset.left, h = cover_h,
        thick = inset.thick, gap = inset.gap,
    }, SpineWidget)
end

-- ── List cover image ──────────────────────────────────────────────────────────

-- Rendered ImageWidget of a w × h cover buffer, fitted in max_w × max_h. With
-- `uniform` it fills the largest 2:3 box there, stretched as the mosaic's
-- uniform covers are: by up to 50 %, past that only fitted. `disposable`: the
-- widget frees the buffer with itself.
function CoverWidgets.fitCover(bb, w, h, max_w, max_h, uniform, disposable)
    local opts = { image = bb, image_disposable = disposable }
    if uniform then
        local box_w, box_h = max_w, math.floor(max_w * 3 / 2)
        if box_h > max_h then box_w, box_h = math.floor(max_h * 2 / 3), max_h end
        opts.width, opts.height, opts.stretch_limit_percentage = box_w, box_h, 50
    else
        opts.scale_factor = math.min(max_w / w, max_h / h)
    end
    local image = ImageWidget:new(opts)
    image:_render()
    return image
end

-- What sits behind a cover and the room it takes, as
-- { kind, left, right, bottom } in px: the stack in the configured style, or
-- only the shadow of `scope` when the stack is hidden. The pile casts its
-- shadow while the shadow of `scope` is on (`shadowed`). The classic spine
-- replaces the shadow, so it is drawn alone. `scale` follows the cover's own
-- scale (1 when omitted).
function CoverWidgets.backingInset(scope, hide_stack, scale)
    if hide_stack then
        local shadow = SUIStyle.coverShadowOffset(scope, scale)
        return { kind = "shadow", left = 0, right = shadow, bottom = shadow }
    end
    if SUIStyle.getFolderStackStyle() == SUIStyle.FOLDER_STACK_CLASSIC then
        return spineInset(scale)
    end
    local pile = CoverWidgets.pileInset(scale)
    return {
        kind = "pile", left = 0, right = pile, bottom = pile,
        shadowed = SUIStyle.coverShadowEnabled(scope),
    }
end

-- Widget drawn behind a cover of cover_w × cover_h; `inset` comes from
-- backingInset(). The widget starts at the top-left corner of the group the
-- cover is drawn in, `inset.left` px to the left of the cover.
function CoverWidgets.buildBacking(cover_w, cover_h, inset)
    if inset.kind == "spine" then return CoverWidgets.buildSpine(cover_h, inset) end
    if inset.kind == "pile"  then
        return CoverWidgets.buildPile(cover_w, cover_h, inset.bottom, inset.shadowed)
    end
    return CoverShadow.buildWidget(cover_w, cover_h, inset.bottom)
end

-- ── Folder-name label overlay ─────────────────────────────────────────────────

-- Rendered line height per face and size, memoised: measuring costs a full
-- text layout pass.
local _line_h_memo = {}

function CoverWidgets.clearLabelMetricsCache()
    _line_h_memo = {}
end

local function labelLineHeight(face, font_size, bold)
    local key = string.format("%s|%d|%s", tostring(face.orig_font), font_size, tostring(bold))
    local h = _line_h_memo[key]
    if not h then
        local probe = TextBoxWidget:new{
            text  = "Mg",
            face  = face,
            width = Screen:getWidth(),
            bold  = bold,
        }
        h = probe:getLineHeight()
        probe:free(true)
        _line_h_memo[key] = h
    end
    return h
end

-- Folder name as centred text at a fixed `font_size`, capitalised per word.
-- It is bold in the regular face unless `text_style` (a { family, variant }
-- text style, see Config.getTextStyle) gives the face. Names longer than _LABEL_MAX_LINES lines are cut with an ellipsis.
-- Without a `bgcolor` the text is drawn over whatever is already painted;
-- with one it sits on that opaque background.
-- `item` needs only `.text` and a writable `._fc_display_text` cache slot
-- (any table works — sui_mosaic_patches.lua passes the MosaicMenuItem instance
-- so the capitalised/bidi-wrapped text is computed once per item, not once
-- per render).
function CoverWidgets.buildFolderNameWidget(item, available_w, font_size, fgcolor, bgcolor, text_style)
    if not item._fc_display_text then
        local text = item.text
        if text:match("/$") then text = text:sub(1, -2) end
        text = text:gsub("(%S+)", function(w)
            local first = Text.cut(w, 1)
            return Text.upper(first) .. w:sub(#first + 1)
        end)
        item._fc_display_text = BD.directory(text)
    end
    local face, bold = Font:getFace(SUIStyle.FACE_REGULAR, font_size), true
    if text_style then face, bold = SUIStyle.getTextFace(text_style, font_size) end
    local opts   = {
        text      = item._fc_display_text,
        face      = face,
        width     = available_w,
        alignment = "center",
        bold      = bold,
        fgcolor   = fgcolor or SUIStyle.COLOR.text_primary,
        bgcolor   = bgcolor,
    }
    local function build()
        if bgcolor then return TextBoxWidget:new(opts) end
        return UI.makeAlphaTextBox(opts)
    end
    local max_h = _LABEL_MAX_LINES * labelLineHeight(face, font_size, bold)
    local name  = build()
    if name:getSize().h <= max_h then return name end

    name:free(true)
    opts.height                        = max_h
    opts.height_adjust                 = true
    opts.height_overflow_show_ellipsis = true
    return build()
end

-- Returns the label laid over the cover (offset to its position), or nil when
-- disabled. The name is centred in a box that is never thinner than
-- _LABEL_MIN_H_FRAC of the cover; its shape follows the layout (see
-- _LABEL_LAYOUTS). At the bottom it is lifted off the edge so it reads as a
-- strap around the book.
-- `display` is the pre-read settings table:
--   { show_name, label_opacity, label_layout, label_pos, label_color, label_scale,
--     label_style? }   label_style: text style of the name (see buildFolderNameWidget)
function CoverWidgets.buildLabel(item, size, border, display)
    if not display.show_name then return nil end
    local layout   = _LABEL_LAYOUTS[display.label_layout] or _LABEL_LAYOUTS[_DEFAULT_LABEL_LAYOUT]
    local color    = display.label_color
    local bg_color, fg_color
    if color == "dark" or SUIStyle.isPaletteChoice(color) then
        bg_color, fg_color = SUIStyle.badgeColors(color)
    else
        bg_color = Backdrop.toneColor(color == "gray" and Backdrop.TONE.GRAY or Backdrop.TONE.WHITE)
        fg_color = SUIStyle.COLOR.text_primary
    end

    local cover_w  = size.w + border * 2
    local cover_h  = size.h + border * 2
    local inset    = math.floor(cover_w * layout.inset_frac)
    local band_w   = cover_w - inset * 2
    local inner_w  = band_w - border * 2
    local strength = display.label_opacity

    -- Text stays solid while only the background takes the opacity; a fully
    -- opaque background lets the text paint its own.
    local font_size = math.max(8, math.floor(_BASE_DIR_FS * (display.label_scale or 1.0)))
    local name      = CoverWidgets.buildFolderNameWidget(item, inner_w - _LATERAL_PAD * 2,
        font_size, fg_color, strength >= 100 and bg_color or nil, display.label_style)

    local band_h  = math.max(name:getSize().h + (_VERTICAL_PAD + border) * 2,
                             math.floor(cover_h * _LABEL_MIN_H_FRAC))
    local inner_h = band_h - border * 2
    local label = FrameContainer:new{
        width      = band_w,
        height     = band_h,
        padding    = 0,
        bordersize = border,
        OverlapGroup:new{
            dimen = Geom:new{ w = inner_w, h = inner_h },
            Backdrop.BackdropFill:new{
                width = inner_w, height = inner_h, strength = strength, color = bg_color,
            },
            CenterContainer:new{
                dimen = Geom:new{ w = inner_w, h = inner_h },
                name,
            },
        },
    }
    if inset > 0 then
        label = FrameContainer:new{ padding = 0, bordersize = 0, padding_left = inset, label }
    end

    local gap = math.max(Screen:scaleBySize(3), math.floor(cover_h * _LABEL_GAP_FRAC))
    local y
    if display.label_pos == "top" then
        y = layout.lift_top and gap or 0
    elseif display.label_pos == "center" then
        y = math.floor((cover_h - band_h) / 2)
    else
        y = cover_h - band_h - gap
    end
    label.overlap_offset = { 0, math.max(0, y) }
    return label
end

-- ── Folder book-count badge (circle) ─────────────────────────────────────────

-- `cell_dimen` is the full mosaic cell (used for sizing); when absent,
-- cover_dimen is used instead (produces a smaller badge).
-- `opts`: { hidden, scale, color, position }  (position: "bottom" | top-default)
-- `color` is a badge colour choice (see SUIStyle.badgeColors).
-- The badge is anchored to the top-left of its parent group and sized to the
-- cover alone; assembleCoverWidget offsets it past a backing on the left.
function CoverWidgets.buildBadge(mandatory, cover_dimen, cv_scale, cell_dimen, opts)
    opts = opts or {}
    if opts.hidden then return nil end
    local nb_text = mandatory and mandatory:match("(%d+) \u{F016}") or ""
    if nb_text == "" or nb_text == "0" then return nil end

    local badge_scale    = opts.scale or 1.0
    local nb_count       = tonumber(nb_text)
    local size_dimen     = cell_dimen or cover_dimen
    local cell_min       = math.min(size_dimen.w, size_dimen.h)
    local nb_size        = math.max(8, math.floor(cell_min * 0.13 * badge_scale))
    local nb_font_size   = math.max(7, math.floor(nb_size * 0.28))
    local badge_margin   = math.max(1, math.floor(_BADGE_MARGIN_BASE   * cv_scale))
    local badge_margin_r = math.max(1, math.floor(_BADGE_MARGIN_R_BASE * cv_scale))
    local bg_color, fg_color = SUIStyle.badgeColors(opts.color)

    local tw = TextWidget:new{
        text    = tostring(math.min(nb_count, 99)),
        face    = Font:getFace(SUIStyle.FACE_REGULAR, nb_font_size),
        fgcolor = fg_color,
        bold    = true,
    }
    -- Optical centring of the digits.
    local paint_text = tw.paintTo
    tw.paintTo = function(self, bb, x, y) paint_text(self, bb, x, y + 1) end

    local badge = CoverWidgets.buildBadgeFrame(nb_size, nb_size, math.floor(nb_size / 2), bg_color, fg_color, tw)

    local inner = RightContainer:new{
        dimen = Geom:new{ w = cover_dimen.w, h = badge:getSize().h + badge_margin },
        FrameContainer:new{
            padding       = 0,
            padding_right = badge_margin_r,
            bordersize    = 0,
            badge,
        },
    }

    if opts.position == "bottom" then
        return BottomContainer:new{
            dimen          = cover_dimen,
            padding_bottom = badge_margin,
            inner,
        }
    else
        return TopContainer:new{
            dimen         = cover_dimen,
            padding_top   = badge_margin,
            inner,
        }
    end
end

-- ── Shared geometry helper ────────────────────────────────────────────────────

-- Computes the four values every cover-building function needs: the cover's
-- border, the backing inset (see backingInset; zero-sized when there is
-- neither a stack nor a shadow) and the largest cover that still leaves room
-- for both. self.height is already reduced by the caption strip in
-- sui_mosaic_patches.lua's init before this is called, so it must
-- NOT be subtracted again.
function CoverWidgets.computeCellGeometry(item, hide_stack)
    local border  = SUIStyle.BADGE_BORDER_SZ
    local backing = CoverWidgets.backingInset(SUIStyle.SHADOW_LIBRARY, hide_stack)
    return border, backing,
        item.width  - backing.left - backing.right - border * 2,
        item.height - backing.bottom - border * 2
end

-- ── Cover assembly helper ─────────────────────────────────────────────────────

-- Places `widget` at `x` inside an OverlapGroup, keeping its vertical offset.
local function shiftRight(widget, x)
    local offset = widget.overlap_offset
    widget.overlap_offset = { x, offset and offset[2] or 0 }
end

-- Wraps any pre-built content_widget with the backing (pile, spine or shadow),
-- overlays the folder-name label and item-count badge, and centres the whole
-- in the mosaic cell. The cover, label and badge sit `backing.left` px into
-- the group; a left-hand backing hangs out of the cover, which stays centred
-- as long as the cell has room for both. Right-to-left layouts mirror the badge
-- alone: the backing is on the same side of the cover either way.
-- cv_scale is derived from cover_h here so callers don't have to compute it.
-- Must be defined before buildQuadCover, which calls it.
function CoverWidgets.assembleCoverWidget(item, content_widget, size, border, backing, display)
    local cover_dimen = Geom:new{ w = size.w + border * 2, h = size.h + border * 2 }
    local group_dimen = Geom:new{
        w = cover_dimen.w + backing.left + backing.right,
        h = cover_dimen.h + backing.bottom,
    }
    local cell_dimen  = Geom:new{ w = item.width, h = item.height }
    local cv_scale    = math.max(0.1, math.floor((cover_dimen.h / _BASE_COVER_H) * 10) / 10)

    local overlap = OverlapGroup:new{ dimen = group_dimen, allow_mirroring = false }
    local behind  = CoverWidgets.buildBacking(cover_dimen.w, cover_dimen.h, backing)
    if behind then overlap[#overlap + 1] = behind end
    shiftRight(content_widget, backing.left)
    overlap[#overlap + 1] = content_widget

    local label = CoverWidgets.buildLabel(item, size, border, display)
    if label then
        shiftRight(label, backing.left)
        overlap[#overlap + 1] = label
    end
    local badge = CoverWidgets.buildBadge(item.mandatory, cover_dimen, cv_scale, cell_dimen, display.badge)
    if badge then
        shiftRight(badge, backing.left)
        overlap[#overlap + 1] = badge
    end

    overlap.overlap_offset = {
        math.max(0, math.floor((item.width - group_dimen.w) / 2) - math.floor(backing.left / 2)),
        math.floor((item.height - group_dimen.h) / 2),
    }
    return OverlapGroup:new{ dimen = cell_dimen, allow_mirroring = false, overlap }
end

-- Free the previous widget and assign the new one. A cell is processed once
-- its cover is `complete` (the default); an incomplete one stays in the menu's
-- periodic update pass, which only drops items reporting their info as found.
function CoverWidgets.installWidget(item, widget, complete)
    complete = complete ~= false
    item._foldercover_processed = complete
    item.bookinfo_found = complete
    if item._underline_container[1] then item._underline_container[1]:free() end
    item._underline_container[1] = widget
end

-- ── 2×2 quad cover ───────────────────────────────────────────────────────────

-- Pure 2×2 grid geometry: dimensions of the 4 quadrants (the 2nd/4th can
-- be 1px larger than the 1st/3rd when w-sep or h-sep is odd) and the
-- separator's thickness. Extracted so that anyone who needs to preload a cover
-- already at the exact size of each quadrant (e.g. Config.getCoverBB) can do so
-- without duplicating this calculation — see sui_module_collections.lua ("Cover Style: Quad").
function CoverWidgets.computeQuadCellSizes(w, h)
    local sep = math.max(1, Screen:scaleBySize(1))
    local half_w  = math.floor((w - sep) / 2)
    local half_w2 = w - sep - half_w
    local half_h  = math.floor((h - sep) / 2)
    local half_h2 = h - sep - half_h
    return half_w, half_h, half_w2, half_h2, sep
end

-- Pure 2×2 cover collage: 4 images (or empty-fill placeholders) separated by
-- thin lines, wrapped in a bordered FrameContainer of w×h plus `border` on
-- every side. No pile, no label, no badge, no dependency on a mosaic
-- `item`/`display` — safe to call from any context that just wants a
-- quad-cover thumbnail of a given size (e.g. sui_module_collections.lua's
-- "Cover Style: Quad").
--
-- img_list: up to 4 entries, each { file = <path> } or { data = <blitbuffer> },
--           with owned = true when the grid is to free the bitmap.
--           Missing/nil entries render as an empty (white) slot so the
--           separator lines stay visible instead of the grid collapsing.
-- Returns:
--   1. FrameContainer widget, sized w×h (including border).
--   2. cells: array of the 4 CenterContainer quadrants (each cells[i][1] is
--      the current ImageWidget/placeholder) — callers that need to swap a
--      cover in later (async cache poll) can assign cells[i][1] directly.
function CoverWidgets.buildQuadGrid(img_list, w, h, border)
    local half_w, half_h, half_w2, half_h2, sep = CoverWidgets.computeQuadCellSizes(w, h)

    local cells = {}
    for i = 1, 4 do
        local c  = img_list[i]
        local cw = (i == 1 or i == 3) and half_w or half_w2
        local ch = (i == 1 or i == 2) and half_h or half_h2
        if c then
            local img_opts = { width = cw, height = ch }
            if c.file  then img_opts.file  = c.file  end
            -- A bitmap is freed with its widget only when the caller hands it
            -- over; the others belong to a cover cache.
            if c.data  then
                img_opts.image            = c.data
                img_opts.image_disposable = c.owned == true
            end
            local image = ImageWidget:new(img_opts)
            -- Only a rendered image frees its bitmap, and the cell may be
            -- replaced before it is drawn.
            if img_opts.image_disposable then image:_render() end
            cells[i] = CenterContainer:new{ dimen = Geom:new{ w = cw, h = ch }, image }
        else
            -- Empty slot: white fill keeps separator lines visible.
            -- A child widget is required so FrameContainer:getSize() doesn't crash.
            cells[i] = CenterContainer:new{
                dimen = Geom:new{ w = cw, h = ch },
                VerticalSpan:new{ width = 1 },
            }
        end
    end

    local sep_color = SUIStyle.COLOR.gray_soft
    local grid = FrameContainer:new{
        padding    = 0,
        bordersize = border,
        VerticalGroup:new{
            HorizontalGroup:new{
                cells[1],
                LineWidget:new{ background = sep_color, dimen = Geom:new{ w = sep, h = half_h } },
                cells[2],
            },
            LineWidget:new{ background = sep_color, dimen = Geom:new{ w = w, h = sep } },
            HorizontalGroup:new{
                cells[3],
                LineWidget:new{ background = sep_color, dimen = Geom:new{ w = sep, h = half_h2 } },
                cells[4],
            },
        },
    }
    return grid, cells
end

-- Returns the OverlapGroup widget for the 2×2 grid assembled into a mosaic
-- cell (pile + folder-name label + item-count badge), or nil when no covers
-- are available. Defined after assembleCoverWidget (which it calls).
function CoverWidgets.buildQuadCover(item, img_list, border, backing, max_img_w, max_img_h, display)
    local ratio = 2 / 3
    local img_w, img_h
    if max_img_w / max_img_h > ratio then
        img_h = max_img_h; img_w = math.floor(max_img_h * ratio)
    else
        img_w = max_img_w; img_h = math.floor(max_img_w / ratio)
    end

    local grid = CoverWidgets.buildQuadGrid(img_list, img_w, img_h, border)

    local size = Geom:new{ w = img_w, h = img_h }
    return CoverWidgets.assembleCoverWidget(item, grid, size, border, backing, display)
end

-- Pause badge: a disc of diameter `d` with two bars, in the badge colour
-- `color` (see SUIStyle.badgeColors), and an outline around it. Painted
-- straight into the buffer.
local _PauseBadge
function CoverWidgets.buildPauseBadge(d, color)
    if not _PauseBadge then
        local Widget = require("ui/widget/widget")
        _PauseBadge = Widget:extend{}
        function _PauseBadge:paintTo(bb, x, y)
            self.dimen.x, self.dimen.y = x, y
            local d, border = self.d, SUIStyle.BADGE_OUTLINE_SZ
            local fill, ink = SUIStyle.badgeColors(self.color)
            AAPaint.fillPill(bb, x, y, d + 2 * border, d + 2 * border, ink, 255)
            x, y = x + border, y + border
            AAPaint.fillPill(bb, x, y, d, d, fill, 255)
            local bar_w = math.max(2, math.floor(d * 0.14))
            local bar_h = math.floor(d * 0.44)
            local gap   = math.max(2, math.floor(d * 0.14))
            local left  = x + math.floor((d - 2 * bar_w - gap) / 2)
            local top   = y + math.floor((d - bar_h) / 2)
            AAPaint.fillRect(bb, left, top, bar_w, bar_h, ink, 255)
            AAPaint.fillRect(bb, left + bar_w + gap, top, bar_w, bar_h, ink, 255)
        end
    end
    local size = d + 2 * SUIStyle.BADGE_OUTLINE_SZ
    return _PauseBadge:new{ dimen = Geom:new{ w = size, h = size }, d = d, color = color }
end

return CoverWidgets
