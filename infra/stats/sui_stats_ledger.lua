-- sui_stats_ledger.lua — Simple UI
-- Per-day ledger of the statistics database, shared by the Reading Insights,
-- Streak and Reading Heatmap windows (and any other reader of daily history).
--
-- One entry per day with any reading, a day starting where the statistics start
-- it (infra/stats/sui_stats_clock): seconds read, first and last start time, the
-- first start time of a row with reading time, and the page turns and pages read
-- of the rows with reading time. Days before today never change, so they live in
-- memory and in a file of their own.
--
-- Triggers of the statistics database record the oldest start_time changed since
-- the last save; with them, validating the ledger reads one row. Without them
-- (read-only database) it falls back to one index-only query (row count and
-- oldest/newest start_time before today). Rows changed before today (deleted,
-- imported or backdated) rebuild the ledger from the first changed day; a
-- mismatch of the token or of the fallback query, or another start of the day,
-- rebuilds it whole. A day completed since the last read is appended with
-- queries bounded on the start_time index. Today is always read from the
-- database, so every figure is current.
--
-- A day keeps the label it got when it was recorded, so a later change of the
-- UTC offset moves neither the day nor the streaks built on it. Days labelled
-- again by a rebuild use the current offset: the offset in effect back then is
-- not recorded.
--
-- Times are read from page_stat_data, the base table. Pages are read from the
-- page_stat view, which rescales them to the current page count of each book:
-- the distinct pages of a book in a day, kept per book. A book whose page count
-- changed has its completed days counted again, and only those.

local logger = require("logger")
local Config = require("infra/sui_config")
local Clock  = require("infra/stats/sui_stats_clock")
local Days   = require("infra/stats/sui_stats_days")

local Ledger = {}

local FORMAT = 5

-- state: { through, shift, count, min_t, max_t, token, days = {entry...}, by_day = {}, books = {} }
--   through  start of a day; the state holds every day that started before it
--   shift    seconds from midnight to the start of the days it holds
--   count / min_t / max_t  signature of the rows with start_time < through
--   days     entries also keep their row count in `n`
--   token    tracking token committed to the database with the last save
--   books    id_book -> page count of the book the completed days were counted with
local _state
local _loaded = false
local _path_override

--- Points the ledger file somewhere else and drops the in-memory state.
function Ledger.setPath(path)
    _path_override = path
    _state, _loaded = nil, false
end

local function storePath()
    if _path_override then return _path_override end
    return require("datastorage"):getSettingsDir() .. "/simpleui/sui_stats_ledger.lua"
end

local function openStore()
    return require("luasettings"):open(storePath())
end

local function sumPages(by_book)
    local pages = 0
    for _id, n in pairs(by_book) do pages = pages + n end
    return pages
end

local function loadState()
    _loaded = true
    local ok, data = pcall(function() return openStore():readSetting("ledger") end)
    if not ok or type(data) ~= "table" or data.format ~= FORMAT or type(data.days) ~= "table"
       or type(data.books) ~= "table"
       or type(data.through) ~= "number" or type(data.shift) ~= "number" or type(data.count) ~= "number"
       or type(data.min_t) ~= "number" or type(data.max_t) ~= "number" then
        return nil
    end
    local state = {
        through = data.through, shift = data.shift, count = data.count, min_t = data.min_t, max_t = data.max_t,
        token = type(data.token) == "string" and data.token or nil,
        days = {}, by_day = {}, books = data.books,
    }
    for i, row in ipairs(data.days) do
        local entry = {
            day = row[1], secs = row[2], first = row[3], last = row[4],
            first_active = row[5] > 0 and row[5] or nil,
            turns = row[6], n = row[7], by_book = row[8], pages = sumPages(row[8]),
        }
        state.days[i] = entry
        state.by_day[entry.day] = entry
    end
    return state
end

