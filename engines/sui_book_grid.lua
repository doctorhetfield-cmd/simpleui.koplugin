-- sui_book_grid.lua — Simple UI
-- Shared factory for "cover grid with progress" modules (1 row by
-- default, up to 3 rows x 4-6 columns when spec.grid = true).
--
-- Two API layers:
--   1. GridRenderer.build/getHeight/updateCovers/updateStats — low-level
--      primitives (used internally by makeModule; exposed for advanced
--      cases).
--   2. GridRenderer.makeModule(spec) — high-level factory: takes a
--      declarative table and returns a complete `M` module (build, getHeight,
--      updateCovers, updateStats, getMenuItems), ready to be exported by a
--      sui_module_*.lua file and registered in sui_moduleregistry.lua.
--
-- Consumers (via GridRenderer.makeModule):
--   • sui_module_recent.lua      (Recent Books)
--   • sui_module_new_books.lua   (New Books)
--   • sui_module_tbr.lua         (TBR — data/API layer + row module in the same
--     file; spec.grid = true)
--   • sui_module_feat_coll.lua   (Featured Collection, instantiable; spec.grid = true)
--   • sui_module_library.lua     (Flat Library — recursive scan of the whole
--     library, not a curated subset; spec.grid = true)
--   • sui_module_collections.lua (Collections — one cell per collection, via
--     spec.renderCell, instead of one cell per book; spec.grid = true)
--   • sui_module_tab_grid.lua    (Tabbed Grid, instantiable — the source changes
--     with the active tab, via spec.getSource; no section label)
--
-- Not a registry module (no top-level M.id / M.build) — a pure library.
--
-- Settings keys used (all prefixed by ctx.pfx .. id .. "_"):
--   progress_style, grid_rows, grid_cols (only when
--   spec.grid = true — see makeModule), badge_pages, badge_series,
--   badge_new_mode, badge_scale, badge_color_<pages|series|new|progress>.
--   Legacy keys read once for migration, then superseded: show_progress,
--   show_text, show_overlay, badge_progress, badge_new (→ progress_style/
--   badge_new_mode — see _migrateProgressStyle/getBadgeNewMode).

local ffiUtil         = require("ffi/util")
local T               = ffiUtil.template
local util            = require("util")
local FrameContainer  = require("ui/widget/container/framecontainer")
local Geom            = require("ui/geometry")
local GestureRange    = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local InputContainer  = require("ui/widget/container/inputcontainer")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local OverlapGroup    = require("infra/sui_overlap_group")
local CenterContainer = require("ui/widget/container/centercontainer")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local _ = require("infra/sui_i18n").translate

local Config      = require("infra/sui_config")
local BookStatus  = require("infra/sui_book_status")
local Focus       = require("engines/sui_focus")
local PageNav     = require("engines/sui_page_nav")
local SectionLabel = require("engines/sui_section_label")
local PageState    = SectionLabel.PageState
local UI          = require("infra/sui_core")
local SUISettings = require("infra/sui_store")
local SUIStyle    = require("features/sui_style")
local Text        = require("infra/sui_text")
local SUIWallpaper = require("features/sui_wallpaper")
local Chrome      = require("features/sui_module_chrome")
local PAD    = UI.PAD

local _BASE_RB_PCT_FS = SUIStyle.FS_DETAIL  -- 15: "XX% Read" label font size

local GridRenderer = {}

-- Every ctx[cache_key] name used by a row module's file-list cache (see
-- build() below), registered by makeModule() as each module is defined.
-- Backs GridRenderer.clearRowCaches(ctx).
GridRenderer._known_row_cache_keys = {}

-- Declares ctx[cache_key] as a cached file list for clearRowCaches to drop.
function GridRenderer.registerRowCache(cache_key)
    GridRenderer._known_row_cache_keys[cache_key] = true
end

-- One-shot: legacy item_label_scale → text-style scale for element "label".
local function _migrateLabelTextScale(id, pfx)
    local key = (pfx or "simpleui_hs_") .. id .. "_item_label_scale"
    local raw = SUISettings:get(key)
    if raw == nil then return end
    local n = tonumber(raw)
    if n then
        local tkey = (pfx or "simpleui_hs_") .. id .. "_text_scale_label"
        if SUISettings:get(tkey) == nil then
            Config.setTextStyleScale(n, id, "label", pfx)
        end
    end
    SUISettings:del(key)
end


local _SH = nil
local function getSH()
    if not _SH then
        local ok, m = pcall(require, "modules/sui_module_books_shared")
        if ok and m then _SH = m end
    end
    return _SH
end

-- Badge-drawing primitives (bookmark, rounded-rect, ribbon), shared with the
-- file-manager Library grid (sui_foldercovers.lua) so both grids render
-- badges identically.
local _CoverWidgets = nil
local function getCoverWidgets()
    if not _CoverWidgets then
        local ok, m = pcall(require, "features/library/sui_cover_widgets")
        if ok and m then _CoverWidgets = m end
    end
    return _CoverWidgets
end

-- The cover elements registry (features/sui_cover_elements) is the source of
-- truth for the default badge COLOR (Style → Covers → Badges menu).
-- Book-grid modules fall back to the same getters instead of keeping a
-- parallel settings tree, unless overridden per module instance (see
-- GridRenderer.getBadgeColor). Badge SIZE is a separate, independent
-- per-module-instance setting — see GridRenderer.getBadgeScale below; it
-- does not read from the registry. What to show (per module) is likewise a
-- separate concern — see showBadgePages/Series/getBadgeNewMode and
-- GridRenderer.getProgressStyle below.
local CoverElements = require("features/sui_cover_elements")

-- ---------------------------------------------------------------------------
-- Settings accessors — generic, namespaced by opts.id
--
-- Toggles accept an optional "mode" (3rd parameter):
--   "on"  / "off"            — default value, user can change it
--   "locked_on"/"locked_off" — fixed, no settings read, no menu item
-- Omitting the mode is equivalent to "off".
-- ---------------------------------------------------------------------------
local function _toggleDefault(mode) return mode == "on" or mode == "locked_on" end
local function _toggleLocked(mode)  return mode == "locked_on" or mode == "locked_off" end

