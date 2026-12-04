-- sui_book_status_patches.lua — SimpleUI
-- Hooks that keep the library in step with a book's status, information and
-- deletion: the file manager buttons, the reader and book status widgets, and
-- the finished-books ledger.

local logger    = require("logger")
local HookState = require("infra/sui_hook_state")

local M = {}

-- ---------------------------------------------------------------------------
-- Book Information dialog — restore FM path on close
-- ---------------------------------------------------------------------------
-- When "Book information" is opened from the File Manager, the KeyValuePage
-- (KVP) widget is fullscreen.  When it closes, the screen reopen step sees no
-- other fullscreen widget on the stack (the FM itself is explicitly excluded
-- from the "other_open" check) and therefore calls _doShowHS, which pushes
-- the HomeScreen on top of the FM.  This does not happen when the same dialog
-- is opened from History, because History is still on the stack as a second
-- fullscreen widget, so other_open = true and _doShowHS is skipped.
--
-- Fix: wrap filemanagerutil.genBookInformationButton so that, when the caller
-- is the FM (not the reader), we (a) record the current file_chooser path
-- before the dialog opens and (b) inject a wrapper around the KVP's
-- close_callback that sets _sui_show_folder_pending = true (suppresses
-- _doShowHS) and calls changeToPath to restore the folder if the FM drifted.
-- ---------------------------------------------------------------------------

local BOOKINFO_NAV_STATE = "_simpleui_bookinfo_nav"

function M.patchBookInfoNavigation(plugin)
    local ok_util, fmutil = pcall(require, "apps/filemanager/filemanagerutil")
    if not ok_util or not fmutil then return end
    local state = HookState.acquire(fmutil, BOOKINFO_NAV_STATE, plugin)
    if not state then return end

    local orig_gen = fmutil.genBookInformationButton

    fmutil.genBookInformationButton = function(doc_settings_or_file, book_props, caller_callback, button_disabled)
        local btn = orig_gen(doc_settings_or_file, book_props, caller_callback, button_disabled)
        local orig_cb = btn.callback
        btn.callback = function()
            -- Capture the FM path *before* orig_cb fires (orig_cb calls
            -- caller_callback which closes the file-dialog, then shows the KVP).
            local FileManager = require("apps/filemanager/filemanager")
            local fm = FileManager.instance
            local saved_path = fm and fm.file_chooser and fm.file_chooser.path

            orig_cb()

            -- Only intervene when called from the FM (not from the reader).
            if not saved_path then return end
            if not (fm and fm.bookinfo and fm.bookinfo.kvp_widget) then return end

            local kvp = fm.bookinfo.kvp_widget
            local orig_close_cb = kvp.close_callback
            kvp.close_callback = function()
                -- Run the original close_callback first (metadata broadcast etc.).
                if orig_close_cb then orig_close_cb() end

                -- Suppress _doShowHS: by the time scheduleIn(0) fires this flag
                -- will be checked and the HS open will be skipped.
                local fm2 = require("apps/filemanager/filemanager").instance
                if fm2 then
                    fm2._sui_show_folder_pending = true
                    -- Restore the folder the user was browsing, in case the FM
                    -- drifted (e.g. a metadata write triggered a path change).
                    if fm2.file_chooser and fm2.file_chooser.path ~= saved_path then
                        fm2.file_chooser:changeToPath(saved_path)
                    end
                end
            end
        end
        return btn
    end
    HookState.track(state, { { fmutil, "genBookInformationButton", orig_gen } })
end

function M.unpatchBookInfoNavigation(plugin)
    local fmutil = package.loaded["apps/filemanager/filemanagerutil"]
    if fmutil then HookState.release(fmutil, BOOKINFO_NAV_STATE, plugin, true) end
end

-- ---------------------------------------------------------------------------
-- Status changes: wrap filemanagerutil.genStatusButtonsRow (and
-- genMultipleStatusButtonsRow) so that marking a book as finished/reading/
-- abandoned from the library goes through the same reaction as every other
-- status change (see _onStatusChanged).
--
-- Setting the status from the library writes the sidecar directly via
-- filemanagerutil.saveSummary and no event is broadcast, so without this the
-- finished-books ledger and the stats would only catch up on the next reading
-- session.
--
-- Strategy: wrap both generators so that each status-button callback, after
-- doing its own work, runs _onStatusChanged before the original
-- caller_callback.
-- ---------------------------------------------------------------------------

local function _getFinished()
    local ok, Finished = pcall(require, "infra/stats/sui_stats_finished")
    return ok and Finished or nil
end