local function saveState(state)
    local rows = {}
    for i, e in ipairs(state.days) do
        rows[i] = { e.day, e.secs, e.first, e.last, e.first_active or 0, e.turns, e.n, e.by_book }
    end
    local ok, err = pcall(function()
        local store = openStore()
        store:saveSetting("ledger", {
            format = FORMAT, through = state.through, shift = state.shift, count = state.count,
            min_t = state.min_t, max_t = state.max_t, token = state.token, days = rows,
            books = state.books,
        })
        store:flush()
    end)
    if not ok then logger.warn("simpleui: stats_ledger: save failed: " .. tostring(err)) end
end

-- ---------------------------------------------------------------------------
-- Queries
-- ---------------------------------------------------------------------------
local function query(conn, sql, row_fn)
    local stmt = conn:prepare(sql)
    for row in stmt:rows() do row_fn(row) end
    stmt:close()
end

-- Start of the day `time` belongs to.
local function dayStartOf(time)
    local t = os.date("*t", time - Clock.shift())
    return Clock.dayStart(t.year, t.month, t.day)
end

-- Start of today.
local function todayStart()
    return dayStartOf(os.time())
end

-- Row count and oldest/newest start_time of the rows before `before`.
local function prefixSignature(conn, before)
    local count, min_t, max_t = 0, 0, 0
    query(conn, string.format([[
        SELECT COUNT(*), COALESCE(MIN(start_time), 0), COALESCE(MAX(start_time), 0)
        FROM page_stat_data WHERE start_time < %d
    ]], before), function(row)
        count, min_t, max_t = tonumber(row[1]) or 0, tonumber(row[2]) or 0, tonumber(row[3]) or 0
    end)
    return count, min_t, max_t
end

-- Change tracking: triggers keep the oldest start_time changed since the last
-- save in a one-row table.
local TRACKING_TRIGGERS = { "simpleui_stats_ins", "simpleui_stats_del", "simpleui_stats_upd" }

-- { token, dirty_from } of the tracking table, or nil when it or a trigger is missing.
local function readTracking(conn)
    local ok, meta = pcall(function()
        local found = 0
        query(conn, string.format(
            "SELECT COUNT(*) FROM sqlite_master WHERE type = 'trigger' AND name IN ('%s')",
            table.concat(TRACKING_TRIGGERS, "', '")), function(row) found = tonumber(row[1]) or 0 end)
        if found < #TRACKING_TRIGGERS then return nil end
        local res
        query(conn, "SELECT token, dirty_from FROM simpleui_stats_meta WHERE id = 1", function(row)
            res = { token = row[1], dirty_from = tonumber(row[2]) }
        end)
        return res
    end)
    return ok and meta or nil
end

local TRACKING_SETUP = {
    [[CREATE TABLE IF NOT EXISTS simpleui_stats_meta (
        id INTEGER PRIMARY KEY CHECK (id = 1), token TEXT NOT NULL, dirty_from INTEGER)]],
    "INSERT OR IGNORE INTO simpleui_stats_meta VALUES (1, '', NULL)",
    [[CREATE TRIGGER IF NOT EXISTS simpleui_stats_ins AFTER INSERT ON page_stat_data BEGIN
        UPDATE simpleui_stats_meta SET dirty_from = min(coalesce(dirty_from, NEW.start_time), NEW.start_time); END]],
    [[CREATE TRIGGER IF NOT EXISTS simpleui_stats_del AFTER DELETE ON page_stat_data BEGIN
        UPDATE simpleui_stats_meta SET dirty_from = min(coalesce(dirty_from, OLD.start_time), OLD.start_time); END]],
    [[CREATE TRIGGER IF NOT EXISTS simpleui_stats_upd AFTER UPDATE ON page_stat_data
        WHEN OLD.start_time IS NOT NEW.start_time OR OLD.duration IS NOT NEW.duration
          OR OLD.page IS NOT NEW.page OR OLD.id_book IS NOT NEW.id_book BEGIN
        UPDATE simpleui_stats_meta SET dirty_from = min(coalesce(dirty_from, OLD.start_time), OLD.start_time, NEW.start_time); END]],
}

-- Creates the tracking table and triggers. Each statement is prepared whole:
-- conn:exec would split a trigger body at its inner semicolon.
local function installTracking(conn)
    return (pcall(function()
        for _, sql in ipairs(TRACKING_SETUP) do
            local stmt = conn:prepare(sql)
            stmt:step()
            stmt:close()
        end
    end))
