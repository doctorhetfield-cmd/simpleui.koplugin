-- sui_navbar_menu.lua — Simple UI
-- Settings > Bars > Navigation Bar.

local Arrange     = require("features/sui_arrange")
local BarSurface  = require("screens/settings/sui_bar_surface_menu")
local Bottombar   = require("screens/sui_bottombar")
local Config      = require("infra/sui_config")
local Dialogs     = require("features/dialogs/sui_dialogs")
local QA          = require("features/sui_quickactions")
local SUISettings = require("infra/sui_store")
local UI          = require("infra/sui_core")
local N_          = require("infra/sui_i18n").ngettext
local _           = require("infra/sui_i18n").translate

local Menu = {}

local function modeItem(plugin, label, mode_value)
    return {
        text           = label,
        radio          = true,
        keep_menu_open = true,
        checked_func   = function() return Config.getNavbarMode() == mode_value end,
        callback       = function()
            Config.saveNavbarMode(mode_value)
            plugin:_scheduleRebuild()
        end,
    }
end

local function makeTypeMenu(plugin)
    return {
        modeItem(plugin, _("Icons") .. " + " .. _("Text"), "both"),
        modeItem(plugin, _("Icons only"),                   "icons"),
        modeItem(plugin, _("Text only"),                    "text"),
    }
end

