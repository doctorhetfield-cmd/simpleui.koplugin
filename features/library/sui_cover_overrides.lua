-- sui_cover_overrides.lua — Simple UI
-- Single source of truth for "the user manually picked this book as the
-- cover for this folder/group", shared by plain folders, in-folder series
-- groups and virtual author/series/tag leaves in one settings-backed table.
--
-- Keys are whatever the caller uses to identify a group: a real directory
-- path, a virtual path (see sui_virtual_path), or a series-group synthetic
-- path. The override store doesn't care which — it's just a string key.
--
-- Public API
-- ----------
--   CoverOverrides.get(key, validate)  -- validate: check file still exists on disk
--   CoverOverrides.set(key, book_path)
--   CoverOverrides.clear(key)
--   CoverOverrides.movePath(path, new_path)  -- a folder moved; nil new_path: deleted
--   CoverOverrides.moveBook(file, new_file)  -- a book moved
--   CoverOverrides.invalidateGridItem(menu, key)  -- force a repaint of one cell

local lfs         = require("libs/libkoreader-lfs")
local Paths       = require("infra/sui_paths")
local SUISettings = require("infra/sui_store")

local CoverOverrides = {}

local SETTINGS_KEY = "simpleui_fc_covers"

local _cache = nil -- loaded lazily, mutated in place, saved on every write

local function store()
    if not _cache then
        _cache = SUISettings:readSetting(SETTINGS_KEY) or {}
    end
    return _cache
end

-- Returns the overridden book path for `key`, or nil if there is none (or
-- it no longer points at a real file, when validate is true).
function CoverOverrides.get(key, validate)
    local book_path = store()[key]
    if not book_path then return nil end
    if validate and lfs.attributes(book_path, "mode") ~= "file" then
        return nil
    end
    return book_path
end

function CoverOverrides.set(key, book_path)
    local t = store()
    t[key] = book_path
    SUISettings:saveSetting(SETTINGS_KEY, t)
end

function CoverOverrides.clear(key)
    local t = store()
    if t[key] == nil then return end
    t[key] = nil
    SUISettings:saveSetting(SETTINGS_KEY, t)
end

-- Replaces every entry through `change(key, book_path) -> new_key, new_path`
-- (nil new_key drops it) and saves when one changed.
local function rewrite(change)
    local t, moved = store(), {}
    for key, book_path in pairs(t) do
        local new_key, new_path = change(key, book_path)
        if new_key ~= key or new_path ~= book_path then
            moved[#moved + 1] = { key, new_key, new_path }
        end
    end
    if #moved == 0 then return end
    for _i, m in ipairs(moved) do t[m[1]] = nil end
    for _i, m in ipairs(moved) do
        if m[2] then t[m[2]] = m[3] end
    end
    SUISettings:saveSetting(SETTINGS_KEY, t)
end

-- Entries of the folder `path`, of what is inside it and of the books chosen
-- from it follow it to `new_path`, or are dropped when `new_path` is nil.
function CoverOverrides.movePath(path, new_path)
    rewrite(function(key, book_path)
        local inside = Paths.rebase(key, path, path) or Paths.rebase(book_path, path, path)
        if not new_path then return not inside and key or nil, book_path end
        return Paths.rebase(key, path, new_path) or key, Paths.rebase(book_path, path, new_path) or book_path
    end)
end

-- Entries that chose the book `file` follow it to `new_file`.
function CoverOverrides.moveBook(file, new_file)
    rewrite(function(key, book_path)
        return key, book_path == file and new_file or book_path
    end)
end

-- Clears the "already painted" flag on the grid cell for `key` and asks the
-- menu to redraw — used right after set()/clear() so the new cover shows
-- immediately instead of waiting for the next full list rebuild.
function CoverOverrides.invalidateGridItem(menu, key)
    if not menu or not menu.layout then return end
    for _, row in ipairs(menu.layout) do
        for _, item in ipairs(row) do
            if item._foldercover_processed and item.entry and item.entry.path == key then
                item._foldercover_processed = false
            end
        end
    end
    menu:updateItems(1, true)
end

return CoverOverrides
