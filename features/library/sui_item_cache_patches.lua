-- sui_item_cache_patches.lua — Simple UI
-- Keeps the last folder listing of the file manager, so that showing the same
-- folder again reads no file, and leaves the count of folder rows to the cover
-- finder.

local lfs         = require("libs/libkoreader-lfs")
local FileChooser = require("ui/widget/filechooser")
local HookState   = require("infra/sui_hook_state")
local CoverFinder = require("features/library/sui_cover_finder")

local M = {}

-- Single-entry item-table cache for FileChooser:genItemTableFromPath.
-- Encodes path + mtime + collate settings in the key so stale entries are
-- evicted automatically when anything that affects the list changes.
-- Disabled for access-time collate (directory mtime never reflects reads).
local _itc = nil

local STATE = "_simpleui_fc_item_cache"

-- Drops the cached item table.
function M.invalidate() _itc = nil end

local function _itc_key(path, fc)
    local mtime = lfs.attributes(path, "modification") or 0
    return path .. "\0" .. mtime .. "\0"
        .. CoverFinder.listingSignature(fc) .. "\0"
        .. CoverFinder.statusFilterSignature(fc)
end

function M.install()
    local state = HookState.acquire(FileChooser, STATE)
    if not state then return end

    -- Invalidate when a book's status/props change so sort position stays correct.
    local ok_bl, BookList = pcall(require, "ui/widget/booklist")
    if ok_bl and BookList and BookList.setBookInfoCacheProperty then
        local orig_setBookInfoCacheProperty = BookList.setBookInfoCacheProperty
        HookState.add(state, BookList, "setBookInfoCacheProperty", function(file, prop_name, prop_value)
            M.invalidate()
            CoverFinder.clearListings()
            return orig_setBookInfoCacheProperty(file, prop_name, prop_value)
        end)
    end

    -- Folder rows of the library take their count from the cover finder, once drawn.
    local orig_getMenuItemMandatory = FileChooser.getMenuItemMandatory
    HookState.add(state, FileChooser, "getMenuItemMandatory", function(fc, item, collate)
        if collate or fc.name ~= "filemanager" then
            return orig_getMenuItemMandatory(fc, item, collate)
        end
        return CoverFinder.deferFolderMandatory(fc, item)
    end)

    local _orig_genItemTableFromPath = FileChooser.genItemTableFromPath

    HookState.add(state, FileChooser, "genItemTableFromPath", function(fc, path)
        -- Bypass for non-FM instances and for _dummy=true cover-collection calls.
        if fc._dummy or fc.name ~= "filemanager" then
            return _orig_genItemTableFromPath(fc, path)
        end
        CoverFinder.newListing()
        -- access-time collate: mtime never changes on read — disable the cache.
        if (G_reader_settings:readSetting("collate") or "strcoll") == "access" then
            _itc = nil
            return _orig_genItemTableFromPath(fc, path)
        end
        local key = _itc_key(path, fc)
        if _itc and _itc.key == key then return _itc.t, _itc.readable end
        -- Second value is the folder readability flag the caller uses to warn.
        local result, readable = _orig_genItemTableFromPath(fc, path)
        -- Don't cache virtual series views: their synthetic path has no reliable mtime.
        if not (result and result._sg_is_series_view) then
            _itc = { key = key, t = result, readable = readable }
        else
            _itc = nil
        end
        return result, readable
    end)
end

function M.uninstall()
    HookState.release(FileChooser, STATE)
    _itc = nil
end

return M
