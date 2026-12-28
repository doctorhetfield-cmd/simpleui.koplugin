-- sui_config.lua — Simple UI
-- Central configuration, state caching, and core helpers.

local G_reader_settings = G_reader_settings
local math_max          = math.max
local math_min          = math.min
local math_floor        = math.floor
local Blitbuffer        = require("ffi/blitbuffer")
local DataStorage       = require("datastorage")
local SUISettings       = require("infra/sui_store")
local SUICoverCache     = require("infra/sui_cover_cache")
local LRU               = require("infra/sui_lru")
local Memory            = require("infra/sui_memory")
local Backdrop          = require("infra/sui_backdrop")
local SUIFonts          = require("infra/sui_fonts")
local logger            = require("logger")
local _ = require("infra/sui_i18n").translate
local Text = require("infra/sui_text")
local util = require("util")
local T = require("ffi/util").template

local M = {}

-- ===========================================================================
-- 1. Paths & Icons
-- ===========================================================================

-- Resolve absolute plugin directory for cross-platform compatibility.
local _plugin_dir = require("infra/sui_paths").getPluginDir()
local _P  = _plugin_dir .. "icons/"
local _ko_root = ""
if DataStorage and type(DataStorage.getDataDir) == "function" then
    local _d = DataStorage.getDataDir():gsub("/$", "")
    local lfs_ok, lfs_m = pcall(require, "libs/libkoreader-lfs")
    if lfs_ok and lfs_m then
        local function _is_root(dir)
            return lfs_m.attributes(dir .. "/resources/icons/mdlight", "mode") == "directory"
        end
        if _is_root(_d) then
            _ko_root = _d .. "/"
        else
            local parent = _d:match("^(.+)/[^/]+$")
            if parent and _is_root(parent) then
                _ko_root = parent .. "/"
            end
        end
    end
end
if _ko_root == "" then
    local lfs_ok, lfs_m = pcall(require, "libs/libkoreader-lfs")
    if lfs_ok and lfs_m then
        local p = (_plugin_dir:gsub("/$", ""))
        for _i = 1, 8 do
            if lfs_m.attributes(p .. "/resources/icons/mdlight", "mode") == "directory" then
                _ko_root = p .. "/"
                break
            end
            local parent = p:match("^(.+)/[^/]+$")
            if not parent or parent == p then break end
            p = parent
        end
    end
end
local _KO = _ko_root .. "resources/icons/mdlight/"

-- Icon registry (Nerd Font glyphs via "nerd:XXXX"; custom_dir remains a path).
-- Codepoints match SUIStyle.ICON (outline set used in SUI windows) so QA
-- icons share the same weight and shape as the rest of the UI.
M.ICON = {
    library        = "nerd:F405",  -- book
    collections    = "nerd:E257",  -- stacked layers   (SUIStyle.collections)
    history        = "nerd:E9D9",  -- clock with arrow (SUIStyle.history)
    recent         = "nerd:E385",  -- clock outline    (SUIStyle.clock)
    random         = "nerd:E8CD",  -- dice
    continue_      = "nerd:E28B",  -- open book        (SUIStyle.book_open)
    frontlight     = "nerd:ECA7",  -- sun              (SUIStyle.brightness)
    night          = "nerd:23FE",  -- crescent moon
    day            = "nerd:E7DD",  -- outline sun (brightness-5)
    stats          = "nerd:E829",  -- chart-line
    power          = "nerd:EB24",  -- power symbol     (SUIStyle.power)
    plus_alt       = "nerd:E145",  -- add / plus       (SUIStyle.add)
    custom         = "nerd:E955",  -- folder outline (default for path/collection QAs)
    custom_dir     = _P .. "custom",
    group          = "nerd:E73A",  -- 3x3 grid         (SUIStyle.group)
    plugin         = "nerd:EB30",  -- puzzle piece     (SUIStyle.plugin)
    author         = "nerd:E712",  -- person           (SUIStyle.author)
    series         = "nerd:E7BA",  -- stacked books    (SUIStyle.series)
    tags           = "nerd:EBF8",  -- tag              (SUIStyle.tags)
    nav_prev       = "nerd:E840",  -- chevron left
    nav_next       = "nerd:E841",  -- chevron right
    ko_home        = "nerd:ED9F",  -- house outline
    ko_star        = "nerd:EBD1",  -- star outline
    ko_wifi        = "nerd:ECA8",  -- wifi             (SUIStyle.wifi)
    ko_settings    = "nerd:F462",  -- settings
    ko_search      = "nerd:F422",  -- magnifier        (SUIStyle.search)
    ko_bookmark    = "nerd:F097",  -- bookmark outline (SUIStyle.bookmark)
    backup         = "nerd:F0C7",  -- save / floppy
}

M.CUSTOM_ICON            = M.ICON.custom
M.CUSTOM_PLUGIN_ICON     = M.ICON.plugin
M.CUSTOM_DISPATCHER_ICON = M.ICON.ko_settings
M.CUSTOM_GROUP_ICON      = M.ICON.group

-- ===========================================================================
-- 2. Core Constants & Action Registry
-- ===========================================================================

M.DEFAULT_NUM_TABS       = 5
M.MAX_TABS               = 6
M.MAX_TABS_NAVPAGER      = 4
M.MAX_LABEL_LEN          = 20
M.MAX_CUSTOM_QA          = 24
M.NAVPAGER_CENTER_TABS   = 4

M.DEFAULT_TABS = { "home", "sui_settings", "homescreen", "history", "power" }

