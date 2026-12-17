-- sui_recent_folders.lua — Simple UI
-- The library folders opened most recently, newest first, and opening one of
-- them from any screen (the reader, a screen or the library).
--
-- Public API
-- ----------
--   RecentFolders.isEnabled()   -- off by default
--   RecentFolders.setEnabled(on)  -- turning it off forgets the recorded folders
--   RecentFolders.record(path)  -- called on every path change of the file manager
--   RecentFolders.list(limit)   -- existing folders, newest first, home folder left out
--   RecentFolders.open(path)    -- shows `path` in the library

local UIManager       = require("ui/uimanager")
local lfs             = require("libs/libkoreader-lfs")
local filemanagerutil = require("apps/filemanager/filemanagerutil")
local SUISettings     = require("infra/sui_store")
local VirtualPath     = require("features/library/sui_virtual_path")

local M = {}

local KEY        = "simpleui_recent_folders"
local ENABLED    = "simpleui_recent_folders_enabled"
-- Kept above the number shown so folders removed from disk leave room.
local MAX_STORED = 4

local function _homeDir()
    return (filemanagerutil.getHomeFolder():gsub("(.)/$", "%1"))
end

function M.isEnabled()
    return SUISettings:isTrue(ENABLED)
end

function M.setEnabled(on)
    if not on then SUISettings:delNoFlush(KEY) end
    SUISettings:set(ENABLED, on == true)
end

-- Moves `path` to the front of the list. The home folder and the virtual
-- library paths (author/series/tag browser, flat view) are left out. Written
-- without a flush: the plugin's FlushSettings handler persists it.
function M.record(path)
    if not M.isEnabled() then return end
    if type(path) ~= "string" or path == "" or VirtualPath.isVirtual(path) then return end
    if path == _homeDir() then return end
    local old = SUISettings:get(KEY) or {}
    if old[1] == path then return end
    local new = { path }
    for _, p in ipairs(old) do
        if #new >= MAX_STORED then break end
        if p ~= path then new[#new + 1] = p end
    end
    SUISettings:setNoFlush(KEY, new)
end

-- Up to `limit` recorded folders that still exist, newest first.
function M.list(limit)
    local home, out = _homeDir(), {}
    if not M.isEnabled() then return out end
    for _, p in ipairs(SUISettings:get(KEY) or {}) do
        if #out >= limit then break end
        if p ~= home and lfs.attributes(p, "mode") == "directory" then
            out[#out + 1] = p
        end
    end
    return out
end

-- Shows `path` in the library: goes to the Library first, which leaves the
-- reader or the open screen, then opens the folder.
function M.open(path)
    local QA     = require("features/sui_quickactions")
    local plugin = QA.resolveSimpleUIPlugin()
    if not plugin then return end
    local GroupActions = require("features/library/sui_group_actions")
    local RUI = package.loaded["apps/reader/readerui"]
    local from_reader = RUI and RUI.instance
    plugin:_navigate("home", plugin.ui, nil, false)
    if from_reader then
        -- Leaving the reader finishes the file manager on a scheduled tick;
        -- open the folder one beat later, as the router replays actions.
        UIManager:scheduleIn(0.05, function() GroupActions.openFolder(path) end)
    else
        GroupActions.openFolder(path)
    end
end

return M
