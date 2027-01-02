-- sui_heatmap_widgets.lua — Simple UI
-- Reading-heatmap widget builders: pure functions from data tables to
-- KOReader widgets. No DB access and no settings reads here — everything
-- comes in through arguments, so the exact same builders serve both the
-- homescreen card (modules/sui_module_heatmap.lua) and the full-screen popup
-- (screens/sui_heatmap_popup.lua).
--
-- Two grids:
--   HW.buildRangeHeatmap(...)   calendar grid — one cell per day, weekday
--                                rows, columns are weeks, month-start
--                                labels along the top (GitHub-contribution-
--                                graph style)
--   HW.buildDayPartHeatmap(...) weekday x hour-of-day grid — which hours of
--                                the day reading actually happens in
--
-- Shading (both grids): each cell is compared against the busiest single
-- day/hour anywhere in the data passed in, and takes one of five levels —
-- HW.levelColor(0) for no reading, then 1-4 for increasing quarters of that
-- peak. Weeks always start on Monday — this plugin doesn't have a
-- configurable week-start setting, so this matches the Monday-start weeks
-- used elsewhere in Simple UI's own stats screens.

local Blitbuffer      = require("ffi/blitbuffer")
local Device          = require("device")
local SUIStyle        = require("features/sui_style")
local Accent          = require("infra/sui_accent")
local AAPaint         = require("infra/sui_aa_paint")
local Focus           = require("engines/sui_focus")
local Geom            = require("ui/geometry")
local GestureRange    = require("ui/gesturerange")
local BD              = require("ui/bidi")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local InputContainer  = require("ui/widget/container/inputcontainer")
local LeftContainer   = require("ui/widget/container/leftcontainer")
local RightContainer  = require("ui/widget/container/rightcontainer")
local Size            = require("ui/size")
local TextWidget      = require("ui/widget/textwidget")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local Widget          = require("ui/widget/widget")
local Screen          = Device.screen
local _ = require("infra/sui_i18n").translate
local DateNames = require("infra/sui_datenames")

local HW = {}

-- ---------------------------------------------------------------------------
-- Shading
-- ---------------------------------------------------------------------------
local _LEVEL_GRAY  = { 0.16, 0.34, 0.52, 0.70, 0.90 }  -- index 1 = level 0 (none), unused — see HW.levelColor

-- Which of the 5 shading levels (0-4) `seconds` falls into, relative to
-- `max_seconds` (the busiest single day/hour in the data being shown).
function HW.classify(seconds, max_seconds)
    if not seconds or seconds <= 0 or not max_seconds or max_seconds <= 0 then return 0 end
    local ratio = seconds / max_seconds
    if ratio <= 0.25 then return 1 end
    if ratio <= 0.50 then return 2 end
    if ratio <= 0.75 then return 3 end
    return 4
end

-- Level 0 (no reading at all) is always pure white, regardless of the
-- gray scale used for levels 1-4 — an empty cell should read as blank,
-- not as a shade of activity. Levels 1-4 are shades of the accent colour when
-- one is set; the shades are rebuilt when the painted accent colour changes
-- (compared by identity: colour `==` calls into the colour and fails on nil).
local _level_colors, _level_accent = {}, nil
function HW.levelColor(level)
    level = level or 0
    if level == 0 then return SUIStyle.COLOR.surface end
    local accent = Accent.color()
    if not rawequal(accent, _level_accent) then _level_colors, _level_accent = {}, accent end
    local color = _level_colors[level]
    if not color then
        local strength = _LEVEL_GRAY[level + 1] or _LEVEL_GRAY[1]
        color = accent and SUIStyle.shade(accent, strength) or Blitbuffer.gray(strength)
        _level_colors[level] = color
    end
    return color
end

