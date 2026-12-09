-- sui_filemanager_patches.lua — SimpleUI
-- Patches the file manager: layout and navbar, the file chooser hooks, the
-- tab-to-path resolver, the D-pad navbar focus and the file safety hooks.

local UIManager = require("ui/uimanager")
local Device    = require("device")
local Screen    = Device.screen
local logger    = require("logger")
local _         = require("infra/sui_i18n").translate
local Config    = require("infra/sui_config")
local UI        = require("infra/sui_core")
local Bottombar = require("screens/sui_bottombar")
local SUISettings = require("infra/sui_store")
local HookState    = require("infra/sui_hook_state")
local Perf         = require("infra/sui_perf")
local NavState     = require("infra/patches/sui_nav_state")
local Menus        = require("infra/patches/sui_menus_patches")

local FocusManager = NavState.FocusManager
local Titlebar = NavState.Titlebar
local _makeQaTap = NavState.makeQaTap
local liveFM = NavState.liveFM
local liveHS = NavState.liveHS
local liveEngine = NavState.liveEngine
local _withLazyListing = NavState.withLazyListing
local _openScreenOrList = NavState.openScreenOrList
local _scheduleIdleLibraryWarm = NavState.scheduleIdleLibraryWarm
local isStartWithHS = Config.isStartWithHomescreen

local M = {}

-- ---------------------------------------------------------------------------
-- Module-level state
-- ---------------------------------------------------------------------------

-- True after the first FM show on boot; prevents the homescreen auto-open
-- from firing more than once. Reset in M.uninstall so re-enable works cleanly.
local _hs_boot_done = false

-- Navbar keyboard-focus state (D-pad devices only).
-- _navbar_kb_capture: the transparent InputContainer on the UIManager stack,
--   or nil when keyboard focus is inactive.
-- _navbar_kb_idx: 1-based index of the currently focused tab.
-- _navbar_kb_return_fn: optional callback invoked when the user exits focus
--   (e.g. the homescreen restores its own focus instead of the file-chooser).
local _navbar_kb_capture   = nil
local _navbar_kb_idx       = 1
local _navbar_kb_return_fn = nil

-- Set once by patchFileManagerClass so external callers (ScreenWidget)
-- can trigger navbar keyboard focus via M.enterNavbarKbFocus().
local _enterNavbarKbFocus_fn = nil

-- ---------------------------------------------------------------------------
-- FileManager class patches
-- Patches setupLayout, initGesListener, FileChooser.init, and FileChooser.changeToPath.
-- Also wires up the per-instance event handlers: onShow, onCloseAllMenus,
-- onPathChanged, onSetRotationMode, and the D-pad navbar keyboard focus system.
-- ---------------------------------------------------------------------------

local FM_LAYOUT_STATE = "_simpleui_fm_layout"
-- Installed when the file manager first lays itself out.
local FC_NAVBAR_STATE = "_simpleui_fc_navbar"
local FM_REINIT_STATE = "_simpleui_fm_reinit"

-- Patches FileChooser on the class (not per instance) to shrink it to the
-- content area and to flag external path changes. Installed when the file
-- manager first lays itself out.
local function _installFileChooserNavbar(owner)
    local FileChooser = require("ui/widget/filechooser")
    local fc_state = HookState.acquire(FileChooser, FC_NAVBAR_STATE, owner)
    if fc_state then
        local orig_fc_init         = FileChooser.init
        local orig_fc_changeToPath = FileChooser.changeToPath

        -- Shrink the file chooser to leave room for the navbar. While a
        -- reader closes to a covering screen, the file manager's chooser
        -- is built without listing its folder.
        FileChooser.init = function(fc_self)
            if fc_self.height == nil and fc_self.width == nil then
                fc_self.height = UI.getContentHeight()
                fc_self.y      = UI.getContentTop()
            end
            if NavState.lazy_listing_pending and fc_self.name == "filemanager" then
                NavState.lazy_listing_pending = false
                fc_self._sui_lazy_listing = true
                fc_self.refreshPath = function() end
                local ok, err = pcall(orig_fc_init, fc_self)
                fc_self.refreshPath = nil
                if not ok then error(err, 0) end
                return
            end
            orig_fc_init(fc_self)
        end

        -- When an external caller (e.g. native "Show Folder") changes the
        -- path, set a flag so _doShowHS skips re-opening the homescreen.
        -- SimpleUI's own path changes raise _navbar_suppress_path_change
        -- before calling, so they never trigger this flag.
        FileChooser.changeToPath = function(fc_self, path, focused_path)
            fc_self._sui_lazy_listing = nil
            local fm_ref = liveFM()
            if fm_ref and fc_self.ui == fm_ref
                    and not fm_ref._navbar_suppress_path_change then
                -- Do not set the flag while a book is being opened;
                -- changeToPath can be triggered mid-open and would cause
                -- ReaderUI to get the "No reader engine" error.
                local RUI = package.loaded["apps/reader/readerui"]
                if not (RUI and RUI.instance) then
                    fm_ref._sui_show_folder_pending = true
                end
            end
            return orig_fc_changeToPath(fc_self, path, focused_path)
        end
        HookState.track(fc_state, {
            { FileChooser, "init", orig_fc_init },
            { FileChooser, "changeToPath", orig_fc_changeToPath },
        })
    end
