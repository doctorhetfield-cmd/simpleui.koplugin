-- sui_collection_views.lua — Simple UI
-- View of the collections list, chosen on the Collections tab as the view of
-- the Authors / Series / Tags lists is (stored by sui_tab_views). The detailed
-- list without images is the list's own rows (sui_collection_rows); the other
-- views lay it out with the CoverBrowser's mosaic or list, each collection
-- drawn as a virtual folder whose cover is made of its books, in the
-- collection's order. A list in select mode always keeps its rows.
--
--   CollectionViews.MODE               -- tab id of the collections list
--   CollectionViews.getView()          -- view of the list, an id of TabViews.VIEWS
--   CollectionViews.setView(view)      -- stores it and rebuilds the open lists in it
--   CollectionViews.usesPerPage()      -- whether the chosen view has items per page
--   CollectionViews.apply(menu)        -- lays out a collections list in the view

local TabViews       = require("features/library/sui_tab_views")
local CollectionRows = require("features/library/sui_collection_rows")

local M = {}

M.MODE = "collections"

-- The view drawn by the list's own rows.
local ROWS_VIEW = "list_only_meta"

-- Prefix of the path of a collection drawn as a folder; only a key.
local PATH_PREFIX = ".simpleui-collection/"

-- Menu methods a cover view replaces, restored for the rows.
local LAYOUT_METHODS = { "updateItems", "onCloseWidget", "_recalculateDimen", "_updateItemsBuildUI" }

function M.getView()
    return TabViews.getView(M.MODE)
end

function M.usesPerPage()
    local view = M.getView()
    return TabViews.isListView(view) and (view ~= ROWS_VIEW or CollectionRows.isActive())
end

-- Book paths of a collection in its order; books without one go last, by path.
local function _bookPaths(name)
    local books = {}
    for _file, book in pairs(require("readcollection").coll[name] or {}) do books[#books + 1] = book end
    table.sort(books, function(a, b)
        if a.order ~= b.order then
            if not a.order then return false end
            if not b.order then return true end
            return a.order < b.order
        end
        return a.file < b.file
    end)
    local paths = {}
    for i, book in ipairs(books) do paths[i] = book.file end
    return paths
end

-- Gives every collection of the list the fields of a virtual folder; the book
-- count goes in the form a folder's badge reads. An entry the manager updated
-- since (it rewrites the count of a changed collection) is read again.
local function _asFolders(item_table)
    for _i, entry in ipairs(item_table or {}) do
        if entry.name and (not entry.cover_paths or entry.mandatory ~= entry._sui_mandatory) then
            local paths = _bookPaths(entry.name)
            entry.path                 = PATH_PREFIX .. entry.name
            entry.is_virtual_meta_leaf = true
            entry.cover_paths          = paths
            entry.virtual_leaf_count   = #paths
            entry.nb_sub_files         = #paths
            entry.mandatory            = #paths .. " \u{F016}"
            entry._sui_mandatory       = entry.mandatory
        end
    end
end

local function _coverUpdateItems(menu, ...)
    _asFolders(menu.item_table)
    if menu.display_mode_type == "list" then menu.files_per_page = CollectionRows.getPerPage() end
    return require("covermenu").updateItems(menu, ...)
end

-- The cover view `menu` is shown in, or nil for its rows.
local function _coverView(menu)
    local view    = M.getView()
    local manager = menu._manager
    if view == ROWS_VIEW or (manager and manager.selected_collections) then return nil end
    local cb = manager and manager.ui and manager.ui.coverbrowser
    return cb and view, cb
end

function M.apply(menu)
    if not menu._sui_coll_layout then
        local saved = {}
        for _i, key in ipairs(LAYOUT_METHODS) do saved[key] = rawget(menu, key) or false end
        menu._sui_coll_layout = saved
    end
    local view, cb = _coverView(menu)
    if not view then
        for key, fn in pairs(menu._sui_coll_layout) do menu[key] = fn or nil end
        menu.display_mode_type = nil
        return
    end
    local mosaic = view:sub(1, 7) == "mosaic_"
    local Layout = require(mosaic and "mosaicmenu" or "listmenu")
    menu.updateItems         = _coverUpdateItems
    menu.onCloseWidget       = require("covermenu").onCloseWidget
    menu._recalculateDimen   = Layout._recalculateDimen
    menu._updateItemsBuildUI = Layout._updateItemsBuildUI
    cb.initGrid(menu, view)
    menu._do_hint_opened = false
    if mosaic then
        menu._do_cover_images        = view ~= "mosaic_text"
        menu._do_center_partial_rows = true
    else
        menu._do_cover_images  = true
        menu._do_filename_only = view == "list_image_filename"
    end
end

function M.setView(view)
    TabViews.setView(M.MODE, view)
    -- The manager lists its collections again, from fresh entries.
    CollectionRows.eachOpenList(function(list)
        M.apply(list)
        list.page = 1
        list._manager:updateCollListItemTable(true)
    end)
end

return M
