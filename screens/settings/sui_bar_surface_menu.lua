-- sui_bar_surface_menu.lua — Simple UI
-- Background rows of the bars: colour, frame and opacity. `kind` is
-- "statusbar", "navbar", "titlebar" or "pagination".

local Backdrop    = require("infra/sui_backdrop")
local Config      = require("infra/sui_config")
local Refresh     = require("screens/settings/sui_settings_refresh")
local SUISettings = require("infra/sui_store")
local _           = require("infra/sui_i18n").translate

local BarSurface = {}

-- Refresh run after a bar surface setting changes: rebuilds the UI once
-- and updates the open menu so the new value shows immediately; the
-- wallpaper image is untouched.
local function barRefresh(plugin, ctx_menu)
    return function()
        Refresh.layout(plugin, { keep_wallpaper = true })
        ctx_menu.refresh()
    end
end

-- Background Opacity entry shared by the Wallpaper settings and each bar's
-- own settings. Every caller reads and writes the same stored strength
-- through the wallpaper module, so a change in one place shows in the
-- others. Available only while a wallpaper is active.
function BarSurface.backdropEntry(plugin, ctx_menu, opts)
    local SUIWallpaper  = require("features/sui_wallpaper")
    local extra_enabled = opts.enabled_func
    opts.enabled_func = function()
        return SUIWallpaper.isWallpaperActive() and (not extra_enabled or extra_enabled())
    end
    opts.refresh = barRefresh(plugin, ctx_menu)
    return Config.makeBackdropStrengthItem(opts)
end

-- Bars with a surface: the info text of their opacity dialog and the
-- condition that enables their menu entries, when they have either.
local BAR_MENU_SPECS = {
    statusbar  = {},
    navbar     = {},
    titlebar   = {
        info         = _("0% transparent, 100% solid. Applies across the full width of the title bar."),
        enabled_func = function() return require("screens/sui_titlebar").isEnabled() end,
    },
    pagination = {
        info         = _("0% transparent, 100% solid. Applies to the native page bar in Library, History, Collections and similar screens."),
        enabled_func = function() return SUISettings:nilOrTrue("simpleui_bar_pagination_visible") end,
    },
}

-- Opacity entry for one bar ("statusbar", "navbar", "titlebar" or
-- "pagination"), titled "Background Opacity" unless `title` is given.
function BarSurface.opacityItem(plugin, ctx_menu, kind, title)
    local WP, spec = require("features/sui_wallpaper"), BAR_MENU_SPECS[kind]
    return BarSurface.backdropEntry(plugin, ctx_menu, {
        title         = title or _("Background Opacity"),
        info          = spec.info,
        get           = function() return WP.getBarStrength(kind) end,
        set           = function(n) WP.setBarStrength(kind, n) end,
        default_value = Backdrop.SURFACE_DEFAULT[kind].strength,
        enabled_func  = spec.enabled_func,
    })
end

-- "Background" submenu of one bar: Color, Frame and Opacity. Color and
-- Frame always apply; opacity only over a wallpaper.
function BarSurface.surfaceMenu(plugin, ctx_menu, kind)
    local WP, spec = require("features/sui_wallpaper"), BAR_MENU_SPECS[kind]
    return Config.makeSurfaceMenu{
        surface               = WP.barSurface(kind),
        refresh               = barRefresh(plugin, ctx_menu),
        enabled_func          = spec.enabled_func,
        get_strength          = function() return WP.getBarStrength(kind) end,
        set_strength          = function(n) WP.setBarStrength(kind, n) end,
    }
end

return BarSurface
