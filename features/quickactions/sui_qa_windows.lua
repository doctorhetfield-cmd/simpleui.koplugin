-- sui_qa_windows.lua — Simple UI
-- Windows and sheets opened by quick actions: frontlight, bookmark browser
-- source, power, the members of a group and the Recent window.

local Device        = require("device")
local Event         = require("ui/event")
local UIManager     = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan  = require("ui/widget/verticalspan")
local Screen        = Device.screen

local Backdrop     = require("infra/sui_backdrop")
local QA           = require("features/sui_quickactions")
local SUIStyle     = require("features/sui_style")
local UI           = require("infra/sui_core")
local VirtualPaths = require("infra/sui_virtual_paths")
local _            = require("infra/sui_i18n").translate

local M = {}

local function _Bottombar() return require("screens/sui_bottombar") end

-- showFrontlightDialog: open the KOReader brightness widget.
function M.showFrontlightDialog(plugin)
    local ok_f, has_fl = pcall(function() return Device:hasFrontlight() end)
    if not ok_f or not has_fl then
        UI.Notify.toast(_("Frontlight not available on this device."), 2)
        return
    end
    local widget = require("ui/widget/frontlightwidget"):new{}
    QA.trackIndicatorWhileOpen(plugin, "frontlight", widget)
    UIManager:show(widget)
end

-- showBookmarkBrowserSourceDialog: source-picker for the bookmark browser.
-- Uses _Bottombar().setTempTabActive to manage the bar indicator.
-- On KOReader builds without ui/widget/bookmarkbrowser (pre ~2026.03), fall
-- back to the current book's native bookmark list when the reader is open;
-- otherwise toast that an update is required.
function M.showBookmarkBrowserSourceDialog(bb_ui)
    local ok_bb, BookmarkBrowser = pcall(require, "ui/widget/bookmarkbrowser")
    if not ok_bb or not BookmarkBrowser then
        local reader = bb_ui
        if not (reader and reader.bookmark and reader.bookmark.onShowBookmark) then
            local ok_rui, ReaderUI = pcall(require, "apps/reader/readerui")
            if ok_rui and ReaderUI and ReaderUI.instance then
                reader = ReaderUI.instance
            end
        end
        if reader and reader.bookmark and reader.bookmark.onShowBookmark then
            reader.bookmark:onShowBookmark()
            return
        end
        UI.Notify.toast(_("Bookmark browser requires a newer KOReader. Please update."))
        return
    end
    local FM         = package.loaded["apps/filemanager/filemanager"]
    local plugin     = FM and FM.instance and FM.instance._simpleui_plugin
    local prev_action = plugin and plugin.active_action
    local BB         = _Bottombar()
    if plugin then BB.setTempTabActive(plugin, "bookmark_browser", true, prev_action) end

    -- Whichever screen (built-in Homescreen or a Custom Screen) is open
    -- right now, if any, via UI.getOpenScreen() (infra/sui_core.lua, also
    -- used by infra/sui_router.lua); a Custom Screen gets the same
    -- kept-alive/restored treatment as the Homescreen.
    local _open_screen_id, open_screen_inst = UI.getOpenScreen()
    local hs_was_open = open_screen_inst ~= nil
    local home_dir   = G_reader_settings:readSetting("home_dir")
    local function open_with_source(fetch_fn, subfolders)
        UI.Notify.sticky(_("Fetching bookmarks…"), { timeout = 0.1, repaint = false })
        UIManager:nextTick(function()
            local books = {}
            if type(fetch_fn) == "function" then
                fetch_fn(books)
            else
                local util             = require("util")
                local DocumentRegistry = require("document/documentregistry")
                util.findFiles(fetch_fn, function(file)
                    books[file] = DocumentRegistry:hasProvider(file) or nil
                end, subfolders)
            end
            BookmarkBrowser:show(books, bb_ui)
            if hs_was_open then
                local UI_mod = require("infra/sui_core")
                local stack  = UI_mod.getWindowStack()
                for i = #stack, 1, -1 do
                    local w = stack[i] and stack[i].widget
                    if w and w.covers_fullscreen and w.name ~= "homescreen" then
                        local orig_cw = w.onCloseWidget
                        w.onCloseWidget = function(self_w)
                            if open_screen_inst then
                                open_screen_inst._navbar_closing_intentionally = true
                                UIManager:close(open_screen_inst)
                            end
                            if plugin then
                                BB.setTempTabActive(plugin, "bookmark_browser", false, prev_action)
                            end
                            self_w._navbar_closing_intentionally = true
                            self_w.onCloseWidget = orig_cw
                            if orig_cw then return orig_cw(self_w) end
                        end
                        break
                    end
                end
            end
        end)
    end
    require("engines/sui_action_sheet").pick{
        name      = "sui_win_bookmark_source",
        title     = _("Bookmark browser"),
        icon      = "notes",
        -- Cancelled: a picked source keeps the temp tab until the browser closes.
        on_cancel = function()
            if plugin then BB.setTempTabActive(plugin, "bookmark_browser", false, prev_action) end
            if hs_was_open and open_screen_inst then
                UIManager:setDirty(open_screen_inst, "full")
            end
        end,
        items = {
            { text = _("History"), sui_icon = "history", callback = function()
                open_with_source(function(books)
                    local SH = require("modules/sui_module_books_shared")
                    for _, v in ipairs(require("readhistory").hist) do
                        books[v.file] = (v.select_enabled and not SH.isHiddenEntry(v)) or nil
                    end
                end)
            end },
            { text = _("Collections"), sui_icon = "collections", callback = function()
                open_with_source(function(books)
                    local rc = require("readcollection")
                    if rc.coll then
                        for _, coll in pairs(rc.coll) do
                            for file in pairs(coll) do books[file] = true end
                        end
                    end
                end)
            end },
            { text = _("Home folder"), sui_icon = "home", enabled = home_dir ~= nil,
              callback = function() open_with_source(home_dir, false) end },
            { text = _("Home folder + subfolders"), sui_icon = "folder", enabled = home_dir ~= nil,
              callback = function() open_with_source(home_dir, true) end },
        },
    }
