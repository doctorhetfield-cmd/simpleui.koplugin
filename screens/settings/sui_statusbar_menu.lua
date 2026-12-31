-- sui_statusbar_menu.lua — Simple UI
-- Settings > Bars > Status Bar.

local BarSurface  = require("screens/settings/sui_bar_surface_menu")
local Config      = require("infra/sui_config")
local Dialogs     = require("features/dialogs/sui_dialogs")
local SUISettings = require("infra/sui_store")
local Text        = require("infra/sui_text")
local UI          = require("infra/sui_core")
local N_          = require("infra/sui_i18n").ngettext
local _           = require("infra/sui_i18n").translate

local Menu = {}

-- Asks for the top bar custom text; `on_set(text)` runs once it is stored.
local function promptCustomText(on_set)
    Dialogs.prompt{
        title       = _("Custom Text"),
        description = string.format(N_("Text shown in the top bar.\nMaximum %d character.",
                      "Text shown in the top bar.\nMaximum %d characters.", Config.TOPBAR_CUSTOM_TEXT_MAX),
                      Config.TOPBAR_CUSTOM_TEXT_MAX),
        value       = Config.getTopbarCustomText(),
        ok_text     = _("Set"),
        allow_empty = true,
        on_submit   = function(text)
            Config.setTopbarCustomText(text)
            on_set(text)
        end,
    }
end