-- ---------------------------------------------------------------------------
-- Progress style — single enum for how a cell shows reading progress.
--
-- Values: "none" | "bar" | "text" | "bar_text" | "overlay" | "badge"
--   bar      — progress bar below the cover
--   text     — "XX% Read" label below the cover
--   bar_text — both of the above
--   overlay  — round percentage overlay centered on the cover
--   badge    — Library-style bookmark badge, top-right corner
--
-- spec_cfg (module-level, from makeModule's spec.progress_style):
--   default  string?  used when nothing is stored yet, and as the fallback
--            when a stored value is invalid or not in `allowed`. Defaults
--            to "bar_text".
--   locked   string?  when set, the module always uses this exact style and
--            GridRenderer.makeModule's menu shows no picker at all.
--   allowed  { string, ... }?  narrows which styles the menu offers (e.g. a
--            module that never wants "overlay"). nil = all six. Ignored
--            when `locked` is set.
-- ---------------------------------------------------------------------------
GridRenderer.PROGRESS_STYLES = { "none", "bar", "text", "bar_text", "overlay", "badge" }
local _PROGRESS_STYLE_SET = {}
for _, v in ipairs(GridRenderer.PROGRESS_STYLES) do _PROGRESS_STYLE_SET[v] = true end

-- One-shot migration from the four legacy boolean keys (show_overlay,
-- badge_progress, show_progress, show_text) to the single progress_style
-- key. Returns nil when none of the legacy keys were ever written for this
-- pfx/id, so a fresh module instance falls through to spec_cfg.default
-- instead of getting "none" written into its settings. When more than one
-- legacy flag was on at once, priority is overlay > badge > bar/text.
local function _migrateProgressStyle(pfx, id)
    local show_overlay   = SUISettings:readSetting(pfx .. id .. "_show_overlay")
    local badge_progress = SUISettings:readSetting(pfx .. id .. "_badge_progress")
    local show_progress  = SUISettings:readSetting(pfx .. id .. "_show_progress")
    local show_text      = SUISettings:readSetting(pfx .. id .. "_show_text")
    if show_overlay == nil and badge_progress == nil and show_progress == nil and show_text == nil then
        return nil
    end
    if show_overlay == true then return "overlay" end
    if badge_progress == true then return "badge" end
    local p, t = show_progress == true, show_text == true
    if p and t then return "bar_text"
    elseif p then return "bar"
    elseif t then return "text"
    else return "none" end
end

-- True when `progress_style` prints the percentage under the cover.
function GridRenderer.progressDrawsText(progress_style)
    return progress_style == "text" or progress_style == "bar_text"
end

function GridRenderer.getProgressStyle(pfx, id, spec_cfg)
    spec_cfg = spec_cfg or {}
    if spec_cfg.locked then return spec_cfg.locked end
    local default_style = spec_cfg.default or "bar_text"
    local key = pfx .. id .. "_progress_style"
    local v = SUISettings:readSetting(key)
    if v == nil then
        local migrated = _migrateProgressStyle(pfx, id)
        if migrated then
            SUISettings:saveSetting(key, migrated)
            return migrated
        end
        return default_style
    end
    if not _PROGRESS_STYLE_SET[v] then return default_style end
    if spec_cfg.allowed then
        local ok = false
        for _, a in ipairs(spec_cfg.allowed) do if a == v then ok = true; break end end
        if not ok then return default_style end
    end
    return v
end

function GridRenderer.setProgressStyle(pfx, id, style)
    if not _PROGRESS_STYLE_SET[style] then return end
    SUISettings:saveSetting(pfx .. id .. "_progress_style", style)
end

-- ---------------------------------------------------------------------------
-- Library-style corner badges: Pages, Series index, New book. (Progress is
-- one of the progress_style values above, not a separate badge toggle.)
-- Same "on"/"off"/"locked_on"/"locked_off" convention as elsewhere in this
-- file — opts.badges = { pages=mode, series=mode, new=mode } in makeModule's
-- spec, or per-call to GridRenderer.build().
-- ---------------------------------------------------------------------------
function GridRenderer.showBadgePages(pfx, id, mode)
    if _toggleLocked(mode) then return _toggleDefault(mode) end
    local v = SUISettings:readSetting(pfx .. id .. "_badge_pages")
    if v == nil then return _toggleDefault(mode) end
    return v == true
end
function GridRenderer.showBadgeSeries(pfx, id, mode)
    if _toggleLocked(mode) then return _toggleDefault(mode) end
    local v = SUISettings:readSetting(pfx .. id .. "_badge_series")
    if v == nil then return _toggleDefault(mode) end
    return v == true
end

-- "New" badge mode: "none" | "badge" (rounded rectangle) | "ribbon"
-- (diagonal corner ribbon) — same two visual styles as the Style New Book
-- badge Type picker (features/sui_cover_elements.lua), reusing the same
-- ribbon-drawing code
-- (features/library/sui_cover_widgets.lua's CoverWidgets.paintCornerRibbon
-- via CoverWidgets.buildCornerRibbonWidget).
--
-- `mode` here is still the module spec's "on"/"off"/"locked_on"/
-- "locked_off" convention (badges_cfg.new in makeModule's spec): it only
-- decides the DEFAULT/lock, same as showBadgePages/showBadgeSeries above.
-- locked_on/locked_off lock fully to "badge"/"none"; on/off just set which
-- style the per-instance Type picker defaults to.
GridRenderer.NEW_BADGE_MODES = { "none", "badge", "ribbon" }
local _NEW_BADGE_MODE_SET = {}
for _, v in ipairs(GridRenderer.NEW_BADGE_MODES) do _NEW_BADGE_MODE_SET[v] = true end

function GridRenderer.getBadgeNewMode(pfx, id, mode)
    if _toggleLocked(mode) then
        return _toggleDefault(mode) and "badge" or "none"
    end
    local key = pfx .. id .. "_badge_new_mode"
    local v = SUISettings:readSetting(key)
    if v == nil then
        -- One-shot migration from the legacy boolean _badge_new key, which
        -- only ever meant "badge".
        local legacy = SUISettings:readSetting(pfx .. id .. "_badge_new")
        if legacy ~= nil then
            local migrated = (legacy == true) and "badge" or "none"
            SUISettings:saveSetting(key, migrated)
            return migrated
        end
        return _toggleDefault(mode) and "badge" or "none"
    end
    if not _NEW_BADGE_MODE_SET[v] then return _toggleDefault(mode) and "badge" or "none" end
    return v
end

function GridRenderer.setBadgeNewMode(pfx, id, v)
    if not _NEW_BADGE_MODE_SET[v] then return end
    SUISettings:saveSetting(pfx .. id .. "_badge_new_mode", v)
end

-- ---------------------------------------------------------------------------
-- Per-badge color override — same idea as the Style default per-badge color
-- (features/sui_cover_elements.lua), but scoped to one module instance
-- instead of global. nil (never set, or cleared via
-- setBadgeColor(pfx, id, key, nil) — "Follow Style") falls back to the
-- Style default from the cover elements registry.
-- badge_key: "pages" | "series" | "new" | "progress"
-- ---------------------------------------------------------------------------
function GridRenderer.getBadgeColorOverride(pfx, id, badge_key)
    return SUIStyle.badgeChoice(SUISettings:readSetting(pfx .. id .. "_badge_color_" .. badge_key))
end
function GridRenderer.getBadgeColor(pfx, id, badge_key)
    return GridRenderer.getBadgeColorOverride(pfx, id, badge_key)
        or CoverElements.getColor(badge_key)
end
function GridRenderer.setBadgeColor(pfx, id, badge_key, v)
    SUISettings:saveSetting(pfx .. id .. "_badge_color_" .. badge_key, SUIStyle.badgeChoice(v)) -- nil = clear override, follow Style
end

-- ---------------------------------------------------------------------------
-- Book-grid badge SIZE — per-module-instance setting (pfx .. id .. "_badge_
-- scale"), independent from the Library grid's own "Badge Size"
-- (features/sui_cover_elements.lua's getSizePct/setSizePct).
--
-- The user-facing default is 100%, matching the Library's own "Badge Size"
-- control. Module badges render 10% bigger than that baseline by default;
-- this boost is baked into _BG_BADGE_NATIVE_BOOST below and applied on top
-- of the percent, so "100%" always means "this control's own baseline".
-- See SUIStyle.BADGE_SIZE_ADJUST for the separate global size trim applied
-- on top of both this and the Library's own scale.
--
-- Each module instance keeps its own value (Config.badgeScaleKey).
-- ---------------------------------------------------------------------------
local _BG_BADGE_NATIVE_BOOST = 1.1 -- default module-badge boost over the Library baseline

function GridRenderer.getBadgeScale(pfx, id)
    return Config.getBadgeScalePct(id, pfx) / 100 * SUIStyle.BADGE_SIZE_ADJUST * _BG_BADGE_NATIVE_BOOST
end

-- Fixed +20% base-size boost for the "corner badge" family (progress
-- bookmark, pages, series, new-as-rounded-rect) in module-grid renders,
-- applied on top of GridRenderer.getBadgeScale in GridRenderer.applyBadges
-- below. Module-only — the Library grid's own badges are untouched — and
-- excludes the New Book ribbon, which keeps using the plain, unboosted
-- badge_scale. Not user-adjustable: it multiplies on top of whatever
-- percent the user has chosen, so the relative +20% holds at every Badge
-- Size setting.
local _BG_CORNER_BADGE_BASE_BOOST = 1.2

-- ---------------------------------------------------------------------------
-- Grid rows/cols — opt-in via spec.grid (see makeModule below). Rows: 1-3.
-- Cols: 4-6. Defaults (1 row, spec.max_items or 5 cols) reproduce the
-- pre-grid single-row layout exactly, so consumers that don't set
-- spec.grid never see a behaviour change.
-- ---------------------------------------------------------------------------
GridRenderer.GRID_ROWS_MIN = 1
GridRenderer.GRID_ROWS_MAX = 3
GridRenderer.GRID_COLS_MIN = 4
GridRenderer.GRID_COLS_MAX = 6

-- Font size of the "XX% Read" label under the covers. The covers follow the
-- module width, so the label keeps the factor of the columns on a landscape
-- spread laid out larger: it would be truncated.
local function labelFontSize(id, pfx, ctx, lf, style)
    local scale = Config.getModuleScale(id, pfx) * (ctx and ctx.column_factor or lf)
    return math.max(8, math.floor(_BASE_RB_PCT_FS * scale * (style.scale or 1)))
end

-- Extra height reserved below the cover for the active progress bar/label,
-- counting only what's actually drawn. draw_progress/draw_text are
-- module-level settings (not per-book), so the same value applies to every
-- cell in the grid/row. Called identically in build() and getHeight() so
-- the two stay in sync.
local function cellExtraHeight(draw_progress, draw_text, gap1, bar_h, gap2, label_h)
    if not draw_progress and not draw_text then return 0 end
    local extra = gap1
    if draw_progress then extra = extra + bar_h end
    if draw_text then extra = extra + (draw_progress and gap2 or 0) + label_h end
    return extra
end

function GridRenderer.getGridRows(pfx, id, default_rows)
    return Config.readClampedInt(pfx .. id .. "_grid_rows",
        GridRenderer.GRID_ROWS_MIN, GridRenderer.GRID_ROWS_MAX, default_rows or 1)
end
function GridRenderer.getGridCols(pfx, id, default_cols)
    return Config.readClampedInt(pfx .. id .. "_grid_cols",
        GridRenderer.GRID_COLS_MIN, GridRenderer.GRID_COLS_MAX, default_cols or 5)
end
function GridRenderer.setGridRows(pfx, id, n)
    Config.saveClampedInt(pfx .. id .. "_grid_rows", n, GridRenderer.GRID_ROWS_MIN, GridRenderer.GRID_ROWS_MAX)
end
function GridRenderer.setGridCols(pfx, id, n)
    Config.saveClampedInt(pfx .. id .. "_grid_cols", n, GridRenderer.GRID_COLS_MIN, GridRenderer.GRID_COLS_MAX)
end

-- ---------------------------------------------------------------------------
-- resolveBadgeConfig(badges_cfg, pfx, id, show_progress_badge) → cfg | nil
-- applyBadges(cover_widget, bd, fp, cw, ch, cfg) → widget
--
-- resolveBadgeConfig reads every badge setting once per grid build (what to
-- show, per-instance scale and colors) and returns nil when no badge applies
-- to the grid. applyBadges then wraps each cover with its badges from that
-- shared config, without touching settings.
--
-- applyBadges wraps `cover_widget` (already sized cw × ch) with the same
-- corner badges as the file-manager Library grid
-- (features/library/sui_cover_widgets.lua), reusing its drawing primitives so
-- both grids render badges identically. Unlike the Library grid, badges here
-- stay INSIDE the cover's rectangle (the progress bookmark doesn't poke above
-- the top edge), so cell_h stays a plain function of cw/ch with no extra
-- bookkeeping to keep in sync between build() and getHeight().
--
-- Layout (mirrors the Library grid):
--   pages    → bottom-left    series → top-left
--   progress → top-right, OR new → top-right (mutually exclusive: a book
--              can't be both "in progress/finished" and "unread"). New has
--              two visual styles — badge (rounded rect) or ribbon (diagonal
--              corner band) — picked via GridRenderer.getBadgeNewMode,
--              mirroring the Library grid's own New badge Type picker.
--
-- show_progress_badge is passed in explicitly (rather than read from
-- badges_cfg, unlike pages/series/new) because it's derived from the
-- module's single progress_style setting ("badge").
--
-- Color defaults to the Style setting (features/sui_cover_elements.lua, the
-- registry behind the Style → Covers → Badges menu), but each badge can be
-- overridden per module instance via
-- GridRenderer.getBadgeColor/setBadgeColor. Size is likewise per module
-- instance (GridRenderer.getBadgeScale(pfx, id)), independent from every
-- other module and from the Library grid's own badge size.
--
-- applyBadges returns cover_widget unchanged when no badge is applicable to
-- that book — callers don't need to special-case the "nothing to draw" outcome.
-- ---------------------------------------------------------------------------
function GridRenderer.resolveBadgeConfig(badges_cfg, pfx, id, show_progress_badge)
    if not badges_cfg then return nil end
    local CW = getCoverWidgets()
    if not CW then return nil end

    local cfg = {
        CW            = CW,
        show_pages    = GridRenderer.showBadgePages(pfx, id, badges_cfg.pages),
        show_series   = GridRenderer.showBadgeSeries(pfx, id, badges_cfg.series),
        new_mode      = GridRenderer.getBadgeNewMode(pfx, id, badges_cfg.new),
        show_progress = show_progress_badge and true or false,
    }
    if not (cfg.show_pages or cfg.show_series or cfg.new_mode ~= "none" or cfg.show_progress) then
        return nil
    end

    -- Per-module-instance size, adjustable without touching any other
    -- module's badges or the Library grid's own "Badge Size".
    cfg.badge_scale = GridRenderer.getBadgeScale(pfx, id)
    -- Corner-badge family (progress bookmark, pages, series, new-as-badge)
    -- reads 20% bigger than the ribbon at the same badge_scale — see
    -- _BG_CORNER_BADGE_BASE_BOOST's doc comment. Not applied to the New
    -- Book ribbon, which keeps using the plain `badge_scale`.
    cfg.corner_badge_scale = cfg.badge_scale * _BG_CORNER_BADGE_BASE_BOOST
    -- Badges sit on the card, not on the room its shadow takes.
    cfg.inset = SUIStyle.coverShadowOffset(SUIStyle.SHADOW_MODULES)
    cfg.badge_color = {
        pages    = GridRenderer.getBadgeColor(pfx, id, "pages"),
        series   = GridRenderer.getBadgeColor(pfx, id, "series"),
        new      = GridRenderer.getBadgeColor(pfx, id, "new"),
    }
    cfg.progress_color = GridRenderer.getBadgeColor(pfx, id, "progress")
    return cfg
end

-- Identifies a resolved badge config (nil included), so updateStats can tell
-- whether the badges a widget was built with are still the live ones.
local function badgeSignature(cfg)
    if not cfg then return "" end
    return string.format("%s|%s|%s|%s|%s|%s|%s|%s|%s|%s", tostring(cfg.show_pages),
        tostring(cfg.show_series), tostring(cfg.new_mode), tostring(cfg.show_progress),
        tostring(cfg.badge_scale), tostring(cfg.inset), tostring(cfg.badge_color.pages),
        tostring(cfg.badge_color.series), tostring(cfg.badge_color.new), tostring(cfg.progress_color))
end

function GridRenderer.applyBadges(cover_widget, bd, fp, cw, ch, cfg)
    local CW = cfg.CW
    local badge_scale, corner_badge_scale = cfg.badge_scale, cfg.corner_badge_scale
    local slot = Geom:new{ w = cw, h = ch }
    cw, ch = cw - cfg.inset, ch - cfg.inset
    -- Badges are placed on the card, and mirrored within it.
    local badges = OverlapGroup:new{ dimen = Geom:new{ w = cw, h = ch } }
    local cell_min     = math.min(cw, ch)
    local margin       = math.max(1, math.floor(cell_min * 0.04))
    -- Lateral (left/right) inset — wider than the vertical `margin` so
    -- badges don't sit flush against the cover's side edges. `margin`
    -- still governs the top/bottom axis for every badge (Pages' bottom,
    -- Series/New's top) except Progress, which goes flush (0) at the top.
    local edge_margin  = math.max(1, math.floor(cell_min * 0.08))

    -- Pages badge (bottom-left) — hidden for finished books, same rule as
    -- the Library grid (a finished book doesn't need its page count).
    if cfg.show_pages and bd.status ~= "complete" and bd.pages then
        local wg = CW.buildRectBadgeWidget(bd.pages .. _(" p."), false, cell_min, cfg.badge_color.pages, false, corner_badge_scale)
        if wg then
            badges[#badges + 1] = CW.placeBadge(wg, edge_margin, ch - wg.dimen.h - margin)
        end
    end

    -- Series index badge (top-left). One extra lookup per cell — cheap for
    -- the small non-paged modules (Recent/New Books/Featured Collection,
    -- ≤5 items). SH.getBookSeries() is memoized per filepath.
    if cfg.show_series then
        local SH = getSH()
        local sd = SH and SH.getBookSeries(fp)
        if sd then
            local wg = CW.buildRectBadgeWidget("#" .. sd.series_index, false, cell_min, cfg.badge_color.series, false, corner_badge_scale)
            if wg then
                badges[#badges + 1] = CW.placeBadge(wg, edge_margin, margin)
            end
        end
    end

    -- Progress bookmark / New badge (top-right, mutually exclusive).
    -- Progress uses the shared builder so the bookmark matches single-cover
    -- modules (Currently Reading, Coverdeck) exactly.
    local has_progress = cfg.show_progress
        and ((bd.percent or 0) > 0 or BookStatus.isMarked(bd.status))
    if has_progress then
        local color = cfg.progress_color
        local eff_size = math.max(8, math.floor(cell_min * 0.14 * corner_badge_scale))
        local SH = getSH()
        local wg = SH and SH.buildProgressBadgeWidget and SH.buildProgressBadgeWidget(bd, eff_size, color)
        if wg then
            local sz = wg:getSize()
            -- Flush with the top edge (0, not margin); wider inset from
            -- the right edge.
            wg.overlap_offset = { cw - sz.w - math.max(1, math.floor(cell_min * CW.PROGRESS_INSET)), 0 }
            badges[#badges + 1] = wg
        end
    elseif cfg.new_mode ~= "none" and (bd.percent or 0) == 0 and bd.status == nil then
        -- "Unread" here means "0% and no status" — SH.getBookData() always
        -- defaults percent to 0, so the two aren't distinguishable from bd
        -- alone. Good enough for a homescreen glance badge.
        local new_color = cfg.badge_color.new
        if cfg.new_mode == "ribbon" then
            -- Not boosted — the ribbon keeps its own size (badge_scale).
            local wg = CW.buildCornerRibbonWidget(cw, ch, new_color, badge_scale)
            if wg then
                -- Full-size layer, no overlap_offset needed.
                badges[#badges + 1] = wg
            end
        else -- "badge"
            local wg = CW.buildRectBadgeWidget(_("New"), true, cell_min, new_color, true, corner_badge_scale)
            if wg then
                badges[#badges + 1] = CW.placeBadge(wg, cw - wg.dimen.w - edge_margin, margin)
            end
        end
    end

    if #badges == 0 then return cover_widget end
    return OverlapGroup:new{ dimen = slot, allow_mirroring = false, cover_widget, badges }
end

-- ---------------------------------------------------------------------------
-- computeAutoFitCell(inner_w, n_cols, cs) — auto-fit width of one column
-- in a grid of n_cols columns, plus the horizontal gap between columns.
-- cs = combined scale (module scale * thumb/cover scale), 1.0 = pure
-- auto-fit size (fills inner_w exactly).
--
-- Shared with any consumer of the engine that needs the same "100% = fills
-- the row, cs≠1.0 scales from what was already visible" behaviour (e.g.
-- sui_module_collections.lua), instead of reimplementing the calculation.
--
-- Returns: cw (column width), gap (horizontal space between columns).
-- ---------------------------------------------------------------------------
function GridRenderer.computeAutoFitCell(inner_w, n_cols, cs)
    cs = cs or 1.0
    local autofit_cw = math.max(1, math.floor((inner_w - (n_cols - 1) * PAD) / n_cols))
    if cs == 1.0 then
        return autofit_cw, PAD
    end
    local cw  = math.max(1, math.floor(autofit_cw * cs))
    local gap = n_cols > 1 and math.floor((inner_w - n_cols * cw) / (n_cols - 1)) or 0
    return cw, gap
end

-- ---------------------------------------------------------------------------
-- turnPage(page, npages, delta) → new_page | nil
--
-- Clamped page-turn: page 1 has no "previous", page npages has no "next".
-- Returns nil when delta doesn't move anywhere (already at that edge), so a
-- caller can tell "nothing happened" apart from a real page change and skip
-- the repaint/refresh entirely.
-- ---------------------------------------------------------------------------
function GridRenderer.turnPage(page, npages, delta)
    local new_page = page + delta
    if new_page < 1 or new_page > npages then return nil end
    return new_page
end

-- ---------------------------------------------------------------------------
-- Requests of a paginated module to the screen that owns `ctx`: turn the
-- module's page by `delta`, or repaint it after its state changed. Both are
-- no-ops while the ctx has no live screen.
-- ---------------------------------------------------------------------------
function GridRenderer.requestPageTurn(ctx, id, delta)
    local screen = ctx._screen_widget
    if screen and screen._turnBookModPage then screen:_turnBookModPage(id, delta) end
end

function GridRenderer.requestRepaint(ctx, id)
    local screen = ctx._screen_widget
    if screen and screen._repaintBookMod then screen:_repaintBookMod(id) end
end

-- ---------------------------------------------------------------------------
-- build(w, ctx, opts) → widget | nil
--
-- opts:
--   id          string    settings namespace (e.g. "tbr" or inst_id)
--   getFileList function  (ctx) -> { fp, ... } (ordered list of files)
--   max_items   number?   max covers shown per page (default 5)
--   cache_key   string?   cache key in ctx (default "_row_fps_" .. id)
--   paged       bool?     if true and #fps > max_items, enables pagination via
--                         horizontal swipe (wraparound), with no visual
--                         indicator — the row always shows up to `max_items`
--                         covers, left-aligned. Requires the consuming
--                         module to have `is_book_mod = true` (see
--                         sui_moduleregistry.lua) for the surgical repaint to
--                         work — without it the swipe is ignored. Page
--                         state is scoped to the session (ctx), it doesn't
--                         persist across restarts.
--   filterItem  function? (fp, ctx) -> bool — excludes items from the list
--                         (applied once, before caching in ctx)
--   labelForItem function? (bd) -> string — replaces the default "XX% Read"
--                         text (e.g. "New" for New Books)
--   progress_style  table?  { default=style, locked=style, allowed={...} } —
--                         see GridRenderer.getProgressStyle's doc comment.
--   badges      table?   { pages=mode, series=mode, new=mode }, mode being
--                         "on"|"off"|"locked_on"|"locked_off" (omitted =
--                         "off"). Library-style corner badges (see
--                         GridRenderer.applyBadges) — skipped whenever
--                         progress_style="overlay" is active.
--   grid_rows   number?  1-3 (default 1). When >1, the "row" becomes a
--                         multi-row grid — see getGridRows/Cols. When
--                         grid_rows/grid_cols are passed, the effective
--                         page size is grid_rows * grid_cols, not max_items.
--   grid_cols   number?  4-6 (default max_items or 5).
-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- makeEraser(w, h, chrome) → widget
--
-- Non-interactive widget that paints the module chrome background (wallpaper
-- + scrim in the chrome's tone) over a w × h rect, so a partial rebuild never
-- leaves pixels of the previous content behind. `chrome` is a resolved module
-- chrome (see features/sui_module_chrome.lua); ModuleChrome.NO_CHROME restores
-- the bare wallpaper, for modules whose boxes paint their own scrim. Built as
-- a WidgetContainer instance, not a plain table, so it carries the full widget
-- contract (handleEvent, free, ...) that OverlapGroup expects from its
-- children; getSize/paintTo are overridden for its custom appearance. Place it
-- first in an OverlapGroup, under the content.
-- ---------------------------------------------------------------------------
function GridRenderer.makeEraser(w, h, chrome)
    local eraser = WidgetContainer:new{}
    eraser.dimen = Geom:new{ w = w, h = h }
    function eraser:getSize() return self.dimen end
    function eraser:paintTo(bb, x, y)
        SUIWallpaper.paintEraser(bb, x, y, self.dimen.w, self.dimen.h,
            chrome.strength, 0, chrome.color)
    end
    return eraser
end

-- Filters a raw file list through opts.filterItem, if set. Shared by
-- build()'s cold-cache path and updateStats()'s re-derivation so both
-- filter identically.
local function _filterFileList(fps, opts, ctx)
    if not opts.filterItem then return fps end
    local filtered = {}
    for _, fp in ipairs(fps) do
        if opts.filterItem(fp, ctx) then filtered[#filtered + 1] = fp end
    end
    return filtered
end

-- Resolves the current page number and slices it out of `fps` for a grid
-- of `max_items` items per page. Shared by build() and updateStats() so
-- both always agree on which page is on screen. `persist`, when true,
-- clamps an out-of-range stored page back into ctx (build()'s behaviour);
-- updateStats() reads without persisting, since a stats-only refresh must
-- not move the page as a side effect.
local function _resolveCurrentPage(fps, ctx, id, max_items, want_paged, persist)
    local npages = 1
    local page   = 1
    if want_paged and #fps > max_items then
        npages = math.ceil(#fps / max_items)
        page   = PageState.get(ctx, id)
        if page < 1 or page > npages then page = 1 end
        if persist then PageState.setPage(ctx, id, page) end
    end
    local page_start = (page - 1) * max_items + 1
    local page_fps = {}
    for i = page_start, math.min(page_start + max_items - 1, #fps) do
        page_fps[#page_fps + 1] = fps[i]
    end
    return page, npages, page_fps
end

function GridRenderer.build(w, ctx, opts)
    local id          = opts.id
    local grid_rows   = opts.grid_rows or 1
    local grid_cols   = opts.grid_cols or opts.max_items or 5
    -- `max_items` is the number of items per page throughout the rest of
    -- this function (pagination, swipe, eraser): a "page" holds up to
    -- rows*cols books, not just cols, so grid mode reuses the same logic.
    local max_items   = grid_rows * grid_cols
    local cache_key    = opts.cache_key or ("_row_fps_" .. id)
    local progress_style_cfg = opts.progress_style or {}

    local fps = ctx[cache_key]
    if not fps then
        fps = _filterFileList(opts.getFileList(ctx) or {}, opts, ctx)
        ctx[cache_key] = fps
    end
    if #fps == 0 then
        PageState.setCount(ctx, id, 1)
        return nil
    end

    local page, npages, page_fps = _resolveCurrentPage(fps, ctx, id, max_items, opts.paged, true)
    local paged = opts.paged and #fps > max_items
    PageState.setCount(ctx, id, npages)

    local _clr_blk        = SUIStyle.COLOR.text_primary
    -- Content colours over the module fill.
    local ink             = ctx.ink or Chrome.PLAIN_INK

    local SH          = getSH()
    local pfx         = ctx.pfx
    local lf          = ctx.landscape_factor or 1
    local scale       = Config.getModuleScale(id, pfx) * lf
    local thumb_scale = Config.getThumbScale(id, pfx) * lf
    _migrateLabelTextScale(id, pfx)
    local styles      = Config.resolveTextStyles(ctx, id, { "label" })
    local D           = SH.getDims(scale, thumb_scale)
    local pct_fs      = labelFontSize(id, pfx, ctx, lf, styles.label)


    -- Cover size: base is the auto-fit size (grid_cols covers + gaps filling
    -- the module width). Width uses grid_cols, not the item count on this page, so a
    -- partial last row keeps the same cell width as full rows above.
    --
    -- cs = scale * thumb_scale multiplies that base: 100% fills the row.
    --
    -- Uses the RAW getters: `w` (this column's width) is already narrowed
    -- for landscape upstream, so multiplying cs by landscape_factor too
    -- would narrow it twice.
    local raw_scale       = Config.getModuleScaleRaw(id, pfx)
    local raw_thumb_scale = Config.getThumbScaleRaw(id, pfx)
    local cs = raw_scale * raw_thumb_scale
    local cw, gap = GridRenderer.computeAutoFitCell(w, grid_cols, cs)
    local ch = math.max(1, math.floor(cw * (D.RECENT_H / D.RECENT_W)))
    -- Vertical spacing between grid rows (grid_rows>1): half the
    -- horizontal `gap`. The full horizontal gap has to accommodate the
    -- visual frame of each cover on both sides; between rows, that full
    -- distance reads as too loose, making the two rows look like one block.
    local row_gap = math.max(0, math.floor(gap / 2))
    local pct_face, pct_bold = SUIStyle.getTextFace(styles.label, pct_fs)

    local progress_style     = GridRenderer.getProgressStyle(pfx, id, progress_style_cfg)
    local draw_progress      = progress_style == "bar"  or progress_style == "bar_text"
    local draw_text          = GridRenderer.progressDrawsText(progress_style)
    local use_overlay        = progress_style == "overlay"
    local use_progress_badge = progress_style == "badge"

    -- Measured line height of pct_face (not a fixed constant), so the row
    -- always reserves at least as much height as the label needs.
    local label_h = SUIStyle.faceHeight(pct_face)

    local badge_r = math.floor(cw * 0.28)
    -- draw_progress/draw_text (computed above, once, same for the whole
    -- row/grid) decide how much extra height is reserved — see
    -- cellExtraHeight above and the mirrored logic in getHeight().
    --
    -- opts.getCellHeight(cw, pfx): hook for consumers whose cell doesn't
    -- follow the "cover + bar + text" format (e.g. sui_module_collections.lua,
    -- whose cell is cover+accent-bar+badge+collection-name). Must return
    -- exactly the same value as the equivalent opts.getCellHeight passed
    -- to GridRenderer.getHeight(), or the reserved height diverges from
    -- the real content.
    local cell_h
    if opts.getCellHeight then
        cell_h = opts.getCellHeight(cw, pfx)
    else
        cell_h = use_overlay and (ch + badge_r)
                               or (ch + cellExtraHeight(draw_progress, draw_text, D.RB_GAP1, D.RB_BAR_H, D.RB_GAP2, label_h))
    end

    -- `row` always ends up as a VerticalGroup of 1..grid_rows
    -- HorizontalGroups — even for a single row — so the rest of this
    -- function (pagination/swipe/eraser, all operating only on
    -- `row:getSize()`) doesn't need to know whether it's in grid mode. A
    -- VerticalGroup with a single child has the same size as that child,
    -- so this changes nothing visually when grid_rows==1.
    local row = VerticalGroup:new{ align = "left" }
    local cover_slots = {}
    -- Per-cell in-place-update closures, indexed the same 1..#page_fps
    -- ordinal as page_fps itself — see GridRenderer.updateStats below,
    -- which calls row_update_funcs[i](bd) with freshly-fetched book data
    -- for page_fps[i], patching only the percent bar/text and the corner
    -- badges of that cell without rebuilding it. Left at index i as a plain
    -- nil (table with holes) for opts.renderCell cells and any cell with
    -- neither a progress bar/text nor badges — updateStats treats a missing
    -- entry as "nothing to patch for this cell", not an error.
    local row_update_funcs = {}
    local badge_cfg = not use_overlay
        and GridRenderer.resolveBadgeConfig(opts.badges, pfx, id, use_progress_badge)
        or nil
    local i = 0
    for r = 1, grid_rows do
        if i >= #page_fps then break end
        local hrow = HorizontalGroup:new{ align = "top" }
        if r > 1 then row[#row + 1] = VerticalSpan:new{ width = row_gap } end
        row[#row + 1] = hrow
        for c = 1, grid_cols do
        i = i + 1
        if i > #page_fps then break end
        local fp    = page_fps[i]
        local cell_widget

        -- ── opts.renderCell: fully custom cell ──────────────
        -- When present, replaces the entire "book cover + progress/text +
        -- tap-to-open" cell built below. `fp` (whatever opts.getFileList()
        -- returned, not necessarily a filepath) and `cell_h` are already
        -- computed by this function; renderCell must return a ready widget
        -- (with its own tap handling, if needed) of size cw × cell_h, and
        -- optionally a list of cover slots to merge into `cover_slots`
        -- (same { container, idx, fp, w, h } format used below, so
        -- GridRenderer.updateCovers keeps working unchanged). The cell
        -- should be a D-pad focus stop (Focus.stop).
        if opts.renderCell then
            local extra_slots
            cell_widget, extra_slots = opts.renderCell(fp, cw, cell_h, ctx)
            if extra_slots then
                for _, s in ipairs(extra_slots) do cover_slots[#cover_slots + 1] = s end
            end
        else

        local bd    = SH.getBookData(fp, ctx.prefetched and ctx.prefetched[fp])
        local cover = SH.getBookCover(fp, cw, ch) or SH.coverPlaceholder(bd.title, bd.authors, cw, ch)

        local cover_widget
        if use_overlay then
            local pct_int = math.floor((bd.percent or 0) * 100 + 0.5)
            local badge_d = badge_r * 2
            local border_sz = SUIStyle.BADGE_BORDER_SZ
            local border_color = SUIStyle.BADGE_BORDER_CLR
            local badge = FrameContainer:new{
                bordersize  = border_sz,
                color       = border_color,
                background  = SUIStyle.COLOR.track,
                padding     = 0,
                dimen       = Geom:new{ w = badge_d, h = badge_d },
                radius      = badge_r,
                CenterContainer:new{
                    dimen = Geom:new{ w = badge_d - 2 * border_sz, h = badge_d - 2 * border_sz },
                    UI.makeColoredText{
                        text    = string.format(_("%d%%"), pct_int),
                        face    = pct_face,
                        bold    = pct_bold,
                        fgcolor = _clr_blk,
                    },
                },
            }
            local inset = SUIStyle.coverShadowOffset(SUIStyle.SHADOW_MODULES)
            badge.overlap_offset = {
                math.floor((cw - inset - badge_d) / 2),
                ch - inset - badge_r,
            }
            cover_widget = OverlapGroup:new{
                dimen = Geom:new{ w = cw, h = ch + badge_r },
                allow_mirroring = false,
                cover,
                badge,
            }
        else
            cover_widget = cover
        end

        -- Library-style corner badges (pages/series/new/progress) — skipped
        -- while the round percent-overlay is active; otherwise cover_widget
        -- is still exactly cw × ch here, so no extra height bookkeeping is
        -- needed.
        local badged = false
        if badge_cfg then
            local bare = cover_widget
            cover_widget = GridRenderer.applyBadges(bare, bd, fp, cw, ch, badge_cfg)
            badged = cover_widget ~= bare
        end

        local cell = VerticalGroup:new{ align = "center", cover_widget }
        -- With something drawn over it, the cover is the first layer of
        -- cover_widget; a cover that loads later replaces that layer only.
        local cover_slot = (use_overlay or badged)
            and { container = cover_widget, idx = 1, fp = fp, w = cw, h = ch }
            or  { container = cell,         idx = 1, fp = fp, w = cw, h = ch }
        cover_slots[#cover_slots+1] = cover_slot
        -- Width of the drawn cover: the slot minus its shadow inset. Bar and
        -- label are centred on it, left-aligned in the cw-wide slot.
        local card_w = math.max(1, cw - SUIStyle.coverShadowOffset(SUIStyle.SHADOW_MODULES))

        -- Captured below (when applicable) and merged into a single
        -- row_update_funcs[i] closure after this cell's elements are
        -- built — see the doc comment on row_update_funcs above and on
        -- GridRenderer.updateStats below for what bar/text patching covers.
        local _update_bar, _update_text, _update_badges

        -- Badges follow percent/status (Pages hides once finished, New once
        -- opened, the bookmark shows the percentage): rebuilt over the cover
        -- currently shown, which keeps its slot.
        if badge_cfg then
            _update_badges = function(nd)
                local bare = cover_slot.container[cover_slot.idx]
                local layer = GridRenderer.applyBadges(bare, nd, fp, cw, ch, badge_cfg)
                cell[1] = layer
                cover_slot.container = layer ~= bare and layer or cell
            end
        end

        if draw_progress then
            cell[#cell+1] = SH.vspan(D.RB_GAP1, ctx.vspan_pool)
            -- Wrapped in a single-slot OverlapGroup so a later refresh can
            -- just replace bar_container[1] with a freshly-built progress
            -- bar instead of rebuilding this whole cell.
            local _bar_h = D.RB_BAR_H
            local _init_bar = UI.progressBar(card_w, bd.percent, _bar_h, ink.bar_fg, ink.bar_bg)
            local bar_container = OverlapGroup:new{
                dimen = Geom:new{ w = cw, h = _init_bar:getSize().h },
                allow_mirroring = false,
                _init_bar,
            }
            cell[#cell+1] = bar_container
            _update_bar = function(nd)
                bar_container[1] = UI.progressBar(card_w, (nd and nd.percent or 0), _bar_h, ink.bar_fg, ink.bar_bg)
            end
        end

        if draw_text then
            cell[#cell+1] = SH.vspan(draw_progress and D.RB_GAP2 or D.RB_GAP1, ctx.vspan_pool)
            local _pct_fg = ink.sub
            local pct_w = UI.makeColoredText{
                text      = opts.labelForItem and opts.labelForItem(bd)
                            or string.format(_("%d%% Read"), math.floor((bd.percent or 0) * 100 + 0.5)),
                face      = pct_face,
                bold      = pct_bold,
                fgcolor   = _pct_fg,
                max_width = card_w,
                truncate_with_ellipsis = true,
                alignment = "center",
            }
            cell[#cell+1] = OverlapGroup:new{
                dimen = Geom:new{ w = cw, h = label_h },
                allow_mirroring = false,
                CenterContainer:new{ dimen = Geom:new{ w = card_w, h = label_h }, pct_w },
            }
            _update_text = function(nd)
                UI.updateColoredText(pct_w,
                    opts.labelForItem and opts.labelForItem(nd)
                    or string.format(_("%d%% Read"), math.floor((nd and nd.percent or 0) * 100 + 0.5)),
                    _pct_fg)
            end
        end

        if _update_bar or _update_text or _update_badges then
            row_update_funcs[i] = function(nd)
                if _update_bar then _update_bar(nd) end
                if _update_text then _update_text(nd) end
                if _update_badges then _update_badges(nd) end
            end
        end

        local tappable = InputContainer:new{
            dimen    = Geom:new{ w = cw, h = cell_h },
            [1]      = cell,
            _fp      = fp,
            _open_fn = ctx.open_fn,
            _hold_fn = (opts.hold_mode == "book_dialog") and ctx.hold_fn or nil,
            _mod_id  = opts.id,
        }
        tappable.ges_events = {
            TapBook = {
                GestureRange:new{
                    ges   = "tap",
                    range = function() return tappable.dimen end,
                },
            },
        }
        function tappable:onTapBook()
            if self._open_fn then self._open_fn(self._fp) end
            return true
        end
        Focus.stop(tappable, { id = id .. ":" .. i, on_select = tappable.onTapBook })
        -- Only registered when this module's "Long press on cover" is set
        -- to "book_dialog" (see Config.getCoverHoldMode / makeModule.build
        -- above). When it isn't, no Hold/HoldRelease events are registered
        -- here at all, so the gesture is never consumed at this level and
        -- propagates naturally to the module wrapper's HoldMod/
        -- HoldModRelease in engines/sui_screen_engine.lua, which opens the module's
        -- settings exactly as before — i.e. this is purely additive.
        if tappable._hold_fn then
            tappable.ges_events.HoldBook = {
                GestureRange:new{
                    ges   = "hold",
                    range = function() return tappable.dimen end,
                },
            }
            tappable.ges_events.HoldBookRelease = {
                GestureRange:new{
                    ges   = "hold_release",
                    range = function() return tappable.dimen end,
                },
            }
            function tappable:onHoldBook(_, ges)
                -- Swallow the initial "hold" gesture so an ancestor's Hold
                -- handler doesn't also see it; the action fires on
                -- hold_release, mirroring ScreenWidget:_makeModWrapper's
                -- HoldMod/HoldModRelease pair.
                UI.startHold(self, ges)
                return true
            end
            function tappable:onHoldBookRelease()
                if not UI.takeHold(self) then return false end
                if self._hold_fn then self._hold_fn(self._fp, self._mod_id) end
                return true
            end
        end

        cell_widget = tappable
        end -- opts.renderCell

        if c > 1 then hrow[#hrow + 1] = HorizontalSpan:new{ width = gap } end
        hrow[#hrow + 1] = cell_widget
        end
    end

    -- ── Swipe between pages (wraparound), no visual indicator ───────────
    -- No chevron or bar: the row always shows up to `max_items` covers,
    -- left-aligned (HorizontalGroup starts at x=0 by default); the
    -- swipe is the only way to navigate when there are more items than
    -- fit in one row.
    local content = row
    if paged and npages > 1 then
    -- Fixed height = full grid_rows, NOT row:getSize().h (which reflects
    -- only the rows actually occupied on this page). The last page may
    -- have fewer rows than an earlier page (e.g. 3x5 grid, 12 books →
    -- page 1 has 3 rows, page 2 has only 1) — sizing the eraser/swipe_area
    -- to the current page would leave a stale strip of the previous page
    -- uncleared, the same class of issue described below for the
    -- horizontal case (cols < max_items).
        local row_h = grid_rows * cell_h + math.max(0, grid_rows - 1) * row_gap
        -- Eraser: when the current page has fewer items than the previous
        -- one (cols < max_items), `row` only paints `cols` cells — the
        -- area to the right, where the previous page had more
        -- covers/labels/progress bars, is not touched by this paintTo().
        -- _refreshBookModSlot requests a partial e-ink refresh of that
        -- dimen (which always covers the full module width — see
        -- swipe_area.dimen below), but a partial refresh only reflects
        -- what's in the framebuffer; without something repainting that
        -- area, the previous page's pixels stay there.
        -- Erase the row rect before painting content so partial rebuilds
        -- (pagination / swipe) do not leave stale pixels. paintEraser
        -- restores the module chrome background (wallpaper + scrim) so gaps
        -- between covers keep the configured opacity in both day and night
        -- mode. Radius 0: this rect is inside the chrome box.
        local content_row = row
        do
            local eraser = GridRenderer.makeEraser(w, row_h,
                require("features/sui_module_chrome").resolve(pfx, id))
            content_row = OverlapGroup:new{
                dimen = Geom:new{ w = w, h = row_h },
                eraser,
                row,
            }
        end
        local swipe_area = InputContainer:new{
            dimen = Geom:new{ w = w, h = row_h },
            [1]   = content_row,
        }
        swipe_area.ges_events = {
            Swipe = { GestureRange:new{ ges = "swipe", range = function() return swipe_area.dimen end } },
        }
        function swipe_area:onSwipe(_, ges)
            local delta = PageNav.swipeDelta(ges)
            if not delta then return false end
            -- _turnBookModPage (screen engine) owns clamping, persisting the
            -- new page in ctx, and the surgical repaint of both this row/grid
            -- and its header's "page/npages" indicator + chevrons — the same
            -- single path the chevrons themselves use. It no-ops (and this
            -- gesture is simply absorbed) when already at that edge.
            GridRenderer.requestPageTurn(ctx, id, delta)
            return true
        end
        content = swipe_area
    end

    local result = content
    -- Seed dimen so paintTo can fill absolute x/y in place. Needed for
    -- swipe hit-testing and partial refreshes when this widget is the
    -- direct body child (no menu wrapper).
    local sz = result:getSize()
    result.dimen = Geom:new{ w = sz.w, h = sz.h }
    result._cover_slots = cover_slots
    -- Snapshot for GridRenderer.updateStats (below): the exact file list
    -- this widget was built with (already sliced to the current page), the
    -- per-cell patch closures, and the progress_style and badge config it
    -- was built with — updateStats bails to a full rebuild if any of these no longer match
    -- what's live. opts.renderCell cells never populate row_update_funcs,
    -- so a renderCell-based module (e.g. Collections) naturally ends up
    -- with an empty table here.
    result._row_fps             = page_fps
    result._row_update_funcs    = row_update_funcs
    result._row_progress_style  = progress_style
    result._row_badge_sig       = badgeSignature(badge_cfg)
    result._row_uses_render_cell = opts.renderCell and true or false
    result._update_covers        = opts.updateCovers
    return result
end

-- ---------------------------------------------------------------------------
-- updateCovers(widget, ctx) — patches every cover slot recorded by build()
-- in place, calling SH.getBookCover for each slot not yet filled. Returns
-- all_done (every slot has its final cover or is confirmed missing) and
-- changed (a cover was patched in by this call).
-- ---------------------------------------------------------------------------
function GridRenderer.updateCovers(widget, _ctx)
    if not widget or not widget._cover_slots then return true, false end
    local SH = getSH()
    if not SH then return true, false end
    local all_done, changed = true, false
    for _, slot in ipairs(widget._cover_slots) do
        if not slot.done then
            local new_cover = SH.getBookCover(slot.fp, slot.w, slot.h)
            if new_cover then
                slot.container[slot.idx] = new_cover
                slot.done, changed = true, true
            elseif not Config.isCoverMissing(slot.fp) then
                all_done = false
            end
        end
    end
    return all_done, changed
end

-- ---------------------------------------------------------------------------
-- updateStats(widget, ctx, opts) — in-place stats refresh for a widget
-- previously returned by build(), mirroring module_currently.updateStats/
-- module_coverdeck.updateStats. Patches only each cell's progress bar/text
-- and corner badges via the closures build() captured into
-- widget._row_update_funcs; never touches cover images or the round
-- percent-overlay, and falls back to a full rebuild when the badge settings
-- changed since the build. Returns true
-- if the patch was applied, false if the caller must fall back to a full
-- mod.build() instead (identity mismatch, or a style/cell kind this
-- function can't patch) — same true/false contract as
-- module_currently.updateStats.
--
-- Does not trust ctx[cache_key] to already hold the right list — callers
-- (see sui_screen_engine.lua's debounced post-reader-return refresh) may
-- run GridRenderer.clearRowCaches(ctx) first, so the full-rebuild fallback
-- stays correct for modules without their own updateStats. This function
-- re-derives the filtered file list from opts.getFileList()/opts.filterItem
-- itself, exactly like build()'s own cold-cache path, and only once
-- everything else checks out writes the result back into ctx[cache_key].
--
-- Also keeps the page count in PageState current even on the true-returning path: the
-- displayed page's own slice can stay identical while the total item count
-- crosses a page boundary elsewhere in the list, so npages must be
-- refreshed independently of the identity check below. The caller is
-- expected to re-sync the section-label header (page indicator + chevrons)
-- off the back of this, via ScreenWidget:_syncBookModLabel — see that
-- function's doc comment.
-- ---------------------------------------------------------------------------
function GridRenderer.updateStats(widget, ctx, opts)
    if not widget or not widget._row_update_funcs then return false end
    -- Defensive: row_opts.getFileList is only populated once M.build has
    -- run at least once for this module (see makeModule). In practice a
    -- widget can't exist yet without that having happened already (build()
    -- is what creates the slot this widget came from), but this keeps the
    -- fallback graceful instead of erroring if that assumption is ever
    -- violated by a future caller.
    if not opts.getFileList then return false end

    -- Custom cells (sui_module_collections.lua's renderCell) have arbitrary
    -- internal structure this generic mechanism knows nothing about —
    -- row_update_funcs is always empty for them, so patching would
    -- silently do nothing while still reporting success. Fall back to a
    -- full rebuild instead.
    if widget._row_uses_render_cell then return false end

    local id  = opts.id
    local pfx = ctx.pfx

    -- Style must be both patchable and unchanged since this widget was
    -- built (mirrors build()'s draw_progress/draw_text/use_overlay/
    -- use_progress_badge derivation).
    local progress_style = GridRenderer.getProgressStyle(pfx, id, opts.progress_style or {})
    if progress_style ~= widget._row_progress_style then return false end
    if progress_style == "overlay" then return false end
    local badge_cfg = GridRenderer.resolveBadgeConfig(opts.badges, pfx, id, progress_style == "badge")
    if badgeSignature(badge_cfg) ~= widget._row_badge_sig then return false end

    -- Re-derive the filtered file list exactly like build()'s cold-cache
    -- path.
    local cache_key = opts.cache_key or ("_row_fps_" .. id)
    local fps = ctx[cache_key] or _filterFileList(opts.getFileList(ctx) or {}, opts, ctx)

    -- Re-derive which page/slice is on screen right now, same math as
    -- build(). grid_rows/grid_cols come from `opts` (kept current by
    -- makeModule's M.build on every call, same table this function
    -- receives), not re-read from settings here, so this always agrees
    -- with what build() last actually used. persist=false: a stats-only
    -- refresh must not move the page as a side effect (never clamps the
    -- stored page). npages, unlike page, isn't a user-facing selection —
    -- it's a plain fact derived from the current file count — so it's
    -- written back into ctx unconditionally below, same as build() already
    -- does at its own call site, keeping the section-label's "x/y"
    -- indicator and chevrons (derived from PageState) accurate even when
    -- this fast path succeeds instead of falling back to a full build().
    local grid_rows = opts.grid_rows or 1
    local grid_cols = opts.grid_cols or opts.max_items or 5
    local max_items = grid_rows * grid_cols
    local _, npages, page_fps = _resolveCurrentPage(fps, ctx, id, max_items, opts.paged, false)
    PageState.setCount(ctx, id, npages)

    -- Identity check: same files, same order, same count as what this
    -- widget was actually built with. Any difference means the row's
    -- membership/position genuinely changed (e.g. a book was just
    -- finished and dropped out, or jumped to the front of Recent) — real
    -- content the patch closures can't express, so fall back.
    local prev = widget._row_fps
    if not prev or #prev ~= #page_fps then return false end
    for i = 1, #page_fps do
        if prev[i] ~= page_fps[i] then return false end
    end

    -- Everything still matches: persist the (re)computed list so a later
    -- build() on this same ctx doesn't redo this work, then patch every
    -- cell in place.
    ctx[cache_key] = fps

    local SH = getSH()
    if not SH then return false end
    for i, fp in ipairs(page_fps) do
        local fn = widget._row_update_funcs[i]
        if fn then
            local bd = SH.getBookData(fp, ctx.prefetched and ctx.prefetched[fp])
            fn(bd)
        end
    end
    return true
end

-- Landscape scale factor for a module: the one the screen engine put in ctx,
-- or the current orientation's factor when there is no ctx (e.g. previews).
local function landscapeFactor(ctx)
    return (ctx and ctx.landscape_factor) or (UI.isLandscape() and UI.getLandscapeFactor() or 1)
end
GridRenderer.landscapeFactor = landscapeFactor

-- ---------------------------------------------------------------------------
-- getGridHeight(ctx, opts) — height of the cover grid alone, without the
-- section label. getHeight() adds the label on top.
-- opts:
--   id, progress_style?  (see GridRenderer.build)
--   max_items?       replicates build()'s cover sizing: the base is
--                     always the auto-fit size, and Scale/Cover Size is a
--                     multiplier on top of that base. Since this function
--                     doesn't receive the real column width, it uses
--                     ctx.col_w/ctx.inner_w when available, or an estimate
--                     from the screen in their absence (e.g. layout editor
--                     preview).
--   grid_rows/grid_cols  number?  see build() — must reflect the same
--                     values passed to build(), or the reserved height
--                     diverges from the actual drawn height.
--   cell_hooks    table?   height hooks of every kind of cell the grid may
--                     show, see below; replaces getCellHeight.
-- ---------------------------------------------------------------------------
function GridRenderer.getGridHeight(_ctx, opts)
    local id  = opts.id
    local progress_style_cfg = opts.progress_style or {}
    local pfx = _ctx and _ctx.pfx or ""
    local lf = landscapeFactor(_ctx)
    local scale       = Config.getModuleScale(id, pfx) * lf
    local thumb_scale = Config.getThumbScale(id, pfx) * lf
    _migrateLabelTextScale(id, pfx)
    local styles      = Config.resolveTextStyles(_ctx or {}, id, { "label" })
    local SH  = getSH()
    local D   = SH.getDims(scale, thumb_scale)

    -- Mirrors build(): grid_cols decides the cell width, not
    -- grid_rows*grid_cols.
    local grid_rows = opts.grid_rows or 1
    local grid_cols = opts.grid_cols or opts.max_items or 5
    local w = (_ctx and (_ctx.col_w or _ctx.inner_w))
              or UI.getInnerW()

    -- cs uses the raw getters — mirrors build()'s cs above.
    local cs = Config.getModuleScaleRaw(id, pfx) * Config.getThumbScaleRaw(id, pfx)
    local cw, gap_for_row = GridRenderer.computeAutoFitCell(w, grid_cols, cs)
    local rh = math.max(1, math.floor(cw * (D.RECENT_H / D.RECENT_W)))
    -- Same vertical gap used in build() — half the horizontal gap.
    local row_gap = math.max(0, math.floor(gap_for_row / 2))

    -- Must exactly mirror GridRenderer.build's `cell_h` — same reading of
    -- progress_style, and the same cellExtraHeight() — or the reserved
    -- height diverges from the real content. progress_style is a
    -- module-level setting (pfx+id), not per-book, so it applies equally
    -- to the whole grid, just like in build(). "badge" style is absent
    -- from this derivation — corner badges stay inside the cw×ch cell (see
    -- applyBadges' doc comment), so they never add extra height.
    --
    -- label_h: measured via the same face used in build()
    -- (face.ftsize:getHeightAndAscender(), the real freetype/KOReader API)
    -- so it always matches the actual glyph height, not a fixed constant.
    local progress_style = GridRenderer.getProgressStyle(pfx, id, progress_style_cfg)
    local draw_progress  = progress_style == "bar"  or progress_style == "bar_text"
    local draw_text      = GridRenderer.progressDrawsText(progress_style)
    local use_overlay    = progress_style == "overlay"
    local pct_fs   = labelFontSize(id, pfx, _ctx, lf, styles.label)
    local label_h  = SUIStyle.faceHeight((SUIStyle.getTextFace(styles.label, pct_fs)))
    -- Height of the default book cell.
    local function bookCellHeight()
        if use_overlay then return rh + math.floor(cw * 0.28) end
        return rh + cellExtraHeight(draw_progress, draw_text, D.RB_GAP1, D.RB_BAR_H, D.RB_GAP2, label_h)
    end
    -- opts.getCellHeight: see the twin note in build() — must return
    -- exactly the same value for the same cw, or the height reserved here
    -- diverges from the actual drawn content.
    -- opts.cell_hooks lists the cell height hooks of every kind of cell the
    -- grid may show (false stands for the default book cell); the grid is as
    -- tall as the tallest, so it never resizes when the kind changes.
    local cell_h
    if opts.cell_hooks then
        cell_h = 0
        for _i, hook in ipairs(opts.cell_hooks) do
            cell_h = math.max(cell_h, hook and hook(cw, pfx) or bookCellHeight())
        end
        if cell_h == 0 then cell_h = bookCellHeight() end
    elseif opts.getCellHeight then
        cell_h = opts.getCellHeight(cw, pfx)
    else
        cell_h = bookCellHeight()
    end
    -- grid_rows rows of cell_h + (grid_rows-1) vertical gaps between them.
    return grid_rows * cell_h + math.max(0, grid_rows - 1) * row_gap
end

-- Total module height: the section label (0 when hidden) plus the grid.
-- Takes the same opts as getGridHeight.
function GridRenderer.getHeight(ctx, opts)
    return SectionLabel.height(opts.id, landscapeFactor(ctx)) + GridRenderer.getGridHeight(ctx, opts)
end

-- ---------------------------------------------------------------------------
-- getBookTitle(fp) — short title for arrangement lists (Arrange).
-- ---------------------------------------------------------------------------
function GridRenderer.getBookTitle(fp)
    local title = fp:match("([^/]+)%.[^%.]+$") or fp
    pcall(function()
        local DS = require("docsettings")
        local ok2, ds = pcall(DS.open, DS, fp)
        if ok2 and ds then
            local rp = ds:readSetting("doc_props") or {}
            if rp.title and rp.title ~= "" then title = rp.title end
        end
    end)
    return Text.truncate(title, 48)
end

-- ---------------------------------------------------------------------------
-- listAllCollectionNames(exclude_names) → { name, ... }
--
-- All collections known to ReadCollection, with "favorites" first (if it
-- exists), sorted alphabetically after that.
-- exclude_names: optional { [name] = true, ... } — collections to omit
-- (e.g. the TBR collection, which already has its own module).
-- ---------------------------------------------------------------------------
function GridRenderer.listAllCollectionNames(exclude_names)
    local ok_rc, rc = pcall(require, "readcollection")
    local all = {}
    if not (ok_rc and rc) then return all end
    -- Not calling rc:_read() — it destructively reloads rc.coll/rc.coll_settings
    -- from disk and can wipe an in-memory-only collection the native
    -- Collections UI hasn't flushed to disk yet. The singleton is already
    -- live in-process.
    local fav = rc.default_collection_name or "favorites"
    local coll_set = {}
    if rc.coll then for n in pairs(rc.coll) do coll_set[n] = true end end
    if rc.coll_folders then for n in pairs(rc.coll_folders) do coll_set[n] = true end end
    if exclude_names then
        for n in pairs(exclude_names) do coll_set[n] = nil end
    end
    if coll_set[fav] then
        all[#all + 1] = fav
        coll_set[fav] = nil
    end
    local others = {}
    for name in pairs(coll_set) do others[#others + 1] = name end
    table.sort(others, function(a, b) return util.stringLower(a) < util.stringLower(b) end)
    for _, n in ipairs(others) do all[#all + 1] = n end
    return all
end

-- Key of the sort chosen for a collection, in its ReadCollection settings.
local SORT_KEY = "simpleui_sort"

local function collectionAndSettings(coll_name)
    if not coll_name then return nil end
    local ok_rc, rc = pcall(require, "readcollection")
    local coll = ok_rc and rc and rc.coll and rc.coll[coll_name]
    if not coll then return nil end
    return coll, rc.coll_settings and rc.coll_settings[coll_name] or {}, rc
end

-- The values the sorts compare.
local function bookPercent(fp)
    local data = getSH().sidecarData(fp, true)
    return data and data.percent or 0
end
local function bookTitle(fp) return util.stringLower(getSH().getBookData(fp).title or "") end
local function bookAuthor(fp) return util.stringLower(getSH().getBookData(fp).authors or "") end

local SORTS = {
    title_asc    = { value = bookTitle,   ascending = true },
    title_desc   = { value = bookTitle,   ascending = false },
    author_asc   = { value = bookAuthor,  ascending = true },
    percent_asc  = { value = bookPercent, ascending = true },
    percent_desc = { value = bookPercent, ascending = false },
}

-- Sorts collection entries in place; equal ones keep their relative order.
-- Returns whether any entry moved.
local function sortItems(items, sort)
    local values, places = {}, {}
    for i, item in ipairs(items) do
        values[item], places[item] = sort.value(item.file), i
    end
    table.sort(items, function(a, b)
        local va, vb = values[a], values[b]
        if va == vb then return places[a] < places[b] end
        if sort.ascending then return va < vb end
        return va > vb
    end)
    for i, item in ipairs(items) do
        if places[item] ~= i then return true end
    end
    return false
end

-- ---------------------------------------------------------------------------
-- orderedCollectionItems(coll_name) → { entry, ... }
--
-- Entries of a ReadCollection in their order, those without one last (empty
-- when the collection does not exist). A collection with a sort in force is
-- brought up to date first, and saved when that moves a book. Not calling
-- rc:_read() — see note in listAllCollectionNames() above.
-- ---------------------------------------------------------------------------
function GridRenderer.orderedCollectionItems(coll_name)
    local coll, settings, rc = collectionAndSettings(coll_name)
    if not coll then return {} end
    local items, complete = {}, true
    for _, item in pairs(coll) do
        items[#items + 1] = item
        complete = complete and item.order
    end
    table.sort(items, function(a, b)
        if a.order ~= b.order then return (a.order or math.huge) < (b.order or math.huge) end
        return a.file < b.file
    end)
    local sort = SORTS[settings[SORT_KEY]]
    if sort and (sortItems(items, sort) or not complete) then
        for i, item in ipairs(items) do item.order = i end
        -- KOReader stores no order for a collection it sorts itself.
        if not settings.collate then rc:write({ [coll_name] = true }) end
    end
    return items
end

-- ---------------------------------------------------------------------------
-- getCollectionFileList(coll_name) → { fp, ... } sorted by RC "order"
--
-- Filters out entries whose file no longer exists on disk.
-- ---------------------------------------------------------------------------
function GridRenderer.getCollectionFileList(coll_name)
    local lfs = require("libs/libkoreader-lfs")
    local fps = {}
    for _, item in ipairs(GridRenderer.orderedCollectionItems(coll_name)) do
        if lfs.attributes(item.file, "mode") == "file" then
            fps[#fps + 1] = item.file
        end
    end
    return fps
end

-- ---------------------------------------------------------------------------
-- setCollectionOrder(coll_name, fps) → bool (success)
--
-- Persists `fps` (file paths, complete list) as the order of a
-- ReadCollection, in place of the sort in force. Paths that are not members of
-- the collection are ignored.
-- Not calling rc:_read() — see note in listAllCollectionNames() above.
-- ---------------------------------------------------------------------------
function GridRenderer.setCollectionOrder(coll_name, fps)
    local coll, settings, rc = collectionAndSettings(coll_name)
    if not coll then return false end
    settings[SORT_KEY] = nil
    local ordered = {}
    for _, fp in ipairs(fps) do
        local entry = coll[fp]
        if entry then ordered[#ordered + 1] = entry end
    end
    rc:updateCollectionOrder(coll_name, ordered)
    rc:write({ [coll_name] = true })
    return true
end

-- ---------------------------------------------------------------------------
-- sortCollection(coll_name, mode) → bool (success)
--
-- Sorts a collection and keeps it sorted: orderedCollectionItems() applies the
-- mode again on every read, until another one is chosen or an order is set by
-- hand ("Arrange", here or in KOReader). "shuffle" is applied once.
--
-- mode:
--   "title_asc" | "title_desc"     — by title
--   "author_asc"                   — by author
--   "percent_asc" | "percent_desc" — by reading progress
--   "shuffle"                      — random order
-- ---------------------------------------------------------------------------
function GridRenderer.sortCollection(coll_name, mode)
    if not (SORTS[mode] or mode == "shuffle") then return false end
    local coll, settings, rc = collectionAndSettings(coll_name)
    if not coll then return false end
    local items = GridRenderer.orderedCollectionItems(coll_name)
    if #items < 2 then return false end

    if mode == "shuffle" then
        for i = #items, 2, -1 do
            local j = math.random(i)
            items[i], items[j] = items[j], items[i]
        end
    else
        sortItems(items, SORTS[mode])
    end
    for i, item in ipairs(items) do item.order = i end
    settings[SORT_KEY] = mode
    rc:write({ [coll_name] = true })
    return true
end

-- The sort in force in a collection ("shuffle" while the order drawn stands),
-- or nil when its order was set by hand.
function GridRenderer.getCollectionSort(coll_name)
    local _coll, settings = collectionAndSettings(coll_name)
    return settings and settings[SORT_KEY]
end

-- Ends the sort of a collection whose order was just set by hand, without
-- saving the collection.
function GridRenderer.clearCollectionSort(coll_name)
    local _coll, settings = collectionAndSettings(coll_name)
    if settings then settings[SORT_KEY] = nil end
end

-- Whether the book at fp belongs to a collection sorted by reading progress.
function GridRenderer.inProgressSort(fp)
    if not fp then return false end
    local ok_rc, rc = pcall(require, "readcollection")
    if not (ok_rc and rc and rc.coll) then return false end
    fp = ffiUtil.realpath(fp) or fp
    for name, coll in pairs(rc.coll) do
        local sort = coll[fp] and SORTS[GridRenderer.getCollectionSort(name)]
        if sort and sort.value == bookPercent then return true end
    end
    return false
end

-- ---------------------------------------------------------------------------
-- makeSortMenuItem(opts) → menu item
--
-- "Sort" row for modules backed by a ReadCollection. Each sub-item sorts the
-- collection and keeps it sorted that way (see sortCollection). The sort in
-- force is the right-side value and the checked radio; the title stays static.
--
-- opts:
--   _lc          function   translate function (ctx_menu._)
--   getCollName  function   () → collection name | nil
--   getCount     function   () → number of books; the row is enabled above 1
--   refresh      function   () repaints the module
--   onSorted     function?  () runs after a successful sort, before refresh
--   separator    boolean?   draws a separator below the row
-- ---------------------------------------------------------------------------
function GridRenderer.makeSortMenuItem(opts)
    local _lc = opts._lc
    local modes = {
        { "title_asc",    _lc("Title (A–Z)") },
        { "title_desc",   _lc("Title (Z–A)") },
        { "author_asc",   _lc("Author (A–Z)") },
        { "percent_asc",  _lc("% Read (ascending)") },
        { "percent_desc", _lc("% Read (descending)") },
        { "shuffle",      _lc("Shuffle") },
    }
    local labels = {}
    for _i, entry in ipairs(modes) do labels[entry[1]] = entry[2] end

    local function appliedMode()
        return GridRenderer.getCollectionSort(opts.getCollName())
    end

    return {
        text_func           = function() return _lc("Sort") end,
        mandatory_func      = function() return labels[appliedMode()] or "" end,
        enabled_func        = function() return opts.getCount() > 1 end,
        separator           = opts.separator,
        sub_item_table_func = function()
            local sub = {}
            for _i, entry in ipairs(modes) do
                local mode = entry[1]
                sub[#sub + 1] = {
                    text           = entry[2],
                    radio          = true,
                    separator      = (mode == "shuffle") or nil,
                    checked_func   = function() return appliedMode() == mode end,
                    keep_menu_open = true,
                    callback       = function()
                        local name = opts.getCollName()
                        if name and GridRenderer.sortCollection(name, mode) then
                            if opts.onSorted then opts.onSorted() end
                            opts.refresh()
                        end
                    end,
                }
            end
            return sub
        end,
    }
end

-- ---------------------------------------------------------------------------
-- clearRowCaches(ctx) — invalidates every row module's cached file list
-- (ctx[cache_key], populated lazily on a row module's first build() call
-- within a given ctx and never invalidated again for that ctx's lifetime).
--
-- Needed because a "kept-alive" ctx (sui_screen_engine.lua's
-- _refreshImmediate with keep_cache=true, used after book-hold-dialog
-- actions like status changes, collection membership, or TBR add/remove —
-- full rebuilds are avoided there since cover prefetch and config gathering
-- are expensive) otherwise keeps serving each row's pre-action file list
-- forever: e.g. a book just removed from TBR still shows in the TBR row
-- until the whole screen is rebuilt. Per-row lists are cheap to recompute
-- (a ReadCollection/settings lookup, not the I/O keep_cache protects), so
-- clearing them on every refresh — even a "kept-alive" one — is cheap
-- insurance.
-- ---------------------------------------------------------------------------
function GridRenderer.clearRowCaches(ctx)
    if not ctx then return end
    for key in pairs(GridRenderer._known_row_cache_keys) do
        ctx[key] = nil
    end
end

-- ---------------------------------------------------------------------------
-- makeModule(spec) → M
--
-- High-level factory: generates a complete module (build/getHeight/
-- updateCovers/getMenuItems) from a declarative table. Reduces each
-- concrete "cover row" module to just its actual differences.
--
-- spec:
--   id            string   (required) — settings namespace + M.id
--   name          string   (required) — M.name (name shown in "Add Module")
--   label         string?  — default section label text
--   label_fn      function? (pfx) -> string — dynamic label (overrides label)
--                  A module declaring neither has no section label and
--                  reserves no label height; M.getGridHeight(ctx) exposes the
--                  height of the grid alone.
--   default_on    bool?    (default false)
--   is_book_mod   bool?    (default false) — see sui_moduleregistry.lua
--   max_items     number?  (default 5)
--   paged         bool?    (default false) — see GridRenderer.build
--   getFileList   function (ctx) -> { fp, ... }  (required unless getSource)
--   cache_key     string?
--   filterItem    function? (fp, ctx) -> bool
--   labelForItem  function? (bd) -> string
--   getSource     function? (ctx) -> { getFileList, filterItem?, labelForItem?, cell? }
--       — resolves the book source on every build, for modules whose source
--       changes at runtime (see engines/sui_book_sources.lua's Sources.bind).
--       When present, the three static fields above are not used. A source
--       with a `cell` ({ renderCell, getCellHeight, updateCovers }) replaces
--       the spec's cell hooks while it is the active source.
--   getSources    function? (ctx) -> { source, ... } — every source getSource
--       may return; the grid is as tall as the tallest of their cells.
--   needs         table?   — M.needs, read by the screen engine (see
--       sui_moduleregistry.lua); e.g. { recent = n } asks for n prefetched
--       recent books in ctx.recent_fps.
--   progress_style  table?  { default=style, locked=style, allowed={style,...} }
--       — see GridRenderer.getProgressStyle's doc comment for the full
--       field reference and the values a style can take.
--   badges        table?   { pages=mode, series=mode, new=mode }
--       — Library-style corner badges (see GridRenderer.applyBadges). Size
--       is a per-module setting (GridRenderer.getBadgeScale); color
--       defaults to the Style "Badges" settings but can be overridden per
--       module instance (see badge_colors below). The fourth Library badge, Progress, is
--       not here — it's progress_style="badge" above.
--   badge_colors  bool?    (default true) — when true, each enabled badge
--       (pages/series/new, and the progress corner badge) gets its own
--       "Color" submenu (Follow Style/Dark/Light) next to its toggle.
--       Set to false for a module that wants a shorter menu and is fine
--       always following the Style color.
--   extra_settings  { { key, label, default }, ... }?  — additional toggles
--       (settings key = pfx..id.."_"..key; appear in the menu after the
--       default toggles; the value read is accessible to getFileList/
--       filterItem via SUISettings, not passed automatically — each spec
--       reads what it needs from its own closure)
--   text_elems    string[]?  (default { "label" }) — every text element of the
--       module, all reset together with it. The menu lists only the grid's own
--       "label" element; the others are configured by the module itself
--   text_label    string?    (default "Progress Text") — title of the entry
--       of the "label" element in the Appearance menu
--   extra_menu_items_before  function? (ctx_menu) -> { item, ... }
--   extra_menu_items_after   function? (ctx_menu) -> { item, ... }
--   extra_appearance_items   function? (ctx_menu) -> { item, ... }
--       — rows appended to the Appearance submenu.
--   updateCovers  function? — replaces GridRenderer.updateCovers (e.g. for
--       a more sophisticated in-place patch optimization)
--   updateStats   function? — replaces GridRenderer.updateStats (the
--       in-place percent bar/text patch tried before a full build() on the
--       debounced post-reader-return refresh — see that function's own doc
--       comment for exactly what it patches and when it bails to a full
--       rebuild instead). Only needed if a module's cell layout isn't the
--       default "cover + bar + text" shape GridRenderer.build() produces
--       (e.g. it uses spec.renderCell) and still wants a working fast path;
--       renderCell-based modules (e.g. Collections) get a correct, safe
--       default of "always fall back to build()" without setting this.
--   enabled_key   string?  (default id.."_enabled")
--   isEnabled     function? (pfx) -> bool — replaces enabled_key/default_on
--   grid          bool?    (default false) — when true, exposes "Rows"
--       (1-3) and "Columns" (4-6) in the menu, read/saved via
--       GridRenderer.getGridRows/getGridCols (settings pfx..id.."_grid_rows"/
--       "_grid_cols"). When false, the module stays a single row with
--       max_items columns.
--   cols_choice   bool?    (default false) — lightweight sibling of
--       spec.grid: exposes a single "Number of Books" choice (4 to 6) in
--       the menu, backed by the same GridRenderer.getGridCols/setGridCols
--       storage (settings pfx..id.."_grid_cols"), but never reads/writes
--       grid_rows — the module stays a single row, only the column count
--       changes. Ignored when spec.grid is true (that already covers
--       columns, with rows on top). Use for single-row "cover row" modules
--       that should let the user pick how many covers are shown without
--       gaining spec.grid's multi-row/pagination behaviour.
--   default_rows  number?  (default 1) — only relevant with spec.grid = true
--   default_cols  number?  (default max_items or 5) — relevant with
--       spec.grid = true or spec.cols_choice = true
-- ---------------------------------------------------------------------------
function GridRenderer.makeModule(spec)
    assert(spec.id, "makeModule: spec.id is required")
    assert(spec.getFileList or spec.getSource, "makeModule: spec.getFileList or spec.getSource is required")
    assert(not spec.getSources or spec.getSource, "makeModule: spec.getSources requires spec.getSource")

    local id             = spec.id
    local progress_style = spec.progress_style or {}
    local badges         = spec.badges or {}

    local M = {}
    M.id          = id
    M.name        = spec.name or id
    M.category    = spec.category
    M.label       = spec.label
    M.enabled_key = spec.enabled_key or (id .. "_enabled")
    M.default_on  = spec.default_on or false
    M.has_covers  = true
    -- Under-cover text (progress % / custom labelForItem / collection name).
    M.text_elems  = spec.text_elems or { "label" }
    -- The label is bold until the user picks another variant.
    Config.declareTextVariants(id, { label = "bold" })
    if spec.is_book_mod then M.is_book_mod = true end
    if spec.needs        then M.needs        = spec.needs end
    if spec.isEnabled    then M.isEnabled    = spec.isEnabled end

    local row_opts = {
        id            = id,
        max_items     = spec.max_items or 5,
        cache_key     = spec.cache_key,
        paged         = spec.paged,
        filterItem    = spec.filterItem,
        labelForItem  = spec.labelForItem,
        progress_style = progress_style,
        -- renderCell/getCellHeight: see the notes in GridRenderer.build/
        -- getHeight. Allow a spec to fully replace the "book cover" cell
        -- with its own (e.g. sui_module_collections.lua).
        renderCell    = spec.renderCell,
        getCellHeight = spec.getCellHeight,
        -- Library-style corner badges — opt-in per module, see
        -- GridRenderer.applyBadges. { pages=mode, series=mode, new=mode },
        -- same "on"/"off"/"locked_*" convention as elsewhere in this file.
        -- (Progress is not here — it's one of the progress_style values
        -- above; see GridRenderer.getProgressStyle's doc comment.)
        badges        = spec.badges,
    }
    GridRenderer.registerRowCache(spec.cache_key or ("_row_fps_" .. id))

    -- Read from settings on every call (not once in makeModule), since the
    -- user can change them at runtime via the "Rows"/"Columns" menu below.
    --
    -- spec.cols_choice is the lightweight sibling of spec.grid: it reuses
    -- the same GRID_COLS_MIN/MAX (4-6) + getGridCols/setGridCols storage,
    -- but never touches grid_rows, so build()/getHeight() fall back to
    -- their own "grid_rows or 1" default — the module stays a single row,
    -- only the column count is user-editable. Use this instead of
    -- spec.grid whenever a module is a single "cover row" that should not
    -- gain pagination/multi-row layout.
    local function _gridDims(pfx)
        if spec.grid then
            return GridRenderer.getGridRows(pfx, id, spec.default_rows),
                   GridRenderer.getGridCols(pfx, id, spec.default_cols or spec.max_items)
        end
        if spec.cols_choice then
            return nil, GridRenderer.getGridCols(pfx, id, spec.default_cols or spec.max_items)
        end
        return nil, nil
    end

    -- Label text may depend on the module instance (spec.label_fn).
    function M.getLabel(ctx)
        return SectionLabel.makeDescriptor(id, spec.label_fn and spec.label_fn(ctx.pfx) or spec.label, ctx)
    end

    function M.build(w, ctx)
        local source = spec.getSource and spec.getSource(ctx) or spec
        -- Takes ctx per call: row_opts outlives the screen it was built for.
        row_opts.getFileList  = source.getFileList
        row_opts.filterItem   = source.filterItem
        row_opts.labelForItem = source.labelForItem
        -- A source may bring its own kind of cell.
        local cell = source.cell
        row_opts.renderCell    = cell and cell.renderCell    or spec.renderCell
        row_opts.getCellHeight = cell and cell.getCellHeight or spec.getCellHeight
        row_opts.updateCovers  = cell and cell.updateCovers  or spec.updateCovers
        row_opts.grid_rows, row_opts.grid_cols = _gridDims(ctx.pfx)
        -- Read at build time (not once in makeModule) so a change made in
        -- the "Long press on cover" submenu takes effect on the next repaint.
        row_opts.hold_mode = Config.getCoverHoldMode(id, ctx.pfx)
        return GridRenderer.build(w, ctx, row_opts)
    end

    -- Height hooks of the cells of every source the module may show.
    local function _cellHooks(ctx)
        if not spec.getSources then return nil end
        local hooks = {}
        for _i, source in ipairs(spec.getSources(ctx)) do
            hooks[#hooks + 1] = source.cell and source.cell.getCellHeight or false
        end
        return hooks
    end

    local function _heightOpts(ctx)
        local grid_rows, grid_cols = _gridDims(ctx and ctx.pfx)
        return {
            id             = id,
            progress_style = progress_style,
            max_items      = spec.max_items or 5,
            grid_rows      = grid_rows,
            grid_cols      = grid_cols,
            getCellHeight  = spec.getCellHeight,
            cell_hooks     = _cellHooks(ctx),
        }
    end

    -- Height of the cover grid alone; M.getHeight adds the section label when
    -- the module declares one.
    function M.getGridHeight(ctx)
        return GridRenderer.getGridHeight(ctx, _heightOpts(ctx))
    end

    function M.getHeight(ctx)
        if not (spec.label or spec.label_fn) then return M.getGridHeight(ctx) end
        return GridRenderer.getHeight(ctx, _heightOpts(ctx))
    end

    -- Covers are patched the way the cell kind the widget was built with does.
    function M.updateCovers(widget, ctx)
        local update = widget and widget._update_covers
        if update then return update(widget, ctx) end
        return GridRenderer.updateCovers(widget, ctx)
    end

    -- In-place stats refresh (percent bar/text only — see
    -- GridRenderer.updateStats' doc comment for exactly what is and isn't
    -- patched). Reuses the same row_opts table M.build keeps current on
    -- every call, so grid_rows/grid_cols/getFileList/filterItem/etc. here
    -- always agree with what M.build most recently used.
    function M.updateStats(widget, ctx)
        if spec.updateStats then return spec.updateStats(widget, ctx) end
        return GridRenderer.updateStats(widget, ctx, row_opts)
    end

    function M.getMenuItems(ctx_menu)
        local _lc    = ctx_menu._
        local refresh = ctx_menu.refresh
        local pfx    = ctx_menu.pfx
        local items  = {}

        if spec.extra_menu_items_before then
            for _, it in ipairs(spec.extra_menu_items_before(ctx_menu)) do
                items[#items + 1] = it
            end
        end

        -- Size / Appearance / Progress and Badges are grouped into their
        -- own submenus instead of sitting as ~13 flat sibling rows.
        local size_group = {}

        size_group[#size_group + 1] = Config.makeScaleItem{
            text_func    = function() return _lc("Scale") end,
            enabled_func = function() return not Config.isScaleLinked() end,
            title        = _lc("Scale"),
            info         = _lc("Scale for this module.\n100% is the default size."),
            get          = function() return Config.getModuleScalePct(id, pfx) end,
            set          = function(v) Config.setModuleScale(v, id, pfx) end,
            refresh      = refresh,
        }
        size_group[#size_group + 1] = Config.makeScaleItem{
            text_func = function() return _lc("Cover Size") end,
            separator = (spec.grid or spec.cols_choice) and true or false,
            title     = _lc("Cover Size"),
            info      = _lc("Scale for the cover thumbnails only.\nText and progress bar follow the module scale.\n100% is the default size."),
            get       = function() return Config.getThumbScalePct(id, pfx) end,
            set       = function(v) Config.setThumbScale(v, id, pfx) end,
            refresh   = refresh,
        }

        if spec.cols_choice then
            -- Lightweight sibling of the "Grid size" double-stepper below:
            -- same single-value spin dialog
            -- (Config.makeStepperItem) for a consistent widget/feel across
            -- the whole "Proportions" submenu, but only Columns (4-6) — no Rows —
            -- reusing the same GRID_COLS_MIN/MAX-backed storage. See
            -- _gridDims' doc comment above for why this doesn't also
            -- expose Rows.
            size_group[#size_group + 1] = Config.makeStepperItem{
                text_func     = function() return _lc("Number of Books") end,
                title         = _lc("Number of Books"),
                get           = function() return GridRenderer.getGridCols(pfx, id, spec.default_cols or spec.max_items) end,
                set           = function(v) GridRenderer.setGridCols(pfx, id, v) end,
                value_min     = GridRenderer.GRID_COLS_MIN,
                value_max     = GridRenderer.GRID_COLS_MAX,
                default_value = spec.default_cols or spec.max_items or 5,
                refresh       = refresh,
            }
        end

        if spec.grid then
            -- Columns + Rows in the same dialog, one Apply, instead of two
            -- separate spin dialogs.
            size_group[#size_group + 1] = Config.makeDoubleStepperItem{
                text_func = function() return _lc("Grid size") end,
                value_func = function()
                    return T(_lc("%1 × %2"),
                              GridRenderer.getGridCols(pfx, id, spec.default_cols or spec.max_items),
                              GridRenderer.getGridRows(pfx, id, spec.default_rows))
                end,
                mandatory_func = function()
                    return T(_lc("%1 × %2"),
                              GridRenderer.getGridCols(pfx, id, spec.default_cols or spec.max_items),
                              GridRenderer.getGridRows(pfx, id, spec.default_rows))
                end,
                title     = _lc("Grid size"),
                left = {
                    text          = _lc("Columns"),
                    get           = function() return GridRenderer.getGridCols(pfx, id, spec.default_cols or spec.max_items) end,
                    set           = function(v) GridRenderer.setGridCols(pfx, id, v) end,
                    value_min     = GridRenderer.GRID_COLS_MIN,
                    value_max     = GridRenderer.GRID_COLS_MAX,
                    default_value = spec.default_cols or spec.max_items or 5,
                },
                right = {
                    text          = _lc("Rows"),
                    get           = function() return GridRenderer.getGridRows(pfx, id, spec.default_rows) end,
                    set           = function(v) GridRenderer.setGridRows(pfx, id, v) end,
                    value_min     = GridRenderer.GRID_ROWS_MIN,
                    value_max     = GridRenderer.GRID_ROWS_MAX,
                    default_value = spec.default_rows or 1,
                },
                refresh = refresh,
            }
        end

        local appearance_extra = {}
        local lbl = spec.label_fn and spec.label_fn(pfx) or spec.label
        if lbl then
            appearance_extra[#appearance_extra + 1] = Config.makeLabelToggleItem(id, refresh, _lc)
            appearance_extra[#appearance_extra + 1] = Config.makeLabelPlacementItem(id, refresh, _lc)
        end
        if spec.extra_appearance_items then
            for _, it in ipairs(spec.extra_appearance_items(ctx_menu)) do
                appearance_extra[#appearance_extra + 1] = it
            end
        end

        local behaviour_rows = {
            Config.makeCoverHoldModeItem{
                mod_id            = id,
                pfx               = pfx,
                refresh           = refresh,
                _lc               = _lc,
                book_dialog_label = spec.hold_dialog_label,
            },
        }

        local badge_rows = nil
        if not spec.renderCell then
            local pb_group = {}
            local badge_colors_on = spec.badge_colors ~= false

            -- Badge size first so it is easy to find among the badge rows.
            pb_group[#pb_group + 1] = Config.makeBadgeSizeItem{
                separator = true,
                info      = _lc("Scale for this module's corner badges (progress, pages, series, new book)."),
                get       = function() return Config.getBadgeScalePct(id, pfx) end,
                set       = function(v) Config.setBadgeScale(v, id, pfx) end,
                refresh   = refresh,
                _lc       = _lc,
            }

            -- "Follow Style" (nil) / Dark / Light / Accent / Secondary, the same
            -- choice for every badge.
            local function _colorItem(text, badge_key, enabled_func)
                return Config.makeRadioSubmenuItem{
                    text         = text,
                    enabled_func = enabled_func,
                    options      = SUIStyle.badgeColorOptions(_lc, _lc("Follow Style")),
                    get          = function() return SUIStyle.badgeChoiceShown(GridRenderer.getBadgeColorOverride(pfx, id, badge_key)) end,
                    set          = function(v) GridRenderer.setBadgeColor(pfx, id, badge_key, v) end,
                    refresh      = refresh,
                }
            end

            -- Each badge's settings (style/toggle + color) are grouped
            -- into one named submenu instead of sitting as flat sibling
            -- rows — "Progress Indicator" for progress, and likewise for
            -- the other three badges below.

            -- Progress Style is one picker covering all six visual states
            -- (see GridRenderer.getProgressStyle's doc comment).
            if not progress_style.locked then
                local all_styles = {
                    { value = "none",     label = _lc("None") },
                    { value = "bar",      label = _lc("Bar") },
                    { value = "text",     label = _lc("Text") },
                    { value = "bar_text", label = _lc("Bar + Text") },
                    { value = "overlay",  label = _lc("Round Overlay") },
                    { value = "badge",    label = _lc("Corner Badge") },
                }
                local style_options = all_styles
                if progress_style.allowed then
                    local allowed_set = {}
                    for _, a in ipairs(progress_style.allowed) do allowed_set[a] = true end
                    style_options = {}
                    for _, o in ipairs(all_styles) do
                        if allowed_set[o.value] then style_options[#style_options + 1] = o end
                    end
                end
                local progress_group = {
                    Config.makeRadioSubmenuItem{
                        text    = _lc("Progress Style"),
                        options = style_options,
                        get     = function() return GridRenderer.getProgressStyle(pfx, id, progress_style) end,
                        set     = function(v) GridRenderer.setProgressStyle(pfx, id, v) end,
                        refresh = refresh,
                    },
                }
                if badge_colors_on then
                    progress_group[#progress_group + 1] = _colorItem(_lc("Progress Badge Color"), "progress", function()
                        return GridRenderer.getProgressStyle(pfx, id, progress_style) == "badge"
                    end)
                end
                pb_group[#pb_group + 1] = {
                    text_func  = function() return _lc("Progress Indicator") end,
                    value_func = function()
                        local style = GridRenderer.getProgressStyle(pfx, id, progress_style)
                        for _, o in ipairs(style_options) do
                            if o.value == style then return o.label end
                        end
                        return ""
                    end,
                    sub_item_table = progress_group,
                }
            end

            -- Library-style corner badges — only shown for modules that opt
            -- in via spec.badges (not every book-grid module needs all
            -- three; e.g. "New"/"Series" are redundant on the New Books
            -- module itself). Color and size are both per-module here —
            -- color falls back to the Style color when left on
            -- "Follow Style"; size (below) is independent from every
            -- other module and from the Library grid's own badge size —
            -- see GridRenderer.getBadgeScale's doc comment for why.
            if not _toggleLocked(badges.pages) then
                local pages_group = {
                    {
                        text           = _lc("Pages Badge"),
                        checked_func   = function() return GridRenderer.showBadgePages(pfx, id, badges.pages) end,
                        keep_menu_open = true,
                        callback       = function()
                            SUISettings:saveSetting(pfx .. id .. "_badge_pages",
                                not GridRenderer.showBadgePages(pfx, id, badges.pages))
                            refresh()
                        end,
                    },
                }
                if badge_colors_on then
                    pages_group[#pages_group + 1] = _colorItem(_lc("Pages Badge Color"), "pages", function()
                        return GridRenderer.showBadgePages(pfx, id, badges.pages)
                    end)
                end
                pb_group[#pb_group + 1] = {
                    text_func  = function() return _lc("Pages Badge") end,
                    value_func = function()
                        return GridRenderer.showBadgePages(pfx, id, badges.pages) and _lc("On") or _lc("Off")
                    end,
                    sub_item_table = pages_group,
                }
            end
            if not _toggleLocked(badges.series) then
                local series_group = {
                    {
                        text           = _lc("Series Badge"),
                        checked_func   = function() return GridRenderer.showBadgeSeries(pfx, id, badges.series) end,
                        keep_menu_open = true,
                        callback       = function()
                            SUISettings:saveSetting(pfx .. id .. "_badge_series",
                                not GridRenderer.showBadgeSeries(pfx, id, badges.series))
                            refresh()
                        end,
                    },
                }
                if badge_colors_on then
                    series_group[#series_group + 1] = _colorItem(_lc("Series Badge Color"), "series", function()
                        return GridRenderer.showBadgeSeries(pfx, id, badges.series)
                    end)
                end
                pb_group[#pb_group + 1] = {
                    text_func  = function() return _lc("Series Badge") end,
                    value_func = function()
                        return GridRenderer.showBadgeSeries(pfx, id, badges.series) and _lc("On") or _lc("Off")
                    end,
                    sub_item_table = series_group,
                }
            end
            if not _toggleLocked(badges.new) then
                local new_options = {
                    { value = "none",   label = _lc("None") },
                    { value = "badge",  label = _lc("Badge") },
                    { value = "ribbon", label = _lc("Ribbon") },
                }
                local new_group = {
                    Config.makeRadioSubmenuItem{
                        text    = _lc("New Book Badge"),
                        options = new_options,
                        get     = function() return GridRenderer.getBadgeNewMode(pfx, id, badges.new) end,
                        set     = function(v) GridRenderer.setBadgeNewMode(pfx, id, v) end,
                        refresh = refresh,
                    },
                }
                if badge_colors_on then
                    new_group[#new_group + 1] = _colorItem(_lc("New Badge Color"), "new", function()
                        return GridRenderer.getBadgeNewMode(pfx, id, badges.new) ~= "none"
                    end)
                end
                pb_group[#pb_group + 1] = {
                    text_func  = function() return _lc("New Book Badge") end,
                    value_func = function()
                        local mode = GridRenderer.getBadgeNewMode(pfx, id, badges.new)
                        for _, o in ipairs(new_options) do
                            if o.value == mode then return o.label end
                        end
                        return ""
                    end,
                    sub_item_table = new_group,
                }
            end

            if #pb_group > 0 then
                badge_rows = pb_group
            end
        end

        for _, es in ipairs(spec.extra_settings or {}) do
            local skey = pfx .. id .. "_" .. es.key
            behaviour_rows[#behaviour_rows + 1] = {
                text           = es.label,
                checked_func   = function() return SUISettings:readSetting(skey) == true
                                              or (SUISettings:readSetting(skey) == nil and es.default) end,
                keep_menu_open = true,
                callback       = function()
                    local cur = SUISettings:readSetting(skey)
                    if cur == nil then cur = es.default end
                    SUISettings:saveSetting(skey, not cur)
                    refresh()
                end,
            }
        end

        local content_rows = nil
        if spec.extra_menu_items_after then
            content_rows = {}
            for _, it in ipairs(spec.extra_menu_items_after(ctx_menu)) do
                content_rows[#content_rows + 1] = it
            end
        end

        return Config.buildModuleMenu({
            items   = #items > 0 and items or nil,
            content = content_rows,
            appearance = {
                size  = size_group,
                text  = {
                    mod_id  = id,
                    elems   = { "label" },
                    labels  = {
                        label = spec.text_label or _lc("Progress Text"),
                    },
                    info    = _lc("Size of this text.\n100% is the default size."),
                    pfx     = pfx,
                    refresh = refresh,
                    _lc     = _lc,
                },
                extra = #appearance_extra > 0 and appearance_extra or nil,
            },
            badges    = badge_rows,
            behaviour = behaviour_rows,
        }, ctx_menu)
    end

    return M
end

return GridRenderer
