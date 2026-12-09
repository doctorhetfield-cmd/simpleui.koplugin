-- sui_reader_return_patches.lua — SimpleUI
-- Closing the reader and returning to the Home Screen or the library: the
-- close paths, the reader hooks, the wake from suspend and the Dispatcher.

local UIManager = require("ui/uimanager")
local Device    = require("device")
local Screen    = Device.screen
local logger    = require("logger")
local Config    = require("infra/sui_config")
local WindowStack = require("infra/sui_window_stack")
local UI        = require("infra/sui_core")
local Bottombar = require("screens/sui_bottombar")
local SUISettings = require("infra/sui_store")
local WindowHooks  = require("infra/sui_window_hooks")
local HookState    = require("infra/sui_hook_state")
local Perf         = require("infra/sui_perf")
local CoverTransition = require("features/sui_cover_transition")
local NavState = require("infra/patches/sui_nav_state")

local _makeQaTap = NavState.makeQaTap
local closeClosingNotice = NavState.closeClosingNotice
local isAppExiting = NavState.isAppExiting
local _closeOrphanedPopups = NavState.closeOrphanedPopups
local liveFM = NavState.liveFM
local liveHS = NavState.liveHS
local liveEngine = NavState.liveEngine
local _materializeLazyListing = NavState.materializeLazyListing
local _scheduleIdleLibraryWarm = NavState.scheduleIdleLibraryWarm
local _withLazyListing = NavState.withLazyListing
local _openScreenOrList = NavState.openScreenOrList
local isStartWithHS = Config.isStartWithHomescreen

local M = {}

-- ---------------------------------------------------------------------------
-- Reader-close helpers for gesture actions
-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- _prepareReaderClose
--
-- Flags for an explicit reader→Homescreen close.
-- The book-close target is intentionally NOT applied here — that setting
-- only affects native KOReader closes (see the screen reopen step / FM onShow).
-- Explicit SimpleUI destinations always win (HS, Library, History, …).
-- Returns: file, prev_action
-- ---------------------------------------------------------------------------
local function _prepareReaderClose(plugin, readerui, via_gesture)
    local file = readerui.document and readerui.document.file
    local prev_action = plugin.active_action
    plugin._closing_via_gesture = via_gesture
    -- Mark tearing_down so the screen reopen step does not try
    -- to re-open the HS a second time while our close is in progress.
    readerui.tearing_down = true

    return file, prev_action
end

-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
-- Shared reader-exit helpers
-- ---------------------------------------------------------------------------

-- Inject / refresh the Homescreen bottom bar on an existing instance.
local function _injectHomescreenBar(plugin, inst, prev_action)
    local tabs = Config.loadTabConfig()
    Bottombar.setActiveAndRefreshFM(plugin, "homescreen", tabs)
    Bottombar.setActiveTab(inst, "homescreen", tabs)
    inst._navbar_injected = true
    if prev_action ~= nil then
        inst._navbar_prev_action = prev_action
    end
end

-- Close the reader and restore the FileManager underneath.
-- Does NOT set _suppress_closing_notice: that flag is reserved for
-- reloadDocument (patchReloadDocument). Explicit exits must still show the
-- "Closing book…" notice / cover transition when the user has them enabled.
local function _teardownReader(readerui, file)
    readerui:onClose(false)
    Perf.mark("reader onClose done")
    readerui:showFileManager(file)
    Perf.mark("showFileManager done")
end

-- ---------------------------------------------------------------------------
-- _raiseParkedScreen — warm-path promotion of a soft-parked screen instance.
--
-- Counterpart to ScreenWidget:onShowingReader's soft-park branch (see
-- engines/sui_screen_engine.lua). When the reader opened, a parked HS was
-- left alive at the bottom of the UIManager window stack instead of being
-- torn down. This function:
--   1. Confirms the built-in screen is actually parked (bails out otherwise).
--   2. Moves it to the top of the window stack.
--   3. Clears _parked, re-injects the navbar, repaints and refreshes data in place.
--
-- `page` (optional) is the page to show instead of the one it was parked on.
-- Returns true  → warm-path taken, caller must NOT build/show a fresh instance.
-- Returns false → nothing was parked, or it was evicted unexpectedly.
-- ---------------------------------------------------------------------------
local function _raiseParkedScreen(plugin, prev_action, page)
    if isAppExiting() then return false end
    local SE = liveEngine()
    local inst = SE and SE.unpark("hs")
    if not inst then return false end

    local live = UI.getLivePlugin(plugin)
    _injectHomescreenBar(live, inst, prev_action)
    inst._on_qa_tap   = _makeQaTap(plugin)
    inst._on_goal_tap = live._goalTapCallback

    local ok, err = pcall(inst._resumeFromPark, inst, page)
    if not ok then logger.warn("simpleui: resume failed:", err) end
    closeClosingNotice(plugin)
    return true
