-- sui_nav_state.lua — SimpleUI
-- State and helpers shared by the navigation patches.

local UIManager = require("ui/uimanager")
local Config    = require("infra/sui_config")
local UI        = require("infra/sui_core")
local Perf      = require("infra/sui_perf")

local M = {}

-- Lazy: only needed inside patchFileManagerClass callbacks, not at load time.
local _Titlebar
local function Titlebar()
    _Titlebar = _Titlebar or require("screens/sui_titlebar")
    return _Titlebar
end

-- True only while a reader closes to a screen that will cover the file
-- manager: the file manager created meanwhile defers listing its folder
-- until it is exposed (see _materializeLazyListing).
M.lazy_listing_pending = false

-- The screen Dispatcher:execute sank to the bottom of the window stack while
-- a dispatcher action runs (see sui_reader_return_patches), or nil. It stays
-- the topmost screen for anything that orders screens meanwhile.
M.sunk_screen = nil

-- Coalescence flag: true while a navpager arrow-update is already scheduled,
-- so duplicate scheduleIn(0) calls are dropped within the same event-loop tick.
M.navpager_rebuild_pending = false

-- Always points at the most recently created SimpleUIPlugin instance.
-- KOReader's FileManager:init() creates a brand-new plugin object on every
-- FM (re)instantiation (PluginLoader:createPluginInstance), but
-- patchFileManagerClass only re-installs the FileManager.setupLayout wrapper
-- once per session (see setup_already_patched below) -- so closures defined
-- inside that one-time installation would otherwise stay bound to whichever
-- plugin instance happened to exist the first time it ran. Any of those
-- closures that need "the current plugin" must resolve it via NavState.live_plugin
-- (updated on every patchFileManagerClass call) instead of using their
-- captured `plugin` upvalue directly. The window hooks
-- (infra/sui_window_hooks.lua) keep their live plugin the same way.
M.live_plugin = nil

-- Build the standard QA-tap callback closure. Delegates to the shared,
-- generic implementation in infra/sui_core.lua (UI.makeQaTap) — the exact
-- same one engines/sui_screen_engine.lua's ScreenEngine.showCustomScreen
-- uses for Custom Screens, so a Quick Actions/Action List module behaves
-- identically whether it's placed on the Homescreen or on a Custom Screen.
-- plugin_ref is unused (UI.makeQaTap resolves the live plugin at tap time)
-- but stays in the signature so every call site keeps passing it.
local function _makeQaTap(plugin_ref) -- luacheck: ignore plugin_ref
    return UI.makeQaTap()
end

-- Dismiss the "Closing book…" notice once the Homescreen is visible.
-- The notice is created in SimpleUIPlugin:onCloseDocument and held on
-- plugin._closing_notice so it can be removed here instead of relying solely
-- on its timeout=0.0 (which can leave the toast on top of the HS).
local function closeClosingNotice(plugin)
    if not plugin then return end
    local notice = plugin._closing_notice
    if not notice then return end
    plugin._closing_notice = nil
    UI.Notify.close(notice)
end

-- True once Exit/Restart has started. _exit_code is only set after the
-- window stack is empty, so reopen guards must use this earlier flag.
local function isAppExiting()
    return UIManager._simpleui_exiting or UIManager._exit_code ~= nil
end

-- Close all non-fullscreen widgets on the stack except the FM.
-- True only for auto-dismissing notices (InfoMessage toasts, loading flashes).
-- A real dialog may carry a timeout for auto-close *and* still be interactive
-- (buttons, input). Require a positive timeout and no interactive chrome so
-- Tools → plugin screens (achievements, Frotz, ConfirmBox, …) are never swept
-- by the homescreen-restore path.
local function _isTransientToast(w)
    if not w then return false end
    local t = w.timeout
    if type(t) ~= "number" or t <= 0 then return false end
    -- Interactive surfaces: button rows, movable input, or an explicit buttons table.
    if w.buttons or w.button_table or w.movable then return false end
    if w.textinput or w.input or w.input_dialog then return false end
    return true
end