-- Single reaction to a book's status or summary having changed, shared by
-- every flow below. Finished.bookChanged updates the finished-books ledger,
-- drops the cached sidecar data and flags the screens for a refresh;
-- `doc_settings` is the settings object of a document open in the reader.
-- A book that just became finished leaves the To Be Read list.
local function _onStatusChanged(file, doc_settings)
    local Finished = _getFinished()
    if not Finished then return end

    local ok, finished = pcall(Finished.bookChanged, file,
        { doc_settings = doc_settings, status_changed = true })
    if not (ok and finished) then return end

    -- TBR is meant to hold unstarted books, so a finished book no longer
    -- belongs there. Opt-out toggle in the TBR module's menu, on by default.
    pcall(function()
        local TBR = package.loaded["modules/sui_module_tbr"]
        if not (TBR and TBR.isAutoRemoveFinishedEnabled and TBR.removeTBR) then return end
        if TBR.isAutoRemoveFinishedEnabled() then TBR.removeTBR(file) end
    end)
end

local STATUS_BUTTONS_STATE = "_simpleui_status_buttons"

function M.patchStatusButtons(plugin)
    local ok_util, fmutil = pcall(require, "apps/filemanager/filemanagerutil")
    if not ok_util or not fmutil then return end
    local state = HookState.acquire(fmutil, STATUS_BUTTONS_STATE, plugin)
    if not state then return end

    -- ── genStatusButtonsRow ────────────────────────────────────────────────
    -- The single-file variant changes status directly (no ConfirmBox), but
    -- using caller_callback injection is simpler and equally correct: the
    -- status is written before caller_callback() is called inside orig_gen_row.
    --
    -- Order matters here: caller_callback is what closes the dialog and
    -- triggers the caller's own refresh (e.g. the homescreen repainting the
    -- row the book was tapped from). _onStatusChanged must run first, so
    -- that refresh already sees the post-change state instead of painting
    -- once with stale data and only picking up the change on the next
    -- unrelated repaint.
    local orig_gen_row = fmutil.genStatusButtonsRow

    fmutil.genStatusButtonsRow = function(doc_settings_or_file, caller_callback)
        -- Resolve the filepath once, before the buttons are built.
        local file
        if type(doc_settings_or_file) == "table" then
            file = doc_settings_or_file:readSetting("doc_path")
        else
            file = doc_settings_or_file
        end

        local wrapped_callback = function()
            if file then _onStatusChanged(file) end
            if caller_callback then caller_callback() end
        end
        return orig_gen_row(doc_settings_or_file, wrapped_callback)
    end

    -- ── genMultipleStatusButtonsRow ────────────────────────────────────────
    -- genMultipleStatusButtonsRow shows a ConfirmBox before actually changing
    -- the status. We cannot wrap btn.callback (it fires before confirmation).
    -- Instead, we inject _onStatusChanged into the caller_callback so it runs
    -- after the status has been written to disk (inside ok_callback → caller_callback),
    -- but before caller_callback itself — same ordering reason as above.
    local orig_gen_multi = fmutil.genMultipleStatusButtonsRow

    fmutil.genMultipleStatusButtonsRow = function(files, caller_callback, button_disabled)
        local wrapped_callback = function()
            if type(files) == "table" then
                for f in pairs(files) do
                    _onStatusChanged(f)
                end
            end
            if caller_callback then caller_callback() end
        end
        return orig_gen_multi(files, wrapped_callback, button_disabled)
    end
    HookState.track(state, {
        { fmutil, "genStatusButtonsRow", orig_gen_row },
        { fmutil, "genMultipleStatusButtonsRow", orig_gen_multi },
    })
end

function M.unpatchStatusButtons(plugin)
    local target = package.loaded["apps/filemanager/filemanagerutil"]
    if target then HookState.release(target, STATUS_BUTTONS_STATE, plugin, true) end
end

-- ---------------------------------------------------------------------------
-- Reuse _onStatusChanged for the two status-change paths that live inside
-- the reader itself, so the ledger update and TBR auto-removal apply there
-- too, not just from the file manager (see patchStatusButtons above):
--
--   • ReaderStatus:markBook()      — "Mark as finished"/"Mark as reading" on
--                                     the end-of-book dialog, and the
--                                     end_document_auto_mark setting.
--   • BookStatusWidget:onClose()   — the full-screen "Book status" page
--                                     (Reading/Complete/On hold), reachable
--                                     from the reader menu and from the
--                                     end-of-book dialog's "Book status"
--                                     button.
-- ---------------------------------------------------------------------------

local MARKBOOK_STATE = "_simpleui_markbook"

