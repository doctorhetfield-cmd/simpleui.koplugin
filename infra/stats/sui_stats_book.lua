-- sui_stats_book.lua — Simple UI
-- Per-book reading statistics read from the statistics database.
--
-- PUBLIC API
--   BookStats.fetch(md5, shared_conn, ctx, force) → { days, total_secs, avg_time } | nil
--       days        distinct days the book was read
--       total_secs  total reading time
--       avg_time    average seconds per page (nil when unknown)
--       Cached by md5, time-per-page cap and start of the day; `force` skips the cache. A `shared_conn` is reused
--       instead of opening a connection; when it fails with a fatal error,
--       ctx.db_conn_fatal is set so the owner can discard it.
--   BookStats.maxSecPerPage() → seconds
--       Cap on the time counted per page: KOReader's statistics "max time per
--       page" setting, 120 when it is not set.
--   BookStats.fetchDetail(book, range_start, range_end) → table | nil, err
--       Everything the book statistics screen shows for `book` ({ filepath,
--       title?, authors? }): title, authors, pages, highlights, notes,
--       first_open and last_open (first and last reading of the whole
--       history), and, from the reading started within [range_start,
--       range_end] (either bound optional), total_time_book, book_read_time,
--       book_read_pages, total_read_pages, total_days, avg_time_per_page,
--       avg_time_per_day. Not cached.
--   BookStats.fetchStartTimes(books) → { [filepath] = start }
--       When each book was started: its sidecar date_started ("YYYY-MM-DD")
--       or the time of its first reading in the statistics database.
--   BookStats.fetchDay(entry) → { { title, authors, md5, secs, pages }, ... }
--       Books read on the day of `entry` (an entry of the stats ledger), the
--       most read first. Unknown authors are "" and an unknown md5 nil. Empty
--       when the database cannot be read.
--   BookStats.filepathOf(md5) → filepath | nil
--       File of a book of the history that is still on the device.
--   BookStats.invalidate(md5)
--       Drops the cached entry of one book, or every entry when md5 is nil.
--   BookStats.formatDuration(secs) → "Xh Ym" | "Xh" | "Ym"
--   BookStats.secondsLeft(stats, data) → seconds left in the book | nil
--       `stats` is a fetch() result, `data` the book's sidecar data
--       ({ percent, pages, avg_time }). Prefers the capped average from `stats`.
--
-- STATISTICS TEXT
--   Every surface that shows book statistics builds its text here, so the
--   wording is the same everywhere.
--   BookStats.STAT_IDS            statistic ids, in default order
--   BookStats.statLabel(id)       menu label of a statistic
--   BookStats.text.<kind>(...)    short display text: page, percent, days,
--                                 read, left
--   BookStats.textFor(id, stats, data) → text | nil
--   BookStats.line(order, is_visible, text_of) → the visible statistics of
--       `order` joined into one line ("" when none has anything to show)

local logger = require("logger")
local Config = require("infra/sui_config")
local Clock  = require("infra/stats/sui_stats_clock")
local I18n   = require("infra/sui_i18n")
local _      = I18n.translate
local N_     = I18n.ngettext
local Text   = require("infra/sui_text")

local BookStats = {}

local DEFAULT_MAX_SEC_PER_PAGE = 120  -- KOReader statistics default
local CACHE_MAX        = 20   -- md5 entries kept in the cache

-- LRU cache: the entry with the oldest `tick` is evicted when full.
local entries, count, tick = {}, 0, 0

local function touch(entry)
    tick = tick + 1
    entry.tick = tick
end

-- The entry of `md5`, unless it was computed with another time-per-page cap or
-- start of the day.
local function cacheGet(md5, cap, shift)
    local entry = entries[md5]
    if not entry or entry.cap ~= cap or entry.shift ~= shift then return nil end
    touch(entry)
    return entry.value
end

local function cacheRemove(md5)
    if entries[md5] then
        entries[md5] = nil
        count = count - 1
    end
end

local function cachePut(md5, value, cap, shift)
    if not entries[md5] then
        if count >= CACHE_MAX then
            local oldest_md5, oldest_tick
            for key, entry in pairs(entries) do
                if not oldest_tick or entry.tick < oldest_tick then
                    oldest_md5, oldest_tick = key, entry.tick
                end
            end
            cacheRemove(oldest_md5)
        end
        entries[md5] = {}
        count = count + 1
    end
    local entry = entries[md5]
    entry.value, entry.cap, entry.shift = value, cap, shift
    touch(entry)
end

