-- sui_navbar_focus.lua — SimpleUI
-- Bridge from the D-pad focus of a native menu (or another owner) to the tabs
-- of the navbar. The bridge is a transparent Focus.Scope over the host's bar:
-- it moves between the tab stops, Up or Back give the focus back.

local BD           = require("ui/bidi")
local Device       = require("device")
local Focus        = require("engines/sui_focus")
local Geom         = require("ui/geometry")
local SUISettings  = require("infra/sui_store")
local UIManager    = require("ui/uimanager")

local M = {}

local active -- the open bridge, or nil

-- Focus stop ids of the tab cells: the prefix and the tab's action id.
local TAB_PREFIX = "navbar:"

-- Focus stop id of the tab cell of `action_id`.
function M.tabId(action_id)
    return TAB_PREFIX .. action_id
end

-- Action id of the tab cell whose focus stop id is `id`; nil for any other stop.
function M.tabOf(id)
    if type(id) == "string" and id:sub(1, #TAB_PREFIX) == TAB_PREFIX and #id > #TAB_PREFIX then
        return id:sub(#TAB_PREFIX + 1)
    end
end

local Bridge = Focus.Scope:extend{
    covers_fullscreen = false,
    focus_fresh_only  = false,
}

-- The tabs are painted by the host: the bridge only settles the focus again
-- after a rebuild of the bar.
function Bridge:paintTo(bb) self:_resolve(bb) end

function Bridge:focusRoot() return self.host._navbar_bar end

function Bridge:focusExtraKeys()
    local back = Device:hasKeys() and Device.input and Device.input.group and Device.input.group.Back
    return back and { Close = { { back } } } or {}
end

-- Takes the focus off the tab, whoever closes the bridge.
function Bridge:onCloseWidget()
    if active ~= self then return end
    active = nil
    local w = self._focused
    local region = w and w._sui_focus_painted and w.dimen
    if region and region.copy then region = region:copy() end
    self:resetFocus()
    if region then UIManager:setDirty(self.host, "fast", region) end
end

-- Closes the bridge. `give_back` hands the focus to whoever opened it.
function Bridge:leave(give_back)
    if active ~= self then return end
    UIManager:close(self)
    if not give_back then return end
    local menu = self.menu
    if menu and menu.layout and menu.moveFocusTo then
        -- The column the focus left from; the last row may have changed since.
        local y = #menu.layout
        local x = math.max(1, math.min(menu.selected.x, #(menu.layout[y] or {})))
        menu:moveFocusTo(x, y, require("ui/widget/focusmanager").FORCED_FOCUS)
    end
end

function Bridge:onFocusEdge(dir)
    if dir == "up" then
        self:leave(true)
    elseif dir == "left" or dir == "right" then
        -- Left/Right wrap around the tabs; reading order is reversed in RTL.
        local delta = ((dir == "right") ~= BD.mirroredUILayout()) and 1 or -1
        self:_stepFocus(delta, self:focusStops())
    end
    return true
end

-- Without keys left nothing could close the bridge: it goes away with them.
function Bridge:onPhysicalKeyboardDisconnected()
    Focus.Scope.onPhysicalKeyboardDisconnected(self)
    if not Device:hasDPad() then self:leave(false) end
end

function Bridge:onClose()
    self:leave(true)
    return true
end

-- The bridge closes before the action runs, so the events the action sends
-- reach the windows beneath it. A toggle runs in place: the focus comes back
-- to its tab once it has run.
function Bridge:onPress()
    local w, o = self:focusedStop()
    if not w then return Focus.Scope.onPress(self) end
    local host, menu, id = self.host, self.menu, o.id
    self:leave(false)
    local toggled = o.on_select and o.on_select(w)
    if toggled then
        UIManager:scheduleIn(0, function()
            if require("screens/sui_bottombar").navbarTarget() == host then
                local again = M.enter(host, M.tabOf(id), true)
                if again then again.menu = menu end
            end
        end)
    end
    return true
end

-- The widget whose navbar a focus owner belongs to: itself, or its
-- show_parent. Nil while the bar is off.
function M.hostFor(widget)
    if not SUISettings:nilOrTrue("simpleui_bar_enabled") then return nil end
    if widget._navbar_container then return widget end
    local parent = widget.show_parent
    if parent and parent._navbar_container then return parent end
end

-- Screen area of the bar of `host`: the bar is placed by offset inside the
-- host's container and has no box of its own.
local function barRegion(host)
    local bar, base = host._navbar_bar, host._navbar_container.dimen
    local off, size = bar.overlap_offset, bar:getSize()
    return Geom:new{
        x = (base and base.x or 0) + (off and off[1] or 0),
        y = (base and base.y or 0) + (off and off[2] or 0),
        w = size.w, h = size.h,
    }
end

-- Opens the bridge on the bar of `host`, focusing the tab `action_id` (the
-- active one by default). Up and Back refocus the menu recorded in
-- bridge.menu. `under_windows` places the bridge right above
-- the host, below windows opened over it since. Returns the bridge, or nil.
function M.enter(host, action_id, under_windows)
    if active or not (host and host._navbar_bar) then return nil end
    local bridge = Bridge:new{
        dimen              = Geom:new{ x = 0, y = 0, w = Device.screen:getWidth(), h = Device.screen:getHeight() },
        focus_dirty_target = host,
        host               = host,
    }
    if #bridge:focusStops() == 0 then return nil end
    if not (action_id and bridge:focusById(M.tabId(action_id))) then
        local plugin = require("infra/patches/sui_nav_state").live_plugin
        if not (plugin and plugin.active_action and bridge:focusById(M.tabId(plugin.active_action))) then
            bridge:focusEnter("first")
        end
    end
    active = bridge
    UIManager:show(bridge, "fast", barRegion(host))
    if under_windows then
        local stack = UIManager._window_stack
        for i = #stack - 1, 1, -1 do
            if stack[i].widget == host then
                table.insert(stack, i + 1, table.remove(stack))
                break
            end
        end
    end
    return bridge
end

return M
