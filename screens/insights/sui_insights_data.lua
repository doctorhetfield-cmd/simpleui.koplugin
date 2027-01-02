-- sui_insights_data.lua — Simple UI
-- Data of the Reading Insights and Streak windows: the stats ledger snapshot
-- of the window session, per-year and per-period figures, streaks and their
-- formatting. The session state is shared by both windows.

local _               = require("infra/sui_i18n").translate
local Config          = require("infra/sui_config")
local Text            = require("infra/sui_text")
local SUIStreak       = require("infra/stats/sui_stats_streak")
local Ledger          = require("infra/stats/sui_stats_ledger")
local Days            = require("infra/stats/sui_stats_days")
local DateNames       = require("infra/sui_datenames")

local Data = {}

-- Opens the statistics DB and calls fn(conn), returns fallback on any error.
local function _withStatsDb(fallback, fn)
    local conn = Config.openStatsDB()
    if not conn then return fallback end

    local ok_fn, result = pcall(fn, conn)
    pcall(conn.close, conn)
    return ok_fn and result or fallback
end

-- ---------------------------------------------------------------------------
-- Session cache of the Reading Insights and Streak windows
-- ---------------------------------------------------------------------------
-- Kept per-year; cleared when the window is closed.
-- _ri_cache[year] = { yearly_stats, monthly_data }
-- _ri_cache.periods / .alltime / .records: the period figures and the reading
-- records of the session.
-- _ledger: the stats ledger snapshot (infra/stats/sui_stats_ledger) the Reading
-- Insights and Streak windows read their daily history from, taken once per
-- window session.
local _ri_cache   = {}
local _ri_activity = {}   -- year -> books and pages per month (SP.getYearActivity), false when unreadable
local _ledger     = nil

-- The ledger snapshot of this window session, nil when the database cannot be
-- read.
local function _getLedger()
    if not _ledger then _ledger = Ledger.get() end
    return _ledger
end

-- ---------------------------------------------------------------------------
-- Reading-insights data fetchers
-- ---------------------------------------------------------------------------

-- Returns { min_year, max_year } of the recorded reading.
local function _riGetYearRange()
    local current_year = tonumber(os.date("%Y"))
    local ledger = _getLedger()
    local min_year, max_year = ledger and ledger:yearRange()
    return { min_year = min_year or current_year, max_year = max_year or current_year }
end

-- Returns { days, pages, duration } for a given year.
local function _riGetYearlyStats(year)
    local ledger = _getLedger()
    if not ledger then return { days = 0, pages = 0, duration = 0 } end
    local days, duration = ledger:yearTotals(year)
    return { days = days, pages = ledger:pagesInYear(year) or 0, duration = duration }
end

-- Returns an array[1..12] of { month="YYYY-MM", days=N, hours=H,
--   label="Jan", label_full="January", month_num=N } for a given year.
local _MONTH_SHORT = {
    _("jan"), _("feb"), _("mar"), _("apr"), _("may"), _("jun"),
    _("jul"), _("aug"), _("sep"), _("oct"), _("nov"), _("dec"),
}
local _MONTH_FULL = {
    _("january"), _("february"), _("march"), _("april"), _("may"), _("june"),    
    _("july"), _("august"), _("september"), _("october"), _("november"), _("december"),
}

local function _riGetMonthlyData(year)
    local ledger = _getLedger()
    local totals = ledger and ledger:monthTotals(year)
    local result = {}
    for m = 1, 12 do
        local h = totals and totals[m].secs / 3600 or 0
        if h >= 1 then h = math.floor(h)
        elseif h > 0 then h = math.floor(h * 10) / 10 end
        result[m] = {
            month      = string.format("%04d-%02d", year, m),
            days       = totals and totals[m].days or 0,
            hours      = h,
            label      = _MONTH_SHORT[m],
            label_full = _MONTH_FULL[m],
            month_num  = m,
        }
    end
    return result
end

