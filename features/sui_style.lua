-- sui_style.lua — SimpleUI's shared style module.
--
-- Two independent responsibilities live in this file:
--
-- 1. Design tokens (COLOR, FS_*, FACE_*, ICON, BORDER_SZ, BADGE_*) — the
--    single source of truth every SimpleUI module draws its look from.
--    Change a value here, not at the call site.
--
-- 2. System icon overrides — lets the user replace individual KOReader/
--    SimpleUI icons (titlebar buttons, touch-menu tabs, pagination chevrons,
--    navpager arrows, the collections back button, folder-cover placeholder)
--    with their own SVG/PNG/Nerd-Font glyph. Overrides are stored in
--    SUISettings under "simpleui_sysicon_<slot_id>"; nil means "use default".
--
-- Icon override mechanics
-- ───────────────────────
-- Tab-bar icons: a step registered in the shared menu hooks
-- (infra/sui_menu_hooks.lua) replaces tab icons with the user's choices every
-- time a FileManagerMenu or ReaderMenu table is built or opened, before
-- TouchMenu is created. Matching uses `tab.id` (stamped by KOReader's
-- MenuSorter onto every tab entry) — NOT `tab.key`, which native tabs never
-- have. The step is registered by installTabIconPatch().
--
-- Titlebar / search / back icons: sui_titlebar.lua calls
-- SUIStyle.getIcon(slot_id) when assigning image.file to each button, and
-- calls SUIStyle.applyIconToBtn() after building it so the override can be
-- swapped in without duplicating button-construction logic.
--
-- Public API
-- ──────────
--   Design tokens: SUIStyle.COLOR / .FS_* / .FACE_* / .ICON / .icon(name)
--
--   SUIStyle.SLOTS                        — ordered list of slot descriptors
--   SUIStyle.getIcon(id) / .setIcon(id, path) — read/write one override
--   SUIStyle.resetAll() / .performResetAllSystemIcons(plugin) — clear overrides
--   SUIStyle.applyTabIcons(fm_or_ui_or_table)  — push overrides into a live
--                                                 FM/Reader tab_item_table
--   SUIStyle.installTabIconPatch()         — persistent FM/Reader menu step
--   SUIStyle.refreshLiveTabBars()          — reapply + repaint any open
--                                             FM/Reader tab bar right now
--   SUIStyle.makeMenuItems(plugin)         — sub_item_table for the settings menu
--   SUIStyle.sui_build_system_icons(...)   — native RowPage renderer for the same menu
--   SUIStyle.applyIconToBtn(id, btn)       — overwrite a live button's icon
--   SUIStyle.restoreDefaultIcon(btn, ...)  — revert a live button to its default
--   SUIStyle.applyPaginationIcons(widget)  — apply pg_icons overrides to a
--                                             Menu/FileChooser's chevron buttons
--   SUIStyle.applyCollBackIcon(widget)     — apply coll_back override to a
--                                             collections widget's back button
--
--   Fonts: SUIStyle.applyUIFont() / .makeFontMenuItems()
--   Icon packs: SUIStyle.getPacksDir() / .listPacks() / .installZip(path) /
--               .applyPack(path)

local SUISettings     = require("infra/sui_store")
local MenuHooks       = require("infra/sui_menu_hooks")
local SUIFonts        = require("infra/sui_fonts")
local logger          = require("logger")
local Text            = require("infra/sui_text")
local _               = require("infra/sui_i18n").translate
local Blitbuffer      = require("ffi/blitbuffer")
local Accent          = require("infra/sui_accent")
local Device          = require("device")
local RenderText       = require("ui/rendertext")
local ffiutil          = require("ffi/util")
local Screen          = Device.screen
local BD              = require("ui/bidi")

-- ---------------------------------------------------------------------------
-- Slot catalogue
-- ---------------------------------------------------------------------------
-- Each slot describes one configurable icon position.
--   id          key suffix for SUISettings ("simpleui_sysicon_<id>")
--   label       display name shown in the picker menu
--   group       "sui_titlebar" | "bm_icons"
--   default_ko  KOReader built-in name (used only as documentation / preview)
--   default_icon  optional icon reference (e.g. "nerd:EA48") used while no override is stored
--   default_icon_rtl  optional counterpart of default_icon for mirrored (RTL) layouts
-- ---------------------------------------------------------------------------

local M = {}

M.SLOTS = {
    -- ── SimpleUI titlebar buttons ────────────────────────────────────────
    {
        id        = "sui_menu",
        label     = function() return _("Menu Button") end,
        group     = "sui_titlebar",
        default_ko = "appbar.menu",
        default_icon = "nerd:E8D7",
    },
    {
        id        = "sui_search",
        label     = function() return _("Search Button") end,
        group     = "sui_titlebar",
        default_ko = "appbar.search",
        default_icon = "nerd:EA48",
    },
    {
        id        = "sui_back",
        label     = function() return _("Back Button") end,
        group     = "sui_titlebar",
        default_ko = "chevron.left",
        default_icon = "nerd:E840",
        default_icon_rtl = "nerd:E841",
    },
    -- ── Browse Meta titlebar icons ───────────────────────────────────────
    -- The four icons of the Browse button in the FM titlebar (normal/author/
    -- series/tags mode); the browse mode dialog shows the same ones.
    {
        id        = "sui_browse_normal",
        label     = function() return _("Browse Button (default)") end,
        group     = "sui_browse_icons",
        default_icon = "nerd:E955",
    },
    {
        id        = "sui_browse_author",
        label     = function() return _("Browse Button (author)") end,
        group     = "sui_browse_icons",
        default_icon = "nerd:E712",
    },
    {
        id        = "sui_browse_series",
        label     = function() return _("Browse Button (series)") end,
        group     = "sui_browse_icons",
        default_icon = "nerd:E7BA",
    },
    {
        id        = "sui_browse_tags",
        label     = function() return _("Browse Button (tags)") end,
        group     = "sui_browse_icons",
        default_icon = "nerd:EBF8",
    },
    -- ── Native pagination bar chevrons ───────────────────────────────────
    -- Override the four chevron Buttons in KOReader's native pagination row
    -- (page_info_{left,right,first,last}_chev).  Applied after every
    -- Menu:init / FileChooser:init via M.applyPaginationIcons().
    {
        id        = "sui_pager_prev",
        label     = function() return _("Pagination: Previous Page") end,
        group     = "sui_pager_icons",
        default_ko = "chevron.left",
        default_icon = "nerd:E840",
        default_icon_rtl = "nerd:E841",
    },
    {
        id        = "sui_pager_next",
        label     = function() return _("Pagination: Next Page") end,
        group     = "sui_pager_icons",
        default_ko = "chevron.right",
        default_icon = "nerd:E841",
        default_icon_rtl = "nerd:E840",
    },
    {
        id        = "sui_pager_first",
        label     = function() return _("Pagination: First Page") end,
        group     = "sui_pager_icons",
        default_ko = "chevron.first",
        default_icon = "nerd:F100",
        default_icon_rtl = "nerd:F101",
    },
    {
        id        = "sui_pager_last",
        label     = function() return _("Pagination: Last Page") end,
        group     = "sui_pager_icons",
        default_ko = "chevron.last",
        default_icon = "nerd:F101",
        default_icon_rtl = "nerd:F100",
    },
    -- ── Navpager arrows (bottom bar) ─────────────────────────────────────
    {
        id        = "sui_navpager_prev",
        label     = function() return _("Navpager: Previous") end,
        group     = "sui_navpager_icons",
        default_ko = "chevron.left",
        default_icon = "nerd:E840",
        default_icon_rtl = "nerd:E841",
    },
    {
        id        = "sui_navpager_next",
        label     = function() return _("Navpager: Next") end,
        group     = "sui_navpager_icons",
        default_ko = "chevron.right",
        default_icon = "nerd:E841",
        default_icon_rtl = "nerd:E840",
    },
    -- ── Collections back button ──────────────────────────────────────────
    -- Overrides the page_return_arrow ("appbar.back") in Collections /
    -- coll_list widgets.  Applied after Menu:init via M.applyCollBackIcon().
    {
        id        = "sui_coll_back",
        label     = function() return _("Collections: Back Button") end,
        group     = "sui_coll_icons",
        default_ko = "appbar.back",
        default_icon = "nerd:E840",
        default_icon_rtl = "nerd:E841",
    },
    -- ── Quick Settings panel ─────────────────────────────────────────────
    -- Icon of the Exit Book button of the reader's Book layout. Read each
    -- time the panel is built through M.resolveIcon().
    {
        id        = "sui_qs_exit",
        label     = function() return _("Exit Book Button") end,
        group     = "sui_qs_icons",
        default_ko = "exit",
        default_icon = "nerd:F08B",
    },
    -- ── Quick Actions Defaults ───────────────────────────────────────────
    {
        id        = "sui_qa_folder",
        label     = function() return _("Default: Folder") end,
        group     = "sui_qa_defaults",
        default_ko = "icons/custom.svg",
        default_icon = "nerd:E955",  -- folder (outline), same as SUIStyle.ICON.folder
    },
    {
        id        = "sui_qa_plugin",
        label     = function() return _("Default: Plugin") end,
        group     = "sui_qa_defaults",
        default_ko = "icons/plugin.svg",
        default_icon = "nerd:EB30",  -- puzzle piece, same as SUIStyle.ICON.plugin
    },
    {
        id        = "sui_qa_system",
        label     = function() return _("Default: System") end,
        group     = "sui_qa_defaults",
        default_ko = "appbar.settings",
        default_icon = "nerd:F013",  -- cog
    },
    {
        id        = "sui_qa_group",
        label     = function() return _("Default: Group") end,
        group     = "sui_qa_defaults",
        default_ko = "icons/group.svg",
        default_icon = "nerd:E73A",  -- 3x3 grid, same as SUIStyle.ICON.group
    },
    -- ── Touch menu tab bar ───────────────────────────────────────────────
    -- Overrides the icons shown on the native KOReader touch-menu tabs
    -- (FileManager + Reader), plus the SimpleUI-injected Quick Settings tab.
    -- `tab_id` matches the `.id` field KOReader's MenuSorter stamps onto
    -- each tab entry (menu_items key), NOT `tab.key` (that field doesn't
    -- exist on native tabs). Applied live by M.applyTabIcons().
    {
        id         = "sui_tab_main",
        label      = function() return _("Tab: Menu") end,
        group      = "sui_tabbar_icons",
        tab_id     = "main",
        default_ko = "appbar.menu",
    },
    {
        id         = "sui_tab_setting",
        label      = function() return _("Tab: Settings") end,
        group      = "sui_tabbar_icons",
        tab_id     = "setting",
        default_ko = "appbar.settings",
    },
    {
        id         = "sui_tab_tools",
        label      = function() return _("Tab: Tools") end,
        group      = "sui_tabbar_icons",
        tab_id     = "tools",
        default_ko = "appbar.tools",
    },
    {
        id         = "sui_tab_search",
        label      = function() return _("Tab: Search") end,
        group      = "sui_tabbar_icons",
        tab_id     = "search",
        default_ko = "appbar.search",
    },
    {
        id         = "sui_tab_fm_settings",
        label      = function() return _("Tab: File Browser Settings") end,
        group      = "sui_tabbar_icons",
        tab_id     = "filemanager_settings",
        default_ko = "appbar.filebrowser",
    },
    {
        id         = "sui_tab_navigation",
        label      = function() return _("Tab: Reader Navigation") end,
        group      = "sui_tabbar_icons",
        tab_id     = "navi",
        default_ko = "appbar.navigation",
    },
    {
        id         = "sui_tab_typeset",
        label      = function() return _("Tab: Reader Typeset") end,
        group      = "sui_tabbar_icons",
        tab_id     = "typeset",
        default_ko = "appbar.typeset",
    },
    {
        id         = "sui_tab_filebrowser",
        label      = function() return _("Tab: Back to File Browser") end,
        group      = "sui_tabbar_icons",
        tab_id     = "filemanager",
        default_ko = "appbar.filebrowser",
    },
    {
        id         = "sui_tab_qs_panel",
        label      = function() return _("Tab: SimpleUI Quick Settings") end,
        group      = "sui_tabbar_icons",
        tab_id     = "_sui_qs_panel",
        default_ko = "simpleui_settings",
    },
}

-- Quick lookup by id.
local _SLOT_BY_ID = {}
for _, s in ipairs(M.SLOTS) do _SLOT_BY_ID[s.id] = s end

-- ---------------------------------------------------------------------------
-- Settings helpers
-- ---------------------------------------------------------------------------

local function _key(id) return "simpleui_sysicon_" .. id end

--- Returns the stored icon path for `id`, or nil if using the default.
function M.getIcon(id)
    local v = SUISettings:get(_key(id))
    return (type(v) == "string" and v ~= "") and v or nil
end

--- Saves `path` as the icon for `id`.  Pass nil to reset to default.
function M.setIcon(id, path)
    if type(path) == "string" and path ~= "" then
        SUISettings:set(_key(id), path)
    else
        SUISettings:del(_key(id))
    end
end

-- ---------------------------------------------------------------------------
-- Icon colours in night mode
-- ---------------------------------------------------------------------------
-- When enabled, coloured icons keep their original colours in night mode
-- instead of being inverted with the rest of the frame (see
-- sui_style_patches.patchIconNightColors). Monochrome icons are unaffected.

local _ICON_NIGHT_COLORS_KEY = "simpleui_style_icons_night_colors"

M.keepIconColorsInNight = SUISettings.memoize(function()
    return SUISettings:isTrue(_ICON_NIGHT_COLORS_KEY)
end)

function M.setKeepIconColorsInNight(on)
    SUISettings:set(_ICON_NIGHT_COLORS_KEY, on and true or false)
end