local function getActionLabel(id)
    if not id then return "?" end
    if id:match("^custom_qa_%d+$") then return Config.getCustomQAConfig(id).label end
    if id == "home" then return Config.homeLabel() end
    -- QA.getMenuLabel resolves built-ins AND externally registered actions
    -- (e.g. a Custom Screen's QA).
    return QA.getMenuLabel(id)
end

-- Every action a tab can show on this device.
local function getTabPool()
    local pool = {}
    for _i, id in ipairs(QA.allIds()) do
        if QA.isAvailable(id) then pool[#pool + 1] = { id = id, label = getActionLabel(id) } end
    end
    for _i, qa_id in ipairs(Config.getCustomQAList()) do
        pool[#pool + 1] = { id = qa_id, label = getActionLabel(qa_id) }
    end
    return pool
end

local function makeTabsItem(plugin, ctx_menu)
    return Arrange.makeListItem{
        ctx_menu = ctx_menu,
        title    = _("Tabs"),
        labels = {
            empty   = _("No items selected."),
            full    = function(max)
                return string.format(N_("The maximum of %d tab has been reached. Remove one first.",
                    "The maximum of %d tabs has been reached. Remove one first.", max), max)
            end,
            at_min  = function()
                return Config.isNavpagerEnabled()
                    and _("Minimum 1 tab required in navpager mode.")
                    or  _("Minimum 2 tabs required. Select another tab first.")
            end,
        },
        max    = function() return Config.effectiveMaxTabs() end,
        min    = function() return Config.isNavpagerEnabled() and 1 or 2 end,
        pool   = getTabPool,
        label  = getActionLabel,
        getIds = Config.loadTabConfig,
        setIds = function(ids)
            Config._ensureHomePresent(ids)
            Config.saveTabConfig(ids)
            plugin:_scheduleRebuild()
        end,
    }
end

function Menu.items(plugin, ctx_menu)
    -- Radio entry selecting a bar layout ("full" or "floating").
    local function layoutItem(label, layout)
        return {
            text           = label,
            radio          = true,
            checked_func   = function() return Bottombar.getBarLayout() == layout end,
            keep_menu_open = true,
            callback       = function()
                require("features/sui_wallpaper").setNavbarLayout(layout)
                UI.invalidateDimCache()
                plugin:_scheduleRebuild()
                ctx_menu.refresh()
            end,
        }
    end

    local master = {
        {
            text_func    = function()
                return _("Enable Navigation Bar")
            end,
            checked_func = function() return SUISettings:nilOrTrue("simpleui_bar_enabled") end,
            keep_menu_open = true,
            callback     = function()
                local on = SUISettings:nilOrTrue("simpleui_bar_enabled")
                SUISettings:saveSetting("simpleui_bar_enabled", not on)
                Dialogs.askRestart{ text = string.format(_("Navigation Bar will be %s after restart.\n\nRestart now?"), on and _("disabled") or _("enabled")) }
            end,
            separator = true,
        },
    }
    local items = {
        makeTabsItem(plugin, ctx_menu),
    }
    local size_rows = {
        Config.makeSpinItem{
            text_func    = function() return _("Bar Size") end,
            title        = _("Navigation Bar Size"),
            info         = _("Height of the bottom navigation bar.\n100% is the default size."),
            get          = Config.getBarSizePct,
            value_min    = Config.BAR_SIZE_MIN,
            value_max    = Config.BAR_SIZE_MAX,
            value_step   = Config.BAR_SIZE_STEP,
            default_value= Config.BAR_SIZE_DEF,
            unit         = "%",
            set          = function(value)
                Config.setBarSizePct(value)
                UI.invalidateDimCache()
                plugin:_rewrapAllWidgets()
                -- Navbar size is global chrome, not Homescreen-specific — refresh
                -- whichever screen(s) are actually live (Homescreen or a Custom
                -- Screen), not just the flat built-in-Homescreen instance.
                local ok_se, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                if ok_se and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(true) end
                -- Repaint the settings screen itself so this row's value_func
                -- picks up the new percentage now, not the next time it's opened.
                ctx_menu.refresh()
                Dialogs.askRestart{ text = _("A restart is required to apply the new bar size across all layouts.\n\nRestart now?") }
            end,
        },
        Config.makeScaleItem({
            text_func     = function() return _("Icon Size") end,
            title         = _("Icon Size"),
            info          = _("Size of the tab icons.\n100% is the default size."),
            get           = function() return Config.getIconScalePct() end,
            set           = function(pct) Config.setIconScalePct(pct) end,
            refresh       = function()
                UI.invalidateDimCache(); plugin:_rebuildAllNavbars()
                ctx_menu.refresh()
            end,
        }),
        Config.makeScaleItem({
            text_func     = function() return _("Label Size") end,
            title         = _("Label Size"),
            info          = _("Size of the tab label text.\n100% is the default size."),
            get           = function() return Config.getNavbarLabelScalePct() end,
            set           = function(pct) Config.setNavbarLabelScalePct(pct) end,
            refresh       = function()
                UI.invalidateDimCache(); plugin:_rebuildAllNavbars()
                ctx_menu.refresh()
            end,
        }),
        Config.makeScaleItem({
            text_func     = function() return _("Bottom Margin") end,
            title         = _("Bottom Margin"),
            info          = _("Space below the bottom navigation bar.\n100% is the default spacing."),
            get           = function() return Config.getBottomMarginPct() end,
            set           = function(pct) Config.setBottomMarginPct(pct) end,
            refresh       = function()
                UI.invalidateDimCache(); plugin:_rewrapAllWidgets()
                -- Bottom margin is global chrome, not Homescreen-specific — refresh
                -- whichever screen(s) are actually live (Homescreen or a Custom
                -- Screen), not just the flat built-in-Homescreen instance.
                local ok_se, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                if ok_se and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(true) end
                ctx_menu.refresh()
            end,
            value_min     = Config.BOT_MARGIN_MIN, value_max = Config.BOT_MARGIN_MAX,
            value_step    = Config.BOT_MARGIN_STEP, default_value = Config.BOT_MARGIN_DEF,
        }),
    }
    local appearance_extra = {
        {
            text = _("Tab Style"),
            sub_item_table_func = function() return makeTypeMenu(plugin) end,
        },
        {
            text = _("Layout"),
            sub_item_table = {
                layoutItem(_("Full-width"), "full"),
                layoutItem(_("Floating"),   "floating"),
            },
        },
        Config.makeChromeLabelFontItem({
            bar     = "navbar",
            title   = _("Label Font"),
            _lc     = _,
            refresh = function()
                UI.invalidateDimCache(); plugin:_rebuildAllNavbars()
                ctx_menu.refresh()
            end,
        }),
        BarSurface.surfaceMenu(plugin, ctx_menu, "navbar"),
    }
    local behaviour = {
        {
            text         = _("Settings on Long Tap"),
            checked_func = function()
                return SUISettings:nilOrTrue("simpleui_bar_settings_on_hold")
            end,
            keep_menu_open = true,
            callback = function()
                local on = SUISettings:nilOrTrue("simpleui_bar_settings_on_hold")
                SUISettings:saveSetting("simpleui_bar_settings_on_hold", not on)
            end,
        },
    }
    return Config.buildModuleMenu({
        master     = master,
        items      = items,
        appearance = {
            size  = size_rows,
            extra = appearance_extra,
        },
        behaviour  = behaviour,
    }, ctx_menu)
end

return Menu
