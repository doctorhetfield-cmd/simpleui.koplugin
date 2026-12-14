-- sui_stats_finished.lua — Simple UI
-- Finished-books ledger: every "books finished" figure and list, the books
-- entered by hand, and the flows that change a book's completion state.
-- Consumers that cache counts register with Finished.onChange().

local logger = require("logger")
local lfs    = require("libs/libkoreader-lfs")

local Finished = {}

-- Lazy require avoids load-order assumptions.
local _SUIStore = nil
local function _getSUIStore()
    if not _SUIStore then
        local ok, m = pcall(require, "infra/sui_store")
        if ok then _SUIStore = m end
    end
    return _SUIStore
end

-- ---------------------------------------------------------------------------
-- Finished books
--
-- Every "books finished" figure and list comes from the FinishedBooks ledger
-- (infra/sui_store), keyed by partial md5. A book is matched by its file path
-- first, so two files sharing a partial md5 keep separate entries. The
-- ledger is kept current by Finished.bookChanged() and Finished.syncBook(),
-- called from every flow that changes a book's state, and is reconciled
-- against the sidecars of the books in the reading history once a day, so
-- that changes made outside the plugin are picked up as well. Books outside
-- the history are only recorded through those flows.
--
-- Entry fields returned by Finished.getFinishedBooks():
--   key                 unique id: the file path, or "md5:<md5>" when gone
--   filepath            nil when the file is gone
--   title, authors
--   md5                 ledger key: the partial md5, "#<n>"-suffixed when
--                       a different book holds the same md5
--   year                completion year (integer) or nil when unknown
--   date_started, date_finished   "YYYY-MM-DD" strings or nil
--   exclude_from_goals  true for books left out of the counts
--   preserved           true for books whose file is gone
--   manual              true for books entered by hand (no file)
--   count               number of books a manual entry stands for when it was
--                       entered as a plain number; nil for any other entry
-- ---------------------------------------------------------------------------
local _HISTORY_SCAN_LIMIT = 200   -- books reconciled per routine pass

local _reconciled_day = nil   -- "YYYY-MM-DD" of the last reconcile, nil when due
local _handlers       = {}    -- key -> fn(status_too), run when the counts change
local _changed        = nil   -- nil until a change; then whether any touched a status

local function _notify(key, fn, status_too)
    local ok, err = pcall(fn, status_too)
    if not ok then logger.warn("simpleui: stats_finished: change handler " .. key .. " failed: " .. tostring(err)) end
end

--- Registers `fn(status_too)` under `key`, run after every change to the
--- finished-book counts; `status_too` is set when a book's status may have
--- changed as well. A handler registered after changes were made runs once
--- right away, so caches built before it never miss them. Registering a key
--- again replaces its handler.
function Finished.onChange(key, fn)
    _handlers[key] = fn
    if _changed ~= nil then _notify(key, fn, _changed) end
end

--- Makes the next read reconcile the ledger against the reading history.
function Finished.requestReconcile()
    _reconciled_day = nil
end

local function _stringOrNil(value)
    return type(value) == "string" and value or nil
end

local function _finishedBooksStore()
    local SUIStore = _getSUIStore()
    return SUIStore and SUIStore.FinishedBooks
end

local function _booksModule()
    return package.loaded["modules/sui_module_books_shared"]
end

--- Completion stamp of a sidecar summary. Taken from summary.date_finished or,
--- as a fallback, a STRING summary.modified (written on a manual status
--- change). A NUMERIC summary.modified is a session-close timestamp refreshed
--- on every close, so it never counts as a completion date.
local function _finishedStamp(summary)
    local stamp = _stringOrNil(summary.date_finished) or _stringOrNil(summary.modified)
    return stamp and #stamp >= 4 and stamp or nil
end

local function _yearOf(stamp)
    return stamp and tonumber(stamp:sub(1, 4)) or nil
end

--- Year a ledger entry belongs to: its completion year or, for a manual book
--- with no completion stamp, its start year.
local function _storedYear(stored)
    return _yearOf(stored.finished or stored.started)
end

--- Parses a stamp, "YYYY" or "YYYY-MM-DD". Returns the year, month and day as
--- numbers (month and day are nil for a year-only stamp), or nil when `stamp`
--- is not a valid stamp.
function Finished.parseStamp(stamp)
    if type(stamp) ~= "string" then return nil end
    if stamp:match("^%d%d%d%d$") then return tonumber(stamp) end

    local y, m, d = stamp:match("^(%d%d%d%d)-(%d%d)-(%d%d)$")
    y, m, d = tonumber(y), tonumber(m), tonumber(d)
    if y and m >= 1 and m <= 12 and d >= 1 and d <= 31 then return y, m, d end
    return nil