-- A row of heatmap squares drawn by a single widget. `cells[i]` is the fill
-- color of square i, or false to leave its slot empty. Each square is a thin
-- border-colored rectangle with the fill rectangle centered inside it, built
-- from two solid rectangles rather than a bordered FrameContainer (a bordered
-- frame's padding rounding tends to leave a 1px gap at small cell sizes).
-- Squares are `cell_size` wide with `gap` pixels between them, the first one at
-- the start of the reading direction.
local function buildCellRow(cell_size, border, gap, cells, count)
    local inner = math.max(1, cell_size - 2 * border)
    local inset = math.floor((cell_size - inner) / 2)
    local stride = cell_size + gap
    local row = Widget:new{
        dimen = Geom:new{ w = count * cell_size + (count - 1) * gap, h = cell_size },
    }

    function row:getSize()
        return self.dimen
    end

    function row:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        local border_color = SUIStyle.COLOR.gray_strong
        local rtl = BD.mirroredUILayout()
        for i = 1, count do
            local fill = cells[i]
            if fill then
                local cx = x + (rtl and count - i or i - 1) * stride
                AAPaint.fillRect(bb, cx, y, cell_size, cell_size, border_color, 255)
                AAPaint.fillRect(bb, cx + inset, y + inset, inner, inner, fill, 255)
            end
        end
    end

    return row
end

-- ---------------------------------------------------------------------------
-- Shared layout bits
-- ---------------------------------------------------------------------------
-- Mon/Wed/Fri row labels down the left side of both grids, three rows
-- apart (in-between rows unlabeled), same convention as GitHub's own
-- contribution graph. Row 1 is always Monday — see the file header note on
-- week start.
HW.WEEKDAY_LABELS = { [1] = _("Mon"), [3] = _("Wed"), [5] = _("Fri") }

-- Width of the fixed-width weekday-label column, sized to the widest of
-- the three weekday-row-label strings in the given font. Exported so
-- callers that only need to estimate a grid's height (without building it)
-- can reuse the exact same measurement build() will use.
function HW.getWeekdayLabelWidth(fonts)
    local w = 0
    for _, text in pairs(HW.WEEKDAY_LABELS) do
        local tw = TextWidget:new{ text = text, face = fonts.small }
        w = math.max(w, tw:getSize().w)
        tw:free()
    end
    return w
end

-- ---------------------------------------------------------------------------
-- Calendar grid (HW.buildRangeHeatmap)
-- ---------------------------------------------------------------------------
-- Lays [start_t, end_t] out into Monday-start week columns, padded at both
-- ends so every column has a full 7 days (leading/trailing days outside
-- the range are kept but marked in_range = false, rendered as blank
-- spacer cells rather than colored squares).
function HW.buildRangeGrid(daily_map, start_t, end_t)
    -- Days are stepped through the date fields at noon, so a DST change can
    -- neither repeat nor skip one, whatever the time of start_t and end_t.
    local s, e = os.date("*t", start_t), os.date("*t", end_t)
    local start_noon = os.time{ year = s.year, month = s.month, day = s.day, hour = 12 }
    local end_noon   = os.time{ year = e.year, month = e.month, day = e.day, hour = 12 }
    local start_offset = (s.wday + 5) % 7                  -- days back to Monday
    local end_offset   = (8 - e.wday) % 7                  -- days forward to Sunday

    -- Noon-to-noon spans are whole days give or take a DST hour.
    local range_days = math.floor((end_noon - start_noon) / 86400 + 0.5) + 1
    local total_days = start_offset + range_days + end_offset
    local num_cols   = math.ceil(total_days / 7)

    local start_str = os.date("%Y-%m-%d", start_t)
    local end_str   = os.date("%Y-%m-%d", end_t)

    local cols = {}
    local i = -start_offset
    for col = 1, num_cols do
        local col_days = {}
        for row = 1, 7 do
            local t    = os.time{ year = s.year, month = s.month, day = s.day + i, hour = 12 }
            local dstr = os.date("%Y-%m-%d", t)
            local dt   = os.date("*t", t)
            local in_range = (dstr >= start_str and dstr <= end_str)
            col_days[row] = {
                day            = dstr,
                in_range       = in_range,
                is_month_start = (in_range and dt.day == 1),
                month          = dt.month,
                year           = dt.year,
                seconds        = daily_map[dstr] or 0,
            }
            i = i + 1
        end
        cols[col] = col_days
    end
    return cols, num_cols
end

-- Distance from the start of a row of cells painted at `dimen` to screen `x`, along
-- the reading direction.
function HW.gridX(x, dimen)
    if BD.mirroredUILayout() then return dimen.x + dimen.w - 1 - x end
    return x - dimen.x
end

-- The day of `cols` (see HW.buildRangeGrid) at (dx, dy) px from the corner of
-- the first cell; a point between two cells belongs to the nearest one. Nil
-- outside the grid and its range.
function HW.dayAt(cols, cell_size, gap, dx, dy)
    local stride = cell_size + gap
    local col = cols[math.floor((dx + gap / 2) / stride) + 1]
    local cell = col and col[math.floor((dy + gap / 2) / stride) + 1]
    return cell and cell.in_range and cell or nil
end

-- "YYYY-MM-DD" of the latest day of `cols` with reading, or nil.
function HW.lastReadDay(cols)
    for col = #cols, 1, -1 do
        for row = 7, 1, -1 do
            local cell = cols[col][row]
            if cell.in_range and cell.seconds > 0 then return cell.day end
        end
    end
end

-- `widget`, the calendar grid, answering to taps on its days with reading: the
-- day under the finger goes to `on_day`. `first_row` is the painted row of cells
-- the position is measured from. One D-pad stop, which opens the latest day.
local function tappableDays(widget, first_row, cols, cell_size, gap, on_day)
    local size = widget:getSize()
    local ic = InputContainer:new{ dimen = Geom:new{ w = size.w, h = size.h }, widget }
    ic.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = function() return ic.dimen end } },
    }
    function ic:onTap(_arg, ges)
        local origin = first_row.dimen
        local cell = HW.dayAt(cols, cell_size, gap, HW.gridX(ges.pos.x, origin), ges.pos.y - origin.y)
        if cell and cell.seconds > 0 then on_day(cell.day) end
        return true
    end
    return Focus.stop(ic, { on_select = function()
        local day = HW.lastReadDay(cols)
        if day then on_day(day) end
    end })
