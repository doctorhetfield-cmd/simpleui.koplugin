-- sui_qa_settings.lua — Simple UI
-- Settings of the quick actions: the pages of the settings window and the
-- classic menu entries for the custom actions and the icons.

local Config      = require("infra/sui_config")
local QA          = require("features/sui_quickactions")
local SUISettings = require("infra/sui_store")
local SUIStyle    = require("features/sui_style")
local Text        = require("infra/sui_text")
local UI          = require("infra/sui_core")
local _           = require("infra/sui_i18n").translate
local N_          = require("infra/sui_i18n").ngettext

local M = {}

-- ---------------------------------------------------------------------------
-- Icon path guard — picker-time validation
-- ---------------------------------------------------------------------------
-- Called in every on_select callback that receives a filesystem path.
-- nil paths (user chose "Default") are always passed through unchanged.
-- Invalid paths show a toast and call on_invalid() so the caller
-- can reopen the picker or simply do nothing — the bad path is never saved.

local function _guardedSetIcon(path, on_valid, on_invalid)
    -- nil = "reset to default" — always valid, no file to check.
    if path == nil then
        on_valid(nil)
        return
    end
    if Config.isNerdIcon(path) then
        on_valid(path)
        return
    end
    local ok_ss, SUIStyle = pcall(require, "features/sui_style")
    local safe = ok_ss and SUIStyle and SUIStyle.safeIconPath(path, nil)
    if safe then
        on_valid(safe)
    else
        UI.Notify.toast(_("Unsupported icon format.\nPlease use a PNG or SVG file."))
        if on_invalid then on_invalid() end
    end
end

-- Puts every quick action icon back to its default: built-in and custom
-- actions, Custom Screens and the type defaults.
function M.performResetAllQAIcons(plugin)
    for _k, slot in ipairs(QA.defaultIconSlots()) do
        QA.setDefaultActionIcon(slot.id, nil)
    end
    for _i, qa_id in ipairs(QA.getCustomQAList()) do
        local cfg = SUISettings:get("simpleui_qa_" .. qa_id)
        if type(cfg) == "table" then
            cfg.icon = nil
            SUISettings:set("simpleui_qa_" .. qa_id, cfg)
        end
    end
    local ok_cs, CustomScreens = pcall(require, "infra/sui_custom_screens")
    if ok_cs and CustomScreens then
        for _, screen in ipairs(CustomScreens.list()) do
            CustomScreens.setIcon(screen.id, nil)
        end
    end
    local ok_ss, SUIStyle = pcall(require, "features/sui_style")
    if ok_ss and SUIStyle then
        for _, s in ipairs(SUIStyle.SLOTS) do
            if s.group == "sui_qa_defaults" then
                SUIStyle.setIcon(s.id, nil)
            end
        end
    end
    QA.invalidateCustomQACache()
    if plugin then plugin:_rebuildAllNavbars() end
    -- Whichever screen is live (Homescreen or Custom Screen) gets the
    -- immediate repaint, not just the Homescreen.
    local ok, ScreenEngine = pcall(require, "engines/sui_screen_engine")
    if ok and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
end

-- Asks before resetting every icon; `on_done` runs after the reset.
local function confirmResetIcons(plugin, on_done)
    require("features/dialogs/sui_dialogs").confirm{
        text        = _("Reset all Quick Actions icons to default?"),
        ok_text     = _("Reset"),
        cancel_text = _("Cancel"),
        ok_callback = function()
            QA.performResetAllQAIcons(plugin)
            on_done()
        end,
    }
end

