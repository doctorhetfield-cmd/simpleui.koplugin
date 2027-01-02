-- sui_insights_window.lua — Simple UI
-- Reading Insights window: today, the streaks, this week and month, when you
-- read, all time, the records and the figures of each year. A bar at the bottom
-- jumps between its sections and shows the pages of the one on display.

local Device          = require("device")
local Font            = require("ui/font")
local Geom            = require("ui/geometry")
local VerticalGroup   = require("ui/widget/verticalgroup")
local Screen          = Device.screen
local _               = require("infra/sui_i18n").translate
local N_              = require("infra/sui_i18n").ngettext
local Config          = require("infra/sui_config")
local Text            = require("infra/sui_text")
local DateNames       = require("infra/sui_datenames")
local Days            = require("infra/stats/sui_stats_days")
local SUIStyle        = require("features/sui_style")
local UI              = require("infra/sui_core")
local Charts          = require("engines/sui_stats_charts")
local Frames          = require("screens/insights/sui_insights_frames")
local InsightsCharts  = require("screens/insights/sui_insights_charts")
local CenterContainer = require("ui/widget/container/centercontainer")
local Common          = require("screens/stats/sui_stats_common")
local Data            = require("screens/insights/sui_insights_data")
local Clock           = require("infra/stats/sui_stats_clock")
local DayScreen       = require("screens/stats/sui_day_screen")

local M = {}

-- SZ threaded in by the caller (ctx.SZ); falls back to UI.SZ if ever called
-- without one (identical value during a synchronous window build).
local function _riMonthlyChart(inner_w, monthly_data, value_key, selected_year, avail_h, SZ)
    SZ = SZ or UI.SZ
    if not monthly_data or #monthly_data == 0 then return VerticalGroup:new{} end

    local current_year  = tonumber(os.date("%Y", Clock.now()))
    local current_month = os.date("%Y-%m", Clock.now())

    local peak = 1
    for _, m in ipairs(monthly_data) do
        peak = math.max(peak, tonumber(m[value_key]) or 0)
    end

    -- A single row of twelve months; bar_h follows the available height, clamped for legibility.
    local bar_h    = math.max(SZ(Screen:scaleBySize(40)),
                        math.min(SZ(Screen:scaleBySize(90)),
                            math.floor(avail_h * 0.14)))
    local bar_w, bar_gap = Charts.fitBars(#monthly_data, inner_w, SZ(Screen:scaleBySize(40)))
    if not bar_w then return VerticalGroup:new{} end
    local face_lbl = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_CAPTION - 2))
    local lbl_h    = face_lbl.size + SZ(Screen:scaleBySize(2))

    -- The current month of the current year is dark; every other bar is light.
    local values, value_labels, labels, highlight = {}, {}, {}, 0
    for i, m in ipairs(monthly_data) do
        local val = tonumber(m[value_key]) or 0
        values[i]       = val
        value_labels[i] = val > 0 and tostring(val) or ""
        labels[i]       = m.label:lower()
        if selected_year == current_year and m.month == current_month then highlight = i end
    end
    local bars = Charts.bars{
        values = values, peak = peak, bar_w = bar_w, gap = bar_gap,
        max_h = bar_h + lbl_h, avail_h = bar_h + 3 * lbl_h,
        color = SUIStyle.accent(SUIStyle.COLOR.text_primary), highlight = highlight,
        labels = labels, value_labels = value_labels,
        label_face = face_lbl, label_color = SUIStyle.COLOR.text_primary,
    }
    if not bars then return VerticalGroup:new{} end
    return CenterContainer:new{ dimen = Geom:new{ w = inner_w, h = bars:getSize().h }, bars }
end


-- ---------------------------------------------------------------------------
-- Public entry point
-- ---------------------------------------------------------------------------

-- Day streaks and week streaks of the open window, loaded once per session.
local _ri_streaks = nil

-- mode_key persisted across window sessions so the user's last choice is
-- remembered, but is not written to LuaSettings (ephemeral preference).
local _ri_mode_key = "days"  -- "days" | "hours"

