-- sui_cover_stack.lua — Simple UI
-- Cover Stack renderer: three book covers stacked on one bottom edge, the
-- front cover lowest and largest, the others behind it to the right.
--
--   CoverStack.layout(col_w, max_h, shadow?) → L
--       L.u      base unit in pixels (>= 1)
--       L.bot_h  height of the front cover
--       L.w, L.h widths and heights of the three covers, front first
--       L.x      left offsets of the three covers, front first
--       L.col_w  the column width the layout was made for
--       L.shadow depth of the stack's shadow in px (0: none)
--       L.box_h  height of the stack with its shadow (L.bot_h + L.shadow)
--       With a shadow, the covers are laid out in (col_w - shadow) ×
--       (max_h - shadow), so that the stack and its shadow fit col_w × max_h.
--
--   CoverStack.build(paths, L) → widget
--       OverlapGroup of L.col_w × L.box_h: one shadow cast by the outline of
--       the covers, then the covers, each filling its box with no shadow of
--       its own. widget._cover_slots lists the covers to patch in place with
--       CoverStack.updateCovers(widget).

local math_floor = math.floor
local math_max   = math.max

local CoverStack = {}

local _SH
local function getSH()
    if not _SH then
        local ok, m = pcall(require, "modules/sui_module_books_shared")
        if ok and m then _SH = m end
    end
    return _SH
end

function CoverStack.layout(col_w, max_h, shadow)
    shadow = shadow or 0
    local u = math_max(1, math_floor((col_w - shadow) / 2.02))
    if math_floor(u * 1.5) > max_h - shadow then
        u = math_max(1, math_floor((max_h - shadow) / 1.5))
    end

    local w = { u, math_floor(0.9 * u), math_floor(0.8 * u) }
    local h = { math_floor(w[1] * 1.5), math_floor(w[2] * 1.5), math_floor(w[3] * 1.5) }
    local x = { 0, math_floor(0.64 * u), math_floor(1.22 * u) }

    return { u = u, bot_h = h[1], w = w, h = h, x = x, col_w = col_w,
             shadow = shadow, box_h = h[1] + shadow }
end

-- Outline of the first `n` covers by columns (see engines/sui_cover_shadow):
-- every cover stands on the bottom edge, the front one is the tallest.
local function outline(L, n)
    local w = 0
    for i = 1, n do w = math_max(w, L.x[i] + L.w[i]) end
    local tops, heights, key = {}, {}, { "cover_stack" }
    for col = 1, w do tops[col], heights[col] = L.bot_h, 0 end
    for i = 1, n do
        local top = L.bot_h - L.h[i]
        for col = L.x[i] + 1, L.x[i] + L.w[i] do
            if top < tops[col] then tops[col], heights[col] = top, L.h[i] end
        end
        key[#key + 1] = L.x[i] .. "," .. L.w[i] .. "," .. L.h[i]
    end
    return { key = table.concat(key, "|"), w = w, tops = tops, heights = heights }
end

-- Builds the stack: the shadow, then the covers back first so the front one
-- is painted last. Each cover lives inside a plain frame (the slot container,
-- which measures its cover on every layout) bottom-aligned on the shared edge.
function CoverStack.build(paths, L)
    local FrameContainer   = require("ui/widget/container/framecontainer")
    local Geom             = require("ui/geometry")
    local OverlapGroup     = require("infra/sui_overlap_group")
    local VerticalGroup    = require("ui/widget/verticalgroup")
    local VerticalSpan     = require("ui/widget/verticalspan")
    local CoverPlaceholder = require("engines/sui_cover_placeholder")
    local SH               = getSH()

    -- Not mirrored in RTL: the shadow falls down-right of the covers either way.
    local widget = OverlapGroup:new{
        dimen = Geom:new{ w = L.col_w, h = L.box_h },
        allow_mirroring = false,
    }
    local slots  = {}
    local n = math.min(#paths, 3)
    if n > 0 and L.shadow > 0 then
        local shape  = outline(L, n)
        local shadow = require("engines/sui_cover_shadow").buildWidget(shape.w, L.bot_h, L.shadow, shape)
        if shadow then
            shadow.overlap_offset = { 0, 0 }
            widget[1] = shadow
        end
    end
    for i = n, 1, -1 do
        local fp, w, h = paths[i], L.w[i], L.h[i]
        local cover = SH and SH.getPlainBookCover(fp, w, h)
        local found = cover ~= nil
        if not found then
            local data = SH and SH.getBookData(fp) or {}
            cover = CoverPlaceholder.build(w, h, data.title, data.authors)
        end
        local framed = FrameContainer:new{ bordersize = 0, margin = 0, padding = 0, cover }
        local col = VerticalGroup:new{
            align = "left",
            VerticalSpan:new{ width = L.bot_h - h },
            framed,
        }
        col.overlap_offset = { L.x[i], 0 }
        widget[#widget + 1] = col
        slots[#slots + 1] = { container = framed, idx = 1, fp = fp, w = w, h = h,
                              done = found }
    end
    widget._cover_slots = slots
    return widget
end

-- Swaps in the real cover for every slot still showing a placeholder.
-- Returns all_done (every slot has its cover or is confirmed missing) and
-- changed (a cover was patched in by this call).
function CoverStack.updateCovers(widget)
    if not widget or not widget._cover_slots then return true, false end
    local SH = getSH()
    if not SH then return true, false end
    local Config = require("infra/sui_config")
    local all_done, changed = true, false
    for _, slot in ipairs(widget._cover_slots) do
        if not slot.done then
            local cover = SH.getPlainBookCover(slot.fp, slot.w, slot.h)
            if cover then
                slot.container[slot.idx] = cover
                slot.done, changed = true, true
            elseif not Config.isCoverMissing(slot.fp) then
                all_done = false
            end
        end
    end
    return all_done, changed
end

return CoverStack
