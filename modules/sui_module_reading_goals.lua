-- Reading Goals module: annual, monthly, daily, daily pages and weekly reading
-- days progress with tap-to-set dialogs.
-- Layouts: Default (bar + detail), Compact (single inline row), Rings (circular progress).

local CenterContainer = require("ui/widget/container/centercontainer")
local Device          = require("device")
local Font            = require("ui/font")
local FrameContainer  = require("ui/widget/container/framecontainer")
local Geom            = require("ui/geometry")
local GestureRange    = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local InputContainer  = require("ui/widget/container/inputcontainer")
local LeftContainer   = require("ui/widget/container/leftcontainer")
local LineWidget      = require("ui/widget/linewidget")
local OverlapGroup    = require("ui/widget/overlapgroup")
local RightContainer  = require("ui/widget/container/rightcontainer")
local TextWidget      = require("ui/widget/textwidget")
local UIManager       = require("ui/uimanager")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Screen          = Device.screen
local _ = require("infra/sui_i18n").translate
local N_ = require("infra/sui_i18n").ngettext
local logger          = require("logger")
local Config          = require("infra/sui_config")
local Text            = require("infra/sui_text")
local T               = require("ffi/util").template
local SectionLabel    = require("engines/sui_section_label")
local AAPaint         = require("infra/sui_aa_paint")

local UI           = require("infra/sui_core")
local SUISettings  = require("infra/sui_store")
local Goals        = require("infra/sui_goals")
local GoalPace     = require("infra/stats/sui_stats_goal_pace")
local DateNames    = require("infra/sui_datenames")
local ManualBooks  = require("features/sui_manual_books")
local SUIStyle     = require("features/sui_style")
local Chrome       = require("features/sui_module_chrome")
local PAD          = UI.PAD
local PAD2         = UI.PAD2
local LABEL_H      = UI.LABEL_H

-- Colours

-- Default layout base dimensions (scaled at render time via _scaledDims)
local _BASE_ROW_FS  = SUIStyle.FS_BODY     -- 18: row text
local _BASE_SUB_FS  = SUIStyle.FS_DETAIL   -- 15: sub text
local _BASE_ROW_H   = Screen:scaleBySize(16)
local _BASE_SUB_H   = Screen:scaleBySize(16)
local _BASE_SUB_GAP = Screen:scaleBySize(2)
local _BASE_ROW_GAP = Screen:scaleBySize(18)
local _BASE_BAR_H   = SUIStyle.PROGRESS_BAR_H
local _BASE_LBL_W   = Screen:scaleBySize(44)
local _BASE_COL_GAP = Screen:scaleBySize(8)
local _BASE_BOT_PAD = Screen:scaleBySize(18)

-- Shown in place of a percentage when no goal is set.
local NO_GOAL_TEXT  = "—"

-- Compact layout reuses the same _BASE_* constants as the default layout —
-- _compactDims(scale) just applies them at a different scale. Callers
-- already multiply scale by ctx.landscape_factor before it reaches here.

local function _openFinishedBooks()
    require("screens/sui_stats_launcher").open("finished_books")
end

-- Rounds a fraction to a whole percentage. Mirrors SH.pctStr from
-- module_books_shared; duplicated here to avoid loading that module just
-- for formatting.
local function _pctStr(pct)
    return string.format("%.0f%%", (pct or 0) * 100)
end

-- Text elements with a user-selectable font family and size scale.
--   label   year / month / day name
--   value   percentage
--   detail  progress detail (x of y)
local TEXT_ELEMS = { "label", "value", "detail" }

-- Id of the original module, the bare instance (see makeInstance).
local BASE_ID = "reading_goals"

local function _elemFs(base, min_fs, scale, style)
    return math.max(min_fs, math.floor(base * scale * (style and style.scale or 1)))
end

-- Sets the font faces and the text styles on a dims table.
-- Returns `d`.
local function _applyFaces(d, styles, label_fs, value_fs, detail_fs)
    d.styles   = styles
    d.face_lbl, d.bold_lbl = SUIStyle.getTextFace(styles.label,  label_fs)
    d.face_pct, d.bold_pct = SUIStyle.getTextFace(styles.value,  value_fs)
    d.face_det, d.bold_det = SUIStyle.getTextFace(styles.detail, detail_fs)
    return d
end

local function _compactDims(scale, styles)
    scale = scale or 1.0
    local label_fs  = _elemFs(_BASE_ROW_FS, 7, scale, styles and styles.label)
    local value_fs  = _elemFs(_BASE_ROW_FS, 7, scale, styles and styles.value)
    local detail_fs = _elemFs(_BASE_SUB_FS, 6, scale, styles and styles.detail)
    return _applyFaces({
        row_fs   = label_fs,
        sub_fs   = detail_fs,
        row_h    = math.max(8, math.floor(_BASE_ROW_H   * scale)),
        row_gap  = math.max(4, math.floor(_BASE_ROW_GAP * scale)),
        bar_h    = math.max(1, math.floor(_BASE_BAR_H   * scale)),
        lbl_w    = math.max(20, math.floor(_BASE_LBL_W  * scale)),
        col_gap  = math.max(2, math.floor(_BASE_COL_GAP * scale)),
    }, styles, label_fs, value_fs, detail_fs)
end

local function _getYearStr()  return os.date("%Y") end
local function _getMonthStr()
    local t = os.date("*t")
    return DateNames.monthShort()[t.month] or os.date("%b")
end

-- Settings key suffixes, under pfx .. instance id (see M.setting_suffixes).
local ELEM_ORDER_SUFFIX = "_elem_order"
-- Rings layout appearance.
-- RING_CONTENT: where the x/z detail text is drawn —
--   "inside"  (default) inside the ring hole, under the percentage
--   "outside" below the ring, above the year/month/day label
-- RING_ALIGN: horizontal alignment of the row of ring cards.
local RING_CONTENT_SUFFIX = "_ring_content"
local RING_ALIGN_SUFFIX   = "_ring_align"
local RING_CONTENT_VALUES = { "inside", "outside" }
-- Pace (mark and progress against it) on the rows, off by default.
local SHOW_PACE_SUFFIX = "_show_pace"

-- Settings the original module keeps in global keys ("simpleui_reading_goals"
-- .. suffix), shared by every screen. Another instance stores them under
-- pfx .. instance id .. suffix and reads the global value while it has none.
local SHOW_SUFFIX       = "_show_"       -- .. goal kind: goal visible
local LAYOUT_SUFFIX     = "_layout"      -- "default" | "compact" | "rings"
-- Ring colour style: "flat" (default, matches progress-bar track/fill) or
-- "transparent" (legacy alpha-mask stroke). Hidden — not exposed in menus.
local RING_STYLE_SUFFIX = "_ring_style"

local function _globalKey(suffix) return "simpleui_" .. BASE_ID .. suffix end

local function _readShared(id, pfx, suffix)
    local v
    if id ~= BASE_ID then v = SUISettings:readSetting(pfx .. id .. suffix) end
    if v == nil then v = SUISettings:readSetting(_globalKey(suffix)) end
    return v
end

local function _saveShared(id, pfx, suffix, v)
    SUISettings:saveSetting(id == BASE_ID and _globalKey(suffix) or pfx .. id .. suffix, v)
end

local function getRingContent(id, pfx)
    return Config.readChoice(pfx .. id .. RING_CONTENT_SUFFIX, RING_CONTENT_VALUES, "inside")
end

local function getRingAlign(id, pfx) return Config.getAlignment(pfx .. id .. RING_ALIGN_SUFFIX) end

local function getShowPace(id, pfx) return SUISettings:readSetting(pfx .. id .. SHOW_PACE_SUFFIX) == true end

local function getLayout(id, pfx)
    local v = _readShared(id, pfx, LAYOUT_SUFFIX)
    if v == "cards" then v = "rings" end  -- renamed layout id
    if v == "compact" or v == "rings" then return v end
    return "default"
end

local function getRingStyle(id, pfx)
    if _readShared(id, pfx, RING_STYLE_SUFFIX) == "transparent" then return "transparent" end
    return "flat"
end
-- Goals shown only once turned on; the others are shown unless turned off.
local HIDDEN_BY_DEFAULT = { pages_daily = true, days_weekly = true }
local function isGoalShown(id, pfx, kind)
    local v = _readShared(id, pfx, SHOW_SUFFIX .. kind)
    if v == nil then return not HIDDEN_BY_DEFAULT[kind] end
    return v ~= false
end
local function setGoalShown(id, pfx, kind, v) _saveShared(id, pfx, SHOW_SUFFIX .. kind, v) end

-- Goal kinds, as a set.
local IS_KIND = {}
for _i, kind in ipairs(Goals.IDS) do IS_KIND[kind] = true end

