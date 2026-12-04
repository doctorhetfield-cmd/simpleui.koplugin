-- sui_menus_patches.lua — SimpleUI
-- Patches the KOReader menu widgets: the height of the fullscreen lists, the
-- side margin, the pagination bar and the navpager.

local UIManager = require("ui/uimanager")
local Device    = require("device")
local Screen    = Device.screen
local logger    = require("logger")
local T         = require("ffi/util").template
local _         = require("infra/sui_i18n").translate
local Config    = require("infra/sui_config")
local Size      = require("ui/size")
local UI        = require("infra/sui_core")
local Bottombar = require("screens/sui_bottombar")
local SUISettings = require("infra/sui_store")
local HookState   = require("infra/sui_hook_state")
local NavState    = require("infra/patches/sui_nav_state")

local Titlebar = NavState.Titlebar
local liveFM = NavState.liveFM
local _receivesNavbar = NavState.receivesNavbar

local M = {}

-- ---------------------------------------------------------------------------
-- Widget height patches
-- Shrink fullscreen widgets so they fit within the content area (below the
-- navbar). Each patch stores the original constructor so teardownAll can
-- restore it.
-- ---------------------------------------------------------------------------

local BOOKLIST_STATE = "_simpleui_booklist"

function M.patchBookList(plugin)
    local BookList = require("ui/widget/booklist")
    local state = HookState.acquire(BookList, BOOKLIST_STATE, plugin)
    if not state then return end
    local orig_bl_new = BookList.new
    HookState.add(state, BookList, "new", function(class, attrs, ...)
        attrs = attrs or {}
        if not attrs.height and not attrs._navbar_height_reduced then
            UI.fitToContentArea(attrs)
        end
        return orig_bl_new(class, attrs, ...)
    end)
end

local COLLECTIONS_STATE = "_simpleui_collections"

-- Asks the live plugin instance to rebuild its screens.
local function _scheduleLiveRebuild()
    if NavState.live_plugin then NavState.live_plugin:_scheduleRebuild() end
end

