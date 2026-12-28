-- sui_launcher_window.lua — Simple UI
-- The Launcher window: a grid of the saved entries. A tap runs a plugin or a
-- system action, or shows the plugin's menu as a page of the window. Entries
-- are added, arranged and customised from pages of the same window.

local Device          = require("device")
local Font            = require("ui/font")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local TextBoxWidget   = require("ui/widget/textboxwidget")
local UIManager       = require("ui/uimanager")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local Screen          = Device.screen

local ActionSheet = require("engines/sui_action_sheet")
local Backdrop    = require("infra/sui_backdrop")
local Config      = require("infra/sui_config")
local Dialogs     = require("features/dialogs/sui_dialogs")
local Menu        = require("features/launcher/sui_launcher_menu")
local Plugins     = require("features/launcher/sui_launcher_plugins")
local QA          = require("features/sui_quickactions")
local QARenderer  = require("engines/sui_quickactions_render")
local Store       = require("features/launcher/sui_launcher_store")
local SUIStyle    = require("features/sui_style")
local SUIWindow   = require("engines/sui_window")
local UI          = require("infra/sui_core")
local _           = require("infra/sui_i18n").translate

local LauncherWindow = {}

--- What the tile of `entry` shows: { icon, label, dim }.
function LauncherWindow.entryView(entry)
    local is_plugin = entry.type == "plugin"
    return {
        icon  = entry.icon or entry.glyph
            or (is_plugin and Config.CUSTOM_PLUGIN_ICON or Config.CUSTOM_DISPATCHER_ICON),
        label = entry.label or entry.title,
        dim   = is_plugin and not Plugins.instance(entry.key),
    }
end

--- Does what a tap on `entry` does, from the screen context `ctx`. Once it has
--- closed the window, further calls with that context are ignored.
function LauncherWindow.launch(entry, ctx)
    if ctx.closed then return end
    local label = entry.label or entry.title

    local function closeAndRun(fn)
        ctx.closed = true
        ctx.close()
        UIManager:nextTick(fn)
    end

    if entry.type == "action" then
        closeAndRun(function() QA.runSystemAction(entry.key, label, UI.Notify.toast) end)
        return
    end

    local resolved = Plugins.resolve(entry.key)
    if not resolved then
        UI.Notify.toast(string.format(_("Plugin not available: %s"), label))
    elseif resolved.kind == "run" then
        closeAndRun(function() Menu.guard(resolved.run, Menu.host{}) end)
    else
        -- The plugin's menu is read as the submenu of one item, so it is
        -- refreshed like any other.
        local entry_table = { { text = label, sub_item_table = resolved.items } }
        local host = Menu.host{
            item_table = entry_table,
            close      = ctx.close,
            repaint    = ctx.repaint,
            pop        = function(levels) ctx.pop{ levels = levels } end,
            current    = function() return ctx.current().params.items_func end,
        }
        local items_func = Menu.adapt(entry_table, host)[1].sub_item_table_func
        ctx.push("nested_menu", { title = label, items = items_func(), items_func = items_func })
    end
end

-- The Rename and Change icon actions of `entry`, as { text, callback }.
local function editActions(entry, repaint)
    local name = entry.label or entry.title
    return {
        { text = _("Rename"), callback = function()
            Dialogs.prompt{
                title       = _("Rename"),
                value       = name,
                allow_empty = true,
                on_submit   = function(text)
                    Store.setLabel(entry.type, entry.key, text)
                    repaint()
                end,
            }
        end },
        { text = _("Change icon"), callback = function()
            QA.showIconPicker{
                icon          = entry.icon,
                default_label = name .. " (" .. _("default") .. ")",
                allow_nerd    = true,
                on_select     = function(icon)
                    Store.setIcon(entry.type, entry.key, icon)
                    repaint()
                end,
            }
        end },
    }
end

