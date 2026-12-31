-- sui_cover_item_classes.lua — Simple UI
-- The item classes of KOReader's grid and list menus, and the part of a grid
-- cell its cover may take. Both classes are local to their menu module and are
-- read from the upvalues of its item builder.

local SUIStyle = require("features/sui_style")

local M = {}

-- Hook state of the grid item patches, kept on the class.
M.MOSAIC_STATE = "_simpleui_fc_mosaic"

-- The display mode's own item builder, which holds the item class as an
-- upvalue. Layout hooks may wrap the public function and keep it here.
local function _nativeItemsBuilder(DisplayMode)
    return DisplayMode._simpleui_native_build or DisplayMode._updateItemsBuildUI
end

-- MosaicMenuItem and the userpatch module, nil without the grid menu.
function M.mosaic()
    local ok_mm, MosaicMenu = pcall(require, "mosaicmenu")
    if not ok_mm or not MosaicMenu then return nil, nil end
    local ok_up, userpatch = pcall(require, "userpatch")
    if not ok_up or not userpatch then return nil, nil end
    return userpatch.getUpValue(_nativeItemsBuilder(MosaicMenu), "MosaicMenuItem"), userpatch
end

-- ListMenuItem, nil without the list menu.
function M.list()
    local ok_lm, ListMenu = pcall(require, "listmenu")
    if not ok_lm or not ListMenu then return nil end
    local ok_up, userpatch = pcall(require, "userpatch")
    if not ok_up or not userpatch then return nil end
    return userpatch.getUpValue(_nativeItemsBuilder(ListMenu), "ListMenuItem")
end

-- Px the cover of a grid cell gives up on its right and bottom edges for its
-- drop shadow. Folder covers reserve theirs in CoverWidgets.computeCellGeometry.
function M.shadowInset(item)
    local entry = item.entry
    if entry and (entry.is_file or entry.file) then
        return SUIStyle.coverShadowOffset(SUIStyle.SHADOW_LIBRARY)
    end
    return 0
end

-- Calls fn(item, ...) with the item's size reduced by `dw` x `dh` and returns
-- its result. The size is put back even when fn raises.
function M.shrunk(item, dw, dh, fn, ...)
    item.width, item.height = item.width - dw, item.height - dh
    local ok, res = pcall(fn, item, ...)
    item.width, item.height = item.width + dw, item.height + dh
    if not ok then error(res, 0) end
    return res
end

return M