end

-- Whether a label of `text_w` starting on column `col` ends within the grid.
function HW.labelFits(col, num_cols, cell_size, gap, text_w)
    return text_w <= (num_cols - col) * (cell_size + gap) + cell_size
end

-- Builds the month-start label row + the 7-row/num_cols-column calendar
-- grid for [start_t, end_t]. Returns the widget and the cell size actually
-- used (so a caller building a matching legend can reuse it).
--
-- opts.cell_size, when given, forces that exact cell size instead of
-- deriving one from max_width/num_cols — the weekday-label column still
-- sizes itself off `fonts`, but the grid squares themselves stay pinned to
-- the caller's chosen size regardless of what font is used for the
-- labels (see sui_module_heatmap.lua, which renders its labels in a larger
-- font than before but wants its grid cells unchanged).
--
-- opts.on_day(day), when given, makes the days with reading tappable; `day` is
-- "YYYY-MM-DD".
function HW.buildRangeHeatmap(daily_map, start_t, end_t, fonts, max_width, opts)
    local label_fg = opts and opts.label_fg or SUIStyle.COLOR.text_primary
    local cols, num_cols = HW.buildRangeGrid(daily_map, start_t, end_t)

    local gap     = Screen:scaleBySize(2)
    local row_gap = Screen:scaleBySize(2)
    local border  = Size.line.thin

    local wd_label_w = HW.getWeekdayLabelWidth(fonts)
    local cell_size
    if opts and opts.cell_size then
        cell_size = opts.cell_size
    else
        local grid_width = max_width - wd_label_w - gap
        cell_size = math.floor((grid_width - (num_cols - 1) * gap) / num_cols)
        local min_cell = Screen:scaleBySize(8)
        if cell_size < min_cell then cell_size = min_cell end
    end

    local max_seconds = 0
    for _, col_days in ipairs(cols) do
        for _, d in ipairs(col_days) do
            if d.in_range and d.seconds > max_seconds then max_seconds = d.seconds end
        end
    end

    -- One label per calendar month, on the column where that month starts.
    -- The year is prefixed onto January so a range spanning a year
    -- boundary still shows it somewhere ("2026 Jan").
    local month_names = DateNames.monthShort()
    local month_label_col = {}
    local last_month = nil
    for col = 1, num_cols do
        for _, d in ipairs(cols[col]) do
            if d.in_range and d.is_month_start and d.month ~= last_month then
                local text = month_names[d.month]
                if d.month == 1 then text = tostring(d.year) .. " " .. text end
                month_label_col[col] = text
                last_month = d.month
                break
            end
        end
    end

    local sample = TextWidget:new{ text = "Xxx", face = fonts.small }
    local label_h = sample:getSize().h
    sample:free()

    local labels_row = HorizontalGroup:new{ align = "bottom" }
    table.insert(labels_row, HorizontalSpan:new{ width = wd_label_w + gap })
    -- A label that would pass the end of the grid is set against it instead.
    local labels, end_label = {}, nil
    for col, text in pairs(month_label_col) do
        local label = TextWidget:new{ text = text, face = fonts.small, fgcolor = label_fg }
        if HW.labelFits(col, num_cols, cell_size, gap, label:getSize().w) then
            labels[col] = label
        else
            end_label = label
        end
    end
    for col = 1, num_cols do
        local at_end = col == num_cols and end_label
        local label  = at_end or labels[col]
        if label then
            table.insert(labels_row, (at_end and RightContainer or LeftContainer):new{
                dimen = Geom:new{ w = cell_size, h = label_h },
                label,
            })
        else
            table.insert(labels_row, HorizontalSpan:new{ width = cell_size })
        end
        if col < num_cols then table.insert(labels_row, HorizontalSpan:new{ width = gap }) end
    end

    -- Row widgets + row_gap spans are appended directly as top-level
    -- children of `widget` (not nested in their own VerticalGroup): a
    -- VerticalSpan nested two VerticalGroups deep can render with zero
    -- height on this widget set, so everything stays flat one level down.
    local widget = VerticalGroup:new{
        align = "left",
        labels_row,
        VerticalSpan:new{ height = Screen:scaleBySize(6) },
    }
    local first_row
    for row = 1, 7 do
        local row_group = HorizontalGroup:new{ align = "center" }
        local wd_text = HW.WEEKDAY_LABELS[row]
        if wd_text then
            table.insert(row_group, LeftContainer:new{
                dimen = Geom:new{ w = wd_label_w, h = cell_size },
                TextWidget:new{ text = wd_text, face = fonts.small, fgcolor = label_fg },
            })
        else
            table.insert(row_group, HorizontalSpan:new{ width = wd_label_w })
        end
        table.insert(row_group, HorizontalSpan:new{ width = gap })

        local cells = {}
        for col = 1, num_cols do
            local d = cols[col][row]
            cells[col] = d.in_range and HW.levelColor(HW.classify(d.seconds, max_seconds)) or false
        end
        local cell_row = buildCellRow(cell_size, border, gap, cells, num_cols)
        first_row = first_row or cell_row
        table.insert(row_group, cell_row)
        table.insert(widget, row_group)
        if row < 7 then table.insert(widget, VerticalSpan:new{ width = row_gap }) end
    end

    if opts and opts.on_day then
        widget = tappableDays(widget, first_row, cols, cell_size, gap, opts.on_day)
    end
    return widget, cell_size
