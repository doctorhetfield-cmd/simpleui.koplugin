-- sui_patches.lua — SimpleUI
-- Orchestrates the patches applied to KOReader classes on plugin load. Each
-- patch lives in its own file with install/uninstall. Layers, from the
-- bottom: the navigation core (PATCHES), the library features
-- (sui_library_patches), the file chooser hooks of the first layout, and the
-- wallpaper over everything.
-- teardownAll() restores every original function in the reverse order.

local UIManager = require("ui/uimanager")
local Config    = require("infra/sui_config")
local CoverTransition = require("features/sui_cover_transition")
local NativeDialogPatches = require("features/dialogs/sui_native_dialog_patches")
local BookStatusPatches = require("features/library/sui_book_status_patches")
local HistoryPatches = require("features/library/sui_history_patches")
local WallpaperPatch = require("features/sui_wallpaper_patch")
local StylePatches = require("features/sui_style_patches")
local BoundsDebug = require("infra/patches/sui_bounds_debug_patches")
local NavState = require("infra/patches/sui_nav_state")
local Menus = require("infra/patches/sui_menus_patches")
local ReaderReturn = require("infra/patches/sui_reader_return_patches")
local FileManagerPatches = require("infra/patches/sui_filemanager_patches")
local WindowSteps = require("infra/patches/sui_window_steps_patches")
local LibraryPatches = require("features/library/sui_library_patches")

local M = {}

-- Install order of the navigation core. Teardown runs it in reverse.
local PATCHES = {
    FileManagerPatches, Menus, HistoryPatches, WindowSteps, ReaderReturn,
    BookStatusPatches, NativeDialogPatches, StylePatches, BoundsDebug,
}

-- Turning a library feature on or off at runtime takes down the layers
-- above the library and the library itself, then puts them back in order
-- (relayerLibrary): a hook is restored only while it is the outermost.

-- Releases the hooks installed over the library features: the wallpaper and
-- the file chooser hooks of the first layout. Returns true when the latter
-- were installed.
local function _releaseUpperLayers(plugin)
    WallpaperPatch.uninstall(plugin)
    return FileManagerPatches.uninstallNavbar(plugin)
end

-- Runs `change` (turning a library feature on or off) with the library and the
-- layers above it taken down, then reinstalls them in order.
function M.relayerLibrary(change)
    local plugin = NavState.live_plugin or M
    local had_fc_navbar = _releaseUpperLayers(plugin)
    LibraryPatches.uninstallLayers()
    local ok, err = pcall(change)
    LibraryPatches.install()
    if had_fc_navbar then FileManagerPatches.installFileChooserNavbar(plugin) end
    WallpaperPatch.install(plugin)
    if not ok then error(err, 0) end
end

function M.installAll(plugin)
    UIManager._simpleui_exiting = nil
    for _i, patch in ipairs(PATCHES) do patch.install(plugin) end
    -- Register the tab icon step in the shared menu hooks so system icon
    -- overrides survive menu rebuilds (FM and Reader).
    local ok_ss, SUIStyle = pcall(require, "features/sui_style")
    if ok_ss and SUIStyle then
        pcall(SUIStyle.installTabIconPatch)
    end
    local ok_mh, MenuHide = pcall(require, "features/sui_menu_hide")
    if ok_mh and MenuHide then
        pcall(MenuHide.install)
    end
    LibraryPatches.install()
    -- Wallpaper in FM and fullscreen overlay surfaces.
    WallpaperPatch.install(plugin)

    -- ------------------------------------------------------------------
    -- Reader-only patches.
    --
    -- installAll runs once per SimpleUIPlugin instantiation, and KOReader
    -- instantiates one plugin per host UI — both the FileManager AND the
    -- ReaderUI call SimpleUIPlugin:init() (hence installAll) separately.
    -- wireReaderMenuFMTab / patchReloadDocument only make sense when
    -- plugin.ui is a ReaderUI, so guard on plugin.ui.document, a field
    -- only ReaderUI instances have (FileManager has no .document).
    --
    -- The reader's "File browser" tab callback closes the reader directly,
    -- bypassing _prepareReaderClose (which sets readerui.tearing_down), so
    -- both hooks are required for a clean return to the Homescreen.
    -- ------------------------------------------------------------------
    if plugin.ui and plugin.ui.document then
        ReaderReturn.wireReaderMenuFMTab(plugin, plugin.ui)
        ReaderReturn.patchReloadDocument(plugin, plugin.ui)
        ReaderReturn.wireReaderHomeKey(plugin, plugin.ui)
    end
end

function M.teardownAll(plugin)
    -- The layers above the library and the library features wrap the same
    -- functions as the patches below, so they are undone first.
    _releaseUpperLayers(plugin)
    LibraryPatches.uninstall()

    -- Cover Transition holds no monkey-patch of its own, but it can have a
    -- widget on screen or a pending auto-close timer at teardown time.
    pcall(CoverTransition.close)

    for i = #PATCHES, 1, -1 do PATCHES[i].uninstall(plugin) end

    -- Restore the FM and Reader menu methods and drop every registered step.
    local MenuHooks = package.loaded["infra/sui_menu_hooks"]
    if MenuHooks then MenuHooks.uninstall() end

    -- Clear transient close-path flag.
    plugin._closing_via_gesture = nil

    -- Reset module-level state so a re-enable cycle starts clean.
    NavState.reset()
    Config.reset()

    local Registry = package.loaded["modules/sui_moduleregistry"]
    if Registry then Registry.invalidate() end
end

return M