end

local function _isFullDate(stamp)
    return stamp ~= nil and stamp:match("^%d%d%d%d%-%d%d%-%d%d$") ~= nil
end

local function _findByPath(books, fp)
    for key, entry in pairs(books) do
        if entry.path == fp and not entry.gone then return key, entry end
    end
end

-- Whether `entry`, found under the partial md5 of the book at `fp` (sidecar
-- fields in `view`), stands for a different book: another file still on the
-- device, or a file no longer there whose title and authors both differ. An
-- entry whose file is gone and that shares either is the same book, moved.
local function _isOtherBook(entry, fp, view)
    if entry.path == fp then return false end
    if not entry.gone and entry.path and lfs.attributes(entry.path, "mode") == "file" then
        return true
    end
    local title = view.title or fp:match("[^/]+$") or fp
    return entry.title ~= nil and entry.title ~= "" and entry.title ~= title
        and entry.authors ~= (view.authors or "")
end

-- The ledger entry of the book at `fp`: by its file path, else by its md5
-- unless that entry stands for a different book.
local function _findEntry(books, fp, view)
    local key, entry = _findByPath(books, fp)
    if key then return key, entry end
    local md5 = view.partial_md5_checksum
    entry = md5 and books[md5]
    if entry and not _isOtherBook(entry, fp, view) then return md5, entry end
end

-- Ledger key for a book not yet recorded under its path: its md5, or
-- "<md5>#<n>" when a different book already holds that md5.
local function _newKey(books, fp, md5, view)
    if not (books[md5] and _isOtherBook(books[md5], fp, view)) then return md5 end
    local n = 2
    while books[md5 .. "#" .. n] do n = n + 1 end
    return md5 .. "#" .. n
end

--- Sidecar fields of a document that is open in the reader. Its settings
--- object is newer than the sidecar on disk, so status and md5 come from it;
--- title and authors come from the shared sidecar cache, which applies the
--- user's custom metadata.
local function _liveView(fp, doc_settings)
    local SH     = _booksModule()
    local cached = SH and SH.sidecarData and SH.sidecarData(fp, true) or {}
    local props  = doc_settings:readSetting("doc_props") or {}
    return {
        title                = cached.title or props.title,
        authors              = cached.authors or props.authors,
        partial_md5_checksum = doc_settings:readSetting("partial_md5_checksum")
                               or cached.partial_md5_checksum,
        summary              = doc_settings:readSetting("summary"),
    }
end

--- Ledger entry of a finished book, or nil when the sidecar is not "complete".
local function _finishedEntry(fp, view)
    local summary = view.summary
    if type(summary) ~= "table" or summary.status ~= "complete" then return nil end
    return {
        title    = view.title or fp:match("[^/]+$") or fp,
        authors  = view.authors or "",
        finished = _finishedStamp(summary),
        excluded = summary.exclude_from_goals and true or nil,
        path     = fp,
    }
end

local function _sameEntry(a, b)
    return a ~= nil
        and a.title == b.title and a.authors == b.authors
        and a.finished == b.finished and a.excluded == b.excluded
        and a.path == b.path and a.gone == b.gone
end

--- Applies the sidecar state of `fp` to the ledger: a finished book is
--- recorded, anything else is dropped. Returns true when the ledger changed.
local function _applyBook(ledger, fp, view)
    local books = ledger.books
    local entry = _finishedEntry(fp, view)
    if entry then
        local key = _findByPath(books, fp)
        if not key then
            local md5 = view.partial_md5_checksum or require("util").partialMD5(fp)
            key = md5 and _newKey(books, fp, md5, view)
        end
        if not key or _sameEntry(books[key], entry) then return false end
        books[key] = entry
        return true
    end

    local changed = false
    local key = _findEntry(books, fp, view)
    while key do
        books[key] = nil
        changed    = true
        key        = _findEntry(books, fp, view)
    end
    return changed
end

