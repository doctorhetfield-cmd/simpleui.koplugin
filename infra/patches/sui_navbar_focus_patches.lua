-- sui_navbar_focus_patches.lua — SimpleUI
-- Down past the last item of a native menu enters the navbar tabs instead of
-- wrapping to the top; Left/Right past the edge of a row turn the page. Without
-- these, a menu cannot be paged or left with the D-pad alone.

local FocusManager = require("ui/widget/focusmanager")
local Event        = require("ui/event")
local UIManager    = require("ui/uimanager")
local Focus        = require("engines/sui_focus")
local HookState    = require("infra/sui_hook_state")
local NavbarFocus  = require("screens/sui_navbar_focus")

local STATE = "_simpleui_navbar_focus"

local M = {}

-- Takes the focus look off the selected item of `menu`. Returns the item.
local function unfocusSelected(menu)
    local item = menu:getFocusItem()
    if item then item:handleEvent(Event:new("Unfocus")) end
    return item
end

-- Turns to another page of a paginated menu and selects its first item (or
-- the last, going back).
local function turnPage(menu, page, last)
    menu:onGotoPage(page)
    local rows = menu.layout or {}
    local y
    for i, row in ipairs(rows) do
        local item = row[1]
        if type(item) == "table" and item._underline_container then
            y = i
            if not last then break end
        end
    end
    if not y then return false end
    -- Without a touch screen the new page shows with its first item focused.
    unfocusSelected(menu)
    menu.selected.y = y
    menu.selected.x = last and #rows[y] or 1
    return true
end

function M.install()
    local state = HookState.acquire(FocusManager, STATE)
    if not state then return end
    local orig, origX
    orig = HookState.add(state, FocusManager, "_wrapAroundY", function(self, dy)
        if dy > 0 then
            local host = NavbarFocus.hostFor(self)
            local bridge = host and NavbarFocus.enter(host)
            if bridge then
                bridge.menu = self
                -- Returning false ends the move without re-focusing the item.
                -- The bridge refreshes the bar only: the item refreshes its own area.
                local item = unfocusSelected(self)
                if item and item.dimen then UIManager:setDirty(host, "fast", Focus.regionOf(item)) end
                return false
            end
        end
        return orig(self, dy)
    end)
    origX = HookState.add(state, FocusManager, "_wrapAroundX", function(self, dx)
        local page, total = self.page or 1, self.page_num or 1
        if self.onGotoPage and total > 1 and NavbarFocus.hostFor(self) then
            local to = page + dx
            if to >= 1 and to <= total and turnPage(self, to, dx < 0) then return true end
        end
        return origX(self, dx)
    end)
end

return M
