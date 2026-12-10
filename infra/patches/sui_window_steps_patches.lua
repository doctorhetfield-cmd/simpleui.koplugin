-- sui_window_steps_patches.lua — SimpleUI
-- Behaviour attached to UIManager.show and UIManager.close: navbar and
-- wallpaper injection, screen reopening and the reader window steps.

local UIManager = require("ui/uimanager")
local Device    = require("device")
local Screen    = Device.screen
local T         = require("ffi/util").template
local _         = require("infra/sui_i18n").translate
local Config    = require("infra/sui_config")
local UI        = require("infra/sui_core")
local Bottombar = require("screens/sui_bottombar")
local SUISettings = require("infra/sui_store")
local WindowHooks  = require("infra/sui_window_hooks")
local SUIPaths     = require("infra/sui_paths")
local CoverTransition = require("features/sui_cover_transition")
local WallpaperPatch = require("features/sui_wallpaper_patch")
local NavState = require("infra/patches/sui_nav_state")
local Menus = require("infra/patches/sui_menus_patches")
local ReaderReturn = require("infra/patches/sui_reader_return_patches")
local FileManagerPatches = require("infra/patches/sui_filemanager_patches")

local FocusManager = NavState.FocusManager
local Titlebar = NavState.Titlebar
local isAppExiting = NavState.isAppExiting
local _isTransientToast = NavState.isTransientToast
local _closeOrphanedPopups = NavState.closeOrphanedPopups
local liveFM = NavState.liveFM
local liveHS = NavState.liveHS
local liveEngine = NavState.liveEngine
local _materializeLazyListing = NavState.materializeLazyListing
local _scheduleIdleLibraryWarm = NavState.scheduleIdleLibraryWarm
local _openScreenOrList = NavState.openScreenOrList
local _receivesNavbar = NavState.receivesNavbar
local _raiseParkedScreen = ReaderReturn.raiseParkedScreen
local _showHSCold = ReaderReturn.showHSCold

local M = {}

-- Lazy: only needed when a Homescreen-family widget turns out to be a
-- Custom Screen (i.e. widget._id ~= "hs") — avoids a load-order cycle since
-- infra/sui_custom_screens itself requires features/sui_quickactions.
local _CustomScreens
local function CustomScreens()
    if _CustomScreens == nil then
        local ok, m = pcall(require, "infra/sui_custom_screens")
        _CustomScreens = ok and m or false
    end
    return _CustomScreens or nil
end

-- Every ScreenWidget instance shares widget.name == "homescreen",
-- whether it is the built-in Homescreen (widget._id == "hs") or a Custom
-- Screen (widget._id == the screen's own id, see
-- engines/sui_screen_engine.lua ScreenWidget:init()). The bottombar
-- tab that should show as active is "homescreen" only for the former; for a
-- Custom Screen it is that screen's own "open_custom_screen:<id>" Quick
-- Action id (infra/sui_custom_screens.qaId), which is what actually sits on
-- the tab bar if the user placed that QA there.
local function _hsActionId(widget)
    local id = widget and widget._id
    if not id or id == "hs" then return "homescreen" end
    local CS = CustomScreens()
    if CS and CS.qaId then return CS.qaId(id) end
    return "homescreen"
end

-- ---------------------------------------------------------------------------
-- Private helpers
-- ---------------------------------------------------------------------------

local isStartWithHS = Config.isStartWithHomescreen

-- Linear search used in low-frequency paths (boot, resume).
-- Hot paths build a set with tabsToSet() instead.
local function tabInTabs(id, tabs)
    for _, v in ipairs(tabs) do
        if v == id then return true end
    end
    return false
end

-- Converts a tab list to a hash-set for O(1) membership tests.
local function tabsToSet(tabs)
    local s = {}
    for _, v in ipairs(tabs) do s[v] = true end
    return s
end

-- True when the file manager main menu is open above the stack entry at index
-- `from`. The menu belongs to the screen beneath it, so that screen has to
-- stay alive for as long as the menu is open.
local function _mainMenuOpenAbove(stack, from, fm)
    local container = fm and fm.menu and fm.menu.menu_container
    if not container then return false end
    for i = from + 1, #stack do
        if stack[i].widget == container then return true end
    end
    return false
end

-- ---------------------------------------------------------------------------
-- Window hook steps
-- Behaviour attached to UIManager.show and UIManager.close. Each step owns one
-- concern and is registered in the shared window hooks
-- (infra/sui_window_hooks.lua), which dispatch the steps in order.
-- ---------------------------------------------------------------------------

-- Active actions that are not tabs of the navigation bar.
local NON_TAB_ACTIONS = { bookmark_browser = true, wifi_toggle = true, frontlight = true, power = true }

