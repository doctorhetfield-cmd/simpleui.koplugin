-- sui_behaviour_menu.lua — Simple UI
-- Settings > Home Screen > Behaviour.

local Config      = require("infra/sui_config")
local Dialogs     = require("features/dialogs/sui_dialogs")
local Refresh     = require("screens/settings/sui_settings_refresh")
local SUISettings = require("infra/sui_store")
local UI          = require("infra/sui_core")
local _           = require("infra/sui_i18n").translate

local Menu = {}

-- Host "Start with" menu, already extended with the Home Screen choice and
-- reused as is so the plugin and the host share one menu and one setting.
-- The row label is static; the active choice is the row value (see the
-- row title/value convention in engines/sui_window.lua).
local function startWithItem()
    local FileManagerMenu = require("apps/filemanager/filemanagermenu")
    local item    = FileManagerMenu:getStartWithMenuTable()
    local choices = item.sub_item_table

    for _i, choice in ipairs(choices) do
        choice.keep_menu_open = true
    end

    local function activeChoiceLabel()
        for _i, choice in ipairs(choices) do
            if choice.checked_func and choice.checked_func() then
                return choice.text
            end
        end
        return ""
    end

    item.text_func      = nil
    item.text           = _("Start with")
    item.value_func     = activeChoiceLabel
    return item
end

-- Radio menu for the screen shown after closing a book.
local function bookCloseTargetItem()
    local TARGET = Config.BOOK_CLOSE_TARGET
    return Config.makeRadioSubmenuItem{
        text      = _("After closing a book"),
        options   = {
            { value = TARGET.HOMESCREEN,  label = _("Home Screen")  },
            { value = TARGET.LIBRARY,     label = _("Library")      },
            { value = TARGET.BOOK_FOLDER, label = _("Book Folder")  },
        },
        get = Config.getBookCloseTarget,
        set = Config.setBookCloseTarget,
    }
end

