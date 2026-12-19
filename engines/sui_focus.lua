-- sui_focus.lua — Simple UI
-- D-pad focus engine. Tap targets are marked with Focus.stop; a Focus.Scope
-- (a FocusManager subclass) discovers the stops painted in its last paint,
-- moves between them spatially and draws the ring through the native
-- Focus/Unfocus protocol. Scopes keep the native key map.

local BD           = require("ui/bidi")
local Device       = require("device")
local FocusManager = require("ui/widget/focusmanager")
local Geom         = require("ui/geometry")
local UIManager    = require("ui/uimanager")
local AAPaint      = require("infra/sui_aa_paint")
local FocusGeom    = require("engines/sui_focus_geom")
local SUIStyle     = require("features/sui_style")

local Screen = Device.screen

local Focus = { _painting = nil, _seq = 0 }

-- Field `name` of a ring: from `ring`, else from `fallback`, else `default`.
-- rawequal: a Blitbuffer colour must not be compared with nil via ==.
local function ringField(ring, fallback, name, default)
    local v = ring and ring[name]
    if rawequal(v, nil) and fallback then v = fallback[name] end
    if rawequal(v, nil) then v = default end
    return v
end

local function ringThickness(ring, fallback)
    return ringField(ring, fallback, "thickness", Screen:scaleBySize(3))
end

-- Pixels the ring extends past the widget when `ring.outset` is set.
local function ringPad(ring, fallback)
    if not ringField(ring, fallback, "outset") then return 0 end
    return ringThickness(ring, fallback)
end

