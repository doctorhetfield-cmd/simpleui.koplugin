-- sui_bounds_debug_patches.lua — SimpleUI
-- Debug overlay that outlines every button's tap target.

local HookState   = require("infra/sui_hook_state")
local SUISettings = require("infra/sui_store")
local SUIStyle    = require("features/sui_style")

local M = {}

-- ---------------------------------------------------------------------------
-- Debug: button bounds overlay
-- When "simpleui_debug_button_bounds" is enabled, wraps Button:paintTo so
-- every button draws a 2px border over itself, making it easy to verify
-- the actual tap target real estate on device.
-- ---------------------------------------------------------------------------

local REQUIRE_STATE = "_simpleui_bounds_require"
local PAINT_STATE   = "_simpleui_bounds_paint"

function M.installButtonBoundsDebug()
    local Button = package.loaded["ui/widget/button"]
    if Button then return M._wrapButtonPaintTo(Button) end
    -- Button is not loaded yet: wrap its paintTo when require first loads it.
    local state = HookState.acquire(_G, REQUIRE_STATE)
    if not state then return end
    local orig_require = _G.require
    HookState.add(state, _G, "require", function(modname, ...)
        local result = orig_require(modname, ...)
        if modname == "ui/widget/button" and type(result) == "table" then
            M._wrapButtonPaintTo(result)
        end
        return result
    end)
end

function M._wrapButtonPaintTo(Button)
    local state = HookState.acquire(Button, PAINT_STATE)
    if not state then return end
    local orig_paintTo = Button.paintTo
    HookState.add(state, Button, "paintTo", function(btn_self, bb, x, y)
        orig_paintTo(btn_self, bb, x, y)
        if not SUISettings:isTrue("simpleui_debug_button_bounds") then return end
        local dimen = btn_self:getSize()
        if not dimen then return end
        bb:paintBorder(x, y, dimen.w, dimen.h, 2, SUIStyle.COLOR.debug)
    end)
end

function M.install(plugin)
    if SUISettings:isTrue("simpleui_debug_button_bounds") then
        M.installButtonBoundsDebug()
    end
end

return M