end

-- Stores `token` and clears the recorded change.
local function commitTracking(conn, token)
    return (pcall(function()
        local stmt = conn:prepare("UPDATE simpleui_stats_meta SET token = ?, dirty_from = NULL WHERE id = 1")
        stmt:reset():bind(token):step()
        stmt:close()
    end))
end

-- Pages read of each book in the rows from `lo` on, up to `hi` (exclusive) when
-- given, by the SQL expression `label`: { [label] = { [id_book] = pages } }. The rows with
-- reading time are selected in page_stat_data: the view shares the time of a
-- screen among the pages it covers, which rounds a short turn down to zero.
local function fetchPages(conn, label, lo, hi)
    local out = {}
    query(conn, string.format([[
        SELECT %s, id_book, COUNT(DISTINCT page) FROM page_stat
        WHERE start_time IN (SELECT start_time FROM page_stat_data
                             WHERE duration > 0 AND start_time >= %d%s)
        GROUP BY 1, 2
    ]], label, lo, hi and string.format(" AND start_time < %d", hi) or ""), function(row)
        out[row[1]] = out[row[1]] or {}
        out[row[1]][tonumber(row[2])] = tonumber(row[3])
    end)
    return out
end

-- Entries (with their row count in `n`) of the days of the rows from `lo` on,
-- up to `hi` (exclusive) when given, oldest first.
local function fetchDays(conn, lo, hi)
    local days = {}
    local pages = fetchPages(conn, Clock.sqlDay("start_time"), lo, hi)
    query(conn, string.format([[
        SELECT %s AS d,
               SUM(duration), MIN(start_time), MAX(start_time),
               MIN(CASE WHEN duration > 0 THEN start_time END), COUNT(*),
               COUNT(CASE WHEN duration > 0 THEN 1 END)
        FROM page_stat_data
        WHERE start_time >= %d%s
        GROUP BY d ORDER BY d
    ]], Clock.sqlDay("start_time"), lo, hi and string.format(" AND start_time < %d", hi) or ""), function(row)
        local by_book = pages[row[1]] or {}
        days[#days + 1] = {
            day = row[1], secs = tonumber(row[2]) or 0,
            first = tonumber(row[3]), last = tonumber(row[4]),
            first_active = tonumber(row[5]), n = tonumber(row[6]) or 0,
            turns = tonumber(row[7]) or 0, by_book = by_book, pages = sumPages(by_book),
        }
    end)
    return days
end

-- Copy of the entry `e`.
local function copyEntry(e)
    local by_book = {}
    for id, pages in pairs(e.by_book) do by_book[id] = pages end
    return { day = e.day, secs = e.secs, first = e.first, last = e.last, first_active = e.first_active,
             turns = e.turns, pages = e.pages, by_book = by_book, n = e.n }
end

-- Copy of `state` to change, so that snapshots taken earlier keep theirs.
-- Entries are shared: a changed entry is replaced, never changed in place.
local function copyState(state)
    local copy = { through = state.through, shift = state.shift, count = state.count, min_t = state.min_t, max_t = state.max_t,
                   token = state.token, days = {}, by_day = {}, books = state.books }
    for i, e in ipairs(state.days) do
        copy.days[i] = e
        copy.by_day[e.day] = e
    end
    return copy
end

-- Adds the reading of `e` to the entry `into` of the same day. Both parts are
-- adjacent in time, so the pages are counted again over their span.
local function mergeEntry(conn, into, e)
    into.secs = into.secs + e.secs
    into.n = into.n + e.n
    into.turns = into.turns + e.turns
    into.first = math.min(into.first, e.first)
    into.last = math.max(into.last, e.last)
    into.by_book = fetchPages(conn, "''", into.first, into.last + 1)[""] or {}
    into.pages = sumPages(into.by_book)
    if e.first_active and (not into.first_active or e.first_active < into.first_active) then
        into.first_active = e.first_active
    end
end

