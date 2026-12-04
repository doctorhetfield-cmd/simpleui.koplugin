-- sui_bounds_debug_patches.lua — SimpleUI
-- Debug overlay that outlines every button's tap target.

local SUISettings = require("infra/sui_store")
local SUIStyle    = require("features/sui_style")

local M = {}

-- ---------------------------------------------------------------------------
-- Debug: button bounds overlay
-- When "simpleui_debug_button_bounds" is enabled, wraps Button:paintTo so
-- every button draws a 2px border over itself, making it easy to verify
-- the actual tap target real estate on device.
-- ---------------------------------------------------------------------------

function M.installButtonBoundsDebug(plugin)
    local Button = package.loaded["ui/widget/button"]
    if not Button then
        -- Button not loaded yet; defer until first use via a lazy wrapper on
        -- the Button module loader — we hook require instead.
        local orig_require = _G.require
        plugin._orig_require_for_bounds = orig_require
        _G.require = function(modname, ...)
            local result = orig_require(modname, ...)
            if modname == "ui/widget/button" and not result._simpleui_bounds_patched then
                M._wrapButtonPaintTo(plugin, result)
            end
            return result
        end
        return
    end
    if not Button._simpleui_bounds_patched then
        M._wrapButtonPaintTo(plugin, Button)
    end
end

function M._wrapButtonPaintTo(plugin, Button)
    local Blitbuffer = require("ffi/blitbuffer")
    local orig_paintTo = Button.paintTo
    plugin._orig_button_paintTo = orig_paintTo
    Button._simpleui_bounds_patched = true

    Button.paintTo = function(btn_self, bb, x, y)
        orig_paintTo(btn_self, bb, x, y)
        if not SUISettings:isTrue("simpleui_debug_button_bounds") then return end
        local dimen = btn_self:getSize()
        if not dimen then return end
        bb:paintBorder(x, y, dimen.w, dimen.h, 2, SUIStyle.COLOR.debug)
    end
end

function M.uninstallButtonBoundsDebug(plugin)
    -- Restore the require hook if we set one.
    if plugin._orig_require_for_bounds then
        _G.require = plugin._orig_require_for_bounds
        plugin._orig_require_for_bounds = nil
    end
    -- Restore Button:paintTo if Button was already loaded when we patched it.
    local Button = package.loaded["ui/widget/button"]
    if Button and plugin._orig_button_paintTo then
        Button.paintTo = plugin._orig_button_paintTo
        plugin._orig_button_paintTo     = nil
        Button._simpleui_bounds_patched = nil
    end
end
function M.install(plugin)
    if SUISettings:isTrue("simpleui_debug_button_bounds") then
        M.installButtonBoundsDebug(plugin)
    end
end

function M.uninstall(plugin)
    M.uninstallButtonBoundsDebug(plugin)
end

return M
