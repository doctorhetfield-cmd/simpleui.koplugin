-- sui_streak_window.lua — Simple UI
-- Streak Manager window: a month calendar of the days that count toward the
-- streak, the last days, the day and week streaks and the freezes.

local Device          = require("device")
local Font            = require("ui/font")
local RoundedFrame    = require("infra/sui_backdrop").RoundedFrame
local Geom            = require("ui/geometry")
local GestureRange    = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local InputContainer  = require("ui/widget/container/inputcontainer")
local TextWidget      = require("ui/widget/textwidget")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local Screen          = Device.screen
local _               = require("infra/sui_i18n").translate
local N_              = require("infra/sui_i18n").ngettext
local Config          = require("infra/sui_config")
local SUIStyle        = require("features/sui_style")
local UI              = require("infra/sui_core")
local SUIStreak       = require("infra/stats/sui_stats_streak")
local DateNames       = require("infra/sui_datenames")
local Charts          = require("engines/sui_stats_charts")
local Frames          = require("screens/insights/sui_insights_frames")
local CenterContainer = require("ui/widget/container/centercontainer")
local Data            = require("screens/insights/sui_insights_data")

local M = {}

-- ===========================================================================
-- M.show
-- ===========================================================================
-- Opens the Streak Manager window, laid out like Reading Insights (categories
-- of frames, paged by Frames.flow). Page 1 is the "Calendar" category alone: a
-- Sunday-first month calendar badging every day that counts toward the streak
-- (real activity or, in freeze mode, a frozen day). The next pages hold the last
-- days, the day and week streaks and, in freeze mode, the freezes.
-- ===========================================================================

-- Frozen-day badge glyph: nf-fa-snowflake-o (U+F2DC), rendered in place of
-- the streak flame on days covered by a spent freeze rather than real
-- activity, so the two are always visually distinguishable at a glance.
local _SM_STREAK_ICON = SUIStyle.icon("streak")
local _SM_FROZEN_ICON = SUIStyle.icon("freeze")

-- Days shown in the recent-days strip below the calendar.
local SM_RECENT_DAYS = 14

-- Calendar page sizing: the most week rows a month can span, and the
-- smallest day-cell height (before scaling) the grid may be squeezed to.
local CAL_MAX_WEEKS  = 6
local CAL_MIN_CELL_H = 24

-- Day-cell circle fill colours (see _smDayCell): a dark dot for
-- unread/future/filler days, and a light fill for every day that
-- counts toward the streak — whether that's a lone active day (plain
-- circle, no icon) or a day within a run of 2+ (streak-fire or frozen-
-- snowflake icon on the same light circle).

-- ---------------------------------------------------------------------------
-- Data fetchers
-- ---------------------------------------------------------------------------

-- Whether date_str ("YYYY-MM-DD") has real reading activity (reading time
-- recorded). Used by the freeze-spend eligibility check, which needs it
-- regardless of which month the calendar currently has selected.
local function _smGetRealActivityFor(date_str)
    local ledger = Data.getLedger()
    local entry = ledger and ledger:entry(date_str)
    return entry ~= nil and entry.first_active ~= nil
end

-- Set of "YYYY-MM-DD" → true for real-activity days (reading time recorded) in
-- the given calendar month.
local function _smGetMonthActiveDates(year, month)
    local ledger = Data.getLedger()
    return ledger and ledger:activeSet(year, month) or {}
end