-- The loaded state when it still matches the database, otherwise nil. A state
-- past the start of today but not past now comes from a UTC offset that moved
-- forward, and is kept as labelled; one past now, or with another start of the
-- day, is discarded. With rows changed before `through`, also returns the start
-- of the first changed day: the state holds only up to there.
local function validState(conn, meta)
    if not _loaded then _state = loadState() end
    local state = _state
    if not state or state.through > os.time() or state.shift ~= Clock.shift() then return nil end
    if meta then
        if meta.token ~= state.token then return nil end
        if meta.dirty_from and meta.dirty_from < state.through then
            return state, dayStartOf(meta.dirty_from)
        end
    else
        local count, min_t, max_t = prefixSignature(conn, state.through)
        if count ~= state.count or min_t ~= state.min_t or max_t ~= state.max_t then return nil end
    end
    return state
end

-- Drops the days from `restart` on, and any day reaching into them, so that
-- the state holds only the rows before its new `through`.
local function cutState(state, restart)
    local days = state.days
    while #days > 0 and days[#days].last >= restart do
        local e = table.remove(days)
        state.by_day[e.day] = nil
        restart = math.min(restart, e.first)
    end
    if #days == 0 then restart = 0 end
    state.through = restart
end

-- Recomputes the signature of the state from its entries.
local function resign(state)
    local count, min_t, max_t = 0, 0, 0
    for _, e in ipairs(state.days) do
        count = count + e.n
        if min_t == 0 or e.first < min_t then min_t = e.first end
        if e.last > max_t then max_t = e.last end
    end
    state.count, state.min_t, state.max_t = count, min_t, max_t
end

-- id_book -> page count of every book.
local function fetchBooks(conn)
    local books = {}
    query(conn, "SELECT id, pages FROM book", function(row)
        books[tonumber(row[1])] = tonumber(row[2]) or 0
    end)
    return books
end

