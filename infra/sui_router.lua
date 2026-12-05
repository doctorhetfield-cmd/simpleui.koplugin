-- sui_router.lua — Simple UI
-- Routes a quick-action trigger: in-place actions run without leaving the
-- screen, anything else navigates (leaving the open screen or reader first).
-- activate() is the entry point for user triggers; navigate() is the core,
-- also used for internal calls.
local logger      = require("logger")
local UIManager   = require("ui/uimanager")
local Config      = require("infra/sui_config")
local Perf        = require("infra/sui_perf")
local WindowStack = require("infra/sui_window_stack")
local Bottombar   = require("screens/sui_bottombar")

-- Lazy references: loaded on first use to avoid circular requires at startup.
local function QA()
    return package.loaded["features/sui_quickactions"] or require("features/sui_quickactions")
end
local function UI()
    return package.loaded["infra/sui_core"] or require("infra/sui_core")
end

local function _isInPlace(action_id)
    return QA().isInPlace(action_id)
end

local function showUnavailable(msg)
    UI().Notify.toast(msg)
end

local M = {}

-- Returns the tab ID that should receive the active indicator when
-- action_id is a browse action (browse_authors/browse_series/browse_tags).
-- Priority: (1) the action's own tab if it is in the tab bar, (2) the
-- "home" (Library) tab if it is in the tab bar, (3) action_id as-is.
-- For non-browse actions returns action_id unchanged so all existing call
-- sites are unaffected. Browse-ness is read from QA.getBrowseMode() (backed
-- by the `browsemeta_mode` field already on the browse_* descriptors)
-- instead of a separate hardcoded id list.
local function _resolveActiveTab(action_id, tabs)
    if not QA().getBrowseMode(action_id) then return action_id end
    -- Prefer the action's own tab if the user has placed it on the bar.
    for _, tid in ipairs(tabs) do
        if tid == action_id then return action_id end
    end
    -- Fall back to the Library tab.
    for _, tid in ipairs(tabs) do
        if tid == "home" then return "home" end
    end
    -- No suitable tab found — return as-is (bar will show no indicator).
    return action_id
end

-- A screen that is parked or already closed: its zones, copied onto the file
-- manager, resolve to the live file manager.
local function _resolveParkedTarget(fm_self)
    if fm_self and (fm_self._parked or not WindowStack.indexOf(UIManager._window_stack, fm_self)) then
        local FM = package.loaded["apps/filemanager/filemanager"]
        return FM and FM.instance or fm_self
    end
    return fm_self
end

function M.activate(plugin, action_id, fm_self, opts)
    plugin, fm_self = UI().getLivePlugin(plugin), _resolveParkedTarget(fm_self)
    Perf.begin("tab " .. action_id)
    -- In-place actions run through navigate() without changing the active tab.
    if _isInPlace(action_id) then
        UIManager:scheduleIn(0, function()
            M.navigate(plugin, action_id, fm_self, nil, false)
        end)
        return
    end

    -- Load tabs once — navigate reuses this table instead of reloading.
    local tabs = Config.loadTabConfig()

    -- Track whether this tab was already active before the tap.
    local already_active = plugin.active_action == action_id
    -- Browse modes: the file chooser's current mode decides, not the active tab.
    if QA().getBrowseMode(action_id) then already_active = nil end

    -- For browse actions (authors/series/tags), the indicator tab may differ
    -- from the action_id itself (own tab if present, else Library).
    local indicator_tab = _resolveActiveTab(action_id, tabs)
    plugin.active_action = indicator_tab
    -- Skip the eager indicator update when the homescreen is open: navigate()
    -- closes the HS and updates the FM bar itself.
    -- Also skip for "homescreen": UIManager.show calls setActiveAndRefreshFM
    -- when the HS widget is shown, covering the bar update at that point.
    -- Also skip when already_active: the indicator is already correct.
    -- Also skip when fm_self is an injected widget (Collections, History, etc.):
    -- navigate() closes it and then updates the real FM, so painting the bar
    -- on the about-to-close widget is wasted work.
    local hs_open = (function()
        local SE = package.loaded["engines/sui_screen_engine"]
        return SE and SE.visible("hs") ~= nil
    end)()
    local injected_open = fm_self ~= plugin.ui and fm_self._navbar_injected
    if fm_self._navbar_container and action_id ~= "homescreen" and not hs_open
            and not already_active and not injected_open then
        Bottombar.showActiveTab(fm_self, indicator_tab, tabs)
    end
    -- Bar taps get immediate feedback on the Home Screen bar before navigate()
    -- closes it; other sources skip the extra partial refresh.
    if opts and opts.from_bar and hs_open and action_id ~= "homescreen" and not already_active then
        local SE = package.loaded["engines/sui_screen_engine"]
        local hs_inst = SE and SE.visible("hs")
        if hs_inst and hs_inst._navbar_container then
            Bottombar.showActiveTab(hs_inst, indicator_tab, tabs)
        end
    end
    pcall(function() plugin:_updateFMHomeIcon() end)
    plugin:_navigate(action_id, fm_self, tabs, already_active)
end

