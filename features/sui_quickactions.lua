-- sui_quickactions.lua — Simple UI
-- Single source of truth for Quick Actions:
--   • Action Registry: built-in descriptors + external plugin registrations
--   • Storage: custom QA CRUD, default-action label/icon overrides
--   • Resolution: getEntry(id), isInPlace(id), execute(id, ctx)
--   • Interface: windows, icon picker, editor and settings, in
--     features/quickactions/, loaded when first used (see ON_DEMAND)
--
-- CONSUMERS:
--   infra/sui_router   — QA.isInPlace, QA.getBrowseMode, QA.execute
--   sui_bottombar      — QA.isInPlace, QA.resolveSimpleUIPlugin, QARenderer
--   module_quick_actions / module_action_list — QA.allIds, QA.filterValidIds,
--                         QA.getBrowseMode, QA.getMenuLabel, QA.iterBuiltin
--   sui_menu           — QA.makeMenuItems, QA.makeIconsMenuItems,
--                         QA.getMenuLabel, QA.allIds
--
-- Widget construction for an entry (icon resolution, dim state, frame/
-- border, per-layout assembly) is centralized in
-- engines/sui_quickactions_render.lua (QARenderer), the same way
-- engines/sui_book_grid.lua centralizes cover-grid rendering. Consumers that
-- render a quick action as a widget — sui_module_quick_actions.lua,
-- sui_module_action_list.lua, sui_quicksettings_bar.lua, sui_bottombar.lua —
-- call into QARenderer rather than calling QA.getEntry and building the
-- widget themselves.
--
-- Actions that need the bar indicator call Bottombar.setTempTabActive
-- (via QA.trackIndicator*) or Bottombar.setActiveAndRefreshFM.
--
-- EXTERNAL PLUGIN API:
--   QA.register(descriptor)   — add an action to the registry
--   QA.unregister(id)         — remove an action
--   QA.performResetAllQAIcons(plugin)
--   QA.sui_build_qa_icons(plugin, ctx_menu, ctx)
--
--   descriptor = {
--     id          = "myplugin_action",   -- unique, stable string
--     label       = _("My Action"),      -- base label (user can override)
--     icon        = "/path/to/icon.svg", -- base icon (user can override)
--     -- optional dynamic icon/label (called every render):
--     get_icon    = function(id) ... end,
--     get_label   = function(id) ... end,
--     -- optional state hook (called every render): when present, the
--     -- action is treated as having an on/off state, and getEntry() sets
--     -- entry.dim = true whenever it returns false. Consumers building the
--     -- icon widget dim it (QARenderer.buildIcon) instead of switching to a
--     -- separate "off" icon asset (see wifi_toggle below).
--     is_active   = function(id) -> boolean,
--     -- optional state variant (built-in actions only): while is_shown()
--     -- returns true, getEntry() returns the variant's label and icon
--     -- instead of the action's. The variant icon has its own override
--     -- slot, keyed by variant.id, in Style → Icons and in icon packs
--     -- (sui_action_<variant.id>.svg); settings menus keep the action's
--     -- own label (QA.getMenuLabel). See night_mode below.
--     variant     = { id = "...", label = _("..."), icon = "...",
--                     is_shown = function(id) -> boolean },
--     -- execution kind (default "navigate"):
--     --   "navigate" changes screen or active tab;
--     --   "toggle"   runs in place and finishes within execute();
--     --   "dialog"   runs in place and leaves a widget/window open after
--     --              execute() returns (a UIManager:show()'d box or window).
--     kind        = "navigate",
--     -- is_in_place (bool OR function(id)->bool) and is_async_in_place (bool)
--     -- are still accepted for compatibility and normalized to `kind`.
--     execute     = function(ctx) ... end,
--     -- ctx = { plugin, fm, show_unavailable }
--     -- optional metadata:
--     browsemeta_mode = nil,  -- "author"|"series"|"tags"
--   }

local UIManager = require("ui/uimanager")
local VirtualPaths = require("infra/sui_virtual_paths")
local Device    = require("device")
local Screen    = Device.screen
local lfs       = require("libs/libkoreader-lfs")
local logger    = require("logger")
local _ = require("infra/sui_i18n").translate

local Config      = require("infra/sui_config")
local SUISettings = require("infra/sui_store")
local UI          = require("infra/sui_core")
local SUIStyle    = require("features/sui_style")
local Wifi        = require("infra/sui_wifi")

local QA = {}

-- ---------------------------------------------------------------------------
-- Icon directory
-- ---------------------------------------------------------------------------

local _icons_dir_cache
function QA.getIconsDir()
    if not _icons_dir_cache then
        local ok_ds, DataStorage = pcall(require, "datastorage")
        if ok_ds and DataStorage then
            _icons_dir_cache = DataStorage:getSettingsDir() .. "/simpleui/sui_icons"
        else
            local _qa_plugin_dir = require("infra/sui_paths").getPluginDir()
            _icons_dir_cache = _qa_plugin_dir .. "icons/custom"
        end
        -- Ensure the directory exists so consumers (the flat icon list and
        -- the AssetBrowser "Browse…" button) can always list/navigate it,
        -- even before the user has ever dropped a custom icon in it.
        if lfs.attributes(_icons_dir_cache, "mode") ~= "directory" then
            lfs.mkdir(_icons_dir_cache)
        end
    end
    return _icons_dir_cache
end

-- Interface functions of QA and the module of features/quickactions/ that has
-- each one. The module is loaded the first time one of its functions is read.
local ON_DEMAND = {
    showIconPicker                  = "sui_qa_icon_picker",
    showQuickActionDialog           = "sui_qa_editor",
    performResetAllQAIcons          = "sui_qa_settings",
    hasCustomIcons                  = "sui_qa_settings",
    makeIconsMenuItems              = "sui_qa_settings",
    makeMenuItems                   = "sui_qa_settings",
    sui_show_qa_list                = "sui_qa_settings",
    sui_show_custom_qa_list         = "sui_qa_settings",
    sui_build_qa_icons              = "sui_qa_settings",
    showFrontlightDialog            = "sui_qa_windows",
    showPowerDialog                 = "sui_qa_windows",
    showBookmarkBrowserSourceDialog = "sui_qa_windows",
    showQAFolderDialog              = "sui_qa_windows",
    showRecentWindow                = "sui_qa_windows",
    buildQARowIcon                  = "sui_qa_windows",
}

setmetatable(QA, {
    __index = function(t, k)
        if k == "ICONS_DIR" then
            local dir = QA.getIconsDir()
            rawset(t, "ICONS_DIR", dir)
            return dir
        end
        local owner = ON_DEMAND[k]
        if owner then
            local fn = require("features/quickactions/" .. owner)[k]
            rawset(t, k, fn)
            return fn
        end
    end,
})

-- ---------------------------------------------------------------------------
-- Action Registry
-- Built-in descriptors are defined here and mirror Config.ALL_ACTIONS.
-- External plugins may call QA.register(descriptor) to add their own.
-- ---------------------------------------------------------------------------

-- The ordered list of built-in action descriptors.
-- Each entry is self-contained: it knows how to execute itself and whether
-- it is in-place, so sui_bottombar needs no action-specific knowledge.
local _builtin_descriptors = {}
local _registry = {}        -- id → descriptor (built-ins + externals)
local _registry_order = {}  -- ordered list of all registered ids

-- Lazy references — loaded on first use to avoid circular requires at boot.
local function _BM()
    return package.loaded["features/library/sui_library_browse"] or require("features/library/sui_library_browse")
end
local function _Bottombar()
    return package.loaded["screens/sui_bottombar"] or require("screens/sui_bottombar")
end

-- showUnavailable helper used inside execute closures.
local function _unavailToast(msg)
    UI.Notify.toast(msg)
end

-- Helper: resolve the live FileManager instance.
local function _liveFM()
    local FM = package.loaded["apps/filemanager/filemanager"]
    return FM and FM.instance
end

-- ── ctx.fm validation (read this before adding a new in-place action) ──────
-- ctx.fm passed into execute(ctx) is "whatever widget owns the bar/grid that
-- was tapped" — it is NOT guaranteed to be the FileManager. Depending on
-- where an action is triggered from, it can be the Homescreen, a Custom
-- Screen, Collections, History, or any other injected widget.
--
-- Any action that touches FileManager-only state (file_chooser,
-- filesearcher, collections, history, ...) must resolve a
-- genuine FM through _resolveFM() below instead of trusting ctx.fm as-is —
-- a wrong-but-truthy ctx.fm silently skips the live-FM fallback and makes
-- the action look "not available" from every screen except the FM itself.
--
-- `field` names a FileManager-only field/method that proves a widget really
-- is (or behaves like) the FileManager. Returns nil if neither ctx.fm nor
-- the live FM instance qualifies — callers decide what "no FM at all" means
-- for them (toast, or recover one, e.g. by exiting the Reader).
local function _resolveFM(ctx, field)
    local w = ctx.fm
    if w and w[field] then return w end
    return _liveFM()
end

-- Helper: resolve the live SimpleUIPlugin instance. Tries the given fm first
-- (set as fm._simpleui_plugin during plugin init), then the live FM, then
-- ReaderUI (where the plugin is registered as readerui.simpleui).
local function _resolveSimpleUIPlugin(fm)
    if fm and fm._simpleui_plugin then return fm._simpleui_plugin end
    local live_fm = _liveFM()
    if live_fm and live_fm._simpleui_plugin then return live_fm._simpleui_plugin end
    local RUI = package.loaded["apps/reader/readerui"]
    local rui = RUI and RUI.instance
    return rui and rui.simpleui
end
-- Exported so other modules (e.g. sui_bottombar's floating bar window) can
-- reuse this resolution instead of duplicating it — same convention as the
-- QA.trackIndicatorWhileOpen/ViaCallback helpers below.
QA.resolveSimpleUIPlugin = _resolveSimpleUIPlugin

-- Offers a random book from `files`, never `exclude`; Another offers the next.
local function _offerRandomBook(files, exclude)
    require("random") -- seeds math.random once per process
    local pick
    repeat pick = files[math.random(#files)] until pick ~= exclude or #files == 1
    local BD = require("ui/bidi")
    local T  = require("ffi/util").template
    require("features/dialogs/sui_dialogs").confirm{
        text        = T(_("Do you want to open %1?"), BD.filename(pick:match("([^/]+)$") or pick)),
        ok_text     = _("Open"),
        ok_callback = function()
            local ReaderUI = package.loaded["apps/reader/readerui"]
                or require("apps/reader/readerui")
            ReaderUI:showReader(VirtualPaths.toVirtual(pick))
        end,
        other_buttons = #files > 1 and { { {
            text     = _("Another"),
            callback = function() _offerRandomBook(files, pick) end,
        } } } or nil,
    }
end

-- _goHome: replicates FileChooser:goHome() for the "home" execute closure.
local function _goHome(target_fm)
    local fc = target_fm and target_fm.file_chooser
    if not fc then return false end
    local home = G_reader_settings:readSetting("home_dir")
    if not home or lfs.attributes(home, "mode") ~= "directory" then
        home = Device.home_dir
    end
    if not home then return false end
    -- With the flat view on, the Library tab lands on it instead of the folder.
    local ok_bm, BM = pcall(_BM)
    if ok_bm and BM and BM.isFlatEnabled() then
        target_fm._sui_show_folder_pending = true
        BM.activateMode(target_fm, "normal", false)
        target_fm._sui_show_folder_pending = nil
        return true
    end
    -- isInSeriesView/exitSeriesView live in sui_series_grouping.lua. A
    -- series-group view sitting directly in the home dir must take the
    -- changeToPath(home) branch below, not onGotoPage(1): only changeToPath
    -- replaces the FileChooser's item_table (the series listing).
    local ok_sg_mod, SG_mod = pcall(require, "features/library/sui_series_grouping")
    local in_virtual = ok_sg_mod and SG_mod.isInSeriesView and SG_mod.isInSeriesView(fc)
    -- No need to call SG_mod.exitSeriesView(fc) here: it would just do its
    -- own changeToPath(parent), immediately overridden by the
    -- changeToPath(home) below — changeToPath() already exits series view
    -- on its own via the patched switchItemTable (sui_series_grouping.lua).
    if fc.path == home and not in_virtual then
        target_fm._navbar_suppress_path_change = true
        pcall(function() fc:onGotoPage(1) end)
        target_fm._navbar_suppress_path_change = nil
    else
        -- Set _sui_show_folder_pending before changeToPath: the FileChooser
        -- teardown that changeToPath triggers internally is seen by
        -- the window hooks as a fullscreen-widget close, which would
        -- schedule a spurious _doShowHS. The flag tells _doShowHS to abort.
        target_fm._sui_show_folder_pending = true
        target_fm._navbar_suppress_path_change = true
        fc:changeToPath(home)
        target_fm._navbar_suppress_path_change = nil
        -- _doShowHS clears the flag; clear it here too in case it was
        -- never consumed (e.g. _doShowHS was skipped for another reason).
        target_fm._sui_show_folder_pending = nil
    end
    if target_fm.updateTitleBarPath then
        pcall(function() target_fm:updateTitleBarPath(home, true) end)
    end
    return true
end
-- Shows the top of the library (home folder or flat view) in `fm`.
QA.goLibraryHome = _goHome

-- ---------------------------------------------------------------------------
-- Indicator tracking for dialog/window-style in-place actions.
--
-- Actions like power/settings/frontlight open a dialog or window without
-- "navigating" anywhere, so they should light up
-- the bottom bar indicator only for as long as that dialog is on screen, then
-- restore whatever tab was active before it opened. These two helpers are the
-- reusable primitive for that.
--
-- Two variants, matching the two shapes dialogs come in:
--   trackIndicatorWhileOpen  — for widgets with no on_close hook of their own
--                               (e.g. KOReader's core FrontlightWidget):
--                               monkey-patches onCloseWidget, chaining any
--                               existing handler.
--   trackIndicatorViaCallback — for windows that already accept an on_close
--                               callback (SettingsWindow, SUIWindow-based
--                               windows): passes a `restore` function through
--                               instead of touching the widget at all.
-- Both no-op safely (dialog still opens) when `plugin` is nil or the
-- bottombar module/API isn't available.
-- ---------------------------------------------------------------------------

function QA.trackIndicatorWhileOpen(plugin, action_id, widget)
    if not (plugin and widget) then return widget end
    local BB = _Bottombar()
    if not (BB and BB.setTempTabActive) then return widget end

    local prev_action = plugin.active_action
    local restored = false
    local function restore()
        if restored then return end
        restored = true
        BB.setTempTabActive(plugin, action_id, false, prev_action)
    end

    BB.setTempTabActive(plugin, action_id, true, prev_action)

    local orig_close = widget.onCloseWidget
    widget.onCloseWidget = function(self_w)
        restore()
        self_w.onCloseWidget = orig_close
        if orig_close then return orig_close(self_w) end
    end

    return widget
end

function QA.trackIndicatorViaCallback(plugin, action_id, opener)
    local BB = _Bottombar()
    if not (plugin and BB and BB.setTempTabActive) then
        return opener(function() end)
    end

    local prev_action = plugin.active_action
    local restored = false
    local function restore()
        if restored then return end
        restored = true
        BB.setTempTabActive(plugin, action_id, false, prev_action)
    end

    BB.setTempTabActive(plugin, action_id, true, prev_action)
    return opener(restore)
end

local _KINDS = { navigate = true, toggle = true, dialog = true }

-- Register a descriptor into the registry.
-- Safe to call from within this module (built-ins) or from external plugins.
local function _registerDescriptor(desc)
    if not desc or not desc.id then
        logger.warn("simpleui: QA.register: descriptor missing 'id'")
        return
    end
    local id = desc.id
    if desc.kind == nil and type(desc.is_in_place) ~= "function" then
        desc.kind = desc.is_in_place
            and (desc.is_async_in_place and "dialog" or "toggle") or "navigate"
    elseif desc.kind ~= nil and not _KINDS[desc.kind] then
        logger.warn("simpleui: QA.register: invalid kind '" .. tostring(desc.kind) .. "' for id=" .. tostring(id))
        return
    end
    if not _registry[id] then
        _registry_order[#_registry_order + 1] = id
    end
    _registry[id] = desc
end

-- Register all built-in actions.
-- Called once at module load time (bottom of this file).
local function _registerBuiltins()
    local function _simpleui_plugin()
        -- Resolve the live plugin instance via the FM first.
        local fm = _liveFM()
        if fm and fm._simpleui_plugin then return fm._simpleui_plugin end
        -- Inside the reader the FM may not be the active instance.
        -- The plugin is registered on ReaderUI as readerui.simpleui.
        local RUI = package.loaded["apps/reader/readerui"]
        local rui = RUI and RUI.instance
        return rui and rui.simpleui
    end

    -- Builds the descriptor of a browse-mode action. Selecting the mode that is
    -- already active returns to its root (see BrowseMeta.activateMode).
    local function _browseModeDescriptor(id, label, icon, mode)
        return {
            id    = id,
            label = label,
            icon  = icon,
            browsemeta_mode = mode,
            kind = "navigate",
            execute = function(ctx)
                local su = ctx.show_unavailable or _unavailToast
                local ok_bm, BM = pcall(_BM)
                if not (ok_bm and BM) then su(_("Browse by Authors/Series/Tags not available.")); return end
                if not BM.isEnabled() then su(_("Enable 'Browse by Author / Series / Tags' in the library menu first.")); return end
                BM.activateMode(_resolveFM(ctx, "file_chooser"), mode, ctx.already_active)
            end,
        }
    end

    local builtins = {
        -- ── Navigation actions ──────────────────────────────────────────────
        {
            id    = "home",
            label = _("Library"),
            icon  = Config.ICON.library,
            kind = "navigate",
            execute = function(ctx)
                -- Runs outside the reader: the router leaves it first.
                -- Prefer the live FM: ctx.fm may be stale after a reader close.
                local FM2 = package.loaded["apps/filemanager/filemanager"]
                local fm  = (FM2 and FM2.instance) or ctx.fm or _liveFM()
                if not _goHome(fm) then
                    UIManager:scheduleIn(0, function()
                        local FM3 = package.loaded["apps/filemanager/filemanager"]
                        local live_fm = (FM3 and FM3.instance) or fm
                        if not _goHome(live_fm) and live_fm and live_fm.file_chooser then
                            UIManager:setDirty(live_fm, "partial")
                        end
                    end)
                end
            end,
        },
        {
            id    = "homescreen",
            label = _("Home"),
            icon  = Config.ICON.ko_home,
            kind = "navigate",
            execute = function(ctx)
                -- Runs outside the reader: the router leaves it first.
                local plugin = ctx.plugin or _simpleui_plugin()
                local ok_hs, HS = pcall(require, "screens/sui_homescreen")
                if ok_hs and HS and type(HS.show) == "function" then
                    -- Arriving through the action always starts at page 1.
                    package.loaded["engines/sui_screen_engine"].setSavedPage("hs", 1)
                    if plugin then
                        local ok_bb, BB = pcall(require, "screens/sui_bottombar")
                        if ok_bb and BB and BB.setActiveAndRefreshFM then
                            local tabs = Config.loadTabConfig()
                            BB.setActiveAndRefreshFM(plugin, "homescreen", tabs)
                        else
                            plugin.active_action = "homescreen"
                        end
                    end
                    if plugin then
                        local ok_rr, ReaderReturn = pcall(require, "infra/patches/sui_reader_return_patches")
                        if ok_rr and ReaderReturn and ReaderReturn.raiseParkedScreen(plugin, nil, 1) then
                            return
                        end
                    end
                    HS.show(UI.makeQaTap(), UI.makeGoalTap())
                else
                    local su = ctx.show_unavailable or _unavailToast
                    su(_("Homescreen not available."))
                end
            end,
        },
        {
            id    = "collections",
            label = _("Collections"),
            icon  = Config.ICON.collections,
            kind = "navigate",
            execute = function(ctx)
                local fm = _resolveFM(ctx, "collections")
                local su = ctx.show_unavailable or _unavailToast
                if fm and fm.collections then fm.collections:onShowCollList()
                else su(_("Collections not available.")) end
            end,
        },
        {
            id    = "history",
            label = _("History"),
            icon  = Config.ICON.history,
            kind = "navigate",
            execute = function(ctx)
                local fm = _resolveFM(ctx, "history")
                local su = ctx.show_unavailable or _unavailToast
                local ok = fm and pcall(function() fm.history:onShowHist() end)
                if not ok then su(_("History not available.")) end
            end,
        },
        {
            id    = "recent",
            label = _("Recent"),
            icon  = Config.ICON.recent,
            kind = "dialog",
            execute = function(ctx)
                QA.showRecentWindow(ctx.fm)
            end,
        },
        {
            id    = "continue",
            label = _("Continue"),
            icon  = Config.ICON.continue_,
            kind = "navigate",
            execute = function(ctx)
                local su = ctx.show_unavailable or _unavailToast
                local RH = package.loaded["readhistory"] or require("readhistory")
                local SH = require("modules/sui_module_books_shared")
                local fp
                for _, entry in ipairs(RH and RH.hist or {}) do
                    if not SH.isHiddenEntry(entry) then
                        fp = entry.file
                        break
                    end
                end
                if fp then
                    local ReaderUI = package.loaded["apps/reader/readerui"]
                        or require("apps/reader/readerui")
                    ReaderUI:showReader(fp)
                else
                    su(_("No book in history."))
                end
            end,
        },
        {
            id    = "random_document",
            label = _("Random"),
            icon  = Config.ICON.random,
            -- Floating dialog on top of any screen; picks from the whole
            -- library (the home folder and its subfolders).
            kind = "dialog",
            execute = function(ctx)
                local LibraryScan = require("engines/sui_library_scan")
                local files = LibraryScan.getFileList(LibraryScan.resolveHomeDir())
                if #files == 0 then
                    (ctx.show_unavailable or _unavailToast)(_("No books found."))
                    return
                end
                _offerRandomBook(files)
            end,
        },
        {
            id    = "favorites",
            label = _("Favorites"),
            icon  = Config.ICON.ko_star,
            kind = "navigate",
            execute = function(ctx)
                local fm = _resolveFM(ctx, "collections")
                local su = ctx.show_unavailable or _unavailToast
                if fm and fm.collections then fm.collections:onShowColl()
                else su(_("Favorites not available.")) end
            end,
        },
        -- ── Overlay / dialog actions ────────────────────────────────────────
        {
            id    = "bookmark_browser",
            label = _("Bookmarks"),
            icon  = Config.ICON.ko_bookmark,
            kind = "dialog",
            execute = function(ctx)
                local fm = ctx.fm or _liveFM()
                local _bb_ui = fm
                local ok_rui, ReaderUI = pcall(require, "apps/reader/readerui")
                if ok_rui and ReaderUI and ReaderUI.instance then
                    _bb_ui = ReaderUI.instance
                end
                if _bb_ui and not _bb_ui.bookinfo then
                    local ok_bi, BookInfo = pcall(require, "apps/filemanager/filemanagerbookinfo")
                    if ok_bi and BookInfo then
                        _bb_ui.bookinfo = BookInfo
                    end
                end
                QA.showBookmarkBrowserSourceDialog(_bb_ui)
            end,
        },
        {
            id    = "search_library",
            label = _("Search"),
            icon  = Config.ICON.ko_search,
            kind = "dialog",
            -- Unlike random_document, this doesn't touch any FileManager
            -- state (file_chooser, filesearcher, ...) — it works entirely
            -- off the configured home folder and the library's own cached
            -- metadata, opening a book by path directly. So there's no
            -- ctx.fm to resolve or Reader-exit fallback needed here; it
            -- behaves identically from the Homescreen, the Reader, or the
            -- FileManager.
            execute = function(ctx)
                local ok, LibrarySearch = pcall(require, "features/library/sui_library_search")
                if not ok or not LibrarySearch then
                    (ctx.show_unavailable or _unavailToast)(_("Search Library not available."))
                    return
                end
                LibrarySearch.show()
            end,
        },
        {
            id    = "wifi_toggle",
            label = _("Wi-Fi"),
            icon  = Config.ICON.ko_wifi,
            is_active = function(_id)
                return Config.wifiOn()
            end,
            get_label = function(_id)
                local a = Config.ACTION_BY_ID["wifi_toggle"]
                return QA.getDefaultActionLabel("wifi_toggle") or (a and a.label)
            end,
            kind = "toggle",
            execute = function(ctx)
                Wifi.toggle(ctx.plugin or _simpleui_plugin())
            end,
        },
        {
            id    = "frontlight",
            label = _("Brightness"),
            icon  = Config.ICON.frontlight,
            kind = "dialog",
            execute = function(ctx)
                QA.showFrontlightDialog(ctx.plugin or _simpleui_plugin())
            end,
        },
        {
            id    = "night_mode",
            label = _("Night Mode"),
            icon  = Config.ICON.night,
            -- Shows the mode a tap switches to: Night Mode by day, Day Mode
            -- at night.
            variant = {
                id       = "night_mode_day",
                label    = _("Day Mode"),
                icon     = Config.ICON.day,
                is_shown = function(_id) return Screen.night_mode and true or false end,
            },
            kind = "toggle",
            execute = function(_ctx)
                UIManager:broadcastEvent(require("ui/event"):new("ToggleNightMode"))
            end,
        },
        {
            id    = "stats_calendar",
            label = _("Stats"),
            icon  = Config.ICON.stats,
            kind = "dialog",
            execute = function(ctx)
                local su = ctx.show_unavailable or _unavailToast
                local plugin = ctx.plugin or _simpleui_plugin()
                local ok, Launcher = pcall(require, "screens/sui_stats_launcher")
                if ok and Launcher then
                    QA.trackIndicatorViaCallback(plugin, "stats_calendar", function(restore)
                        Launcher.open("insights", { on_close = restore })
                    end)
                else
                    local ok2, err = pcall(function()
                        UIManager:broadcastEvent(require("ui/event"):new("ShowCalendarView"))
                    end)
                    if not ok2 then su(_("Statistics plugin not available.")) end
                end
            end,
        },
        {
            id    = "power",
            label = _("Power"),
            icon  = Config.ICON.power,
            kind = "dialog",
            execute = function(ctx)
                QA.showPowerDialog(ctx.plugin or _simpleui_plugin())
            end,
        },
        {
            id    = "sui_settings",
            label = _("Settings"),
            icon  = Config.ICON.ko_settings,
            kind = "dialog",
            execute = function(ctx)
                local plugin = ctx.plugin or _simpleui_plugin()
                QA.trackIndicatorViaCallback(plugin, "sui_settings", function(restore)
                    require("screens/sui_settings_window"):show(restore)
                end)
            end,
        },
        {
            id    = "launcher",
            label = _("Launcher"),
            icon  = Config.ICON.group,
            kind = "dialog",
            execute = function(ctx)
                local plugin = ctx.plugin or _simpleui_plugin()
                QA.trackIndicatorViaCallback(plugin, "launcher", function(restore)
                    require("screens/sui_launcher_window").show(restore)
                end)
            end,
        },
        {
            id    = "backup_export",
            label = _("Backup"),
            icon  = Config.ICON.backup,
            kind = "toggle",
            execute = function(_ctx)
                -- One-tap export with the last-used scope; shows its own
                -- result toast (see sui_backup.runQuickExport).
                require("features/sui_backup").runQuickExport()
            end,
        },
        -- ── Browse meta actions ─────────────────────────────────────────────
        _browseModeDescriptor("browse_authors", _("Authors"), Config.ICON.author, "author"),
        _browseModeDescriptor("browse_series",  _("Series"),  Config.ICON.series, "series"),
        _browseModeDescriptor("browse_tags",    _("Tags"),    Config.ICON.tags,   "tags"),
    }

    for _, desc in ipairs(builtins) do
        _builtin_descriptors[#_builtin_descriptors + 1] = desc
        _registerDescriptor(desc)
    end
end

-- ---------------------------------------------------------------------------
-- Public registry API
-- ---------------------------------------------------------------------------

-- Register an external action descriptor.
-- Safe to call multiple times with the same id (replaces previous entry).
function QA.register(descriptor)
    if not descriptor or not descriptor.id then
        logger.warn("simpleui: QA.register: descriptor missing 'id'")
        return
    end
    if not descriptor.execute then
        logger.warn("simpleui: QA.register: descriptor missing 'execute' for id=" .. tostring(descriptor.id))
        return
    end
    _registerDescriptor(descriptor)
    logger.dbg("simpleui: QA.register: registered external action", descriptor.id)
end

-- Remove a registered external action.
-- Built-in actions cannot be unregistered.
function QA.unregister(id)
    if not _registry[id] then return end
    -- Prevent removal of built-ins.
    for _, desc in ipairs(_builtin_descriptors) do
        if desc.id == id then
            logger.warn("simpleui: QA.unregister: cannot unregister built-in action", id)
            return
        end
    end
    _registry[id] = nil
    local new_order = {}
    for _, oid in ipairs(_registry_order) do
        if oid ~= id then new_order[#new_order + 1] = oid end
    end
    _registry_order = new_order
    logger.dbg("simpleui: QA.unregister: removed", id)
end

-- Returns true when `id` is a registered built-in action.
function QA.isBuiltin(id)
    if not id then return false end
    for _, desc in ipairs(_builtin_descriptors) do
        if desc.id == id then return true end
    end
    return false
end

-- Returns true when `id` is known to the registry — built-in OR externally
-- registered via QA.register() (e.g. a Custom Screen's
-- "open_custom_screen:<id>" QA, see infra/sui_custom_screens.lua).
-- Single source of truth for "is this a real action id", used both inside
-- this module (QA.sanitizeQASlots' prune passes) and by infra/sui_config.lua's
-- loadTabConfig() (via a lazy require, to avoid a load-order cycle — Config
-- is required at this file's own top level).
function QA.isRegistered(id)
    return id ~= nil and _registry[id] ~= nil
end

-- Returns an ordered iterator over built-in descriptors.
-- Usage: for desc in QA.iterBuiltin() do ... end
function QA.iterBuiltin()
    local i = 0
    return function()
        i = i + 1
        return _builtin_descriptors[i]
    end
end

-- Returns an ordered list of all registered action ids (built-ins + externals).
-- Custom QAs (custom_qa_N) are NOT included — use QA.getCustomQAList() for those.
function QA.allIds()
    return _registry_order
end

-- ---------------------------------------------------------------------------
-- QA.getKind(id) — "navigate" | "toggle" | "dialog"; unknown ids navigate.
-- A function-valued legacy is_in_place is re-evaluated on every call.
-- ---------------------------------------------------------------------------

local _customKind

function QA.getKind(id)
    if not id then return "navigate" end
    if id:match("^custom_qa_%d+$") then return _customKind(id) end
    local desc = _registry[id]
    if not desc then return "navigate" end
    if desc.kind then return desc.kind end
    if not desc.is_in_place(id) then return "navigate" end
    return desc.is_async_in_place and "dialog" or "toggle"
end

-- In-place: runs without changing screen or active tab.
function QA.isInPlace(id)
    return QA.getKind(id) ~= "navigate"
end

-- Async in-place: leaves a widget open after execute() returns.
function QA.isAsyncInPlace(id)
    return QA.getKind(id) == "dialog"
end

-- ---------------------------------------------------------------------------
-- QA.getBrowseMode(id) — single authority for "is this a browsemeta action,
-- and under which mode (author/series/tags)". Reads the same `browsemeta_mode`
-- field already carried by the browse_authors/browse_series/browse_tags
-- descriptors (see the builtins table above), instead of requiring every
-- caller to hardcode the three ids. Returns nil for anything else, so
-- `if QA.getBrowseMode(id) then ... end` works as a plain boolean check too.
-- ---------------------------------------------------------------------------

function QA.getBrowseMode(id)
    if not id then return nil end
    local desc = _registry[id]
    return desc and desc.browsemeta_mode or nil
end

-- ---------------------------------------------------------------------------
-- QA.execute(id, ctx) — runs the descriptor's execute closure (called by infra/sui_router.lua)
-- ctx = { plugin, fm, show_unavailable, already_active }
-- ---------------------------------------------------------------------------

function QA.execute(id, ctx)
    ctx = ctx or {}
    local su = ctx.show_unavailable or _unavailToast

    -- Custom QA: delegate to existing executor.
    if id and id:match("^custom_qa_%d+$") then
        QA.executeCustomQA(id, ctx.fm, su)
        return
    end

    local desc = _registry[id]
    if not desc then
        logger.warn("simpleui: QA.execute: unknown action id=" .. tostring(id))
        su(string.format(_("Action not available: %s"), tostring(id)))
        return
    end

    local ok, err = pcall(desc.execute, ctx)
    if not ok then
        logger.warn("simpleui: QA.execute: error in", id, tostring(err))
        su(string.format(_("Action error: %s"), tostring(err)))
    end
end

-- ---------------------------------------------------------------------------
-- Custom Quick Actions persistence (unchanged from original)
-- ---------------------------------------------------------------------------

local _qa_key_cache = {}
local function getQASettingsKey(qa_id)
    local k = _qa_key_cache[qa_id]
    if not k then
        k = "simpleui_qa_" .. qa_id
        _qa_key_cache[qa_id] = k
    end
    return k
end

function QA.getCustomQAList()
    return SUISettings:get("simpleui_qa_list") or {}
end

function QA.saveCustomQAList(list)
    SUISettings:set("simpleui_qa_list", list)
end

function QA.getCustomQAConfig(qa_id)
    local cfg = SUISettings:get(getQASettingsKey(qa_id)) or {}
    return {
        label             = cfg.label or qa_id,
        path              = cfg.path,
        collection        = cfg.collection,
        plugin_key        = cfg.plugin_key,
        plugin_method     = cfg.plugin_method,
        dispatcher_action = cfg.dispatcher_action,
        icon              = cfg.icon,
        qa_folder         = cfg.qa_folder,
    }
end

function QA.saveCustomQAConfig(qa_id, label, path, collection, icon, plugin_key, plugin_method, dispatcher_action, is_folder)
    SUISettings:set(getQASettingsKey(qa_id), {
        label             = label,
        path              = path,
        collection        = collection,
        plugin_key        = plugin_key,
        plugin_method     = plugin_method,
        dispatcher_action = dispatcher_action,
        icon              = icon,
        qa_folder         = is_folder or nil,
    })
end

-- ---------------------------------------------------------------------------
-- QA Groups — a custom QA that, instead of navigating, opens a small modal
-- listing a set of member QA ids. Members are stored under a sibling key so
-- the fixed saveCustomQAConfig signature above stays untouched apart from
-- the trailing is_folder flag.
-- ---------------------------------------------------------------------------

local function getQAFolderItemsKey(qa_id)
    return "simpleui_qa_" .. qa_id .. "_folder_items"
end

function QA.getQAFolderItems(qa_id)
    return SUISettings:get(getQAFolderItemsKey(qa_id)) or {}
end

function QA.saveQAFolderItems(qa_id, items)
    SUISettings:set(getQAFolderItemsKey(qa_id), items)
end

function QA.deleteCustomQA(qa_id)
    SUISettings:del(getQASettingsKey(qa_id))
    SUISettings:del(getQAFolderItemsKey(qa_id))
    _qa_key_cache[qa_id] = nil
    -- If qa_id was a member of any group, drop it from that group's list too.
    do
        local list = QA.getCustomQAList()
        for _i, other_id in ipairs(list) do
            if other_id ~= qa_id then
                local other_cfg = SUISettings:get(getQASettingsKey(other_id))
                if type(other_cfg) == "table" and other_cfg.qa_folder then
                    local items = QA.getQAFolderItems(other_id)
                    local changed = false
                    local new_items = {}
                    for _j, member_id in ipairs(items) do
                        if member_id == qa_id then changed = true
                        else new_items[#new_items + 1] = member_id end
                    end
                    if changed then QA.saveQAFolderItems(other_id, new_items) end
                end
            end
        end
    end
    local list = QA.getCustomQAList()
    local new_list = {}
    for _i, id in ipairs(list) do
        if id ~= qa_id then new_list[#new_list + 1] = id end
    end
    QA.saveCustomQAList(new_list)
    QA.invalidateCustomQACache()
    local tabs = SUISettings:get("simpleui_bar_tabs")
    if type(tabs) == "table" then
        local new_tabs = {}
        for _i, id in ipairs(tabs) do
            if id ~= qa_id then new_tabs[#new_tabs + 1] = id end
        end
        SUISettings:set("simpleui_bar_tabs", new_tabs)
    end
    for _i, pfx in ipairs({ "simpleui_hs_qa_" }) do
        for slot = 1, 3 do
            local key = pfx .. slot .. "_items"
            local dqa = SUISettings:get(key)
            if type(dqa) == "table" then
                local new_dqa = {}
                for _i, id in ipairs(dqa) do
                    if id ~= qa_id then new_dqa[#new_dqa + 1] = id end
                end
                SUISettings:set(key, new_dqa)
            end
        end
    end
end

function QA.purgeQACollection(coll_name)
    local list    = QA.getCustomQAList()
    local changed = false
    for _i, qa_id in ipairs(list) do
        local cfg = QA.getCustomQAConfig(qa_id)
        if cfg.collection == coll_name then
            QA.saveCustomQAConfig(qa_id, cfg.label, cfg.path, nil,
                cfg.icon, cfg.plugin_key, cfg.plugin_method, cfg.dispatcher_action, cfg.qa_folder)
            changed = true
        end
    end
    return changed
end

function QA.renameQACollection(old_name, new_name)
    local list    = QA.getCustomQAList()
    local changed = false
    for _i, qa_id in ipairs(list) do
        local cfg = QA.getCustomQAConfig(qa_id)
        if cfg.collection == old_name then
            QA.saveCustomQAConfig(qa_id, cfg.label, cfg.path, new_name,
                cfg.icon, cfg.plugin_key, cfg.plugin_method, cfg.dispatcher_action, cfg.qa_folder)
            changed = true
        end
    end
    return changed
end

function QA.sanitizeQASlots()
    local Config = require("infra/sui_config")

    local list = QA.getCustomQAList()
    local clean_list = {}
    local list_changed = false
    for _i, id in ipairs(list) do
        if id:match("^custom_qa_%d+$") then
            local cfg = SUISettings:get(getQASettingsKey(id))
            if type(cfg) == "table" and next(cfg) then
                clean_list[#clean_list + 1] = id
            else
                list_changed = true
            end
        else
            list_changed = true
        end
    end
    if list_changed then
        QA.saveCustomQAList(clean_list)
        list = clean_list
    end

    local valid_custom = {}
    for _i, id in ipairs(list) do valid_custom[id] = true end
    local changed = list_changed

    -- Prune stale/invalid members from each group's own item list, and drop
    -- membership of ids that are themselves groups (nesting is not supported).
    for _i, id in ipairs(list) do
        local cfg = SUISettings:get(getQASettingsKey(id))
        if type(cfg) == "table" and cfg.qa_folder then
            local items = QA.getQAFolderItems(id)
            local clean = {}
            local group_changed = false
            for _j, member_id in ipairs(items) do
                -- QA.isRegistered, not just Config.ACTION_BY_ID: a Custom
                -- Screen's "open_custom_screen:<id>" QA (or any other
                -- externally registered action) is neither a built-in nor a
                -- custom_qa_%d+, so it was being silently pruned from every
                -- group it belonged to on every plugin boot.
                local member_valid = Config.ACTION_BY_ID[member_id] or QA.isRegistered(member_id)
                        or (member_id:match("^custom_qa_%d+$") and valid_custom[member_id])
                local member_cfg = member_valid and member_id:match("^custom_qa_%d+$")
                        and SUISettings:get(getQASettingsKey(member_id))
                local is_group_member = type(member_cfg) == "table" and member_cfg.qa_folder
                if member_valid and not is_group_member then
                    clean[#clean + 1] = member_id
                else
                    group_changed = true
                    changed = true
                end
            end
            if group_changed then QA.saveQAFolderItems(id, clean) end
        end
    end

    for _, pfx in ipairs({ "simpleui_hs_qa_" }) do
        for slot = 1, 3 do
            local key  = pfx .. slot .. "_items"
            local items = SUISettings:get(key)
            if type(items) == "table" then
                local clean = {}
                local slot_changed = false
                for _i, id in ipairs(items) do
                    if not id:match("^custom_qa_%d+$") or valid_custom[id] then
                        clean[#clean+1] = id
                    else
                        slot_changed = true
                        changed = true
                    end
                end
                if slot_changed then SUISettings:set(key, clean) end
            end
        end
    end

    local tabs = SUISettings:get("simpleui_bar_tabs")
    if type(tabs) == "table" then
        local clean_tabs = {}
        local tabs_changed = false
        for _i, id in ipairs(tabs) do
            -- Same fix as the group-member pruning above: QA.isRegistered
            -- covers externally registered actions (Custom Screens) that
            -- Config.ACTION_BY_ID never will, since Config.ALL_ACTIONS only
            -- mirrors the built-ins.
            if Config.ACTION_BY_ID[id] or QA.isRegistered(id)
                    or (id:match("^custom_qa_%d+$") and valid_custom[id]) then
                clean_tabs[#clean_tabs + 1] = id
            else
                tabs_changed = true
                changed = true
            end
        end
        if tabs_changed then
            SUISettings:set("simpleui_bar_tabs", clean_tabs)
            Config.invalidateTabsCache()
        end
    end

    if changed then QA.invalidateCustomQACache() end
    return changed
end

function QA.nextCustomQAId()
    local list  = QA.getCustomQAList()
    local max_n = 0
    for _i, id in ipairs(list) do
        local n = tonumber(id:match("^custom_qa_(%d+)$"))
        if n and n > max_n then max_n = n end
    end
    local n = max_n + 1
    while SUISettings:get("simpleui_qa_custom_qa_" .. n) do n = n + 1 end
    return "custom_qa_" .. n
end

function QA.clearQAKeyCache()
    for k in pairs(_qa_key_cache) do _qa_key_cache[k] = nil end
end

-- ---------------------------------------------------------------------------
-- Default-action label / icon overrides
-- ---------------------------------------------------------------------------

local function _defaultLabelKey(id) return "simpleui_action_" .. id .. "_label" end
local function _defaultIconKey(id)  return "simpleui_action_" .. id .. "_icon"  end

function QA.getDefaultActionLabel(id)
    return SUISettings:get(_defaultLabelKey(id))
end

function QA.getDefaultActionIcon(id)
    return SUISettings:get(_defaultIconKey(id))
end

function QA.setDefaultActionLabel(id, label)
    if label and label ~= "" then
        SUISettings:set(_defaultLabelKey(id), label)
    else
        SUISettings:del(_defaultLabelKey(id))
    end
end

function QA.setDefaultActionIcon(id, icon)
    if icon then
        SUISettings:set(_defaultIconKey(id), icon)
    else
        SUISettings:del(_defaultIconKey(id))
    end
end

-- Name of action `id` for settings menus: the action's own label, never its
-- state variant's.
function QA.getMenuLabel(id)
    local desc = _registry[id]
    if desc and desc.variant then
        return QA.getDefaultActionLabel(id) or desc.label
    end
    return QA.getEntry(id).label
end

-- Icon override slots of the built-in actions, in Config.ALL_ACTIONS order:
-- { id, title, icon } for each action, followed by its state variant when it
-- declares one. `id` keys QA.get/setDefaultActionIcon.
function QA.defaultIconSlots()
    local slots = {}
    for _k, a in ipairs(Config.ALL_ACTIONS) do
        slots[#slots + 1] = { id = a.id, title = QA.getMenuLabel(a.id), icon = a.icon }
        local v = _registry[a.id] and _registry[a.id].variant
        if v then
            slots[#slots + 1] = { id = v.id, title = v.label, icon = v.icon }
        end
    end
    return slots
end

-- True when `id` is the state variant of a built-in action.
function QA.isIconVariant(id)
    for _k, a in ipairs(Config.ALL_ACTIONS) do
        local v = _registry[a.id] and _registry[a.id].variant
        if v and v.id == id then return true end
    end
    return false
end

-- ---------------------------------------------------------------------------
-- getEntry(id) — canonical resolver used by ALL rendering code
-- ---------------------------------------------------------------------------

local _dyn_entry = { icon = "", label = "", dim = false }

-- Module `key` of the live FileManager or ReaderUI, or nil.
local function _uiModule(key)
    local FM  = package.loaded["apps/filemanager/filemanager"]
    local RUI = package.loaded["apps/reader/readerui"]
    local fm, reader = FM and FM.instance, RUI and RUI.instance
    return (fm and fm[key]) or (reader and reader[key])
end

-- On/off state of System Actions whose state can be read: their custom QAs
-- are dimmed while off.
local _DISPATCHER_STATE = {
    toggle_wifi = { is_active = Wifi.isOn },
    toggle_ssh_server = {
        is_active = function()
            local server = _uiModule("SSH")
            if server and server.isRunning then return server:isRunning() end
        end,
    },
}

local function _dispatcherState(cfg)
    local name = cfg.dispatcher_action
    return name and _DISPATCHER_STATE[name]
end

local function _readState(state)
    local ok, on = pcall(state.is_active)
    if ok then return on end
end

-- Updates the bars and the active screens whose quick actions changed state
-- (on/off, icon, label); the others are left as they are.
local function _syncStates()
    local plugin = UI.getLivePlugin()
    if not plugin or plugin._simpleui_suspended then return end
    local Bottombar = package.loaded["screens/sui_bottombar"]
    if Bottombar then Bottombar.refreshActionStates(plugin) end
    local ScreenEngine = package.loaded["engines/sui_screen_engine"]
    if ScreenEngine then ScreenEngine.syncActionStates() end
end

-- Seconds after a possible state change at which the states are read again:
-- a server writes its pid file only once it has started.
local _SETTLE_DELAYS = { 0.5, 2 }

-- Brings the shown quick actions up to date with what they toggle, now and
-- once slow toggles have settled. Called when KOReader's menu closes and
-- after a System Action with a state ran (QA.afterDispatch).
function QA.refreshStates()
    UIManager:unschedule(_syncStates)
    _syncStates()
    for _i, delay in ipairs(_SETTLE_DELAYS) do
        UIManager:scheduleIn(delay, _syncStates)
    end
end

-- After Dispatcher:execute(settings): refreshes the states when one of the
-- actions run has a state the quick actions show.
function QA.afterDispatch(settings)
    if type(settings) ~= "table" then return end
    for name in pairs(settings) do
        if _DISPATCHER_STATE[name] then return QA.refreshStates() end
    end
end

function QA.getEntry(id)
    -- Custom QA
    if id and id:match("^custom_qa_%d+$") then
        local cfg = SUISettings:get("simpleui_qa_" .. id) or {}
        local default_icon
        local ok_ss, SUIStyle = pcall(require, "features/sui_style")
        -- resolveIcon respects Style → Icons overrides and falls back to the
        -- slot's default_icon (nerd glyph); getIcon returns only a stored
        -- override, so path/collection QAs would fall through to CUSTOM_ICON.
        local function _slotDefault(slot_id, fallback)
            if ok_ss and SUIStyle and SUIStyle.resolveIcon then
                return SUIStyle.resolveIcon(slot_id) or fallback
            end
            return fallback
        end
        if cfg.qa_folder then
            default_icon = _slotDefault("sui_qa_group", Config.CUSTOM_GROUP_ICON or Config.CUSTOM_ICON)
        elseif cfg.dispatcher_action and cfg.dispatcher_action ~= "" then
            default_icon = _slotDefault("sui_qa_system", Config.CUSTOM_DISPATCHER_ICON)
        elseif cfg.plugin_key and cfg.plugin_key ~= "" then
            default_icon = _slotDefault("sui_qa_plugin", Config.CUSTOM_PLUGIN_ICON)
        else
            -- path, collection, and any other non-typed custom QA
            default_icon = _slotDefault("sui_qa_folder", Config.CUSTOM_ICON)
        end

        local icon = cfg.icon or default_icon
        -- Sentinel defaults: the type's current CUSTOM_* constant, plus
        -- legacy values from before the nerd-glyph migration so existing
        -- QAs pick up the new defaults without a manual reset.
        local is_sentinel = icon == nil
            or icon == Config.CUSTOM_ICON
            or icon == Config.CUSTOM_PLUGIN_ICON
            or icon == Config.CUSTOM_DISPATCHER_ICON
            or icon == Config.CUSTOM_GROUP_ICON
            or icon == "nerd:F15B"
            or icon == "nerd:E955"
            or (type(icon) == "string" and icon:match("icons/custom%.svg$") ~= nil)
            or (type(icon) == "string" and icon:match("icons/group%.svg$") ~= nil)
            or (type(icon) == "string" and icon:match("icons/plugin%.svg$") ~= nil)
        if is_sentinel then
            icon = default_icon
        end

        local state = _dispatcherState(cfg)
        return {
            icon  = icon,
            label = cfg.label or id,
            dim   = state and _readState(state) == false or nil,
        }
    end

    -- Registered action: check for dynamic get_icon / get_label first.
    local desc = _registry[id]
    if not desc then
        -- Try Config.ACTION_BY_ID for backwards compatibility with external
        -- code that still calls getEntry() for actions not yet registered.
        local a = Config.ACTION_BY_ID[id]
        if not a then
            logger.warn("simpleui: QA.getEntry: unknown id " .. tostring(id))
            return { icon = Config.ICON.library, label = tostring(id) }
        end
        desc = a
    end

    -- Dynamic icon/label/state (e.g. wifi_toggle, night_mode).
    local has_dynamic = desc.get_icon or desc.get_label or desc.is_active or desc.variant
    local icon_ov  = QA.getDefaultActionIcon(id)
    local label_ov = QA.getDefaultActionLabel(id)

    if not icon_ov and not label_ov and not has_dynamic then
        return desc  -- fast path: no overrides, no dynamic fields
    end

    local dim = false
    if desc.is_active then
        local ok_active, active = pcall(desc.is_active, id)
        dim = ok_active and active == false
    end

    -- The state variant, while shown, replaces the action's icon and label.
    local v = desc.variant
    if v and v.is_shown(id) then
        _dyn_entry.icon  = QA.getDefaultActionIcon(v.id) or v.icon
        _dyn_entry.label = v.label
    else
        _dyn_entry.icon  = icon_ov or (desc.get_icon and desc.get_icon(id)) or desc.icon
        _dyn_entry.label = label_ov or (desc.get_label and desc.get_label(id)) or desc.label
    end
    _dyn_entry.dim   = dim
    return _dyn_entry
end

-- Resolved label, icon and active state of each id, as one comparable string.
function QA.stateSignature(ids)
    local parts = {}
    for i, id in ipairs(ids) do
        local entry = QA.getEntry(id)
        parts[i] = tostring(entry.label) .. "\0" .. tostring(entry.icon) .. (entry.dim and "\0dim" or "")
    end
    return table.concat(parts, "\1")
end

-- Remembers on a module root what resumeInPlace compares against: the build
-- width, the action ids and their state.
function QA.markResumable(root, w, ids)
    root._sui_w      = w
    root._sui_qa_ids = table.concat(ids, "\0")
    root._sui_qa_sig = QA.stateSignature(ids)
    return root
end

-- onResume of a root marked by markResumable: false when nothing changed,
-- "rebuild" when the ids changed or `render(w)` returns nil, otherwise swaps
-- in the body of the root `render` returns and frees the old one.
function QA.resumeInPlace(content, ids, render)
    if table.concat(ids, "\0") ~= content._sui_qa_ids then return "rebuild" end
    local sig = QA.stateSignature(ids)
    if sig == content._sui_qa_sig then return false end
    local fresh = render(content._sui_w)
    if not fresh then return "rebuild" end
    local old = content[1]
    content[1] = fresh[1]
    content._sui_qa_sig = sig
    old:free()
    return true
end

-- ---------------------------------------------------------------------------
-- Custom QA validity cache
-- ---------------------------------------------------------------------------

local _cqa_valid_cache = nil

function QA.getCustomQAValid()
    if not _cqa_valid_cache then
        local list = Config.getCustomQAList()
        local s = {}
        for _, id in ipairs(list) do s[id] = true end
        _cqa_valid_cache = s
    end
    return _cqa_valid_cache
end

function QA.invalidateCustomQACache()
    _cqa_valid_cache = nil
end

-- Single source of truth for "which of these saved action ids are still
-- valid to render", used by every surface that persists a list of ids and
-- redraws them later: the Quick Actions Row module, the Action List module,
-- and QA group/folder windows (QA.showQAFolderDialog). Handles both id
-- families a saved slot can hold:
--   "custom_qa_<N>"   — validated against QA.getCustomQAValid() (deleted
--                       custom QAs disappear from that cache)
--   anything else     — validated against QA.isRegistered(), which covers
--                       built-ins AND externally registered actions (e.g. a
--                       Custom Screen's "open_custom_screen:<id>", see
--                       infra/sui_custom_screens.lua)
-- Ids matching neither — e.g. a deleted Custom Screen's leftover id — are
-- silently dropped, same as a deleted custom QA.
function QA.filterValidIds(ids)
    if not ids then return {} end
    local valid = {}
    local cqa_valid = QA.getCustomQAValid()
    for _, id in ipairs(ids) do
        if id:match("^custom_qa_%d+$") then
            if cqa_valid[id] then valid[#valid + 1] = id end
        elseif QA.isRegistered(id) then
            valid[#valid + 1] = id
        end
    end
    return valid
end

-- ---------------------------------------------------------------------------
-- System actions (Dispatcher)
-- ---------------------------------------------------------------------------

-- Dispatcher's private action table and menu order (upvalues of registerAction).
local function _dispatcherActionTables(Dispatcher)
    local settingsList, dispatcher_menu_order
    pcall(function()
        local fn_idx = 1
        while true do
            local name, val = debug.getupvalue(Dispatcher.registerAction, fn_idx)
            if not name then break end
            if name == "settingsList"          then settingsList          = val end
            if name == "dispatcher_menu_order" then dispatcher_menu_order = val end
            fn_idx = fn_idx + 1
        end
    end)
    if type(settingsList) ~= "table" then return nil end
    return settingsList, dispatcher_menu_order
end

-- Dispatcher actions that need no argument, as { id, title } sorted by title.
function QA.scanSystemActions()
    local ok_d, Dispatcher = pcall(require, "dispatcher")
    if not ok_d or not Dispatcher then return {} end
    pcall(function() Dispatcher:init() end)
    local settingsList, dispatcher_menu_order = _dispatcherActionTables(Dispatcher)
    if not settingsList then return {} end
    local order = (type(dispatcher_menu_order) == "table" and dispatcher_menu_order)
        or (function()
            local t = {}
            for k in pairs(settingsList) do t[#t+1] = k end
            table.sort(t)
            return t
        end)()
    local results = {}
    for _i, action_id in ipairs(order) do
        local def = settingsList[action_id]
        if type(def) == "table" and def.title and def.category == "none"
                and (def.condition == nil or def.condition == true) then
            results[#results + 1] = { id = action_id, title = tostring(def.title) }
        end
    end
    table.sort(results, function(a, b) return a.title < b.title end)
    return results
end

-- Runs a Dispatcher action; `name` is what the unavailable message calls it.
function QA.runSystemAction(action_id, name, show_unavailable)
    local su = show_unavailable or _unavailToast
    local ok_disp, Dispatcher = pcall(require, "dispatcher")
    -- Dispatcher:execute silently skips actions disabled in this context.
    local settingsList = ok_disp and Dispatcher and _dispatcherActionTables(Dispatcher)
    if settingsList and Dispatcher.isActionEnabled
            and not Dispatcher:isActionEnabled(settingsList[action_id]) then
        su(string.format(_("Action not available: %s"), (name and name ~= "") and name or action_id))
    elseif ok_disp and Dispatcher then
        local ok, err = pcall(function()
            Dispatcher:execute({ [action_id] = true })
        end)
        if not ok then
            logger.warn("simpleui: dispatcher_action failed:", action_id, tostring(err))
            su(string.format(_("System action error: %s"), tostring(err)))
        end
    else
        su(_("Dispatcher not available."))
    end
end

-- ---------------------------------------------------------------------------
-- executeCustomQA — single source of truth for custom QA execution
-- ---------------------------------------------------------------------------

function QA.executeCustomQA(action_id, fm, show_unavailable_fn)
    local function _unavail(msg)
        if show_unavailable_fn then
            show_unavailable_fn(msg)
        else
            UI.Notify.toast(msg)
        end
    end

    local cfg = SUISettings:get("simpleui_qa_" .. action_id) or {}

    if cfg.qa_folder then
        QA.showQAFolderDialog(action_id, cfg.label, fm, show_unavailable_fn)

    elseif cfg.dispatcher_action and cfg.dispatcher_action ~= "" then
        QA.runSystemAction(cfg.dispatcher_action, cfg.label, _unavail)

    elseif cfg.plugin_key and cfg.plugin_method and cfg.plugin_key ~= "" then
        local live_fm = package.loaded["apps/filemanager/filemanager"]
        live_fm = live_fm and live_fm.instance
        local effective_fm = (live_fm and live_fm[cfg.plugin_key]) and live_fm or fm
        local plugin_inst = effective_fm and effective_fm[cfg.plugin_key]

        local method = cfg.plugin_method
        if plugin_inst and not plugin_inst[method] and method == "_sui_launch" then
            local probe = {}
            local ok = pcall(function() plugin_inst:addToMainMenu(probe) end)
            if ok then
                local entry = probe[cfg.plugin_key] or probe[plugin_inst.name]
                if entry and type(entry.callback) == "function" then
                    local cb = entry.callback
                    plugin_inst._sui_launch = function(_self) cb() end
                end
            end
        end

        if plugin_inst and type(plugin_inst[method]) == "function" then
            local ok, err = pcall(function() plugin_inst[method](plugin_inst) end)
            if not ok then _unavail(string.format(_("Plugin error: %s"), tostring(err))) end
        else
            _unavail(string.format(_("Plugin not available: %s"), cfg.plugin_key))
        end

    elseif cfg.collection and cfg.collection ~= "" then
        -- Resolve the live FM the same way the plugin_key branch above does:
        -- `fm` here can be whatever widget's injected bar was tapped (the
        -- Homescreen grid, in particular), not necessarily the FileManager
        -- itself. Falling back to `fm` only when there is no live instance
        -- keeps this working from contexts where the FM genuinely isn't
        -- live yet (e.g. very early boot).
        local live_fm = package.loaded["apps/filemanager/filemanager"]
        live_fm = live_fm and live_fm.instance
        local effective_fm = live_fm or fm
        if effective_fm and effective_fm.collections then
            local ok, err = pcall(function() effective_fm.collections:onShowColl(cfg.collection) end)
            if not ok then _unavail(string.format(_("Collection not available: %s"), cfg.collection)) end
        end

    elseif cfg.path and cfg.path ~= "" then
        -- Live FM resolution lives in the helper, so a folder Quick Action always
        -- lands on the tapped folder.
        require("features/library/sui_group_actions").openFolder(cfg.path, fm)

    else
        _unavail(_("No folder, collection or plugin configured.\nGo to Simple UI → Settings → Quick Actions to set one."))
    end
end

-- ---------------------------------------------------------------------------
-- Custom QAs: folders open a window, dispatcher/plugin actions run in place,
-- the rest navigate.
-- ---------------------------------------------------------------------------

_customKind = function(id)
    local cfg = SUISettings:get("simpleui_qa_" .. id) or {}
    if cfg.qa_folder then return "dialog" end
    if cfg.dispatcher_action and cfg.dispatcher_action ~= "" then return "toggle" end
    if cfg.plugin_key and cfg.plugin_method and cfg.plugin_key ~= "" then return "toggle" end
    return "navigate"
end

-- Kept for external callers.
function QA.isInPlaceCustomQA(action_id) return _customKind(action_id) ~= "navigate" end
function QA.isAsyncInPlaceCustomQA(action_id) return _customKind(action_id) == "dialog" end

-- ---------------------------------------------------------------------------
-- Bootstrap: register all built-in actions at module load time.
-- ---------------------------------------------------------------------------
_registerBuiltins()

return QA
