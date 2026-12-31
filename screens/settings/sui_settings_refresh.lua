-- sui_settings_refresh.lua — Simple UI
-- Redraws shared by the settings menus: each one brings what is on screen up
-- to date after a setting changed.

local UIManager = require("ui/uimanager")
local UI        = require("infra/sui_core")

local Refresh = {}

local function getFileManager()
    local FM = package.loaded["apps/filemanager/filemanager"]
    return FM and FM.instance
end

-- The Home Screen.
function Refresh.homeScreen()
    local HS = package.loaded["screens/sui_homescreen"]
    if HS then HS.refreshNow() end
end

-- The library view.
function Refresh.library()
    local fm = getFileManager()
    if fm and fm.file_chooser then
        fm._navbar_suppress_path_change = true
        fm.file_chooser:refreshPath()
        fm._navbar_suppress_path_change = nil
    end
end

-- The title bars of the library and of the pages above it.
function Refresh.titleBars()
    local fm = getFileManager()
    require("screens/sui_titlebar").reapplyAll(fm, UI.getWindowStack())
    if fm then UIManager:setDirty(fm[1], "ui") end
end

-- Every screen, with its bars and wallpaper. Pass `{ keep_wallpaper = true }`
-- when the wallpaper image is unchanged.
function Refresh.layout(plugin, opts)
    plugin:_rewrapAllWidgets()
    local WallpaperPatch = package.loaded["features/sui_wallpaper_patch"]
    if WallpaperPatch then
        for _i, entry in ipairs(UI.getWindowStack() or {}) do
            if entry.widget and entry.widget._navbar_injected then
                pcall(WallpaperPatch.injectWallpaperIntoFullscreenWidget, entry.widget)
            end
        end
    end
    local ScreenEngine = package.loaded["engines/sui_screen_engine"]
    if ScreenEngine then ScreenEngine.rebuildAllLayouts(opts) end
    local fm = getFileManager()
    if fm then
        fm._navbar_inner = nil
        pcall(function() fm:setupLayout() end)
        UIManager:setDirty(fm, "ui")
    end
end

return Refresh