--- Opens the Reading Insights window.
--- opts: { on_close = function, on_back = function }
function M.show(opts)
    opts = opts or {}
    local SUIWindow = require("engines/sui_window")

    -- Every opening starts from fresh data: a previous window that never
    -- reached on_close leaves nothing behind.
    Data.clearCache()

    -- Pre-flight: load streaks once; they span all years.
    _ri_streaks = Data.getStreaks()

    local year_range = Data.getYearRange()
    -- Start at the most recent year with data.
    local selected_year = year_range.max_year
    -- The year of the books and pages chart, picked apart from the one above.
    local activity_year = selected_year
    local activity_min, activity_max = Data.getActivityYears(year_range)

    -- Pre-load the initial year's data before opening so there is no blank
    -- flash on first render.
    Data.getOrFetchYear(selected_year)

    -- The chart data of the recent weeks (cached by the stats provider), the
    -- same for every year shown.
    local chart_data = Data.withStatsDb(nil, function(conn)
        return require("infra/stats/sui_stats_provider").getChartData(conn)
    end)

    -- -------------------------------------------------------------------
    -- The window uses a single __root__ screen whose content is rebuilt
    -- each time the year or mode changes via ctx.repaint().
    -- State is held in upvalues (selected_year, _ri_mode_key) so it
    -- survives across repaints without needing the nav stack.
    -- -------------------------------------------------------------------
    -- Sections on display, the first page of each and the pages of the window.
    local nav = { tabs = {}, starts = {}, total = 1 }
    local win_ref  -- filled after SUIWindow:new so callbacks can call repaint

    local function buildRootScreen(ctx)
        local inner_w = ctx.inner_w
        local SZ      = ctx.SZ
        local entry   = Data.getOrFetchYear(selected_year)
        local yearly  = entry.yearly_stats
        local streaks = _ri_streaks
        local today   = Data.getTodayStats()
        local period  = Data.getPeriodStats()

        -- Tallest content one page holds: the frames and charts size to it.
        local avail_h = ctx.page_h - Frames.navBarHeight(SZ)

        local card_w    = Frames.cardWidth(inner_w)
        local content_w = Frames.contentWidth(inner_w, SZ)

        local timeStr = Text.formatDuration

        local function setYear(year)
            selected_year = year
            Data.getOrFetchYear(year)
            ctx.repaint()
        end

        local function openDay(day)
            ctx.push("day", { day = day })
        end

        local function toggleMode()
            _ri_mode_key = (_ri_mode_key == "hours") and "days" or "hours"
            ctx.repaint()
        end

        local recent = InsightsCharts.sections{
            inner_w = content_w, avail_h = avail_h, SZ = SZ, charts = chart_data, fmt_time = Data.fmtHours,
        }

        -- Each section holds the categories added after it, and has a tab in the bar.
        local sections = {}
        local function section(label)
            sections[#sections + 1] = { label = label, categories = {} }
        end
        local function category(title, children)
            local categories = sections[#sections].categories
            categories[#categories + 1] = { title = title, children = children }
        end
        local function tiles(list)
            return Frames.tiles{ w = card_w, SZ = SZ, items = list }
        end
        -- A chart section the data or the width cannot draw is left out.
        local function addChart(children, chart_section)
            if chart_section then
                children[#children + 1] = Frames.card{
                    w = card_w, SZ = SZ, title = chart_section.title, icon = chart_section.icon,
                    content = chart_section.content,
                }
            end
        end

        section(_("Today"))
        local open_today = today.seconds > 0 and function() openDay(Clock.today()) end or nil
        category(_("Today"), { tiles{
            { icon = "clock", label = _("Total time"), value = timeStr(today.seconds), on_tap = open_today },
            { icon = "page",  label = _("Pages read"), value = Data.fmtCount(today.pages), on_tap = open_today },
        } })

        for _i, streak_category in ipairs(Frames.streakCategories(card_w, SZ, streaks, Data.fmtDate)) do
            category(streak_category.title, streak_category.children)
        end

        section(_("Week"))
        local week = {
            tiles{
                { icon = "clock", label = _("Total time"), value = timeStr(period.thisweek.seconds) },
                { icon = "page",  label = _("Pages read"), value = Data.fmtCount(period.thisweek.pages) },
            },
            tiles{
                { icon = "clock", label = _("Average per day"), sub = _("Last 7 days"),
                  value = timeStr(period.lastweek.avg_seconds) },
                { icon = "page",  label = _("Pages per day"), sub = _("Last 7 days"),
                  value = Data.fmtCount(math.floor(period.lastweek.avg_pages + 0.5)) },
            },
        }
        addChart(week, recent.week)
        category(_("This week"), week)

        section(_("Month"))
        local month = { tiles{
            { icon = "clock", label = _("Total time"), value = timeStr(period.month.seconds) },
            { icon = "page",  label = _("Pages read"), value = Data.fmtCount(period.month.pages) },
        } }
        addChart(month, recent.month)
        addChart(month, recent.activity)
        category(_("This month"), month)

        section(_("Habits"))
        local habits = {}
        addChart(habits, recent.hours)
        addChart(habits, recent.weekdays)
        addChart(habits, recent.dayparts)
        category(_("When you read"), habits)

        section(_("Records"))
        category(_("All time"), { tiles{
            { icon = "clock", label = _("Hours read"),     value = Data.fmtCount(period.alltime.hours) },
            { icon = "page",  label = _("Pages read"),     value = Data.fmtCount(period.alltime.pages) },
            { icon = "book",  label = _("Books finished"), value = Data.fmtCount(period.alltime.book_count) },
        } })

        local records = Data.getRecords()
        local best = {}
        local function record(label, rec, sub, on_tap)
            best[#best + 1] = {
                icon = "trophy", label = label, sub = sub, value = timeStr(rec.secs), on_tap = on_tap,
            }
        end
        local function dayDate(day) return Data.fmtDate(Days.noon(day)) end
        if records.day then
            record(_("Best day"), records.day, dayDate(records.day.day),
                function() openDay(records.day.day) end)
            record(_("Best week"), records.week,
                dayDate(records.week.from) .. " – " .. dayDate(records.week.to))
            local year_n, month_n = records.month.month:match("^(%d+)-(%d+)$")
            record(_("Best month"), records.month, (_("{month} {year}"):gsub("{([%w_]+)}", {
                month = DateNames.monthFull()[tonumber(month_n)], year = year_n,
            })))
            category(_("Records"), { Frames.rows{ w = card_w, SZ = SZ, items = best } })
        end

        section(_("Years"))
        local year_left
        if _ri_mode_key == "hours" then
            year_left = { icon = "clock", label = _("Hours read"), value = timeStr(yearly.duration) }
        else
            year_left = {
                icon = "calendar_select", value = Data.fmtCount(yearly.days),
                label = N_("Day read", "Days read", yearly.days),
            }
        end
        year_left.on_tap = toggleMode
        local year = {
            SUIWindow.PeriodDropdown{
                inner_w   = card_w,
                options   = Common.yearOptions(year_range.min_year, year_range.max_year),
                selected  = selected_year,
                on_select = setYear,
            },
            tiles{
                year_left,
                { icon = "page", label = N_("Page read", "Pages read", yearly.pages), value = Data.fmtCount(yearly.pages) },
            },
        }
        local value_key = _ri_mode_key == "hours" and "hours" or "days"
        local months = _riMonthlyChart(content_w, entry.monthly_data, value_key, selected_year, avail_h, SZ)
        if months:getSize().h > 0 then
            year[#year + 1] = Frames.card{
                w = card_w, SZ = SZ, title = _("By month"), icon = "chart", content = months,
            }
        end
        -- The dropdown picks the year of the tiles and the chart: they stay on one page.
        category(_("By year"), { Frames.stack{ SZ = SZ, children = year } })

        -- Its own year dropdown, kept on a page with the card.
        local activity = InsightsCharts.yearActivity{
            inner_w = content_w, avail_h = avail_h, SZ = SZ, activity = Data.getActivity(activity_year),
        }
        category(_("Books and pages"), { Frames.stack{ SZ = SZ, children = {
            SUIWindow.PeriodDropdown{
                inner_w   = card_w,
                options   = Common.yearOptions(activity_min, activity_max),
                selected  = activity_year,
                on_select = function(year)
                    activity_year = year
                    ctx.repaint()
                end,
            },
            Frames.card{
                w = card_w, SZ = SZ, title = activity.title, icon = activity.icon, content = activity.content,
            },
        } } })

        local categories, tabs = Frames.sections(sections)
        local blocks, starts, total = Frames.flow{ inner_w = inner_w, SZ = SZ, max_h = avail_h, categories = categories }
        nav.tabs, nav.starts, nav.total = tabs, {}, total
        for i, tab in ipairs(tabs) do nav.starts[i] = starts[tab.first] end
        return blocks
    end

    -- Built after the root screen, from the sections it left in `nav`.
    local function buildNavBar(ctx)
        local items = {}
        for i, tab in ipairs(nav.tabs) do
            items[i] = {
                label  = tab.label,
                on_tap = function() ctx.go_to_page(nav.starts[i]) end,
            }
        end
        local active = Frames.sectionAt(nav.starts, ctx.page)
        local first  = nav.starts[active]
        return Frames.navBar{
            w = ctx.inner_w, SZ = ctx.SZ, active = active, items = items,
            page = ctx.page - first + 1, pages = (nav.starts[active + 1] or nav.total + 1) - first,
            add_swipe = ctx.addSwipe,
        }
    end

    local function titleFn(ctx)
        return _("Reading Insights")
    end

    local win = SUIWindow:new{
        name          = "sui_win_reading_insights",
        icon          = "chart",
        on_back       = opts.on_back,
        title         = titleFn,
        height        = SUIWindow.defaultHeight(),
        fit_height    = true,
        position      = "bottom",
        navpager_mode = Config.isNavpagerEnabled and Config.isNavpagerEnabled() or false,
        screens       = {
            __root__ = buildRootScreen,
            day      = DayScreen.screens.day,
            day_book = DayScreen.screens.day_book,
        },
        screen_titles  = DayScreen.titles,
        screen_footers = { __root__ = buildNavBar },
        own_pager      = { __root__ = true },
        on_close = function()
            Data.clearCache()
            _ri_streaks = nil
            if opts.on_close then opts.on_close() end
        end,
    }
    win_ref = win
    win:show()
end

return M
