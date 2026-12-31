-- sui_style_menu.lua — Simple UI
-- Settings > Style.

local Accent      = require("infra/sui_accent")
local Backdrop    = require("infra/sui_backdrop")
local Config      = require("infra/sui_config")
local Dialogs     = require("features/dialogs/sui_dialogs")
local Refresh     = require("screens/settings/sui_settings_refresh")
local SUISettings = require("infra/sui_store")
local UI          = require("infra/sui_core")
local _           = require("infra/sui_i18n").translate

local Menu = {}

-- Redraws what is painted in the palette colours after one of them changed:
-- every bar and the Home Screen when a surface takes the colour as its tone
-- (`surfaces`), else the navigation bars and the Home Screen; the Library
-- too when `library` is true.
local function refreshPalette(plugin, surfaces, library)
    UI.invalidateDimCache()
    if surfaces then
        Refresh.layout(plugin, { keep_wallpaper = true })
    else
        plugin:_rebuildAllNavbars()
        Refresh.homeScreen()
    end
    require("screens/sui_titlebar").refreshAccent()
    if library then Refresh.library() end
end

-- Diameter of the disc ending a colour row, relative to the body font size.
local COLOR_DISC_SCALE = 1.4

-- Row that opens the colour picker for one palette colour. `spec`:
--   text, window  title of the row and picker, and name of the picker window
--   clear_text    label of the picker button that clears the colour
--   get_hex       the stored "#RRGGBB", or nil while none is set
--   unset_text    function returning what the row shows while none is set
--   apply         function(hex | nil) storing the choice and redrawing what uses it
local function makeColorItem(ctx_menu, spec)
    local function openPicker()
        require("features/sui_accent_picker").show{
            title      = spec.text,
            name       = spec.window,
            hex        = spec.get_hex(),
            clear_text = spec.clear_text,
            on_apply   = function(hex)
                spec.apply(hex)
                ctx_menu.refresh()
            end,
        }
    end
    return {
        text           = spec.text,
        keep_menu_open = true,
        callback       = openPicker,
        -- In a window the row ends with a disc showing the colour, or with
        -- text while none is set.
        sui_build      = function(ctx, _item)
            local SUIStyle = require("features/sui_style")
            local hex      = spec.get_hex()
            local size     = math.floor(ctx.SZ(SUIStyle.FS_BODY) * COLOR_DISC_SCALE)
            return require("engines/sui_window").ListRow{
                title        = _item.text,
                inner_w      = ctx.inner_w,
                right_widget = hex and SUIStyle.buildColorChip(size, size, Accent.toColor(hex)) or nil,
                right_value  = not hex and spec.unset_text() or nil,
                on_tap       = openPicker,
            }
        end,
    }
end

-- Style > Colors: the accent of the active controls and the secondary
-- colour of the surfaces.
local function makeColorItems(plugin, ctx_menu)
    local SUIStyle = require("features/sui_style")
    return {
        makeColorItem(ctx_menu, {
            text         = _("Accent Color"),
            window       = "sui_win_accent",
            clear_text   = _("Clear"),
            get_hex      = Accent.getHex,
            unset_text   = function() return _("Not set") end,
            apply        = function(hex)
                local first = hex ~= nil and Accent.getHex() == nil
                Accent.setHex(hex)
                -- Setting the first accent moves the gray surfaces to the secondary.
                local adopted = first and Accent.isEnabled() and Backdrop.adoptSecondary()
                -- A secondary that follows the accent changes with it. Library
                -- badges, folder names and captions are rebuilt with the new colour.
                local follows = not Accent.isSecondaryCustom()
                refreshPalette(
                    plugin,
                    adopted
                        or Backdrop.usesTone(Backdrop.TONE.ACCENT)
                        or follows and Backdrop.usesTone(Backdrop.TONE.SECONDARY),
                    true)
            end,
        }),
        makeColorItem(ctx_menu, {
            text         = _("Secondary Color"),
            window       = "sui_win_secondary",
            clear_text   = _("Follow accent"),
            get_hex      = function() return Accent.isSecondaryCustom() and Accent.getSecondaryHex() or nil end,
            unset_text   = function()
                return Accent.getHex() and _("Follows accent") or _("Not set")
            end,
            apply        = function(hex)
                Accent.setSecondaryHex(hex)
                if SUIStyle.usesColor("secondary") then
                    refreshPalette(plugin, Backdrop.usesTone(Backdrop.TONE.SECONDARY), true)
                end
            end,
        }),
    }