end

-- ---------------------------------------------------------------------------
-- Day-part grid (HW.buildDayPartHeatmap)
-- ---------------------------------------------------------------------------
-- Formats hour `h` (0-23) as a compact column label. is_12h mirrors
-- sui_module_clock.lua's own G_reader_settings:isTrue("twelve_hour_clock")
-- read — passed in rather than read here, keeping this file free of
-- settings access.
local function formatHourLabel(h, is_12h)
    if is_12h then
        local h12 = h % 12
        if h12 == 0 then h12 = 12 end
        return tostring(h12) .. (h < 12 and "a" or "p")
    end
    return string.format("%02d", h)
end

-- Builds the hour-of-day label row + the 7-row/24-column grid: one column
-- per hour (0-23), one row per weekday (row 1 = Monday). weekday_hour_map
-- is { [1..7] = { [0..23] = seconds } } — see
-- HD.getWeekdayHourReadingData. Returns the widget and the cell size used.
--
-- opts.cell_size, when given, forces that exact cell size — see
-- HW.buildRangeHeatmap's own opts.cell_size for the rationale.
function HW.buildDayPartHeatmap(weekday_hour_map, fonts, max_width, is_12h, opts)
    local label_fg = opts and opts.label_fg or SUIStyle.COLOR.text_primary
    local num_cols = 24
    local gap      = Screen:scaleBySize(2)
    local row_gap  = Screen:scaleBySize(2)
    local border   = Size.line.thin

    local wd_label_w = HW.getWeekdayLabelWidth(fonts)
    local cell_size
    if opts and opts.cell_size then
        cell_size = opts.cell_size
    else
        local grid_width = max_width - wd_label_w - gap
        cell_size = math.floor((grid_width - (num_cols - 1) * gap) / num_cols)
        local min_cell = Screen:scaleBySize(8)
        if cell_size < min_cell then cell_size = min_cell end
    end

    local max_seconds = 0
    for wd = 1, 7 do
        for h = 0, 23 do
            local secs = weekday_hour_map[wd] and weekday_hour_map[wd][h] or 0
            if secs > max_seconds then max_seconds = secs end
        end
    end

    -- Hour labels every 3 columns (00, 03, ... 21 in 24h format) — every
    -- column would be too dense to read at this cell size.
    local sample = TextWidget:new{ text = "00", face = fonts.small }
    local label_h = sample:getSize().h
    sample:free()

    local labels_row = HorizontalGroup:new{ align = "bottom" }
    table.insert(labels_row, HorizontalSpan:new{ width = wd_label_w + gap })
    for h = 0, num_cols - 1 do
        if h % 3 == 0 then
            table.insert(labels_row, LeftContainer:new{
                dimen = Geom:new{ w = cell_size, h = label_h },
                TextWidget:new{ text = formatHourLabel(h, is_12h), face = fonts.small, fgcolor = label_fg },
            })
        else
            table.insert(labels_row, HorizontalSpan:new{ width = cell_size })
        end
        if h < num_cols - 1 then table.insert(labels_row, HorizontalSpan:new{ width = gap }) end
    end

    local widget = VerticalGroup:new{
        align = "left",
        labels_row,
        VerticalSpan:new{ height = Screen:scaleBySize(6) },
    }
    for row = 1, 7 do
        local row_group = HorizontalGroup:new{ align = "center" }
        local wd_text = HW.WEEKDAY_LABELS[row]
        if wd_text then
            table.insert(row_group, LeftContainer:new{
                dimen = Geom:new{ w = wd_label_w, h = cell_size },
                TextWidget:new{ text = wd_text, face = fonts.small, fgcolor = label_fg },
            })
        else
            table.insert(row_group, HorizontalSpan:new{ width = wd_label_w })
        end
        table.insert(row_group, HorizontalSpan:new{ width = gap })

        local cells = {}
        for h = 0, num_cols - 1 do
            local secs = weekday_hour_map[row] and weekday_hour_map[row][h] or 0
            cells[h + 1] = HW.levelColor(HW.classify(secs, max_seconds))
        end
        table.insert(row_group, buildCellRow(cell_size, border, gap, cells, num_cols))
        table.insert(widget, row_group)
        if row < 7 then table.insert(widget, VerticalSpan:new{ width = row_gap }) end
    end

    return widget, cell_size