function Menu.items(plugin, ctx_menu)
    local start_items = {
        startWithItem(),
        bookCloseTargetItem(),
        {
            text           = _("Return to Home Screen on Wakeup"),
            checked_func   = function()
                return SUISettings:isTrue("simpleui_hs_return_on_wakeup")
            end,
            keep_menu_open = true,
            callback       = function()
                local on = SUISettings:isTrue("simpleui_hs_return_on_wakeup")
                SUISettings:saveSetting("simpleui_hs_return_on_wakeup", not on)
            end,
        },
    }
    local book_items = {
        {
            text = _("Closing Book Notice"),
            sub_item_table = {
                {
                    text = _("Always"),
                    radio = true,
                    keep_menu_open = true,
                    checked_func = function()
                        local mode = SUISettings:readSetting("simpleui_hs_closing_notice_mode")
                        if not mode then
                            return SUISettings:readSetting("simpleui_hs_closing_notice") ~= false
                        end
                        return mode == "always"
                    end,
                    callback = function()
                        SUISettings:saveSetting("simpleui_hs_closing_notice_mode", "always")
                    end,
                },
                {
                    text = _("Gesture Only"),
                    radio = true,
                    keep_menu_open = true,
                    checked_func = function()
                        return SUISettings:readSetting("simpleui_hs_closing_notice_mode") == "gesture_only"
                    end,
                    callback = function()
                        SUISettings:saveSetting("simpleui_hs_closing_notice_mode", "gesture_only")
                    end,
                },
                {
                    text = _("Never"),
                    radio = true,
                    keep_menu_open = true,
                    checked_func = function()
                        local mode = SUISettings:readSetting("simpleui_hs_closing_notice_mode")
                        if not mode then
                            return SUISettings:readSetting("simpleui_hs_closing_notice") == false
                        end
                        return mode == "never"
                    end,
                    callback = function()
                        SUISettings:saveSetting("simpleui_hs_closing_notice_mode", "never")
                    end,
                },
            },
        },
        {
            text = _("Book Cover Transition"),
            sub_item_table = {
                {
                    text           = _("Show on Open"),
                    checked_func   = function()
                        return SUISettings:isTrue("simpleui_reader_cover_open")
                    end,
                    keep_menu_open = true,
                    callback       = function()
                        local on = SUISettings:isTrue("simpleui_reader_cover_open")
                        SUISettings:saveSetting("simpleui_reader_cover_open", not on)
                    end,
                },
                {
                    text           = _("Show on Close"),
                    checked_func   = function()
                        return SUISettings:isTrue("simpleui_reader_cover_close")
                    end,
                    keep_menu_open = true,
                    callback       = function()
                        local on = SUISettings:isTrue("simpleui_reader_cover_close")
                        SUISettings:saveSetting("simpleui_reader_cover_close", not on)
                    end,
                },
                {
                    text           = _("High-Quality Cover"),
                    checked_func   = function()
                        return SUISettings:isTrue("simpleui_reader_cover_bestquality")
                    end,
                    keep_menu_open = true,
                    callback       = function()
                        local on = SUISettings:isTrue("simpleui_reader_cover_bestquality")
                        SUISettings:saveSetting("simpleui_reader_cover_bestquality", not on)
                    end,
                },
                {
                    text           = _("Preserve Cover Proportions"),
                    checked_func   = function()
                        return SUISettings:isTrue("simpleui_reader_cover_fit")
                    end,
                    keep_menu_open = true,
                    callback       = function()
                        local on = SUISettings:isTrue("simpleui_reader_cover_fit")
                        SUISettings:saveSetting("simpleui_reader_cover_fit", not on)
                    end,
                },
            },
        },
    }
    table.insert(book_items, 1, {
        text           = _("Fast Book Closing"),
        checked_func   = function()
            return SUISettings:isTrue("simpleui_hs_fast_book_close")
        end,
        keep_menu_open = true,
        callback       = function()
            local on = SUISettings:isTrue("simpleui_hs_fast_book_close")
            SUISettings:saveSetting("simpleui_hs_fast_book_close", not on)
        end,
    })
    local layout_items = {
        {
            text_func = function() return _("Scale") end,
            separator = true,
            sub_item_table = {
                {
                    text_func    = function() return _("Lock Scale") end,
                    checked_func = function() return Config.isScaleLinked() end,
                    keep_menu_open = true,
                    separator = true,
                    callback = function()
                        Config.setScaleLinked(not Config.isScaleLinked())
                        Refresh.layout(plugin)
                    end,
                },
                Config.makeSpinItem{
                    text_func    = function() return _("Modules") end,
                    title        = _("Module Scale"),
                    info         = function()
                        return Config.isScaleLinked()
                            and _("Scales all modules and labels together.\n100% is the default size.")
                            or  _("Global scale for all modules.\nIndividual overrides in Module Settings take precedence.\n100% is the default size.")
                    end,
                    get          = Config.getModuleScalePct,
                    value_min    = Config.SCALE_MIN,
                    value_max    = Config.SCALE_MAX,
                    value_step   = Config.SCALE_STEP,
                    default_value= Config.SCALE_DEF,
                    unit         = "%",
                    set          = function(value)
                        Config.setModuleScale(value)
                        Refresh.layout(plugin)
                        ctx_menu.refresh()
                    end,
                },
                Config.makeSpinItem{
                    text_func    = function() return _("Labels") end,
                    guard        = function()
                        if not Config.isScaleLinked() then return true end
                        UI.Notify.toast(_("Disable \"Lock Scale\" first to set a custom label scale."))
                    end,
                    title        = _("Label Scale"),
                    info         = _("Scales the module label text above each module, on top of the size set in Style > Module Labels.\n100% is the default size."),
                    get          = Config.getLabelScalePct,
                    value_min    = Config.SCALE_MIN,
                    value_max    = Config.SCALE_MAX,
                    value_step   = Config.SCALE_STEP,
                    default_value= Config.SCALE_DEF,
                    unit         = "%",
                    set          = function(value)
                        Config.setLabelScale(value)
                        Refresh.layout(plugin)
                        ctx_menu.refresh()
                    end,
                },
                {
                    text      = _("Reset to Default Scale"),
                    separator = true,
                    callback  = function()
                        local Dialogs = require("features/dialogs/sui_dialogs")
                        Dialogs.confirm{
                            text    = _("Reset all scales to default (100%)? This cannot be undone."),
                            ok_text = _("Reset"),
                            ok_callback = function()
                                Config.resetAllScales(ctx_menu.pfx, ctx_menu.pfx_qa)
                                local FC = package.loaded["features/library/sui_foldercovers"]
                                if FC and FC.invalidateCache then FC.invalidateCache() end
                                Refresh.layout(plugin)
                                ctx_menu.refresh()
                            end,
                        }
                    end,
                },
            },
        },
        {
            text         = _("Stack Modules"),
            checked_func = function() return Config.isBentoStack(ctx_menu.pfx) end,
            keep_menu_open = true,
            callback     = function()
                Config.setBentoStack(not Config.isBentoStack(ctx_menu.pfx), ctx_menu.pfx)
                Refresh.homeScreen()
                if ctx_menu.refresh then ctx_menu.refresh() end
            end,
        },
        {
            text         = _("Adjust Row Automatically"),
            checked_func = function() return Config.isBentoAutofit(ctx_menu.pfx) end,
            keep_menu_open = true,
            separator    = true,
            callback     = function()
                Config.setBentoAutofit(not Config.isBentoAutofit(ctx_menu.pfx), ctx_menu.pfx)
            end,
        },
        {
            text           = _("Overflow Warning"),
            checked_func   = function()
                return SUISettings:nilOrTrue("simpleui_hs_overflow_warn")
            end,
            keep_menu_open = true,
            callback       = function()
                local on = SUISettings:nilOrTrue("simpleui_hs_overflow_warn")
                SUISettings:saveSetting("simpleui_hs_overflow_warn", not on)
            end,
        },
    }
    local interaction_items = {
        {
            text           = _("Settings on Long Tap"),
            checked_func   = function()
                return SUISettings:nilOrTrue("simpleui_hs_settings_on_hold")
            end,
            keep_menu_open = true,
            callback       = function()
                local on = SUISettings:nilOrTrue("simpleui_hs_settings_on_hold")
                SUISettings:saveSetting("simpleui_hs_settings_on_hold", not on)
                Refresh.homeScreen()
            end,
        },
    }

    -- Shares CoverBrowser's "Flash when displaying covers" setting; shown
    -- only when CoverBrowser is available.
    local ok_bim, BookInfoManager = pcall(require, "bookinfomanager")
    if ok_bim then
        table.insert(interaction_items, {
            text           = _("Flash when displaying covers"),
            checked_func   = function()
                return BookInfoManager:getSetting("flash_ui_cover_images")
            end,
            keep_menu_open = true,
            callback       = function()
                BookInfoManager:toggleSetting("flash_ui_cover_images")
            end,
        })
    end

    table.insert(interaction_items, {
        text           = _("Flash on every page turn"),
        checked_func   = function()
            return SUISettings:isTrue("simpleui_hs_flash_all_pages")
        end,
        keep_menu_open = true,
        callback       = function()
            SUISettings:saveSetting("simpleui_hs_flash_all_pages",
                not SUISettings:isTrue("simpleui_hs_flash_all_pages"))
        end,
    })

    local items = {
        { text = _("Start & Wake"), sub_item_table = start_items },
        { text = _("Books"),        sub_item_table = book_items },
        { text = _("Layout"),       sub_item_table = layout_items },
        { text = _("Interaction"),  sub_item_table = interaction_items },
    }

    -- Shown only when the device maps a key to KOReader's "Home" name
    -- (PocketBook, reMarkable, Cervantes, Sony, some Kindles, …). Natively
    -- the Home key closes the reader into the file manager (or navigates
    -- the FM to home_dir). This option redirects the physical Home key to
    -- the SimpleUI Home Screen; the file browser title-bar home icon still
    -- goes to the home folder.
    if Config.deviceHasHomeKey() then
        table.insert(start_items, 4, {
            text           = _("Home key opens Home Screen"),
            checked_func   = function()
                return SUISettings:isTrue("simpleui_home_key_opens_hs")
            end,
            keep_menu_open = true,
            callback       = function()
                local on = SUISettings:isTrue("simpleui_home_key_opens_hs")
                SUISettings:saveSetting("simpleui_home_key_opens_hs", not on)
            end,
        })
    end

    return items
end

return Menu