end

M.raiseParkedScreen = _raiseParkedScreen

-- Cold-path HS show: activate the homescreen tab in the FM bar, then call
-- HS.show() with the standard callbacks.  Sets _navbar_prev_action on the
-- freshly-created instance.
-- Caller must guard against the visible screen already being set (warm path).
local function _showHSCold(plugin_ref, HS, prev_action)
    if isAppExiting() then return end
    Perf.mark("showHSCold start")
    local tabs = Config.loadTabConfig()
    Bottombar.setActiveAndRefreshFM(plugin_ref, "homescreen", tabs)
    if _raiseParkedScreen(plugin_ref, prev_action) then return end
    HS.show(_makeQaTap(plugin_ref), plugin_ref._goalTapCallback)
    local inst = liveEngine().visible("hs")
    if inst then inst._navbar_prev_action = prev_action end
    closeClosingNotice(plugin_ref)
end

-- ---------------------------------------------------------------------------
-- _closeReaderToHomescreenSync
--
-- Shared by closeReaderToHomescreen (async nextTick) and wireReaderMenuFMTab
-- (synchronous, so TouchMenu forceRePaint sees the destination already up).
--
-- Soft-park (fast, when cover-close transition is off):
--   1. Inject bar + promote still-parked HS + full dirty (immediate paint).
--      Keep _parked so ReaderUI onCloseWidget does not destroy it.
--   2. Next tick: teardown reader, then _raiseParkedScreen (unpark + stats).
--
-- Cover-close enabled, or no parked instance: teardown first (cover paints
-- over the book), then raise/show HS under the cover and re-assert cover on top.
-- ---------------------------------------------------------------------------
local function _closeReaderToHomescreenSync(plugin, readerui, file, prev_action)
    if isAppExiting() then return end

    local HS = liveHS() or (function()
        local ok, HS = pcall(require, "screens/sui_homescreen"); return ok and HS
    end)()

    if not HS then
        _teardownReader(readerui, file)
        return
    end

    local SE = liveEngine()
    local inst = SE.alive("hs")
    _closeOrphanedPopups(liveFM(), inst)

    -- Cover-close transition must paint over the book first. Skip HS-first
    -- when it is enabled so onCloseDocument can show the cover on the
    -- still-visible reader, then raise HS underneath the cover.
    local cover_first = CoverTransition.isCloseEnabled()

    if SE.getParked("hs") and not cover_first then
        readerui._sui_raises_parked = true
        -- Immediate paint while still parked (survives onCloseWidget).
        _injectHomescreenBar(plugin, inst, prev_action)
        WindowStack.moveToTop(UIManager._window_stack, inst)
        UIManager:setDirty(inst, "ui")

        UIManager:nextTick(function()
            if isAppExiting() then return end
            local RUI2 = package.loaded["apps/reader/readerui"]
            if not (RUI2 and RUI2.instance == readerui) then return end

            _withLazyListing(_teardownReader, readerui, file)
            _openScreenOrList(function()
                if not _raiseParkedScreen(plugin, prev_action) then
                    if not SE.visible("hs") then
                        _showHSCold(plugin, HS, prev_action)
                    end
                end
            end)
            if SE.visible("hs") then _scheduleIdleLibraryWarm() end
        end)
        return
    end

    -- Close-first: book (and optional cover) visible, then raise/show HS.
    _withLazyListing(_teardownReader, readerui, file)
    _openScreenOrList(function()
        if not _raiseParkedScreen(plugin, prev_action) then
            if not SE.visible("hs") then
                _showHSCold(plugin, HS, prev_action)
            end
        end
    end)
    if SE.visible("hs") then _scheduleIdleLibraryWarm() end
    -- HS raise in the same tick would bury the cover; keep cover on top.
    if CoverTransition.isShowing() then
        CoverTransition.ensureOnTop()
    end
