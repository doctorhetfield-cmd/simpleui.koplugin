-- sui_hold_buttons.lua — SimpleUI
-- Buttons added to the hold dialog of a book, in the library and in the
-- search results: To Be Read, More by <author> and Book statistics.

local UIManager = require("ui/uimanager")
local Text      = require("infra/sui_text")
local _         = require("infra/sui_i18n").translate

local M = {}

local function fileChooser()
    local FM = package.loaded["apps/filemanager/filemanager"]
    return FM and FM.instance and FM.instance.file_chooser
end

local function closeLibraryDialog()
    local chooser = fileChooser()
    if chooser and chooser.file_dialog then UIManager:close(chooser.file_dialog) end
end

local function isBook(file)
    local ok_dr, DocumentRegistry = pcall(require, "document/documentregistry")
    if ok_dr and DocumentRegistry:hasProvider(file) then return true end
    local ok_bl, BookList = pcall(require, "ui/widget/booklist")
    return ok_bl and BookList.hasBookBeenOpened(file)
end

local function tbrRow(TBR, file, _book_props, close_cb)
    if not isBook(file) then return nil end
    return { TBR.genTBRButton(file, close_cb or function()
        closeLibraryDialog()
        local chooser = fileChooser()
        if chooser then chooser:refreshPath() end
    end) }
end

-- Opens the books of the first author. Shown while browsing by author is on
-- and the library holds another book of that author.
local function authorRow(Browse, file, book_props, close_cb)
    if not Browse.isEnabled() then return nil end
    local author = Text.firstLine(book_props and book_props.authors)
    if not author then return nil end
    local count = Browse.getAuthorBookCount(fileChooser(), author)
    if count < 2 then return nil end
    return {{
        text     = string.format(_("More by %s (%d)"), author, count),
        sui_icon = "author",
        callback = function()
            (close_cb or closeLibraryDialog)()
            local fm = require("apps/filemanager/filemanager").instance
            if fm then Browse.navigateToLeaf(fm, "author", author, { origin_file = file }) end
        end,
    }}
end

local function statsRow(StatsLauncher, file, _book_props, close_cb)
    if not isBook(file) then return nil end
    return {{
        text     = _("Book statistics"),
        sui_icon = "chart",
        callback = function()
            (close_cb or closeLibraryDialog)()
            StatsLauncher.open("book", { filepath = file })
        end,
    }}
end

-- In dialog order. `row(module, file, book_props, close_cb)` returns a button
-- row or nil; `close_cb` closes the search results' dialog.
local BUTTONS = {
    { id = "sui_tbr",           module = "modules/sui_module_tbr",              row = tbrRow },
    { id = "sui_browse_author", module = "features/library/sui_library_browse", row = authorRow },
    { id = "sui_book_stats",    module = "screens/sui_stats_launcher",          row = statsRow },
}

local function register()
    local ok_fm, FM = pcall(require, "apps/filemanager/filemanager")
    if not (ok_fm and FM.instance) then return end
    local ok_fs, FileSearcher = pcall(require, "apps/filemanager/filemanagerfilesearcher")
    if ok_fs then
        require("infra/patches/sui_filemanager_patches").patchFileSearcherHold()
    end
    for _i, button in ipairs(BUTTONS) do
        local ok, module = pcall(require, button.module)
        if ok and module then
            local function row(file, is_file, book_props, close_cb)
                return is_file and button.row(module, file, book_props, close_cb) or nil
            end
            FM.instance:addFileDialogButtons(button.id, row)
            -- The method only touches the button list, so it also serves the
            -- search results class.
            if ok_fs then FM.instance.addFileDialogButtons(FileSearcher, button.id, row) end
        end
    end
end

--- Registers the buttons once the file manager is up. Safe to call again.
function M.install()
    UIManager:scheduleIn(0, register)
end

return M
