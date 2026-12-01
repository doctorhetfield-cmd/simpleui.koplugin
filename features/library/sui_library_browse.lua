-- sui_library_browse.lua — Simple UI
-- Virtual author/series/tags browser. Replaces sui_browsemeta.lua.
--
-- Adds browse modes to the FM file chooser:
--   • Browse by Author
--   • Browse by Series
--   • Browse by Tags
--
-- All metadata access goes through sui_metadata_source (bookinfo + Calibre
-- rows, cached per filter trail) and all path encode/decode goes
-- through sui_virtual_path (plain-text segments — see that file's header
-- for the encoding). Cover-picker, create-collection, and cover-override
-- storage go through sui_group_actions / sui_cover_overrides, shared with
-- sui_series_grouping.lua rather than duplicated.
--
-- sui_virtual_path encodes a full filter TRAIL, so the path grammar, the row
-- filtering and the facet counts are all trail-aware. A leaf whose last
-- dimension defines `subgroup_by` (see sui_filter_state) lists its books
-- split by that dimension while "Group by Series" is on: one folder per
-- series with at least FilterState.MIN_GROUP_SIZE books, then the books left
-- ungrouped. Each folder is the leaf of the stacked trail (author → series).
--
-- Settings key: "simpleui_browsemeta_mode"
--   "normal"  (default) — standard filesystem browsing
--   "author" / "series" / "tags" — browse mode
--
-- Public API
-- ----------
--   M.install()               — apply FileChooser + ffiUtil patches
--   M.uninstall()             — remove all patches
--   M.getCurrentMode(fc)      — "normal"|"author"|"series"|"tags" from fc.path
--   M.getPathMode(path)       — same, from an explicit path
--   M.getPathDepth(path)      — number of resolved filters in a virtual path, nil if real
--   M.navigateTo(fm, mode)    — navigate FM to the requested mode
--   M.navigateToRoot(fc, fm, mode)
--   M.activateMode(fm, mode, already_active) — single entry point for mode switchers
--   M.MODES / M.getModeLabel(mode)           — ordered mode ids and their display labels
--   M.SERIES_GROUPING_MODES                  — modes whose lists can be grouped by series
--   M.getPathLabel(path)                     — display name of the innermost virtual level
--   M.isAtVirtualRoot(fc, mode)
--   M.getSavedMode() / M.setSavedMode(mode)
--   M.openVirtualCoverPicker(vpath, fc)
--   M.getAuthorBookCount(fc, author)    — count books by author in current base_dir (cached)
--   M.navigateToLeaf(fm, dimension, value, opts) — navigate FM directly to a virtual leaf
--   M.returnFromLeaf(fc, fm, origin)    — go back from a leaf to where its navigation started
--   M.isFlatEnabled() / M.setFlatEnabled(on) — whether the Library tab lists every book without folders
--   M.setFlat(fm, on)                        — save the setting and show the matching Library view
--   M.flatHomePath()                         — flat view of the library home folder
--   M.isFlatRoot(fc)                         — whether the flat view is the top level of `fc`
--   M.warmTabData(fc, dimension, part)       — fill the data caches of a tab's top-level list
--   M.navigateToFlat(fm, folder, opts)       — navigate FM to the flat view of `folder`;
--                                              opts.entry makes it the root (no up item)

local lfs     = require("libs/libkoreader-lfs")
local ffiUtil = require("ffi/util")
local logger  = require("logger")
local Memory  = require("infra/sui_memory")
local Text    = require("infra/sui_text")
local _ = require("infra/sui_i18n").translate
local SUISettings = require("infra/sui_store")

local FilterState     = require("features/library/sui_filter_state")
local VirtualPath      = require("features/library/sui_virtual_path")
local MetadataSource   = require("features/library/sui_metadata_source")
local CoverOverrides   = require("features/library/sui_cover_overrides")
local GroupActions     = require("features/library/sui_group_actions")
local RuleCollections  = require("features/library/sui_rule_collections")
local CoverFinder      = require("features/library/sui_cover_finder")
local FolderCovers     = require("features/library/sui_foldercovers")
local SortSheet        = require("features/library/sui_sort_sheet")
local TabViews         = require("features/library/sui_tab_views")
local LibraryScan      = require("engines/sui_library_scan")

local M = {}

-- Display labels — a presentation concern, deliberately not part of
-- FilterState.DIMENSIONS (which only knows about row fields).
local DIM_LABELS = {
    author = _("Authors"),
    series = _("Series"),
    tags   = _("Tags"),
}

-- Ordered browse modes: the filesystem view followed by every metadata dimension.
M.MODES = { "normal", "author", "series", "tags" }

function M.getModeLabel(mode)
    if mode == "normal" then return _("Library") end
    return DIM_LABELS[mode]
end

