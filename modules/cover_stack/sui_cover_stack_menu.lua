-- sui_cover_stack_menu.lua — Simple UI
-- Settings menu of a Cover Stack row: stacks per row, then each stack's
-- source (a collection is picked inside it), cover sort and finished-book
-- filter, then scale and text styles.
--
--   StackMenu.build(id, ctx_menu, S) -> menu items
--       S is the module's settings access (M.settings of the module).

local T            = require("ffi/util").template
local Config       = require("infra/sui_config")
local SUISettings  = require("infra/sui_store")
local StackSources = require("modules/cover_stack/sui_cover_stack_sources")

local StackMenu = {}

-- Menu items of stack `i`.
local function stackItems(id, i, ctx_menu, S)
    local pfx, refresh, _lc = ctx_menu.pfx, ctx_menu.refresh, ctx_menu._

    local function slot() return S.readSlot(id, pfx, i) end

    -- Saves a copy of the slot changed by `edit`, then refreshes.
    local function editSlot(edit)
        local copy = {}
        for k, v in pairs(slot()) do copy[k] = v end
        edit(copy)
        SUISettings:saveSetting(S.slotKey(id, pfx, i), copy)
        refresh()
    end

    -- A collection is picked inside the Source list, under Collection; the
    -- other kinds are picked directly.
    local function collectionOptions()
        local options = {}
        for _j, name in ipairs(require("engines/sui_book_sources").listCollectionNames()) do
            options[#options + 1] = { value = name, label = name }
        end
        return options
    end

    local function isCollection(src) return src == "coll" end

    local source_item = Config.makeRadioSubmenuItem{
        text          = _lc("Source"),
        options       = function()
            local options = {}
            for _j, kind in ipairs(StackSources.KINDS) do
                if isCollection(kind.id) then
                    options[#options + 1] = {
                        label    = _lc("Collection"),
                        selected = isCollection,
                        sub_item_table_func = function()
                            return Config.appendRadioItems({}, {
                                options    = collectionOptions,
                                empty_text = _lc("No collections found."),
                                get        = function()
                                    local s = slot()
                                    return isCollection(s.src) and s.coll or nil
                                end,
                                set        = function(name)
                                    editSlot(function(e) e.src, e.coll = "coll", name end)
                                end,
                            })
                        end,
                    }
                else
                    options[#options + 1] = { value = kind.id, label = kind.label() }
                end
            end
            return options
        end,
        current_label = function()
            local s = slot()
            if isCollection(s.src) and s.coll then return s.coll end
            return StackSources.labelOf(s.src)
        end,
        get           = function() return slot().src end,
        set           = function(src) editSlot(function(s) s.src = src end) end,
    }

    -- Only the sorts the current kind offers; greyed out for a kind without
    -- any (Recent).
    local function hasSorts() return #StackSources.sortsOf(slot().src) > 0 end
    local sort_item = Config.makeRadioSubmenuItem{
        text          = _lc("Sort covers by"),
        enabled_func  = hasSorts,
        options       = function()
            local options = {}
            for _j, sort in ipairs(StackSources.sortsOf(slot().src)) do
                options[#options + 1] = { value = sort.id, label = sort.label() }
            end
            return options
        end,
        current_label = function() return StackSources.sortLabelOf(StackSources.sortOf(slot())) end,
        get           = function() return StackSources.sortOf(slot()) end,
        set           = function(sort) editSlot(function(s) s.sort = sort end) end,
    }

    local finished_item = {
        text           = _lc("Show finished books"),
        checked_func   = function() return slot().show_finished ~= false end,
        keep_menu_open = true,
        callback       = function()
            editSlot(function(s) s.show_finished = s.show_finished == false end)
        end,
    }

    return { source_item, sort_item, finished_item }
end

function StackMenu.build(id, ctx_menu, S)
    local pfx, refresh, _lc = ctx_menu.pfx, ctx_menu.refresh, ctx_menu._

    local count_options = {}
    for _i, n in ipairs(S.SLOT_COUNTS) do count_options[#count_options + 1] = { value = n, label = tostring(n) } end
    local content = {
        Config.makeRadioSubmenuItem{
            text      = _lc("Stacks per row"),
            separator = true,
            options   = count_options,
            get       = function() return S.readCount(id, pfx) end,
            set       = function(n) SUISettings:saveSetting(S.countKey(id, pfx), n) end,
            refresh   = refresh,
        },
    }
    for i = 1, S.MAX_SLOTS do
        content[#content + 1] = {
            text_func           = function() return T(_lc("Stack %1"), i) end,
            enabled_func        = function() return i <= S.readCount(id, pfx) end,
            sub_item_table_func = function() return stackItems(id, i, ctx_menu, S) end,
        }
    end

    return Config.buildModuleMenu({
        content    = content,
        appearance = {
            size = {
                Config.makeScaleItem({
                    text_func    = function() return _lc("Scale") end,
                    enabled_func = function() return not Config.isScaleLinked() end,
                    title        = _lc("Scale"),
                    info         = _lc("Scale for this module."),
                    value_max    = S.MAX_SCALE_PCT,
                    get          = function() return math.min(S.MAX_SCALE_PCT, Config.getModuleScalePct(id, pfx)) end,
                    set          = function(v) Config.setModuleScale(v, id, pfx) end,
                    refresh      = refresh,
                }),
            },
            text = {
                mod_id  = id,
                elems   = S.TEXT_ELEMS,
                labels  = { title = _lc("Title"), subtitle = _lc("Subtitle") },
                info    = _lc("Size of this text.\n100% is the default size."),
                pfx     = pfx,
                refresh = refresh,
                _lc     = _lc,
            },
        },
    }, ctx_menu)
end

return StackMenu
