-- sui_native_dialog_patches.lua — SimpleUI
-- Replaces the KOReader dialogs opened from the file browser, the history and
-- the collections with the SimpleUI ones.

local logger    = require("logger")
local HookState = require("infra/sui_hook_state")

local M = {}

-- ---------------------------------------------------------------------------
-- Action sheets for the file browser's long press
--
-- A long press on a book or a real folder in the file browser opens the
-- shared action sheet (features/library/sui_book_hold_dialog.lua,
-- features/library/sui_folder_hold_dialog.lua) instead of the native file
-- dialog.
--
-- The hook is FileChooser:onMenuHold. The file manager assigns its own
-- showFileDialog and onFileHold to the chooser instance, which shadow
-- anything set on the class; onMenuHold is never overridden per instance.
--
-- Anything a sheet does not handle (virtual folders, selection mode, other
-- choosers) goes to the previous onMenuHold. A sheet that fails to open also
-- falls back to it.
-- ---------------------------------------------------------------------------
local HOLD_SHEETS = {
    "features/library/sui_book_hold_dialog",
    "features/library/sui_folder_hold_dialog",
}

local HOLD_SHEETS_STATE = "_simpleui_hold_sheets"

function M.patchFileDialogSheets(plugin)
    local FileChooser = require("ui/widget/filechooser")
    local state = HookState.acquire(FileChooser, HOLD_SHEETS_STATE, plugin)
    if not state then return end

    local orig_onMenuHold = FileChooser.onMenuHold

    FileChooser.onMenuHold = function(fc, item)
        for _i, module_name in ipairs(HOLD_SHEETS) do
            local ok, Sheet = pcall(require, module_name)
            if ok and Sheet.canHandle(fc, item) then
                local shown, err = pcall(Sheet.showFromFileChooser, fc, item)
                if shown then return true end
                logger.warn("simpleui: action sheet failed: " .. tostring(err))
                break
            end
        end
        return orig_onMenuHold(fc, item)
    end
    HookState.track(state, { { FileChooser, "onMenuHold", orig_onMenuHold } })
end

function M.unpatchFileDialogSheets(plugin)
    local target = package.loaded["ui/widget/filechooser"]
    if target then HookState.release(target, HOLD_SHEETS_STATE, plugin, true) end
end

-- ---------------------------------------------------------------------------
-- Choice dialogs of the history and of a collection
-- The status of a book and the filters of the list are drawn selected in the
-- sheets that stand in for their dialogs
-- (features/dialogs/sui_native_choices.lua).
-- ---------------------------------------------------------------------------
-- Per manager: the method that shows a dialog → the wrapper that annotates it.
local CHOICE_DIALOGS = {
    {
        module = "apps/filemanager/filemanagerhistory",
        hooks  = { showHistDialog = "historyFilters", onMenuHold = "bookStatus" },
    },
    {
        module = "apps/filemanager/filemanagercollection",
        hooks  = { showCollDialog = "collectionFilters", onMenuHold = "bookStatus" },
    },
}

local CHOICE_DIALOGS_STATE = "_simpleui_choice_dialogs"

function M.patchChoiceDialogs(plugin)
    local NativeChoices = require("features/dialogs/sui_native_choices")
    for _i, entry in ipairs(CHOICE_DIALOGS) do
        local ok, Manager = pcall(require, entry.module)
        local state = ok and Manager and HookState.acquire(Manager, CHOICE_DIALOGS_STATE, plugin)
        if state then
            for key, wrap in pairs(entry.hooks) do
                if Manager[key] then
                    HookState.add(state, Manager, key, NativeChoices[wrap](Manager[key]))
                end
            end
        end
    end
end

function M.unpatchChoiceDialogs(plugin)
    for _i, entry in ipairs(CHOICE_DIALOGS) do
        local Manager = package.loaded[entry.module]
        if Manager then HookState.release(Manager, CHOICE_DIALOGS_STATE, plugin, true) end
    end
end

-- ---------------------------------------------------------------------------
-- Text input dialogs of the file manager, the history and the collections
-- Their inputs (file search and rename, history search, collection name,
-- collection search and file type filter) are shown through the dialog facade
-- (features/dialogs/sui_native_inputs.lua). Only the dialog an entry point
-- shows while it runs is converted.
-- ---------------------------------------------------------------------------
-- Per owner: the methods that show an input dialog.
local INPUT_DIALOGS = {
    { module = "apps/filemanager/filemanager",             methods = { "showRenameFileDialog" } },
    { module = "apps/filemanager/filemanagerfilesearcher", methods = { "onShowFileSearch" } },
    { module = "apps/filemanager/filemanagerhistory",      methods = { "onSearchHistory" } },
    { module = "apps/filemanager/filemanagercollection",   methods = {
        "editCollectionName", "showCollFilterTypeDialog", "onShowCollectionsSearchDialog",
    } },
}

local INPUT_DIALOGS_STATE = "_simpleui_input_dialogs"

function M.patchInputDialogs(plugin)
    local NativeInputs = require("features/dialogs/sui_native_inputs")
    for _i, entry in ipairs(INPUT_DIALOGS) do
        local ok, Owner = pcall(require, entry.module)
        local state = ok and Owner and HookState.acquire(Owner, INPUT_DIALOGS_STATE, plugin)
        if state then
            for _j, key in ipairs(entry.methods) do
                if Owner[key] then
                    HookState.add(state, Owner, key, NativeInputs.scoped(Owner[key]))
                end
            end
        end
    end
end

function M.unpatchInputDialogs(plugin)
    for _i, entry in ipairs(INPUT_DIALOGS) do
        local Owner = package.loaded[entry.module]
        if Owner then HookState.release(Owner, INPUT_DIALOGS_STATE, plugin, true) end
    end
end
function M.install(plugin)
    M.patchFileDialogSheets(plugin)
    M.patchChoiceDialogs(plugin)
    M.patchInputDialogs(plugin)
end

function M.uninstall(plugin)
    M.unpatchInputDialogs(plugin)
    M.unpatchChoiceDialogs(plugin)
    M.unpatchFileDialogSheets(plugin)
end

return M