function BookStats.maxSecPerPage()
    local s = G_reader_settings and G_reader_settings:readSetting("statistics")
    local v = type(s) == "table" and tonumber(s.max_sec)
    return (v and v > 0) and v or DEFAULT_MAX_SEC_PER_PAGE
end

-- Days read, total seconds, pages read and seconds capped per page of the
-- book `id_book`, from the reading started within [range_start, range_end]
-- (either bound optional). Zeros when there is none. ps_agg accumulates
-- per-page totals; the outer SELECT aggregates them and counts the days of
-- every row. Reading before the start of the day on the first date of the range
-- counts for that date. Relies on
-- page_stat_data's (id_book, page, start_time) index.
local function queryAggregate(conn, id_book, range_start, range_end)
    local range_clause = ""
    if range_start then range_clause = range_clause .. string.format(" AND start_time >= %d", range_start) end
    if range_end   then range_clause = range_clause .. string.format(" AND start_time <= %d", range_end) end
    local day = Clock.sqlDay("start_time")
    if range_start then day = string.format("max(%s, '%s')", day, os.date("%Y-%m-%d", range_start)) end
    local days, secs, pages, capped = conn:rowexec(string.format([[
        WITH ps_agg AS (
            SELECT page,
                   sum(duration) AS page_dur
            FROM page_stat
            WHERE id_book = %d%s
            GROUP BY page
        )
        SELECT
            (SELECT count(DISTINCT %s) FROM page_stat_data WHERE id_book = %d%s),
            sum(page_dur),
            count(*),
            sum(min(page_dur, %d))
        FROM ps_agg
    ]], id_book, range_clause, day, id_book, range_clause, BookStats.maxSecPerPage()))
    return tonumber(days) or 0, tonumber(secs) or 0, tonumber(pages) or 0, tonumber(capped) or 0
end

function BookStats.fetch(md5, shared_conn, ctx, force)
    if not md5 then return nil end
    local cap, shift = BookStats.maxSecPerPage(), Clock.shift()
    if not force then
        local cached = cacheGet(md5, cap, shift)
        if cached then return cached end
    end

    local conn = shared_conn or Config.openStatsDB()
    if not conn then return nil end

    local result
    local ok, err = pcall(function()
        -- The md5 lookup relies on idx_simpleui_book_md5 (created by openStatsDB()).
        local id_book = tonumber(conn:rowexec(string.format(Config.BOOK_ID_BY_MD5_SQL, md5)))
        local days, total_secs, pages, capped = 0, 0, 0, 0
        if id_book then days, total_secs, pages, capped = queryAggregate(conn, id_book) end
        result = {
            days       = days,
            total_secs = total_secs,
            avg_time   = (pages > 0 and capped > 0) and (capped / pages) or nil,
        }
    end)

    if not ok then
        logger.warn("simpleui/book_stats: fetch failed: " .. tostring(err))
        if shared_conn and ctx and Config.isFatalDbError(err) then
            ctx.db_conn_fatal = true
        end
    end
    if not shared_conn then pcall(function() conn:close() end) end
    if result then cachePut(md5, result, cap, shift) end
    return result
end

