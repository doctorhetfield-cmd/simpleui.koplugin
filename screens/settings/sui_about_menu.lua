-- sui_about_menu.lua — Simple UI
-- Settings > About.

local UIManager   = require("ui/uimanager")
local Config      = require("infra/sui_config")
local Dialogs     = require("features/dialogs/sui_dialogs")
local SUISettings = require("infra/sui_store")
local UI          = require("infra/sui_core")
local _           = require("infra/sui_i18n").translate

local Menu = {}

function Menu.items(_plugin, ctx_menu)
    local _plugin_dir = require("infra/sui_paths").getPluginDirNoSlash()
    local ok, Meta = pcall(dofile, _plugin_dir .. "/_meta.lua")
    if not ok or type(Meta) ~= "table" then Meta = {} end
    return {
        {
            text           = string.format(_("Version: %s"), Meta.version or "?"),
            keep_menu_open = true,
            callback       = function() end,
        },
        {
            text           = string.format(_("Author: %s"), Meta.author or "?"),
            keep_menu_open = true,
            callback       = function() end,
        },
        {
            text           = _("Automatic Update Check"),
            checked_func   = function()
                return SUISettings:isTrue("simpleui_updater_auto_check")
            end,
            keep_menu_open = true,
            callback       = function()
                SUISettings:set("simpleui_updater_auto_check",
                    not SUISettings:isTrue("simpleui_updater_auto_check"))
            end,
        },
        {
            text      = _("Check for Updates"),
            callback  = function()
                local ok_upd, Updater = pcall(require, "infra/sui_updater")
                if not ok_upd then
                    UI.Notify.toast(_("Updater module not found."), 4)
                    return
                end
                Updater.checkForUpdates()
            end,
        },
        {
            text                = _("Backup & Restore"),
            -- Built lazily so the scope chooser closures are only allocated
            -- when the user actually opens this submenu, like every other
            -- sub_item_table_func above.
            sub_item_table_func = function()
                return require("features/sui_backup").makeMenuItems(ctx_menu)
            end,
        },
        {
            text      = _("Factory Reset"),
            separator = true,
            callback  = function()
                                    Dialogs.confirm{
                    text        = _("This will delete all Simple UI settings and restart KOReader.\nAre you sure?"),
                    ok_text     = _("Delete Settings"),
                    cancel_text = _("Cancel"),
                    ok_callback = function()
                        local keys_to_delete = {}
                        for k, _ in SUISettings:iterateKeys() do
                            keys_to_delete[#keys_to_delete + 1] = k
                        end
                        for _, k in ipairs(keys_to_delete) do
                            SUISettings:del(k)
                        end
                        SUISettings:flush()

                        Config.setStartWithHomescreen(false)
                        UIManager:restartKOReader()
                    end,
                }
            end,
        },
    }
end

return Menu