end


function M.patchFileManagerClass(plugin)
    local FileManager      = require("apps/filemanager/filemanager")

    -- Refresh the shared "live plugin" pointer on every call -- including
    -- when setup_already_patched is true below.  This is what lets the
    -- one-time-installed setupLayout/onShow/onPathChanged closures (which
    -- captured a `plugin` upvalue from the very first installation) find
    -- their way back to the current instance instead of silently operating
    -- on a stale one after the FM is recreated (e.g. after returning from
    -- the reader, after a rotation reinit, or around a suspend/resume cycle
    -- that tears down and rebuilds the FileManager).
    NavState.live_plugin = plugin

    -- Guard: only wrap FileManager.setupLayout once per session.
    --
    -- patchFileManagerClass is called by installAll on every FM lifecycle event
    -- (including when a new FM instance is created after returning from the reader).
    -- Without this guard, each call adds another wrapper_A on top of the existing
    -- chain.  The outermost wrapper_A calls wrapWithNavbar AFTER patchWallpaperFM's
    -- wrapper_B has already cleared backgrounds, producing a fresh outer
    -- FrameContainer with COLOR_WHITE that nobody clears → wallpaper disappears.
    --
    -- The hook state lives on the FileManager class table so it survives FM instance
    -- recreation.  teardownAll releases it so a full disable→enable cycle reinstalls
    -- the wrapper cleanly.
    local layout_state = HookState.acquire(FileManager, FM_LAYOUT_STATE, plugin)
    local setup_already_patched = layout_state == nil
    -- orig_setupLayout is declared here (outer scope) so the setupLayout closure
    -- below can capture it even though both are inside the guard block.
    local orig_setupLayout = layout_state and FileManager.setupLayout

    -- Navbar touch zones must be processed before FileChooser scroll children.
    UI.applyGesturePriorityHandleEvent(FileManager)

    -- Fix: the native filemanager_swipe handler does not return true, so the
    -- event propagates a second time through WidgetContainer children and every
    -- horizontal swipe advances two pages instead of one. Re-register the zone
    -- with a handler that returns true to consume the event after the page turn.
    -- North/south swipes are intentionally not consumed so FileManagerMenu's
    -- zones can catch them and open the top menu.
    local orig_initGesListener = FileManager.initGesListener
    local function initGesListener(fm_self)
        orig_initGesListener(fm_self)
        fm_self:registerTouchZones({
            {
                id          = "filemanager_swipe",
                ges         = "swipe",
                screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
                handler = function(ges)
                    if ges.direction == "south" or ges.direction == "north" then
                        return false
                    end
                    fm_self:onSwipeFM(ges)
                    return true
                end,
            },
        })
    end
    if layout_state then HookState.add(layout_state, FileManager, "initGesListener", initGesListener) end

    -- ---------------------------------------------------------------------
    -- Home Button → Homescreen (class-level, part of the layout hooks).
    --
    -- Natively FileManager:onHome() calls file_chooser:goHome()/setHome() —
    -- it navigates the file browser, never the SimpleUI Homescreen. When the
    -- "Home Button Opens Home Screen" behaviour setting is on, the Home key
    -- should always land on the Homescreen, whether pressed from inside the
    -- reader (see wireReaderHomeKey) or from the file manager. This mirrors
    -- onSimpleUIGoHomescreen's own outside-the-reader branch, so behaviour
    -- stays identical to using the "Go to Homescreen" gesture.
    --
    -- Gated on Config.deviceHasHomeKey() (event_map contains "Home"), not on
    -- a single platform — PocketBook, reMarkable, Cervantes, Sony, Kindle
    -- models with a Home key, and similar devices all share the same path.
    --
    -- Class-level like initGesListener above (FileManager instances are
    -- recreated often); resolves the live plugin via NavState.live_plugin so the
    -- closure never operates on a stale instance.
    -- ---------------------------------------------------------------------
    if layout_state and Config.deviceHasHomeKey() then
        local orig_onHome = FileManager.onHome
        FileManager.onHome = function(fm_self, ...)
            local live = NavState.live_plugin
            if live and SUISettings:isTrue("simpleui_home_key_opens_hs") then
                local tabs = Config.loadTabConfig()
                live:_navigate("homescreen", fm_self, tabs, false)
                return true
            end
            return orig_onHome(fm_self, ...)
        end
        HookState.track(layout_state, { { FileManager, "onHome", orig_onHome } })
    end

    if not setup_already_patched then
    FileManager.setupLayout = function(fm_self)
        -- Resolve the live plugin instance: this closure is installed once
        -- per session and outlives the instance that installed it, so it
        -- must never capture `plugin`.
        local plugin = NavState.live_plugin
        -- Reset the "first show" guard so onShow reinitialises on the next open.
        fm_self._navbar_already_shown = nil

        -- Reopen any screen (the built-in Homescreen or a Custom Screen)
        -- that closed itself for a cross-family rotation -- see
        -- ScreenWidget:onSetRotationMode in engines/sui_screen_engine.lua.
        -- Done synchronously here, before setupLayout returns, so the
        -- reopened screen is on the UIManager stack before the event loop
        -- drains and paints anything -- an FM flash occurs otherwise, since
        -- a scheduleIn(0) callback would run after the FM's own repaint.
        -- We cannot rely on onShow here because the FM is already on the
        -- UIManager stack during reinit -- onShow only fires on first push.
        local SE = liveEngine()
        for _, pending in pairs(UI.takePendingRotationReopens()) do
            -- Clear the FM invisible flag so it's repaintable again once the
            -- reopened screen is later closed normally.
            local fm2 = liveFM()
            if fm2 then fm2.invisible = nil end
            local qa_tap   = pending.on_qa_tap   or _makeQaTap(plugin)
            local goal_tap = pending.on_goal_tap or plugin._goalTapCallback
            if SE then
                SE._open(pending.instance_cfg, qa_tap, goal_tap)
            end
        end

        _installFileChooserNavbar(plugin)

        -- Patch FileManager.reinit so that external callers requesting a folder
        -- work correctly when the homescreen is on top.
        --
        -- Without this, reinit() silently rebuilds the FM underneath the
        -- homescreen and the user never sees the target folder.
        --
        -- When the homescreen IS open we skip reinit entirely and instead:
        --   1. Close the homescreen intentionally (suppresses _doShowHS reopen).
        --   2. Navigate the already-visible FM to the requested path directly,
        --      bypassing the onShow "go home" reset that showFiles would trigger.
        --   3. Rebuild the navbar bar with the Library tab active.
        --   4. Set _sui_show_folder_pending so that the calling TouchMenu closing
        --      afterwards does not trigger another _doShowHS.
        -- When the homescreen is NOT open the call is a transparent pass-through.
        local reinit_state = HookState.acquire(FileManager, FM_REINIT_STATE, plugin)
        if reinit_state then
            local orig_reinit = FileManager.reinit
            FileManager.reinit = function(fm_self, path, focused_file)
                -- Rotation calls reinit with path=nil; pass those through
                -- unconditionally — they must go through orig_reinit so that
                -- setupLayout rebuilds the FM at the new screen dimensions.
                if not path then
                    return orig_reinit(fm_self, path, focused_file)
                end

                local SE      = liveEngine()
                local hs_inst = SE and SE.visible("hs")

                -- Resolve the target path the same way reinit would.
                local ffiUtil = require("ffi/util")
                local resolved = ffiUtil.realpath(path) or path

                -- Detect whether a foreign fullscreen widget (History,
                -- Collections, etc.) is on top of the FM. These widgets sit
                -- above the FM in the UIManager stack and cover it entirely;
                -- orig_reinit would call setupLayout and rebuild the FM
                -- underneath them, producing a visible glitch. Instead we
                -- close every such widget first, then navigate manually.
                --
                -- Strategy: collect every widget above the FM that is neither
                -- the FM itself nor the SimpleUI homescreen (already handled
                -- via hs_inst), then close them all before proceeding.
                local overlays = {}
                if not hs_inst then
                    local stack = UI.getWindowStack()
                    -- Stack is bottom-to-top; find the FM position first.
                    local fm_pos = 0
                    for i, entry in ipairs(stack) do
                        if entry.widget == fm_self then fm_pos = i; break end
                    end
                    -- Everything above the FM that is not the HS is an overlay.
                    for i = fm_pos + 1, #stack do
                        local w = stack[i].widget
                        if w then overlays[#overlays + 1] = w end
                    end
                end

                -- Pass-through when nothing special is on top: orig_reinit is
                -- correct and complete for the plain FM case.
                if not hs_inst and #overlays == 0 then
                    return orig_reinit(fm_self, path, focused_file)
                end

                -- From here: either the HS is open, or foreign widgets sit
                -- above the FM. Close them all before navigating.

                -- 1a. Close the homescreen intentionally (only when open).
                if hs_inst then
                    hs_inst._navbar_closing_intentionally = true
                    pcall(function() UIManager:close(hs_inst) end)
                    hs_inst._navbar_closing_intentionally = nil
                end

                -- 1b. Close any overlay widgets (History, Collections, …)
                --     top-to-bottom so each close is clean.
                for i = #overlays, 1, -1 do
                    pcall(function() UIManager:close(overlays[i]) end)
                end

                -- 2. Navigate the FM to the requested path.
                --    Suppress onPathChanged — we rebuild the bar explicitly below.
                if fm_self.file_chooser and resolved then
                    fm_self._navbar_suppress_path_change = true
                    pcall(function() fm_self.file_chooser:changeToPath(resolved) end)
                    fm_self._navbar_suppress_path_change = nil
                end

                -- 3. Update the title bar to show the new path.
                if fm_self.updateTitleBarPath then
                    pcall(function() fm_self:updateTitleBarPath(resolved, false) end)
                end

                -- 4. Activate the Library ("home") tab.
                local sui = fm_self._simpleui_plugin
                if sui then sui.active_action = "home" end
                if fm_self._navbar_container then
                    Bottombar.showActiveTab(fm_self, "home", Config.loadTabConfig())
                end

                -- 5. Suppress _doShowHS for the TouchMenu that closes after
                --    the calling menu callback returns (relevant for hs_inst
                --    case; harmless when only an overlay is present).
                fm_self._sui_show_folder_pending = true
            end
            HookState.track(reinit_state, { { FileManager, "reinit", orig_reinit } })
        end

        -- The title bar is built inside setupLayout and sizes the file chooser, so
        -- its style metrics have to apply during the build.
        -- On boot with the homescreen as start screen, the file manager is
        -- covered before its first paint, so its folder is listed only once exposed.
        if not _hs_boot_done and isStartWithHS() then
            _withLazyListing(Titlebar().runWithStyleMetrics, orig_setupLayout, fm_self)
        else
            Titlebar().runWithStyleMetrics(orig_setupLayout, fm_self)
        end

        -- Current screen geometry, compared below with the values stored by
        -- the previous call.
        local cur_w = Screen:getWidth()
        local cur_h = Screen:getHeight()
        local cur_gen = UI.getRotationGeneration()
        local cur_mode = Screen:getRotationMode()
        -- A rotation is detected from any of: width x height, rotation
        -- generation, or rotation mode. A 180° flip keeps width x height, and a
        -- rotation handled by the file manager alone does not bump the
        -- generation, so each signal covers a case the others miss.
        -- Fields stored on the instance start out nil on a freshly built file
        -- manager; _has_prior_layout keeps that first call from counting as a
        -- change.
        local _has_prior_layout = (fm_self._navbar_layout_w ~= nil)
        local _dims_changed = _has_prior_layout and (
            fm_self._navbar_layout_w ~= cur_w
            or fm_self._navbar_layout_h ~= cur_h
            or fm_self._navbar_layout_gen ~= cur_gen
            or fm_self._navbar_layout_mode ~= cur_mode)

        -- Bar metrics are cached until invalidated. A rotation handled here
        -- must drop that cache so the bars are measured for the new geometry.
        if _dims_changed then
            UI.invalidateDimCache()
            logger.dbg("simpleui[rotation]: setupLayout invalidating dim cache",
                "old_w=", fm_self._navbar_layout_w, "old_h=", fm_self._navbar_layout_h,
                "new_w=", cur_w, "new_h=", cur_h,
                "old_gen=", fm_self._navbar_layout_gen, "new_gen=", cur_gen,
                "old_mode=", fm_self._navbar_layout_mode, "new_mode=", cur_mode)
        end

        -- Re-apply title-bar customisations to the fresh TitleBar instance that
        -- orig_setupLayout just created.  We must use reapply (restore + apply)
        -- rather than apply alone: apply guards itself with _titlebar_patched so
        -- it is a no-op on subsequent calls (e.g. after a rotation reinit) unless
        -- the flag is cleared first.  The restore step is safe on a brand-new
        -- title_bar because apply() overwrites all geometry afterwards anyway.
        Titlebar().reapply(fm_self)

        -- The original setupLayout always rebuilds file_chooser, title_bar and
        -- layout, so the content widget is taken fresh on every call and wrapped
        -- once. fm_self[1] is raw content at this point, never an already
        -- wrapped tree. The geometry is stored for the next call's comparison.
        local inner_widget = fm_self[1]
        fm_self._navbar_inner      = inner_widget
        fm_self._navbar_layout_w    = cur_w
        fm_self._navbar_layout_h    = cur_h
        fm_self._navbar_layout_gen  = cur_gen
        fm_self._navbar_layout_mode = cur_mode

        local tabs = Config.loadTabConfig()
        -- Recalculate the correct indicator from the FC path before wrapping.
        -- When setupLayout runs after the reader closes, plugin.active_action
        -- may already be "homescreen" (set by the screen reopen step to prepare
        -- the HS re-open). The wrapWithNavbar call below would then build the
        -- bar with "homescreen" active. Resolving the tab from the path keeps
        -- the bar correct from the start, independently of the HS lifecycle.
        local _wrap_active = plugin.active_action
        local _fc_now = fm_self.file_chooser
        if _fc_now and _fc_now.path then
            _wrap_active = M._resolveTabForPath(_fc_now.path, tabs) or "home"
        end
        local navbar_container, wrapped, bar, topbar, bar_idx, topbar_on2, topbar_idx =
            UI.wrapWithNavbar(inner_widget, _wrap_active, tabs)
        UI.applyNavbarState(fm_self, navbar_container, bar, topbar, bar_idx, topbar_on2, topbar_idx, tabs)
        fm_self[1] = wrapped
        fm_self._simpleui_plugin = plugin

        -- After a rotation, the strip below the file chooser (the bottom bar) is
        -- not part of any repaint the menu requests, and a partial refresh
        -- leaves ghosting when the whole content changes orientation. A full
        -- repaint is requested on the next UI tick, separate from the dirty
        -- marks raised during this call.
        if _dims_changed then
            UIManager:scheduleIn(0, function()
                UIManager:setDirty(fm_self, "full")
            end)
        end

        plugin:_updateFMHomeIcon()

        -- On the very first boot, schedule the homescreen auto-open for onShow.
        if not _hs_boot_done then
            _hs_boot_done = true
            -- Note: we intentionally do NOT require the "homescreen" tab to be
            -- present in the navbar. "Start with Home Screen" is a launch
            -- behaviour, independent of whether the user has kept the tab.
            logger.info("simpleui[diag]: first FM setupLayout start_with_hs=", isStartWithHS())
            if isStartWithHS() then
                plugin.active_action      = "homescreen"
                fm_self._hs_autoopen_pending = true
            end
        end

        -- onShow: fires once the FM is on the UIManager stack.
        local orig_onShow = fm_self.onShow
        fm_self.onShow = function(this)
            Perf.mark("FileManager onShow start")
            if orig_onShow then orig_onShow(this) end
            Perf.mark("FileManager orig onShow done")

            -- Open the homescreen if it was flagged at setupLayout time (boot or rotation).
            if this._hs_autoopen_pending then
                this._hs_autoopen_pending = nil
                local rot_qa_tap   = this._hs_rotation_on_qa_tap
                local rot_goal_tap = this._hs_rotation_on_goal_tap
                this._hs_rotation_on_qa_tap   = nil
                this._hs_rotation_on_goal_tap = nil
                UIManager:scheduleIn(0, function()
                    local HS = liveHS() or (function()
                        local ok, HS = pcall(require, "screens/sui_homescreen"); return ok and HS
                    end)()
                    _openScreenOrList(function()
                        if not HS then return end
                        local qa_tap   = rot_qa_tap   or _makeQaTap(plugin)
                        local goal_tap = rot_goal_tap or plugin._goalTapCallback
                        HS.show(qa_tap, goal_tap)
                    end)
                    _scheduleIdleLibraryWarm()
                end)
                return
            end

            -- Only run the "go home" reset on the first genuine show of this FM
            -- instance. Skip it when the FM reappears after a sub-widget closes.
            if this._navbar_already_shown then return end
            this._navbar_already_shown = true

            if this._navbar_container then
                local t = Config.loadTabConfig()
                -- The book-close target decides the landing folder: the book's
                -- own folder, or the home folder. Explicit SimpleUI paths
                -- (Homescreen, Library, …) force their own landing path after this.
                local return_to_folder = Config.returnsToBookFolder()
                if not return_to_folder then
                    plugin.active_action = "home"
                    local home = G_reader_settings:readSetting("home_dir")
                    local landed_flat = false
                    if home and this.file_chooser then
                        -- Suppress onPathChanged: replaceBar below handles the bar.
                        this._navbar_suppress_path_change = true
                        if this.file_chooser._sui_lazy_listing then
                            -- Listed once the covering screen exposes it.
                            this.file_chooser.path = require("ffi/util").realpath(home) or home
                            this.file_chooser.focused_path = nil
                        else
                            -- The flat view is the Library tab's home.
                            local BM = package.loaded["features/library/sui_library_browse"]
                            if BM and BM.isFlatEnabled() then
                                landed_flat = true
                                BM.activateMode(this, "normal", false)
                            else
                                this.file_chooser:changeToPath(home)
                            end
                        end
                        this._navbar_suppress_path_change = nil
                        -- Explicitly clear the subtitle since onPathChanged was skipped.
                        if this.updateTitleBarPath and not landed_flat then
                            this:updateTitleBarPath(home, true)
                        end
                    end
                end
                local active = return_to_folder
                    and M._resolveTabForPath(this.file_chooser and this.file_chooser.path, t)
                    or "home"
                Bottombar.showActiveTab(this, active, t)
            end
        end

        -- onCloseAllMenus: fires when the KOReader main menu (TouchMenu) closes.
        -- Re-registers touch zones and repaints the bar so stale handlers are fixed.
        -- Also refreshes the homescreen QA tap callback: if the device suspended
        -- while the touch menu was open over the homescreen, the HS survives but
        -- its _on_qa_tap may be stale.  Refreshing it here covers the case where
        -- the user simply closes the touch menu without sleeping (e.g. back-key),
        -- and also acts as a safety net complementing the onResume fix.
        local orig_onCloseAllMenus = fm_self.onCloseAllMenus
        fm_self.onCloseAllMenus = function(this)
            if orig_onCloseAllMenus then orig_onCloseAllMenus(this) end
            -- Refresh the live homescreen's QA tap callback first so it is
            -- current before any repaint that follows.
            local SE = liveEngine()
            local hs_live = SE and SE.visible("hs")
            if hs_live then hs_live._on_qa_tap = _makeQaTap(plugin) end
            if not this._navbar_container then return end
            -- Skip the bar update when navigate() set _navbar_tab_nav_in_progress:
            -- navigate() updates the bar right after this returns.
            if this._navbar_tab_nav_in_progress then return end
            local t = Config.loadTabConfig()
            plugin:_registerTouchZones(this)
            Bottombar.setActiveTab(this, plugin.active_action, t)
            Bottombar.repaintBar(this)
            -- The menu tab bar overlaps the topbar: refresh the topbar region
            -- so nothing of the closed menu stays on screen. The box is read
            -- lazily, once the paint pass has positioned the topbar.
            local bar_topbar = this._navbar_topbar
            if bar_topbar then
                UIManager:setDirty(this, function() return "ui", bar_topbar.dimen end)
            end
        end

        plugin:_registerTouchZones(fm_self)

        -- onPathChanged: update the active tab when the user navigates directories.
        -- Skipped when _navbar_suppress_path_change is set (programmatic navigation).
        fm_self.onPathChanged = function(this, new_path)
            if this._navbar_suppress_path_change then return end

            -- Normalise home_dir once and pass it down to avoid a second read.
            local home_dir_norm = (G_reader_settings:readSetting("home_dir") or ""):gsub("/$", "")
            if this.updateTitleBarPath then
                local is_home = new_path and (new_path:gsub("/$", "") == home_dir_norm)
                this:updateTitleBarPath(new_path, is_home or nil)
            end

            local t          = Config.loadTabConfig()
            local new_active = M._resolveTabForPath(new_path, t, home_dir_norm) or "home"
            plugin.active_action = new_active
            if this._navbar_container then
                Bottombar.showActiveTab(this, new_active, t)
            end
            plugin:_updateFMHomeIcon()

            -- Marks the file browser as visited since the last homescreen
            -- close (consumed by ScreenWidget:onCloseWidget).
            local SE = liveEngine()
            if SE then SE.markLibraryVisited() end
        end

        -- Navbar keyboard focus (D-pad devices only).
        -- Pushes a transparent InputContainer that captures directional keys
        -- while the user navigates tabs, then pops itself on Press or Back.
        -- `idx` focuses that tab instead of the active one; `under_windows`
        -- places the capture right above the bar's widget, below windows
        -- opened over it since, so they keep the keys until they close.
        local _enterNavbarKbFocus
        _enterNavbarKbFocus = function(return_fn, idx, under_windows)
            if not Device:hasDPad() then return end
            if not SUISettings:nilOrTrue("simpleui_bar_enabled") then return end
            if _navbar_kb_capture then return end  -- already active

            _navbar_kb_return_fn = return_fn or false

            -- Focus `idx`, or the currently active tab.
            local tabs = Config.loadTabConfig()
            _navbar_kb_idx = idx or 1
            if not idx then
                for i, t in ipairs(tabs) do
                    if t == plugin.active_action then _navbar_kb_idx = i; break end
                end
            end

            -- Draw the bar with a focus-border on the focused tab.
            local target0 = Menus._getNavbarTarget(liveFM())
            if target0 then
                Bottombar.setKeyFocus(target0, _navbar_kb_idx, plugin.active_action, tabs)
            end

            -- Build the transparent key-capture overlay.
            local InputContainer = require("ui/widget/container/inputcontainer")
            local Geom           = require("ui/geometry")
            local capture = InputContainer:new{
                dimen             = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() },
                covers_fullscreen = false,
            }
            function capture:paintTo() end  -- fully transparent

            local function _moveNavbar(delta)
                local t2      = Config.loadTabConfig()
                _navbar_kb_idx = ((_navbar_kb_idx - 1 + delta + #t2) % #t2) + 1
                local target2 = Menus._getNavbarTarget(liveFM())
                if target2 then
                    Bottombar.setKeyFocus(target2, _navbar_kb_idx, plugin.active_action, t2)
                end
            end

            local function _exitNavbarKb()
                _navbar_kb_capture = nil
                UIManager:close(capture)
                -- Restore the unfocused bar.
                local fm2     = liveFM()
                local target2 = Menus._getNavbarTarget(fm2)
                if target2 then
                    Bottombar.setKeyFocus(target2, nil, plugin.active_action, Config.loadTabConfig())
                end
                -- Call the return callback, or restore focus to the file chooser.
                local ret_fn = _navbar_kb_return_fn
                _navbar_kb_return_fn = nil
                if ret_fn then
                    ret_fn()
                else
                    local FC = package.loaded["ui/widget/filechooser"]
                    local fm2i = liveFM()
                    local fc   = FC and fm2i and fm2i.file_chooser
                    if fc and fc.layout then
                        fc:moveFocusTo(1, #fc.layout, FocusManager().FORCED_FOCUS)
                    end
                end
            end

            capture.key_events = {
                NavbarKbLeft  = { { "Left"  } },
                NavbarKbRight = { { "Right" } },
                NavbarKbPress = { { "Press" } },
                NavbarKbUp    = { { "Up"    } },
            }
            if Device.input and Device.input.group and Device.input.group.Back then
                capture.key_events.NavbarKbBack = { { Device.input.group.Back } }
            end

            function capture:onNavbarKbLeft()  _moveNavbar(-1); return true end
            function capture:onNavbarKbRight() _moveNavbar(1);  return true end
            function capture:onNavbarKbUp()    _exitNavbarKb(); return true end
            function capture:onNavbarKbBack()  _exitNavbarKb(); return true end
            -- The capture closes before the action runs: events the action
            -- sends must reach the windows beneath it. A toggle runs in place,
            -- so the focus comes back to its tab once it has run.
            function capture:onNavbarKbPress()
                local idx, ret_fn = _navbar_kb_idx, _navbar_kb_return_fn
                _navbar_kb_capture = nil
                _navbar_kb_return_fn = nil
                UIManager:close(capture)
                local t2     = Config.loadTabConfig()
                local action = t2[idx]
                local fm2    = liveFM()
                if action and fm2 then
                    local target = Menus._getNavbarTarget(fm2)
                    if target then target._navbar_kb_idx = nil end
                    plugin:_activateAction(action, target, { from_bar = true })
                    if target and require("features/sui_quickactions").getKind(action) == "toggle" then
                        UIManager:scheduleIn(0, function()
                            if Menus._getNavbarTarget(liveFM()) == target then
                                _enterNavbarKbFocus(ret_fn, idx, true)
                            end
                        end)
                    end
                end
                return true
            end

            _navbar_kb_capture = capture
            UIManager:show(capture)
            if under_windows and target0 then
                local stack = UIManager._window_stack
                for i = #stack - 1, 1, -1 do
                    if stack[i].widget == target0 then
                        table.insert(stack, i + 1, table.remove(stack))
                        break
                    end
                end
            end
        end

        -- Expose for ScreenWidget:onScreenFocusDown.
        _enterNavbarKbFocus_fn = _enterNavbarKbFocus

        -- On D-pad devices, pressing Down at the last file enters navbar focus
        -- instead of wrapping back to the top of the list.
        if Device:hasDPad() and fm_self.file_chooser then
            local fc = fm_self.file_chooser
            if rawget(fc, "_wrapAroundY") == nil then
                local origWrapY = fc._wrapAroundY
                fc._wrapAroundY = function(self_fc, dy)
                    if dy > 0 and self_fc.page == (self_fc.total_pages or 1) then
                        _enterNavbarKbFocus()
                    else
                        return origWrapY(self_fc, dy)
                    end
                end
            end
        end
    end
    HookState.track(layout_state, { { FileManager, "setupLayout", orig_setupLayout } })
    end -- if not setup_already_patched
end

-- ---------------------------------------------------------------------------
-- Tab-to-path resolver
-- Returns the tab id whose configured path matches the given filesystem path,
-- or nil if no tab matches.
-- Pass home_dir_norm when the caller has already read and normalised home_dir
-- to avoid a redundant settings read.
-- ---------------------------------------------------------------------------

function M._resolveTabForPath(path, tabs, home_dir_norm)
    if not path then return nil end
    path = path:gsub("/$", "")
    if home_dir_norm == nil then
        local hd = G_reader_settings:readSetting("home_dir")
        home_dir_norm = hd and hd:gsub("/$", "") or false
    end
    for _, tab_id in ipairs(tabs) do
        if tab_id == "home" then
            if home_dir_norm and path == home_dir_norm then return "home" end
        elseif tab_id:match("^custom_qa_%d+$") then
            local cfg = Config.getCustomQAConfig(tab_id)
            if cfg.path and path == cfg.path:gsub("/$", "") then
                return tab_id
            end
        end
    end
    return nil
end

-- Public entry point for ScreenWidget:onScreenFocusDown.
function M.enterNavbarKbFocus(return_fn)
    if _enterNavbarKbFocus_fn then
        _enterNavbarKbFocus_fn(return_fn)
    end
end

-- ---------------------------------------------------------------------------
-- "Start with Home Screen" menu entry
-- Injects the HomeScreen radio item into KOReader's Start With submenu.
-- Patched once per session; a flag on the class prevents double-patching.
-- ---------------------------------------------------------------------------

local STARTWITH_STATE = "_simpleui_startwith"

function M.patchStartWithMenu(plugin)
    local FileManagerMenu = package.loaded["apps/filemanager/filemanagermenu"]
    if not FileManagerMenu then
        local ok, m = pcall(require, "apps/filemanager/filemanagermenu")
        FileManagerMenu = ok and m or nil
    end
    if not FileManagerMenu then return end
    local orig_fn = FileManagerMenu.getStartWithMenuTable
    if not orig_fn then return end
    local state = HookState.acquire(FileManagerMenu, STARTWITH_STATE, plugin)
    if not state then return end

    HookState.add(state, FileManagerMenu, "getStartWithMenuTable", function(fmm_self)
        local result = orig_fn(fmm_self)
        local sub    = result.sub_item_table
        if type(sub) ~= "table" then return result end

        -- Native items read and write "start_with" directly, so only the
        -- Home Screen radio item needs to be added.
        table.insert(sub, math.max(1, #sub), {
            text         = _("Home Screen"),
            checked_func = Config.isStartWithHomescreen,
            callback     = function() Config.setStartWithHomescreen(true) end,
            radio        = true,
        })

        -- Update the parent item label when Home Screen is the active choice.
        local orig_text_func = result.text_func
        result.text_func = function()
            if Config.isStartWithHomescreen() then
                return _("Start with") .. ": " .. _("Home Screen")
            end
            return orig_text_func and orig_text_func() or _("Start with")
        end
        return result
    end)
end

-- ---------------------------------------------------------------------------
-- ffi/util.purgeDir safety patch
-- Root cause: purgeDir iterates a directory with lfs.dir(), then calls
-- lfs.attributes(fullpath) on each entry. If an entry disappears between
-- the lfs.dir() listing and the lfs.attributes() call (race condition with
-- macOS .DS_Store / temp files, or files removed mid-iteration), attributes
-- is nil and `attributes.mode` crashes with "attempt to index a nil value".
--
-- Strategy: require("ffi/util") returns the same cached table that
-- filemanager.lua holds as its local `ffiUtil` upvalue.  Replacing
-- ffiUtil.purgeDir on that table means every caller — including the
-- recursive call inside purgeDir itself — picks up the safe version,
-- because the recursive call is `util.purgeDir(fullpath)` via the table,
-- not a local upvalue.
--
-- The patch is applied once and reversed in teardownAll.
-- ---------------------------------------------------------------------------
local PURGEDIR_STATE = "_simpleui_purgedir"

function M.patchPurgeDir(plugin)
    local ok, ffiUtil = pcall(require, "ffi/util")
    if not ok or not ffiUtil or not ffiUtil.purgeDir then return end
    local state = HookState.acquire(ffiUtil, PURGEDIR_STATE, plugin)
    if not state then return end

    local lfs = require("libs/libkoreader-lfs")

    HookState.add(state, ffiUtil, "purgeDir", function(dir)
        local ok2, err
        ok2, err = lfs.attributes(dir)
        if not ok2 or err ~= nil then
            return nil, err
        end
        for f in lfs.dir(dir) do
            if f ~= "." and f ~= ".." then
                local fullpath = ffiUtil.joinPath(dir, f)
                local attributes = lfs.attributes(fullpath)
                if not attributes then
                    -- Entry disappeared between lfs.dir() and lfs.attributes()
                    -- (race condition with .DS_Store, temp files, etc.); skip.
                elseif attributes.mode == "directory" then
                    ok2, err = ffiUtil.purgeDir(fullpath)
                    if not ok2 or err ~= nil then return ok2, err end
                else
                    ok2, err = os.remove(fullpath)
                    if not ok2 or err ~= nil then return ok2, err end
                end
            end
        end
        return os.remove(dir)
    end)
end

-- ---------------------------------------------------------------------------
-- FileSearcher hold dialog
-- Buttons added to the file dialog are called as row_func(file, is_file,
-- book_props), with no way to close the search results' dialog. The hold
-- handler passes each one a close callback for the dialog it builds, as the
-- native close_dialog_callback does.
-- ---------------------------------------------------------------------------
local FS_HOLD_STATE = "_simpleui_filesearcher_hold"

function M.patchFileSearcherHold(plugin)
    local ok, FS = pcall(require, "apps/filemanager/filemanagerfilesearcher")
    if not (ok and FS) then return end
    local state = HookState.acquire(FS, FS_HOLD_STATE, plugin)
    if not state then return end

    local orig_onMenuHold = FS.onMenuHold
    HookState.add(state, FS, "onMenuHold", function(menu_self, item)
        -- Wrap every added row_func so it receives a close_cb
        -- that closes menu_self.file_dialog — same as the native
        -- close_dialog_callback defined inside orig_onMenuHold.
        local manager = menu_self._manager
        local orig_added = manager and manager.file_dialog_added_buttons
        local wrapped
        if orig_added then
            wrapped = { index = orig_added.index }
            for i, row_func in ipairs(orig_added) do
                wrapped[i] = function(file, is_file, book_props)
                    -- close_cb matches native close_dialog_callback:
                    -- UIManager:close(self.file_dialog) where self
                    -- is menu_self (the booklist_menu widget).
                    local close_cb = function()
                        UIManager:close(menu_self.file_dialog)
                    end
                    -- row_func signature: (file, is_file, book_props, close_cb)
                    -- _makeTBRRow uses the 4th arg as its close_refresh_fn.
                    return row_func(file, is_file, book_props, close_cb)
                end
            end
            manager.file_dialog_added_buttons = wrapped
        end
        local result = orig_onMenuHold(menu_self, item)
        -- Restore the original table so the next call gets
        -- unmodified row_funcs (not double-wrapped).
        if orig_added and manager then
            manager.file_dialog_added_buttons = orig_added
        end
        return result
    end)
end

M.installFileChooserNavbar = _installFileChooserNavbar

-- Releases the file chooser hooks of the first layout. Returns true when they
-- were installed.
function M.uninstallNavbar(plugin)
    local FileChooser = package.loaded["ui/widget/filechooser"]
    return FileChooser and HookState.release(FileChooser, FC_NAVBAR_STATE, plugin, true) or false
end

function M.install(plugin)
    M.patchPurgeDir(plugin)
    M.patchFileManagerClass(plugin)
    M.patchStartWithMenu(plugin)
end

function M.uninstall(plugin)
    local FS = package.loaded["apps/filemanager/filemanagerfilesearcher"]
    if FS then HookState.release(FS, FS_HOLD_STATE, plugin, true) end

    local FileManagerMenu = package.loaded["apps/filemanager/filemanagermenu"]
    if FileManagerMenu then HookState.release(FileManagerMenu, STARTWITH_STATE, plugin, true) end

    local FileManager = package.loaded["apps/filemanager/filemanager"]
    if FileManager then
        HookState.release(FileManager, FM_REINIT_STATE, plugin, true)
        if HookState.release(FileManager, FM_LAYOUT_STATE, plugin, true)
                and FileManager._simpleui_gesture_priority_applied then
            UI.unapplyGesturePriorityHandleEvent(FileManager)
        end
    end

    local ffiUtil = package.loaded["ffi/util"]
    if ffiUtil then HookState.release(ffiUtil, PURGEDIR_STATE, plugin, true) end

    _hs_boot_done = false
    if _navbar_kb_capture then
        UIManager:close(_navbar_kb_capture)
        _navbar_kb_capture = nil
    end
    _navbar_kb_idx       = 1
    _navbar_kb_return_fn = nil
    _enterNavbarKbFocus_fn = nil
end

return M