end

-- True when closing `readerui` raises the Home Screen parked under it, which
-- is then shown at once. A plain close (menu, native Home) is predicted with
-- the conditions of _reopenAfterReaderClose; closes elsewhere mark the reader
-- with _navbar_closing_intentionally or tearing_down.
function M.closeRaisesParkedScreen(readerui)
    if not readerui or isAppExiting() then return false end
    local SE = liveEngine()
    local parked = SE and SE.getParked("hs")
    if not (parked and parked._parked == "reader") then return false end
    if readerui._sui_raises_parked then return true end
    return not readerui.tearing_down
        and not readerui._navbar_closing_intentionally
        and Config.getBookCloseTarget() == Config.BOOK_CLOSE_TARGET.HOMESCREEN
end

-- via_gesture controls the closing-notice mode ("gesture_only" vs menu).
-- Gesture / dispatcher / hardware Home: nextTick (no forceRePaint follows).
-- TouchMenu FM tab: calls _closeReaderToHomescreenSync directly (sync).
function M.closeReaderToHomescreen(plugin, via_gesture)
    if via_gesture == nil then via_gesture = true end
    local RUI = package.loaded["apps/reader/readerui"]
    if not (RUI and RUI.instance) then return end
    local readerui = RUI.instance
    -- A close is already in progress for this reader.
    if readerui.tearing_down then return end

    local file, prev_action =
        _prepareReaderClose(plugin, readerui, via_gesture)

    UIManager:nextTick(function()
        local RUI2 = package.loaded["apps/reader/readerui"]
        if not (RUI2 and RUI2.instance == readerui) then return end
        _closeReaderToHomescreenSync(plugin, readerui, file, prev_action)
    end)
end


-- Suppress the "Closing book…" notice during document reloads triggered by
-- formatting changes (font size, margins, line spacing, etc.).
--
-- KOReader's ReaderUI:reloadDocument() calls self:onClose(false) internally,
-- which fires onCloseDocument — the same event we use to show the notice.
-- There is no way to distinguish a reload-triggered close from a real close
-- inside onCloseDocument itself, so we set _suppress_closing_notice on the
-- plugin just before the original reloadDocument runs.  The flag is consumed
-- (and cleared) unconditionally at the top of onCloseDocument.
--
-- Applied once per ReaderUI instance (guard: _simpleui_reload_patched).
function M.patchReloadDocument(plugin, readerui)
    if not readerui then return end
    if readerui._simpleui_reload_patched then return end
    local orig = readerui.reloadDocument
    if type(orig) ~= "function" then return end
    readerui.reloadDocument = function(self, ...)
        plugin._suppress_closing_notice = true

        -- Single source of truth for "we're inside a reloadDocument()-driven
        -- close/reopen" for the whole window, both the close and the
        -- reopen side. Lives on UIManager, NOT on `plugin` — the reload
        -- rebuilds a brand new ReaderUI, and KOReader's plugin loader
        -- constructs a brand new SimpleUIPlugin instance for it too (exactly
        -- as it does for a normal open), re-running installAll and
        -- recording that instance as the live plugin of the window hooks
        -- *before* the rebuilt ReaderUI is ever shown. A flag set on the OLD
        -- plugin instance would silently read back as nil by the time the
        -- new ReaderUI's UIManager.show call happens — which is exactly what
        -- let the Cover Transition guards below fail intermittently. UIManager
        -- itself is never recreated, so a flag stored there survives the
        -- plugin-instance swap, like the window hooks state does.
        -- Read by:
        --   - the close steps of the window hooks: push the reload blocker right after the
        --     old ReaderUI closes, and stands the Home-Screen-raise fallback
        --     down so it is never raised because of this close.
        --   - patchReaderShowCoroutine / the reader steps of the window hooks: skip both
        --     CoverTransition open-side trigger points for a reload (no
        --     cover flash wanted either).
        --
        -- Cleared event-driven, by the reader steps of the window hooks, exactly when the
        -- rebuilt ReaderUI is actually shown — NOT here on a fixed nextTick.
        -- showReaderCoroutine's document load can legitimately span more
        -- than one tick (slow opens, e.g. right after background
        -- rerendering finishes), so a fixed one-tick clear here could fire
        -- before the new ReaderUI is shown, leaving the guards below
        -- unprotected for exactly the slow case where they matter most.
        UIManager._simpleui_reload_in_progress = true

        local ret = { orig(self, ...) }

        -- Safety net only: if the reload errored out before the new
        -- ReaderUI was ever shown, the event-driven clear in
        -- those steps never run, and both this flag and the
        -- blocker would otherwise linger forever. Give it a generous
        -- real-time window (legitimate reloads with background
        -- rerendering can themselves take several seconds) rather than a
        -- single tick, so this never races the legitimate case.
        UIManager:scheduleIn(8, function()
            if not UIManager._simpleui_reload_in_progress then return end
            UIManager._simpleui_reload_in_progress = nil
            if UIManager._simpleui_reload_blocker then
                local blocker_leftover = UIManager._simpleui_reload_blocker
                UIManager._simpleui_reload_blocker = nil
                pcall(WindowHooks.origClose(), UIManager, blocker_leftover)
            end
        end)

        return table.unpack(ret)
    end
    readerui._simpleui_reload_patched = true