-- ---------------------------------------------------------------------------
-- sui_show_qa_list(plugin, ctx_menu, ctx) — top-level "Quick Actions" screen
-- ---------------------------------------------------------------------------
-- Two entries only, same shape as any other main submenu (Style, Bars, ...):
-- no subtitles here, just text (+ the "✎" customized-state indicator on
-- Quick Action Icons, same convention as Style → Icons) and a chevron.
function M.sui_show_qa_list(plugin, ctx_menu, ctx)
    local function get_rows()
        return {
            {
                text         = ctx_menu._("Quick Actions Icons") .. (QA.hasCustomIcons() and "  \u{270E}" or ""),
                show_chevron = true,
                on_tap       = function()
                    QA.sui_build_qa_icons(plugin, ctx_menu, ctx)
                end,
            },
            {
                text         = ctx_menu._("Custom Quick Actions"),
                right_value  = string.format("%d/%d", #Config.getCustomQAList(), Config.MAX_CUSTOM_QA),
                show_chevron = true,
                on_tap       = function()
                    QA.sui_show_custom_qa_list(plugin, ctx_menu, ctx)
                end,
            },
        }
    end

    ctx_menu.show_row_page({
        title = ctx_menu._("Quick Actions"),
        items_func = get_rows,
    })
end

-- ---------------------------------------------------------------------------
-- sui_show_custom_qa_list(plugin, ctx_menu, ctx) — "Custom Quick Actions"
-- sub-screen: the user's custom quick actions plus the "Create Quick
-- Action" footer.
-- ---------------------------------------------------------------------------
function M.sui_show_custom_qa_list(plugin, ctx_menu, ctx)
    local function get_rows()
        local rows = {}

        local qa_list = Config.getCustomQAList()
        local sorted_qa = {}
        for _i, qa_id in ipairs(qa_list) do
            local cfg = Config.getCustomQAConfig(qa_id)
            sorted_qa[#sorted_qa + 1] = { id = qa_id, label = cfg.label or qa_id }
        end
        table.sort(sorted_qa, function(a, b) return a.label:lower() < b.label:lower() end)

        for _i, entry in ipairs(sorted_qa) do
            local _id = entry.id
            local c = Config.getCustomQAConfig(_id)
            local desc
            if c.qa_folder then
                local n = #QA.getQAFolderItems(_id)
                desc = "▤ " .. string.format(ctx_menu.N_("%d item", "%d items", n), n)
            elseif c.dispatcher_action and c.dispatcher_action ~= "" then
                desc = "⊕ " .. c.dispatcher_action
            elseif c.plugin_key and c.plugin_key ~= "" then
                desc = "⬡ " .. c.plugin_key .. ":" .. (c.plugin_method or "?")
            elseif c.collection and c.collection ~= "" then
                desc = "⊞ " .. c.collection
            else
                desc = c.path or ctx_menu._("not configured")
                desc = Text.truncateStart(desc, 32)
            end

            rows[#rows + 1] = {
                text = c.label,
                subtitle = desc,
                on_edit = function()
                    QA.showQuickActionDialog(plugin, _id, function()
                        -- Whichever screen is live (Homescreen or Custom Screen) gets the
                        -- immediate repaint, not just the Homescreen.
                        local ok, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                        if ok and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
                        if ctx_menu and ctx_menu.refresh then ctx_menu.refresh() end
                        ctx.repaint()
                    end)
                end,
                on_delete = function()
                    local Dialogs = require("features/dialogs/sui_dialogs")
                    Dialogs.confirm{
                        text        = string.format(ctx_menu._("Delete quick action \"%s\"?"), c.label),
                        ok_text     = ctx_menu._("Delete"),
                        cancel_text = ctx_menu._("Cancel"),
                        ok_callback = function()
                            Config.deleteCustomQA(_id)
                            Config.invalidateTabsCache()
                            QA.invalidateCustomQACache()
                            plugin:_rebuildAllNavbars()
                            -- Whichever screen is live (Homescreen or Custom Screen) gets the
                            -- immediate repaint, not just the Homescreen.
                            local ok, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                            if ok and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
                            if ctx_menu and ctx_menu.refresh then ctx_menu.refresh() end
                            ctx.repaint()
                        end,
                    }
                end,
                on_tap = function()
                    QA.showQuickActionDialog(plugin, _id, function()
                        -- Whichever screen is live (Homescreen or Custom Screen) gets the
                        -- immediate repaint, not just the Homescreen.
                        local ok, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                        if ok and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
                        if ctx_menu and ctx_menu.refresh then ctx_menu.refresh() end
                        ctx.repaint()
                    end)
                end,
            }
        end
        return rows
    end

    local MAX_CUSTOM_QA = Config.MAX_CUSTOM_QA

    ctx_menu.show_row_page({
        title = ctx_menu._("Custom Quick Actions"),
        items_func = get_rows,
        empty_text = ctx_menu._("No actions configured"),
        footer_text = ctx_menu._("Create Quick Action"),
        footer_enabled = function() return #Config.getCustomQAList() < MAX_CUSTOM_QA end,
        footer_action = function(ctx2)
            if #Config.getCustomQAList() >= MAX_CUSTOM_QA then
                UI.Notify.toast(string.format(N_("The maximum of %d quick action has been reached. Delete one first.",
                          "The maximum of %d quick actions has been reached. Delete one first.", MAX_CUSTOM_QA), MAX_CUSTOM_QA), 2)
                return
            end
            QA.showQuickActionDialog(plugin, nil, function()
                -- Whichever screen is live (Homescreen or Custom Screen) gets the
                -- immediate repaint, not just the Homescreen.
                local ok, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                if ok and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
                if ctx_menu and ctx_menu.refresh then ctx_menu.refresh() end
                if ctx2.jump_to_last_page then ctx2.jump_to_last_page() end
                ctx2.repaint()
            end)
        end
    })
end

function M.sui_build_qa_icons(plugin, ctx_menu, ctx)
    local Screen = require("device").screen
    local preview_size = ctx.SZ(Screen:scaleBySize(36))

    local pool = {}
    for _k, slot in ipairs(QA.defaultIconSlots()) do
        pool[#pool + 1] = { id = slot.id, is_default = true, title = slot.title, default_icon = slot.icon }
    end
    for _i, qa_id in ipairs(Config.getCustomQAList()) do
        local c = Config.getCustomQAConfig(qa_id)
        pool[#pool + 1] = { id = qa_id, is_default = false, title = c.label or qa_id }
    end
    -- Every Custom Screen (infra/sui_custom_screens.lua) auto-registers its
    -- own "open_custom_screen:<id>" Quick Action, but that registration
    -- lives in the external QA registry, not in Config.ALL_ACTIONS or the
    -- custom-QA list above — so it needs its own pool entries here to be
    -- reachable from this screen at all.
    local ok_cs, CustomScreens = pcall(require, "infra/sui_custom_screens")
    if ok_cs and CustomScreens then
        for _, screen in ipairs(CustomScreens.list()) do
            pool[#pool + 1] = {
                id               = CustomScreens.qaId(screen.id),
                is_default       = false,
                is_custom_screen = true,
                screen_id        = screen.id,
                title            = screen.name,
            }
        end
    end
    table.sort(pool, function(a, b) return a.title:lower() < b.title:lower() end)

    local function get_rows()
        local rows = {}
        local defaults = {}
        local customs = {}
        local screens  = {}
        for _, entry in ipairs(pool) do
            if entry.is_default then table.insert(defaults, entry)
            elseif entry.is_custom_screen then table.insert(screens, entry)
            else table.insert(customs, entry) end
        end
        
        local function add_entry(entry)
            local _id         = entry.id
            local _is_default = entry.is_default
            local _is_screen  = entry.is_custom_screen
            local _screen_id  = entry.screen_id
            local _title      = entry.title
            
            local current_icon
            if _is_default then
                current_icon = QA.getDefaultActionIcon(_id)
            elseif _is_screen then
                local screen = ok_cs and CustomScreens.get(_screen_id)
                current_icon = screen and screen.icon
            else
                current_icon = Config.getCustomQAConfig(_id).icon
            end
            
            local has_custom
            if _is_default then
                has_custom = QA.getDefaultActionIcon(_id) ~= nil
            elseif _is_screen then
                has_custom = current_icon ~= nil
            else
                local c = Config.getCustomQAConfig(_id)
                has_custom = c.icon ~= nil
                    and c.icon ~= Config.CUSTOM_ICON
                    and c.icon ~= Config.CUSTOM_PLUGIN_ICON
                    and c.icon ~= Config.CUSTOM_DISPATCHER_ICON
                    and c.icon ~= Config.CUSTOM_GROUP_ICON
            end
                    
            local effective_icon = current_icon
            if not effective_icon then
                if _is_default then
                    effective_icon = entry.default_icon
                elseif _is_screen then
                    -- Mirrors infra/sui_custom_screens.lua's own
                    -- registerQuickAction() fallback (screen.icon or
                    -- Config.ICON.custom), so the preview matches what the
                    -- Quick Action actually shows today.
                    effective_icon = Config.ICON.custom
                else
                    local c = Config.getCustomQAConfig(_id)
                    if c.qa_folder then
                        effective_icon = Config.CUSTOM_GROUP_ICON
                    elseif c.dispatcher_action and c.dispatcher_action ~= "" then
                        effective_icon = Config.CUSTOM_DISPATCHER_ICON
                    elseif c.plugin_key and c.plugin_key ~= "" then
                        effective_icon = Config.CUSTOM_PLUGIN_ICON
                    else
                        effective_icon = Config.CUSTOM_ICON
                    end
                end
            end
            
            rows[#rows + 1] = {
                text = _title .. (has_custom and "  \u{270E}" or ""),
                show_chevron = true,
                right_widget = SUIStyle.buildIconPreview(preview_size, { icon = effective_icon, label = _title }),
                on_hold = function() end,
                on_tap = function()
                    local default_label = _title .. " (" .. _("default") .. ")"
                    QA.showIconPicker{ icon = current_icon, default_label = default_label, allow_nerd = true,
                      on_select = function(new_icon)
                        local function _guardedSetIcon(path, on_valid)
                            if path == nil then on_valid(nil); return end
                            local ok_ss, SUIStyle = pcall(require, "features/sui_style")
                            local safe = ok_ss and SUIStyle and SUIStyle.safeIconPath(path, nil)
                            if safe then on_valid(safe)
                            else
                                UI.Notify.toast(_("Unsupported icon format.\nPlease use a PNG or SVG file."))
                            end
                        end
                        
                        if Config.isNerdIcon(new_icon) then
                            if _is_default then
                                QA.setDefaultActionIcon(_id, new_icon)
                            elseif _is_screen then
                                if ok_cs then CustomScreens.setIcon(_screen_id, new_icon) end
                            else
                                local c = Config.getCustomQAConfig(_id)
                                Config.saveCustomQAConfig(_id, c.label, c.path, c.collection, new_icon, c.plugin_key, c.plugin_method, c.dispatcher_action, c.qa_folder)
                            end
                            QA.invalidateCustomQACache()
                            plugin:_rebuildAllNavbars()
                            -- Whichever screen is live (Homescreen or Custom Screen) gets the
                            -- immediate repaint, not just the Homescreen.
                            local ok, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                            if ok and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
                            ctx.repaint()
                        else
                            _guardedSetIcon(new_icon, function(safe_icon)
                                if _is_default then
                                    QA.setDefaultActionIcon(_id, safe_icon)
                                elseif _is_screen then
                                    -- No sentinel default icon needed here (unlike
                                    -- custom QAs' CUSTOM_ICON/etc.): a nil screen.icon
                                    -- already falls back to Config.ICON.custom in
                                    -- registerQuickAction(), so safe_icon == nil just
                                    -- means "reset to default".
                                    if ok_cs then CustomScreens.setIcon(_screen_id, safe_icon) end
                                else
                                    local c = Config.getCustomQAConfig(_id)
                                    local type_default
                                    if c.qa_folder then type_default = Config.CUSTOM_GROUP_ICON
                                    elseif c.dispatcher_action and c.dispatcher_action ~= "" then type_default = Config.CUSTOM_DISPATCHER_ICON
                                    elseif c.plugin_key and c.plugin_key ~= "" then type_default = Config.CUSTOM_PLUGIN_ICON
                                    else type_default = Config.CUSTOM_ICON end
                                    Config.saveCustomQAConfig(_id, c.label, c.path, c.collection, safe_icon or type_default, c.plugin_key, c.plugin_method, c.dispatcher_action, c.qa_folder)
                                end
                                QA.invalidateCustomQACache()
                                plugin:_rebuildAllNavbars()
                                -- Whichever screen is live (Homescreen or Custom Screen) gets the
                                -- immediate repaint, not just the Homescreen.
                                local ok, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                                if ok and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
                                ctx.repaint()
                            end)
                        end
                    end }
                end,
            }
        end

        if #defaults > 0 then
            rows[#rows + 1] = {
                text = Text.upper(_("System Actions")),
                is_divider = true,
                sui_build = function(ctx)
                    return require("engines/sui_window").SectionLabel{ text = _("System Actions"), inner_w = ctx.inner_w }
                end
            }
            for _, entry in ipairs(defaults) do add_entry(entry) end
        end
        if #customs > 0 then
            rows[#rows + 1] = {
                text = Text.upper(_("Custom Actions")),
                is_divider = true,
                sui_build = function(ctx)
                    return require("engines/sui_window").SectionLabel{ text = _("Custom Actions"), inner_w = ctx.inner_w }
                end
            }
            for _, entry in ipairs(customs) do add_entry(entry) end
        end
        if #screens > 0 then
            rows[#rows + 1] = {
                text = Text.upper(_("Custom Screens")),
                is_divider = true,
                sui_build = function(ctx)
                    return require("engines/sui_window").SectionLabel{ text = _("Custom Screens"), inner_w = ctx.inner_w }
                end
            }
            for _, entry in ipairs(screens) do add_entry(entry) end
        end
        return rows
    end

    ctx_menu.show_row_page({
        title = _("Quick Actions Icons"),
        items_func = get_rows,
        footer_text = _("Reset All"),
        footer_icon = "update",
        footer_action = function(ctx2)
            confirmResetIcons(plugin, function() ctx2.repaint() end)
        end
    })
end

-- ---------------------------------------------------------------------------
-- hasCustomIcons() — true when at least one Quick Action icon (built-in
-- action default, custom QA, Custom Screen, or a "sui_qa_defaults"
-- system-icon slot) has been overridden from its default. Single source of
-- truth for the "✎" indicator shown next to "Quick Action Icons" in both
-- Style → Icons and the Quick Actions screen.
-- ---------------------------------------------------------------------------
function M.hasCustomIcons()
    for _, slot in ipairs(QA.defaultIconSlots()) do
        if QA.getDefaultActionIcon(slot.id) ~= nil then return true end
    end
    for _, qa_id in ipairs(Config.getCustomQAList()) do
        local c = Config.getCustomQAConfig(qa_id)
        if c.icon ~= nil
            and c.icon ~= Config.CUSTOM_ICON
            and c.icon ~= Config.CUSTOM_PLUGIN_ICON
            and c.icon ~= Config.CUSTOM_DISPATCHER_ICON
            and c.icon ~= Config.CUSTOM_GROUP_ICON
        then
            return true
        end
    end
    local ok_cs, CustomScreens = pcall(require, "infra/sui_custom_screens")
    if ok_cs and CustomScreens then
        for _, screen in ipairs(CustomScreens.list()) do
            if screen.icon ~= nil then return true end
        end
    end
    local ok_ss, SUIStyle = pcall(require, "features/sui_style")
    if ok_ss and SUIStyle then
        for _, s in ipairs(SUIStyle.SLOTS) do
            if s.group == "sui_qa_defaults" and SUIStyle.getIcon(s.id) ~= nil then
                return true
            end
        end
    end
    return false
end

-- ---------------------------------------------------------------------------
-- makeIconsMenuItems(plugin) — sub_item_table for Style → Icons
-- ---------------------------------------------------------------------------

function M.makeIconsMenuItems(plugin)
    local items = {}

    items[#items + 1] = {
        text           = _("Reset All Quick Action Icons"),
        keep_menu_open = true,
        callback       = function(menu)
            confirmResetIcons(plugin, function()
                if menu and menu.updateItems then menu:updateItems() end
            end)
        end,
        separator = true,
    }

    local ok_ss, SUIStyle = pcall(require, "features/sui_style")
    if ok_ss and SUIStyle then
        for _, slot in ipairs(SUIStyle.SLOTS) do
            if slot.group == "sui_qa_defaults" then
                items[#items + 1] = {
                    text_func = function()
                        local path = SUIStyle.getIcon(slot.id)
                        local label = type(slot.label) == "function" and slot.label() or slot.label
                        if path then
                            return label .. "  \u{270E}"
                        end
                        return label
                    end,
                    keep_menu_open = true,
                    callback = function()
                        QA.showIconPicker{
                            icon          = SUIStyle.getIcon(slot.id),
                            default_label = type(slot.label) == "function" and slot.label() or slot.label,
                            on_select     = function(new_path)
                                _guardedSetIcon(new_path, function(safe_path)
                                    SUIStyle.setIcon(slot.id, safe_path)
                                    QA.invalidateCustomQACache()
                                    plugin:_rebuildAllNavbars()
                                    -- Whichever screen is live (Homescreen or Custom Screen) gets the
                                    -- immediate repaint, not just the Homescreen.
                                    local ok, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                                    if ok and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
                                end)
                            end,
                        }
                    end,
                }
            end
        end
        if #items > 1 then
            items[#items].separator = true
        end
    end

    local pool = {}
    for _k, slot in ipairs(QA.defaultIconSlots()) do
        pool[#pool + 1] = { id = slot.id, is_default = true, title = slot.title }
    end
    for _i, qa_id in ipairs(Config.getCustomQAList()) do
        local c = Config.getCustomQAConfig(qa_id)
        pool[#pool + 1] = { id = qa_id, is_default = false, title = c.label or qa_id }
    end
    table.sort(pool, function(a, b)
        return a.title:lower() < b.title:lower()
    end)

    for _k, entry in ipairs(pool) do
        local _id         = entry.id
        local _is_default = entry.is_default
        local _title      = entry.title
        items[#items + 1] = {
            text_func = function()
                local has_custom = _is_default
                    and QA.getDefaultActionIcon(_id) ~= nil
                    or (not _is_default and (function()
                            local c = Config.getCustomQAConfig(_id)
                            return c.icon ~= nil
                                and c.icon ~= Config.CUSTOM_ICON
                                and c.icon ~= Config.CUSTOM_PLUGIN_ICON
                                and c.icon ~= Config.CUSTOM_DISPATCHER_ICON
                                and c.icon ~= Config.CUSTOM_GROUP_ICON
                        end)())
                return _title .. (has_custom and "  \u{270E}" or "")
            end,
            keep_menu_open = true,
            callback = function()
                local current_icon
                if _is_default then
                    current_icon = QA.getDefaultActionIcon(_id)
                else
                    current_icon = Config.getCustomQAConfig(_id).icon
                end
                local default_label = _title .. " (" .. _("default") .. ")"
                QA.showIconPicker{ icon = current_icon, default_label = default_label,
                  on_select = function(new_icon)
                    _guardedSetIcon(new_icon, function(safe_icon)
                        if _is_default then
                            QA.setDefaultActionIcon(_id, safe_icon)
                        else
                            local c = Config.getCustomQAConfig(_id)
                            local type_default
                            if c.qa_folder then
                                type_default = Config.CUSTOM_GROUP_ICON
                            elseif c.dispatcher_action and c.dispatcher_action ~= "" then
                                type_default = Config.CUSTOM_DISPATCHER_ICON
                            elseif c.plugin_key and c.plugin_key ~= "" then
                                type_default = Config.CUSTOM_PLUGIN_ICON
                            else
                                type_default = Config.CUSTOM_ICON
                            end
                            Config.saveCustomQAConfig(_id, c.label, c.path, c.collection,
                                safe_icon or type_default,
                                c.plugin_key, c.plugin_method, c.dispatcher_action, c.qa_folder)
                        end
                        QA.invalidateCustomQACache()
                        plugin:_rebuildAllNavbars()
                        -- Whichever screen is live (Homescreen or Custom Screen) gets the
                        -- immediate repaint, not just the Homescreen.
                        local ok, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                        if ok and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
                    end)
                end }
            end,
        }
    end
    return items
end

-- ---------------------------------------------------------------------------
-- makeMenuItems(plugin) — Quick Actions menu items
-- ---------------------------------------------------------------------------

function M.makeMenuItems(plugin, ctx_menu)
    local Dialogs = require("features/dialogs/sui_dialogs")

    local MAX_CUSTOM_QA = Config.MAX_CUSTOM_QA

    local items = {}

    if not (ctx_menu and ctx_menu.is_sui) then
        items[#items + 1] = {
            text         = _("Create Quick Action"),
            enabled_func = function() return #Config.getCustomQAList() < MAX_CUSTOM_QA end,
            callback     = function(_menu_self, suppress_refresh)
                if #Config.getCustomQAList() >= MAX_CUSTOM_QA then
                    UI.Notify.toast(string.format(N_("The maximum of %d quick action has been reached. Delete one first.", "The maximum of %d quick actions has been reached. Delete one first.", MAX_CUSTOM_QA), MAX_CUSTOM_QA), 2)
                    return
                end
                if suppress_refresh then suppress_refresh() end
                QA.showQuickActionDialog(plugin, nil, function()
                    -- Whichever screen is live (Homescreen or Custom Screen) gets the
                    -- immediate repaint, not just the Homescreen.
                    local ok, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                    if ok and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
                    if ctx_menu and ctx_menu.refresh then ctx_menu.refresh() end
                end)
            end,
            separator    = true,
        }
    end

    local qa_list = Config.getCustomQAList()
    if #qa_list == 0 then return items end
    items[#items].separator = true

    local sorted_qa = {}
    for _i, qa_id in ipairs(qa_list) do
        local cfg = Config.getCustomQAConfig(qa_id)
        sorted_qa[#sorted_qa + 1] = { id = qa_id, label = cfg.label or qa_id }
    end
    table.sort(sorted_qa, function(a, b) return a.label:lower() < b.label:lower() end)

    for _i, entry in ipairs(sorted_qa) do
        local _id = entry.id
        items[#items + 1] = {
            text_func = function()
                local c = Config.getCustomQAConfig(_id)
                local desc
                if c.qa_folder then
                    local n = #Config.getQAFolderItems(_id)
                    desc = "▤ " .. string.format(N_("%d item", "%d items", n), n)
                elseif c.dispatcher_action and c.dispatcher_action ~= "" then
                    desc = "⊕ " .. c.dispatcher_action
                elseif c.plugin_key and c.plugin_key ~= "" then
                    desc = "⬡ " .. c.plugin_key .. ":" .. (c.plugin_method or "?")
                elseif c.collection and c.collection ~= "" then
                    desc = "⊞ " .. c.collection
                else
                    desc = c.path or _("not configured")
                    desc = Text.truncateStart(desc, 32)
                end
                return c.label .. "  |  " .. desc
            end,
            sub_item_table_func = function()
                local sub = {}
                sub[#sub + 1] = {
                    text_func = function()
                        local c = Config.getCustomQAConfig(_id)
                        local desc
                        if c.qa_folder then
                            local n = #Config.getQAFolderItems(_id)
                            desc = "▤ " .. string.format(N_("%d item", "%d items", n), n)
                        elseif c.plugin_key and c.plugin_key ~= "" then
                            desc = "⬡ " .. c.plugin_key .. ":" .. (c.plugin_method or "?")
                        elseif c.collection and c.collection ~= "" then
                            desc = "⊞ " .. c.collection
                        else
                            desc = c.path or _("not configured")
                            desc = Text.truncateStart(desc, 36)
                        end
                        return c.label .. "  |  " .. desc
                    end,
                    enabled = false,
                }
                sub[#sub + 1] = {
                    text     = _("Edit"),
                    callback = function(_menu_self, suppress_refresh)
                        if suppress_refresh then suppress_refresh() end
                        QA.showQuickActionDialog(plugin, _id, function()
                            -- Whichever screen is live (Homescreen or Custom Screen) gets the
                            -- immediate repaint, not just the Homescreen.
                            local ok, ScreenEngine = pcall(require, "engines/sui_screen_engine")
                            if ok and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
                            if ctx_menu and ctx_menu.refresh then ctx_menu.refresh() end
                        end)
                    end,
                }
                sub[#sub + 1] = {
                    text     = _("Delete"),
                    callback = function()
                        local c = Config.getCustomQAConfig(_id)
                        Dialogs.confirm{
                            text        = string.format(_("Delete quick action \"%s\"?"), c.label),
                            ok_text     = _("Delete"),
                            cancel_text = _("Cancel"),
                            ok_callback = function()
                                Config.deleteCustomQA(_id)
                                Config.invalidateTabsCache()
                                QA.invalidateCustomQACache()
                                plugin:_rebuildAllNavbars()
                                if ctx_menu and ctx_menu.refresh then ctx_menu.refresh() end
                            end,
                        }
                    end,
                }
                return sub
            end,
        }
    end

    return items
end

return M
