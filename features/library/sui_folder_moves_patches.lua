-- sui_folder_moves_patches.lua — Simple UI
-- The cover chosen for a folder and its deep-search flag follow the folder and
-- the book when they are renamed, moved or deleted. The file manager reports
-- each of those to the collections, whose update functions are wrapped here.
-- Installed whether or not folder covers are on: the choices outlive them.

local HookState      = require("infra/sui_hook_state")
local CoverOverrides = require("features/library/sui_cover_overrides")
local Settings       = require("features/library/sui_foldercovers_settings")

local STATE = "_simpleui_folder_moves"

local M = {}

local function moveFolder(path, new_path)
    CoverOverrides.movePath(path, new_path)
    Settings.moveDeepSearch(path, new_path)
end

-- Collection function -> what it reports.
local ON_CHANGE = {
    updateItemsByPath = moveFolder,
    removeItemsByPath = function(path) moveFolder(path, nil) end,
    updateItem        = CoverOverrides.moveBook,
    updateItems       = function(files, new_path)
        for file in pairs(files) do
            CoverOverrides.moveBook(file, new_path .. "/" .. file:match("[^/]+$"))
        end
    end,
}

function M.install()
    local ReadCollection = require("readcollection")
    local state = HookState.acquire(ReadCollection, STATE)
    if not state then return end
    for key, onChange in pairs(ON_CHANGE) do
        local orig = ReadCollection[key]
        HookState.add(state, ReadCollection, key, function(rc, ...)
            onChange(...)
            return orig(rc, ...)
        end)
    end
end

return M