function M.navigate(plugin, action_id, fm_self, tabs, already_active)
    -- Do not navigate or reopen screens while KOReader is quitting.
    if UIManager._simpleui_exiting or UIManager._exit_code ~= nil then return end
    plugin, fm_self = UI().getLivePlugin(plugin), _resolveParkedTarget(fm_self)

    -- In-place actions never change screen or active tab; Dispatcher actions
    -- get the screen sunk by the Dispatcher patch.
    if _isInPlace(action_id) then
        QA().execute(action_id, { plugin = plugin, fm = plugin.ui, show_unavailable = showUnavailable })
        return
    end

    -- Leave an open reader first: the destination is reached from the library
    -- (or the Homescreen), and a screen over the reader is closed unless it
    -- is the Homescreen being requested.
    local RUI = package.loaded["apps/reader/readerui"]
    if RUI and RUI.instance then
        local _, open_inst = UI().getOpenScreen()
        if open_inst and action_id ~= "homescreen" then
            open_inst._navbar_closing_intentionally = true
            pcall(function() UIManager:close(open_inst) end)
            open_inst._navbar_closing_intentionally = nil
        end
        require("infra/patches/sui_reader_return_patches").leaveReaderFor(plugin, action_id)
        return
    end

    local fm = plugin.ui
    -- tabs may not be loaded yet when navigate() is called directly (e.g.
    -- from on_qa_tap in the homescreen). Load them now if needed so that
    -- _resolveActiveTab has the real tab config to work with.
    tabs = tabs or Config.loadTabConfig()

    -- Resolve the indicator tab for browse actions (authors/series/tags):
    -- use the action's own tab if it is on the bar, otherwise Library.
    local indicator_tab = _resolveActiveTab(action_id, tabs)
    plugin.active_action = indicator_tab

    -- Detect if a screen — the built-in Homescreen OR a Custom Screen — is
    -- currently open (fm_self is the FM but that screen is on top — the tap
    -- came through its injected bottombar). Generic via UI.getOpenScreen()
    -- (infra/sui_core.lua — single authority also used by
    -- _showBookmarkBrowserSourceDialog in sui_quickactions.lua), so an open
    -- Custom Screen is matched too and FM-opening actions (Library, Authors,
    -- Series, ...) do not run unseen beneath it.
    local UI_core = require("infra/sui_core")
    local open_id, hs_inst = UI_core.getOpenScreen()
    local hs_open   = hs_inst ~= nil

    logger.dbg("simpleui navigate: action=", action_id, "hs_open=", hs_open, "screen_id=", open_id)

    if hs_open then
        -- The built-in Homescreen stays alive under the FM (parked) so the
        -- next visit raises it without rebuilding; Custom Screens are closed.
        local park_tab = open_id == "hs"
        if park_tab and already_active and action_id == "homescreen" then
            hs_inst:_setPage(1)
            return
        end
        local parked = false
        if park_tab then
            parked = require("engines/sui_screen_engine").park(hs_inst, "tab", fm)
            if parked then
                local ok_ws, WindowSteps = pcall(require, "infra/patches/sui_window_steps_patches")
                if ok_ws and WindowSteps then WindowSteps.listExposedFileManager() end
                UIManager:setDirty(fm)
                Perf.mark("fm exposed")
            end
        end
        if not parked then
            -- Close the open screen first: the FM is invisible underneath so
            -- navigating it before the close would repaint it while covered.
            -- Reset to page 1 before closing so onCloseWidget keeps it.
            if already_active and action_id == "homescreen" and open_id == "hs" then
                hs_inst._current_page = 1
            end
            hs_inst._navbar_closing_intentionally = true
            pcall(function() UIManager:close(hs_inst) end)
            hs_inst._navbar_closing_intentionally = nil
        end

        -- Update the FM bar. indicator_tab was resolved at the top of navigate()
        -- and already stored in plugin.active_action.
        if fm._navbar_container then
            Bottombar.showActiveTab(fm, indicator_tab, tabs)
        end
        -- For other actions, fall through with fm_self = fm.
        fm_self = fm
    end

    -- Close any open sub-window before navigating (non-HS case).
    if fm_self ~= fm then
        fm_self._navbar_closing_intentionally = true
        -- Tell the FM's onCloseAllMenus handler that this close is driven by a
        -- tab-navigation: it must skip its own replaceBar/setDirty because
        -- navigate() will rebuild the bar immediately afterwards.
        -- Without this flag, onCloseAllMenus fires a redundant buildBarWidget +
        -- setDirty, causing a double (sometimes triple) bar rebuild per tap.
        fm._navbar_tab_nav_in_progress = true
        -- Suppress the widget's close_callback for the duration of the
        -- programmatic close. KOReader's booklist/coll_list menus carry a
        -- close_callback that calls UIManager:close(self) again — executing it
        -- here would cause a second close() on the same widget, producing
        -- duplicate log entries and a redundant restore pass.
        local saved_cb = fm_self.close_callback
        fm_self.close_callback = nil
        pcall(function()
            if fm_self.onCloseAllMenus then fm_self:onCloseAllMenus()
            elseif fm_self.onClose     then fm_self:onClose() end
        end)
        fm_self.close_callback = saved_cb
        fm_self._navbar_closing_intentionally = nil
        fm._navbar_tab_nav_in_progress = nil
    end

    if fm_self ~= fm and fm._navbar_container then
        Bottombar.showActiveTab(fm, _resolveActiveTab(action_id, tabs), tabs)
    end

    -- Fully delegated to QA.execute.
    -- ctx carries everything the descriptor closures need:
    --   plugin, fm, show_unavailable, already_active.
    -- The homescreen descriptor handles its own page-restore logic internally.
    QA().execute(action_id, {
        plugin         = plugin,
        fm             = fm,
        show_unavailable = showUnavailable,
        already_active = already_active,
    })
end

return M
