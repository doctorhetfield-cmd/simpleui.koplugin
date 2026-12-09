-- sui_metadata_source.lua — Simple UI
-- Fast, cacheable access to book metadata for library browsing/filtering.
--
-- Two data sources are combined into one resolved row per book:
--   1. CoverBrowser's bookinfo_cache.sqlite3 (via BookInfoManager) — the
--      primary source, populated as the user opens/scans books.
--   2. Calibre's metadata.calibre (when present under base_dir) — the
--      curated source for series (name and index are taken together); for
--      every other field it only fills gaps in the bookinfo row, and it
--      contributes books the bookinfo DB does not know about yet.
--
-- Rows are resolved once per base_dir and cached. A FilterState trail then
-- filters those resolved rows in memory, so a dimension value means the same
-- thing to the facet lists, their counts and the leaf listings (see
-- FilterState.matcher and FilterState.eachFacetValue).
--
-- Every query covers the whole subtree under base_dir. When the book-info
-- database changes (see sui_bim_stamp), the rows of a subtree are read again
-- on its next query and its caches are dropped only when they differ. The
-- Calibre index is read again when its metadata.calibre changes. Call
-- MetadataSource.clearListings(base_dir) when files may have changed on disk,
-- and MetadataSource.clearCache(base_dir) to drop everything for a subtree.
--
-- Public API
-- ----------
--   MetadataSource.getMatchingFiles(bim, base_dir, filter_state)
--       -> { {fullpath, filename, title=, authors=, series=, series_key=,
--             series_index=, keywords=}, ... }  sorted by directory, filename
--   MetadataSource.getFacetValues(bim, base_dir, dimension, filter_state, include_empty)
--       -> { {value, count, key=, _first=row}, ... } sorted for display;
--          the "no value" group (key == false) is only listed when
--          include_empty is truthy
--   MetadataSource.getValidRows(bim, base_dir, filter_state, variant, accept)
--       -> rows matching the trail for which accept(row) is true (cached,
--          read-only; `variant` identifies what accept depends on)
--   MetadataSource.getValidFacetCounts(bim, base_dir, dimension, filter_state, variant, accept)
--       -> counts, firsts: per facet key, the number of accepted rows and the
--          paths of the first MetadataSource.FIRST_PATHS of them (cached,
--          read-only)
--   MetadataSource.getFolderSeries(bim, dir)
--       -> { [filename] = {series=, series_index=}, ... } | nil
--   MetadataSource.getSeriesByPath(bim, base_dir)
--       -> { [fullpath] = {series=, series_index=}, ... }  (books with a series, one read for the subtree)
--   MetadataSource.getCalibreKeywords(base_dir, path)
--       -> the book's tags in base_dir's metadata.calibre, joined by "\n" | nil
--   MetadataSource.getBookKeywords(path, file_keywords)
--       -> file_keywords, or the book's Calibre tags under the home folder | nil
--   MetadataSource.sortFiles(files, active_dimension)  -- mutates in place
--   MetadataSource.clearListings(base_dir)  -- drops what depends on the files on disk
--   MetadataSource.clearCache(base_dir)  -- base_dir == nil clears everything

local logger      = require("logger")
local lfs         = require("libs/libkoreader-lfs")
local ffiUtil     = require("ffi/util")
local LRU         = require("infra/sui_lru")
local FilterState = require("features/library/sui_filter_state")
local BimStamp    = require("features/library/sui_bim_stamp")

local MetadataSource = {}

-- ---------------------------------------------------------------------------
-- Caches
-- ---------------------------------------------------------------------------

-- Folders whose whole-subtree data is kept at once: the rows of a large
-- library are the biggest item here, and browsing rarely spans more folders.
local MAX_BASE_DIRS = 4
-- Per-trail results kept at once. They only hold references to the shared
-- rows, so a few dozen entries stay small while covering a long drill-down.
local MAX_DERIVED_ENTRIES = 24

