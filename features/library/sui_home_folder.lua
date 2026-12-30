-- sui_home_folder.lua — Simple UI
-- The library's home folder: its name, its change and its lock. Reads and
-- writes KOReader's own settings (home_dir, lock_home_folder), so its menus
-- show the same state.
--
-- Public API
--   HomeFolder.get() -> string|nil    path of the home folder, nil when unset
--   HomeFolder.label() -> string      its name, or "Not set"
--   HomeFolder.set(path)              change it and show it in the library
--   HomeFolder.isLocked() -> boolean
--   HomeFolder.setLocked(on)          no effect without a home folder
--   HomeFolder.choose(on_done)        show the folder chooser; on_done()
--                                     (optional) runs after a change

local _ = require("infra/sui_i18n").translate

local M = {}

-- Live file manager, or nil inside a book.
local function fileManager()
    local FM = package.loaded["apps/filemanager/filemanager"]
    return FM and FM.instance
end

function M.get()
    local home = G_reader_settings:readSetting("home_dir")
    if home and home ~= "" then return home end
end

function M.label()
    local home = M.get()
    if not home then return _("Not set") end
    return home:gsub("/+$", ""):match("([^/]+)$") or "/"
end

function M.set(path)
    local fm = fileManager()
    local RUI = package.loaded["apps/reader/readerui"]
    local ui = fm or (RUI and RUI.instance)
    -- Reads the previous home folder from the setting, so it runs first.
    if ui and ui.folder_shortcuts then ui.folder_shortcuts:updateShortcut("home_dir", path) end
    G_reader_settings:saveSetting("home_dir", path)
    -- A saved Authors/Series/Tags view belongs to the previous folder.
    require("features/library/sui_library_browse").setSavedMode("normal")
    if fm and fm.file_chooser then
        fm.file_chooser._browse_by_meta_entry_path = nil
        -- Going home does not list again the folder already shown, whose
        -- parent entry the lock now hides.
        if M.isLocked() and fm.file_chooser.path == path then fm.file_chooser:refreshPath() end
        require("features/sui_quickactions").goLibraryHome(fm)
    end
end

function M.isLocked()
    return G_reader_settings:isTrue("lock_home_folder")
end

function M.setLocked(on)
    if not M.get() then return end
    G_reader_settings:saveSetting("lock_home_folder", on and true or false)
    local fm = fileManager()
    local fc = fm and fm.file_chooser
    if not fc then return end
    -- Only the listing of a real folder depends on the lock.
    local in_series = fc.item_table and fc.item_table._sg_is_series_view
    if in_series or require("features/library/sui_virtual_path").isVirtual(fc.path) then return end
    fc:refreshPath()
    fm:updateTitleBarPath(fc.path)
end

-- Folder chooser that lists the parent entry in the locked home folder too.
local _Chooser
local function chooserClass()
    if _Chooser then return _Chooser end
    local BD          = require("ui/bidi")
    local PathChooser = require("ui/widget/pathchooser")
    _Chooser = PathChooser:extend{
        select_directory = true,
        select_file      = false,
        show_files       = false,
        -- Window hooks: the screen beneath stays open, and closing the chooser
        -- opens none.
        _sui_keep_homescreen          = true,
        _navbar_closing_intentionally = true,
    }
    function _Chooser:genItemTable(dirs, files, path)
        local items = PathChooser.genItemTable(self, dirs, files, path)
        if not path or path == "/" then return items end
        for _i, item in ipairs(items) do
            if item.is_go_up then return items end
        end
        -- Below the entry that chooses the current folder.
        table.insert(items, 2, {
            text     = BD.mirroredUILayout() and BD.ltr("../ \u{2B06}") or "\u{2B06} ../",
            path     = path .. "/..",
            is_go_up = true,
        })
        return items
    end
    return _Chooser
end

-- Folder the chooser opens at: the home folder, or the device's own.
local function startPath()
    local lfs = require("libs/libkoreader-lfs")
    local home, default = M.get(), require("device").home_dir
    if home and lfs.attributes(home, "mode") == "directory" then return home end
    if default and lfs.attributes(default, "mode") == "directory" then return default end
    return "/"
end

function M.choose(on_done)
    require("ui/uimanager"):show(chooserClass():new{
        path      = startPath(),
        onConfirm = function(path)
            M.set(path)
            if on_done then on_done() end
        end,
    })
end

return M
