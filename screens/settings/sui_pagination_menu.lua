-- sui_pagination_menu.lua — Simple UI
-- Settings > Bars > Pagination Bar.

local BarSurface  = require("screens/settings/sui_bar_surface_menu")
local Config      = require("infra/sui_config")
local Dialogs     = require("features/dialogs/sui_dialogs")
local Refresh     = require("screens/settings/sui_settings_refresh")
local SUISettings = require("infra/sui_store")
local _           = require("infra/sui_i18n").translate

local Menu = {}

function Menu.items(plugin, ctx_menu)
    -- ── helpers ──────────────────────────────────────────────────────────
    -- "Geral" state is encoded in two existing keys:
    --   Predefinido : pagination_visible=true,  navpager=false
    --   Navpager    : navpager=true             (pagination_visible ignored)
    --   Oculto      : pagination_visible=false, navpager=false
    local function getGeral()
        if SUISettings:isTrue("simpleui_bar_navpager_enabled") then
            return "navpager"
        elseif SUISettings:nilOrTrue("simpleui_bar_pagination_visible") then
            return "predefinido"
        else
            return "oculto"
        end
    end

    local function setGeral(mode)
        if mode == "navpager" then
            SUISettings:saveSetting("simpleui_bar_navpager_enabled", true)
            SUISettings:saveSetting("simpleui_bar_pagination_visible", false)
            -- Navpager requires dot pager on homescreen (koreader style not allowed).
            if not SUISettings:nilOrTrue("simpleui_bar_dotpager_always") then
                SUISettings:saveSetting("simpleui_bar_dotpager_always", true)
            end
            -- Trim tabs to navpager limit if needed.
            local tabs = Config.loadTabConfig()
            if #tabs > Config.MAX_TABS_NAVPAGER then
                while #tabs > Config.MAX_TABS_NAVPAGER do
                    table.remove(tabs, #tabs)
                end
                Config.saveTabConfig(tabs)
            end
        elseif mode == "predefinido" then
            SUISettings:saveSetting("simpleui_bar_navpager_enabled", false)
            SUISettings:saveSetting("simpleui_bar_pagination_visible", true)
        else -- "oculto"
            SUISettings:saveSetting("simpleui_bar_navpager_enabled", false)
            SUISettings:saveSetting("simpleui_bar_pagination_visible", false)
        end
    end

    -- ── menu ─────────────────────────────────────────────────────────────
    local items = {
            -- ── Subfolder: General ────────────────────────────────────────────
        {
            text           = _("Mode"),
            sub_item_table = {
                {
                    text         = _("Default"),
                    radio        = true,
                    checked_func = function() return getGeral() == "predefinido" end,
                    callback     = function()
                        if getGeral() == "predefinido" then return end
                        setGeral("predefinido")
                        Dialogs.askRestart{ text = _("Pagination bar set to Default.\n\nRestart now?") }
                    end,
                },
                {
                    text         = _("Navpager"),
                    radio        = true,
                    checked_func = function() return getGeral() == "navpager" end,
                    callback     = function()
                        if getGeral() == "navpager" then return end
                        setGeral("navpager")
                        Dialogs.askRestart{ text = _("Navpager enabled.\n\nRestart now?") }
                    end,
                },
                {
                    text         = _("Hidden"),
                    radio        = true,
                    checked_func = function() return getGeral() == "oculto" end,
                    callback     = function()
                        if getGeral() == "oculto" then return end
                        setGeral("oculto")
                        Dialogs.askRestart{ text = _("Pagination bar hidden.\n\nRestart now?") }
                    end,
                },
            },
        },
            -- ── Subfolder: Home Screen ────────────────────────────────────────
        {
            text           = _("Home Screen Style"),
            sub_item_table = {
                {
                    text         = _("Dot Pager"),
                    radio        = true,
                    checked_func = function()
                        -- Dot Pager is always forced when Navpager is active.
                        return not SUISettings:isTrue("simpleui_hs_pagination_hidden")
                            and (SUISettings:nilOrTrue("simpleui_bar_dotpager_always")
                                or getGeral() == "navpager")
                    end,
                    callback     = function()
                        SUISettings:saveSetting("simpleui_hs_pagination_hidden", false)
                        if not SUISettings:nilOrTrue("simpleui_bar_dotpager_always") then
                            SUISettings:saveSetting("simpleui_bar_dotpager_always", true)
                        end
                        plugin:_scheduleRebuild()
                        local ok_se, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                        if ok_se and ScreenEngine then ScreenEngine.refresh(true) end
                    end,
                    keep_menu_open = true,
                },
                {
                    text         = _("KOReader"),
                    radio        = true,
                    -- Not selectable when Navpager is active.
                    enabled_func = function() return getGeral() ~= "navpager" end,
                    checked_func = function()
                        return not SUISettings:isTrue("simpleui_hs_pagination_hidden")
                            and not SUISettings:nilOrTrue("simpleui_bar_dotpager_always")
                            and getGeral() ~= "navpager"
                    end,
                    callback     = function()
                        SUISettings:saveSetting("simpleui_hs_pagination_hidden", false)
                        if SUISettings:nilOrTrue("simpleui_bar_dotpager_always") then
                            SUISettings:saveSetting("simpleui_bar_dotpager_always", false)
                        end
                        plugin:_scheduleRebuild()
                        local ok_se, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                        if ok_se and ScreenEngine then ScreenEngine.refresh(true) end
                    end,
                    keep_menu_open = true,
                },
                {
                    text         = _("Hidden"),
                    radio        = true,
                    -- Not selectable when Navpager is active (navpager needs dot pager).
                    enabled_func = function() return getGeral() ~= "navpager" end,
                    checked_func = function()
                        return SUISettings:isTrue("simpleui_hs_pagination_hidden")
                            and getGeral() ~= "navpager"
                    end,
                    callback     = function()
                        if SUISettings:isTrue("simpleui_hs_pagination_hidden") then return end
                        SUISettings:saveSetting("simpleui_hs_pagination_hidden", true)
                        local ok_se, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                        if ok_se and ScreenEngine then ScreenEngine.refresh(true) end
                    end,
                    keep_menu_open = true,
                },
            },
        },
            -- ── Subfolder: Size (only when general is not hidden) ─────────────
        {
            text           = _("Bar Size"),
            enabled_func   = function() return getGeral() ~= "oculto" end,
            sub_item_table = {
                {
                    text           = _("Extra Small"),
                    radio          = true,
                    enabled_func   = function() return getGeral() ~= "oculto" end,
                    checked_func   = function()
                        return (SUISettings:readSetting("simpleui_bar_pagination_size") or "s") == "xs"
                    end,
                    callback       = function()
                        SUISettings:saveSetting("simpleui_bar_pagination_size", "xs")
                        Dialogs.askRestart{ text = _("Pagination bar size will change after restart.\n\nRestart now?") }
                    end,
                },
                {
                    text           = _("Small"),
                    radio          = true,
                    enabled_func   = function() return getGeral() ~= "oculto" end,
                    checked_func   = function()
                        return (SUISettings:readSetting("simpleui_bar_pagination_size") or "s") == "s"
                    end,
                    callback       = function()
                        SUISettings:saveSetting("simpleui_bar_pagination_size", "s")
                        Dialogs.askRestart{ text = _("Pagination bar size will change after restart.\n\nRestart now?") }
                    end,
                },
                {
                    text           = _("Default"),
                    radio          = true,
                    enabled_func   = function() return getGeral() ~= "oculto" end,
                    checked_func   = function()
                        return (SUISettings:readSetting("simpleui_bar_pagination_size") or "s") == "m"
                    end,
                    callback       = function()
                        SUISettings:saveSetting("simpleui_bar_pagination_size", "m")
                        Dialogs.askRestart{ text = _("Pagination bar size will change after restart.\n\nRestart now?") }
                    end,
                },
            },
        },
    }

    -- ── Number of pages in the title bar ─────────────────────────────────
    -- The classic style shows the page count in the title bar subtitle;
    -- the tabs style at the right end of its bar.
    local Titlebar = require("screens/sui_titlebar")
    if Titlebar.getStyle() == Titlebar.STYLE_CLASSIC then
        items[#items + 1] = {
            text         = _("Show Page Count in Title Bar"),
            checked_func = function()
                return SUISettings:isTrue("simpleui_bar_pagination_show_subtitle")
            end,
            callback     = function()
                local on = SUISettings:isTrue("simpleui_bar_pagination_show_subtitle")
                SUISettings:saveSetting("simpleui_bar_pagination_show_subtitle", not on)
                plugin:_scheduleRebuild()
            end,
            keep_menu_open = true,
        }
    else
        local page_id = Titlebar.PAGE_ID
        items[#items + 1] = {
            text         = _("Show Page Count in Title Bar"),
            checked_func = function() return Titlebar.isItemVisible(page_id) end,
            callback     = function()
                Titlebar.setItemVisible(page_id, not Titlebar.isItemVisible(page_id))
                Refresh.titleBars()
            end,
            keep_menu_open = true,
        }
    end

    items[#items + 1] = BarSurface.surfaceMenu(plugin, ctx_menu, "pagination")

    return items
end

return Menu
