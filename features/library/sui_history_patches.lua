-- sui_history_patches.lua — SimpleUI
-- Hooks on the file manager history: books and folders hidden from it and the hold
-- dialog.

local UIManager   = require("ui/uimanager")
local ffiUtil     = require("ffi/util")
local _           = require("infra/sui_i18n").translate
local HookState   = require("infra/sui_hook_state")
local VirtualPath = require("features/library/sui_virtual_path")

local M = {}

-- ---------------------------------------------------------------------------
-- Hidden history books
-- KOReader's History leaves out the books hidden from the history
-- (modules/sui_module_books_shared.lua), and its filter counts do not count them.
-- ---------------------------------------------------------------------------
local HIDDEN_HISTORY_STATE = "_simpleui_hidden_history"
local HISTORY_MODULE       = "apps/filemanager/filemanagerhistory"

local HIDE_HISTORY_ROW     = "sui_hide_history"
local HIDE_FOLDER_ROW      = "sui_hide_history_folder"

-- Long-press row of the History list: hides the book and updates the list.
local function _hideHistoryRow(FMH, SH)
    return function(file, is_file)
        if not is_file or SH.isHiddenEntry({ file = file }) then return nil end
        return {{
            text     = _("Hide from history"),
            sui_icon = "hide",
            callback = function()
                SH.setHidden({ file = file }, true)
                local menu = FMH.getMenuInstance()
                if not menu then return end
                if menu.file_dialog then UIManager:close(menu.file_dialog) end
                if menu._manager then menu._manager:updateItemTable() end
            end,
        }}
    end
end

-- Long-press row of a real folder of the file browser: hides or shows the
-- folder's books in the history.
local function _hideFolderRow(SH)
    return function(file, is_file, _book_props, close)
        if is_file or not file or VirtualPath.isVirtual(file) then return nil end
        local folder = ffiUtil.realpath(file)
        if not folder then return nil end
        local hidden = SH.isHiddenFolder(folder)
        return {{
            text     = hidden and _("Show folder in history") or _("Hide folder from history"),
            sui_icon = hidden and "show" or "hide",
            callback = function()
                SH.setHiddenFolder(folder, not hidden)
                if close then return close() end
                -- KOReader's own dialog passes no close callback.
                local FileManager = package.loaded["apps/filemanager/filemanager"]
                local fc = FileManager and FileManager.instance and FileManager.instance.file_chooser
                if fc and fc.file_dialog then UIManager:close(fc.file_dialog) end
            end,
        }}
    end
end

function M.patchHiddenHistory(plugin)
    local ok, FMH = pcall(require, HISTORY_MODULE)
    local state = ok and FMH and HookState.acquire(FMH, HIDDEN_HISTORY_STATE, plugin)
    if not state then return end
    local SH = require("modules/sui_module_books_shared")

    -- updateItemTable (also the one display modes install) resets self.count,
    -- then per entry calls isItemMatch and adds the entry to its status count.
    -- A hidden entry is left out and taken off "all" and its status count.
    local orig_match
    orig_match = HookState.add(state, FMH, "isItemMatch", function(self, item)
        if not SH.isHiddenEntry(item) then return orig_match(self, item) end
        local count = self.count
        if count then
            count.all = count.all - 1
            if self.statuses_fetched and count[item.status] then
                count[item.status] = count[item.status] - 1
            end
        end
        return false
    end)

    local ok_fm, FileManager = pcall(require, "apps/filemanager/filemanager")
    if ok_fm and FileManager then
        FileManager.addFileDialogButtons(FMH, HIDE_HISTORY_ROW, _hideHistoryRow(FMH, SH))
        FileManager:addFileDialogButtons(HIDE_FOLDER_ROW, _hideFolderRow(SH))
    end
end

function M.unpatchHiddenHistory(plugin)
    local FMH = package.loaded[HISTORY_MODULE]
    if not (FMH and HookState.release(FMH, HIDDEN_HISTORY_STATE, plugin, true)) then return end
    local FileManager = package.loaded["apps/filemanager/filemanager"]
    if FileManager then
        FileManager.removeFileDialogButtons(FMH, HIDE_HISTORY_ROW)
        FileManager:removeFileDialogButtons(HIDE_FOLDER_ROW)
    end
end

-- patchHistoryMenuHold
-- Wraps FileManagerHistory.onMenuHold so that CoverBrowser's injected
-- "Refresh cached book information" (and sibling) buttons do not crash when
-- booklist_menu has been nilled by its close_callback before the button fires.
--
-- Root cause: CoverBrowser.addFileDialogButtons captures the FileManagerHistory
-- *class* as `widget` and calls widget.getMenuInstance() inside each button
-- callback.  getMenuInstance() resolves ui.history.booklist_menu at call time,
-- which is nil if the close_callback already ran (SimpleUI's altered widget
-- lifecycle can trigger this earlier than stock KOReader does).
--
-- Fix: override getMenuInstance() to return the booklist_menu instance that was
-- live at the moment of the hold.  We install a thin wrapper around onMenuHold
-- that captures `self` (= booklist_menu, valid at hold time) and temporarily
-- replaces getMenuInstance with a closure over that reference for the duration
-- of the dialog's lifetime.  The original is restored when the dialog closes.
-- Applied once and reversed in teardownAll.
local HISTORY_HOLD_STATE = "_simpleui_history_hold"

function M.patchHistoryMenuHold(plugin)
    local ok, FMH = pcall(require, "apps/filemanager/filemanagerhistory")
    if not (ok and FMH) then return end
    local state = HookState.acquire(FMH, HISTORY_HOLD_STATE, plugin)
    if not state then return end

    local orig_getMenuInstance = FMH.getMenuInstance
    local orig_onMenuHold      = FMH.onMenuHold

    HookState.add(state, FMH, "onMenuHold", function(bm_self, item)
        -- bm_self is the booklist_menu instance (valid here, may be nil later).
        -- Temporarily override the class-level getMenuInstance so CoverBrowser's
        -- button callbacks resolve to this specific instance instead of going
        -- through ui.history.booklist_menu (which may be nil by then).
        local overridden = false
        if bm_self and orig_getMenuInstance then
            overridden = true
            FMH.getMenuInstance = function()
                return bm_self
            end
        end

        local result = orig_onMenuHold(bm_self, item)

        -- Restore after the dialog is shown.  We do this via a close hook on
        -- the file_dialog so getMenuInstance remains valid for as long as the
        -- dialog is on screen, and is restored the moment it closes.
        if overridden then
            local dlg = bm_self and bm_self.file_dialog
            if dlg then
                local orig_on_close = dlg.onCloseWidget
                dlg.onCloseWidget = function(dlg_self, ...)
                    FMH.getMenuInstance = orig_getMenuInstance
                    if orig_on_close then
                        return orig_on_close(dlg_self, ...)
                    end
                end
            else
                -- No dialog was created (e.g. hold on a non-file item); restore now.
                FMH.getMenuInstance = orig_getMenuInstance
            end
        end

        return result
    end)
end
function M.install(plugin)
    M.patchHistoryMenuHold(plugin)
    M.patchHiddenHistory(plugin)
end

function M.uninstall(plugin)
    M.unpatchHiddenHistory(plugin)
    local FMH = package.loaded["apps/filemanager/filemanagerhistory"]
    if FMH then HookState.release(FMH, HISTORY_HOLD_STATE, plugin, true) end
end

return M
