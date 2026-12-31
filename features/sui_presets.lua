-- sui_presets.lua — SimpleUI Presets
--
-- This module contains two independent preset systems with the same
-- architecture: snapshot → storage in a single key → restore.
--
-- ══════════════════════════════════════════════════════════════════════════
-- 1. HOMESCREEN PRESETS  (SUIPresets)
-- ══════════════════════════════════════════════════════════════════════════
-- Saves and restores complete snapshots of the homescreen configuration.
-- Covers: modules, order, quick actions per slot, wallpaper, backdrop
-- strength (bars, chrome, modules), per-module label visibility.
-- Does NOT include: topbar/bottombar, the preset storage key itself.
-- Storage: "simpleui_hs_presets" → { [name] = {k=v, ...}, ... }
--
-- API:
--   SUIPresets.save(name)       SUIPresets.apply(name)    SUIPresets.delete(name)
--   SUIPresets.listNames()      SUIPresets.exists(name)   SUIPresets.rename(old,new)
--   SUIPresets.getAll()
--
-- ══════════════════════════════════════════════════════════════════════════
-- 2. ICON PRESETS  (SUIIconPresets)
-- ══════════════════════════════════════════════════════════════════════════
-- Saves and restores snapshots of all icon customizations:
--   • System icon overrides      simpleui_sysicon_*
--   • Default action icon overr. simpleui_action_*_icon
--   • Custom QA icon fields      simpleui_qa_<id>.icon  (only the icon field)
-- Does NOT include: labels, paths/collections of CQAs, the storage key itself.
-- Storage: "simpleui_icon_presets" → { [name] = {_scalar={}, _cqa={}}, ... }
--
-- API:
--   SUIIconPresets.save(name)           SUIIconPresets.apply(name, QA_module)
--   SUIIconPresets.delete(name)         SUIIconPresets.listNames()
--   SUIIconPresets.exists(name)         SUIIconPresets.rename(old, new)
--   SUIIconPresets.getAll()

local SUISettings = require("infra/sui_store")
local logger      = require("logger")
local _           = require("infra/sui_i18n").translate
local deepCopy    = require("util").tableDeepCopy

-- ============================================================================
-- § 1  HOMESCREEN PRESETS
-- ============================================================================

local HS_PRESET_KEY = "simpleui_hs_presets"

local HS_PREFIXES = {
    "simpleui_hs_",
    "simpleui_style_",
    "simpleui_hide_label_",  -- per-module instance "hide label" toggle
    "simpleui_label_outside_", -- per-module label placement (outside the background)
    "simpleui_coll_",        -- Collections module: list, badges, cover style, sort, etc.
}

local HS_EXACT = {
    ["simpleui_layout"]                       = true,
    ["simpleui_statusbar_transparent"]        = true,
    ["simpleui_navbar_transparent"]           = true,
    ["simpleui_statusbar_backdrop"]           = true,
    ["simpleui_statusbar_tone"]               = true,
    ["simpleui_statusbar_show_frame"]         = true,
    ["simpleui_navbar_backdrop"]              = true,
    ["simpleui_navbar_tone"]                  = true,
    ["simpleui_navbar_show_frame"]            = true,
    ["simpleui_pagination_backdrop"]          = true,
    ["simpleui_pagination_tone"]              = true,
    ["simpleui_pagination_show_frame"]        = true,
    ["simpleui_titlebar_backdrop"]            = true,
    ["simpleui_titlebar_tone"]                = true,
    ["simpleui_titlebar_show_frame"]          = true,
    ["simpleui_module_backdrop"]              = true,
    ["simpleui_library_backdrop"]             = true,
    ["simpleui_home_backdrop"]                = true,
    ["simpleui_reading_goals_show_annual"]    = true,
    ["simpleui_reading_goals_show_monthly"]   = true,
    ["simpleui_reading_goals_show_daily"]     = true,
    ["simpleui_reading_goals_show_pages_daily"] = true,
    ["simpleui_reading_goals_show_days_weekly"] = true,
    ["simpleui_reading_goals_layout"]         = true,
    ["simpleui_reading_goals_ring_style"]     = true,
}