-- Keyed by normalized base_dir:
local _scope_rows_cache     = LRU.new{ max_entries = MAX_BASE_DIRS }  -- resolved rows for the whole subtree
local _calibre_index_cache  = LRU.new{ max_entries = MAX_BASE_DIRS }  -- { index = table | false, stamp = }
-- Scoped by normalized base_dir, keyed by the serialized trail plus a suffix:
local _matching_files_cache = LRU.new{ max_entries = MAX_DERIVED_ENTRIES } -- [trail] = rows matching it
local _facet_values_cache   = LRU.new{ max_entries = MAX_DERIVED_ENTRIES } -- [trail .. "\31" .. dimension] = { {value, count, key=, _first=row}, ... }
local _valid_rows_cache     = LRU.new{ max_entries = MAX_DERIVED_ENTRIES } -- [trail .. "\29" .. variant] = rows accepted by the caller
local _valid_facets_cache   = LRU.new{ max_entries = MAX_DERIVED_ENTRIES } -- [trail .. "\31" .. dimension .. "\29" .. variant] = { counts, reprs }

local _all_caches = {
    _scope_rows_cache, _calibre_index_cache, _matching_files_cache,
    _facet_values_cache, _valid_rows_cache, _valid_facets_cache,
}

local function normalizeBaseDir(dir)
    while #dir > 1 and dir:sub(-1) == "/" do dir = dir:sub(1, -2) end
    return dir
end