function Menu.items(plugin, ctx_menu)
    local master = {
        {
            text_func    = function()
                return _("Enable Status Bar")
            end,
            checked_func = function() return SUISettings:nilOrTrue("simpleui_topbar_enabled") end,
            keep_menu_open = true,
            callback     = function()
                local on = SUISettings:nilOrTrue("simpleui_topbar_enabled")
                SUISettings:saveSetting("simpleui_topbar_enabled", not on)
                Dialogs.askRestart{ text = string.format(_("Status Bar will be %s after restart.\n\nRestart now?"), on and _("disabled") or _("enabled")) }
            end,
            separator = true,
        },
    }
    local items = {
        {
            text = _("Items"),
            sui_build = function(ctx)
                local SUIWindow = require("engines/sui_window")
                return SUIWindow.ListRow{
                    title        = _("Items"),
                    subtitle     = function()
                        local cfg = Config.getTopbarConfig()
                        local names = {}
                        for _, key in ipairs(cfg.order_left) do
                            if (cfg.side[key] or "hidden") ~= "hidden" and Config.isTopbarItemKnown(key) then names[#names + 1] = Config.TOPBAR_ITEM_LABEL(key) end
                        end
                        for _, key in ipairs(cfg.order_center) do
                            if (cfg.side[key] or "hidden") == "center" and Config.isTopbarItemKnown(key) then names[#names + 1] = Config.TOPBAR_ITEM_LABEL(key) end
                        end
                        for _, key in ipairs(cfg.order_right) do
                            if (cfg.side[key] or "hidden") == "right" and Config.isTopbarItemKnown(key) then names[#names + 1] = Config.TOPBAR_ITEM_LABEL(key) end
                        end
                        return #names > 0 and table.concat(names, "  ·  ") or _("No items selected.")
                    end,
                    inner_w      = ctx.inner_w,
                    show_chevron = true,
                    on_tap       = function()
                        local cfg        = Config.getTopbarConfig()
                        local SEP_LEFT   = "__sep_left__"
                        local SEP_CENTER = "__sep_center__"
                        local SEP_RIGHT  = "__sep_right__"
                        local sort_items = {}
                        
                        local function add_item(k)
                            local subtitle = nil
                            local on_more = nil
                            if k == "custom_text" then
                                local t = Config.getTopbarCustomText()
                                if t ~= "" then subtitle = t else subtitle = _("Empty") end
                                on_more = function(anchor_dimen)
                                    local SUIWindow2 = require("engines/sui_window")
                                    SUIWindow2.ActionMenu{
                                        anchor = anchor_dimen,
                                        items = {
                                            {
                                                text = _("Edit Custom Text"),
                                                icon = "edit",
                                                on_tap = function()
                                                    promptCustomText(function()
                                                        plugin:_scheduleRebuild()
                                                        ctx.repaint()
                                                    end)
                                                end,
                                            }
                                        }
                                    }
                                end
                            end
                            sort_items[#sort_items + 1] = {
                                text = Config.TOPBAR_ITEM_LABEL(k),
                                orig_item = k,
                                subtitle = subtitle,
                                on_more = on_more,
                            }
                        end
                        
                        sort_items[#sort_items + 1] = { text = Text.upper(_("Left")), orig_item = SEP_LEFT, is_divider = true, pin_top = true }
                        for _, key in ipairs(cfg.order_left) do
                            if (cfg.side[key] or "hidden") ~= "hidden" and Config.isTopbarItemKnown(key) then add_item(key) end
                        end
                        sort_items[#sort_items + 1] = { text = Text.upper(_("Center")), orig_item = SEP_CENTER, is_divider = true }
                        for _, key in ipairs(cfg.order_center) do
                            if (cfg.side[key] or "hidden") == "center" and Config.isTopbarItemKnown(key) then add_item(key) end
                        end
                        sort_items[#sort_items + 1] = { text = Text.upper(_("Right")), orig_item = SEP_RIGHT, is_divider = true }
                        for _, key in ipairs(cfg.order_right) do
                            if (cfg.side[key] or "hidden") == "right" and Config.isTopbarItemKnown(key) then add_item(key) end
                        end
                        
                        ctx.push("arrange", {
                            title = _("Items"),
                            items = sort_items,
                            empty_text = _("No items selected."),
                            on_delete = function(item)
                                cfg.side[item.orig_item] = "hidden"
                            end,
                            on_change = function(items_to_save)
                                local new_left, new_center, new_right = {}, {}, {}
                                local current_side = nil
                                for _, item in ipairs(items_to_save) do
                                    if     item.orig_item == SEP_LEFT   then current_side = "left"
                                    elseif item.orig_item == SEP_CENTER then current_side = "center"
                                    elseif item.orig_item == SEP_RIGHT  then current_side = "right"
                                    elseif current_side == "left"   then new_left[#new_left + 1]     = item.orig_item; cfg.side[item.orig_item] = "left"
                                    elseif current_side == "center" then new_center[#new_center + 1] = item.orig_item; cfg.side[item.orig_item] = "center"
                                    elseif current_side == "right"  then new_right[#new_right + 1]   = item.orig_item; cfg.side[item.orig_item] = "right"
                                    end
                                end
                                -- Hidden items, and those of plugins not registered now, stay at the tail.
                                local function kept(key) return (cfg.side[key] or "hidden") == "hidden" or not Config.isTopbarItemKnown(key) end
                                for _, key in ipairs(cfg.order_left)   do if kept(key) then new_left[#new_left + 1]     = key end end
                                for _, key in ipairs(cfg.order_center) do if kept(key) then new_center[#new_center + 1] = key end end
                                for _, key in ipairs(cfg.order_right)  do if kept(key) then new_right[#new_right + 1]   = key end end
                                cfg.order_left   = new_left
                                cfg.order_center = new_center
                                cfg.order_right  = new_right
                                Config.saveTopbarConfig(cfg)
                                plugin:_scheduleRebuild()
                            end,
                            footer_text = _("Add Item"),
                            footer_enabled = function()
                                local cfg2 = Config.getTopbarConfigCached()
                                for _, k in ipairs(Config.getAvailableTopbarItems()) do
                                    if (cfg2.side[k] or "hidden") == "hidden" then return true end
                                end
                                return false
                            end,
                            footer_action = function(ctx2)
                                local cfg2 = Config.getTopbarConfig()
                                local picker_items = {}
                                for _, k in ipairs(Config.getAvailableTopbarItems()) do
                                    if (cfg2.side[k] or "hidden") == "hidden" then
                                        local _k = k
                                        local _label = Config.TOPBAR_ITEM_LABEL(k)
                                        picker_items[#picker_items + 1] = {
                                            text = _label,
                                            on_tap = function(picker_ctx)
                                                cfg2.side[_k] = "right"
                                                local new_left, new_center = {}, {}
                                                for _, v in ipairs(cfg2.order_left) do if v ~= _k then new_left[#new_left + 1] = v end end
                                                cfg2.order_left = new_left
                                                for _, v in ipairs(cfg2.order_center) do if v ~= _k then new_center[#new_center + 1] = v end end
                                                cfg2.order_center = new_center
                                                local found = false
                                                for _, v in ipairs(cfg2.order_right) do if v == _k then found = true; break end end
                                                if not found then cfg2.order_right[#cfg2.order_right + 1] = _k end
                                                Config.saveTopbarConfig(cfg2)
                                                add_item(_k)
                                                plugin:_scheduleRebuild()
                                                picker_ctx.pop()
                                                ctx2.repaint()
                                            end
                                        }
                                    end
                                end
                                ctx2.push("item_picker", {
                                    title = _("Add Item"),
                                    items = picker_items,
                                })
                            end
                        })
                    end
                }
            end,
        },
    }
    local appearance_extra = {
        Config.makeSpinItem{
            text_func    = function() return _("Size") end,
            title        = _("Status Bar Size"),
            info         = _("Height of the top status bar.\n100% is the default size."),
            get          = Config.getTopbarSizePct,
            value_min    = Config.TOPBAR_SIZE_MIN,
            value_max    = Config.TOPBAR_SIZE_MAX,
            value_step   = Config.TOPBAR_SIZE_STEP,
            default_value= Config.TOPBAR_SIZE_DEF,
            unit         = "%",
            set          = function(value)
                Config.setTopbarSizePct(value)
                UI.invalidateDimCache()
                plugin:_rewrapAllWidgets()
                -- Topbar size is global chrome, not Homescreen-specific — refresh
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
        {
            text           = _("Swipe Indicator"),
            keep_menu_open = true,
            checked_func   = function() return SUISettings:nilOrTrue("simpleui_topbar_swipe_indicator") end,
            callback = function()
                SUISettings:saveSetting("simpleui_topbar_swipe_indicator",
                    not SUISettings:nilOrTrue("simpleui_topbar_swipe_indicator"))
                plugin:_scheduleRebuild()
            end,
        },
        {
            text           = _("Hide Wi-Fi Icon When Off"),
            keep_menu_open = true,
            checked_func   = function() return Config.getWifiHideWhenOff() end,
            callback = function()
                Config.setWifiHideWhenOff(not Config.getWifiHideWhenOff())
                plugin:_scheduleRebuild()
            end,
        },
        Config.makeRadioSubmenuItem{
            text    = _("Battery Icon"),
            options = {
                { value = "glyph",  label = _("Symbol") },
                { value = "fill",   label = _("Charge bar") },
                { value = "number", label = _("Number inside") },
            },
            get     = Config.getTopbarBatteryStyle,
            set     = Config.setTopbarBatteryStyle,
            refresh = function() plugin:_scheduleRebuild() end,
        },
        {
            text           = _("Battery Percentage"),
            keep_menu_open = true,
            enabled_func   = function() return Config.getTopbarBatteryStyle() ~= "number" end,
            checked_func   = function() return Config.getTopbarBatteryPercent() end,
            callback = function()
                Config.setTopbarBatteryPercent(not Config.getTopbarBatteryPercent())
                plugin:_scheduleRebuild()
            end,
        },
        BarSurface.surfaceMenu(plugin, ctx_menu, "statusbar"),
    }
    local behaviour = {
        {
            text         = _("Settings on Long Tap"),
            checked_func = function()
                return SUISettings:nilOrTrue("simpleui_topbar_settings_on_hold")
            end,
            keep_menu_open = true,
            callback = function()
                local on = SUISettings:nilOrTrue("simpleui_topbar_settings_on_hold")
                SUISettings:saveSetting("simpleui_topbar_settings_on_hold", not on)
            end,
        },
    }
    return Config.buildModuleMenu({
        master     = master,
        items      = items,
        appearance = {
            extra = appearance_extra,
        },
        behaviour  = behaviour,
    }, ctx_menu)
end

return Menu
