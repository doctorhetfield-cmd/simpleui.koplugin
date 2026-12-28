-- sui_launcher_store.lua — Simple UI
-- The Launcher's saved list, in the person's order. An entry is
-- { type = "plugin"|"action", key, title, glyph?, label?, icon? }:
-- title and glyph are captured when added, label and icon are overrides.

local SUISettings = require("infra/sui_store")

local Store = {}

Store.KEY = "simpleui_launcher_items"

local TYPES = { plugin = true, action = true }

local function copy(entry)
    local out = {}
    for k, v in pairs(entry) do out[k] = v end
    return out
end

local function find(entries, etype, key)
    for i, entry in ipairs(entries) do
        if entry.type == etype and entry.key == key then return i, entry end
    end
end

--- Returns a fresh copy of the list, without malformed or repeated entries.
function Store.list()
    local out = {}
    local saved = SUISettings:get(Store.KEY)
    if type(saved) ~= "table" then return out end
    for _, entry in ipairs(saved) do
        if type(entry) == "table" and TYPES[entry.type]
                and type(entry.key) == "string" and type(entry.title) == "string"
                and not find(out, entry.type, entry.key) then
            out[#out + 1] = copy(entry)
        end
    end
    return out
end

function Store.has(etype, key)
    return find(Store.list(), etype, key) ~= nil
end

function Store.setOrder(entries)
    local out = {}
    for i, entry in ipairs(entries) do out[i] = copy(entry) end
    SUISettings:set(Store.KEY, out)
end

--- Appends the entry. Returns false when it is already listed.
function Store.add(entry)
    local entries = Store.list()
    if find(entries, entry.type, entry.key) then return false end
    entries[#entries + 1] = entry
    Store.setOrder(entries)
    return true
end

function Store.remove(etype, key)
    local entries = Store.list()
    local i = find(entries, etype, key)
    if not i then return end
    table.remove(entries, i)
    Store.setOrder(entries)
end

local function setOverride(etype, key, field, value)
    local entries = Store.list()
    local _, entry = find(entries, etype, key)
    if not entry then return end
    entry[field] = value ~= "" and value or nil
    Store.setOrder(entries)
end

--- nil or "" restores the original name.
function Store.setLabel(etype, key, label)
    setOverride(etype, key, "label", label)
end

--- nil or "" restores the original icon.
function Store.setIcon(etype, key, icon)
    setOverride(etype, key, "icon", icon)
end

return Store
