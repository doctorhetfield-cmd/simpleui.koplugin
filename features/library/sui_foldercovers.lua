-- sui_foldercovers.lua — Simple UI
-- Folder cover art and book cover overlays for the library's grid and list
-- views. Public functions of the feature, and the install order of its parts.

local RasterCache  = require("infra/sui_raster_cache")
local CaptionStrip = require("features/library/sui_caption_strip_patches")
local CoverFinder  = require("features/library/sui_cover_finder")
local CoverWidgets = require("features/library/sui_cover_widgets")
local Dialog       = require("features/library/sui_folder_cover_dialog")
local FanCards     = require("features/library/sui_fan_cards")
local ItemCache    = require("features/library/sui_item_cache_patches")
local ListPatches  = require("features/library/sui_list_patches")
local Mosaic       = require("features/library/sui_mosaic_patches")
local Placeholder  = require("features/library/sui_placeholder_patches")
local Plan         = require("features/library/sui_folder_cover_plan")
local Settings     = require("features/library/sui_foldercovers_settings")

local M = {}

-- The settings are part of this module's public functions.
for name, value in pairs(Settings) do M[name] = value end

M.installPlaceholder   = Placeholder.install
M.uninstallPlaceholder = Placeholder.uninstall
M.resolveStyle         = Plan.resolveStyle
M.warmFolderListings   = Plan.warmFolderListings

-- Drops the cached item table of the file manager.
M.invalidateItemTableCache = ItemCache.invalidate

local function clearDrawings()
    RasterCache.clear()
    CoverWidgets.clearBadgeCache()
    FanCards.clear()
end

-- Drops everything cached about covers: listings, badges and drawn cards.
function M.invalidateCache()
    ItemCache.invalidate()
    clearDrawings()
end

-- Does nothing without KOReader's cover browser, or when already installed.
-- An error takes down what was installed and is raised again.
function M.install()
    local ok_bim, BookInfoManager = pcall(require, "bookinfomanager")
    if not ok_bim or not BookInfoManager then return end
    local ok, err = pcall(function()
        local MosaicMenuItem, strip = Mosaic.install(BookInfoManager)
        if not MosaicMenuItem then return end
        ItemCache.install()
        Dialog.install(BookInfoManager, M.invalidateCache)
        -- The captions are painted over everything else a cell shows.
        CaptionStrip.install(MosaicMenuItem, BookInfoManager, strip)
        ListPatches.install(BookInfoManager)
    end)
    if not ok then
        M.uninstall()
        error(err, 0)
    end
end

-- Restores every patched function and releases the caches.
function M.uninstall()
    ListPatches.uninstall()
    Dialog.uninstall()
    ItemCache.uninstall()
    -- The captions wrap the grid item's paintTo, so they are released first.
    CaptionStrip.uninstall()
    Mosaic.uninstall()
    CoverFinder.clearCache()
    CoverWidgets.clearLabelMetricsCache()
    clearDrawings()
end

return M
