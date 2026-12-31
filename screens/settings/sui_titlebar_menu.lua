-- sui_titlebar_menu.lua — Simple UI
-- Settings > Bars > Title Bar.

local BarSurface = require("screens/settings/sui_bar_surface_menu")
local Config     = require("infra/sui_config")
local Dialogs    = require("features/dialogs/sui_dialogs")
local Refresh    = require("screens/settings/sui_settings_refresh")
local Text       = require("infra/sui_text")
local UI         = require("infra/sui_core")
local _          = require("infra/sui_i18n").translate

local Menu = {}

-- Row of the buttons of one title bar context ("fm" or "sub"); its page
-- shows, hides and arranges them.
local function makeTitleBarSUIBuild(title_str, tb_ctx, cfg_getter, cfg_saver)
    return function(ctx)
        local SUIWindow = require("engines/sui_window")
        local Titlebar  = require("screens/sui_titlebar")

        return SUIWindow.ListRow{
            title        = title_str,
            subtitle     = function()
                local cfg = cfg_getter()
                local labels = {}
                for _i, t_item in ipairs(Titlebar.ITEMS) do
                    if t_item.ctx == tb_ctx and not t_item.no_side then
                        labels[t_item.id] = t_item.label
                    end
                end
                local names = {}
                for _, key in ipairs(cfg.order_left) do
                    if Titlebar.isItemVisible(key) and labels[key] then names[#names + 1] = labels[key]() end
                end
                for _, key in ipairs(cfg.order_right) do
                    if Titlebar.isItemVisible(key) and labels[key] then names[#names + 1] = labels[key]() end
                end
                return #names > 0 and table.concat(names, "  ·  ") or _("No items selected.")
            end,
            inner_w      = ctx.inner_w,
            show_chevron = true,
            on_tap       = function()
                 ctx.push("nested_menu", {
                    title = title_str,
                    footer_text = _("Add Button"),
                    footer_enabled = function()
                        for _i, item in ipairs(Titlebar.ITEMS) do
                            if item.ctx == tb_ctx and not item.no_side then
                                if not Titlebar.isItemVisible(item.id) then return true end
                            end
                        end
                        return false
                    end,
                    footer_action = function(ctx2)
                        local picker_items = {}
                        for _i, item in ipairs(Titlebar.ITEMS) do
                            if item.ctx == tb_ctx and not item.no_side then
                                if not Titlebar.isItemVisible(item.id) then
                                    local _id = item.id
                                    local _label = item.label()
                                    picker_items[#picker_items + 1] = {
                                        text = _label,
                                        on_tap = function(picker_ctx)
                                            Titlebar.setItemVisible(_id, true)
                                            local cfg = cfg_getter()
                                            cfg.side[_id] = "right"
                                            local new_left = {}
                                            for _, v in ipairs(cfg.order_left) do if v ~= _id then new_left[#new_left + 1] = v end end
                                            cfg.order_left = new_left
                                            local found = false
                                            for _, v in ipairs(cfg.order_right) do if v == _id then found = true; break end end
                                            if not found then cfg.order_right[#cfg.order_right + 1] = _id end
                                            cfg_saver(cfg)
                                            Refresh.titleBars()
                                            picker_ctx.pop()
                                            ctx2.repaint()
                                        end
                                    }
                                end
                            end
                        end
                        ctx2.push("item_picker", {
                            title = _("Add Button"),
                            items = picker_items,
                        })
                    end,
                items_func = function()
                    local result_items = {}

                    for _i, item in ipairs(Titlebar.ITEMS) do
                        if item.ctx == tb_ctx and item.no_side then
                            local item_id = item.id
                            local item_label = item.label
                            result_items[#result_items + 1] = {
                                text_func = function()
                                    local state = Titlebar.isItemVisible(item_id) and _("On") or _("Off")
                                    return item_label() .. " — " .. state
                                end,
                                checked_func   = function() return Titlebar.isItemVisible(item_id) end,
                                enabled_func   = function() return Titlebar.isEnabled() end,
                                keep_menu_open = true,
                                callback       = function()
                                    Titlebar.setItemVisible(item_id, not Titlebar.isItemVisible(item_id))
                                    Refresh.titleBars()
                                end,
                            }
                        end
                    end

                    if #result_items > 0 then
                        result_items[#result_items].separator = true
                    end

                    result_items[#result_items + 1] = {
                        text = "Arrange List Wrapper",
                        sui_build = function(ctx3, item3)
                            local SEP_LEFT  = "__sep_left__"
                            local SEP_RIGHT = "__sep_right__"
                            
                            local labels = {}
                            for _i, t_item in ipairs(Titlebar.ITEMS) do
                                if t_item.ctx == tb_ctx and not t_item.no_side then
                                    labels[t_item.id] = t_item.label
                                end
                            end

                            local cfg = cfg_getter()
                            local sort_items = {}
                            sort_items[#sort_items + 1] = { text = Text.upper(_("Left")), orig_item = SEP_LEFT, is_divider = true, pin_top = true }
                            for _i, key in ipairs(cfg.order_left) do
                                if Titlebar.isItemVisible(key) and labels[key] then
                                    sort_items[#sort_items + 1] = { text = labels[key](), orig_item = key }
                                end
                            end
                            sort_items[#sort_items + 1] = { text = Text.upper(_("Right")), orig_item = SEP_RIGHT, is_divider = true }
                            for _i, key in ipairs(cfg.order_right) do
                                if Titlebar.isItemVisible(key) and labels[key] then
                                    sort_items[#sort_items + 1] = { text = labels[key](), orig_item = key }
                                end
                            end

                            return SUIWindow.ArrangeList{
                                inner_w    = ctx3.inner_w,
                                items      = sort_items,
                                empty_text = _("No items selected."),
                                on_repaint = function() ctx3.repaint() end,
                                on_delete  = function(idx, sitem)
                                    Titlebar.setItemVisible(sitem.orig_item, false)
                                    Refresh.titleBars()
                                end,
                                on_change  = function(items_to_save)
                                    local cfg2 = cfg_getter()
                                    local new_left, new_right = {}, {}
                                    local current_side = nil
                                    for _i, sitem in ipairs(items_to_save) do
                                        if     sitem.orig_item == SEP_LEFT   then current_side = "left"
                                        elseif sitem.orig_item == SEP_RIGHT  then current_side = "right"
                                        elseif current_side == "left"   then new_left[#new_left + 1]   = sitem.orig_item; cfg2.side[sitem.orig_item] = "left"
                                        elseif current_side == "right"  then new_right[#new_right + 1] = sitem.orig_item; cfg2.side[sitem.orig_item] = "right"
                                        end
                                    end
                                    for _i, key in ipairs(cfg2.order_left)   do if not Titlebar.isItemVisible(key) then new_left[#new_left + 1]   = key end end
                                    for _i, key in ipairs(cfg2.order_right)  do if not Titlebar.isItemVisible(key) then new_right[#new_right + 1] = key end end
                                    cfg2.order_left   = new_left
                                    cfg2.order_right  = new_right
                                    cfg_saver(cfg2)
                                    Refresh.titleBars()
                                end
                            }
                        end
                    }
                    return result_items
                end
                })
            end
        }
    end
end

-- Tabs style: one list for the browse tabs and the search button. The eye
-- shows or hides an entry; the arrows reorder it.
local function makeTitleBarTabsItems()
    local Titlebar = require("screens/sui_titlebar")
    local title    = _("Tabs and Search")

    local function isEnabled() return Titlebar.isEnabled() end

    -- Toggles an entry unless it is the last visible one. Returns whether it changed.
    local function toggleEntry(id)
        local visible = Titlebar.isItemVisible(id)
        if visible then
            local others = 0
            for _i, e in ipairs(Titlebar.getTabsEntries()) do
                if e.visible and e.id ~= id then others = others + 1 end
            end
            if others == 0 then
                UI.Notify.toast(_("At least one item must stay visible."), 2)
                return false
            end
        end
        Titlebar.setItemVisible(id, not visible)
        Refresh.titleBars()
        return true
    end

    local function saveOrder(sort_items)
        local order = {}
        for _i, it in ipairs(sort_items) do order[#order + 1] = it.orig_item end
        Titlebar.setTabsOrder(order)
        Refresh.titleBars()
    end

    local function summary()
        local names = {}
        for _i, e in ipairs(Titlebar.getTabsEntries()) do
            if e.visible then names[#names + 1] = e.label end
        end
        return #names > 0 and table.concat(names, "  ·  ") or _("No items selected.")
    end

    local function arrangeItems(ctx)
        local items = {}
        for _i, e in ipairs(Titlebar.getTabsEntries()) do
            local id = e.id
            items[#items + 1] = Config.applyVisibilityToggle({
                text      = e.label,
                orig_item = id,
            }, {
                is_visible  = function() return Titlebar.isItemVisible(id) end,
                set_visible = function() return toggleEntry(id) end,
                repaint     = ctx.repaint,
            })
        end
        return items
    end

    return {
        {
            text         = title,
            enabled_func = isEnabled,
            sui_build    = function(ctx)
                local SUIWindow = require("engines/sui_window")
                return SUIWindow.ListRow{
                    title        = title,
                    subtitle     = summary,
                    inner_w      = ctx.inner_w,
                    show_chevron = true,
                    on_tap       = function()
                        ctx.push("arrange", {
                            title     = title,
                            items     = arrangeItems(ctx),
                            on_change = saveOrder,
                        })
                    end,
                }
            end,
        },
    }
end

function Menu.items(plugin, ctx_menu)
    local function titlebar() return require("screens/sui_titlebar") end

    -- Radio row bound to a getter/setter pair of the title-bar module.
    local function radioItem(label, key, get, set, on_change)
        return {
            text         = label,
            radio        = true,
            keep_menu_open = true,
            checked_func = function() return get() == key end,
            callback     = function()
                if get() == key then return end
                set(key)
                on_change()
            end,
        }
    end
    local function styleItem(label, key)
        return radioItem(label, key,
            function() return titlebar().getStyle() end,
            function(v) titlebar().setStyle(v) end,
            function() Dialogs.askRestart{ text = _("The title bar style will change after restart.\n\nRestart now?") } end)
    end
    local function isEnabled() return titlebar().isEnabled() end

    -- Size row shared by both styles. The classic bar rescales in place; the
    -- tabs bar is built at startup and rescales after a restart.
    local size_row = Config.makeScaleItem{
        text_func     = function() return _("Size") end,
        title         = _("Title Bar Size"),
        info          = _("Size of the title bar buttons and tabs.\n100% is the default size."),
        get           = function() return titlebar().getSizePct() end,
        set           = function(pct) titlebar().setSizePct(pct) end,
        value_max     = titlebar().SIZE_MAX_PCT,
        refresh       = function()
            if titlebar().isTabsStyle() then
                Dialogs.askRestart{ text = _("A restart is required to apply the new bar size across all layouts.\n\nRestart now?") }
            else
                Refresh.titleBars()
            end
            ctx_menu.refresh()
        end,
    }
    size_row.enabled_func = isEnabled

    -- The enable toggle is the first row and stays on top as the master row.
    local master = {
        {
            text_func    = function()
                return _("Enable Title Bar")
            end,
            checked_func = function() return require("screens/sui_titlebar").isEnabled() end,
            separator    = true,
            callback     = function()
                local Titlebar = require("screens/sui_titlebar")
                local on = Titlebar.isEnabled()
                Titlebar.setEnabled(not on)
                Dialogs.askRestart{ text = string.format(
                    _("Title Bar will be %s after restart.\n\nRestart now?"),
                    on and _("disabled") or _("enabled")
                ) }
            end,
        },
    }
    local style_row = {
        text      = _("Style"),
        enabled_func = isEnabled,
        sub_item_table = {
            styleItem(_("Classic"), "classic"),
            styleItem(_("Tabs"),    "tabs"),
        },
    }

    -- The classic style offers the full item and size customization; the
    -- tabs style the arrangement of its tabs and search button.
    local items
    if titlebar().getStyle() == titlebar().STYLE_TABS then
        items = makeTitleBarTabsItems()
    else
        local Titlebar = require("screens/sui_titlebar")
        items = {
            {
                text         = _("Library Buttons"),
                enabled_func = isEnabled,
                sui_build = makeTitleBarSUIBuild(_("Library Buttons"), "fm", Titlebar.getFMConfig, Titlebar.saveFMConfig),
            },
            {
                text         = _("Sub-page Buttons"),
                enabled_func = isEnabled,
                sui_build = makeTitleBarSUIBuild(_("Sub-page Buttons"), "sub", Titlebar.getSubConfig, Titlebar.saveSubConfig),
            },
        }
    end

    -- What the library search button opens, in both styles.
    local SearchAction = require("features/library/sui_search_action")
    local function fm() return require("apps/filemanager/filemanager").instance end
    local search_row = Config.makeRadioSubmenuItem{
        text         = _("Search Button"),
        enabled_func = function()
            local Titlebar = titlebar()
            return Titlebar.isEnabled() and Titlebar.isItemVisible(Titlebar.SEARCH_ID)
        end,
        options      = function() return SearchAction.options(fm()) end,
        get = function() return SearchAction.getEffective(fm()) end,
        set = SearchAction.set,
    }

    return Config.buildModuleMenu({
        master     = master,
        items      = items,
        appearance = {
            size  = { size_row },
            extra = { style_row, BarSurface.surfaceMenu(plugin, ctx_menu, "titlebar") },
        },
        behaviour  = { search_row },
    }, ctx_menu)
end

return Menu
