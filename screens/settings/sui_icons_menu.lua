-- sui_icons_menu.lua — Simple UI
-- Settings > Style > Icons.

local UIManager   = require("ui/uimanager")
local QA          = require("features/sui_quickactions")
local Refresh     = require("screens/settings/sui_settings_refresh")
local SUISettings = require("infra/sui_store")
local UI          = require("infra/sui_core")
local T           = require("ffi/util").template
local _           = require("infra/sui_i18n").translate

local Menu = {}

-- Icon Packs: installs a pack from a ZIP file and applies the installed ones.
local function makeIconPackItems(plugin)
    local IP    = require("features/sui_style")
    local items = {}

    -- ── Install zip ───────────────────────────────────────
    local function _installPackAndNotify(zip_path)
        local pack_name, err = IP.installZip(zip_path)
        if pack_name then
            UI.Notify.toast(string.format(
                    _("Pack \"%s\" installed.\nYou can now apply it from the list."),
                    pack_name), 4)
        else
            UI.Notify.toast(_("Error installing pack:") .. "\n" .. tostring(err), 5)
        end
    end

    items[#items + 1] = {
        text = _("Install pack from ZIP"),
        sub_item_table_func = function()
            local sub = {}
            local dir = IP.getPacksDir()
            if dir then
                sub[#sub + 1] = {
                    text = _("Browse…"),
                    keep_menu_open = true,
                    callback = function()
                        local AssetBrowser = require("engines/sui_asset_browser")
                        UIManager:show(AssetBrowser:new{
                            path            = dir,
                            -- No image format applies to a .zip archive, so there is
                            -- nothing to preview — skip the thumbnail column entirely.
                            extensions      = { zip = true },
                            show_thumbnails = false,
                            title           = _("Choose icon pack"),
                            onConfirm       = function(path) _installPackAndNotify(path) end,
                        })
                    end,
                    separator = true,
                }
            end

            local lfs  = require("libs/libkoreader-lfs")
            local zips = {}
            if dir and lfs.attributes(dir, "mode") == "directory" then
                for fname in lfs.dir(dir) do
                    if fname ~= "." and fname ~= ".." and fname:lower():match("%.zip$") then
                        zips[#zips + 1] = { name = fname, path = dir .. "/" .. fname }
                    end
                end
                table.sort(zips, function(a, b) return a.name:lower() < b.name:lower() end)
            end

            if #zips == 0 then
                sub[#sub + 1] = {
                    text    = T(_("No .zip files found.\nPlace .zip files in:\n%1"), dir or ""),
                    is_note = true,
                }
            else
                for _i, z in ipairs(zips) do
                    local _z = z
                    sub[#sub + 1] = {
                        text     = _z.name,
                        callback = function() _installPackAndNotify(_z.path) end,
                    }
                end
            end
            return sub
        end,
        separator = true,
    }

    -- ── Pack list ─────────────────────────────────────────
    local packs = IP.listPacks()
    if #packs == 0 then
        items[#items + 1] = {
            text    = _("No packs found.") .. "\n"
                      .. _("Place a folder or .zip in:") .. "\n"
                      .. (IP.getPacksDir() or ""),
            is_note = true,
        }
    else
        for _i, pack in ipairs(packs) do
            local _pack = pack
            items[#items + 1] = {
                text     = _pack.name,
                callback = function()
                    local result, err = IP.applyPack(_pack.path)
                    if result then
                        IP.reapplyIcons(plugin)
                        UI.Notify.toast(string.format(
                                _("Pack \"%s\" applied.\n%d icons replaced."),
                                _pack.name, result.applied))
                    else
                        UI.Notify.toast(_("Error applying pack:") .. "\n" .. tostring(err), 5)
                    end
                end,
            }
        end
    end

    return items
end

-- Style > Icons > Icon Presets.
local function makeIconPresetItems(plugin, ctx_menu)
    local ACTIVE_KEY = "simpleui_icon_active_preset"
    local store      = require("features/sui_presets").icons

    -- Applying one redraws every live screen, so it runs under a notice.
    local function applyPreset(name)
        local ok = UI.applyPresetWithNotice(function()
            if not store.apply(name, QA) then return false end
            SUISettings:set(ACTIVE_KEY, name)
            return true
        end, function() require("features/sui_style").reapplyIcons(plugin) end)
        if not ok then
            UI.Notify.toast(string.format(_("Preset \"%s\" not found."), name), 2)
        end
    end

    local presets = {}
    for _i, name in ipairs(store.listNames()) do
        presets[#presets + 1] = {
            text         = name,
            radio        = true,
            checked_func = function() return SUISettings:get(ACTIVE_KEY) == name end,
            callback     = function() applyPreset(name) end,
        }
    end
    return require("features/sui_preset_menu").makeItems{
        store          = store,
        active_key     = ACTIVE_KEY,
        select_item    = {
            text           = _("Select Preset"),
            enabled        = #presets > 0,
            sub_item_table = presets,
            separator      = true,
        },
        save_title     = _("Save icon preset"),
        overwrite_text = function(name)
            return string.format(_("Overwrite preset \"%s\" with the current icon settings?"), name)
        end,
        on_change      = ctx_menu.refresh,
    }
end

function Menu.items(plugin, ctx_menu)
    return {
        -- ── System Icons ──────────────────────────────────────────
        {
            text_func = function()
                local ok_ss, SUIStyle = pcall(require, "features/sui_style")
                if not ok_ss or not SUIStyle then return _("System Icons") end
                local has_custom = false
                for _, s in ipairs(SUIStyle.SLOTS) do
                    if s.group ~= "sui_qa_defaults" and SUIStyle.getIcon(s.id) ~= nil then
                        has_custom = true
                        break
                    end
                end
                return _("System Icons") .. (has_custom and "  \u{270E}" or "")
            end,
            sui_build = function(ctx, _item)
                local SUIWindow = require("engines/sui_window")
                return SUIWindow.ListRow{
                    title        = type(_item.text_func) == "function" and _item.text_func() or _item.text,
                    inner_w      = ctx.inner_w,
                    show_chevron = true,
                    on_tap       = function()
                        local SUIStyle = require("features/sui_style")
                        if SUIStyle.sui_build_system_icons then SUIStyle.sui_build_system_icons(plugin, ctx_menu, ctx) end
                    end
                }
            end,
        },
        -- ── Quick Actions Icons ────────────────────────────────────
        {
            text_func = function()
                return _("Quick Actions Icons") .. (QA.hasCustomIcons() and "  \u{270E}" or "")
            end,
            sui_build = function(ctx, _item)
                local SUIWindow = require("engines/sui_window")
                return SUIWindow.ListRow{
                    title        = type(_item.text_func) == "function" and _item.text_func() or _item.text,
                    inner_w      = ctx.inner_w,
                    show_chevron = true,
                    on_tap       = function()
                        QA.sui_build_qa_icons(plugin, ctx_menu, ctx)
                    end
                }
            end,
        },
        -- ── Icon Packs ────────────────────────────────────────────
        {
            text = _("Icon Packs"),
            sub_item_table_func = function() return makeIconPackItems(plugin) end,
            separator = true,
        },
        -- ── Icon Presets ──────────────────────────────────────────
        {
            text = _("Icon Presets"),
            sub_item_table_func = function() return makeIconPresetItems(plugin, ctx_menu) end,
            separator = true,
        },
        -- ── Night mode colours ────────────────────────────────────
        {
            text         = _("Don't Invert Colored Icons in Night Mode"),
            checked_func = function() return require("features/sui_style").keepIconColorsInNight() end,
            keep_menu_open = true,
            callback = function()
                local SUIStyle = require("features/sui_style")
                SUIStyle.setKeepIconColorsInNight(not SUIStyle.keepIconColorsInNight())
                Refresh.layout(plugin)
            end,
        },
    }
end

return Menu