-- Fetches all statistics for a book from statistics.sqlite3.
-- Returns a data table on success, or nil + error string on failure.
function BookStats.fetchDetail(book, range_start, range_end)
    local fp = book and book.filepath
    if not fp then return nil, _("No filepath.") end

    local db_path = Config.getStatsDbPath()
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and not lfs.attributes(db_path, "mode") then
        return nil, _("No statistics found for this book.")
    end
    local conn = Config.openStatsDB()
    if not conn then
        return nil, _("Could not open statistics database.")
    end

    -- The sidecar gives the md5 (to resolve the book id) and the annotations.
    local md5, bm
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if ok_ds and DocSettings and DocSettings.hasSidecarFile
       and DocSettings:hasSidecarFile(fp) then
        local ok_open, ds = pcall(function() return DocSettings:open(fp) end)
        if ok_open and ds then
            md5 = ds:readSetting("partial_md5_checksum")
            -- Sidecars written before KOReader's annotations keep them in bookmarks.
            bm  = ds:readSetting("annotations") or ds:readSetting("bookmarks")
        end
    end
    if not md5 then
        local ok_util, util = pcall(require, "util")
        if ok_util and util and util.partialMD5 then
            md5 = util.partialMD5(fp)
        end
    end

    local id_book
    if md5 then
        local ok_q, row = pcall(function()
            return conn:rowexec(string.format(Config.BOOK_ID_BY_MD5_SQL, md5))
        end)
        if ok_q then id_book = row and tonumber(row) or nil end
    end
    if not id_book then
        pcall(function() conn:close() end)
        return nil, _("No statistics found for this book.")
    end

    local title, authors, pages, last_open, highlights, notes
    pcall(function()
        title, authors, pages, last_open, highlights, notes = conn:rowexec(
            string.format([[
                SELECT title, authors, pages, last_open, highlights, notes
                FROM book WHERE id = %d
            ]], id_book))
    end)
    highlights = tonumber(highlights) or 0
    notes      = tonumber(notes)      or 0

    -- The DB highlights counter is updated incrementally (only counts
    -- highlights added during active sessions after the book was first
    -- registered), so it under-counts books with earlier annotations.
    -- Re-count from the sidecar annotations, mirroring
    -- ReaderAnnotation:getNumberOfHighlightsAndNotes():
    --   annotations with drawer ~= nil are highlights/notes;
    --   those that also have note are notes, the rest are highlights.
    if type(bm) == "table" then
        local hl_count, note_count = 0, 0
        for _, item in ipairs(bm) do
            if item.drawer then
                if item.note then
                    note_count = note_count + 1
                else
                    hl_count = hl_count + 1
                end
            end
        end
        -- Only override if the sidecar has any annotations; an
        -- empty table means the book was never opened with the
        -- annotation system active, so fall back to the DB value.
        if hl_count + note_count > 0 or highlights + notes == 0 then
            highlights = hl_count
            notes      = note_count
        end
    end

    local total_days, total_time_book, total_read_pages, book_read_time = 0, 0, 0, 0
    pcall(function()
        total_days, total_time_book, total_read_pages, book_read_time =
            queryAggregate(conn, id_book, range_start, range_end)
    end)

    local first_open
    pcall(function()
        first_open = conn:rowexec(string.format(
            "SELECT min(start_time) FROM page_stat WHERE id_book = %d", id_book))
    end)

    pcall(function() conn:close() end)

    local now_ts = os.time()
    total_days       = tonumber(total_days)       or 0
    total_time_book  = tonumber(total_time_book)  or 0
    total_read_pages = tonumber(total_read_pages) or 0
    local book_read_pages = total_read_pages
    book_read_time   = tonumber(book_read_time)   or 0
    first_open       = tonumber(first_open)        or now_ts
    last_open        = tonumber(last_open)         or now_ts
    pages            = tonumber(pages)
    if not pages or pages == 0 then pages = 1 end

    local avg_time_per_page = (book_read_pages > 0) and (book_read_time / book_read_pages) or 0
    local avg_time_per_day  = (total_days > 0)      and (book_read_time / total_days)      or 0

    return {
        title            = title   or book.title   or "",
        authors          = authors or book.authors or "",
        pages            = pages,
        last_open        = last_open,
        first_open       = first_open,
        total_time_book  = total_time_book,
        book_read_time   = book_read_time,
        book_read_pages  = book_read_pages,
        total_read_pages = total_read_pages,
        total_days       = total_days,
        avg_time_per_page= avg_time_per_page,
        avg_time_per_day = avg_time_per_day,
        highlights       = highlights,
        notes            = notes,
    }
end

function BookStats.fetchStartTimes(books)
    local start_dates = {}
    if not books or #books == 0 then return start_dates end

    -- Books that already have a sidecar date_started skip the DB entirely.
    local needs_db = {}
    local md5_map  = {}
    local md5_list_q = {}
    local util = require("util")

    for _, book in ipairs(books) do
        local fp = book.filepath
        if fp and type(book.date_started) == "string" then
            -- Sidecar value takes priority; store as string so fmtDateRange
            -- can handle it (it accepts both unix timestamps and YYYY-MM-DD).
            start_dates[fp] = book.date_started
        elseif fp then
            table.insert(needs_db, book)
            local md5 = book.md5 or util.partialMD5(fp)
            if md5 then
                md5_map[md5] = fp
                table.insert(md5_list_q, string.format("'%s'", md5))
            end
        end
    end

    if #md5_list_q == 0 then return start_dates end

    -- Query DB once for all books that still need it.
    local conn = Config.openStatsDB()
    if not conn then return start_dates end

    local sql = string.format([[
        SELECT b.md5, MIN(ps.start_time)
        FROM page_stat_data ps JOIN book b ON ps.id_book = b.id
        WHERE b.md5 IN (%s)
        GROUP BY b.id
    ]], table.concat(md5_list_q, ","))

    local rw
    pcall(function() rw = conn:exec(sql) end)
    if rw and rw[1] and rw[2] then
        for i = 1, #rw[1] do
            local md5 = rw[1][i]
            local start_time = rw[2][i]
            local fp = md5_map[md5]
            if fp then
                start_dates[fp] = tonumber(start_time)
            end
        end
    end

    pcall(conn.close, conn)
    return start_dates