--- Brings the ledger in line with the sidecars of the books in the reading
--- history (the most recent ones, up to _HISTORY_SCAN_LIMIT) and flags the
--- books whose file has disappeared. Returns whether it ran, and whether the
--- ledger changed.
local function _reconcile(ledger)
    local ReadHistory = package.loaded["readhistory"]
    local SH          = _booksModule()
    if not (ReadHistory and ReadHistory.hist and SH and SH.sidecarData) then
        logger.warn("simpleui: stats_finished: history or sidecar cache unavailable")
        return false, false
    end

    local changed = not ledger.initialised
    for i = 1, math.min(#ReadHistory.hist, _HISTORY_SCAN_LIMIT) do
        local fp   = ReadHistory.hist[i] and ReadHistory.hist[i].file
        local view = fp and SH.sidecarData(fp, true)
        if view then changed = _applyBook(ledger, fp, view) or changed end
    end
    for _, entry in pairs(ledger.books) do
        if not entry.gone and entry.path and lfs.attributes(entry.path, "mode") ~= "file" then
            entry.gone = true
            changed    = true
        end
    end

    ledger.initialised = true
    _reconciled_day    = os.date("%Y-%m-%d")
    return true, changed
end

--- The ledger, reconciled on first use.
local function _loadLedger()
    local store  = _finishedBooksStore()
    local ledger = store.load()
    if not ledger.initialised then
        local _, changed = _reconcile(ledger)
        if changed then store.save(ledger) end
    end
    return ledger
end

--- The ledger for counts and lists: additionally reconciled once per calendar
--- day.
local function _reconciledLedger()
    local ledger = _loadLedger()
    if _reconciled_day ~= os.date("%Y-%m-%d") then
        local _, changed = _reconcile(ledger)
        if changed then _finishedBooksStore().save(ledger) end
    end
    return ledger
end

-- A book is listed and counted unless its file is gone and gone books are
-- not being preserved; excluded books are listed but not counted.
local function _isListed(entry, preserve)
    return preserve or not entry.gone
end

local function _manualEntry(id, stored)
    return {
        key           = id,
        title         = stored.title,
        authors       = stored.authors,
        year          = _storedYear(stored),
        date_started  = stored.started,
        date_finished = stored.finished,
        manual        = true,
        count         = stored.count,
    }
end

-- `id` is the ledger key: a partial md5, or "manual:..." for a manual entry.
local function _bookEntry(id, stored)
    if stored.manual then return _manualEntry(id, stored) end

    local entry = {
        key                = "md5:" .. id,
        title              = stored.title,
        authors            = stored.authors,
        md5                = id,
        year               = _storedYear(stored),
        exclude_from_goals = stored.excluded,
        preserved          = stored.gone,
    }
    if stored.gone then return entry end

    local SH      = _booksModule()
    local data    = SH and SH.sidecarData and SH.sidecarData(stored.path, true)
    local summary = data and type(data.summary) == "table" and data.summary or {}
    entry.key           = stored.path
    entry.filepath      = stored.path
    entry.title         = data and data.title or stored.title
    entry.date_started  = _stringOrNil(summary.date_started)
    entry.date_finished = _stringOrNil(summary.date_finished) or _stringOrNil(summary.modified)
    return entry
end

-- Most recently finished first; a year-only entry follows the dated ones of
-- its year.
local function _newerFirst(a, b)
    local key_a = a.date_finished or tostring(a.year or "")
    local key_b = b.date_finished or tostring(b.year or "")
    if key_a ~= key_b then return key_a > key_b end
    if a.title ~= b.title then return (a.title or "") < (b.title or "") end
    return a.key < b.key
end

--- Finished books (see entry fields above), restricted to `year` (integer)
--- when given.
function Finished.getFinishedBooks(year)
    local ledger   = _reconciledLedger()
    local preserve = _finishedBooksStore().preserveGone()
    local books    = {}
    for md5, stored in pairs(ledger.books) do
        if _isListed(stored, preserve) and (not year or _storedYear(stored) == year) then
            books[#books + 1] = _bookEntry(md5, stored)
        end
    end
    table.sort(books, _newerFirst)
    return books
end

--- Oldest and newest completion year among the listed finished books. The
--- newest is never earlier than the current year.
function Finished.getFinishedYears()
    local ledger   = _reconciledLedger()
    local preserve = _finishedBooksStore().preserveGone()
    local current  = tonumber(os.date("%Y"))
    local min_year, max_year = current, current
    for _, stored in pairs(ledger.books) do
        local year = _isListed(stored, preserve) and _storedYear(stored)
        if year then
            min_year = math.min(min_year, year)
            max_year = math.max(max_year, year)
        end
    end
    return min_year, max_year
end

--- Number of books in `books` that count towards totals and goals.
function Finished.countFinished(books)
    local count = 0
    for _, book in ipairs(books) do
        if not book.exclude_from_goals then count = count + (book.count or 1) end
    end
    return count
end

-- Month (1-12) of a "YYYY-MM..." completion stamp, nil without one.
local function _monthOf(stamp)
    local month = stamp and tonumber(stamp:match("^%d%d%d%d%-(%d%d)"))
    return month and month >= 1 and month <= 12 and month or nil
end

--- Returns the counts for `year_str` and for all time, the counts of
--- `year_str` by completion month (months[1..12]; books without a completion
--- month count only towards the year) and, when `since` ("YYYY-MM-DD") is
--- given, the count of the books completed on or after that day (nil
--- otherwise). Manual books always count towards their year; they count
--- towards all time only when enabled.
function Finished.countFinishedBooks(year_str, since)
    local ledger     = _reconciledLedger()
    local store      = _finishedBooksStore()
    local preserve   = store.preserveGone()
    local manual_all = store.manualInAllTime()
    local year       = tonumber(year_str)
    local in_year, total = 0, 0
    local months = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }
    local recent = since and 0
    for _, entry in pairs(ledger.books) do
        if not entry.excluded and _isListed(entry, preserve) then
            local count = entry.count or 1
            if manual_all or not entry.manual then total = total + count end
            if _storedYear(entry) == year then
                in_year = in_year + count
                local month = _yearOf(entry.finished) == year and _monthOf(entry.finished)
                if month then months[month] = months[month] + count end
            end
            local day = recent and entry.finished and entry.finished:match("^%d%d%d%d%-%d%d%-%d%d")
            if day and day >= since then recent = recent + count end
        end
    end
    return in_year, total, months, recent
end

--- Completion date a book's summary should carry. A book that is not
--- complete carries none. A complete book keeps its date; one without it gets
--- the date the ledger recorded for it, or today when the ledger has not seen
--- it finished. Nil when the date is unknown.
local function _expectedFinishedDate(ledger, fp, summary, view)
    if summary.status ~= "complete" then return nil end
    if summary.date_finished then return summary.date_finished end
    if not ledger.initialised then return nil end

    local _, known = _findEntry(ledger.books, fp, view)
    if not known then return os.date("%Y-%m-%d") end
    return _isFullDate(known.finished) and known.finished or nil
end

--- Aligns summary.date_finished with the book's status through the given
--- settings object and flushes it when it changed. KOReader rewrites
--- summary.modified on every status change, so without this date the
--- completion year would follow the last status change.
local function _syncFinishedDate(ledger, fp, doc_settings)
    local summary = doc_settings:readSetting("summary")
    if type(summary) ~= "table" then return end

    local date = _expectedFinishedDate(ledger, fp, summary, _liveView(fp, doc_settings))
    if date == summary.date_finished then return end
    summary.date_finished = date
    doc_settings:saveSetting("summary", summary)
    doc_settings:flush()
end

--- Sidecar fields of `fp`: from the settings object of a document open in the
--- reader (newer than the sidecar on disk), else from the shared sidecar cache.
local function _readView(fp, doc_settings)
    if doc_settings then return _liveView(fp, doc_settings) end
    local SH = _booksModule()
    return SH and SH.sidecarData and SH.sidecarData(fp, true)
end

--- Applies `view` to the ledger and persists it when it changed.
local function _record(fp, view)
    local ledger = _loadLedger()
    if not _applyBook(ledger, fp, view) then return false end
    _finishedBooksStore().save(ledger)
    return true
end

--- Records the current state of `fp` in the ledger. `doc_settings` is the
--- settings object of a document open in the reader, whose in-memory state is
--- newer than the sidecar on disk. Returns true when the ledger changed.
function Finished.syncBook(fp, doc_settings)
    local view = _readView(fp, doc_settings)
    return view ~= nil and _record(fp, view)
end

--- Flags every screen for a rebuild the next time it is shown, so the new
--- counts and book states are painted.
local function _flagScreensStale()
    local ScreenEngine = package.loaded["engines/sui_screen_engine"]
    if ScreenEngine and ScreenEngine.markAllStale then ScreenEngine.markAllStale() end
end

--- Tells every change handler that the finished-book counts changed
--- (`status_too`: the library status counts too), then flags the screens.
local function _countsChanged(status_too)
    _changed = _changed or status_too
    for key, fn in pairs(_handlers) do _notify(key, fn, status_too) end
    _flagScreensStale()
end

local function _openDocSettings(fp)
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if not ok_ds then return nil end
    local ok_open, doc_settings = pcall(DocSettings.open, DocSettings, fp)
    return ok_open and doc_settings or nil
end

--- Single entry point for every change to a book's completion state, dates
--- or goal exclusion: drops the shared sidecar cache entry, updates the
--- ledger, invalidates the counts and flags the screens.
--- Options:
---   doc_settings    settings object of a document open in the reader
---   status_changed  the book's status was just changed: its completion date
---                   is aligned with the new status first
--- Returns true when the book is finished.
function Finished.bookChanged(fp, opts)
    opts = opts or {}
    local doc_settings = opts.doc_settings
    if opts.status_changed then
        local target = doc_settings or _openDocSettings(fp)
        if target then _syncFinishedDate(_loadLedger(), fp, target) end
    end

    local SH = _booksModule()
    if SH and SH.invalidateSidecarCache then SH.invalidateSidecarCache(fp) end
    local view = _readView(fp, doc_settings)
    if view then _record(fp, view) end

    _countsChanged(true)
    return view ~= nil and type(view.summary) == "table" and view.summary.status == "complete"
end

local function _isUnderAny(path, roots)
    for _, root in ipairs(roots) do
        if path == root or path:sub(1, #root + 1) == root .. "/" then return true end
    end
    return false
end

--- Flags the finished books at or under any of `paths` (files or folders) as
--- gone from the device.
function Finished.markBooksGone(paths)
    local ledger  = _loadLedger()
    local changed = false
    for _, entry in pairs(ledger.books) do
        if not entry.gone and entry.path and _isUnderAny(entry.path, paths) then
            entry.gone = true
            changed    = true
        end
    end
    if not changed then return end
    _finishedBooksStore().save(ledger)
    _countsChanged(true)
end

-- The ledger entry of a finished book whose file is gone, or nil. Only those
-- entries are edited in the ledger itself: any other follows its sidecar.
local function _goneEntry(ledger, md5)
    local entry = ledger.books[md5]
    return entry and entry.gone and entry or nil
end

--- Rebuilds the screens on display, which the stale flag alone leaves as they
--- are until they are shown again. For edits made from a window over them.
function Finished.refreshShownScreens()
    local ScreenEngine = package.loaded["engines/sui_screen_engine"]
    if not (ScreenEngine and ScreenEngine.visibleScreenIds) then return end
    for _i, id in ipairs(ScreenEngine.visibleScreenIds()) do
        ScreenEngine.refreshScreen(id, false)
    end
end

local function _commitGone(ledger)
    _finishedBooksStore().save(ledger)
    _countsChanged(false)
    Finished.refreshShownScreens()
end

--- Removes the entry of a finished book whose file is gone.
function Finished.removeGoneBook(md5)
    local ledger = _loadLedger()
    if not _goneEntry(ledger, md5) then return end
    ledger.books[md5] = nil
    _commitGone(ledger)
end

--- Leaves a finished book whose file is gone out of the totals and goals, or
--- counts it again.
function Finished.setGoneBookExcluded(md5, excluded)
    local ledger = _loadLedger()
    local entry  = _goneEntry(ledger, md5)
    if not entry then return end
    entry.excluded = excluded and true or nil
    _commitGone(ledger)
end

-- ---------------------------------------------------------------------------
-- Manual books
--
-- Books entered by hand live in the ledger as "manual:" entries (see
-- infra/sui_store). Every change goes through the functions below, which
-- persist the ledger, drop the cached counts and flag the screens.
-- ---------------------------------------------------------------------------

local function _commitManual(ledger)
    _finishedBooksStore().save(ledger)
    _countsChanged(false)
    Finished.refreshShownScreens()
end

local function _bulkKey(year)
    return string.format("manual:bulk:%04d", year)
end

local function _newManualKey(books)
    local key
    repeat
        key = string.format("manual:%x%03x", os.time(), math.random(0, 4095))
    until not books[key]
    return key
end

--- Number of books entered as a plain number for `year` (integer).
function Finished.getManualCount(year)
    local entry = _loadLedger().books[_bulkKey(year)]
    return entry and entry.count or 0
end

--- Sets the number of books entered as a plain number for `year` (integer).
--- Zero removes the entry.
function Finished.setManualCount(year, count)
    local ledger = _loadLedger()
    ledger.books[_bulkKey(year)] = count > 0
        and { manual = true, count = count, finished = string.format("%04d", year) }
        or nil
    _commitManual(ledger)
end

--- Creates a manual book, or replaces the one stored under `key`. `fields`:
--- title, authors, started, finished (stamps, either may be nil). Returns
--- the key of the entry.
function Finished.saveManualBook(key, fields)
    local ledger = _loadLedger()
    key = key or _newManualKey(ledger.books)
    ledger.books[key] = {
        manual   = true,
        title    = fields.title,
        authors  = fields.authors or "",
        started  = fields.started,
        finished = fields.finished,
    }
    _commitManual(ledger)
    return key
end

--- Removes the manual entry stored under `key`; any other key is ignored.
function Finished.removeManualBook(key)
    local ledger = _loadLedger()
    local entry  = ledger.books[key]
    if not (entry and entry.manual) then return end
    ledger.books[key] = nil
    _commitManual(ledger)
end

return Finished
