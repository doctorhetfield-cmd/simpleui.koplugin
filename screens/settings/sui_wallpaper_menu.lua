-- sui_wallpaper_menu.lua — Simple UI
-- Settings > Home Screen > Wallpaper.

local UIManager  = require("ui/uimanager")
local Backdrop   = require("infra/sui_backdrop")
local BarSurface = require("screens/settings/sui_bar_surface_menu")
local Refresh    = require("screens/settings/sui_settings_refresh")
local _          = require("infra/sui_i18n").translate

local Menu = {}

function Menu.items(plugin, ctx_menu)
    local SUIWallpaper = require("features/sui_wallpaper")

    local function strengthItem(opts)
        return BarSurface.backdropEntry(plugin, ctx_menu, opts)
    end

    -- Wallpaper tint entry (0–99 %, no tint by default).
    local function tintItem(opts)
        opts.default_value = 0
        opts.value_max     = SUIWallpaper.TINT_MAX
        opts.format        = function(strength) return strength .. "%" end
        return strengthItem(opts)
    end

    -- Image option that rebuilds the wallpaper when toggled.
    local function imageToggleItem(text, get, set)
        return {
            text           = text,
            enabled_func   = SUIWallpaper.styleGetWallpaperEnabled,
            checked_func   = get,
            keep_menu_open = true,
            callback       = function()
                set(not get())
                Refresh.layout(plugin)
            end,
        }
    end

    local function selectWallpaperItems()
        local items = {
            {
                text           = _("Browse…"),
                keep_menu_open = true,
                separator      = true,
                callback       = function()
                    local AssetBrowser = require("engines/sui_asset_browser")
                    UIManager:show(AssetBrowser:new{
                        path       = SUIWallpaper.styleGetWallpapersDir(),
                        extensions = SUIWallpaper.SUPPORTED_WALLPAPER_EXTS,
                        title      = _("Choose wallpaper"),
                        onConfirm  = function(path)
                            SUIWallpaper.styleSetWallpaper(path)
                            Refresh.layout(plugin)
                        end,
                    })
                end,
            },
        }
        for _i, wp in ipairs(SUIWallpaper.styleScanWallpapers()) do
            local _wp = wp
            items[#items + 1] = {
                text_func      = function() return _wp.label end,
                radio          = true,
                checked_func   = function() return SUIWallpaper.styleGetWallpaper() == _wp.path end,
                keep_menu_open = true,
                callback       = function()
                    SUIWallpaper.styleSetWallpaper(_wp.path)
                    Refresh.layout(plugin)
                end,
            }
        end
        local note = _("Place images in:") .. "\n" .. SUIWallpaper.styleGetWallpapersDir()
        if #items == 1 then note = _("No wallpapers found.") .. "\n" .. note end
        items[#items + 1] = { text = note, is_note = true }
        return items
    end

    -- Ordered as: source → image rendering and tint → opacity of the
    -- surfaces over the wallpaper.
    local function imageItems()
        return {
            imageToggleItem(_("Stretch to fill screen"),
                SUIWallpaper.styleGetWallpaperStretch, SUIWallpaper.styleSetWallpaperStretch),
            imageToggleItem(_("Auto-rotate"),
                SUIWallpaper.styleGetWallpaperAutoRotate, SUIWallpaper.styleSetWallpaperAutoRotate),
            imageToggleItem(_("Invert in Night Mode"),
                SUIWallpaper.styleGetWallpaperInvertNight, SUIWallpaper.styleSetWallpaperInvertNight),
            tintItem({
                title = _("Lighten"),
                info  = _("Fades the wallpaper towards white to improve text readability."),
                get   = SUIWallpaper.styleGetWallpaperLighten,
                set   = SUIWallpaper.styleSetWallpaperLighten,
            }),
            tintItem({
                title = _("Darken"),
                info  = _("Fades the wallpaper towards black."),
                get   = SUIWallpaper.styleGetWallpaperDarken,
                set   = SUIWallpaper.styleSetWallpaperDarken,
            }),
        }
    end

    local function surfaceOpacityItems()
        return {
            strengthItem({
                title         = _("Home Screen"),
                info          = _("Scrim over the wallpaper on the Home Screen and Custom Screens. 0% shows the wallpaper, 100% hides it."),
                get           = SUIWallpaper.getHomeStrength,
                set           = SUIWallpaper.setHomeStrength,
                default_value = Backdrop.STRENGTH_MIN,
            }),
            strengthItem({
                title         = _("Library/History/Collections"),
                info          = _("Scrim over the wallpaper in Library, History and Collections. 0% shows the wallpaper, 100% hides it."),
                get           = SUIWallpaper.getLibraryStrength,
                set           = SUIWallpaper.setLibraryStrength,
                default_value = Backdrop.STRENGTH_MAX,
            }),
            BarSurface.opacityItem(plugin, ctx_menu, "statusbar", _("Status Bar Opacity")),
            BarSurface.opacityItem(plugin, ctx_menu, "titlebar", _("Title Bar Opacity")),
            BarSurface.opacityItem(plugin, ctx_menu, "pagination", _("Pagination Bar Opacity")),
            BarSurface.opacityItem(plugin, ctx_menu, "navbar", _("Navigation Bar Opacity")),
        }
    end

    return {
        {
            text           = _("Enable Wallpaper"),
            checked_func   = SUIWallpaper.styleGetWallpaperEnabled,
            keep_menu_open = true,
            separator      = true,
            callback       = function()
                SUIWallpaper.styleSetWallpaperEnabled(not SUIWallpaper.styleGetWallpaperEnabled())
                Refresh.layout(plugin)
            end,
        },
        {
            text                = _("Select Wallpaper"),
            enabled_func        = SUIWallpaper.styleGetWallpaperEnabled,
            sub_item_table_func = selectWallpaperItems,
        },
        {
            text                = _("Display"),
            enabled_func        = SUIWallpaper.styleGetWallpaperEnabled,
            sub_item_table_func = imageItems,
        },
        {
            text                = _("Surface Opacity"),
            enabled_func        = SUIWallpaper.isWallpaperActive,
            sub_item_table_func = surfaceOpacityItems,
        },
    }
end

return Menu
