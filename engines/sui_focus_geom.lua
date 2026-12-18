-- sui_focus_geom.lua — pure geometry for the D-pad focus.
-- Rects are tables { x, y, w, h }; dir is "up" | "down" | "left" | "right".

local M = {}

-- Centre of rect `r`: x, y.
function M.centre(r) return r.x + r.w / 2, r.y + r.h / 2 end
local centre = M.centre

-- Pixels of rounding between two stops split from one span.
local ROUNDING = 1

-- Distance from value v to the span [lo, hi]; 0 inside it.
local function outside(v, lo, hi)
    if v < lo then return lo - v end
    if v > hi then return v - hi end
    return 0
end

-- True when rect `a` holds rect `b` whole and is larger: a card with its own
-- buttons inside.
function M.holds(a, b)
    return a.x <= b.x and a.y <= b.y and a.x + a.w >= b.x + b.w and a.y + a.h >= b.y + b.h
        and a.w * a.h > b.w * b.h
end

local holds = M.holds

-- The rect holding each rect of `rects` held by another one.
local function nestedOf(rects)
    local nested = {}
    for i, b in ipairs(rects) do
        for j, a in ipairs(rects) do
            if i ~= j and holds(a, b) then nested[i] = a; break end
        end
    end
    return nested
end

-- Index of the stop to move to from rect `from` in `dir`, or nil. `anchor` is
-- the orthogonal coordinate to keep (x for up/down, y for left/right); nil
-- means the centre of `from`. Sideways moves stay on the row of `from`: a
-- stop must share some of its height. Vertical moves prefer the stops in the
-- column of `from` (or of the anchor) to the diagonal ones. Stops held by
-- another stop (the buttons of a card) are reached sideways from it: vertical
-- moves go from card to card, or between the buttons of the same card. Between equal candidates the nearest centre wins,
-- and between centres a pixel apart (the halves of a row under a wide stop)
-- the first in reading order (right to left with `rtl`).
function M.pick(rects, from, dir, anchor, rtl)
    local fcx, fcy = centre(from)
    local vertical = dir == "up" or dir == "down"
    anchor = anchor or (vertical and fcx or fcy)
    local best, best_score, best_dist, best_cx
    local found = {}
    local nested = vertical and nestedOf(rects)
    for i, r in ipairs(rects) do
        local cx, cy = centre(r)
        local beyond, gap, o
        if dir == "down" then
            beyond, gap = cy > fcy, r.y - (from.y + from.h)
        elseif dir == "up" then
            beyond, gap = cy < fcy, from.y - (r.y + r.h)
        elseif dir == "right" then
            beyond, gap = cx > fcx, r.x - (from.x + from.w)
        else
            beyond, gap = cx < fcx, from.x - (r.x + r.w)
        end
        if not vertical and beyond then
            beyond = r.y < from.y + from.h and r.y + r.h > from.y
            -- The card of a button is reached past the buttons before it.
            if holds(r, from) then
                gap = dir == "left" and from.x - r.x or (r.x + r.w) - (from.x + from.w)
            end
        elseif beyond then
            local holder = nested[i]
            beyond = not (holder and not holds(holder, from)) and not holds(r, from)
        end
        if beyond then
            if vertical then o = outside(anchor, r.x, r.x + r.w)
            else o = outside(anchor, r.y, r.y + r.h) end
            if o <= ROUNDING then o = 0 end
            gap = math.max(gap, 0)
            local score = gap + 2 * o
            if vertical then
                -- A stop over the source or under the anchor is in its column:
                -- the nearest such row first, the one nearest the anchor in it.
                local in_column = o == 0 or (r.x < from.x + from.w and r.x + r.w > from.x)
                score = in_column and gap * 1000 + o or 1e7 + score
                found[#found + 1] = { index = i, gap = gap, o = o }
            end
            local dist = vertical and math.abs(cx - anchor) or math.abs(cx - fcx)
            local nearer = best_score and score == best_score and (dist < best_dist - ROUNDING
                or (math.abs(dist - best_dist) <= ROUNDING and (cx < best_cx) ~= (rtl == true)))
            if not best_score or score < best_score or nearer then
                best, best_score, best_dist, best_cx = i, score, dist, cx
            end
        end
    end
    -- A row nearer than the target that lies within the target's span is on the
    -- way to it: a sparse row between a narrow stop and a wide one.
    if best and best_score < 1e7 and vertical then
        local target, target_gap = rects[best], 0
        for _, c in ipairs(found) do
            if c.index == best then target_gap = c.gap end
        end
        local near
        for _, c in ipairs(found) do
            local r = rects[c.index]
            local under = r.x < target.x + target.w and r.x + r.w > target.x
            if under and c.gap < target_gap
                and (not near or c.gap < near.gap or (c.gap == near.gap and c.o < near.o)) then
                near = c
            end
        end
        if near then best = near.index end
    end
    return best
end

-- Index of the rect whose centre is nearest to the centre of `target`.
function M.nearest(rects, target)
    local tx, ty = centre(target)
    local best, best_d
    for i, r in ipairs(rects) do
        local cx, cy = centre(r)
        local d = (cx - tx) ^ 2 + (cy - ty) ^ 2
        if not best_d or d < best_d then best, best_d = i, d end
    end
    return best
end

-- Indexes in reading order: rows top to bottom, each row left to right (right
-- to left with `rtl`).
function M.readingOrder(rects, rtl)
    local idx = {}
    for i = 1, #rects do idx[i] = i end
    table.sort(idx, function(a, b)
        local ra, rb = rects[a], rects[b]
        if ra.y ~= rb.y then return ra.y < rb.y end
        return a < b
    end)
    local rows, row = {}, nil
    for _, i in ipairs(idx) do
        local r = rects[i]
        local joins = false
        if row then
            local overlap = math.min(row.bottom, r.y + r.h) - math.max(row.top, r.y)
            joins = overlap >= math.min(row.bottom - row.top, r.h) / 2
        end
        if joins then
            row.items[#row.items + 1] = i
            row.top = math.min(row.top, r.y)
            row.bottom = math.max(row.bottom, r.y + r.h)
        else
            row = { top = r.y, bottom = r.y + r.h, items = { i } }
            rows[#rows + 1] = row
        end
    end
    local out = {}
    for _, rw in ipairs(rows) do
        -- By the edge the row is read from: a card before the buttons it holds.
        table.sort(rw.items, function(a, b)
            local ra, rb = rects[a], rects[b]
            if rtl then
                local ea, eb = ra.x + ra.w, rb.x + rb.w
                if ea ~= eb then return ea > eb end
            elseif ra.x ~= rb.x then
                return ra.x < rb.x
            end
            return a < b
        end)
        for _, i in ipairs(rw.items) do out[#out + 1] = i end
    end
    return out
end

-- Next (delta > 0) or previous (delta < 0) index in reading order, wrapping.
function M.step(rects, from_index, delta, rtl)
    local order = M.readingOrder(rects, rtl)
    local n = #order
    if n == 0 then return from_index end
    local pos = 1
    for p, i in ipairs(order) do
        if i == from_index then pos = p; break end
    end
    pos = (pos - 1 + (delta > 0 and 1 or -1)) % n + 1
    return order[pos]
end

return M