-- ---------------------------------------------------------------------------
-- Cover shadow
-- ---------------------------------------------------------------------------
-- Book covers can cast a drop shadow down and to the right, switched on
-- separately for each surface (scope). The shadow lives inside the cover's
-- own slot: the cover is drawn coverShadowOffset() px smaller on each axis,
-- so layouts keep their size. The shadow is on until a surface is switched off.

M.SHADOW_LIBRARY      = "library"        -- the Library mosaic view
M.SHADOW_LIBRARY_LIST = "library_list"   -- the Library list view
M.SHADOW_MODULES      = "modules"        -- the Home Screen modules

local _COVER_SHADOW_KEY_PREFIX = "simpleui_style_cover_shadow_"
local _COVER_SHADOW_BASE       = math.max(2, Screen:scaleBySize(7))

function M.coverShadowEnabled(scope)
    return SUISettings:nilOrTrue(_COVER_SHADOW_KEY_PREFIX .. scope)
end

function M.setCoverShadowEnabled(scope, on)
    SUISettings:set(_COVER_SHADOW_KEY_PREFIX .. scope, on and true or false)
end

-- Shadow depth in px for a cover of `scope` drawn at `scale` (1 when
-- omitted); 0 while the shadow is disabled for that scope.
function M.coverShadowOffset(scope, scale)
    if not M.coverShadowEnabled(scope) then return 0 end
    return math.max(2, math.floor(_COVER_SHADOW_BASE * (scale or 1)))
end

-- ---------------------------------------------------------------------------
-- Folder book stack style
-- ---------------------------------------------------------------------------
-- What is drawn behind folder and collection covers when the stack is shown:
-- "default" is a pile of cards peeking out below and to the right of the
-- cover, "classic" is a pair of vertical edge lines to its left. One setting
-- drives every surface that draws such covers.

M.FOLDER_STACK_DEFAULT = "default"
M.FOLDER_STACK_CLASSIC = "classic"

-- Setting key of the stack style, shared with the cover elements registry.
M.FOLDER_STACK_STYLE_KEY = "simpleui_style_folder_stack_style"
local _FOLDER_STACK_STYLE_KEY = M.FOLDER_STACK_STYLE_KEY

function M.getFolderStackStyle()
    if SUISettings:readSetting(_FOLDER_STACK_STYLE_KEY) == M.FOLDER_STACK_CLASSIC then
        return M.FOLDER_STACK_CLASSIC
    end
    return M.FOLDER_STACK_DEFAULT
end

function M.setFolderStackStyle(style)
    SUISettings:saveSetting(_FOLDER_STACK_STYLE_KEY, style)
end

-- ---------------------------------------------------------------------------
-- Icon path guard
-- ---------------------------------------------------------------------------
-- SUPPORTED_ICON_EXTS: formats that imagewidget.lua can actually load.
-- SVG requires librsvg (available on most KOReader builds).
-- PNG is always safe (liblodepng is always present).
-- JPG/JPEG are supported but not recommended for icons (no transparency).
-- Exported (not local) so callers that need to *offer* the same set of
-- formats — e.g. engines/sui_asset_browser.lua's file filter in the
-- "Browse…" button of QA.showIconPicker — stay in sync with what this
-- validator actually accepts, instead of duplicating the literal set.
M.SUPPORTED_ICON_EXTS = { png = true, svg = true, jpg = true, jpeg = true }

--- Validates `path` as a loadable icon file.
--- Returns `path` when valid, `fallback` otherwise.
--- Also clears the stored setting for `slot_id` (when given) so a bad path
--- is not retried on the next startup.
---
--- @param path      string|any   candidate icon path
--- @param fallback  string|nil   path to return when `path` is invalid (nil = no icon)
--- @param slot_id   string|nil   SUISettings key suffix; when given, a bad path
---                               is deleted from settings so it is not retried.
--- @return string|nil
function M.safeIconPath(path, fallback, slot_id)
    -- Type check — nil/non-string means "no override", not an error.
    if type(path) ~= "string" or path == "" then
        return fallback
    end

    local Config = require("infra/sui_config")
    if Config.isNerdIcon(path) then
        return path
    end

    -- Extension check — fast, no I/O.
    local ext = path:match("%.([^.]+)$")
    if not ext or not M.SUPPORTED_ICON_EXTS[ext:lower()] then
        logger.warn("simpleui/style: unsupported icon format '" .. tostring(ext)
                    .. "' in path: " .. path)
        if slot_id then M.setIcon(slot_id, nil) end
        return fallback
    end

    -- Existence check — requires lfs; skip gracefully when unavailable.
    -- Note: _reqLFS() is defined later in this file (Lua forward-reference
    -- limitation), so we inline the pcall here instead of calling it.
    local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if lfs_ok and lfs then
        if lfs.attributes(path, "mode") ~= "file" then
            logger.warn("simpleui/style: icon file not found: " .. path)
            if slot_id then M.setIcon(slot_id, nil) end
            return fallback
        end
    else
        -- lfs unavailable: trust the extension check, warn once.
        logger.warn("simpleui/style: lfs unavailable, skipping existence check for: " .. path)
    end

    return path
end

--- Default symbol glyph of `slot` for the current layout direction: its
--- `default_icon_rtl` in a mirrored layout when it has one, else `default_icon`.
--- nil when the slot has no default glyph.
local function _defaultIcon(slot)
    if not slot then return nil end
    if slot.default_icon_rtl and BD.mirroredUILayout() then
        return slot.default_icon_rtl
    end
    return slot.default_icon
end

--- Renderable icon reference for `id`: the stored override when it is valid,
--- else the slot's default glyph. nil when the slot has no default glyph
--- and no valid override. An invalid override is dropped from the settings.
function M.resolveIcon(id)
    return M.safeIconPath(M.getIcon(id), _defaultIcon(_SLOT_BY_ID[id]), id)
end

--- Clears every system icon override.
function M.resetAll()
    for _, s in ipairs(M.SLOTS) do
        if s.group ~= "sui_qa_defaults" then
            SUISettings:del(_key(s.id))
        end
    end
end

--- Clears every system icon override and triggers all runtime updates.
function M.performResetAllSystemIcons(plugin)
    M.resetAll()
    
    local fm = package.loaded["apps/filemanager/filemanager"] and package.loaded["apps/filemanager/filemanager"].instance
    local ok_tb, TB = pcall(require, "screens/sui_titlebar")
    if ok_tb and TB then
        local UIManager = require("ui/uimanager")
        pcall(TB.reapplyAll, fm, UIManager._window_stack)
        if TB.refreshBrowseIcons and fm then TB.refreshBrowseIcons(fm) end
    end
    
    local UIManager = require("ui/uimanager")
    if fm and fm.file_chooser then pcall(M.applyPaginationIcons, fm.file_chooser) end
    if UIManager then
        for _, entry in ipairs(UIManager._window_stack or {}) do
            local w = entry.widget
            if w and w.page_info_left_chev then pcall(M.applyPaginationIcons, w) end
            if w and (w.name == "collections" or w.name == "coll_list") then pcall(M.applyCollBackIcon, w) end
        end
    end
    
    local ok_qa, QA2 = pcall(require, "features/sui_quickactions")
    if ok_qa and QA2 and QA2.invalidateCustomQACache then QA2.invalidateCustomQACache() end
    local ok_fc, FC = pcall(require, "features/library/sui_foldercovers")
    if ok_fc and FC and FC.invalidateCache then FC.invalidateCache() end
    pcall(M.refreshLiveTabBars)
    
    if fm and fm.file_chooser then
        fm._navbar_suppress_path_change = true
        fm.file_chooser:refreshPath()
        fm._navbar_suppress_path_change = nil
    end
    if plugin then plugin:_rebuildAllNavbars() end
    local ScreenEngine = package.loaded["engines/sui_screen_engine"]
    if ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
end

-- ---------------------------------------------------------------------------
-- Apply helpers — called by sui_titlebar.lua
-- ---------------------------------------------------------------------------

-- Points a button's render-tree slot at a new widget and keeps every place
-- that can reference the old one in sync:
--   • horizontal_group[2] — what IconButton actually paints.
--   • label_container[1]  — what a plain Button{icon=…} actually paints
--                            (pagination chevrons use this, not IconButton).
--   • dimen                — recomputed from the button's own w/h (not the
--                            new widget's natural size), since widgetInvert
--                            (flash_ui highlight) and IconButton:update() /
--                            initGesListener() both read it.
-- Setting btn[w_key] alone is not enough: the render tree still points at
-- the old widget until these slots are patched too.
local function _syncButtonRenderSlot(btn, w_key, new_w)
    -- Button:hide() may already have run (Menu:init hides the chevrons before
    -- they are restyled). Button.hidden stays set, so later hide() calls are
    -- no-ops: carry the flag over or the new widget paints anyway.
    local old_w = btn[w_key]
    if old_w and old_w.hide ~= nil and new_w.hide == nil then
        new_w.hide = old_w.hide
    end
    btn[w_key] = new_w

    local hg = btn.horizontal_group
    if hg and hg[2] and type(hg[2]) == "table"
            and hg[2].paintTo and hg[2] ~= new_w then
        hg[2] = new_w
    end

    local lc = btn.label_container
    if lc and lc[1] and type(lc[1]) == "table"
            and lc[1].paintTo and lc[1] ~= new_w then
        lc[1] = new_w
    end

    local w_width  = btn.width  or new_w.width  or 0
    local w_height = btn.height or new_w.height or 0
    -- TextWidget only computes its size lazily inside paintTo — force it now.
    pcall(new_w.getSize, new_w)
    local Geom = require("ui/geometry")
    new_w.dimen = Geom:new{ x = 0, y = 0, w = w_width, h = w_height }

    if btn.dimen then
        btn.dimen.w = w_width  + (btn.padding_left  or 0) + (btn.padding_right  or 0)
        btn.dimen.h = w_height + (btn.padding_top   or 0) + (btn.padding_bottom or 0)
    end
end

-- Makes `widget` paint in a w x h slot whatever its own size: centered, so an
-- icon larger than its slot grows evenly on every side. When `edge()` returns
-- "left" or "right" for a symbol glyph, its ink is drawn flush against that
-- side of the slot instead, whatever the glyph's side bearings. `edge` follows
-- the layout direction, like LeftContainer/RightContainer.
local function _placeInSlot(widget, w, h, edge)
    local paint = widget.paintTo
    widget.paintTo = function(self, bb, x, y)
        -- Button:hide() only sets .hide, which ImageWidget honours but a
        -- symbol glyph's TextWidget does not.
        if self.hide then return end
        local sz = self:getSize()
        local dx = math.floor((w - sz.w) / 2)
        local side = edge and edge()
        local ink  = side and M.glyphInk(self.face, self.text)
        if ink then
            local to_left = (side == "left") ~= (BD.mirroredUILayout() == true)
            dx = to_left and -ink.left or w - ink.left - ink.width
        end
        paint(self, bb, x + dx, y + math.floor((h - sz.h) / 2))
    end
end

--- Replaces image.file on a live button widget with the icon in effect for
--- `id` (stored override or slot default).  Does nothing when neither is set
--- or the button has no image.  Returns true when an icon was applied.
--- `btn.sui_icon_scale` (default 1) sizes the icon relative to the button for
--- symbol glyphs and image icons alike. The icon stays centered in its slot,
--- except a symbol glyph with `btn.sui_icon_edge` ("left" | "right") set: its
--- ink is drawn flush against that side of the slot. The field is read at
--- paint time, so it may be set or changed after the icon is applied.
function M.applyIconToBtn(id, btn)
    if not btn then return false end
    local path = M.resolveIcon(id)
    if not path then return false end

    local Config = require("infra/sui_config")
    local is_nerd = Config.isNerdIcon(path)

    local function applyToWidget(w_key)
        local w = btn[w_key]
        if not w then return end

        local w_width  = btn.width  or w.width
        local w_height = btn.height or w.height
        local scale    = btn.sui_icon_scale or 1
        local box      = math.floor(math.min(w_width, w_height) * scale)

        if is_nerd then
            local nerd_char = Config.nerdIconChar(path)
            local TextWidget = require("ui/widget/textwidget")

            pcall(w.free, w)

            local new_w = TextWidget:new{
                text    = nerd_char,
                face    = M.glyphFace(box),
                fgcolor = btn.icon_color or require("ffi/blitbuffer").COLOR_BLACK,
                padding = 0,
            }
            new_w.width  = w_width
            new_w.height = w_height
            new_w.is_sui_wrapper = true
            _placeInSlot(new_w, w_width, w_height, function() return btn.sui_icon_edge end)

            _syncButtonRenderSlot(btn, w_key, new_w)

            local bb_mod = package.loaded["screens/sui_bottombar"]
            if bb_mod and bb_mod.patchDimmedIcon then
                bb_mod.patchDimmedIcon(btn)
            end
        else
            if w.is_sui_wrapper or scale ~= 1 then
                pcall(w.free, w)
                local IconWidget = require("ui/widget/iconwidget")
                local new_w = IconWidget:new{
                    file   = path,
                    width  = box,
                    height = box,
                }
                if scale ~= 1 then
                    new_w.is_sui_wrapper = true
                    _placeInSlot(new_w, w_width, w_height)
                end
                _syncButtonRenderSlot(btn, w_key, new_w)

                local bb_mod = package.loaded["screens/sui_bottombar"]
                if bb_mod and bb_mod.patchDimmedIcon then
                    bb_mod.patchDimmedIcon(btn)
                end
            else
                -- Mutate the existing widget in-place: object identity at
                -- horizontal_group[2] is preserved, no slot sync needed.
                w.icon = nil
                w.file = path
                pcall(w.free, w)
                pcall(w.init, w)
            end
        end
    end

    if btn.image then
        applyToWidget("image")
        return true
    elseif btn.label_widget then
        applyToWidget("label_widget")
        return true
    end

    return false
end

