-- sui_folder_cover_dialog.lua — Simple UI
-- Folder buttons of the file dialog: the cover options of a folder, and a
-- collection made from it.

local UIManager      = require("ui/uimanager")
local CoverFinder    = require("features/library/sui_cover_finder")
local CoverOverrides = require("features/library/sui_cover_overrides")
local GroupActions   = require("features/library/sui_group_actions")
local Plan           = require("features/library/sui_folder_cover_plan")
local Settings       = require("features/library/sui_foldercovers_settings")
local _              = require("infra/sui_i18n").translate

local M = {}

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

-- Cover picker for real filesystem folders; a page of `parent` when given.
local function _openFolderCoverPicker(dir_path, menu, BookInfoManager, parent)
    local books     = {}
    _collectBooks(menu, dir_path, 0, Plan.coverDepth(dir_path), books)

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
local function _showFolderCoverOptions(file, fc, BookInfoManager, on_changed, show_page)
    local ActionSheet      = require("engines/sui_action_sheet")
    local FolderCoverImage = require("features/library/sui_folder_cover_image")
    local sheet

    local function changed()
        on_changed()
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
        if not (Plan.resolveStyle(fc, file) == "quad" and fc.display_mode_type ~= "list") then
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
        local deep = Settings.getDeepSearch(file)
        rows[#rows + 1] = {
            text      = _("Search all subfolders"),
            toggle    = deep,
            keep_open = true,
            callback  = function()
                Settings.setDeepSearch(file, not deep)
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

-- What a file dialog on the folder `file` acts on: the chooser, the folder's
-- entry on its page, and whether it is a series group or a virtual leaf.
local function _target(FileManager, file)
    local fc = FileManager.instance and FileManager.instance.file_chooser
    local entry
    for _, it in ipairs(fc and fc.item_table or {}) do
        if it.path == file then entry = it; break end
    end
    local SG = Plan.seriesGrouping()
    local is_series = entry and entry.is_series_group or SG and SG.hasGroup(file)
    return fc, entry, is_series, entry and entry.is_virtual_meta_leaf
end

-- Adds the folder cover and "Create collection" buttons to the FM file dialog.
-- `on_changed()` runs when what sets a cover changes.
function M.install(BookInfoManager, on_changed)
    local ok_fm, FileManager = pcall(require, "apps/filemanager/filemanager")
    if not ok_fm or not FileManager then return end

    -- Real folders: "Folder cover", a page of cover options. Series groups and
    -- virtual leaves: "Set folder cover", hidden in quad mode (auto-selected).
    FileManager:addFileDialogButtons("simpleui_fc_cover",
        function(file, is_file, _book_props, _close, show_page)
            if is_file then return nil end
            if not Settings.isEnabled() then return nil end

            local fc, item_entry, is_virtual_series, is_virtual_meta = _target(FileManager, file)

            if not (is_virtual_series or is_virtual_meta) then
                if not fc then return nil end
                return {{
                    text      = _("Folder cover"),
                    sui_icon  = "cover",
                    chevron   = true,
                    keep_open = true,
                    callback  = function()
                        _showFolderCoverOptions(file, fc, BookInfoManager, on_changed, show_page)
                    end,
                }}
            end

            local effective_style = Plan.resolveStyle(fc, file, item_entry)
            local in_list_view    = fc and fc.display_mode_type == "list"
            if effective_style == "quad" and not in_list_view then return nil end

            return {{
                text = _("Set folder cover"),
                callback = function()
                    if fc and fc.file_dialog then UIManager:close(fc.file_dialog) end
                    if not fc then return end
                    if is_virtual_series then
                        local SG = Plan.seriesGrouping()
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
            if not Settings.isEnabled() then return nil end

            local fc, item_entry, is_virtual_series, is_virtual_meta = _target(FileManager, file)

            -- Virtual author/series/tag leaves use the library-browse hold path.
            if is_virtual_meta then return nil end

            if is_virtual_series then
                local SG = Plan.seriesGrouping()
                if not (SG and SG.isEnabled()) then return nil end
                local series_name = (item_entry and item_entry.text) or ""
                return {{
                    text = _("Create collection"),
                    callback = function()
                        if fc and fc.file_dialog then UIManager:close(fc.file_dialog) end
                        SG.createCollection(file, series_name)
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
                    if fc and fc.file_dialog then UIManager:close(fc.file_dialog) end
                    GroupActions.createCollection{
                        suggested_name         = folder_name,
                        connect_folder         = file,
                        connect_subfolders     = Settings.getRecursiveCover(),
                        connect_scan_on_show   = true,
                    }
                end,
            }}
        end
    )
end

function M.uninstall()
    local ok_fm, FileManager = pcall(require, "apps/filemanager/filemanager")
    if not ok_fm or not FileManager then return end
    FileManager:removeFileDialogButtons("simpleui_fc_cover")
    FileManager:removeFileDialogButtons("simpleui_fc_create_collection")
    -- Legacy id from earlier builds.
    FileManager:removeFileDialogButtons("simpleui_fc_series_collection")
end

return M
