-- sui_foldercovers.lua — Simple UI
-- Folder cover art and book cover overlays for the CoverBrowser mosaic/list views.

-- ---------------------------------------------------------------------------
-- 1. Requires
-- ---------------------------------------------------------------------------

local _           = require("infra/sui_i18n").translate
local lfs         = require("libs/libkoreader-lfs")
local logger      = require("logger")
local SUISettings = require("infra/sui_store")
local SUIStyle    = require("features/sui_style")
local Config      = require("infra/sui_config")

-- Cached at module level so require() hits the cache on every cell render.
local BD              = require("ui/bidi")
local Blitbuffer      = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local FileChooser     = require("ui/widget/filechooser")
local FrameContainer  = require("ui/widget/container/framecontainer")
local Geom            = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local ImageWidget     = require("ui/widget/imagewidget")
local LeftContainer   = require("ui/widget/container/leftcontainer")
local OverlapGroup    = require("ui/widget/overlapgroup")
local Screen          = require("device").screen
local Size            = require("ui/size")
local UIManager       = require("ui/uimanager")

local CoverFinder    = require("features/library/sui_cover_finder")
local BookRows       = require("features/library/sui_book_rows")
local util           = require("util")
local filemanagerutil = require("apps/filemanager/filemanagerutil")
local TabViews       = require("features/library/sui_tab_views")
local HookState      = require("infra/sui_hook_state")
local FolderFan      = require("features/library/sui_folder_fan")
local ListRows       = require("features/library/sui_list_rows")
local Finished       = require("features/library/sui_finished_books")
local CoverWidgets   = require("features/library/sui_cover_widgets")
local CoverShadow    = require("engines/sui_cover_shadow")
local CE             = require("features/sui_cover_elements")
local GroupCell      = require("engines/sui_group_cell")
local RasterCache    = require("infra/sui_raster_cache")
local FanCards       = require("features/library/sui_fan_cards")
local Text           = require("infra/sui_text")
local CoverOverrides = require("features/library/sui_cover_overrides")
local GroupActions   = require("features/library/sui_group_actions")
local Backdrop       = require("infra/sui_backdrop")
local SUIWallpaper   = require("features/sui_wallpaper")

-- ---------------------------------------------------------------------------
-- 2. Settings keys
-- ---------------------------------------------------------------------------

local SK = {
    enabled           = "simpleui_fc_enabled",
    hide_underline    = "simpleui_fc_hide_underline",
    cover_mode        = "simpleui_fc_cover_mode",
    series_grouping   = "simpleui_fc_series_grouping",
    subfolder_cover   = "simpleui_fc_subfolder_cover",
    recursive_cover   = "simpleui_fc_recursive_cover",
    deep_folders      = "simpleui_fc_deep_folders",
    captions_show     = "simpleui_fc_captions_show",
    captions_content  = "simpleui_fc_captions_content",
    legacy_title_strip  = "simpleui_fc_show_title_strip",
    legacy_author_strip = "simpleui_fc_show_author_strip",
    fade_amount       = "simpleui_fc_fade_amount",
    hint_opened       = "simpleui_fc_hint_opened",
    list_progress_bar   = "simpleui_lib_list_progress_bar",
    list_tags           = "simpleui_lib_list_tags",
    list_file_size      = "simpleui_lib_list_file_size",
    list_progress_style = "simpleui_lib_list_progress_style",
}

-- ---------------------------------------------------------------------------
-- 3. Settings API
-- ---------------------------------------------------------------------------

local M = {}

local function _getFlag(key)    return SUISettings:readSetting(key) ~= false end
local function _setFlag(key, v) SUISettings:saveSetting(key, v)              end

-- Looks of the cover strip surface, with and without a wallpaper behind it.
-- Opacity applies over a wallpaper only; tone and frame always apply. Rebuilt
-- only when a setting changes, so they are shared and must not be modified.
local _stripLookOverWallpaper = SUISettings.memoize(function()
    return Backdrop.resolve(SUIWallpaper.COVER_STRIP, Backdrop.readStrength(SUIWallpaper.COVER_STRIP))
end)
local _stripLookSolid = SUISettings.memoize(function()
    return Backdrop.resolve(SUIWallpaper.COVER_STRIP, Backdrop.STRENGTH_MAX)
end)

-- Filename "p(<n>)" token → page count fallback. Now lives in
-- sui_module_books_shared.lua (SH.pageCountFromFilename) so
-- engines/sui_book_grid.lua's badges can share the exact same logic instead
-- of a second copy. Lazy require to avoid a hard dependency at file scope
-- (this file is loaded very early, before modules/ is guaranteed ready).
local function _pageCountFromFilename(filepath)
    local ok, SH = pcall(require, "modules/sui_module_books_shared")
    if ok and SH and SH.pageCountFromFilename then
        return SH.pageCountFromFilename(filepath)
    end
    if type(filepath) ~= "string" then return nil end
    local base = filepath:match("([^/]+)$") or filepath
    local n = base:match("[Pp]%((%d+)%)")
    return n and tonumber(n) or nil
end

-- Badge settings every book cell reads, read again only after a setting changes.
M.badgeSettings = SUISettings.memoize(function()
    return {
        progress_mode = CE.progressMode(),
        show_pages    = CE.isShown("pages"),
        show_series   = CE.isShown("series"),
        new_mode      = CE.isShown("new") and CE.getVariant("new") or nil,
        scale         = CE.getScale(),
        color_pages    = CE.getColor("pages"),
        color_series   = CE.getColor("series"),
        color_progress = CE.getColor("progress"),
        color_new      = CE.getColor("new"),
    }
end)

function M.isEnabled()   return SUISettings:isTrue(SK.enabled)  end
function M.setEnabled(v) SUISettings:saveSetting(SK.enabled, v) end

-- Dogear on the list rows of opened books in the library; off by default.
function M.getHintOpened()  return SUISettings:isTrue(SK.hint_opened) end
function M.setHintOpened(v) SUISettings:saveSetting(SK.hint_opened, v) end

function M.getHideUnderline()  return _getFlag(SK.hide_underline) end
function M.setHideUnderline(v) _setFlag(SK.hide_underline, v)     end

-- "default" = scale-to-fit; "2_3" = force 2:3 aspect ratio.
function M.getCoverMode()  return SUISettings:readSetting(SK.cover_mode) or "default" end
function M.setCoverMode(v) SUISettings:saveSetting(SK.cover_mode, v)                  end

-- Virtual series folders in the mosaic, enabled per browse mode (see
-- sui_library_browse.MODES): "normal" is the filesystem view.
local function _seriesGroupingKey(mode) return SK.series_grouping .. "_" .. mode end
function M.getSeriesGrouping(mode)    return SUISettings:isTrue(_seriesGroupingKey(mode)) end
function M.setSeriesGrouping(mode, v) _setFlag(_seriesGroupingKey(mode), v)               end

-- Placeholder cover for folders with no direct ebooks.
function M.getSubfolderCover()  return SUISettings:isTrue(SK.subfolder_cover) end
function M.setSubfolderCover(v) _setFlag(SK.subfolder_cover, v)               end

-- Scan up to 3 subfolder levels for a cached cover.
function M.getRecursiveCover()  return SUISettings:isTrue(SK.recursive_cover) end
function M.setRecursiveCover(v) _setFlag(SK.recursive_cover, v)               end

-- Folders that search every subfolder level for a cover: { [dir_path] = true },
-- loaded lazily, mutated in place, saved on every write.
local _deep_folders
local function _deepFolders()
    if not _deep_folders then
        _deep_folders = SUISettings:readSetting(SK.deep_folders) or {}
    end
    return _deep_folders
end
function M.getDeepSearch(dir_path) return _deepFolders()[dir_path] == true end
function M.setDeepSearch(dir_path, on)
    _deepFolders()[dir_path] = on and true or nil
    SUISettings:saveSetting(SK.deep_folders, _deep_folders)
end