-- ---------------------------------------------------------------------------
-- Native Button icon replacement helper
-- ---------------------------------------------------------------------------
-- KOReader has two icon-button widget types with different internal structures:
--
--   • IconButton  → self.image is an IconWidget created in IconButton:init().
--                   We can swap the icon by setting .icon=nil / .file=path on
--                   that ImageWidget and calling :free() + :init().
--
--   • Button{icon=…} → self.label_widget is an IconWidget created inside
--                   Button:init() when self.text is nil.  There is NO self.image
--                   on a plain Button.  The label_widget must be patched the
--                   same way (nil the .icon, set .file) so IconWidget:init()
--                   skips the symbol-lookup branch and loads the file directly.
--                   Setting btn.icon to a file path and re-calling btn:init()
--                   does NOT work: Button:init() creates a fresh IconWidget with
--                   icon=<path> and IconWidget:init() treats that value as a
--                   symbolic name, fails the directory scan, and falls back to
--                   ICON_NOT_FOUND (the warning triangle).
--
-- Strategy:
--   1. If btn.image exists  → it's an IconButton  → patch btn.image directly.
--   2. If btn.label_widget exists → it's a Button → patch btn.label_widget.
--   Both cases: set .icon = nil, .file = path, then :free() + :init().
-- ---------------------------------------------------------------------------

-- Restores a native button's image widget to a default icon/file, intelligently
-- tearing down any SUI wrapper (like Nerd Fonts) that might be in its place.
function M.restoreDefaultIcon(btn, default_icon, default_file)
    if not btn then return end

    local function applyToWidget(w_key)
        local w = btn[w_key]
        if not w then return end
        if w.is_sui_wrapper then
            pcall(w.free, w)
            local IconWidget = require("ui/widget/iconwidget")
            local new_w = IconWidget:new{
                icon   = default_icon,
                file   = default_file,
                width  = btn.width,
                height = btn.height,
            }
            _syncButtonRenderSlot(btn, w_key, new_w)
        else
            -- Mutate in-place: object identity at horizontal_group[2] is
            -- preserved so no slot sync is needed.
            w.icon = default_icon
            if default_icon and default_icon ~= "" then
                w.file = nil
            else
                w.file = default_file
            end
            pcall(w.free, w)
            pcall(w.init, w)
        end
    end

    if btn.image then applyToWidget("image")
    elseif btn.label_widget then applyToWidget("label_widget")
    end
end

-- ---------------------------------------------------------------------------
-- Pagination chevron icon application  (pg_icons group)
-- ---------------------------------------------------------------------------

-- Slot-id → button field name on the widget.
local _PG_CHEV_FIELDS = {
    sui_pager_prev  = "page_info_left_chev",
    sui_pager_next  = "page_info_right_chev",
    sui_pager_first = "page_info_first_chev",
    sui_pager_last  = "page_info_last_chev",
}

--- Applies stored pg_icons overrides to the pagination buttons of `widget`.
--- `widget` may be a FileChooser or any Menu instance (Collections, History…).
--- Returns true when at least one override was applied.
function M.applyPaginationIcons(widget)
    if not widget then return false end
    local applied = false
    for id, field in pairs(_PG_CHEV_FIELDS) do
        local btn = widget[field]
        if btn then
            applied = M.applyIconToBtn(id, btn) or applied
        end
    end
    return applied
end

-- ---------------------------------------------------------------------------
-- Collections back-button icon application  (coll_icons group)
-- ---------------------------------------------------------------------------

--- Applies the stored coll_back override to the page_return_arrow of `widget`.
--- `widget` should be a collections or coll_list Menu instance.
--- Returns true when an override was applied.
function M.applyCollBackIcon(widget)
    if not widget then return false end
    -- Title bar owns back navigation on sub pages; the native bottom-left
    -- return arrow is suppressed and must not be restyled back into view.
    local ok_tb, TB = pcall(require, "screens/sui_titlebar")
    if ok_tb and TB and TB.isEnabled and TB.isEnabled() then
        return false
    end
    local btn = widget.page_return_arrow
    if not btn then return false end
    return M.applyIconToBtn("sui_coll_back", btn)
end

-- ---------------------------------------------------------------------------
-- FM tab icon application
-- ---------------------------------------------------------------------------

-- Build a tab_id → slot_id map for fast lookup.
-- NOTE: KOReader's MenuSorter stamps `.id = order_id` onto every top-level
-- tab entry (see ui/menusorter.lua:sort()); native tabs never have a
-- `.key` field. The SimpleUI-injected Quick Settings tab is given an
-- explicit `.id = "_sui_qs_panel"` in sui_quicksettings_bar.lua so it can
-- be matched the same way.
local _TAB_ID_TO_SLOT = {}
for _, s in ipairs(M.SLOTS) do
    if s.tab_id then _TAB_ID_TO_SLOT[s.tab_id] = s.id end
end

-- ---------------------------------------------------------------------------
-- Tab-icon name registration
-- ---------------------------------------------------------------------------
-- Unlike every other icon slot in this file — which SimpleUI renders itself
-- via ImageWidget/IconWidget with `.file = path`, so any absolute/relative
-- path works — tab-bar icons are rendered by KOReader's OWN native widgets:
-- TouchMenu → TouchMenuBar → IconButton → IconWidget. IconButton
-- unconditionally does `IconWidget:new{ icon = self.icon }`, and
-- IconWidget:init() ALWAYS treats a non-file, non-image `.icon` as a bare
-- NAME to search for under ICONS_DIRS + {".svg",".png"} (see
-- ui/widget/iconwidget.lua) — it never accepts a literal file path.
-- Assigning a full custom path straight into `tab.icon` therefore always
-- resolves to icon-not-found.
--
-- The icon is therefore REGISTERED under a stable bare name through
-- infra/sui_icon_registry.lua, which copies the file to the user icons
-- directory and updates IconWidget's lookup so the change applies at once.
-- Only .svg/.png are supported here because those are the only two
-- extensions IconWidget's by-name search ever tries.
local _TAB_ICON_NAME_CACHE = {} -- slot_id -> { src = last-registered source path, name = registered name }

--- Registers `path` under a stable per-slot icon name so KOReader's native
--- tab-bar widgets (which only resolve `.icon` by name) can find it.
--- Returns the registered name, or nil if `path` can't be registered
--- (unsupported extension, nerd-font glyph ref, or I/O failure) — callers
--- should fall back to the slot's native default in that case.
function M.registerTabIconName(slot_id, path)
    if type(path) ~= "string" or path == "" then return nil end

    local ok_cfg, Config = pcall(require, "infra/sui_config")
    if ok_cfg and Config.isNerdIcon and Config.isNerdIcon(path) then
        -- Nerd-font glyph references aren't files; nothing to register.
        return nil
    end

    local ext = path:match("%.([^.]+)$")
    ext = ext and ext:lower()
    if ext ~= "svg" and ext ~= "png" then
        -- IconWidget's by-name search only ever tries .svg/.png — jpg/jpeg
        -- (allowed for every other icon slot) can never be found this way.
        logger.warn("simpleui/style: tab icons must be .svg or .png (got: "
                    .. tostring(ext) .. ") — falling back to default for " .. slot_id)
        return nil
    end

    local name = "simpleui_" .. slot_id
    local cached = _TAB_ICON_NAME_CACHE[slot_id]
    if cached and cached.src == path and cached.name == name then
        return name -- already registered for this exact source
    end

    -- Always (re)copy: the user may have picked a different source file for
    -- the same slot since the last time this ran.
    if not require("infra/sui_icon_registry").register(name, path) then
        logger.warn("simpleui/style: failed to register tab icon for " .. slot_id)
        return nil
    end

    _TAB_ICON_NAME_CACHE[slot_id] = { src = path, name = name }
    return name
end

--- Iterates the live tab_item_table of a FileManager or ReaderMenu instance
--- and resyncs every recognized tab's icon: the user's registered override
--- when one exists, or the slot's native default otherwise. Also accepts a
--- raw tab_item_table. Every tab is resynced, not only those with an
--- override, so a tab whose override was cleared reverts to its native icon.
function M.applyTabIcons(fm_or_table)
    local tab_table
    if type(fm_or_table) == "table" then
        -- Could be a FM instance, a ReaderUI instance, or a raw table.
        if fm_or_table.file_manager_menu
           and fm_or_table.file_manager_menu.tab_item_table then
            tab_table = fm_or_table.file_manager_menu.tab_item_table
        elseif fm_or_table.menu
           and fm_or_table.menu.tab_item_table then
            -- ReaderUI instance (ReaderMenu is registered as ui.menu).
            tab_table = fm_or_table.menu.tab_item_table
        elseif fm_or_table.tab_item_table then
            -- FileManagerMenu or ReaderMenu instance passed directly.
            tab_table = fm_or_table.tab_item_table
        elseif fm_or_table[1] and fm_or_table[1].icon ~= nil then
            -- raw tab_item_table passed directly
            tab_table = fm_or_table
        end
    end
    if not tab_table then return end

    for _, tab in ipairs(tab_table) do
        local slot_id = tab.id and _TAB_ID_TO_SLOT[tab.id]
        if slot_id then
            local slot = _SLOT_BY_ID[slot_id]
            local raw  = M.getIcon(slot_id)
            if raw then
                local name = M.registerTabIconName(slot_id, raw)
                tab.icon = name or (slot and slot.default_ko) or tab.icon
            elseif slot and slot.default_ko then
                tab.icon = slot.default_ko
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Persistent tab-bar icon patch (FileManagerMenu + ReaderMenu)
-- ---------------------------------------------------------------------------
-- Registers a menu hook step that re-applies the icon overrides to the tab
-- table whenever it is built or opened. Re-applying on every opening is
-- required because the tab table is cached between openings.

function M.installTabIconPatch()
    MenuHooks.register{
        id      = "tab_icons",
        order   = MenuHooks.ORDER.TAB_ICONS,
        prepare = function(menu) M.applyTabIcons(menu.tab_item_table) end,
    }
end

-- ---------------------------------------------------------------------------
-- Live tab-bar icon refresh
-- ---------------------------------------------------------------------------
-- Pushes current overrides into any live FM/Reader tab bar and asks it to
-- redraw. Covers the (rare) case where the icon picker is used while a
-- touch menu with tabs is already on the window stack.

function M.refreshLiveTabBars()
    -- Keep the shared Quick Settings panel tab's icon in sync regardless
    -- of whether the quicksettings-bar feature itself is currently enabled.
    local ok_qs, QSBar = pcall(require, "screens/sui_quicksettings_bar")
    if ok_qs and QSBar and QSBar.refreshPanelTabIcon then
        pcall(QSBar.refreshPanelTabIcon)
    end

    local ok_ui, UIManager = pcall(require, "ui/uimanager")
    if not ok_ui then return end

    local fm = package.loaded["apps/filemanager/filemanager"]
    fm = fm and fm.instance
    if fm and fm.file_manager_menu and fm.file_manager_menu.tab_item_table then
        M.applyTabIcons(fm.file_manager_menu.tab_item_table)
    end

    for _, entry in ipairs(UIManager._window_stack or {}) do
        local w = entry.widget
        if w and w.tab_item_table then
            M.applyTabIcons(w.tab_item_table)
            UIManager:setDirty(w, "ui")
        end
    end
end

-- ---------------------------------------------------------------------------
-- Menu builder
-- ---------------------------------------------------------------------------