-- Whether `key` persists a module instance list (owned by the registry).
local function _isInstanceListKey(key)
    for _i, instance_key in ipairs(require("modules/sui_moduleregistry").getInstanceKeys()) do
        if key == instance_key then return true end
    end
    return false
end

local function _hsMatchesKey(key)
    if type(key) ~= "string" then return false end
    if HS_EXACT[key] or _isInstanceListKey(key) then return true end
    for _i, pfx in ipairs(HS_PREFIXES) do
        if key:sub(1, #pfx) == pfx then
            return key ~= HS_PRESET_KEY and key ~= "simpleui_hs_active_preset"
        end
    end
    return false
end

local function _getDirs()
    local ok_ds, DataStorage = pcall(require, "datastorage")
    if not ok_ds or not DataStorage then return nil, nil end
    local base = DataStorage:getSettingsDir() .. "/simpleui/sui_presets"
    local exp_dir = base .. "/sui_presets_export"
    local imp_dir = base .. "/sui_presets_import"
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and lfs then
        if lfs.attributes(base, "mode") ~= "directory" then lfs.mkdir(base) end
        if lfs.attributes(exp_dir, "mode") ~= "directory" then lfs.mkdir(exp_dir) end
        if lfs.attributes(imp_dir, "mode") ~= "directory" then lfs.mkdir(imp_dir) end
    end
    return exp_dir, imp_dir
end

local function _getExportDir()
    local exp, _ = _getDirs()
    return exp
end

local function _getImportDir()
    local _, imp = _getDirs()
    return imp
end

local function _listImportFiles(suffix)
    local dir = _getImportDir()
    local files = {}
    if not dir then return files end
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then return files end
    local pattern = suffix and (suffix:gsub("%.", "%%.") .. "$") or "%.lua$"
    if lfs.attributes(dir, "mode") == "directory" then
        for fname in lfs.dir(dir) do
            if fname ~= "." and fname ~= ".." and fname:lower():match(pattern:lower()) then
                files[#files + 1] = {
                    name = fname,
                    path = dir .. "/" .. fname
                }
            end
        end
        table.sort(files, function(a, b) return a.name:lower() < b.name:lower() end)
    end
    return files
end

-- Removes every setting a homescreen preset covers. The caller flushes.
local function _clearHsKeys()
    local keys = {}
    for k in SUISettings:iterateKeys() do
        if _hsMatchesKey(k) then keys[#keys + 1] = k end
    end
    for _i, k in ipairs(keys) do SUISettings:delNoFlush(k) end
end

-- Instance ids of each instance list that sit on a Custom Screen. The lists
-- are global, but a Home Screen preset must leave those instances alone.
local function _customScreenInstances()
    local placed = {}
    for _i, screen in ipairs(require("infra/sui_custom_screens").list()) do
        local layout = SUISettings:get(screen.layout_key)
        for _j, page in ipairs(type(layout) == "table" and layout.pages or {}) do
            for _k, entry in ipairs(page.modules or {}) do
                local mod_id = type(entry) == "table" and entry.id or entry
                if mod_id then placed[mod_id] = true end
            end
        end
    end
    local kept = {}
    for _i, key in ipairs(require("modules/sui_moduleregistry").getInstanceKeys()) do
        for _j, iid in ipairs(SUISettings:get(key) or {}) do
            if placed[iid] then
                kept[key] = kept[key] or {}
                table.insert(kept[key], iid)
            end
        end
    end
    return kept
end

-- Adds the instances kept by _customScreenInstances back to their lists.
local function _restoreCustomScreenInstances(kept)
    for key, ids in pairs(kept) do
        local list = SUISettings:get(key)
        list = type(list) == "table" and list or {}
        local listed = {}
        for _i, iid in ipairs(list) do listed[iid] = true end
        for _i, iid in ipairs(ids) do
            if not listed[iid] then list[#list + 1] = iid end
        end
        SUISettings:setNoFlush(key, list)
    end
end

local function _countKeys(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

local SUIPresets = {}

local BUILTIN_PRESETS = {
    {
        id = "builtin_at_a_glance",
        name = _("At a Glance"),
        desc = _("Currently Reading") .. ", " .. _("Tabbed Grid"),
        layout = { pages = { { id = 1, modules = { "currently", "tab_grid_glance" } } } },
        settings = {
            -- Deterministic instance of the tabbed grid (4 cols × 1 row).
            -- "currently" is left unconfigured so it follows
            -- applyFirstRunDefaults() or the user's own customization.
            simpleui_tab_grid_instances = { "tab_grid_glance" },
            simpleui_hs_tab_grid_glance_grid_rows = 1,
            simpleui_hs_tab_grid_glance_grid_cols = 4,
        }
    },
    {
        id = "builtin_mindful_reading",
        name = _("Mindful Reading"),
        desc = _("Clock") .. ", " .. _("Currently Reading") .. ", " .. _("Quote of the Day"),
        layout = { pages = { { id = 1, modules = { "clock", "quote", "currently" } } } },
        settings = {
            simpleui_hs_clock_scale = 100,
            simpleui_hide_label_clock = false,
            -- sui_module_quote.lua's SETTING_SOURCE/SETTING_ALIGN constants
            -- already carry a "simpleui_" prefix of their own, on top of
            -- the pfx ("simpleui_hs_") every setter/getter concatenates in
            -- front of them — unlike module_clock's bare "clock_align"
            -- suffix. The resulting on-disk key really is double-prefixed.
            simpleui_hs_simpleui_quote_source = "quotes",
            simpleui_hs_simpleui_quote_align = "center",
            -- "currently" is deliberately left unconfigured here — it renders
            -- with whatever sui_config.lua's applyFirstRunDefaults() (or the
            -- user's own customization, if any) currently defines.
        }
    },
    {
        id = "builtin_momentum",
        name = _("Momentum"),
        desc = _("Cover Deck") .. ", " .. _("Reading Goals") .. ", " .. _("Reading Stats"),
        layout = { pages = { { id = 1, modules = { "coverdeck", "reading_goals", "reading_stats" } } } },
        settings = {
            simpleui_hs_coverdeck_source = "recent",
            simpleui_hs_coverdeck_main_order = { "title", "author", "covers", "progress", "stats" },
            simpleui_hs_coverdeck_scale = 100,
            simpleui_hs_coverdeck_thumb_scale = 100,
            simpleui_hs_coverdeck_item_label_scale = 100,
            simpleui_hide_label_coverdeck = false,
            -- Element visibility (show_*) and stats_order are deliberately
            -- left unconfigured so nothing is hidden — coverdeck renders with
            -- whatever sui_config.lua's applyFirstRunDefaults() (or the
            -- user's own customization, if any) currently defines.
        }
    },
    {
        id = "builtin_library_view",
        name = _("Library View"),
        desc = _("Cover Deck") .. ", " .. _("Recent Books"),
        layout = { pages = { { id = 1, modules = { "coverdeck", "recent" } } } },
        settings = {
            simpleui_hs_coverdeck_source = "tbr",
            simpleui_hs_coverdeck_scale = 100,
            simpleui_hs_coverdeck_thumb_scale = 100,
            simpleui_hs_coverdeck_item_label_scale = 100,
            simpleui_hide_label_coverdeck = false,
            -- Visibility/order (show_*, main_order, stats_order) deliberately
            -- left unconfigured so nothing is hidden — coverdeck renders with
            -- whatever sui_config.lua's applyFirstRunDefaults() (or the
            -- user's own customization, if any) currently defines.
            simpleui_hs_recent_show_progress = true,
            simpleui_hs_recent_show_text = true,
            simpleui_hs_recent_show_overlay = false,
            simpleui_hs_recent_scale = 100,
            simpleui_hs_recent_thumb_scale = 100,
            simpleui_hs_recent_item_label_scale = 100,
            simpleui_hs_recent_show_frame = false,
            simpleui_hs_recent_solid_bg = false,
            simpleui_hide_label_recent = false,
        }
    },
    {
        id = "builtin_dashboard",
        name = _("Dashboard"),
        desc = _("Clock") .. ", " .. _("Quote of the Day") .. ", " .. _("Currently Reading") .. ", "
            .. _("Reading Goals") .. ", " .. _("Reading Stats"),
        layout = { pages = { { id = 1, modules = { "clock", "quote", "currently", "reading_goals", "reading_stats" } } } },
        settings = {
            simpleui_hs_clock_scale       = 70,
            simpleui_hs_clock_align       = "left",
            simpleui_hs_bento_width_clock = 33,

            simpleui_hs_quote_scale             = 80,
            simpleui_hs_simpleui_quote_align    = "right",  -- see note on the double prefix above
            simpleui_hs_bento_width_quote       = 67,

            -- "currently" is deliberately left unconfigured here — it renders
            -- with whatever sui_config.lua's applyFirstRunDefaults() (or the
            -- user's own customization, if any) currently defines.

            -- simpleui_reading_goal is deliberately left unconfigured here —
            -- it uses the module's own default annual goal (12 books/year).
            simpleui_reading_goals_layout              = "rings",
            simpleui_hs_bento_width_reading_goals      = 33,
            simpleui_hide_label_reading_goals          = true,
            simpleui_hs_reading_goals_ring_content     = "outside",  -- "Detail Below Ring"
            simpleui_hs_reading_goals_scale            = 90,
            simpleui_hs_reading_goals_item_label_scale = 130,

            -- Scale is left unconfigured so the module renders at its default
            -- text size. Only "Today — Time" and "Streak" are shown.
            simpleui_hs_reading_stats_type        = "list",
            simpleui_hs_bento_width_reading_stats = 67,
            simpleui_hs_reading_stats_items       = { "today_time", "streak" },
        }
    }
}

local function isBuiltinName(name)
    for _, bp in ipairs(BUILTIN_PRESETS) do
        if bp.name == name then return true end
    end
    return false
end

-- Rows of the preset picker, shared by the welcome card and the settings
-- window: the built-in presets as titled rows with their module list, then the
-- user's presets. Once both groups exist each one gets a heading; rows are
-- separated by a line, except after the last one.
--   inner_w     number
--   user        bool                   include the user's presets
--   is_checked  function(id) -> bool   id: built-in id or user preset name
--   on_builtin  function(bp)           a built-in preset was tapped
--   on_user     function(name)         a user preset was tapped
function SUIPresets.buildListRows(opts)
    local SUIWindow = require("engines/sui_window")
    local names  = opts.user and SUIPresets.listNames() or {}
    local headed = #BUILTIN_PRESETS > 0 and #names > 0
    local rows   = {}

    local function addHeading(text)
        rows[#rows + 1] = SUIWindow.SectionLabel{ text = text, inner_w = opts.inner_w }
    end

    if headed then addHeading(_("System Presets")) end
    for i, bp in ipairs(BUILTIN_PRESETS) do
        rows[#rows + 1] = SUIWindow.ListRow{
            title     = bp.name,
            subtitle  = bp.desc,
            inner_w   = opts.inner_w,
            radio     = true,
            checked   = opts.is_checked(bp.id),
            separator = headed or i < #BUILTIN_PRESETS,
            on_tap    = function() opts.on_builtin(bp) end,
        }
    end
    if headed then addHeading(_("My Presets")) end
    for i, name in ipairs(names) do
        rows[#rows + 1] = SUIWindow.ListRow{
            title     = name,
            inner_w   = opts.inner_w,
            radio     = true,
            checked   = opts.is_checked(name),
            separator = i < #names,
            on_tap    = function() opts.on_user(name) end,
        }
    end
    return rows
end

function SUIPresets.getAll()
    local v = SUISettings:get(HS_PRESET_KEY)
    return type(v) == "table" and v or {}
end

function SUIPresets.save(name)
    if type(name) ~= "string" or name == "" then
        logger.warn("simpleui/presets: save() called with invalid name")
        return false
    end
    local snapshot = {}
    for k, v in SUISettings:iterateKeys() do
        if _hsMatchesKey(k) then snapshot[k] = deepCopy(v) end
    end
    local presets = SUIPresets.getAll()
    presets[name] = snapshot
    SUISettings:set(HS_PRESET_KEY, presets)
    logger.dbg("simpleui/presets: saved preset '", name, "' with", _countKeys(snapshot), "keys")
    return true
end

function SUIPresets.apply(name)
    if type(name) ~= "string" or name == "" then return false end
    local presets  = SUIPresets.getAll()
    local snapshot = presets[name]
    if type(snapshot) ~= "table" then
        logger.warn("simpleui/presets: apply() — preset '", name, "' not found")
        return false
    end
    local kept = _customScreenInstances()
    _clearHsKeys()
    -- Copies, so editing the live settings never alters the stored preset.
    for k, v in pairs(snapshot) do
        if _hsMatchesKey(k) then SUISettings:setNoFlush(k, deepCopy(v)) end
    end
    _restoreCustomScreenInstances(kept)
    -- The saved instance lists may differ from the ones the registry loaded.
    require("modules/sui_moduleregistry").invalidate()
    SUISettings:flush()
    logger.dbg("simpleui/presets: applied preset '", name, "'")
    return true
end

function SUIPresets.applyBuiltin(id)
    local bp = nil
    for _, b in ipairs(BUILTIN_PRESETS) do
        if b.id == id then bp = b; break end
    end
    if not bp then return false end

    -- Wipe every homescreen-scoped key first, so modules a built-in preset
    -- leaves "unconfigured" (see comments above) fall back to their own
    -- shipped defaults instead of inheriting whatever was set by a previous
    -- preset or by manual customization. Config.applyFirstRunDefaults()
    -- then repopulates the keys it explicitly tracks — it's idempotent, so
    -- it only fills what was just cleared. Any module-owned key with no
    -- entry there simply reads back as nil, and per-module getters already
    -- fall back to their own local default in that case.
    local kept = _customScreenInstances()
    _clearHsKeys()
    require("infra/sui_config").applyFirstRunDefaults()

    -- Copies, so editing the live settings never alters the built-in preset.
    SUISettings:setNoFlush("simpleui_layout", deepCopy(bp.layout))

    -- Preset settings (including instance lists and per-instance keys) are
    -- written before the registry is consulted so instanciable modules are
    -- materialised for the enable/order pass.
    if bp.settings then
        for k, v in pairs(bp.settings) do
            SUISettings:setNoFlush(k, deepCopy(v))
        end
    end
    _restoreCustomScreenInstances(kept)

    local active_set = {}
    local function entry_id(entry)
        if type(entry) == "table" then return entry.id end
        return entry
    end
    for _, page in ipairs(bp.layout.pages) do
        for _, entry in ipairs(page.modules) do
            local mod_id = entry_id(entry)
            if mod_id then active_set[mod_id] = true end
        end
    end

    local Registry = require("modules/sui_moduleregistry")
    Registry.invalidate()
    local flat_order = {}
    for _, page in ipairs(bp.layout.pages) do
        for _, entry in ipairs(page.modules) do
            local mod_id = entry_id(entry)
            if mod_id then table.insert(flat_order, mod_id) end
        end
    end
    for _, mod in ipairs(Registry.list()) do
        if not active_set[mod.id] then table.insert(flat_order, mod.id) end
        local is_active = (active_set[mod.id] == true)
        if type(mod.setEnabled) == "function" then mod.setEnabled("simpleui_hs_", is_active)
        elseif mod.enabled_key then SUISettings:set("simpleui_hs_" .. mod.enabled_key, is_active) end
    end
    SUISettings:set("simpleui_hs_module_order", flat_order)

    SUISettings:flush()
    return true
end

function SUIPresets.delete(name)
    if type(name) ~= "string" or name == "" then return end
    local presets = SUIPresets.getAll()
    if presets[name] then
        presets[name] = nil
        SUISettings:set(HS_PRESET_KEY, presets)
        logger.dbg("simpleui/presets: deleted preset '", name, "'")
    end
end

function SUIPresets.rename(old_name, new_name)
    if type(old_name) ~= "string" or old_name == "" then return false end
    if type(new_name) ~= "string" or new_name == "" then return false end
    if old_name == new_name then return true end
    local presets = SUIPresets.getAll()
    if not presets[old_name] then return false end
    presets[new_name] = presets[old_name]
    presets[old_name] = nil
    SUISettings:set(HS_PRESET_KEY, presets)
    return true
end

function SUIPresets.exists(name)
    if type(name) ~= "string" or name == "" then return false end
    return SUIPresets.getAll()[name] ~= nil
end

function SUIPresets.listNames()
    local names = {}
    for name in pairs(SUIPresets.getAll()) do names[#names + 1] = name end
    table.sort(names, function(a, b) return a:lower() < b:lower() end)
    return names
end

function SUIPresets.export(name)
    local dir = _getExportDir()
    if not dir then return nil, _("No export directory") end
    local preset = SUIPresets.getAll()[name]
    if not preset then return nil, _("Preset not found") end

    local filename = name:gsub("[^%w_.-]", "_") .. "_sui_hs.lua"
    local filepath = dir .. "/" .. filename

    local ok, LuaSettings = pcall(require, "luasettings")
    if not ok or not LuaSettings then return nil, _("LuaSettings module unavailable") end

    local f = LuaSettings:open(filepath)
    f:saveSetting("type", "simpleui_homescreen_preset")
    f:saveSetting("name", name)
    f:saveSetting("data", preset)
    f:flush()
    return filepath
end

function SUIPresets.import(filepath)
    local ok, LuaSettings = pcall(require, "luasettings")
    if not ok or not LuaSettings then return nil, _("LuaSettings module unavailable") end

    local f = LuaSettings:open(filepath)
    local typ = f:readSetting("type")
    if typ ~= "simpleui_homescreen_preset" then
        return nil, _("Invalid preset file")
    end
    local name = f:readSetting("name") or "Imported Preset"
    local data = f:readSetting("data")
    if type(data) ~= "table" then return nil, _("Invalid data") end

    local presets = SUIPresets.getAll()
    local final_name = name
    local i = 1
    while presets[final_name] do
        final_name = name .. " (" .. i .. ")"
        i = i + 1
    end
    presets[final_name] = data
    SUISettings:set(HS_PRESET_KEY, presets)
    return final_name
end

function SUIPresets.getBuiltinPresets()
    return BUILTIN_PRESETS
end

-- ============================================================================
-- § 2  ICON PRESETS
-- ============================================================================

local ICON_PRESET_KEY    = "simpleui_icon_presets"
local SYSICON_PREFIX     = "simpleui_sysicon_"
local ACTION_PREFIX      = "simpleui_action_"
local ACTION_ICON_SUFFIX = "_icon"
local CQA_PREFIX         = "simpleui_qa_"
local CQA_LIST_KEY       = "simpleui_qa_list"

local function _hasPrefix(key, pfx)
    return key:sub(1, #pfx) == pfx
end

-- System icon overrides and default-action icon overrides (labels excluded).
local function _isScalarIconKey(key)
    if type(key) ~= "string" then return false end
    return _hasPrefix(key, SYSICON_PREFIX)
        or (_hasPrefix(key, ACTION_PREFIX) and key:sub(-#ACTION_ICON_SUFFIX) == ACTION_ICON_SUFFIX)
end

local SUIIconPresets = {}

function SUIIconPresets.getAll()
    local v = SUISettings:get(ICON_PRESET_KEY)
    return type(v) == "table" and v or {}
end

--- Saves the current state of all icons as a preset with the given name.
function SUIIconPresets.save(name)
    if type(name) ~= "string" or name == "" then
        logger.warn("simpleui/icon_presets: save() invalid name")
        return false
    end
    local snapshot = { _scalar = {}, _cqa = {} }

    -- Scalar keys: sysicon overrides + default action icon overrides.
    for k, v in SUISettings:iterateKeys() do
        if _isScalarIconKey(k) then snapshot._scalar[k] = v end
    end

    -- .icon field of each CQA (without touching other fields).
    local cqa_list = SUISettings:get(CQA_LIST_KEY) or {}
    for _i, qa_id in ipairs(cqa_list) do
        local cfg = SUISettings:get(CQA_PREFIX .. qa_id)
        if type(cfg) == "table" and cfg.icon ~= nil then
            snapshot._cqa[qa_id] = cfg.icon
        end
    end

    local presets = SUIIconPresets.getAll()
    presets[name] = snapshot
    SUISettings:set(ICON_PRESET_KEY, presets)
    logger.dbg("simpleui/icon_presets: saved '", name, "'")
    return true
end

--- Applies an icon preset.
--- QA: sui_quickactions module (to invalidate the cache after changing CQAs).
function SUIIconPresets.apply(name, QA)
    if type(name) ~= "string" or name == "" then return false end
    local snapshot = SUIIconPresets.getAll()[name]
    if type(snapshot) ~= "table" then
        logger.warn("simpleui/icon_presets: apply() — '", name, "' not found")
        return false
    end

    -- 1. Clear all current scalar icon keys.
    local to_delete = {}
    for k in SUISettings:iterateKeys() do
        if _isScalarIconKey(k) then to_delete[#to_delete + 1] = k end
    end
    for _i, k in ipairs(to_delete) do SUISettings:del(k) end

    -- 2. Restore scalar keys.
    local scalars = type(snapshot._scalar) == "table" and snapshot._scalar or {}
    for k, v in pairs(scalars) do
        if _isScalarIconKey(k) and type(v) == "string" then SUISettings:set(k, v) end
    end

    -- 3. Apply .icon to each existing CQA; CQAs missing from snapshot → reset.
    local cqa_list = SUISettings:get(CQA_LIST_KEY) or {}
    local cqa_icons = type(snapshot._cqa) == "table" and snapshot._cqa or {}
    for _i, qa_id in ipairs(cqa_list) do
        local cfg = SUISettings:get(CQA_PREFIX .. qa_id)
        if type(cfg) == "table" then
            local icon = cqa_icons[qa_id]
            cfg.icon = type(icon) == "string" and icon or nil  -- nil = reset to default
            SUISettings:set(CQA_PREFIX .. qa_id, cfg)
        end
    end

    -- 4. Invalidate QA cache.
    if QA and QA.invalidateCustomQACache then QA.invalidateCustomQACache() end

    logger.dbg("simpleui/icon_presets: applied '", name, "'")
    return true
end

function SUIIconPresets.delete(name)
    if type(name) ~= "string" or name == "" then return end
    local presets = SUIIconPresets.getAll()
    if presets[name] then
        presets[name] = nil
        SUISettings:set(ICON_PRESET_KEY, presets)
        logger.dbg("simpleui/icon_presets: deleted '", name, "'")
    end
end

function SUIIconPresets.rename(old_name, new_name)
    if type(old_name) ~= "string" or old_name == "" then return false end
    if type(new_name) ~= "string" or new_name == "" then return false end
    if old_name == new_name then return true end
    local presets = SUIIconPresets.getAll()
    if not presets[old_name] then return false end
    presets[new_name] = presets[old_name]
    presets[old_name] = nil
    SUISettings:set(ICON_PRESET_KEY, presets)
    return true
end

function SUIIconPresets.exists(name)
    if type(name) ~= "string" or name == "" then return false end
    return SUIIconPresets.getAll()[name] ~= nil
end

function SUIIconPresets.listNames()
    local names = {}
    for n in pairs(SUIIconPresets.getAll()) do names[#names + 1] = n end
    table.sort(names, function(a, b) return a:lower() < b:lower() end)
    return names
end

function SUIIconPresets.export(name)
    local dir = _getExportDir()
    if not dir then return nil, _("No export directory") end
    local preset = SUIIconPresets.getAll()[name]
    if not preset then return nil, _("Preset not found") end

    local filename = name:gsub("[^%w_.-]", "_") .. "_sui_icn.lua"
    local filepath = dir .. "/" .. filename

    local ok, LuaSettings = pcall(require, "luasettings")
    if not ok or not LuaSettings then return nil, _("LuaSettings module unavailable") end

    local f = LuaSettings:open(filepath)
    f:saveSetting("type", "simpleui_icon_preset")
    f:saveSetting("name", name)
    f:saveSetting("data", preset)
    f:flush()
    return filepath
end

function SUIIconPresets.import(filepath)
    local ok, LuaSettings = pcall(require, "luasettings")
    if not ok or not LuaSettings then return nil, _("LuaSettings module unavailable") end

    local f = LuaSettings:open(filepath)
    local typ = f:readSetting("type")
    if typ ~= "simpleui_icon_preset" then
        return nil, _("Invalid preset file")
    end
    local name = f:readSetting("name") or "Imported Icon Preset"
    local data = f:readSetting("data")
    if type(data) ~= "table" then return nil, _("Invalid data") end

    local presets = SUIIconPresets.getAll()
    local final_name = name
    local i = 1
    while presets[final_name] do
        final_name = name .. " (" .. i .. ")"
        i = i + 1
    end
    presets[final_name] = data
    SUISettings:set(ICON_PRESET_KEY, presets)
    return final_name
end

SUIPresets.getExportDir = _getExportDir
SUIPresets.getImportDir = _getImportDir
SUIPresets.listImportFiles = function() return _listImportFiles("_sui_hs.lua") end

-- ============================================================================
-- § 1b  HOMESCREEN PRESETS — rows of the Presets page
-- ============================================================================

local HS_ACTIVE_KEY = "simpleui_hs_active_preset"

-- "Select Preset": a page with the built-in presets and the user's.
-- `on_apply()` runs once the settings of the chosen preset are in place.
local function selectItem(on_apply)
    local UI    = require("infra/sui_core")
    local title = _("Select Preset")

    -- Applying blocks for a moment, so it runs under a notice.
    local function applyPreset(id, apply, repaint)
        return UI.applyPresetWithNotice(function()
            if not apply(id) then return false end
            SUISettings:set(HS_ACTIVE_KEY, id)
            -- The preset may bring another wallpaper.
            require("features/sui_wallpaper").freeCache()
            return true
        end, on_apply, repaint)
    end

    local function presetRows(ctx)
        return SUIPresets.buildListRows{
            inner_w    = ctx.inner_w,
            user       = true,
            is_checked = function(id) return SUISettings:get(HS_ACTIVE_KEY) == id end,
            on_builtin = function(bp)
                applyPreset(bp.id, function(id) SUIPresets.applyBuiltin(id); return true end, ctx.repaint)
            end,
            on_user    = function(name)
                if not applyPreset(name, SUIPresets.apply, ctx.repaint) then
                    UI.Notify.toast(string.format(_("Preset \"%s\" not found."), name), 2)
                end
            end,
        }
    end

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
                        items_func = function() return { { text = title, sui_build = presetRows } } end,
                    })
                end,
            }
        end,
    }
end

-- Rows of the Presets page of the settings window.
--   on_apply  function()   runs after a preset is applied
--   on_save   function()   runs after a save, update, rename, delete or import
function SUIPresets.makeMenuItems(opts)
    return require("features/sui_preset_menu").makeItems{
        store          = SUIPresets,
        active_key     = HS_ACTIVE_KEY,
        select_item    = selectItem(opts.on_apply),
        save_title     = _("Save preset"),
        overwrite_text = function(name)
            return string.format(_("Overwrite preset \"%s\" with the current homescreen settings?"), name)
        end,
        reserved       = isBuiltinName,
        on_change      = opts.on_save,
    }
end

SUIIconPresets.getExportDir = _getExportDir
SUIIconPresets.getImportDir = _getImportDir
SUIIconPresets.listImportFiles = function() return _listImportFiles("_sui_icn.lua") end

-- ============================================================================
-- Exports
-- ============================================================================

return {
    -- Homescreen presets (compatibility with existing code that does
    -- local P = require("features/sui_presets") and calls P.save / P.apply / etc.)
    save      = SUIPresets.save,
    apply     = SUIPresets.apply,
    delete    = SUIPresets.delete,
    listNames = SUIPresets.listNames,
    exists    = SUIPresets.exists,
    rename    = SUIPresets.rename,
    getAll    = SUIPresets.getAll,
    export    = SUIPresets.export,
    import    = SUIPresets.import,
    getExportDir    = _getExportDir,
    getImportDir    = _getImportDir,
    listImportFiles = SUIPresets.listImportFiles,
    getBuiltinPresets = SUIPresets.getBuiltinPresets,
        applyBuiltin = SUIPresets.applyBuiltin,

    -- Rows of the Presets page of the settings window
    makeMenuItems = SUIPresets.makeMenuItems,
    buildListRows = SUIPresets.buildListRows,
    icons = SUIIconPresets,
}
