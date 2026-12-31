-- sui_qa_editor.lua — Simple UI
-- Editor of a custom quick action: its name, action, icon and group members.

local Device    = require("device")
local UIManager = require("ui/uimanager")
local Config    = require("infra/sui_config")
local QA        = require("features/sui_quickactions")
local UI        = require("infra/sui_core")
local _         = require("infra/sui_i18n").translate
local N_        = require("infra/sui_i18n").ngettext

local M = {}

-- ---------------------------------------------------------------------------
-- Plugin scanner
-- ---------------------------------------------------------------------------

local function _scanFMPlugins()
    local fm = package.loaded["apps/filemanager/filemanager"]
    fm = fm and fm.instance
    if not fm then return {} end
    local known = {
        { key = "history",          method = "onShowHist",                      title = _("History")           },
        { key = "bookinfo",         method = "onShowBookInfo",                  title = _("Book Info")         },
        { key = "collections",      method = "onShowColl",                      title = _("Favorites")         },
        { key = "collections",      method = "onShowCollList",                  title = _("Collections")       },
        { key = "filesearcher",     method = "onShowFileSearch",                title = _("File Search")       },
        { key = "folder_shortcuts", method = "onShowFolderShortcutsDialog",     title = _("Folder Shortcuts")  },
        { key = "dictionary",       method = "onShowDictionaryLookup",          title = _("Dictionary Lookup") },
        { key = "wikipedia",        method = "onShowWikipediaLookup",           title = _("Wikipedia Lookup")  },
    }
    local results = {}
    for _, entry in ipairs(known) do
        local mod = fm[entry.key]
        if mod and type(mod[entry.method]) == "function" then
            results[#results + 1] = { fm_key = entry.key, fm_method = entry.method, title = entry.title }
        end
    end
    local native_keys = {
        screenshot=true, menu=true, history=true, bookinfo=true, collections=true,
        filesearcher=true, folder_shortcuts=true, languagesupport=true,
        dictionary=true, wikipedia=true, devicestatus=true, devicelistener=true,
        networklistener=true,
    }
    local our_name  = "simpleui"
    local seen_keys = {}
    local fm_val_to_key = {}
    for k, v in pairs(fm) do
        if type(k) == "string" and type(v) == "table" then fm_val_to_key[v] = k end
    end
    for i = 1, #fm do
        local val = fm[i]
        if type(val) ~= "table" or type(val.name) ~= "string" then goto cont end
        local fm_key = fm_val_to_key[val]
        if not fm_key or native_keys[fm_key] or seen_keys[fm_key] or fm_key == our_name then goto cont end
        if type(val.addToMainMenu) ~= "function" then goto cont end
        seen_keys[fm_key] = true
        local method = nil
        for _, pfx in ipairs({"onShow","show","open","launch","onOpen"}) do
            if type(val[pfx]) == "function" then method = pfx; break end
        end
        if not method then
            local cap = "on" .. fm_key:sub(1,1):upper() .. fm_key:sub(2)
            if type(val[cap]) == "function" then method = cap end
        end
        if not method then
            local probe = {}
            local ok = pcall(function() val:addToMainMenu(probe) end)
            if ok then
                local entry = probe[fm_key] or probe[val.name]
                if entry and type(entry.callback) == "function" then
                    local cb = entry.callback
                    val._sui_launch = function(_self) cb() end
                    method = "_sui_launch"
                end
            end
        end
        if method then
            local raw     = (val.name or fm_key):gsub("^filemanager", "")
            local display = raw:sub(1,1):upper() .. raw:sub(2)
            local probe2 = {}
            local ok2 = pcall(function() val:addToMainMenu(probe2) end)
            if ok2 then
                local entry2 = probe2[fm_key] or probe2[val.name]
                if entry2 and type(entry2.text) == "string" and entry2.text ~= "" then
                    display = entry2.text
                end
            end
            results[#results + 1] = { fm_key = fm_key, fm_method = method, title = display }
        end
        ::cont::
    end
    table.sort(results, function(a, b) return a.title < b.title end)
    return results
end

-- ---------------------------------------------------------------------------
-- Create / Edit dialog
-- ---------------------------------------------------------------------------

function M.showQuickActionDialog(plugin, qa_id, on_done)
    local ActionSheet      = require("engines/sui_action_sheet")
    local getNonFavColl    = Config.getNonFavoritesCollections
    local collections      = getNonFavColl and getNonFavColl() or {}
    table.sort(collections, function(a, b) return a:lower() < b:lower() end)

    local cfg         = qa_id and Config.getCustomQAConfig(qa_id) or {}
    local start_path  = cfg.path or G_reader_settings:readSetting("home_dir") or "/"
    local chosen_icon = cfg.icon
    local dlg_title   = qa_id and _("Edit Quick Action") or _("New Quick Action")

    local current_action_type = nil
    local current_action_val1 = nil
    local current_action_val2 = nil
    local current_action_title = nil
    local pending_group_items = qa_id and cfg.qa_folder and QA.getQAFolderItems(qa_id) or {}

    if cfg.qa_folder then
        current_action_type = "group"
        current_action_title = _("Group")
    elseif cfg.dispatcher_action and cfg.dispatcher_action ~= "" then
        current_action_type = "dispatcher"
        current_action_val1 = cfg.dispatcher_action
        current_action_title = cfg.dispatcher_action
    elseif cfg.plugin_key and cfg.plugin_key ~= "" then
        current_action_type = "plugin"
        current_action_val1 = cfg.plugin_key
        current_action_val2 = cfg.plugin_method
        current_action_title = cfg.plugin_key
    elseif cfg.collection and cfg.collection ~= "" then
        current_action_type = "collection"
        current_action_val1 = cfg.collection
        current_action_title = cfg.collection
    elseif cfg.path and cfg.path ~= "" then
        current_action_type = "path"
        current_action_val1 = cfg.path
        current_action_title = cfg.path:match("([^/]+)$") or cfg.path
    end

    local function iconButtonLabel(default_lbl)
        if not chosen_icon then return default_lbl or _("Icon: Default") end
        local nerd_char = Config.nerdIconChar(chosen_icon)
        if nerd_char then
            local hex = chosen_icon:match("nerd:(.+)")
            return _("Icon") .. ": " .. nerd_char .. " (" .. hex .. ")"
        end
        local fname = chosen_icon:match("([^/]+)$") or chosen_icon
        local stem  = (fname:match("^(.+)%.[^%.]+$") or fname):gsub("_", " ")
        return _("Icon") .. ": " .. stem
    end

    local function commitQA(final_label, path, coll, default_icon, fm_key, fm_method, dispatcher_action, is_folder)
        local final_id = qa_id or Config.nextCustomQAId()
        if not qa_id then
            local list = Config.getCustomQAList()
            list[#list + 1] = final_id
            Config.saveCustomQAList(list)
        end
        Config.saveCustomQAConfig(final_id, final_label, path, coll,
            chosen_icon or default_icon, fm_key, fm_method, dispatcher_action, is_folder)
        if is_folder then
            QA.saveQAFolderItems(final_id, pending_group_items)
        end
        QA.invalidateCustomQACache()
        plugin:_rebuildAllNavbars()
        if on_done then on_done() end
    end

    -- The editor sheet. Its pickers are pages of it, so it keeps what was
    -- typed while they are shown.
    local form
    local openActionPicker, openIconPicker

    -- Label of the action row, label of the entry that picks the default icon
    -- and the icon the action type shows by default.
    local function describeAction()
        local label        = _("Action") .. ": "
        local default_lbl  = _("Default")
        local icon_default = Config.CUSTOM_ICON
        if current_action_type == "path" or current_action_type == "collection" then
            label       = label .. (current_action_title or "")
            default_lbl = _("Default (Folder)")
        elseif current_action_type == "plugin" then
            label        = label .. (current_action_title or "")
            default_lbl  = _("Default (Plugin)")
            icon_default = Config.CUSTOM_PLUGIN_ICON
        elseif current_action_type == "dispatcher" then
            label        = label .. (current_action_title or "")
            default_lbl  = _("Default (System)")
            icon_default = Config.CUSTOM_DISPATCHER_ICON
        elseif current_action_type == "group" then
            label        = label .. string.format(N_("Group (%d item)", "Group (%d items)", #pending_group_items), #pending_group_items)
            icon_default = Config.CUSTOM_GROUP_ICON
        else
            label = label .. _("None")
        end
        return label, default_lbl, icon_default
    end

    local function formActions()
        local label, default_lbl, icon_default = describeAction()
        return {
            { text = label, chevron = true, callback = function() openActionPicker() end },
            { text = iconButtonLabel(default_lbl), value_preview = chosen_icon or icon_default,
              chevron = true, callback = function() openIconPicker() end },
        }
    end

    -- Redraws the editor after the action or the icon changed; `rename` also
    -- names the quick action after the new action.
    local function refreshForm(rename)
        if rename and current_action_title then form:setFieldText(1, current_action_title) end
        form:setActions(formActions())
    end

    local function setAction(kind, val1, val2, title)
        current_action_type  = kind
        current_action_val1  = val1
        current_action_val2  = val2
        current_action_title = title
        refreshForm(true)
    end

    openIconPicker = function()
        local _label, default_lbl = describeAction()
        QA.showIconPicker{
            parent        = form,
            icon          = chosen_icon,
            default_label = default_lbl,
            allow_nerd    = true,
            on_select     = function(new_icon)
                chosen_icon = new_icon
                refreshForm(false)
            end,
        }
    end

    -- The pickers below sit on the Action Type page: leaving two pages at
    -- once returns to the editor.
    local function openFolderPicker()
        local ok_pc, PathChooser = pcall(require, "ui/widget/pathchooser")
        if not ok_pc or not PathChooser then
            UI.Notify.toast(_("Path chooser not available."))
            return
        end
        UIManager:show(PathChooser:new{
            select_directory = true,
            select_file      = false,
            show_files       = false,
            path             = start_path,
            onConfirm        = function(chosen_path)
                chosen_path = chosen_path:gsub("/$", "")
                form:closePage()
                setAction("path", chosen_path, nil, chosen_path:match("([^/]+)$") or chosen_path)
            end,
        })
    end

    local function openCollectionPicker()
        local items = {}
        for _i, coll_name in ipairs(collections) do
            local name = coll_name
            items[#items + 1] = { text = name, callback = function()
                setAction("collection", name, nil, name)
            end }
        end
        ActionSheet.pick{ parent = form, levels = 2, title = _("Collection"), icon = "collections", items = items }
    end

    local function openPluginPicker()
        local plugin_actions = _scanFMPlugins()
        if #plugin_actions == 0 then
            UI.Notify.toast(_("No plugins found."))
            return
        end
        table.sort(plugin_actions, function(a, b) return a.title:lower() < b.title:lower() end)
        local items = {}
        for _i, a in ipairs(plugin_actions) do
            local _a = a
            items[#items + 1] = { text = _a.title, callback = function()
                setAction("plugin", _a.fm_key, _a.fm_method, _a.title)
            end }
        end
        ActionSheet.pick{ parent = form, levels = 2, title = _("Plugin"), icon = "plugin", items = items }
    end

    local function openDispatcherPicker()
        local actions = QA.scanSystemActions()
        if #actions == 0 then
            UI.Notify.toast(_("No system actions found."))
            return
        end
        table.sort(actions, function(a, b) return a.title:lower() < b.title:lower() end)
        local items = {}
        for _i, a in ipairs(actions) do
            local _a = a
            items[#items + 1] = { text = _a.title, callback = function()
                setAction("dispatcher", _a.id, nil, _a.title)
            end }
        end
        ActionSheet.pick{ parent = form, levels = 2, title = _("System Actions"), icon = "settings", items = items }
    end

    -- Availability filter mirroring sui_menu.lua's actionAvailable(), duplicated
    -- here (deliberately, not shared) since sui_menu's version is a private
    -- local inside its own plugin-installer closure.
    local function _groupMemberAvailable(id)
        if id == "frontlight" then
            local ok, v = pcall(function() return Device:hasFrontlight() end)
            return ok and v == true
        end
        if QA.getBrowseMode(id) then
            local ok_bm, BM = pcall(require, "features/library/sui_library_browse")
            return ok_bm and BM and BM.isEnabled()
        end
        return true
    end

    -- Group member picker: a page of checked rows, redrawn in place on every
    -- toggle. Tap order sets the group's display order; nesting (a group inside a group) is blocked
    -- by excluding other qa_folder entries from the pool.
    local function openGroupMemberPicker()
        local pool = {}
        for _i, a in ipairs(Config.ALL_ACTIONS) do
            if _groupMemberAvailable(a.id) then
                pool[#pool + 1] = { id = a.id, label = a.id == "home" and Config.homeLabel() or a.label }
            end
        end
        for _i, other_id in ipairs(Config.getCustomQAList()) do
            if other_id ~= qa_id then
                local other_cfg = Config.getCustomQAConfig(other_id)
                if not other_cfg.qa_folder then
                    pool[#pool + 1] = { id = other_id, label = other_cfg.label }
                end
            end
        end
        table.sort(pool, function(a, b) return a.label:lower() < b.label:lower() end)

        local selected = {}
        local order = {}
        for _i, id in ipairs(pending_group_items) do
            selected[id] = true
            order[#order + 1] = id
        end

        local items = {}
        for _i, a in ipairs(pool) do
            local _id  = a.id
            local item = { text = a.label, checked = selected[_id] == true }
            item.callback = function()
                if selected[_id] then
                    selected[_id] = nil
                    for j, id in ipairs(order) do
                        if id == _id then table.remove(order, j); break end
                    end
                else
                    selected[_id] = true
                    order[#order + 1] = _id
                end
                item.checked = selected[_id] == true
                form:repaint()
            end
            items[#items + 1] = item
        end

        form:showPage{
            title    = _("Group: select actions"),
            icon     = "group",
            sections = { ActionSheet.list(items) },
            footer   = {
                { text = _("Cancel"), callback = function() form:closePage() end },
                { text = _("Done"), primary = true, callback = function()
                    form:closePage(2)
                    pending_group_items = order
                    setAction("group", nil, nil, _("Group"))
                end },
            },
        }
    end

    openActionPicker = function()
        form:showPage{
            title    = _("Action Type"),
            sections = { ActionSheet.list{
                { text = _("Folder"), sui_icon = "folder", callback = openFolderPicker },
                { text = _("Collection"), sui_icon = "collections", enabled = #collections > 0,
                  chevron = true, callback = openCollectionPicker },
                { text = _("Plugin"), sui_icon = "plugin", chevron = true, callback = openPluginPicker },
                { text = _("System Actions"), sui_icon = "settings", chevron = true,
                  callback = openDispatcherPicker },
                { text = _("Group of Quick Actions"), sui_icon = "group", chevron = true,
                  callback = openGroupMemberPicker },
            } },
        }
    end

    form = require("features/dialogs/sui_dialogs").form{
        flow      = true,
        title     = dlg_title,
        ok_text   = _("Save"),
        fields    = {
            { label = _("Name"), value = cfg.label or current_action_title or "", hint = _("Action name…") },
        },
        actions   = formActions(),
        validate  = function()
            if not current_action_type then return _("Please select an action.") end
        end,
        on_submit = function(texts)
            local _label, _default_lbl, icon_default = describeAction()
            local final_label = Config.sanitizeLabel(texts[1]) or current_action_title or _("Action")

            local p_path, p_coll, p_pk, p_pm, p_da
            if current_action_type == "path" then p_path = current_action_val1
            elseif current_action_type == "collection" then p_coll = current_action_val1
            elseif current_action_type == "plugin" then p_pk = current_action_val1; p_pm = current_action_val2
            elseif current_action_type == "dispatcher" then p_da = current_action_val1
            end

            commitQA(final_label, p_path, p_coll, chosen_icon or icon_default, p_pk, p_pm, p_da,
                current_action_type == "group" or nil)
        end,
    }
    if not qa_id then openActionPicker() end
end

return M
