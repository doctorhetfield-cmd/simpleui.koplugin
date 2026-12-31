-- sui_preset_menu.lua — Simple UI
-- Rows that save, manage, import and export the presets of a store (home
-- screen presets, icon presets). A store has: save(name), delete(name),
-- rename(old, new), exists(name), listNames(), export(name) and import(path)
-- (a path or name, else nil and an error), getImportDir(), listImportFiles().
--
--   PresetMenu.makeItems{
--     store          = store,
--     active_key     = "simpleui_…",       -- setting with the name of the active preset
--     select_item    = row,                -- first row: how a preset is chosen
--     save_title     = _("Save preset"),   -- title of the name prompt
--     overwrite_text = function(name),     -- question asked before an update
--     reserved       = function(name),     -- true for a name that can't be used (optional)
--     on_change      = function(),         -- after a save, update, rename, delete or import
--   }

local UIManager   = require("ui/uimanager")
local SUISettings = require("infra/sui_store")
local T           = require("ffi/util").template
local _           = require("infra/sui_i18n").translate

local function Dialogs() return require("features/dialogs/sui_dialogs") end
local function toast(text, seconds) require("infra/sui_core").Notify.toast(text, seconds) end

local PresetMenu = {}

-- Asks for the name of a preset of `opts.store`. `on_submit(name)` runs once
-- the name is accepted, after the sheet closed; submitting the unchanged
-- `value` does nothing.
--   store      table     the preset store the name is checked against
--   title, hint, value, ok_text   as in Dialogs.prompt
--   reserved   function  name -> true when the name may not be used
--   overwrite  bool      an existing name is allowed once the user confirms
--                        replacing that preset, on a page of the same sheet;
--                        otherwise it is refused
local function promptName(opts)
    local store = opts.store
    Dialogs().prompt{
        title       = opts.title,
        value       = opts.value,
        hint        = opts.hint,
        ok_text     = opts.ok_text,
        empty_error = _("Please enter a name for the preset."),
        validate    = function(name)
            if name == opts.value then return nil end
            if opts.reserved and opts.reserved(name) then
                return _("This name is reserved by a built-in preset.")
            end
            if not opts.overwrite and store.exists(name) then
                return string.format(_("A preset named \"%s\" already exists."), name)
            end
        end,
        confirm     = opts.overwrite and function(texts)
            local name = texts[1]
            if name ~= opts.value and store.exists(name) then
                return {
                    title   = _("Overwrite preset"),
                    text    = string.format(
                        _("A preset named \"%s\" already exists.\nOverwrite it?"), name),
                    ok_text = _("Overwrite"),
                }
            end
        end or nil,
        on_submit   = function(name)
            if name ~= opts.value then opts.on_submit(name) end
        end,
    }
end

-- One row per preset with update, rename and delete. `changed` runs after each.
local function manageRows(ctx, opts, changed)
    local SUIWindow = require("engines/sui_window")
    local store, active_key = opts.store, opts.active_key
    local rows = {}

    local function finish()
        ctx.repaint()
        changed()
    end
    local function updatePreset(name)
        Dialogs().confirm{
            text        = opts.overwrite_text(name),
            ok_text     = _("Overwrite"),
            cancel_text = _("Cancel"),
            ok_callback = function()
                store.save(name)
                SUISettings:set(active_key, name)
                toast(string.format(_("Preset \"%s\" updated."), name), 2)
                finish()
            end,
        }
    end
    local function renamePreset(name)
        promptName{
            store     = store,
            title     = string.format(_("Rename \"%s\""), name),
            value     = name,
            ok_text   = _("Rename"),
            reserved  = opts.reserved,
            on_submit = function(new_name)
                store.rename(name, new_name)
                if SUISettings:get(active_key) == name then SUISettings:set(active_key, new_name) end
                finish()
            end,
        }
    end
    local function deletePreset(name)
        Dialogs().confirm{
            text        = string.format(_("Delete preset \"%s\"?"), name),
            ok_text     = _("Delete"),
            cancel_text = _("Cancel"),
            ok_callback = function()
                store.delete(name)
                if SUISettings:get(active_key) == name then SUISettings:del(active_key) end
                finish()
            end,
        }
    end

    for _i, name in ipairs(store.listNames()) do
        rows[#rows + 1] = SUIWindow.ListRow{
            title     = name,
            inner_w   = ctx.inner_w,
            on_update = function() updatePreset(name) end,
            on_edit   = function() renamePreset(name) end,
            on_delete = function() deletePreset(name) end,
        }
    end
    if #rows == 0 then
        rows[1] = SUIWindow.ListRow{ title = _("No presets found."), inner_w = ctx.inner_w }
    end
    return rows
end

local function saveItem(opts, changed)
    local store = opts.store
    return {
        text           = _("Save as new preset"),
        keep_menu_open = true,
        callback       = function()
            promptName{
                store     = store,
                title     = opts.save_title,
                hint      = _("Preset name"),
                ok_text   = _("Save"),
                reserved  = opts.reserved,
                overwrite = true,
                on_submit = function(name)
                    store.save(name)
                    SUISettings:set(opts.active_key, name)
                    toast(string.format(_("Preset \"%s\" saved."), name), 2)
                    changed()
                end,
            }
        end,
    }
end

local function manageItem(opts, changed)
    local title = _("Manage presets")
    return {
        text      = title,
        sui_build = function(ctx)
            return require("engines/sui_window").ListRow{
                title        = title,
                inner_w      = ctx.inner_w,
                show_chevron = true,
                on_tap       = function()
                    ctx.push("nested_menu", {
                        title      = title,
                        items_func = function()
                            return { {
                                text      = title,
                                sui_build = function(page_ctx) return manageRows(page_ctx, opts, changed) end,
                            } }
                        end,
                    })
                end,
            }
        end,
    }
end

local function importItem(opts, changed)
    local store = opts.store
    return {
        text                = _("Import preset"),
        separator           = true,
        sub_item_table_func = function()
            local rows = {}
            for _i, file in ipairs(store.listImportFiles()) do
                rows[#rows + 1] = {
                    text           = file.name,
                    keep_menu_open = true,
                    callback       = function()
                        local name, err = store.import(file.path)
                        if not name then
                            toast(_("Error importing preset: ") .. tostring(err), 4)
                            return
                        end
                        toast(string.format(_("Preset \"%s\" imported."), name))
                        changed()
                    end,
                }
            end
            if #rows == 0 then
                rows[1] = {
                    text    = T(_("No preset files found.\nPlace .lua files in:\n%1"), store.getImportDir() or ""),
                    is_note = true,
                }
            end
            return rows
        end,
    }
end

local function exportItem(opts)
    local store = opts.store
    return {
        text                = _("Export preset"),
        sub_item_table_func = function()
            local rows = {}
            for _i, name in ipairs(store.listNames()) do
                rows[#rows + 1] = {
                    text     = name,
                    callback = function()
                        local path, err = store.export(name)
                        if path then
                            toast(string.format(_("Preset exported to:\n%s"), path), 4)
                        else
                            toast(_("Error exporting preset: ") .. tostring(err), 4)
                        end
                    end,
                }
            end
            return rows
        end,
    }
end

function PresetMenu.makeItems(opts)
    local function changed() UIManager:nextTick(opts.on_change) end
    local has_presets = #opts.store.listNames() > 0
    local items = { opts.select_item, saveItem(opts, changed) }
    if has_presets then items[#items + 1] = manageItem(opts, changed) end
    items[#items + 1] = importItem(opts, changed)
    if has_presets then items[#items + 1] = exportItem(opts) end
    return items
end

return PresetMenu