M.NON_HOME_DEFAULTS = {}
for _i, id in ipairs(M.DEFAULT_TABS) do
    if id ~= "home" then M.NON_HOME_DEFAULTS[#M.NON_HOME_DEFAULTS + 1] = id end
end

-- Action catalogue.
M.ALL_ACTIONS = {
    { id = "home",             label = _("Library"),          icon = M.ICON.library     },
    { id = "homescreen",       label = _("Home"),             icon = M.ICON.ko_home     },
    { id = "collections",      label = _("Collections"),      icon = M.ICON.collections },
    { id = "history",          label = _("History"),          icon = M.ICON.history     },
    { id = "recent",           label = _("Recent"),           icon = M.ICON.recent      },
    { id = "continue",         label = _("Continue"),         icon = M.ICON.continue_   },
    { id = "random_document",  label = _("Random"),           icon = M.ICON.random      },
    { id = "favorites",        label = _("Favorites"),        icon = M.ICON.ko_star     },
    { id = "bookmark_browser", label = _("Bookmarks"),        icon = M.ICON.ko_bookmark },
    { id = "search_library",   label = _("Search"),           icon = M.ICON.ko_search   },
    { id = "wifi_toggle",      label = _("Wi-Fi"),            icon = M.ICON.ko_wifi     },
    { id = "frontlight",       label = _("Brightness"),       icon = M.ICON.frontlight  },
    { id = "night_mode",       label = _("Night Mode"),       icon = M.ICON.night       },
    { id = "stats_calendar",   label = _("Stats"),            icon = M.ICON.stats       },
    { id = "power",            label = _("Power"),            icon = M.ICON.power       },
    { id = "sui_settings",     label = _("Settings"),         icon = M.ICON.ko_settings },
    { id = "browse_authors",   label = _("Authors"),          icon = M.ICON.author,
      browsemeta_mode = "author" },
    { id = "browse_series",    label = _("Series"),           icon = M.ICON.series,
      browsemeta_mode = "series" },
    { id = "browse_tags",      label = _("Tags"),             icon = M.ICON.tags,
      browsemeta_mode = "tags" },
    { id = "launcher",         label = _("Launcher"),         icon = M.ICON.group       },
}

M.ACTION_BY_ID = {}
for _i, a in ipairs(M.ALL_ACTIONS) do M.ACTION_BY_ID[a.id] = a end

-- Custom Quick Actions wrappers (delegates to sui_quickactions to avoid circular require).
local function _QA_lazy() return package.loaded["features/sui_quickactions"] or require("features/sui_quickactions") end
function M.getCustomQAList()         return _QA_lazy().getCustomQAList()                                                              end
function M.saveCustomQAList(list)    return _QA_lazy().saveCustomQAList(list)                                                         end
function M.getCustomQAConfig(id)     return _QA_lazy().getCustomQAConfig(id)                                                          end
function M.saveCustomQAConfig(id, label, path, coll, icon, pk, pm, da, is_folder) return _QA_lazy().saveCustomQAConfig(id, label, path, coll, icon, pk, pm, da, is_folder) end
function M.getQAFolderItems(id)      return _QA_lazy().getQAFolderItems(id)                                                            end
function M.saveQAFolderItems(id, items) return _QA_lazy().saveQAFolderItems(id, items)                                                 end
function M.deleteCustomQA(id)        return _QA_lazy().deleteCustomQA(id)                                                             end
function M.purgeQACollection(coll)   return _QA_lazy().purgeQACollection(coll)                                                        end
function M.renameQACollection(o, n)  return _QA_lazy().renameQACollection(o, n)                                                       end
function M.sanitizeQASlots()         return _QA_lazy().sanitizeQASlots()                                                              end
function M.nextCustomQAId()          return _QA_lazy().nextCustomQAId()                                                               end

-- ===========================================================================
-- 3. Topbar & Tab Configurations
-- ===========================================================================

M.TOPBAR_ITEMS = { "clock", "wifi", "bluetooth", "brightness", "warmth", "battery", "disk", "ram", "custom_text" }

-- TOPBAR_ITEMS filtered to what this device can actually display, followed
-- by the items registered by other plugins.
function M.getAvailableTopbarItems()
    local list = {}
    local bt_ok = nil
    for _, k in ipairs(M.TOPBAR_ITEMS) do
        if k == "bluetooth" then
            if bt_ok == nil then
                local ok, Topbar = pcall(require, "screens/sui_topbar")
                bt_ok = ok and Topbar and Topbar.isBluetoothAvailable
                    and Topbar.isBluetoothAvailable() or false
            end
            if not bt_ok then
                -- skip: no Bluetooth backend on this device
            else
                list[#list + 1] = k
            end
        elseif k == "warmth" then
            if require("device"):hasNaturalLight() then
                list[#list + 1] = k
            end
        else
            list[#list + 1] = k
        end
    end
    for _, k in ipairs(require("screens/sui_topbar_registry").keys()) do
        list[#list + 1] = k
    end
    return list
end

-- True for a built-in item or one registered by another plugin. A key whose
-- plugin is gone stays in the top bar config but is left out of the menus.
function M.isTopbarItemKnown(k)
    for _, b in ipairs(M.TOPBAR_ITEMS) do
        if b == k then return true end
    end
    return require("screens/sui_topbar_registry").get(k) ~= nil
end

local _topbar_item_labels = nil
function M.TOPBAR_ITEM_LABEL(k)
    if not _topbar_item_labels then
        _topbar_item_labels = {
            clock       = _("Clock"),
            wifi        = _("WiFi"),
            bluetooth   = _("Bluetooth"),
            brightness  = _("Brightness"),
            warmth      = _("Warmth"),
            battery     = _("Battery"),
            disk        = _("Disk Usage"),
            ram         = _("RAM Usage"),
            custom_text = _("Custom Text"),
        }
    end
    if _topbar_item_labels[k] then return _topbar_item_labels[k] end
    local ext = require("screens/sui_topbar_registry").get(k)
    return ext and ext.label or k
end

-- Custom text item for the topbar.
-- Stored as a plain string; empty string = item produces no output.
local TOPBAR_CUSTOM_TEXT_MAX = 32

M.TOPBAR_CUSTOM_TEXT_MAX = TOPBAR_CUSTOM_TEXT_MAX

function M.getTopbarCustomText()
    return SUISettings:get("simpleui_topbar_custom_text") or ""
end

function M.setTopbarCustomText(s)
    if type(s) == "string" then
        s = Text.cut(s, TOPBAR_CUSTOM_TEXT_MAX)
    else
        s = ""
    end
    SUISettings:set("simpleui_topbar_custom_text", s)
end

function M.getTopbarConfig()
    local raw = SUISettings:get("simpleui_topbar_config")
    local cfg = { side = {}, order_left = {}, order_right = {}, order_center = {}, show = {}, order = {} }
    if type(raw) == "table" then
        if type(raw.side) == "table" then
            for k, v in pairs(raw.side) do cfg.side[k] = v end
        end
        if type(raw.order_left) == "table" then
            for _i, v in ipairs(raw.order_left) do cfg.order_left[#cfg.order_left + 1] = v end
        end
        if type(raw.order_right) == "table" then
            for _i, v in ipairs(raw.order_right) do cfg.order_right[#cfg.order_right + 1] = v end
        end
        if type(raw.order_center) == "table" then
            for _i, v in ipairs(raw.order_center) do cfg.order_center[#cfg.order_center + 1] = v end
        end
        if not next(cfg.side) and type(raw.show) == "table" then
            for k, v in pairs(raw.show) do
                cfg.side[k] = v and "right" or "hidden"
            end
            if type(raw.order) == "table" then
                for _i, v in ipairs(raw.order) do
                    if v ~= "clock" and cfg.side[v] == "right" then
                        cfg.order_right[#cfg.order_right + 1] = v
                    end
                end
            end
        end
    end
    if not next(cfg.side) then
        cfg.side        = { clock = "left", battery = "right", wifi = "right" }
        cfg.order_left  = { "clock" }
        cfg.order_right = { "wifi", "battery" }
    end
    if #cfg.order_left == 0 then
        for k, s in pairs(cfg.side) do
            if s == "left" and k ~= "clock" then cfg.order_left[#cfg.order_left + 1] = k end
        end
        if cfg.side["clock"] == "left" then
            table.insert(cfg.order_left, 1, "clock")
        end
    end
    if #cfg.order_right == 0 then
        for k, s in pairs(cfg.side) do
            if s == "right" then cfg.order_right[#cfg.order_right + 1] = k end
        end
    end
    if #cfg.order_center == 0 then
        for k, s in pairs(cfg.side) do
            if s == "center" then cfg.order_center[#cfg.order_center + 1] = k end
        end
    end
    return cfg
end

function M.saveTopbarConfig(cfg)
    SUISettings:set("simpleui_topbar_config", cfg)
    M.invalidateTopbarConfigCache()
    local tb = package.loaded["screens/sui_topbar"]
    if tb and tb.invalidateConfigCache then tb.invalidateConfigCache() end
end

local _tabs_cache = nil

function M.invalidateTabsCache()
    _tabs_cache = nil
end

function M.loadTabConfig()
    if _tabs_cache then return _tabs_cache end
    local cfg = SUISettings:get("simpleui_bar_tabs")
    local result = {}
    local min_tabs = M.isNavpagerEnabled() and 1 or 2
    if type(cfg) == "table" and #cfg >= min_tabs and #cfg <= M.effectiveMaxTabs() then
        -- _QA_lazy() is defined earlier in this same file (line ~143).
        -- QA.isRegistered recognizes externally registered action ids (e.g.
        -- a Custom Screen's "open_custom_screen:<id>" QA) that
        -- M.ACTION_BY_ID never will, since M.ALL_ACTIONS only ever mirrors
        -- the built-ins.
        local ok_qa, QA = pcall(_QA_lazy)
        for i = 1, #cfg do
            local id = cfg[i]
            if M.ACTION_BY_ID[id] or id:match("^custom_qa_%d+$")
                    or (ok_qa and QA and QA.isRegistered(id)) then
                result[#result + 1] = id
            else
                logger.warn("simpleui: loadTabConfig: ignoring unknown tab id: " .. tostring(id))
            end
        end
    else
        for i = 1, M.DEFAULT_NUM_TABS do
            result[i] = M.DEFAULT_TABS[i] or M.ALL_ACTIONS[2].id
        end
    end
    M._ensureHomePresent(result)
    _tabs_cache = result
    return _tabs_cache
end

function M.saveTabConfig(tabs)
    _tabs_cache = nil
    SUISettings:set("simpleui_bar_tabs", tabs)
end

function M.getNumTabs()
    if _tabs_cache then return #_tabs_cache end
    return #M.loadTabConfig()
end

local _navbar_mode_cache = nil

function M.getNavbarMode()
    if not _navbar_mode_cache then
        _navbar_mode_cache = SUISettings:get("simpleui_bar_mode") or "both"
    end
    return _navbar_mode_cache
end

function M.saveNavbarMode(mode)
    _navbar_mode_cache = nil
    SUISettings:set("simpleui_bar_mode", mode)
end

function M._ensureHomePresent(tabs)
    local home_pos = nil
    local used = {}
    for i, id in ipairs(tabs) do
        if id == "home" then
            if not home_pos then
                home_pos = i
                used[id] = true
            else
                for _, fid in ipairs(M.NON_HOME_DEFAULTS) do
                    if not used[fid] then
                        tabs[i] = fid
                        used[fid] = true
                        break
                    end
                end
            end
        else
            used[id] = true
        end
    end
    return tabs
end

function M.tabInTabs(tab_id, tabs)
    for _i, tid in ipairs(tabs) do
        if tid == tab_id then return true end
    end
    return false
end

-- ===========================================================================
-- 4. Action Resolution & System State
-- ===========================================================================

function M.getWifiHideWhenOff()
    return SUISettings:isTrue("simpleui_topbar_wifi_hide_when_off")
end
function M.setWifiHideWhenOff(v)
    SUISettings:set("simpleui_topbar_wifi_hide_when_off", v)
end

-- Status bar battery: "glyph" (symbol font), "fill" (drawn, charge as a
-- fill) or "number" (drawn, charge number inside).
M.TOPBAR_BATTERY_STYLES = { "glyph", "fill", "number" }
function M.getTopbarBatteryStyle()
    return M.readChoice("simpleui_topbar_battery_style", M.TOPBAR_BATTERY_STYLES, "fill")
end
function M.setTopbarBatteryStyle(v)
    SUISettings:set("simpleui_topbar_battery_style", v)
end
-- Charge percentage next to the battery (not used by the "number" style).
function M.getTopbarBatteryPercent()
    return SUISettings:nilOrTrue("simpleui_topbar_battery_percent")
end
function M.setTopbarBatteryPercent(v)
    SUISettings:set("simpleui_topbar_battery_percent", v)
end

-- "Start with Home Screen" lives in KOReader's own "start_with" setting, so the
-- native Start With menu and the plugin menu share a single source of truth.
local START_WITH_KEY        = "start_with"
local START_WITH_HOMESCREEN = "homescreen_simpleui"
local START_WITH_DEFAULT    = "filemanager"

function M.isStartWithHomescreen()
    return G_reader_settings:readSetting(START_WITH_KEY) == START_WITH_HOMESCREEN
end

-- Enabling selects the Home Screen. Disabling only reverts to the default when
-- the Home Screen is the active choice, leaving any other selection untouched.
function M.setStartWithHomescreen(on)
    if on then
        G_reader_settings:saveSetting(START_WITH_KEY, START_WITH_HOMESCREEN)
    elseif M.isStartWithHomescreen() then
        G_reader_settings:saveSetting(START_WITH_KEY, START_WITH_DEFAULT)
    end
end

-- Destination shown after closing a book. Independent of the launch screen.
local KEY_CLOSE_TARGET = "simpleui_hs_book_close_target"
M.BOOK_CLOSE_TARGET = {
    HOMESCREEN  = "homescreen",
    LIBRARY     = "library",      -- file browser at the home folder
    BOOK_FOLDER = "book_folder",  -- file browser at the folder of the closed book
}
local _CLOSE_TARGETS = {}
for _k, id in pairs(M.BOOK_CLOSE_TARGET) do _CLOSE_TARGETS[id] = true end

function M.getBookCloseTarget()
    local target = SUISettings:readSetting(KEY_CLOSE_TARGET)
    return _CLOSE_TARGETS[target] and target or M.BOOK_CLOSE_TARGET.HOMESCREEN
end

function M.setBookCloseTarget(target)
    if _CLOSE_TARGETS[target] then SUISettings:saveSetting(KEY_CLOSE_TARGET, target) end
end

function M.returnsToBookFolder()
    return M.getBookCloseTarget() == M.BOOK_CLOSE_TARGET.BOOK_FOLDER
end

function M.homeLabel()
    return _("Library")
end

function M.homeIcon()
    return M.ICON.library
end

local _Device     = nil
local _NetworkMgr = nil
local function getDevice()
    if not _Device then _Device = require("device") end
    return _Device
end
local function getNetworkMgr()
    if not _NetworkMgr then
        local ok, nm = pcall(require, "ui/network/manager")
        if ok and nm then _NetworkMgr = nm end
    end
    return _NetworkMgr
end
M.getNetworkMgr = getNetworkMgr

-- True when this device maps a key to the KOReader "Home" key name.
-- Used to show the "Home Button Opens Home Screen" option and to wire
-- ReaderUI/FileManager onHome handlers. KOReader has no Device:hasHomeKey();
-- hasKeys() alone is insufficient (registers Home even when the event_map
-- never emits it). Cache for the process lifetime — event_map is fixed.
local _has_home_key = nil
function M.deviceHasHomeKey()
    if _has_home_key ~= nil then return _has_home_key end
    _has_home_key = false
    local ok, result = pcall(function()
        local dev = getDevice()
        if not (dev and dev:hasKeys()) then return false end
        local map = dev.input and dev.input.event_map
        if type(map) ~= "table" then return false end
        for _, name in pairs(map) do
            if name == "Home" then return true end
        end
        return false
    end)
    if ok and result then _has_home_key = true end
    return _has_home_key
end

-- Returns whether Wi-Fi is currently on. Single source of truth for the
-- wifi_toggle Quick Action's is_active state (see features/sui_quickactions.lua),
-- which dims the (single) Wi-Fi icon rather than swapping to a distinct
-- "off" asset.
function M.wifiOn()
    return require("infra/sui_wifi").isOn()
end

function M.getActionById(id)
    local QA = package.loaded["features/sui_quickactions"]
        or require("features/sui_quickactions")
    local entry = QA.getEntry(id)
    if entry and not entry.id then
        -- entry.dim carries the resolved on/off state for actions with an
        -- is_active hook (e.g. wifi_toggle) — keep it so callers
        -- can dim the icon, same as every other QA
        -- consumer (see features/sui_quickactions.lua header comment).
        return { id = id, label = entry.label, icon = entry.icon, dim = entry.dim }
    end
    return entry or M.ALL_ACTIONS[1]
end

function M.getDefaultActionLabel(id)
    local QA = package.loaded["features/sui_quickactions"] or require("features/sui_quickactions")
    return QA.getDefaultActionLabel(id)
end
function M.getDefaultActionIcon(id)
    local QA = package.loaded["features/sui_quickactions"] or require("features/sui_quickactions")
    return QA.getDefaultActionIcon(id)
end
function M.setDefaultActionLabel(id, label)
    local QA = package.loaded["features/sui_quickactions"] or require("features/sui_quickactions")
    QA.setDefaultActionLabel(id, label)
end
function M.setDefaultActionIcon(id, icon)
    local QA = package.loaded["features/sui_quickactions"] or require("features/sui_quickactions")
    QA.setDefaultActionIcon(id, icon)
end

function M.sanitizeLabel(s)
    if type(s) ~= "string" then return nil end
    s = Text.cut(util.trim(s), M.MAX_LABEL_LEN)
    return s ~= "" and s or nil
end

-- Converts a "nerd:XXXX" hex string to a UTF-8 character.
function M.nerdIconChar(icon_value)
    if type(icon_value) ~= "string" then return nil end
    local hex = icon_value:match("^nerd:([0-9A-Fa-f]+)$")
    if not hex then return nil end
    local cp = tonumber(hex, 16)
    if not cp or cp < 0 or cp > 0x10FFFF then return nil end
    -- Encode as UTF-8.
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(
            0xC0 + math.floor(cp / 0x40),
            0x80 + (cp % 0x40))
    elseif cp < 0x10000 then
        return string.char(
            0xE0 + math.floor(cp / 0x1000),
            0x80 + math.floor((cp % 0x1000) / 0x40),
            0x80 + (cp % 0x40))
    else
        return string.char(
            0xF0 + math.floor(cp / 0x40000),
            0x80 + math.floor((cp % 0x40000) / 0x1000),
            0x80 + math.floor((cp % 0x1000) / 0x40),
            0x80 + (cp % 0x40))
    end
end

function M.isNerdIcon(icon_value)
    return M.nerdIconChar(icon_value) ~= nil
end

-- ===========================================================================
-- 5. Scaling, Dimensions & UI Helpers
-- ===========================================================================

local SCALE_MIN, SCALE_MAX, SCALE_STEP, SCALE_DEF = 50, 200, 10, 100
local MODULE_SCALE_KEY = "simpleui_hs_module_scale"
local LABEL_SCALE_KEY  = "simpleui_hs_label_scale"
local SCALE_LINKED_KEY = "simpleui_hs_scale_linked"
local ITEM_LABEL_SCALE_SUFFIX = "_item_label_scale"

local function _clamp(n, max) return math_max(SCALE_MIN, math_min(max or SCALE_MAX, math_floor(n))) end

-- Percent scale stored under `key`: clamped (to `max`, default SCALE_MAX) on read
-- and write, SCALE_DEF when unset.
local function _readPct(key, max)
    local n = tonumber(SUISettings:get(key))
    return n and _clamp(n, max) or SCALE_DEF
end
local function _writePct(pct, key, max) SUISettings:set(key, _clamp(pct, max)) end

-- Same accessors for settings that live outside the per-module key scheme.
M.getScalePctByKey = _readPct
M.setScaleByKey    = _writePct
local function _modKey(mod_id, pfx) return (pfx or "simpleui_hs_") .. (mod_id or "") .. "_scale" end
local function _itemLabelKey(mod_id, pfx) return (pfx or "simpleui_hs_") .. (mod_id or "") .. ITEM_LABEL_SCALE_SUFFIX end

-- Navigation Bar Size
local BAR_SIZE_KEY     = "simpleui_bar_size_pct"
local BAR_SIZE_DEF     = 100
local BAR_SIZE_MIN     = 50
local BAR_SIZE_MAX     = 150

function M.getBarSizePct()
    local v = SUISettings:get(BAR_SIZE_KEY)
    local n = tonumber(v)
    if not n then return BAR_SIZE_DEF end
    return math_max(BAR_SIZE_MIN, math_min(BAR_SIZE_MAX, math_floor(n)))
end

function M.setBarSizePct(pct)
    SUISettings:set(BAR_SIZE_KEY,
        math_max(BAR_SIZE_MIN, math_min(BAR_SIZE_MAX, math_floor(pct))))
end

M.BAR_SIZE_DEF  = BAR_SIZE_DEF
M.BAR_SIZE_MIN  = BAR_SIZE_MIN
M.BAR_SIZE_MAX  = BAR_SIZE_MAX
M.BAR_SIZE_STEP = SCALE_STEP

-- Topbar Size
local TOPBAR_SIZE_KEY = "simpleui_topbar_size_pct"
local TOPBAR_SIZE_DEF = 100
local TOPBAR_SIZE_MIN = 50
local TOPBAR_SIZE_MAX = 150

function M.getTopbarSizePct()
    local v = SUISettings:get(TOPBAR_SIZE_KEY)
    local n = tonumber(v)
    if not n then return TOPBAR_SIZE_DEF end
    return math_max(TOPBAR_SIZE_MIN, math_min(TOPBAR_SIZE_MAX, math_floor(n)))
end

function M.setTopbarSizePct(pct)
    SUISettings:set(TOPBAR_SIZE_KEY,
        math_max(TOPBAR_SIZE_MIN, math_min(TOPBAR_SIZE_MAX, math_floor(pct))))
end

M.TOPBAR_SIZE_DEF  = TOPBAR_SIZE_DEF
M.TOPBAR_SIZE_MIN  = TOPBAR_SIZE_MIN
M.TOPBAR_SIZE_MAX  = TOPBAR_SIZE_MAX
M.TOPBAR_SIZE_STEP = SCALE_STEP

-- Bottom Margin
local BOT_MARGIN_KEY  = "simpleui_bar_bottom_margin_pct"
local BOT_MARGIN_DEF  = 100
local BOT_MARGIN_MIN  = 0
local BOT_MARGIN_MAX  = 300
local BOT_MARGIN_STEP = 10

function M.getBottomMarginPct()
    local v = SUISettings:get(BOT_MARGIN_KEY)
    local n = tonumber(v)
    if not n then return BOT_MARGIN_DEF end
    return math_max(BOT_MARGIN_MIN, math_min(BOT_MARGIN_MAX, math_floor(n)))
end

function M.setBottomMarginPct(pct)
    SUISettings:set(BOT_MARGIN_KEY,
        math_max(BOT_MARGIN_MIN, math_min(BOT_MARGIN_MAX, math_floor(pct))))
end

M.BOT_MARGIN_DEF  = BOT_MARGIN_DEF
M.BOT_MARGIN_MIN  = BOT_MARGIN_MIN
M.BOT_MARGIN_MAX  = BOT_MARGIN_MAX
M.BOT_MARGIN_STEP = BOT_MARGIN_STEP

-- Bar and style scales: fixed-key percent settings exposed as getter/setter pairs.
local function _pctAccessors(key, max)
    return function() return _readPct(key, max) end,
           function(pct) _writePct(pct, key, max) end
end

-- Navbar Icon Scale / Navbar Label Scale
local ICON_SCALE_KEY         = "simpleui_bar_icon_scale_pct"
local NAVBAR_LABEL_SCALE_KEY = "simpleui_bar_label_scale_pct"
M.getIconScalePct,        M.setIconScalePct        = _pctAccessors(ICON_SCALE_KEY)
M.getNavbarLabelScalePct, M.setNavbarLabelScalePct = _pctAccessors(NAVBAR_LABEL_SCALE_KEY)

-- Global Font Scale (Style ▸ Text Size)
-- Multiplies SUIStyle's five FS_* typographic levels (title/subtitle/body/
-- detail/caption). Unlike the per-bar scales above, FS_* is baked into
-- module-level constants at sui_style.lua load time, so a change here only
-- takes full effect after a restart — mirrors the UI Font picker.
local FONT_SCALE_MAX = 150
M.getFontScalePct, M.setFontScalePct = _pctAccessors("simpleui_style_font_scale_pct", FONT_SCALE_MAX)

M.FONT_SCALE_MIN  = SCALE_MIN
M.FONT_SCALE_MAX  = FONT_SCALE_MAX
M.FONT_SCALE_STEP = SCALE_STEP
M.FONT_SCALE_DEF  = SCALE_DEF

-- Saved ids that are in `defaults` (deduplicated, saved order kept), followed
-- by the defaults missing from `saved`.
function M.mergeOrder(saved, defaults)
    local is_default, seen, order = {}, {}, {}
    for _i, id in ipairs(defaults) do is_default[id] = true end
    for _i, id in ipairs(type(saved) == "table" and saved or {}) do
        if is_default[id] and not seen[id] then
            seen[id] = true
            order[#order + 1] = id
        end
    end
    for _i, id in ipairs(defaults) do
        if not seen[id] then order[#order + 1] = id end
    end
    return order
end

-- Link Scale
function M.isScaleLinked()
    local v = SUISettings:get(SCALE_LINKED_KEY)
    return v == true  -- default false
end

function M.setScaleLinked(on)
    SUISettings:set(SCALE_LINKED_KEY, on)
end

-- Module Scale
-- The module's own value, unless scales are linked or unset; otherwise the global one.
local function _modulePct(mod_id, pfx)
    if mod_id and pfx and not M.isScaleLinked() then
        local n = tonumber(SUISettings:get(_modKey(mod_id, pfx)))
        if n then return _clamp(n) end
    end
    return _readPct(MODULE_SCALE_KEY)
end

function M.getModuleScalePct(mod_id, pfx) return _modulePct(mod_id, pfx) end
function M.getModuleScale(mod_id, pfx)    return _modulePct(mod_id, pfx) / 100 end

-- Reads the user's saved percentage directly, ignoring ctx.landscape_factor
-- (callers of getModuleScale apply that themselves). See GridRenderer.build's
-- `cs` (engines/sui_book_grid.lua): its column width is already narrowed for
-- landscape, so applying landscape_factor to `cs` too would double-shrink it.
M.getModuleScaleRaw = M.getModuleScale

function M.setModuleScale(pct, mod_id, pfx)
    pct = _clamp(pct)
    if mod_id and pfx then
        SUISettings:set(_modKey(mod_id, pfx), pct)
    else
        SUISettings:set(MODULE_SCALE_KEY, pct)
        if M.isScaleLinked() then
            SUISettings:set(LABEL_SCALE_KEY, pct)
        end
    end
end

-- Thumbnail Scale
local THUMB_SCALE_KEY_SUFFIX = "_thumb_scale"

local function _thumbKey(mod_id, pfx)
    return (pfx or "simpleui_hs_") .. (mod_id or "") .. THUMB_SCALE_KEY_SUFFIX
end

function M.getThumbScale(mod_id, pfx)
    return _readPct(_thumbKey(mod_id, pfx)) / 100
end

-- Same as getModuleScaleRaw, for the thumb scale setting.
M.getThumbScaleRaw = M.getThumbScale

function M.getThumbScalePct(mod_id, pfx)
    return _readPct(_thumbKey(mod_id, pfx))
end

function M.setThumbScale(pct, mod_id, pfx)
    _writePct(pct, _thumbKey(mod_id, pfx))
end

-- Badge Scale — size of a corner badge as a percent of its base size. The
-- per-module form shares its key shape with the book-grid modules.
local BADGE_SCALE_KEY_SUFFIX = "_badge_scale"

function M.badgeScaleKey(mod_id, pfx)
    return (pfx or "simpleui_hs_") .. (mod_id or "") .. BADGE_SCALE_KEY_SUFFIX
end

function M.getBadgeScalePct(mod_id, pfx)
    return _readPct(M.badgeScaleKey(mod_id, pfx))
end

function M.setBadgeScale(pct, mod_id, pfx)
    _writePct(pct, M.badgeScaleKey(mod_id, pfx))
end

-- Element Scale — like Thumb Scale, but keyed by an extra `elem` name, for
-- modules with more than one independently-sizeable sub-element (e.g. the
-- clock module's clock face, date text, and battery text).
local ELEM_SCALE_KEY_SUFFIX = "_elem_scale"

local function _elemKey(mod_id, elem, pfx)
    return (pfx or "simpleui_hs_") .. (mod_id or "") .. "_" .. (elem or "") .. ELEM_SCALE_KEY_SUFFIX
end

function M.getElemScale(mod_id, elem, pfx)
    return _readPct(_elemKey(mod_id, elem, pfx)) / 100
end

function M.getElemScalePct(mod_id, elem, pfx)
    return _readPct(_elemKey(mod_id, elem, pfx))
end

function M.setElemScale(pct, mod_id, elem, pfx)
    _writePct(pct, _elemKey(mod_id, elem, pfx))
end

-- Label Scale
function M.getLabelScale()
    return _readPct(LABEL_SCALE_KEY) / 100
end

function M.getLabelScalePct()
    return _readPct(LABEL_SCALE_KEY)
end

function M.setLabelScale(pct)
    _writePct(pct, LABEL_SCALE_KEY)
end

local _BASE_LABEL_TEXT_H = nil
-- Height of a section label at the user's label scale; `landscape_factor`
-- (default 1) is the same multiplier the label widget is drawn with.
function M.getScaledLabelH(landscape_factor)
    if not _BASE_LABEL_TEXT_H then
        local ok, SUIStyle = pcall(require, "features/sui_style")
        local base_fs = (ok and SUIStyle and SUIStyle.FS_BODY) or 18  -- FS_BODY (18)
        _BASE_LABEL_TEXT_H = require("device").screen:scaleBySize(base_fs)
    end
    local UI    = require("infra/sui_core")
    local scale = M.getLabelScale() * (landscape_factor or 1)

    -- A label reserves what it draws: its line height (font, variant and
    -- size are the user's) plus the gap below it.
    local ok_ls, LabelStyle = pcall(require, "features/sui_label_style")
    if ok_ls and LabelStyle then
        return LabelStyle.textHeight(scale) + UI.LABEL_PAD_BOT + LabelStyle.extraGap(scale)
    end
    return UI.PAD2 + math_max(8, math_floor(_BASE_LABEL_TEXT_H * scale))
end

-- Item Label Scale
function M.getItemLabelScale(mod_id, pfx)
    return _readPct(_itemLabelKey(mod_id, pfx)) / 100
end

function M.getItemLabelScalePct(mod_id, pfx)
    return _readPct(_itemLabelKey(mod_id, pfx))
end

function M.setItemLabelScale(pct, mod_id, pfx)
    _writePct(pct, _itemLabelKey(mod_id, pfx))
end

-- Per-element text style: a font family, a size scale, a variant (regular,
-- bold, italic, bold italic) and a colour for one text element (title, author,
-- ...) of a module. An unset family means the default UI font; an unset scale
-- means 100%; an unset variant means the element's default variant, "regular"
-- unless the module declares otherwise (M.declareTextVariants); an unset colour
-- means the plain text colour, a palette choice ("accent", "secondary") only
-- for the elements a module declares (M.declareTextColors).
local TEXT_FONT_INFIX    = "_text_font_"
local TEXT_SCALE_INFIX   = "_text_scale_"
local TEXT_VARIANT_INFIX = "_text_variant_"
local TEXT_COLOR_INFIX   = "_text_color_"
local TEXT_INFIXES       = { TEXT_FONT_INFIX, TEXT_SCALE_INFIX, TEXT_VARIANT_INFIX, TEXT_COLOR_INFIX }

local function _textKey(infix, mod_id, elem, pfx)
    return (pfx or "simpleui_hs_") .. mod_id .. infix .. elem
end

local _variant_defaults = {}   -- module id → { element id → variant }

-- Declares the variant of the elements of `mod_id` that are not regular by
-- default, e.g. { title = "bold" }.
function M.declareTextVariants(mod_id, defaults)
    _variant_defaults[mod_id] = defaults
end

local _family_defaults = {}   -- module id → { element id → family, or function(pfx) → family? }

-- Declares the font family the elements of `mod_id` take until the user picks
-- one. A default may be a function of the screen prefix that returns the family
-- name, or nil for the UI font.
function M.declareTextFamilies(mod_id, defaults)
    _family_defaults[mod_id] = defaults
end

local function _defaultFamily(mod_id, elem, pfx)
    local default = _family_defaults[mod_id] and _family_defaults[mod_id][elem]
    if type(default) == "function" then default = default(pfx or "simpleui_hs_") end
    return type(default) == "string" and default or nil
end

local _color_elems    = {}   -- module id → { element id → true }
local _color_defaults = {}   -- module id → { element id → palette choice }

-- Declares the elements of `mod_id` that can take a palette colour, e.g.
-- { "author" }. `defaults` maps an element to the palette choice it takes until
-- the user picks another (or "None"), e.g. { author = "accent" }.
function M.declareTextColors(mod_id, elems, defaults)
    local set = {}
    for _i, elem in ipairs(elems) do set[elem] = true end
    _color_elems[mod_id]    = set
    _color_defaults[mod_id] = defaults
end

local function _defaultColor(mod_id, elem)
    local defaults = _color_defaults[mod_id]
    return defaults and defaults[elem]
end

local function _defaultVariant(mod_id, elem)
    local defaults = _variant_defaults[mod_id]
    return defaults and defaults[elem] or "regular"
end

-- Font family the user picked for the element, nil for the default.
local function _storedFamily(mod_id, elem, pfx)
    local family = SUISettings:get(_textKey(TEXT_FONT_INFIX, mod_id, elem, pfx))
    return type(family) == "string" and family ~= "" and family or nil
end

function M.getTextStyle(mod_id, elem, pfx)
    local family  = _storedFamily(mod_id, elem, pfx) or _defaultFamily(mod_id, elem, pfx)
    local n       = tonumber(SUISettings:get(_textKey(TEXT_SCALE_INFIX, mod_id, elem, pfx)))
    local variant = SUISettings:get(_textKey(TEXT_VARIANT_INFIX, mod_id, elem, pfx))
    local SUIStyle = require("features/sui_style")
    if not SUIStyle.isVariant(variant) then
        variant = _defaultVariant(mod_id, elem)
    end
    local color = SUISettings:get(_textKey(TEXT_COLOR_INFIX, mod_id, elem, pfx))
    if color == nil then color = _defaultColor(mod_id, elem) end
    return {
        family  = family,
        scale   = n and _clamp(n) / 100 or 1.0,
        variant = variant,
        color   = SUIStyle.isPaletteChoice(color) and color or nil,
    }
end

-- Text style of every element in `elems` (a list of element ids), keyed by id.
function M.readTextStyles(mod_id, elems, pfx)
    local styles = {}
    for _i, elem in ipairs(elems) do
        styles[elem] = M.getTextStyle(mod_id, elem, pfx)
    end
    return styles
end

-- Text styles of a module: the screen's pre-read settings bundle when `ctx`
-- carries one, a direct settings read otherwise.
function M.resolveTextStyles(ctx, mod_id, elems)
    local bundle = ctx and ctx.cfg and ctx.cfg[mod_id]
    return bundle and bundle.text or M.readTextStyles(mod_id, elems, ctx and ctx.pfx)
end

function M.getTextStyleScalePct(mod_id, elem, pfx)
    local n = tonumber(SUISettings:get(_textKey(TEXT_SCALE_INFIX, mod_id, elem, pfx)))
    return n and _clamp(n) or SCALE_DEF
end

function M.setTextStyleScale(pct, mod_id, elem, pfx)
    _writePct(pct, _textKey(TEXT_SCALE_INFIX, mod_id, elem, pfx))
end

-- family == nil clears the choice.
function M.setTextStyleFont(family, mod_id, elem, pfx)
    local key = _textKey(TEXT_FONT_INFIX, mod_id, elem, pfx)
    if family then SUISettings:set(key, family) else SUISettings:del(key) end
end

-- variant == nil clears the choice.
function M.setTextStyleVariant(variant, mod_id, elem, pfx)
    local key = _textKey(TEXT_VARIANT_INFIX, mod_id, elem, pfx)
    if variant then SUISettings:set(key, variant) else SUISettings:del(key) end
end

-- color == nil clears the choice (back to the element's default colour); "none"
-- keeps the element plain even where a default colour is declared.
function M.setTextStyleColor(color, mod_id, elem, pfx)
    local key = _textKey(TEXT_COLOR_INFIX, mod_id, elem, pfx)
    if color then SUISettings:set(key, color) else SUISettings:del(key) end
end

-- Drops every stored text choice of the listed elements, returning them to
-- their defaults.
function M.resetTextStyles(mod_id, elems, pfx)
    for _i, elem in ipairs(elems) do
        for _j, infix in ipairs(TEXT_INFIXES) do
            SUISettings:del(_textKey(infix, mod_id, elem, pfx))
        end
    end
end

-- Menu entry for one text element: "Font" and "Style" pickers (regular, bold,
-- italic, bold italic), plus a "Size" spinner unless the size is controlled
-- elsewhere, and a "Color" picker for an element declared with
-- M.declareTextColors while a palette colour is on screen.
-- opts: { title, info, mod_id, elem, pfx, refresh, _lc, family_only }
function M.makeTextStyleItem(opts)
    local mod_id, elem, pfx, refresh = opts.mod_id, opts.elem, opts.pfx, opts.refresh
    local _lc = opts._lc or _
    local SUIStyle = require("features/sui_style")

    local function family() return M.getTextStyle(mod_id, elem, pfx).family end
    local function chosenFamily() return _storedFamily(mod_id, elem, pfx) end
    local function familyLabel() return chosenFamily() or _lc("Default") end
    local function familyMenuItems()
        return SUIStyle.makeFamilyMenuItems(
            chosenFamily,
            function(name) M.setTextStyleFont(name, mod_id, elem, pfx) end,
            refresh)
    end

    local default_variant = _defaultVariant(mod_id, elem)
    local function variant() return M.getTextStyle(mod_id, elem, pfx).variant end
    local function variantMenuItems()
        return SUIStyle.makeVariantMenuItems({
            get     = variant,
            -- The default is stored as "no choice", like the default font.
            set     = function(v)
                M.setTextStyleVariant(v ~= default_variant and v or nil, mod_id, elem, pfx)
            end,
            refresh = refresh,
            family  = family,
            default = default_variant,
        })
    end

    -- `family_only` may be a function, evaluated each time the submenu opens.
    local function buildEntries()
        local entries = {
            { text = _lc("Font"), value_func = familyLabel, sub_item_table_func = familyMenuItems },
            {
                text                = _lc("Style"),
                value_func          = function() return SUIStyle.variantLabel(variant()) end,
                sub_item_table_func = variantMenuItems,
            },
        }
        local family_only = opts.family_only
        if type(family_only) == "function" then family_only = family_only() end
        if not family_only then
            table.insert(entries, 2, M.makeScaleItem({
                text_func = function() return _lc("Size") end,
                title     = opts.title,
                info      = opts.info,
                get       = function() return M.getTextStyleScalePct(mod_id, elem, pfx) end,
                set       = function(v) M.setTextStyleScale(v, mod_id, elem, pfx) end,
                refresh    = refresh,
                value_step = 5,
            }))
        end
        return entries
    end
    local color_declared = _color_elems[mod_id] and _color_elems[mod_id][elem]
    if not color_declared then
        -- The controls are independent: no value on the parent row (chevron
        -- only), so the user is not shown a single ambiguous summary.
        if type(opts.family_only) == "function" then
            return { text = opts.title, sub_item_table_func = buildEntries }
        end
        return { text = opts.title, sub_item_table = buildEntries() }
    end

    -- The colour picker exists only while a palette colour is on screen, so
    -- the rows are listed when the submenu opens.
    return {
        text = opts.title,
        sub_item_table_func = function()
            local entries = buildEntries()
            local palette = SUIStyle.paletteOptions(_lc)
            if #palette == 0 then return entries end
            local default_color = _defaultColor(mod_id, elem)
            local options = { { value = "none", label = default_color and _lc("None") or _lc("Default") } }
            for _i, option in ipairs(palette) do options[#options + 1] = option end
            local rows = {}
            for _i, entry in ipairs(entries) do rows[#rows + 1] = entry end
            rows[#rows + 1] = M.makeRadioSubmenuItem{
                text    = _lc("Color"),
                options = options,
                get     = function()
                    local color = M.getTextStyle(mod_id, elem, pfx).color
                    return color and SUIStyle.paletteChoiceAvailable(color) and color or "none"
                end,
                set     = function(v)
                    if v == "none" and not default_color then v = nil end
                    M.setTextStyleColor(v, mod_id, elem, pfx)
                end,
                refresh = refresh,
            }
            return rows
        end,
    }
end

-- Item of one element of a text section; `opts` are the section's options.
local function _textElementItem(opts, elem, title)
    return M.makeTextStyleItem({
        mod_id      = opts.mod_id,
        elem        = elem,
        title       = title,
        info        = opts.info,
        pfx         = opts.pfx,
        refresh     = opts.refresh,
        _lc         = opts._lc,
        family_only = opts.family_only,
    })
end

-- "Fonts" submenu entry: one text-style item per element of `opts.elems`.
-- opts: { mod_id, elems, labels, pfx, refresh, _lc, info, family_only }
--   elems   list of element ids, in menu order
--   labels  element id → translated menu title
function M.makeTextStyleMenu(opts)
    local _lc = opts._lc or _
    local items = {}
    for _i, elem in ipairs(opts.elems) do
        items[#items + 1] = _textElementItem(opts, elem, opts.labels[elem])
    end
    local title = opts.section_title or _lc("Text")
    return {
        text_func      = function() return title end,
        sub_item_table = items,
    }
end

-- Typography block: one element → a single entry (Label / element title);
-- several elements → a "Text" submenu. Layout scales do not belong here.
-- opts: same as makeTextStyleMenu
function M.makeTextSection(opts)
    local elems = opts.elems
    if not elems or #elems == 0 then return nil end
    if #elems == 1 then
        local elem = elems[1]
        local _lc = opts._lc or _
        return _textElementItem(opts, elem, (opts.labels and opts.labels[elem]) or _lc("Label"))
    end
    return M.makeTextStyleMenu(opts)
end

-- Flatten a section folder when it would wrap a single child.
local function _asSection(title, rows)
    if not rows or #rows == 0 then return nil end
    if #rows == 1 then return rows[1] end
    return {
        text_func      = function() return title end,
        sub_item_table = rows,
    }
end

local function _resolveRows(rows)
    if rows == nil then return nil end
    if type(rows) == "function" then rows = rows() end
    if type(rows) ~= "table" or #rows == 0 then return nil end
    return rows
end

-- Build a module settings menu in canonical order:
--   Items → Content → Appearance → Progress and Badges → Behaviour
-- spec fields (all optional):
--   items, content, badges, behaviour  → list of menu rows (or function → list)
--   appearance = {
--     size   → layout proportion rows (Scale, Cover, Gap, …); never per-element text size
--     text   → opts for makeTextSection (mod_id, elems, labels, …)
--     extra  → Frame, Alignment, Button Type, Clock Style, …
--   }
-- ctx: { _, refresh, … }  (_ used for section titles)
function M.buildModuleMenu(spec, ctx)
    local _lc = (ctx and (ctx._ or ctx.translate)) or _
    local out = {}

    local function push_top(title, rows)
        rows = _resolveRows(rows)
        if not rows then return end
        local entry = _asSection(title, rows)
        if entry then out[#out + 1] = entry end
    end

    -- Master rows (e.g. Enable … on chrome bars) stay unwrapped at the top.
    do
        local master = _resolveRows(spec.master)
        if master then
            for _i, row in ipairs(master) do out[#out + 1] = row end
        end
    end

    -- Items: a single pre-built entry (sub_item_table and/or sui_build) is
    -- already the "Items" row — push it as-is so SUI keeps sui_build and the
    -- classic submenu is not unwrapped into the section.
    do
        local rows = _resolveRows(spec.items)
        if rows then
            local one = rows[1]
            if #rows == 1 and one and (one.sui_build or one.sub_item_table or one.sub_item_table_func) then
                out[#out + 1] = one
            else
                local entry = _asSection(_lc("Items"), rows)
                if entry then out[#out + 1] = entry end
            end
        end
    end
    push_top(_lc("Content"), spec.content)

    do
        local app = spec.appearance or {}
        local rows = {}
        local size_rows = _resolveRows(app.size)
        if size_rows then
            local size_entry = _asSection(_lc("Proportions"), size_rows)
            if size_entry then rows[#rows + 1] = size_entry end
        end
        if app.text then
            local text_entry = M.makeTextSection(app.text)
            if text_entry then rows[#rows + 1] = text_entry end
        end
        local extra = _resolveRows(app.extra)
        if extra then
            for _i, row in ipairs(extra) do rows[#rows + 1] = row end
        end
        if #rows > 0 then
            local entry = _asSection(_lc("Appearance"), rows)
            if entry then out[#out + 1] = entry end
        end
    end

    push_top(_lc("Progress and Badges"), spec.badges)
    push_top(_lc("Behaviour"), spec.behaviour)

    return out
end

-- Label text style of the global chrome bars. A bar is not tied to a screen,
-- so its style is keyed with the global prefix and a storage id instead of a
-- screen prefix. The ids keep the keys under each bar's own settings prefix
-- ("simpleui_bar_", "simpleui_qs_bar_"), which the backup categories match on.
local CHROME_PFX  = "simpleui_"
local CHROME_ELEM = "label"
local CHROME_BARS = { navbar = "bar", quick_settings = "qs_bar" }

local function _chromeBarId(bar)
    return assert(CHROME_BARS[bar], "unknown chrome bar: " .. tostring(bar))
end

-- Text style (family, variant) of the labels of `bar` ("navbar" | "quick_settings").
function M.getChromeLabelStyle(bar)
    return M.getTextStyle(_chromeBarId(bar), CHROME_ELEM, CHROME_PFX)
end

-- Font and Style picker entry for the labels of a chrome bar.
-- opts: { bar, title, refresh, _lc }
function M.makeChromeLabelFontItem(opts)
    return M.makeTextStyleItem({
        title       = opts.title,
        mod_id      = _chromeBarId(opts.bar),
        elem        = CHROME_ELEM,
        pfx         = CHROME_PFX,
        refresh     = opts.refresh,
        _lc         = opts._lc,
        family_only = true,
    })
end

-- Reset Scales
function M.resetAllScales(pfx, pfx_qa)
    SUISettings:del(MODULE_SCALE_KEY)
    SUISettings:del(LABEL_SCALE_KEY)
    SUISettings:del(SCALE_LINKED_KEY)
    SUISettings:del(BAR_SIZE_KEY)
    SUISettings:del(TOPBAR_SIZE_KEY)
    SUISettings:del(NAVBAR_LABEL_SCALE_KEY)
    SUISettings:del(ICON_SCALE_KEY)
    SUISettings:del("simpleui_bar_rs_text_scale_pct")
    local Registry = require("modules/sui_moduleregistry")
    for _, mod in ipairs(Registry.list()) do
        if mod.id then
            SUISettings:del((pfx or "simpleui_hs_") .. mod.id .. "_scale")
            SUISettings:del((pfx or "simpleui_hs_") .. mod.id .. THUMB_SCALE_KEY_SUFFIX)
            SUISettings:del(_itemLabelKey(mod.id, pfx))
            if mod.id == "clock" then
                SUISettings:del((pfx or "simpleui_hs_") .. "clock_clock_elem_scale")
                SUISettings:del((pfx or "simpleui_hs_") .. "clock_date_elem_scale")
                SUISettings:del((pfx or "simpleui_hs_") .. "clock_batt_elem_scale")
            end
        end
    end
    -- Per-element text sizes and badge sizes are scales too. Badge sizes are
    -- matched by suffix: they live under per-module and fixed keys alike.
    -- Collect first: the store forbids mutation while iterating its keys.
    local scale_pfx, stale = pfx or "simpleui_hs_", {}
    for key in SUISettings:iterateKeys() do
        if type(key) == "string"
           and ((key:sub(1, #scale_pfx) == scale_pfx and key:find(TEXT_SCALE_INFIX, #scale_pfx + 1, true))
                or key:sub(-#BADGE_SCALE_KEY_SUFFIX) == BADGE_SCALE_KEY_SUFFIX) then
            stale[#stale + 1] = key
        end
    end
    for _i, key in ipairs(stale) do SUISettings:del(key) end
    if pfx_qa then
        for slot = 1, 3 do
            SUISettings:del(pfx_qa .. slot .. "_scale")
            SUISettings:del(pfx_qa .. slot .. ITEM_LABEL_SCALE_SUFFIX)
        end
    end
end

M.SCALE_MIN  = SCALE_MIN
M.SCALE_MAX  = SCALE_MAX
M.SCALE_STEP = SCALE_STEP
M.SCALE_DEF  = SCALE_DEF
M.MODULE_SCALE_MIN  = SCALE_MIN
M.MODULE_SCALE_MAX  = SCALE_MAX
M.MODULE_SCALE_STEP = SCALE_STEP
M.MODULE_SCALE_DEF  = SCALE_DEF
M.LABEL_SCALE_MIN   = SCALE_MIN
M.LABEL_SCALE_MAX   = SCALE_MAX
M.LABEL_SCALE_STEP  = SCALE_STEP
M.LABEL_SCALE_DEF   = SCALE_DEF

-- Spin Menu-Item Factories
-- One menu entry whose tap opens the spin dialog (features/dialogs/sui_dialogs),
-- and presets of it for the common ranges.

-- `fn` called without arguments, or nil when there is none.
local function withoutArgs(fn)
    return fn and function() fn() end or nil
end

-- A value row that opens the spin dialog on tap.
-- opts: {
--   text / text_func — entry text
--   separator, enabled_func — as in any menu item
--   guard         — optional; called first, the dialog opens only when it
--                   returns true
--   title, info   — dialog title and description (`info` may be a function
--                   returning it when the dialog opens)
--   get / set     — value accessors
--   refresh       — optional; called with the touch menu after `set`
--   value_min, value_max, value_step, value_hold_step, default_value
--   unit          — suffix of the value, "" by default
--   value_func    — optional override of the value label
--   live          — optional; each value that settles in the dialog is applied
--                   (`set` + `refresh`) at once to show the result behind it,
--                   and Cancel restores the value the dialog opened with
-- }
function M.makeSpinItem(opts)
    local unit = opts.unit or ""
    return {
        text           = opts.text,
        text_func      = opts.text_func,
        separator      = opts.separator or nil,
        enabled_func   = opts.enabled_func,
        keep_menu_open = true,
        value_func     = opts.value_func or function() return tostring(opts.get()) .. unit end,
        callback       = function(touchmenu)
            if opts.guard and not opts.guard() then return end
            local info = opts.info
            if type(info) == "function" then info = info() end
            local initial = opts.get()
            local applied, previewed = initial, false
            local function commit(value)
                applied = value
                opts.set(value)
                if opts.refresh then opts.refresh(touchmenu) end
            end
            require("features/dialogs/sui_dialogs").spin{
                title     = opts.title,
                info      = info,
                value     = initial,
                min       = opts.value_min,
                max       = opts.value_max,
                step      = opts.value_step,
                hold_step = opts.value_hold_step,
                unit      = unit,
                default   = opts.default_value,
                on_preview = opts.live and function(value)
                    if value == applied then return end
                    previewed = true
                    commit(value)
                end or nil,
                on_apply  = function(value)
                    if previewed and value == applied then return end
                    commit(value)
                end,
                on_cancel = opts.live and function()
                    if applied ~= initial then commit(initial) end
                end or nil,
            }
        end,
    }
end

-- Percentage of the module scale range.
-- opts: { get, set, refresh, title, info, text_func, separator, enabled_func,
--         value_min, value_max, value_step, value_hold_step, default_value }
function M.makeScaleItem(opts)
    local enabled_func = opts.enabled_func
    return M.makeSpinItem{
        text_func       = opts.text_func,
        separator       = opts.separator,
        guard           = enabled_func and function()
            if enabled_func() then return true end
            require("infra/sui_core").Notify.toast(_("Disable \"Lock Scale\" first to set a per-module scale."))
        end,
        title           = opts.title,
        info            = opts.info,
        get             = opts.get,
        set             = opts.set,
        refresh         = withoutArgs(opts.refresh),
        value_min       = opts.value_min  or SCALE_MIN,
        value_max       = opts.value_max  or SCALE_MAX,
        value_step      = opts.value_step or SCALE_STEP,
        value_hold_step = opts.value_hold_step,
        default_value   = opts.default_value or SCALE_DEF,
        unit            = "%",
    }
end

-- "Badge Size" spinner for a corner badge.
-- opts: { get, set, refresh, info, text_func, separator, enabled_func, _lc }
function M.makeBadgeSizeItem(opts)
    local _lc  = opts._lc or _
    local item = M.makeScaleItem{
        text_func = opts.text_func or function() return _lc("Badge Size") end,
        separator = opts.separator,
        title     = _lc("Badge Size"),
        info      = opts.info,
        get       = opts.get,
        set       = opts.set,
        refresh   = opts.refresh,
    }
    item.enabled_func = opts.enabled_func
    return item
end

-- Wallpaper strength entry (0–100 %, labelled Transparent / N% / Solid by
-- default), shared by every surface and tint drawn over the wallpaper. The
-- dialog documents the semantic default, which its reset button restores.
-- opts: {
--   title         — entry text and dialog title
--   get / set     — strength accessors (0–100)
--   refresh       — called with the touch menu once a value is applied
--   default_value — semantic default strength
--   info          — optional dialog description (generic one otherwise)
--   enabled_func  — optional menu enabled state
--   value_func    — optional override of the value label
--   value_max     — optional upper bound (defaults to 100)
--   format        — optional strength → label formatter (defaults to
--                   Transparent / N% / Solid)
--   _lc           — optional translator (defaults to the plugin translator)
-- }
function M.makeBackdropStrengthItem(opts)
    local _lc = opts._lc or _
    local function label(strength)
        if opts.format then return opts.format(strength) end
        return Backdrop.formatBackdropStrength(strength, _lc)
    end
    return M.makeSpinItem{
        text          = opts.title,
        enabled_func  = opts.enabled_func,
        separator     = opts.separator,
        value_func    = opts.value_func or function() return label(opts.get()) end,
        live          = true,
        title         = opts.title,
        info          = function()
            local info = opts.info
                or _lc("0% transparent, 100% solid. Values in between add a scrim over the wallpaper.")
            return info .. "\n" .. T(_lc("Default: %1"), label(opts.default_value))
        end,
        get           = opts.get,
        set           = opts.set,
        refresh       = opts.refresh,
        value_min     = Backdrop.STRENGTH_MIN,
        value_max     = opts.value_max or Backdrop.STRENGTH_MAX,
        value_step    = 5,
        default_value = opts.default_value,
        unit          = "%",
    }
end

-- Rows editing a surface (see infra/sui_backdrop.lua), the same on every
-- surface: Color (white or gray, plus the accent and secondary colours that are
-- set where the surface supports them), Frame and Background Opacity.
-- opts: {
--   surface      — surface descriptor (Backdrop.surface)
--   refresh      — called once a value is applied
--   with_strength — false, or a function returning false when the menu is
--                  opened, leaves out the Opacity row. Default: the row is
--                  listed only while a wallpaper is active, the only case
--                  where opacity shows
--   get_strength — optional opacity getter, instead of the stored value
--   set_strength — optional opacity setter, instead of the stored value
--   _lc          — optional translator (defaults to the plugin translator)
-- }
function M.makeSurfaceItems(opts)
    local _lc, surface, refresh = opts._lc or _, opts.surface, opts.refresh
    local with_strength = opts.with_strength
    if with_strength == nil then
        with_strength = require("features/sui_wallpaper").isWallpaperActive
    end
    if type(with_strength) == "function" then with_strength = with_strength() end
    local tones = {
        { value = Backdrop.TONE.WHITE, label = _lc("White") },
        { value = Backdrop.TONE.GRAY,  label = _lc("Gray") },
    }
    if Backdrop.supportsTint(surface) then
        for _i, option in ipairs(require("features/sui_style").paletteOptions(_lc)) do
            tones[#tones + 1] = option
        end
    end
    local items = {
        M.makeRadioSubmenuItem{
            text    = _lc("Color"),
            options = tones,
            get     = function() return Backdrop.readTone(surface) end,
            set     = function(tone) Backdrop.saveTone(surface, tone) end,
            refresh = refresh,
        },
    }
    items[#items + 1] = {
        text           = _lc("Frame"),
        checked_func   = function() return Backdrop.readFrame(surface) end,
        keep_menu_open = true,
        callback       = function()
            Backdrop.saveFrame(surface, not Backdrop.readFrame(surface))
            refresh()
        end,
    }
    if with_strength ~= false then
        items[#items + 1] = M.makeBackdropStrengthItem{
            title         = _lc("Background Opacity"),
            get           = opts.get_strength or function() return Backdrop.readStrength(surface) end,
            set           = opts.set_strength or function(n) Backdrop.saveStrength(surface, n) end,
            refresh       = refresh,
            default_value = surface.defaults.strength,
            _lc           = _lc,
        }
    end
    return items
end

-- The "Background" submenu holding the rows of makeSurfaceItems. `opts` is as
-- there, plus
--   enabled_func — optional enabled state of the submenu
function M.makeSurfaceMenu(opts)
    local _lc = opts._lc or _
    return {
        text                = _lc("Background"),
        enabled_func        = opts.enabled_func,
        sub_item_table_func = function() return M.makeSurfaceItems(opts) end,
    }
end

-- Integer setting kept within [lo, hi]. Reads give `default` (clamped too)
-- when nothing is saved, and nil when there is no default either.
function M.readClampedInt(key, lo, hi, default)
    local v = SUISettings:readSetting(key)
    if v == nil then v = default end
    if v == nil then return nil end
    return math_max(lo, math_min(hi, math_floor(tonumber(v) or lo)))
end

function M.saveClampedInt(key, n, lo, hi)
    SUISettings:saveSetting(key, math_max(lo, math_min(hi, math_floor(tonumber(n) or lo))))
end

-- Generic integer stepper (spin dialog, no "%" suffix) — for small bounded
-- counts like grid rows/columns, where makeScaleItem's fixed "%" unit and
-- SCALE_MIN/MAX defaults don't apply. opts.unit defaults to "" (no suffix
-- shown after the number).
function M.makeStepperItem(opts)
    return M.makeSpinItem{
        text_func       = opts.text_func,
        separator       = opts.separator,
        title           = opts.title,
        info            = opts.info,
        get             = opts.get,
        set             = opts.set,
        refresh         = withoutArgs(opts.refresh),
        value_min       = opts.value_min,
        value_max       = opts.value_max,
        value_step      = opts.value_step or 1,
        value_hold_step = opts.value_hold_step,
        default_value   = opts.default_value,
        unit            = opts.unit,
    }
end

-- Two integer steppers shown in the same dialog at once (Dialogs.spin2) —
-- "Items per page" style pairs (columns + rows together, one Apply). Prefer
-- this over two separate makeStepperItem entries whenever the two numbers are
-- only meaningful as a pair.
function M.makeDoubleStepperItem(opts)
    local function side(spec)
        return {
            text      = spec.text,
            value     = spec.get(),
            min       = spec.value_min,
            max       = spec.value_max,
            step      = spec.value_step,
            hold_step = spec.value_hold_step,
            default   = spec.default_value,
            auto      = spec.auto_func and spec.auto_func(),
            auto_text = spec.auto_text,
        }
    end
    return {
        text_func      = opts.text_func,
        value_func     = opts.value_func,
        mandatory_func = opts.mandatory_func,
        separator      = opts.separator or nil,
        -- No keep_menu_open: Apply closes the sheet (same as single spin).
        callback       = function()
            require("features/dialogs/sui_dialogs").spin2{
                title     = opts.title,
                left      = side(opts.left),
                right     = side(opts.right),
                on_apply  = function(left, right, auto)
                    -- A value still automatic is reset, not stored.
                    for i, spec in ipairs{ opts.left, opts.right } do
                        if auto[i] and spec.reset then
                            spec.reset()
                        else
                            spec.set(i == 1 and left or right)
                        end
                    end
                    opts.refresh()
                end,
            }
        end,
    }
end

-- Per-module Gaps
local GAP_MIN  = 0
local GAP_MAX  = 300
local GAP_STEP = 10
local GAP_DEF  = 100

M.GAP_MIN  = GAP_MIN
M.GAP_MAX  = GAP_MAX
M.GAP_STEP = GAP_STEP
M.GAP_DEF  = GAP_DEF

local function _gapKey(mod_id, pfx)
    return (pfx or "simpleui_hs_") .. (mod_id or "") .. "_gap_pct"
end

local function _clampGap(n)
    return math_max(GAP_MIN, math_min(GAP_MAX, math_floor(n)))
end

function M.getModuleGapPx(mod_id, pfx, mod_gap_px)
    if mod_id and pfx then
        local v = SUISettings:get(_gapKey(mod_id, pfx))
        local n = tonumber(v)
        if n then return math_floor(mod_gap_px * _clampGap(n) / 100) end
    end
    return mod_gap_px
end

function M.getModuleGapPct(mod_id, pfx)
    if mod_id and pfx then
        local v = SUISettings:get(_gapKey(mod_id, pfx))
        local n = tonumber(v)
        if n then return _clampGap(n) end
    end
    return GAP_DEF
end

function M.setModuleGap(pct, mod_id, pfx)
    if mod_id and pfx then
        SUISettings:set(_gapKey(mod_id, pfx), _clampGap(pct))
    end
end

function M.makeGapItem(opts)
    return M.makeSpinItem{
        text_func     = opts.text_func,
        separator     = opts.separator,
        title         = opts.title,
        info          = opts.info,
        get           = opts.get,
        set           = opts.set,
        refresh       = withoutArgs(opts.refresh),
        value_min     = GAP_MIN,
        value_max     = GAP_MAX,
        value_step    = GAP_STEP,
        default_value = GAP_DEF,
        unit          = "%",
    }
end


-- Per-module column width (bento grid). Stored as a percent of the row
-- (33 / 50 / 67 / 100, 100 = full width, the default) and handled as spans in
-- sixths by infra/sui_bento. Modules whose spans fit in a row share it.
local Bento = require("infra/sui_bento")

local function _bentoKey(mod_id, pfx)
    return (pfx or "simpleui_hs_") .. "bento_width_" .. (mod_id or "")
end

-- Span of the module; stored values from before the fixed widths snap to the
-- nearest one.
function M.getBentoSpan(mod_id, pfx)
    if not mod_id then return Bento.FULL end
    local v = SUISettings:get(_bentoKey(mod_id, pfx))
    if v == nil then
        -- One-shot migration from the legacy key (G_reader_settings).
        local legacy = _G.G_reader_settings and _G.G_reader_settings:readSetting("simpleui_bento_width_" .. mod_id)
        if legacy ~= nil then
            local span = Bento.pctToSpan(legacy)
            M.setBentoSpan(span, mod_id, pfx)
            return span
        end
        return Bento.FULL
    end
    return Bento.pctToSpan(v)
end

function M.setBentoSpan(span, mod_id, pfx)
    if mod_id and pfx then
        SUISettings:set(_bentoKey(mod_id, pfx), Bento.spanToPct(span))
    end
end

-- Width as a percent of the row, for modules that size their content by it.
function M.getBentoWidth(mod_id, pfx)
    if M.isBentoClassic(pfx) then return M.getBentoPct(mod_id, pfx) end
    return Bento.spanToPct(M.getBentoSpan(mod_id, pfx))
end

-- Width as a fraction of the row, in the layout mode of the screen.
function M.getBentoFraction(mod_id, pfx)
    return M.getBentoWidth(mod_id, pfx) / 100
end

-- Stores a percent width, snapped to the nearest fixed width.
function M.setBentoWidth(pct, mod_id, pfx)
    M.setBentoSpan(Bento.pctToSpan(pct), mod_id, pfx)
end

local function _bentoModeKey(pfx)
    return (pfx or "simpleui_hs_") .. "bento_mode"
end

-- Layout mode of a screen: "grid" (fixed widths) or "classic" (free widths in
-- percent, a module that does not fit stacks under a column of its width).
function M.isBentoClassic(pfx)
    return M.readChoice(_bentoModeKey(pfx), { "grid", "classic" }, "grid") == "classic"
end

function M.setBentoClassic(on, pfx)
    SUISettings:set(_bentoModeKey(pfx), on and "classic" or "grid")
end

-- Percent snapped to the steps of the classic mode.
local function _snapPct(v)
    local step = Bento.CLASSIC_STEP
    v = math.floor(v / step + 0.5) * step
    return math.max(Bento.CLASSIC_MIN, math.min(Bento.CLASSIC_MAX, v))
end

-- Free width in percent for the classic mode, kept in the same setting as the
-- fixed widths so switching mode keeps it.
function M.getBentoPct(mod_id, pfx)
    local v = mod_id and SUISettings:get(_bentoKey(mod_id, pfx))
    if type(v) ~= "number" then return Bento.spanToPct(M.getBentoSpan(mod_id, pfx)) end
    return _snapPct(v)
end

function M.setBentoPct(pct, mod_id, pfx)
    if mod_id and pfx then
        SUISettings:set(_bentoKey(mod_id, pfx), _snapPct(pct))
    end
end

-- Radio options for the module widths.
function M.bentoSpanOptions()
    return {
        { value = 2, label = _("1/3") },
        { value = 3, label = _("1/2") },
        { value = 4, label = _("2/3") },
        { value = 6, label = _("Full") },
    }
end

function M.bentoSpanLabel(span)
    for _i, option in ipairs(M.bentoSpanOptions()) do
        if option.value == span then return option.label end
    end
    return ""
end

-- Width of the module as shown to the user, in the layout mode of the screen.
function M.bentoWidthLabel(mod_id, pfx)
    if M.isBentoClassic(pfx) then return M.getBentoPct(mod_id, pfx) .. "%" end
    return M.bentoSpanLabel(M.getBentoSpan(mod_id, pfx))
end

local function _bentoAutofitKey(pfx)
    return (pfx or "simpleui_hs_") .. "bento_autofit"
end

-- Whether changing a module width also adjusts a neighbour so the row stays
-- full. On by default.
function M.isBentoAutofit(pfx)
    return SUISettings:nilOrTrue(_bentoAutofitKey(pfx))
end

function M.setBentoAutofit(on, pfx)
    SUISettings:set(_bentoAutofitKey(pfx), on)
end

local function _bentoStackKey(pfx)
    return (pfx or "simpleui_hs_") .. "bento_stack"
end

-- Whether a module that does not fit in its row goes under a column of the
-- row with the same width, instead of starting a new row. On by default.
function M.isBentoStack(pfx)
    return SUISettings:nilOrTrue(_bentoStackKey(pfx))
end

function M.setBentoStack(on, pfx)
    SUISettings:set(_bentoStackKey(pfx), on)
end

-- ---------------------------------------------------------------------------
-- Module Settings Chrome — Top Margin + Width and Position
-- Every module's settings screen ends with these items, regardless of which
-- window built that screen (long-press on a module vs the Settings ▸ Modules
-- screen). Single source of truth, so the different windows that show module
-- settings can't drift out of sync on which items are shown or how they're
-- wired.
--
-- opts: {
--   mod       — module descriptor (id, name, no_top_margin)
--   pfx       — settings-key prefix for the screen the items belong to
--   refresh   — ctx_menu-style refresh; must already repaint the caller's
--               window (see SUIWindow.withRepaint) or the new value won't
--               show until the window is reopened
--   on_change — optional extra work to run after the margin is set,
--               e.g. invalidating a live screen's module-list cache
--   layout_sheet — optional function opening the layout sheet of the module;
--               when set, the screen gets a "Width and Position" row. Left
--               out by windows that already offer the sheet themselves.
-- }
-- ---------------------------------------------------------------------------
function M.appendModuleChromeItems(items, opts)
    local mod, pfx, refresh, on_change = opts.mod, opts.pfx, opts.refresh, opts.on_change
    local _lc = opts._lc or _

    -- Per-module Appearance: merge Frame + Background into existing submenu
    -- when the module already provides one; otherwise append a new one.
    do
        local ok, Chrome = pcall(require, "features/sui_module_chrome")
        if ok and Chrome and mod and mod.id then
            Chrome.mergeAppearanceIntoItems(items, pfx, mod.id, refresh, _lc)
        end
    end

    if not mod.no_top_margin then
        items[#items + 1] = M.makeGapItem({
            text_func = function() return _("Top Margin") end,
            title     = mod.name or mod.id,
            info      = _("Vertical space above this module.\n100% is the default spacing."),
            get       = function() return M.getModuleGapPct(mod.id, pfx) end,
            set       = function(v)
                M.setModuleGap(v, mod.id, pfx)
                if on_change then on_change() end
            end,
            refresh   = refresh,
        })
    end
    if opts.layout_sheet then
        local function currentWidth()
            return M.bentoWidthLabel(mod.id, pfx)
        end
        items[#items + 1] = {
            text           = _("Width and Position"),
            value_func     = currentWidth,
            mandatory_func = currentWidth,
            keep_menu_open = true,
            callback       = opts.layout_sheet,
        }
    end
    return items
end

-- Module Labels (Section Title) Toggle
local function _labelHideKey(mod_id)
    return "simpleui_hide_label_" .. (mod_id or "")
end

function M.isLabelHidden(mod_id)
    return SUISettings:get(_labelHideKey(mod_id)) == true
end

-- A module's section label sits inside its background box unless the user
-- moved it above the box.
local function _labelOutsideKey(mod_id)
    return "simpleui_label_outside_" .. (mod_id or "")
end

function M.isLabelOutside(mod_id)
    return SUISettings:get(_labelOutsideKey(mod_id)) == true
end

-- ===========================================================================
-- Cover Hold Mode — long-press behaviour for modules with book covers.
-- "book_dialog" (default) opens a per-book action dialog
-- (features/library/sui_book_hold_dialog.lua) when the hold lands on an
-- actual book cover; holding on empty module space still falls back to the
-- settings screen (see engines/sui_screen_engine.lua's HoldMod/HoldModRelease, which
-- only fires when the inner per-cell hold did not consume the gesture).
-- "settings" keeps the older behaviour: hold anywhere on the module opens
-- its settings screen instead.
-- ===========================================================================
local COVER_HOLD_MODE_DEFAULT = "book_dialog"

local function _coverHoldModeKey(mod_id, pfx)
    return (pfx or "simpleui_hs_") .. (mod_id or "") .. "_cover_hold_mode"
end

function M.getCoverHoldMode(mod_id, pfx)
    if not mod_id then return COVER_HOLD_MODE_DEFAULT end
    local v = SUISettings:get(_coverHoldModeKey(mod_id, pfx))
    if v == "book_dialog" or v == "settings" then return v end
    return COVER_HOLD_MODE_DEFAULT
end

function M.setCoverHoldMode(mode, mod_id, pfx)
    if mod_id then
        SUISettings:set(_coverHoldModeKey(mod_id, pfx),
            mode == "book_dialog" and "book_dialog" or "settings")
    end
end

-- Shared menu entry, meant to be inserted once per cover-bearing module's
-- getMenuItems(). opts: { mod_id, pfx, refresh, _lc, book_dialog_label }
-- book_dialog_label overrides the default "Book Menu" text — used by
-- Collections, where holding a cover opens a "set cover / module settings"
-- dialog rather than the per-book actions dialog.
function M.makeCoverHoldModeItem(opts)
    local _lc     = opts._lc or _
    local mod_id  = opts.mod_id
    local pfx     = opts.pfx
    local refresh = opts.refresh
    local settings_label = _lc("Module Settings")
    local dialog_label   = opts.book_dialog_label or _lc("Book Menu")
    return {
        text_func  = function() return _lc("Long Press") end,
        value_func = function()
            return M.getCoverHoldMode(mod_id, pfx) == "book_dialog" and dialog_label or settings_label
        end,
        mandatory_func = function()
            return M.getCoverHoldMode(mod_id, pfx) == "book_dialog" and dialog_label or settings_label
        end,
        sub_item_table_func = function()
            return {
                {
                    text           = settings_label,
                    checked_func   = function() return M.getCoverHoldMode(mod_id, pfx) == "settings" end,
                    keep_menu_open = true,
                    callback       = function()
                        M.setCoverHoldMode("settings", mod_id, pfx)
                        if refresh then refresh() end
                    end,
                },
                {
                    text           = dialog_label,
                    checked_func   = function() return M.getCoverHoldMode(mod_id, pfx) == "book_dialog" end,
                    keep_menu_open = true,
                    callback       = function()
                        M.setCoverHoldMode("book_dialog", mod_id, pfx)
                        if refresh then refresh() end
                    end,
                },
            }
        end,
    }
end

-- ---------------------------------------------------------------------------
-- Radio choice lists
-- ---------------------------------------------------------------------------
-- A choice list is described once (options + get/set) and rendered either as
-- a flat list of radio entries (appendRadioItems) or as a submenu row that
-- shows the current choice on its right side (makeRadioSubmenuItem).
--
-- Option fields:
--   value               any        stored value the option represents
--   label               string     entry text
--   help_text           string?    long-press help for the entry
--   enabled_func        function?  disables the entry
--   separator           bool?      separator below the entry
--   selected            function?  (current) -> bool; replaces the default
--                                  `current == value` check, for options that
--                                  stand for a group of values
--   sub_item_table_func function?  opens a nested list instead of storing
--                                  `value`; the entry stays a radio, checked
--                                  while the option is selected

-- Static option list, or one built lazily by a function.
local function _resolveOptions(options)
    if type(options) == "function" then return options() end
    return options
end

local function _isSelected(option, current)
    if option.selected then return option.selected(current) end
    return option.value == current
end

-- Appends one radio entry per option to `items` and returns `items`.
-- opts:
--   options     table|function  option list, or a function building it when
--                               the entries are needed (required)
--   get         function()      current value (required)
--   set         function(value) (required)
--   refresh     function?       called after set()
--   empty_text  string?         disabled entry shown when there are no options
function M.appendRadioItems(items, opts)
    local get, set, refresh = opts.get, opts.set, opts.refresh
    local options = _resolveOptions(opts.options)
    if #options == 0 and opts.empty_text then
        items[#items + 1] = { text = opts.empty_text, enabled = false }
        return items
    end
    for _i, option in ipairs(options) do
        local item = {
            text         = option.label,
            help_text    = option.help_text,
            enabled_func = option.enabled_func,
            separator    = option.separator,
            radio        = true,
            checked_func = function() return _isSelected(option, get()) end,
        }
        if option.sub_item_table_func then
            item.sub_item_table_func = option.sub_item_table_func
        else
            item.keep_menu_open = true
            item.callback = function()
                set(option.value)
                if refresh then refresh() end
            end
        end
        items[#items + 1] = item
    end
    return items
end

-- A row with a static label and the current choice shown as its right-side
-- value, opening the radio list. Any settings-menu consumer with more than an
-- on/off toggle (a style/type/color picker) can reuse this instead of
-- hand-rolling its own sub_item_table_func.
--
-- The label never embeds the current choice (no "Type: X"); the choice is
-- exposed only through value_func / mandatory_func.
--
-- opts: the appendRadioItems fields, plus
--   text          string    static row label (ignored if text_func given)
--   text_func     function? () -> string, overrides `text`
--   help_text     string?   long-press help for the row
--   current_label function? () -> string, the text shown for the current
--                           choice. Required when `options` is a function or
--                           a nested option stands for several values, so the
--                           option list is not rebuilt on every render.
--   enabled_func  function? disables the whole row (e.g. "Color" greyed out
--                           while the parent "Type" is "None")
--   separator     bool?
-- Both value_func and mandatory_func show the current choice, matching the
-- convention used for "Long Press" above and for native radio rows.
function M.makeRadioSubmenuItem(opts)
    local get = opts.get
    local function currentLabel()
        if opts.current_label then return opts.current_label() or "" end
        local current = get()
        for _i, option in ipairs(_resolveOptions(opts.options)) do
            if _isSelected(option, current) then return option.label end
        end
        return ""
    end
    return {
        text_func      = opts.text_func or function() return opts.text end,
        value_func     = currentLabel,
        mandatory_func = currentLabel,
        help_text      = opts.help_text,
        enabled_func   = opts.enabled_func,
        separator      = opts.separator,
        sub_item_table_func = function() return M.appendRadioItems({}, opts) end,
    }
end

-- Returns `stored` when it is one of `values`, otherwise `default`.
-- Guards against unset or corrupted persisted enum values.
function M.resolveChoice(stored, values, default)
    for _i, allowed in ipairs(values) do
        if allowed == stored then return stored end
    end
    return default
end

-- Reads the persisted enum under `key` and validates it with resolveChoice.
function M.readChoice(key, values, default)
    return M.resolveChoice(SUISettings:readSetting(key), values, default)
end

-- Horizontal alignment ids; the default set is left / center / right.
local ALIGN_VALUES  = { "left", "center", "right" }
local ALIGN_DEFAULT = "center"

-- Persisted alignment under `key`. `values` and `default` fall back to
-- left / center / right and "center".
function M.getAlignment(key, values, default)
    return M.readChoice(key, values or ALIGN_VALUES, default or ALIGN_DEFAULT)
end

-- Alignment picker row built on makeRadioSubmenuItem.
-- opts:
--   key           string    full settings key (required)
--   values        string[]? ordered ids among left, center, right, justify
--                           (default: left, center, right)
--   default       string?   id used while nothing valid is stored (default: center)
--   text          string?   row label (default: "Alignment")
--   enabled_func  function? disables the row
--   separator     bool?
--   refresh       function? called after a change
--   _lc           function? translator
function M.makeAlignmentItem(opts)
    local _lc = opts._lc or _
    local labels = {
        left    = _lc("Left"),
        center  = _lc("Center"),
        right   = _lc("Right"),
        justify = _lc("Justified"),
    }
    local options = {}
    for _i, id in ipairs(opts.values or ALIGN_VALUES) do
        options[#options + 1] = { value = id, label = labels[id] }
    end
    return M.makeRadioSubmenuItem{
        text         = opts.text or _lc("Alignment"),
        enabled_func = opts.enabled_func,
        separator    = opts.separator,
        options      = options,
        get          = function() return M.getAlignment(opts.key, opts.values, opts.default) end,
        set          = function(v) SUISettings:saveSetting(opts.key, v) end,
        refresh      = opts.refresh,
    }
end

function M.makeLabelToggleItem(mod_id, refresh, _lc)
    return {
        text           = _lc("Show section label"),
        checked_func   = function() return not M.isLabelHidden(mod_id) end,
        keep_menu_open = true,
        callback       = function()
            SUISettings:set(_labelHideKey(mod_id),
                not M.isLabelHidden(mod_id) and true or nil)
            refresh()
        end,
    }
end

function M.makeLabelPlacementItem(mod_id, refresh, _lc)
    return {
        text           = _lc("Label inside background"),
        enabled_func   = function() return not M.isLabelHidden(mod_id) end,
        checked_func   = function() return not M.isLabelOutside(mod_id) end,
        keep_menu_open = true,
        callback       = function()
            SUISettings:set(_labelOutsideKey(mod_id),
                not M.isLabelOutside(mod_id) and true or nil)
            refresh()
        end,
    }
end

-- Turns an Arrange-screen item into a show/hide row. The eye icon reflects
-- the current state and flips it in place; a hidden row is dimmed and keeps
-- its position in the list.
--   opts.is_visible   function() -> bool
--   opts.set_visible  function(visible) -> false|nil   (false vetoes the change)
--   opts.on_change    function|nil   runs after an accepted change
--   opts.repaint      function       redraws the Arrange screen
function M.applyVisibilityToggle(item, opts)
    local function sync()
        local visible = opts.is_visible()
        item.dim_row     = not visible or nil
        item.toggle_icon = visible and "show" or "hide"
    end
    item.on_toggle = function()
        if opts.set_visible(not opts.is_visible()) == false then return end
        sync()
        if opts.on_change then opts.on_change() end
        opts.repaint()
    end
    sync()
    return item
end

-- A fixed set of items the user can hide and reorder. Returns a list with:
--   list.rows()       menu rows: an entry opening the arrange screen (an eye
--                     toggle per item in the SUI menu, a reorder-only
--                     SortWidget in the classic menu) plus, in the classic
--                     menu, one checklist row per item for visibility.
--   list.arrange(ctx) pushes the arrange screen onto a SUI settings window.
-- Options:
--   opts.ids           default order of every item id
--   opts.order_key     setting key holding the saved order
--   opts.label         function(id) -> display text
--   opts.is_visible    function(id) -> boolean
--   opts.set_visible   function(id, visible)
--   opts.refresh       function run after every change
--   opts.ctx           menu context (is_sui, UIManager, SortWidget, translate)
--   opts.title         title of the arrange screen (default "Items")
--   opts.text          label of the classic row (default "Arrange")
--   opts.toggle_label  function(id) -> classic checklist text (default: label)
--   opts.empty_text    text shown when no item is visible
--   opts.enabled_func  function() -> boolean (default: always enabled)
--   opts.nested        { [id] = list }: tapping that item on the arrange
--                      screen opens the arrange screen of another list
--   opts.is_available  function(id) -> boolean: items reporting false are left
--                      out of the menus and keep their slot in the saved order
--   opts.anchors       { [id] = true }: fixed items that are always shown. They
--                      can be moved but not hidden, and appear as a divider
function M.makeOrderedItems(opts)
    local ctx        = opts.ctx or {}
    local _lc        = ctx._ or _
    local title      = opts.title or _lc("Items")
    local empty_text = opts.empty_text or _lc("No items selected.")
    local enabled    = opts.enabled_func or function() return true end
    local nested     = opts.nested or {}
    local anchors    = opts.anchors or {}
    local available  = opts.is_available or function() return true end

    local function fullOrder()
        return M.mergeOrder(SUISettings:readSetting(opts.order_key), opts.ids)
    end

    local function order()
        local out = {}
        for _i, id in ipairs(fullOrder()) do
            if available(id) then out[#out + 1] = id end
        end
        return out
    end

    local function visibleIds()
        local out = {}
        for _i, id in ipairs(order()) do
            if not anchors[id] and opts.is_visible(id) then out[#out + 1] = id end
        end
        return out
    end

    -- Sort entries in saved order; `decorate(entry, id)` may extend each one.
    local function sortItems(decorate)
        local items = {}
        for _i, id in ipairs(order()) do
            local entry = { text = opts.label(id), orig_item = id }
            if anchors[id] then
                entry.text       = Text.upper(entry.text)
                entry.is_divider = true
            elseif decorate then
                entry = decorate(entry, id)
            end
            items[#items + 1] = entry
        end
        return items
    end

    -- Saves the arranged available items; the others keep their slot.
    local function saveOrder(items)
        local arranged, n, ids = {}, 0, {}
        for _i, it in ipairs(items) do arranged[#arranged + 1] = it.orig_item end
        for _i, id in ipairs(fullOrder()) do
            if available(id) then
                n = n + 1
                ids[#ids + 1] = arranged[n]
            else
                ids[#ids + 1] = id
            end
        end
        SUISettings:saveSetting(opts.order_key, ids)
        opts.refresh()
    end

    local list = {}

    function list.arrange(ctx2)
        ctx2.push("arrange", {
            title      = title,
            items      = sortItems(function(entry, id)
                M.applyVisibilityToggle(entry, {
                    is_visible  = function() return opts.is_visible(id) end,
                    set_visible = function(visible) opts.set_visible(id, visible) end,
                    on_change   = opts.refresh,
                    repaint     = ctx2.repaint,
                })
                local child = nested[id]
                if child then
                    entry.show_chevron = true
                    entry.on_tap       = function() child.arrange(ctx2) end
                end
                return entry
            end),
            empty_text = empty_text,
            on_change  = saveOrder,
        })
    end

    function list.rows()
        local row = {
            text           = opts.text or _lc("Arrange"),
            keep_menu_open = true,
            enabled_func   = enabled,
            callback       = function()
                local items = sortItems()
                if #items < 2 then return end
                local SortWidget = ctx.SortWidget or require("ui/widget/sortwidget")
                local uim        = ctx.UIManager or require("ui/uimanager")
                uim:show(SortWidget:new{
                    title             = title,
                    item_table        = items,
                    covers_fullscreen = true,
                    callback          = function() saveOrder(items) end,
                })
            end,
            sui_build = ctx.is_sui and function(ctx2, _item)
                local SUIWindow = require("engines/sui_window")
                return SUIWindow.ListRow{
                    title        = title,
                    subtitle     = function()
                        local names = {}
                        for _i, id in ipairs(visibleIds()) do names[#names + 1] = opts.label(id) end
                        return #names > 0 and table.concat(names, "  ·  ") or empty_text
                    end,
                    inner_w      = ctx2.inner_w,
                    item_count   = function() return #visibleIds() end,
                    enabled      = enabled(),
                    show_chevron = true,
                    on_tap       = function() list.arrange(ctx2) end,
                }
            end or nil,
        }

        local rows = { row }
        if not ctx.is_sui then
            local toggle_label = opts.toggle_label or opts.label
            for _i, id in ipairs(opts.ids) do
                if available(id) and not anchors[id] then
                    rows[#rows + 1] = {
                        text           = toggle_label(id),
                        checked_func   = function() return opts.is_visible(id) end,
                        enabled_func   = enabled,
                        keep_menu_open = true,
                        callback       = function()
                            opts.set_visible(id, not opts.is_visible(id))
                            opts.refresh()
                        end,
                    }
                end
            end
        end
        return rows
    end

    return list
end

-- ===========================================================================
-- 6. Cover Management & Caching
-- ===========================================================================

M.cover_extraction_pending = false
M._cover_extract_queue   = {}
M._cover_extract_pending = {}
M._cover_extract_specs   = {}

local _BookInfoManager = nil
local _bbBytes = Memory.bbBytes

-- Listeners told when a book's record in the book info store changes:
-- fn(filepath, method, ...), where `...` are the arguments the method was
-- called with. Records written by background extraction happen in a separate
-- process and are not reported.
local _bookinfo_listeners = {}

function M.onBookInfoChanged(fn)
    _bookinfo_listeners[#_bookinfo_listeners + 1] = fn
end

local _BOOKINFO_MUTATORS = { "deleteBookInfo", "setBookInfoProperties", "extractBookInfo" }

-- Wraps the store's methods that change a book's record so that listeners
-- hear about it before the change is applied. Wrapped from the original
-- methods, so repeated calls never stack.
local function _hookBookInfoChanges(bim)
    for _, name in ipairs(_BOOKINFO_MUTATORS) do
        local orig = bim["_sui_orig_" .. name] or bim[name]
        if type(orig) == "function" then
            bim["_sui_orig_" .. name] = orig
            bim[name] = function(self, filepath, ...)
                if filepath then
                    for _, fn in ipairs(_bookinfo_listeners) do fn(filepath, name, ...) end
                end
                return orig(self, filepath, ...)
            end
        end
    end
    return bim
end

-- The store forgetting a book (cover or metadata changes, manual refresh), the
-- cover being ignored or restored, or its cover columns being reset for a new
-- extraction, invalidates the cover state cached here.
M.onBookInfoChanged(function(filepath, method, props)
    if method == "deleteBookInfo"
            or (method == "setBookInfoProperties" and props
                and (props.ignore_cover ~= nil or props.cover_fetched ~= nil)) then
        M.dropCoverCaches(filepath)
    end
end)

function M.getBookInfoManager()
    if _BookInfoManager then return _BookInfoManager end
    local ok, bim = pcall(require, "bookinfomanager")
    if not (ok and bim and type(bim) == "table" and bim.getBookInfo) then
        ok, bim = pcall(require, "plugins/coverbrowser.koplugin/bookinfomanager")
    end
    if ok and bim and type(bim) == "table" and bim.getBookInfo then
        _BookInfoManager = _hookBookInfoChanges(bim)
        return _BookInfoManager
    end
    return nil
end

-- "No cover" probe set — remembers which filepaths are known to have no
-- extractable cover, so a repeated request for the same book doesn't hit
-- BookInfoManager again every time. Entries are just filepath strings, tiny
-- and roughly uniform, so the table is bounded by entry count.
local _NO_COVER_MAX_ENTRIES = 2000
local _no_cover = LRU.new{ max_entries = _NO_COVER_MAX_ENTRIES }   -- filepath -> true
local _RenderImage = nil
local _lfs_cover   = nil  -- lazy-loaded lfs for filepath validation

local function _lfsMode(fp)
    if not _lfs_cover then
        local ok, l = pcall(require, "libs/libkoreader-lfs")
        if not (ok and l) then return nil end
        _lfs_cover = l
    end
    return _lfs_cover.attributes(fp, "mode")
end

-- isCoverMissing(filepath) is queried from both cover APIs below on every
-- request, so it must be a plain, correct membership test.
function M.isCoverMissing(filepath) return _no_cover:has(filepath) end

local function _markNoCover(filepath)
    if _no_cover:has(filepath) then return end
    _no_cover:put(filepath, true)
end

local function _unmarkNoCover(filepath)
    _no_cover:remove(filepath)
end

-- ---------------------------------------------------------------------------
-- Reference-cover cache — the crop-to-fill counterpart to
-- infra/sui_cover_cache.lua's stretch-only one. Backs
-- Config.getCroppedCoverBB, used by every consumer that needs a target
-- shape OTHER than the fixed 3:2 the stretch-only cache assumes:
-- Collections' Quad style (~1:1 quadrants, a 2x2 collage where every
-- quadrant must fill its box with no letterbox gaps) and CoverDeck's
-- near/far "peek" slots (deliberately narrower-than-3:2 slivers meant to
-- look like the visible edge of a book partly hidden behind the centre
-- cover — see sui_module_coverdeck.lua's side_w/h and far_w/h, which are NOT
-- 3:2). Both need an actual crop, not a resize, or the illusion each is
-- built on breaks: a collage with letterboxed gaps, or a "peeking" cover
-- that's visibly squashed into the sliver instead of just showing a
-- cropped slice of it. Every OTHER consumer in the plugin (including
-- CoverDeck's own centre slot, which genuinely is 3:2) went stretch-only
-- in the migration that replaced the old getCoverBB, and shares ONE
-- filepath-keyed entry via SUICoverCache instead — see that module's
-- header for why crop and stretch can't share a cache: crop is a framing
-- decision tied to a specific target shape, stretch isn't.
--
-- What this layer still caches: bookinfo.cover_bb downscaled ONCE, aspect
-- preserved, no crop, to fit within _REF_MAX_DIM on its longer side.
-- getCroppedCoverBB crops FROM this shared, modest-sized reference instead
-- of from BIM's raw cover_bb, which can be arbitrarily large (some
-- embedded cover art scans at 1500px+ on the long side) — so a book
-- visible in several crop-shaped slots only pays that decode/downscale
-- once per session, not once per slot.
-- ---------------------------------------------------------------------------
local _REF_MAX_DIM = 480   -- long-side cap in px; plenty for any on-screen slot

-- filepath -> reference bb. Small budget: bounded per-entry size, few
-- concurrent books need it. A reference bb can be handed back to a caller
-- when it cannot be scaled further, so evicted entries are dereferenced, not
-- freed.
local _ref_cache = LRU.new{ max_bytes = Memory.budgets().ref }

local function _ensureRenderImage()
    if not _RenderImage then
        local ok, ri = pcall(require, "ui/renderimage")
        if ok and ri then _RenderImage = ri end
    end
    return _RenderImage
end

-- Returns a bb that's safe to use as _scaleBBToSlot's source for `filepath`:
-- the raw bb itself when it's already small (no point caching a second copy
-- no bigger than the reference would be), or a cached downscaled copy
-- otherwise. Never crops -- only ever a uniform scale-to-fit within
-- _REF_MAX_DIM -- so the result stays a valid source for ANY target shape.
local function _getRefCoverBB(filepath, raw_bb)
    local cached = _ref_cache:get(filepath)
    if cached then return cached end

    local src_w, src_h = raw_bb:getWidth(), raw_bb:getHeight()
    if src_w <= 0 or src_h <= 0 or (src_w <= _REF_MAX_DIM and src_h <= _REF_MAX_DIM) then
        return raw_bb
    end
    if not _ensureRenderImage() then return raw_bb end

    local scale = math_min(_REF_MAX_DIM / src_w, _REF_MAX_DIM / src_h)
    local ref_w = math_max(1, math_floor(src_w * scale + 0.5))
    local ref_h = math_max(1, math_floor(src_h * scale + 0.5))

    -- Never hand `raw_bb` itself to scaleBlitBuffer: it's bookinfo.cover_bb,
    -- BookInfoManager's OWN persistent cache entry for this file — shared
    -- with KOReader core and every other consumer, not something this
    -- module can risk letting scaleBlitBuffer dispose of internally (see
    -- the same guard in _scaleBBToSlot above for the full rationale). Scale
    -- a disposable copy instead.
    local ok_cp, cp_bb = pcall(Blitbuffer.new, src_w, src_h, raw_bb:getType())
    if not (ok_cp and cp_bb) then return raw_bb end
    pcall(cp_bb.blitFrom, cp_bb, raw_bb, 0, 0, 0, 0, src_w, src_h)

    local ok_sc, ref_bb = pcall(_RenderImage.scaleBlitBuffer, _RenderImage, cp_bb, ref_w, ref_h)
    if ref_bb ~= cp_bb then pcall(cp_bb.free, cp_bb) end
    if not (ok_sc and ref_bb) then return raw_bb end

    return _ref_cache:put(filepath, ref_bb, _bbBytes(ref_bb))
end

local function _scaleBBToSlot(bb, target_w, target_h, align)
    if not _ensureRenderImage() then return bb end
    local src_w, src_h = bb:getWidth(), bb:getHeight()
    if src_w <= 0 or src_h <= 0 then return bb end
    if src_w == target_w and src_h == target_h then
        local ok_copy, copy_bb = pcall(Blitbuffer.new, target_w, target_h, bb:getType())
        if ok_copy and copy_bb then
            pcall(copy_bb.blitFrom, copy_bb, bb, 0, 0, 0, 0, target_w, target_h)
            return copy_bb
        end
        return bb
    end

    -- `bb` is very often a long-lived buffer this module owns and reuses on
    -- every future call for the same book (the reference cover cache — see
    -- _getRefCoverBB above). This function must never hand `bb` itself to
    -- RenderImage:scaleBlitBuffer(): that call's disposal behaviour for its
    -- source buffer isn't something safe to assume here, and getting it
    -- wrong once corrupts every future request for this book (loads fine
    -- the first time, "TV static"/garbage on every subsequent repaint —
    -- exactly the class of bug this guards against). So this function
    -- always scales a disposable COPY of `bb` instead of `bb` itself — cheap,
    -- since sources here are already bounded to _REF_MAX_DIM — and never
    -- frees or otherwise touches `bb`.
    -- Every OTHER buffer below (work_bb, scaled_bb, slot_bb) is created and
    -- fully owned by this function, so freeing it once it's no longer
    -- needed is always safe.
    local ok_src, work_bb = pcall(Blitbuffer.new, src_w, src_h, bb:getType())
    if not (ok_src and work_bb) then return bb end
    pcall(work_bb.blitFrom, work_bb, bb, 0, 0, 0, 0, src_w, src_h)


    -- No elastic-stretch tolerance branch here anymore: the only remaining
    -- caller (Config.getCroppedCoverBB) always wants crop-to-fill, unconditionally
    -- — the ~1:1 Quad quadrants never sit within any sane tolerance of a
    -- typical book-cover aspect anyway, so the old tolerance check never
    -- actually fired for this caller in practice.
    local scale_factor = math_max(target_w / src_w, target_h / src_h)
    -- Clamp UP to target_w/target_h: floor(...+0.5) can round 1px short of
    -- the target on either axis due to floating-point error (e.g.
    -- target_h/src_h not being the exact inverse when multiplied back out).
    -- If that happens, src_x/src_y below go negative and blitFrom() reads
    -- target_w×target_h pixels starting before the start of scaled_bb's
    -- memory — i.e. out-of-bounds reads of adjacent heap memory, which is
    -- exactly the "TV static" corruption this guards against. Only ever
    -- shows up for small/odd target sizes (e.g. sui_module_collections.lua's
    -- Quad cover quadrants, ~55×80px) — round-number sizes used elsewhere
    -- never happened to hit this rounding edge case.
    local scaled_w = math_max(target_w, math_floor(src_w * scale_factor + 0.5))
    local scaled_h = math_max(target_h, math_floor(src_h * scale_factor + 0.5))
    local ok_sc, scaled_bb = pcall(_RenderImage.scaleBlitBuffer, _RenderImage, work_bb, scaled_w, scaled_h)
    if not (ok_sc and scaled_bb) then
        if work_bb ~= bb then pcall(work_bb.free, work_bb) end
        return bb
    end
    if scaled_bb ~= work_bb then pcall(work_bb.free, work_bb) end

    if scaled_w == target_w and scaled_h == target_h then return scaled_bb end

    local ok_slot, slot_bb = pcall(Blitbuffer.new, target_w, target_h, scaled_bb:getType())
    if not (ok_slot and slot_bb) then return scaled_bb end
    local src_x = align == "left" and 0 or (align == "right" and scaled_w - target_w or math_floor((scaled_w - target_w) / 2))
    local src_y = math_floor((scaled_h - target_h) / 2)
    -- Belt-and-braces: never let a negative offset reach blitFrom(), whatever
    -- its source (the clamp above should already prevent this).
    src_x = math_max(0, src_x)
    src_y = math_max(0, src_y)
    pcall(slot_bb.blitFrom, slot_bb, scaled_bb, 0, 0, src_x, src_y, target_w, target_h)
    pcall(scaled_bb.free, scaled_bb)
    return slot_bb
end

-- ---------------------------------------------------------------------------
-- Cover API — the ONLY cover-loading entry points in this module. Two
-- entry points, one per shape family (see infra/sui_cover_cache.lua's
-- header for why they can't share one cache):
--
--   M.getStretchedCoverBB(filepath, w, h)
--       For the fixed-3:2, no-crop consumers (Recent, TBR, New Books,
--       Library, Currently, CoverDeck's centre slot, Collections' Single
--       style). Backed by infra/sui_cover_cache.lua — one filepath-keyed
--       entry per book, held at the LARGEST (w, h) requested so far this
--       session. A hit whose bb is already >= the requested size is
--       returned AS-IS, possibly larger than asked — the caller is
--       expected to build its ImageWidget with its own width/height and no
--       scale_factor, so the downscale happens at paint time. A miss (or a
--       cached bb that's too small) decodes fresh from BookInfoManager and
--       stretches to EXACTLY (w, h) — never crops, never letterboxes.
--
--   M.getCroppedCoverBB(filepath, w, h, align)
--       For every consumer that needs a target shape OTHER than 3:2 and
--       must fill it edge-to-edge with no distortion: Collections' Quad
--       style (~1:1 quadrants, a 2x2 collage where every quadrant needs to
--       fill its box with no gaps) and CoverDeck's near/far "peek" slots
--       (deliberately narrow, non-3:2 slivers meant to look like a book
--       partly hidden behind the centre cover — see
--       sui_module_coverdeck.lua's side_w/h and far_w/h). Reuses
--       _getRefCoverBB/_scaleBBToSlot above unchanged: crops fresh from
--       the shared, bounded, uncropped per-book reference on every call.
--       Always returns exactly (w, h).
-- ---------------------------------------------------------------------------

-- Shared enqueue-for-background-extraction helper for both cover functions
-- above.
local function _enqueueCoverExtract(filepath, w, h)
    if M._cover_extract_pending[filepath] then
        local ex = M._cover_extract_specs[filepath]
        if ex then
            if w > ex.max_cover_w then ex.max_cover_w = w end
            if h > ex.max_cover_h then ex.max_cover_h = h end
        end
        return
    end
    M._cover_extract_pending[filepath] = true
    M._cover_extract_specs[filepath]   = { max_cover_w = w, max_cover_h = h }
    if not M._cover_extract_queue then M._cover_extract_queue = {} end
    M._cover_extract_queue[#M._cover_extract_queue + 1] = filepath
end

-- True when BIM's cached thumbnail is smaller than this slot needs and the
-- original cover can yield a larger one (Cover Browser list-mode specs, etc.).
local function _coverTooSmall(bim, bookinfo, w, h)
    if not (bim and bookinfo and bookinfo.has_cover) then return false end
    if type(bim.isCachedCoverInvalid) ~= "function" then return false end
    return bim.isCachedCoverInvalid(bookinfo, {
        max_cover_w = w,
        max_cover_h = h,
    }) and true or false
end

-- Cropped slot cache: the result of cropping a book's reference cover to one
-- slot shape (width, height, alignment). Slots are small, so a few MiB hold
-- every visible peek and Quad quadrant. Entries are shared with live
-- ImageWidgets (image_disposable = false), so evicting only drops the
-- reference and never frees the buffer. Scoped by file path, so one call
-- drops every slot of a book.
local _crop_cache = LRU.new{ max_bytes = Memory.budgets().crop }

local function _cropSlotKey(w, h, align)
    return w .. "x" .. h .. (align or "")
end

local function _cropGet(filepath, slot_key)
    return _crop_cache:get(slot_key, filepath)
end

local function _cropPut(filepath, slot_key, bb)
    _crop_cache:put(slot_key, bb, _bbBytes(bb), filepath)
end

-- Drop stretch, crop and ref entries so a later put after re-extract can install the
-- higher-quality bb (prefer-larger alone keeps same pixel-count upscales).
local function _dropLocalCoverCaches(filepath)
    SUICoverCache:drop(filepath)
    _crop_cache:removeScope(filepath)
    _ref_cache:remove(filepath)
end

-- Forgets all locally cached cover state for one book (stretched bitmap,
-- reference bitmap and no-cover marker). The next request rebuilds it from
-- the current book info.
function M.dropCoverCaches(filepath)
    _dropLocalCoverCaches(filepath)
    _unmarkNoCover(filepath)
end

-- Stretches `raw_bb` (bookinfo.cover_bb — BookInfoManager's own persistent
-- entry for this file, shared with KOReader core) to exactly
-- target_w x target_h, aspect NOT preserved. Never hands raw_bb itself to
-- scaleBlitBuffer: same ownership rule already documented on
-- _getRefCoverBB/_scaleBBToSlot above — this module can't assume how
-- scaleBlitBuffer disposes of its source, and raw_bb is not this module's
-- to give away. Always scales a disposable copy instead.
local function _stretchBBToSize(raw_bb, target_w, target_h)
    local src_w, src_h = raw_bb:getWidth(), raw_bb:getHeight()
    if src_w <= 0 or src_h <= 0 then return raw_bb end

    local ok_cp, cp_bb = pcall(Blitbuffer.new, src_w, src_h, raw_bb:getType())
    if not (ok_cp and cp_bb) then return raw_bb end
    pcall(cp_bb.blitFrom, cp_bb, raw_bb, 0, 0, 0, 0, src_w, src_h)

    if src_w == target_w and src_h == target_h then
        return cp_bb  -- already the right size; the copy above IS the result
    end

    if not _ensureRenderImage() then pcall(cp_bb.free, cp_bb); return raw_bb end
    local ok_sc, stretched_bb = pcall(_RenderImage.scaleBlitBuffer, _RenderImage, cp_bb, target_w, target_h)
    if not (ok_sc and stretched_bb) then
        pcall(cp_bb.free, cp_bb)
        return raw_bb
    end
    if stretched_bb ~= cp_bb then pcall(cp_bb.free, cp_bb) end
    return stretched_bb
end

-- Stretches `bb` to exactly w x h, aspect not preserved, for consumers that
-- reshape a cover themselves. Returns a new buffer owned by the caller, or
-- `bb` itself when it could not be scaled; callers free the result only when
-- it differs from `bb`.
M.stretchBBToSize = _stretchBBToSize

-- Decodes the cover bitmap held by the book info store. The decode is
-- comparatively expensive, so callers first validate through metadata-only
-- lookups and call this only when no local cache entry can serve the request.
local function _loadCoverBB(bim, filepath)
    local ok, bookinfo = pcall(bim.getBookInfo, bim, filepath, true)
    return ok and bookinfo and bookinfo.cover_bb or nil
end

local function _noCover(filepath)
    M._cover_extract_pending[filepath] = nil
    _markNoCover(filepath)
    return nil
end

-- Returns the book's metadata-only info (no cover decode), or nil after
-- queueing an extraction when the info is missing or the lookup failed.
local function _getCoverInfo(bim, filepath, w, h)
    local ok, bookinfo = pcall(bim.getBookInfo, bim, filepath, false)
    if ok and bookinfo and bookinfo.cover_fetched then return bookinfo end
    _enqueueCoverExtract(filepath, w, h)
    M.cover_extraction_pending = true
    return nil
end

-- True when the record holds a cover that may be shown: the book has one and
-- the user has not chosen to ignore it.
local function _hasShowableCover(bookinfo)
    return bookinfo.has_cover and not bookinfo.ignore_cover
end

function M.getStretchedCoverBB(filepath, w, h)
    if M.isCoverMissing(filepath) then return nil end

    -- Reject non-regular-file paths before the extractor (can segfault).
    if _lfsMode(filepath) ~= "file" then return _noCover(filepath) end

    local bim = M.getBookInfoManager()
    if not bim then return nil end
    local bookinfo = _getCoverInfo(bim, filepath, w, h)
    if not bookinfo then return nil end
    if not _hasShowableCover(bookinfo) then return _noCover(filepath) end

    -- Undersized book info thumbnail: serve a stretched placeholder and
    -- re-extract larger. Local caches are dropped so the upgraded bitmap can
    -- replace a same-size upscale (prefer-larger is pixel-count only).
    if _coverTooSmall(bim, bookinfo, w, h) then
        local placeholder = SUICoverCache:get(filepath)
        _dropLocalCoverCaches(filepath)
        _enqueueCoverExtract(filepath, w, h)
        M.cover_extraction_pending = true
        if placeholder and placeholder:getWidth() >= w
                and placeholder:getHeight() >= h then
            return placeholder
        end
        local raw_bb = _loadCoverBB(bim, filepath)
        return raw_bb and _stretchBBToSize(raw_bb, w, h) or nil
    end

    M._cover_extract_pending[filepath] = nil
    local cached = SUICoverCache:get(filepath)
    if cached and cached:getWidth() >= w and cached:getHeight() >= h then
        return cached
    end
    local raw_bb = _loadCoverBB(bim, filepath)
    if not raw_bb then return _noCover(filepath) end
    return SUICoverCache:put(filepath, _stretchBBToSize(raw_bb, w, h))
end

-- Revision of the stretched cover cached for `filepath`: stable while the
-- cover is only enlarged, different once another cover replaces it.
function M.getCoverRevision(filepath)
    return SUICoverCache:revision(filepath)
end

function M.getCroppedCoverBB(filepath, w, h, align)
    if M.isCoverMissing(filepath) then return nil end

    if _lfsMode(filepath) ~= "file" then return _noCover(filepath) end

    local bim = M.getBookInfoManager()
    if not bim then return nil end
    local bookinfo = _getCoverInfo(bim, filepath, w, h)
    if not bookinfo then return nil end
    if not _hasShowableCover(bookinfo) then return _noCover(filepath) end

    if _coverTooSmall(bim, bookinfo, w, h) then
        _dropLocalCoverCaches(filepath)
        _enqueueCoverExtract(filepath, w, h)
        M.cover_extraction_pending = true
        -- Crop placeholder from the small source (no ref cache).
        local raw_bb = _loadCoverBB(bim, filepath)
        return raw_bb and _scaleBBToSlot(raw_bb, w, h, align) or nil
    end

    M._cover_extract_pending[filepath] = nil
    local slot_key = _cropSlotKey(w, h, align)
    local cropped = _cropGet(filepath, slot_key)
    if cropped then return cropped end

    -- Shared uncropped ref; each slot shape is cropped from it once.
    local ref_bb = _ref_cache:get(filepath)
    if not ref_bb then
        local raw_bb = _loadCoverBB(bim, filepath)
        if not raw_bb then return _noCover(filepath) end
        ref_bb = _getRefCoverBB(filepath, raw_bb)
    end
    cropped = _scaleBBToSlot(ref_bb, w, h, align)
    -- _scaleBBToSlot hands back its source when it cannot scale; that buffer
    -- belongs to the reference cache and must not be cached here.
    if cropped and cropped ~= ref_bb then _cropPut(filepath, slot_key, cropped) end
    return cropped
end

function M.clearCoverCache()
    -- Every cover cache drops its references and reports the released bytes
    -- to infra/sui_memory.lua; widgets may still hold some of these buffers,
    -- so none is freed explicitly.
    SUICoverCache:clear()
    _crop_cache:clear()
    _ref_cache:clear()
    _no_cover:clear()
    _RenderImage = nil
end

function M.flushCoverQueue()
    local queue = M._cover_extract_queue
    if not queue or #queue == 0 then return end
    M._cover_extract_queue = {}
    local bim = M.getBookInfoManager()
    if not bim then
        for _, fp in ipairs(queue) do M._cover_extract_pending[fp] = nil; M._cover_extract_specs[fp] = nil end
        return
    end
    local files = {}
    for _, fp in ipairs(queue) do
        local specs = M._cover_extract_specs[fp]
        M._cover_extract_specs[fp] = nil
        if _lfsMode(fp) ~= "file" then
            M._cover_extract_pending[fp] = nil
        else
            -- Skip files that already have a usable cached cover: avoids
            -- re-queuing (and wiping) complete rows when only one new file
            -- needs extraction. extractInBackground applies the same filter.
            local skip = false
            local ok_bi, bi = pcall(bim.getBookInfo, bim, fp, false)
            if ok_bi and bi and bi.cover_fetched then
                local invalid = bi.has_cover and specs
                    and type(bim.isCachedCoverInvalid) == "function"
                    and bim.isCachedCoverInvalid(bi, specs)
                if not invalid then
                    skip = true
                    M._cover_extract_pending[fp] = nil
                end
            end
            if not skip then
                files[#files + 1] = { filepath = fp, cover_specs = specs }
            end
        end
    end
    if #files == 0 then return end
    local ok = pcall(bim.extractInBackground, bim, files)
    if not ok then
        for _, entry in ipairs(files) do
            M._cover_extract_pending[entry.filepath] = nil
        end
    end
end

-- ===========================================================================
-- 7. System & Device Helpers
-- ===========================================================================

-- Topbar config cache
local _topbar_cfg_menu_cache = nil
function M.getTopbarConfigCached()
    if not _topbar_cfg_menu_cache then _topbar_cfg_menu_cache = M.getTopbarConfig() end
    return _topbar_cfg_menu_cache
end
function M.invalidateTopbarConfigCache() _topbar_cfg_menu_cache = nil end

-- Stats Database
local _SQ3, _lfs_mod, _indexes_created = nil, nil, false
-- Blocks openStatsDB while a Statistics cloud sync is running.
-- Set by ScreenEngine.prepareForStatsSync; cleared by finishStatsSync.
local _stats_sync_guard = false

function M.getStatsDbPath() return DataStorage:getSettingsDir() .. "/statistics.sqlite3" end

-- Resolves book.md5 → book.id. ORDER BY last_open DESC picks the most
-- recently active row when the same file has more than one entry.
-- Embed via string.format; do not execute as-is.
M.BOOK_ID_BY_MD5_SQL = "SELECT id FROM book WHERE md5 = '%s' ORDER BY last_open DESC LIMIT 1"

local function _ensureSqlite()
    if not _SQ3 then
        local ok, s = pcall(require, "lua-ljsqlite3/init")
        if not ok or not s then return false end
        _SQ3 = s
    end
    if not _lfs_mod then
        local ok, l = pcall(require, "libs/libkoreader-lfs")
        if not ok or not l then return false end
        _lfs_mod = l
    end
    return true
end

-- Merges the WAL into the main DB file so a plain copy/upload of
-- statistics.sqlite3 includes every committed row. Uses a private handle
-- that is not subject to _stats_sync_guard.
function M.checkpointStatsDB()
    if not _ensureSqlite() then return end
    local db_path = M.getStatsDbPath()
    if not _lfs_mod.attributes(db_path, "mode") then return end
    local ok, conn = pcall(_SQ3.open, db_path)
    if not (ok and conn) then return end
    pcall(function()
        conn:exec("PRAGMA busy_timeout = 3000;")
        conn:exec("PRAGMA wal_checkpoint(TRUNCATE);")
        conn:close()
    end)
end

-- Cheap change token for the statistics database: size and mtime of the main
-- file and its WAL. Returns nil when the database cannot be inspected or was
-- written within the last two seconds — mtime has one-second resolution, so
-- an unchanged token that fresh could still hide a later write.
function M.getStatsDbStamp()
    if not _ensureSqlite() then return nil end
    local path = M.getStatsDbPath()
    local main = _lfs_mod.attributes(path)
    if not main then return nil end
    local wal      = _lfs_mod.attributes(path .. "-wal")
    local newest   = math.max(main.modification, wal and wal.modification or 0)
    if os.time() - newest < 2 then return nil end
    return string.format("%d:%d|%d:%d",
        main.size, main.modification,
        wal and wal.size or 0, wal and wal.modification or 0)
end

function M.beginStatsSyncGuard()
    _stats_sync_guard = true
end

function M.endStatsSyncGuard()
    _stats_sync_guard = false
end

function M.isStatsSyncGuarded()
    return _stats_sync_guard
end

-- Opens statistics.sqlite3 for read queries. Returns nil when a cloud sync
-- is in progress or the DB is unavailable. Callers that keep the handle
-- open must release it before any Statistics sync
-- (ScreenEngine.prepareForStatsSync).
function M.openStatsDB()
    if _stats_sync_guard then return nil end
    if not _ensureSqlite() then return nil end
    local db_path = M.getStatsDbPath()
    if not _lfs_mod.attributes(db_path, "mode") then return nil end
    local ok, conn = pcall(_SQ3.open, db_path)
    if not (ok and conn) then return nil end
    -- Retry briefly when the Statistics plugin is mid-write.
    pcall(function() conn:exec("PRAGMA busy_timeout = 3000;") end)
    -- Per-book lookups resolve book.id from md5, which the reading-stats schema
    -- does not index. page_stat is a view (not indexable); its base table
    -- page_stat_data already carries indexes on (id_book, ...) and start_time.
    if not _indexes_created then
        _indexes_created = pcall(function()
            conn:exec("CREATE INDEX IF NOT EXISTS idx_simpleui_book_md5 ON book(md5);")
        end)
    end
    return conn
end

function M.isFatalDbError(err)
    if type(err) ~= "string" then return false end
    return err:find("ljsqlite3%[corrupt%]", 1, false) or err:find("ljsqlite3%[notadb%]", 1, false) or err:find("ljsqlite3%[ioerr%]", 1, false)
end

-- Collections
local _ReadCollection
function M.getReadCollection()
    if not _ReadCollection then
        local ok, rc = pcall(require, "readcollection")
        if ok then _ReadCollection = rc end
    end
    return _ReadCollection
end
function M.getNonFavoritesCollections()
    local rc = M.getReadCollection()
    if not rc then return {} end
    -- NOTE: deliberately not calling rc:_read() here. That method is a
    -- one-shot, destructive reload (it wipes and rebuilds rc.coll /
    -- rc.coll_settings from disk) that KOReader itself only ever calls once,
    -- at module load. Calling it again from SimpleUI can discard in-memory
    -- changes the native Collections UI hasn't flushed to disk yet (e.g. a
    -- collection just created but not yet saved), causing it to vanish and
    -- crash when opened. The require()'d `rc` singleton is already kept live
    -- in-process by every mutation (addItem, addCollection, etc.), so no
    -- reload is needed here.
    local fav = rc.default_collection_name or "favorites"
    local names = {}
    local seen = {}
    local function addColls(source)
        if not source then return end
        for name in pairs(source) do
            if name ~= fav and not seen[name] then
                names[#names + 1] = name
                seen[name] = true
            end
        end
    end
    addColls(rc.coll)
    addColls(rc.coll_folders)
    table.sort(names, function(a, b) return a:lower() < b:lower() end)
    return names
end
function M.isFavoritesWidget(w)
    if not w or w.name ~= "collections" then return false end
    local rc = M.getReadCollection()
    return rc and w.path == rc.default_collection_name or false
end

-- Navpager
function M.isNavpagerEnabled() return SUISettings:isTrue("simpleui_bar_navpager_enabled") end

function M.isDotPagerEnabled() return SUISettings:nilOrTrue("simpleui_bar_dotpager_always") end
function M.effectiveMaxTabs() return M.isNavpagerEnabled() and M.MAX_TABS_NAVPAGER or M.MAX_TABS end

local function _stateFromMenu(menu)
    if not menu then return nil end
    local page, page_num = menu.page, menu.page_num
    if not (page and page_num) then return nil end
    return page > 1, page < page_num
end
function M.getNavpagerState()
    local UI = package.loaded["infra/sui_core"]
    if not UI then return false, false end
    local stack = UI.getWindowStack()
    -- Check for a SUIWindow on top of the stack first.
    -- SUIWindow._wrapper does NOT set covers_fullscreen (doing so would prevent
    -- UIManager from repainting the FM/homescreen navbar below it, breaking
    -- arrow color updates).  We detect it via the _sui_window_instance marker
    -- before entering the covers_fullscreen loop.
    for i = #stack, 1, -1 do
        local w = stack[i] and stack[i].widget
        if w and w._sui_window_instance then
            local inst  = w._sui_window_instance
            local cur   = inst._current_page or 1
            local total = inst._total_pages  or 1
            return cur > 1, cur < total
        end
        -- Stop scanning once we hit a fullscreen widget below (the SUIWindow,
        -- if present, is always above it).
        if w and w.covers_fullscreen then break end
    end
    for i = #stack, 1, -1 do
        local w = stack[i] and stack[i].widget
        if w and w.covers_fullscreen then
            local prev, nxt = _stateFromMenu(w)
            if prev ~= nil then return prev, nxt end
            if w.file_chooser then
                local prev2, nxt2 = _stateFromMenu(w.file_chooser)
                if prev2 ~= nil then return prev2, nxt2 end
            end
            -- Generic across any screen (built-in Homescreen or a Custom
            -- Screen) via w._id/ScreenEngine.alive, so a Custom Screen
            -- on top of the stack does not fall through to "false, false"
            -- below, which would permanently disable its navpager arrows
            -- even when it has more than one page.
            local SE = package.loaded["engines/sui_screen_engine"]
            if SE and w._id and SE.alive(w._id) == w then
                local cur, total = w._current_page or 1, w._total_pages or 1
                return cur > 1, cur < total
            end
            return false, false
        end
    end
    return false, false
end

-- ===========================================================================
-- 8. Lifecycle & Migrations
-- ===========================================================================

function M.migrateOldCustomSlots()
    if SUISettings:get("simpleui_qa_migrated_v1") then return end
    local id_map, qa_list, qa_set = {}, M.getCustomQAList(), {}
    for _, id in ipairs(qa_list) do qa_set[id] = true end
    for slot = 1, 4 do
        local old_id, cfg = "custom_" .. slot, SUISettings:get("simpleui_custom_" .. slot)
        if type(cfg) == "table" and (cfg.path or cfg.collection) then
            local new_id = M.nextCustomQAId()
            M.saveCustomQAConfig(new_id, cfg.label or (_("Custom") .. " " .. slot), cfg.path, cfg.collection)
            if not qa_set[new_id] then qa_list[#qa_list + 1] = new_id; qa_set[new_id] = true end
            id_map[old_id] = new_id
        end
    end
    M.saveCustomQAList(qa_list)
    local tabs = SUISettings:get("simpleui_bar_tabs")
    if type(tabs) == "table" then
        local new_tabs, changed = {}, false
        for _, id in ipairs(tabs) do
            if id_map[id] then new_tabs[#new_tabs + 1] = id_map[id]; changed = true
            elseif id:match("^custom_%d+$") and not id:match("^custom_qa_") then changed = true
            else new_tabs[#new_tabs + 1] = id end
        end
        if changed then SUISettings:set("simpleui_bar_tabs", new_tabs) end
    end
    for _, pfx in ipairs({"simpleui_hs_qa_"}) do
        for slot = 1, 3 do
            local key, dqa = pfx .. slot .. "_items", SUISettings:get(pfx .. slot .. "_items")
            if type(dqa) == "table" then
                local changed, new_dqa = false, {}
                for _, id in ipairs(dqa) do
                    if id_map[id] then new_dqa[#new_dqa + 1] = id_map[id]; changed = true
                    elseif not id:match("^custom_%d+$") or id:match("^custom_qa_") then new_dqa[#new_dqa + 1] = id
                    else changed = true end
                end
                if changed then SUISettings:set(key, new_dqa) end
            end
        end
    end
    SUISettings:set("simpleui_qa_migrated_v1", true)
    local legacy_enabled = SUISettings:get("simpleui_bar_enabled")
    if legacy_enabled ~= nil and SUISettings:get("simpleui_enabled") == nil then
        SUISettings:set("simpleui_enabled", legacy_enabled)
    end
end

-- First-run defaults. Idempotent: each setting is only written when absent,
-- so user customisations made after first run are never overwritten.
-- No version flags needed — the nil-check on each key is the guard.
function M.applyFirstRunDefaults()
    local function def(k, v)
        if SUISettings:get(k) == nil then SUISettings:set(k, v) end
    end

    -- Book-close destination. Existing installs keep their current behaviour:
    -- the legacy "return to book folder" toggle wins, otherwise the Home
    -- Screen was only shown on close when it was also the launch screen.
    if SUISettings:get(KEY_CLOSE_TARGET) == nil then
        local target = M.BOOK_CLOSE_TARGET.HOMESCREEN
        if SUISettings:isTrue("simpleui_hs_return_to_book_folder") then
            target = M.BOOK_CLOSE_TARGET.BOOK_FOLDER
        elseif SUISettings:get("simpleui_onboarding_done") and not M.isStartWithHomescreen() then
            target = M.BOOK_CLOSE_TARGET.LIBRARY
        end
        SUISettings:set(KEY_CLOSE_TARGET, target)
    end

    -- UI font: installs that never picked a font start with the bundled family.
    if SUISettings:get(SUIFonts.KEY_ENABLED) == nil then
        SUISettings:set(SUIFonts.KEY_ENABLED, true)
        SUISettings:set(SUIFonts.KEY_NAME, SUIFonts.FAMILY)
    end

    -- Navbar
    def("simpleui_bar_enabled",  true)
    def("simpleui_topbar_enabled", true)
    def("simpleui_bar_mode",     "both")
    def("simpleui_bar_tabs",     { "home", "sui_settings", "homescreen", "history", "power" })
    if SUISettings:get("simpleui_topbar_config") == nil then
        M.saveTopbarConfig({ side = { clock = "left", battery = "right", wifi = "right" }, order_left = { "clock" }, order_right = { "wifi", "battery" } })
    end

    -- Home key → Homescreen (was PocketBook-only simpleui_pb_home_opens_hs).
    -- Migrate once when the new key is absent; leave the old key in place so
    -- older plugin versions reading the same settings file still work.
    if SUISettings:get("simpleui_home_key_opens_hs") == nil
            and SUISettings:get("simpleui_pb_home_opens_hs") ~= nil then
        SUISettings:set("simpleui_home_key_opens_hs",
            SUISettings:isTrue("simpleui_pb_home_opens_hs"))
    end
    def("simpleui_home_key_opens_hs", true)

    -- Homescreen modules (default preset)
    local PFX = "simpleui_hs_"
    def(PFX .. "quote_enabled",           false)
    def(PFX .. "currently_enabled",       true)
    def(PFX .. "recent_enabled",          true)
    def(PFX .. "clock_enabled",           false)
    def(PFX .. "clock_date",              false)
    def(PFX .. "clock_battery",           false)
    def(PFX .. "coverdeck_enabled",       false)
    def(PFX .. "new_books_enabled",       false)
    def(PFX .. "tbr_enabled",             false)
    def(PFX .. "collections_enabled",     false)
    def(PFX .. "reading_goals_enabled",   false)
    def(PFX .. "reading_stats_enabled",   false)
    def(PFX .. "action_list_enabled",     false)
    def(PFX .. "module_order",            { "quote", "currently", "recent", "clock", "coverdeck", "new_books", "tbr", "collections", "reading_goals", "reading_stats", "quick_actions_row_000001", "quick_actions_row_000002", "quick_actions_row_000003", "action_list" })

    -- NOTE on the def()/nilOrTrue() contract: every boolean setting read via
    -- SUISettings:nilOrTrue() treats an *unset* key as true. That inline
    -- fallback exists only as a defensive backstop (e.g. a key added to a
    -- module after a user's install, or a settings snapshot saved before the
    -- key existed) — it must never be the sole source of truth for a shipped
    -- default. Every nilOrTrue()-backed key must have a matching def() entry
    -- below, written once on first run, so the real default is explicit,
    -- greppable, and independent of nilOrTrue's true-leaning fallback. When
    -- adding a new show/hide toggle to any module, add its def() here too.
    def(PFX .. "currently_show_title",         true)
    def(PFX .. "currently_show_author",        true)
    def(PFX .. "currently_show_progress",      true)
    def(PFX .. "currently_show_stats",         true)
    def(PFX .. "currently_show_percent",       false)
    def(PFX .. "currently_show_book_days",     true)
    def(PFX .. "currently_show_book_time",     true)
    def(PFX .. "currently_show_book_remaining", true)
    def(PFX .. "currently_show_description",   true)
    def(PFX .. "currently_bar_style",           "with_pct")
    def(PFX .. "currently_stats_style",         "compact")
    def(PFX .. "currently_stats_icon",          true)
    -- Module labels: classic by default (Style ▸ Module Labels).
    def(PFX .. "section_label_caps",            false)
    def(PFX .. "coverdeck_show_title",          true)
    def(PFX .. "coverdeck_show_author",         false)
    def(PFX .. "coverdeck_show_progress",       true)
    def(PFX .. "coverdeck_show_percent",        true)
    def(PFX .. "coverdeck_show_book_days",      false)
    def(PFX .. "coverdeck_show_book_time",      false)
    def(PFX .. "coverdeck_show_book_remaining", false)
    def(PFX .. "coverdeck_show_stats",          true)
    def(PFX .. "recent_show_finished",          true)

    -- Updater
    def("simpleui_updater_auto_check",          true)

    -- Quick Actions Row instances (three stable ids that won't clash with
    -- runtime-generated ones, which use os.time() as suffix).
    if SUISettings:get("simpleui_qa_row_instances") == nil then
        local QA_INSTANCES = { "quick_actions_row_000001", "quick_actions_row_000002", "quick_actions_row_000003" }
        SUISettings:set("simpleui_qa_row_instances", QA_INSTANCES)
        for _, iid in ipairs(QA_INSTANCES) do
            def(PFX .. iid .. "_enabled", false)
        end
    end

    -- Reading Goals: only the annual goal shown by default.
    def("simpleui_reading_goals_show_annual",  true)
    def("simpleui_reading_goals_show_monthly", false)
    def("simpleui_reading_goals_show_daily",   false)

    -- Folder covers / browse meta
    def("simpleui_fc_enabled",          true)
    def("simpleui_style_folder_type",   "auto")
    def("simpleui_fc_cover_mode",       "2_3")
    def("simpleui_fc_subfolder_cover",  true)
    def("simpleui_fc_recursive_cover",  true)
    def("simpleui_browsemeta_enabled",  true)
    def("simpleui_browsemeta_show_empty", false)

    -- Titlebar: search visible, browse visible left of menu
    def("simpleui_tb_item_fm_search", true)
    def("simpleui_tb_item_fm_browse", true)
    def("simpleui_tb_search_action",  "file")
    if SUISettings:get("simpleui_tb_fm_cfg") == nil then
        SUISettings:set("simpleui_tb_fm_cfg", {
            side        = { fm_menu = "right", fm_back = "left", fm_search = "left", fm_browse = "right" },
            order_left  = { "fm_back", "fm_search" },
            order_right = { "fm_browse", "fm_menu" },
        })
    end

    -- Quick Settings bar
    def("simpleui_qs_bar_enabled",          true)
    def("simpleui_qs_bar_frontlight",       false)
    def("simpleui_qs_bar_warmth",           false)
    def("simpleui_qs_bar_shape",            "round")
    def("simpleui_qs_bar_settings_on_hold", true)
    def("simpleui_qs_bar_open_reader",      true)
    def("simpleui_qs_bar_open_fm",          true)
    def("simpleui_qs_bar_reader_layout",    "book")
    def("simpleui_qs_bar_slider_style",     "bar")
    def("simpleui_qs_bar_slots",            { "wifi_toggle", "bookmark_browser", "frontlight", "night_mode", "power", "sui_settings" })

    -- Each write above flushes itself; this persists earlier no-flush writes.
    SUISettings:flushPending()
end

-- Library defaults for a fresh install, applied once: mosaic with covers,
-- 3 columns × 2 rows in portrait, and title and author under each cover.
-- The display mode and grid live in the cover browser's own store, so they are
-- written there and then applied to the file manager that is already built.
function M.applyFirstRunLibraryDefaults()
    if SUISettings:get("simpleui_library_defaults_applied") ~= nil then return end
    SUISettings:set("simpleui_library_defaults_applied", true)
    SUISettings:set("simpleui_fc_captions_show",    true)
    SUISettings:set("simpleui_fc_captions_content", "title_author")
    SUISettings:flush()

    local bim = M.getBookInfoManager()
    if not bim then return end
    local COLS, ROWS, MODE = 3, 2, "mosaic_image"
    bim:saveSetting("filemanager_display_mode", MODE)
    bim:saveSetting("nb_cols_portrait", COLS)
    bim:saveSetting("nb_rows_portrait", ROWS)

    require("ui/uimanager"):scheduleIn(0, function()
        local FileChooser = require("ui/widget/filechooser")
        FileChooser.nb_cols_portrait, FileChooser.nb_rows_portrait = COLS, ROWS
        local FM = package.loaded["apps/filemanager/filemanager"]
        local fm = FM and FM.instance
        if not fm then return end
        if fm.file_chooser then
            fm.file_chooser.nb_cols_portrait, fm.file_chooser.nb_rows_portrait = COLS, ROWS
        end
        if fm.coverbrowser then fm.coverbrowser:setupFileManagerDisplayMode(MODE) end
    end)
end

return M