local function serializeTrail(filter_state)
    local parts = {}
    for _, entry in ipairs(filter_state and filter_state.trail or {}) do
        parts[#parts + 1] = entry.dimension
        parts[#parts + 1] = (entry.value == false) and "\0" or tostring(entry.value)
    end
    return table.concat(parts, "\31")
end

local function isWithin(base_dir, prefix)
    return base_dir == prefix or base_dir:sub(1, #prefix + 1) == prefix .. "/"
end

-- Caches derived from the files on disk (the caller's accept predicate).
local _listing_caches = { _valid_rows_cache, _valid_facets_cache }

-- Per normalized base_dir: stamp of the book-info database its cached data
-- was checked against.
local _verified = {}

-- Clears, in each of `caches`, every entry whose base_dir is `base_dir` or a
-- subdirectory of it. base_dir == nil clears everything.
local function clearScopes(caches, base_dir)
    if not base_dir then
        for _, cache in ipairs(caches) do cache:clear() end
        return
    end
    local prefix = normalizeBaseDir(base_dir)
    local function belowPrefix(key, scope) return isWithin(scope or key, prefix) end
    for _, cache in ipairs(caches) do cache:removeWhere(belowPrefix) end
end

-- Clears every cache entry whose base_dir is `base_dir` or a subdirectory
-- of it (so invalidating a parent also invalidates narrower queries below
-- it). base_dir == nil clears everything.
function MetadataSource.clearCache(base_dir)
    clearScopes(_all_caches, base_dir)
    if not base_dir then
        _verified = {}
        return
    end
    local prefix = normalizeBaseDir(base_dir)
    for scope in pairs(_verified) do
        if isWithin(scope, prefix) then _verified[scope] = nil end
    end
end

function MetadataSource.clearListings(base_dir)
    clearScopes(_listing_caches, base_dir)
end

-- ---------------------------------------------------------------------------
-- Calibre metadata.calibre backfill
-- ---------------------------------------------------------------------------

-- Loads metadata.calibre reachable from `dir` and returns a lookup table
-- keyed by the book's absolute path: { [fullpath] = {title, authors,
-- series, series_index, keywords}, ... }. Returns false when none exists.
-- Cached for the session (per base_dir actually queried).
-- Size and modification time of the metadata.calibre files `dir` may hold.
local function calibreStamp(dir)
    local parts = {}
    for _, name in ipairs({ "metadata.calibre", ".metadata.calibre" }) do
        local attr = lfs.attributes(dir .. "/" .. name)
        parts[#parts + 1] = attr and (attr.size .. ":" .. attr.modification) or "-"
    end
    return table.concat(parts, "|")
end

-- `stamp` is calibreStamp(dir); a cached index read under another stamp is
-- read again.
local function loadCalibreIndex(dir, stamp)
    local cached = _calibre_index_cache:get(dir)
    if cached ~= nil and cached.stamp == stamp then return cached.index end

    local ok_cm, CalibreMetadata = pcall(require, "metadata")
    if not ok_cm or not CalibreMetadata or type(CalibreMetadata.loadBookList) ~= "function" then
        _calibre_index_cache:put(dir, { index = false, stamp = stamp })
        return false
    end

    local cm = setmetatable({}, { __index = CalibreMetadata })
    cm.drive = {}
    cm.books = {}

    local ok_init, result = pcall(function() return cm:init(dir, true) end)
    if not ok_init or not result then
        cm:clean()
        _calibre_index_cache:put(dir, { index = false, stamp = stamp })
        return false
    end

    local index = {}
    for _, book in ipairs(cm.books) do
        local lpath = book.lpath
        if lpath and type(lpath) == "string" then
            local fullpath = dir .. "/" .. lpath

            local authors_str
            if type(book.authors) == "table" and #book.authors > 0 then
                authors_str = table.concat(book.authors, "\n")
            end
            local keywords_str
            if type(book.tags) == "table" and #book.tags > 0 then
                keywords_str = table.concat(book.tags, "\n")
            end
            local series = (type(book.series) == "string") and book.series or nil
            local series_index = (type(book.series_index) == "number") and book.series_index or nil
            local title = (type(book.title) == "string") and book.title or nil

            index[fullpath] = {
                title = title, authors = authors_str, series = series,
                series_index = series_index, keywords = keywords_str,
            }
        end
    end
    cm:clean()

    index = next(index) and index or false
    _calibre_index_cache:put(dir, { index = index, stamp = stamp })
    return index
end

function MetadataSource.getCalibreKeywords(base_dir, path)
    if path:sub(1, #base_dir + 1) ~= base_dir .. "/" then return nil end
    local index = loadCalibreIndex(base_dir, calibreStamp(base_dir))
    if not index or not index[path] then return nil end
    return index[path].keywords
end

function MetadataSource.getBookKeywords(path, file_keywords)
    if file_keywords and file_keywords ~= "" then return file_keywords end
    local home = require("engines/sui_library_scan").resolveHomeDir()
    return home and MetadataSource.getCalibreKeywords(home, path)
end

-- ---------------------------------------------------------------------------
-- Row resolution
-- ---------------------------------------------------------------------------

local function nonEmpty(value)
    if value ~= nil and value ~= "" then return value end
end

-- Resolves a bookinfo row in place, optionally against its Calibre record.
-- The Calibre series wins as a name/index pair; the bookinfo index only
-- survives when both sources name the same series. Series names are
-- normalized (see FilterState.parseSeries) and get a comparison key.
local function resolveRow(row, cal)
    local name, suffix_index = FilterState.parseSeries(row.series)
    local index = row.series_index or suffix_index

    if cal then
        local cal_name, cal_suffix = FilterState.parseSeries(cal.series)
        if cal_name then
            local same = name ~= nil and FilterState.seriesKey(name) == FilterState.seriesKey(cal_name)
            name, index = cal_name, cal.series_index or cal_suffix or (same and index) or nil
        end
        row.title    = nonEmpty(row.title)    or cal.title
        row.authors  = nonEmpty(row.authors)  or cal.authors
        row.keywords = nonEmpty(row.keywords) or cal.keywords
    end

    row.authors, row.keywords = nonEmpty(row.authors), nonEmpty(row.keywords)
    row.series, row.series_index = name, index
    row.series_key = name and FilterState.seriesKey(name)
end

-- ---------------------------------------------------------------------------
-- Scope query
-- ---------------------------------------------------------------------------

local _SQL_SCOPE = "SELECT directory, filename, title, authors, series, series_index, keywords"
                .. " FROM bookinfo WHERE directory GLOB ?"
                .. " ORDER BY directory ASC, filename ASC"

-- Runs `sql` with one bound parameter and passes every result row to
-- `on_row`. Returns false when the query fails.
local function eachRow(bim, sql, param, on_row)
    local stmt
    local ok, err = pcall(function()
        bim:openDbConnection()
        stmt = bim.db_conn:prepare(sql)
        stmt:bind(param)
        while true do
            local row = stmt:step()
            if not row then break end
            on_row(row)
        end
    end)
    if stmt then pcall(function() stmt:finalize() end) end
    if not ok then logger.warn("sui_metadata_source: SQL error:", tostring(err)) end
    return ok
end

local function queryBookInfo(bim, base_dir)
    local rows = {}
    local ok = eachRow(bim, _SQL_SCOPE, base_dir .. "/*", function(row)
        -- The `directory` column always stores a trailing slash, so the
        -- full path is a plain concatenation.
        rows[#rows + 1] = {
            row[1] .. row[2], row[2],
            title = row[3], authors = row[4], series = row[5],
            series_index = tonumber(row[6]), keywords = row[7],
        }
    end)
    return ok and rows or nil
end

local _SQL_FOLDER_SERIES = "SELECT filename, series, series_index FROM bookinfo WHERE directory = ?"

-- Series name and index of every book the database holds for the folder
-- `dir` (trailing slash included, subfolders excluded), in a single query.
-- Returns nil when the query fails.
function MetadataSource.getFolderSeries(bim, dir)
    local props = {}
    local ok = eachRow(bim, _SQL_FOLDER_SERIES, dir, function(row)
        props[row[1]] = { series = row[2], series_index = tonumber(row[3]) }
    end)
    return ok and props or nil
end

-- Resolved rows for every book under base_dir: bookinfo rows in
-- (directory, filename) order, then Calibre-only books in path order.
-- Calibre stamp each cached row list was resolved under, kept with the list.
local _rows_calibre = setmetatable({}, { __mode = "k" })

local function fetchScopeRows(bim, base_dir)
    local cal_stamp = calibreStamp(base_dir)
    local rows = queryBookInfo(bim, base_dir)
    if not rows then
        rows = {}
        _rows_calibre[rows] = cal_stamp
        return rows
    end

    local cal_index = loadCalibreIndex(base_dir, cal_stamp)
    local seen = {}
    for _, row in ipairs(rows) do
        seen[row[1]] = true
        resolveRow(row, cal_index and cal_index[row[1]])
    end

    if cal_index then
        local extra = {}
        for fullpath in pairs(cal_index) do
            if not seen[fullpath] then extra[#extra + 1] = fullpath end
        end
        table.sort(extra)
        for _, fullpath in ipairs(extra) do
            local fname = fullpath:match("([^/]+)$")
            if fname then
                local cal = cal_index[fullpath]
                local row = {
                    fullpath, fname,
                    title = cal.title, authors = cal.authors, series = cal.series,
                    series_index = cal.series_index, keywords = cal.keywords,
                }
                resolveRow(row)
                rows[#rows + 1] = row
            end
        end
    end
    _rows_calibre[rows] = cal_stamp
    return rows
end

local function getScopeRows(bim, base_dir)
    base_dir = normalizeBaseDir(base_dir)
    local rows = _scope_rows_cache:get(base_dir)
    if not rows then
        rows = _scope_rows_cache:put(base_dir, fetchScopeRows(bim, base_dir))
    end
    return rows
end

-- Whether two resolved row lists hold the same books with the same metadata.
local function sameRows(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do
        local x, y = a[i], b[i]
        if x[1] ~= y[1] or x.title ~= y.title or x.authors ~= y.authors
                or x.keywords ~= y.keywords or x.series ~= y.series
                or x.series_index ~= y.series_index then
            return false
        end
    end
    return true
end

-- Brings the caches of base_dir up to date before a query: everything goes
-- when its metadata.calibre changed since its rows were read; after a change
-- of the book-info database its rows are read again and its caches are
-- dropped only when they differ.
local function syncScope(bim, base_dir)
    local scope = normalizeBaseDir(base_dir)
    local cached = _scope_rows_cache:peek(scope)
    if cached and _rows_calibre[cached] ~= calibreStamp(scope) then MetadataSource.clearCache(scope) end

    local stamp = BimStamp.get() or ""
    if _verified[scope] == stamp then return end
    local rows = _scope_rows_cache:peek(scope)
    local fresh = rows and fetchScopeRows(bim, scope)
    if not (rows and sameRows(rows, fresh)) then
        clearScopes({ _scope_rows_cache, _matching_files_cache, _facet_values_cache,
                      _valid_rows_cache, _valid_facets_cache }, scope)
        if fresh then _scope_rows_cache:put(scope, fresh) end
    end
    _verified[scope] = stamp
end

-- Series name and index of every book under base_dir that has a series, by
-- full path, from the cached rows of the whole subtree (Calibre included).
-- The map is kept with the rows it was built from and goes with them.
local _series_by_rows = setmetatable({}, { __mode = "k" })

function MetadataSource.getSeriesByPath(bim, base_dir)
    if not bim or not base_dir then return {} end
    syncScope(bim, base_dir)
    local rows = getScopeRows(bim, base_dir)
    local map = _series_by_rows[rows]
    if not map then
        map = {}
        for _, row in ipairs(rows) do
            if row.series then map[row[1]] = { series = row.series, series_index = row.series_index } end
        end
        _series_by_rows[rows] = map
    end
    return map
end

local function copyArray(array)
    local copy = {}
    for i, value in ipairs(array) do copy[i] = value end
    return copy
end

-- The cached rows matching the trail. Internal: the array is shared, so
-- callers must not mutate it.
local function matchingRows(bim, base_dir, filter_state)
    base_dir = normalizeBaseDir(base_dir)
    local trail_key = serializeTrail(filter_state)
    local cached = _matching_files_cache:get(trail_key, base_dir)
    if cached then return cached end

    local rows = getScopeRows(bim, base_dir)
    local trail = filter_state and filter_state.trail
    if trail and #trail > 0 then
        local matches = FilterState.matcher(trail)
        local filtered = {}
        for _, row in ipairs(rows) do
            if matches(row) then filtered[#filtered + 1] = row end
        end
        rows = filtered
    end
    return _matching_files_cache:put(trail_key, rows, 0, base_dir)
end

-- Returns a COPY of the (internally cached) matching-files array. Callers
-- are free to sort or otherwise mutate the array they receive — the cache
-- itself is never touched here, so a caller sorting by one active_dimension
-- can never corrupt the result another caller expects in a different order.
function MetadataSource.getMatchingFiles(bim, base_dir, filter_state)
    if not bim or not base_dir then return {} end
    syncScope(bim, base_dir)
    return copyArray(matchingRows(bim, base_dir, filter_state))
end

-- ---------------------------------------------------------------------------
-- Collation
-- ---------------------------------------------------------------------------

local function strcollSafe(a, b)
    if a == b then return false end
    if not a then return false end
    if not b then return true end
    return ffiUtil.strcoll(a, b)
end

-- ---------------------------------------------------------------------------
-- Facet values (grouping + counts)
-- ---------------------------------------------------------------------------

-- The grouping pass + strcoll sort below is the expensive part of this
-- function (O(#matching files) to group, O(n log n) strcoll comparisons to
-- sort) — cheap for a single call, but this function is called on every
-- author/series/tags tab switch, so without memoization it re-pays that
-- cost every time even when the matching rows are a cache hit. Cached under
-- the same coordinates as _matching_files_cache, with the dimension appended,
-- and invalidated by the same MetadataSource.clearCache(base_dir).
--
-- Values are grouped by their comparison key; the entry displays the
-- spelling of the first row that contributed to it.
local function computeFacetValues(rows, definition)
    local groups, out = {}, {}
    local current
    local function add(key, value)
        local entry = groups[key]
        if not entry then
            entry = { value, 0, key = key, _first = current }
            groups[key] = entry
            out[#out + 1] = entry
        end
        entry[2] = entry[2] + 1
    end

    for _, row in ipairs(rows) do
        current = row
        FilterState.eachFacetValue(row, definition, add)
    end

    table.sort(out, function(a, b) return strcollSafe(a[1], b[1]) end)
    return out
end

function MetadataSource.getFacetValues(bim, base_dir, dimension, filter_state, include_empty)
    if not FilterState.isDimension(dimension) then return {} end
    if not bim or not base_dir then return {} end
    syncScope(bim, base_dir)

    local scope = normalizeBaseDir(base_dir)
    local key = serializeTrail(filter_state) .. "\31" .. dimension
    local cached = _facet_values_cache:get(key, scope)
    if not cached then
        cached = _facet_values_cache:put(key, computeFacetValues(
            matchingRows(bim, base_dir, filter_state), FilterState.DIMENSIONS[dimension]), 0, scope)
    end
    -- Return a shallow copy: cheap (copies entry refs, not rows), and keeps
    -- callers free to sort/mutate what they receive without corrupting the
    -- cache — same contract as getMatchingFiles. The cache always holds the
    -- full list; the "no value" group is dropped from the copy only.
    if include_empty then return copyArray(cached) end
    local values = {}
    for i = 1, #cached do
        if cached[i].key ~= false then values[#values + 1] = cached[i] end
    end
    return values
end

-- ---------------------------------------------------------------------------
-- Validated rows (rows the caller's predicate accepts)
-- ---------------------------------------------------------------------------

-- `accept(row)` is typically a filesystem check (file exists, file chooser
-- shows it), which costs a syscall per row. The outcome is cached under
-- `variant`, a string naming the state accept depends on: callers must use
-- the same variant only for predicates that behave identically. Returned
-- arrays are shared — callers must not mutate them.
function MetadataSource.getValidRows(bim, base_dir, filter_state, variant, accept)
    if not bim or not base_dir then return {} end
    syncScope(bim, base_dir)

    local scope = normalizeBaseDir(base_dir)
    local key = serializeTrail(filter_state) .. "\29" .. variant
    local valid = _valid_rows_cache:get(key, scope)
    if not valid then
        valid = {}
        for _, row in ipairs(matchingRows(bim, base_dir, filter_state)) do
            if accept(row) then valid[#valid + 1] = row end
        end
        _valid_rows_cache:put(key, valid, 0, scope)
    end
    return valid
end

-- Books kept per facet: enough to fill a folder cover and look past books
-- without cover art.
MetadataSource.FIRST_PATHS = 8

-- Per facet key (entry.key of getFacetValues): the number of accepted rows
-- and the paths of the first FIRST_PATHS of them. Same caching contract as
-- getValidRows.
function MetadataSource.getValidFacetCounts(bim, base_dir, dimension, filter_state, variant, accept)
    if not FilterState.isDimension(dimension) then return {}, {} end

    local rows = MetadataSource.getValidRows(bim, base_dir, filter_state, variant, accept)
    local scope = normalizeBaseDir(base_dir)
    local key = serializeTrail(filter_state) .. "\31" .. dimension .. "\29" .. variant
    local cached = _valid_facets_cache:get(key, scope)
    if not cached then
        local counts, firsts = {}, {}
        local current_path
        local function count(facet_key)
            counts[facet_key] = (counts[facet_key] or 0) + 1
            local first = firsts[facet_key]
            if not first then
                firsts[facet_key] = { current_path }
            elseif #first < MetadataSource.FIRST_PATHS then
                first[#first + 1] = current_path
            end
        end
        local definition = FilterState.DIMENSIONS[dimension]
        for _, row in ipairs(rows) do
            current_path = row[1]
            FilterState.eachFacetValue(row, definition, count)
        end
        cached = _valid_facets_cache:put(key, { counts, firsts }, 0, scope)
    end
    return cached[1], cached[2]
end

-- ---------------------------------------------------------------------------
-- Sorting
-- ---------------------------------------------------------------------------

-- Sort by: series (author dimension only), series_index, title, filename.
function MetadataSource.sortFiles(files, active_dimension)
    local is_author = (active_dimension == "author")
    table.sort(files, function(a, b)
        if is_author then
            local as, bs = a.series_key, b.series_key
            if as ~= bs then return strcollSafe(as, bs) end
        end
        local ai, bi = a.series_index, b.series_index
        if ai ~= bi then
            if not ai then return false end
            if not bi then return true end
            return ai < bi
        end
        local at = a.title or a[2]
        local bt = b.title or b[2]
        if at ~= bt then return strcollSafe(at, bt) end
        return strcollSafe(a[2], b[2])
    end)
end

return MetadataSource