end

-- The bounds are those of the ledger entry and the pages come from it, so the
-- books add up to the figures of the day.
local DAY_BOOKS_SQL = [[
    SELECT COALESCE(b.title, ''), COALESCE(b.authors, ''), COALESCE(b.md5, ''),
           SUM(p.duration), p.id_book
    FROM page_stat_data p LEFT JOIN book b ON b.id = p.id_book
    WHERE p.start_time >= %d AND p.start_time <= %d
    GROUP BY p.id_book HAVING SUM(p.duration) > 0
    ORDER BY SUM(p.duration) DESC, b.title
]]

function BookStats.fetchDay(entry)
    local books = {}
    local conn = Config.openStatsDB()
    if not conn then return books end
    local ok, rw = pcall(conn.exec, conn, DAY_BOOKS_SQL:format(entry.first, entry.last))
    pcall(conn.close, conn)
    if not ok then
        logger.warn("simpleui: stats_book: fetchDay failed:", tostring(rw))
        return books
    end
    for i = 1, rw and rw[1] and #rw[1] or 0 do
        local authors, md5 = rw[2][i], rw[3][i]
        books[i] = {
            title   = rw[1][i],
            authors = authors ~= "N/A" and authors:gsub("\n", ", ") or "",
            md5     = md5 ~= "" and md5 or nil,
            secs    = tonumber(rw[4][i]),
            pages   = entry.by_book[tonumber(rw[5][i])] or 0,
        }
    end
    return books
end

function BookStats.filepathOf(md5)
    if not md5 then return nil end
    local hist = require("readhistory").hist
    local SH   = require("modules/sui_module_books_shared")
    for _i, item in ipairs(hist) do
        local data = SH.sidecarData(item.file, true)
        if data and data.partial_md5_checksum == md5 then return item.file end
    end
end

function BookStats.invalidate(md5)
    if md5 then
        cacheRemove(md5)
    else
        entries, count = {}, 0
    end
end

function BookStats.secondsLeft(stats, data)
    local avg_time = stats and stats.avg_time
    if not (avg_time and avg_time > 0) then avg_time = data and data.avg_time end
    if not (avg_time and avg_time > 0 and data and data.pages and data.pages > 0) then
        return nil
    end
    local secs = math.floor(avg_time * data.pages * (1 - (data.percent or 0)))
    return secs > 0 and secs or nil
end

function BookStats.formatDuration(secs)
    return Text.formatDuration(secs)
end

-- ---------------------------------------------------------------------------
-- Statistics text
-- ---------------------------------------------------------------------------

BookStats.STAT_IDS = { "page", "percent", "book_days", "book_time", "book_remaining" }
BookStats.SEPARATOR = " · "

local STAT_LABELS = {
    page           = function() return _("Page") end,
    percent        = function() return _("Percentage read") end,
    book_days      = function() return _("Days of reading") end,
    book_time      = function() return _("Time read") end,
    book_remaining = function() return _("Time remaining") end,
}

function BookStats.statLabel(id)
    return STAT_LABELS[id]()
end

-- Short display texts. Durations are passed already formatted.
BookStats.text = {
    page    = function(page, pages) return string.format(_("Page %s/%s"), page, pages) end,
    percent = function(fraction) return string.format("%d%%", math.floor(fraction * 100 + 0.5)) end,
    days    = function(days) return string.format(N_("%d day", "%d days", days), days) end,
    read    = function(duration) return string.format(_("%s read"), duration) end,
    left    = function(duration) return string.format(_("%s left"), duration) end,
}

function BookStats.textFor(id, stats, data)
    local text = BookStats.text
    if id == "percent" then
        return data and text.percent(data.percent or 0) or nil
    elseif id == "book_days" then
        return stats and stats.days > 0 and text.days(stats.days) or nil
    elseif id == "book_time" then
        return stats and stats.total_secs > 0 and text.read(BookStats.formatDuration(stats.total_secs)) or nil
    elseif id == "book_remaining" then
        local secs = BookStats.secondsLeft(stats, data)
        return secs and text.left(BookStats.formatDuration(secs)) or nil
    end
end

function BookStats.line(order, is_visible, text_of)
    local parts = {}
    for _i, id in ipairs(order) do
        local text = is_visible(id) and text_of(id)
        if text then parts[#parts + 1] = text end
    end
    return table.concat(parts, BookStats.SEPARATOR)
end

return BookStats
