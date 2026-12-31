-- sui_library_patches.lua — SimpleUI
-- The library feature layer: folder covers, generated covers, finished
-- books, series grouping, metadata providers and the author/series browser.
-- Installed after the navigation core and below the wallpaper and the file
-- chooser hooks of the first layout, in this order, each feature over the
-- previous: several wrap the same FileChooser functions. A hook is restored
-- only while it is the outermost, so features are undone in reverse order.

local logger = require("logger")

local M = {}

local function logFailure(name, err)
    logger.warn("simpleui: library feature failed:", name, err)
end

-- The feature module `name`, or nil when it does not load.
local function load(name)
    local ok, mod = pcall(require, "features/library/" .. name)
    if ok then return mod end
    logFailure(name, mod)
end

-- Runs one install or uninstall step of `name`; a failure leaves the others
-- unaffected.
local function run(name, step)
    local ok, err = pcall(step)
    if not ok then logFailure(name, err) end
end

-- Installs the library features that are enabled.
function M.install()
    -- What is chosen per folder follows renamed, moved and deleted folders.
    local FolderMoves = load("sui_folder_moves_patches")
    if FolderMoves then run("sui_folder_moves_patches", FolderMoves.install) end
    -- Folder covers are installed only when the feature is enabled to avoid
    -- wrapping MosaicMenuItem.update unconditionally, which would hide the
    -- BookInfoManager upvalue from code that locates it by upvalue lookup.
    local FC = load("sui_foldercovers")
    if FC then
        if FC.isEnabled() then run("sui_foldercovers", FC.install) end
        -- Generated cover for books without one — independent of the toggle above.
        run("sui_foldercovers", FC.installPlaceholder)
    end
    -- Finished-books mode for the file browser — also independent of the toggle.
    local FB = load("sui_finished_books")
    if FB then run("sui_finished_books", FB.install) end
    -- Optional hiding of shell scripts in the file browser.
    local HSC = load("sui_hide_scripts_patches")
    if HSC then run("sui_hide_scripts_patches", HSC.install) end
    -- Series grouping (books grouped inline inside a real folder) is a
    -- separate module from folder covers — installed unconditionally;
    -- it checks SG.isEnabled() internally before doing anything.
    local SG = load("sui_series_grouping")
    if SG then run("sui_series_grouping", SG.install) end
    -- External metadata providers (e.g. companion reader plugins storing
    -- their own document metadata) — installed unconditionally; the patch
    -- itself is a no-op for any file none of its sources recognizes.
    -- Idempotent, so a relayer installs it again harmlessly.
    local MP = load("sui_metadata_providers")
    if MP then run("sui_metadata_providers", MP.install) end
    -- Virtual author/series browser — installed only when the feature is enabled
    -- in settings (default: on). When disabled, FileChooser is left unpatched so
    -- other code that customises the same widget can run unobstructed.
    local BM = load("sui_library_browse")
    if BM and BM.isEnabled() then run("sui_library_browse", BM.install) end
end

-- Undoes the library features in reverse install order. The metadata
-- providers and the folder moves wrap no function another feature wraps and
-- are left in place.
function M.uninstallLayers()
    local function undo(name, step)
        local mod = package.loaded["features/library/" .. name]
        if mod then run(name, mod[step or "uninstall"]) end
    end
    undo("sui_library_browse")
    undo("sui_series_grouping")
    undo("sui_hide_scripts_patches")
    undo("sui_finished_books")
    undo("sui_foldercovers", "uninstallPlaceholder")
    undo("sui_foldercovers")
end

return M