-- Ids of the books whose page count in `books` is not the one in `counted`.
local function changedBooks(counted, books)
    local ids = {}
    for id, pages in pairs(books) do
        if counted[id] ~= pages then ids[#ids + 1] = id end
    end
    for id in pairs(counted) do
        if books[id] == nil then ids[#ids + 1] = id end
    end
    return ids
end

-- Pages read of the book `id` in each completed day: { [index in days] = pages }.
-- Rows are matched to the days by time, as a label may come from another UTC
-- offset. They are pre-selected, as in fetchPages, and looked up through the start_time index: filtering the view
-- by book alone makes SQLite walk its table of numbers.
local function fetchBookDays(conn, days, through, id)
    local out, i, seen = {}, 1, {}
    query(conn, string.format([[
        SELECT start_time, page FROM page_stat
        WHERE start_time IN (SELECT start_time FROM page_stat_data WHERE id_book = %d AND duration > 0 AND start_time < %d)
          AND +id_book = %d
        ORDER BY start_time
    ]], id, through, id), function(row)
        local time, page = tonumber(row[1]), tonumber(row[2])
        while days[i] and days[i].last < time do i, seen = i + 1, {} end
        if days[i] and days[i].first <= time and not seen[page] then
            seen[page] = true
            out[i] = (out[i] or 0) + 1
        end
    end)
    return out
end

-- Counts again the completed days of the books `ids`. Returns the entries that
-- change, { [index in days] = new entry }, or nil without any.
local function recountBooks(conn, state, ids)
    local changed = {}
    for _i, id in ipairs(ids) do
        local pages = fetchBookDays(conn, state.days, state.through, id)
        for i, e in ipairs(state.days) do
            e = changed[i] or e
            if e.by_book[id] ~= pages[i] then
                e = changed[i] or copyEntry(e)
                e.pages = e.pages - (e.by_book[id] or 0) + (pages[i] or 0)
                e.by_book[id] = pages[i]
                changed[i] = e
            end
        end
    end
    return next(changed) and changed
end

-- Puts the entries `changed`, { [index in days] = entry }, in the state.
local function replaceEntries(state, changed)
    for i, e in pairs(changed) do
        state.days[i] = e
        state.by_day[e.day] = e
    end
end

-- Adds the days completed since the state was last brought up to date.
local function appendDays(conn, state, today_start)
    for _, e in ipairs(fetchDays(conn, state.through, today_start)) do
        -- After an offset moved back, the first new rows may share a stored day.
        local prev = state.by_day[e.day]
        if prev then
            local merged = copyEntry(prev)
            mergeEntry(conn, merged, e)
            for i = #state.days, 1, -1 do
                if state.days[i] == prev then state.days[i] = merged; break end
            end
            state.by_day[e.day] = merged
        else
            state.days[#state.days + 1] = e
            state.by_day[e.day] = e
        end
    end
    state.through = today_start
    resign(state)
end

-- Brings the state up to the start of today, validating what it already holds.
local function sync(conn, today_start)
    local meta = readTracking(conn)
    local state, restart
    if not meta and installTracking(conn) then
        -- Writes made while untracked went unrecorded.
        meta = readTracking(conn)
    else
        state, restart = validState(conn, meta)
    end
    local books = fetchBooks(conn)
    local stale = state and changedBooks(state.books, books) or {}
    local current = state and not restart and state.through >= today_start
    if current then
        local changed = #stale > 0 and recountBooks(conn, state, stale)
        -- No completed day depends on these page counts: nothing to save.
        if not changed then state.books = books; return state end
        state = copyState(state)
        replaceEntries(state, changed)
    else
        state = state and copyState(state) or { through = 0, shift = Clock.shift(), count = 0, min_t = 0, max_t = 0,
                                                days = {}, by_day = {}, books = {} }
        if restart then cutState(state, math.min(restart, today_start)) end
        replaceEntries(state, #stale > 0 and recountBooks(conn, state, stale) or {})
        appendDays(conn, state, today_start)
    end
    state.books = books
    -- Without tracking the token is not checked, but still tells this state apart.
    local token = string.format("%d-%d", os.time(), math.random(1, 1e9))
    state.token = (not meta or commitTracking(conn, token)) and token or nil
    _state = state
    saveState(state)
    return state
end

-- Runs fn(conn) on `conn`, or on a short-lived connection when it is nil.
-- Returns fn's result, or nil plus the error.
local function withConn(conn, fn)
    local own
    if not conn then
        conn = Config.openStatsDB()
        if not conn then return nil, "no_db" end
        own = true
    end
    local ok, result = pcall(fn, conn)
    if own then pcall(conn.close, conn) end
    if not ok then
        logger.warn("simpleui: stats_ledger: " .. tostring(result))
        return nil, result
    end
    return result
end

-- ---------------------------------------------------------------------------
-- Snapshot
-- ---------------------------------------------------------------------------
local Snapshot = {}
Snapshot.__index = Snapshot

local function snapshotOf(c)
    local state = sync(c, todayStart())
    local live = fetchDays(c, state.through)
    local list = {}
    for i, e in ipairs(state.days) do list[i] = e end
    local live_n, live_max = 0, 0
    for i, e in ipairs(live) do
        live_n = live_n + e.n
        live_max = math.max(live_max, e.last)
        local prev = list[#list]
        if prev and prev.day == e.day then
            -- The offset moved since the last completed day was recorded:
            -- combine both parts of the day without touching the state.
            local merged = copyEntry(prev)
            mergeEntry(c, merged, e)
            live[i], list[#list] = merged, merged
        else
            list[#list + 1] = e
        end
    end
    return setmetatable({
        list = list, state = state, live = live,
        token = string.format("%s|%d|%d:%d",
            state.token or string.format("%d:%d:%d", state.count, state.min_t, state.max_t), state.shift, live_n, live_max),
    }, Snapshot)
end

--- Snapshot of the ledger: every completed day plus today as the database holds
--- them now. Uses `conn` when given, otherwise opens its own. Returns nil plus
--- the error when the database cannot be read.
---   snapshot.list   entries, oldest first: { day, secs, first, last, first_active, turns, pages,
---                   by_book = { [id_book] = pages } }; pages is the sum of by_book
---   snapshot.token  changes whenever any reading is added, removed or changed,
---                   and with the page counts of the completed days
--- Pages of a period are those of its days, added up: a page read again on
--- another day counts again.
function Ledger.get(conn)
    return withConn(conn, snapshotOf)
end

-- Oldest first changed day that getIfCurrent still reads again.
local RECENT_CUT = 7 * 86400

--- Like get, but returns nil, without rebuilding or writing, when the saved
--- state does not match the database. Rolling it to today, reading again the
--- days of the last week and counting again the pages of a changed book stay
--- allowed.
function Ledger.getIfCurrent(conn)
    return withConn(conn, function(c)
        local meta = readTracking(c)
        local state, restart
        if meta then state, restart = validState(c, meta) end
        if not state or (restart and restart < todayStart() - RECENT_CUT) then return nil end
        return snapshotOf(c)
    end)
end

--- The entry of "YYYY-MM-DD", or nil when there was no reading that day.
function Snapshot:entry(day)
    for _, e in ipairs(self.live) do
        if e.day == day then return e end
    end
    return self.state.by_day[day]
end

--- First and last year with reading, nil without any.
function Snapshot:yearRange()
    local list = self.list
    if #list == 0 then return nil end
    return tonumber(list[1].day:sub(1, 4)), tonumber(list[#list].day:sub(1, 4))
end

--- { ["YYYY-MM-DD"] = seconds } for the days from `from_day` to `to_day`
--- (inclusive) that have any reading.
function Snapshot:dailySeconds(from_day, to_day)
    local out, list = {}, self.list
    for i = #list, 1, -1 do
        local e = list[i]
        if e.day < from_day then break end
        if e.day <= to_day then out[e.day] = e.secs end
    end
    return out
end

--- Days with reading, seconds and pages read in `year`.
function Snapshot:yearTotals(year)
    local prefix, days, secs, pages = string.format("%04d-", year), 0, 0, 0
    for _, e in ipairs(self.list) do
        if e.day:sub(1, 5) == prefix then
            days, secs, pages = days + 1, secs + e.secs, pages + e.pages
        end
    end
    return days, secs, pages
end

--- { [1..12] = { days, secs, pages } } for the months of `year`.
function Snapshot:monthTotals(year)
    local months = {}
    for m = 1, 12 do months[m] = { days = 0, secs = 0, pages = 0 } end
    for _, e in ipairs(self.list) do
        if tonumber(e.day:sub(1, 4)) == year then
            local month = months[tonumber(e.day:sub(6, 7))]
            month.days, month.secs, month.pages = month.days + 1, month.secs + e.secs, month.pages + e.pages
        end
    end
    return months
end

--- Seconds read in all of history.
function Snapshot:totalSeconds()
    local secs = 0
    for _, e in ipairs(self.list) do secs = secs + e.secs end
    return secs
end

--- Pages read in all of history.
function Snapshot:totalPages()
    local pages = 0
    for _, e in ipairs(self.list) do pages = pages + e.pages end
    return pages
end

--- Days with reading time, newest first: { { day, first_start_time }, ... }.
function Snapshot:activeDates()
    local dates, list = {}, self.list
    for i = #list, 1, -1 do
        if list[i].first_active then dates[#dates + 1] = { list[i].day, list[i].first_active } end
    end
    return dates
end

--- ISO weeks with reading, newest first: { { first_day, last_day }, ... }, each
--- day as the timestamp of its noon.
function Snapshot:weeks()
    local weeks, key = {}, nil
    for _, e in ipairs(self.list) do
        local noon = Days.noon(e.day)
        local k = os.date("%G-%V", noon)
        if k == key then
            weeks[#weeks][2] = noon
        else
            weeks[#weeks + 1] = { noon, noon }
            key = k
        end
    end
    local newest_first = {}
    for i = #weeks, 1, -1 do newest_first[#newest_first + 1] = weeks[i] end
    return newest_first
end

--- Set { ["YYYY-MM-DD"] = true } of the days of a month with reading time.
function Snapshot:activeSet(year, month)
    local set = {}
    for d = 1, 31 do
        local day = string.format("%04d-%02d-%02d", year, month, d)
        local e = self:entry(day)
        if e and e.first_active then set[day] = true end
    end
    return set
end

return Ledger
