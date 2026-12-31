-- sui_qa_icon_picker.lua — Simple UI
-- Icon picker shared by the quick actions, Style → Icons and the Launcher.

local lfs       = require("libs/libkoreader-lfs")
local UIManager = require("ui/uimanager")
local Config    = require("infra/sui_config")
local QA        = require("features/sui_quickactions")
local SUIStyle  = require("features/sui_style")
local _         = require("infra/sui_i18n").translate

local M = {}

local function _loadCustomIconList()
    local icons = {}
    local attr  = lfs.attributes(QA.ICONS_DIR)
    if not attr or attr.mode ~= "directory" then return icons end
    for fname in lfs.dir(QA.ICONS_DIR) do
        if fname:match("%.[Ss][Vv][Gg]$") or fname:match("%.[Pp][Nn][Gg]$") then
            local path  = QA.ICONS_DIR .. "/" .. fname
            local label = (fname:match("^(.+)%.[^%.]+$") or fname):gsub("_", " ")
            icons[#icons + 1] = { path = path, label = label }
        end
    end
    table.sort(icons, function(a, b) return a.label:lower() < b.label:lower() end)
    return icons
end

-- Page to type the hex codepoint of a Nerd Font symbol. The first OK previews
-- the symbol and the second confirms it; editing the text starts over. An
-- empty text picks the default icon.
local function _showNerdIconPage(sheet, current_icon, on_pick)
    local hex = current_icon and current_icon:match("^nerd:([0-9A-Fa-f]+)$") or ""
    local note, pending, submit

    local function parse(raw)
        local code = raw:match("^([0-9A-Fa-f]+)$")
        if not (code and #code <= 6) then
            return nil, _("Invalid input. Please enter 1–6 hexadecimal digits (0–9, A–F).")
        end
        local sentinel = "nerd:" .. code:upper()
        if not Config.nerdIconChar(sentinel) then
            return nil, _("Codepoint out of valid Unicode range (0–10FFFF).")
        end
        return sentinel
    end

    local function content()
        local sections = {
            { type = "field", id = 1, value = hex:upper(), hint = _("hex code, e.g. E001") },
        }
        if pending then
            sections[#sections + 1] = {
                type     = "preview",
                icon     = pending,
                title    = "U+" .. pending:match("nerd:(.+)"),
                subtitle = _("Use this Nerd Font icon?"),
            }
        end
        sections[#sections + 1] = { type = "note", text = note }
        return {
            sections = sections,
            footer = {
                { text = _("Cancel"), callback = function() sheet:closePage() end },
                { text = pending and _("Confirm") or _("OK"), primary = true, callback = function() submit() end },
            },
        }
    end

    local function redraw(new_note, new_pending)
        note, pending = new_note, new_pending
        sheet:update(content())
    end

    submit = function()
        local raw = require("util").trim(sheet:getFieldText(1))
        if raw == "" then
            on_pick(nil)
            return
        end
        local sentinel, problem = parse(raw)
        if not sentinel then
            redraw(problem)
        elseif sentinel ~= pending then
            redraw(nil, sentinel)
        else
            on_pick(sentinel)
        end
    end

    local page = content()
    page.title    = _("Nerd Font Icon")
    page.message  = _("Enter the Unicode codepoint (hex) of a Nerd Fonts symbol.\nYou can look up codes with wakamaifondue.com using the file:\n  /koreader/fonts/nerdfonts/symbols.ttf\nLeave blank and press OK to remove a Nerd Font icon.")
    page.on_enter = submit
    page.on_edit  = function() if note or pending then redraw() end end
    sheet:showPage(page)
end

-- Icon picker. `opts`:
--   icon           current icon (path, Nerd sentinel or nil)
--   default_label  label of the entry that picks the default icon
--   allow_nerd     offer the Nerd Font symbols
--   on_select      function(icon|nil) called with the picked icon
--   on_cancel      the picker sheet was dismissed
--   parent         flow sheet (ActionSheet.show) to show the picker on, as a
--                  page, instead of a sheet of its own
function M.showIconPicker(opts)
    local ActionSheet = require("engines/sui_action_sheet")
    local current_icon, on_select, parent = opts.icon, opts.on_select, opts.parent
    local icons   = _loadCustomIconList()
    local is_nerd = Config.isNerdIcon(current_icon)
    local is_svg  = current_icon and not is_nerd
    local sheet   -- the window showing the picker

    -- Leaves the picker: closes its sheet, or the `levels` pages it takes on
    -- `parent`, and reports the icon.
    local function choose(icon, levels)
        if parent then parent:closePage(levels) else sheet:close() end
        on_select(icon)
    end

    local items = {{
        text     = opts.default_label or _("Default"),
        checked  = not current_icon,
        callback = function() choose(nil) end,
    }}
    if opts.allow_nerd then
        items[#items + 1] = {
            text          = _("Nerd Font symbol…"),
            value_preview = is_nerd and current_icon or nil,
            checked       = is_nerd,
            chevron       = true,
            callback      = function()
                _showNerdIconPage(sheet, current_icon, function(icon) choose(icon, 2) end)
            end,
        }
    end
    items[#items + 1] = {
        text     = _("Browse…"),
        sui_icon = "folder",
        callback = function()
            local AssetBrowser = require("engines/sui_asset_browser")
            UIManager:show(AssetBrowser:new{
                path       = QA.ICONS_DIR,
                -- Matches SUIStyle.safeIconPath exactly (single source of
                -- truth) so every format the validator accepts is browsable,
                -- and nothing browsable ever gets rejected downstream.
                -- Format-specific restrictions narrower than this (e.g. tab
                -- bar icons requiring svg/png only) are enforced by each
                -- caller's own on_select guard, not by the picker itself.
                extensions = SUIStyle.SUPPORTED_ICON_EXTS,
                title      = _("Choose icon"),
                onConfirm  = function(path) choose(path) end,
            })
        end,
    }
    if #icons == 0 then
        items[#items + 1] = {
            text    = _("No icons found in:") .. "\n" .. QA.ICONS_DIR,
            enabled = false,
        }
    else
        for _i, icon in ipairs(icons) do
            local p = icon
            items[#items + 1] = {
                text     = p.label,
                preview  = p.path,
                checked  = is_svg and current_icon == p.path or false,
                callback = function() choose(p.path) end,
            }
        end
    end

    local spec = { title = _("Choose icon"), sections = { ActionSheet.list(items) } }
    if parent then
        sheet = parent
        sheet:showPage(spec)
    else
        spec.name       = "sui_win_icon_picker"
        spec.flow       = true
        spec.on_dismiss = opts.on_cancel
        sheet = ActionSheet.show(spec)
    end
end

return M