-- Patches the collections list menu (coll_list) height, and keeps the
-- SimpleUI collections pool in sync when KOReader renames or deletes a collection.
function M.patchCollections(plugin)
    local ok, FMColl = pcall(require, "apps/filemanager/filemanagercollection")
    if not (ok and FMColl) then return end
    local state = HookState.acquire(FMColl, COLLECTIONS_STATE, plugin)
    if not state then return end

    local Menu          = require("ui/widget/menu")
    local orig_menu_new = Menu.new

    -- patch_depth gates Menu.new so only menus created during onShowCollList
    -- have their height reduced.
    local patch_depth = 0

    local orig_onShowCollList = FMColl.onShowCollList
    HookState.add(state, FMColl, "onShowCollList", function(fmc_self, ...)
        patch_depth = patch_depth + 1
        local ok2, result = pcall(orig_onShowCollList, fmc_self, ...)
        patch_depth = patch_depth - 1
        if not ok2 then error(result) end
        return result
    end)

    -- The collections list gets SimpleUI's rows, then the view chosen for it.
    HookState.add(state, Menu, "new", function(class, attrs, ...)
        attrs = attrs or {}
        local is_list = patch_depth > 0
                and attrs.covers_fullscreen and attrs.is_borderless
                and attrs.is_popout == false
                and not attrs.height and not attrs._navbar_height_reduced
        if is_list then
            UI.fitToContentArea(attrs)
            attrs.name = attrs.name or "coll_list"
            local CollectionRows = require("features/library/sui_collection_rows")
            if CollectionRows.isActive() then attrs.updateItems = CollectionRows.updateItems end
        end
        local menu = orig_menu_new(class, attrs, ...)
        if is_list then require("features/library/sui_collection_views").apply(menu) end
        return menu
    end)

    local ok_rc, RC = pcall(require, "readcollection")
    if not (ok_rc and RC) then return end

    -- Remove a collection from the SimpleUI selected list and cover-override table.
    local function _removeFromPool(name)
        local CW = package.loaded["collectionswidget"]
        if not CW then return end
        local selected = CW.getSelected()
        local changed  = false
        for i = #selected, 1, -1 do
            if selected[i] == name then
                table.remove(selected, i)
                changed = true
                break  -- names are unique
            end
        end
        if changed then CW.saveSelected(selected) end
        local overrides = CW.getCoverOverrides()
        if overrides[name] then
            overrides[name] = nil
            CW.saveCoverOverrides(overrides)
        end
    end

    -- Rename a collection in the SimpleUI selected list and cover-override table.
    local function _renameInPool(old_name, new_name)
        local CW = package.loaded["collectionswidget"]
        if not CW then return end
        local selected = CW.getSelected()
        local changed  = false
        for i, name in ipairs(selected) do
            if name == old_name then
                selected[i] = new_name
                changed = true
            end
        end
        if changed then CW.saveSelected(selected) end
        local overrides = CW.getCoverOverrides()
        if overrides[old_name] then
            overrides[new_name] = overrides[old_name]
            overrides[old_name] = nil
            CW.saveCoverOverrides(overrides)
        end
    end

    if type(RC.removeCollection) == "function" then
        local orig_remove = RC.removeCollection
        HookState.add(state, RC, "removeCollection", function(rc_self, coll_name, ...)
            local TBR = package.loaded["modules/sui_module_tbr"]
            -- The TBR collection cannot be permanently deleted.
            -- Let RC delete it (so the KOReader UI gets its confirmation flow),
            -- then immediately recreate it empty and sync settings.
            local result = orig_remove(rc_self, coll_name, ...)
            local ok2, err = pcall(function()
                if TBR and coll_name == TBR.TBR_COLL_NAME then
                    rc_self:addCollection(TBR.TBR_COLL_NAME)
                    rc_self:write({ [TBR.TBR_COLL_NAME] = true })
                    SUISettings:saveSetting("simpleui_tbr_list", {})
                else
                    _removeFromPool(coll_name)
                    Config.purgeQACollection(coll_name)
                    Config.invalidateTabsCache()
                end
                _scheduleLiveRebuild()
            end)
            if not ok2 then logger.warn("simpleui: removeCollection hook:", tostring(err)) end
            return result
        end)
    end

    if type(RC.renameCollection) == "function" then
        local orig_rename = RC.renameCollection
        HookState.add(state, RC, "renameCollection", function(rc_self, old_name, new_name, ...)
            -- Prevent renaming the TBR collection — its name is the plugin's key.
            local TBR = package.loaded["modules/sui_module_tbr"]
            if TBR and old_name == TBR.TBR_COLL_NAME then
                UI.Notify.toast(_("The «To Be Read» collection cannot be renamed."), 2)
                return  -- abort
            end
            local result = orig_rename(rc_self, old_name, new_name, ...)
            local ok2, err = pcall(function()
                _renameInPool(old_name, new_name)
                Config.renameQACollection(old_name, new_name)
                _scheduleLiveRebuild()
            end)
            if not ok2 then logger.warn("simpleui: renameCollection hook:", tostring(err)) end
            return result
        end)
    end

    -- ---------------------------------------------------------------------------
    -- TBR hooks on RC.addItem / RC.removeItem:
    -- Fire only when the user adds/removes books via the *native KOReader*
    -- collections UI.  The plugin's addTBR/removeTBR functions bypass these
    -- hooked methods entirely to avoid re-entrancy.
    -- Responsibilities: enforce the 5-book cap on add; sync G_reader_settings.
    -- ---------------------------------------------------------------------------

    -- Helper: re-read the TBR list from RC and persist into G_reader_settings.
    local function _syncTBRSettings(TBR)
        local list = TBR.getTBRList()
        SUISettings:saveSetting("simpleui_tbr_list", list)
    end

    local function _getTBR()
        return package.loaded["modules/sui_module_tbr"]
    end

    if type(RC.addItem) == "function" then
        local orig_add = RC.addItem
        HookState.add(state, RC, "addItem", function(rc_self, file, coll_name, attr, ...)
            local TBR = _getTBR()
            orig_add(rc_self, file, coll_name, attr, ...)
            if TBR and coll_name == TBR.TBR_COLL_NAME then
                local ok2, err = pcall(function()
                    _syncTBRSettings(TBR)
                    _scheduleLiveRebuild()
                end)
                if not ok2 then logger.warn("simpleui: RC.addItem TBR hook:", tostring(err)) end
            end
        end)
    end

    if type(RC.removeItem) == "function" then
        local orig_remove_item = RC.removeItem
        HookState.add(state, RC, "removeItem", function(rc_self, file, coll_name, no_write, ...)
            orig_remove_item(rc_self, file, coll_name, no_write, ...)
            local TBR = _getTBR()
            -- coll_name == nil means "remove from all collections".
            if TBR and (coll_name == TBR.TBR_COLL_NAME or coll_name == nil) then
                local ok2, err = pcall(function()
                    _syncTBRSettings(TBR)
                    _scheduleLiveRebuild()
                end)
                if not ok2 then logger.warn("simpleui: RC.removeItem TBR hook:", tostring(err)) end
            end
        end)
    end

    -- Collections connected to a metadata rule (sui_rule_collections) behave
    -- like collections with connected folders: rescanned with them, marked
    -- like them and listed among them.
    local RuleCollections = require("features/library/sui_rule_collections")
    local RULE_KEY = RuleCollections.KEY

    if type(RC.updateCollectionFromFolder) == "function" then
        local orig_update_from_folder = RC.updateCollectionFromFolder
        HookState.add(state, RC, "updateCollectionFromFolder", function(rc_self, coll_name, folders, is_showing, ...)
            local count = orig_update_from_folder(rc_self, coll_name, folders, is_showing, ...)
            -- Explicit folders are a one-off import, not a rescan.
            if folders ~= nil then return count end
            local ok2, added, removed = pcall(RuleCollections.sync, rc_self, coll_name, is_showing)
            if not ok2 then
                logger.warn("simpleui: rule collection rescan:", tostring(added))
            elseif added + removed > 0 then
                rc_self:write({ [coll_name] = true })
                count = count + added
            end
            return count
        end)
    end

    if type(FMColl.getCollMarker) == "function" then
        local orig_marker = FMColl.getCollMarker
        local folder_mark = Config.nerdIconChar("nerd:F114")
        local default_mark = "★"
        HookState.add(state, FMColl, "getCollMarker", function(coll_name, ...)
            local marker = orig_marker(coll_name, ...)
            local settings = RC.coll_settings[coll_name]
            if not (settings and settings[RULE_KEY]) or settings.folders then return marker end
            if not marker then return folder_mark end
            if marker:sub(1, #default_mark) == default_mark then
                return default_mark .. " " .. folder_mark .. marker:sub(#default_mark + 1)
            end
            return folder_mark .. " " .. marker
        end)
    end

    if type(FMColl.updateCollFolderListItemTable) == "function" then
        local orig_folder_list = FMColl.updateCollFolderListItemTable
        HookState.add(state, FMColl, "updateCollFolderListItemTable", function(fmc_self, ...)
            orig_folder_list(fmc_self, ...)
            local list = fmc_self.coll_folder_list
            local rule = list and list.item_table and RuleCollections.get(list.path)
            if not rule then return end
            local items = list.item_table
            items[#items + 1] = {
                text      = RuleCollections.label(rule),
                mandatory = RuleCollections.flags(rule),
                sui_rule  = true,
            }
            list:switchItemTable(nil, items, -1, nil, T(_("Connected folders: %1"), #items))
        end)
    end

    if type(FMColl.onCollFolderListChoice) == "function" then
        local orig_folder_choice = FMColl.onCollFolderListChoice
        HookState.add(state, FMColl, "onCollFolderListChoice", function(list, item, ...)
            if not (item and item.sui_rule) then return orig_folder_choice(list, item, ...) end
            local rule = RuleCollections.get(list.path)
            if not rule then return true end
            list._manager.update_files = nil
            list.close_callback()
            list._manager.coll_list.close_callback()
            RuleCollections.open(rule, list.ui)
            return true
        end)
    end

    if type(FMColl.onCollFolderListHold) == "function" then
        local orig_folder_hold = FMColl.onCollFolderListHold
        HookState.add(state, FMColl, "onCollFolderListHold", function(list, item, ...)
            if not (item and item.sui_rule) then return orig_folder_hold(list, item, ...) end
            local coll_name = list.path
            local manager   = list._manager
            local settings  = RC.coll_settings[coll_name]
            local rule      = settings and settings[RULE_KEY]
            if not rule then return true end
            local function changed(rescan)
                manager.updated_collections[coll_name] = true
                if rescan then RC:updateCollectionFromFolder(coll_name) end
                manager:updateCollFolderListItemTable()
            end
            local dialog
            dialog = require("ui/widget/buttondialog"):new{
                title       = item.text,
                title_align = "center",
                buttons     = {
                    {{
                        text     = _("Disconnect folder"),
                        callback = function()
                            UIManager:close(dialog)
                            settings[RULE_KEY] = nil
                            changed()
                        end,
                    }},
                    {}, -- separator
                    {{
                        text         = _("Scan folder on showing collection"),
                        checked_func = function() return rule.scan_on_show end,
                        callback     = function()
                            rule.scan_on_show = not rule.scan_on_show
                            changed()
                        end,
                    }},
                    {{
                        text         = _("Include subfolders"),
                        checked_func = function() return rule.subfolders end,
                        callback     = function()
                            rule.subfolders = not rule.subfolders
                            changed(true)
                        end,
                    }},
                },
            }
            UIManager:show(dialog)
            return true
        end)
    end

    -- The hold dialog of a connected collection gets a row that disconnects
    -- it from its folders and rule, keeping its current books.
    if type(FMColl.onCollListHold) == "function" then
        local ButtonDialog = require("ui/widget/buttondialog")
        local orig_coll_hold = FMColl.onCollListHold
        local orig_dialog_new = ButtonDialog.new
        local hold_ctx -- the list and item while their hold dialog is built
        HookState.add(state, ButtonDialog, "new", function(class, o, ...)
            local ctx = hold_ctx
            hold_ctx = nil
            local settings = ctx and o and o.buttons and RC.coll_settings[ctx.item.name]
            if not (settings and (settings.folders or settings[RULE_KEY])) then
                return orig_dialog_new(class, o, ...)
            end
            local dialog
            table.insert(o.buttons, 2, {{
                text     = _("Disconnect folders"),
                callback = function()
                    UIManager:close(dialog)
                    settings.folders = nil
                    settings[RULE_KEY] = nil
                    ctx.list._manager:refreshCollList(ctx.item)
                end,
            }})
            dialog = orig_dialog_new(class, o, ...)
            return dialog
        end)
        HookState.add(state, FMColl, "onCollListHold", function(list, item, ...)
            hold_ctx = item and { list = list, item = item }
            local ok2, result = pcall(orig_coll_hold, list, item, ...)
            hold_ctx = nil
            if not ok2 then error(result) end
            return result
        end)
    end

    -- KOReader rescans connected folders when it first reads the collections,
    -- before these hooks exist; rules get that rescan once the UI is up.
    UIManager:nextTick(function()
        local ok2, err = pcall(RuleCollections.syncAll, RC)
        if not ok2 then logger.warn("simpleui: rule collections startup rescan:", tostring(err)) end
    end)

    -- Patch FMColl.updateCollListItemTable to:
    --   1. Hide the TBR collection when it is empty (no books).
    --   2. Show the localised display name instead of the raw RC key.
    if type(FMColl.updateCollListItemTable) == "function" then
        local orig_update = FMColl.updateCollListItemTable
        HookState.add(state, FMColl, "updateCollListItemTable", function(fmc_self, do_init, item_number)
            orig_update(fmc_self, do_init, item_number)
            local TBR = package.loaded["modules/sui_module_tbr"]
            if not TBR then return end
            local coll_list = fmc_self.coll_list
            if not (coll_list and coll_list.item_table) then return end
            local tbr_name  = TBR.TBR_COLL_NAME
            local tbr_empty = TBR.getTBRCount() == 0
            local changed   = false
            local filtered  = {}
            for _, item in ipairs(coll_list.item_table) do
                if item.name == tbr_name then
                    if tbr_empty then
                        -- Omit the TBR entry entirely when empty.
                        changed = true
                    else
                        -- Replace the raw key with the localised display name.
                        local disp = TBR.getDisplayName()
                        if item.text ~= disp then
                            item.text = disp
                            changed   = true
                        end
                        filtered[#filtered + 1] = item
                    end
                else
                    filtered[#filtered + 1] = item
                end
            end
            if changed then
                local new_title
                pcall(function()
                    new_title = T(_("Collections (%1)"), #filtered)
                end)
                if not new_title then
                    new_title = "Collections (" .. #filtered .. ")"
                end
                coll_list:switchItemTable(new_title, filtered, -1)
            end
        end)
    end

    -- Patch FMColl.getCollectionTitle so the TBR collection shows its
    -- localised name whenever KOReader renders it (e.g. inside a book list).
    if type(FMColl.getCollectionTitle) == "function" then
        local orig_title = FMColl.getCollectionTitle
        HookState.add(state, FMColl, "getCollectionTitle", function(fmc_self, collection_name)
            local TBR = package.loaded["modules/sui_module_tbr"]
            if TBR and collection_name == TBR.TBR_COLL_NAME then
                return TBR.getDisplayName()
            end
            return orig_title(fmc_self, collection_name)
        end)
    end
end

local SORTWIDGET_STATE  = "_simpleui_sortwidget"
local PATHCHOOSER_STATE = "_simpleui_pathchooser"

-- Patches SortWidget and PathChooser to fit inside the content area.
-- SortWidget also gets a title padding fix and a repaint hook after each sort.
function M.patchFullscreenWidgets(plugin)
    local ok_sw, SortWidget  = pcall(require, "ui/widget/sortwidget")
    local ok_pc, PathChooser = pcall(require, "ui/widget/pathchooser")

    local sw_state = ok_sw and SortWidget and HookState.acquire(SortWidget, SORTWIDGET_STATE, plugin)
    if sw_state then
        local ok_tb, TitleBar = pcall(require, "ui/widget/titlebar")
        local orig_sw_new     = SortWidget.new

        HookState.add(sw_state, SortWidget, "new", function(class, attrs, ...)
            attrs = attrs or {}
            if attrs.covers_fullscreen and not attrs._navbar_height_reduced then
                UI.fitToContentArea(attrs)
            end
            -- Temporarily wrap TitleBar.new to inject horizontal padding, then
            -- restore it immediately after SortWidget is built.
            local orig_tb_new
            if ok_tb and TitleBar and attrs.covers_fullscreen then
                orig_tb_new = TitleBar.new
                TitleBar.new = function(tb_class, tb_attrs, ...)
                    tb_attrs = tb_attrs or {}
                    tb_attrs.title_h_padding = UI.SIDE_M()
                    return orig_tb_new(tb_class, tb_attrs, ...)
                end
            end
            local ok_sw2, sw_or_err = pcall(orig_sw_new, class, attrs, ...)
            if orig_tb_new then TitleBar.new = orig_tb_new end
            if not ok_sw2 then error(sw_or_err, 2) end
            local sw = sw_or_err
            if not attrs.covers_fullscreen then return sw end

            -- Zero the footer height to remove the pagination bar space.
            local vfooter = sw[1] and sw[1][1] and sw[1][1][2] and sw[1][1][2][1]
            if vfooter and vfooter[3] and vfooter[3].dimen then
                vfooter[3].dimen.h = 0
            end

            -- Force a full repaint after each sort list update.
            local orig_populate = sw._populateItems
            if type(orig_populate) == "function" then
                sw._populateItems = function(self_sw, ...)
                    local result = orig_populate(self_sw, ...)
                    UIManager:setDirty(nil, "ui")
                    return result
                end
            end
            return sw
        end)
    end

    local pc_state = ok_pc and PathChooser and HookState.acquire(PathChooser, PATHCHOOSER_STATE, plugin)
    if pc_state then
        local orig_pc_new = PathChooser.new
        HookState.add(pc_state, PathChooser, "new", function(class, attrs, ...)
            attrs = attrs or {}
            if attrs.covers_fullscreen and not attrs._navbar_height_reduced then
                UI.fitToContentArea(attrs)
            end
            return orig_pc_new(class, attrs, ...)
        end)
    end
end

-- Menus with bars — side margin
-- Library pages — side margin
-- Every display mode lays its items out over the full menu width. The hooks
-- below inset the item area so its first and last items sit on the side
-- margin shared with every other full-width surface.
-- ---------------------------------------------------------------------------

-- Menus of the library pages: file browser, history and collections.
local LIBRARY_PAGE_NAMES = {
    filemanager = true, history = true, collections = true, coll_list = true,
}

-- Distance between the side margin and the margin a display mode already
-- applies at the item area edge. Zero outside the menus on the side margin.
local function _sideInset(menu, native_margin)
    if not menu._sui_margined then return 0 end
    return math.max(0, UI.SIDE_M() - native_margin)
end

-- Menu fields that carry the full menu width. Display modes read them to size
-- items and row separators, which must all share one width.
local MENU_WIDTH_FIELDS = { "width", "screen_w" }

-- Calls fn(menu, ...) with the menu width reduced by `inset` on both sides.
local function _withInsetWidth(menu, inset, fn, ...)
    if inset == 0 then return fn(menu, ...) end
    local inner = menu.inner_dimen
    inner.w = inner.w - 2 * inset
    local saved = {}
    for _, field in ipairs(MENU_WIDTH_FIELDS) do
        saved[field] = menu[field]
        if saved[field] then menu[field] = saved[field] - 2 * inset end
    end
    local ok, result = pcall(fn, menu, ...)
    inner.w = inner.w + 2 * inset
    for _, field in ipairs(MENU_WIDTH_FIELDS) do
        if saved[field] then menu[field] = saved[field] end
    end
    if not ok then error(result, 0) end
    return result
end

-- Shifts the item area right by `inset`, wrapping it on first use.
local function _setBodyInset(menu, inset)
    local body = menu._sui_inset_body
    if not body then
        if inset == 0 then return end
        local HorizontalGroup = require("ui/widget/horizontalgroup")
        local HorizontalSpan  = require("ui/widget/horizontalspan")
        body = HorizontalGroup:new{
            align = "top",
            HorizontalSpan:new{ width = inset },
            menu.item_group,
        }
        for i, child in ipairs(menu.content_group) do
            if child == menu.item_group then
                menu.content_group[i] = body
                break
            end
        end
        menu._sui_inset_body = body
    end
    body[1].width = inset
    body:resetLayout()
end

-- Calls the class-level _recalculateDimen of the menu's current display mode,
-- bypassing any instance override.
local function _callClassRecalculate(menu, ...)
    local instance_fn = rawget(menu, "_recalculateDimen")
    menu._recalculateDimen = nil
    local ok, err = pcall(menu._recalculateDimen, menu, ...)
    menu._recalculateDimen = instance_fn
    if not ok then error(err, 0) end
end

-- Pagination widgets a layout pass sizes the item area against.
local PAGINATION_FIELDS = { "page_return_arrow", "page_info_text", "page_info" }

-- Calls fn(menu, ...) with the pagination widgets hidden when the menu has its
-- pagination bar removed, so the items take its height.
local function _withoutPagination(menu, fn, ...)
    if not menu._sui_no_pagination then return fn(menu, ...) end
    local saved = {}
    for _, field in ipairs(PAGINATION_FIELDS) do
        saved[field] = menu[field]
        menu[field] = nil
    end
    local ok, err = pcall(fn, menu, ...)
    for _, field in ipairs(PAGINATION_FIELDS) do menu[field] = saved[field] end
    if not ok then error(err, 0) end
end

-- Gives the pagination buttons of a menu that receives the navbar their
-- Simple UI size once, before its first layout pass, so the item area is
-- sized against the footer shown.
local function _sizePaginationOnce(menu)
    if menu._sui_pagination_sized or not menu.page_info then return end
    menu._sui_pagination_sized = true
    Bottombar.resizePaginationButtons(menu, Bottombar.getPaginationIconSize())
    menu.page_info:resetLayout()
end

-- Classic list mode: the menu builds its own rows over the full menu width.
-- Each row is narrowed by the inset and its content is moved in by the side
-- margin through items_padding.
local function _applyClassicInset(menu)
    local side  = UI.SIDE_M()
    local inset = math.max(0, side - Size.padding.fullscreen)
    menu._sui_side_inset = 0
    _setBodyInset(menu, 0)
    menu.items_padding = side
    menu.item_dimen.w  = menu.inner_dimen.w - 2 * inset
end

-- Instance-level _recalculateDimen of the menus that receive the navbar. The
-- display mode of a menu can change while it is open and rebinds the
-- class-level function, so the classic inset is decided here on every layout
-- pass. Mosaic and list modes are handled by the display mode hooks below.
local function _barMenuRecalculate(menu, ...)
    _sizePaginationOnce(menu)
    _callClassRecalculate(menu, ...)
    if menu._sui_margined and menu._updateItemsBuildUI == nil and menu.item_dimen then
        _applyClassicInset(menu)
    end
end

-- Display modes hooked for the side margin, with the margin each one already
-- applies at the item area edge. A mode without `native_margin` is hooked but
-- never inset: the mosaic grid keeps its own margins. `item_lines` marks the
-- list, whose separator lines are drawn between the rows only.
local SIDE_MARGIN_MODES = {
    { module = "mosaicmenu" },
    { module = "listmenu",   native_margin = function() return 0 end, item_lines = true },
}

-- The list draws a separator line above its first row and below every row.
-- Drops the first and the last, so the lines only divide rows. On a menu laid
-- on the side margin the lines also run between the side margins, the span of
-- the title bar tabs, whatever the width the rows are given.
local function _styleItemLines(menu)
    local group = menu.item_group
    local first = group and group[1]
    if not (first and first.dimen and first.background) then return end
    if #group > 1 and group[#group] == first then table.remove(group) end
    table.remove(group, 1)
    if not menu._sui_margined then return end
    local line = require("ui/widget/linewidget"):new{
        dimen      = require("ui/geometry"):new{ w = first.dimen.w, h = first.dimen.h },
        background = first.background,
    }
    function line:paintTo(bb, _x, y)
        local side = UI.SIDE_M()
        bb:paintRect(side, y, Screen:getWidth() - 2 * side, self.dimen.h, self.background)
    end
    for i, widget in ipairs(group) do
        if widget == first then group[i] = line end
    end
end

local SIDE_MARGIN_STATE = "_simpleui_side_margin"

-- Installs the side margin hooks on `DisplayMode` unless already present.
local function _installSideMargin(DisplayMode, native_margin, item_lines, owner)
    local function inset_of(menu)
        return native_margin and _sideInset(menu, native_margin(menu)) or 0
    end
    local state = HookState.acquire(DisplayMode, SIDE_MARGIN_STATE, owner)
    if not state then return end

    local FileChooser      = require("ui/widget/filechooser")
    local orig_recalculate = DisplayMode._recalculateDimen
    local orig_build       = DisplayMode._updateItemsBuildUI

    -- native_margin(menu) is read after the mode has run _recalculateDimen.
    local function layout(menu, ...)
        orig_recalculate(menu, ...)
        local inset = inset_of(menu)
        menu._sui_side_inset = inset
        if inset > 0 then _withInsetWidth(menu, inset, orig_recalculate, ...) end
    end

    -- Menus may bind this function on themselves in place of their own layout.
    local function recalculate(menu, ...)
        _withoutPagination(menu, layout, ...)
    end

    local function build(menu, ...)
        local inset  = menu._sui_side_inset or 0
        local result = _withInsetWidth(menu, inset, orig_build, ...)
        _setBodyInset(menu, inset)
        if item_lines then _styleItemLines(menu) end
        return result
    end

    -- The item builder holding the item class upvalue stays reachable here.
    DisplayMode._simpleui_native_build = orig_build

    for key, wrapped in pairs({
        _recalculateDimen   = recalculate,
        _updateItemsBuildUI = build,
    }) do
        local orig = HookState.add(state, DisplayMode, key, wrapped)
        -- The file browser binds display mode functions on its own class when
        -- a mode is set up, so that binding is replaced as well.
        if rawget(FileChooser, key) == orig then
            HookState.add(state, FileChooser, key, wrapped)
        end
    end
end

local function _uninstallSideMargin(DisplayMode, owner)
    if HookState.release(DisplayMode, SIDE_MARGIN_STATE, owner, true) then
        DisplayMode._simpleui_native_build = nil
    end
end

function M.patchCoverMenuSideMargin(plugin)
    for _, mode in ipairs(SIDE_MARGIN_MODES) do
        local ok, DisplayMode = pcall(require, mode.module)
        if ok and DisplayMode then
            _installSideMargin(DisplayMode, mode.native_margin, mode.item_lines, plugin)
        end
    end
end

function M.unpatchCoverMenuSideMargin(plugin)
    for _, mode in ipairs(SIDE_MARGIN_MODES) do
        local DisplayMode = package.loaded[mode.module]
        if DisplayMode then _uninstallSideMargin(DisplayMode, plugin) end
    end
end

-- ---------------------------------------------------------------------------
-- Menu.init patch — pagination bar visibility
-- Removes the pagination bar from fullscreen FM-style menus when
-- "navbar_pagination_visible" is off, and fixes horizontal swipe propagation.
-- ---------------------------------------------------------------------------

local MENU_INIT_STATE = "_simpleui_menu_init"

function M.patchMenuInitForPagination(plugin)
    local Menu = require("ui/widget/menu")
    -- Sub pages of the library.
    local SUB_PAGE_NAMES = { history = true, collections = true, coll_list = true }
    local state = HookState.acquire(Menu, MENU_INIT_STATE, plugin)
    if not state then return end
    local orig_menu_init = Menu.init

    Menu.init = function(menu_self, ...)
        -- Centralised keyboard-shortcut indicator suppression.
        -- These are the lettered badges (W, E, R, …) drawn over book covers
        -- on devices with a physical keyboard.  They overlap cover art and are
        -- redundant on touch-first devices.
        --
        -- To re-enable the indicators, change the constant below to `true`:
        --   local SUI_SHOW_SHORTCUT_INDICATORS = true
        local SUI_SHOW_SHORTCUT_INDICATORS = false
        if not SUI_SHOW_SHORTCUT_INDICATORS then
            menu_self.is_enable_shortcut = false
        end

        -- Menus that receive the navbar size their pagination buttons before
        -- the first layout pass, and the fullscreen ones lay their items on
        -- the side margin. A bar descriptor whose match reads fields created
        -- after init is not detected here.
        local is_library = LIBRARY_PAGE_NAMES[menu_self.name] and menu_self.covers_fullscreen
        if is_library or (not menu_self.no_title and _receivesNavbar(menu_self)) then
            menu_self._sui_margined     = menu_self.covers_fullscreen and true or nil
            menu_self._recalculateDimen = _barMenuRecalculate
        end

        -- The title bar is built inside init and sizes the item area, so the
        -- tabs style metrics have to apply during the build.
        if SUB_PAGE_NAMES[menu_self.name] and menu_self.covers_fullscreen then
            Titlebar().runWithStyleMetrics(orig_menu_init, menu_self, ...)
        else
            orig_menu_init(menu_self, ...)
        end

        -- Apply icon overrides for collections/history/FM menus.
        pcall(function()
            local ok_ss, SS = pcall(require, "features/sui_style")
            if not (ok_ss and SS) then return end
            -- Pagination chevrons: present in all fullscreen menus after init().
            if SS.applyPaginationIcons then
                SS.applyPaginationIcons(menu_self)
            end
            -- Collections back button: only present in collections/coll_list.
            if SS.applyCollBackIcon
                    and (menu_self.name == "collections" or menu_self.name == "coll_list") then
                SS.applyCollBackIcon(menu_self)
            end
        end)

        -- Fix: Menu:onSwipe does not return true, so horizontal swipes propagate
        -- to FM's filemanager_swipe zone and advance two pages. Wrap onSwipe to
        -- consume the event after it is handled.
        local is_target = LIBRARY_PAGE_NAMES[menu_self.name]
            or (menu_self.covers_fullscreen and menu_self.is_borderless and menu_self.title_bar_fm_style)
        if is_target then
            local orig_onSwipe = menu_self.onSwipe
            menu_self.onSwipe = function(self_m, arg, ges_ev)
                if orig_onSwipe then
                    orig_onSwipe(self_m, arg, ges_ev)
                else
                    Menu.onSwipe(self_m, arg, ges_ev)
                end
                return true
            end
        end

        if SUISettings:nilOrTrue("simpleui_bar_pagination_visible") then return end
        -- The structural fallback below (covers_fullscreen + is_borderless +
        -- title_bar_fm_style) is also matched by native KOReader Menus that are
        -- NOT FM-style overlays — e.g. ReaderSearch's "all results" Menu
        -- (readersearch.lua sets all three flags too) — which only ever shows
        -- while the FileManager is closed (book open, Reader active). Without
        -- the liveFM() check, opening that menu while "Hide pagination bar" is
        -- on would silently strip its page indicator and back button.
        -- liveFM() ~= nil restricts the fallback to menus actually created
        -- while FM is the active screen (e.g. Collections' property/folder
        -- sub-lists, which have no explicit name), matching the same intent
        -- as LIBRARY_PAGE_NAMES without re-exposing the Reader-side leak.
        local is_fm_style_overlay = menu_self.covers_fullscreen
                                 and menu_self.is_borderless
                                 and menu_self.title_bar_fm_style
                                 and liveFM() ~= nil
        if not LIBRARY_PAGE_NAMES[menu_self.name] and not is_fm_style_overlay then
            return
        end

        -- sui_titlebar.applyToSub suppresses return_button and page_return_arrow
        -- and owns back-navigation via sub_back_btn, so collections / coll_list
        -- hide the pagination bar like History and FM when the setting asks to.

        -- Remove all children except content_group to strip the pagination row
        -- (page_info, return_button, etc.).
        local content = menu_self[1] and menu_self[1][1]
        if content then
            for i = #content, 1, -1 do
                if content[i] ~= menu_self.content_group then
                    table.remove(content, i)
                end
            end
        end

        -- The pagination widgets are no longer layout children here, so every
        -- layout pass runs without them. The display mode layouts check the
        -- flag too, as they can replace this instance function later.
        menu_self._sui_no_pagination = true
        local layout_recalculate = rawget(menu_self, "_recalculateDimen") or _callClassRecalculate
        menu_self._recalculateDimen = function(self_inner, ...)
            _withoutPagination(self_inner, layout_recalculate, ...)
        end
        menu_self:_recalculateDimen()
    end

    HookState.track(state, { { Menu, "init", orig_menu_init } })
end

-- ---------------------------------------------------------------------------
-- Menu.updatePageInfo + FileManager.updateTitleBarPath patches — navpager
-- Rebuilds the navpager arrows and the title-bar subtitle after every page
-- turn or directory change. Updates are coalesced per event-loop tick.
-- ---------------------------------------------------------------------------

local NAVPAGER_STATE = "_simpleui_navpager"

-- Returns the topmost fullscreen widget that has a navbar, falling back to
-- the FM. Prevents bar updates going to the FM when an injected widget
-- (Collections, Favorites…) is currently visible on top.
function M._getNavbarTarget(fm)
    local stack = UI.getWindowStack()
    for i = #stack, 1, -1 do
        local w = stack[i] and stack[i].widget
        if w and w.covers_fullscreen and w._navbar_container then return w end
    end
    return fm
end

function M.patchMenuForNavpager(plugin)
    -- Keep the shared live-plugin pointer fresh regardless of call order
    -- relative to patchFileManagerClass (installAll already calls this after
    -- patchFileManagerClass, but this guards against future reordering).
    NavState.live_plugin = plugin

    local Menu = require("ui/widget/menu")
    local state = HookState.acquire(Menu, NAVPAGER_STATE, plugin)
    if not state then return end

    -- Resolved once as upvalues; used in the hot paths below.
    local ffiUtil   = require("ffi/util")
    local _template = ffiUtil.template

    local _getNavbarTarget = M._getNavbarTarget

    -- True when any subtitle (page indicator or pagination subtitle) should show.
    local function _subtitleEnabled()
        return SUISettings:isTrue("simpleui_bar_navpager_enabled")
            or SUISettings:isTrue("simpleui_bar_pagination_show_subtitle")
    end
    M._subtitleEnabled = _subtitleEnabled

    -- _fm_path_base: the path string last set by updateTitleBarPath (empty at home).
    local _fm_path_base = ""

    -- Writes the unified subtitle (path + "Page X of Y") in a single call.
    local function _setSubtitleUnified(tb, path_base, page, page_num)
        if not tb or not tb.subtitle_widget then return end
        local parts = {}
        if path_base and path_base ~= "" then
            parts[#parts + 1] = path_base
        end
        if _subtitleEnabled() and page_num and page_num > 1 then
            parts[#parts + 1] = _template(_("Page %1 of %2"), page, page_num)
        end
        tb:setSubTitle(table.concat(parts, "  ·  "), true)
    end

    -- menu_self is optional; when provided and the widget is an injected overlay
    -- (history, collections, …) the FM path prefix is suppressed so it does not
    -- bleed into a foreign title bar.
    local function _setPageSubtitle(tb, page, page_num, menu_self)
        if not tb or not tb.subtitle_widget then return end
        local path_base = (menu_self and menu_self._navbar_injected) and "" or _fm_path_base
        _setSubtitleUnified(tb, path_base, page, page_num)
    end
    M._setPageSubtitle = _setPageSubtitle

    -- Called by external modules (e.g. sui_foldercovers) when entering a virtual
    -- folder that does not go through updateTitleBarPath.
    function M.setFMPathBase(text, fm_self)
        _fm_path_base = text or ""
        if fm_self then
            local tb = fm_self.title_bar
            local fc = fm_self.file_chooser
            if tb and tb.subtitle_widget then
                local pg     = fc and (fc.page     or 0) or 0
                local pg_num = fc and (fc.page_num or 0) or 0
                _setSubtitleUnified(tb, _fm_path_base, pg, pg_num)
            end
        end
    end

    -- Hook Menu.updatePageInfo to keep the subtitle and navpager arrows in sync.
    local orig_updatePageInfo = Menu.updatePageInfo

    local function updatePageInfo(menu_self, select_number)
        orig_updatePageInfo(menu_self, select_number)

        -- Only the file chooser and the widgets that carry the bar get the page
        -- subtitle and drive the bar arrows. Menus owned by anything else keep
        -- their own title bar and must not trigger a bar refresh that overlaps
        -- their own full-screen refresh.
        local live_plugin = NavState.live_plugin
        local live_fm = live_plugin and live_plugin.ui
        if not (menu_self._navbar_injected
                or (live_fm and live_fm.file_chooser == menu_self)) then
            return
        end

        if not _subtitleEnabled() then return end

        -- Read page state synchronously, exactly as the native bar does:
        -- orig_updatePageInfo has already run _recalculateDimen, so page and
        -- page_num are authoritative at this point.
        local captured_page     = menu_self.page     or 0
        local captured_page_num = menu_self.page_num or 0

        -- Update the subtitle synchronously.
        -- Pass menu_self so injected overlays (history, collections) do not
        -- inherit the FM's current path in their subtitle.
        _setPageSubtitle(menu_self.title_bar, captured_page, captured_page_num, menu_self)

        -- Navpager arrow update: coalesce multiple calls within the same tick,
        -- but read page/page_num from menu_self at execution time (not from the
        -- snapshot above). This mirrors the native bar's logic — it always reads
        -- self.page and self.page_num at the moment it runs — and avoids stale
        -- snapshots when switchItemTable fires updatePageInfo before UIManager:show
        -- (e.g. Collections, History), or when a second call in the same tick
        -- would overwrite a pending snapshot with wrong values.
        --
        -- The reference to menu_self is safe: the closure only executes one tick
        -- later while the widget is alive (it was just shown or just updated).
        if NavState.navpager_rebuild_pending then return end
        NavState.navpager_rebuild_pending = true

        UIManager:scheduleIn(0, function()
            NavState.navpager_rebuild_pending = false
            if not SUISettings:isTrue("simpleui_bar_navpager_enabled") then return end
            -- Resolve the live plugin instance: this hook is installed once per
            -- session and outlives the instance that installed it.
            local live = NavState.live_plugin
            local fm = live and live.ui
            if not (fm and fm._navbar_container) then return end
            -- Re-read page state from the live widget at execution time.
            -- This is the same source of truth the native bar uses and guarantees
            -- correctness regardless of when updatePageInfo was called relative
            -- to UIManager:show (Collections/History call switchItemTable before
            -- show, so the snapshot taken above may precede the final page_num).
            local live_page     = menu_self.page     or 0
            local live_page_num = menu_self.page_num or 0
            local has_prev = live_page > 1
            local has_next = live_page < live_page_num
            Bottombar.syncNavpagerArrows(_getNavbarTarget(fm), live.active_action, has_prev, has_next)
        end)
    end
    HookState.add(state, Menu, "updatePageInfo", updatePageInfo)

    -- Hook FileManager.updateTitleBarPath to update the subtitle and the
    -- back-button visibility on every directory navigation.
    -- The FM calls this instead of updatePageInfo, so it needs its own patch.
    local FileManager = package.loaded["apps/filemanager/filemanager"]
        or require("apps/filemanager/filemanager")

    -- Normalise a filesystem path: strip trailing slash and resolve symlinks.
    local function _norm(p)
        if not p then return "" end
        p = p:gsub("/$", "")
        local ok, rp = pcall(ffiUtil.realpath, p)
        if ok and rp then p = rp:gsub("/$", "") end
        return p
    end

    local orig_updateTitleBarPath = FileManager.updateTitleBarPath

    local function updateTitleBarPath(fm_self, path, force_home)
        local fc_path    = fm_self.file_chooser and fm_self.file_chooser.path or nil
        local home_dir   = _norm(G_reader_settings:readSetting("home_dir"))
        local clean_path = _norm(path or fc_path)
        local at_home    = force_home or (home_dir ~= "" and clean_path == home_dir)

        -- Determine whether we are at the filesystem root (back button hidden).
        -- Delegate to sui_titlebar's isAtRoot which owns the single authoritative
        -- criterion (virtual paths, series-view, lock_home_folder all handled there).
        local fc_cur  = fm_self.file_chooser
        local ok_ti, TI = pcall(require, "screens/sui_titlebar")
        local at_root
        if ok_ti and TI and TI.isAtRoot then
            at_root = TI.isAtRoot(fc_cur)
        else
            -- Fallback: path-only check when sui_titlebar is unavailable.
            at_root = (clean_path == "/")
            if not at_root and G_reader_settings:isTrue("lock_home_folder") and at_home then
                at_root = true
            end
        end

        -- Show or hide the back button and adjust the search button position.
        local tb = fm_self.title_bar
        if tb and tb.left_button and fm_self._titlebar_patched then
            if at_root then
                tb.left_button.overlap_offset = { Screen:getWidth() + 100, 0 }
                tb.left_button.callback       = function() end
                tb.left_button.hold_callback  = function() end
                local sb = fm_self._titlebar_search_btn
                local x  = fm_self._simpleui_search_x_compact
                if sb and x and sb.overlap_offset then sb.overlap_offset = { x, 0 } end
            else
                local sb = fm_self._titlebar_search_btn
                local x  = fm_self._simpleui_search_x
                if sb and x and sb.overlap_offset then sb.overlap_offset = { x, 0 } end
            end
            UIManager:setDirty(tb.show_parent or fm_self, "ui", tb.dimen)
        end

        -- Build the subtitle: empty at home, path text in subfolders.
        -- Call the original first when in a subfolder so it writes the path text,
        -- then read it back so _setSubtitleUnified can combine path + page in one write.
        if at_home then
            _fm_path_base = ""
        else
            orig_updateTitleBarPath(fm_self, path)
            local tb2     = fm_self.title_bar
            _fm_path_base = (tb2 and tb2.subtitle_widget and tb2.subtitle_widget.text) or ""
        end

        local fc = fm_self.file_chooser
        local tb3 = fm_self.title_bar
        if tb3 and tb3.subtitle_widget then
            local pg     = fc and (fc.page     or 0) or 0
            local pg_num = fc and (fc.page_num or 0) or 0
            _setSubtitleUnified(tb3, _fm_path_base, pg, pg_num)
        end
    end
    HookState.add(state, FileManager, "updateTitleBarPath", updateTitleBarPath)
end
function M.install(plugin)
    M.patchBookList(plugin)
    M.patchCollections(plugin)
    M.patchFullscreenWidgets(plugin)
    M.patchMenuInitForPagination(plugin)
    M.patchCoverMenuSideMargin(plugin)
    M.patchMenuForNavpager(plugin)
end

function M.uninstall(plugin)
    local Menu = package.loaded["ui/widget/menu"]
    if Menu then HookState.release(Menu, NAVPAGER_STATE, plugin, true) end
    M.unpatchCoverMenuSideMargin(plugin)
    if Menu then HookState.release(Menu, MENU_INIT_STATE, plugin, true) end
    local PathChooser = package.loaded["ui/widget/pathchooser"]
    if PathChooser then HookState.release(PathChooser, PATHCHOOSER_STATE, plugin, true) end
    local SortWidget = package.loaded["ui/widget/sortwidget"]
    if SortWidget then HookState.release(SortWidget, SORTWIDGET_STATE, plugin, true) end
    local FMColl = package.loaded["apps/filemanager/filemanagercollection"]
    if FMColl then HookState.release(FMColl, COLLECTIONS_STATE, plugin, true) end
    local BookList = package.loaded["ui/widget/booklist"]
    if BookList then HookState.release(BookList, BOOKLIST_STATE, plugin, true) end
end

return M