--- Returns the sub_item_table for Style ▸ Icons ▸ System Icons.
function M.makeMenuItems(plugin)
    local QA = require("features/sui_quickactions")

    -- Helper: get the current FM instance (may be nil).
    local function _fm()
        local FM = package.loaded["apps/filemanager/filemanager"]
        return FM and FM.instance
    end

    -- Helper: reapply titlebar icons to the live FM and all injected widgets.
    local function _reapplyTitlebar()
        local ok_tb, TB = pcall(require, "screens/sui_titlebar")
        if not ok_tb or not TB then return end
        local fm = _fm()
        local ok_ui, UIManager = pcall(require, "ui/uimanager")
        pcall(TB.reapplyAll, fm, ok_ui and UIManager._window_stack or nil)
    end

    -- Helper: reapply pagination icons on all live fullscreen menus and FM.
    local function _reapplyPaginationIcons()
        local ok_ui, UIManager = pcall(require, "ui/uimanager")
        if not ok_ui then return end

        -- Collect every widget that has pagination buttons and apply icons now.
        -- We must apply before nextTick so the widgets hold the new icon data
        -- when the deferred setDirty fires.
        local dirty_widgets = {}

        local fm = _fm()
        if fm and fm.file_chooser then
            if M.applyPaginationIcons(fm.file_chooser) then
                dirty_widgets[#dirty_widgets + 1] = fm.file_chooser
            end
        end

        -- Apply to any fullscreen menu currently on the stack (History, etc.).
        for _, entry in ipairs(UIManager._window_stack or {}) do
            local w = entry.widget
            if w and w.page_info_left_chev then
                if M.applyPaginationIcons(w) then
                    dirty_widgets[#dirty_widgets + 1] = w
                end
            end
        end

        if #dirty_widgets == 0 then return end

        -- Defer setDirty to the next tick so it runs *after* UIManager:close()
        -- has already finished its own _refresh() for the icon-picker dialog.
        -- Without this, the picker's close-repaint races with ours and the
        -- pagination bar may not reflect the new icon on screen.
        -- This is the same pattern used by sui_titlebar for deferred repaints.
        UIManager:nextTick(function()
            for _, w in ipairs(dirty_widgets) do
                UIManager:setDirty(w, "ui")
            end
        end)
    end

    -- Helper: reapply collections back icon on live collections widgets.
    local function _reapplyCollBackIcon()
        local ok_ui, UIManager = pcall(require, "ui/uimanager")
        if not ok_ui then return end
        for _, entry in ipairs(UIManager._window_stack or {}) do
            local w = entry.widget
            if w and (w.name == "collections" or w.name == "coll_list") then
                M.applyCollBackIcon(w)
            end
        end
    end

    -- Helper: after a change, reapply everything that is affected.
    local function _refresh(group)
        if group == "sui_titlebar" then
            _reapplyTitlebar()
        elseif group == "pg_icons" or group == "sui_pager_icons" then
            _reapplyPaginationIcons()
        elseif group == "coll_icons" then
            _reapplyCollBackIcon()
        elseif group == "sui_navpager_icons" then
            if plugin then plugin:_rebuildAllNavbars() end
        elseif group == "sui_qa_defaults" then
            local ok_qa, QA = pcall(require, "features/sui_quickactions")
            if ok_qa and QA.invalidateCustomQACache then QA.invalidateCustomQACache() end
            if plugin then plugin:_rebuildAllNavbars() end
            local ok_se, ScreenEngine = pcall(require, "engines/sui_screen_engine")
            if ok_se and ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
        elseif group == "sui_tabbar_icons" then
            M.refreshLiveTabBars()
        end
    end

    -- ── One row per slot ─────────────────────────────────────────────────
    local function _makeRow(slot)
        return {
            text_func = function()
                local path = M.getIcon(slot.id)
                local label = type(slot.label) == "function" and slot.label() or slot.label
                if path then
                    return label .. "  \u{270E}"
                end
                return label
            end,
            keep_menu_open = true,
            callback = function()
                QA.showIconPicker{
                    icon          = M.getIcon(slot.id),
                    default_label = type(slot.label) == "function" and slot.label() or slot.label,
                    allow_nerd    = true,
                    on_select     = function(new_path)
                        -- Guard: validate format/existence before persisting.
                        -- nil = "reset to default", always valid.
                        if new_path == nil then
                            M.setIcon(slot.id, nil)
                            _refresh(slot.group)
                            return
                        end
                        local safe = M.safeIconPath(new_path, nil)
                        if safe then
                            M.setIcon(slot.id, safe)
                            _refresh(slot.group)
                        else
                            require("infra/sui_core").Notify.toast(_("Unsupported icon format.\nPlease use a PNG or SVG file."))
                        end
                    end,
                }
            end,
        }
    end

    -- ── Group the slots ───────────────────────────────────────────────────
    local items = {}

    -- Reset all item at the top.
    items[#items + 1] = {
        text           = _("Reset All System Icons"),
        keep_menu_open = true,
        callback       = function()
            M.performResetAllSystemIcons(plugin)
        end,
        separator      = true,
    }

    -- Appends one row per slot in `group_id`, in M.SLOTS order.
    local function _addGroupRows(group_id)
        for _, slot in ipairs(M.SLOTS) do
            if slot.group == group_id then
                items[#items + 1] = _makeRow(slot)
            end
        end
    end

    _addGroupRows("sui_titlebar")

    -- Browse icons additionally need the live browse button refreshed after
    -- a change, so wrap the row's callback instead of using _addGroupRows.
    for _, slot in ipairs(M.SLOTS) do
        if slot.group == "sui_browse_icons" then
            local row = _makeRow(slot)
            local orig_cb = row.callback
            row.callback = function()
                orig_cb()
                local ok_tb, TB = pcall(require, "screens/sui_titlebar")
                if ok_tb and TB and TB.refreshBrowseIcons then
                    TB.refreshBrowseIcons(_fm())
                end
            end
            items[#items + 1] = row
        end
    end

    _addGroupRows("sui_pager_icons")
    _addGroupRows("sui_navpager_icons")
    _addGroupRows("sui_qs_icons")
    _addGroupRows("sui_tabbar_icons")

    return items
end

function M.sui_build_system_icons(plugin, ctx_menu, ctx)
    local preview_size = Screen:scaleBySize(36)

    local function get_rows()
        local rows = {}
        local function addGroup(group_id, group_name)
            local added_title = false
            for _idx, slot in ipairs(M.SLOTS) do
                if slot.group == group_id then
                    if not added_title then
                        rows[#rows + 1] = {
                            text = Text.upper(group_name),
                            is_divider = true,
                            sui_build = function(ctx)
                                return require("engines/sui_window").SectionLabel{
                                    text = group_name, inner_w = ctx.inner_w,
                                }
                            end
                        }
                        added_title = true
                    end
                    
                    local path = M.getIcon(slot.id)
                    local label = type(slot.label) == "function" and slot.label() or slot.label
                    
                    local effective_path = path or _defaultIcon(slot)
                    local ko_native = nil
                    if not effective_path then
                        if slot.default_ko and slot.default_ko:match("%.svg$") then
                            local _plugin_dir = require("infra/sui_paths").getPluginDirNoSlash()
                            local lfs = require("libs/libkoreader-lfs")
                            if lfs.attributes(_plugin_dir .. "/" .. slot.default_ko, "mode") == "file" then
                                effective_path = _plugin_dir .. "/" .. slot.default_ko
                            else
                                ko_native = slot.default_ko
                            end
                        elseif slot.default_ko then
                            ko_native = slot.default_ko
                        end
                    end

                    rows[#rows + 1] = {
                        text = label .. (path and "  \u{270E}" or ""),
                        show_chevron = true,
                        right_widget = M.buildIconPreview(preview_size, {
                            icon = effective_path, ko_native = ko_native, label = label,
                        }),
                        on_hold = function() end,
                        on_tap = function()
                            local QA = require("features/sui_quickactions")
                            QA.showIconPicker{ icon = path, default_label = label,
                              allow_nerd = slot.group ~= "sui_tabbar_icons",
                              on_select = function(new_path)
                                local function _guardedSetIcon(ipath, on_valid)
                                    if ipath == nil then on_valid(nil); return end
                                    local safe = M.safeIconPath(ipath, nil)
                                    if not safe then
                                        require("infra/sui_core").Notify.toast(_("Unsupported icon format.\nPlease use a PNG or SVG file."))
                                        return
                                    end
                                    if slot.group == "sui_tabbar_icons" then
                                        local ext = safe:match("%.([^.]+)$")
                                        ext = ext and ext:lower()
                                        if ext ~= "svg" and ext ~= "png" then
                                            require("infra/sui_core").Notify.toast(_("Tab bar icons must be PNG or SVG."))
                                            return
                                        end
                                    end
                                    on_valid(safe)
                                end
                                _guardedSetIcon(new_path, function(safe_path)
                                    M.setIcon(slot.id, safe_path)
                                    QA.invalidateCustomQACache()
                                    plugin:_rebuildAllNavbars()
                                    if slot.group == "sui_tabbar_icons" then
                                        pcall(M.refreshLiveTabBars)
                                    end
                                    local ScreenEngine = package.loaded["engines/sui_screen_engine"]
                                    if ScreenEngine then ScreenEngine.refreshAllLiveImmediate(false) end
                                    -- Reapply titlebar icons and dirty the root widget so the
                                    -- titlebar repaints in the same paint cycle as the bottombar.
                                    -- Using setDirty on plugin.ui (the FM root) mirrors what
                                    -- _rebuildAllNavbars does — no tick scheduling needed because
                                    -- the SUIWindow is a child of this widget and is composited
                                    -- together with it by the UIManager.
                                    local ok_tb, TB = pcall(require, "screens/sui_titlebar")
                                    if ok_tb and TB then
                                        local ok_ui, UIManager = pcall(require, "ui/uimanager")
                                        pcall(TB.reapplyAll, plugin.ui,
                                              ok_ui and UIManager._window_stack or nil)
                                        if ok_ui and UIManager and plugin.ui then
                                            UIManager:setDirty(plugin.ui, "ui")
                                        end
                                    end
                                    ctx.repaint()
                                end)
                            end }
                        end
                    }
                end
            end
        end

        addGroup("sui_titlebar", _("Title Bar"))
        addGroup("sui_browse_icons", _("Browse Icons"))
        addGroup("sui_pager_icons", _("Pagination Bar"))
        addGroup("sui_navpager_icons", _("Navpager"))
        addGroup("sui_qs_icons", _("Quick Settings"))
        addGroup("sui_tabbar_icons", _("Tab Bar"))
        return rows
    end
    
    ctx_menu.show_row_page({
        title = _("System Icons"),
        items_func = get_rows,
        footer_text = _("Reset All"),
        footer_icon = "update",
        footer_action = function(ctx2)
            local Dialogs = require("features/dialogs/sui_dialogs")
            Dialogs.confirm{
                text = _("Reset all system icons to default?"),
                ok_text = _("Reset"),
                cancel_text = _("Cancel"),
                ok_callback = function()
                    M.performResetAllSystemIcons(plugin)
                    ctx2.repaint()
                end,
            }
        end,
    })
end

-- ---------------------------------------------------------------------------
-- SUI Typographic Scale
-- ---------------------------------------------------------------------------
-- Semantic font-size levels used across all SimpleUI modules.
-- Change values only here — every module derives its sizes from these.
--
--  FS_TITLE    (22)  — primary title, placeholder, cover heading, dir label
--  FS_SUBTITLE (20)  — subtitle, author name, large numeric value
--  FS_BODY     (18)  — standard row text, quote body, section label
--  FS_DETAIL   (15)  — metadata, percentages, collection labels, stats label
--  FS_CAPTION  (12)  — minimum readable label, pagination xs, goal sub-label
--  FS_ICON     (30)  — symbol-font action glyphs in window rows and headers
--
--  Badge overlays (module_collections, sui_foldercovers) are calculated
--  proportionally to their container size and intentionally bypass this scale.
--
--  Modules that have their own user-controlled scale factor (topbar, bottombar)
--  multiply that factor on top, e.g.:
--      math.floor(SUIStyle.FS_TITLE * _getTopbarScale())
--
--  The Style ▸ Global Text Size setting (Config.getFontScalePct()) is NOT
--  applied here. It patches ui/font.lua's Font:getFace() directly (see
--  sui_style_patches.lua patchFontGetFace), so it scales every KOReader UI text
--  size — native menus/dialogs AND SimpleUI's own FS_* widgets alike —
--  from a single choke point. Baking it into FS_* here too would double
--  the scale for every SimpleUI-drawn string.
--
--  _FS_SCALE is reserved for a possible future *SimpleUI-only* density
--  knob, layered independently on top of the global Font:getFace scale.

local _FS_SCALE = 1.0

local function _fs(base)
    return math.max(8, math.floor(base * _FS_SCALE))
end

M.FS_TITLE    = _fs(22)
M.FS_SUBTITLE = _fs(20)
M.FS_BODY     = _fs(18)
M.FS_DETAIL   = _fs(15)
M.FS_CAPTION  = _fs(12)
M.FS_ICON     = _fs(30)

-- ---------------------------------------------------------------------------
-- SUI Color Palette
-- ---------------------------------------------------------------------------
-- Semantic color tokens used across all SimpleUI modules. Change values only
-- here — every module derives its colors from this table.
-- Usage: fgcolor = SUIStyle.COLOR.text_dim
--
--  text_primary         — primary text, active icons/borders (black).
--  text_dim             — text or icons of an inactive control (e.g. opts.dim
--                         variants). Text is never gray otherwise.
--  surface              — solid light background / "eraser" fill.
--  surface_flat         — flat background of surfaces that offer no tone
--                         choice (action sheets, stats windows): the
--                         secondary colour when one is on screen, else
--                         surface_gray.
--  surface_gray         — light gray background: the gray tone of every
--                         surface (cards, buttons, bars, modules). Plain
--                         gray; never follows the secondary colour.
--  gray                 — medium-weight gray: card and frame borders, the
--                         bottom bar separator, the book cover spine/edge
--                         line, accent borders on active controls (progress
--                         bar fg, focused buttons/icons), and muted chart bars.
--  gray_strong          — darker gray: menu and list separator lines, light
--                         circular fills, the placeholder background behind
--                         book covers, and muted icon fills.
--  text_dim_inverse     — inactive text or icons over a dark fill (light gray,
--                         where text_dim would be too dark to read).
--  gray_soft            — lighter gray, used where gray_strong would be too
--                         heavy (e.g. onboarding, cover widgets).
--  track                — progress bar / badge track background. Follows
--                         the secondary colour's track tint when on screen.
--  disabled             — disabled control/icon state.
--  debug                — debug-only visual overlays.
M.COLOR = {
    text_primary         = Blitbuffer.COLOR_BLACK,
    text_dim             = Blitbuffer.gray(0.45),
    text_dim_inverse     = Blitbuffer.Color8(0x99),
    surface              = Blitbuffer.COLOR_WHITE,
    surface_gray         = Blitbuffer.gray(Accent.INK.flat),
    gray                 = Blitbuffer.gray(0.72),
    gray_strong          = Blitbuffer.gray(0.85),
    gray_soft            = Blitbuffer.gray(0.33),
    disabled             = Blitbuffer.gray(0.25),
    debug                = Blitbuffer.COLOR_RED,
}

-- Tokens that follow the secondary colour: its live colour, else the plain gray
-- of the same blackness. Resolved on every read so they follow the setting and
-- night mode.
local SECONDARY_TOKENS = {
    surface_flat = { gray = M.COLOR.surface_gray,              live = Accent.secondaryColor },
    track        = { gray = Blitbuffer.gray(Accent.INK.track), live = Accent.trackColor },
}
setmetatable(M.COLOR, { __index = function(_, name)
    local token = SECONDARY_TOKENS[name]
    return token and (token.live() or token.gray)
end })

-- Fill colour of an active control: the user's accent colour when one is set,
-- else `fallback` (COLOR.text_primary by default). Read it at build or paint
-- time, never at load time, so it follows the setting and night mode.
function M.accent(fallback)
    return Accent.color() or fallback or M.COLOR.text_primary
end

-- Colour of text or glyphs drawn on an `accent` fill, else `fallback`
-- (COLOR.surface by default).
function M.accentFg(fallback)
    return Accent.foreground() or fallback or M.COLOR.surface
end

-- Fill colour of a secondary surface: the user's secondary colour when one is
-- on screen, else `fallback` (COLOR.surface_flat by default).
function M.secondary(fallback)
    return Accent.secondaryColor() or fallback or M.COLOR.surface_flat
end

-- `color` mixed into the surface colour: `strength` 0..1 is the share of `color`
-- kept, so 1 is `color` itself and 0 the surface.
function M.shade(color, strength)
    local c, surface = color:getColorRGB32(), M.COLOR.surface:getColorRGB32()
    local function mix(cv, sv) return math.floor(sv + (cv - sv) * strength + 0.5) end
    return Blitbuffer.ColorRGB32(mix(c.r, surface.r), mix(c.g, surface.g), mix(c.b, surface.b), 0xFF)
end

-- True when `color` is the plain surface colour. Safe on nil and non-colours:
-- any `==`/`~=` involving a colour calls its `__eq`, which raises on nil, so
-- the type is tested first.
function M.isSurface(color)
    return type(color) == "cdata" and color == M.COLOR.surface
end

-- The palette colours a stored choice can name: how to read the colour and the
-- text colour that reads on it.
local PALETTE_CHOICES = {
    accent    = { color = Accent.color,          foreground = Accent.foreground },
    secondary = { color = Accent.secondaryColor, foreground = Accent.secondaryForeground },
}

-- Whether `choice` names a palette colour.
function M.isPaletteChoice(choice)
    return PALETTE_CHOICES[choice] ~= nil
end

-- Whether `choice` names a palette colour that is on screen: not on a black and
-- white screen, and not while that colour is unset.
function M.paletteChoiceAvailable(choice)
    local palette = PALETTE_CHOICES[choice]
    return palette ~= nil and palette.color() and true or false
end

-- Radio options for the palette colours that are on screen, in menu order.
function M.paletteOptions(_lc)
    local options = {}
    if M.paletteChoiceAvailable("accent") then
        options[#options + 1] = { value = "accent", label = _lc("Accent") }
    end
    if M.paletteChoiceAvailable("secondary") then
        options[#options + 1] = { value = "secondary", label = _lc("Secondary") }
    end
    return options
end

-- Colour of a stored colour choice. "accent" and "secondary" give their palette
-- colour; any other choice, or a palette colour that is not active (black and
-- white screen, nothing set), gives `fallback`.
function M.resolveColor(choice, fallback)
    local palette = PALETTE_CHOICES[choice]
    return palette and palette.color() or fallback
end

-- Text colour that reads on the palette colour `choice` painted at `strength`
-- percent (default 100); nil when `choice` has no colour (see resolveColor).
function M.resolveForeground(choice, strength)
    local palette = PALETTE_CHOICES[choice]
    return palette and palette.foreground(strength)
end

-- True when a setting stores the palette choice `choice`: a surface tone or a
-- badge or label colour. Tells whether a change of that colour has anything to
-- redraw.
function M.usesColor(choice)
    for _key, value in SUISettings:iterateKeys() do
        if value == choice then return true end
    end
    return false
end

-- Stored values of a badge colour option; "dark" and "light" are the plain
-- fill, "accent" and "secondary" follow the palette colour.
local BADGE_CHOICES = { dark = true, light = true, accent = true, secondary = true }

-- `stored` when it is a badge colour choice, else `default`.
function M.badgeChoice(stored, default)
    return BADGE_CHOICES[stored] and stored or default
end

-- `choice` as the radio of a badge colour setting shows it: a palette choice
-- whose colour is not on screen is not offered and reads as "dark", the fill
-- badgeColors gives it.
function M.badgeChoiceShown(choice)
    if M.isPaletteChoice(choice) and not M.paletteChoiceAvailable(choice) then return "dark" end
    return choice
end

-- Radio options of a badge colour setting. "Accent" and "Secondary" are offered
-- only while their colour is on screen. `follow_label` adds the leading "unset"
-- entry of the per-module overrides.
function M.badgeColorOptions(_lc, follow_label)
    local options = {}
    if follow_label then options[#options + 1] = { value = nil, label = follow_label } end
    options[#options + 1] = { value = "dark",  label = _lc("Dark") }
    options[#options + 1] = { value = "light", label = _lc("Light") }
    for _i, option in ipairs(M.paletteOptions(_lc)) do options[#options + 1] = option end
    return options
end

-- Fill and text colours of a count/status badge for a stored choice: "light"
-- is white with black text, a palette choice its colour with the text colour
-- that reads on it, anything else black with white text. "accent" is black
-- while no accent colour is on screen.
function M.badgeColors(choice)
    if choice == "light" then return M.COLOR.surface, M.COLOR.text_primary end
    local fill = M.resolveColor(choice)
    if fill then return fill, M.resolveForeground(choice) end
    return M.COLOR.text_primary, M.COLOR.surface
end

-- Global border thickness for all frames and elements
M.BORDER_SZ   = math.max(1, Screen:scaleBySize(1))

-- Thickness of the book cover borders, and border of the percentage circle
M.BADGE_BORDER_SZ  = require("ui/size").border.thin
M.BADGE_BORDER_CLR = M.COLOR.text_primary
-- Outline of the badges drawn over a cover, as thick as the cover's border. It takes the badge's text
-- colour, so the shape stands out on covers as dark, or as light, as its fill.
M.BADGE_OUTLINE_SZ = M.BADGE_BORDER_SZ

-- Height of the progress bars shown by the modules and the Quick Settings panel
M.PROGRESS_BAR_H = Screen:scaleBySize(8)
-- Pace mark of a progress bar: its width and how far it sticks out of a bar
-- PROGRESS_BAR_H thick, on each side
M.PROGRESS_MARK_W    = Screen:scaleBySize(2)
M.PROGRESS_MARK_OVER = Screen:scaleBySize(4)

-- Global size trim applied on top of every corner-badge scale (progress
-- bookmark, pages, series index, new book) — both the Style badges
-- (features/sui_cover_elements.lua's getScale) and the
-- book-grid modules' badges (engines/sui_book_grid.lua's
-- GridRenderer.getBadgeScale). Baked in here, instead of into either
-- badge-scale setting's default value, so the user-facing "100%" in both
-- the Style "Size" and the Home Screen "Badge Size" spinners keeps
-- meaning "this control's own baseline", 10% smaller everywhere. Not applied to sui_module_collections.lua's
-- own count badge, which isn't part of this shared four-badge family.
M.BADGE_SIZE_ADJUST = 0.9

-- ---------------------------------------------------------------------------
-- SUI Font Face Aliases
-- ---------------------------------------------------------------------------
-- Semantic font-face tokens used across all SimpleUI modules.
-- These are KOReader fontmap alias names passed to Font:getFace().
-- They select the font *file*; the size always comes from FS_* above.
-- Change values only here — every module derives its font faces from these.
--
--  FACE_REGULAR  — NotoSans-Regular: prose, labels, metadata, all general UI text.
--
--  FACE_BOLD     — NotoSans-Bold: emphasis, titles that need weight.
--                  Use sparingly; most titles use FACE_REGULAR + bold=true.
--
--  FACE_MONO     — DroidSansMono: counters, numeric badges, file counts,
--                  any value where fixed-width spacing matters.
--  FACE_ICONS    — nerdfonts/symbols.ttf: glyph / icon codepoints (U+E000…).
--
-- NOTE: When the UI Font picker (_applyFont) rewrites Font.fontmap, it updates
-- the KO slot names directly (e.g. "cfont", "tfont"). Because FACE_REGULAR and
-- FACE_BOLD point to those same slots, all SUI widgets automatically inherit
-- the user's chosen font with no extra work.

M.FACE_REGULAR = "cfont"
M.FACE_BOLD    = "tfont"
M.FACE_MONO    = "infont"
M.FACE_ICONS   = "symbols"

-- Fraction of its box that a symbol-font glyph's em square occupies. Glyph ink
-- spans ~0.83 em (median) and bundled SVG icons ~0.81 of their box, so an em
-- close to the box renders both at the same visual size.
M.GLYPH_RATIO  = 0.95

-- Fraction of its box that an initial-letter fallback's em square occupies.
M.LETTER_RATIO = 0.65

--- Returns a face whose em is `px` real pixels.
--- Font:getFace() expects density-independent units and applies
--- Screen:scaleBySize() itself, so the target size is converted back first.
--- The unpatched getFace is used when available so the Global Text Size scale
--- never resizes text that lives in a fixed box.
--- @param face string  font alias (e.g. M.FACE_ICONS)
--- @param px   number  em size in pixels
--- @return table       font face
function M.pxFace(face, px)
    local Font    = require("ui/font")
    local getFace = Font._simpleui_native_getface or Font.getFace
    local unit    = Screen:scaleBySize(1000) / 1000
    -- The half-pixel offset keeps the ceil() in scaleBySize() from rounding up.
    return getFace(Font, face, (math.max(1, math.floor(px)) - 0.5) / unit)
end

--- Face for a symbol glyph drawn inside a square box of `box_px` pixels.
function M.glyphFace(box_px)
    return M.pxFace(M.FACE_ICONS, box_px * M.GLYPH_RATIO)
end

--- Horizontal extent of the ink of a single character, relative to the pen
--- origin it is drawn from: `left` is the offset of its leftmost pixel and
--- `width` the ink width. Glyphs sit inside side bearings, so aligning ink to
--- an edge means shifting the glyph by these values rather than by its
--- advance width. Returns nil when the font engine cannot render `char`.
--- @param face table   font face
--- @param char string  one UTF-8 encoded character
--- @return table|nil   { left, width }
function M.glyphInk(face, char)
    local ok, ink = pcall(function()
        local glyph = RenderText:getGlyph(face, ffiutil.utf8charcode(char))
        return { left = glyph.l, width = glyph.bb:getWidth() }
    end)
    return ok and ink or nil
end

--- Face for an initial letter drawn inside a square box of `box_px` pixels.
--- @param face string|nil  font alias, defaults to M.FACE_REGULAR
function M.letterFace(box_px, face)
    return M.pxFace(face or M.FACE_REGULAR, box_px * M.LETTER_RATIO)
end

-- Corner radius of an icon tile, relative to its side.
local PREVIEW_RADIUS_RATIO = 0.22
-- Icon side inside the tile, relative to the tile side.
local PREVIEW_ICON_RATIO   = 0.7

-- Square tile of `size` pixels with a rounded border, `content` centred
-- inside it.
local function frameTile(size, content)
    local CenterContainer = require("ui/widget/container/centercontainer")
    local Geom            = require("ui/geometry")

    local inner = size - M.BORDER_SZ * 2
    return require("infra/sui_backdrop").RoundedFrame:new{
        radius     = math.floor(size * PREVIEW_RADIUS_RATIO + 0.5),
        bordersize = M.BORDER_SZ,
        background = M.COLOR.surface,
        color      = M.accent(M.COLOR.gray),
        CenterContainer:new{
            dimen = Geom:new{ w = inner, h = inner },
            content,
        },
    }
end

--- Colour preview: a pill of `w` x `h` pixels filled with `color`, a circle when
--- the sides are equal. `selected` draws the heavier, black border. Without a
--- colour the chip is an empty outline. The border is an anti-aliased fill
--- under the inner one, so both edges blend once.
--- @param w number
--- @param h number
--- @param color table|nil     Blitbuffer colour
--- @param selected boolean|nil
--- @param label table|nil     widget centred on the chip
--- @return table              widget
function M.buildColorChip(w, h, color, selected, label)
    local Backdrop        = require("infra/sui_backdrop")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local OverlapGroup    = require("infra/sui_overlap_group")
    local Geom            = require("ui/geometry")

    local border = selected and M.BORDER_SZ * 3 or M.BORDER_SZ
    local inner_w, inner_h = math.max(1, w - 2 * border), math.max(1, h - 2 * border)
    local dimen = Geom:new{ w = w, h = h }
    local chip = OverlapGroup:new{
        allow_mirroring = false,
        dimen           = dimen,
        Backdrop.BackdropFill:new{
            width    = w,
            height   = h,
            strength = Backdrop.STRENGTH_MAX,
            radius   = math.floor(math.min(w, h) / 2),
            color    = selected and M.COLOR.text_primary or M.COLOR.gray,
            dimen    = dimen,
        },
        CenterContainer:new{
            dimen = dimen,
            Backdrop.BackdropFill:new{
                width    = inner_w,
                height   = inner_h,
                strength = Backdrop.STRENGTH_MAX,
                radius   = math.floor(math.min(inner_w, inner_h) / 2),
                color    = color or M.COLOR.surface,
            },
        },
    }
    if label then chip[#chip + 1] = CenterContainer:new{ dimen = dimen, label } end
    return chip
end

--- Framed square tile around the symbol glyph `key` (an M.icon key).
--- @param size number  tile side in pixels
--- @param key string
--- @return table       widget
function M.buildGlyphTile(size, key)
    return frameTile(size, require("infra/sui_core").makeAccentText({
        text    = M.icon(key),
        face    = M.glyphFace(math.floor(size * PREVIEW_ICON_RATIO)),
        padding = 0,
    }, M.COLOR.text_primary))
end

--- Widget showing the icon of slot `id` at `size` px: the one the slot's own
--- button shows, so a menu entry can match it. Symbol glyphs are tinted with
--- `fgcolor`. Returns nil when the slot has nothing to draw.
--- @param id string       slot id
--- @param size number     icon side in pixels
--- @param fgcolor table?  glyph colour (default: primary text)
--- @return table|nil      widget
function M.slotIconWidget(id, size, fgcolor)
    local icon = M.resolveIcon(id)
    if not icon then return nil end

    local glyph = require("infra/sui_config").nerdIconChar(icon)
    if glyph then
        return require("ui/widget/textwidget"):new{
            text    = glyph,
            face    = M.glyphFace(size),
            fgcolor = fgcolor or M.COLOR.text_primary,
            padding = 0,
        }
    end
    return require("ui/widget/iconwidget"):new{ file = icon, width = size, height = size }
end

--- Framed square preview of an icon. The content is, in order of preference:
--- the image file or symbol glyph `opts.icon` refers to, the native icon named
--- by `opts.ko_native`, or the initial of `opts.label`.
--- @param size number  frame side in pixels
--- @param opts table   { icon, ko_native, label }
--- @return table       widget
function M.buildIconPreview(size, opts)
    local Config     = require("infra/sui_config")
    local TextWidget = require("ui/widget/textwidget")

    local icon      = opts.icon
    local icon_size = math.floor(size * PREVIEW_ICON_RATIO)
    local content

    local glyph = Config.nerdIconChar(icon)
    if glyph then
        content = require("infra/sui_core").makeAccentText({
            text    = glyph,
            face    = M.glyphFace(icon_size),
            padding = 0,
        }, M.COLOR.text_primary)
    elseif icon then
        local path = M.safeIconPath(icon, nil)
        if path then
            local iw = require("ui/widget/imagewidget"):new{
                file    = path,
                width   = icon_size,
                height  = icon_size,
                is_icon = true,
                alpha   = true,
            }
            if pcall(iw._render, iw) then content = iw else iw:free() end
        end
    end

    if not content and opts.ko_native then
        content = require("ui/widget/iconwidget"):new{
            icon   = opts.ko_native,
            width  = icon_size,
            height = icon_size,
        }
    end

    if not content then
        content = TextWidget:new{
            text    = opts.label and Text.cut(Text.upper(opts.label), 1) or "?",
            face    = M.letterFace(icon_size),
            fgcolor = M.COLOR.text_primary,
        }
    end

    return frameTile(size, content)
end

-- ---------------------------------------------------------------------------
-- SUI Icon Glyphs (Nerd Fonts / Material Symbols codepoints)
-- ---------------------------------------------------------------------------
-- Centralizes all glyphs used in the UI to eliminate Unicode scattered
-- around. Usage: text = SUIStyle.icon("chevron")  →  "\u{E8CC}"
-- Never use the codepoints directly in code — always use SUIStyle.icon().
--
-- Categories:
--   Navigation — chevron, back, more
--   Actions    — check, uncheck, radio_on, radio_off, delete, edit, add, drag
--   State      — goal
--   Book       — book_open, reset, collections, open_with, info, cover, ...
--   File       — select, cut, copy, paste, convert, export, terminal
--   Folder     — folder, home, shortcut, storage, import
--   Browsing   — search, filter, sort, arrange, history, random
--   Windows    — close, streak, bars, library, style, quick_actions
--   Collection — collection_add, link, unlink, remove
--   System     — power, restart, sleep, logout
--   Status bar — wifi, bluetooth, brightness, disk, ram (battery: SUIStyle.batteryIcon)

M.ICON = {
    -- Navigation
    chevron  = "\u{F105}",   -- nf-fa-angle_right
    chevron_left = "\u{F104}", -- nf-fa-angle_left
    chevron_down = "\u{F107}", -- nf-fa-angle_down
    previous = "\u{E840}",   -- chevron-left (period selectors)
    next     = "\u{E841}",   -- chevron-right (period selectors)
    back     = "\u{E5C4}",   -- arrow_back
    more     = "\u{E8D7}",   -- more_horiz / three dots (the card's "…" button)

    -- Actions
    tick     = "\u{F00C}",   -- nf-fa-check (selected option mark)
    check    = "\u{E831}",   -- checkbox-marked (square, ticked)
    uncheck  = "\u{E830}",   -- checkbox-blank-outline (square, empty)
    radio_on  = "\u{EB3D}",  -- radiobox-marked (circle, dotted)
    radio_off = "\u{EB3C}",  -- radiobox-blank (circle, empty)
    delete   = "\u{F014}",   -- trash / delete (NerdFonts)
    book_actions = "\u{E8D8}", -- finished book actions (NerdFonts)
    edit     = "\u{F040}",   -- pencil / edit (NerdFonts)
    add      = "\u{E145}",   -- add / plus
    add_book = "\u{EB14}",   -- add book (NerdFonts)
    drag     = "\u{E25D}",   -- drag_handle
    arrow_up   = "\u{E75C}", -- arrow up (NerdFonts)
    arrow_down = "\u{E744}", -- arrow down (NerdFonts)
    move_page  = "\u{F0EC}", -- exchange / move
    layout     = "\u{F07E}", -- nf-fa-arrows_h (module width and position)
    stack      = "\u{EC69}", -- view-agenda (two blocks one above the other)
    width      = "\u{EE5F}", -- unfold-more-vertical (chevrons pointing outwards sideways)
    percent    = "\u{EAEF}", -- percent sign
    update     = "\u{E769}", -- update / sync
    hide       = "\u{E908}", -- eye-off / hide (NerdFonts)
    show       = "\u{E907}", -- eye / show (NerdFonts)

    -- State / Content
    warning  = "\u{F071}",   -- nf-fa-warning (triangle)
    goal     = "\u{F11D}",   -- nf-fa-flag_o (reading goals)
    clock    = "\u{E385}",
    page     = "\u{F40E}",
    book     = "\u{F401}",
    calendar_select = "\u{ED77}", -- calendar with date picker (NerdFonts)
    trophy   = "\u{EC3B}",
    highlights = "\u{EE6B}",
    notes    = "\u{EAEC}",
    arrow_right = "\u{F178}",
    arrow_left  = "\u{F177}",

    -- Book actions
    book_open   = "\u{E28B}",  -- open book (outline)
    reset       = "\u{EB52}",  -- circular arrow
    collections = "\u{E257}",  -- stacked layers
    open_with   = "\u{EACB}",  -- square with outgoing arrow
    info        = "\u{F449}",  -- circled "i"
    cover       = "\u{F03E}",  -- framed picture
    description = "\u{F40E}",  -- text document
    bookmark    = "\u{F097}",  -- bookmark (outline)
    on_hold     = "\u{EAE3}",  -- pause bars
    chart       = "\u{E829}",  -- chart-line
    settings    = "\u{F462}",  -- settings
    author      = "\u{E712}",  -- person (outline)
    series      = "\u{E7BA}",  -- stacked books
    tags        = "\u{EBF8}",  -- tag
    plugin      = "\u{EB30}",  -- puzzle piece
    group       = "\u{E73A}",  -- 3x3 grid of squares

    -- Folder actions
    folder      = "\u{E955}",  -- folder (outline)
    new_folder  = "\u{E956}",  -- folder with plus
    home        = "\u{ED9F}",  -- house outline
    home_set    = "\u{ECF7}",  -- house with map marker
    shortcut    = "\u{EBD1}",  -- star (outline)
    shortcut_off = "\u{EBD0}", -- crossed star
    storage     = "\u{EB78}",  -- memory card
    import      = "\u{E27D}",  -- document with incoming arrow

    -- File actions
    select      = "\u{EB84}",  -- dotted selection box
    cut         = "\u{F0C4}",  -- scissors
    copy        = "\u{F0C5}",  -- overlapping documents
    paste       = "\u{E891}",  -- clipboard
    convert     = "\u{EBE0}",  -- swap arrows
    export      = "\u{E27C}",  -- document with outgoing arrow
    terminal    = "\u{F120}",  -- prompt
    select_all  = "\u{EB85}",  -- full selection box
    deselect    = "\u{EB87}",  -- crossed selection box
    exit        = "\u{E905}",  -- door with outgoing arrow
    list        = "\u{E978}",  -- bulleted list

    -- Browsing
    search      = "\u{F422}",  -- magnifier
    filter      = "\u{E932}",  -- funnel (outline)
    sort        = "\u{EBB9}",  -- sorted lines
    arrange     = "\u{E8DA}",  -- drag handle
    history     = "\u{E9D9}",  -- clock with arrow
    random      = "\u{E8CD}",  -- dice

    -- Windows
    close       = "\u{E855}",  -- cross
    streak      = "\u{F490}",  -- flame
    freeze      = "\u{F2DC}",  -- snowflake
    bars        = "\u{EDF9}",  -- page layout with footer
    library     = "\u{F405}",  -- book
    style       = "\u{EAD7}",  -- paint palette
    quick_actions = "\u{EDD3}", -- lightning bolt (outline)
    critter     = "\u{EAE8}",  -- paw

    -- Collections
    collection_add = "\u{EA33}", -- library with plus
    link        = "\u{EA36}",  -- chain link
    unlink      = "\u{F127}",  -- broken chain link
    remove      = "\u{E859}",  -- crossed circle (outline)

    -- System
    power       = "\u{EB24}",  -- power symbol
    restart     = "\u{EE07}",  -- circular arrow around a play mark
    sleep       = "\u{EBB1}",  -- crescent with z
    logout      = "\u{EA42}",  -- door with outgoing arrow

    -- Status bar
    wifi          = "\u{ECA8}",  -- wifi
    wifi_off      = "\u{ECA9}",  -- crossed wifi
    bluetooth     = "\u{E7AE}",  -- bluetooth rune
    bluetooth_off = "\u{E7B1}",  -- crossed bluetooth rune
    brightness    = "\u{ECA7}",  -- sun
    warmth        = "\u{E20A}",  -- thermometer
    disk          = "\u{E9C9}",  -- hard disk
    ram           = "\u{EA5A}",  -- memory chip
}

-- Battery glyphs by charge in steps of ten: index 1 is 0-9 %, index 11 is
-- 100 %. While charging, a single level-independent glyph is used.
local BATTERY_ICONS = {
    "\u{E782}", "\u{E779}", "\u{E77A}", "\u{E77B}", "\u{E77C}", "\u{E77D}",
    "\u{E77E}", "\u{E77F}", "\u{E780}", "\u{E781}", "\u{E778}",
}
local BATTERY_CHARGING_ICON = "\u{E783}"

-- Icons that point along the reading direction, with their counterpart in a
-- mirrored (RTL) layout.
local MIRRORED_ICONS = {
    chevron    = "chevron_left", chevron_left = "chevron",
    previous   = "next",         next         = "previous",
    arrow_left = "arrow_right",  arrow_right  = "arrow_left",
}

--- Returns the icon glyph named `name`, or "" if it doesn't exist. Icons that
--- point sideways follow the layout direction; M.ICON[name] is the glyph as
--- named, for rows that are not mirrored.
--- Usage: TextWidget:new{ text = SUIStyle.icon("chevron"), face = ... }
---
--- @param name string  key into M.ICON
--- @return string
function M.icon(name)
    if BD.mirroredUILayout() then name = MIRRORED_ICONS[name] or name end
    return M.ICON[name] or ""
end

--- Selection mark glyph: a circle for a single-choice (radio) row, a square
--- for a checkbox row; filled when `on` is truthy.
--- @param radio boolean
--- @param on    boolean
--- @return string
function M.selectionIcon(radio, on)
    local name = radio and (on and "radio_on" or "radio_off")
                       or  (on and "check"    or "uncheck")
    return M.ICON[name]
end

--- Battery glyph for a charge level.
--- @param capacity number  charge, 0-100
--- @param charging boolean true while the battery charges
--- @param charged  boolean true once it is full on the charger
--- @return string
function M.batteryIcon(capacity, charging, charged)
    if charged then return BATTERY_ICONS[#BATTERY_ICONS] end
    if charging then return BATTERY_CHARGING_ICON end
    local step = math.max(1, math.min(#BATTERY_ICONS, math.floor(capacity / 10) + 1))
    return BATTERY_ICONS[step]
end

-- ---------------------------------------------------------------------------
-- UI Font face picker
-- ---------------------------------------------------------------------------
-- Allows the user to replace KOReader's built-in UI font with any font
-- installed on the system or bundled with the plugin.
--
-- Settings keys (all via SUISettings):
--   simpleui_ui_font_name     string   — selected font family name
--   simpleui_ui_font_enabled  bool     — true = custom font active
--
-- The font path is resolved at apply-time via cre.getFontFaceFilenameAndFaceIndex
-- so the setting stores the human-readable family name, not a raw file path.
--
-- Public API:
--   M.applyUIFont()          — restore saved font (called from main.lua init)
--   M.makeFontMenuItems()    — returns sub_item_table for Style ▸ UI Font
-- ---------------------------------------------------------------------------

-- Settings keys
local _FONT_KEY_NAME    = SUIFonts.KEY_NAME
local _FONT_KEY_ENABLED = SUIFonts.KEY_ENABLED
local _FONT_DEFAULT     = "Noto Sans"

-- Module-level lazy caches: _replaced and the variant index are filled by
-- _ensureIndex(), the family list by _ensureFonts().
local _font_list     = nil   -- ordered list of font family names (strings)
local _fonts         = nil   -- map: family name → { regular=path }
local _replaced      = nil   -- map: Font.fontmap slot → "regular"|"bold"
local _saved_fontmap = nil   -- map: Font.fontmap slot → file it held before _applyFont()
local _linked_bold   = {}    -- map: regular file → bold file linked in Font's variant tables
local _font_files    = nil   -- set: paths of the installed font files
local _by_stem       = {}    -- lowercase file stem → font file path
local _by_family     = {}    -- family name .. "\0" .. variant → font file path
local _variant_cache = {}    -- file .. "\0" .. variant → variant file, or false

-- ── Lazy module accessors ────────────────────────────────────────────────

-- Requires `modname`, returning nil instead of raising when it's unavailable.
local function _req(modname)
    local ok, m = pcall(require, modname)
    return ok and m or nil
end
local function _reqFont()     return _req("ui/font") end
local function _reqFontList() return _req("fontlist") end
local function _reqUIManager() return _req("ui/uimanager") end
local function _reqLFS()      return _req("libs/libkoreader-lfs") end

-- Loads the cre C module. Primary path goes through CreDocument:engineInit(),
-- which works in both the reader and the file manager; falls back to
-- requiring libkoreader-cre directly for builds where it's pre-loaded.
local function _reqCRE()
    local ok, m = pcall(function()
        return require("document/credocument"):engineInit()
    end)
    return (ok and m) or _req("libs/libkoreader-cre")
end

-- ── Font variants ────────────────────────────────────────────────────────

-- Text variants a font can be drawn in, and the weight/slant each one asks for.
M.VARIANTS = { "regular", "bold", "italic", "bolditalic" }
local _VARIANT_FLAGS = {
    regular    = { bold = false, italic = false },
    bold       = { bold = true,  italic = false },
    italic     = { bold = false, italic = true  },
    bolditalic = { bold = true,  italic = true  },
}

local function _variantName(bold, italic)
    if bold then return italic and "bolditalic" or "bold" end
    return italic and "italic" or "regular"
end

--- True when `variant` is one of M.VARIANTS.
function M.isVariant(variant)
    return _VARIANT_FLAGS[variant] ~= nil
end

--- `variant` with bold added: regular → bold, italic → bolditalic.
function M.emphasize(variant)
    local flags = _VARIANT_FLAGS[variant] or _VARIANT_FLAGS.regular
    return _variantName(true, flags.italic)
end

local function _fileStem(path)
    return ((path:match("([^/]+)$") or path):gsub("%.[^.]+$", ""))
end

-- Lowercase stems a font packager may have used for the `variant` sibling of
-- `stem` ("Foo-Regular" → "foo-bold", "foo bold", "foobold", …).
local _VARIANT_WORDS = {
    bold       = { "Bold" },
    italic     = { "Italic" },
    bolditalic = { "BoldItalic", "Bold Italic", "Bold-Italic" },
}
local function _siblingStems(stem, variant)
    local out = {}
    for _i, word in ipairs(_VARIANT_WORDS[variant]) do
        if stem:match("[Rr]egular") then
            out[#out + 1] = stem:gsub("[Rr]egular", word):lower()
        end
        out[#out + 1] = (stem .. "-" .. word):lower()
        out[#out + 1] = (stem .. " " .. word):lower()
        out[#out + 1] = (stem .. word):lower()
    end
    return out
end

-- ── Font list initialisation ──────────────────────────────────────────────

-- Collects the font files that still exist and indexes them for variant
-- lookup, by file stem and by family name plus variant (font metadata).
-- Returns the set of existing paths.
local function _scanFontFiles(FontList, lfs)
    local path_set = {}
    local info_of  = FontList.fontinfo or {}
    _by_stem, _by_family, _variant_cache = {}, {}, {}
    for _i, p in ipairs(FontList.fontlist) do
        -- Verify the file still exists on disk, as FontList caches paths across restarts.
        if not lfs or lfs.attributes(p, "mode") == "file" then
            path_set[p] = true
            local stem = _fileStem(p):lower()
            if not _by_stem[stem] then _by_stem[stem] = p end
            local info = info_of[p] and info_of[p][1]
            if info and info.name then
                local key = info.name .. "\0" .. _variantName(info.bold == true, info.italic == true)
                if not _by_family[key] then _by_family[key] = p end
            end
        end
    end
    return path_set
end

-- Builds _font_files, _replaced and the variant index.
local function _initIndex()
    SUIFonts.registerFiles()
    local Font     = _reqFont()
    local FontList = _reqFontList()
    if not (Font and FontList) then
        logger.warn("simpleui/style: font modules unavailable")
        return
    end

    _font_files = _scanFontFiles(FontList, _reqLFS())

    -- Record which Font.fontmap slots map to the two built-in Noto variants
    -- so we know exactly which entries to overwrite on apply.
    local type_font = {
        ["NotoSans-Regular.ttf"] = "regular",
        ["NotoSans-Bold.ttf"]    = "bold",
    }
    for slot, font_file in pairs(Font.fontmap) do
        local typ = type_font[font_file]
        if typ then _replaced[slot] = typ end
    end
    SUIFonts.scheduleEngineWarm()
end

-- Indexes the installed font files, once. Leaves crengine to start later, while
-- idle.
local function _ensureIndex()
    if _font_files ~= nil then return end
    _font_files, _replaced = {}, {}
    local ok, err = pcall(_initIndex)
    if not ok then logger.warn("simpleui/style: _initIndex error:", err) end
end

-- Builds _font_list and _fonts from the families crengine lists.
local function _initFonts()
    _ensureIndex()
    SUIFonts.register()
    _font_list = {}
    _fonts     = {}
    local cre  = _reqCRE()
    if not cre then
        logger.warn("simpleui/style: font modules unavailable, font picker disabled")
        return
    end

    -- Keep only the families whose file is installed.
    for _, name in ipairs(cre.getFontFaces()) do
        local path_regular = cre.getFontFaceFilenameAndFaceIndex(name)
        if path_regular and _font_files[path_regular] then
            table.insert(_font_list, name)
            _fonts[name] = { regular = path_regular }
        end
    end

    logger.dbg("simpleui/style: font list built,", #_font_list, "faces")
end

-- Ensures the family list is built. Starts crengine.
-- Wrapped in pcall internally so any unexpected error leaves the caches in a
-- safe (empty) state instead of propagating to the caller.
local function _ensureFonts()
    if _font_list ~= nil then return end
    local ok, err = pcall(_initFonts)
    if not ok then
        logger.warn("simpleui/style: _initFonts error:", err)
        _font_list    = _font_list    or {}
        _fonts        = _fonts        or {}
    end
end

-- Regular file of the installed family `name`, or nil. Only families that are
-- not bundled with the plugin need crengine to be found.
local function _regularFile(name)
    _ensureIndex()
    local bundled = SUIFonts.bundledFile(name)
    if bundled and _font_files[bundled] then return bundled end
    _ensureFonts()
    return _fonts[name] and _fonts[name].regular
end

-- Face of the font file `file` at `size`, or nil when it cannot be loaded.
local function fileFace(file, size)
    local Font = _reqFont()
    if not (file and Font) then return nil end
    local ok, face = pcall(Font.getFace, Font, file, size)
    return ok and face or nil
end

-- Regular-weight face of the installed family `name` at `size`, or nil when
-- the family is unknown or cannot be loaded. Requires _ensureFonts().
local function familyFace(name, size)
    local entry = _fonts and _fonts[name]
    return entry and fileFace(entry.regular, size) or nil
end

-- Font file of the bold/italic variant of `file`, or nil when its family does
-- not ship one. Matches by file-name convention first, then by the family
-- name and style flags in the font metadata. Requires _ensureIndex().
local function variantFile(file, bold, italic)
    local variant = _variantName(bold, italic)
    local key     = file .. "\0" .. variant
    local hit     = _variant_cache[key]
    if hit ~= nil then return hit or nil end

    local found
    for _i, stem in ipairs(_siblingStems(_fileStem(file), variant)) do
        found = _by_stem[stem]
        if found then break end
    end
    if not found then
        local FontList = _reqFontList()
        local info     = FontList and FontList.fontinfo and FontList.fontinfo[file]
        local family   = info and info[1] and info[1].name
        found = family and _by_family[family .. "\0" .. variant]
    end
    _variant_cache[key] = found or false
    return found
end

-- ── Apply ────────────────────────────────────────────────────────────────

-- Refreshes the class-level font face defaults on KOReader's TitleBar widget.
--
-- TitleBar (ui/widget/titlebar.lua) evaluates Font:getFace("smalltfont") etc.
-- at require()-time as default field values in the OverlapGroup:extend{} table.
-- After _applyFont() updates Font.fontmap, those frozen face objects still point
-- to the old NotoSans paths, so every new TitleBar instance inherits the wrong
-- font regardless of the fontmap change.
--
-- Fix: after updating fontmap, call Font:getFace() again for each frozen slot
-- to get a face object bound to the new path, and overwrite the class default.
-- Safe to call even if titlebar.lua was never required (pcall + check).
local function _refreshTitleBarFaces()
    local ok_tb, TitleBar = pcall(require, "ui/widget/titlebar")
    if not ok_tb or not TitleBar then return end
    local Font = _reqFont()
    if not Font then return end
    -- These are the four slots frozen as class-level defaults in TitleBar.
    -- Re-fetching them forces Font to resolve the new fontmap path and cache
    -- a face under the new hash, then we replace the class default.
    local slots = {
        { field = "title_face_fullscreen",     face = "smalltfont"     },
        { field = "title_face_not_fullscreen", face = "x_smalltfont"   },
        { field = "subtitle_face",             face = "xx_smallinfofont"},
        { field = "info_text_face",            face = "x_smallinfofont" },
    }
    for _, s in ipairs(slots) do
        local ok_f, face = pcall(Font.getFace, Font, s.face)
        if ok_f and face then
            TitleBar[s.field] = face
        end
    end
end

-- Makes Font:getFace() treat `bold` as the real bold of `regular`, so bold
-- text drawn with the regular face is not emboldened a second time. Pairs
-- KOReader or the bundled family already registered are left untouched.
local function _linkBoldVariant(Font, regular, bold)
    if bold == regular or Font.bold_font_variant[regular] then return end
    Font.bold_font_variant[regular] = bold
    Font.regular_font_variant[bold] = regular
    _linked_bold[regular] = bold
end

-- Writes the chosen font paths into Font.fontmap.
local function _applyFont(name)
    local Font = _reqFont()
    if not Font then return end
    if not SUISettings:isTrue(_FONT_KEY_ENABLED) then return end
    local regular = _regularFile(name)
    if not regular then return end
    local bold    = variantFile(regular, true, false) or regular
    _saved_fontmap = _saved_fontmap or {}
    for slot, typ in pairs(_replaced) do
        if _saved_fontmap[slot] == nil then _saved_fontmap[slot] = Font.fontmap[slot] end
        Font.fontmap[slot] = typ == "bold" and bold or regular
    end
    _linkBoldVariant(Font, regular, bold)
    logger.dbg("simpleui/style: UI font applied →", name)
    -- Refresh TitleBar class defaults so new instances use the updated font.
    _refreshTitleBarFaces()
end

--- Restore the saved font preference.  Called from main.lua at plugin init.
function M.applyUIFont()
    if not SUISettings:isTrue(_FONT_KEY_ENABLED) then return end
    local name = SUISettings:get(_FONT_KEY_NAME) or _FONT_DEFAULT
    if _regularFile(name) then
        _applyFont(name)
    elseif name == SUIFonts.FAMILY then
        -- The bundled family ships with the plugin: keep the setting so the
        -- next start retries instead of switching the font off for good.
        logger.warn("simpleui/style: bundled UI font unavailable, using the default font")
    else
        logger.warn("simpleui/style: active UI font not found on disk, disabling custom font:", name)
        SUISettings:set(_FONT_KEY_ENABLED, false)
    end
end

-- Restores the Font.fontmap slots and variant links written by _applyFont(),
-- so new widgets use the system font again.
local function _restoreFontmap()
    local Font = _reqFont()
    if Font and _saved_fontmap then
        for slot, file in pairs(_saved_fontmap) do
            Font.fontmap[slot] = file
        end
        for regular, bold in pairs(_linked_bold) do
            Font.bold_font_variant[regular] = nil
            Font.regular_font_variant[bold] = nil
        end
        _refreshTitleBarFaces()
    end
    _saved_fontmap, _linked_bold = nil, {}
end

-- Offers a restart so the new UI font applies everywhere.
local function askFontRestart()
    local text = _("Restart to fully apply the UI font change.")
    if Device:canRestart() then
        require("features/dialogs/sui_dialogs").askRestart{ text = text }
    else
        require("infra/sui_core").Notify.toast(text)
    end
end

-- ── Menu builder ─────────────────────────────────────────────────────────

--- Returns the sub_item_table for Style ▸ UI Font.
--- Never throws: any internal error is caught and surfaced as a disabled
--- "unavailable" entry so the menu always opens.
function M.makeFontMenuItems()
    local ok_ef, err_ef = pcall(_ensureFonts)
    if not ok_ef then
        logger.warn("simpleui/style: makeFontMenuItems – _ensureFonts error:", err_ef)
        _font_list = _font_list or {}
        _fonts     = _fonts     or {}
    end
    local UIManager = _reqUIManager()

    local function _isEnabled()
        return SUISettings:isTrue(_FONT_KEY_ENABLED)
    end
    local function _currentName()
        return SUISettings:get(_FONT_KEY_NAME) or _FONT_DEFAULT
    end

    local items = {}

    -- ── Toggle: enable custom font ────────────────────────────────────────
    items[#items + 1] = {
        text         = _("Enable custom UI font"),
        checked_func = _isEnabled,
        callback     = function()
            local new_val = not _isEnabled()
            SUISettings:set(_FONT_KEY_ENABLED, new_val)
            if new_val then _applyFont(_currentName()) else _restoreFontmap() end
            askFontRestart()
        end,
    }

    -- ── One entry per available font face ────────────────────────────────
    if #_font_list == 0 then
        items[#items + 1] = {
            text    = _("No fonts found."),
            enabled_func = function() return false end,
            callback     = function() end,
        }
    else
        for _k, name in ipairs(_font_list) do
            local _name = name   -- upvalue capture
            items[#items + 1] = {
                text_func = function()
                    local label = _name
                    if _fonts[_name] and not variantFile(_fonts[_name].regular, true, false) then
                        label = label .. "  (no bold)"
                    end
                    if _isEnabled() and _name == _currentName() then
                        label = "\u{2713}  " .. label
                    end
                    return label
                end,
                -- Hide this entry in SUIWindow until the custom-font toggle is on.
                sui_hidden = function() return not _isEnabled() end,
                -- Render the menu entry in that font face when supported.
                font_func = function(size) return familyFace(_name, size) end,
                -- Grey-out the currently selected entry.
                enabled_func = function()
                    return not (_isEnabled() and _name == _currentName())
                end,
                keep_menu_open = true,
                callback = function()
                    SUISettings:set(_FONT_KEY_NAME, _name)
                    SUISettings:set(_FONT_KEY_ENABLED, true)
                    _applyFont(_name)
                    askFontRestart()
                end,
            }
        end
    end

    return items
end

-- ── Per-element font families ────────────────────────────────────────────

-- Font files tried for each variant, best first: { bold, italic, synthetic
-- bold }. Slant cannot be synthesised, so without an italic file the text
-- renders upright; a missing bold file is emboldened by the text widget.
local _FALLBACKS = {
    bold       = { { true,  false, false } },
    italic     = { { false, true,  false } },
    bolditalic = { { true,  true,  false }, { false, true,  true }, { true, false, false } },
}

--- Face of `family` drawn in `variant` ("regular" | "bold" | "italic" |
--- "bolditalic") at `size`, plus whether the text widget must still embolden
--- it (no bold file exists). A nil/empty family, or one that is no longer
--- installed, resolves against the default UI font.
function M.getStyledFace(family, size, variant)
    local Font = _reqFont()
    local flags = _VARIANT_FLAGS[variant] or _VARIANT_FLAGS.regular
    local has_family = family and family ~= ""
    if has_family then
        _ensureFonts()
    elseif flags.bold or flags.italic then
        _ensureIndex()
    end

    local base = has_family and _fonts[family] and _fonts[family].regular or nil
    local from = base or Font.fontmap[M.FACE_REGULAR]
    for _i, step in ipairs(_FALLBACKS[_variantName(flags.bold, flags.italic)] or {}) do
        local file = from and variantFile(from, step[1], step[2])
        local face = fileFace(file, size)
        if face then return face, step[3] end
    end
    return fileFace(base, size) or Font:getFace(M.FACE_REGULAR, size), flags.bold
end

--- Face and emboldening flag of a text element drawn in `style` (the
--- { family, variant } table of Config.getTextStyle) at `size`. `add_bold`
--- adds bold to the chosen variant, for text that is emphasised by design.
function M.getTextFace(style, size, add_bold)
    local variant = add_bold and M.emphasize(style.variant) or style.variant
    return M.getStyledFace(style.family, size, variant)
end

--- Colour of a text element: the palette colour its style chose when `palette`
--- (see ModuleChrome.palette) offers it, else `default`.
function M.textColor(style, palette, default)
    return style.color and palette and palette[style.color] or default
end

--- True when `family` (nil = default UI font) can draw `variant` faithfully.
--- Bold is always available (emboldened when the family has no bold file);
--- slant needs an italic file.
function M.supportsVariant(family, variant)
    local flags = _VARIANT_FLAGS[variant]
    if not (flags and flags.italic) then return true end
    _ensureFonts()
    local entry = family and _fonts[family]
    local from  = entry and entry.regular or _reqFont().fontmap[M.FACE_REGULAR]
    return from ~= nil and (variantFile(from, flags.bold, true) or variantFile(from, false, true)) ~= nil
end

--- Real line height of `face` in pixels (ascender + descender), as a
--- TextWidget would measure it. Falls back to an estimate from the point
--- size when the font engine cannot answer.
function M.faceHeight(face)
    if face.ftsize then
        local ok, h = pcall(function() return face.ftsize:getHeightAndAscender() end)
        if ok and h then return math.ceil(h) end
    end
    return math.ceil(face.size * 1.8)
end

--- Line height to reserve for text of `size` drawn in `style`: the measured
--- face height, or `nominal` for the default regular face.
function M.lineReserve(style, size, nominal)
    if not style.family and style.variant == "regular" then return nominal end
    return M.faceHeight((M.getTextFace(style, size)))
end

--- Vertical shift in pixels (positive = down) that moves the drawn glyphs of
--- `text` to the centre of their line box. Faces differ in how they place
--- glyphs inside the line box, so centring the box alone can leave the text
--- visibly off-centre. Returns 0 when the font engine cannot answer.
function M.inkCentreShift(face, text, bold)
    local ok, shift = pcall(function()
        local line_h, ascender = face.ftsize:getHeightAndAscender()
        local ink = RenderText:sizeUtf8Text(0, nil, face, text, false, bold)
        local ink_centre = ascender + (ink.y_bottom - ink.y_top) / 2
        return math.floor(line_h / 2 - ink_centre + 0.5)
    end)
    return ok and shift or 0
end

--- Radio items to pick a font family: "Default" (clears the choice) followed
--- by every installed family, each drawn in its own face.
---   get()      → chosen family name, or nil for the default
---   set(name)  → persists the choice (nil clears it)
---   refresh()  → repaints whatever displays the choice
function M.makeFamilyMenuItems(get, set, refresh)
    _ensureFonts()
    local function isDefault()
        local chosen = get()
        return chosen == nil or _fonts[chosen] == nil
    end
    local function pick(name)
        return function()
            set(name)
            refresh()
        end
    end

    local items = {
        {
            text           = _("Default"),
            radio          = true,
            keep_menu_open = true,
            checked_func   = isDefault,
            callback       = pick(nil),
        },
    }
    for _i, name in ipairs(_font_list) do
        local family = name   -- upvalue capture
        items[#items + 1] = {
            text           = family,
            radio          = true,
            keep_menu_open = true,
            checked_func   = function() return get() == family end,
            font_func      = function(size) return familyFace(family, size) end,
            callback       = pick(family),
        }
    end
    return items
end

local _VARIANT_LABELS = {
    regular    = function() return _("Regular")     end,
    bold       = function() return _("Bold")        end,
    italic     = function() return _("Italic")      end,
    bolditalic = function() return _("Bold italic") end,
}

--- Translated name of `variant`.
function M.variantLabel(variant)
    return (_VARIANT_LABELS[variant] or _VARIANT_LABELS.regular)()
end

--- Radio items to pick a text variant, one per M.VARIANTS entry. Variants the
--- family cannot draw are greyed out.
---   opts.get()      → chosen variant
---   opts.set(v)     → persists the choice
---   opts.refresh()  → repaints whatever displays the choice
---   opts.family()   → family the variant applies to (nil = default UI font)
---   opts.default    → variant marked as the default
function M.makeVariantMenuItems(opts)
    local items = {}
    for _i, variant in ipairs(M.VARIANTS) do
        local v = variant   -- upvalue capture
        items[#items + 1] = {
            text_func      = function()
                local label = M.variantLabel(v)
                if v == opts.default then label = label .. "  (" .. _("Default") .. ")" end
                return label
            end,
            radio          = true,
            keep_menu_open = true,
            checked_func   = function() return opts.get() == v end,
            enabled_func   = function() return M.supportsVariant(opts.family(), v) end,
            callback       = function()
                opts.set(v)
                opts.refresh()
            end,
        }
    end
    return items
end

-- ---------------------------------------------------------------------------
-- Icon Packs
-- ---------------------------------------------------------------------------

local function _isIconFile(fname)
    return fname:match("%.[Ss][Vv][Gg]$") ~= nil
        or fname:match("%.[Pp][Nn][Gg]$") ~= nil
end

-- Maps icon-pack filename identifiers to internal action ids when they differ.
-- "sui_action_library.svg" is the public icon name for the "home" (Library) action.
local _ICON_ID_ALIAS = { library = "home", settings = "sui_settings" }

local function _filenameToKey(fname)
    local stem = fname:match("^(.+)%.[^%.]+$") or fname
    for _, s in ipairs(M.SLOTS) do
        if s.id == stem then return "simpleui_sysicon_" .. stem, "sysicon" end
    end
    local action_id = stem:match("^sui_action_(.+)$")
    if action_id then
        local internal_id = _ICON_ID_ALIAS[action_id] or action_id
        if require("infra/sui_config").ACTION_BY_ID[internal_id]
            or require("features/sui_quickactions").isIconVariant(internal_id) then
            return "simpleui_action_" .. internal_id .. "_icon", "action"
        end
    end
    return nil, nil
end

function M.getPacksDir()
    local ok, DS = pcall(require, "datastorage")
    if not ok or not DS then return nil end
    local lfs = require("libs/libkoreader-lfs")
    local dir = DS:getSettingsDir() .. "/simpleui/sui_icons/packs"
    if lfs.attributes(dir, "mode") ~= "directory" then
        lfs.mkdir(dir)
    end
    return dir
end

local function _loadManifest(pack_dir)
    local lfs = require("libs/libkoreader-lfs")
    local path = pack_dir .. "/pack.lua"
    if lfs.attributes(path, "mode") ~= "file" then return {} end
    local ok, data = pcall(dofile, path)
    if ok and type(data) == "table" then return data end
    logger.warn("sui_style: invalid pack.lua in", pack_dir)
    return {}
end

function M.listPacks()
    local dir = M.getPacksDir()
    if not dir then return {} end
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(dir, "mode") ~= "directory" then return {} end

    local packs = {}
    for fname in lfs.dir(dir) do
        if fname ~= "." and fname ~= ".." then
            local full = dir .. "/" .. fname
            local attr = lfs.attributes(full)
            if attr then
                if attr.mode == "directory" then
                    local has_icon = false
                    for f2 in lfs.dir(full) do
                        if _isIconFile(f2) then has_icon = true; break end
                    end
                    if has_icon then
                        local manifest = _loadManifest(full)
                        packs[#packs + 1] = {
                            name   = (type(manifest.name) == "string" and manifest.name ~= "") and manifest.name or fname,
                            path   = full,
                            is_zip = false,
                        }
                    end
                end
            end
        end
    end
    table.sort(packs, function(a, b) return a.name:lower() < b.name:lower() end)
    return packs
end

local function _applyFromDir(pack_dir)
    local lfs = require("libs/libkoreader-lfs")
    local manifest  = _loadManifest(pack_dir)
    local file_map  = (type(manifest.map) == "table") and manifest.map or {}
    local result    = { applied = 0, skipped = 0, errors = 0 }
    local done_keys = {}

    for slot_id, rel_fname in pairs(file_map) do
        local settings_key = _filenameToKey(slot_id)
        if settings_key then
            local full_path    = pack_dir .. "/" .. rel_fname
            if lfs.attributes(full_path, "mode") == "file" then
                SUISettings:set(settings_key, full_path)
                done_keys[settings_key] = true
                result.applied = result.applied + 1
            else
                result.errors = result.errors + 1
            end
        else
            result.errors = result.errors + 1
        end
    end

    pcall(function()
        for fname in lfs.dir(pack_dir) do
            if fname ~= "." and fname ~= ".." and _isIconFile(fname) then
                local settings_key = _filenameToKey(fname)
                if settings_key then
                    if not done_keys[settings_key] then
                        local full_path = pack_dir .. "/" .. fname
                        if lfs.attributes(full_path, "mode") == "file" then
                            SUISettings:set(settings_key, full_path)
                            done_keys[settings_key] = true
                            result.applied = result.applied + 1
                        else
                            result.errors = result.errors + 1
                        end
                    end
                else
                    result.skipped = result.skipped + 1
                end
            end
        end
    end)
    return result
end

function M.installZip(zip_path)
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(zip_path, "mode") ~= "file" then return nil, _("File not found: ") .. tostring(zip_path) end
    local ok_arc, Archiver = pcall(require, "ffi/archiver")
    if not ok_arc or not Archiver then return nil, _("ffi/archiver not available in this KOReader version") end
    local packs_dir = M.getPacksDir()
    if not packs_dir then return nil, _("Could not determine packs folder") end
    local arc = Archiver.Reader:new()
    if not arc:open(zip_path) then return nil, _("Could not open zip (invalid format or corrupted)") end
    local root_prefix = nil
    for entry in arc:iterate() do
        if entry.mode == "file" then
            local first_seg = entry.path:match("^([^/]+)/")
            if first_seg then
                if root_prefix == nil then root_prefix = first_seg
                elseif root_prefix ~= first_seg then root_prefix = false; break end
            else
                root_prefix = false; break
            end
        end
    end
    local zip_stem  = zip_path:match("([^/\\]+)%.[Zz][Ii][Pp]$") or "pack"
    local pack_name = (root_prefix and root_prefix ~= "") and root_prefix or zip_stem
    local dest_dir  = packs_dir .. "/" .. pack_name
    if lfs.attributes(dest_dir, "mode") ~= "directory" then lfs.mkdir(dest_dir) end
    local n_extracted = 0
    for entry in arc:iterate() do
        if entry.mode == "file" then
            local rel = entry.path
            if root_prefix and root_prefix ~= "" then
                local stripped = rel:match("^" .. root_prefix .. "/(.+)$")
                if stripped then rel = stripped else goto continue_entry end
            end
            if not rel:match("/") and rel ~= "" then
                if _isIconFile(rel) or rel == "pack.lua" then
                    arc:extractToPath(entry.path, dest_dir .. "/" .. rel)
                    n_extracted = n_extracted + 1
                end
            end
        end
        ::continue_entry::
    end
    return pack_name, dest_dir
end

function M.applyPack(pack_path)
    local lfs = require("libs/libkoreader-lfs")
    if not pack_path then return nil, _("pack_path not provided") end
    local attr = lfs.attributes(pack_path)
    if not attr then return nil, _("Path does not exist: ") .. tostring(pack_path) end
    local pack_dir
    if attr.mode == "directory" then
        pack_dir = pack_path
    elseif attr.mode == "file" and pack_path:lower():match("%.zip$") then
        local _name, dest_or_err = M.installZip(pack_path)
        if not _name then return nil, _("Error extracting zip: ") .. tostring(dest_or_err) end
        pack_dir = dest_or_err
    else
        return nil, _("Unsupported format (use a folder or a .zip file)")
    end
    if lfs.attributes(pack_dir, "mode") ~= "directory" then return nil, _("Pack folder not accessible: ") .. tostring(pack_dir) end
    return _applyFromDir(pack_dir)
end

return M