local function _isReader(widget)
    return widget.name == "ReaderUI"
end

-- Refreshes the folder listing of the live file manager, if any.
local function _refreshLiveFileChooser()
    local fm = liveFM()
    if fm and fm.file_chooser then
        fm.file_chooser._sui_lazy_listing = nil
        fm.file_chooser:refreshPath()
    end
end

-- ── show: cover transition ──────────────────────────────────────────────────

-- Open side of the cover transition. The first show after a book open was
-- requested is the loading notice (auto-dismissing, not fullscreen); the cover
-- takes its place. Without a cover the notice is shown normally.
local function _interceptOpenNotice(widget, _plugin, orig_show)
    local file = CoverTransition._pending_open_file
    if not file then return false end
    CoverTransition._pending_open_file = nil
    if not (widget and widget.timeout == 0.0 and not widget.covers_fullscreen) then
        return false
    end
    local ok, shown = pcall(CoverTransition.show, file, orig_show)
    return ok and shown and true or false
end

-- ── show: reader ────────────────────────────────────────────────────────────

-- Wires the reader menu tab, reload handling and Home key of a shown reader.
local function _wireReader(ctx)
    pcall(ReaderReturn.wireReaderMenuFMTab, ctx.plugin, ctx.widget)
    pcall(ReaderReturn.patchReloadDocument, ctx.plugin, ctx.widget)
    pcall(ReaderReturn.wireReaderHomeKey,   ctx.plugin, ctx.widget)
end

-- Records whether this reader reopens a document that was reloaded in place
-- and releases the placeholder that covered the screen during the reload.
-- The placeholder is closed on the next tick so it stays until the reader
-- being shown has actually covered the screen.
local function _releaseReloadBlocker(ctx)
    ctx.was_reload = UIManager._simpleui_reload_in_progress
    local blocker = UIManager._simpleui_reload_blocker
    if not blocker then return end
    UIManager._simpleui_reload_blocker = nil
    UIManager:nextTick(function()
        pcall(WindowHooks.origClose(), UIManager, blocker)
    end)
end

-- Shows the cover a beat before the reader paints, then closes it shortly
-- after. Skipped for an in-place reload. The cover itself is shown through the
-- unhooked show so it never goes through navbar injection.
local function _showOpenCover(ctx)
    if ctx.was_reload or not CoverTransition.isOpenEnabled() then return end
    if CoverTransition.isShowing() then
        CoverTransition.scheduleAutoClose(0.15)
        return
    end
    local document = ctx.widget.document
    local ok, shown = pcall(CoverTransition.show, document and document.file, ctx.orig, document)
    if ok and shown then CoverTransition.scheduleAutoClose(0.15) end
end

-- The reader being shown ends the reload window.
local function _endReloadWindow(ctx)
    if ctx.was_reload then UIManager._simpleui_reload_in_progress = nil end
end

-- ── show: navbar injection ──────────────────────────────────────────────────

-- Gate of the navbar step. Only the outermost show call injects, so a nested
-- show issued while a widget is being shown is never wrapped twice.
local function _shouldInjectNavbar(widget, ctx)
    local receives, desc = _receivesNavbar(widget)
    ctx.bar_desc = desc
    return ctx.outermost
        and not widget._navbar_injected
        and not widget._navbar_skip_inject
        and widget ~= ctx.plugin.ui
        -- Titlebar.applyToInjected guards itself when there is no title_bar,
        -- so registered widgets do not need one.
        and (widget.title_bar or desc ~= nil)
        and receives
end

-- Sizes the widget's content to the area between the top bar and the navbar.
local function _fitToContentArea(widget)
    UI.fitWindowDimen(widget)
    if widget._navbar_height_reduced then return end
    local height, top = UI.getContentHeight(), UI.getContentTop()
    if widget[1] and widget[1].dimen then
        widget[1].dimen.h = height
        widget[1].dimen.y = top
    end
    widget._navbar_height_reduced = true
end

-- Whether `widget` is the collections list opened from the library title-bar
-- tabs, or a collection opened from that list. The navbar keeps the tab that
-- was active for both.
local function _underLibraryTabs(widget)
    if widget._sui_lib_tabs then return true end
    if widget.name ~= "collections" then return false end
    local fm   = liveFM()
    local list = fm and fm.collections and fm.collections.coll_list
    return list ~= nil and list._sui_lib_tabs == true
end

