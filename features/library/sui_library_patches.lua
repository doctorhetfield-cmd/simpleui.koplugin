-- sui_library_patches.lua — SimpleUI
-- The library feature layer: folder covers, generated covers, finished
-- books, series grouping, metadata providers and the author/series browser.
-- Installed after the navigation core and below the wallpaper and the file
-- chooser hooks of the first layout, in this order, each feature over the
-- previous: several wrap the same FileChooser functions. A hook is restored
-- only while it is the outermost, so features are undone in reverse order.

local M = {}

-- Installs the library features that are enabled.
function M.install()
    -- Folder covers are installed only when the feature is enabled to avoid
    -- wrapping MosaicMenuItem.update unconditionally, which would hide the
    -- BookInfoManager upvalue from code that locates it by upvalue lookup.
    local ok_fc, FC = pcall(require, "features/library/sui_foldercovers")
    if ok_fc and FC and FC.isEnabled() then
        pcall(FC.install)
    end
    -- Generated cover for books without one — independent of the toggle above.
    if ok_fc and FC then pcall(FC.installPlaceholder) end
    -- Finished-books mode for the file browser — also independent of the toggle.
    local ok_fb, FB = pcall(require, "features/library/sui_finished_books")
    if ok_fb and FB then pcall(FB.install) end
    -- Optional hiding of shell scripts in the file browser.
    local ok_hsc, HSC = pcall(require, "features/library/sui_hide_scripts_patches")
    if ok_hsc and HSC then pcall(HSC.install) end
    -- Series grouping (books grouped inline inside a real folder) is a
    -- separate module from folder covers — installed unconditionally;
    -- it checks SG.isEnabled() internally before doing anything.
    local ok_sg, SG = pcall(require, "features/library/sui_series_grouping")
    if ok_sg and SG then
        pcall(SG.install)
    end
    -- External metadata providers (e.g. companion reader plugins storing
    -- their own document metadata) — installed unconditionally; the patch
    -- itself is a no-op for any file none of its sources recognizes.
    -- Idempotent, so a relayer installs it again harmlessly.
    local ok_mp, MP = pcall(require, "features/library/sui_metadata_providers")
    if ok_mp and MP then
        pcall(MP.install)
    end
    -- Virtual author/series browser — installed only when the feature is enabled
    -- in settings (default: on). When disabled, FileChooser is left unpatched so
    -- other code that customises the same widget can run unobstructed.
    local ok_bm, BM = pcall(require, "features/library/sui_library_browse")
    if ok_bm and BM and BM.isEnabled() then pcall(BM.install) end
end

-- Undoes the library features in reverse install order. The metadata
-- providers wrap no function another feature wraps and are left in place.
function M.uninstallLayers()
    local BM = package.loaded["features/library/sui_library_browse"]
    if BM then pcall(BM.uninstall) end
    local SG = package.loaded["features/library/sui_series_grouping"]
    if SG then pcall(SG.uninstall) end
    local HSC = package.loaded["features/library/sui_hide_scripts_patches"]
    if HSC then pcall(HSC.uninstall) end
    local FB = package.loaded["features/library/sui_finished_books"]
    if FB then pcall(FB.uninstall) end
    local FC = package.loaded["features/library/sui_foldercovers"]
    if FC then
        pcall(FC.uninstallPlaceholder)
        pcall(FC.uninstall)
    end
end

-- Undoes the whole layer: the features, the browser state and the metadata
-- providers.
function M.uninstall()
    M.uninstallLayers()
    local BM = package.loaded["features/library/sui_library_browse"]
    if BM then pcall(BM.reset) end
    local MP = package.loaded["features/library/sui_metadata_providers"]
    if MP then pcall(MP.uninstall) end
end

return M
