-- sui_menu_title_patches.lua — SimpleUI
-- A native menu whose title bar SimpleUI took over keeps its own title rows
-- when a caller merges the title bar through the class function.

local HookState = require("infra/sui_hook_state")
local Menu      = require("ui/widget/menu")

local STATE = "_simpleui_menu_title"

local M = {}

function M.install()
    local state = HookState.acquire(Menu, STATE)
    if not state then return end
    local orig
    orig = HookState.add(state, Menu, "mergeTitleBarIntoLayout", function(self, ...)
        local own = rawget(self, "mergeTitleBarIntoLayout")
        if own and self._sui_tb_focus then return own(self) end
        return orig(self, ...)
    end)
end

return M
