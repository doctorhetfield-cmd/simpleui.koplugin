-- sui_mosaic_badges.lua — Simple UI
-- Badges over the book covers of the library grid: pages, series, reading
-- progress and "New", and the fade of finished books. prepare() reads what
-- they need once per cell update; paint() reads no setting.

local BD     = require("ui/bidi")
local Screen = require("device").screen
local _      = require("infra/sui_i18n").translate

local BookStatus   = require("infra/sui_book_status")
local CoverWidgets = require("features/library/sui_cover_widgets")
local Settings     = require("features/library/sui_foldercovers_settings")

-- Badge geometry.
local EDGE_INSET = Screen:scaleBySize(8)
local BAR_H      = Screen:scaleBySize(8)
local BAR_GAP    = Screen:scaleBySize(4)

local M = {}

-- Drops the badges of a cell. Their widgets are shared (see
-- sui_cover_widgets.lua): never freed.
function M.clear(item)
    item._fc_pages_widget  = nil
    item._fc_series_widget = nil
    item._fc_progress      = nil
    item._fc_new_widget    = nil
    item._fc_new_ribbon    = nil
end

-- Page count of a book the book list knows none for: the "p(<n>)" token of
-- its file name.
local function filenamePages(filepath)
    return require("modules/sui_module_books_shared").pageCountFromFilename(filepath)
end

-- Sets the badges of the book cell `item` from `settings`
-- (Settings.badgeSettings) and the series index of its record, if any.
function M.prepare(item, settings, series_index, ReadCollection)
    -- KOReader's record can lack progress for a book (not scanned yet). The
    -- book list cache reads each sidecar once and keeps its progress, status
    -- and page count, so it fills the gaps without touching the disk.
    local known = item.menu and item.menu.getBookInfo and item.menu.getBookInfo(item.filepath)
    if known and known.been_opened and item.percent_finished == nil then
        item.been_opened      = true
        item.percent_finished = known.percent_finished
        item.status           = item.status or known.status
    end

    item._fc_underline_color = Settings.underlineColor()
    item._fc_fade            = Settings.fadeFor(item.status)
    local banner = settings.progress_mode == "banner"
    -- The banner moves the collection mark to the bottom right; it follows
    -- KOReader's "Show collection mark" like the native one.
    item._fc_in_collection = banner and ReadCollection
        and ReadCollection:isFileInCollections(item.filepath) or false

    M.clear(item)
    local scale    = settings.scale
    local cell_min = math.min(item.width or 40, item.height or 40)

    local pages = settings.show_pages and item.status ~= "complete"
        and (known and known.pages or filenamePages(item.filepath))
    if pages then
        item._fc_pages_widget = CoverWidgets.buildRectBadgeWidget(
            pages .. _(" p."), false, cell_min, settings.color_pages, false, scale)
    end
    if settings.show_series and series_index then
        item._fc_series_widget = CoverWidgets.buildRectBadgeWidget(
            "#" .. series_index, false, cell_min, settings.color_series, false, scale)
    end

    -- A book counts as opened whenever percent_finished is non-nil (even 0%,
    -- not yet advanced past page 1) or its status is a marked one.
    if item.percent_finished ~= nil or BookStatus.isMarked(item.status) then
        if banner then
            item._fc_progress = CoverWidgets.buildProgressBadgeDesc(
                math.max(8, math.floor(cell_min * 0.14 * scale)),
                item.status, item.percent_finished, settings.color_progress)
        end
    elseif settings.new_mode == "badge" then
        item._fc_new_widget = CoverWidgets.buildRectBadgeWidget(
            _("New"), true, cell_min, settings.color_new, true, scale)
    elseif settings.new_mode == "ribbon" then
        item._fc_new_ribbon = { color = settings.color_new, scale = scale }
    end
end

-- Bottom corner at the start of the line, above the native progress bar.
local function paintPages(item, bb, cover, margin, mark_size)
    local badge = item._fc_pages_widget
    if not badge then return end
    local x = BD.mirroredUILayout() and cover.x + cover.w - badge.dimen.w - margin or cover.x + margin
    local y
    if item.show_progress_bar then
        local corner  = mark_size or math.floor(math.min(item.width, item.height) / 8)
        local bar_top = cover.y + cover.h - corner + margin
        y = bar_top - BAR_GAP - badge.dimen.h
    else
        y = cover.y + cover.h - badge.dimen.h - margin
    end
    badge:paintTo(bb, x, y)
end

-- Top corner at the start of the line; the left one next to the "New" ribbon,
-- which is always at the right.
local function paintSeries(item, bb, cover, margin)
    local badge = item._fc_series_widget
    if not badge then return end
    local x = BD.mirroredUILayout() and not item._fc_new_ribbon and cover.x + cover.w - badge.dimen.w - margin or cover.x + margin
    badge:paintTo(bb, x, cover.y + EDGE_INSET)
end

-- Top corner at the end of the line, flush with the cover's top edge. Drawn
-- straight onto bb: pixels outside the bookmark are never written.
local function paintProgress(item, bb, cover)
    local desc = item._fc_progress
    if not desc then return end
    local inset = math.floor(math.min(cover.w, cover.h) * CoverWidgets.PROGRESS_INSET)
    local x = BD.mirroredUILayout() and cover.x + inset
        or cover.x + cover.w - (desc.bw + 2 * desc.border) - inset
    CoverWidgets.drawProgressBadge(bb, x, cover.y, desc)
end

-- Same corner as the progress, for books never opened: a badge, or a ribbon
-- across the top right corner.
local function paintNew(item, bb, cover)
    local badge, ribbon = item._fc_new_widget, item._fc_new_ribbon
    if badge then
        local x = BD.mirroredUILayout() and cover.x + EDGE_INSET
            or cover.x + cover.w - badge.dimen.w - EDGE_INSET
        badge:paintTo(bb, x, cover.y + EDGE_INSET)
    elseif ribbon then
        local size = math.max(8, math.floor(math.min(cover.w, cover.h) * 0.1694 * ribbon.scale))
        local span = math.floor(size * 2.5)
        CoverWidgets.paintCornerRibbon(bb, cover.x, cover.x + cover.w, cover.y, cover.h,
            span, math.floor(span * 0.40), _("New"), math.max(7, math.floor(size * 0.26)), ribbon.color)
    end
end

-- Paints the badges of a book cell over its cover at `cover` ({ x, y, w, h }
-- on screen). `mark_size` is the size of KOReader's corner marks, if known.
function M.paint(item, bb, cover, mark_size)
    -- Left margin of the native progress bar.
    local margin = mark_size and math.floor((mark_size - BAR_H) / 2) or EDGE_INSET
    paintPages(item, bb, cover, margin, mark_size)
    paintSeries(item, bb, cover, margin)
    paintProgress(item, bb, cover)
    paintNew(item, bb, cover)
    -- Last, over the cover and its badges.
    if item._fc_fade then bb:lightenRect(cover.x, cover.y, cover.w, cover.h, item._fc_fade) end
end

return M
