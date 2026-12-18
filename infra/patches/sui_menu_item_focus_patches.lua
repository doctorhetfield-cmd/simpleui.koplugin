-- sui_menu_item_focus_patches.lua — SimpleUI
-- The D-pad focus of a row of a native menu (list, mosaic, history,
-- collections) is the SimpleUI ring, drawn over the row. Without a D-pad the
-- rows keep their native focus: the underline a menu shows on the item it
-- returns to.

local Device    = require("device")
local Focus     = require("engines/sui_focus")
local HookState = require("infra/sui_hook_state")
local Menu      = require("ui/widget/menu")

local STATE = "_simpleui_menu_item_focus"

local M = {}

function M.install()
    local state = HookState.acquire(Menu, STATE)
    if not state then return end
    local orig
    orig = HookState.add(state, Menu, "updatePageInfo", function(self, ...)
        if not Device:hasDPad() then return orig(self, ...) end
        -- The rows of the page are in the layout by now. Marked before the
        -- selection is focused, the ring takes the place of their own focus look.
        for _i, row in ipairs(self.layout or {}) do
            for _j, item in ipairs(row) do
                if item._underline_container and not item._sui_focus_stop then Focus.stop(item) end
            end
        end
        return orig(self, ...)
    end)
end

return M
