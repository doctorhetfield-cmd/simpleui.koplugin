-- sui_launcher_menu.lua — Simple UI
-- Turns the menu items of a plugin into SUIWindow.MenuTable items that behave
-- as in the native menu. The adapted items close or repaint the window
-- themselves, through a stand-in for the native menu, one per submenu page.

local TouchMenu = require("ui/widget/touchmenu")
local UIManager = require("ui/uimanager")
local logger    = require("logger")
local UI        = require("infra/sui_core")
local _         = require("infra/sui_i18n").translate

local Menu = {}

local function noop() end

-- Methods of the native menu without a stand-in do nothing; other fields are nil.
local host_mt = { __index = function(_self, name)
    if type(TouchMenu[name]) == "function" then return noop end
end }

-- `parents` are the hosts of the pages above, outermost first, and `page` is
-- the reader of the host's own page.
local function newHost(window, parents, page)
    local stack = {}
    for i, parent in ipairs(parents) do stack[i] = parent.item_table end
    local host = setmetatable({
        item_table       = {},
        item_table_stack = stack,
        _window          = window,
        _parents         = parents,
    }, host_mt)

    function host:closeMenu() window.close() end
    host.onClose = host.closeMenu

    -- Runs on the next tick, as plugins may drop a parent table right after the
    -- call. The page is then left for the one the stack stands at, which takes
    -- over the rows.
    local scheduled = false
    function host:updateItems()
        if scheduled then return end
        scheduled = true
        UIManager:nextTick(function()
            scheduled = false
            local level  = #host.item_table_stack
            local target = parents[level + 1]
            if target and window.current() == page then
                target.item_table = host.item_table
                window.pop(#parents - level)
            else
                window.repaint()
            end
        end)
    end

    -- Leaves the window stack as soon as it is shown: plugins may close and show
    -- their menu around a dialog, and the host draws nothing and takes no input.
    function host:handleEvent(event)
        if event.handler == "onShow" then UIManager:close(self) end
    end

    function host:backToUpperMenu(no_close)
        if #host.item_table_stack > 0 then
            host.item_table = table.remove(host.item_table_stack)
            host:updateItems()
        elseif not no_close then
            host:closeMenu()
        end
    end
    return host
end

--- Stand-in for the menu object native callbacks receive. `opts.item_table` is
--- the table that holds the adapted items. The functions of the window are
--- optional: `close`, `repaint`, `pop(levels)` and `current`, which returns the
--- `sub_item_table_func` of the page shown.
function Menu.host(opts)
    local host = newHost({
        close   = opts.close or noop,
        repaint = opts.repaint or noop,
        pop     = opts.pop or noop,
        current = opts.current or noop,
    }, {})
    host.item_table = opts.item_table or host.item_table
    return host
end

--- Runs plugin code. An error is logged and shown; returns whether it ran.
function Menu.guard(fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then
        logger.warn("simpleui launcher:", err)
        UI.Notify.toast(string.format(_("Plugin error: %s"), tostring(err)))
    end
    return ok
end

-- Calls a field function while drawing: errors are only logged.
local function read(fn)
    local ok, value = pcall(fn)
    if ok then return true, value end
    logger.warn("simpleui launcher:", value)
    return false
end

local function itemText(item)
    if item.text_func then
        local ok, text = read(item.text_func)
        if ok and text then return text end
    end
    return item.text
end

--- Whether a native item can be tapped; `enabled_func` wins over `enabled`.
function Menu.isEnabled(item)
    if not item.enabled_func then return item.enabled ~= false end
    local ok, enabled = read(item.enabled_func)
    return ok and enabled ~= false
end

--- Opens the native input dialog of an item with tap_input or tap_input_func.
function Menu.showInput(item)
    local input = item.tap_input or item.tap_input_func()
    local InputContainer = require("ui/widget/container/inputcontainer")
    InputContainer:new{}:onInput(setmetatable({
        callback = function(text) Menu.guard(input.callback, text) end,
    }, { __index = input }))
end

-- Tap on an item without a submenu, by the rules of TouchMenu:onMenuSelect.
local function selectItem(item, host)
    if not Menu.isEnabled(item) then return end
    if item.tap_input or item.tap_input_func then
        if not item.keep_menu_open then host:closeMenu() end
        Menu.showInput(item)
        return
    end
    local callback = item.callback_func and item.callback_func() or item.callback
    if not callback then return end
    callback(host)
    if item.checked or item.checked_func then
        if not (item.check_callback_updates_menu or item.check_callback_closes_menu) then
            host:updateItems()
        end
    elseif not item.keep_menu_open then
        host:closeMenu()
    end
end

-- Returns the reader of a submenu, a page with its own host. The native table is
-- built on the first call and kept in the host, where plugins may replace it;
-- the items are adapted on every call, so their texts are current.
local function submenuReader(item, parent)
    local host
    local function fetch(fn)
        Menu.guard(function()
            local items = fn()
            if type(items) == "table" then host.item_table = items end
        end)
    end
    local function reader()
        local native = host and host.item_table
        if not host then
            local parents = { unpack(parent._parents) }
            parents[#parents + 1] = parent
            host = newHost(parent._window, parents, reader)
            fetch(function()
                return item.sub_item_table_func and item.sub_item_table_func() or item.sub_item_table
            end)
        elseif native and native.needs_refresh and native.refresh_func then
            fetch(native.refresh_func)
        end
        return Menu.adapt(host.item_table, host)
    end
    return reader
end

local function adaptItem(item, host)
    local text = itemText(item)
    if not text then return end
    local adapted = {
        text           = text,
        font_func      = item.font_func,
        radio          = item.radio,
        checked_func   = item.checked_func or (item.checked and function() return true end) or nil,
        keep_menu_open = true,
    }
    if not Menu.isEnabled(item) then
        adapted.dim = true
    elseif (item.sub_item_table_func or item.sub_item_table)
            and not (item.tap_input or item.tap_input_func) then
        adapted.sub_item_table_func = submenuReader(item, host)
        -- Keeps MenuTable from reading the submenu to show its value.
        adapted.value_func = noop
    else
        adapted.callback = function() Menu.guard(selectItem, item, host) end
    end
    return adapted
end

--- Native menu items as SUIWindow.MenuTable items. Items without a text are
--- left out. Call it again on each repaint to update texts and states.
function Menu.adapt(items, host)
    local out = {}
    for _i, item in ipairs(items or {}) do
        if type(item) == "table" then out[#out + 1] = adaptItem(item, host) end
    end
    return out
end

return Menu