-- Activates the navbar tab that matches the widget and returns the action
-- that became active, or nil when the widget has no tab.
local function _activateWidgetTab(plugin, widget, tabs)
    if _underLibraryTabs(widget) then return nil end
    local tabs_set = tabsToSet(tabs)
    local name = widget.name
    if name == "collections" and Config.isFavoritesWidget(widget) and tabs_set["favorites"] then
        return Bottombar.setActiveAndRefreshFM(plugin, "favorites", tabs)
    elseif name == "history" and tabs_set["history"] then
        return Bottombar.setActiveAndRefreshFM(plugin, "history", tabs)
    elseif name == "homescreen" then
        local action_id = _hsActionId(widget)
        if tabs_set[action_id] then
            -- The file manager bar is already correct when the action is
            -- active; rebuilding it under a covering screen is redundant.
            if plugin.active_action ~= action_id then
                return Bottombar.setActiveAndRefreshFM(plugin, action_id, tabs)
            end
            return action_id
        end
    elseif name == "coll_list"
           or (name == "collections" and not Config.isFavoritesWidget(widget)) then
        if tabs_set["collections"] then
            return Bottombar.setActiveAndRefreshFM(plugin, "collections", tabs)
        end
    end
    return nil
end

-- Whether the navbar of the widget shows page arrows. A bar injection
-- descriptor may declare it; otherwise it follows the widget's pagination.
local function _isPageable(widget, desc)
    local declared = desc and desc.is_pageable
    if declared ~= nil then
        if type(declared) == "function" then
            local ok, pageable = pcall(declared, widget)
            return ok and pageable == true
        end
        return declared == true
    end
    return type(widget.page_num) == "number"
        or (widget.file_chooser and type(widget.file_chooser.page_num) == "number")
end

-- Applies a bar injection descriptor after the bar is in place: keeps it on
-- the widget for the close side, activates the tab it asks for and fires its
-- on_inject callback.
local function _applyBarDescriptor(plugin, widget, desc, tabs)
    widget._sui_bi_desc = desc
    local action
    if type(desc.get_active_action) == "function" then
        local ok, result = pcall(desc.get_active_action, widget)
        action = ok and result or nil
    else
        action = desc.active_action_id
    end
    if action then Bottombar.setActiveAndRefreshFM(plugin, action, tabs) end
    if type(desc.on_inject) == "function" then
        pcall(desc.on_inject, widget, { plugin = plugin, tabs = tabs })
    end
end

-- The menu of the live file manager, resolved at call time because the file
-- manager is recreated whenever the reader opens or closes.
local function _fmMenu(plugin)
    local fm = plugin.ui
    if fm and fm.menu
            and type(fm.menu.name) == "string"
            and fm.menu.name:find("filemanager") then
        return fm.menu
    end
    local inst = liveFM()
    return inst and inst.menu or nil
end

