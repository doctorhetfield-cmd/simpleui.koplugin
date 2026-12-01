-- sui_window_stack.lua
-- Pure helpers to reorder a UIManager window stack (entries: { widget = w, ... }).

local M = {}

-- Returns the stack index of `widget`, or nil when absent.
function M.indexOf(stack, widget)
    if not (stack and widget) then return nil end
    for i = 1, #stack do
        if stack[i].widget == widget then return i end
    end
    return nil
end

-- Moves `widget` to `index` (clamped to [1, #stack]). False when absent.
function M.moveTo(stack, widget, index)
    local i = M.indexOf(stack, widget)
    if not i then return false end
    index = math.max(1, math.min(index, #stack))
    if i ~= index then
        table.insert(stack, index, table.remove(stack, i))
    end
    return true
end

-- Moves `widget` to the top of the stack. Like UIManager:show, a non-modal
-- widget stays below modal widgets and toasts. False when absent.
function M.moveToTop(stack, widget)
    if not M.indexOf(stack, widget) then return false end
    local top = #stack
    if not widget.modal then
        while top > 1 and stack[top].widget ~= widget
                and (stack[top].widget.modal or stack[top].widget.toast) do
            top = top - 1
        end
    end
    return M.moveTo(stack, widget, top)
end

-- Places `widget` immediately below `anchor`. False when either is absent.
function M.moveBelow(stack, widget, anchor)
    local i = M.indexOf(stack, widget)
    if not (i and M.indexOf(stack, anchor)) then return false end
    if widget == anchor then return true end
    local entry = table.remove(stack, i)
    table.insert(stack, M.indexOf(stack, anchor), entry)
    return true
end

return M