end

-- showPowerDialog: power menu (restart / reboot / sleep / quit), an action
-- sheet fitted to its rows. Uses _Bottombar().setTempTabActive to update the
-- bar indicator while the sheet is open — that is a legitimate navbar
-- operation, not action logic.
function M.showPowerDialog(plugin)
    if plugin._power_dialog then return end
    local ActionSheet = require("engines/sui_action_sheet")
    local prev_action = plugin.active_action
    local BB          = _Bottombar()

    BB.setTempTabActive(plugin, "power", true, prev_action)

    -- When true, the tab is not restored (process is ending via Exit/Restart).
    local _leaving = false
    -- Runs once, however the sheet closes (tap outside, Back key, an item).
    local function _onClose()
        if not plugin._power_dialog then return end
        plugin._power_dialog = nil
        if _leaving then return end
        BB.setTempTabActive(plugin, "power", false, prev_action)
    end

    -- Close the sheet. For process-ending actions, set the exit flag first so
    -- navigate / _doShowHS cannot reopen the Homescreen before the stack empties.
    local function _dismiss(leaving)
        _leaving = leaving and true or false
        if leaving then
            UIManager._simpleui_exiting = true
        end
        local sheet = plugin._power_dialog
        if sheet then sheet:close() end
    end

    -- Close and fully paint away the sheet first, then show the sticky notice
    -- on the next tick so the two never overlap. Exit/Restart run one tick
    -- later, after the notice has been painted.
    local function _leaveWithNotice(text, event_name)
        _dismiss(true)
        UIManager:forceRePaint()
        UIManager:nextTick(function()
            UI.Notify.sticky(text)
            UIManager:nextTick(function()
                UIManager:broadcastEvent(Event:new(event_name))
            end)
        end)
    end

    local items = {}
    if Device:canRestart() then
        items[#items + 1] = { text = _("Restart"), sui_icon = "restart", callback = function()
            -- Native path: DeviceListener:onRestart → exitOrRestart → restartKOReader.
            _leaveWithNotice(_("Restarting…"), "Restart")
        end }
    end
    if Device:canReboot() then
        items[#items + 1] = { text = _("Reboot"), sui_icon = "power", callback = function()
            -- Confirm dialog may cancel; restore the tab, then ask.
            _dismiss(false)
            require("features/dialogs/sui_dialogs").askReboot()
        end }
    end
    if Device:canSuspend() then
        items[#items + 1] = { text = _("Sleep"), sui_icon = "sleep", callback = function()
            -- Session continues after wakeup — restore the tab, then suspend.
            _dismiss(false)
            UIManager:flushSettings()
            UIManager:suspend()
        end }
    end
    items[#items + 1] = { text = _("Quit"), sui_icon = "logout", callback = function()
        -- "Quitting" not "Shutting down": KOReader exits to the host OS;
        -- device power-off is a separate action when the device supports it.
        _leaveWithNotice(_("Quitting…"), "Exit")
    end }

    plugin._power_dialog = ActionSheet.show{
        name      = "sui_win_power",
        fit_width = true,
        on_close  = _onClose,
        sections  = { ActionSheet.list(items) },
    }