-- True when a tap lands on an injected titlebar button (hamburger, close, ...).
-- Those buttons share the top zone with the menu tap zone, so their taps must
-- pass through. overlap_offset is preferred over dimen: it is always current,
-- while dimen is only populated after the first paint.
local function _tapOnTitlebarButton(widget, ges)
    local pos = ges.pos
    if not pos then return false end
    local title_bar = widget.title_bar
    local buttons = {}
    if title_bar and title_bar.left_button  then buttons[#buttons + 1] = title_bar.left_button end
    if title_bar and title_bar.right_button then buttons[#buttons + 1] = title_bar.right_button end
    for _, button in ipairs(buttons) do
        local width = button.width or (button.dimen and button.dimen.w) or 0
        if width > 0 then
            local hit = false
            if button.overlap_offset then
                local x = button.overlap_offset[1]
                hit = pos.x >= x and pos.x <= x + width
            elseif button.dimen and button.dimen.x then
                local dimen = button.dimen
                hit = pos.x >= dimen.x and pos.x <= dimen.x + width
                    and pos.y >= (dimen.y or 0)
                    and pos.y <= (dimen.y or 0) + (dimen.h or width)
            end
            if hit then return true end
        end
    end
    return false
end

-- Registers the top-of-screen zones that open the main menu, matching what
-- the file manager registers for itself.
local function _registerMenuZones(widget, plugin)
    if not widget.registerTouchZones then return end
    if not (G_defaults:readSetting("DTAP_ZONE_MENU_EXT")) then return end
    local zone = G_defaults:readSetting("DTAP_ZONE_MENU")
    if not zone then return end

    local ratio_h
    if SUISettings:nilOrTrue("simpleui_topbar_enabled") then
        ratio_h = require("screens/sui_topbar").TOTAL_TOP_H() / Screen:getHeight()
    else
        ratio_h = zone.h
    end
    local function topZone()
        return { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = ratio_h }
    end

    widget:registerTouchZones({
        {
            id          = "simpleui_menu_tap",
            ges         = "tap",
            screen_zone = topZone(),
            handler     = function(ges)
                if _tapOnTitlebarButton(widget, ges) then return false end
                local menu = _fmMenu(plugin)
                if menu then return menu:onTapShowMenu(ges) end
            end,
        },
        {
            id          = "simpleui_menu_swipe",
            ges         = "swipe",
            screen_zone = topZone(),
            handler     = function(ges)
                local menu = _fmMenu(plugin)
                if menu then return menu:onSwipeShowMenu(ges) end
            end,
        },
    })
end

-- On D-pad devices, pressing Down on the last item moves focus to the navbar.
local function _wrapDpadFocusExit(widget)
    if not Device:hasDPad() then return end
    if rawget(widget, "_wrapAroundY") ~= nil or type(widget._wrapAroundY) ~= "function" then
        return
    end
    local orig_wrap = widget._wrapAroundY
    widget._wrapAroundY = function(self_w, dy)
        if dy > 0 and self_w.page == (self_w.total_pages or 1) then
            FileManagerPatches.enterNavbarKbFocus(function()
                if self_w.layout and self_w.moveFocusTo then
                    self_w:moveFocusTo(1, #self_w.layout, FocusManager().FORCED_FOCUS)
                end
            end)
            return true
        end
        return orig_wrap(self_w, dy)
    end
end

-- Wraps the widget with the navbar and everything that goes with it.
local function _injectNavbar(ctx)
    local widget, plugin, desc = ctx.widget, ctx.plugin, ctx.bar_desc
    widget._navbar_injected = true
    ctx.navbar_injected = true

    _fitToContentArea(widget)
    Titlebar().applyToSub(widget)

    local tabs = Config.loadTabConfig()
    -- The pre-tap stash records the tab that was active before the tap, not
    -- the one being opened.
    local action_before = plugin._navbar_prev_action_pending or plugin.active_action
    plugin._navbar_prev_action_pending = nil
    local display_action = _activateWidgetTab(plugin, widget, tabs) or action_before
    if not widget._navbar_inner then widget._navbar_inner = widget[1] end

    -- Non-pageable widgets get a bar without page arrows from the start.
    local container, wrapped, bar, topbar, bar_idx, topbar_on, topbar_idx =
        UI.wrapWithNavbar(widget._navbar_inner, display_action, tabs, not _isPageable(widget, desc))
    UI.applyNavbarState(widget, container, bar, topbar, bar_idx, topbar_on, topbar_idx, tabs)
    widget._navbar_prev_action = action_before
    widget[1]                  = wrapped

    if desc then _applyBarDescriptor(plugin, widget, desc, tabs) end
    plugin:_registerTouchZones(widget)
    UI.applyGesturePriorityHandleEvent(widget)
    _registerMenuZones(widget, plugin)

    -- Native page_return_arrow is suppressed by Titlebar.applyToSub; do not
    -- re-expand its leading span here.

    _wrapDpadFocusExit(widget)
    Bottombar.resizePaginationButtons(widget, Bottombar.getPaginationIconSize())
end

-- Replaces the subtitle of the injected widget with its page indicator (or
-- nothing): the title bar may already hold the file manager path, which does
-- not belong to this widget.
local function _resetInjectedSubtitle(widget, plugin)
    local title_bar = widget.title_bar
    if title_bar and title_bar.subtitle_widget then
        local page, pages = widget.page or 0, widget.page_num or 0
        local text = ""
        if Menus._subtitleEnabled and Menus._subtitleEnabled() and pages > 1 then
            text = T(_("Page %1 of %2"), page, pages)
        end
        title_bar:setSubTitle(text, true)
    end
    Menus.setFMPathBase("", plugin.ui)
end

local function _finishNavbarInjection(ctx)
    local widget = ctx.widget
    _resetInjectedSubtitle(widget, ctx.plugin)
    -- The homescreen repaints the full screen from its own onShow.
    if widget.name ~= "homescreen" then
        UIManager:setDirty(widget[1], "ui")
    end
end

-- ── show: wallpaper and navpager ────────────────────────────────────────────

local function _navbarWasInjected(_widget, ctx)
    return ctx.navbar_injected == true
end

local function _injectWallpaper(ctx)
    pcall(WallpaperPatch.injectWallpaperIntoFullscreenWidget, ctx.widget)
end

-- Schedules a navpager arrow update for the next event-loop tick. The page
-- state is captured now so a second page update in the same tick cannot race
-- it; duplicate requests within one tick are dropped.
local function _scheduleNavpagerRefresh(ctx)
    if not SUISettings:isTrue("simpleui_bar_navpager_enabled") or NavState.navpager_rebuild_pending then
        return
    end
    local widget, plugin = ctx.widget, ctx.plugin
    local has_prev, has_next = Config.getNavpagerState()
    NavState.navpager_rebuild_pending = true
    UIManager:scheduleIn(0, function()
        NavState.navpager_rebuild_pending = false
        if not SUISettings:isTrue("simpleui_bar_navpager_enabled") then return end
        local fm = plugin.ui
        if not (fm and fm._navbar_container) then return end
        local target = (widget._navbar_container and widget) or fm
        Bottombar.syncNavpagerArrows(target, plugin.active_action, has_prev, has_next)
    end)
end

-- ── show: screen displacement ───────────────────────────────────────────────

-- Gate of the displacement step: a fullscreen widget with its own identity
-- that is not a screen, shown on top of everything else.
local function _displacesScreen(widget, ctx)
    return ctx.outermost
        and (widget.title_bar or widget.name)
        and widget.name ~= "homescreen"
        and widget ~= ctx.plugin.ui
        and not widget._sui_keep_homescreen
end

-- Closes the screen beneath a fullscreen widget and remembers which screen it
-- was, so closing the widget brings it back. A screen parked for a tab switch,
-- or under the system screensaver when parking survives suspend, stays alive,
-- and so does a screen with the main menu open above it: the menu belongs to it.
local function _displaceScreen(ctx)
    local widget, plugin = ctx.widget, ctx.plugin
    local engine = package.loaded["engines/sui_screen_engine"]
    local keep_parked = engine and engine.isSoftParkEnabled() and engine.KEEP_PARKED_ACROSS_SUSPEND
    local stack = UI.getWindowStack()
    for i, entry in ipairs(stack) do
        local screen = entry.widget
        if screen and screen.name == "homescreen"
                and not (screen._parked and (keep_parked or screen._parked == "tab")) then
            if _mainMenuOpenAbove(stack, i, plugin.ui) then return end
            widget._sui_displaced_screen          = screen._id
            screen._navbar_closing_intentionally = true
            screen._navbar_closing_from_module   = true
            UIManager:close(screen)
            screen._navbar_closing_intentionally = nil
            screen._navbar_closing_from_module   = nil
            return
        end
    end
end

-- ── close: main menu ─────────────────────────────────────────────────────────

-- KOReader's main menu (the container of a TouchMenu) is closing: a menu item
-- may have switched what a quick action shows (e.g. the SSH server), so the
-- states are refreshed once it is gone. Never consumes the call.
local function _interceptMenuClose(widget)
    local menu = type(widget) == "table" and widget[1]
    if type(menu) == "table" and menu.tab_item_table and menu.close_callback then
        UIManager:nextTick(function()
            require("features/sui_quickactions").refreshStates()
        end)
    end
    return false
end

-- ── close: navbar restore ───────────────────────────────────────────────────

local function _wasNavbarInjected(widget)
    return widget._navbar_injected and not widget._navbar_closing_intentionally
end

-- Restores the navbar of the file manager when a collection list closes. With
-- a collections widget still underneath the user returns to the collections
-- list, so that tab stays active when the bar has it.
local function _restoreCollectionsTab(widget, plugin)
    local fm = liveFM()
    if not (fm and fm._navbar_container) then return end
    local tabs = Config.loadTabConfig()

    local underlying
    for _, entry in ipairs(UI.getWindowStack()) do
        local other = entry.widget
        if other and other ~= widget and other._navbar_injected
                and (other.name == "collections" or other.name == "coll_list") then
            underlying = other
            break
        end
    end

    local restored
    if underlying then
        restored = tabInTabs("collections", tabs) and "collections"
            or underlying._navbar_prev_action
    end
    if not restored then
        restored = (fm.file_chooser and FileManagerPatches._resolveTabForPath(fm.file_chooser.path, tabs))
            or tabs[1] or "home"
    end
    plugin.active_action = restored
    Bottombar.showActiveTab(fm, restored, tabs)
end

-- Restores the active tab of an injected widget that closes normally and
-- brings the folder breadcrumb back into the subtitle. Clearing the flag
-- first makes a second close a no-op.
local function _restoreNavbarTab(ctx)
    local widget, plugin = ctx.widget, ctx.plugin
    widget._navbar_injected = nil

    if widget.name == "coll_list" and not widget._sui_lib_tabs then
        _restoreCollectionsTab(widget, plugin)
    else
        plugin:_restoreTabInFM(nil, widget._navbar_prev_action)
    end

    local fm = liveFM()
    local chooser = fm and fm.file_chooser
    if chooser and chooser.path then
        pcall(function() fm:updateTitleBarPath(chooser.path, false) end)
    end
end

-- The descriptor stored at inject time is used, so on_close still fires after
-- the descriptor was unregistered in the meantime.
local function _hasBarCloseCallback(widget)
    local desc = widget._sui_bi_desc
    return desc and type(desc.on_close) == "function"
end

local function _fireBarCloseCallback(ctx)
    pcall(ctx.widget._sui_bi_desc.on_close, ctx.widget, { plugin = ctx.plugin })
end

-- ── close: reload blocker and lazy refresh ──────────────────────────────────

local function _closedReaderForReload(widget)
    return _isReader(widget)
        and UIManager._simpleui_reload_in_progress
        and not UIManager._simpleui_reload_blocker
end

-- A reader closed for an in-place reload is about to be rebuilt in the same
-- call. Closing it exposed the screen kept beneath it, which would be painted
-- again by anything shown meanwhile (such as the loading notice). An invisible
-- fullscreen placeholder takes the reader's place so that stays covered; it is
-- released when the rebuilt reader is shown.
local function _pushReloadBlocker(ctx)
    local ok, WidgetContainer = pcall(require, "ui/widget/container/widgetcontainer")
    if not (ok and WidgetContainer) then return end
    local blocker = WidgetContainer:new{ covers_fullscreen = true }
    if pcall(WindowHooks.origShow(), ctx.um, blocker) then
        UIManager._simpleui_reload_blocker = blocker
    end
end

-- True while the live file manager's folder listing is deferred and the
-- closing widget is not making way for a reader.
local function _fileManagerListingDeferred(widget)
    if widget._sui_closing_for_reader then return false end
    local fm = liveFM()
    return fm and fm.file_chooser and fm.file_chooser._sui_lazy_listing and true or false
end

-- Lists the deferred folder as soon as no fullscreen widget covers the file
-- manager any more, before the exposed list is painted.
local function _listExposedFileManager()
    local fm = liveFM()
    local stack = UI.getWindowStack()
    for i = #stack, 1, -1 do
        local w = stack[i].widget
        if w == fm then
            _materializeLazyListing()
            return
        end
        if w and w.covers_fullscreen then return end
    end
end

M.listExposedFileManager = _listExposedFileManager

-- A closing screen exposes whatever fullscreen widget lies beneath it, and
-- UIManager:close queues no refresh of its own: only the regions dirtied by
-- other code reach the display, leaving the screen's pixels in the gaps.
local function _closedScreenExposesWidget(widget)
    return widget.name == "homescreen"
end

local function _refreshExposedWidget()
    local top = UI.getTopWindow()
    top = top and top.widget
    if top and top ~= liveFM() and top.covers_fullscreen and not _isReader(top) then
        UIManager:setDirty(top, "ui")
    end
end

-- ── close: screen reopen ────────────────────────────────────────────────────

-- Shows screen `screen_id` (the built-in homescreen when nil) again, unless
-- something else already took its place.
local function _doShowHS(fm, plugin, screen_id)
    if isAppExiting() then return end
    local SE = liveEngine()
    if not SE then return end
    local is_builtin = screen_id == nil or screen_id == "hs"
    if is_builtin then
        -- The built-in screen is shown through the homescreen module.
        if not liveHS() then return end
        local parked = SE.getParked("hs")
        -- A screen parked beneath the reader is raised by the reader's close path.
        if SE.visible("hs") or (parked and parked._parked ~= "tab") then return end
    elseif SE.alive(screen_id) then
        return
    end

    -- Another widget may have appeared since the reopen was scheduled. A
    -- fullscreen one brings the screen back when it closes; an interactive
    -- dialog stays untouched, since reopening over it would cover it.
    local fm_module  = package.loaded["apps/filemanager/filemanager"]
    local current_fm = (fm_module and fm_module.instance) or fm
    for _, entry in ipairs(UI.getWindowStack()) do
        local w = entry.widget
        if w and w ~= current_fm and not w._parked then
            if w.covers_fullscreen then
                w._sui_displaced_screen = w._sui_displaced_screen or screen_id or "hs"
                return
            end
            if not (w.toast or _isTransientToast(w)) then return end
        end
    end

    -- An external caller navigated the file manager to a folder.
    if current_fm and current_fm._sui_show_folder_pending then
        current_fm._sui_show_folder_pending = nil
        return
    end

    _closeOrphanedPopups(fm, nil)

    if is_builtin then
        _showHSCold(plugin, liveHS(), plugin.active_action)
    else
        require("infra/sui_screen_nav").reopen(screen_id)
    end
end

-- Gate of the reopen step: a fullscreen widget with its own identity closed
-- while the launch screen is the homescreen, while it displaced a screen, or
-- while it was a reader. Selection checklists (title bar icon "check"),
-- shortcut folders and the collections opened from the library tabs return
-- control to their caller instead.
local function _reopensScreen(widget, ctx)
    return (_isReader(widget) or isStartWithHS() or widget._sui_displaced_screen)
        and (widget.title_bar or widget.name)
        and widget.name ~= "homescreen"
        and not _underLibraryTabs(widget)
        -- While a book is open the hooks' plugin is the reader's own instance.
        and (_isReader(widget) or widget ~= ctx.plugin.ui)
        and not widget._navbar_closing_intentionally
        and not widget._navbar_hs_scheduled
        and not (widget._manager and widget._manager.folder_shortcuts)
        and widget.title_bar_left_icon ~= "check"
        and not isAppExiting()
end

-- Hands the displaced screen over to another fullscreen widget that is still
-- open: the screen comes back when that widget closes. True when one exists.
local function _handOverDisplacedScreen(widget)
    local fm = liveFM()
    for _, entry in ipairs(UI.getWindowStack()) do
        local w = entry.widget
        if w and w ~= fm and w ~= widget and not w._parked and w.covers_fullscreen then
            w._sui_displaced_screen = w._sui_displaced_screen or widget._sui_displaced_screen
            return true
        end
    end
    return false
end

-- Path for a reader that closed without the dedicated close-to-screen path
-- (which sets tearing_down). A reader closed for an in-place reload never
-- shows a screen: from the user's point of view the book was not closed.
local function _reopenAfterReaderClose(plugin, reader)
    if reader.tearing_down or UIManager._simpleui_reload_in_progress then return end

    if Config.getBookCloseTarget() ~= Config.BOOK_CLOSE_TARGET.HOMESCREEN then
        local SE = liveEngine()
        if SE then SE.dropParked() end
        UIManager:scheduleIn(0, _refreshLiveFileChooser)
        return
    end

    local prev_action = plugin.active_action
    if plugin.active_action == nil or not NON_TAB_ACTIONS[plugin.active_action] then
        plugin.active_action = "homescreen"
    end
    -- The reader creates its file manager right after this step returns; that
    -- file manager lists its folder only once the screen exposes it.
    NavState.lazy_listing_pending = true
    UIManager:nextTick(function()
        NavState.lazy_listing_pending = false
        if isAppExiting() then return end
        -- The file manager is gone when the app is exiting from the reader.
        if not liveFM() then return end
        local reader_module = package.loaded["apps/reader/readerui"]
        if reader_module and reader_module.instance then return end
        -- The file manager's instance, not the closed reader's.
        local live = NavState.live_plugin or plugin
        live.active_action = plugin.active_action
        local HS = liveHS()
        local SE = liveEngine()
        _openScreenOrList(function()
            if SE and SE.getParked("hs") then
                _raiseParkedScreen(live, prev_action)
            elseif HS and not SE.visible("hs") then
                _showHSCold(live, HS, prev_action)
            end
        end)
        if SE and SE.visible("hs") then _scheduleIdleLibraryWarm() end
    end)
end

-- Methods inspected to tell where a widget's class comes from.
local WIDGET_SOURCE_METHODS = { "init", "onCloseWidget", "onShow", "onClose" }

-- True when the widget class is implemented by a plugin other than this one.
-- Native widgets resolve to files under frontend/, so they never match. The
-- methods are read from the class: a native widget whose instance had
-- methods replaced by another plugin is still native.
local function _isForeignPluginWidget(widget)
    local class = getmetatable(widget)
    if type(class) ~= "table" then return false end
    local own_dir = SUIPaths.getPluginDir()
    for _, name in ipairs(WIDGET_SOURCE_METHODS) do
        local fn = class[name]
        local info = type(fn) == "function" and debug.getinfo(fn, "S")
        local src = info and info.source
        if src and src:find("plugins/", 1, true) and not src:find(own_dir, 1, true) then
            return true
        end
    end
    return false
end

-- A foreign fullscreen widget can leave its pixels on a panel that the
-- non-flashing refresh of the reopened screen does not clear: flash it once.
local function _clearExposedGhosting()
    local top = UI.getTopWindow()
    top = top and top.widget
    if top and top.name == "homescreen" then
        UIManager:setDirty(nil, "flashui")
    end
end

local function _reopenScreen(ctx)
    local widget, plugin = ctx.widget, ctx.plugin
    widget._navbar_hs_scheduled = true
    if _handOverDisplacedScreen(widget) then return end

    if _isReader(widget) then
        _reopenAfterReaderClose(plugin, widget)
        return
    end
    local foreign = _isForeignPluginWidget(widget)
    UIManager:scheduleIn(0, function()
        if isAppExiting() then return end
        local fm = liveFM()
        if not fm then return end
        local reader_module = package.loaded["apps/reader/readerui"]
        if reader_module and reader_module.instance then return end
        _doShowHS(fm, plugin, widget._sui_displaced_screen)
        if foreign then _clearExposedGhosting() end
    end)
end

-- ── registration ────────────────────────────────────────────────────────────

local function registerWindowSteps()
    local SHOW, CLOSE = WindowHooks.POINT.SHOW, WindowHooks.POINT.CLOSE
    local show, close = WindowHooks.ORDER.show, WindowHooks.ORDER.close

    local NativeSheets = require("features/dialogs/sui_native_sheets")
    WindowHooks.register{
        id = "native_sheets", point = SHOW, order = show.NATIVE_SHEETS,
        intercept = NativeSheets.interceptShow,
    }
    local NativeArrange = require("features/dialogs/sui_native_arrange")
    WindowHooks.register{
        id = "native_arrange", point = SHOW, order = show.NATIVE_ARRANGE,
        intercept = NativeArrange.interceptShow,
    }
    WindowHooks.register{
        id = "cover_open_notice", point = SHOW, order = show.COVER_NOTICE,
        intercept = _interceptOpenNotice,
    }
    local NativeWidgets = require("features/dialogs/sui_native_widgets")
    WindowHooks.register{
        id = "native_widgets", point = SHOW, order = show.NATIVE_WIDGETS,
        intercept = NativeWidgets.interceptShow,
    }
    WindowHooks.register{
        id = "reader_wiring", point = SHOW, order = show.READER_WIRING,
        match = _isReader, enter = _wireReader,
    }
    WindowHooks.register{
        id = "reader_reload_blocker", point = SHOW, order = show.READER_RELOAD,
        match = _isReader, enter = _releaseReloadBlocker,
    }
    WindowHooks.register{
        id = "reader_open_cover", point = SHOW, order = show.READER_COVER,
        match = _isReader, enter = _showOpenCover,
    }
    WindowHooks.register{
        id = "reader_reload_done", point = SHOW, order = show.READER_RELOAD_DONE,
        match = _isReader, enter = _endReloadWindow,
    }
    WindowHooks.register{
        id = "navbar_inject", point = SHOW, order = show.NAVBAR,
        match = _shouldInjectNavbar, before = _injectNavbar, after = _finishNavbarInjection,
    }
    WindowHooks.register{
        id = "navbar_wallpaper", point = SHOW, order = show.WALLPAPER,
        match = _navbarWasInjected, after = _injectWallpaper,
    }
    WindowHooks.register{
        id = "navbar_navpager", point = SHOW, order = show.NAVPAGER,
        match = _navbarWasInjected, after = _scheduleNavpagerRefresh,
    }
    WindowHooks.register{
        id = "screen_displace", point = SHOW, order = show.DISPLACE_SCREEN,
        match = _displacesScreen, settled = _displaceScreen,
    }

    WindowHooks.register{
        id = "native_sheets", point = CLOSE, order = close.NATIVE_SHEETS,
        intercept = NativeSheets.interceptClose,
    }
    WindowHooks.register{
        id = "native_widgets", point = CLOSE, order = close.NATIVE_WIDGETS,
        intercept = NativeWidgets.interceptClose,
    }
    WindowHooks.register{
        id = "menu_close", point = CLOSE, order = close.MENU_CLOSE,
        intercept = _interceptMenuClose,
    }
    WindowHooks.register{
        id = "navbar_restore", point = CLOSE, order = close.NAVBAR_RESTORE,
        match = _wasNavbarInjected, before = _restoreNavbarTab,
    }
    WindowHooks.register{
        id = "bar_injection_close", point = CLOSE, order = close.BAR_INJECTION_CLOSE,
        match = _hasBarCloseCallback, before = _fireBarCloseCallback,
    }
    WindowHooks.register{
        id = "reload_blocker", point = CLOSE, order = close.RELOAD_BLOCKER,
        match = _closedReaderForReload, after = _pushReloadBlocker,
    }
    WindowHooks.register{
        id = "lazy_refresh", point = CLOSE, order = close.LAZY_REFRESH,
        match = _fileManagerListingDeferred, after = _listExposedFileManager,
    }
    WindowHooks.register{
        id = "exposed_refresh", point = CLOSE, order = close.EXPOSED_REFRESH,
        match = _closedScreenExposesWidget, after = _refreshExposedWidget,
    }
    WindowHooks.register{
        id = "screen_reopen", point = CLOSE, order = close.REOPEN_SCREEN,
        match = _reopensScreen, after = _reopenScreen,
    }
end

-- Installs the window hooks and registers the steps above.
function M.patchWindowHooks(plugin)
    registerWindowSteps()
    WindowHooks.install(plugin)
end

function M.install(plugin)
    M.patchWindowHooks(plugin)
end

return M