-- Display order of every goal kind, hidden ones included. Kinds missing from
-- the stored order are appended so new goals appear in existing installs.
local function _getElemOrder(id, pfx)
    local saved = SUISettings:readSetting((pfx or "simpleui_hs_") .. id .. ELEM_ORDER_SUFFIX)
    local seen, result = {}, {}
    if type(saved) == "table" then
        for _, v in ipairs(saved) do
            if IS_KIND[v] and not seen[v] then
                seen[v] = true
                result[#result + 1] = v
            end
        end
    end
    for _, v in ipairs(Goals.IDS) do
        if not seen[v] then result[#result + 1] = v end
    end
    return result
end

local function _saveElemOrder(id, pfx, order)
    SUISettings:saveSetting(pfx .. id .. ELEM_ORDER_SUFFIX, order)
end

-- Stats cache and per-module fetch logic have been moved to
-- infra/stats/sui_stats_provider.lua (SP). The provider runs one
-- consolidated DB query covering today, 7-day avg, year total, and all-time
-- total, plus a single sidecar scan for books_year + books_total together.
-- build() reads ctx.stats.* — no DB or cache logic here.

-- _lbl_w_cache holds measured text widths per face, then per text. It depends
-- on the font, not on stats data. Faces are shared per font family and size,
-- so a different size or family never hits a stale entry; weak keys let
-- entries of discarded faces go away.
-- Declared before _invalidateLblCache so the upvalue is properly in scope.
-- Cleared by M.invalidateCache().
local function _newLblCache()
    return setmetatable({}, { __mode = "k" })
end
local _lbl_w_cache = _newLblCache()
local function _invalidateLblCache()
    _lbl_w_cache = _newLblCache()
end


-- Computes all layout metrics for the default layout at the given scale factor.
-- Pre-resolves font faces so buildGoalRow doesn't look them up on every render.
local function _scaledDims(scale, styles)
    scale = scale or 1.0
    local row_h     = math.max(8,  math.floor(_BASE_ROW_H   * scale))
    local sub_h     = math.max(8,  math.floor(_BASE_SUB_H   * scale))
    local sub_gap   = math.max(1,  math.floor(_BASE_SUB_GAP * scale))
    local bot_pad   = math.max(4,  math.floor(_BASE_BOT_PAD * scale))
    local label_fs  = _elemFs(_BASE_ROW_FS, 7, scale, styles and styles.label)
    local value_fs  = _elemFs(_BASE_ROW_FS, 7, scale, styles and styles.value)
    local detail_fs = _elemFs(_BASE_SUB_FS, 6, scale, styles and styles.detail)
    return _applyFaces({
        row_fs     = label_fs,
        sub_fs     = detail_fs,
        row_h      = row_h,
        sub_h      = sub_h,
        sub_gap    = sub_gap,
        row_gap    = math.max(4,  math.floor(_BASE_ROW_GAP * scale)),
        bar_h      = math.max(1,  math.floor(_BASE_BAR_H   * scale)),
        lbl_w      = math.max(20, math.floor(_BASE_LBL_W   * scale)),
        col_gap    = math.max(2,  math.floor(_BASE_COL_GAP * scale)),
        bot_pad    = bot_pad,
        pct_w      = math.max(16, math.floor(Screen:scaleBySize(32) * scale)),
        min_bar_w  = math.max(20, math.floor(Screen:scaleBySize(40) * scale)),
        goal_row_h = row_h + sub_gap + sub_h + bot_pad,
    }, styles, label_fs, value_fs, detail_fs)
end

-- Room kept around each goal's tap area for the D-pad focus frame, which is
-- drawn inside that area; none on devices without a D-pad.
local function _focusPad()
    return Device:hasDPad() and Screen:scaleBySize(6) or 0
end

-- Returns total pixel height for n compact rows including inter-row gap.
-- Accepts a dims table from _compactDims() so it uses current screen geometry.
local function _compactRowsHeight(n, cd)
    return n * (cd.row_h + 2 * _focusPad()) + math.max(0, n - 1) * cd.row_gap
end

-- Measures the rendered width of each active label using the given face and
-- returns the smallest lbl_w that fits all of them, with a minimum floor.
-- Called once per build so both rows share the same column width.
local function _measureLblW(labels, face, bold, floor_w)
    local max_w   = 0
    local widths  = _lbl_w_cache[face]
    if not widths then
        widths = {}
        _lbl_w_cache[face] = widths
    end
    for _, lbl in ipairs(labels) do
        local key    = tostring(lbl)
        local cached = widths[key]
        if not cached then
            local tw = TextWidget:new{ text = lbl, face = face, bold = bold }
            cached   = tw:getSize().w
            tw:free()
            widths[key] = cached
        end
        if cached > max_w then max_w = cached end
    end
    return math.max(max_w, floor_w)
end

-- Re-measures the widest visible percentage across group.rows and stores it in
-- group.pct_w. Returns true when the shared column width changed.
local function _remeasurePctW(group, face, bold)
    local pct_strs = {}
    for _, r in ipairs(group.rows) do
        local pct_str = r.state.pct_str
        pct_strs[#pct_strs + 1] = pct_str ~= "" and pct_str or NO_GOAL_TEXT
    end
    local w = _measureLblW(pct_strs, face, bold, group.pct_floor_w)
    if w == group.pct_w then return false end
    group.pct_w = w
    return true
end

-- Progress bar w x h at `pct` with a tick at the pace `mark` (share of the goal
-- expected by now, nil = none). The tick sticks out of the bar on both sides
-- by the style's overhang, scaled with the bar thickness.
local function _goalBar(w, pct, h, mark, ink)
    local bar = UI.progressBar(w, pct, h, ink.bar_fg, ink.bar_bg)
    if not mark then return bar end
    local mark_w = SUIStyle.PROGRESS_MARK_W
    local over   = math.max(1, math.floor(SUIStyle.PROGRESS_MARK_OVER * h / SUIStyle.PROGRESS_BAR_H))
    local mark_x = math.max(0, math.min(math.floor(mark * w), w - mark_w))
    local holder = WidgetContainer:new{ dimen = Geom:new{ w = w, h = h }, bar }
    function holder:paintTo(bb, x, y)
        self[1]:paintTo(bb, x, y)
        AAPaint.fillRect(bb, x + mark_x, y - over, mark_w, h + 2 * over, ink.blk, 255)
    end
    return holder
end

local function _buildInnerCompact(inner_w, lbl_w, group, label_str, pct, pct_str, detail_str, mark, cd, ink)
    local ROW_H          = cd.row_h
    local LBL_BAR_GAP    = cd.col_gap
    local BAR_PCT_GAP    = cd.col_gap
    local PCT_DETAIL_GAP = cd.col_gap
    local PCT_W          = group.pct_w
    local detail_w       = group.detail_w
    -- The detail column is as wide as its measured text; the bar takes the rest.
    local fixed     = lbl_w + LBL_BAR_GAP + BAR_PCT_GAP + PCT_W + PCT_DETAIL_GAP
    local min_bar_w = Screen:scaleBySize(40)
    local bar_w     = math.max(min_bar_w, inner_w - fixed - detail_w)
    -- When the bar is at its minimum the detail text is ellipsized to what is left.
    local DETAIL_W  = math.max(0, math.min(detail_w, inner_w - fixed - bar_w))

    local function vcenter_left(child, col_w)
        return LeftContainer:new{ dimen = Geom:new{ w = col_w, h = ROW_H }, child }
    end
    local function vcenter_right(child, col_w)
        return RightContainer:new{ dimen = Geom:new{ w = col_w, h = ROW_H }, child }
    end

    return HorizontalGroup:new{
        align = "center",
        vcenter_left(UI.makeColoredText{
            text    = label_str,
            face    = cd.face_lbl,
            bold    = cd.bold_lbl,
            fgcolor = ink.blk,
        }, lbl_w),
        HorizontalSpan:new{ width = LBL_BAR_GAP },
        vcenter_left(_goalBar(bar_w, pct, cd.bar_h, mark, ink), bar_w),
        HorizontalSpan:new{ width = BAR_PCT_GAP },
        -- Values are right-aligned; the no-goal placeholder is centred.
        (pct_str ~= "" and RightContainer or CenterContainer):new{
            dimen = Geom:new{ w = PCT_W, h = ROW_H },
            UI.makeColoredText{
                text    = pct_str ~= "" and pct_str or NO_GOAL_TEXT,
                face    = cd.face_pct,
                bold    = cd.bold_pct,
                fgcolor = ink.blk,
            },
        },
        HorizontalSpan:new{ width = PCT_DETAIL_GAP },
        DETAIL_W > 0 and vcenter_right(UI.makeColoredText{
            text      = detail_str,
            face      = cd.face_det,
            bold      = cd.bold_det,
            fgcolor   = ink.sub,
            max_width = DETAIL_W,
        }, DETAIL_W) or HorizontalSpan:new{ width = 0 },
    }
end

-- Wraps a frame in a tappable InputContainer that fires on_tap when the row
-- is tapped anywhere within its bounds. Returns the frame unchanged when
-- on_tap is nil (rows without a settings dialog, e.g. read-only summaries).
local function _wrapTappable(frame, w, h, on_tap)
    if not on_tap then return frame end
    local pad = _focusPad()
    if pad > 0 then
        frame = FrameContainer:new{ bordersize = 0, padding = pad, margin = 0, frame }
    end
    local tappable = InputContainer:new{
        dimen   = Geom:new{ w = w + 2 * pad, h = h + 2 * pad },
        [1]     = frame,
        _on_tap = on_tap,
    }
    tappable.ges_events = {
        TapGoalRow = {
            GestureRange:new{ ges = "tap", range = function() return tappable.dimen end },
        },
    }
    function tappable:onTapGoalRow()
        if self._on_tap then self._on_tap() end
        return true
    end
    return tappable
end

-- Builds a single inline row: Label [bar] XX%  detail
-- Used by the Compact layout. All elements are horizontally laid out and vertically centred.
-- lbl_w is pre-computed by _measureLblW so both rows share the same column width.
local function buildCompactGoalRow(inner_w, lbl_w, group, label_str, pct, pct_str, detail_str, mark, on_tap, cd, ink)
    local state = { pct = pct, pct_str = pct_str, detail = detail_str, mark = mark }
    local frame = FrameContainer:new{
        bordersize = 0, padding = 0,
        dimen      = Geom:new{ w = inner_w, h = cd.row_h },
    }
    local function rebuild()
        frame[1] = _buildInnerCompact(inner_w, lbl_w, group, label_str,
            state.pct, state.pct_str, state.detail, state.mark, cd, ink)
    end
    rebuild()
    group.rows[#group.rows + 1] = { state = state, rebuild = rebuild }

    -- The percentage and detail columns are shared: when either widest text
    -- changes, every row is rebuilt so the bars stay aligned.
    local update_fn = function(new_pct, new_pct_str, new_detail_str, new_mark)
        state.pct, state.pct_str, state.detail, state.mark = new_pct, new_pct_str, new_detail_str, new_mark
        local pct_changed = _remeasurePctW(group, cd.face_pct, cd.bold_pct)
        local details = {}
        for _, r in ipairs(group.rows) do
            if r.state.detail ~= "" then details[#details + 1] = r.state.detail end
        end
        local w = _measureLblW(details, cd.face_det, cd.bold_det, 0)
        local detail_changed = w ~= group.detail_w
        group.detail_w = w
        if pct_changed or detail_changed then
            for _, r in ipairs(group.rows) do r.rebuild() end
        else
            rebuild()
        end
    end

    return _wrapTappable(frame, inner_w, cd.row_h, on_tap), update_fn
end

local function _buildInnerDefault(inner_w, label_str, pct, pct_str, detail_str, mark, d, ink)
    local PCT_W       = d.pct_w
    local LBL_BAR_GAP = d.col_gap
    local BAR_PCT_GAP = d.col_gap
    local available   = inner_w - d.lbl_w - LBL_BAR_GAP - BAR_PCT_GAP - PCT_W
    if available < d.min_bar_w then
        available = d.min_bar_w
        PCT_W = math.max(0, inner_w - d.lbl_w - LBL_BAR_GAP - BAR_PCT_GAP - available)
    end
    local bar_w = available
    local label_widget = UI.makeColoredText{
        text    = label_str,
        face    = d.face_lbl,
        bold    = d.bold_lbl,
        fgcolor = ink.blk,
    }
    local pct_widget = UI.makeColoredText{
        text    = pct_str ~= "" and pct_str or NO_GOAL_TEXT,
        face    = d.face_pct,
        bold    = d.bold_pct,
        fgcolor = ink.blk,
    }
    local pct_size = pct_widget:getSize()
    return VerticalGroup:new{
        align = "left",
        HorizontalGroup:new{
            align = "center",
            LeftContainer:new{
                dimen = Geom:new{ w = d.lbl_w, h = label_widget:getSize().h },
                label_widget,
            },
            HorizontalSpan:new{ width = LBL_BAR_GAP },
            _goalBar(bar_w, pct, d.bar_h, mark, ink),
            HorizontalSpan:new{ width = BAR_PCT_GAP },
            -- Shared column, never narrower than its text: values are
            -- right-aligned, the no-goal placeholder is centred.
            (pct_str ~= "" and RightContainer or CenterContainer):new{
                dimen = Geom:new{ w = math.max(PCT_W, pct_size.w), h = pct_size.h },
                pct_widget,
            },
        },
        VerticalSpan:new{ width = d.sub_gap },
        UI.makeColoredText{
            text      = detail_str,
            face      = d.face_det,
            bold      = d.bold_det,
            fgcolor   = ink.sub,
            max_width = inner_w,
            truncate_with_ellipsis = true,
        },
    }
end

-- Builds a two-line goal row: label + bar + pct on the first line, detail text below.
-- Used by the Default layout. Accepts a pre-computed dims table from _scaledDims.
local function buildGoalRow(inner_w, label_str, pct, pct_str, detail_str, mark, on_tap, d, ink)
    local state = { pct = pct, pct_str = pct_str, detail = detail_str, mark = mark }
    local frame = FrameContainer:new{
        bordersize     = 0,
        padding        = 0,
        padding_bottom = d.bot_pad,
    }
    local function rebuild()
        frame[1] = _buildInnerDefault(inner_w, label_str,
            state.pct, state.pct_str, state.detail, state.mark, d, ink)
    end
    rebuild()
    d.rows[#d.rows + 1] = { state = state, rebuild = rebuild }

    -- The percentage column is shared: when the widest percentage changes,
    -- every row is rebuilt so the bars stay aligned.
    local update_fn = function(new_pct, new_pct_str, new_detail_str, new_mark)
        state.pct, state.pct_str, state.detail, state.mark = new_pct, new_pct_str, new_detail_str, new_mark
        if _remeasurePctW(d, d.face_pct, d.bold_pct) then
            for _, r in ipairs(d.rows) do r.rebuild() end
        else
            rebuild()
        end
    end

    return _wrapTappable(frame, inner_w, d.goal_row_h, on_tap), update_fn
end

-- ---------------------------------------------------------------------------
-- Rings layout: one card per active goal with a progress ring.
-- Sizing is relative to screen width: each card ≤ 25%, gap = 5% between cards.
-- Content only — no frame, no solid background (wallpaper shows through).
-- Rings are blitted from cached coverage masks (AAPaint.ringMask).
-- ---------------------------------------------------------------------------

-- Ring stroke as a fraction of outer radius — higher = smaller centre hole.
local _RING_THICK_FRAC = 0.165

-- Gap between the module's section label and the ring row.
local _RING_TOP_GAP_BASE = Screen:scaleBySize(20)

local _BASE_CARD_PCT_FS = SUIStyle.FS_BODY     -- ~18
local _BASE_CARD_LBL_FS = SUIStyle.FS_DETAIL   -- ~15
local _BASE_CARD_DET_FS = math.max(12, (SUIStyle.FS_DETAIL or 15) - 2)

-- scale: module scale (ring geometry). text_scale: independent text size
-- (ring hole % / detail / under-ring label). Both default to 1.0.
local function _cardsDims(scale, text_scale, styles)
    scale = scale or 1.0
    local ts = (text_scale or 1.0) * scale
    local pct_fs = _elemFs(_BASE_CARD_PCT_FS, 9, ts, styles and styles.value)
    local lbl_fs = _elemFs(_BASE_CARD_LBL_FS, 8, ts, styles and styles.label)
    local det_fs = _elemFs(_BASE_CARD_DET_FS, 7, ts, styles and styles.detail)
    local sw = Screen:getWidth()
    -- Ring geometry follows module scale only; type follows module × text scale.
    return _applyFaces({
        card_w     = math.max(1, math.floor(sw * 0.25 * scale)),
        card_gap   = math.max(1, math.floor(sw * 0.05 * scale)),
        pct_fs     = pct_fs,
        lbl_fs     = lbl_fs,
        det_fs     = det_fs,
        text_gap   = math.max(2, math.floor(Screen:scaleBySize(4) * ts)),
    }, styles, lbl_fs, pct_fs, det_fs)
end

-- Ring diameter for the rings layout.
-- Full-width row: each card is 25% of screen width × scale, shrunk when the
-- row does not fit the module width.
-- Bento column (< 100%): at scale 1.0 cards fill the column (capped at the
-- full-row 25% size); module scale multiplies ring, gap and type together.
local function _ringsCardW(scale, inner_w, n, id, pfx, styles)
    scale = scale or 1.0
    local cd = _cardsDims(scale, 1, styles)
    local sw = Screen:getWidth()
    -- Unscaled bases so scale applies once, uniformly.
    local max_1 = math.max(1, math.floor(sw * 0.25))
    local gap_1 = math.max(1, math.floor(sw * 0.05))
    local card_w
    local gap
    if Config.getBentoWidth(id, pfx or "") < 100 and inner_w and n and n > 0 then
        -- inner_w is already label-aligned via module chrome outer margin.
        local avail_w = math.max(1, inner_w)
        local fit_1 = math.max(1, math.floor((avail_w - gap_1 * (n - 1)) / n))
        local base = math.min(max_1, fit_1)
        card_w = math.max(1, math.floor(base * scale))
        gap    = math.max(1, math.floor(gap_1 * scale))
    else
        card_w = math.max(1, math.floor(max_1 * scale))
        gap    = math.max(1, math.floor(gap_1 * scale))
        -- A row of more rings than the width holds shrinks them to fit it.
        if inner_w and n and n > 0 and n * card_w + (n - 1) * gap > inner_w then
            card_w = math.max(1, math.floor((inner_w - gap * (n - 1)) / n))
        end
    end
    return card_w, gap, cd
end

-- Ring fraction for drawing: empty track when no goal is set (pct_str == "").
local function _ringFraction(pct, pct_str)
    if not pct_str or pct_str == "" then return 0 end
    if not pct or pct < 0 then return 0 end
    if pct > 1 then return 1 end
    return pct
end

-- Ring widget, diameter × diameter.
-- flat (default): solid track + fill matching UI.progressBar flat colours
--                 (COLOR.track / COLOR.gray), no translucent background stroke.
-- transparent:    legacy single-colour alpha-mask stroke (fg_color).
local function _buildRingWidget(diameter, fraction, thickness, ink, mark, mark_over, style)
    if diameter < 4 then return nil end
    local outer_r = diameter / 2 - 0.5
    local thick = thickness
    if not thick or thick < 2 then
        thick = math.max(2, math.floor(outer_r * _RING_THICK_FRAC))
    end
    -- Keep a usable hole for the centre percentage text.
    if thick > outer_r * 0.72 then thick = math.floor(outer_r * 0.72) end

    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = diameter, h = diameter }
    widget._fraction = fraction or 0
    widget._thick = thick
    widget._ink = ink
    widget._style = style
    widget._mark = mark
    widget._mark_over = mark_over

    function widget:getSize()
        return self.dimen
    end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        local d, t, frac = self.dimen.w, self._thick, self._fraction
        if d <= 0 then return end

        if self._style == "transparent" then
            -- Progress and translucent track in one single-colour mask.
            bb:colorblitFromRGB32(AAPaint.ringMask(d, t, frac), x, y, 0, 0, d, d, self._ink.blk)
            self:paintMark(bb, x, y)
            return
        end

        -- Flat: opaque track (COLOR.track) then progress arc (accent colour
        -- or COLOR.gray), the same pair UI.progressBar uses for style "flat".
        bb:colorblitFromRGB32(AAPaint.ringMask(d, t, 0, 1), x, y, 0, 0, d, d, self._ink.bar_bg or SUIStyle.COLOR.track)
        if frac > 0 then
            bb:colorblitFromRGB32(AAPaint.ringMask(d, t, frac, 0), x, y, 0, 0, d, d, self._ink.bar_fg or SUIStyle.accent(SUIStyle.COLOR.gray))
        end
        self:paintMark(bb, x, y)
    end

    -- Radial tick across the stroke at the pace mark, sticking out of it by
    -- the same overhang on both sides: the style's, scaled with the stroke,
    -- at most `mark_over` (the free space around the ring).
    function widget:paintMark(bb, x, y)
        local mark = self._mark
        if not mark then return end
        local d, t = self.dimen.w, self._thick
        local over = math.max(1, math.min(self._mark_over,
            math.floor(SUIStyle.PROGRESS_MARK_OVER * t / SUIStyle.PROGRESS_BAR_H)))
        -- Ring centre and outer radius in the capsule's pixel coordinates
        -- (see AAPaint.ringMask); the capsule's round ends add half its width.
        local c, r_out = d / 2 - 0.5, d / 2 - 0.5
        local half_w = SUIStyle.PROGRESS_MARK_W / 2
        local r_a, r_b = r_out - t - over + half_w, r_out + over - half_w
        local angle = math.min(1, math.max(0, mark)) * 2 * math.pi
        local sn, co = math.sin(angle), math.cos(angle)
        AAPaint.strokeCapsule(bb, x + c + r_a * sn, y + c - r_a * co, x + c + r_b * sn, y + c - r_b * co,
            SUIStyle.PROGRESS_MARK_W, self._ink.blk, x - over, y - over, x + d - 1 + over, y + d - 1 + over)
    end

    return widget
end

-- ring_content controls where the x/z detail text is drawn:
--   "inside"  (default) — detail shares the ring hole with the percentage.
--   "outside" — only the percentage sits in the hole (grows into the freed
--               space); detail is drawn below the ring, above the label.
local function _buildGoalCardInner(card_w, _card_h, label_str, pct, pct_str, detail_str, mark, status_str, d, ink, ring_content)
    local ring_d = math.max(24, card_w)
    if ring_d % 2 == 1 then ring_d = ring_d - 1 end

    local ring_frac = _ringFraction(pct, pct_str)
    local thick = math.max(2, math.floor((ring_d / 2) * _RING_THICK_FRAC))
    -- The tick may stick out of the ring up to the gap before the text below it.
    local ring = _buildRingWidget(ring_d, ring_frac, thick, ink, mark, d.text_gap, d.ring_style)

    local center_txt = pct_str
    if not center_txt or center_txt == "" then center_txt = NO_GOAL_TEXT end
    local hole = math.max(12, ring_d - thick * 2 - 2)
    -- Inscribed content box: keep a margin so glyphs never touch the stroke.
    local content_w = math.max(8, math.floor(hole * 0.78))
    local has_detail = detail_str and detail_str ~= ""
    local show_detail_in_ring = has_detail and ring_content ~= "outside"
    -- Cap type size to the hole so module scale cannot blow text past the ring.
    -- Two-line budget: pct ~42% of content, detail ~28%, remainder = gap.
    -- With no detail sharing the hole, pct claims the larger 55% budget.
    local max_pct_fs = math.max(8, math.floor(content_w * (show_detail_in_ring and 0.42 or 0.55)))
    local max_det_fs = math.max(7, math.floor(content_w * 0.28))
    local pct_fs = math.min(d.pct_fs, max_pct_fs)
    local det_fs = math.min(d.det_fs, max_det_fs)
    local face_pct, bold_pct = SUIStyle.getTextFace(d.styles.value,  pct_fs)
    local face_det, bold_det = SUIStyle.getTextFace(d.styles.detail, det_fs)
    local gap_h = math.max(1, math.min(math.floor(d.text_gap / 2), math.floor(content_w * 0.08)))

    local pct_widget = UI.makeColoredText{
        text    = center_txt,
        face    = face_pct,
        bold    = bold_pct,
        fgcolor = ink.blk,
        max_width = content_w,
        truncate_with_ellipsis = true,
    }
    if not pct_widget.dimen then pct_widget.dimen = pct_widget:getSize() end

    local inner_vg = VerticalGroup:new{ align = "center" }
    inner_vg[#inner_vg + 1] = pct_widget
    if show_detail_in_ring then
        inner_vg[#inner_vg + 1] = VerticalSpan:new{ width = gap_h }
        local det = UI.makeColoredText{
            text    = detail_str,
            face    = face_det,
            bold    = bold_det,
            fgcolor = ink.sub,
            max_width = content_w,
            truncate_with_ellipsis = true,
        }
        if not det.dimen then det.dimen = det:getSize() end
        inner_vg[#inner_vg + 1] = det
    end

    local ring_stack = OverlapGroup:new{
        dimen = Geom:new{ w = ring_d, h = ring_d },
    }
    if ring then
        ring_stack[#ring_stack + 1] = ring
    end
    ring_stack[#ring_stack + 1] = CenterContainer:new{
        dimen = Geom:new{ w = ring_d, h = ring_d },
        inner_vg,
    }

    -- Below-ring block: label only ("inside"), or detail, the status line when
    -- `status_str` is given ("" keeps its room) and label ("outside") — each
    -- new line adds its own top gap.
    local vg = VerticalGroup:new{ align = "center" }
    vg[#vg + 1] = ring_stack
    local below_h = 0
    if ring_content == "outside" and has_detail then
        vg[#vg + 1] = VerticalSpan:new{ width = d.text_gap }
        vg[#vg + 1] = UI.makeColoredText{
            text    = detail_str,
            face    = d.face_det,
            bold    = d.bold_det,
            fgcolor = ink.sub,
            max_width = ring_d,
            truncate_with_ellipsis = true,
        }
        below_h = below_h + d.text_gap + d.det_fs
        if status_str then
            local mid_gap = math.max(1, math.floor(d.text_gap / 2))
            vg[#vg + 1] = VerticalSpan:new{ width = mid_gap }
            vg[#vg + 1] = status_str ~= "" and UI.makeColoredText{
                text    = status_str,
                face    = d.face_det,
                bold    = d.bold_det,
                fgcolor = ink.sub,
                max_width = ring_d,
                truncate_with_ellipsis = true,
            } or VerticalSpan:new{ width = d.det_fs }
            below_h = below_h + mid_gap + d.det_fs
        end
    end
    if label_str and label_str ~= "" then
        local gap_before_label = (below_h > 0) and math.max(1, math.floor(d.text_gap / 2)) or d.text_gap
        vg[#vg + 1] = VerticalSpan:new{ width = gap_before_label }
        vg[#vg + 1] = UI.makeColoredText{
            text    = label_str,
            face    = d.face_lbl,
            bold    = d.bold_lbl,
            fgcolor = ink.blk,
            max_width = ring_d,
            truncate_with_ellipsis = true,
        }
        below_h = below_h + gap_before_label + d.lbl_fs
    end

    -- The real text lines can be taller than their nominal sizes: the card
    -- spans the whole content, so its tap area and focus frame enclose it.
    local total_h = math.max(ring_d + below_h, vg:getSize().h)
    return CenterContainer:new{
        dimen = Geom:new{ w = ring_d, h = total_h },
        vg,
    }, ring, ring_d, total_h
end

-- Approximates total card height (ring + below-ring text) for a given
-- content style, without building the actual widget. Shared by build
-- (sizing the row's outer container) and getHeight (layout reservation)
-- so the two estimates can never drift apart.
local function _ringCardApproxHeight(card_w, cd, ring_content, status_line)
    if ring_content == "outside" then
        local mid_gap = math.max(1, math.floor(cd.text_gap / 2))
        local status_h = status_line and (mid_gap + cd.det_fs) or 0
        return card_w + cd.text_gap + cd.det_fs + status_h + mid_gap + cd.lbl_fs + cd.text_gap
    end
    return card_w + cd.lbl_fs + cd.text_gap
end

-- Gap between the section label and the ring row, at the given module scale.
-- Shared by build and getHeight so both agree on the reserved space.
local function _ringTopGap(scale)
    return math.max(6, math.floor(_RING_TOP_GAP_BASE * scale))
end

local function buildGoalCardWidget(card_w, _card_h, label_str, pct, pct_str, detail_str, mark, status_str, on_tap, d, ink, ring_content)
    local host = WidgetContainer:new{}
    local ring_ref
    local side_w, side_h = card_w, card_w
    local function set_inner(p, ps, det, mk, st)
        local inner, ring, ring_d, total_h = _buildGoalCardInner(
            card_w, card_w, label_str, p, ps, det, mk, st, d, ink, ring_content)
        if ring_ref and ring_ref.free then ring_ref:free() end
        ring_ref = ring
        side_w = ring_d or card_w
        side_h = total_h or side_w
        host.dimen = Geom:new{ w = side_w, h = side_h }
        host[1] = inner
    end
    set_inner(pct, pct_str, detail_str, mark, status_str)
    local update_fn = function(new_pct, new_pct_str, new_detail_str, new_mark, new_status_str)
        set_inner(new_pct, new_pct_str, new_detail_str, new_mark, new_status_str)
    end
    return _wrapTappable(host, side_w, side_h, on_tap), update_fn
end

-- Triggers a homescreen refresh after a goal change.
-- Invalidates StatsProvider so _buildCtx re-fetches with updated ctx.stats.
-- Formats a percentage/detail pair, falling back to a plain-text version if
-- string.format raises (e.g. a translated plural form with mismatched
-- placeholders) so a bad translation degrades gracefully instead of crashing
-- the row.
local function _safeDetail(context_label, fmt_fn, fallback_fn)
    local ok, res = pcall(fmt_fn)
    if ok then return res end
    logger.warn("simpleui reading_goals " .. context_label .. " format error: " .. tostring(res))
    return fallback_fn()
end

-- Returns pct, pct_str for a value against a goal; pct is 0 (empty label)
-- when no goal is set, since there's nothing to measure progress against.
local function _goalPct(value, goal)
    if goal <= 0 then return 0, "" end
    local pct = value / goal
    return pct, _pctStr(pct)
end

-- Returns pct, pct_str, detail for a goal `id` counted in whole units (books,
-- pages, days). `with_goal(done, goal)` and `without_goal(done)` format the
-- detail; `unit` names the unit in the plain-text fallback.
local function _countData(id, done, with_goal, without_goal, unit)
    local goal = Goals.get(id)
    local pct, pct_str = _goalPct(done, goal)
    local detail_text = _safeDetail(id,
        function()
            if goal > 0 then return with_goal(done, goal) end
            return without_goal(done)
        end,
        function()
            return (goal > 0) and (done .. "/" .. goal .. " " .. unit) or (done .. " " .. unit)
        end)
    return pct, pct_str, detail_text
end

-- Returns pct, pct_str, detail for the annual goal row
local function _annualData(read)
    return _countData("annual", read,
        function(n, goal) return string.format(N_("%d/%d book", "%d/%d books", goal), n, goal) end,
        function(n) return string.format(N_("%d book", "%d books", n), n) end,
        "books")
end

-- Returns pct, pct_str, detail for the daily pages goal row
local function _pagesData(pages)
    return _countData("pages_daily", pages,
        function(n, goal) return string.format(N_("%d/%d page", "%d/%d pages", goal), n, goal) end,
        function(n) return string.format(N_("%d page", "%d pages", n), n) end,
        "pages")
end

-- Returns pct, pct_str, detail for the weekly reading days goal row
local function _weekDaysData(days)
    return _countData("days_weekly", days,
        function(n, goal) return string.format(N_("%d/%d day", "%d/%d days", goal), n, goal) end,
        function(n) return string.format(N_("%d day", "%d days", n), n) end,
        "days")
end

-- Returns pct, pct_str, detail for the monthly goal row
local function _monthlyData(month_secs)
    local goal_secs = Goals.get("monthly")
    local pct, pct_str = _goalPct(month_secs, goal_secs)
    local detail_text = _safeDetail("monthly",
        function()
            if goal_secs <= 0 then
                return string.format(_("%s read"), Text.formatDuration(month_secs))
            else
                return string.format("%s/%s", Text.formatDuration(month_secs), Text.formatDuration(goal_secs))
            end
        end,
        function()
            return (goal_secs <= 0)
                and (Text.formatDuration(month_secs) .. " read")
                or  (Text.formatDuration(month_secs) .. "/" .. Text.formatDuration(goal_secs))
        end)
    return pct, pct_str, detail_text
end

-- Returns pct, pct_str, detail for the daily goal row
local function _dailyData(today_secs)
    local goal_secs = Goals.get("daily")
    local pct, pct_str = _goalPct(today_secs, goal_secs)
    local detail_text = _safeDetail("daily",
        function()
            if goal_secs <= 0 then
                return string.format(_("%s read"), Text.formatDuration(today_secs))
            else
                return string.format("%s/%s", Text.formatDuration(today_secs), Text.formatDuration(goal_secs))
            end
        end,
        function()
            return (goal_secs <= 0)
                and (Text.formatDuration(today_secs) .. " read")
                or  (Text.formatDuration(today_secs) .. "/" .. Text.formatDuration(goal_secs))
        end)
    return pct, pct_str, detail_text
end

-- Share of the goal of the pace `p` (GoalPace) expected by now, nil without one.
local function _markOf(p)
    local expected = p and (p.expected or p.mark)
    return expected and expected / p.goal
end

-- Goal kinds the module shows, keyed by Goals id:
--   label   function() -> row label
--   done    function(ctx) -> amount read toward the goal, nil while its data is missing
--   pace    function(done, ctx) -> GoalPace of the goal, nil without one
--   format  function(done) -> pct, pct_str, detail
--   on_tap  action of a tap on the row
--   cat     category of its data: a _changed one, or "charts" (see updateStats)
local KINDS = {
    annual  = { label  = _getYearStr,
                done   = function(ctx) return (ctx.stats or {}).books_year or 0 end,
                pace   = function(done) return GoalPace.year(done, Goals.get("annual"), os.time()) end,
                format = _annualData,
                on_tap = _openFinishedBooks,
                cat    = "books" },
    monthly = { label  = _getMonthStr,
                done   = function(ctx) return (ctx.stats or {}).month_secs or 0 end,
                pace   = function(done)
                    return GoalPace.period(done, Goals.get("monthly"), GoalPace.monthElapsed(os.time()))
                end,
                format = _monthlyData,
                on_tap = function() Goals.showDialog("monthly") end,
                cat    = "timeseries" },
    daily   = { label  = function() return _("Today") end,
                done   = function(ctx) return (ctx.stats or {}).today_secs or 0 end,
                pace   = function(done) return GoalPace.period(done, Goals.get("daily"), nil) end,
                format = _dailyData,
                on_tap = function() Goals.showDialog("daily") end,
                cat    = "timeseries" },
    pages_daily = { label  = function() return _("Pages") end,
                done   = function(ctx) return (ctx.stats or {}).today_pages or 0 end,
                pace   = function(done) return GoalPace.period(done, Goals.get("pages_daily"), nil) end,
                format = _pagesData,
                on_tap = function() Goals.showDialog("pages_daily") end,
                cat    = "timeseries" },
    days_weekly = { label  = function() return _("This week") end,
                done   = function(ctx)
                    local week = (ctx.stat_charts or {}).week
                    return week and GoalPace.weekDaysRead(week)
                end,
                pace   = function(done, ctx)
                    local week = (ctx.stat_charts or {}).week
                    return GoalPace.period(done, Goals.get("days_weekly"), week and week.today / 7)
                end,
                format = _weekDaysData,
                on_tap = function() Goals.showDialog("days_weekly") end,
                cat    = "charts" },
}

-- Row data of `kind`: pct, pct_str, detail, the pace mark (share of the goal
-- expected by now; nil without `with_mark` or a pace) and the status line. The
-- progress against the pace is joined to the detail when `status` is
-- "joined", or given apart as the status line ("" without one) when it is
-- "apart"; the status line is nil otherwise.
local function _rowData(kind, ctx, status, with_mark)
    local spec = KINDS[kind]
    local apart = status == "apart" and "" or nil
    local done = spec.done(ctx)
    if done == nil then return 0, "", NO_GOAL_TEXT, nil, apart end
    local pct, pct_str, detail = spec.format(done)
    if not (status or with_mark) then return pct, pct_str, detail end
    local pace = spec.pace(done, ctx)
    local text = status and Goals.statusText(kind, pace)
    if text and status == "joined" then
        detail = T(_("%1 · %2"), detail, text)
    elseif apart then
        apart = text or ""
    end
    return pct, pct_str, detail, with_mark and _markOf(pace) or nil, apart
end

-- Visible goal kinds, in display order.
local function _visibleKinds(id, pfx)
    local kinds = {}
    for _i, kind in ipairs(_getElemOrder(id, pfx)) do
        if isGoalShown(id, pfx, kind) then kinds[#kinds + 1] = kind end
    end
    return kinds
end

-- Collects the data of the goal kinds `kinds`, keyed by kind, with their pace
-- when `show_pace`, together with the width of the percentage column shared
-- by all of them.
local function _collectRowData(kinds, ctx, show_pace, face, bold, floor_w)
    local data, pct_strs = {}, {}
    for _i, kind in ipairs(kinds) do
        local pct, pct_str, detail, mark = _rowData(kind, ctx, show_pace and "joined", show_pace)
        data[kind] = { pct = pct, pct_str = pct_str, detail = detail, mark = mark }
        pct_strs[#pct_strs + 1] = pct_str ~= "" and pct_str or NO_GOAL_TEXT
    end
    return data, _measureLblW(pct_strs, face, bold, floor_w)
end

-- Builds the widget of instance `id`. Branches on layout: compact, rings, or default.
local function build(id, w, ctx)
    local kinds = _visibleKinds(id, ctx.pfx)
    if #kinds == 0 then return nil end

    local ok, res = pcall(function()
    local scale  = Config.getModuleScale(id, ctx.pfx) * (ctx.landscape_factor or 1)
    local styles = Config.resolveTextStyles(ctx, id, TEXT_ELEMS)
    local inner_w = w
    -- Stats pre-fetched by StatsProvider and passed via ctx.stats.
    if (ctx.stats or {}).db_conn_fatal then ctx.db_conn_fatal = true end
    local rows_children = { align = "left" }
    local layout = getLayout(id, ctx.pfx)

    local rg_update_funcs = {}
    -- Content colours over the module fill.
    local ink = ctx.ink or Chrome.PLAIN_INK

    -- Row labels, read once per build; the widest one sets the shared column width.
    local labels, lbl_labels = {}, {}
    for i, kind in ipairs(kinds) do
        labels[kind] = KINDS[kind].label()
        lbl_labels[i] = labels[kind]
    end

    local show_pace = getShowPace(id, ctx.pfx)

    -- D-pad focus stops of the goals, in display order: a tap target becomes
    -- one when the device has keys.
    local stops = {}
    local function addStop(kind, widget)
        if not ctx.kbStops then return end
        UI.makeFocusable(widget, KINDS[kind].on_tap)
        stops[#stops + 1] = { id = kind, widget = widget }
    end

    -- Registers the in-place update of the row of `kind` (see _rowData).
    local function track(kind, update_fn, status, with_mark)
        rg_update_funcs[#rg_update_funcs + 1] = { cat = KINDS[kind].cat, fn = function(c)
            update_fn(_rowData(kind, c, status, with_mark))
        end }
    end

    -- Goals are built narrower by the room their focus frame keeps around them.
    local focus_pad = _focusPad()

    if layout == "rings" then
        local card_w, gap, cd = _ringsCardW(scale, inner_w - 2 * focus_pad * #kinds, #kinds, id, ctx.pfx, styles)
        cd.ring_style = getRingStyle(id, ctx.pfx)
        local ring_content = getRingContent(id, ctx.pfx)
        local ring_align   = getRingAlign(id, ctx.pfx)
        -- The ring hole only holds the detail; below the ring the progress
        -- against the pace gets a line of its own.
        local status = show_pace and ring_content == "outside" and "apart"
        local card_h = _ringCardApproxHeight(card_w, cd, ring_content, status) + 2 * focus_pad
        local row = HorizontalGroup:new{ align = "center" }
        for i, kind in ipairs(kinds) do
            if i > 1 then row[#row + 1] = HorizontalSpan:new{ width = gap } end
            local pct, pct_str, detail, mark, status_str = _rowData(kind, ctx, status, show_pace)
            local card_widget, card_update_fn = buildGoalCardWidget(
                card_w, card_h, labels[kind], pct, pct_str, detail, mark, status_str, KINDS[kind].on_tap, cd,
                ink, ring_content)
            row[#row + 1] = card_widget
            addStop(kind, card_widget)
            track(kind, card_update_fn, status, show_pace)
        end
        -- Align the whole ring row within the module width (left/center/right).
        local top_gap = _ringTopGap(scale)
        local RowAlignContainer = CenterContainer
        if ring_align == "left" then RowAlignContainer = LeftContainer
        elseif ring_align == "right" then RowAlignContainer = RightContainer end
        rows_children = {
            align = "center",
            VerticalSpan:new{ width = top_gap },
            RowAlignContainer:new{
                dimen = Geom:new{ w = inner_w, h = card_h },
                row,
            },
        }

    elseif layout == "compact" then
        -- scale already includes ctx.landscape_factor.
        local cd = _compactDims(scale, styles)
        local pct_floor_w = Screen:scaleBySize(28)
        local rows, pct_w = _collectRowData(kinds, ctx, show_pace, cd.face_pct, cd.bold_pct, pct_floor_w)
        local details = {}
        for _id, r in pairs(rows) do if r.detail ~= "" then details[#details+1] = r.detail end end
        local group = {
            pct_w = pct_w, pct_floor_w = pct_floor_w,
            detail_w = _measureLblW(details, cd.face_det, cd.bold_det, 0), rows = {},
        }
        cd.lbl_w = _measureLblW(lbl_labels, cd.face_lbl, cd.bold_lbl, cd.lbl_w)
        for i, kind in ipairs(kinds) do
            if i > 1 then rows_children[#rows_children+1] = VerticalSpan:new{ width = cd.row_gap } end
            local r = rows[kind]
            local row_widget, row_update_fn = buildCompactGoalRow(
                inner_w - 2 * focus_pad, cd.lbl_w, group, labels[kind], r.pct, r.pct_str, r.detail, r.mark,
                KINDS[kind].on_tap, cd, ink)
            rows_children[#rows_children+1] = row_widget
            addStop(kind, row_widget)
            track(kind, row_update_fn, show_pace and "joined", show_pace)
        end
    else
        local d        = _scaledDims(scale, styles)
        d.pct_floor_w = d.pct_w
        local rows, pct_w = _collectRowData(kinds, ctx, show_pace, d.face_pct, d.bold_pct, d.pct_floor_w)
        d.pct_w = pct_w
        d.rows  = {}
        d.lbl_w = _measureLblW(lbl_labels, d.face_lbl, d.bold_lbl, d.lbl_w)
        for i, kind in ipairs(kinds) do
            if i > 1 then rows_children[#rows_children+1] = VerticalSpan:new{ width = d.row_gap } end
            local r = rows[kind]
            local row_widget, row_update_fn = buildGoalRow(
                inner_w - 2 * focus_pad, labels[kind], r.pct, r.pct_str, r.detail, r.mark,
                KINDS[kind].on_tap, d, ink)
            rows_children[#rows_children+1] = row_widget
            addStop(kind, row_widget)
            track(kind, row_update_fn, show_pace and "joined", show_pace)
        end
    end

    if ctx.kbStops then
        if layout == "rings" then
            ctx.kbStops(id, stops)
        else
            -- One focus row per goal, so Up and Down move between them.
            local focus_rows = {}
            for i, stop in ipairs(stops) do focus_rows[i] = { stop } end
            UI.setFocusRows(ctx, id, #focus_rows, focus_rows)
        end
    end

    local final_frame = VerticalGroup:new(rows_children)
    final_frame._rg_update_funcs = rg_update_funcs
    final_frame._rg_charts = ctx.stat_charts
    final_frame._rg_day = os.date("%Y-%m-%d")
    return final_frame
    end)
    
    if not ok then
        logger.warn("simpleui reading_goals build error: " .. tostring(res))
        -- Wrapping text box rather than the single-line TextWidget behind
        -- makeColoredText, so the message wraps within the module's width.
        local err_h = require("device").screen:scaleBySize(60)
        local err_args = {
            text      = _("Error in Reading Goals: check crash.log"),
            face      = Font:getFace(SUIStyle.FACE_REGULAR, SUIStyle.FS_DETAIL),
            width     = w - PAD * 2,
            height    = err_h,
            height_adjust = true,
            height_overflow_show_ellipsis = true,
            alignment = "center",
            fgcolor   = (ctx.ink or Chrome.PLAIN_INK).blk,
        }

        return CenterContainer:new{
            dimen = Geom:new{ w = w, h = err_h },
            UI.makeTextBox(err_args, ctx.text_alpha),
        }
    end
    return res
end

local function updateStats(widget, ctx)
    if not widget or not widget._rg_update_funcs then return false end
    local sp = ctx.stats or {}
    -- _changed: skip rows whose underlying data did not change this cycle.
    -- Absent when SP.invalidate() did a full reset — treat all as changed.
    local changed = sp._changed
    -- The chart data comes from its own cached query: the same table means
    -- it did not change.
    local same_charts = widget._rg_charts == ctx.stat_charts
    widget._rg_charts = ctx.stat_charts
    -- The pace follows the date: a new day updates every row.
    local today = os.date("%Y-%m-%d")
    local same_day = widget._rg_day == today
    widget._rg_day = today
    local any_updated = false
    for _, entry in ipairs(widget._rg_update_funcs) do
        if same_day and ((entry.cat == "charts" and same_charts)
                or (changed and entry.cat and changed[entry.cat] == false)) then
            -- This row's data was preserved from cache — skip rebuild.
            goto continue
        end
        entry.fn(ctx)
        any_updated = true
        ::continue::
    end
    return any_updated
end

-- Returns the pixel height of instance `id` including the section label
local function getHeight(id, _ctx)
    local pfx = _ctx and _ctx.pfx or ""
    local n = #_visibleKinds(id, pfx)
    if n == 0 then return 0 end
    local lf = (_ctx and _ctx.landscape_factor) or (UI.isLandscape() and UI.getLandscapeFactor() or 1)
    local label_h = SectionLabel.height(id, lf)
    local scale = Config.getModuleScale(id, pfx) * lf
    local styles = Config.resolveTextStyles(_ctx, id, TEXT_ELEMS)
    local h = 0
    local focus_pad = _focusPad()
    local layout = getLayout(id, pfx)
    if layout == "rings" then
        local top_gap = _ringTopGap(scale)
        -- Approximate module width so height tracks the same ring size
        -- build() will use.
        local content_w = UI.getInnerW()
        if UI.isLandscape() then
            content_w = UI.getSpreadColWidth(content_w)
        end
        local fraction = Config.getBentoFraction(id, pfx)
        local approx_inner = Chrome.contentWidth(math.floor(content_w * fraction), Chrome.resolve(pfx, id))
        local card_w, _, cd = _ringsCardW(scale, approx_inner - 2 * focus_pad * n, n, id, pfx, styles)
        h = top_gap + _ringCardApproxHeight(card_w, cd, getRingContent(id, pfx), getShowPace(id, pfx)) + 2 * focus_pad
    elseif layout == "compact" then
        h = _compactRowsHeight(n, _compactDims(scale, styles))
    else
        local d = _scaledDims(scale, styles)
        h = n * (d.goal_row_h + 2 * focus_pad) + (n > 1 and (n - 1) * d.row_gap or 0)
    end
    -- The module chrome adds its padding and border around the content.
    h = h + Chrome.boxInset(Chrome.resolve(pfx, id))
    return label_h + h
end

local function _makeScaleItem(id, ctx_menu)
    local pfx = ctx_menu.pfx
    local _lc = ctx_menu._
    return Config.makeScaleItem({
        text_func    = function() return _lc("Scale") end,
        enabled_func = function() return not Config.isScaleLinked() end,
        title        = _lc("Scale"),
        info         = _lc("Scale for this module.\n100% is the default size."),
        get          = function() return Config.getModuleScalePct(id, pfx) end,
        set          = function(v) Config.setModuleScale(v, id, pfx) end,
        refresh      = ctx_menu.refresh,
    })
end


-- Layout-editor summary of instance `id`: the visible goals, in order.
local function getSummary(id, pfx)
    local names = {}
    for i, kind in ipairs(_visibleKinds(id, pfx)) do names[i] = Goals.label(kind) end
    return #names > 0 and table.concat(names, "  ·  ") or nil
end

-- Returns the settings menu items of instance `id`
local function getMenuItems(id, ctx_menu)
    local refresh = ctx_menu.refresh
    local _lc     = ctx_menu._
    local N_lc    = ctx_menu.N_
    local pfx     = ctx_menu.pfx
    local text_opts = {
        mod_id  = id,
        elems   = TEXT_ELEMS,
        labels  = { label = _lc("Label"), value = _lc("Percentage"), detail = _lc("Detail") },
        info    = _lc("Size of this text.\n100% is the default size."),
        pfx     = pfx,
        refresh = refresh,
        _lc     = _lc,
    }
    -- Short description of a goal's current target, shown under its name.
    local function goalSubtitle(kind)
        local value = Goals.get(kind)
        if value <= 0 then return _lc("Not set") end
        if kind == "annual" then
            return string.format(N_lc("%d book in %s", "%d books in %s", value), value, _getYearStr())
        elseif kind == "monthly" then
            return string.format(_lc("%d hr/month"), math.floor(value / 3600))
        elseif kind == "pages_daily" then
            return string.format(N_lc("%d page/day", "%d pages/day", value), value)
        elseif kind == "days_weekly" then
            return string.format(N_lc("%d day/week", "%d days/week", value), value)
        end
        return string.format(_lc("%d min/day"), math.floor(value / 60))
    end

    -- Classic-menu checklist entry that shows/hides one goal.
    local function goalCheckItem(kind)
        return {
            text           = Goals.label(kind),
            checked_func   = function() return isGoalShown(id, pfx, kind) end,
            keep_menu_open = true,
            callback       = function()
                setGoalShown(id, pfx, kind, not isGoalShown(id, pfx, kind))
                refresh()
            end,
        }
    end

    -- Arrange-screen row for one goal: tapping the row or "Set Goal" opens the
    -- value dialog; the eye icon shows/hides the goal without moving it.
    local function goalArrangeItem(kind, repaint)
        local function setGoal()
            Goals.showDialog(kind, function() refresh(); repaint() end)
        end
        return Config.applyVisibilityToggle({
            text       = Goals.label(kind),
            subtitle   = goalSubtitle(kind),
            orig_item  = kind,
            on_tap     = setGoal,
            more_items = {
                { text = _lc("Set Goal"), icon = "edit", on_tap = setGoal },
            },
        }, {
            is_visible  = function() return isGoalShown(id, pfx, kind) end,
            set_visible = function(visible) setGoalShown(id, pfx, kind, visible) end,
            on_change   = refresh,
            repaint     = repaint,
        })
    end

    -- Classic-menu "Set Goal" row text of each goal.
    local SET_GOAL_TEXT = {
        annual = function()
            local g = Goals.get("annual")
            return g > 0
                and string.format(N_lc("  Set Goal  (%d book in %s)", "  Set Goal  (%d books in %s)", g), g, _getYearStr())
                or  string.format(_lc("  Set Goal  (%s)"), _getYearStr())
        end,
        monthly = function()
            local secs = Goals.get("monthly")
            if secs <= 0 then return _lc("  Set Goal  (disabled)") end
            return string.format(_lc("  Set Goal  (%d hr/month)"), math.floor(secs / 3600))
        end,
        daily = function()
            local secs = Goals.get("daily")
            if secs <= 0 then return _lc("  Set Goal  (disabled)") end
            return string.format(_lc("  Set Goal  (%d min/day)"), math.floor(secs / 60))
        end,
        pages_daily = function()
            local g = Goals.get("pages_daily")
            if g <= 0 then return _lc("  Set Goal  (disabled)") end
            return string.format(N_lc("  Set Goal  (%d page/day)", "  Set Goal  (%d pages/day)", g), g)
        end,
        days_weekly = function()
            local g = Goals.get("days_weekly")
            if g <= 0 then return _lc("  Set Goal  (disabled)") end
            return string.format(N_lc("  Set Goal  (%d day/week)", "  Set Goal  (%d days/week)", g), g)
        end,
    }
    local goal_items = {}
    for _i, kind in ipairs(Goals.IDS) do
        goal_items[#goal_items + 1] = goalCheckItem(kind)
        goal_items[#goal_items + 1] = {
            text_func      = SET_GOAL_TEXT[kind],
            keep_menu_open = true,
            callback       = function() Goals.showDialog(kind, refresh) end,
        }
    end

    local rows = {
        {
            text = _lc("Goals"),
            sub_item_table = goal_items,
            sui_build = ctx_menu.is_sui and function(ctx, _item)
                local SUIWindow = require("engines/sui_window")
                return SUIWindow.ListRow{
                    title        = _lc("Goals"),
                    subtitle     = function()
                        return getSummary(id, pfx) or _lc("No items selected.")
                    end,
                    inner_w      = ctx.inner_w,
                    show_chevron = true,
                    on_tap       = function()
                        ctx.push("arrange", {
                            title      = _lc("Goals"),
                            items_func = function()
                                local items = {}
                                for _, kind in ipairs(_getElemOrder(id, pfx)) do
                                    items[#items + 1] = goalArrangeItem(kind, ctx.repaint)
                                end
                                return items
                            end,
                            on_change  = function(items_to_save)
                                local order = {}
                                for _, it in ipairs(items_to_save) do order[#order + 1] = it.orig_item end
                                _saveElemOrder(id, pfx, order)
                                refresh()
                            end,
                        })
                    end,
                }
            end or nil,
        },
        {
            text           = _lc("Show pace"),
            help_text      = _lc("Marks on each bar or ring where you should be by now, and tells in the detail how you stand against it."),
            checked_func   = function() return getShowPace(id, pfx) end,
            keep_menu_open = true,
            callback       = function()
                SUISettings:saveSetting(pfx .. id .. SHOW_PACE_SUFFIX, not getShowPace(id, pfx))
                refresh()
            end,
        },
        ManualBooks.makeMenuItem(refresh),
        {
            text_func      = function() return _lc("Appearance") end,
            sub_item_table = {
                Config.makeRadioSubmenuItem{
                    text    = _lc("Layout"),
                    options = {
                        { value = "default", label = _lc("Default") },
                        { value = "compact", label = _lc("Compact") },
                        { value = "rings",   label = _lc("Rings") },
                    },
                    get     = function() return getLayout(id, pfx) end,
                    set     = function(v) _saveShared(id, pfx, LAYOUT_SUFFIX, v) end,
                    refresh = refresh,
                },
                Config.makeRadioSubmenuItem{
                    text         = _lc("Ring Style"),
                    enabled_func = function() return getLayout(id, pfx) == "rings" end,
                    options      = {
                        { value = "inside",  label = _lc("Detail Inside Ring") },
                        { value = "outside", label = _lc("Detail Below Ring") },
                    },
                    get          = function() return getRingContent(id, pfx) end,
                    set          = function(v) SUISettings:saveSetting(pfx .. id .. RING_CONTENT_SUFFIX, v) end,
                    refresh      = refresh,
                },
                Config.makeAlignmentItem{
                    key          = pfx .. id .. RING_ALIGN_SUFFIX,
                    text         = _lc("Ring Alignment"),
                    enabled_func = function() return getLayout(id, pfx) == "rings" end,
                    refresh      = refresh,
                    _lc          = _lc,
                },
                Config.makeLabelToggleItem(id, refresh, _lc),
                Config.makeLabelPlacementItem(id, refresh, _lc),
                                            },
        },
        {
            text           = _lc("Update Stats Now"),
            separator      = true,
            keep_menu_open = true,
            callback       = function()
                local SP = package.loaded["infra/stats/sui_stats_provider"]
                if SP and SP.rescanBooks then SP.rescanBooks() end
                local SH = package.loaded["modules/sui_module_books_shared"]
                if SH and SH.invalidateSidecarCache then SH.invalidateSidecarCache() end
                local MC = package.loaded["modules/sui_module_currently"]
                if MC and MC.invalidateCache then MC.invalidateCache() end
                local MCD = package.loaded["modules/sui_module_coverdeck"]
                if MCD and MCD.invalidateCache then MCD.invalidateCache() end
                
                local ScreenEngine = package.loaded["engines/sui_screen_engine"]
                if ScreenEngine and ScreenEngine.invalidateAllCfgAndRefresh then
                    ScreenEngine.invalidateAllCfgAndRefresh(true)
                end
                if ctx_menu and type(ctx_menu.refresh) == "function" then ctx_menu.refresh() elseif refresh then refresh() end
                UI.Notify.toast(_lc("Stats updated successfully."), 2)
            end,
        },
    }
    local content_rows, appearance_extra, behaviour_rows = {}, {}, {}
    for _, row in ipairs(rows) do
        local label = row.text
        if type(label) ~= "string" and row.text_func then
            local ok, v = pcall(row.text_func)
            if ok then label = v end
        end
        label = label or ""
        if label == _lc("Appearance") then
            if row.sub_item_table then
                for _, sub in ipairs(row.sub_item_table) do
                    appearance_extra[#appearance_extra + 1] = sub
                end
            end
        elseif label == _lc("Update Stats Now") then
            behaviour_rows[#behaviour_rows + 1] = row
        else
            content_rows[#content_rows + 1] = row
        end
    end
    return Config.buildModuleMenu({
        content = content_rows,
        appearance = {
            size  = { _makeScaleItem(id, ctx_menu) },
            text  = text_opts,
            extra = #appearance_extra > 0 and appearance_extra or nil,
        },
        behaviour = #behaviour_rows > 0 and behaviour_rows or nil,
    }, ctx_menu)
end

-- Instanciable base (see modules/sui_moduleregistry.lua): the original module
-- is the bare instance BASE_ID, so its settings keys are those of a single
-- module.
local M = {}

M.id            = BASE_ID
M.name          = _("Reading Goals")
M.category      = "stats"
M.instanciable  = true
M.bare_instance = true
M.instances_key = "simpleui_reading_goals_instances"
M.text_elems    = TEXT_ELEMS

-- Settings of an instance besides the ones every instance has.
M.setting_suffixes = {
    ELEM_ORDER_SUFFIX, RING_CONTENT_SUFFIX, RING_ALIGN_SUFFIX, SHOW_PACE_SUFFIX,
    LAYOUT_SUFFIX, RING_STYLE_SUFFIX,
}
for _i, kind in ipairs(Goals.IDS) do
    M.setting_suffixes[#M.setting_suffixes + 1] = SHOW_SUFFIX .. kind
end

-- Descriptor of instance `inst_id`; the original module is on by default.
function M.makeInstance(inst_id)
    -- The row label and the percentage are bold until the user picks another variant.
    Config.declareTextVariants(inst_id, { label = "bold", value = "bold" })
    local D = {
        id          = inst_id,
        name        = M.name,
        category    = M.category,
        label       = _("Reading Goals"),
        enabled_key = inst_id .. "_enabled",
        default_on  = inst_id == BASE_ID,
        text_elems  = TEXT_ELEMS,
        -- The weekly days goal counts the days read from the chart data.
        needs       = { charts = function(pfx) return isGoalShown(inst_id, pfx, "days_weekly") end },
        updateStats = updateStats,
    }
    function D.build(w, ctx) return build(inst_id, w, ctx) end
    function D.getHeight(ctx) return getHeight(inst_id, ctx) end
    function D.getMenuItems(ctx_menu) return getMenuItems(inst_id, ctx_menu) end
    return D
end

M.getSummary = getSummary

-- Delegate cache invalidation to StatsProvider (shared with reading_stats).
function M.invalidateCache()
    local SP = package.loaded["infra/stats/sui_stats_provider"]
    if SP then SP.invalidate() end
    _invalidateLblCache()
end

return M
