-- sui_library_menu.lua — Simple UI
-- Settings > Library.

local Config   = require("infra/sui_config")
local Dialogs  = require("features/dialogs/sui_dialogs")
local Finished = require("features/library/sui_finished_books")
local Refresh  = require("screens/settings/sui_settings_refresh")
local T        = require("ffi/util").template
local _        = require("infra/sui_i18n").translate

local Menu = {}

-- "Finished Books": the display mode shared by every library view, plus
-- the fade intensity, which only applies in the fade mode.
local function makeFinishedBooksItem(FC)
    local function refresh()
        Refresh.library()
        Refresh.homeScreen()
    end
    local item = Finished.makeSubmenuItem(refresh)
    item.sub_item_table_func = function()
        local items = Finished.appendRadioItems({}, refresh)
        items[#items].separator = true
        items[#items + 1] = Config.makeSpinItem{
            text_func    = function() return _("Intensity") end,
            enabled_func = function() return Finished.isFaded() end,
            title        = _("Fade Intensity"),
            info         = _("Fades finished books towards white.\n50% is the default."),
            get          = FC.getFadeAmountPct,
            value_min    = FC.FADE_AMOUNT_MIN,
            value_max    = FC.FADE_AMOUNT_MAX,
            value_step   = FC.FADE_AMOUNT_STEP,
            default_value= FC.FADE_AMOUNT_DEF,
            unit         = "%",
            set          = function(value)
                FC.setFadeAmountPct(value)
                Refresh.library()
            end,
        }
        return items
    end
    return item
end

-- "Group by Series": one checkbox per view whose lists can be grouped.
local function makeSeriesGroupingItem(FC)
    local BM = require("features/library/sui_library_browse")

    local function activeViews()
        local labels = {}
        for _i, mode in ipairs(BM.SERIES_GROUPING_MODES) do
            if FC.getSeriesGrouping(mode) then labels[#labels + 1] = BM.getModeLabel(mode) end
        end
        return #labels > 0 and table.concat(labels, ", ") or _("Off")
    end

    local function viewItems()
        local items = {}
        for _i, mode in ipairs(BM.SERIES_GROUPING_MODES) do
            items[#items + 1] = {
                text           = BM.getModeLabel(mode),
                checked_func   = function() return FC.getSeriesGrouping(mode) end,
                enabled_func   = function() return mode == "normal" or BM.isEnabled() end,
                keep_menu_open = true,
                callback       = function()
                    FC.setSeriesGrouping(mode, not FC.getSeriesGrouping(mode))
                    FC.invalidateCache()
                    Refresh.library()
                end,
            }
        end
        return items
    end

    return {
        text                = _("Group by Series"),
        value_func          = activeViews,
        enabled_func        = function() return FC.isEnabled() end,
        sub_item_table_func = viewItems,
    }
end

-- "Captions": title (and author) strip below the library covers.
-- A restart applies it, since the strip patches the mosaic item at install.
local function makeLibraryCaptionsItem(FC, ctx_menu)
    local SUIWallpaper = require("features/sui_wallpaper")

    local function confirmRestart()
        Dialogs.askRestart{ text = _("Library captions changed.\n\nRestart now?") }
    end

    return {
        text         = _("Captions"),
        sub_item_table_func = function()
            return {
                {
                    text           = _("Show"),
                    checked_func   = FC.getCaptionsShow,
                    keep_menu_open = true,
                    callback       = function()
                        FC.setCaptionsShow(not FC.getCaptionsShow())
                        confirmRestart()
                    end,
                },
                Config.makeRadioSubmenuItem{
                    text         = _("Content"),
                    enabled_func = FC.getCaptionsShow,
                    options      = {
                        { value = "title",        label = _("Title") },
                        { value = "title_author", label = _("Title and Author") },
                    },
                    get          = FC.getCaptionsContent,
                    set          = FC.setCaptionsContent,
                    refresh      = confirmRestart,
                },
                Config.makeSurfaceMenu{
                    surface       = SUIWallpaper.COVER_STRIP,
                    enabled_func  = FC.getCaptionsShow,
                    with_strength = SUIWallpaper.styleGetWallpaperShowInFM,
                    refresh       = function()
                        Refresh.library()
                        ctx_menu.refresh()
                    end,
                },
            }
        end,
    }
end

-- "Shadow": one checkbox per surface that draws shadowed covers.
local function makeCoverShadowItem(plugin)
    return {
        text = _("Shadow"),
        sub_item_table_func = function()
            local SUIStyle = require("features/sui_style")
            local function refreshLibrary()
                local ok_fc, FC = pcall(require, "features/library/sui_foldercovers")
                if ok_fc and FC then FC.invalidateCache() end
                Refresh.library()
            end
            -- One checkbox per surface; `refresh` redraws that surface.
            local function scopeItem(label, scope, refresh)
                return {
                    text           = label,
                    checked_func   = function() return SUIStyle.coverShadowEnabled(scope) end,
                    keep_menu_open = true,
                    callback       = function()
                        SUIStyle.setCoverShadowEnabled(scope, not SUIStyle.coverShadowEnabled(scope))
                        refresh()
                    end,
                }
            end
            return {
                {
                    text = _("Library"),
                    sub_item_table = {
                        scopeItem(_("Mosaic View"), SUIStyle.SHADOW_LIBRARY, refreshLibrary),
                        scopeItem(_("List View"), SUIStyle.SHADOW_LIBRARY_LIST, refreshLibrary),
                    },
                },
                scopeItem(_("Modules"), SUIStyle.SHADOW_MODULES, function() Refresh.layout(plugin) end),
            }
        end,
    }
end

-- "Folders": cover type, book stack, folder name and the folder rows of the
-- list view. The stack style also shapes the Collections module, so the
-- home screen is redrawn along with the library.
local function makeFoldersItem(plugin, FC)
    local CE = require("features/sui_cover_elements")

    local function refreshFolderCovers()
        FC.invalidateCache()
        Refresh.library()
    end

    local function refreshFolderStack()
        refreshFolderCovers()
        Refresh.layout(plugin)
    end

    return {
        text         = _("Folders"),
        enabled_func = function() return FC.isEnabled() end,
        sub_item_table_func = function()
            -- Cover Type, Book Stack, Folder Name
            local rows = CE.makeFolderCoversItems{
                refresh_cover   = refreshFolderCovers,
                refresh_stack   = refreshFolderStack,
                refresh_name    = refreshFolderCovers,
                name_value_func = function()
                    if FC.getCaptionsShow() then return _("Shown in captions") end
                    return CE.isShown("name") and _("On") or _("Off")
                end,
            }
            local folder_name = rows[3]

            -- Folder Name stays listed but inactive while captions show the
            -- names: the settings window hides rows with enabled_func false.
            folder_name.dim = FC.getCaptionsShow() or nil

            rows[#rows + 1] = Config.makeRadioSubmenuItem{
                text    = _("Covers in List View"),
                options = {
                    { value = "fan",    label = _("Several Covers") },
                    { value = "single", label = _("One Cover") },
                },
                get     = function() return require("features/library/sui_folder_fan").getMode() end,
                set     = function(v) require("features/library/sui_folder_fan").setMode(v) end,
                refresh = Refresh.library,
            }
            rows[#rows + 1] = {
                text           = _("Placeholder Cover for Empty Folders"),
                checked_func   = function() return FC.getSubfolderCover() end,
                keep_menu_open = true,
                callback       = function()
                    FC.setSubfolderCover(not FC.getSubfolderCover())
                    FC.invalidateCache()
                    Refresh.library()
                end,
            }
            rows[#rows + 1] = {
                text           = _("Scan Subfolders for Covers"),
                checked_func   = function() return FC.getRecursiveCover() end,
                keep_menu_open = true,
                callback       = function()
                    FC.setRecursiveCover(not FC.getRecursiveCover())
                    FC.invalidateCache()
                    Refresh.library()
                end,
            }
            return rows
        end,
    }
end

-- "View" row of a library tab (a browse mode or the collections list).
local function viewItem(fm, mode)
    local SortSheet = require("features/library/sui_sort_sheet")
    local function viewOptions()
        local options = {}
        for _j, option in ipairs(SortSheet.viewOptions(fm, mode)) do
            options[#options + 1] = { value = option.id, label = option.text }
        end
        return options
    end
    return Config.makeRadioSubmenuItem{
        text          = _("View"),
        options       = viewOptions,
        get           = function() return SortSheet.getView(fm, mode) end,
        set           = function(id) SortSheet.setView(fm, mode, id) end,
        current_label = function()
            local current = SortSheet.getView(fm, mode)
            for _j, option in ipairs(viewOptions()) do
                if option.value == current then return option.label end
            end
        end,
    }
end

-- One submenu per library tab with its view and sort. They read and write
-- through the same functions as the sheet of a long press on the tab.
-- `extras[mode]` lists rows appended to that tab's submenu.
local function tabDisplayItems(fm, extras)
    local BM        = require("features/library/sui_library_browse")
    local SortSheet = require("features/library/sui_sort_sheet")
    local items = {}
    for _i, mode in ipairs(BM.MODES) do
        items[#items + 1] = {
            text = BM.getModeLabel(mode),
            sub_item_table_func = function()
                local fc = fm.file_chooser
                local function sortOptions()
                    local options = {}
                    for _j, group in ipairs(SortSheet.sortGroups(fc, mode)) do
                        for _k, c in ipairs(group.collates) do
                            options[#options + 1] = { value = c[1], label = c[2] }
                        end
                        if #options > 0 then options[#options].separator = true end
                    end
                    if #options > 0 then options[#options].separator = nil end
                    return options
                end
                local sub = {
                    viewItem(fm, mode),
                    Config.makeRadioSubmenuItem{
                        text          = _("Sort"),
                        options       = sortOptions,
                        get           = function() return SortSheet.getSort(fm, mode) end,
                        set           = function(id) SortSheet.setSort(fm, mode, id) end,
                        current_label = function()
                            local collate = fc.collates[SortSheet.getSort(fm, mode)] or fc.collates.strcoll
                            return collate.text
                        end,
                    },
                    {
                        text           = _("Reverse Sorting"),
                        checked_func   = function() return SortSheet.isReverse(fm, mode) end,
                        keep_menu_open = true,
                        callback       = function()
                            SortSheet.setReverse(fm, mode, not SortSheet.isReverse(fm, mode))
                        end,
                    },
                }
                if mode == "normal" then
                    sub[#sub + 1] = {
                        text           = _("Folders and Files Mixed"),
                        enabled_func   = function() return fc:getCollate().can_collate_mixed or false end,
                        checked_func   = function() return G_reader_settings:isTrue("collate_mixed") end,
                        keep_menu_open = true,
                        callback       = function()
                            fm:onSetMixedSorting(not G_reader_settings:isTrue("collate_mixed"))
                        end,
                    }
                    if BM.isEnabled() then
                        sub[#sub + 1] = {
                            text           = _("Flat View"),
                            checked_func   = BM.isFlatEnabled,
                            keep_menu_open = true,
                            callback       = function() BM.setFlat(fm, not BM.isFlatEnabled()) end,
                        }
                    end
                end
                local more = extras and extras[mode]
                if more and #more > 0 then
                    sub[#sub].separator = true
                    for _j, row in ipairs(more) do sub[#sub + 1] = row end
                end
                return sub
            end,
        }
    end
    items[#items].separator = true
    return items
end

-- The file browser's progress, book details and hints in one submenu: the CoverBrowser
-- settings the library views follow, plus the library list dog-ear.
local function hintsItem(FC, BIM)
    local function check(text, checked, toggle, opts)
        local item = {
            text           = text,
            checked_func   = checked,
            keep_menu_open = true,
            callback       = function() toggle(); Refresh.library() end,
        }
        for k, v in pairs(opts or {}) do item[k] = v end
        return item
    end
    -- `inverted`: the setting hides what the item shows.
    local function bimCheck(text, key, inverted, opts)
        return check(text,
            function()
                local on = BIM:getSetting(key) and true or false
                return on ~= (inverted or false)
            end,
            function() BIM:toggleSetting(key) end, opts)
    end
    local function progressShown() return not BIM:getSetting("hide_page_info") end
    -- Saves the series mode and updates the copy CoverBrowser keeps for
    -- its own Series menu.
    local function setSeriesMode(mode)
        BIM:saveSetting("series_mode", mode)
        local FM = package.loaded["apps/filemanager/filemanager"]
        local cb = FM and FM.instance and FM.instance.coverbrowser
        local ok, userpatch = pcall(require, "userpatch")
        if not (cb and type(cb.init) == "function" and ok) then return end
        local _v, idx = userpatch.getUpValue(cb.init, "series_mode")
        if debug.getupvalue(cb.init, idx) == "series_mode" then
            userpatch.replaceUpValue(cb.init, idx, mode)
        end
    end
    return {
        text           = _("Progress and Details"),
        sub_item_table = {
            {
                text           = _("Progress"),
                sub_item_table = {
                    bimCheck(_("Progress Bar in Mosaic"), "show_progress_in_mosaic"),
                    check(_("Progress Bar in List"), FC.getListProgressBar,
                        function() FC.setListProgressBar(not FC.getListProgressBar()) end),
                    Config.makeRadioSubmenuItem{
                        text         = _("List Progress Bar Style"),
                        options      = {
                            { value = "style", label = _("Style") },
                            { value = "dots",  label = _("Dots") },
                        },
                        get          = FC.getListProgressStyle,
                        set          = FC.setListProgressStyle,
                        refresh      = Refresh.library,
                        enabled_func = function() return FC.getListProgressBar() and progressShown() end,
                    },
                    bimCheck(_("Progress in List"), "hide_page_info", true,
                        { separator = true }),
                    bimCheck(_("Pages Read Instead of %"), "show_pages_read_as_progress", false,
                        { enabled_func = progressShown }),
                    bimCheck(_("Pages Left to Read"), "show_pages_left_in_progress", false,
                        { enabled_func = progressShown }),
                },
            },
            {
                text           = _("Book Details"),
                sub_item_table = {
                    bimCheck(_("File Properties in List"), "hide_file_info", true),
                    check(_("File Size in List"), FC.getListFileSize,
                        function() FC.setListFileSize(not FC.getListFileSize()) end,
                        { enabled_func = function() return not BIM:getSetting("hide_file_info") end }),
                    -- Turning it on keeps a series mode already chosen in the file browser.
                    check(_("Series in List"),
                        function() return BIM:getSetting("series_mode") ~= nil end,
                        function()
                            setSeriesMode(BIM:getSetting("series_mode") == nil
                                and "series_in_separate_line" or nil)
                        end),
                    check(_("Tags in List"), FC.getListTags,
                        function() FC.setListTags(not FC.getListTags()) end),
                },
            },
            {
                text           = _("Hints"),
                sub_item_table = {
                    check(_("Opened Books in Library"),
                        function() return FC.getHintOpened() end,
                        function() FC.setHintOpened(not FC.getHintOpened()) end),
                    bimCheck(_("Opened Books in History"), "history_hint_opened"),
                    bimCheck(_("Opened Books in Collections"), "collections_hint_opened",
                        false, { separator = true }),
                    bimCheck(_("Books with Description"), "no_hint_description", true),
                },
            },
        },
    }
end

-- "Book Covers": how the covers look and what is drawn over them. The
-- badges, shadow and finished-book fade also reach the home screen modules.
local function makeBookCoversItem(plugin, FC, ctx_menu)
    local CE = require("features/sui_cover_elements")

    -- A changed badge default redraws the library and the home screen.
    local function refreshBadges()
        FC.invalidateCache()
        Refresh.library()
        Refresh.homeScreen()
    end

    return {
        text = _("Book Covers"),
        sub_item_table_func = function()
            local captions = makeLibraryCaptionsItem(FC, ctx_menu)
            captions.enabled_func = function() return FC.isEnabled() end
            local items = {
                {
                    text           = _("Uniform Aspect Ratio (2:3)"),
                    enabled_func   = function() return FC.isEnabled() end,
                    checked_func   = function() return FC.getCoverMode() == "2_3" end,
                    keep_menu_open = true,
                    callback       = function()
                        FC.setCoverMode(FC.getCoverMode() == "2_3" and "default" or "2_3")
                        Refresh.library()
                    end,
                },
                {
                    text                = _("Badges"),
                    sub_item_table_func = function() return CE.makeBadgesItems{ refresh = refreshBadges } end,
                },
                captions,
                makeCoverShadowItem(plugin),
            }
            local ok_bim, BIM = pcall(require, "bookinfomanager")
            if ok_bim and BIM then
                items[#items + 1] = hintsItem(FC, BIM)
            end
            items[#items + 1] = {
                text           = _("Hide Selection Underline"),
                enabled_func   = function() return FC.isEnabled() end,
                checked_func   = function() return FC.getHideUnderline() end,
                keep_menu_open = true,
                callback       = function() FC.setHideUnderline(not FC.getHideUnderline()); Refresh.library() end,
            }
            return items
        end,
    }
end

-- "Home Folder": the chooser and the lock, with the folder's name as value.
local function makeHomeFolderItem(ctx_menu)
    local HomeFolder = require("features/library/sui_home_folder")

    return {
        text           = _("Home Folder"),
        value_func     = HomeFolder.label,
        separator      = true,
        sub_item_table_func = function()
            local lock = {
                text           = _("Lock home folder"),
                keep_menu_open = true,
                checked_func   = HomeFolder.isLocked,
                callback       = function() HomeFolder.setLocked(not HomeFolder.isLocked()) end,
                -- The settings window hides rows with enabled_func false.
                dim            = HomeFolder.get() == nil or nil,
            }
            return {
                {
                    text           = _("Choose folder…"),
                    value_func     = HomeFolder.label,
                    keep_menu_open = true,
                    callback       = function() HomeFolder.choose(ctx_menu.refresh) end,
                },
                lock,
            }
        end,
    }
end

-- CoverBrowser of the open library, registered on the file manager as
-- fm.coverbrowser, and the file manager; nil without a library or the plugin.
local function libraryCoverBrowser()
    local FM = package.loaded["apps/filemanager/filemanager"]
    local fm = FM and FM.instance
    local cb = fm and fm.coverbrowser
    if cb and type(cb.addToMainMenu) == "function" then return cb, fm end
end

-- Library settings: what the library is made of, how it is browsed and
-- how its covers and folders look.
function Menu.items(plugin, ctx_menu)
    local ok_fc, FC = pcall(require, "features/library/sui_foldercovers")
    if not ok_fc or not FC then return {} end

    return {
        makeHomeFolderItem(ctx_menu),
        -- ── Custom Covers ───────────────────────────────────────────
        {
            text           = _("Custom Covers"),
            checked_func   = function() return FC.isEnabled() end,
            keep_menu_open = true,
            callback       = function()
                local enabling = not FC.isEnabled()
                pcall(require("infra/sui_patches").relayerLibrary, function()
                    FC.setEnabled(enabling)
                end)
                Refresh.library()
            end,
        },
        -- ── Browse by Author, Series and Tags ───────────────────────────
        {
            text         = _("Browse by Author, Series and Tags"),
            separator    = true,
            checked_func = function()
                local ok_bm, BM = pcall(require, "features/library/sui_library_browse")
                return ok_bm and BM and BM.isEnabled()
            end,
            callback     = function()
                local ok_bm, BM = pcall(require, "features/library/sui_library_browse")
                if not (ok_bm and BM) then return end
                local enabling = not BM.isEnabled()
                BM.setEnabled(enabling)
                local FM2 = package.loaded["apps/filemanager/filemanager"]
                local fm2 = FM2 and FM2.instance
                if fm2 then
                    local ok_tb, TB = pcall(require, "screens/sui_titlebar")
                    if ok_tb and TB then pcall(TB.restore, fm2) end
                end
                if not enabling then
                    local fc2 = fm2 and fm2.file_chooser
                    if fc2 and fc2.path then
                        if require("features/library/sui_virtual_path").isVirtual(fc2.path) then
                            BM.exitToNormal(fc2, fm2, true)
                        end
                    end
                    BM.setSavedMode("normal")
                end
                -- The setting decides whether the library reinstalls the browser.
                pcall(require("infra/sui_patches").relayerLibrary, function() end)
                if fm2 then
                    local ok_tb, TB = pcall(require, "screens/sui_titlebar")
                    if ok_tb and TB then pcall(TB.apply, fm2) end
                end
            end,
        },
        -- ── Browsing ──────────────────────────────────────────────────────
        {
            text = _("Browsing"),
            sub_item_table_func = function()
                return {
                    makeSeriesGroupingItem(FC),
                    makeFinishedBooksItem(FC),
                    {
                        text           = _("Hide Shell Scripts"),
                        keep_menu_open = true,
                        checked_func   = function()
                            return require("features/library/sui_hide_scripts_patches").isEnabled()
                        end,
                        callback       = function()
                            local HideScripts = require("features/library/sui_hide_scripts_patches")
                            HideScripts.setEnabled(not HideScripts.isEnabled())
                            Refresh.library()
                        end,
                    },
                    {
                        text           = _("Folders in Recent Window"),
                        keep_menu_open = true,
                        checked_func   = function()
                            return require("features/library/sui_recent_folders").isEnabled()
                        end,
                        callback       = function()
                            local RecentFolders = require("features/library/sui_recent_folders")
                            RecentFolders.setEnabled(not RecentFolders.isEnabled())
                        end,
                    },
                    {
                        text           = _("Show Uncategorized Books"),
                        keep_menu_open = true,
                        enabled_func   = function()
                            local ok_bm, BM = pcall(require, "features/library/sui_library_browse")
                            return ok_bm and BM and BM.isEnabled()
                        end,
                        checked_func   = function()
                            local ok_bm, BM = pcall(require, "features/library/sui_library_browse")
                            return ok_bm and BM and BM.getShowEmpty()
                        end,
                        callback       = function()
                            local ok_bm, BM = pcall(require, "features/library/sui_library_browse")
                            if not (ok_bm and BM) then return end
                            BM.setShowEmpty(not BM.getShowEmpty())
                            local FM2 = package.loaded["apps/filemanager/filemanager"]
                            local fc2 = FM2 and FM2.instance and FM2.instance.file_chooser
                            if fc2 and BM.getPathLevel(fc2.path) == "dim_list" then
                                pcall(function() fc2:refreshPath() end)
                            end
                        end,
                    },
                }
            end,
        },
        -- ── Views ────────────────────────────────────────────────────────
        -- One submenu per library tab with its view, sort and items per page
        -- (the Library tab takes the 3 size dialogs from CoverBrowser: portrait
        -- mosaic, landscape mosaic and portrait list), then the collections list.
        -- The remaining CoverBrowser items (cache, font size, flash) are omitted.
        {
            text = _("Views"),
            enabled_func = function() return libraryCoverBrowser() ~= nil end,
            sub_item_table_func = function()
                -- We call addToMainMenu with a temporary table to
                -- get the items without depending on setUpdateItemTable having
                -- been invoked (which only happens when the native menu is opened).
                local cb, fm = libraryCoverBrowser()
                if not cb then return {} end

                -- We pre-populate filebrowser_settings with a stub so that
                -- CoverBrowser doesn't bail out early on the check
                -- `if menu_items.filebrowser_settings == nil then return end`
                -- and injects the "Mosaic and detailed list settings" item.
                local tmp = {
                    filebrowser_settings = {
                        sub_item_table = {
                            {}, -- placeholder pos 1 (Show hidden files)
                            {}, -- placeholder pos 2 (Show unsupported files)
                            {}, -- placeholder pos 3 (Classic mode settings)
                        },
                    },
                }
                local ok = pcall(cb.addToMainMenu, cb, tmp)
                if not ok then return {} end

                local BM         = require("features/library/sui_library_browse")
                local SortSheet  = require("features/library/sui_sort_sheet")
                local TabViews   = require("features/library/sui_tab_views")
                local fc         = fm.file_chooser
                local function refreshMenu()
                    ctx_menu.refresh()
                end

                -- Rows appended to the submenu of each tab.
                local extras = {}

                -- Library tab: the file browser's own size dialogs, from the
                -- first 3 entries of "Mosaic and detailed list settings"
                -- (CoverBrowser inserts it at pos 4+ of the stub).
                local mosaic_item
                for i, child in ipairs(tmp.filebrowser_settings.sub_item_table) do
                    if i > 3 and (child.text or child.text_func) then
                        mosaic_item = child
                        break
                    end
                end
                if mosaic_item and fc and type(mosaic_item.sub_item_table) == "table" then
                    -- Entries keep their native dialogs, drawn as sheets
                    -- above this window. Each row gets a
                    -- static label and shows the current size as its value
                    -- (see the row title/value convention in
                    -- engines/sui_window.lua). Defaults mirror the native ones.
                    local size_rows = {
                        { label = _("Portrait Mosaic Mode"),
                          value = function()
                              return T(_("%1 × %2"), fc.nb_cols_portrait or 3, fc.nb_rows_portrait or 3)
                          end },
                        { label = _("Landscape Mosaic Mode"),
                          value = function()
                              return T(_("%1 × %2"), fc.nb_cols_landscape or 4, fc.nb_rows_landscape or 2)
                          end },
                        { label = _("Portrait List Mode"),
                          value = function() return tostring(fc.files_per_page or 10) end },
                    }
                    local sizes = {}
                    for i, row in ipairs(size_rows) do
                        local entry = mosaic_item.sub_item_table[i]
                        if not entry then break end
                        entry.text           = row.label
                        entry.text_func      = nil
                        entry.value_func     = row.value
                        entry.separator      = nil
                        local native_callback = entry.callback
                        entry.callback = function(...)
                            return require("features/dialogs/sui_native_widgets").showOverWindows(native_callback, ...)
                        end
                        sizes[#sizes + 1] = entry
                    end
                    if #sizes > 0 then
                        extras.normal = { { text = _("Items per Page"), sub_item_table = sizes } }
                    end
                end

                -- Metadata tabs: portrait list items per page, used while
                -- the tab is listed as a list.
                for _i, mode in ipairs(BM.MODES) do
                    if mode ~= "normal" then
                        extras[mode] = { Config.makeSpinItem{
                            text          = _("Items per Page"),
                            title         = _("Items per page"),
                            info          = _("Portrait list mode"),
                            enabled_func  = function()
                                return TabViews.isListView(SortSheet.getView(fm, mode))
                            end,
                            get           = function() return SortSheet.getPerPage(fm, mode) end,
                            set           = function(n) SortSheet.setPerPage(fm, mode, n) end,
                            refresh       = refreshMenu,
                            value_min     = TabViews.PER_PAGE_MIN,
                            value_max     = TabViews.PER_PAGE_MAX,
                            default_value = TabViews.defaultPerPage(mode),
                        } }
                    end
                end

                local items = tabDisplayItems(fm, extras)

                -- Collections list: its view, and the items per page of
                -- its list views.
                local CollectionRows  = require("features/library/sui_collection_rows")
                local CollectionViews = require("features/library/sui_collection_views")
                items[#items + 1] = {
                    text           = _("Collections"),
                    sub_item_table = { viewItem(fm, CollectionViews.MODE), Config.makeSpinItem{
                        text          = _("Items per Page"),
                        title         = _("Items per page"),
                        info          = _("Portrait list mode"),
                        enabled_func  = CollectionViews.usesPerPage,
                        get           = CollectionRows.getPerPage,
                        set           = CollectionRows.setPerPage,
                        refresh       = refreshMenu,
                        value_min     = CollectionRows.PER_PAGE_MIN,
                        value_max     = CollectionRows.PER_PAGE_MAX,
                        default_value = CollectionRows.PER_PAGE_DEFAULT,
                    } },
                }

                return items
            end,
        },
        -- ── Book Covers and Folders ───────────────────────────────────────
        makeBookCoversItem(plugin, FC, ctx_menu),
        makeFoldersItem(plugin, FC),
    }
end

return Menu