function M.patchReaderMarkBook(plugin)
    local ok_rs, ReaderStatus = pcall(require, "apps/reader/modules/readerstatus")
    if not ok_rs or not ReaderStatus then return end
    local state = HookState.acquire(ReaderStatus, MARKBOOK_STATE, plugin)
    if not state then return end

    local orig_mark_book = ReaderStatus.markBook

    ReaderStatus.markBook = function(rs_self, ...)
        orig_mark_book(rs_self, ...)
        -- The reader's settings object is handed over so the completion date
        -- is stamped on it: the reader flushes that same object when it
        -- closes.
        local file = rs_self.document and rs_self.document.file
        if file then _onStatusChanged(file, rs_self.ui.doc_settings) end
    end
    HookState.track(state, { { ReaderStatus, "markBook", orig_mark_book } })
end

function M.unpatchReaderMarkBook(plugin)
    local target = package.loaded["apps/reader/modules/readerstatus"]
    if target then HookState.release(target, MARKBOOK_STATE, plugin, true) end
end

local BOOKSTATUS_CLOSE_STATE = "_simpleui_bookstatus_close"

function M.patchBookStatusWidget(plugin)
    local ok_bsw, BookStatusWidget = pcall(require, "ui/widget/bookstatuswidget")
    if not ok_bsw or not BookStatusWidget then return end
    local state = HookState.acquire(BookStatusWidget, BOOKSTATUS_CLOSE_STATE, plugin)
    if not state then return end

    local orig_on_close = BookStatusWidget.onClose

    BookStatusWidget.onClose = function(bsw_self, ...)
        -- Capture before orig_on_close runs: it only flushes doc_settings
        -- when self.updated is true, and readonly instances (e.g. the
        -- screensaver's "bookstatus" mode) never set it.
        local was_updated  = bsw_self.updated
        local file         = bsw_self.ui and bsw_self.ui.document and bsw_self.ui.document.file
        local doc_settings = bsw_self.ui and bsw_self.ui.doc_settings

        -- orig_on_close flushes doc_settings, then calls self.close_callback
        -- (which reveals/repaints whatever is behind this widget, e.g. the
        -- homescreen), all before returning. Wrap close_callback itself so
        -- _onStatusChanged runs first — otherwise the repaint happens with
        -- stale state and the change only shows up on the next unrelated
        -- repaint.
        if was_updated and file then
            local orig_close_callback = bsw_self.close_callback
            bsw_self.close_callback = function(...)
                _onStatusChanged(file, doc_settings)
                if orig_close_callback then return orig_close_callback(...) end
            end
        end
        return orig_on_close(bsw_self, ...)
    end
    HookState.track(state, { { BookStatusWidget, "onClose", orig_on_close } })
end

function M.unpatchBookStatusWidget(plugin)
    local target = package.loaded["ui/widget/bookstatuswidget"]
    if target then HookState.release(target, BOOKSTATUS_CLOSE_STATE, plugin, true) end
end

-- ---------------------------------------------------------------------------
-- Reset: wrap filemanagerutil.genResetSettingsButton (and
-- genMultipleResetSettingsButton) so that resetting a document's settings
-- from an FM dialog ("Reset" button — file long-press, Collections, History,
-- file searcher) goes through _onStatusChanged like a status change.
--
-- Resetting purges the whole sidecar, including summary.status, so a book
-- previously marked "complete" stops being finished. After the purge,
-- DocSettings:open(file) opens a fresh empty sidecar and reads back no
-- summary, which counts as "not finished".
-- ---------------------------------------------------------------------------
local RESET_BUTTON_STATE = "_simpleui_reset_button"

function M.patchResetSettingsButton(plugin)
    local ok_util, fmutil = pcall(require, "apps/filemanager/filemanagerutil")
    if not ok_util or not fmutil then return end
    local state = HookState.acquire(fmutil, RESET_BUTTON_STATE, plugin)
    if not state then return end

    -- ── genResetSettingsButton ──────────────────────────────────────────────
    -- Resolve the filepath the same way genResetSettingsButton itself does,
    -- before the button is built, so it's available to the wrapped callback
    -- regardless of whether doc_settings_or_file is a DocSettings table or a
    -- plain path string.
    --
    -- _onStatusChanged runs before caller_callback for the same reason as in
    -- patchStatusButtons above: caller_callback triggers the caller's own
    -- refresh, which must see the already-updated state.
    local orig_gen_reset = fmutil.genResetSettingsButton

    fmutil.genResetSettingsButton = function(doc_settings_or_file, caller_callback, button_disabled)
        local file
        if type(doc_settings_or_file) == "table" then
            file = doc_settings_or_file:readSetting("doc_path")
        else
            local ok_ffi, ffiUtil = pcall(require, "ffi/util")
            file = (ok_ffi and ffiUtil.realpath(doc_settings_or_file)) or doc_settings_or_file
        end

        local wrapped_callback = function()
            if file then _onStatusChanged(file) end
            if caller_callback then caller_callback() end
        end
        return orig_gen_reset(doc_settings_or_file, wrapped_callback, button_disabled)
    end

    -- ── genMultipleResetSettingsButton ──────────────────────────────────────
    local orig_gen_reset_multi = fmutil.genMultipleResetSettingsButton

    fmutil.genMultipleResetSettingsButton = function(files, caller_callback, button_disabled)
        local wrapped_callback = function()
            if type(files) == "table" then
                for f in pairs(files) do
                    _onStatusChanged(f)
                end
            end
            if caller_callback then caller_callback() end
        end
        return orig_gen_reset_multi(files, wrapped_callback, button_disabled)
    end
    HookState.track(state, {
        { fmutil, "genResetSettingsButton", orig_gen_reset },
        { fmutil, "genMultipleResetSettingsButton", orig_gen_reset_multi },
    })
end

function M.unpatchResetSettingsButton(plugin)
    local target = package.loaded["apps/filemanager/filemanagerutil"]
    if target then HookState.release(target, RESET_BUTTON_STATE, plugin, true) end
end

-- Finished books outlive their file. Before a deletion the sidecar state of
-- the affected books is recorded in the ledger (the sidecar is unrecoverable
-- once purged), and afterwards the books are flagged as gone. Covers the
-- single-file and folder deletes of FileManager:deleteFile and the
-- multi-selection delete of FileManager:deleteSelectedFiles, which removes
-- files without going through deleteFile.

-- Records the finished books at `path` — a file, or every book file under a
-- folder — in the ledger.
local function _recordFinishedBooks(Finished, path, is_file)
    if is_file then
        pcall(Finished.syncBook, path)
        return
    end
    local util = require("util")
    local ok_dr, DocumentRegistry = pcall(require, "document/documentregistry")
    util.findFiles(path, function(fpath)
        if ok_dr and DocumentRegistry and DocumentRegistry:hasProvider(fpath) then
            pcall(Finished.syncBook, fpath)
        end
    end, true)
end

local DELETEFILE_STATE = "_simpleui_deletefile"

function M.patchDeleteFile(FileManager, plugin)
    local state = HookState.acquire(FileManager, DELETEFILE_STATE, plugin)
    if not state then return end

    local orig_deleteFile          = FileManager.deleteFile
    local orig_deleteSelectedFiles = FileManager.deleteSelectedFiles

    FileManager.deleteFile = function(fm_self, file, is_file)
        if not is_file then
            if not file then
                logger.warn("simpleui: deleteFile called with nil folder path, aborting")
                return false
            end
            local lfs2 = require("libs/libkoreader-lfs")
            if not lfs2.attributes(file, "mode") then
                logger.warn("simpleui: deleteFile: folder gone before purgeDir:", tostring(file))
                -- Return true so post_delete_callback fires and FM refreshes.
                return true
            end
        end

        local Finished = _getFinished()
        if not Finished then return orig_deleteFile(fm_self, file, is_file) end

        pcall(_recordFinishedBooks, Finished, file, is_file)
        local deleted = orig_deleteFile(fm_self, file, is_file)
        if deleted then pcall(Finished.markBooksGone, { file }) end
        return deleted
    end

    FileManager.deleteSelectedFiles = function(fm_self)
        local Finished = _getFinished()
        if not Finished then return orig_deleteSelectedFiles(fm_self) end

        local selected = {}
        for file in pairs(fm_self.selected_files) do
            selected[#selected + 1] = file
            pcall(_recordFinishedBooks, Finished, file, true)
        end
        orig_deleteSelectedFiles(fm_self)

        local lfs2    = require("libs/libkoreader-lfs")
        local removed = {}
        for _, file in ipairs(selected) do
            if not lfs2.attributes(file, "mode") then removed[#removed + 1] = file end
        end
        if #removed > 0 then pcall(Finished.markBooksGone, removed) end
    end
    HookState.track(state, {
        { FileManager, "deleteFile", orig_deleteFile },
        { FileManager, "deleteSelectedFiles", orig_deleteSelectedFiles },
    })
end
function M.install(plugin)
    local ok_fm, FileManager = pcall(require, "apps/filemanager/filemanager")
    if ok_fm and FileManager then M.patchDeleteFile(FileManager, plugin) end
    M.patchBookInfoNavigation(plugin)
    M.patchStatusButtons(plugin)
    M.patchReaderMarkBook(plugin)
    M.patchBookStatusWidget(plugin)
    M.patchResetSettingsButton(plugin)
end

function M.uninstall(plugin)
    M.unpatchResetSettingsButton(plugin)
    M.unpatchBookStatusWidget(plugin)
    M.unpatchReaderMarkBook(plugin)
    M.unpatchStatusButtons(plugin)
    M.unpatchBookInfoNavigation(plugin)
    local FileManager = package.loaded["apps/filemanager/filemanager"]
    if FileManager then HookState.release(FileManager, DELETEFILE_STATE, plugin, true) end
end

return M