-- Draws the focus ring over `rect`. Each field comes from `ring`, else from
-- `fallback`, else from the defaults. With `outset` the ring is drawn just
-- outside `rect`, so it never covers the widget's content.
function Focus.paintRing(bb, rect, ring, fallback)
    local pad = ringPad(ring, fallback)
    if pad > 0 then
        local x0, y0 = math.max(0, rect.x - pad), math.max(0, rect.y - pad)
        local x1, y1 = math.min(bb:getWidth(), rect.x + rect.w + pad), math.min(bb:getHeight(), rect.y + rect.h + pad)
        rect = { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
    end
    local color = ringField(ring, fallback, "color", SUIStyle.COLOR.text_primary)
    local thickness = ringThickness(ring, fallback)
    local radius = ringField(ring, fallback, "radius", 0)
    if radius > 0 and AAPaint.strokeRoundedRect(bb, rect.x, rect.y, rect.w, rect.h, radius, thickness, color) then
        return
    end
    bb:paintBorder(rect.x, rect.y, rect.w, rect.h, thickness, color)
end

-- True when a stop is found under the children of `w`.
local function holdsStop(w)
    for _, child in ipairs(w) do
        if #Focus.collect(child) > 0 then return true end
    end
    return false
end

-- Focus and Unfocus handlers of a stop that leaves its ring to the engine.
local function onStopFocus(self) self._sui_focused = true; return true end
local function onStopUnfocus(self) self._sui_focused = nil; return true end

-- Marks `widget` as a focus stop. opts (optional): id, on_select, on_hold,
-- enabled (function(widget); the stop counts only while it returns true),
-- own_focus (the widget draws its own focus), ring = { color, radius, thickness },
-- ring_box (function(dimen) -> rect; the ring hugs it instead of the widget box),
-- group (a row or card with controls of its own inside: it counts while it
-- holds a stop, and Press moves to the first of them).
function Focus.stop(widget, opts)
    opts = opts or {}
    if opts.group and not opts.enabled then opts.enabled = holdsStop end
    widget._sui_focus_stop = opts
    if widget._sui_focus_paint then return widget end
    widget._sui_focus_paint = true
    local paint = widget.paintTo
    function widget:paintTo(bb, x, y)
        local size, box = self:getSize(), self.dimen
        if box then
            box.x, box.y, box.w, box.h = x, y, size.w, size.h
        else
            self.dimen = Geom:new{ x = x, y = y, w = size.w, h = size.h }
        end
        self._sui_focus_token = Focus._painting
        self._sui_focus_painted = true
        paint(self, bb, x, y)
        local o = self._sui_focus_stop
        if self._sui_focused and not o.own_focus then
            Focus.paintRing(bb, o.ring_box and o.ring_box(self.dimen) or self.dimen, o.ring, self._sui_scope_ring)
        end
    end
    if not opts.own_focus then
        widget.onFocus, widget.onUnfocus = onStopFocus, onStopUnfocus
    end
    return widget
end

local function walk(w, token, out, seen)
    if type(w) ~= "table" or seen[w] then return end
    seen[w] = true
    local o = w._sui_focus_stop
    if o and (token == nil or w._sui_focus_token == token) and (not o.enabled or o.enabled(w)) then
        out[#out + 1] = { widget = w, opts = o }
    end
    for _, child in ipairs(w) do walk(child, token, out, seen) end
end

-- Stops under `root` in tree order; with `token`, only those painted under it.
function Focus.collect(root, token)
    local out = {}
    walk(root, token, out, {})
    return out
end

-- Screen area of the ring of stop `w`, the area to refresh when it moves.
function Focus.regionOf(w)
    local o = w._sui_focus_stop
    local r = w.focusRegion and w:focusRegion() or (o and o.ring_box and o.ring_box(w.dimen)) or w.dimen
    r = Geom:new{ x = r.x, y = r.y, w = r.w, h = r.h }
    local pad = ringPad(o and o.ring, w._sui_scope_ring)
    if pad > 0 then
        r.x, r.y, r.w, r.h = r.x - pad, r.y - pad, r.w + 2 * pad, r.h + 2 * pad
    end
    return r
end

local function rectsOf(stops)
    local rects = {}
    for i, s in ipairs(stops) do rects[i] = s.widget.dimen end
    return rects
end

local Scope = FocusManager:extend{
    focus_ring = nil,
    focus_fresh_only = true,
    focus_dirty_target = nil,
}
Focus.Scope = Scope

function Scope:_init()
    FocusManager._init(self)
    self:refreshKeyEvents()
end

-- Non-focus key bindings of the owner (same format as key_events).
function Scope:focusExtraKeys() return {} end

function Scope:refreshKeyEvents()
    for name in pairs(self._focus_extra_names or {}) do self.key_events[name] = nil end
    local names = {}
    for name, def in pairs(self:focusExtraKeys()) do
        self.key_events[name] = def
        names[name] = true
    end
    self._focus_extra_names = names
end

function Scope:onPhysicalKeyboardConnected()
    FocusManager.onPhysicalKeyboardConnected(self)
    self:refreshKeyEvents()
end

function Scope:onPhysicalKeyboardDisconnected()
    FocusManager.onPhysicalKeyboardDisconnected(self)
    self:refreshKeyEvents()
    local w = self._focused
    if w and not Device:hasDPad() then
        self:resetFocus()
        self:_dirty(w)
    end
end

function Scope:focusRoot() return self end
function Scope:onFocusEdge() return false end

-- Without focus_fresh_only a stop counts before it is painted (a bar rebuilt
-- but not painted yet): its ring shows when it is painted.
function Scope:focusStops()
    if not self.focus_fresh_only then
        local out = {}
        for _, s in ipairs(Focus.collect(self:focusRoot())) do
            if s.widget.dimen then out[#out + 1] = s end
        end
        return out
    end
    if not self._paint_token then return {} end
    return Focus.collect(self:focusRoot(), self._paint_token)
end

function Scope:focusedStop()
    if self._focused then return self._focused, self._focused_opts end
end

-- Sends Focus or Unfocus to stop `w` itself. Through handleEvent a container
-- hands an event to its children first, and a stop inside it (a button of a
-- card, a text input) would take it.
local function notify(w, name)
    local handler = w["on" .. name]
    if handler then handler(w) end
end

-- A stop never painted has no box yet: its ring shows when it is first painted.
-- While painting, the ring is already in the buffer: only the screen is refreshed.
function Scope:_dirty(w, painting)
    if not w._sui_focus_painted then return end
    UIManager:setDirty(not painting and (self.focus_dirty_target or self) or nil, "fast", Focus.regionOf(w))
end

-- Makes `w` the focused stop. `bb` is set while painting: the ring is drawn
-- at once. `drop_old` skips the events of a widget that is gone.
function Scope:_setFocus(w, opts, bb, drop_old)
    local old = self._focused
    if old and old ~= w then
        if drop_old then
            old._sui_focused = nil
        else
            notify(old, "Unfocus")
            if not bb then self:_dirty(old) end
        end
    end
    self._focused, self._focused_opts = w, opts
    self._anchor = nil
    local box, last = w.dimen, self._focus_rect
    local moved = not last or last.x ~= box.x or last.y ~= box.y or last.w ~= box.w or last.h ~= box.h
    self._focus_rect = { x = box.x, y = box.y, w = box.w, h = box.h }
    if old == w then return end
    w._sui_scope_ring = self.focus_ring
    notify(w, "Focus")
    if bb and not opts.own_focus then
        Focus.paintRing(bb, opts.ring_box and opts.ring_box(box) or box, opts.ring, self.focus_ring)
        if moved then self:_dirty(w, true) end
    else
        self:_dirty(w)
    end
end

-- Stops the focus may enter on (see _focusEdgeStop); the owner can leave
-- some out, such as the buttons of its title bar.
function Scope:focusEntryStops(stops) return stops end

function Scope:_focusEdgeStop(stops, which, bb)
    stops = self:focusEntryStops(stops)
    local order = FocusGeom.readingOrder(rectsOf(stops), BD.mirroredUILayout())
    local s = stops[which == "last" and order[#order] or order[1]]
    if s then self:_setFocus(s.widget, s.opts, bb) end
end

function Scope:_resolve(bb)
    local auto = not self._focused and not self._auto_shown and Device:hasDPad() and not Device:isTouchDevice()
    if not (self._focused or self._pending or auto) then return end
    local stops = self:focusStops()
    if #stops == 0 then return end
    if self._pending then
        local which = self._pending
        self._pending = nil
        self._auto_shown = true
        if type(which) == "table" then
            local s = stops[FocusGeom.nearest(rectsOf(stops), which)]
            return self:_setFocus(s.widget, s.opts, bb)
        end
        return self:_focusEdgeStop(stops, which, bb)
    end
    local cur = self._focused
    if not cur then
        self._auto_shown = true
        self:_focusEdgeStop(stops, "first", bb)
        return
    end
    for _, s in ipairs(stops) do
        if s.widget == cur then
            local box = cur.dimen
            self._focus_rect = { x = box.x, y = box.y, w = box.w, h = box.h }
            return
        end
    end
    -- The focused widget was replaced: same id first, else the nearest stop.
    local id = self._focused_opts.id
    local pick
    if id then
        for _, s in ipairs(stops) do
            if s.opts.id == id then pick = s; break end
        end
    end
    if not pick then
        pick = stops[FocusGeom.nearest(rectsOf(stops), self._focus_rect)]
    end
    self:_setFocus(pick.widget, pick.opts, bb, true)
end

-- Paints the tree under a fresh token, then settles the focus on a stop
-- painted in this pass.
function Scope:paintTo(bb, x, y)
    Focus._seq = Focus._seq + 1
    local previous = Focus._painting
    Focus._painting = Focus._seq
    self._paint_token = Focus._seq
    FocusManager.paintTo(self, bb, x, y)
    Focus._painting = previous
    self:_resolve(bb)
end

-- Focuses the first or last stop in reading order, now or after the next paint.
function Scope:focusEnter(which)
    self._pending = which
    if #self:focusStops() > 0 then self:_resolve(nil) end
end

-- Focuses the first or last stop in reading order after the next paint, when
-- the stops painted now are about to be replaced (a page turned in place).
function Scope:focusEnterAfterPaint(which)
    self._pending = which
end

-- Focuses the stop nearest to `rect` after the next paint: the place the focus
-- had on a screen that is shown again.
function Scope:focusNearAfterPaint(rect)
    self._pending = rect
end

-- Focuses the stop whose opts.id is `id`; false when there is none.
function Scope:focusById(id)
    for _, s in ipairs(self:focusStops()) do
        if s.opts.id == id then
            self:_setFocus(s.widget, s.opts)
            return true
        end
    end
    return false
end

function Scope:resetFocus()
    local w = self._focused
    if w then notify(w, "Unfocus") end
    self._focused, self._focused_opts, self._focus_rect = nil, nil, nil
    self._pending, self._auto_shown, self._anchor = nil, nil, nil
end

local DIRS = { [1] = "right", [-1] = "left" }

function Scope:_stepFocus(delta, stops)
    local rects = rectsOf(stops)
    local from
    for i, s in ipairs(stops) do
        if s.widget == self._focused then from = i; break end
    end
    local i = FocusGeom.step(rects, from or 1, delta, BD.mirroredUILayout())
    self:_setFocus(stops[i].widget, stops[i].opts)
end

function Scope:onFocusMove(args)
    local dx, dy = args[1], args[2]
    local stops = self:focusStops()
    if #stops == 0 then return true end
    if not self._focused then
        self:_focusEdgeStop(stops, "first")
        return true
    end
    local dir = DIRS[dx] or (dy < 0 and "up" or "down")
    if dx > 0 and Device:hasFewKeys() then
        self:_stepFocus(1, stops)
        return true
    end
    local from = self._focused.dimen
    local vertical = dx == 0
    local axis = vertical and "v" or "h"
    if self._anchor_axis ~= axis or not self._anchor then
        self._anchor = vertical and (from.x + from.w / 2) or (from.y + from.h / 2)
        self._anchor_axis = axis
    end
    local anchor = self._anchor
    local i = FocusGeom.pick(rectsOf(stops), from, dir, anchor, BD.mirroredUILayout())
    if i then
        self:_setFocus(stops[i].widget, stops[i].opts)
        self._anchor = anchor
    else
        self:onFocusEdge(dir)
    end
    return true
end

-- Indexes of the stops met moving from rect `from` in `dir`, one after the
-- other, until there is none.
local function chainOf(rects, from, dir)
    local vertical = dir == "up" or dir == "down"
    local anchor = vertical and (from.x + from.w / 2) or (from.y + from.h / 2)
    local chain, seen, rtl = {}, {}, BD.mirroredUILayout()
    local i = FocusGeom.pick(rects, from, dir, anchor, rtl)
    while i and not seen[i] do
        seen[i] = true
        chain[#chain + 1] = i
        i = FocusGeom.pick(rects, rects[i], dir, anchor, rtl)
    end
    return chain
end

local OPPOSITE = { up = "down", down = "up", left = "right", right = "left" }

-- Alt with an arrow: as in a native menu, moves by half the stops of the line
-- the focus is on, at most to its last stop.
function Scope:onFocusHalfMove(args)
    local dir = args[1]
    local stops = self:focusStops()
    if #stops == 0 or not OPPOSITE[dir] then return true end
    if not self._focused then
        self:_focusEdgeStop(stops, "first")
        return true
    end
    local rects = rectsOf(stops)
    local ahead = chainOf(rects, self._focused.dimen, dir)
    if #ahead == 0 then return true end
    local total = #ahead + 1 + #chainOf(rects, self._focused.dimen, OPPOSITE[dir])
    local i = ahead[math.min(#ahead, math.max(1, math.floor(total / 2)))]
    self:_setFocus(stops[i].widget, stops[i].opts)
    return true
end

function Scope:onFocusNext()
    local stops = self:focusStops()
    if #stops == 0 then return true end
    if not self._focused then self:_focusEdgeStop(stops, "first") else self:_stepFocus(1, stops) end
    return true
end

function Scope:onFocusPrevious()
    local stops = self:focusStops()
    if #stops == 0 then return true end
    if not self._focused then self:_focusEdgeStop(stops, "last") else self:_stepFocus(-1, stops) end
    return true
end

local function centre(w)
    local cx, cy = FocusGeom.centre(w.dimen)
    return Geom:new{ x = math.floor(cx), y = math.floor(cy), w = 0, h = 0 }
end

function Scope:onPress()
    local w, o = self:focusedStop()
    if not w then
        self:onFocusNext()
    elseif o.on_select then
        o.on_select(w)
    elseif o.group then
        self:_enterGroup(w)
    elseif w.onGesture then
        w:onGesture({ ges = "tap", pos = centre(w) })
    end
    return true
end

-- Focuses the first stop, in reading order, inside the group stop `w`.
function Scope:_enterGroup(w)
    local inner = {}
    for _, s in ipairs(self:focusStops()) do
        if s.widget ~= w and FocusGeom.holds(w.dimen, s.widget.dimen) then inner[#inner + 1] = s end
    end
    if #inner > 0 then self:_focusEdgeStop(inner, "first") end
end

function Scope:onHold()
    local w, o = self:focusedStop()
    if not w then
        self:onFocusNext()
    elseif o.on_hold then
        o.on_hold(w)
    elseif w.onGesture then
        local pos = centre(w)
        w:onGesture({ ges = "hold", pos = pos })
        w:onGesture({ ges = "hold_release", pos = pos })
    end
    return true
end

return Focus
