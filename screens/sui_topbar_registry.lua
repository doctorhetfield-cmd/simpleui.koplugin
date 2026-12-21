-- sui_topbar_registry.lua — Simple UI
-- Top bar items provided by other plugins. This path is public and stable:
-- other plugins require it directly.
--
-- Contract:
--   local ok, Registry = pcall(require, "screens/sui_topbar_registry")
--   if ok then
--       Registry.registerItem(key, label, fn, refresh_event)
--   end
--
--   key           unique string, stored in the top bar config like a built-in
--                 item; built-in keys are refused.
--   label         translated name shown in the top bar item menus.
--   fn()          returns `text`, or `icon, text`, or nil to hide the item.
--                 `icon` is a "nerd:XXXX" code point or a plain glyph. Called
--                 on every bar refresh: keep it cheap. Errors hide the item.
--   refresh_event optional event name (as passed to Event:new); broadcasting
--                 it refreshes the bar, which repaints only what changed.
--
-- Plugins load before their paths are all on package.path, so the require
-- can fail during a plugin's init: register later (e.g. UIManager:nextTick).
-- Registering again with the same key replaces the item. The item shows from
-- the next bar refresh; broadcast refresh_event to show it at once.

local logger = require("logger")

local M = {}

local _items  = {}  -- key -> { label, fn, handler }
local _order  = {}  -- keys in registration order
local _events = {}  -- event handler name -> number of items using it

local function _dropEvent(handler)
    if not handler then return end
    local n = _events[handler] - 1
    _events[handler] = n > 0 and n or nil
end

function M.registerItem(key, label, fn, refresh_event)
    if type(key) ~= "string" or key == "" or type(label) ~= "string" or type(fn) ~= "function" then
        logger.warn("simpleui: topbar registerItem: invalid arguments for key", tostring(key))
        return false
    end
    for _, k in ipairs(require("infra/sui_config").TOPBAR_ITEMS) do
        if k == key then
            logger.warn("simpleui: topbar registerItem: built-in key refused", key)
            return false
        end
    end
    local handler
    if refresh_event ~= nil then
        if type(refresh_event) ~= "string" or refresh_event == "" then
            logger.warn("simpleui: topbar registerItem: invalid refresh_event for key", key)
            return false
        end
        handler = "on" .. refresh_event
    end
    local old = _items[key]
    if old then
        _dropEvent(old.handler)
    else
        _order[#_order + 1] = key
    end
    _items[key] = { label = label, fn = fn, handler = handler }
    if handler then _events[handler] = (_events[handler] or 0) + 1 end
    return true
end

function M.unregisterItem(key)
    local item = _items[key]
    if not item then return end
    _dropEvent(item.handler)
    _items[key] = nil
    for i, k in ipairs(_order) do
        if k == key then table.remove(_order, i) break end
    end
end

-- Registered keys, in registration order.
function M.keys()
    return _order
end

-- The registered item for key ({ label, fn }), or nil.
function M.get(key)
    return _items[key]
end

-- True when an event handler name ("onXxx") refreshes a registered item.
function M.isRefreshEvent(handler)
    return _events[handler] ~= nil
end

return M