-- Modes whose lists can be grouped by series: the filesystem view and every
-- dimension that splits its leaves into sub-groups.
M.SERIES_GROUPING_MODES = {}
for _i, mode in ipairs(M.MODES) do
    local definition = FilterState.DIMENSIONS[mode]
    if mode == "normal" or (definition and definition.subgroup_by) then
        M.SERIES_GROUPING_MODES[#M.SERIES_GROUPING_MODES + 1] = mode
    end
end

-- ---------------------------------------------------------------------------
-- Module state
-- ---------------------------------------------------------------------------

local _last_base_dir = nil -- bounds cache memory: see _ensureCacheBaseDir()

-- Lazy module references — cached on first use, cleared on uninstall.
local _FM_cache  = nil
local _SP_cache  = nil
local _SP_tried  = false
local _is_windows = nil

-- ---------------------------------------------------------------------------
-- Cache memory bound
-- ---------------------------------------------------------------------------

-- sui_metadata_source caches per exact (base_dir, trail) key with no upper
-- bound of its own. A user re-entering "Browse by Author" from many
-- different real folders over a long session would otherwise accumulate
-- one cache entry per distinct entry-folder forever. Mirror the original
-- single-slot policy: whenever the real base_dir changes, drop everything
-- and start fresh — e-reader memory is scarce and one base_dir's worth of
-- cached metadata is normally all that is ever needed at once.
local function _ensureCacheBaseDir(base_dir)
    if _last_base_dir ~= base_dir then
        MetadataSource.clearCache()
        _last_base_dir = base_dir
    end
end

-- ---------------------------------------------------------------------------
-- Lazy module loaders
-- ---------------------------------------------------------------------------

local function _getFileManager()
    if _FM_cache then return _FM_cache end
    local ok, FM = pcall(require, "apps/filemanager/filemanager")
    if ok and FM then _FM_cache = FM end
    return _FM_cache
end

local function _getSuiPatches()
    if _SP_tried then return _SP_cache end
    _SP_tried = true
    local ok, SP = pcall(require, "infra/sui_patches")
    if ok and SP then _SP_cache = SP end
    return _SP_cache
end

-- ---------------------------------------------------------------------------
-- Enabled / disabled setting
-- ---------------------------------------------------------------------------

local _BM_KEY = "simpleui_browsemeta_enabled"

function M.isEnabled()
    return SUISettings:nilOrTrue(_BM_KEY)
end

function M.setEnabled(v)
    SUISettings:saveSetting(_BM_KEY, v)
end

-- Whether the "no value" group (books without an author, series or tag) is
-- listed in the Authors / Series / Tags views. Off by default.
local _SHOW_EMPTY_KEY = "simpleui_browsemeta_show_empty"

function M.getShowEmpty()
    return SUISettings:isTrue(_SHOW_EMPTY_KEY)
end

function M.setShowEmpty(v)
    SUISettings:saveSetting(_SHOW_EMPTY_KEY, v)
end

-- Whether the Library tab lists every book under the home folder without
-- folders (the flat view).
local _FLAT_KEY = "simpleui_lib_flat"

-- The flat view is served by the browse patches, so it needs them on.
function M.isFlatEnabled()
    return SUISettings:isTrue(_FLAT_KEY) and M.isEnabled()
end

function M.setFlatEnabled(on)
    SUISettings:saveSetting(_FLAT_KEY, on and true or false)
end

function M.flatHomePath()
    return VirtualPath.buildFlat(LibraryScan.resolveHomeDir())
end

-- Whether `fc` shows the flat view as its top level, with no folder above it.
function M.isFlatRoot(fc)
    return fc ~= nil and VirtualPath.isFlat(fc.path) and fc._browse_by_meta_entry_path == fc.path
end

-- Goes back from a leaf reached from elsewhere (see navigateToLeaf's origin): to
-- the flat view it started in, to its real folder, or to where its own
-- return function takes over, the Library view being shown under it.
function M.returnFromLeaf(fc, fm, origin)
    if origin.return_fn then
        M.exitToNormal(fc, fm)
        origin.return_fn()
    elseif VirtualPath.isFlat(origin.path) then
        M.navigateToFlat(fm, VirtualPath.getBaseDir(origin.path), { entry = origin.entry, focus = origin.file })
    else
        M.exitToNormal(fc, fm, true)
        fc:changeToPath(origin.path, origin.file)
    end
end

-- ---------------------------------------------------------------------------
-- Public path helpers
-- ---------------------------------------------------------------------------

function M.getPathLevel(path)
    local _b, _s, _d, level = VirtualPath.parse(path)
    return level
end

function M.getPathDepth(path)
    local _base, state = VirtualPath.parse(path)
    return state and #state.trail
end

function M.getPathMode(path)
    if not VirtualPath.isVirtual(path) then return "normal" end
    local _base, _state, active_dimension = VirtualPath.parse(path)
    return active_dimension or "normal"
end

function M.getCurrentMode(fc)
    return M.getPathMode(fc and fc.path)
end

-- ---------------------------------------------------------------------------
-- Persisted mode setting
-- ---------------------------------------------------------------------------

local _MODE_KEY = "simpleui_browsemeta_mode"

function M.getSavedMode()
    return SUISettings:readSetting(_MODE_KEY) or "normal"
end

function M.setSavedMode(mode)
    SUISettings:saveSetting(_MODE_KEY, mode)
end

-- ---------------------------------------------------------------------------
-- Navigation
-- ---------------------------------------------------------------------------

-- Leaves a virtual view for the Library view: the flat home while the flat
-- view is on, else the real folder. `keep_real` forces the real folder.
function M.exitToNormal(fc, fm, keep_real)
    if not fc then return end
    if fm and not keep_real and M.isFlatEnabled() then
        M.navigateToFlat(fm, LibraryScan.resolveHomeDir(), { entry = true })
        return
    end
    local base = VirtualPath.getBaseDir(fc.path)
    -- Persist "normal" BEFORE changeToPath so that if changeToPath errors out
    -- (caught upstream by a pcall), the next session never tries to restore a
    -- virtual path with the patches absent.
    M.setSavedMode("normal")
    fc._browse_by_meta_entry_path = nil
    if fm then fm._navbar_suppress_path_change = true end
    fc:changeToPath(base)
    if fm then fm._navbar_suppress_path_change = nil end
    if fm and fm.updateTitleBarPath then
        pcall(function() fm:updateTitleBarPath(base) end)
    end
end

function M.navigateTo(fm, mode)
    local fc = fm and fm.file_chooser
    if not fc then return end

    local base = VirtualPath.getBaseDir(fc.path)

    if mode == "normal" then
        M.exitToNormal(fc, fm)
        return
    end

    local target = VirtualPath.buildDimList(base, nil, mode)
    -- Always mark the dim_list root as the entry point so the up button is
    -- never shown when the user is at the top-level Authors/Series list.
    fc._browse_by_meta_entry_path = target
    -- No remembered position: the list opens on page 1.
    fc.path_items[target] = nil
    fm._navbar_suppress_path_change = true
    fc:changeToPath(target)
    fm._navbar_suppress_path_change = nil
    if fm.updateTitleBarPath then
        pcall(function() fm:updateTitleBarPath(target) end)
    end
    M.setSavedMode(mode)
end

-- Navigates the FM to the flat view of `folder`. With opts.entry the flat view
-- is the top level (no up item); otherwise the up item returns to `folder`.
-- opts.focus is a book of the list to focus: the list opens on its page, else
-- on page 1.
function M.navigateToFlat(fm, folder, opts)
    local fc = fm and fm.file_chooser
    if not fc then return end

    local target = VirtualPath.buildFlat(folder)
    fc._browse_by_meta_entry_path = (opts and opts.entry) and target or nil
    -- No remembered position: the list opens on page 1 or on the focused book.
    fc.path_items[target] = nil
    fm._navbar_suppress_path_change = true
    fc:changeToPath(target, opts and opts.focus)
    fm._navbar_suppress_path_change = nil
    if fm.updateTitleBarPath then
        pcall(function() fm:updateTitleBarPath(target) end)
    end
end

-- Turns the flat view on or off and, on the Library tab, shows the matching
-- view: the flat home, or the real folder the current view lists.
function M.setFlat(fm, on)
    M.setFlatEnabled(on)
    local fc = fm and fm.file_chooser
    if not fc or M.getCurrentMode(fc) ~= "normal" then return end
    if on then
        M.navigateToFlat(fm, LibraryScan.resolveHomeDir(), { entry = true })
    else
        M.exitToNormal(fc, fm)
    end
end

-- navigateToRoot(fc, fm, mode)
-- Re-navigates to the top-level dim_list (Authors/Series/Tags) without
-- exiting to the normal filesystem. Called when the user taps an already-
-- active browse tab in the bottom bar — the expected UX is to jump back to
-- the root of that virtual folder (page 1, no up button), analogous to
-- tapping the Library tab going back to home_dir page 1.
function M.navigateToRoot(fc, fm, mode)
    if not fc or not mode then return end
    local base   = VirtualPath.getBaseDir(fc.path)
    local target = VirtualPath.buildDimList(base, nil, mode)
    -- Re-set the entry path so the up button stays hidden at this level.
    fc._browse_by_meta_entry_path = target
    -- No remembered position: the list opens on page 1.
    fc.path_items[target] = nil
    if fc.path == target then
        if fm then fm._navbar_suppress_path_change = true end
        pcall(function() fc:refreshPath() end)
        if fm then fm._navbar_suppress_path_change = nil end
    else
        if fm then fm._navbar_suppress_path_change = true end
        fc:changeToPath(target)
        if fm then fm._navbar_suppress_path_change = nil end
        if fm and fm.updateTitleBarPath then
            pcall(function() fm:updateTitleBarPath(target) end)
        end
    end
end

-- activateMode(fm, mode, already_active)
-- Single entry point for every control that switches browse mode (quick
-- actions, title-bar tabs). Selecting the active mode returns to its root:
-- page 1 for the filesystem view, the top-level list for a metadata mode.
-- `already_active` defaults to "the file chooser is currently in this mode".
function M.activateMode(fm, mode, already_active)
    local fc = fm and fm.file_chooser
    if not (fc and mode) then return end
    if already_active == nil then
        already_active = M.getCurrentMode(fc) == mode
    end
    if mode == "normal" and M.isFlatEnabled() then
        if fc.path == M.flatHomePath() then
            pcall(fc.onGotoPage, fc, 1)
        else
            M.navigateToFlat(fm, LibraryScan.resolveHomeDir(), { entry = true })
        end
    elseif mode == "normal" then
        if already_active and not VirtualPath.isFlat(fc.path) then
            pcall(fc.onGotoPage, fc, 1)
        else
            M.exitToNormal(fc, fm)
        end
    elseif already_active then
        M.navigateToRoot(fc, fm, mode)
    else
        M.navigateTo(fm, mode)
    end
end

-- isAtVirtualRoot(fc, mode)
-- Returns true when the file chooser is currently showing the dim_list root
-- for the given mode. Used by the bottom bar to decide whether a re-tap
-- should go to page 1 in place, or navigate up.
function M.isAtVirtualRoot(fc, mode)
    if not fc or not mode then return false end
    local base   = VirtualPath.getBaseDir(fc.path)
    local target = VirtualPath.buildDimList(base, nil, mode)
    return fc.path == target
end

-- ---------------------------------------------------------------------------
-- Author-dialog helpers
-- ---------------------------------------------------------------------------

-- A virtual folder lists a book only when its file still exists and the
-- chooser would show it. Returns the predicate and a `variant` naming the
-- chooser state it depends on, so MetadataSource can cache the outcome.
local function _listingFilter(fc)
    local variant = table.concat({
        tostring(fc.name),
        CoverFinder.statusFilterSignature(fc),
        tostring(fc.show_unsupported or false),
    }, "\0")
    local function accept(row)
        return lfs.attributes(row[1], "mode") == "file" and fc:show_file(row[2], row[1])
    end
    return variant, accept
end

-- Fills the metadata caches of the top-level list of the `dimension` tab, as
-- the tab would list it from where `fc` is, so switching to it reads no data.
-- `part` is "values" (the library metadata and the tab's values) or "counts"
-- (the files behind each value), so the work can be split in two steps.
function M.warmTabData(fc, dimension, part)
    if not (fc and fc.path and M.isEnabled() and FilterState.isDimension(dimension)) then return end
    local ok_bim, bim = pcall(require, "bookinfomanager")
    if not ok_bim or not bim then return end
    local base = VirtualPath.getBaseDir(fc.path)
    _ensureCacheBaseDir(base)
    if part == "values" then
        MetadataSource.getFacetValues(bim, base, dimension, nil, M.getShowEmpty())
    else
        local variant, accept = _listingFilter(fc)
        MetadataSource.getValidFacetCounts(bim, base, dimension, nil, variant, accept)
    end
end

-- Returns the number of books by *author_name* under the current FM base_dir.
function M.getAuthorBookCount(fc, author_name)
    if not fc or not author_name or author_name == "" then return 0 end
    local base = VirtualPath.getBaseDir(fc.path)
    if not base then return 0 end
    _ensureCacheBaseDir(base)

    local ok_bim, bim = pcall(require, "bookinfomanager")
    if not ok_bim or not bim then return 0 end

    local fs = FilterState.new(base)
    FilterState.addFilter(fs, "author", author_name)
    local variant, accept = _listingFilter(fc)
    return #MetadataSource.getValidRows(bim, base, fs, variant, accept)
end

-- Navigates the FM directly to the virtual leaf of `value` in `dimension`,
-- bypassing the top-level list of the dimension. The up button lands on that
-- list, not on the real filesystem.
--
-- opts (all optional):
--   base_dir     directory whose subtree the leaf lists; the file manager's
--                current one by default
--   origin_file  the book the navigation started from: going back from the
--                leaf returns to the real folder, scrolled to that book
--   return_fn    called when going back from the leaf, instead of returning
--                to a real folder, for a navigation that started elsewhere
--   filter_state trail the leaf is added to; none by default
--
-- Preconditions: browse mode must be installed (M.install() called).
function M.navigateToLeaf(fm, dimension, value, opts)
    local fc = fm and fm.file_chooser
    if not (fc and FilterState.isDimension(dimension) and value and value ~= "") then return end
    opts = opts or {}

    local fc_base = VirtualPath.getBaseDir(fc.path)
    local base    = opts.base_dir or fc_base
    local prefix  = opts.filter_state
    local target  = VirtualPath.buildLeaf(base, prefix, dimension, value)
    local first   = prefix and prefix.trail[1]
    local mode    = first and first.dimension or dimension

    -- The origin lives on the file chooser, not in a module upvalue, so it
    -- survives module reloads. It is bound to the leaf it was set for.
    if opts.origin_file or opts.return_fn then
        local from_flat = VirtualPath.isFlat(fc.path)
        fc._sui_leaf_origin = {
            leaf      = target,
            path      = (VirtualPath.isVirtual(fc.path) and not from_flat) and fc_base or fc.path,
            entry     = from_flat and fc._browse_by_meta_entry_path == fc.path,
            file      = opts.origin_file,
            return_fn = opts.return_fn,
        }
    else
        fc._sui_leaf_origin = nil
    end

    fc._browse_by_meta_entry_path = VirtualPath.buildDimList(base, nil, mode)
    -- No remembered position: the leaf opens on page 1.
    fc.path_items[target] = nil
    fm._navbar_suppress_path_change = true
    fc:changeToPath(target)
    fm._navbar_suppress_path_change = nil
    if fm.updateTitleBarPath then
        pcall(function() fm:updateTitleBarPath(target) end)
    end
    -- Persist the mode so the next session restores the virtual tree.
    M.setSavedMode(mode)
end

-- ---------------------------------------------------------------------------
-- Cover picker / create collection — thin wrappers over the shared modules
-- ---------------------------------------------------------------------------

-- Resolves the book list for a virtual leaf, honouring the SAME filters
-- that render the file_list (existence on disk + fc:show_file), so the
-- picker/collection never offer a book the list itself would hide.
local function _resolveLeafBooks(fc, base_dir, filter_state)
    local ok_bim, bim = pcall(require, "bookinfomanager")
    if not ok_bim or not bim then return {} end
    local variant, accept = _listingFilter(fc)
    local out = {}
    for _, row in ipairs(MetadataSource.getValidRows(bim, base_dir, filter_state, variant, accept)) do
        out[#out + 1] = { path = row[1], title = row.title }
    end
    return out
end

-- Closes `sheet`, the flow sheet an action was started from, when the action
-- ends without showing anything on it.
local function _closeSheet(sheet)
    if sheet then sheet:close() end
end

-- `sheet`: optional flow sheet to show the picker on, as a page.
function M.openVirtualCoverPicker(vpath, fc, sheet)
    local base_dir, filter_state, _dim, level = VirtualPath.parse(vpath)
    if level ~= "file_list" then return _closeSheet(sheet) end

    local ok_bim, bim = pcall(require, "bookinfomanager")
    local books = _resolveLeafBooks(fc, base_dir, filter_state)

    -- Attach nicer titles from BookInfoManager when available, same as the
    -- original picker did (a per-book cache hit, not a fresh scan).
    if ok_bim and bim then
        for _, item in ipairs(books) do
            local bi = bim:getBookInfo(item.path, false)
            if bi and bi.title and bi.title ~= "" then item.title = bi.title end
        end
    end

    GroupActions.openCoverPicker{
        title        = _("Folder cover"),
        override_key = vpath,
        items        = books,
        menu         = fc,
        empty_message = _("No books found."),
        parent       = sheet,
    }
end

-- `sheet`: optional flow sheet to show the name prompt on, as a page.
local function _createCollectionFromVirtualFolder(vpath, sheet)
    local base_dir, filter_state, _dim, level = VirtualPath.parse(vpath)
    if level ~= "file_list" then return _closeSheet(sheet) end

    local trail = filter_state.trail
    local last  = trail[#trail]
    -- "No value" virtual folders (e.g. the "no author" bucket) have no
    -- meaningful name and would produce a collection without a clear
    -- identity — same guard the original had.
    if not last or last.value == false then return _closeSheet(sheet) end

    GroupActions.createCollection{
        suggested_name = last.value,
        connect_rule   = RuleCollections.new(base_dir, trail, true),
        parent         = sheet,
    }
end

-- ---------------------------------------------------------------------------
-- Virtual list builder
-- ---------------------------------------------------------------------------

local _FAKE_DIR_ATTR = {
    mode = "directory", modification = 0, access = 0, change = 0, size = 0,
}
local function _fakeAttr(size)
    _FAKE_DIR_ATTR.size = size or 0
    return _FAKE_DIR_ATTR
end

-- Folder item of one facet value. It is always marked as a virtual meta leaf
-- so the folder decoration (stacked-cover lines + badge) is rendered even
-- when no cover is available (e.g. the "no author"/"no series" bucket whose
-- books have no cached covers yet). `first_paths` are the books its cover is
-- taken from, in order; the list is shared, read-only. `recent` (optional)
-- maps facet keys to when their most recently opened book was opened.
local function _facetFolder(fc, base_dir, filter_state, dimension, entry, index, count, first_paths, collate, recent)
    local value = entry[1]
    local item  = fc:getListItem(nil, VirtualPath.displayValue(value),
        VirtualPath.buildLeaf(base_dir, filter_state, dimension, value),
        _fakeAttr(index), collate)
    item.nb_sub_files         = count
    item.mandatory            = tostring(count) .. " \u{F016}"
    item.is_virtual_meta_leaf = true
    item.virtual_leaf_count   = count
    item.cover_paths          = first_paths
    item.recent_time          = recent and recent[entry.key]
    return item
end

-- Per facet key of `dimension`, when its most recently opened book was
-- opened, if the list at `path` is sorted by recently opened; nil otherwise.
local function _recentByFacet(fc, bim, base_dir, filter_state, dimension, path)
    local tab_mode = TabViews.rootMode(path)
    local sort_id  = tab_mode and TabViews.getSort(tab_mode) or (select(2, fc:getCollate()))
    if sort_id ~= SortSheet.RECENT_ID then return nil end

    local times, latest, time = SortSheet.recentTimes(), {}, nil
    local function update(key)
        if not latest[key] or time > latest[key] then latest[key] = time end
    end
    local variant, accept = _listingFilter(fc)
    local definition = FilterState.DIMENSIONS[dimension]
    for _i, row in ipairs(MetadataSource.getValidRows(bim, base_dir, filter_state, variant, accept)) do
        time = times[row[1]]
        if time then FilterState.eachFacetValue(row, definition, update) end
    end
    return latest
end

-- Appends to `dirs` one folder per sub-group of the leaf `filter_state`
-- reaches, when sub-grouping applies. Returns the set of group keys listed as
-- folders (their books are not listed again), or nil when the leaf is not
-- split.
local function _appendSubgroupFolders(fc, bim, base_dir, filter_state, collate, dirs, path)
    local dimension = FilterState.subgroupDimension(filter_state)
    if not (dimension and FolderCovers.getSeriesGrouping(FilterState.entryDimension(filter_state))) then
        return nil
    end

    local variant, accept = _listingFilter(fc)
    local counts, firsts = MetadataSource.getValidFacetCounts(
        bim, base_dir, dimension, filter_state, variant, accept)
    local sizes = {}
    for key, count in pairs(counts) do
        if key ~= false then sizes[key] = count end
    end
    local total  = #MetadataSource.getValidRows(bim, base_dir, filter_state, variant, accept)
    local groups = FilterState.selectGroups(sizes, total)

    local values = MetadataSource.getFacetValues(bim, base_dir, dimension, filter_state, false)
    local recent = collate and _recentByFacet(fc, bim, base_dir, filter_state, dimension, path)
    for i, entry in ipairs(values) do
        if groups[entry.key] then
            dirs[#dirs + 1] = collate
                and _facetFolder(fc, base_dir, filter_state, dimension, entry, i,
                                 counts[entry.key], firsts[entry.key], collate, recent)
                or true
        end
    end
    return groups
end

-- Widest secondary text of a listed book, in characters. The list renderer
-- sizes its right-hand column to this text and gives the title what remains,
-- so the text has to stay short whatever the metadata holds.
local CONTEXT_MAX_CHARS = 28

-- Series label of a book: its series name followed by its index.
local function _seriesLabel(row)
    if not row.series or row.series == "" then return nil end
    local suffix = row.series_index and (" #" .. tostring(row.series_index)) or ""
    return Text.truncate(row.series, CONTEXT_MAX_CHARS - #suffix) .. suffix
end

-- Secondary text of a book listed in a leaf: the detail the trail leaves open.
-- Without an author filter it is the first author, with one it is the series,
-- and once the series is fixed too only the index in it remains.
local function _bookContext(row, selected)
    if not selected.author then
        return Text.truncate(Text.formatAuthors(row.authors), CONTEXT_MAX_CHARS)
    end
    if selected.series then
        return row.series_index and "#" .. tostring(row.series_index) or nil
    end
    return _seriesLabel(row)
end

local function _getVirtualList(fc, path, collate)
    local base_dir, filter_state, active_dimension, level = VirtualPath.parse(path)
    if not level then return {}, {} end

    local dirs, files = {}, {}

    -- Every document under base_dir, as the cached scan lists them.
    if level == "flat" then
        for _i, fullpath in ipairs(LibraryScan.getDocumentList(base_dir)) do
            local fname = fullpath:match("[^/]*$")
            local attr  = lfs.attributes(fullpath)
            if attr and attr.mode == "file" and fc:show_file(fname, fullpath) then
                files[#files + 1] = fc:getListItem(path, fname, fullpath, attr, collate)
            end
        end
        return dirs, files
    end

    if level == "root" then
        for i, dimension in ipairs(FilterState.ORDERED_DIMENSIONS) do
            local text  = _("Browse by") .. " " .. DIM_LABELS[dimension]
            local vpath = VirtualPath.buildDimList(base_dir, nil, dimension)
            if collate then
                local item = fc:getListItem(nil, text, vpath, _fakeAttr(i), collate)
                item.mandatory = nil
                dirs[#dirs + 1] = item
            else
                dirs[#dirs + 1] = true
            end
        end
        return dirs, files
    end

    -- active_dimension is only ever set at the "dim_list" level (see
    -- VirtualPath.parse's docstring) — at "file_list" it is nil BY DESIGN,
    -- because the trail is already fully resolved.
    if not base_dir then return dirs, files end
    if level == "dim_list" and not active_dimension then return dirs, files end
    _ensureCacheBaseDir(base_dir)

    local ok_bim, bim = pcall(require, "bookinfomanager")
    if not ok_bim or not bim then return dirs, files end

    if level == "dim_list" then
        local values = MetadataSource.getFacetValues(bim, base_dir, active_dimension, filter_state, M.getShowEmpty())

        -- Real (validated) per-group counts and the first books of each group. A row
        -- only counts when its file exists on disk and passes fc:show_file:
        -- the facet counts may include stale bookinfo entries or files the
        -- chooser hides. Groups are matched by entry.key.
        --
        -- Only built when collate is truthy: a falsy collate means the caller
        -- only wants a cheap item COUNT (mirrors FileChooser:getList's own
        -- "collate == nil count only" path in KOReader core).
        local real_counts, real_firsts, recent = {}, {}, nil
        if collate then
            local variant, accept = _listingFilter(fc)
            real_counts, real_firsts = MetadataSource.getValidFacetCounts(
                bim, base_dir, active_dimension, filter_state, variant, accept)
            recent = _recentByFacet(fc, bim, base_dir, filter_state, active_dimension, path)
        end

        for i, entry in ipairs(values) do
            if not collate then
                dirs[#dirs + 1] = true
            else
                -- Skip virtual folders whose every book has been deleted from
                -- disk — showing an empty virtual folder would confuse the
                -- user, even though the bookinfo DB may still hold stale rows.
                local real_count = real_counts[entry.key] or 0
                if real_count > 0 then
                    dirs[#dirs + 1] = _facetFolder(fc, base_dir, filter_state, active_dimension,
                        entry, i, real_count, real_firsts[entry.key], collate, recent)
                end
            end
        end
        return dirs, files
    end

    if level == "file_list" then
        local rows = MetadataSource.getMatchingFiles(bim, base_dir, filter_state)
        -- The dimension being browsed is the last one resolved into the
        -- trail, e.g. browsing Author > "Terry Pratchett" leaves
        -- trail = { {dimension="author", value="Terry Pratchett"} }.
        local trail = filter_state and filter_state.trail or {}
        local leaf_dimension = trail[#trail] and trail[#trail].dimension
        MetadataSource.sortFiles(rows, leaf_dimension)

        local subgroups = _appendSubgroupFolders(fc, bim, base_dir, filter_state, collate, dirs, path)

        for _, row in ipairs(rows) do
            -- Books of a sub-group are listed inside its folder.
            if not (subgroups and subgroups[row.series_key]) then
                local fullpath, fname = row[1], row[2]
                -- lfs.attributes() is needed here: FC requires the attr table to
                -- build each list item, and it doubles as a stale-entry filter.
                local attr = lfs.attributes(fullpath)
                if attr and attr.mode == "file" and fc:show_file(fname, fullpath) then
                    local item = fc:getListItem(path, fname, fullpath, attr, collate)
                    -- Forward metadata from the resolved row so CoverBrowser and
                    -- list-view renderers can display title/author/series
                    -- without re-reading the sidecar.
                    if row.title or row.authors or row.series then
                        item.doc_props = {
                            display_title = row.title,
                            authors       = row.authors,
                            series        = row.series,
                            series_index  = row.series_index,
                        }
                    end
                    if collate then
                        -- The row keeps the file's own text for the detailed list.
                        item.file_mandatory = item.mandatory
                        item.mandatory = _bookContext(row, filter_state.selected) or item.mandatory
                    end
                    files[#files + 1] = item
                end
            end
        end
        return dirs, files
    end

    return dirs, files
end

-- ---------------------------------------------------------------------------
-- FileChooser patches
-- ---------------------------------------------------------------------------

local _patched_genitp     = false
local _patched_genit      = false
local _patched_refresh    = false
local _patched_menusel    = false
local _patched_menuhold   = false
local _patched_mandatory  = false
local _patched_realpath   = false
local _patched_showdialog = false

local _orig_genItemTableFromPath = nil
local _orig_genItemTable         = nil
local _orig_refreshPath          = nil
local _orig_onMenuSelect         = nil
local _orig_onMenuHold           = nil
local _orig_getMenuItemMandatory = nil
local _orig_realpath             = nil
local _orig_showFileDialog       = nil

local function _installPatches()
    local FileChooser = require("ui/widget/filechooser")
    local BD          = require("ui/bidi")

    -- Resolve once; avoids require("ffi") on every folder navigation.
    _is_windows = (require("ffi").os == "Windows")

    if not _patched_genitp then
        _patched_genitp = true
        _orig_genItemTableFromPath = FileChooser.genItemTableFromPath
        local orig = _orig_genItemTableFromPath
        FileChooser.genItemTableFromPath = function(fc, path)
            if VirtualPath.isVirtual(path) then
                local collate = fc:getCollate()
                local dirs, fls = _getVirtualList(fc, path, collate)
                -- Virtual listings never hit the filesystem, so they count as readable.
                return fc:genItemTable(dirs, fls, path), true
            end
            return orig(fc, path)
        end
    end

    if not _patched_genit then
        _patched_genit = true
        _orig_genItemTable = FileChooser.genItemTable
        local orig = _orig_genItemTable
        FileChooser.genItemTable = function(fc, dirs, fls, path)
            if path == nil then
                return orig(fc, dirs, fls, path)
            end
            if not VirtualPath.isVirtual(path) then
                local t = orig(fc, dirs, fls, path)
                if t[1] and t[1].path and t[1].path:find("/..$") then
                    t[1].path = path .. "/.."
                end
                return t
            end

            -- The list of a tab (Authors/Series/Tags) follows that tab's own
            -- sort. Other folders and books follow the collate chosen in the
            -- file browser, as in a real folder. A series keeps its reading
            -- order (series index), set by sortFiles.
            local _b, filter_state, _d, level = VirtualPath.parse(path)
            local tab_mode = TabViews.rootMode(path)
            if tab_mode then
                if #dirs > 1 then table.sort(dirs, TabViews.dirSorter(fc, tab_mode)) end
            elseif level == "dim_list" or level == "file_list" or level == "flat" then
                local collate, collate_id = fc:getCollate()
                local reverse = G_reader_settings:isTrue("reverse_collate")
                local trail   = filter_state and filter_state.trail or {}
                local leaf    = trail[#trail] and trail[#trail].dimension
                if (level == "file_list" or level == "flat") and leaf ~= "series" and #fls > 1 then
                    table.sort(fls, fc:getSortingFunction(collate, reverse))
                end
                if #dirs > 1 then
                    -- A collate that cannot sort metadata folders keeps them by name.
                    table.sort(dirs, SortSheet.sortsFacetFolders(collate_id)
                        and fc:getSortingFunction(collate, reverse)
                        or fc:getSortingFunction(fc.collates.strcoll))
                end
            end

            local item_table = {}
            for _, d in ipairs(dirs) do item_table[#item_table + 1] = d end
            for _, f in ipairs(fls)  do item_table[#item_table + 1] = f end

            local up_path = VirtualPath.parentOf(path)
            local hide_up = fc._browse_by_meta_entry_path == path
            if not hide_up and path ~= "/" then
                table.insert(item_table, 1, {
                    text     = BD.mirroredUILayout() and BD.ltr("../ \u{2B06}") or "\u{2B06} ../",
                    path     = up_path,
                    is_go_up = true,
                })
            end

            if _is_windows then
                for _, v in ipairs(item_table) do
                    if v.text then
                        v.text = ffiUtil.multiByteToUTF8(v.text) or ""
                    end
                end
            end

            return item_table
        end
    end

    if not _patched_refresh then
        _patched_refresh = true
        _orig_refreshPath = FileChooser.refreshPath
        local orig = _orig_refreshPath
        FileChooser.refreshPath = function(fc)
            -- Listing the path already shown picks up files changed on disk,
            -- so what depends on them is checked again; moving to another
            -- path keeps it. Metadata changes are caught by MetadataSource.
            if fc._sui_listed_path == fc.path then MetadataSource.clearListings() end
            fc._sui_listed_path = fc.path
            return orig(fc)
        end
    end

    if not _patched_menusel then
        _patched_menusel = true
        _orig_onMenuSelect = FileChooser.onMenuSelect
        local orig = _orig_onMenuSelect
        FileChooser.onMenuSelect = function(fc, item)
            if item and item.path and VirtualPath.isVirtual(item.path) then
                if item.is_go_up and M.getPathLevel(fc.path) == "dim_list" then
                    local FM = _getFileManager()
                    M.exitToNormal(fc, FM and FM.instance)
                    return true
                end
                -- No remembered position: the folder opens on page 1.
                fc.path_items[item.path] = nil
                fc:changeToPath(item.path)
                return true
            end
            return orig(fc, item)
        end
    end

    if not _patched_mandatory then
        _patched_mandatory = true
        _orig_getMenuItemMandatory = FileChooser.getMenuItemMandatory
        local orig = _orig_getMenuItemMandatory
        local T    = ffiUtil.template
        FileChooser.getMenuItemMandatory = function(fc, item, collate)
            if item.nb_sub_files then
                return T("%1 \u{F016}", item.nb_sub_files)
            end
            return orig(fc, item, collate)
        end
    end

    if not _patched_realpath then
        _patched_realpath = true
        _orig_realpath = ffiUtil.realpath
        local orig = _orig_realpath
        ffiUtil.realpath = function(path)
            if path and path ~= "/" and path:sub(-1) == "/" then
                path = path:sub(1, -2)
            end
            if path and VirtualPath.isVirtual(path) then
                if path:sub(-3) == "/.." then
                    return VirtualPath.parentOf(path:sub(1, -4))
                end
                return path
            end
            return orig(path)
        end
    end

    if not _patched_showdialog then
        _patched_showdialog = true
        _orig_showFileDialog = FileChooser.showFileDialog
        local orig = _orig_showFileDialog
        FileChooser.showFileDialog = function(fc, item)
            if item and item.path and VirtualPath.isVirtual(item.path) then
                fc.book_props = nil
                -- In mosaic/grid mode (display_mode_type == "mosaic") the
                -- cover picker makes no sense, so leaf long-press only offers
                -- "Create collection". In list mode the full context menu
                -- (onMenuHold below) fires first and showFileDialog is never
                -- reached for leaf items; this branch handles the mosaic path.
                if item.is_virtual_meta_leaf then
                    local _b, filter_state = VirtualPath.parse(item.path)
                    local trail = filter_state.trail
                    local last  = trail[#trail]
                    -- "no value" leaf: long-press disabled (no meaningful name).
                    if not last or last.value == false then return true end
                    _createCollectionFromVirtualFolder(item.path)
                end
                -- Non-leaf virtual items (dim-root folders such as "Authors")
                -- still return true silently — no sensible action to offer.
                return true
            end
            return orig(fc, item)
        end
    end

    if not _patched_menuhold then
        _patched_menuhold = true
        _orig_onMenuHold = FileChooser.onMenuHold
        local orig = _orig_onMenuHold
        FileChooser.onMenuHold = function(fc, item)
            -- Intercept long-press on any virtual meta leaf in list/list-image
            -- modes. In mosaic/grid mode this handler is not reached for
            -- folder items — CoverBrowser routes those through showFileDialog
            -- instead (handled above).
            if item and item.path and item.is_virtual_meta_leaf then
                local folder_name = (item.text or item.path:match("([^/]+)$") or ""):gsub("/$", "")
                local _b, filter_state = VirtualPath.parse(item.path)
                local trail = filter_state.trail
                local last  = trail[#trail]
                -- "no value" leaf: long-press disabled (no meaningful name).
                if not last or last.value == false then return true end

                local items = {}
                local sheet
                -- The cover picker is hidden in quad mosaic mode, where the
                -- grid always picks covers itself.
                local in_list_view    = fc and fc.display_mode_type == "list"
                local effective_style = FolderCovers.resolveStyle(fc, item.path, item)
                if effective_style ~= "quad" or in_list_view then
                    items[#items + 1] = {
                        text      = _("Set folder cover"),
                        sui_icon  = "cover",
                        keep_open = true,
                        chevron   = true,
                        callback  = function() M.openVirtualCoverPicker(item.path, fc, sheet) end,
                    }
                end
                items[#items + 1] = {
                    text      = _("Create collection"),
                    sui_icon  = "collections",
                    keep_open = true,
                    chevron   = true,
                    callback  = function() _createCollectionFromVirtualFolder(item.path, sheet) end,
                }

                local ActionSheet = require("engines/sui_action_sheet")
                sheet = ActionSheet.show{
                    name       = "sui_win_virtual_folder_actions",
                    title      = folder_name,
                    icon       = "folder",
                    flow       = true,
                    auto_close = true,
                    sections   = { ActionSheet.list(items) },
                }
                return true
            end
            return orig(fc, item)
        end
    end
end

local function _removePatches()
    local ok_fc, FileChooser = pcall(require, "ui/widget/filechooser")
    if not ok_fc or not FileChooser then return end

    if _patched_genitp and _orig_genItemTableFromPath then
        FileChooser.genItemTableFromPath = _orig_genItemTableFromPath
        _orig_genItemTableFromPath = nil ; _patched_genitp = false
    end
    if _patched_genit and _orig_genItemTable then
        FileChooser.genItemTable = _orig_genItemTable
        _orig_genItemTable = nil ; _patched_genit = false
    end
    if _patched_refresh and _orig_refreshPath then
        FileChooser.refreshPath = _orig_refreshPath
        _orig_refreshPath = nil ; _patched_refresh = false
    end
    if _patched_menusel and _orig_onMenuSelect then
        FileChooser.onMenuSelect = _orig_onMenuSelect
        _orig_onMenuSelect = nil ; _patched_menusel = false
    end
    if _patched_menuhold and _orig_onMenuHold then
        FileChooser.onMenuHold = _orig_onMenuHold
        _orig_onMenuHold = nil ; _patched_menuhold = false
    end
    if _patched_mandatory and _orig_getMenuItemMandatory then
        FileChooser.getMenuItemMandatory = _orig_getMenuItemMandatory
        _orig_getMenuItemMandatory = nil ; _patched_mandatory = false
    end
    if _patched_realpath and _orig_realpath then
        ffiUtil.realpath = _orig_realpath
        _orig_realpath = nil ; _patched_realpath = false
    end
    if _patched_showdialog and _orig_showFileDialog then
        FileChooser.showFileDialog = _orig_showFileDialog
        _orig_showFileDialog = nil ; _patched_showdialog = false
    end
end

-- ---------------------------------------------------------------------------
-- FileManager safety patches
-- ---------------------------------------------------------------------------

local _orig_createFolder          = nil
local _orig_setHome               = nil
local _orig_getPlusDialogButtons  = nil
local _patched_fm_safety          = false

-- Fields of the file manager that read the current folder when called without
-- one; in the flat view they are given the folder it lists.
local _FOLDER_ACTIONS = { "pasteFileFromClipboard", "setHome" }

-- Wraps a menu callback so the folder actions it runs act on `folder`.
local function _onFolder(fm, folder, fn)
    return function(...)
        local saved = {}
        for _i, name in ipairs(_FOLDER_ACTIONS) do
            saved[name] = rawget(fm, name)
            local action = fm[name]
            fm[name] = function(self, path, ...) return action(self, path or folder, ...) end
        end
        local ok, err = pcall(fn, ...)
        for _i, name in ipairs(_FOLDER_ACTIONS) do fm[name] = saved[name] end
        if not ok then error(err, 0) end
    end
end

-- Buttons of the file manager menu in the flat view: built for the folder the
-- view lists, without "New folder", whose folder the view would not show.
local function _flatPlusDialogButtons(fm)
    local fc      = fm.file_chooser
    local virtual = fc.path
    local folder  = VirtualPath.getBaseDir(virtual)
    fc.path = folder
    local ok, title, buttons = pcall(_orig_getPlusDialogButtons, fm)
    fc.path = virtual
    if not ok then error(title, 0) end

    local new_folder = require("gettext")("New folder")
    for i = #buttons, 1, -1 do
        local row = buttons[i]
        local count = #row
        for j = count, 1, -1 do
            local btn = row[j]
            if btn.text == new_folder then
                table.remove(row, j)
            else
                if btn.callback then btn.callback = _onFolder(fm, folder, btn.callback) end
                if btn.hold_callback then btn.hold_callback = _onFolder(fm, folder, btn.hold_callback) end
            end
        end
        if count > 0 and #row == 0 then table.remove(buttons, i) end
    end
    return title, buttons
end

local function _installFMSafetyPatches()
    if _patched_fm_safety then return end
    local FM = _getFileManager()
    if not FM then return end
    _patched_fm_safety = true

    _orig_createFolder = FM.createFolder
    FM.createFolder = function(fm)
        if fm.file_chooser and VirtualPath.isVirtual(fm.file_chooser.path) then return end
        _orig_createFolder(fm)
    end

    _orig_setHome = FM.setHome
    FM.setHome = function(fm, path)
        local target = path or (fm.file_chooser and fm.file_chooser.path)
        if target and VirtualPath.isVirtual(target) then return end
        _orig_setHome(fm, path)
    end

    _orig_getPlusDialogButtons = FM.getPlusDialogButtons
    FM.getPlusDialogButtons = function(fm)
        if fm.file_chooser and VirtualPath.isFlat(fm.file_chooser.path) then
            return _flatPlusDialogButtons(fm)
        end
        return _orig_getPlusDialogButtons(fm)
    end
end

local function _removeFMSafetyPatches()
    if not _patched_fm_safety then return end
    local FM = _getFileManager()
    if FM then
        if _orig_createFolder then FM.createFolder = _orig_createFolder end
        if _orig_setHome      then FM.setHome      = _orig_setHome      end
        if _orig_getPlusDialogButtons then FM.getPlusDialogButtons = _orig_getPlusDialogButtons end
    end
    _orig_createFolder         = nil
    _orig_setHome              = nil
    _orig_getPlusDialogButtons = nil
    _patched_fm_safety = false
end

-- ---------------------------------------------------------------------------
-- FileManager.updateTitleBarPath patch
-- ---------------------------------------------------------------------------

local _orig_updateTitleBarPath = nil
local _patched_tb_path = false

local function _getVirtualSubtitle(path)
    if not VirtualPath.isVirtual(path) then return nil end
    local base_dir, filter_state, active_dimension, level = VirtualPath.parse(path)
    if level == "flat" then
        if base_dir == LibraryScan.resolveHomeDir() then return _("All Books") end
        return base_dir:match("[^/]+$") or base_dir
    end
    local trail = filter_state.trail
    local last  = trail[#trail]
    if last then
        return VirtualPath.displayValue(last.value)
    end
    if active_dimension then return DIM_LABELS[active_dimension] end
    return nil
end

-- Display name of the innermost level of a virtual path; nil for real paths.
function M.getPathLabel(path)
    return _getVirtualSubtitle(path)
end

local function _installTitleBarPathPatch()
    if _patched_tb_path then return end
    local FM = _getFileManager()
    if not FM then return end
    _patched_tb_path = true

    _orig_updateTitleBarPath = FM.updateTitleBarPath
    local orig = _orig_updateTitleBarPath
    FM.updateTitleBarPath = function(fm, path)
        local sub = _getVirtualSubtitle(path)
        if sub then
            orig(fm, VirtualPath.getBaseDir(path))
            local SP = _getSuiPatches()
            if SP and SP.setFMPathBase then
                SP.setFMPathBase(sub, fm)
            elseif fm.title_bar and fm.title_bar.setSubTitle then
                fm.title_bar:setSubTitle(sub)
            end
            return
        end
        return orig(fm, path)
    end
    FM.onPathChanged = FM.updateTitleBarPath
end

local function _removeTitleBarPathPatch()
    if not _patched_tb_path then return end
    local FM = _getFileManager()
    if FM and _orig_updateTitleBarPath then
        FM.updateTitleBarPath = _orig_updateTitleBarPath
        FM.onPathChanged      = _orig_updateTitleBarPath
    end
    _orig_updateTitleBarPath = nil
    _patched_tb_path = false
end

-- ---------------------------------------------------------------------------
-- Public install / uninstall / reset
-- ---------------------------------------------------------------------------

function M.install()
    local ok, err = pcall(function()
        _installPatches()
        _installFMSafetyPatches()
        _installTitleBarPathPatch()
        SortSheet.install()
        TabViews.install()
    end)
    if not ok then
        logger.warn("sui_library_browse: install error:", tostring(err))
    end
end

function M.uninstall()
    -- Before _removePatches, which puts back the refreshPath it found first.
    pcall(TabViews.uninstall)
    pcall(_removePatches)
    pcall(_removeFMSafetyPatches)
    pcall(_removeTitleBarPathPatch)
    pcall(SortSheet.uninstall)
    MetadataSource.clearCache()
    _last_base_dir = nil
    _FM_cache   = nil
    _SP_cache   = nil
    _SP_tried   = false
    _is_windows = nil
end

function M.reset()
    MetadataSource.clearCache()
    _last_base_dir = nil
end

Memory.onReset(M.reset)

return M