end

function Menu.items(plugin, ctx_menu)
    -- Name of the UI font in use, or "Default".
    local function uiFontValue()
        if not SUISettings:isTrue("simpleui_ui_font_enabled") then return _("Default") end
        return SUISettings:get("simpleui_ui_font_name") or "Noto Sans"
    end

    -- Style > Module Labels: the heading above each homescreen module.
    -- The "Style" row picks Classic or All caps; below it sit the Font,
    -- Size and Style of the selected style, plus Letter Spacing for All
    -- caps. Color (Default, Accent, Secondary) applies to both styles. Each style keeps its own values. Settings-window section
    -- headers use a fixed all-caps look independent of this choice.
    local function makeSectionLabelItems()
        local LabelStyle = require("features/sui_label_style")
        local SUIStyle   = require("features/sui_style")
        local function refreshLabels()
            Refresh.layout(plugin)
            ctx_menu.refresh()
        end
        local function isCaps() return LabelStyle.isCaps() end
        local function isClassic() return not LabelStyle.isCaps() end

        local rows = {
            Config.makeRadioSubmenuItem{
                text      = _("Style"),
                options   = {
                    { value = "classic", label = _("Classic") },
                    { value = "caps",    label = _("All caps") },
                },
                get       = function() return LabelStyle.isCaps() and "caps" or "classic" end,
                set       = function(v) LabelStyle.setCaps(v == "caps") end,
                refresh   = refreshLabels,
                separator = true,
            },
        }

        -- Rows of one style, shown only while that style is selected.
        local function addStyleRows(elem, active)
            local text_style = Config.makeTextStyleItem{
                mod_id  = LabelStyle.MOD_ID,
                elem    = elem,
                title   = _("Module Labels"),
                info    = _("Size of the module labels.\n100% is the default size."),
                refresh = refreshLabels,
                _lc     = _,
            }
            for _i, entry in ipairs(text_style.sub_item_table) do
                entry.enabled_func = active
                rows[#rows + 1] = entry
            end
        end
        -- Offered only while a palette colour is on screen.
        local palette = SUIStyle.paletteOptions(_)
        if #palette > 0 then
            local options = { { value = "none", label = _("Default") } }
            for _i, option in ipairs(palette) do options[#options + 1] = option end
            rows[#rows + 1] = Config.makeRadioSubmenuItem{
                text      = _("Color"),
                options   = options,
                get       = function()
                    local choice = LabelStyle.getColor()
                    return choice and SUIStyle.paletteChoiceAvailable(choice) and choice or "none"
                end,
                set       = function(v) LabelStyle.setColor(v ~= "none" and v or nil) end,
                refresh   = refreshLabels,
                separator = true,
            }
        end
        addStyleRows(LabelStyle.ELEM_CLASSIC, isClassic)
        addStyleRows(LabelStyle.ELEM_CAPS, isCaps)
        rows[#rows + 1] = Config.makeSpinItem{
            text_func     = function() return _("Letter Spacing") end,
            enabled_func  = isCaps,
            title         = _("Letter Spacing"),
            info          = _("Space between the characters of a module label, as a percentage of its text size."),
            get           = LabelStyle.getTrackingPct,
            value_min     = LabelStyle.TRACK_MIN,
            value_max     = LabelStyle.TRACK_MAX,
            value_step    = LabelStyle.TRACK_STEP,
            default_value = LabelStyle.TRACK_DEF,
            unit          = "%",
            set           = function(v) LabelStyle.setTrackingPct(v) end,
            refresh       = refreshLabels,
        }
        return rows
    end

    local items = {
        -- ── UI Font ───────────────────────────────────────────────────
        {
            text = _("UI Font"),
            value_func     = uiFontValue,
            sub_item_table_func = function()
                local ok_ss, SUIStyle = pcall(require, "features/sui_style")
                if not ok_ss or not SUIStyle then return {} end
                local ok_fi, items = pcall(SUIStyle.makeFontMenuItems)
                if not ok_fi or type(items) ~= "table" then return {} end
                return items
            end,
        },
        -- ── Global Text Size ──────────────────────────────────────────
        -- Global scale applied to every KOReader UI text size, via a
        -- patch on ui/font.lua's Font:getFace() (sui_style_patches.lua
        -- patchFontGetFace) — covers native menus/dialogs AND
        -- SimpleUI's own widgets alike, not just Simple UI. Does not
        -- affect the book's reading font size (crengine, separate
        -- system). Like the UI Font picker above, a restart is needed
        -- to fully apply it everywhere (the scale is captured once, at
        -- plugin-init patch time).
        Config.makeSpinItem{
            text_func    = function() return _("Global Text Size") end,
            title        = _("Global Text Size"),
            info         = _("Global scale applied to all of KOReader's interface text — menus, dialogs, titles, and Simple UI. It does not change the book's reading font size, which has its own setting.\n100% is the default size. Useful when a chosen UI font (see UI Font above) renders smaller or larger than usual."),
            get          = Config.getFontScalePct,
            value_min    = Config.FONT_SCALE_MIN,
            value_max    = Config.FONT_SCALE_MAX,
            value_step   = Config.FONT_SCALE_STEP,
            default_value= Config.FONT_SCALE_DEF,
            unit         = "%",
            set          = function(value)
                Config.setFontScalePct(value)
                Dialogs.askRestart{ text = _("A restart is required to apply the new text size everywhere.\n\nRestart now?") }
            end,
        },
        -- ── Icons ─────────────────────────────────────────────────────
        {
            text                = _("Icons"),
            sub_item_table_func = function()
                return require("screens/settings/sui_icons_menu").items(plugin, ctx_menu)
            end,
        },
        -- ── Module Labels ─────────────────────────────────────────────
        {
            text                = _("Module Labels"),
            value_func          = function()
                return require("features/sui_label_style").isCaps() and _("All caps") or _("Classic")
            end,
            sub_item_table_func = makeSectionLabelItems,
        },
        -- ── Progress Bar Type ─────────────────────────────────────────
        {
            text      = _("Progress Bar Type"),
            separator = true,
            sub_item_table = {
                {
                    text           = _("Flat"),
                    radio          = true,
                    checked_func   = function() return (SUISettings:get("simpleui_style_progress_bar_type") or "flat") == "flat" end,
                    keep_menu_open = true,
                    callback       = function()
                        SUISettings:set("simpleui_style_progress_bar_type", "flat")
                        Refresh.homeScreen()
                        ctx_menu.refresh()
                    end,
                },
                {
                    text           = _("Framed"),
                    radio          = true,
                    checked_func   = function() return (SUISettings:get("simpleui_style_progress_bar_type") or "flat") == "framed" end,
                    keep_menu_open = true,
                    separator      = true,
                    callback       = function()
                        SUISettings:set("simpleui_style_progress_bar_type", "framed")
                        Refresh.homeScreen()
                        ctx_menu.refresh()
                    end,
                },
                {
                    text           = _("Rounded"),
                    checked_func   = function() return SUISettings:isTrue("simpleui_style_progress_bar_rounded") end,
                    keep_menu_open = true,
                    callback       = function()
                        SUISettings:set("simpleui_style_progress_bar_rounded",
                            not SUISettings:isTrue("simpleui_style_progress_bar_rounded"))
                        Refresh.homeScreen()
                        ctx_menu.refresh()
                    end,
                },
            },
        },
    }
    items[#items + 1] = {
        text                = _("Hide Menu Items"),
        sub_item_table_func = function() return require("features/sui_menu_hide").makeMenuItems(ctx_menu) end,
    }
    if Accent.isSupported() then
        table.insert(items, 1, {
            text                = _("Colors"),
            sub_item_table_func = function() return makeColorItems(plugin, ctx_menu) end,
        })
    end
    return items
end

return Menu