end

-- ---------------------------------------------------------------------------
-- ReaderUI.showReaderCoroutine — class-level patch, installed once.
--
-- KOReader shows a plain "Opening file '...'." InfoMessage synchronously at
-- the very top of showReaderCoroutine, before the (potentially slow) actual
-- document load happens on the next tick. When Cover Transition's open side
-- is enabled, that notice is what stays on screen for the whole load — our
-- existing ReaderUI-shown hook further down fires too late to hide it, it
-- only masks the final instant the reader itself appears.
--
-- Rather than reimplementing showReaderCoroutine's coroutine/crash-handling
-- body (out of scope for this feature, and a maintenance burden across
-- KOReader versions), this only flags the file about to be opened; the
-- existing single UIManager.show wrapper (infra/patches/sui_window_steps_patches.lua) recognises the very next
-- InfoMessage call as that notice and substitutes the cover for it. Nothing
-- here duplicates or second-guesses KOReader's own opening logic.
-- ---------------------------------------------------------------------------
local SHOW_COROUTINE_STATE = "_simpleui_show_coroutine"

function M.patchReaderShowCoroutine(plugin)
    local ok, ReaderUI = pcall(require, "apps/reader/readerui")
    if not ok or not ReaderUI then return end
    local state = HookState.acquire(ReaderUI, SHOW_COROUTINE_STATE, plugin)
    if not state then return end

    local orig = ReaderUI.showReaderCoroutine
    HookState.add(state, ReaderUI, "showReaderCoroutine", function(self, file, provider, seamless)
        -- Reload-triggered reopen (font size, margins, line spacing, ...):
        -- never engage the CoverTransition open side for it — no cover flash
        -- wanted for an internal reload. KOReader's own "Opening file
        -- '...'." notice is left alone and shows normally; the Home Screen
        -- reveal it would otherwise sit over is handled directly in
        -- the reload blocker close step, not by hiding this notice.
        if not UIManager._simpleui_reload_in_progress
                and not seamless and CoverTransition.isOpenEnabled() then
            CoverTransition._pending_open_file = file
        end
        return orig(self, file, provider, seamless)
    end)
end


function M.wireReaderMenuFMTab(plugin, readerui)
    if not (readerui and readerui.menu) then return end
    local menu_ref = readerui.menu
    if menu_ref._simpleui_fm_tab_wrapped then return end
    local items = menu_ref.menu_items
    if not (items and items.filemanager) then return end

    items.filemanager.callback = function()
        -- Synchronous close: TouchMenuItem:onTapSelect forceRePaint()s after
        -- this callback, so the destination must already be on the stack.

        if menu_ref.onTapCloseMenu then menu_ref:onTapCloseMenu() end

        -- Native TouchMenu exit is the only path that honours the book-close
        -- target. Explicit SimpleUI destinations (gesture Home, QA Home,
        -- QA Library, …) never consult it.
        local target = Config.getBookCloseTarget()
        if target == Config.BOOK_CLOSE_TARGET.LIBRARY then
            M.closeReaderToLibrary(plugin)
            return
        end
        if target == Config.BOOK_CLOSE_TARGET.BOOK_FOLDER then
            local file = readerui.document and readerui.document.file
            plugin._closing_via_gesture = false
            readerui.tearing_down = true
            readerui:onClose(false)
            readerui:showFileManager(file)
            local SE = liveEngine()
            if SE then SE.dropParked() end
            plugin.active_action = "home"
            return
        end

        local file, prev_action =
            _prepareReaderClose(plugin, readerui, false)
        _closeReaderToHomescreenSync(plugin, readerui, file, prev_action)
    end
    menu_ref._simpleui_fm_tab_wrapped = true