-- Used before restoring the homescreen so orphaned toasts are gone.
-- Only auto-dismissing notices are swept; real dialogs stay on the stack.
local function _closeOrphanedPopups(fm_ref, hs_inst)
    local stack    = UI.getWindowStack()
    local to_close = {}
    for _, entry in ipairs(stack) do
        local w = entry.widget
        if w and w ~= fm_ref and not w.covers_fullscreen
                and not (hs_inst and w == hs_inst)
                and _isTransientToast(w) then
            to_close[#to_close + 1] = w
        end
    end
    for _, w in ipairs(to_close) do UIManager:close(w) end
end

-- Returns the live FM instance from package.loaded, or nil.
local function liveFM()
    local mod = package.loaded["apps/filemanager/filemanager"]
    return mod and mod.instance
end

-- Returns the live homescreen module from package.loaded, or nil.
local function liveHS()
    return package.loaded["screens/sui_homescreen"]
end

-- Returns the loaded screen engine from package.loaded, or nil.
local function liveEngine()
    return package.loaded["engines/sui_screen_engine"]
end

-- True when a fullscreen widget above the file manager hides it.
local function _fileManagerCovered(fm)
    local stack = UI.getWindowStack()
    for i = #stack, 1, -1 do
        local w = stack[i].widget
        if w == fm then return false end
        if w and w.covers_fullscreen then return true end
    end
    return false
end

-- True when a window opened over the file manager (a menu, a dialog, another
-- view) is on the stack; screens and auto-dismissing notices do not count.
local function _windowOverFileManager(fm)
    local SE = liveEngine()
    local stack = UI.getWindowStack()
    for i = #stack, 1, -1 do
        local w = stack[i].widget
        if w == fm then return false end
        local is_screen = SE and type(w._id) == "string" and SE.alive(w._id) == w
        if not (w.toast or is_screen or _isTransientToast(w)) then return true end
    end
    return false
end

-- Lists the live file manager's folder when its listing was deferred. A
-- hidden list queues no repaint: the display would refresh unchanged pixels,
-- and the list is repainted whole once exposed.
local function _materializeLazyListing()
    local fm = liveFM()
    local fc = fm and fm.file_chooser
    if not (fc and fc._sui_lazy_listing) then return end
    fc._sui_lazy_listing = nil
    if not _fileManagerCovered(fm) then return fc:refreshPath() end
    local set_dirty = UIManager.setDirty
    UIManager.setDirty = function() end
    local ok, err = pcall(fc.refreshPath, fc)
    UIManager.setDirty = set_dirty
    if not ok then error(err, 0) end
end

M.materializeLazyListing = _materializeLazyListing

-- Lists the live file manager's folder again after a book was changed from a
-- window or screen over it: at once when no fullscreen widget covers the file
-- manager, else when it is exposed.
function M.relistWhenExposed()
    local fm = liveFM()
    if not (fm and fm.file_chooser) then return end
    fm.file_chooser._sui_lazy_listing = true
    if not _fileManagerCovered(fm) then _materializeLazyListing() end
end

-- Marks file manager `fm` as navigated on purpose, so the screen reopen that
-- a close in this same tick schedules leaves the screen closed. The mark is
-- dropped the tick after next, once that reopen has run; a newer mark is kept.
function M.markShowFolderPending(fm)
    local mark = {}
    fm._sui_show_folder_pending = mark
    UIManager:tickAfterNext(function()
        if fm._sui_show_folder_pending == mark then fm._sui_show_folder_pending = nil end
    end)
end

-- Lists the folders behind the folder covers of the live file manager's page.
local function _warmFolderCovers()
    local fm = liveFM()
    local fc = fm and fm.file_chooser
    local FolderCovers = package.loaded["features/library/sui_foldercovers"]
    if fc and not fc._sui_lazy_listing and FolderCovers then
        FolderCovers.warmFolderListings(fc)
    end
end

-- Metadata dimension listed by each tab of the bar that has one.
local _TAB_DIMENSIONS = { browse_authors = "author", browse_series = "series", browse_tags = "tags" }

-- Fills the data caches of the metadata tabs on the bar, in two steps per tab
-- (its values, then the files behind them) with an input read between steps,
-- so the first switch to a tab after the plugin loads reads no data. A newer
-- call supersedes a pending one.
local _tab_warm_token = 0
local function _scheduleIdleTabWarm()
    _tab_warm_token = _tab_warm_token + 1
    local token = _tab_warm_token
    local steps = {}
    for _, action_id in ipairs(Config.loadTabConfig()) do
        local dimension = _TAB_DIMENSIONS[action_id]
        if dimension then
            steps[#steps + 1] = { dimension, "values" }
            steps[#steps + 1] = { dimension, "counts" }
        end
    end
    local i = 0
    local function step()
        if token ~= _tab_warm_token or isAppExiting() then return end
        local fm = liveFM()
        local BrowseMeta = package.loaded["features/library/sui_library_browse"]
        i = i + 1
        if not (fm and fm.file_chooser and BrowseMeta and steps[i]) then return end
        Perf.mark("tab warm " .. steps[i][1] .. " " .. steps[i][2] .. " start")
        BrowseMeta.warmTabData(fm.file_chooser, steps[i][1], steps[i][2])
        Perf.mark("tab warm " .. steps[i][1] .. " " .. steps[i][2] .. " done")
        if steps[i + 1] then UI.scheduleAfterRound(0.02, step) end
    end
    UI.scheduleAfterRound(0.02, step)
end

M.scheduleIdleTabWarm = _scheduleIdleTabWarm

-- Lists the deferred folder, then the folders behind its covers, one second
-- from now (with an input read between the two) so the first visit to the
-- library does not wait for them. Waits, a second at a time and up to five
-- times, while the visible Home Screen still has a data pass pending. A newer
-- call supersedes a pending one.
local _idle_warm_token = 0
local _IDLE_WARM_MAX_WAITS = 5
local function _scheduleIdleLibraryWarm()
    _idle_warm_token = _idle_warm_token + 1
    local token = _idle_warm_token
    local waits = 0
    local function warm()
        if token ~= _idle_warm_token or isAppExiting() or not liveFM() then return end
        local SE = liveEngine()
        local hs = SE and SE.visible("hs")
        if hs and hs._refresh_scheduled and waits < _IDLE_WARM_MAX_WAITS then
            waits = waits + 1
            UIManager:scheduleIn(1, warm)
            return
        end
        _materializeLazyListing()
        UI.scheduleAfterRound(0.02, function()
            _warmFolderCovers()
            _scheduleIdleTabWarm()
        end)
    end
    UIManager:scheduleIn(1, warm)
end

-- Runs `fn` with the listing of any file manager it creates deferred.
local function _withLazyListing(fn, ...)
    M.lazy_listing_pending = true
    local ok, err = pcall(fn, ...)
    M.lazy_listing_pending = false
    if not ok then error(err, 0) end
end

-- Runs `open`, which raises or shows the homescreen. When no screen covers
-- the file manager afterwards, or `open` failed, its deferred listing is
-- materialized before the error propagates.
local function _openScreenOrList(open)
    local ok, err = pcall(open)
    local SE = liveEngine()
    if not (SE and SE.visible("hs")) then
        _materializeLazyListing()
        _scheduleIdleTabWarm()
    end
    if not ok then error(err, 0) end
end

-- Widgets that receive navbar injection by name, in addition to those already
-- sized to the content area (_navbar_height_reduced).
local INJECT_NAMES = { collections = true, history = true, coll_list = true, homescreen = true }

-- Whether the widget is one the navbar is injected into. Also returns the
-- matching bar descriptor, if any.
local function _receivesNavbar(widget)
    local desc = UI.BarInjection.matchWidget(widget)
    local receives = widget._navbar_height_reduced
        or (widget.name and INJECT_NAMES[widget.name])
        or desc ~= nil
    return receives and true or false, desc
end

M.Titlebar = Titlebar
M.makeQaTap = _makeQaTap
M.closeClosingNotice = closeClosingNotice
M.isAppExiting = isAppExiting
M.isTransientToast = _isTransientToast
M.closeOrphanedPopups = _closeOrphanedPopups
M.liveFM = liveFM
M.windowOverFileManager = _windowOverFileManager
M.liveHS = liveHS
M.liveEngine = liveEngine
M.scheduleIdleLibraryWarm = _scheduleIdleLibraryWarm
M.withLazyListing = _withLazyListing
M.openScreenOrList = _openScreenOrList
M.receivesNavbar = _receivesNavbar

return M