-- Returns { days={current,best,best_start,best_end},
--           weeks={current,best,best_start,best_end} } all-time streaks.
local function _riGetStreaks()
    local zero_streak = { current=0, best=0, best_start=0, best_end=0 }
    local default = { days = zero_streak, weeks = zero_streak }
    local ledger = _getLedger()
    if not ledger then return default end
    do
        -- ── Day streaks ──────────────────────────────────────────────────
        -- The ledger's active dates are the days with reading time (rows with
        -- duration > 0, so a crash/force-close leaves no gap). The homescreen
        -- card (sui_stats_provider.lua's fetchStreak) reads the same ledger,
        -- so both feed the same days into the sui_stats_streak walks.
        local dates = ledger:activeDates()

        local today     = os.date("%Y-%m-%d")
        local yesterday = SUIStreak.prevDay(today)

        -- Current and best streaks both go through the shared sui_stats_streak walks
        -- with the frozen dates merged in (none in "real" mode), so this window
        -- agrees with the homescreen "Streak" card.
        local date_strs = {}
        for _, e in ipairs(dates) do date_strs[#date_strs + 1] = e[1] end
        local frozen = SUIStreak.getFrozenDatesInRange(nil, nil)
        local best, first, last = SUIStreak.computeLongestDayStreak(date_strs, { frozen_dates = frozen })
        -- Noon of a "YYYY-MM-DD" day, or 0 without one.
        local function noonOf(day)
            if not day then return 0 end
            return os.time{ year = tonumber(day:sub(1, 4)), month = tonumber(day:sub(6, 7)),
                            day = tonumber(day:sub(9, 10)), hour = 12 }
        end
        local day_streaks = {
            current    = SUIStreak.computeCurrentDayStreak(date_strs, {
                frozen_dates = frozen,
                today        = today,
                yesterday    = yesterday,
            }),
            best       = best,
            best_start = noonOf(first),
            best_end   = noonOf(last),
        }

        -- ── Week streaks ─────────────────────────────────────────────────
        local weeks = ledger:weeks()

        local function parseWeekYear(ts)
            return tonumber(os.date("%G", ts)), tonumber(os.date("%V", ts))
        end

        local function getTotalWeeksInYear(y)
            return tonumber(os.date("%V", os.time{year=y,month=12,day=28}))
        end

        local function isConsecWeek(prev_ts, curr_ts)
            local py, pw = parseWeekYear(prev_ts)
            local cy, cw = parseWeekYear(curr_ts)
            if not py then return false end
            if cy == py and pw == cw + 1 then return true end
            if py == cy + 1 and pw == 1 and cw == getTotalWeeksInYear(cy) then return true end
            return false
        end

        local cur_wk  = os.date("%G-%V")
        local now_t   = os.date("*t")
        local last_wk = os.date("%G-%V", os.time{ year = now_t.year, month = now_t.month, day = now_t.day - 7, hour = 12 })

        -- Week streak entries are {first_ts, last_ts}: [1] marks the current
        -- week, [2] the end of the best run.
        local function computeWeekStreak(entries)
            if #entries == 0 then return zero_streak end
            local function isCurWk(first_ts)
                local wk = os.date("%G-%V", first_ts)
                return wk == cur_wk or wk == last_wk
            end
            local current = 0
            if isCurWk(entries[1][1]) then
                current = 1
                for i = 2, #entries do
                    if isConsecWeek(entries[i-1][1], entries[i][1]) then current = current + 1
                    else break end
                end
            end
            local best, run, best_s, best_e, best_e_tmp = 1, 1, 1, 1, 0
            for i = 2, #entries do
                if isConsecWeek(entries[i-1][1], entries[i][1]) then
                    if run == 1 then best_e_tmp = i - 1 end
                    run = run + 1
                    if run > best then best=run; best_s=i; best_e=best_e_tmp end
                else run = 1 end
            end
            local ts_end   = entries[best_e] and entries[best_e][2] or 0  -- last_ts of last week
            local ts_start = entries[best_s] and entries[best_s][1] or 0  -- first_ts of first week
            return { current=current, best=best, best_start=ts_start, best_end=ts_end }
        end

        return { days = day_streaks, weeks = computeWeekStreak(weeks) }
    end
end

-- ---------------------------------------------------------------------------
-- Period figures: today, this week, the last 7 days and this month, from the
-- ledger time series the home screen also shows, taken once per session.
-- ---------------------------------------------------------------------------
local function _periodTotals()
    if not _ri_cache.periods then
        local ledger = _getLedger()
        local SP = require("infra/stats/sui_stats_provider")
        _ri_cache.periods = ledger and SP.periodTotals(ledger, os.date("*t"))
            or { today_secs = 0, today_pages = 0, week_secs = 0, week_pages = 0,
                 avg_secs = 0, avg_pages = 0, month_secs = 0, month_pages = 0 }
    end
    return _ri_cache.periods
end

-- Returns { seconds=N, pages=N } for the reading done today.
local function _riGetTodayStats()
    local r = _periodTotals()
    return { seconds = r.today_secs, pages = r.today_pages }
end

-- Returns { hours=N, pages=N, book_count=N } across all recorded history.
-- Pages are the sum of the distinct pages of each year.
local function _riGetAllTimeStats()
    if _ri_cache["alltime"] then return _ri_cache["alltime"] end
    local r = { hours = 0, pages = 0, book_count = 0 }

    local ledger = _getLedger()
    if ledger then
        r.hours = math.floor(ledger:totalSeconds() / 3600)
        local year_range = _riGetYearRange()
        for y = year_range.min_year, year_range.max_year do
            r.pages = r.pages + (ledger:pagesInYear(y) or 0)
        end
    end

    local ok_sp, SP = pcall(require, "infra/stats/sui_stats_provider")
    if ok_sp and SP and SP.get then
        local s = SP.get(nil, os.date("%Y"), true)
        r.book_count = s and s.books_total or 0
    end

    _ri_cache["alltime"] = r
    return r
end

-- Best day, week and month of the recorded history (see Days.records).
local function _riGetRecords()
    if not _ri_cache.records then
        local ledger = _getLedger()
        _ri_cache.records = Days.records(ledger and ledger.list or {})
    end
    return _ri_cache.records
end

-- ---------------------------------------------------------------------------
-- Formatting
-- ---------------------------------------------------------------------------

-- Returns a formatted string for a duration in seconds: "Xh Ym" / "Xm" / "0h"
local function _riFmtHours(secs)
    if (secs or 0) < 60 then return string.format(_("%dh"), 0) end
    return Text.formatDuration(secs)
end

-- Formats a timestamp (unix) into a short date string via a {token} template,
-- so translations can reorder the parts.
local function _riFmtDate(ts)
    if not ts or ts <= 0 then return "–" end
    local t = os.date("*t", ts)
    local parts = {
        day2        = string.format("%02d", t.day),
        month_short = DateNames.monthShort()[t.month],
        year2       = string.format("%02d", t.year % 100),
    }
    return (_("{day2} {month_short} '{year2}"):gsub("{([%w_]+)}", parts))
end

-- Formats a large integer with thousands separator (e.g. 1234 → "1,234").
local function _riFmtCount(n)
    n = math.floor(n or 0)
    local s = tostring(n)
    return s:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
end

-- Figures of the periods the Reading Insights window shows besides today and
-- the year: the last 7 days, this week, this month and all time.
local function _riGetPeriodStats()
    local r = _periodTotals()
    return {
        lastweek = { avg_seconds = r.avg_secs, avg_pages = r.avg_pages },
        thisweek = { seconds = r.week_secs, pages = r.week_pages },
        month    = { seconds = r.month_secs, pages = r.month_pages },
        alltime  = _riGetAllTimeStats(),
    }
end

local function _riClearCache()
    _ri_cache   = {}
    _ri_activity = {}
    _ledger     = nil
end

-- Books finished and pages read per month of `year`, nil when the statistics
-- cannot be read.
local function _riGetActivity(year)
    if _ri_activity[year] == nil then
        _ri_activity[year] = require("infra/stats/sui_stats_provider").getYearActivity(_getLedger(), year) or false
    end
    return _ri_activity[year] or nil
end

-- Years the books and pages picker offers: those of the recorded reading and
-- those books were finished in.
local function _riGetActivityYears(year_range)
    local first, last = require("infra/stats/sui_stats_finished").getFinishedYears()
    return math.min(year_range.min_year, first), math.max(year_range.max_year, last)
end

local function _riGetOrFetchYear(year)
    if _ri_cache[year] then return _ri_cache[year] end
    local entry = {
        yearly_stats = _riGetYearlyStats(year),
        monthly_data = _riGetMonthlyData(year),
    }
    _ri_cache[year] = entry
    return entry
end

local function _dropLedger()
    _ledger = nil
end

Data.withStatsDb      = _withStatsDb
Data.getLedger        = _getLedger
Data.getYearRange     = _riGetYearRange
Data.getStreaks       = _riGetStreaks
Data.getTodayStats    = _riGetTodayStats
Data.getPeriodStats   = _riGetPeriodStats
Data.getRecords       = _riGetRecords
Data.getActivity      = _riGetActivity
Data.getActivityYears = _riGetActivityYears
Data.getOrFetchYear   = _riGetOrFetchYear
Data.fmtHours         = _riFmtHours
Data.fmtDate          = _riFmtDate
Data.fmtCount         = _riFmtCount
Data.clearCache       = _riClearCache
Data.dropLedger       = _dropLedger

return Data