-- Reading state of each of the last `count` days, oldest first: "read" (real
-- activity), "frozen" (a spent freeze; none when the freeze mechanic is off)
-- or "none".
local function _smRecentDayStates(count)
    local t = os.date("*t")
    local dates = {}
    for i = count - 1, 0, -1 do
        dates[#dates + 1] = os.date("%Y-%m-%d", os.time{ year = t.year, month = t.month, day = t.day - i, hour = 12 })
    end
    local frozen = {}
    for _, d in ipairs(SUIStreak.getFrozenDatesInRange(dates[1], dates[#dates])) do frozen[d] = true end
    local states = {}
    for i, d in ipairs(dates) do
        local active = _smGetMonthActiveDates(tonumber(d:sub(1, 4)), tonumber(d:sub(6, 7)))
        states[i] = active[d] and "read" or (frozen[d] and "frozen" or "none")
    end
    return states
end

-- ---------------------------------------------------------------------------
-- _smBlankCell — a filler position outside the displayed month (before
-- day 1 or after the last day). No circle at all — only real days of the
-- month get a dot — just an empty cell of the same size, so the grid's
-- column alignment stays intact.
-- ---------------------------------------------------------------------------
local function _smBlankCell(SZ, cell_w, cell_h)
    return CenterContainer:new{
        dimen = Geom:new{ w = cell_w, h = cell_h },
        TextWidget:new{ text = "", face = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_BODY)) },
    }
end

-- ---------------------------------------------------------------------------
-- _smDayCell — one calendar day cell for a real day of the displayed
-- month (filler positions outside it use _smBlankCell instead).
-- Numberless "dot" design: a dark dot for a day that simply wasn't read
-- (or is still in the future), a solid light dot for a lone active day,
-- and — once that day is part of a run of 2+ consecutive counted days
-- (real activity and/or frozen days both count, see is_counted/is_run
-- below) — the same light dot gains the streak-fire icon, or the
-- frozen-snowflake icon on the specific day(s) that are frozen. A frozen
-- day always shows the snowflake regardless of is_run: the freeze itself
-- is the thing worth surfacing, and its neighbours keep showing fire
-- precisely because the freeze kept their run unbroken.
-- ---------------------------------------------------------------------------
local function _smDayCell(SZ, cell_w, cell_h, is_counted, is_frozen, is_run)
    local diameter = math.floor(math.min(cell_w, cell_h) * 0.72)
    local face_icon = Font:getFace(SUIStyle.FACE_ICONS, SZ(math.floor(SUIStyle.FS_DETAIL)))

    local bg, content
    if not is_counted then
        -- With an accent set the unread dot is a faint shade of it, as in the heatmap.
        local accent = require("infra/sui_accent").color()
        if accent then
            return CenterContainer:new{
                dimen = Geom:new{ w = cell_w, h = cell_h },
                Charts.weekDots{ states = { "none" }, size = diameter, gap = 0, color = accent },
            }
        end
        bg = SUIStyle.COLOR.track
    else
        bg = SUIStyle.accent(SUIStyle.COLOR.gray_strong)
        if is_frozen or is_run then
            local icon_char = is_frozen and _SM_FROZEN_ICON or _SM_STREAK_ICON
            local icon_clr  = SUIStyle.accentFg(SUIStyle.COLOR.surface)
            content = UI.makeColoredText{
                text    = icon_char,
                face    = face_icon,
                fgcolor = icon_clr,
            }
        end
    end

    local dot = RoundedFrame:new{
        bordersize = 0,
        radius     = math.floor(diameter / 2),
        background = bg,
        padding    = 0,
        margin     = 0,
        CenterContainer:new{
            dimen = Geom:new{ w = diameter, h = diameter },
            content or TextWidget:new{ text = "", face = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_BODY)) },
        },
    }

    return CenterContainer:new{
        dimen = Geom:new{ w = cell_w, h = cell_h },
        dot,
    }
end

