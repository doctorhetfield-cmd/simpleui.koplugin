-- sui_stats_provider.lua — Simple UI
-- Centralised statistics provider for the homescreen.
--
-- Single responsibility: fetch all numeric stats needed by reading_stats and
-- reading_goals in the minimum number of DB roundtrips, cache the result for
-- the current day, and expose a single invalidate() entry point.
-- Consumers read ctx.stats.* — they contain no DB or cache logic of their own.
--
-- DB source: page_stat_data (base table), so SQLite can use the start_time
-- index to bound each scan to its window. Pages read come from the ledger,
-- which counts them on the page_stat view.
--
-- DB roundtrips per cold-cache call: one ledger read (one-row tracking check
--   plus today's rows). Every window and the streak are built from its
--   per-day entries.
-- Reading sessions (see SP.getSessionRecords), the chart data (see
--   SP.getChartData) and the year data (see SP.getYearData) are separate,
--   on-demand queries.
-- Finished books: books_year, books_total, books_months and books_recent are
--   counted from the persistent FinishedBooks ledger (infra/stats/sui_stats_finished),
--   with no DB or sidecar access.

local logger = require("logger")
local Config = require("infra/sui_config")
local BookStatus = require("infra/sui_book_status")
local Perf   = require("infra/sui_perf")
local Finished = require("infra/stats/sui_stats_finished")
local Clock  = require("infra/stats/sui_stats_clock")

local SP = {}

-- ---------------------------------------------------------------------------
-- Cache
-- ---------------------------------------------------------------------------
-- Keyed by day and start of the day (Clock.key()). Invalidated by SP.invalidate(),
-- called from:
--   • main.lua:onCloseDocument   (after a reading session)
--   • module_reading_goals       (after goal thresholds change)
-- The key handles a new day, and another start of the day, without an explicit
-- call. The finished books follow the calendar date instead: the result carries
-- the one they were counted on (_books_day).

local _cache     = nil   -- the stats table
local _cache_day = nil   -- Clock.key() when the cache was built
local _db_stamp  = nil   -- statistics DB change token taken before _cache's queries ran
local _books_dirty = false -- finished-book counts changed since _cache was built

-- Cross-process persistence: _cache lives only for the current KOReader
-- process, so a genuine cold start would otherwise show a "no data yet"
-- placeholder for one frame. To avoid that, the last successful result is
-- also mirrored to disk via sui_store (same pattern as module_books_shared's
-- _last_books_state): writes go through SUISettings:setNoFlush() (in-memory
-- only, no I/O) on every SP.get() recompute, and the actual fsync piggybacks
-- on SimpleUIPlugin:onSuspend(). Worst case on power loss before a suspend:
-- the on-disk copy is simply absent or one session behind — SP.getStale()
-- falls back to nil exactly as it would without this mechanism.
-- The disk read itself happens at most once per process (lazy, on the first
-- SP.getStale() call while _cache is still nil).
local _disk_load_tried = false

local _STALE_STATS_SETTING_KEY = "simpleui_stale_stats_v1"

-- Lazy requires avoid load-order assumptions / circular deps.
local _SUIStore = nil
local function _getSUIStore()
    if not _SUIStore then
        local ok, m = pcall(require, "infra/sui_store")
        if ok then _SUIStore = m end
    end
    return _SUIStore
end

local function _booksModule()
    return package.loaded["modules/sui_module_books_shared"]
end

local _StreakFreeze = nil
local function _getStreakFreeze()
    if not _StreakFreeze then
        local ok, m = pcall(require, "infra/stats/sui_stats_streak")
        if ok then _StreakFreeze = m end
    end
    return _StreakFreeze
end

-- Persists a stale-safe snapshot of `state` to the in-memory settings table
-- only (see the cross-process persistence note above) — never touches disk
-- itself. Only final scalar fields are stored, not the whole `result` table:
-- `_changed`/`_has_books` describe a transition relative to in-memory state
-- that a fresh process has no baseline for, so they are not persisted.
local function _persistStaleStats(state)
    local SUIStore = _getSUIStore()
    if not SUIStore or not SUIStore.setNoFlush then return end
    local snapshot = {
        today_secs    = state.today_secs,
        today_pages   = state.today_pages,
        week_secs     = state.week_secs,
        week_pages    = state.week_pages,
        avg_secs      = state.avg_secs,
        avg_pages     = state.avg_pages,
        month_secs    = state.month_secs,
        month_pages   = state.month_pages,
        year_secs     = state.year_secs,
        total_secs    = state.total_secs,
        total_turns   = state.total_turns,
        today_turns   = state.today_turns,
        streak        = state.streak,
        streak_week   = state.streak_week,
        longest_streak = state.longest_streak,
        books_year    = state.books_year,
        books_total   = state.books_total,
        books_months  = state.books_months,
        books_recent  = state.books_recent,
        db_conn_fatal = state.db_conn_fatal,
    }
    pcall(SUIStore.setNoFlush, SUIStore, _STALE_STATS_SETTING_KEY, snapshot)
end

-- Reads the on-disk mirror back, at most once per process. Returns nil
-- silently on any failure — the caller already treats nil as "no stale data".
local function _loadStaleStatsFromDisk()
    _disk_load_tried = true
    local SUIStore = _getSUIStore()
    if not SUIStore then return nil end
    local ok, v = pcall(SUIStore.readSetting, SUIStore, _STALE_STATS_SETTING_KEY)
    if not ok or type(v) ~= "table" then return nil end
    return v
end

-- ---------------------------------------------------------------------------
-- Internal helpers
-- ---------------------------------------------------------------------------

-- Days of the recent finished-book count (books_recent), today included.
SP.RECENT_BOOK_DAYS = 30

-- First day ("YYYY-MM-DD") of the recent finished-book count, for the calendar
-- date `t` (os.date("*t")). Anchored at noon so that a DST change cannot move a day.
local function recentSince(t)
    return os.date("%Y-%m-%d", os.time{
        year = t.year, month = t.month, day = t.day - (SP.RECENT_BOOK_DAYS - 1), hour = 12 })
end

-- True when the monthly counts `a` and `b` (months[1..12]) are equal.
local function sameMonths(a, b)
    if not (a and b) then return a == b end
    for m = 1, 12 do
        if a[m] ~= b[m] then return false end
    end
    return true
end

local function rownum(v)
    return tonumber(v or 0) or 0
end

-- ---------------------------------------------------------------------------
-- Time-series stats from the stats ledger (infra/stats/sui_stats_ledger): one entry
-- per day with seconds, page turns and distinct pages, so every window is a sum
-- over day labels and pages are counted distinct per day, then summed.
--
-- Two distinct windows feed two different cards:
--   week_date     — Monday of the current calendar week ("This week" card).
--   rolling7_date — today minus 6 full days ("avg 7 days" card). Must stay a
--     true trailing window, independent of week_date.
-- Dates are computed by SP.periodTotals() from the date fields of a single table.
-- ---------------------------------------------------------------------------
local function timeSeriesFromLedger(snap, today_str, week_date, rolling7_date, month_date, year_str)
    local r = {
        today_secs     = 0,
        today_pages    = 0,
        today_turns    = 0,
        week_secs      = 0,
        week_pages     = 0,
        rolling7_secs  = 0,
        rolling7_pages = 0,
        month_secs     = 0,
        month_pages    = 0,
        year_secs      = 0,
        total_secs     = 0,
        total_turns    = 0,
    }
    for _, e in ipairs(snap.list) do
        local d = e.day
        r.total_secs  = r.total_secs + e.secs
        r.total_turns = r.total_turns + e.turns
        if d:sub(1, 4) == year_str then r.year_secs = r.year_secs + e.secs end
        if d >= month_date then
            r.month_secs, r.month_pages = r.month_secs + e.secs, r.month_pages + e.pages
        end
        if d >= rolling7_date then
            r.rolling7_secs, r.rolling7_pages = r.rolling7_secs + e.secs, r.rolling7_pages + e.pages
        end
        if d >= week_date then
            r.week_secs, r.week_pages = r.week_secs + e.secs, r.week_pages + e.pages
        end
        if d == today_str then
            r.today_secs, r.today_pages, r.today_turns = e.secs, e.pages, e.turns
        end
    end
    r.avg_secs  = math.floor(r.rolling7_secs  / 7)
    r.avg_pages = math.floor(r.rolling7_pages / 7)
    return r
end

--- Time series of the ledger snapshot `snap` for the day `t`, the date fields of
--- Clock.now(): today, the calendar week from Monday, the last 7 days and the
--- month. Shared by SP.get() and the Reading Insights window.
function SP.periodTotals(snap, t)
    -- Dates built from the date fields at noon, so no DST change, even one at
    -- midnight, can move them to another day.
    local function dayOf(day)
        local d = os.date("*t", os.time{ year = t.year, month = t.month, day = day, hour = 12 })
        return string.format("%04d-%02d-%02d", d.year, d.month, d.day)
    end
    -- t.wday: 1=Sunday, 2=Monday, ..., 7=Saturday -> days since Monday = (t.wday-2) % 7
    return timeSeriesFromLedger(snap, dayOf(t.day), dayOf(t.day - (t.wday - 2) % 7),
                                dayOf(t.day - 6), dayOf(1), tostring(t.year))
end

-- ---------------------------------------------------------------------------
-- Query 2: reading streak.
--
-- The active days (days with reading time, so a crash/force-close leaves no
-- gap) come from the stats ledger (infra/stats/sui_stats_ledger), the same source as
-- the Streak Manager calendar and the Reading Insights window: a day keeps the
-- label it was recorded with, even after the UTC offset changes. They are
-- merged with any Streak Manager frozen dates before handing off to
-- sui_stats_streak's shared walk — frozen days are never written into
-- page_stat_data itself.
-- ---------------------------------------------------------------------------
local STREAK_DOTS_DAYS = 14

-- "YYYY-MM-DD" of every day with reading time, newest first.
local function activeDaysOf(snap)
    local days = {}
    for i, e in ipairs(snap:activeDates()) do days[i] = e[1] end
    return days
end

-- Current streak, plus the state of each of the last STREAK_DOTS_DAYS days,
-- oldest first (the last entry is today): "read", "frozen" (covered by a spent
-- freeze) or "none". `week_dates` are those dates, pre-computed by SP.get().
local function fetchStreak(active, today_str, week_dates)
    local streak = 0
    local week
    local ok, err = pcall(function()
        local SF = _getStreakFreeze()
        if not (active and SF and SF.computeCurrentDayStreak) then return end
        local frozen = SF.getFrozenDatesInRange and SF.getFrozenDatesInRange(nil, nil) or {}
        streak = SF.computeCurrentDayStreak(active, {
            frozen_dates = frozen,
            today        = today_str,
        })
        local state_of = {}
        for _, d in ipairs(frozen) do state_of[d] = "frozen" end
        for _, d in ipairs(active) do state_of[d] = "read" end
        week = {}
        for i, d in ipairs(week_dates) do week[i] = state_of[d] or "none" end
    end)
    if not ok then
        logger.warn("simpleui: stats_provider: fetchStreak failed: " .. tostring(err))
    end
    return streak, week
end

-- Longest run of consecutive active days (frozen days count, like in the
-- current streak), memoized over the completed days; today only extends it
-- through `current`. The key changes with the day rollover, a ledger rebuild
-- and the frozen dates, so the memo outlives SP.invalidate*().
local _longest_key, _longest_prefix

-- `current` is today's running streak; nil when it cannot be computed.
local function longestStreak(snap, active, frozen, today_str, current)
    local longest
    local ok, err = pcall(function()
        local SF = _getStreakFreeze()
        if not (active and SF and SF.computeLongestDayStreak) then return end
        local state = snap.state
        local stamp = state.token or string.format("%d:%d:%d", state.count, state.min_t, state.max_t)
        local key = string.format("%d:%s|%s", state.through, stamp, table.concat(frozen, ","))
        if key ~= _longest_key then
            local done, done_frozen = {}, {}
            for _, d in ipairs(active) do
                if d < today_str then done[#done + 1] = d end
            end
            for _, d in ipairs(frozen) do
                if d < today_str then done_frozen[#done_frozen + 1] = d end
            end
            _longest_prefix = SF.computeLongestDayStreak(done, { frozen_dates = done_frozen })
            _longest_key = key
        end
        longest = math.max(_longest_prefix, current)
    end)
    if not ok then
        logger.warn("simpleui: stats_provider: longestStreak failed: " .. tostring(err))
    end
    return longest
end

-- ---------------------------------------------------------------------------
-- Status counts (unread / reading / complete / abandoned / dnf)
-- ---------------------------------------------------------------------------
-- Whole-library breakdown by reading status. reading_stats' status_* cards
-- leave out complete (a "Status — Finished" card would near-duplicate
-- total_books), but this returns all of them so callers can decide which to
-- show. As in the sidecars, "abandoned" is On hold and "dnf" is Abandoned.
--
-- Unlike the finished-books scan above, which only sees books present in
-- ReadHistory (i.e. opened at least once), this needs every book in the
-- library, so it walks sui_library_scan's file list — itself mtime-cached
-- per directory — and classifies each one from its sidecar percent/status,
-- reusing the same module_books_shared cache as the finished-books scan.
-- Cached independently of the time-series `_cache` above and computed on
-- demand.

local _status_cache = nil  -- { unread=, reading=, complete=, abandoned=, dnf= } | nil

-- Classifies one book from its sidecar percent/status pair, using the same
-- vocabulary as sui_book_grid.lua's badge logic.
-- Maps a book's sidecar percent/status to its status bucket name.
local function _statusBucket(percent, status)
    if BookStatus.isMarked(status) then
        return status
    elseif (percent or 0) > 0 then
        return "reading"
    end
    return "unread"
end

local function _classifyStatusEntry(counts, percent, status)
    local bucket = _statusBucket(percent, status)
    counts[bucket] = counts[bucket] + 1
end

--- Whole-library book counts by reading status. Cached until
--- SP.invalidateStatusCounts() runs, so repeat calls in the same render
--- pass are free.
function SP.getStatusCounts()
    if _status_cache then return _status_cache end

    local counts = { unread = 0, reading = 0, complete = 0, abandoned = 0, dnf = 0 }
    local ok_scan, LibraryScan = pcall(require, "engines/sui_library_scan")
    local home = ok_scan and LibraryScan and LibraryScan.resolveHomeDir()
    local SH   = package.loaded["modules/sui_module_books_shared"]
    if not (home and SH and SH.sidecarData) then
        _status_cache = counts
        return counts
    end

    for _, fp in ipairs(LibraryScan.getFileList(home)) do
        local data    = SH.sidecarData(fp, true)
        local percent = data and data.percent
        local status  = data and type(data.summary) == "table" and data.summary.status or nil
        _classifyStatusEntry(counts, percent, status)
    end

    _status_cache = counts
    return counts
end

--- Moves one library book between status buckets in the cached counts, so a
--- single status change does not require recounting the whole library. No-op
--- when counts were never computed or the book is not part of the library;
--- counts are dropped for a recount when the library has not been scanned.
--- The cached table is replaced rather than mutated: callers may still hold
--- the previous one.
function SP.applyStatusChange(fp, pre_percent, pre_status, post_percent, post_status)
    local from = _statusBucket(pre_percent, pre_status)
    local to   = _statusBucket(post_percent, post_status)
    if not _status_cache or from == to then return end

    local ok_scan, LibraryScan = pcall(require, "engines/sui_library_scan")
    local home = ok_scan and LibraryScan and LibraryScan.resolveHomeDir()
    if not home then return end

    local listed = LibraryScan.cachedContains(home, fp)
    if listed == nil then
        _status_cache = nil
        return
    end
    if not listed then return end

    local counts = {}
    for bucket, n in pairs(_status_cache) do counts[bucket] = n end
    counts[from] = math.max(0, counts[from] - 1)
    counts[to]   = counts[to] + 1
    _status_cache = counts
end

--- Updates the ledger and the cached status counts for the book that was just
--- closed in the reader. The reader's live settings are newer than the sidecar
--- on disk and stay valid until the reader widget closes, so this must run
--- from the close handler.
function SP.syncClosedBook(fp)
    local ReaderUI     = package.loaded["apps/reader/readerui"]
    local ui           = ReaderUI and ReaderUI.instance
    local doc_settings = ui and type(ui.doc_settings) == "table" and ui.doc_settings or nil
    if doc_settings and Finished.syncBook(fp, doc_settings) then SP.invalidateBooks() end

    -- The pre-session state comes from the sidecar cache; without an entry the
    -- bucket the book left is unknown, so the counts are recomputed instead.
    local SH     = _booksModule()
    local get    = SH and (SH._cacheGetRaw or SH._cacheGet)
    local cached = get and get(fp)
    if not cached then
        SP.invalidateStatusCounts()
        return
    end

    local pre_summary  = cached.summary
    local post_summary = doc_settings and doc_settings:readSetting("summary")
    local footer       = ui and ui.view and ui.view.footer
    local post_percent = footer and footer.percent_finished
        or doc_settings and doc_settings:readSetting("percent_finished")
    SP.applyStatusChange(fp,
        cached.percent, type(pre_summary) == "table" and pre_summary.status or nil,
        post_percent,   type(post_summary) == "table" and post_summary.status or nil)
end

--- Forces the next SP.getStatusCounts() call to recompute. Called from
--- SP.invalidate() so status counts share the same invalidation triggers as
--- the rest of this provider.
function SP.invalidateStatusCounts()
    _status_cache = nil
end

-- ---------------------------------------------------------------------------
-- Reading sessions
-- ---------------------------------------------------------------------------
-- Page events are grouped into sessions: an event joins the running session
-- when it starts at most SESSION_GAP_SECS after the previous one ended, and
-- each event counts for at most SESSION_GAP_SECS (a reader left open on a
-- page must not inflate a session). Sessions shorter than
-- SESSION_MIN_SECS are ignored. The window functions need SQLite 3.25 or
-- newer; a failed query is cached for the day too, so an unsupported SQLite
-- costs one attempt, not one per refresh.
--
-- Cached for the day, like the time series, and dropped by the same
-- invalidations. Computed on demand: only when a card that shows a record is
-- selected.
local RECORDS_WINDOW_DAYS = 90
local SESSION_GAP_SECS    = 600
local SESSION_MIN_SECS    = 60

local _records     = nil   -- the records table, or false when the query failed
local _records_day = nil   -- Clock.key() when _records was built

local function fetchSessionRecords(conn, since)
    local records = { sessions = 0, longest_secs = 0, avg_secs = 0, pages_per_hour = 0 }
    local ok, err = pcall(function()
        local rw = conn:exec(string.format([[
            WITH ev AS (
                SELECT start_time AS s, MIN(duration, %d) AS d, id_book || '@' || page AS pg,
                       CASE WHEN start_time - LAG(start_time + MIN(duration, %d)) OVER (ORDER BY start_time) <= %d
                            THEN 0 ELSE 1 END AS brk
                FROM page_stat_data
                WHERE start_time >= %d AND duration > 0
            ), grouped AS (
                SELECT d, pg, SUM(brk) OVER (ORDER BY s ROWS UNBOUNDED PRECEDING) AS g FROM ev
            ), sessions AS (
                SELECT SUM(d) AS secs, COUNT(DISTINCT pg) AS pages FROM grouped GROUP BY g
            )
            SELECT COUNT(*), COALESCE(MAX(secs), 0), COALESCE(AVG(secs), 0),
                   COALESCE(SUM(pages), 0), COALESCE(SUM(secs), 0)
            FROM sessions WHERE secs >= %d;
        ]], SESSION_GAP_SECS, SESSION_GAP_SECS, SESSION_GAP_SECS, since, SESSION_MIN_SECS))
        if not (rw and rw[1] and rw[1][1]) then return end
        records.sessions     = rownum(rw[1][1])
        records.longest_secs = rownum(rw[2] and rw[2][1])
        records.avg_secs     = rownum(rw[3] and rw[3][1])
        local pages, secs    = rownum(rw[4] and rw[4][1]), rownum(rw[5] and rw[5][1])
        if secs > 0 then records.pages_per_hour = pages * 3600 / secs end
    end)
    if not ok then
        logger.warn("simpleui: stats_provider: fetchSessionRecords failed: " .. tostring(err))
        return false
    end
    return records
end

--- Reading-session records of the last RECORDS_WINDOW_DAYS days:
--- { sessions, longest_secs, avg_secs, pages_per_hour } (all zero when there is
--- no reading). pages_per_hour counts each page once per session, like the
--- per-day page counts elsewhere. Returns nil without a DB connection or when the
--- query failed. The same table is returned until the cache is invalidated.
function SP.getSessionRecords(db_conn)
    if not db_conn then return nil end
    local today = Clock.key()
    if _records_day ~= today then
        _records     = fetchSessionRecords(db_conn, os.time() - RECORDS_WINDOW_DAYS * 86400)
        _records_day = today
    end
    return _records or nil
end

-- ---------------------------------------------------------------------------
-- A year ago — the book read the most in the week around today's date one year
-- back. Cached per day, dropped by SP.invalidate().
-- ---------------------------------------------------------------------------
local _year_ago     = nil   -- the result, or false when nothing was read
local _year_ago_day = nil   -- Clock.key() when _year_ago was built

local function fetchYearAgo(conn)
    local from, to = require("infra/stats/sui_stats_year_ago").window(Clock.now())
    local result = false
    local ok, err = pcall(function()
        local rw = conn:exec(string.format([[
            SELECT b.title, b.authors, SUM(p.duration),
                   COUNT(DISTINCT %s)
            FROM page_stat_data p JOIN book b ON b.id = p.id_book
            WHERE p.start_time >= %d AND p.start_time < %d AND p.duration > 0
            GROUP BY p.id_book ORDER BY SUM(p.duration) DESC LIMIT 1;
        ]], Clock.sqlDay("p.start_time"), from, to))
        if not (rw and rw[1] and rw[1][1]) then return end
        -- The statistics plugin stores "N/A" for a book without authors.
        local authors = tostring(rw[2] and rw[2][1] or "")
        result = {
            title   = tostring(rw[1][1] or ""),
            authors = authors ~= "N/A" and authors or "",
            secs    = rownum(rw[3] and rw[3][1]),
            days    = rownum(rw[4] and rw[4][1]),
        }
    end)
    if not ok then
        logger.warn("simpleui: stats_provider: fetchYearAgo failed: " .. tostring(err))
        return nil
    end
    return result
end

--- The book read the most in the week around today's date a year ago:
--- { title, authors, secs, days }, false when nothing was read then. Returns nil
--- when the day is not cached and there is no DB connection, or the query failed.
function SP.getYearAgo(db_conn)
    local today = Clock.key()
    if _year_ago_day ~= today then
        if not db_conn then return nil end
        local found = fetchYearAgo(db_conn)
        if found == nil then return nil end
        _year_ago, _year_ago_day = found, today
    end
    return _year_ago
end

-- ---------------------------------------------------------------------------
-- Chart data — seconds read per day of the current week and per hour of the
-- day. Computed on demand, only when a chart card is selected, from the
-- heatmap data layer (which counts each page once per day). Cached per day and
-- dropped by SP.invalidate() / SP.invalidateTimeSeries().
-- ---------------------------------------------------------------------------
local _charts     = nil   -- the chart table, or false when the queries failed
local _charts_day = nil   -- Clock.key() when _charts was built

local function dropChartData()
    _charts_day = nil
    local HD = package.loaded["infra/stats/sui_stats_heatmap"]
    if HD then HD.invalidate() end
end

-- The days before today never change during a session, so their share of the
-- chart data is kept in the settings store and rebuilt once a day;
-- every refresh only queries today. SP.invalidate() (a full reset) drops it.
local _CHART_HISTORY_KEY = "simpleui_chart_history_v1"

-- Same for the months of the year before today (see fetchYearData).
local _YEAR_HISTORY_KEY = "simpleui_year_history_v1"

local function dropChartHistory()
    local SUIStore = _getSUIStore()
    if SUIStore and SUIStore.delNoFlush then
        pcall(SUIStore.delNoFlush, SUIStore, _CHART_HISTORY_KEY)
        pcall(SUIStore.delNoFlush, SUIStore, _YEAR_HISTORY_KEY)
    end
end

-- Returns { day, days = { ["YYYY-MM-DD"] = secs }, by_hour = [weekday][hour] }
-- for the days up to yesterday, or nil plus the fatal flag when a query failed.
local function chartHistory(conn, day_key, days_start, hour_start, yesterday)
    local SUIStore = _getSUIStore()
    if SUIStore then
        local ok, stored = pcall(SUIStore.readSetting, SUIStore, _CHART_HISTORY_KEY)
        if ok and type(stored) == "table" and stored.day == day_key and stored.days then return stored end
    end
    local HD = require("infra/stats/sui_stats_heatmap")
    local days, fatal_daily = HD.getDailyReadingData(days_start, yesterday, conn)
    local by_hour, fatal_hour = HD.getWeekdayHourReadingData(hour_start, yesterday, conn)
    if fatal_daily or fatal_hour then return nil, true end
    local history = { day = day_key, days = days, by_hour = by_hour }
    if SUIStore and SUIStore.setNoFlush then
        pcall(SUIStore.setNoFlush, SUIStore, _CHART_HISTORY_KEY, history)
    end
    return history
end

local function fetchChartData(conn)
    local HD = require("infra/stats/sui_stats_heatmap")
    local t = os.date("*t", Clock.now())
    local monday_offset = (t.wday - 2) % 7   -- t.wday: 1 = Sunday
    -- Noon-anchored so that a DST change cannot move a day.
    local function weekDay(i)
        return os.time{ year = t.year, month = t.month, day = t.day - monday_offset + i, hour = 12 }
    end
    local today     = os.time{ year = t.year, month = t.month, day = t.day, hour = 12 }
    local yesterday = os.time{ year = t.year, month = t.month, day = t.day - 1, hour = 12 }
    local hour_start = HD.getWeekBlockRange(HD.HOUR_CHART_WEEKS, 0)
    local days_start = weekDay(-7 * (HD.HEAT_WEEKS - 1))

    local history = chartHistory(conn, Clock.key(), days_start, hour_start, yesterday)
    if not history then return false end
    local daily_today, fatal_daily = HD.getDailyReadingData(today, today, conn)
    local hour_today, fatal_hour = HD.getWeekdayHourReadingData(today, today, conn)
    if fatal_daily or fatal_hour then return false end

    local days = {}
    for day, secs in pairs(history.days) do days[day] = secs end
    for day, secs in pairs(daily_today) do days[day] = (days[day] or 0) + secs end

    local week = { secs = {}, total = 0, today = monday_offset + 1 }
    for i = 1, 7 do
        week.secs[i] = days[os.date("%Y-%m-%d", weekDay(i - 1))] or 0
        week.total   = week.total + week.secs[i]
    end
    local by_hour = {}
    for wd = 1, 7 do
        by_hour[wd] = {}
        for h = 0, 23 do
            by_hour[wd][h] = (history.by_hour[wd] and history.by_hour[wd][h] or 0)
                + (hour_today[wd] and hour_today[wd][h] or 0)
        end
    end
    local hours, peak_hour = HD.hourTotals(by_hour)
    local weekdays, peak_weekday = HD.weekdayTotals(by_hour)
    return { week = week, days = days, hours = hours, peak_hour = peak_hour,
             weekdays = weekdays, peak_weekday = peak_weekday }
end

--- Chart data: { week = { secs[1..7] (Monday first), total, today (index) },
--- days = { ["YYYY-MM-DD"] = secs } for the last HD.HEAT_WEEKS weeks,
--- hours = secs[1..24] (hour 0 first), peak_hour (0-23, nil without reading),
--- weekdays = secs[1..7] (Monday first), peak_weekday (1-7, nil without
--- reading) }.
--- Returns nil without a DB connection or when a query failed. The same table
--- is returned until the cache is invalidated.
function SP.getChartData(db_conn)
    if not db_conn then return nil end
    local today = Clock.key()
    if _charts_day ~= today then
        _charts     = fetchChartData(db_conn)
        _charts_day = today
    end
    return _charts or nil
end

-- ---------------------------------------------------------------------------
-- Year data — seconds read per month of the current year. Computed on demand,
-- only when a card drawing the year is selected, from the heatmap data layer.
-- Cached per day and dropped by SP.invalidate() / SP.invalidateTimeSeries().
-- ---------------------------------------------------------------------------
local _year     = nil   -- the year table, or false when the query failed
local _year_day = nil   -- Clock.key() when _year was built

-- Seconds read per month of the year up to yesterday, kept in the settings
-- store and rebuilt once a day, so a refresh only queries today.
-- Nil when a query failed.
local function yearHistory(conn, t, day_key)
    local SUIStore = _getSUIStore()
    if SUIStore then
        local ok, stored = pcall(SUIStore.readSetting, SUIStore, _YEAR_HISTORY_KEY)
        if ok and type(stored) == "table" and stored.day == day_key and type(stored.months) == "table" then
            return stored.months
        end
    end
    local HD = require("infra/stats/sui_stats_heatmap")
    local months
    if t.month == 1 and t.day == 1 then
        months = HD.monthTotals({}, t.year)
    else
        -- Noon-anchored so that a DST change cannot move a day.
        local daily, fatal = HD.getDailyReadingData(
            os.time{ year = t.year, month = 1, day = 1, hour = 12 },
            os.time{ year = t.year, month = t.month, day = t.day - 1, hour = 12 }, conn)
        if fatal then return nil end
        months = HD.monthTotals(daily, t.year)
    end
    if SUIStore and SUIStore.setNoFlush then
        pcall(SUIStore.setNoFlush, SUIStore, _YEAR_HISTORY_KEY, { day = day_key, months = months })
    end
    return months
end

local function fetchYearData(conn)
    local HD = require("infra/stats/sui_stats_heatmap")
    local t = os.date("*t", Clock.now())
    local months = yearHistory(conn, t, Clock.key())
    if not months then return false end
    local today = os.time{ year = t.year, month = t.month, day = t.day, hour = 12 }
    local daily_today, fatal = HD.getDailyReadingData(today, today, conn)
    if fatal then return false end
    local out = {}
    for m = 1, 12 do out[m] = months[m] or 0 end
    for _, secs in pairs(daily_today) do out[t.month] = out[t.month] + secs end
    return { months = out, month = t.month }
end

--- Year data: { months = secs[1..12] (January first), month = current month
--- (1-12) }. Returns nil without a DB connection or when the query failed. The
--- same table is returned until the cache is invalidated.
function SP.getYearData(db_conn)
    if not db_conn then return nil end
    local today = Clock.key()
    if _year_day ~= today then
        _year     = fetchYearData(db_conn)
        _year_day = today
    end
    return _year or nil
end

-- ---------------------------------------------------------------------------
-- Year activity — books finished and pages read per month of a year, the pages
-- from the stats ledger. Computed on demand, only when the Reading Insights
-- window is open. Cached per year and per day; dropped by SP.invalidate() /
-- SP.invalidateTimeSeries() / SP.invalidateBooks().
-- ---------------------------------------------------------------------------
local _activity     = {}    -- year -> the activity table
local _activity_day = nil   -- Clock.key() when _activity was built

local function fetchYearActivity(snap, year)
    local months = snap:monthTotals(year)
    local books, pages = {}, {}
    for m = 1, 12 do books[m], pages[m] = 0, months[m].pages end

    local total_books, total_pages = 0, 0
    for _, book in ipairs(Finished.getFinishedBooks(year)) do
        local _, m = Finished.parseStamp(book.date_finished)
        if m and not book.exclude_from_goals then books[m] = books[m] + (book.count or 1) end
    end
    for m = 1, 12 do
        total_books, total_pages = total_books + books[m], total_pages + pages[m]
    end
    local current = os.date("*t", Clock.now())
    return { books = books, pages = pages, month = year == current.year and current.month or 12,
             total_books = total_books, total_pages = total_pages }
end

--- Year activity of `year` (default: the current one): { books = count[1..12],
--- pages = count[1..12] (January first), month = last month with data to draw
--- (1-12; 12 for a past year), total_books, total_pages }, with the pages taken
--- from `snap`, the caller's stats ledger snapshot. Returns nil without one. The
--- same table is returned until the cache is invalidated.
function SP.getYearActivity(snap, year)
    if not snap then return nil end
    local today = Clock.key()
    if _activity_day ~= today then
        _activity     = {}
        _activity_day = today
    end
    year = year or tonumber(os.date("%Y", Clock.now()))
    if _activity[year] == nil then _activity[year] = fetchYearActivity(snap, year) end
    return _activity[year]
end

-- Partial-invalidation flag, declared here so SP.get(), SP.invalidate() and
-- SP.invalidateTimeSeries() all close over the same local.
--   _streak_day: Clock.key() of the day the cached streak is known-unchanged
--     on, else nil; consumed by SP.get(). (_books_dirty, declared with the cache, is the
--     equivalent for the book counts.)
local _streak_day = nil

-- ---------------------------------------------------------------------------
-- SP.get(db_conn, needs_books) — main entry point.
--
-- db_conn:     shared ljsqlite3 connection from ctx.db_conn (may be nil if
--              the DB is unavailable; returns a zero-filled table then).
-- needs_books: when true, fills books_year/books_total/books_months/
--              books_recent (the last SP.RECENT_BOOK_DAYS days, today included)
--              from the finished-books ledger. Pass false when no active module
--              consumes those fields. Defaults to true.
--
-- Returns a table; sets result.db_conn_fatal = true on a fatal DB error
-- (caller should propagate to ctx.db_conn_fatal).
-- ---------------------------------------------------------------------------
function SP.get(db_conn, needs_books)
    if needs_books == nil then needs_books = true end
    local day_key     = Clock.key()
    local t           = os.date("*t", Clock.now())
    local today_str   = Clock.today()
    local books_t     = os.date("*t")
    local books_day   = os.date("%Y-%m-%d")

    -- Cache hit: same day. When needs_books=true, the cache must
    -- also carry the books data of this calendar date — books_total > 0 isn't a reliable
    -- sentinel for a user with zero finished books, so completeness is
    -- tracked with the explicit `_has_books` flag instead.
    if _cache and _cache_day == day_key then
        if not needs_books or (_cache._has_books and _cache._books_day == books_day and not _books_dirty) then
            return _cache
        end
        -- DB fields are already correct; only the book counts need to run.
        local result = {
            today_secs    = _cache.today_secs,
            today_pages   = _cache.today_pages,
            week_secs     = _cache.week_secs,
            week_pages    = _cache.week_pages,
            avg_secs      = _cache.avg_secs,
            avg_pages     = _cache.avg_pages,
            month_secs    = _cache.month_secs,
            month_pages   = _cache.month_pages,
            year_secs     = _cache.year_secs,
            total_secs    = _cache.total_secs,
            total_turns   = _cache.total_turns,
            today_turns   = _cache.today_turns,
            streak        = _cache.streak,
            streak_week   = _cache.streak_week,
            longest_streak = _cache.longest_streak,
            books_year    = 0,
            books_total   = 0,
            db_conn_fatal = _cache.db_conn_fatal,
            _has_books    = true,
            _books_day    = books_day,
            _changed      = { timeseries = false, streak = false, books = true },
        }
        local by, bt, bm, br = Finished.countFinishedBooks(tostring(books_t.year), recentSince(books_t))
        result.books_year   = by
        result.books_total  = bt
        result.books_months = bm
        result.books_recent = br
        _books_dirty = false
        _cache = result
        return result
    end

    -- The last STREAK_DOTS_DAYS days, oldest first. Anchored at noon so
    -- that a DST change cannot move a day.
    local streak_week_dates = {}
    for i = 1, STREAK_DOTS_DAYS do
        streak_week_dates[i] = os.date("%Y-%m-%d", os.time{
            year = t.year, month = t.month, day = t.day - (STREAK_DOTS_DAYS - i), hour = 12 })
    end
    -- _changed tells consumers which categories were re-fetched this call, so
    -- updateStats() can skip rebuilding cards whose data is unchanged.
    local streak_carried = _streak_day == day_key
    _streak_day = nil

    local result = {
        today_secs    = 0,
        today_pages   = 0,
        week_secs     = 0,
        week_pages    = 0,
        avg_secs      = 0,
        avg_pages     = 0,
        month_secs    = 0,
        month_pages   = 0,
        year_secs     = 0,
        total_secs    = 0,
        total_turns   = 0,
        today_turns   = 0,
        streak        = 0,
        books_year    = 0,
        books_total   = 0,
        db_conn_fatal = false,
        _changed      = { timeseries = true, streak = not streak_carried, books = true },
    }

    -- ── DB queries ────────────────────────────────────────────────────────
    -- Taken before the queries: a write landing meanwhile changes the stamp
    -- compared by SP.invalidateTimeSeriesIfDbChanged(), never the reverse.
    local db_stamp = Config.getStatsDbStamp()
    local queries_ok = false
    if db_conn then
        local snap, snap_err = require("infra/stats/sui_stats_ledger").get(db_conn)
        Perf.mark("stats: ledger done")
        queries_ok = snap ~= nil
        if snap then
            local ts = SP.periodTotals(snap, t)
            result.today_secs  = ts.today_secs
            result.today_pages = ts.today_pages
            result.week_secs   = ts.week_secs
            result.week_pages  = ts.week_pages
            result.avg_secs    = ts.avg_secs
            result.avg_pages   = ts.avg_pages
            result.month_secs  = ts.month_secs
            result.month_pages = ts.month_pages
            result.year_secs   = ts.year_secs
            result.total_secs  = ts.total_secs
            result.total_turns = ts.total_turns
            result.today_turns = ts.today_turns
            Perf.mark("stats: time series done")
        elseif Config.isFatalDbError(snap_err) then
            result.db_conn_fatal = true
        end

        if not result.db_conn_fatal then
            -- Streak Manager freeze mechanic (time-based earning hook):
            -- no-op when the freeze mechanic is disabled.
            Perf.mark("stats: freeze module loading")
            local SF = _getStreakFreeze()
            Perf.mark("stats: freeze module loaded")
            if SF and SF.advanceFreezeTimeFromTotalSecs then
                pcall(SF.advanceFreezeTimeFromTotalSecs, result.total_secs)
            end
            Perf.mark("stats: freeze time done")

            if streak_carried then
                -- Streak only changes on the first session of a new day;
                -- for later sessions the same day, reuse the cached value.
                result.streak      = (_cache and _cache.streak) or 0
                result.streak_week = _cache and _cache.streak_week
                result.longest_streak = _cache and _cache.longest_streak
            else
                local active = snap and activeDaysOf(snap)
                result.streak, result.streak_week = fetchStreak(active, today_str, streak_week_dates)
                Perf.mark("stats: current streak done")
                local frozen = {}
                pcall(function()
                    local SF = _getStreakFreeze()
                    frozen = SF and SF.getFrozenDatesInRange and SF.getFrozenDatesInRange(nil, nil) or {}
                end)
                result.longest_streak = snap and longestStreak(snap, active, frozen, today_str, result.streak)
                Perf.mark("stats: longest streak done")

                -- Streak Manager freeze mechanic (day-based earning hook):
                -- only reached when the streak was actually just
                -- recomputed, so this cannot double-grant within one day.
                if SF and SF.maybeGrantDayFreeze then
                    pcall(SF.maybeGrantDayFreeze, result.streak)
                end
            end
        end
    end

    -- ── Finished-book counts (year + total, from the ledger) ──────────────
    local previous = _cache
    if needs_books then
        Perf.mark("stats: before finished books")
        local by, bt, bm, br = Finished.countFinishedBooks(tostring(books_t.year), recentSince(books_t))
        Perf.mark("stats: finished books done")
        result.books_year   = by
        result.books_total  = bt
        result.books_months = bm
        result.books_recent = br
        result._changed.books = not (previous and previous._has_books
            and previous.books_year == by and previous.books_total == bt
            and previous.books_recent == br and sameMonths(previous.books_months, bm))
        result._has_books = true
        result._books_day = books_day
        _books_dirty = false
    elseif previous and previous._books_day == books_day and not _books_dirty then
        -- Counted earlier today and unchanged since: carried over.
        result.books_year   = previous.books_year
        result.books_total  = previous.books_total
        result.books_months = previous.books_months
        result.books_recent = previous.books_recent
        result._changed.books = false
        result._has_books = true
        result._books_day = books_day
    else
        -- Not counted: the last known counts only feed the cold-start
        -- snapshot, and a later needs_books=true call counts them.
        result.books_year   = previous and previous.books_year or 0
        result.books_total  = previous and previous.books_total or 0
        result.books_months = previous and previous.books_months
        result.books_recent = previous and previous.books_recent
        result._has_books   = false
    end

    _cache     = result
    _cache_day = day_key
    _db_stamp  = queries_ok and db_stamp or nil
    _persistStaleStats(result)
    Perf.mark("stats: persist done")
    return result
end

-- Rolls the stats ledger to today and fills the longest-streak memo, so the
-- first stats refresh after a reading session finds both ready. Does nothing
-- when the ledger would need a rebuild.
function SP.prewarm()
    pcall(function()
        local conn = Config.openStatsDB()
        if not conn then return end
        pcall(function()
            local snap = require("infra/stats/sui_stats_ledger").getIfCurrent(conn)
            local SF = _getStreakFreeze()
            if snap then
                local frozen = SF and SF.getFrozenDatesInRange and SF.getFrozenDatesInRange(nil, nil) or {}
                longestStreak(snap, activeDaysOf(snap), frozen, Clock.today(), 0)
            end
        end)
        conn:close()
    end)
end

-- ---------------------------------------------------------------------------
-- SP.invalidate() — force a full re-fetch on the next SP.get() call.
-- Preserves _cache (SP.getStale() needs it for the stale first-paint) but
-- clears _cache_day so the next call re-runs every DB query. Status counts are dropped too, unless the caller
-- has already adjusted them through SP.applyStatusChange (keep_status_counts).
-- Call from: main.lua:onCloseDocument (closed book unknown), the screen
-- wake-up fallback in engines/sui_screen_engine.lua, infra/sui_goals.lua.
-- ---------------------------------------------------------------------------
function SP.invalidate(keep_status_counts)
    _cache_day          = nil
    _records_day        = nil
    _year_day           = nil
    _year_ago_day       = nil
    _activity_day       = nil
    dropChartData()
    dropChartHistory()
    _streak_day = nil
    if not keep_status_counts then SP.invalidateStatusCounts() end
end

-- ---------------------------------------------------------------------------
-- SP.invalidateTimeSeries() — partial invalidation for the common case: a
-- reading session ended, so the DB-derived fields are refetched while the
-- finished-book counts are only recomputed when SP.invalidateBooks() flagged
-- them.
--
-- Streak is preserved too, but only within the same day the cache
-- was built on — the streak can only change on the first session of a new
-- day, so any later close that day is a safe no-op to skip.
-- ---------------------------------------------------------------------------
function SP.invalidateTimeSeries()
    _records_day  = nil
    _year_day     = nil
    _activity_day = nil
    dropChartData()
    if not _cache then return end
    _streak_day = _cache_day == Clock.key() and _cache.today_secs > 0 and _cache_day or nil
    _cache_day  = nil
end

-- ---------------------------------------------------------------------------
-- SP.invalidateTimeSeriesIfDbChanged() — wake-up variant of
-- SP.invalidateTimeSeries(): keeps the cache while statistics.sqlite3 is
-- unchanged since the queries that built it, so a wake with no reading in
-- between costs no DB work. Any write to the database falls through to the
-- regular invalidation.
-- ---------------------------------------------------------------------------
function SP.invalidateTimeSeriesIfDbChanged()
    local stamp = Config.getStatsDbStamp()
    if stamp and stamp == _db_stamp then return end
    SP.invalidateTimeSeries()
end

-- ---------------------------------------------------------------------------
-- SP.invalidateStreak() — forces the next SP.get() to recount the streak.
-- For changes to the streak's inputs that do not come from reading activity
-- (freeze state), where the same-day carry-over of invalidateTimeSeries()
-- would keep serving the old value.
-- ---------------------------------------------------------------------------
function SP.invalidateStreak()
    if not _cache then return end
    _streak_day = nil
    _cache_day  = nil
end

-- ---------------------------------------------------------------------------
-- SP.invalidateBooks() — forces the next SP.get() to recount the finished
-- books while the cached time series and streak stay valid. Called whenever
-- the ledger changed or the way gone books are counted did.
-- ---------------------------------------------------------------------------
function SP.invalidateBooks()
    _books_dirty  = true
    _activity_day = nil
end

-- ---------------------------------------------------------------------------
-- SP.rescanBooks() — full refresh for the "Update Stats Now" actions: the next
-- SP.get() reconciles the finished-books ledger against the sidecars of the
-- reading history, picking up changes made outside the plugin, and recomputes
-- everything else as SP.invalidate() does.
-- ---------------------------------------------------------------------------
function SP.rescanBooks()
    Finished.requestReconcile()
    SP.invalidate()
end

--- Instant, zero-cost return of the last successful SP.get() result. See
--- the cross-process persistence note above the cache declaration: on cold
--- start, this lazily reads the on-disk mirror once so a fresh KOReader
--- launch also benefits from the previous run's stats, not just reader
--- returns within the same run. Returns nil if nothing is available yet;
--- callers fall back to an empty `{}` stub.
function SP.getStale()
    if not _cache and not _disk_load_tried then
        _cache = _loadStaleStatsFromDisk()
    end
    return _cache
end

--- The cached statistics when they were built today, nil otherwise. No DB
--- access and no disk read: for callers that only show what is already there.
function SP.getToday()
    return _cache_day == Clock.key() and _cache or nil
end

-- Book counts cached here follow every change to the finished-books ledger,
-- including the changes made before this file was loaded.
Finished.onChange("stats_provider", function(status_too)
    SP.invalidateBooks()
    if status_too then SP.invalidateStatusCounts() end
end)

return SP