end

-- ---------------------------------------------------------------------------
-- Legend
-- ---------------------------------------------------------------------------
-- "Less [ ][ ][ ][ ][ ] More" — five sample cells, one per shading level.
-- cell_size defaults to a fixed comfortable size for the full-screen
-- popup; callers with their own scaled cell size (the homescreen card, to
-- keep the legend in step with its own grid) can pass one in. `label_fg` is
-- the colour of the "Less"/"More" labels.
function HW.buildLegend(fonts, cell_size, label_fg)
    label_fg = label_fg or SUIStyle.COLOR.text_primary
    local gap    = Screen:scaleBySize(3)
    local cell   = cell_size or Screen:scaleBySize(11)
    local border = Size.line.thin

    local row = HorizontalGroup:new{ align = "center" }
    table.insert(row, TextWidget:new{ text = _("Less"), face = fonts.small, fgcolor = label_fg })
    table.insert(row, HorizontalSpan:new{ width = gap * 2 })
    local levels = {}
    for level = 0, 4 do levels[level + 1] = HW.levelColor(level) end
    table.insert(row, buildCellRow(cell, border, gap, levels, 5))
    table.insert(row, HorizontalSpan:new{ width = gap * 2 })
    table.insert(row, TextWidget:new{ text = _("More"), face = fonts.small, fgcolor = label_fg })
    return row
end

return HW