end

-- ---------------------------------------------------------------------------
-- buildQARowIcon — small icon preview widget for a Quick Action row.
-- Mirrors the preview used in Style → Icons → System icons (image / nerd-font
-- glyph / fallback initial, framed square) but sized for inline row use.
-- ---------------------------------------------------------------------------

function M.buildQARowIcon(icon_value, fallback_label, scale_fn)
    -- scale_fn is the caller's ctx.SZ; fall back to UI.SZ (identical value
    -- during a synchronous SUIWindow build) if ever called without a ctx.
    local SZ = scale_fn or UI.SZ
    return SUIStyle.buildIconPreview(SZ(Screen:scaleBySize(28)), {
        icon  = icon_value,
        label = fallback_label,
    })
end

-- ---------------------------------------------------------------------------
-- showQAFolderDialog — runtime modal listing a group's member Quick Actions.
-- Tapping a member closes the modal and executes it via QA.execute, the same
-- single authority used everywhere else (dock, quicksettings bar, etc).
-- ---------------------------------------------------------------------------

function M.showQAFolderDialog(qa_id, title, fm, show_unavailable_fn)
    local SUIWindow = require("engines/sui_window")
    -- Same plugin-resolution helper runMember() below already relies on —
    -- needed here too so the group's own tab can light up while the window
    -- is open (see trackIndicatorViaCallback below).
    local plugin = QA.resolveSimpleUIPlugin(fm)

    -- Shared by both grid tiles and the list fallback: runs a member through
    -- plugin:_activateAction(), so the router closes an open Homescreen for
    -- navigation and sinks it for in-place actions that need FM events.
    local function runMember(_mid, ctx)
        ctx.close()
        local live_plugin = QA.resolveSimpleUIPlugin(fm)
        if live_plugin then
            live_plugin:_activateAction(_mid, live_plugin.ui or fm)
        else
            QA.execute(_mid, { fm = fm, show_unavailable = show_unavailable_fn })
        end
    end

    local function buildRoot(ctx)
        local items = QA.getQAFolderItems(qa_id)

        if #items == 0 then
            return SUIWindow.RowPage{
                items      = {},
                inner_w    = ctx.inner_w,
                empty_text = _("This group is empty.\nAdd actions to it from Settings → Quick Actions."),
                on_repaint = function() ctx.repaint() end,
            }
        end

        -- Preferred rendering: a grid of icon tiles, visually identical to
        -- the Quick Actions Row widget (Style → Icons → System icons uses
        -- the same tile look). Falls back to the plain icon+label list if
        -- the Quick Actions Row module hasn't been loaded for some reason.
        local mqa = package.loaded["modules/sui_module_quick_actions"]
        if mqa and mqa.buildQAWidget and mqa.getQADims and mqa.FRAME_SZ then
            local valid_items = QA.filterValidIds(items)

            if #valid_items > 0 then
                local inner_w = ctx.inner_w
                local target_frame_sz = ctx.SZ(Screen:scaleBySize(70))
                local cols = math.max(3, math.min(6, math.floor(inner_w / (target_frame_sz * 1.18))))
                local frame_sz = math.floor((inner_w * 0.86) / cols)
                local scale = math.max(0.45, math.min(1.4, frame_sz / mqa.FRAME_SZ))
                local d = mqa.getQADims(scale)

                -- Horizontal gap between tiles within a row, and vertical gap
                -- above every row (including the first, for breathing room
                -- under the title bar) plus a trailing one below the last row.
                local gap_w = ctx.SZ(Screen:scaleBySize(20))
                local gap_h = ctx.SZ(Screen:scaleBySize(20))
                -- buildQAWidget always reserves its own PAD*2 horizontal
                -- margin inside the width it's given; add it back here so a
                -- "tight" row_w below actually yields gap_w between tiles.
                -- (UI.PAD is a fixed device-pixel constant, not itself
                -- landscape-scaled, so it's wrapped in SZ() here to match
                -- gap_w/gap_h/target_frame_sz above.)
                local ok_core, UI_local = pcall(require, "infra/sui_core")
                local pad2 = (ok_core and UI_local and UI_local.PAD and ctx.SZ(UI_local.PAD * 2)) or ctx.SZ(Screen:scaleBySize(28))

                local function on_tap_fn(_mid) runMember(_mid, ctx) end

                local rows = {}
                local i = 1
                while i <= #valid_items do
                    local chunk = {}
                    for j = i, math.min(i + cols - 1, #valid_items) do
                        chunk[#chunk + 1] = valid_items[j]
                    end
                    local n = #chunk
                    -- Size the row to exactly what this chunk needs (not the
                    -- full inner_w) so buildQAWidget's own gap/centering math
                    -- packs the tiles from the left instead of justifying
                    -- them across the whole row width.
                    local row_w = math.min(inner_w,
                        n * d.frame_sz + math.max(0, n - 1) * gap_w + pad2)
                    local tile_row = mqa.buildQAWidget(
                        row_w, chunk, true, on_tap_fn, d, "rounded_square",
                        Backdrop.resolveDefault("button"), nil)
                    rows[#rows + 1] = VerticalGroup:new{ align = "left",
                        VerticalSpan:new{ width = gap_h },
                        tile_row,
                    }
                    i = i + cols
                end
                rows[#rows + 1] = VerticalSpan:new{ width = gap_h }
                return rows
            end
        end

        -- Fallback: icon + label list (previous behaviour).
        local rows = {}
        for _i, member_id in ipairs(items) do
            local _mid  = member_id
            local entry = QA.getEntry(_mid)
            rows[#rows + 1] = {
                text        = entry.label,
                left_widget = QA.buildQARowIcon(entry.icon, entry.label, ctx.SZ),
                on_tap      = function() runMember(_mid, ctx) end,
            }
        end
        return SUIWindow.RowPage{
            items      = rows,
            inner_w    = ctx.inner_w,
            empty_text = _("This group is empty.\nAdd actions to it from Settings → Quick Actions."),
            on_repaint = function() ctx.repaint() end,
        }
    end

    -- QA group ids (custom_qa_N with qa_folder=true) have a non-"navigate"
    -- kind (see QA.isInPlaceCustomQA), like power/settings/stats: opening
    -- the group's window doesn't "navigate" anywhere, so the tab should only
    -- light up while it's on screen. trackIndicatorViaCallback (the same
    -- primitive used for sui_settings/stats_calendar) hands back a `restore`
    -- closure that plugs straight into SUIWindow's own on_close hook — no
    -- per-window bookkeeping needed here, and it degrades gracefully
    -- (window still opens, just untracked) if plugin can't be resolved.
    QA.trackIndicatorViaCallback(plugin, qa_id, function(restore)
        local win = SUIWindow:new{
            name        = "sui_win_qa_folder",
            icon        = "quick_actions",
            title       = function() return title or _("Quick Actions") end,
            screens     = { __root__ = buildRoot },
            position    = "bottom",
            auto_height = true,
            on_close    = restore,
        }
        win:show()
    end)
end

-- ---------------------------------------------------------------------------
-- showRecentWindow — a row with the covers of the most recently read books,
-- tap to open, and the most recently opened library folders below it
-- (features/library/sui_recent_folders.lua). Book data comes from
-- module_books_shared.prefetchBooks(),
-- independent of the homescreen ctx, so it works from anywhere the "recent"
-- quickaction or the "Simple UI: Recent" gesture can fire (dock,
-- quicksettings bar, FileManager, ReaderUI). Finished books are always
-- excluded (no toggle) — mirrors module_recent's own default before its
-- "Show finished books" setting is turned on. Uses auto_height, same as
-- showQAFolderDialog above, so the window shrinks to fit its content
-- instead of reserving a fixed screen fraction.
-- ---------------------------------------------------------------------------

local RECENT_NUM_COLS    = 4
local RECENT_MAX_BOOKS   = RECENT_NUM_COLS  -- single row, no wrapping
local RECENT_MAX_FOLDERS = 2

local function _recentOpenBook(filepath)
    local BD = require("ui/bidi")
    local doOpen = function()
        local ReaderUI = package.loaded["apps/reader/readerui"]
            or require("apps/reader/readerui")
        ReaderUI:showReader(VirtualPaths.toVirtual(filepath))
    end
    if G_reader_settings:isTrue("file_ask_to_open") then
        local Dialogs = require("features/dialogs/sui_dialogs")
        Dialogs.confirm{
            text        = _("Open this file?") .. "\n\n" .. BD.filename(filepath:match("([^/]+)$")),
            ok_text     = _("Open"),
            cancel_text = _("Cancel"),
            ok_callback = doOpen,
        }
    else
        doOpen()
    end
end

local function _recentMakeCoverCell(SH, fp, bd, cw, ch)
    local Geom = require("ui/geometry")

    local cover = SH.getBookCover(fp, cw, ch)
        or SH.coverPlaceholder(bd.title, bd.authors, cw, ch)

    return require("engines/sui_window").Input.tapable(cover,
        { on_tap = function() _recentOpenBook(fp) end },
        Geom:new{ w = cw, h = ch })
end

-- `top_gap` leaves the gap of the cover grid above the covers, under the
-- window title (sections bring their own spacing).
local function _recentBookRows(ctx, top_gap)
    local SUIWindow       = require("engines/sui_window")
    local SH              = require("modules/sui_module_books_shared")
    local HorizontalGroup = require("ui/widget/horizontalgroup")
    local HorizontalSpan  = require("ui/widget/horizontalspan")

    local inner_w = ctx.inner_w
    local state   = SH.prefetchBooks(false, true, RECENT_MAX_BOOKS)
    local all_fps = state.recent_fps or {}

    if #all_fps == 0 then
        return { SUIWindow.ListRow{ inner_w = inner_w, title = _("No recent books.") } }
    end

    -- Finished books are always excluded — no toggle, matches the default
    -- (off) state of module_recent's own "Show finished books" setting.
    local fps = {}
    for _, fp in ipairs(all_fps) do
        local pd  = state.prefetched_data[fp]
        local pct = pd and pd.percent or 0
        local is_done = (pct >= 1.0) or
                        (type(pd) == "table" and type(pd.summary) == "table"
                         and pd.summary.status == "complete")
        if not is_done then
            fps[#fps + 1] = fp
        end
    end

    if #fps == 0 then
        return { SUIWindow.ListRow{ inner_w = inner_w, title = _("All recent books are finished.") } }
    end

    local rows = {}
    local gap  = ctx.SZ(Screen:scaleBySize(10))
    local cw   = math.floor((inner_w - (RECENT_NUM_COLS - 1) * gap) / RECENT_NUM_COLS)
    if top_gap then rows[1] = VerticalSpan:new{ width = gap } end
    local ch   = math.floor(cw * 3 / 2)

    local i = 1
    while i <= #fps do
        local hg = HorizontalGroup:new{ align = "top" }
        for c = 1, RECENT_NUM_COLS do
            local fp = fps[i]
            if fp then
                local pd = state.prefetched_data[fp]
                local bd = SH.getBookData(fp, pd)
                hg[#hg + 1] = _recentMakeCoverCell(SH, fp, bd, cw, ch)
                i = i + 1
                if c < RECENT_NUM_COLS and fps[i] then
                    hg[#hg + 1] = HorizontalSpan:new{ width = gap }
                end
            end
        end
        rows[#rows + 1] = hg
        if i <= #fps then
            rows[#rows + 1] = VerticalSpan:new{ width = gap }
        end
    end

    return rows
end

-- One row per folder; a tap closes the window and shows the folder.
local function _recentFolderRows(ctx, folders)
    local SUIWindow       = require("engines/sui_window")
    local BD              = require("ui/bidi")
    local filemanagerutil = require("apps/filemanager/filemanagerutil")
    local RecentFolders   = require("features/library/sui_recent_folders")
    local rows = {}
    for i, path in ipairs(folders) do
        local parent, name = path:match("^(.*)/([^/]+)$")
        rows[#rows + 1] = SUIWindow.ListRow{
            inner_w   = ctx.inner_w,
            left_icon = "folder",
            title     = BD.directory(name or path),
            subtitle  = parent and parent ~= "" and BD.dirpath(filemanagerutil.abbreviate(parent)) or nil,
            separator = i < #folders,
            on_tap    = function()
                ctx.close()
                RecentFolders.open(path)
            end,
        }
    end
    return rows
end

-- Books only while no folder is recorded; otherwise a section for each.
local function _recentBuildRootScreen(ctx)
    local folders   = require("features/library/sui_recent_folders").list(RECENT_MAX_FOLDERS)
    local book_rows = _recentBookRows(ctx, #folders == 0)
    if #folders == 0 then return book_rows end
    local SUIWindow = require("engines/sui_window")
    local rows = { SUIWindow.Section{ inner_w = ctx.inner_w, title = _("Books") } }
    for _, w in ipairs(book_rows) do rows[#rows + 1] = w end
    rows[#rows + 1] = SUIWindow.Section{ inner_w = ctx.inner_w, title = _("Folders") }
    for _, w in ipairs(_recentFolderRows(ctx, folders)) do rows[#rows + 1] = w end
    return rows
end

-- fm is optional — omitted when called from the "Simple UI: Recent" gesture
-- (main.lua:onSimpleUIRecentWindow), in which case QA.resolveSimpleUIPlugin
-- falls back to the live FM, same degrade-gracefully behaviour as
-- showQAFolderDialog above.
function M.showRecentWindow(fm)
    local SUIWindow = require("engines/sui_window")
    local plugin = QA.resolveSimpleUIPlugin(fm)

    QA.trackIndicatorViaCallback(plugin, "recent", function(restore)
        local win = SUIWindow:new{
            name        = "sui_win_recent",
            icon        = "history",
            title       = _("Recent"),
            screens     = { __root__ = _recentBuildRootScreen },
            position    = "bottom",
            auto_height = true,
            on_close    = restore,
        }
        win:show()
    end)
end

return M