-- Moves the deep-search flags of `path` and its subfolders to `new_path`, or
-- drops them when `new_path` is nil (folder deleted).
local function _moveDeepSearch(path, new_path)
    local folders, moved = _deepFolders(), {}
    local prefix = path .. "/"
    for dir in pairs(folders) do
        if dir == path or dir:sub(1, #prefix) == prefix then moved[#moved + 1] = dir end
    end
    if #moved == 0 then return end
    for _, dir in ipairs(moved) do
        folders[dir] = nil
        if new_path then folders[new_path .. dir:sub(#path + 1)] = true end
    end
    SUISettings:saveSetting(SK.deep_folders, folders)
end

-- Library captions: the title (and author) strip below mosaic covers.
-- "title_author" is the default content. A restart applies a change, since
-- the strip patches the mosaic item at install.
local CAPTIONS_CONTENT = { "title", "title_author" }
function M.getCaptionsShow()    return SUISettings:isTrue(SK.captions_show) end
function M.setCaptionsShow(v)   SUISettings:saveSetting(SK.captions_show, v) end
function M.getCaptionsContent()
    return Config.readChoice(SK.captions_content, CAPTIONS_CONTENT, "title_author")
end
function M.setCaptionsContent(v) SUISettings:saveSetting(SK.captions_content, v) end

-- Moves the two strip flags of earlier versions to the captions keys.
function M.migrateLegacyCaptions()
    local title, author = SUISettings:get(SK.legacy_title_strip), SUISettings:get(SK.legacy_author_strip)
    if title ~= nil or author ~= nil then
        local shown = title == true or author == true
        if SUISettings:get(SK.captions_show) == nil then SUISettings:setNoFlush(SK.captions_show, shown) end
        if shown and SUISettings:get(SK.captions_content) == nil then
            SUISettings:setNoFlush(SK.captions_content, author == true and "title_author" or "title")
        end
    end
    SUISettings:delNoFlush(SK.legacy_title_strip)
    SUISettings:delNoFlush(SK.legacy_author_strip)
    logger.info("simpleui: migration v13 — library captions settings moved to the captions keys")
end

-- Fade intensity of finished book covers in mosaic view (the "fade" mode of
-- sui_finished_books.lua): integer percentage 10–90, default 50.
-- Stored and exposed as an integer % so the spin dialog needs no unit conversion.
local _FADE_AMOUNT_MIN = 10
local _FADE_AMOUNT_MAX = 90
local _FADE_AMOUNT_DEF = 50
local _FADE_AMOUNT_STEP = 5
M.FADE_AMOUNT_MIN  = _FADE_AMOUNT_MIN
M.FADE_AMOUNT_MAX  = _FADE_AMOUNT_MAX
M.FADE_AMOUNT_DEF  = _FADE_AMOUNT_DEF
M.FADE_AMOUNT_STEP = _FADE_AMOUNT_STEP

function M.getFadeAmountPct()
    local v = SUISettings:readSetting(SK.fade_amount)
    return (v and tonumber(v)) or _FADE_AMOUNT_DEF
end
function M.setFadeAmountPct(v)
    v = math.max(_FADE_AMOUNT_MIN, math.min(_FADE_AMOUNT_MAX, math.floor(tonumber(v) or _FADE_AMOUNT_DEF)))
    SUISettings:saveSetting(SK.fade_amount, v)
end
-- lightenRect expects a 0.0–1.0 float.
function M.getFadeAmount() return M.getFadeAmountPct() / 100 end

-- Progress bar of the list rows: off by default, drawn as the Style menu's
-- bar ("style") or as dots.
M.LIST_PROGRESS_STYLES = { "style", "dots" }
function M.getListProgressBar() return SUISettings:nilOrTrue(SK.list_progress_bar) end
function M.setListProgressBar(on) SUISettings:saveSetting(SK.list_progress_bar, on and true or false) end
function M.getListTags() return SUISettings:nilOrTrue(SK.list_tags) end
function M.setListTags(on) SUISettings:saveSetting(SK.list_tags, on and true or false) end
-- File info of the list rows shows the file size whatever the sort order
-- (on by default); off, the sort order picks the detail shown.
function M.getListFileSize() return SUISettings:nilOrTrue(SK.list_file_size) end
function M.setListFileSize(on) SUISettings:saveSetting(SK.list_file_size, on and true or false) end
-- File size of a list row, with the file browser's collection mark.
function M.listFileSizeText(entry, path)
    local attr = entry and entry.attr
    local text = util.getFriendlySize((attr and attr.size) or lfs.attributes(path, "size") or 0)
    if require("readcollection"):isFileInCollections(path) then text = "\u{2606} " .. text end
    return text
end
function M.getListProgressStyle()
    return Config.readChoice(SK.list_progress_style, M.LIST_PROGRESS_STYLES, "style")
end
function M.setListProgressStyle(style)
    SUISettings:saveSetting(SK.list_progress_style,
        Config.resolveChoice(style, M.LIST_PROGRESS_STYLES, "style"))
end

-- ---------------------------------------------------------------------------
-- 4. Constants
-- ---------------------------------------------------------------------------

-- Base sizes computed once from device DPI at startup.
local _BASE_COVER_H = math.floor(Screen:scaleBySize(96))
local _BASE_NB_SIZE = Screen:scaleBySize(10)
local _BASE_NB_FS   = SUIStyle.FS_DETAIL  -- 15: folder-count number badge overlay

local _LATERAL_PAD        = Screen:scaleBySize(10)
local _BADGE_MARGIN_BASE  = Screen:scaleBySize(8)
local _BADGE_MARGIN_R_BASE = Screen:scaleBySize(4)

-- Same ratio KOReader's stock listmenu.lua uses to convert a "nominal"
-- (64px-reference) font size into an actual scaled size. Keeping this
-- identical means folder names in the list-with-covers view end up the
-- same size as book titles, matching stock behaviour.
local _lmFontSize = ListRows.fontSize

-- Set by M.install() to the strip height for this session; 0 when both
-- title and author strips are disabled.  Read by _computeCellGeometry.
local _module_strip_h = 0

-- Badge geometry. _BADGE_FONT_SZ drives the folder-count circle badge.
-- Text badges (pages, series, "New") derive geometry from eff_size instead.
local _BADGE_FONT_SZ     = Screen:scaleBySize(5)
local _BADGE_TOP_INSET   = Screen:scaleBySize(0)
local _BADGE_RIGHT_INSET = Screen:scaleBySize(8)
local _BADGE_BAR_H       = Screen:scaleBySize(8)
local _BADGE_BAR_GAP     = Screen:scaleBySize(4)

-- Plugin directory and optional custom icon path.
-- (Depth-independent — see infra/sui_paths.lua for why this can't be the
-- old inline "chop the last two path components" regex.)
local _PLUGIN_DIR  = require("infra/sui_paths").getPluginDir()
local _ICON_PATH   = _PLUGIN_DIR .. "icons/custom.svg"
local _ICON_EXISTS = lfs.attributes(_ICON_PATH, "mode") == "file"

-- ---------------------------------------------------------------------------
-- 5. Caches
-- ---------------------------------------------------------------------------

-- The label metrics cache, the .cover.* file cache and the folder listing
-- caches live in sui_cover_widgets.lua and sui_cover_finder.lua — pure
-- lookup caches with no settings/monkeypatch dependency, so they live with
-- the code that populates them.

-- Single-entry item-table cache for FileChooser:genItemTableFromPath.
-- Encodes path + mtime + collate settings in the key so stale entries are
-- evicted automatically when anything that affects the list changes.
-- Disabled for access-time collate (directory mtime never reflects reads).
local _itc = nil

local ITEM_CACHE_STATE = "_simpleui_fc_item_cache"
local STRIP_STATE      = "_simpleui_fc_strip"
local MOSAIC_STATE     = "_simpleui_fc_mosaic"
local LIST_STATE       = "_simpleui_fc_list"

-- Item class functions the install replaces or adds.
local MOSAIC_KEYS = {
    "init", "update", "paintTo", "onFocus", "free",
    "_setFolderCover", "_applyCoverPlan", "_setPlaceholderCover",
}
local LIST_KEYS = {
    "update", "paintTo", "onFocus",
    "_setListFolderText", "_setListBookRow", "_setListFolderCover", "_setListFolderFan",
}

local function _itc_invalidate() _itc = nil end

local function _itc_key(path, fc)
    local mtime = lfs.attributes(path, "modification") or 0
    return path .. "\0" .. mtime .. "\0"
        .. CoverFinder.listingSignature(fc) .. "\0"
        .. CoverFinder.statusFilterSignature(fc)
end

local function _installItemCache()
    local state = HookState.acquire(FileChooser, ITEM_CACHE_STATE)
    if not state then return end

    -- Invalidate when a book's status/props change so sort position stays correct.
    local ok_bl, BookList = pcall(require, "ui/widget/booklist")
    if ok_bl and BookList and BookList.setBookInfoCacheProperty then
        local orig_setBookInfoCacheProperty = BookList.setBookInfoCacheProperty
        HookState.add(state, BookList, "setBookInfoCacheProperty", function(file, prop_name, prop_value)
            _itc_invalidate()
            CoverFinder.clearListings()
            return orig_setBookInfoCacheProperty(file, prop_name, prop_value)
        end)
    end

    -- Deep-search flags follow folders renamed, moved or deleted in the file
    -- manager, which reports those through the collections' path updates.
    local ok_rc, ReadCollection = pcall(require, "readcollection")
    if ok_rc and ReadCollection then
        local orig_update = ReadCollection.updateItemsByPath
        HookState.add(state, ReadCollection, "updateItemsByPath", function(rc, path, new_path)
            _moveDeepSearch(path, new_path)
            return orig_update(rc, path, new_path)
        end)
        local orig_remove = ReadCollection.removeItemsByPath
        HookState.add(state, ReadCollection, "removeItemsByPath", function(rc, path)
            _moveDeepSearch(path, nil)
            return orig_remove(rc, path)
        end)
    end

    -- Folder rows of the library take their count from the cover finder, once drawn.
    local orig_getMenuItemMandatory = FileChooser.getMenuItemMandatory
    HookState.add(state, FileChooser, "getMenuItemMandatory", function(fc, item, collate)
        if collate or fc.name ~= "filemanager" then
            return orig_getMenuItemMandatory(fc, item, collate)
        end
        return CoverFinder.deferFolderMandatory(fc, item)
    end)

    local _orig_genItemTableFromPath = FileChooser.genItemTableFromPath

    HookState.add(state, FileChooser, "genItemTableFromPath", function(fc, path)
        -- Bypass for non-FM instances and for _dummy=true cover-collection calls.
        if fc._dummy or fc.name ~= "filemanager" then
            return _orig_genItemTableFromPath(fc, path)
        end
        CoverFinder.newListing()
        -- access-time collate: mtime never changes on read — disable the cache.
        if (G_reader_settings:readSetting("collate") or "strcoll") == "access" then
            _itc = nil
            return _orig_genItemTableFromPath(fc, path)
        end
        local key = _itc_key(path, fc)
        if _itc and _itc.key == key then return _itc.t, _itc.readable end
        -- Second value is the folder readability flag the caller uses to warn.
        local result, readable = _orig_genItemTableFromPath(fc, path)
        -- Don't cache virtual series views: their synthetic path has no reliable mtime.
        if not (result and result._sg_is_series_view) then
            _itc = { key = key, t = result, readable = readable }
        else
            _itc = nil
        end
        return result, readable
    end)
end

local function _uninstallItemCache()
    HookState.release(FileChooser, ITEM_CACHE_STATE)
    _itc = nil
end

function M.invalidateCache()
    _itc = nil
    RasterCache.clear()
    CoverWidgets.clearBadgeCache()
    FanCards.clear()
end

-- Public wrapper for the FileChooser item-table cache invalidation.
-- Used by sui_series_grouping.lua's refreshPath override (that cache
-- benefits any FM view, not just folder covers, so it stays here rather
-- than moving into the series-grouping module).
function M.invalidateItemTableCache()
    _itc_invalidate()
end

-- ---------------------------------------------------------------------------
-- 6. Cover discovery — moved to features/library/sui_cover_finder.lua
-- ---------------------------------------------------------------------------
-- Dot-cover lookup, folder listings and the cover plan (which books make up
-- the cover a cell shows) live in CoverFinder.

-- ---------------------------------------------------------------------------
-- 7. Folder logic — overrides, style resolution, pickers, file-dialog button
-- ---------------------------------------------------------------------------

-- Cover overrides now live in features/library/sui_cover_overrides.lua —
-- shared with sui_series_grouping.lua and sui_library_browse.lua instead of
-- three separate copies. CoverOverrides.get/set/clear/invalidateGridItem
-- replace _getCoverOverrides/_saveCoverOverride/_clearCoverOverride/
-- _invalidateFolderItem below.

-- Books a quad folder cover is made of.
local _QUAD_SLOTS = GroupCell.QUAD_SLOTS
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
local function _awaitCovers(item, BookInfoManager, requests)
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

-- Lazy reference to sui_series_grouping.lua: that module requires THIS one
-- at its own top level (for isEnabled/getSeriesGrouping/resolveStyle/
-- invalidateItemTableCache), so this file must not require it back at the
-- top level too — that would be a load-order-dependent circular require.
-- A pcall(require, ...) inside the function that needs it is resolved once
-- both modules have finished loading (by the time install() actually runs).
local function _seriesGrouping()
    local ok, SG = pcall(require, "features/library/sui_series_grouping")
    if ok then return SG end
    return nil
end

-- Virtual entries (series groups, author/series/tag leaves) carry their own
-- list of books; real folders are read from disk.
local function _isRealFolder(entry)
    return not (entry.is_series_group or entry.is_virtual_meta_leaf)
end

-- Whether a folder whose cover plan found no book shows the "Empty folder"
-- placeholder: a real folder, or a virtual one that lists no book (an empty
-- collection), while subfolder covers are on.
local function _showsEmpty(entry, plan)
    return plan.seen == 0 and M.getSubfolderCover()
        and (_isRealFolder(entry) or entry.virtual_leaf_count == 0)
end

-- Ordered book paths a virtual entry takes its cover from, or nil for a real
-- folder (`entry` may be nil for a bare path). The list is shared, read-only.
local function _virtualCoverPaths(entry, dir_path)
    if entry and entry.is_virtual_meta_leaf then return entry.cover_paths or {} end
    local SG = _seriesGrouping()
    local is_group = entry and entry.is_series_group
        or (not entry and SG and SG.hasGroup(dir_path))
    if is_group then
        local items = (entry and entry.series_items) or (SG and SG.getGroupItems(dir_path))
        return items and _entryPaths(items) or {}
    end
end

-- Subfolder depth the cover of dir_path is searched in.
local function _coverDepth(dir_path)
    if dir_path and M.getDeepSearch(dir_path) then return _DEEP_COVER_DEPTH end
    return M.getRecursiveCover() and _MAX_COVER_DEPTH or 0
end

-- Cover plan of a folder cell: the books that make up the cover it shows
-- (`slots` of them), starting with `lead` when given. `known` (optional): see
-- CoverFinder.plan.
local function _planFolderCover(item, BookInfoManager, slots, depth, lead, known)
    local entry, menu = item.entry, item.menu
    local paths = _virtualCoverPaths(entry, entry.path)
    if paths then
        return CoverFinder.plan(CoverFinder.listCandidates(paths, lead),
            slots, BookInfoManager, menu.cover_specs, known)
    end
    return CoverFinder.planDir(menu, entry.path, slots, depth, BookInfoManager, lead, known)
end

-- Cards of a folder fan from its cover plan: the cached card of a book the
-- plan knew as cached, else its cover to fit and cache under `cardKey(path)`.
-- Nil when a known card is no longer cached.
local function _fanCards(plan, cardKey)
    local cards = {}
    for _i, c in ipairs(plan.covers) do
        local key = cardKey(c.path)
        if c.known then
            local image = FanCards.widget(key)
            if not image then
                for _j, card in ipairs(cards) do
                    if card.image then card.image:free() end
                end
                return nil
            end
            cards[#cards + 1] = { image = image }
        else
            cards[#cards + 1] = { bb = c.data, w = c.w, h = c.h, shared = true, key = key }
        end
    end
    return cards
end

-- The static `.cover.*` image of a real folder as { file, w, h, cache }, or
-- nil; `cache` false when the image must skip KOReader's image cache.
local function _dotCoverImage(dir_path)
    local cover_file = CoverFinder.findDotCover(dir_path)
    if not cover_file then return nil end
    local ok, w, h = pcall(function()
        local tmp = ImageWidget:new{ file = cover_file, scale_factor = 1,
            file_do_cache = CoverFinder.dotCoverCacheable(dir_path) }
        tmp:_render()
        local ow = tmp:getOriginalWidth()
        local oh = tmp:getOriginalHeight()
        tmp:free()
        return ow, oh
    end)
    if ok and w and h then
        return { file = cover_file, w = w, h = h,
                 cache = CoverFinder.dotCoverCacheable(dir_path) }
    end
end

-- The static `.cover.*` image of a real folder as a cover record
-- { cover_bb, cover_w, cover_h, ... } owned by the caller, or nil.
local function _dotCoverInfo(dir_path)
    local cover_file = CoverFinder.findDotCover(dir_path)
    if not cover_file then return nil end
    local ok, img = pcall(function()
        local iw = ImageWidget:new{ file = cover_file, scale_factor = 1,
            file_do_cache = CoverFinder.dotCoverCacheable(dir_path) }
        iw:_render()
        local bb = iw._bb and iw._bb:copy()
        local ow = iw:getOriginalWidth()
        local oh = iw:getOriginalHeight()
        iw:free()
        return { cover_bb = bb, cover_w = ow, cover_h = oh,
                 has_cover = true, cover_fetched = true }
    end)
    if ok and img and img.cover_bb then return img end
end

-- Resolve the effective folder style for dir_path.
-- "auto" counts books and returns "quad" (>=4) or "single" (<4).
-- The optional `entry` is used to identify virtual folder types.
local function _resolveStyle(menu, dir_path, entry)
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
            menu, dir_path, _coverDepth(dir_path), _QUAD_SLOTS)
    end
    return GroupCell.resolveStyle(style, book_count)
end

-- Public wrapper used by other modules (sui_library_browse, sui_series_grouping).
function M.resolveStyle(fc, dir_path, entry) return _resolveStyle(fc, dir_path, entry) end

-- Lists the folders behind the folder cells of the chooser's current page, so
-- that their covers are later planned from cached listings.
function M.warmFolderListings(fc)
    local items, perpage = fc.item_table, fc.perpage
    if not (M.isEnabled() and items and perpage) then return end
    local first = ((fc.page or 1) - 1) * perpage + 1
    for i = first, math.min(first + perpage - 1, #items) do
        local entry = items[i]
        if entry.path and _isRealFolder(entry)
                and not (entry.is_file or entry.file or entry.is_go_up) then
            _resolveStyle(fc, entry.path, entry)
            CoverFinder.getDirSummary(fc, entry.path)
        end
    end
end

-- Collect up to _COLLECT_MAX books from dir_path for the cover picker dialog.
local _COLLECT_MAX = 50
local function _collectBooks(menu, dir_path, depth, max_depth, out)
    if #out >= _COLLECT_MAX then return end
    local entries = CoverFinder.entriesWithNoFilter(menu, dir_path)
    if not entries then return end
    for _, entry in ipairs(entries) do
        if entry.is_file or entry.file then
            out[#out + 1] = entry
            if #out >= _COLLECT_MAX then return end
        elseif depth < max_depth then
            _collectBooks(menu, entry.path, depth + 1, max_depth, out)
            if #out >= _COLLECT_MAX then return end
        end
    end
end

-- _createCollectionFromSeriesGroup and _openSeriesGroupCoverPicker are gone —
-- superseded by SeriesGrouping.createCollection / .openCoverPicker, which
-- do the same thing via the shared sui_group_actions.lua dialog instead of
-- a second copy of it.

-- Cover picker for real filesystem folders; a page of `parent` when given.
local function _openFolderCoverPicker(dir_path, menu, BookInfoManager, parent)
    local books     = {}
    _collectBooks(menu, dir_path, 0, _coverDepth(dir_path), books)

    local items = {}
    for _, entry in ipairs(books) do
        local fp    = entry.path
        local bi    = BookInfoManager:getBookInfo(fp, false)
        local title = (bi and bi.title and bi.title ~= "")
            and bi.title
            or (fp:match("([^/]+)%.[^%.]+$") or fp)
        local rel       = fp:sub(#dir_path + 2)
        local subfolder = rel:match("^(.+)/[^/]+$")
        items[#items + 1] = {
            path  = fp,
            title = subfolder and (title .. "  [" .. subfolder .. "]") or title,
        }
    end

    GroupActions.openCoverPicker{
        title         = _("Folder cover"),
        override_key  = dir_path,
        items         = items,
        menu          = menu,
        empty_message = _("No books found in this folder."),
        parent        = parent,
    }
end

-- What sets a real folder's cover: a book of the folder (not in quad grid
-- cells, which show several books), an image file, and whether every
-- subfolder level is searched. `show_page(spec)` shows it as a page of the
-- open sheet and returns that sheet; without it the options get a sheet of
-- their own.
local function _showFolderCoverOptions(file, fc, BookInfoManager, show_page)
    local ActionSheet      = require("engines/sui_action_sheet")
    local FolderCoverImage = require("features/library/sui_folder_cover_image")
    local sheet

    local function changed()
        M.invalidateCache()
        CoverOverrides.invalidateGridItem(fc, file)
    end

    local function chooseImage()
        sheet:close()
        local AssetBrowser = require("engines/sui_asset_browser")
        UIManager:show(AssetBrowser:new{
            path       = file,
            extensions = FolderCoverImage.EXTENSIONS,
            title      = _("Choose cover image"),
            onConfirm  = function(path)
                if not FolderCoverImage.set(file, path) then
                    require("infra/sui_core").Notify.toast(
                        _("Could not copy the image to this folder."))
                    return
                end
                CoverOverrides.clear(file)
                changed()
            end,
        })
    end

    local function removeImage()
        sheet:close()
        require("features/dialogs/sui_dialogs").confirm{
            text        = _("Remove this folder's cover image?"),
            ok_text     = _("Remove"),
            ok_callback = function()
                FolderCoverImage.remove(file)
                changed()
            end,
        }
    end

    local function sections()
        local rows = {}
        if not (_resolveStyle(fc, file) == "quad" and fc.display_mode_type ~= "list") then
            rows[#rows + 1] = {
                text      = _("Choose a book"),
                chevron   = true,
                keep_open = true,
                callback  = function() _openFolderCoverPicker(file, fc, BookInfoManager, sheet) end,
            }
        end
        rows[#rows + 1] = { text = _("Choose cover image…"), callback = chooseImage }
        if CoverFinder.findDotCover(file) then
            rows[#rows + 1] = { text = _("Remove cover image"), callback = removeImage }
        end
        local deep = M.getDeepSearch(file)
        rows[#rows + 1] = {
            text      = _("Search all subfolders"),
            toggle    = deep,
            keep_open = true,
            callback  = function()
                M.setDeepSearch(file, not deep)
                changed()
                sheet:update{ sections = sections() }
            end,
        }
        return { ActionSheet.list(rows) }
    end

    local page = { title = _("Folder cover"), icon = "cover", sections = sections() }
    sheet = show_page and show_page(page)
    if not sheet then
        if fc.file_dialog then UIManager:close(fc.file_dialog) end
        page.name = "sui_win_folder_cover"
        page.flow = true
        sheet = ActionSheet.show(page)
    end
end

-- Adds the folder cover and "Create collection" buttons to the FM file dialog.
local function _installFileDialogButton(BookInfoManager)
    local ok_fm, FileManager = pcall(require, "apps/filemanager/filemanager")
    if not ok_fm or not FileManager then return end

    -- Real folders: "Folder cover", a page of cover options. Series groups and
    -- virtual leaves: "Set folder cover", hidden in quad mode (auto-selected).
    FileManager:addFileDialogButtons("simpleui_fc_cover",
        function(file, is_file, _book_props, _close, show_page)
            if is_file then return nil end
            if not M.isEnabled() then return nil end

            local fc         = FileManager.instance and FileManager.instance.file_chooser
            local item_entry = nil
            if fc and fc.item_table then
                for _, it in ipairs(fc.item_table) do
                    if it.path == file then item_entry = it; break end
                end
            end

            local SG = _seriesGrouping()
            local is_virtual_series = (item_entry and item_entry.is_series_group)
                                   or (SG and SG.hasGroup(file))
            local is_virtual_meta   = item_entry and item_entry.is_virtual_meta_leaf

            if not (is_virtual_series or is_virtual_meta) then
                if not fc then return nil end
                return {{
                    text      = _("Folder cover"),
                    sui_icon  = "cover",
                    chevron   = true,
                    keep_open = true,
                    callback  = function()
                        _showFolderCoverOptions(file, fc, BookInfoManager, show_page)
                    end,
                }}
            end

            local effective_style = _resolveStyle(fc, file, item_entry)
            local in_list_view    = fc and fc.display_mode_type == "list"
            if effective_style == "quad" and not in_list_view then return nil end

            return {{
                text = _("Set folder cover"),
                callback = function()
                    local UIManager = require("ui/uimanager")
                    if fc and fc.file_dialog then UIManager:close(fc.file_dialog) end
                    if not fc then return end
                    if is_virtual_series then
                        if SG then SG.openCoverPicker(file, fc, BookInfoManager) end
                    elseif is_virtual_meta then
                        local ok_lb, LibraryBrowse = pcall(require, "features/library/sui_library_browse")
                        if ok_lb and LibraryBrowse and LibraryBrowse.openVirtualCoverPicker then
                            LibraryBrowse.openVirtualCoverPicker(file, fc)
                        end
                    end
                end,
            }}
        end
    )

    -- "Create collection" — series groups (snapshot) or real folders (connected).
    FileManager:addFileDialogButtons("simpleui_fc_create_collection",
        function(file, is_file, _book_props)
            if is_file then return nil end
            if not M.isEnabled() then return nil end

            local fc         = FileManager.instance and FileManager.instance.file_chooser
            local item_entry = nil
            if fc and fc.item_table then
                for _, it in ipairs(fc.item_table) do
                    if it.path == file then item_entry = it; break end
                end
            end

            local SG = _seriesGrouping()
            local is_virtual_series = (item_entry and item_entry.is_series_group)
                                   or (SG and SG.hasGroup(file))
            local is_virtual_meta   = item_entry and item_entry.is_virtual_meta_leaf

            -- Virtual author/series/tag leaves use the library-browse hold path.
            if is_virtual_meta then return nil end

            if is_virtual_series then
                if not (SG and SG.isEnabled()) then return nil end
                local series_name = (item_entry and item_entry.text) or ""
                return {{
                    text = _("Create collection"),
                    callback = function()
                        local UIManager = require("ui/uimanager")
                        if fc and fc.file_dialog then UIManager:close(fc.file_dialog) end
                        if SG then SG.createCollection(file, series_name) end
                    end,
                }}
            end

            -- Real filesystem folder: create a collection linked to this path so
            -- KOReader rescans it (same model as Collections → Connect folders).
            local folder_name = (item_entry and item_entry.text)
                or file:match("([^/]+)/?$")
                or file
            return {{
                text = _("Create collection"),
                callback = function()
                    local UIManager = require("ui/uimanager")
                    if fc and fc.file_dialog then UIManager:close(fc.file_dialog) end
                    GroupActions.createCollection{
                        suggested_name         = folder_name,
                        connect_folder         = file,
                        connect_subfolders     = M.getRecursiveCover(),
                        connect_scan_on_show   = true,
                    }
                end,
            }}
        end
    )
end

local function _uninstallFileDialogButton()
    local ok_fm, FileManager = pcall(require, "apps/filemanager/filemanager")
    if not ok_fm or not FileManager then return end
    FileManager:removeFileDialogButtons("simpleui_fc_cover")
    FileManager:removeFileDialogButtons("simpleui_fc_create_collection")
    -- Legacy id from earlier builds.
    FileManager:removeFileDialogButtons("simpleui_fc_series_collection")
end


-- ---------------------------------------------------------------------------
-- 8. Series grouping — features/library/sui_series_grouping.lua
-- ---------------------------------------------------------------------------
-- The FileChooser hooks (switchItemTable/onMenuSelect/onMenuHold/onFolderUp/
-- changeToPath/refreshPath) that group series books inline inside a real
-- folder live in their own module, installed and uninstalled by sui_library_patches
-- alongside this one. resolveStyle()
-- and the file-dialog button above reach it via the lazy _seriesGrouping()
-- helper — see the comment on that function for why it must stay lazy.

-- ---------------------------------------------------------------------------
-- 9. Widget builders — moved to features/sui_cover_widgets.lua
-- ---------------------------------------------------------------------------
-- Bookmark progress badge, corner ribbon, rounded-rect badges, book pile,
-- folder-name label, book-count badge, cell geometry, cover assembly, and
-- the 2×2 quad-cover grid are all in sui_cover_widgets.lua now — pure
-- rendering code with no settings reads (this file passes the values in).
-- Call sites below use the CoverWidgets.* names.

-- ---------------------------------------------------------------------------
-- 10. Core patches — M.install and M.uninstall
-- ---------------------------------------------------------------------------

-- The display mode's own item builder, which holds the item class as an
-- upvalue. Layout hooks may wrap the public function and keep it here.
local function _nativeItemsBuilder(DisplayMode)
    return DisplayMode._simpleui_native_build or DisplayMode._updateItemsBuildUI
end

-- Helper: retrieve MosaicMenuItem from mosaicmenu via userpatch upvalue lookup.
local function _getMosaicMenuItemAndPatch()
    local ok_mm, MosaicMenu = pcall(require, "mosaicmenu")
    if not ok_mm or not MosaicMenu then return nil, nil end
    local ok_up, userpatch = pcall(require, "userpatch")
    if not ok_up or not userpatch then return nil, nil end
    return userpatch.getUpValue(_nativeItemsBuilder(MosaicMenu), "MosaicMenuItem"), userpatch
end

-- Helper: retrieve ListMenuItem from listmenu via userpatch upvalue lookup.
local function _getListMenuItem()
    local ok_lm, ListMenu = pcall(require, "listmenu")
    if not ok_lm or not ListMenu then return nil end
    local ok_up, userpatch = pcall(require, "userpatch")
    if not ok_up or not userpatch then return nil end
    return userpatch.getUpValue(_nativeItemsBuilder(ListMenu), "ListMenuItem")
end

-- List rows keep their cover in a square slot, centred by default. Anchors the
-- cover to the slot's left edge so it starts at the row's left margin; the text
-- column keeps its position.
local function _leftAlignListCover(item)
    if not item.do_cover_image then return end
    local group = item._underline_container and item._underline_container[1]
    local row   = group and group[2]
    local slot  = row and row[1]
    if not (slot and slot.dimen and slot[1])
            or slot.paintTo ~= CenterContainer.paintTo then
        return
    end
    row[1] = LeftContainer:new{ dimen = slot.dimen, slot[1] }
end

-- True for the entry of a folder row (not a book nor the go-up row).
local function _isFolderRow(entry)
    return entry and not (entry.is_file or entry.file or entry.is_go_up) or false
end

-- Folder rows show their name without a trailing slash, whether the folder is
-- real or virtual.
local function _stripListFolderSlash(item)
    if _isFolderRow(item.entry) and item.text then
        item.text = (item.text:gsub("/$", ""))
    end
end

-- Count line of a folder row in the detailed list: "12 books", "3 folders ·
-- 12 books" for a real folder that holds folders, with a star for a folder
-- shortcut. Nil when the row has no count to show.
local function _folderCountLine(item)
    local entry, menu = item.entry, item.menu
    if not _isFolderRow(entry) then return nil end
    local books, dirs = entry.nb_sub_files, 0
    local star = false
    if not books then
        if not (menu and menu.getList and entry.path and _isRealFolder(entry)) then return nil end
        books, dirs = CoverFinder.countEntries(menu, entry.path)
        star = menu.ui and menu.ui.folder_shortcuts
            and menu.ui.folder_shortcuts:hasFolderShortcut(entry.path, true) or false
    end
    local text = ListRows.countText(books, dirs)
    return star and ("☆ " .. text) or text
end

-- Name, optional author line and count line of a folder row in the detailed
-- list.
local function _listFolderLines(item, dimen, main_w, author)
    return ListRows.lines(BD.directory(item.text), _folderCountLine(item), dimen, main_w,
        { author = author, fallback = item.mandatory })
end

-- Authors of the first book of a series folder, on one line; nil if unknown.
local function _seriesAuthors(entry, BookInfoManager)
    local first = entry.cover_paths and entry.cover_paths[1]
    local info  = first and BookInfoManager:getBookInfo(first, false)
    local authors = info and info.authors
    if not authors or authors == "" then return nil end
    return (authors:gsub("\n", ", "))
end

-- The widget drawn as the cell's cover: the cover frame of a book, the cover
-- group (cover plus pile) of a folder with a generated cover, or the whole
-- frame of a plain folder tile.
local function _coverWidget(item)
    local root = item[1] and item[1][1]
    if not root then return nil end
    if item.is_directory and not item._foldercover_processed then return root end
    return root[1]
end

-- Px a book cover gives up on its right and bottom edges for its drop shadow.
-- Folder covers reserve theirs in CoverWidgets.computeCellGeometry.
local function _bookShadowInset(item)
    local entry = item.entry
    if entry and (entry.is_file or entry.file) then
        return SUIStyle.coverShadowOffset(SUIStyle.SHADOW_LIBRARY)
    end
    return 0
end

-- Returns the cover's width and the y offset, from the cell top, of the first
-- row below the cover and its shadow. The cover is centred vertically in
-- `cover_area_h` minus the shadow's room, the part of the cell above the
-- strip. Falls back to the whole cell area when the cover widget cannot be
-- located.
local function _coverMetrics(item, cover_area_h)
    local cover = _coverWidget(item)
    if not cover then return item.width, cover_area_h end
    local inset  = _bookShadowInset(item)
    local area_h = cover_area_h - inset
    local size   = cover:getSize()
    local h      = math.min(size.h, area_h)
    return math.min(size.w, item.width), math.floor((area_h - h) / 2) + h + inset
end

-- Install the title/author strip paintTo patch.
-- Called from M.install() after the badge paintTo wrap so this wrapper is the
-- outermost layer and calls the badge-patched paintTo as orig_paintTo.
-- Deferred via FileManager.setupLayout so the badge patch is already applied
-- when we capture orig_paintTo.
local function _installStripPatch(MosaicMenuItem, BookInfoManager, _STRIP_H,
                                   _show_title_strip, _show_author_strip)
    local ok_fm_strip, FileManager_strip = pcall(require, "apps/filemanager/filemanager")
    if not ok_fm_strip or not FileManager_strip then return end
    local state = HookState.acquire(FileManager_strip, STRIP_STATE)
    if not state then return end

    local _strip_orig_setupLayout = FileManager_strip.setupLayout
    local _strip_paintTo_patched  = false

    local function _stripPaintFn(w, tmp_bb, tx, ty)
        tmp_bb:blitFrom(w._simpleui_strip_bb, tx, ty, 0, 0, w.width, _module_strip_h)
    end

    HookState.add(state, FileManager_strip, "setupLayout", function(fm, ...)
        _strip_orig_setupLayout(fm, ...)
        if _strip_paintTo_patched or not fm.coverbrowser then return end
        _strip_paintTo_patched = true

        local Blitbuffer_s  = require("ffi/blitbuffer")
        local Font_s        = require("ui/font")
        local TextWidget_s  = require("ui/widget/textwidget")
        local BD_s          = require("ui/bidi")
        local Screen_s      = require("device").screen
        local UI_core       = require("infra/sui_core")

        local TITLE_FONT_S  = SUIStyle.FS_DETAIL    -- 15: cover title in size-probe context
        local AUTHOR_FONT_S = SUIStyle.FS_CAPTION   -- 12: cover author in size-probe context
        local PAD_S         = Screen_s:scaleBySize(3)
        local GAP_S         = Screen_s:scaleBySize(2)
        -- Rounded backdrop behind the strip, inset from the cell's sides.
        local BACKDROP_MARGIN_X = Screen_s:scaleBySize(2)
        local BACKDROP_RADIUS   = Screen_s:scaleBySize(6)

        -- Paints `tw` centred in the strip at `y`, then frees it.
        local function _paintCentered(strip_bb, tw, y)
            tw:paintTo(strip_bb, math.floor((strip_bb:getWidth() - tw:getSize().w) / 2), y)
            tw:free()
        end

        local function _mhs(fs, bold)
            local tw = TextWidget_s:new{ text="Ag", face=Font_s:getFace(SUIStyle.FACE_REGULAR,fs),
                bold=bold, padding=0 }
            local h = tw:getSize().h; tw:free(); return h
        end
        local TITLE_LINE_S = _mhs(TITLE_FONT_S, true)

        local orig_strip_paintTo = MosaicMenuItem.paintTo

        HookState.add(state, MosaicMenuItem, "paintTo", function(self, bb, x, y)
            x = math.floor(x); y = math.floor(y)
            -- Temporarily shrink self.height so the badge paintTo chain computes
            -- the cover area as ending above the strip (keeps native progress bar
            -- and dog-ear inside the cover zone).
            if _STRIP_H > 0 and self.height then
                self.height = self.height - _STRIP_H
            end
            orig_strip_paintTo(self, bb, x, y)
            if _STRIP_H > 0 and self.height then
                self.height = self.height + _STRIP_H
            end

            if _STRIP_H <= 0 then return end

            -- Build/use the cached strip blitbuffer.
            if not self._simpleui_strip_bb then
                local text_w
                text_w, self._simpleui_strip_top = _coverMetrics(self, self.height - _STRIP_H)

                -- Folders: render the folder name centred in the strip.
                if self.is_directory then
                    local name = self.text and self.text:gsub("/$", "") or ""
                    if name == "" then return end
                    local strip_bb = Blitbuffer_s.new(self.width, _STRIP_H, bb:getType())
                    strip_bb:fill(Blitbuffer_s.COLOR_WHITE)
                    local tw = TextWidget_s:new{
                        text                   = BD_s.auto(name),
                        face                   = Font_s:getFace(SUIStyle.FACE_REGULAR, TITLE_FONT_S),
                        bold                   = true,
                        padding                = 0,
                        fgcolor                = Blitbuffer_s.COLOR_BLACK,
                        max_width              = text_w,
                        truncate_with_ellipsis = true,
                    }
                    _paintCentered(strip_bb, tw, math.floor((_STRIP_H - tw:getSize().h) / 2))
                    self._simpleui_strip_bb = strip_bb

                -- Books: render title and/or author.
                else
                    -- Populate metadata on first paint after update().
                    if self._simpleui_strip_data == nil then
                        if not self.bookinfo_found then
                            self._simpleui_strip_data = false
                        else
                            local info    = BookInfoManager:getBookInfo(self.filepath, false)
                            local title   = info and not info.ignore_meta and info.title   or nil
                            local authors = info and not info.ignore_meta and info.authors or nil

                            -- Apply custom metadata overrides when available.
                            pcall(function()
                                local DS = require("docsettings")
                                local custom_file = DS.findCustomMetadataFile(DS, self.filepath)
                                if custom_file and require("libs/libkoreader-lfs").attributes(custom_file, "mode") == "file" then
                                    local cs = DS.openSettingsFile(custom_file)
                                    if cs then
                                        local cprops = cs:readSetting("custom_props")
                                        if cprops then
                                            title   = cprops.title   or title
                                            authors = cprops.authors or authors
                                        end
                                    end
                                end
                            end)

                            -- No title: the file name without its extension, as the native grid.
                            if not title or title == "" then
                                title = self.text and util.splitFileNameSuffix(self.text) or nil
                                if title == "" then title = nil end
                            end
                            -- Only the first author is shown.
                            authors = Text.firstLine(authors)
                            if title or authors then
                                self._simpleui_strip_data = { title = title, authors = authors }
                            else
                                self._simpleui_strip_data = false
                            end
                        end
                    end
                    if not self._simpleui_strip_data then return end

                    local strip_bb = Blitbuffer_s.new(self.width, _STRIP_H, bb:getType())
                    strip_bb:fill(Blitbuffer_s.COLOR_WHITE)
                    local cur_y = PAD_S

                    if _show_title_strip and self._simpleui_strip_data.title then
                        local tw = TextWidget_s:new{
                            text                   = BD_s.auto(self._simpleui_strip_data.title),
                            face                   = Font_s:getFace(SUIStyle.FACE_REGULAR, TITLE_FONT_S),
                            bold                   = true,
                            padding                = 0,
                            fgcolor                = Blitbuffer_s.COLOR_BLACK,
                            max_width              = text_w,
                            truncate_with_ellipsis = true,
                        }
                        _paintCentered(strip_bb, tw, cur_y)
                        if _show_author_strip then cur_y = cur_y + TITLE_LINE_S + GAP_S end
                    end

                    if _show_author_strip and self._simpleui_strip_data.authors then
                        local aw = TextWidget_s:new{
                            text                   = BD_s.auto(self._simpleui_strip_data.authors),
                            face                   = Font_s:getFace(SUIStyle.FACE_REGULAR, AUTHOR_FONT_S),
                            bold                   = false,
                            padding                = 0,
                            fgcolor                = Blitbuffer_s.COLOR_BLACK,
                            max_width              = text_w,
                            truncate_with_ellipsis = true,
                        }
                        _paintCentered(strip_bb, aw, cur_y)
                    end

                    self._simpleui_strip_bb = strip_bb
                end
            end

            -- Paint the strip directly below the cover.
            if self._simpleui_strip_bb then
                local wp_active = SUIWallpaper.isWallpaperPaintedInFM()
                local look = wp_active and _stripLookOverWallpaper() or _stripLookSolid()

                -- Plain white without a frame, over no wallpaper, is the
                -- cached bitmap itself.
                if wp_active or look.frame or look.tone ~= Backdrop.TONE.WHITE then
                    local strip_y = y + self._simpleui_strip_top
                    Backdrop.paintSurface(bb, x + BACKDROP_MARGIN_X, strip_y,
                        self.width - 2 * BACKDROP_MARGIN_X, _STRIP_H, look, BACKDROP_RADIUS)
                    UI_core.paintWithAlphaMask(self, bb,
                        x, strip_y, self.width, _STRIP_H,
                        look.foreground or Blitbuffer_s.COLOR_BLACK,
                        _stripPaintFn)
                else
                    bb:blitFrom(self._simpleui_strip_bb,
                        x, y + self._simpleui_strip_top,
                        0, 0, self.width, _STRIP_H)
                end
                -- Refreshes of this item alone (a cover loaded in the
                -- background) must also reach the strip, below self[1].
                self.refresh_dimen = (self.refresh_dimen or self[1].dimen):combine(Geom:new{
                    x = x, y = y + self._simpleui_strip_top, w = self.width, h = _STRIP_H })
            end
        end) -- MosaicMenuItem:paintTo (strip wrapper)
    end) -- FileManager_strip.setupLayout
end

-- ── Native no-cover widget ───────────────────────────────────────────────
-- Grid items build their no-cover widget from a class local to the native
-- mosaic menu. Swapping that upvalue renders the shared generated cover
-- (engines/sui_cover_placeholder.lua) instead. Independent of the folder
-- cover toggle.

local _placeholder_class

-- Adapter exposing the constructor contract of the native class.
local function _placeholderClass()
    if _placeholder_class then return _placeholder_class end
    local Placeholder = require("engines/sui_cover_placeholder")
    local util        = require("util")
    _placeholder_class = {
        new = function(_, opts)
            local w, h  = Placeholder.fitSize(opts.width, opts.height)
            local title = opts.title or (opts.filename and (util.splitFileNameSuffix(opts.filename)))
            local cover = Placeholder.build(w, h, title, opts.authors or nil)
            cover.dim = opts.file_deleted
            return cover
        end,
    }
    return _placeholder_class
end

-- The unwrapped native update: the upvalue lives on the original function,
-- not on the folder-cover wrapper.
local function _nativeUpdate(MosaicMenuItem)
    return HookState.original(MosaicMenuItem, MOSAIC_STATE, "update") or MosaicMenuItem.update
end

function M.installPlaceholder()
    local MosaicMenuItem, userpatch = _getMosaicMenuItemAndPatch()
    if not MosaicMenuItem or MosaicMenuItem._simpleui_placeholder_n then return end

    local update = _nativeUpdate(MosaicMenuItem)
    local native, idx = userpatch.getUpValue(update, "FakeCover")
    if not native then return end

    debug.setupvalue(update, idx, _placeholderClass())
    MosaicMenuItem._simpleui_placeholder_n    = idx
    MosaicMenuItem._simpleui_placeholder_orig = native
end

function M.uninstallPlaceholder()
    local MosaicMenuItem = _getMosaicMenuItemAndPatch()
    if not (MosaicMenuItem and MosaicMenuItem._simpleui_placeholder_n) then return end

    debug.setupvalue(_nativeUpdate(MosaicMenuItem),
        MosaicMenuItem._simpleui_placeholder_n, MosaicMenuItem._simpleui_placeholder_orig)
    MosaicMenuItem._simpleui_placeholder_n    = nil
    MosaicMenuItem._simpleui_placeholder_orig = nil
end

function M.install()
    local MosaicMenuItem, userpatch = _getMosaicMenuItemAndPatch()
    if not MosaicMenuItem then return end
    if rawget(MosaicMenuItem, MOSAIC_STATE) then return end

    local ok_bim, BookInfoManager = pcall(require, "bookinfomanager")
    if not ok_bim or not BookInfoManager then return end

    local ok_rc, ReadCollection = pcall(require, "readcollection")
    if not ok_rc then ReadCollection = nil end

    -- Lazy cache for collection_mark upvalues from orig_paintTo.
    -- Populated on first banner-mode paint of a book in a collection.
    local _fc_coll_sz, _fc_coll_widget
    local _corner_mark_idx, _collection_mark_idx
    local _upvalues_searched = false

    -- Captured before each render so StretchingImageWidget can enforce 2:3.
    local max_img_w, max_img_h

    local state = HookState.acquire(MosaicMenuItem, MOSAIC_STATE)
    local native = {}
    for _, key in ipairs(MOSAIC_KEYS) do native[key] = rawget(MosaicMenuItem, key) end

    -- Replace the upvalue ImageWidget in MosaicMenuItem.update with a subclass
    -- that enforces 2:3 when cover_mode == "2_3".
    if not MosaicMenuItem._simpleui_fc_iw_n then
        local local_ImageWidget
        local n = 1
        while true do
            local name, value = debug.getupvalue(MosaicMenuItem.update, n)
            if not name then break end
            if name == "ImageWidget" then local_ImageWidget = value; break end
            n = n + 1
        end

        if local_ImageWidget then
            local StretchingImageWidget = local_ImageWidget:extend({})
            StretchingImageWidget.init = function(self)
                if local_ImageWidget.init then local_ImageWidget.init(self) end
                if M.getCoverMode() ~= "2_3"   then return end
                if not max_img_w or not max_img_h then return end
                local ratio = 2 / 3
                self.scale_factor = nil
                self.stretch_limit_percentage = 50
                if max_img_w / max_img_h > ratio then
                    self.height = max_img_h
                    self.width  = math.floor(max_img_h * ratio)
                else
                    self.width  = max_img_w
                    self.height = math.floor(max_img_w / ratio)
                end
            end
            debug.setupvalue(MosaicMenuItem.update, n, StretchingImageWidget)
            MosaicMenuItem._simpleui_fc_iw_n         = n
            MosaicMenuItem._simpleui_fc_orig_iw      = local_ImageWidget
            MosaicMenuItem._simpleui_fc_stretched_iw = StretchingImageWidget
        end
    end

    local orig_init    = MosaicMenuItem.init
    local orig_paintTo = MosaicMenuItem.paintTo

    -- ── Title/Author strip height (fixed for this session; requires restart) ──
    local _show_title_strip  = M.getCaptionsShow()
    local _show_author_strip = _show_title_strip and M.getCaptionsContent() == "title_author"
    local _STRIP_H = 0

    if _show_title_strip or _show_author_strip then
        local Screen_     = require("device").screen
        local Font_       = require("ui/font")
        local TextWidget_ = require("ui/widget/textwidget")
        local _PAD = Screen_:scaleBySize(3)
        local _GAP = Screen_:scaleBySize(2)
        local function _mh(fs, bold)
            local tw = TextWidget_:new{ text="Ag", face=Font_:getFace(SUIStyle.FACE_REGULAR,fs),
                bold=bold, padding=0 }
            local h = tw:getSize().h; tw:free(); return h
        end
        local TITLE_LINE  = _mh(SUIStyle.FS_DETAIL, true)
        local AUTHOR_LINE = _mh(SUIStyle.FS_CAPTION, false)
        _STRIP_H = _PAD
        if _show_title_strip  then _STRIP_H = _STRIP_H + TITLE_LINE end
        if _show_title_strip and _show_author_strip then _STRIP_H = _STRIP_H + _GAP end
        if _show_author_strip then _STRIP_H = _STRIP_H + AUTHOR_LINE end
        _STRIP_H = _STRIP_H + _PAD
    end
    _module_strip_h                    = _STRIP_H
    MosaicMenuItem._simpleui_strip_h   = _STRIP_H

    -- Display settings every folder-cover builder consumes, read in one place.
    local function _readDisplay()
        local name = CE.getNameOptions()
        local display = {
            show_name     = CE.isShown("name"),
            label_opacity = name.opacity,
            label_layout  = name.layout,
            label_pos     = name.position,
            label_color   = name.color,
            label_scale   = name.scale_pct / 100,
            badge = {
                hidden   = not CE.isShown("count"),
                scale    = CE.getScale(),
                color    = CE.getColor("count"),
                position = CE.getVariant("count"),
            },
        }
        -- When the strip is active it already shows the folder name below
        -- the cover — suppress the overlay label to avoid redundancy.
        if _STRIP_H > 0 then display.show_name = false end
        return display
    end

    -- Guard flag: prevents the update() wrapper from double-shrinking self.height
    -- when init() calls orig_init (which calls update internally).
    local _in_strip_init = false

    function MosaicMenuItem:init()
        -- Shrink cell height so orig_init lays out the cover within the reduced
        -- space, leaving the strip area free below.
        if _STRIP_H > 0 and self.height then
            self.height = self.height - _STRIP_H
        end
        if self.width and self.height then
            local border_size = Size.border.thin
            local inset       = _bookShadowInset(self)
            max_img_w = self.width  - inset - 2 * border_size
            max_img_h = self.height - inset - 2 * border_size
        end
        _in_strip_init = true
        if orig_init then orig_init(self) end
        _in_strip_init = false
        -- Restore so the cell occupies its full grid slot.
        if _STRIP_H > 0 and self.height then
            self.height = self.height + _STRIP_H
        end
    end

    local original_update = MosaicMenuItem.update

    function MosaicMenuItem:update(...)
        -- Settings paintTo() needs are read here, once per update, not per paint.
        local badges = M.badgeSettings()
        self._fc_progress_mode = badges.progress_mode
        -- Invalidate the strip cache on every cover reload.
        self._simpleui_strip_data = nil
        if self._simpleui_strip_bb then
            self._simpleui_strip_bb:free(); self._simpleui_strip_bb = nil
        end
        -- Shrink height before calling original_update so cover calculations
        -- stay within the reduced space. Skipped when called from within init()
        -- because init already shrank self.height.
        if not _in_strip_init and _STRIP_H > 0 and self.height then
            self.height = self.height - _STRIP_H
        end
        -- Book covers are laid out in the cell minus their shadow's room.
        local inset = _bookShadowInset(self)
        self.width, self.height = self.width - inset, self.height - inset
        -- The series badge takes the series from the record KOReader's own
        -- update reads: no second query, and never older than that record.
        local series_index
        local get_book_info = BookInfoManager.getBookInfo
        if badges.show_series and self.filepath then
            BookInfoManager.getBookInfo = function(bim, filepath, ...)
                local info = get_book_info(bim, filepath, ...)
                if filepath == self.filepath and info and info.series then series_index = info.series_index end
                return info
            end
        end
        local ok, err = pcall(original_update, self, ...)
        BookInfoManager.getBookInfo = get_book_info
        if not ok then error(err, 0) end
        self.width, self.height = self.width + inset, self.height + inset
        if not _in_strip_init and _STRIP_H > 0 and self.height then
            self.height = self.height + _STRIP_H
            -- KOReader evaluated show_progress_bar with the reduced height and
            -- may have set it to false incorrectly. Re-apply the exact condition
            -- from mosaicmenu.lua; only force true, never false.
            if not self.show_progress_bar and self.percent_finished
                    and self.status ~= "complete"
                    and BookInfoManager:getSetting("show_progress_in_mosaic") then
                self.show_progress_bar = true
            end
        end

        -- Read collection_mark and corner_mark_size upvalues from orig_paintTo
        -- lazily on first update. Indices are stable for the session.
        if not _upvalues_searched then
            _upvalues_searched = true
            local ni = 1
            while true do
                local nm, _ = debug.getupvalue(orig_paintTo, ni)
                if not nm then break end
                if nm == "corner_mark_size" then _corner_mark_idx = ni end
                if nm == "collection_mark"  then _collection_mark_idx = ni end
                if _corner_mark_idx and _collection_mark_idx then break end
                ni = ni + 1
            end
        end
        if _corner_mark_idx then
            local _, vl = debug.getupvalue(orig_paintTo, _corner_mark_idx)
            _fc_coll_sz = vl
        end
        if _collection_mark_idx then
            local _, vl = debug.getupvalue(orig_paintTo, _collection_mark_idx)
            _fc_coll_widget = vl
        end

        -- Pre-compute badge data for books so paintTo() makes zero settings reads.
        if not self.is_directory and not self.file_deleted and self.filepath then
            -- BIM can lack progress for a book (not scanned yet, stale DB). The book
            -- list cache reads each sidecar once and keeps its progress, status
            -- and page count, so it fills the gaps without touching the disk.
            local bi = self.menu and self.menu.getBookInfo
                       and self.menu.getBookInfo(self.filepath)
            if bi and bi.been_opened and self.percent_finished == nil then
                self.been_opened      = true
                self.percent_finished = bi.percent_finished
                self.status           = self.status or bi.status
            end

            -- Page count from the book list cache; without one (typically an
            -- unopened EPUB) the "p(<n>)" filename token is the last resort.
            self._fc_pages = bi and bi.pages or _pageCountFromFilename(self.filepath)

            self._fc_underline_color  = M.getHideUnderline()
                and SUIStyle.COLOR.surface or SUIStyle.COLOR.text_primary
            self._fc_overlay_pages    = badges.show_pages
            self._fc_overlay_series   = badges.show_series
            self._fc_overlay_progress = self._fc_progress_mode == "banner"
            -- _fc_overlay_new is set per-book below by the new-mode block.
            -- The banner moves the collection mark to the bottom right; it
            -- follows KOReader's "Show collection mark" like the native one.
            self._fc_in_collection = self._fc_overlay_progress and ReadCollection
                and ReadCollection:isFileInCollections(self.filepath) or false

            -- Badge widgets are shared (see sui_cover_widgets.lua): dropped, never freed.
            self._fc_progress_bb   = nil
            self._fc_pages_widget  = nil
            self._fc_series_widget = nil
            self._fc_new_widget    = nil

            local badge_scale = badges.scale
            self._fc_badge_scale = badge_scale
            self._fc_fade = self.status == "complete" and Finished.isFaded()
                and M.getFadeAmount() or nil

            if self._fc_overlay_pages and self.status ~= "complete" and self._fc_pages then
                local cell_min = math.min(self.width or 40, self.height or 40)
                self._fc_pages_widget = CoverWidgets.buildRectBadgeWidget(
                    self._fc_pages .. _(" p."), false, cell_min, badges.color_pages, false, badge_scale)
            end

            if self._fc_overlay_series and series_index then
                local cell_min = math.min(self.width or 40, self.height or 40)
                self._fc_series_widget = CoverWidgets.buildRectBadgeWidget(
                    "#" .. series_index, false, cell_min, badges.color_series, false, badge_scale)
            end

            -- Progress bookmark: only for books that have been opened.
            if self._fc_overlay_progress then
                -- Show the progress badge whenever percent_finished is non-nil
                -- (even 0%), or status is complete/abandoned. This correctly
                -- handles books opened but not yet advanced past page 1.
                local has_progress = (self.percent_finished ~= nil)
                    or (self.status == "complete") or (self.status == "abandoned")
                if has_progress then
                local eff_size = math.max(8, math.floor(
                    math.min(self.width or 40, self.height or 40) * 0.14 * badge_scale))
                    local prog_desc = CoverWidgets.buildProgressBadgeDesc(
                        eff_size, self.status, self.percent_finished,
                        badges.color_progress)
                    if prog_desc then self._fc_progress_bb = prog_desc end
                end
            end

            -- "New" badge: unread books (percent_finished nil).
            -- The type is read once per update and stored on the item so paintTo
            -- doesn't need to read it on every frame.
            local _new_mode = badges.new_mode
            self._fc_new_mode = _new_mode
            if _new_mode then
                local is_unread = (self.percent_finished == nil)
                    and (self.status ~= "complete") and (self.status ~= "abandoned")
                if is_unread then
                    self._fc_new_color = badges.color_new
                    if _new_mode == "badge" then
                        local cell_min = math.min(self.width or 40, self.height or 40)
                        self._fc_new_widget = CoverWidgets.buildRectBadgeWidget(
                            _("New"), true, cell_min, self._fc_new_color, true, badge_scale)
                    end
                    -- ribbon mode: no widget pre-built; painted directly in paintTo.
                    self._fc_overlay_new = true
                else
                    self._fc_overlay_new = false
                end
            else
                self._fc_overlay_new = false
            end
        end

        -- ── Folder cover rendering ──────────────────────────────────────────

        if self._foldercover_processed    then return end
        if self.menu.no_refresh_covers    then return end
        if not self.do_cover_image        then return end
        if not M.isEnabled()              then return end
        if self.entry.is_file or self.entry.file or not self.mandatory then return end

        -- Defer the first folder-cover pass while any SimpleUI screen (the
        -- built-in Homescreen or a Custom Screen) is visible, so it paints
        -- first and the user sees no blank frames. Generic across both via
        -- ScreenEngine.visibleScreenIds(), so a Custom Screen visible at
        -- this point also triggers the deferral, avoiding the same
        -- blank-frame flash.
        local ScreenEngine = package.loaded["engines/sui_screen_engine"]
        local any_live = ScreenEngine and #ScreenEngine.visibleScreenIds() > 0
        if any_live and not self.menu._fc_hs_deferred then
            self.menu._fc_hs_deferred = true
            local menu_ref = self.menu
            local UIManager = require("ui/uimanager")
            UIManager:nextTick(function()
                menu_ref._fc_hs_deferred = false
                local SE2 = package.loaded["engines/sui_screen_engine"]
                if SE2 and #SE2.visibleScreenIds() > 0 then return end
                local fm = package.loaded["apps/filemanager/filemanager"]
                if not fm or not fm.instance or fm.instance.tearing_down then return end
                menu_ref:updateItems()
            end)
            return
        end

        local dir_path = self.entry and self.entry.path
        if not dir_path then return end

        -- Read display settings once; helpers receive them as a single table.
        local display = _readDisplay()

        local folder_style = _resolveStyle(self.menu, dir_path, self.entry)

        local quad = folder_style == "quad"

        -- A user-picked book leads a single cover and takes precedence over a
        -- static image; in quad the static image takes precedence.
        local lead = not quad and CoverOverrides.get(dir_path, true) or nil
        if not lead and _isRealFolder(self.entry) then
            local image = _dotCoverImage(dir_path)
            if image then
                self:_setFolderCover(image, display)
                return
            end
        end

        self:_applyCoverPlan(
            _planFolderCover(self, BookInfoManager, quad and _QUAD_SLOTS or 1,
                _coverDepth(dir_path), lead),
            quad, display)
    end -- MosaicMenuItem:update

    -- Builds and installs a single-image cover widget.
    -- `img` = { file=path, cache=bool } or { data=blitbuffer, w=n, h=n }
    function MosaicMenuItem:_setFolderCover(img, display, complete)
        -- `display` is optional; when omitted it is read from the settings so
        -- the rest of the pipeline never receives a nil table.
        display = display or _readDisplay()
        local border, backing, max_img_w, max_img_h = CoverWidgets.computeCellGeometry(self, not CE.isShown("stack"))

        local img_options = {}
        if img.file then
            img_options.file          = img.file
            img_options.file_do_cache = img.cache ~= false
        end
        if img.data then
            img_options.image             = img.data
            -- img.data is always BookInfoManager's own persistent cover_bb
            -- (bi.cover_bb), shared with every other consumer of that book's
            -- cover -- see the _setFolderCover call sites above. Without this,
            -- ImageWidget's default (image_disposable = true) frees BIM's bb
            -- on this item's teardown, corrupting it for the file browser and
            -- any other place that reads bi.cover_bb afterwards.
            img_options.image_disposable  = false
        end

        local ratio = 2 / 3
        if max_img_w / max_img_h > ratio then
            img_options.height = max_img_h
            img_options.width  = math.floor(max_img_h * ratio)
        else
            img_options.width  = max_img_w
            img_options.height = math.floor(max_img_w / ratio)
        end
        img_options.stretch_limit_percentage = 50

        local image   = ImageWidget:new(img_options)
        local size    = image:getSize()
        local content = FrameContainer:new{ padding = 0, bordersize = border, image }
        CoverWidgets.installWidget(self,
            CoverWidgets.assembleCoverWidget(self, content, size, border, backing, display), complete)
    end

    -- Paints the covers a plan has ready and keeps the cell waiting for the
    -- rest: an incomplete cover is repainted, and refreshed on screen, as more
    -- of its books are extracted. A folder whose books have no cover art
    -- (none, or ignored) gets the placeholder with its name; a bookless folder
    -- gets the "Empty folder" placeholder when that option is on (_showsEmpty).
    function MosaicMenuItem:_applyCoverPlan(plan, quad, display)
        local ready = #plan.covers
        if ready > 0 then
            if quad then
                local border, backing, max_img_w, max_img_h =
                    CoverWidgets.computeCellGeometry(self, not CE.isShown("stack"))
                local widget = CoverWidgets.buildQuadCover(
                    self, plan.covers, border, backing, max_img_w, max_img_h, display)
                if widget then CoverWidgets.installWidget(self, widget, plan.complete) end
            else
                self:_setFolderCover(plan.covers[1], display, plan.complete)
            end
            -- Inside a periodic update pass the menu refreshes only completed
            -- cells, so a cover that grew while incomplete requests its own.
            if self._fc_queued and not plan.complete and ready > (self._fc_painted or 0) then
                UIManager:setDirty(self.menu.show_parent, function()
                    return "ui", self.refresh_dimen or self[1].dimen,
                        self.menu.show_parent.dithered
                end)
            end
            self._fc_painted = ready
        elseif plan.complete and plan.seen > 0 then
            self:_setPlaceholderCover(display, ((self.text or ""):gsub("/$", "")))
        elseif plan.complete and _showsEmpty(self.entry, plan) then
            self:_setPlaceholderCover(display, _("Empty folder"))
        end
        if not plan.complete then
            _awaitCovers(self, BookInfoManager, plan.requests)
        end
    end

    -- Placeholder cover showing `title`, with the same framed layout as books
    -- without a cover.
    function MosaicMenuItem:_setPlaceholderCover(display, title)
        display = display or _readDisplay()
        self._foldercover_processed = true
        local border, backing, max_img_w, max_img_h = CoverWidgets.computeCellGeometry(self, not CE.isShown("stack"))

        local Placeholder = require("engines/sui_cover_placeholder")
        local img_w, img_h = Placeholder.fitSize(max_img_w, max_img_h)
        local cover = Placeholder.build(img_w, img_h, title, nil)

        local size    = Geom:new{ w = img_w, h = img_h }
        local content = FrameContainer:new{ padding = 0, bordersize = border, cover }
        CoverWidgets.installWidget(self, CoverWidgets.assembleCoverWidget(self, content, size, border, backing, display))
    end

    -- onFocus: apply the pre-computed underline color (no settings read in the hot path).
    function MosaicMenuItem:onFocus()
        self._underline_container.color = self._fc_underline_color
            or (M.getHideUnderline() and SUIStyle.COLOR.surface or SUIStyle.COLOR.text_primary)
        return true
    end

    -- paintTo: draw book-cover overlays (badges).
    -- Folder covers are rendered via widget replacement in _setFolderCover;
    -- this function only acts on regular book items.
    local function _round(v) return math.floor(v + 0.5) end

    function MosaicMenuItem:paintTo(bb, x, y)
        x = math.floor(x)
        y = math.floor(y)

        -- In "banner" and "none" modes, suppress native KOReader marks that
        -- would overlap or duplicate plugin-drawn badges:
        --   do_hint_opened  → dog-ear corner mark
        --   shortcut_icon   → collection star (banner only; redrawn at bottom-right below)
        -- Fields are temporarily nil'd before orig_paintTo and restored after.
        local _saved_hint, _saved_icon, _saved_menu_name, _saved_been_opened
        local _progress_mode = self._fc_progress_mode
        if (_progress_mode == "banner" or _progress_mode == "none") and not self.is_directory then
            _saved_hint = self.do_hint_opened; self.do_hint_opened = false

            if _progress_mode == "banner" then
                _saved_icon = self.shortcut_icon; self.shortcut_icon = nil
                -- Spoof menu.name so orig_paintTo skips drawing the native
                -- collection mark at top-right (redrawn at bottom-right below).
                if self.menu then
                    _saved_menu_name = self.menu.name
                    self.menu.name   = "collections"
                end
                -- When the collection mark will be redrawn (banner mode, book in a
                -- collection), shrink the native progress bar's right edge by
                -- corner_mark_size — same behaviour as do_hint_opened.
                -- Set do_hint_opened=true for layout but been_opened=false to
                -- prevent the dog-ear from being drawn.
                if self.show_progress_bar and self._fc_in_collection then
                    _saved_been_opened  = self.been_opened
                    self.do_hint_opened = true
                    self.been_opened    = false
                end
            end
        end

        orig_paintTo(self, bb, x, y)

        if (_progress_mode == "banner" or _progress_mode == "none") and not self.is_directory then
            self.do_hint_opened = _saved_hint
            if _progress_mode == "banner" then
                self.shortcut_icon = _saved_icon
                if self.menu and _saved_menu_name ~= nil then
                    self.menu.name = _saved_menu_name
                end
                if _saved_been_opened ~= nil then
                    self.been_opened = _saved_been_opened
                end
            end
        end

        -- Redraw collection mark at bottom-right (banner mode only).
        -- orig_paintTo was prevented from drawing at top-right (menu.name spoofed).
        if _progress_mode == "banner" and not self.is_directory
                and self.menu and _saved_menu_name ~= nil and _saved_menu_name ~= "collections"
                and self._fc_in_collection then
            local cm_size   = _fc_coll_sz
            local cm_widget = _fc_coll_widget
            if cm_size and cm_widget then
                local tgt = self[1] and self[1][1] and self[1][1][1]
                if tgt and tgt.dimen then
                    local ix
                    if BD.mirroredUILayout() then
                        ix = math.floor((self.width - tgt.dimen.w) / 2)
                    else
                        ix = self.width - math.ceil((self.width - tgt.dimen.w) / 2) - cm_size
                    end
                    local iy        = self.height - math.ceil((self.height - tgt.dimen.h) / 2) - cm_size
                    local rect_size = cm_size - tgt.bordersize
                    bb:paintRect(x + ix, y + iy + tgt.bordersize,
                                 rect_size, rect_size, SUIStyle.COLOR.gray_soft)
                    cm_widget:paintTo(bb, x + ix, y + iy)
                end
            end
        end

        if self.is_directory or self.file_deleted then return end

        -- Locate the cover FrameContainer in the widget tree.
        local target = self._cover_frame
            or (self[1] and self[1][1] and self[1][1][1])
        if not target or not target.dimen then return end

        local fw = target.dimen.w
        local fh = target.dimen.h
        -- Prefer absolute coords from orig_paintTo; fall back to manual centring.
        local fx, fy
        if target.dimen.x and target.dimen.x ~= 0 then
            fx = target.dimen.x
            fy = target.dimen.y
        else
            fx = x + _round((self.width  - fw) / 2)
            fy = y + _round((self.height - fh) / 2)
        end

        -- Left margin of the native progress bar (mirrors mosaicmenu.lua logic).
        local _native_bar_left_margin
        if _fc_coll_sz then
            _native_bar_left_margin = math.floor((_fc_coll_sz - _BADGE_BAR_H) / 2)
        else
            _native_bar_left_margin = _BADGE_RIGHT_INSET
        end

        -- Pages badge (bottom-left).
        if self._fc_overlay_pages and self.status ~= "complete" then
            local wg = self._fc_pages_widget
            if wg then
                local badge_x
                if BD.mirroredUILayout() then
                    badge_x = fx + fw - wg.dimen.w - _native_bar_left_margin
                else
                    badge_x = fx + _native_bar_left_margin
                end
                local badge_y
                if self.show_progress_bar then
                    local corner_sz = _fc_coll_sz or math.floor(math.min(self.width, self.height) / 8)
                    local bar_top   = fy + fh - corner_sz + _native_bar_left_margin
                    badge_y = bar_top - _BADGE_BAR_GAP - wg.dimen.h
                else
                    badge_y = fy + fh - wg.dimen.h - _native_bar_left_margin
                end
                wg:paintTo(bb, badge_x, badge_y)
            end
        end

        -- Series index badge (top-left).
        if self._fc_overlay_series then
            local wg = self._fc_series_widget
            if wg then
                local badge_x
                if BD.mirroredUILayout() then
                    badge_x = fx + fw - wg.dimen.w - _native_bar_left_margin
                else
                    badge_x = fx + _native_bar_left_margin
                end
                wg:paintTo(bb, badge_x, fy + _BADGE_RIGHT_INSET)
            end
        end

        -- Progress bookmark badge (top-right).
        -- Drawn directly onto bb so pixels outside the bookmark are never written.
        -- Top edge flush with the cover FrameContainer top (same as modules).
        if self._fc_overlay_progress then
            local prog_desc = self._fc_progress_bb
            if prog_desc then
                local fr     = prog_desc.border
                local rect_w = prog_desc.bw + 2 * fr
                local inset  = math.floor(math.min(fw, fh) * CoverWidgets.PROGRESS_INSET)
                local badge_x
                if BD.mirroredUILayout() then
                    badge_x = fx + inset
                else
                    badge_x = fx + fw - rect_w - inset
                end
                CoverWidgets.drawProgressBadge(bb, badge_x, fy, prog_desc)
            end
        end

        -- "New" badge / ribbon (top-right).
        -- Not shown when the progress bookmark is active for this item.
        if self._fc_overlay_new then
            local has_progress_badge = self._fc_overlay_progress and self._fc_progress_bb
            if not has_progress_badge then
                local mode = self._fc_new_mode or "badge"

                if mode == "badge" then
                    -- Rounded-rectangle widget, pre-built in update().
                    local wg = self._fc_new_widget
                    if wg then
                        local badge_x
                        if BD.mirroredUILayout() then
                            badge_x = fx + _BADGE_RIGHT_INSET
                        else
                            badge_x = fx + fw - wg.dimen.w - _BADGE_RIGHT_INSET
                        end
                        wg:paintTo(bb, badge_x, fy + _BADGE_RIGHT_INSET)
                    end

                elseif mode == "ribbon" then
                    -- Diagonal corner ribbon, painted directly onto bb.
                    local cell_min   = math.min(fw, fh)
                    local eff_size   = math.max(8, math.floor(cell_min * 0.1694 * self._fc_badge_scale))
                    local span       = math.floor(eff_size * 2.5)
                    local band_thick = math.floor(span * 0.40)
                    local font_sz    = math.max(7, math.floor(eff_size * 0.26))
                    local cover_left, cover_right
                    if BD.mirroredUILayout() then
                        cover_left  = fx
                        cover_right = fx + fw
                    else
                        cover_left  = fx
                        cover_right = fx + fw
                    end
                    CoverWidgets.paintCornerRibbon(bb,
                        cover_left, cover_right, fy, fh,
                        span, band_thick, _("New"), font_sz, self._fc_new_color)
                end
            end
        end

        -- Fade overlay for finished books.
        -- Applied last so it dims everything already painted (cover + badges).
        if self._fc_fade and not self.is_directory then
            local tgt = self._cover_frame or (self[1] and self[1][1] and self[1][1][1])
            if tgt and tgt.dimen then
                local tw2 = tgt.dimen.w
                local th2 = tgt.dimen.h
                local fx2, fy2
                if tgt.dimen.x and tgt.dimen.x ~= 0 then
                    fx2 = tgt.dimen.x
                    fy2 = tgt.dimen.y
                else
                    fx2 = x + _round((self.width  - tw2) / 2)
                    fy2 = y + _round((self.height - th2) / 2)
                end
                bb:lightenRect(fx2, fy2, tw2, th2, self._fc_fade)
            end
        end

    end -- MosaicMenuItem:paintTo

    -- Repaints the description hint on the cover's right edge over the shadow,
    -- on a solid background so the shadow does not show through it.
    local function paintDescriptionHint(item, bb, cover)
        if not item.has_description or BookInfoManager:getSetting("no_hint_description") then return end
        local w = Screen:scaleBySize(3)
        local h = math.ceil(cover.h / 8)
        local x = BD.mirroredUILayout() and (cover.x - w + 1) or (cover.x + cover.w - 1)
        bb:paintRect(x, cover.y, w, h, Blitbuffer.COLOR_WHITE)
        bb:paintBorder(x, cover.y, w, h, 1)
    end

    -- Book covers are painted in the cell minus their shadow's room, so the
    -- cover and its marks centre on the cover; the shadow is then cast beside it.
    local paint_with_marks = MosaicMenuItem.paintTo
    function MosaicMenuItem:paintTo(bb, x, y)
        local inset = _bookShadowInset(self)
        if inset == 0 then return paint_with_marks(self, bb, x, y) end
        self.width, self.height = self.width - inset, self.height - inset
        paint_with_marks(self, bb, x, y)
        self.width, self.height = self.width + inset, self.height + inset
        local cover = self._cover_frame or (self[1] and self[1][1] and self[1][1][1])
        local dimen = cover and cover.dimen
        if dimen then
            CoverShadow.paintRect(bb, dimen.x, dimen.y, dimen.w, dimen.h, inset)
            paintDescriptionHint(self, bb, dimen)
        end
    end

    local orig_free = MosaicMenuItem.free
    function MosaicMenuItem:free()
        -- Badge widgets are shared: dropped, never freed.
        self._fc_progress_bb   = nil
        self._fc_pages_widget  = nil
        self._fc_series_widget = nil
        self._fc_new_widget    = nil
        self._fc_overlay_new = nil
        if self._simpleui_strip_bb      then self._simpleui_strip_bb:free();      self._simpleui_strip_bb      = nil end
        self._simpleui_strip_data = nil
        if orig_free then orig_free(self) end
    end

    for _, key in ipairs(MOSAIC_KEYS) do
        HookState.track(state, { { MosaicMenuItem, key, native[key] } })
    end

    _installItemCache()
    _installFileDialogButton(BookInfoManager)

    -- Strip paintTo patch — must be outermost so it wraps the badge paintTo.
    if _STRIP_H > 0 then
        _installStripPatch(MosaicMenuItem, BookInfoManager, _STRIP_H,
                           _show_title_strip, _show_author_strip)
    end

    -- ── ListMenuItem patch — folder covers in list_image_meta view ────────────
    local ListMenuItem = _getListMenuItem()
    local lm_state = ListMenuItem and HookState.acquire(ListMenuItem, LIST_STATE)
    if lm_state then
        local lm_native = {}
        for _, key in ipairs(LIST_KEYS) do lm_native[key] = rawget(ListMenuItem, key) end
        local orig_lm_paintTo = ListMenuItem.paintTo

        -- Focus underline follows the library's "hide selection underline" option.
        function ListMenuItem:onFocus()
            self._underline_container.color = M.getHideUnderline()
                and SUIStyle.COLOR.surface or SUIStyle.COLOR.text_primary
            return true
        end

        -- Finished books of the "fade" mode are lightened over their whole
        -- row content, below the separator lines.
        function ListMenuItem:paintTo(bb, x, y)
            orig_lm_paintTo(self, bb, x, y)
            if self._fc_fade then
                local line_h = self.underline_h or 1
                bb:lightenRect(x, y + line_h, self.width, self.height - 2 * line_h, self._fc_fade)
            end
        end

        local orig_lm_update = ListMenuItem.update
        -- Replaces the native content of a folder row: its covers, or its text
        -- when the view shows none.
        local function drawFolderRow(self)
            if self.menu and not self.do_cover_image and _isFolderRow(self.entry) then
                self:_setListFolderText()
                return
            end
            if not self.do_cover_image                   then return end
            if not M.isEnabled()                         then return end
            if self.menu and self.menu.no_refresh_covers then return end
            if self._foldercover_processed               then return end

            local entry = self.entry
            if not entry or entry.is_file or entry.file then return end

            local dir_path = entry.path
            if not (dir_path and self.menu) then return end

            -- A user-picked book leads and takes precedence over a static image.
            local lead = CoverOverrides.get(dir_path, true)
            local fan = FolderFan.getMode() == "fan" and FolderFan.geometry(
                self.width, self.height - 2 * (self.underline_h or 1), {
                    margin = Screen:scaleBySize(6),
                    shadow = SUIStyle.coverShadowOffset(SUIStyle.SHADOW_LIBRARY_LIST),
                    border = SUIStyle.BADGE_BORDER_SZ,
                    min_h  = Screen:scaleBySize(40),
                    uniform = M.getCoverMode() == "2_3",
                })
            local dot = not lead and _isRealFolder(entry) and _dotCoverInfo(dir_path) or nil
            if dot and not fan then
                self:_setListFolderCover(dot)
                return
            end

            if fan then
                local slots = dot and FolderFan.MAX - 1 or FolderFan.MAX
                local box_w, box_h = FolderFan.coverBox(fan)
                FanCards.sync()
                local function cardKey(path) return FanCards.key(path, box_w, box_h, fan.uniform) end
                local plan = _planFolderCover(self, BookInfoManager, slots, _coverDepth(dir_path), lead,
                    function(path) return FanCards.has(cardKey(path)) end)
                local book_cards = plan.complete and _fanCards(plan, cardKey)
                if plan.complete and not book_cards then
                    plan = _planFolderCover(self, BookInfoManager, slots, _coverDepth(dir_path), lead)
                    book_cards = plan.complete and _fanCards(plan, cardKey)
                end
                if not plan.complete then
                    if dot then dot.cover_bb:free() end
                    _awaitCovers(self, BookInfoManager, plan.requests)
                    return
                end
                local cards = {}
                if dot then
                    cards[1] = { bb = dot.cover_bb, w = dot.cover_w, h = dot.cover_h }
                end
                for _i, card in ipairs(book_cards) do cards[#cards + 1] = card end
                if #cards == 0 then
                    local name = (self.text or ""):gsub("/$", "")
                    local empty = _showsEmpty(entry, plan)
                    cards[1] = { title = empty and _("Empty folder") or name }
                end
                self:_setListFolderFan(cards, fan)
                return
            end

            local plan = _planFolderCover(
                self, BookInfoManager, 1, _coverDepth(dir_path), lead)
            local cover = plan.covers[1]
            if cover then
                self:_setListFolderCover({
                    cover_bb = cover.data, cover_w = cover.w, cover_h = cover.h,
                })
            elseif not plan.complete then
                _awaitCovers(self, BookInfoManager, plan.requests)
            elseif _isFolderRow(entry) then
                -- Same placeholder as the mosaic: the folder's name, or "Empty folder".
                local name = (self.text or ""):gsub("/$", "")
                local empty = _showsEmpty(entry, plan)
                self:_setListFolderCover(nil, empty and _("Empty folder") or name)
            end
        end -- drawFolderRow

        local function updateNativeRow(self, ...)
            orig_lm_update(self, ...)
            drawFolderRow(self)
        end

        function ListMenuItem:update(...)
            _stripListFolderSlash(self)
            local record
            if _isFolderRow(self.entry) then
                ListRows.updateFolderBare(self, orig_lm_update, drawFolderRow)
            else
                record = ListRows.updateBare(self, BookInfoManager, updateNativeRow, ...)
            end
            self:_setListBookRow(record)
            if self.menu and self.menu.name == "filemanager" and not M.getHintOpened() then
                self.do_hint_opened = false
            end
            _leftAlignListCover(self)
        end

        -- Renders a folder as text: name over count line, and a chevron at the end.
        function ListMenuItem:_setListFolderText()
            local dimen = Geom:new{
                w = self.width,
                h = self.height - 2 * (self.underline_h or 1),
            }
            ListRows.setContent(self, ListRows.trailingRow(dimen, SUIStyle.icon("chevron"), function(main_w)
                return _listFolderLines(self, dimen, main_w)
            end))
        end

        -- The row's trailing chevron, flush right and centred vertically.
        local function _trailingChevron(wchev, dimen)
            local size = wchev:getSize()
            wchev.overlap_offset = { dimen.w - size.w, math.floor((dimen.h - size.h) / 2) }
            return wchev
        end

        -- Left slot of a list row: the cover in a book-shaped box, flush with the
        -- row's left edge, the same width on every row. `shared` marks a cover
        -- buffer that belongs to BookInfoManager and must outlive the widget.
        -- Without a cover the generated one shows `title` and `authors`.
        -- `on_hold` draws the pause badge in the middle of the cover.
        -- `stack` draws the folder stack behind the cover; without it the
        -- cover casts the list view shadow. The cover shrinks to leave room for
        -- either inside the slot.
        -- Returns the slot widget (nil without a cover or a title) and its width.
        local function _listCoverSlot(bookinfo, dimen, shared, title, authors, on_hold, stack)
            local border_size = SUIStyle.BADGE_BORDER_SZ
            local box_h  = dimen.h - 2 * Screen:scaleBySize(6)
            local slot_w = math.floor(box_h / 1.5)
            local backing = CoverWidgets.backingInset(SUIStyle.SHADOW_LIBRARY_LIST, not stack)
            local max_w = slot_w - backing.left - backing.right - 2 * border_size
            local max_h = box_h - backing.bottom - 2 * border_size
            local inner, inner_w, inner_h
            if bookinfo and bookinfo.cover_bb then
                -- A buffer shared with the file browser must not be freed with
                -- the widget, or it is corrupted for every other consumer.
                inner = CoverWidgets.fitCover(bookinfo.cover_bb, bookinfo.cover_w,
                    bookinfo.cover_h, max_w, max_h, M.getCoverMode() == "2_3", not shared)
                local size = inner:getSize()
                inner_w, inner_h = size.w, size.h
            elseif title then
                local Placeholder = require("engines/sui_cover_placeholder")
                inner_w, inner_h = Placeholder.fitSize(max_w, max_h)
                inner = Placeholder.build(inner_w, inner_h, title, authors)
            else
                return nil, slot_w
            end
            local cover_w, cover_h = inner_w + 2 * border_size, inner_h + 2 * border_size
            local cover = FrameContainer:new{
                width      = cover_w,
                height     = cover_h,
                margin     = 0,
                padding    = 0,
                bordersize = border_size,
                inner,
            }
            if on_hold then
                local badge = CoverWidgets.buildPauseBadge(
                    math.floor(cover_w * 0.4 * CE.getSizePct() / 100), CE.getColor("onhold"))
                local bsize = badge:getSize()
                badge.overlap_offset = { math.floor((cover_w - bsize.w) / 2), math.floor((cover_h - bsize.h) / 2) }
                cover = OverlapGroup:new{ dimen = Geom:new{ w = cover_w, h = cover_h }, cover, badge }
            end
            local behind = CoverWidgets.buildBacking(cover_w, cover_h, backing)
            if behind then
                cover.overlap_offset = { backing.left, 0 }
                cover = OverlapGroup:new{
                    dimen = Geom:new{
                        w = cover_w + backing.left + backing.right,
                        h = cover_h + backing.bottom,
                    },
                    behind, cover,
                }
            end
            return LeftContainer:new{ dimen = Geom:new{ w = slot_w, h = dimen.h }, cover }, slot_w
        end

        -- Redraws a known book's row in the list style of the folder rows. Rows
        -- showing the file name and books whose metadata is ignored show the
        -- file name as the title. The native row stays for books still loading,
        -- deleted files and unsupported files. `record` is the book's record when
        -- already read.
        function ListMenuItem:_setListBookRow(record)
            self._fc_fade = nil
            if self.is_directory or self.file_deleted
                    or not (self.bookinfo_found and self.filepath and self.menu) then
                return
            end
            local bookinfo = record or BookInfoManager:getBookInfo(self.filepath, self.do_cover_image)
            if not bookinfo then return end
            -- The cover buffer is a fresh copy; the widget that takes it frees it.
            if bookinfo.unsupported then
                if bookinfo.cover_bb then bookinfo.cover_bb:free() end
                return
            end
            if bookinfo.cover_bb and not (self.do_cover_image and bookinfo.has_cover
                    and not bookinfo.ignore_cover) then
                bookinfo.cover_bb:free()
                bookinfo.cover_bb = nil
            end
            local dimen = Geom:new{
                w = self.width,
                h = self.height - 2 * (self.underline_h or 1),
            }
            local book_info = self.menu.getBookInfo(self.filepath)
            self._fc_fade = book_info.status == "complete" and Finished.isFaded()
                and M.getFadeAmount() or nil
            local _dir, filename = util.splitFilePathName(self.filepath)
            local _name, filetype = filemanagerutil.splitFileNameType(filename)
            -- Virtual folders put a context text in `mandatory`; the file's own
            -- text is kept apart.
            local file_text = (self.entry and self.entry.file_mandatory) or self.mandatory
            if M.getListFileSize() then file_text = M.listFileSizeText(self.entry, self.filepath) end
            local name_title = (self.do_filename_only or bookinfo.ignore_meta) and _name or nil
            local show_tags = not name_title and M.getListTags()
            local row = BookRows.build(self, dimen, {
                bookinfo   = bookinfo,
                book_info  = book_info,
                cover_slot = self.do_cover_image and function(info, d)
                    return _listCoverSlot(info, d, false, name_title or info.title or _name,
                        not name_title and BookRows.authorsLine(info.authors) or nil,
                        book_info.status == "abandoned" and CE.isShown("onhold"))
                end or nil,
                font_size  = function(nominal, max) return _lmFontSize(dimen.h, nominal, max) end,
                settings   = {
                    hide_page_info = BookInfoManager:getSetting("hide_page_info"),
                    pages_read     = BookInfoManager:getSetting("show_pages_read_as_progress"),
                    pages_left     = BookInfoManager:getSetting("show_pages_left_in_progress"),
                    hide_file_info = BookInfoManager:getSetting("hide_file_info"),
                    series_mode    = BookInfoManager:getSetting("series_mode"),
                    progress_bar   = M.getListProgressBar() and M.getListProgressStyle() or nil,
                    tags           = show_tags,
                },
                filename   = name_title,
                keywords   = show_tags and require("features/library/sui_metadata_source")
                    .getBookKeywords(self.filepath, bookinfo.keywords) or nil,
                fileinfo   = BookRows.fileInfoText(BD.wrap(filetype),
                    file_text and BD.wrap(file_text), book_info.has_annotations,
                    bookinfo._no_provider),
            })
            ListRows.setContent(self, row)
        end

        -- Renders a cover thumbnail on the left, folder name + item count on the right.
        -- Without `bookinfo` the slot shows the generated cover for
        -- `placeholder_title`. In a tab's cover view a series shows its author.
        function ListMenuItem:_setListFolderCover(bookinfo, placeholder_title)
            self._foldercover_processed = true
            self.bookinfo_found = true -- see CoverWidgets.installWidget

            local underline_h = self.underline_h or 1
            local dimen = Geom:new{
                w = self.width,
                h = self.height - 2 * underline_h,
            }

            local path      = self.menu.path
            local tab_cover = TabViews.isCoverRoot(path)
            local pad       = _LATERAL_PAD

            local wleft, slot_w = _listCoverSlot(bookinfo, dimen, true, placeholder_title,
                nil, nil, CE.isShown("stack"))

            local wchev, chev_w = ListRows.glyphWidget(dimen, SUIStyle.icon("chevron"))
            local text_x = slot_w + pad
            local main_w = dimen.w - text_x - chev_w
            local author = tab_cover and TabViews.rootMode(path) == "series"
                and _seriesAuthors(self.entry, BookInfoManager) or nil
            local wmain  = _listFolderLines(self, dimen, main_w, author)

            local row = OverlapGroup:new{ dimen = dimen:copy() }
            if wleft then row[#row + 1] = wleft end
            row[#row + 1] = LeftContainer:new{
                dimen = dimen:copy(),
                HorizontalGroup:new{
                    HorizontalSpan:new{ width = text_x },
                    wmain,
                },
            }
            row[#row + 1] = _trailingChevron(wchev, dimen)
            ListRows.setContent(self, row)
        end -- ListMenuItem:_setListFolderCover

        -- Renders a folder as name and count at the left and a fan of its covers
        -- at the right. The text is as wide on every row, whatever the fan holds.
        function ListMenuItem:_setListFolderFan(cards, g)
            self._foldercover_processed = true
            self.bookinfo_found = true -- see CoverWidgets.installWidget

            local dimen = Geom:new{
                w = self.width,
                h = self.height - 2 * (self.underline_h or 1),
            }
            local wchev, chev_w = ListRows.glyphWidget(dimen, SUIStyle.icon("chevron"))
            local main_w = dimen.w - chev_w - FolderFan.width(g, FolderFan.MAX)
            local path   = self.menu.path
            local author = TabViews.isCoverRoot(path) and TabViews.rootMode(path) == "series"
                and _seriesAuthors(self.entry, BookInfoManager) or nil
            local wmain  = _listFolderLines(self, dimen, main_w, author)

            -- Text and fan reach the row's edges, as the other list rows do.
            local widget = FolderFan.build(cards, g)
            widget.overlap_offset = { dimen.w - chev_w - widget:getSize().w, g.top }
            local row = OverlapGroup:new{ dimen = dimen:copy() }
            row[1] = LeftContainer:new{ dimen = dimen:copy(), wmain }
            row[2] = widget
            row[3] = _trailingChevron(wchev, dimen)
            ListRows.setContent(self, row)
        end -- ListMenuItem:_setListFolderFan

        for _, key in ipairs(LIST_KEYS) do
            HookState.track(lm_state, { { ListMenuItem, key, lm_native[key] } })
        end
    end -- ListMenuItem patch
end -- M.install

-- ---------------------------------------------------------------------------
-- 11. Uninstall — restores all patched methods and releases module-level caches.
-- ---------------------------------------------------------------------------

function M.uninstall()
    local MosaicMenuItem = _getMosaicMenuItemAndPatch()
    if not (MosaicMenuItem and rawget(MosaicMenuItem, MOSAIC_STATE)) then return end

    -- The strip wraps the mosaic item's paintTo, so it is released first.
    local FileManager = package.loaded["apps/filemanager/filemanager"]
    if FileManager then HookState.release(FileManager, STRIP_STATE) end
    HookState.release(MosaicMenuItem, MOSAIC_STATE)
    if MosaicMenuItem._simpleui_fc_iw_n and MosaicMenuItem._simpleui_fc_orig_iw then
        debug.setupvalue(MosaicMenuItem.update, MosaicMenuItem._simpleui_fc_iw_n,
            MosaicMenuItem._simpleui_fc_orig_iw)
        MosaicMenuItem._simpleui_fc_iw_n         = nil
        MosaicMenuItem._simpleui_fc_orig_iw      = nil
        MosaicMenuItem._simpleui_fc_stretched_iw = nil
    end
    MosaicMenuItem._simpleui_strip_h    = nil
    _module_strip_h = 0

    _uninstallItemCache()
    _uninstallFileDialogButton()

    CoverFinder.clearCache()
    CoverWidgets.clearLabelMetricsCache()
    CoverWidgets.clearBadgeCache()
    RasterCache.clear()
    FanCards.clear()

    local ListMenuItem = _getListMenuItem()
    if ListMenuItem then HookState.release(ListMenuItem, LIST_STATE) end
end

return M