--- Opens the Streak window.
--- opts: { on_back = function }
function M.show(opts)
    opts = opts or {}
    local SUIWindow = require("engines/sui_window")

    -- Loaded once per window session. `streaks` (day- and week-streak data) is a
    -- mutable upvalue because using a freeze changes the day streak: the next
    -- repaint must show it.
    local streaks
    local function refreshStreaks()
        streaks = Data.getStreaks()
    end
    Data.dropLedger()
    refreshStreaks()

    local freeze_mode_on = SUIStreak.isFreezeModeEnabled()

    local now_t = os.date("*t")
    local selected_year  = now_t.year
    local selected_month = now_t.month
    -- Earliest year the month selector offers: the first year with any
    -- recorded reading.
    local first_year = math.min(Data.getYearRange().min_year, now_t.year)

    local function buildRootScreen(ctx)
        local inner_w    = ctx.inner_w
        local SZ         = ctx.SZ
        local CLR_BLACK  = SUIStyle.COLOR.text_primary
        local card_w     = Frames.cardWidth(inner_w)
        local cal_w      = Frames.contentWidth(inner_w, SZ)
        local calendar_title = _("Calendar")

        -- ── Freeze-spend eligibility (hoisted above the calendar build) ────
        -- Computed once per repaint, up here, because the calendar grid
        -- below needs to know *which single cell* (yesterday, if it's
        -- currently displayed) should become the tap target for using a
        -- freeze — the freeze mechanic only ever bridges the single real
        -- gap immediately before today (see sui_stats_streak.spendFreezeForYesterday),
        -- never an arbitrary past day, so at most one cell in the whole
        -- calendar is ever tappable for this.
        local freezes_available   = freeze_mode_on and SUIStreak.getFreezesAvailable() or 0
        local today_t             = os.date("*t")
        -- Noon of yesterday: a DST change cannot move it to another day.
        local yest_ts             = os.time{ year = today_t.year, month = today_t.month, day = today_t.day - 1, hour = 12 }
        local yest_t              = freeze_mode_on and os.date("*t", yest_ts) or nil
        local yest_str            = freeze_mode_on and os.date("%Y-%m-%d", yest_ts) or nil
        local yest_active         = freeze_mode_on and _smGetRealActivityFor(yest_str) or false
        local day_before_active   = freeze_mode_on and _smGetRealActivityFor(SUIStreak.prevDay(yest_str)) or false
        local yest_already_frozen = freeze_mode_on and SUIStreak.isDateFrozen(yest_str) or false
        -- gap_eligible: is yesterday specifically the one missed day (real
        -- activity the day before yesterday, none yesterday, not already
        -- frozen)? Deliberately checks REAL activity only (not frozen
        -- dates) — freezing bridges a genuine gap, it doesn't extend an
        -- already-frozen day. promptUseFreezeForYesterday additionally
        -- requires freezes_available > 0 before it treats this as usable.
        local gap_eligible   = freeze_mode_on and (not yest_active) and (not yest_already_frozen) and day_before_active

        local function useFreeze()
            if SUIStreak.spendFreezeForYesterday() then
                refreshStreaks()
                local ScreenEngine = package.loaded["engines/sui_screen_engine"]
                if ScreenEngine then ScreenEngine.refreshAllLiveStats() end
            end
            ctx.repaint()
        end

        -- Tap handler for every OTHER day cell (i.e. not yesterday): the
        -- freeze mechanic can never be spent on an arbitrary past day, so
        -- there's nothing to confirm here — just an InfoMessage explaining
        -- why, so tapping any cell always does *something* instead of
        -- silently nothing.
        local function explainFreezeMechanic()
            UI.Notify.toast(_("Freezes can only cover a single missed day, and only right after an active one. Tap yesterday's cell to use one, when eligible."))
        end

        -- Tap handler for the yesterday cell: shows a confirmation dialog
        -- when a freeze can actually be spent, or an explanatory
        -- InfoMessage otherwise (no freezes banked, or yesterday doesn't
        -- qualify as a gap to bridge) — never silently does nothing.
        local function promptUseFreezeForYesterday()
            if freezes_available <= 0 then
                UI.Notify.toast(_("You don't have any freezes available yet."))
                return
            end
            if not gap_eligible then
                local msg
                if yest_active then
                    msg = _("You already read yesterday — there's nothing to freeze.")
                elseif yest_already_frozen then
                    msg = _("Yesterday is already covered by a freeze.")
                else
                    msg = _("A freeze can only bridge a single missed day right after an active one — yesterday doesn't qualify.")
                end
                UI.Notify.toast(msg)
                return
            end
            local Dialogs = require("features/dialogs/sui_dialogs")
            Dialogs.confirm{
                text = string.format(_("You have %d freeze(s) available.\nUse one to cover %s?"),
                           freezes_available, Data.fmtDate(yest_ts)),
                ok_text     = _("Use freeze"),
                ok_callback = useFreeze,
            }
        end

        -- ── Month calendar ───────────────────────────────────────────────
        -- Page 1 holds the "Calendar" category alone: the month dropdown above
        -- a panel with the grid, sized so the tallest month still fits the page.
        local month_header = SUIWindow.MonthDropdown{
            inner_w   = card_w,
            selected  = { year = selected_year, month = selected_month },
            first     = { year = first_year,    month = 1 },
            last      = { year = now_t.year,    month = now_t.month },
            on_select = function(year, month)
                selected_year, selected_month = year, month
                ctx.repaint()
            end,
        }

        -- Weekday header row (Sunday-first).
        --
        -- CAL_SCALE shrinks the day cells 10% (individual cell width/height
        -- only). The *gap* between cells is widened (see gap below) so that
        -- 7 cells + 6 gaps together span the full cal_w: the calendar fills
        -- the whole horizontal space inside the frame via wider spacing,
        -- not via bigger cells.
        local CAL_SCALE = 0.9

        local gap_full    = ctx.SZ(Screen:scaleBySize(2))
        local cell_w_full = math.floor((cal_w - 6 * gap_full) / 7)
        local wd_h_full   = ctx.SZ(Screen:scaleBySize(20))
        local cell_h_full = math.max(ctx.SZ(Screen:scaleBySize(36)), cell_w_full)
        local span_full   = ctx.SZ(Screen:scaleBySize(4))

        local cell_w = math.floor(cell_w_full * CAL_SCALE)
        local wd_h   = math.floor(wd_h_full * CAL_SCALE)
        -- Horizontal gap re-derived to consume all the width CAL_SCALE
        -- freed up on the sides: 7 * cell_w + 6 * gap == cal_w.
        local gap    = math.max(1, math.floor((cal_w - 7 * cell_w) / 6))

        local face_wd = Font:getFace(SUIStyle.FACE_REGULAR, ctx.SZ(SUIStyle.FS_CAPTION))
        local weekday_row = HorizontalGroup:new{ align = "center" }
        for i, name in ipairs(DateNames.weekdayShort()) do
            weekday_row[#weekday_row + 1] = CenterContainer:new{
                dimen = Geom:new{ w = cell_w, h = wd_h },
                TextWidget:new{ text = name, face = face_wd, fgcolor = SUIStyle.COLOR.text_primary, bold = true },
            }
            if i < 7 then weekday_row[#weekday_row + 1] = HorizontalSpan:new{ width = gap } end
        end

        -- Active dates for this month (real activity) + frozen dates
        -- overlapping this month (empty when freeze mode is off — see
        -- sui_stats_streak.getFrozenDatesInRange's own mode gate).
        local active_set = _smGetMonthActiveDates(selected_year, selected_month)
        local month_start_str = string.format("%04d-%02d-01", selected_year, selected_month)
        local days_in_month = os.date("*t", os.time{ year = selected_year, month = selected_month + 1, day = 0 }).day
        local month_end_str = string.format("%04d-%02d-%02d", selected_year, selected_month, days_in_month)
        local frozen_list = SUIStreak.getFrozenDatesInRange(month_start_str, month_end_str)
        local frozen_set = {}
        for _, d in ipairs(frozen_list) do frozen_set[d] = true end

        local first_wday = os.date("*t", os.time{ year = selected_year, month = selected_month, day = 1 }).wday
        -- os.date's wday is already 1=Sunday..7=Saturday, matching the
        -- Sunday-first week this window uses — no remapping needed.

        -- Cell height: the natural size, capped so that the tallest month
        -- (CAL_MAX_WEEKS rows) still fits on the calendar page together
        -- with everything above and around the grid. The cap is the same
        -- for every month, so the dots keep one size while browsing; the
        -- window itself still shrinks to the rows the month actually has.
        local panel_pad = 2 * (SUIStyle.BORDER_SZ + SZ(Screen:scaleBySize(12)))
        local calendar_chrome_h = Frames.headerHeight{ SZ = SZ, inner_w = inner_w, title = calendar_title }
            + month_header:getSize().h
            + SZ(Screen:scaleBySize(8))                          -- gap under the dropdown
            + panel_pad                                           -- panel border and padding
            + wd_h + span_full                                    -- weekday row
        local max_cell_h = math.floor((ctx.page_h - calendar_chrome_h
            - (CAL_MAX_WEEKS - 1) * span_full) / CAL_MAX_WEEKS)
        local cell_h = math.max(ctx.SZ(Screen:scaleBySize(CAL_MIN_CELL_H)),
            math.min(math.floor(cell_h_full * CAL_SCALE), max_cell_h))

        -- Precompute, for every real day in the month, whether it counts
        -- toward the streak (real activity or — in freeze mode — a spent
        -- freeze) and whether it's frozen specifically. is_run is then a
        -- simple neighbour check on that same table: a day is "in a run"
        -- once either the day before or the day after also counts, which
        -- is exactly what turns its dot into a streak-fire (or, if it's
        -- the frozen day itself, snowflake) icon instead of a plain dot.
        -- This only looks at neighbours within the same calendar month —
        -- a run that starts on the last day of the previous month won't
        -- show as continuing into day 1 here, a minor cosmetic trade-off
        -- against querying an extra month just for this view.
        local counted, frozen = {}, {}
        for day_num = 1, days_in_month do
            local day_str = string.format("%04d-%02d-%02d", selected_year, selected_month, day_num)
            frozen[day_num]  = frozen_set[day_str] == true
            counted[day_num] = active_set[day_str] == true or (freeze_mode_on and frozen[day_num])
        end

        -- Build one flat list of cell descriptors — leading filler, every
        -- real day, trailing filler — THEN chunk into rows of 7. Doing it
        -- this way (rather than filling the first/last row separately)
        -- means exactly one rule ("span before every cell except the first
        -- in its row") applies uniformly everywhere, with no special-casing
        -- at the boundary between filler and real days.
        local cell_descs = {}
        for _ = 1, first_wday - 1 do
            cell_descs[#cell_descs + 1] = false  -- filler
        end
        for day_num = 1, days_in_month do
            cell_descs[#cell_descs + 1] = day_num
        end
        while #cell_descs % 7 ~= 0 do
            cell_descs[#cell_descs + 1] = false  -- trailing filler
        end

        local weeks = {}
        for idx, desc in ipairs(cell_descs) do
            local col_in_row = (idx - 1) % 7 + 1
            if col_in_row == 1 then
                weeks[#weeks + 1] = HorizontalGroup:new{ align = "center" }
            end
            local cur_row = weeks[#weeks]
            if col_in_row > 1 then
                cur_row[#cur_row + 1] = HorizontalSpan:new{ width = gap }
            end

            if desc == false then
                cur_row[#cur_row + 1] = _smBlankCell(ctx.SZ, cell_w, cell_h)
            else
                local day_num = desc
                local is_run = counted[day_num]
                    and ((counted[day_num - 1] == true) or (counted[day_num + 1] == true))
                local cell_widget = _smDayCell(ctx.SZ, cell_w, cell_h, counted[day_num], frozen[day_num], is_run)

                -- Every real day cell is tappable when freeze mode is on —
                -- not just "yesterday" — so a tap never falls flat. Only
                -- yesterday's cell (and only when the month/year currently
                -- on screen is the one it actually falls in — it may be
                -- last month's last day when today is the 1st) can ever
                -- actually spend a freeze, via promptUseFreezeForYesterday
                -- above; every other cell routes to explainFreezeMechanic,
                -- which just explains why that day isn't tappable for
                -- spending one.
                if freeze_mode_on then
                    local is_yesterday_cell = yest_t
                        and selected_year == yest_t.year and selected_month == yest_t.month
                        and day_num == yest_t.day
                    local on_tap = is_yesterday_cell and promptUseFreezeForYesterday or explainFreezeMechanic

                    local tappable = InputContainer:new{
                        dimen = cell_widget:getSize(),
                        [1]   = cell_widget,
                    }
                    tappable.ges_events = {
                        Tap = { GestureRange:new{ ges = "tap", range = function() return tappable.dimen end } },
                    }
                    function tappable:onTap() on_tap(); return true end
                    cell_widget = tappable
                end

                cur_row[#cur_row + 1] = cell_widget
            end
        end

        -- grid_box centers the (now 10% smaller) weekday-row + day-rows
        -- horizontally within grid_w_full (= cal_w, the same width the
        -- frame around the calendar has always used — see the CAL_SCALE
        -- comment above), while its height is exactly the grid's own
        -- content height (no extra row spans, see the loop below), so
        -- there's no gap left between the last day row and the frame.
        local grid_w_full = cal_w
        local grid_h = wd_h + span_full + #weeks * cell_h + (#weeks - 1) * span_full

        local grid = VerticalGroup:new{ align = "left" }
        grid[#grid + 1] = weekday_row
        grid[#grid + 1] = VerticalSpan:new{ width = span_full }
        for idx, week_row in ipairs(weeks) do
            grid[#grid + 1] = week_row
            if idx < #weeks then
                grid[#grid + 1] = VerticalSpan:new{ width = span_full }
            end
        end

        local grid_box = CenterContainer:new{
            dimen = Geom:new{ w = grid_w_full, h = grid_h },
            grid,
        }

        local calendar = Frames.stack{ SZ = SZ, children = {
            month_header,
            Frames.panel{ w = card_w, SZ = SZ, content = grid_box },
        } }

        -- ── Last days strip ──────────────────────────────────────────────
        -- One dot per day, oldest first: filled for reading, ring for a
        -- frozen day. Left out when the width cannot fit them.
        local function lastDays()
            local d = SZ(Screen:scaleBySize(16))
            local dot_size, dot_gap = Charts.fitDots(SM_RECENT_DAYS, cal_w, d, d)
            if not dot_size then return end
            return {
                title = string.format(_("Last %d days"), SM_RECENT_DAYS),
                children = { Frames.panel{ w = card_w, SZ = SZ, content = CenterContainer:new{
                    dimen = Geom:new{ w = cal_w, h = dot_size },
                    Charts.weekDots{ states = _smRecentDayStates(SM_RECENT_DAYS), size = dot_size,
                        gap = dot_gap, color = CLR_BLACK },
                } } },
            }
        end

        -- Progress toward the next day-based freeze: streaks.days.current % interval
        -- is exact without the watermark (a streak of 7 with a freeze granted at 5
        -- shows 2/5; one that just hit 10 shows 0/5). Using a freeze happens by
        -- tapping yesterday's cell, so this card only displays the count.
        local function freezes()
            local day_progress = streaks.days.current % SUIStreak.FREEZE_DAY_INTERVAL
            local time_min = math.floor(SUIStreak.getFreezeTimeProgress() / 60)
            local time_target_min = math.floor(SUIStreak.FREEZE_TIME_THRESHOLD_SECS / 60)
            return {
                title = _("Freezes"),
                children = { Frames.rows{ w = card_w, SZ = SZ, items = { {
                    icon  = "freeze",
                    label = N_("Freeze available", "Freezes available", freezes_available),
                    sub   = string.format(_("%d/%d days · %d/%d min to next freeze"),
                        day_progress, SUIStreak.FREEZE_DAY_INTERVAL, time_min, time_target_min),
                    value = tostring(freezes_available),
                } } } },
            }
        end

        -- Everything after the calendar should share page 2: try the full layout,
        -- then without the last days; the last attempt stands even if it still
        -- overflows. The streaks stay as rows, like in Reading Insights.
        local function restBlocks(with_last_days)
            local categories = {}
            local last_days = with_last_days and lastDays()
            if last_days then categories[#categories + 1] = last_days end
            for _i, streak_category in ipairs(Frames.streakCategories(card_w, SZ, streaks, Data.fmtDate)) do
                categories[#categories + 1] = streak_category
            end
            if freeze_mode_on then categories[#categories + 1] = freezes() end
            return Frames.flow{ inner_w = inner_w, SZ = SZ, max_h = ctx.page_h, categories = categories }
        end
        local function onOnePage(blocks)
            for i = 2, #blocks do
                if blocks[i].force_new_page then return false end
            end
            return true
        end
        local rest = restBlocks(true)
        if not onOnePage(rest) then rest = restBlocks(false) end

        -- Page 1 is the calendar alone: the rest starts a new page whatever room is left.
        local pages = Frames.flow{ inner_w = inner_w, SZ = SZ, max_h = ctx.page_h,
            categories = { { title = calendar_title, children = { calendar } } } }
        rest[1].force_new_page = true
        for _i, block in ipairs(rest) do pages[#pages + 1] = block end
        return pages
    end

    local win = SUIWindow:new{
        name          = "sui_win_streak_manager",
        icon          = "streak",
        on_back       = opts.on_back,
        title         = function() return _("Streak") end,
        height        = SUIWindow.defaultHeight(),
        position      = "bottom",
        navpager_mode = Config.isNavpagerEnabled and Config.isNavpagerEnabled() or false,
        screens       = {
            __root__ = buildRootScreen,
        },
        on_close = function()
            Data.dropLedger()
        end,
    }
    win:show()
end

return M
