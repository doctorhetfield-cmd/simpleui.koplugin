-- sui_folder_cover_plan.lua — Simple UI
-- What the cover of a library folder is made of: its style, how deep its books
-- are searched, the books it takes, and the wait for covers still being
-- extracted. The books are found by sui_cover_finder.lua.

local RenderImage = require("ui/renderimage")
local UIManager   = require("ui/uimanager")
local GroupCell   = require("engines/sui_group_cell")
local CE          = require("features/sui_cover_elements")
local lfs         = require("libs/libkoreader-lfs")
local CoverFinder = require("features/library/sui_cover_finder")
local Settings    = require("features/library/sui_foldercovers_settings")

local M = {}

-- Books a quad folder cover is made of.
M.QUAD_SLOTS = GroupCell.QUAD_SLOTS

-- Levels of subfolders a folder cover may be taken from, and the bound for
-- folders set to search every level.
local _MAX_COVER_DEPTH  = 3
local _DEEP_COVER_DEPTH = 10

-- Requests are gathered per menu pass and handed to the book info store
-- together, so a page of folders starts a single extraction job.
local function _queueCoverRequest(menu, BookInfoManager, path)
    local batch = menu._fc_cover_batch
    if not batch then
        batch = {}
        menu._fc_cover_batch = batch
        UIManager:nextTick(function()
            menu._fc_cover_batch = nil
            BookInfoManager:extractInBackground(batch)
        end)
    end
    batch[#batch + 1] = { filepath = path, cover_specs = menu.cover_specs }
end

local function _entryPaths(entries)
    local paths = {}
    for _, entry in ipairs(entries) do
        if entry.path then paths[#paths + 1] = entry.path end
    end
    return paths
end

-- Makes a folder cell wait for the covers of `requests` (see CoverFinder.plan):
-- the books not requested yet are queued for extraction, and the cell is
-- queued for the menu's periodic update pass, which calls its update() again.
function M.await(item, BookInfoManager, requests)
    local menu = item.menu
    if not (menu and menu.items_to_update) or #requests == 0 then return end

    local requested = item._fc_requested or {}
    item._fc_requested = requested
    for _, path in ipairs(requests) do
        if not requested[path] then
            requested[path] = true
            _queueCoverRequest(menu, BookInfoManager, path)
        end
    end

    if not item._fc_queued then
        item._fc_queued = true
        table.insert(menu.items_to_update, item)
    end
end

-- The series grouping module, which requires the folder covers when it loads
-- and is therefore resolved here at call time.
function M.seriesGrouping()
    local ok, SG = pcall(require, "features/library/sui_series_grouping")
    if ok then return SG end
    return nil
end

-- Virtual entries (series groups, author/series/tag leaves) carry their own
-- list of books; real folders are read from disk.
function M.isRealFolder(entry)
    return not (entry.is_series_group or entry.is_virtual_meta_leaf)
end

-- Whether a folder whose cover plan found no book shows the "Empty folder"
-- placeholder: a real folder, or a virtual one that lists no book (an empty
-- collection), while subfolder covers are on.
function M.showsEmpty(entry, plan)
    return plan.seen == 0 and Settings.getSubfolderCover()
        and (M.isRealFolder(entry) or entry.virtual_leaf_count == 0)
end

-- Ordered book paths a virtual entry takes its cover from, or nil for a real
-- folder (`entry` may be nil for a bare path). The list is shared, read-only.
local function _virtualCoverPaths(entry, dir_path)
    if entry and entry.is_virtual_meta_leaf then return entry.cover_paths or {} end
    local SG = M.seriesGrouping()
    local is_group = entry and entry.is_series_group
        or (not entry and SG and SG.hasGroup(dir_path))
    if is_group then
        local items = (entry and entry.series_items) or (SG and SG.getGroupItems(dir_path))
        return items and _entryPaths(items) or {}
    end
end

-- Subfolder depth the cover of dir_path is searched in.
function M.coverDepth(dir_path)
    if dir_path and Settings.getDeepSearch(dir_path) then return _DEEP_COVER_DEPTH end
    return Settings.getRecursiveCover() and _MAX_COVER_DEPTH or 0
end

-- Cover plan of a folder cell: the books that make up the cover it shows
-- (`slots` of them), starting with `lead` when given. `known` (optional): see
-- CoverFinder.plan.
function M.forItem(item, BookInfoManager, slots, lead, known)
    local entry, menu = item.entry, item.menu
    local paths = _virtualCoverPaths(entry, entry.path)
    if paths then
        return CoverFinder.plan(CoverFinder.listCandidates(paths, lead),
            slots, BookInfoManager, menu.cover_specs, known)
    end
    return CoverFinder.planDir(menu, entry.path, slots, M.coverDepth(entry.path),
        BookInfoManager, lead, known)
end

-- Whether each `.cover.*` file could be decoded: [file] = { stamp, ok }.
local _decoded = {}

local function decodes(file)
    local attr  = lfs.attributes(file)
    local stamp = attr and attr.modification .. "\0" .. attr.size
    local known = _decoded[file]
    if not (known and known.stamp == stamp) then
        local ok, bb = pcall(RenderImage.renderImageFile, RenderImage, file, false)
        known = { stamp = stamp, ok = ok and bb ~= nil }
        if known.ok then bb:free() end
        _decoded[file] = known
    end
    return known.ok
end

-- The static `.cover.*` image of a real folder as { file, cache }, or nil when
-- there is none or it cannot be decoded; `cache` false when the image must
-- skip KOReader's image cache.
function M.dotCover(dir_path)
    local file = CoverFinder.findDotCover(dir_path)
    if not (file and decodes(file)) then return nil end
    return { file = file, cache = CoverFinder.dotCoverCacheable(dir_path) }
end

-- True for the entry of a folder row (not a book nor the go-up row).
function M.isFolderRow(entry)
    return entry and not (entry.is_file or entry.file or entry.is_go_up) or false
end

-- Name of an item without the trailing slash of a folder.
function M.folderName(item)
    return ((item.text or ""):gsub("/$", ""))
end

-- Resolve the effective folder style for dir_path.
-- "auto" counts books and returns "quad" (>=4) or "single" (<4).
-- The optional `entry` is used to identify virtual folder types.
function M.resolveStyle(menu, dir_path, entry)
    local style = CE.getFolderType()
    if style ~= "auto" then return style end
    if not menu or not dir_path then return "single" end

    local book_count
    local paths = entry and _virtualCoverPaths(entry, dir_path)
    if entry and entry.is_virtual_meta_leaf then
        book_count = entry.virtual_leaf_count or #paths
    elseif paths then
        book_count = #paths
    else
        book_count = CoverFinder.countBooks(
            menu, dir_path, M.coverDepth(dir_path), M.QUAD_SLOTS)
    end
    return GroupCell.resolveStyle(style, book_count)
end

-- Lists the folders behind the folder cells of the chooser's current page, so
-- that their covers are later planned from cached listings.
function M.warmFolderListings(fc)
    local items, perpage = fc.item_table, fc.perpage
    if not (Settings.isEnabled() and items and perpage) then return end
    local first = ((fc.page or 1) - 1) * perpage + 1
    for i = first, math.min(first + perpage - 1, #items) do
        local entry = items[i]
        if entry.path and M.isRealFolder(entry)
                and not (entry.is_file or entry.file or entry.is_go_up) then
            M.resolveStyle(fc, entry.path, entry)
            CoverFinder.getDirSummary(fc, entry.path)
        end
    end
end

return M
