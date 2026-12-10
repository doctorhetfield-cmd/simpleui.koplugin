-- sui_cover_stack_sources.lua — Simple UI
-- Turns a stored Cover Stack slot into a stack description.
--
--   StackSources.KINDS                          ordered { id, label, sorts?, sort? }
--   StackSources.resolve(slot, ctx, used, key, cached_only) -> desc | nil
--   StackSources.labelOf(src)                   label of a kind, "" when unknown
--   StackSources.sortsOf(src)                   ordered { id, label } sorts the kind offers
--   StackSources.sortOf(slot)                   the slot's sort id, nil when its kind has none
--   StackSources.sortLabelOf(id)                label of a sort, "" when unknown
--   StackSources.readAgo(seconds)               "READ … AGO" for a time that long ago, nil without one
--   StackSources.resetSession()                 forget the random picks
--
-- slot = { src, coll?, sort?, show_finished? } (absent show_finished means
-- true; a sort the kind does not offer means its default); a src not in
-- KINDS resolves as unconfigured. The sort picks the covers only: finished
-- books are dropped after sorting, and counts do not depend on it.
-- With cached_only, resolve reads no book metadata: it returns nil when the
-- slot's covers would need a read. `used` is a set shared by the
-- slots of one row: every slot adds the collection it shows, and random picks avoid
-- what it holds while alternatives exist. `key` identifies the slot and keys
-- its random picks for the session.
--
-- desc = { title, subtitle, paths (<= 3), count, open, configured, missing }

local _  = require("infra/sui_i18n").translate
local N_ = require("infra/sui_i18n").ngettext

local StackSources = {}

local MAX_COVERS = 3

-- Heavy or possibly cyclic modules load on use.
local function Sources()      return require("engines/sui_book_sources") end
local function LibraryScan()  return require("engines/sui_library_scan") end
local function SH()           return require("modules/sui_module_books_shared") end
local function GroupActions() return require("features/library/sui_group_actions") end
local function tbrName()      return require("modules/sui_module_tbr").TBR_COLL_NAME end
local function strcoll()      return require("ffi/util").strcoll end

local function Core()         return require("infra/sui_core") end

-- Runs a navigation action through the plugin, which closes the open screen.
local function navigate(id)
    return function() Core().makeQaTap()(id) end
end

local function collections()
    local ok, rc = pcall(require, "readcollection")
    return ok and rc and rc.coll or {}
end

local function countLabel(n)
    return string.format(N_("%d BOOK", "%d BOOKS", n), n)
end

-- Random picks of the session, by slot key.
local _picks = {}

function StackSources.resetSession() _picks = {} end

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

local function keepFinished(slot) return slot.show_finished ~= false end

-- Whether the slot may show `fp`.
local function shows(fp, slot, ctx)
    return keepFinished(slot) or not SH().isFinished(fp, ctx.prefetched)
end

