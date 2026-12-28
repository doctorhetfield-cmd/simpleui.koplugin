-- sui_launcher_plugins.lua — Simple UI
-- Finds the live plugins the Launcher can open and reads their main menu
-- entries. Plugin code only runs from scan() and resolve(), and from the `run`
-- and `items_func` functions that resolve() returns.

local Menu         = require("features/launcher/sui_launcher_menu")
local PluginLoader = require("pluginloader")
local logger       = require("logger")

local MENU_ORDERS = {
    require("ui/elements/filemanager_menu_order"),
    require("ui/elements/reader_menu_order"),
}
local TOOLS_MENUS = { network = true, more_tools = true, tools = true, search = true, help = true }
local SELF_KEY = "simpleui"

local Plugins = {}

-- ---------------------------------------------------------------------------
-- Section
-- ---------------------------------------------------------------------------

local function parentOf(order, id)
    for parent, children in pairs(order) do
        if parent ~= "KOMenu:menu_buttons" then
            for _, child in ipairs(children) do
                if child == id then return parent end
            end
        end
    end
end

-- Walks up from `id`, or from its parent unless `include_self`. Returns nil
-- when neither menu order knows the id.
local function lookupSection(id, include_self)
    local found
    for _, order in ipairs(MENU_ORDERS) do
        local node = parentOf(order, id)
        if node or (include_self and order[id]) then
            found = "settings"
            if include_self then node = id end
            while node do
                if TOOLS_MENUS[node] then return "tools" end
                node = parentOf(order, node)
            end
        end
    end
    return found
end

--- "tools" or "settings", from where the menus place `id`, else `hint`.
function Plugins.section(id, hint)
    return lookupSection(id) or (hint and lookupSection(hint, true)) or "tools"
end

-- ---------------------------------------------------------------------------
-- Titles
-- ---------------------------------------------------------------------------

local function isPrivateUse(cp)
    return (cp >= 0xE000 and cp <= 0xF8FF)
        or (cp >= 0xF0000 and cp <= 0xFFFFD)
        or (cp >= 0x100000 and cp <= 0x10FFFD)
end

-- Code point and byte length of a leading 3 or 4 byte UTF-8 character.
local function leadingCodepoint(text)
    local char = text:match("^[\224-\244][\128-\191]+")
    if not char then return end
    local cp = char:byte(1) % (#char == 3 and 16 or 8)
    for i = 2, #char do cp = cp * 64 + char:byte(i) % 64 end
    return cp, #char
end

--- Splits the icon-font characters in front of `text`: returns the first one
--- as "nerd:XXXX" (or nil) and the remaining text.
function Plugins.splitGlyph(text)
    local icon
    while true do
        local cp, len = leadingCodepoint(text)
        if not cp or not isPrivateUse(cp) then return icon, text end
        icon = icon or string.format("nerd:%04X", cp)
        text = text:sub(len + 1):gsub("^%s+", "")
    end
end

local function capitalise(key)
    return (key:gsub("^%l", string.upper))
end

local function itemText(item)
    if item.text_func then
        local ok, text = pcall(item.text_func)
        if ok and type(text) == "string" then return text end
        if not ok then logger.warn("simpleui launcher: text_func:", text) end
    end
    return item.text
end

-- ---------------------------------------------------------------------------
-- Plugins
-- ---------------------------------------------------------------------------

--- The live instance of a plugin, or nil. The loader's table is emptied when
--- the reader or the file manager closes, so both are also asked.
function Plugins.instance(key)
    local instance = PluginLoader:getPluginInstance(key)
    if instance then return instance end
    for _, name in ipairs({ "apps/reader/readerui", "apps/filemanager/filemanager" }) do
        local ui = package.loaded[name]
        instance = ui and ui.instance and ui.instance[key]
        if type(instance) == "table" then return instance end
    end
end

-- The menu items the plugin adds, as { { id, item } } ordered by id.
local function menuEntries(key, instance)
    local probe = {}
    if type(instance.addToMainMenu) ~= "function" then return {} end
    local ok, err = pcall(instance.addToMainMenu, instance, probe)
    if not ok then
        logger.warn("simpleui launcher:", key, err)
        return {}
    end
    local entries = {}
    for id, item in pairs(probe) do
        if type(item) == "table" then entries[#entries + 1] = { id = id, item = item } end
    end
    table.sort(entries, function(a, b) return tostring(a.id) < tostring(b.id) end)
    return entries
end

-- The entry standing for the plugin: the one named after it, or the only one.
local function mainEntry(key, entries)
    for _, entry in ipairs(entries) do
        if entry.id == key then return entry end
    end
    if #entries == 1 then return entries[1] end
end

local function titleAndGlyph(key, instance, main)
    local text
    if main then
        text = itemText(main.item)
    else
        text = instance.fullname
    end
    local glyph, title = Plugins.splitGlyph(type(text) == "string" and text or "")
    if title == "" then title = capitalise(key) end
    return title, glyph
end

--- Lists the plugins with a menu entry, by title.
function Plugins.scan()
    local out = {}
    for _, plugin in ipairs(PluginLoader.enabled_plugins or {}) do
        local key = plugin.name
        local instance = key ~= SELF_KEY and Plugins.instance(key)
        local entries = instance and menuEntries(key, instance)
        if entries and #entries > 0 then
            local main = mainEntry(key, entries)
            local title, glyph = titleAndGlyph(key, instance, main)
            local section = "settings"
            for _, entry in ipairs(main and { main } or entries) do
                if Plugins.section(entry.id, entry.item.sorting_hint) == "tools" then
                    section = "tools"
                end
            end
            out[#out + 1] = { key = key, title = title, glyph = glyph, section = section }
        end
    end
    table.sort(out, function(a, b)
        local at, bt = a.title:lower(), b.title:lower()
        if at ~= bt then return at < bt end
        return a.key < b.key
    end)
    return out
end

--- What a tap on the plugin does: run it, or show native menu items (not yet
--- adapted). Returns nil when there is nothing available. `run` may raise.
function Plugins.resolve(key)
    local instance = Plugins.instance(key)
    if not instance then return end
    local entries = menuEntries(key, instance)
    if #entries == 0 then return end
    local main = mainEntry(key, entries)
    local title = titleAndGlyph(key, instance, main)
    if not main then
        local items = {}
        for i, entry in ipairs(entries) do items[i] = entry.item end
        return { kind = "menu", title = title, items = items }
    end

    local item = main.item
    if not Menu.isEnabled(item) then return end
    -- As in the native menu, an input wins over a submenu, and that over a callback.
    if item.tap_input or item.tap_input_func then
        return { kind = "run", title = title, run = function() Menu.showInput(item) end }
    end
    if item.sub_item_table_func then
        local ok, items = pcall(item.sub_item_table_func)
        if not ok or type(items) ~= "table" then
            logger.warn("simpleui launcher:", key, items)
            return
        end
        return { kind = "menu", title = title, items = items, items_func = item.sub_item_table_func }
    end
    if item.sub_item_table then
        return { kind = "menu", title = title, items = item.sub_item_table }
    end
    if item.callback_func or item.callback then
        return { kind = "run", title = title, run = function(host)
            local callback = item.callback_func and item.callback_func() or item.callback
            if callback then callback(host) end
        end }
    end
end

return Plugins
