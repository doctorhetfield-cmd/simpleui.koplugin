-- sui_overlap_group.lua — Simple UI
-- The OverlapGroup of the plugin; use it instead of KOReader's, which in a
-- mirrored (right-to-left) layout writes the mirrored place of each child over
-- its overlap_offset at every paint, so that a child changes side each time it
-- is drawn. Here `overlap_offset` always holds the left-to-right place.
--
-- What must not be mirrored, such as covers and the shadow that falls to their
-- right, takes `allow_mirroring = false`.
--
--   OverlapGroup:new{ ... }                as KOReader's
--   OverlapGroup.paintedX(group, child)    x where a child with an offset is painted
--   OverlapGroup.keepOffsets(paintTo)      -> the same for the paintTo of a
--                                          KOReader widget that is an OverlapGroup

local BD     = require("ui/bidi")
local Native = require("ui/widget/overlapgroup")

local OverlapGroup = Native:extend{}

local function isMirrored(group)
    return group.allow_mirroring and BD.mirroredUILayout()
end

function OverlapGroup.keepOffsets(paintTo)
    return function(self, bb, x, y)
        if not isMirrored(self) then return paintTo(self, bb, x, y) end
        local places = {}
        for _, child in ipairs(self) do
            local offset = child.overlap_offset
            if offset and not places[offset] then places[offset] = offset[1] end
        end
        paintTo(self, bb, x, y)
        for offset, left in pairs(places) do offset[1] = left end
    end
end

OverlapGroup.paintTo = OverlapGroup.keepOffsets(Native.paintTo)

function OverlapGroup.paintedX(group, child)
    local x = child.overlap_offset[1]
    if isMirrored(group) then return group:getSize().w - child:getSize().w - x end
    return x
end

return OverlapGroup