-- File paths of `fps` that the slot may show.
local function visible(fps, slot, ctx)
    if keepFinished(slot) then return fps end
    local out = {}
    for _i, fp in ipairs(fps) do
        if shows(fp, slot, ctx) then out[#out + 1] = fp end
    end
    return out
end

-- The first `n` file paths of `fps` that the slot may show.
local function firstVisible(fps, slot, ctx, n)
    local out = {}
    for _i, fp in ipairs(fps) do
        if #out >= n then break end
        if shows(fp, slot, ctx) then out[#out + 1] = fp end
    end
    return out
end

local function firstN(list, n)
    local out = {}
    for i = 1, math.min(n, #list) do out[i] = list[i] end
    return out
end

-- Up to `n` random items of `list`, only those `keep` accepts when given.
local function sample(list, n, keep)
    local pool, out = {}, {}
    for i, v in ipairs(list) do pool[i] = v end
    while #out < n and #pool > 0 do
        local i = math.random(#pool)
        local v = pool[i]
        pool[i] = pool[#pool]
        pool[#pool] = nil
        if not keep or keep(v) then out[#out + 1] = v end
    end
    return out
end

local function toSet(list)
    local set = {}
    for _i, v in ipairs(list) do set[v] = true end
    return set
end

local function allIn(paths, set)
    for _i, p in ipairs(paths) do
        if not set[p] then return false end
    end
    return true
end

-- Library files by scan table: { fps, mtime, meta?, sorted?, finished?,
-- finished_n?, finished_gen? }. `mtime` maps every library file to its mtime (and so is
-- the library's set); `meta` and `sorted` hold the book metadata and the
-- sorted orders. A rescan is a new table: it keeps the last memo when it
-- lists the same files with the same mtimes (the scanner also rescans after
-- an idle timeout), else it is listed again. Weak keys let dropped scans go.
local _library = setmetatable({}, { __mode = "k" })
local _last_library

-- Whether `scan` lists the files of memo `r`, in order, with the same mtimes.
local function sameFiles(scan, r)
    if #scan ~= #r.fps then return false end
    for i, e in ipairs(scan) do
        if e.fp ~= r.fps[i] or (e.mtime or 0) ~= r.mtime[e.fp] then return false end
    end
    return true
end

-- Files of the library (recursive): { fps, mtime, ... }.
local function libraryFiles()
    local scan = LibraryScan().getRawShared(LibraryScan().resolveHomeDir())
    local r = _library[scan]
    if r then return r end
    if _last_library and sameFiles(scan, _last_library) then
        r = _last_library
    else
        local fps, mtime = {}, {}
        for i, e in ipairs(scan) do
            fps[i] = e.fp
            mtime[e.fp] = e.mtime or 0
        end
        r = { fps = fps, mtime = mtime, sorted = {} }
    end
    _library[scan] = r
    _last_library = r
    return r
end

-- Finished books of library `r` (r.finished set, r.finished_n of them), from
-- the sidecar status rather than a screen's prefetched snapshot, which may be
-- older. Counted once per scan, then only the books invalidated since are
-- tested again (see SH.sidecarChangesSince); a flush counts them all again.
local function updateFinished(r)
    local sh = SH()
    local gen = sh.sidecarGeneration()
    if r.finished_gen == gen then return end
    local changes = r.finished and sh.sidecarChangesSince(r.finished_gen)
    if changes then
        for _i, fp in ipairs(changes) do
            if r.mtime[fp] then
                local done = sh.isFinished(fp) or nil
                if r.finished[fp] ~= done then
                    r.finished[fp] = done
                    r.finished_n = r.finished_n + (done and 1 or -1)
                end
            end
        end
    else
        r.finished, r.finished_n = {}, 0
        for _i, fp in ipairs(r.fps) do
            if sh.isFinished(fp) then
                r.finished[fp] = true
                r.finished_n = r.finished_n + 1
            end
        end
    end
    r.finished_gen = gen
end

-- Books of library `r` the slot may show.
local function visibleCount(r, slot)
    if keepFinished(slot) then return #r.fps end
    updateFinished(r)
    return #r.fps - r.finished_n
end

local function collectionFiles(name, ctx)
    return Sources().get("collection").getFileList(ctx, { coll = name })
end

local function shown(title, subtitle, paths, count, open)
    return {
        title = title, subtitle = subtitle, paths = paths,
        count = count, open = open, configured = true, missing = false,
    }
end

local function describe(title, subtitle, fps, open)
    return shown(title, subtitle, firstN(fps, MAX_COVERS), #fps, open)
end

local function unconfigured()
    return {
        title = _("Long press to configure"), paths = {}, count = 0,
        configured = false, missing = false,
    }
end

local function missing(name)
    return {
        title = name .. " " .. _("(missing)"), subtitle = _("Long press to configure"),
        paths = {}, count = 0, configured = false, missing = true,
    }
end

local function openCollection(name)
    return function() GroupActions().openCollection(name) end
end

-- Non-empty collections the slot can show, TBR included.
local function collectionPool(slot, ctx)
    local names = {}
    for _i, n in ipairs(Sources().listCollectionNames()) do names[#names + 1] = n end
    local tbr = tbrName()
    if collections()[tbr] then names[#names + 1] = tbr end
    local pool = {}
    for _i, n in ipairs(names) do
        if #firstVisible(collectionFiles(n, ctx), slot, ctx, 1) > 0 then pool[#pool + 1] = n end
    end
    return pool
end

-- A random one of `candidates` whose `usedKey` is not in `used`, else any.
local function pickAvoiding(candidates, used, usedKey)
    local fresh = {}
    for _i, c in ipairs(candidates) do
        if not used[usedKey(c)] then fresh[#fresh + 1] = c end
    end
    local from = #fresh > 0 and fresh or candidates
    return from[math.random(#from)]
end

-- Random covers of `fps` kept for the session under `key`. A kept pick is
-- redone when `tag` (what it was drawn from) changed, when one of its books
-- left `set` or fails `keep`, or when it holds fewer books than the source now
-- offers (`count`).
local function randomPick(key, tag, fps, set, count, keep)
    local pick = _picks[key]
    local valid = pick and pick.tag == tag and allIn(pick.paths, set)
        and #pick.paths >= math.min(MAX_COVERS, count)
    if valid and keep then
        for _i, fp in ipairs(pick.paths) do
            if not keep(fp) then valid = false break end
        end
    end
    if not valid then
        pick = { tag = tag, paths = sample(fps, MAX_COVERS, keep) }
        _picks[key] = pick
    end
    return pick.paths
end

local function moreBooks(slot, ctx, key)
    local r = libraryFiles()
    local count = visibleCount(r, slot)
    local paths = randomPick(key, "more", r.fps, r.mtime, count, function(fp) return shows(fp, slot, ctx) end)
    return shown(_("More Books"), countLabel(count), paths, count, navigate("home"))
end

-- ---------------------------------------------------------------------------
-- Cover sorts
-- ---------------------------------------------------------------------------

StackSources.SORTS = {
    { id = "opened", label = function() return _("Last opened") end },
    { id = "added",  label = function() return _("Recently added") end },
    { id = "title",  label = function() return _("Title A–Z") end },
    { id = "author", label = function() return _("Author A–Z") end },
    { id = "manual", label = function() return _("Collection order") end },
    { id = "random", label = function() return _("Random") end },
}

local LIBRARY_SORTS    = { "opened", "added", "title", "author", "random" }
local COLLECTION_SORTS = { "opened", "added", "title", "author", "manual", "random" }
local NEEDS_META       = { title = true, author = true }

-- When each library book was last opened, by path; hidden history entries
-- count as never opened.
local function openedTimes()
    local times = {}
    for fp, t in pairs(require("features/library/sui_sort_sheet").recentTimes()) do
        if not SH().isHiddenEntry({ file = fp }) then times[fp] = t end
    end
    return times
end

-- Metadata rows of the library by path, read once per scan; nil with
-- cached_only until a resolve has read them.
local function libraryMeta(r, cached_only)
    if r.meta or cached_only then return r.meta end
    local meta = {}
    local ok, bim = pcall(require, "bookinfomanager")
    if ok and bim then
        local rows = require("features/library/sui_metadata_source")
            .getMatchingFiles(bim, LibraryScan().resolveHomeDir())
        for _i, row in ipairs(rows) do meta[row[1]] = row end
    end
    r.meta = meta
    return meta
end

-- Collation of strings that differ.
local function before(x, y) return strcoll()(x, y) end

-- "Less than" of `sort` over file paths; ties fall back to the path.
local function comparator(sort, r, meta, times)
    local function mtimeOf(fp)
        return r.mtime[fp] or require("libs/libkoreader-lfs").attributes(fp, "modification") or 0
    end
    local function newer(a, b)
        local ma, mb = mtimeOf(a), mtimeOf(b)
        if ma ~= mb then return ma > mb end
        return a < b
    end
    local function titleOf(fp)
        local row = meta and meta[fp]
        return row and row.title or fp:match("([^/]+)$") or fp
    end
    local function byTitle(a, b)
        local ta, tb = titleOf(a), titleOf(b)
        if ta ~= tb then return before(ta, tb) end
        return a < b
    end
    if sort == "added" then return newer end
    if sort == "title" then return byTitle end
    if sort == "author" then
        local function authorOf(fp)
            local row = meta[fp]
            return row and row.authors and row.authors:match("^[^\n]+")
        end
        return function(a, b)
            local aa, ab = authorOf(a), authorOf(b)
            if aa ~= ab then
                if not aa then return false end
                if not ab then return true end
                return before(aa, ab)
            end
            return byTitle(a, b)
        end
    end
    -- opened
    return function(a, b)
        local ta, tb = times[a], times[b]
        if ta ~= tb then
            if not ta then return false end
            if not tb then return true end
            return ta > tb
        end
        return newer(a, b)
    end
end

-- Library files in `sort` order (not opened or random), sorted once per
-- scan; nil when cached_only and the order needs a metadata read.
local function librarySorted(r, sort, cached_only)
    local sorted = r.sorted[sort]
    if sorted then return sorted end
    local meta = NEEDS_META[sort] and libraryMeta(r, cached_only)
    if NEEDS_META[sort] and not meta then return nil end
    sorted = {}
    for i, fp in ipairs(r.fps) do sorted[i] = fp end
    table.sort(sorted, comparator(sort, r, meta))
    r.sorted[sort] = sorted
    return sorted
end

-- Covers of My Books in `sort` order, or nil (see librarySorted).
local function libraryCovers(r, sort, slot, ctx, key, count, cached_only)
    local function keep(fp) return shows(fp, slot, ctx) end
    if sort == "random" then return randomPick(key, "all", r.fps, r.mtime, count, keep) end
    if sort ~= "opened" then
        local sorted = librarySorted(r, sort, cached_only)
        return sorted and firstVisible(sorted, slot, ctx, MAX_COVERS)
    end
    -- Opened books first, newest open first, then the newest files. A book
    -- outside the library counts when the screen listed it (it exists).
    local listed = toSet(ctx.recent_fps or {})
    if ctx.current_fp then listed[ctx.current_fp] = true end
    local times, opened = openedTimes(), {}
    for fp in pairs(times) do
        if r.mtime[fp] or listed[fp] then opened[#opened + 1] = fp end
    end
    table.sort(opened, comparator("opened", r, nil, times))
    local paths = firstVisible(opened, slot, ctx, MAX_COVERS)
    for _i, fp in ipairs(librarySorted(r, "added")) do
        if #paths >= MAX_COVERS then break end
        if not times[fp] and keep(fp) then paths[#paths + 1] = fp end
    end
    return paths
end

-- Covers of the visible books `fps` of a collection in `sort` order; `tag`
-- names the collection for random picks. Nil when cached_only and the order
-- needs a metadata read.
local function collectionCovers(fps, sort, key, tag, cached_only)
    if sort == "manual" then return firstN(fps, MAX_COVERS) end
    if sort == "random" then return randomPick(key, tag, fps, toSet(fps), #fps) end
    local r = libraryFiles()
    local meta = NEEDS_META[sort] and libraryMeta(r, cached_only)
    if NEEDS_META[sort] and not meta then return nil end
    local sorted = {}
    for i, fp in ipairs(fps) do sorted[i] = fp end
    table.sort(sorted, comparator(sort, r, meta, sort == "opened" and openedTimes() or nil))
    return firstN(sorted, MAX_COVERS)
end

-- ---------------------------------------------------------------------------
-- Kinds: one resolver per src
-- ---------------------------------------------------------------------------

local R = {}

function R.all(slot, ctx, _used, key, cached_only)
    local r = libraryFiles()
    local count = visibleCount(r, slot)
    local paths = libraryCovers(r, StackSources.sortOf(slot), slot, ctx, key, count, cached_only)
    if not paths then return nil end
    return shown(_("My Books"), countLabel(count), paths, count, navigate("home"))
end

function R.coll(slot, ctx, used, key, cached_only)
    if not slot.coll then return unconfigured() end
    if not collections()[slot.coll] then return missing(slot.coll) end
    used["coll:" .. slot.coll] = true
    local fps = visible(collectionFiles(slot.coll, ctx), slot, ctx)
    local paths = collectionCovers(fps, StackSources.sortOf(slot), key, "coll:" .. slot.coll, cached_only)
    if not paths then return nil end
    return shown(slot.coll, _("COLLECTION"), paths, #fps, openCollection(slot.coll))
end

-- The collection is a random pick; its covers follow the slot's sort, and a
-- random sort keeps the books drawn with the collection.
function R.random_coll(slot, ctx, used, key, cached_only)
    local pick = _picks[key]
    local fps
    if pick and pick.coll then
        local current = visible(collectionFiles(pick.coll, ctx), slot, ctx)
        if collections()[pick.coll] and #current > 0 then
            fps = current
            if not allIn(pick.paths, toSet(current)) or #pick.paths < math.min(MAX_COVERS, #current) then
                pick.paths = sample(current, MAX_COVERS)
            end
        end
    end
    if not fps then
        local pool = collectionPool(slot, ctx)
        if #pool == 0 then return moreBooks(slot, ctx, key) end
        local name = pickAvoiding(pool, used, function(n) return "coll:" .. n end)
        fps = visible(collectionFiles(name, ctx), slot, ctx)
        pick = { coll = name, paths = sample(fps, MAX_COVERS) }
        _picks[key] = pick
    end
    used["coll:" .. pick.coll] = true
    local sort, paths = StackSources.sortOf(slot), pick.paths
    if sort ~= "random" then
        paths = collectionCovers(fps, sort, key, "coll:" .. pick.coll, cached_only)
        if not paths then return nil end
    end
    return shown(pick.coll, _("COLLECTION"), paths, #fps, openCollection(pick.coll))
end

function R.tbr(slot, ctx, used, key, cached_only)
    used["coll:" .. tbrName()] = true
    local fps = visible(Sources().get("tbr").getFileList(ctx, {}), slot, ctx)
    local paths = collectionCovers(fps, StackSources.sortOf(slot), key, "tbr", cached_only)
    if not paths then return nil end
    return shown(_("To Be Read"), countLabel(#fps), paths, #fps, openCollection(tbrName()))
end

function StackSources.readAgo(seconds)
    if not seconds then return nil end
    local floor = math.floor
    local days = floor(seconds / 86400)
    if seconds < 60 then return _("READ JUST NOW") end
    if seconds < 3600 then
        local n = floor(seconds / 60)
        return string.format(N_("READ %d MINUTE AGO", "READ %d MINUTES AGO", n), n)
    end
    if days < 1 then
        local n = floor(seconds / 3600)
        return string.format(N_("READ %d HOUR AGO", "READ %d HOURS AGO", n), n)
    end
    if days < 7 then
        return string.format(N_("READ %d DAY AGO", "READ %d DAYS AGO", days), days)
    end
    if days < 35 then
        local n = floor(days / 7)
        return string.format(N_("READ %d WEEK AGO", "READ %d WEEKS AGO", n), n)
    end
    if days < 360 then
        local n = floor(days / 30)
        return string.format(N_("READ %d MONTH AGO", "READ %d MONTHS AGO", n), n)
    end
    local n = math.max(1, floor(days / 365))
    return string.format(N_("READ %d YEAR AGO", "READ %d YEARS AGO", n), n)
end

-- The subtitle says how long ago the front book was last read.
function R.recent(slot, ctx)
    local fps = {}
    for _i, fp in ipairs(Sources().get("recent").getFileList(ctx)) do
        if fp ~= ctx.current_fp then fps[#fps + 1] = fp end
    end
    local desc = describe(_("Recent"), nil, visible(fps, slot, ctx), navigate("history"))
    local read_at = desc.paths[1] and openedTimes()[desc.paths[1]]
    desc.subtitle = read_at and StackSources.readAgo(os.time() - read_at)
    return desc
end

function StackSources.resolve(slot, ctx, used, key, cached_only)
    local resolver = slot and slot.src and R[slot.src]
    if not resolver then return unconfigured() end
    return resolver(slot, ctx or {}, used or {}, key, cached_only)
end

-- ---------------------------------------------------------------------------
-- Kinds offered by the picker
-- ---------------------------------------------------------------------------

StackSources.KINDS = {
    { id = "all",          label = function() return _("All books") end,
      sorts = LIBRARY_SORTS, sort = "opened" },
    { id = "random_coll",  label = function() return _("Random collection") end,
      sorts = LIBRARY_SORTS, sort = "random" },
    { id = "coll",         label = function() return _("Specific collection") end,
      sorts = COLLECTION_SORTS, sort = "manual" },
    { id = "recent",       label = function() return _("Recent") end },
    { id = "tbr",          label = function() return _("To Be Read") end,
      sorts = COLLECTION_SORTS, sort = "manual" },
}

local function kindOf(src)
    for _i, kind in ipairs(StackSources.KINDS) do
        if kind.id == src then return kind end
    end
end

function StackSources.labelOf(src)
    local kind = kindOf(src)
    return kind and kind.label() or ""
end

function StackSources.sortsOf(src)
    local kind, out = kindOf(src), {}
    for _i, id in ipairs(kind and kind.sorts or {}) do
        for _j, sort in ipairs(StackSources.SORTS) do
            if sort.id == id then out[#out + 1] = sort end
        end
    end
    return out
end

function StackSources.sortOf(slot)
    local kind = kindOf(slot.src)
    if not (kind and kind.sorts) then return nil end
    return require("infra/sui_config").resolveChoice(slot.sort, kind.sorts, kind.sort)
end

function StackSources.sortLabelOf(id)
    for _i, sort in ipairs(StackSources.SORTS) do
        if sort.id == id then return sort.label() end
    end
    return ""
end

return StackSources