--- The Rename, Change icon and Remove actions of `entry`, as { text, callback };
--- `repaint` runs after a change.
function LauncherWindow.entryActions(entry, repaint)
    local actions = editActions(entry, repaint)
    actions[#actions + 1] = { text = _("Remove"), callback = function()
        Store.remove(entry.type, entry.key)
        repaint()
    end }
    return actions
end

local function showEntrySheet(entry, repaint)
    ActionSheet.show{
        title      = entry.label or entry.title,
        auto_close = true,
        fit_width  = true,
        sections   = { ActionSheet.list(LauncherWindow.entryActions(entry, repaint)) },
    }
end

--- The checked rows of the plugins or of the system actions (`kind` is "plugin"
--- or "action"), for SUIWindow.RowPage. A tap adds or removes the entry and
--- calls `repaint`.
function LauncherWindow.pickerItems(kind, repaint)
    local listed = {}
    for _i, entry in ipairs(Store.list()) do
        if entry.type == kind then listed[entry.key] = true end
    end

    local function row(key, title, glyph)
        local item = { text = title, checked = listed[key] == true }
        item.on_tap = function()
            item.checked = not item.checked
            if item.checked then
                Store.add{ type = kind, key = key, title = title, glyph = glyph }
            else
                Store.remove(kind, key)
            end
            repaint()
        end
        return item
    end

    local items = {}
    if kind == "action" then
        for _i, action in ipairs(QA.scanSystemActions()) do
            items[#items + 1] = row(action.id, action.title)
        end
        return items
    end

    local found = Plugins.scan()
    for _i, section in ipairs({ { "tools", _("Tools") }, { "settings", _("Settings") } }) do
        local titled
        for _j, plugin in ipairs(found) do
            if plugin.section == section[1] then
                if not titled then
                    items[#items + 1] = { text = section[2], dim = true }
                    titled = true
                end
                items[#items + 1] = row(plugin.key, plugin.title, plugin.glyph)
            end
        end
    end
    return items
end

-- One widget per row of tiles, so the window paginates between rows.
local function gridRows(ctx, entries)
    local mqa = require("modules/sui_module_quick_actions")
    local inner_w = ctx.inner_w
    local cols = math.max(3, math.min(6, math.floor(inner_w / (ctx.SZ(Screen:scaleBySize(70)) * 1.18))))
    local frame_sz = math.floor(inner_w * 0.86 / cols)
    local d = mqa.getQADims(math.max(0.45, math.min(1.4, frame_sz / mqa.FRAME_SZ)))
    local gap_w = math.min(ctx.SZ(Screen:scaleBySize(20)), math.floor((inner_w - cols * d.frame_sz) / (cols - 1)))
    local gap_h = ctx.SZ(Screen:scaleBySize(20))
    local left = math.floor((inner_w - cols * d.frame_sz - (cols - 1) * gap_w) / 2)
    local surface = Backdrop.resolveDefault("button")

    local function onTap(index) LauncherWindow.launch(entries[index], ctx) end
    local function onHold(index) showEntrySheet(entries[index], ctx.repaint) end

    local rows = {}
    for first = 1, #entries, cols do
        local row = HorizontalGroup:new{ align = "top", HorizontalSpan:new{ width = left } }
        for i = first, math.min(first + cols - 1, #entries) do
            if i > first then row[#row + 1] = HorizontalSpan:new{ width = gap_w } end
            row[#row + 1] = QARenderer.buildCell(i, {
                entry      = LauncherWindow.entryView(entries[i]),
                icon_sz    = d.icon_sz,
                frame_sz   = d.frame_sz,
                frame_pad  = d.frame_pad,
                corner_r   = d.corner_r,
                shape      = "rounded_square",
                surface    = surface,
                show_label = true,
                lbl_sp     = d.lbl_sp,
                lbl_h      = d.lbl_h,
                lbl_fs     = d.lbl_fs,
                on_tap_fn  = onTap,
                on_hold_fn = onHold,
            })
        end
        rows[#rows + 1] = VerticalGroup:new{ align = "left", VerticalSpan:new{ width = gap_h }, row }
    end
    return rows
end

local function buildRoot(ctx)
    local entries = Store.list()
    if #entries == 0 then
        return SUIWindow.RowPage{
            items      = {},
            inner_w    = ctx.inner_w,
            empty_text = _("Add the plugins you want to open from here."),
        }
    end
    return gridRows(ctx, entries)
end

local function buildAdd(ctx)
    local function row(kind, title)
        return { text = title, show_chevron = true, on_tap = function()
            ctx.push("picker", { kind = kind, title = title })
        end }
    end
    return SUIWindow.RowPage{
        items   = { row("plugin", _("Plugins")), row("action", _("System Actions")) },
        inner_w = ctx.inner_w,
    }
end

-- The rows are made once per opening, so ticking one does not scan again.
local function buildPicker(ctx)
    local params = ctx.current().params
    local is_plugin = params.kind == "plugin"
    params.items = params.items or LauncherWindow.pickerItems(params.kind, ctx.repaint)
    local page = SUIWindow.RowPage{
        items      = params.items,
        inner_w    = ctx.inner_w,
        empty_text = is_plugin and _("No plugins found.") or _("No system actions found."),
    }
    local reader = package.loaded["apps/reader/readerui"]
    if is_plugin and not (reader and reader.instance) then
        page[#page + 1] = VerticalGroup:new{
            align = "left",
            VerticalSpan:new{ width = ctx.SZ(Screen:scaleBySize(6)) },
            TextBoxWidget:new{
                text    = _("Plugins that only work with a book open are listed while reading."),
                face    = Font:getFace(SUIStyle.FACE_REGULAR, ctx.SZ(SUIStyle.FS_CAPTION)),
                fgcolor = SUIStyle.COLOR.text_dim,
                width   = ctx.inner_w,
            },
        }
    end
    return page
end

local function arrangeParams(repaint)
    return {
        title      = _("Arrange Items"),
        items_func = function()
            local items = {}
            for i, entry in ipairs(Store.list()) do
                local more = {}
                for j, action in ipairs(editActions(entry, repaint)) do
                    more[j] = { text = action.text, on_tap = action.callback }
                end
                items[i] = { text = entry.label or entry.title, entry = entry, more_items = more }
            end
            return items
        end,
        on_delete  = function(item) Store.remove(item.entry.type, item.entry.key) end,
        on_change  = function(items)
            local entries = {}
            for i, item in ipairs(items) do entries[i] = item.entry end
            Store.setOrder(entries)
        end,
    }
end

local function buildFooter(ctx)
    local add = { text = _("Add"), on_tap = function() ctx.push("add") end }
    if #Store.list() == 0 then
        return SUIWindow.CenteredButtonFooter(ctx, add)
    end
    return SUIWindow.TwoButtonFooter(ctx, add,
        { text = _("Edit"), on_tap = function() ctx.push("arrange", arrangeParams(ctx.repaint)) end })
end

-- A plugin's menu page. The adapted items repaint or close the window
-- themselves, so the table gets no repaint of its own.
local function buildMenu(ctx)
    return SUIWindow.MenuTable{
        items      = ctx.current().params.items_func(),
        inner_w    = ctx.inner_w,
        push_stack = function(_id, params) ctx.push("nested_menu", params) end,
    }
end

--- Opens the window; `on_close` runs when it closes.
--- @return SUIWindow
function LauncherWindow.show(on_close)
    local screens = SUIWindow.makeSettingsScreens(buildRoot)
    screens.nested_menu = buildMenu
    screens.add         = buildAdd
    screens.picker      = buildPicker
    local win = SUIWindow:new{
        name                   = "sui_win_launcher",
        icon                   = "group",
        title                  = SUIWindow.paramsTitle(_("Launcher")),
        position               = "center",
        auto_height_per_screen = true,
        keeps_screen           = true,
        screens                = screens,
        screen_footers         = { __root__ = buildFooter },
        on_close               = on_close,
    }
    win:show()
    return win
end

return LauncherWindow