end

-- ---------------------------------------------------------------------------
-- wireReaderHomeKey
--
-- Natively, ReaderUI:registerKeyEvents() binds the Home key to onHome(),
-- which closes the reader straight into the file manager (onClose +
-- showFileManager, no Homescreen). When the "Home Button Opens Home Screen"
-- behaviour setting is on, redirect that single instance-level entry point
-- to our flash-free reader→Homescreen path instead — the same one used by
-- the "Go to Homescreen" gesture/dispatcher action — so the hardware button
-- matches Start-with-Homescreen users' expectations instead of always
-- dropping into the FM.
--
-- Gated on Config.deviceHasHomeKey() (event_map contains "Home"). Devices
-- without a Home mapping never install the wrapper; the setting is also
-- hidden from their menu (see makeBehaviourMenuItems).
--
-- via_gesture=true: a hardware button press behaves like a gesture, not a
-- menu tap — no TouchMenu forceRePaint() follows it, so the async nextTick
-- path (same as onSimpleUIGoHomescreen) is safe and keeps "gesture_only"
-- closing-notice mode consistent.
--
-- Applied once per ReaderUI instance (guard: _simpleui_home_key_patched).
-- ---------------------------------------------------------------------------
function M.wireReaderHomeKey(plugin, readerui)
    if not (readerui and Config.deviceHasHomeKey()) then return end
    if readerui._simpleui_home_key_patched then return end
    local orig = readerui.onHome
    if type(orig) ~= "function" then return end

    readerui.onHome = function(self, ...)
        if SUISettings:isTrue("simpleui_home_key_opens_hs") then
            M.closeReaderToHomescreen(plugin, true)
            return true
        end
        return orig(self, ...)
    end
    readerui._simpleui_home_key_patched = true
end

-- Close the reader and land on the Library (FM at home_dir) with no
-- Homescreen on top. Safe when the reader is not open (no-op).
function M.closeReaderToLibrary(plugin)
    local RUI = package.loaded["apps/reader/readerui"]
    if not (RUI and RUI.instance) then return end
    local readerui = RUI.instance

    -- Skip HS re-open in the screen reopen step (same flag as tab-nav closes).
    readerui._navbar_closing_intentionally = true

    local file = readerui.document and readerui.document.file
    plugin._closing_via_gesture = true
    readerui.tearing_down = true
    readerui:onClose()
    readerui:showFileManager(file)

    local SE = liveEngine()
    if SE then SE.dropParked() end

    UIManager:scheduleIn(0, function()
        local fm_ref = liveFM()
        if not fm_ref then return end
        local home = G_reader_settings:readSetting("home_dir")
        local lfs  = require("libs/libkoreader-lfs")
        if not home or lfs.attributes(home, "mode") ~= "directory" then
            home = require("device").home_dir
        end
        if home and fm_ref.file_chooser then
            fm_ref._navbar_suppress_path_change = true
            fm_ref.file_chooser:changeToPath(home)
            fm_ref._navbar_suppress_path_change = nil
            if fm_ref.updateTitleBarPath then
                pcall(function() fm_ref:updateTitleBarPath(home, true) end)
            end
        elseif fm_ref.file_chooser then
            fm_ref.file_chooser:refreshPath()
        end
        local tabs = Config.loadTabConfig()
        plugin.active_action = "home"
        Bottombar.showActiveTab(fm_ref, "home", tabs)
    end)
end


-- Leaves the open reader for the destination of action_id. Returns false when
-- no reader is open. Destinations other than "home" and "homescreen" land on
-- the library and then replay the action on the live file manager.
function M.leaveReaderFor(plugin, action_id)
    local RUI = package.loaded["apps/reader/readerui"]
    if not (RUI and RUI.instance) then return false end
    if action_id == "homescreen" then
        M.closeReaderToHomescreen(plugin, false)
        return true
    end
    M.closeReaderToLibrary(plugin)
    if action_id ~= "home" then
        -- closeReaderToLibrary finishes the file manager setup on its own
        -- scheduled tick; replay one beat later so file_chooser exists.
        UIManager:scheduleIn(0.05, function()
            local live_fm = liveFM()
            if not live_fm then return end
            local live_plugin = live_fm._simpleui_plugin or plugin
            live_plugin:_activateAction(action_id, live_fm)
        end)
    end
    return true
end


-- Closes the windows open over `reader` (its menus and dialogs), topmost
-- first; the screensaver stays.
local function _closeWindowsOverReader(reader)
    local stack = UI.getWindowStack()
    local idx = WindowStack.indexOf(stack, reader)
    if not idx then return end
    local Screensaver = package.loaded["ui/screensaver"]
    local over = {}
    for i = #stack, idx + 1, -1 do
        local w = stack[i].widget
        if not (Screensaver and (w == Screensaver.screensaver_widget
                or w == Screensaver.screensaver_lock_widget)) then
            over[#over + 1] = w
        end
    end
    for _, w in ipairs(over) do UIManager:close(w) end
end

-- ---------------------------------------------------------------------------
-- showHSAfterResume
-- Opens the homescreen after the device wakes from suspend.
--
-- Normal mode (force=false/nil): runs only when "Start with Homescreen" is
-- active, the reader is closed, and the homescreen is not already visible.
-- The homescreen tab does NOT need to be present in the navbar for this to
-- fire.
--
-- Forced mode (force=true): used by "Return to Home Screen on Wakeup". Bypasses
-- the isStartWithHS() gate entirely, and — unlike normal mode — also handles
-- the reader being open: it closes the reader via closeReaderToHomescreen()
-- first (which raises/shows the HS itself), then returns. This lets the
-- feature work even when the user was mid-book at the moment of suspend.
--
-- Called from SimpleUIPlugin:onResume() in main.lua.
-- ---------------------------------------------------------------------------

function M.showHSAfterResume(plugin, force)
    if not (force or isStartWithHS()) then return end

    local RUI = package.loaded["apps/reader/readerui"]
    if RUI and RUI.instance then
        if not force then return end
        -- Forced path: the reader is open on wakeup but the user wants the
        -- Homescreen regardless. closeReaderToHomescreen() already performs
        -- onClose(false) + showFileManager() + raising/showing the HS, so
        -- there is nothing left to do here once it has been scheduled. The
        -- reader's open menus and dialogs close with it.
        _closeWindowsOverReader(RUI.instance)
        M.closeReaderToHomescreen(plugin, false)
        return
    end

    local tabs = Config.loadTabConfig()
    -- Note: we intentionally do NOT require the "homescreen" tab to be in
    -- the navbar. "Start with Home Screen" is a launch behaviour that should
    -- work regardless of whether the user keeps the tab visible.

    local SE = liveEngine()
    local hs_open = SE and SE.visible("hs")
    if hs_open then
        -- The homescreen was already open when the device suspended (e.g. the
        -- touch menu was open on top of it).  We must NOT re-show the HS, but
        -- we DO need to refresh the QA tap callback in case it captured a now-
        -- stale FileManager reference.  main.lua:onResume does this too, but
        -- the callback here is the authoritative one passed to HS.show() — keep
        -- both in sync so whichever fires first is already correct.
        hs_open._on_qa_tap = _makeQaTap(plugin)
        return
    end

    if isAppExiting() then return end

    -- Defer until the event loop has settled after the resume chain.
    UIManager:scheduleIn(0, function()
        if isAppExiting() then return end
        local RUI2 = package.loaded["apps/reader/readerui"]
        if RUI2 and RUI2.instance then return end
        local SE2 = liveEngine()
        local hs2_open = SE2 and SE2.visible("hs")
        if hs2_open then
            -- Same staleness guard for the deferred path: the HS appeared
            -- between the outer check and the scheduleIn(0) callback.
            hs2_open._on_qa_tap = _makeQaTap(plugin)
            return
        end

        local fm = liveFM()
        if not fm then return end
        -- A menu or dialog left open over the Library stays on top.
        if NavState.windowOverFileManager(fm) then return end

        local HS = liveHS() or (function()
            local ok, HS = pcall(require, "screens/sui_homescreen"); return ok and HS
        end)()
        if not HS then return end
        SE2 = liveEngine()

        local prev_action = plugin.active_action
        -- Always start at page 1 after resume; restoring the last page
        -- would be disorienting after waking from standby. A parked screen
        -- is reused.
        if _raiseParkedScreen(plugin, prev_action, 1) then return end
        Bottombar.setActiveAndRefreshFM(plugin, "homescreen", Config.loadTabConfig())
        SE2.setSavedPage("hs", 1)
        HS.show(_makeQaTap(plugin), plugin._goalTapCallback)
        local hs_inst = SE2.visible("hs")
        if hs_inst then hs_inst._navbar_prev_action = prev_action end
    end)
end

-- ---------------------------------------------------------------------------
-- Dispatcher:execute patch
-- When a screen (Homescreen or Custom Screen) is active, UIManager:sendEvent
-- delivers only to the top widget. Since the screen sits on top, events like
-- ShowColl / ShowCollList / ProfileExecute are never received by the FM. Fix:
-- temporarily sink the screen to the bottom of the window stack so the FM's
-- plugins receive sendEvent normally, then restore. Afterwards the quick
-- actions follow any state the action changed (e.g. a server switched).
-- ---------------------------------------------------------------------------

local DISPATCHER_STATE = "_simpleui_dispatcher"

function M.patchDispatcher(plugin)
    local ok, Dispatcher = pcall(require, "dispatcher")
    if not (ok and Dispatcher) then return end
    local state = HookState.acquire(Dispatcher, DISPATCHER_STATE, plugin)
    if state then
        local orig_execute = Dispatcher.execute

        local function executeUnderScreen(self, settings, exec_props)
            local SE = liveEngine()
            if not SE then return orig_execute(self, settings, exec_props) end

            -- Topmost live screen (built-in Homescreen or Custom Screen).
            local stack   = UIManager._window_stack
            local hs_inst, hs_idx
            local live = {}
            for _, id in ipairs(SE.visibleScreenIds()) do
                local inst = SE.alive(id)
                if inst then live[inst] = true end
            end
            for i = #stack, 1, -1 do
                if live[stack[i].widget] then
                    hs_inst, hs_idx = stack[i].widget, i
                    break
                end
            end
            if not hs_inst then return orig_execute(self, settings, exec_props) end

            -- Sink the screen to the bottom of the stack.
            if hs_idx and hs_idx > 1 then
                -- The action may act on the file list.
                _materializeLazyListing()
                local entry = table.remove(stack, hs_idx)
                table.insert(stack, 1, entry)
            end

            local ok2, err = pcall(orig_execute, self, settings, exec_props)

            -- Navigation can park the screen below the FileManager. Restore
            -- it only if the same instance is still the visible screen.
            if hs_idx and hs_idx > 1 and SE.visible(hs_inst._id) == hs_inst then
                for i, entry in ipairs(stack) do
                    if entry.widget == hs_inst then
                        local e = table.remove(stack, i)
                        table.insert(stack, hs_idx, e)
                        break
                    end
                end
            end

            if not ok2 then
                logger.warn("simpleui: Dispatcher:execute error:", err)
            end
        end

        HookState.add(state, Dispatcher, "execute", function(self, settings, exec_props)
            local res = executeUnderScreen(self, settings, exec_props)
            local QA = package.loaded["features/sui_quickactions"]
            if QA then QA.afterDispatch(settings) end
            return res
        end)
    end
end

M.showHSCold = _showHSCold

function M.install(plugin)
    M.patchDispatcher(plugin)
    M.patchReaderShowCoroutine(plugin)
end

function M.uninstall(plugin)
    local ReaderUI = package.loaded["apps/reader/readerui"]
    if ReaderUI then HookState.release(ReaderUI, SHOW_COROUTINE_STATE, plugin, true) end

    local Dispatcher = package.loaded["dispatcher"]
    if Dispatcher then HookState.release(Dispatcher, DISPATCHER_STATE, plugin, true) end
end

return M
