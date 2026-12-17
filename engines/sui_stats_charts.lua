-- sui_stats_charts.lua — Simple UI
-- Small statistics glyphs and bar charts drawn straight onto the screen buffer
-- with anti-aliased shapes (no image buffers of their own: the corner masks
-- come from the shared raster cache). Colours are passed in by the caller, so the
-- glyphs follow the theme, the card surface and night mode.
--
-- Usage:
--   local size, gap = Charts.fitDots(7, avail_w, avail_h, max_size)
--   local row = size and Charts.weekDots{ states = {...}, size = size, gap = gap, color = c }
--
--   local bar_w, gap = Charts.fitBars(24, avail_w, max_bar_w)
--   local chart = bar_w and Charts.bars{ values = {...}, bar_w = bar_w, gap = gap,
--                                        avail_h = h, color = c, highlight = i }
--
--   local faded = Charts.fade(color)   -- same hue, less intense
--   local lines = Charts.lines{ series = { { values = {...}, color = c }, ... }, n = 12, count = 9,
--                               w = avail_w, avail_h = h, line_w = px, dot_r = px }
--
--   local size, gap, cols, gap_x = Charts.fitGrid(7, 26, avail_w, avail_h, max_size, 12)
--   local grid = size and Charts.heatmap{ levels = {...}, size = size, gap = gap,
--                                         gap_x = gap_x, color = c, today = {col, row} }
--
--   local share = Charts.share{ values = {...}, w = avail_w, avail_h = h, bar_h = max_h, color = c }
--   local h = Charts.shareHeight(bar_h, label_h)   -- height of a share bar with labels
--
--   local drums = Charts.odometer{ digits = "001234", rolling = true, w = avail_w,
--                                  avail_h = h, max_w = bar_max, color = c, digit_color = d }
--
--   local bar = Charts.progress{ done = 3, total = 12, mark = 5, w = avail_w, avail_h = h,
--                                bar_h = max_h, color = c }   -- mark: expected amount, optional
--
--   local shelf = Charts.shelf{ done = 123, reading = 12, total = 372, w = avail_w, avail_h = h,
--                               color = c }   -- books on a shelf: solid, leaning and outlined
--
--   local book = Charts.ribbonBook{ done = 123, total = 372, w = avail_w, avail_h = h,
--                                   color = c }   -- closed book, its bookmark as high as done / total
--
--   local piles = Charts.piles{ done = 123, left = 246, w = avail_w, avail_h = h, color = c }
--   piles.second_x   -- where the second pile starts, relative to the first
--
--   local x, y, w, h = Charts.clipRect(buf_w, buf_h, x, y, w, h)  -- nil when outside
--
-- Dot states: "read" (filled), "frozen" (ring) and anything else (faint).
-- Heatmap levels: 0 (no reading) to 4, or false for a cell that does not exist.

local AAPaint         = require("infra/sui_aa_paint")
local Device          = require("device")
local Geom            = require("ui/geometry")
local SUIStyle        = require("features/sui_style")
local UI              = require("infra/sui_core")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

local Charts = {}
local Screen = Device.screen

local MIN_LINE_H    = 12    -- px; a line chart area shorter than this is not legible
local LINE_STEPS    = 8     -- segments per interval of a smoothed line
local LAST_DOT_BOOST = 1.5  -- radius of the last point, relative to the others
local FADE_STRENGTH  = 0.6  -- share of `color` kept by Charts.fade, the rest being surface

local MIN_DOT_SIZE = 5     -- px; smaller dots are not legible
local GAP_RATIO    = 0.7   -- gap between dots, relative to the dot size
local FAINT_ALPHA  = 70    -- 0-255 ink of a dot with no reading
local FULL_ALPHA   = 255

local MIN_BAR_W     = 3     -- px; narrower bars are not legible
local MIN_BAR_H     = 6     -- px; a chart area shorter than this is not legible
local MIN_VALUE_H   = 2     -- px; shortest bar drawn for a non-zero value
local BAR_GAP_RATIO = 0.5   -- gap between bars, relative to the bar width
local BAR_DIM_ALPHA = 110   -- 0-255 ink of the bars that are not highlighted
local BASE_ALPHA    = 70    -- 0-255 ink of the baseline
local BASE_H        = 1     -- baseline thickness (px)
local BAR_RADIUS    = 3     -- max corner radius of a bar (px)
local LABEL_GAP     = 2     -- space between the baseline and the axis labels (px)
local PAIR_GAP      = 1     -- space between the two bars of a pair (px)

local MIN_CELL        = 4     -- px; smaller heatmap cells are not legible
local CELL_GAP_RATIO  = 0.25  -- gap between heatmap cells, relative to the cell size
local CELL_RADIUS_PCT = 0.25  -- corner radius of a heatmap cell, relative to its size
local LEVEL_ALPHA     = { [0] = 55, 105, 150, 205, 255 }  -- 0-255 ink per heatmap level

local MIN_DRUM_W     = 8     -- px; narrower drums are not legible
local DRUM_RATIO     = 1.4   -- drum height, relative to its width
local DRUM_GAP_RATIO = 0.12  -- gap between drums, relative to the drum width
local DRUM_RADIUS_PCT = 0.22 -- corner radius of a drum, relative to its width
local DRUM_DIGIT_PCT = 0.62  -- digit size, relative to the drum height
local DRUM_PITCH_PCT = 0.8   -- distance between two digits on a turning drum, relative to its height
local DRUM_ROLL_PCT  = 0.3   -- how far the turning drum has moved to its next digit, relative to the pitch

local MIN_SHELF_H    = 24    -- px; a shelf or a book shorter than this is not legible
local SPINE_RATIO    = 0.17  -- width unit of the spines, relative to the shelf height
local SPINE_W        = { 1.5, 1, 1.9, 1.2, 0.9, 1.6, 1.1, 2, 1.3, 1, 1.7 }  -- spine widths, in units, in turn
local SPINE_H        = { 0.94, 0.78, 1, 0.7, 0.88, 0.82, 0.98, 0.74, 0.9, 0.8, 0.96 }  -- spine heights, relative to the shelf
local SPINE_GAP      = 0.1   -- gap between spines, in units
local SPINE_BANDS    = { 0.16, 0.78 }  -- bands across a finished spine, from its top, relative to its height
local LEAN_W         = 1.2   -- thickness of the leaning book, in units
local LEAN_RUN       = 0.26  -- how far its top leans, relative to the shelf height
local LEAN_H         = 0.86  -- its height, relative to the shelf height
local BOOK_ROUND     = 0.28  -- corner radius of the books on a shelf or a pile, relative to the thinnest one

local MARK_HANG      = 0.2   -- how far the bookmark hangs under the book, relative to the full height
local MARK_W         = 0.38  -- its width
local MARK_SIDE      = 1.1   -- its distance from the open side of the book, relative to its width
local MARK_ROUND     = 0.12  -- rounding of its corners, relative to its width
local MARK_NOTCH     = 0.32  -- depth of the notch in its end, relative to its width
local SPINE_ROUND    = 0.15  -- corner radius of the spine of the closed book, relative to the book height
local SPINE_T        = 2     -- thickness of that spine, relative to the covers
local COVER_T        = 2     -- thickness of the covers, relative to the outline
local PAGE_LINE_STEP = 3     -- distance between the page lines, relative to the outline
local PAGE_ALPHA     = 110   -- 0-255 ink of the page lines
local READ_ALPHA     = 95    -- 0-255 ink of the pages under the bookmark

local PILE_BOOKS  = 9     -- books of the taller pile
local PILE_W      = 0.42  -- width of a pile, relative to the width of both
local PILE_RATIO  = 1.4   -- widest a pile gets, relative to its height
local PILE_SPREAD = 1.5   -- start of the second pile when there is room to spare, in pile widths
local PILE_LEFT   = { 0, 0.08, 0.02, 0.1, 0.04, 0, 0.09, 0.03, 0.06 }   -- left edge of each book, from
local PILE_RIGHT  = { 0.05, 0, 0.1, 0.02, 0.08, 0.04, 0, 0.1, 0.06 }    -- the bottom, and right margin, relative to the pile

local MIN_SEGMENT_W = 3     -- px; narrowest share segment drawn for a non-zero value
local SEGMENT_GAP   = 2     -- space between share segments (px)

local function gapFor(size)
    return math.max(1, math.floor(size * GAP_RATIO))
end

-- Largest dot size (and its gap) at which `count` dots fit in avail_w x
-- avail_h, capped at `max_size`. Returns nil when even the smallest legible
-- dots do not fit.
function Charts.fitDots(count, avail_w, avail_h, max_size)
    local size = math.min(max_size, avail_h)
    while size >= MIN_DOT_SIZE do
        local gap = gapFor(size)
        if count * size + (count - 1) * gap <= avail_w then return size, gap end
        size = size - 1
    end
end

local function paintDot(bb, x, y, size, state, color)
    if state == "read" then
        AAPaint.fillPill(bb, x, y, size, size, color, FULL_ALPHA)
    elseif state == "frozen" then
        local thickness = math.max(1, math.floor(size / 6))
        if not AAPaint.strokeRoundedRect(bb, x, y, size, size, size / 2, thickness, color) then
            bb:paintBorder(x, y, size, size, thickness, color)
        end
    else
        AAPaint.fillPill(bb, x, y, size, size, color, FAINT_ALPHA)
    end
end

-- One row of dots, one per entry of `opts.states` (oldest first).
-- opts: states, size (px), gap (px), color.
function Charts.weekDots(opts)
    local states, size, gap = opts.states, opts.size, opts.gap
    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = #states * size + (#states - 1) * gap, h = size }

    function widget:getSize()
        return self.dimen
    end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        for i, state in ipairs(states) do
            paintDot(bb, x + (i - 1) * (size + gap), y, size, state, opts.color)
        end
    end

    return widget
end

-- Width of the slot of one bar, or of a pair of bars.
local function slotWidth(bar_w, paired)
    return paired and 2 * bar_w + PAIR_GAP or bar_w
end

-- Largest bar width (and its gap) at which `count` bars (or pairs of bars, when
-- `paired`) fit in avail_w, capped at `max_w`. Returns nil when even the
-- narrowest legible bars do not fit.
function Charts.fitBars(count, avail_w, max_w, paired)
    local w = max_w
    while w >= MIN_BAR_W do
        local gap = math.max(1, math.floor(w * BAR_GAP_RATIO))
        if count * slotWidth(w, paired) + (count - 1) * gap <= avail_w then return w, gap end
        w = w - 1
    end
end

-- Largest square cell (and its gap) at which `rows` rows of cells and at least
-- `min_cols` columns fit in avail_w x avail_h, capped at `max_size`. Returns the
-- cell size, the gap, the number of columns (up to `max_cols`) and the gap
-- between columns, widened to spread a full set of columns over avail_w. Returns
-- nil when no legible cell size does.
function Charts.fitGrid(rows, max_cols, avail_w, avail_h, max_size, min_cols)
    local size = max_size
    while size >= MIN_CELL do
        local gap = math.max(1, math.floor(size * CELL_GAP_RATIO))
        if rows * size + (rows - 1) * gap <= avail_h then
            local cols = math.min(max_cols, math.floor((avail_w + gap) / (size + gap)))
            if cols >= min_cols then
                local gap_x = gap
                if cols == max_cols and cols > 1 then
                    gap_x = math.max(gap, math.min(size, math.floor((avail_w - cols * size) / (cols - 1))))
                end
                return size, gap, cols, gap_x
            end
        end
        size = size - 1
    end
end

local function paintBar(bb, x, y, w, h, color, alpha)
    if not AAPaint.fillRoundedRect(bb, x, y, w, h, math.min(BAR_RADIUS, w / 2), color, alpha) then
        AAPaint.fillRect(bb, x, y, w, h, color, alpha)
    end
end

local function freeLabels(labels)
    for _, label in ipairs(labels or {}) do
        if label then label:free() end
    end
end

-- One coloured text widget per string (false for ""). Returns the widgets and
-- the widest and tallest sizes.
local function buildTexts(texts, face, color)
    local widgets, widest, tallest = {}, 0, 0
    for i, text in ipairs(texts) do
        if text ~= "" then
            widgets[i] = UI.makeColoredText{ text = text, face = face, fgcolor = color }
            local size = widgets[i]:getSize()
            widest, tallest = math.max(widest, size.w), math.max(tallest, size.h)
        else
            widgets[i] = false
        end
    end
    return widgets, widest, tallest
end

-- Axis labels, one per bar. Returns the labels and their row height, or nil
-- when they would overlap their neighbours.
local function buildLabels(opts)
    local widgets, widest, tallest = buildTexts(opts.labels, opts.label_face, opts.label_color)
    if widest <= slotWidth(opts.bar_w, opts.ghost) + opts.gap then return widgets, tallest + LABEL_GAP end
    freeLabels(widgets)
end

-- Bar chart: one bar per entry of `opts.values` (oldest first), scaled to the
-- largest value, standing on a faint baseline. The bar at `opts.highlight`
-- gets full ink and the others a lighter one; without a highlight all bars
-- get full ink (an index that matches no bar, such as 0, lightens them all).
-- Zero values draw no bar. With `opts.ghost` (one value per bar, same scale), each
-- bar gets a lighter twin on its left, e.g. the same day of the week before;
-- size the chart with fitBars(..., true).
-- opts: values, bar_w, gap (px), avail_h (px; the widget never exceeds it),
--       max_h (optional cap on the bars area, value labels included),
--       peak (optional value that gets the full bar height, to share one scale
--       between charts), color, highlight (optional index) and, for text:
--       labels (axis, one string per bar, "" for none), label_face,
--       label_color, value_labels (strings drawn above the bars, same face
--       and colour).
-- Returns nil when avail_h cannot hold a legible chart. The axis is left out
-- when it would not fit.
function Charts.bars(opts)
    local values, bar_w, gap, color = opts.values, opts.bar_w, opts.gap, opts.color
    local labels, label_h
    if opts.labels then labels, label_h = buildLabels(opts) end
    if labels and opts.avail_h - label_h < MIN_BAR_H then
        freeLabels(labels)
        labels = nil
    end
    label_h = labels and label_h or 0
    local area_h = math.min(opts.max_h or opts.avail_h, opts.avail_h - label_h)
    if area_h < MIN_BAR_H then return nil end

    local value_labels, value_h = nil, 0
    if opts.value_labels then
        local texts, _widest, tallest = buildTexts(opts.value_labels, opts.label_face, opts.label_color)
        value_labels, value_h = texts, tallest
    end
    if area_h - value_h < MIN_BAR_H then
        freeLabels(value_labels)
        value_labels, value_h = nil, 0
    end

    local ghost = opts.ghost
    local peak = opts.peak or 0
    if not opts.peak then
        for i, v in ipairs(values) do peak = math.max(peak, v, ghost and ghost[i] or 0) end
    end

    local slot_w = slotWidth(bar_w, ghost)
    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = #values * slot_w + (#values - 1) * gap, h = area_h + label_h }

    function widget:getSize()
        return self.dimen
    end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        local bars_h = area_h - BASE_H - value_h
        local base_y = y + value_h + bars_h
        AAPaint.fillRect(bb, x, base_y, self.dimen.w, BASE_H, color, BASE_ALPHA)
        for i, v in ipairs(values) do
            local sx = x + (i - 1) * (slot_w + gap)
            local bx = ghost and sx + bar_w + PAIR_GAP or sx
            if ghost and ghost[i] > 0 and peak > 0 then
                local gh = math.max(MIN_VALUE_H, math.floor(ghost[i] / peak * bars_h + 0.5))
                paintBar(bb, sx, base_y - gh, bar_w, gh, color, BAR_DIM_ALPHA)
            end
            if v > 0 and peak > 0 then
                local h = math.max(MIN_VALUE_H, math.floor(v / peak * bars_h + 0.5))
                local alpha = (not opts.highlight or i == opts.highlight) and FULL_ALPHA or BAR_DIM_ALPHA
                paintBar(bb, bx, base_y - h, bar_w, h, color, alpha)
                local value_label = value_labels and value_labels[i]
                if value_label then
                    value_label:paintTo(bb, bx + math.floor((bar_w - value_label:getSize().w) / 2),
                        base_y - h - value_h)
                end
            end
            local label = labels and labels[i]
            if label then
                label:paintTo(bb, sx + math.floor((slot_w - label:getSize().w) / 2), y + area_h + LABEL_GAP)
            end
        end
    end

    function widget:free()
        freeLabels(labels)
        freeLabels(value_labels)
    end

    return widget
end

-- Points (x1, y1, x2, y2, ...) of a smooth curve through (xs[i], ys[i]) that
-- never swings past its neighbouring values (monotone cubic, Fritsch-Carlson),
-- so a value of zero stays on the axis instead of dipping below it.
local function smoothPoints(xs, ys)
    local n = #xs
    if n == 1 then return { xs[1], ys[1] } end
    local d, m, out = {}, {}, {}
    for i = 1, n - 1 do d[i] = (ys[i + 1] - ys[i]) / (xs[i + 1] - xs[i]) end
    m[1], m[n] = d[1], d[n - 1]
    for i = 2, n - 1 do
        m[i] = d[i - 1] * d[i] <= 0 and 0 or (d[i - 1] + d[i]) / 2
    end
    for i = 1, n - 1 do
        if d[i] == 0 then
            m[i], m[i + 1] = 0, 0
        else
            local a, b = m[i] / d[i], m[i + 1] / d[i]
            local q = a * a + b * b
            if q > 9 then
                local t = 3 / math.sqrt(q)
                m[i], m[i + 1] = t * a * d[i], t * b * d[i]
            end
        end
    end
    for i = 1, n - 1 do
        local hx, y0, y1 = xs[i + 1] - xs[i], ys[i], ys[i + 1]
        for k = (i == 1) and 0 or 1, LINE_STEPS do
            local t = k / LINE_STEPS
            local t2, t3 = t * t, t * t * t
            out[#out + 1] = xs[i] + t * hx
            out[#out + 1] = (2 * t3 - 3 * t2 + 1) * y0 + (t3 - 2 * t2 + t) * hx * m[i]
                + (-2 * t3 + 3 * t2) * y1 + (t3 - t2) * hx * m[i + 1]
        end
    end
    return out
end

-- The colour of a second line beside one drawn in `color`: the same hue, less
-- intense (`color` mixed into the surface colour).
function Charts.fade(color)
    return SUIStyle.shade(color, FADE_STRENGTH)
end

-- Line chart: one smooth line per entry of `opts.series`, each scaled to its
-- own largest value (the first series is drawn first, so the last one is on
-- top), over `opts.n` evenly spaced slots on a faint baseline. Only the first
-- `opts.count` slots (default all) are drawn, each with a dot, the last one
-- larger.
-- opts: series ({ values, color } each), n, count (optional), w, avail_h (px;
--       the widget never exceeds it), line_w, dot_r (px) and, for the axis,
--       labels (one string per slot, "" for none), label_face, label_color.
-- Returns nil when avail_h cannot hold a legible chart. The axis is left out
-- when it would not fit.
function Charts.lines(opts)
    local n, w = opts.n, opts.w
    local upto = math.min(opts.count or n, n)
    local dot_r = opts.dot_r
    local pad = math.ceil(dot_r * LAST_DOT_BOOST)   -- room for the largest dot
    local slot_w = n > 1 and (w - 2 * pad) / (n - 1) or 0

    local labels, label_h
    if opts.labels then
        local widest, tallest
        labels, widest, tallest = buildTexts(opts.labels, opts.label_face, opts.label_color)
        if widest <= slot_w then
            label_h = tallest + LABEL_GAP
        else
            freeLabels(labels)
            labels = nil
        end
    end
    label_h = label_h or 0
    local area_h = opts.avail_h - label_h
    if area_h < MIN_LINE_H then
        freeLabels(labels)
        return nil
    end

    -- Geometry relative to the widget's top-left corner.
    local base_y = area_h - BASE_H
    local top_y, bottom_y = pad, base_y - pad
    local xs = {}
    for i = 1, upto do xs[i] = pad + (i - 1) * slot_w end
    local lines = {}
    for s, series in ipairs(opts.series) do
        local top = 0
        for i = 1, upto do top = math.max(top, series.values[i]) end
        local ys = {}
        for i = 1, upto do
            ys[i] = top > 0 and bottom_y - (bottom_y - top_y) * series.values[i] / top or bottom_y
        end
        lines[s] = { pts = smoothPoints(xs, ys), ys = ys, color = series.color }
    end

    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = w, h = area_h + label_h }

    function widget:getSize()
        return self.dimen
    end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        local x1, y1 = x + w - 1, y + area_h - 1
        AAPaint.fillRect(bb, x, y + base_y, w, BASE_H, lines[1].color, BASE_ALPHA)
        for _, line in ipairs(lines) do
            local pts = line.pts
            for i = 1, #pts - 3, 2 do
                AAPaint.strokeCapsule(bb, x + pts[i], y + pts[i + 1], x + pts[i + 2], y + pts[i + 3],
                    opts.line_w, line.color, x, y, x1, y1)
            end
            for i = 1, upto do
                local r = i == upto and dot_r * LAST_DOT_BOOST or dot_r
                local d = math.floor(2 * r + 0.5)
                AAPaint.fillPill(bb, math.floor(x + xs[i] - r + 0.5), math.floor(y + line.ys[i] - r + 0.5),
                    d, d, line.color, FULL_ALPHA)
            end
        end
        for i = 1, n do
            local label = labels and labels[i]
            if label then
                label:paintTo(bb, math.floor(x + pad + (i - 1) * slot_w - label:getSize().w / 2 + 0.5),
                    y + area_h + LABEL_GAP)
            end
        end
    end

    function widget:free()
        freeLabels(labels)
    end

    return widget
end

-- Heatmap: a grid of rounded cells, one column per entry of `opts.levels` (oldest
-- first) and one row per entry of each column (top first); each cell's ink
-- follows its level. `opts.today` = { col, row } outlines the current cell.
-- opts: levels, size (px), gap (px between rows), gap_x (px between columns,
--       defaults to gap), color, today (optional).
function Charts.heatmap(opts)
    local levels, size, gap, color = opts.levels, opts.size, opts.gap, opts.color
    local gap_x = opts.gap_x or gap
    local cols, rows = #levels, #levels[1]
    local radius = math.max(1, math.floor(size * CELL_RADIUS_PCT))
    local outline = math.max(1, math.floor(size / 6))

    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = cols * size + (cols - 1) * gap_x, h = rows * size + (rows - 1) * gap }

    function widget:getSize()
        return self.dimen
    end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        for col, column in ipairs(levels) do
            local cx = x + (col - 1) * (size + gap_x)
            for row, level in ipairs(column) do
                if level then
                    local cy = y + (row - 1) * (size + gap)
                    if not AAPaint.fillRoundedRect(bb, cx, cy, size, size, radius, color, LEVEL_ALPHA[level]) then
                        AAPaint.fillRect(bb, cx, cy, size, size, color, LEVEL_ALPHA[level])
                    end
                end
            end
        end
        local today = opts.today
        if today then
            local cx = x + (today[1] - 1) * (size + gap_x)
            local cy = y + (today[2] - 1) * (size + gap)
            if not AAPaint.strokeRoundedRect(bb, cx, cy, size, size, radius, outline, color) then
                bb:paintBorder(cx, cy, size, size, outline, color)
            end
        end
    end

    return widget
end

-- Height of a share bar `bar_h` thick with labels `text_h` tall under it.
function Charts.shareHeight(bar_h, text_h)
    return bar_h + text_h + LABEL_GAP
end

-- Width of each segment of a share bar: `total_w` split in proportion to
-- `values`, a non-zero value never narrower than MIN_SEGMENT_W. Zero values get
-- no width. Returns nil when every value is zero.
local function segmentWidths(values, total_w)
    local sum, count = 0, 0
    for _, v in ipairs(values) do
        sum = sum + v
        if v > 0 then count = count + 1 end
    end
    if sum <= 0 then return nil end
    local usable = total_w - (count - 1) * SEGMENT_GAP
    local widths, used, last = {}, 0, nil
    for i, v in ipairs(values) do
        widths[i] = v > 0 and math.max(MIN_SEGMENT_W, math.floor(v / sum * usable)) or 0
        used = used + widths[i]
        if v > 0 then last = i end
    end
    -- The last segment takes what rounding left over.
    widths[last] = math.max(MIN_SEGMENT_W, widths[last] + usable - used)
    return widths
end

-- Share bar: one horizontal bar split into a segment per entry of `opts.values`,
-- each as wide as its share of the total. The segment at `opts.highlight` gets
-- full ink and the others a lighter one. `opts.labels` (one string per segment)
-- go under the segments wide enough to hold them.
-- opts: values, w (px), avail_h (px; the widget never exceeds it), bar_h (px, the
--       thickness wanted), color, highlight (optional index) and, for text:
--       labels, label_face, label_color.
-- Returns nil when every value is zero or avail_h cannot hold a legible bar.
function Charts.share(opts)
    local widths = segmentWidths(opts.values, opts.w)
    if not widths then return nil end
    local labels, label_h = nil, 0
    if opts.labels then
        local texts, _widest, tallest = buildTexts(opts.labels, opts.label_face, opts.label_color)
        labels, label_h = texts, tallest + LABEL_GAP
    end
    if opts.avail_h - label_h < MIN_BAR_H then
        freeLabels(labels)
        labels, label_h = nil, 0
    end
    local bar_h = math.min(opts.bar_h, opts.avail_h - label_h)
    if bar_h < MIN_BAR_H then
        freeLabels(labels)
        return nil
    end

    local color = opts.color
    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = opts.w, h = bar_h + label_h }

    function widget:getSize()
        return self.dimen
    end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        local sx = x
        for i, w in ipairs(widths) do
            if w > 0 then
                local alpha = (not opts.highlight or i == opts.highlight) and FULL_ALPHA or BAR_DIM_ALPHA
                paintBar(bb, sx, y, w, bar_h, color, alpha)
                local label = labels and labels[i]
                if label and label:getSize().w <= w + SEGMENT_GAP then
                    label:paintTo(bb, sx + math.floor((w - label:getSize().w) / 2), y + bar_h + LABEL_GAP)
                end
                sx = sx + w + SEGMENT_GAP
            end
        end
    end

    function widget:free()
        freeLabels(labels)
    end

    return widget
end

local PROGRESS_MARK_W = SUIStyle.PROGRESS_MARK_W
local PROGRESS_MARK_OVER = SUIStyle.PROGRESS_MARK_OVER
Charts.PROGRESS_MARK_W = PROGRESS_MARK_W
Charts.PROGRESS_MARK_OVER = PROGRESS_MARK_OVER

-- Widths of a progress bar of width `w`: the filled part (done of total, capped
-- at the full width) and the x of the pace mark (nil without `mark`).
function Charts.progressSpans(done, total, mark, w)
    if total <= 0 then return 0, nil end
    local fill_w = math.floor(math.min(1, done / total) * w)
    local mark_x
    if mark then
        mark_x = math.floor(math.min(1, mark / total) * w)
        mark_x = math.max(0, math.min(mark_x, w - PROGRESS_MARK_W))
    end
    return fill_w, mark_x
end

-- Progress bar: a dim track, the part done in full ink and, with `opts.mark`, a
-- vertical tick at the amount expected by now.
-- opts: done, total, mark (optional), w (px), avail_h (px; the widget never
--       exceeds it), bar_h (px, the thickness wanted), color.
-- Returns nil when total is not positive or avail_h cannot hold a legible bar.
function Charts.progress(opts)
    if opts.total <= 0 then return nil end
    local pad = opts.mark and PROGRESS_MARK_OVER or 0
    local bar_h = math.min(opts.bar_h, opts.avail_h - 2 * pad)
    if bar_h < MIN_BAR_H then return nil end

    local color, w = opts.color, opts.w
    local fill_w, mark_x = Charts.progressSpans(opts.done, opts.total, opts.mark, w)
    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = w, h = bar_h + 2 * pad }

    function widget:getSize()
        return self.dimen
    end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        paintBar(bb, x, y + pad, w, bar_h, color, BAR_DIM_ALPHA)
        if fill_w > 0 then paintBar(bb, x, y + pad, fill_w, bar_h, color, FULL_ALPHA) end
        if mark_x then
            AAPaint.fillRect(bb, x + mark_x, y, PROGRESS_MARK_W, bar_h + 2 * pad, color, FULL_ALPHA)
        end
    end

    return widget
end

-- The books of a shelf `w` x `h` standing for a library of `total` books: an
-- array of { kind, x, w, h } with kind "done", "reading" or "left", left to right.
-- The done ones take their share of the shelf and one leaning book stands for
-- those being read; a status with books always keeps a place, and a library
-- smaller than the shelf shows each of its books. `line` is the outline (px).
function Charts.shelfBooks(done, reading, total, w, h, line)
    local unit = math.max(line * 5, h * SPINE_RATIO)
    local gap  = math.max(1, math.floor(unit * SPINE_GAP))
    local lean = reading > 0 and 1 or 0
    local lean_w = math.floor(h * LEAN_RUN) + math.floor(unit * LEAN_W)
    local room = w - lean * (lean_w + 2 * gap)

    -- Upright books that fit beside the leaning one.
    local widths, used = {}, 0
    while #widths + lean < total do
        local bw = math.floor(unit * SPINE_W[#widths % #SPINE_W + 1])
        if used + bw > room then break end
        widths[#widths + 1] = bw
        used = used + bw + gap
    end
    local count = #widths + lean
    -- A full shelf reaches its end: the spines share the space left over.
    if count < total and #widths > 0 then
        local extra = math.floor((room - used + gap) / #widths)
        for i = 1, #widths do widths[i] = widths[i] + math.max(0, extra) end
    end
    local left  = total - done - reading
    local solid = done > 0 and math.max(1, math.floor(done / total * count + 0.5)) or 0
    solid = math.max(0, math.min(solid, count - lean - (left > 0 and 1 or 0)))

    local books, x, upright = {}, 0, 0
    for i = 1, count do
        if lean == 1 and i == solid + 1 then
            x = x + gap
            books[i] = { kind = "reading", x = x, w = lean_w, h = math.floor(h * LEAN_H) }
            x = x + lean_w + gap
        else
            upright = upright + 1
            books[i] = { kind = i <= solid and "done" or "left", x = x, w = widths[upright],
                         h = math.floor(h * SPINE_H[(upright - 1) % #SPINE_H + 1]) }
            x = x + widths[upright] + gap
        end
    end
    return books
end

-- Corner radius of books whose thinnest one is `thick` px: wide enough to show
-- inside an outline of `line` px, never enough to round a whole end.
local function bookRadius(thick, line)
    return math.min(math.max(line + 1, math.floor(thick * BOOK_ROUND)), math.floor(thick / 3))
end

-- A spine of a finished book: solid, with its head rounded and two bands left in
-- the background.
local function paintSpine(bb, x, y, w, h, radius, line, color)
    local top = y
    for i, at in ipairs(SPINE_BANDS) do
        local band = y + math.floor(h * at)
        AAPaint.fillRoundedSide(bb, x, top, w, band - top, i == 1 and radius or 0, "top", color)
        AAPaint.fillRect(bb, x, band, line, line, color, FULL_ALPHA)
        AAPaint.fillRect(bb, x + w - line, band, line, line, color, FULL_ALPHA)
        top = band + line
    end
    AAPaint.fillRect(bb, x, top, w, y + h - top, color, FULL_ALPHA)
end

-- The book being read, in the w x h box at (x, y): it leans to the right, outlined
-- in `color` and filled with `fill`. Both layers grow the same outline, the one
-- through the centres of the corners, so their corners are concentric.
local function paintLeaning(bb, x, y, w, h, thick, radius, line, color, fill)
    local left, top, right, bottom = x + radius, y + radius, x + w - radius, y + h - radius
    thick = thick - 2 * radius
    local drop = thick * LEAN_RUN / LEAN_H
    local pts = { right - thick, top, right, top + drop, left + thick, bottom, left, bottom - drop }
    AAPaint.fillPolygon(bb, pts, radius, color, x, y, x + w - 1, y + h - 1)
    AAPaint.fillPolygon(bb, pts, radius - line, fill, x, y, x + w - 1, y + h - 1)
end

-- Shelf of books (see Charts.shelfBooks): solid spines for the finished books,
-- a leaning one for those being read and outlines for the rest.
-- opts: done, reading, total, w (px), avail_h (px; the height of the widget), color.
-- Returns nil without books or when avail_h cannot hold a legible shelf.
function Charts.shelf(opts)
    if opts.total <= 0 or opts.avail_h < MIN_SHELF_H then return nil end
    local color, w, h = opts.color, opts.w, opts.avail_h
    local line  = math.max(1, Screen:scaleBySize(1))
    local books = Charts.shelfBooks(opts.done, opts.reading, opts.total, w, h - line, line)
    local lean_color = Charts.fade(color)
    local lean_run = math.floor(h * LEAN_RUN)
    local thinnest = w
    for _, book in ipairs(books) do
        thinnest = math.min(thinnest, book.kind == "reading" and book.w - lean_run or book.w)
    end
    local radius = bookRadius(thinnest, line)
    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = w, h = h }

    function widget:getSize()
        return self.dimen
    end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        local board = y + h - line
        for _, book in ipairs(books) do
            local bx, by = x + book.x, board - book.h
            if book.kind == "done" then
                paintSpine(bb, bx, by, book.w, book.h, radius, line, color)
            elseif book.kind == "left" then
                AAPaint.strokeRoundedSide(bb, bx, by, book.w, book.h, radius, line, "top", color)
            else
                paintLeaning(bb, bx, by, book.w, book.h, book.w - lean_run, radius, line, color, lean_color)
            end
        end
        AAPaint.fillRect(bb, x, board, w, line, color, FULL_ALPHA)
    end

    return widget
end

-- Books drawn in the piles standing for `done` and `left` books: the exact counts
-- when both fit, else the larger one fills its pile and the other is in
-- proportion, with a book at least when it has any.
function Charts.pileBooks(done, left)
    local most = math.max(done, left)
    if most <= PILE_BOOKS then return done, left end
    local function books(n)
        return n > 0 and math.max(1, math.floor(n / most * PILE_BOOKS + 0.5)) or 0
    end
    return books(done), books(left)
end

-- A book lying on a pile, solid or outlined: its rounded spine on the left and, on
-- the right, the covers reaching `line` px past the pages.
local function paintLyingBook(bb, x, y, w, h, radius, line, color, solid)
    if solid then
        AAPaint.fillRoundedSide(bb, x, y, w - line, h, radius, "left", color)
        AAPaint.fillRect(bb, x + w - line, y, line, line, color, FULL_ALPHA)
        AAPaint.fillRect(bb, x + w - line, y + h - line, line, line, color, FULL_ALPHA)
    else
        AAPaint.strokeRoundedSide(bb, x, y, w, h, radius, line, "left", color)
        AAPaint.fillRect(bb, x + w - 2 * line, y + line, line, h - 2 * line, color, FULL_ALPHA)
    end
end

-- Two piles of books on a table: solid books for `done`, outlined for `left`.
-- opts: done, left, w (px), avail_h (px; the height of the widget), color.
-- The widget tells where the second pile starts in `second_x`. Returns nil
-- without books or when avail_h cannot hold legible piles.
function Charts.piles(opts)
    local line = math.max(1, Screen:scaleBySize(1))
    local color, w, h = opts.color, opts.w, opts.avail_h
    local book_h = math.floor((h - line) / PILE_BOOKS)
    if opts.done + opts.left <= 0 or book_h < 2 * line + 2 then return nil end
    local done, left = Charts.pileBooks(opts.done, opts.left)
    local pile_w = math.floor(math.min(w * PILE_W, h * PILE_RATIO))
    local radius = bookRadius(book_h - 1, line)
    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = w, h = h }
    widget.second_x = math.min(w - pile_w, math.floor(pile_w * PILE_SPREAD))

    function widget:getSize()
        return self.dimen
    end

    local function paintPile(bb, x, table_y, count, solid)
        for i = 1, count do
            local from = math.floor(PILE_LEFT[i] * pile_w)
            local bw = pile_w - from - math.floor(PILE_RIGHT[i] * pile_w)
            local by = table_y - i * book_h
            paintLyingBook(bb, x + from, by + 1, bw, book_h - 1, radius, line, color, solid)
        end
    end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        local table_y = y + h - line
        paintPile(bb, x, table_y, done, true)
        paintPile(bb, x + self.second_x, table_y, left, false)
        AAPaint.fillRect(bb, x, table_y, self.second_x + pile_w, line, color, FULL_ALPHA)
    end

    return widget
end

-- Height of the read pages of a closed book, out of `pages_h`. Between none and
-- all of them, at least `least` px show on both sides of the bookmark.
function Charts.readHeight(done, total, pages_h, least)
    if done <= 0 then return 0 end
    if done >= total then return pages_h end
    return math.max(least, math.min(pages_h - least, math.floor(done / total * pages_h + 0.5)))
end

-- A closed book lying down, seen from its edge, with a rounded spine on the left.
-- The read pages are shaded from the bottom up; the bookmark comes out on top of
-- them, at done / total of the pages, and hangs over them past the book.
-- opts: done, total, w (px), avail_h (px; the height of the widget), color.
-- Returns nil when total is not positive or avail_h cannot hold a legible book.
function Charts.ribbonBook(opts)
    if opts.total <= 0 or opts.avail_h < MIN_SHELF_H then return nil end
    local color, w, h = opts.color, opts.w, opts.avail_h
    local line    = math.max(1, Screen:scaleBySize(1))
    local book_h  = h - math.floor(h * MARK_HANG)
    local cover   = math.floor(math.min(line * COVER_T, book_h / 8))
    local spine   = SPINE_T * cover
    local radius  = math.min(spine, math.floor(book_h * SPINE_ROUND))
    local pages_h = book_h - 2 * cover
    local pages_w = w - 2 * cover        -- the covers reach past the pages
    local step    = math.max(2, pages_h / math.max(2, math.floor(pages_h / (line * PAGE_LINE_STEP))))
    local line_t  = math.max(1, line - 1)

    local mark_w  = math.max(4 * line, math.floor(h * MARK_W))
    local mark_x  = w - mark_w - math.floor(math.min(mark_w * MARK_SIDE, (w - spine - mark_w) / 2))
    local read_h  = Charts.readHeight(opts.done, opts.total, pages_h, line)
    local mark_y  = cover + pages_h - read_h
    local before, after = mark_x - line, mark_x + mark_w + line   -- background kept on both sides of it
    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = w, h = h }

    function widget:getSize()
        return self.dimen
    end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        local pages_x, pages_end = x + spine, x + pages_w - line_t

        -- Pages: shaded under the bookmark, with a gap around it.
        if read_h > 0 then
            AAPaint.fillRect(bb, pages_x, y + mark_y, before - spine, read_h, color, READ_ALPHA)
            AAPaint.fillRect(bb, x + after, y + mark_y, pages_end - x - after, read_h, color, READ_ALPHA)
        end
        for i = 1, math.floor(pages_h / step + 0.5) - 1 do
            local line_y = cover + math.floor(i * step)
            if line_y + line_t <= mark_y then
                AAPaint.fillRect(bb, pages_x, y + line_y, pages_end - pages_x, line_t, color, PAGE_ALPHA)
            else
                AAPaint.fillRect(bb, pages_x, y + line_y, before - spine, line_t, color, PAGE_ALPHA)
                AAPaint.fillRect(bb, x + after, y + line_y, pages_end - x - after, line_t, color, PAGE_ALPHA)
            end
        end
        AAPaint.fillRect(bb, pages_end, y + cover, line_t, pages_h, color, PAGE_ALPHA)

        -- The covers and the spine are one outline, thickened on the left; the
        -- covers end rounded on the right and the bookmark crosses the lower one.
        AAPaint.strokeRoundedSide(bb, x, y, before, book_h, radius, cover, "left", color)
        AAPaint.fillRect(bb, x + cover, y + cover, spine - cover, pages_h, color, FULL_ALPHA)
        AAPaint.fillRoundedSide(bb, x + before, y, w - before, cover, cover / 2, "right", color)
        AAPaint.fillRoundedSide(bb, x + after, y + book_h - cover, w - after, cover, cover / 2, "right", color)

        -- Bookmark: its corners are rounded by growing a smaller outline.
        local round = mark_w * MARK_ROUND
        local left, right, top, bottom = x + mark_x, x + mark_x + mark_w, y + mark_y, y + h
        AAPaint.fillPolygon(bb, {
            left + round, top + round, right - round, top + round, right - round, bottom - round,
            (left + right) / 2, bottom - round - mark_w * MARK_NOTCH, left + round, bottom - round,
        }, round, color, left, top, right, bottom)
    end

    return widget
end

-- Odometer: a row of drums, each holding one digit of `opts.digits`. The drums
-- are filled with `opts.color` and their digits drawn in `opts.digit_color`; the
-- last one is only outlined, and with `opts.rolling` it is caught between its
-- digit and the next one. Drums are as wide as `opts.w` allows, up to
-- `opts.max_w`, and keep their proportions within `opts.avail_h`.
-- Part of the rectangle (x, y, w, h) inside a buf_w x buf_h buffer, as
-- x, y, w, h; nil when nothing of it is inside.
function Charts.clipRect(buf_w, buf_h, x, y, w, h)
    local x0, y0 = math.max(x, 0), math.max(y, 0)
    local x1, y1 = math.min(x + w, buf_w), math.min(y + h, buf_h)
    if x1 <= x0 or y1 <= y0 then return nil end
    return x0, y0, x1 - x0, y1 - y0
end

-- opts: digits (string), rolling (optional), w, avail_h, max_w (px), color,
--       digit_color (the colour that reads on `color`).
-- Returns nil when `opts.w` or `opts.avail_h` cannot hold legible drums.
function Charts.odometer(opts)
    local digits, count = opts.digits, #opts.digits
    local drum_w = math.min(opts.max_w, math.floor(opts.w / (count + (count - 1) * DRUM_GAP_RATIO)))
    local drum_h = math.min(opts.avail_h, math.floor(drum_w * DRUM_RATIO))
    drum_w = math.min(drum_w, math.floor(drum_h / DRUM_RATIO))
    if drum_w < MIN_DRUM_W then return nil end
    local gap = math.max(1, math.floor(drum_w * DRUM_GAP_RATIO))
    local border = math.max(1, math.floor(drum_w / 12))
    local face = SUIStyle.pxFace(SUIStyle.FACE_BOLD, drum_h * DRUM_DIGIT_PCT)
    local pitch = math.floor(drum_h * DRUM_PITCH_PCT)
    local roll = opts.rolling and math.floor(pitch * DRUM_ROLL_PCT) or 0

    local color, digit_color = opts.color, opts.digit_color
    local radius = math.floor(drum_w * DRUM_RADIUS_PCT)
    local widget = WidgetContainer:new{}
    widget.dimen = Geom:new{ w = count * drum_w + (count - 1) * gap, h = drum_h }
    -- Digit text widgets, built when first drawn: light ones for the filled
    -- drums, outline ones for the last drum.
    local filled_texts, outline_texts = {}, {}

    function widget:getSize()
        return self.dimen
    end

    local function digitText(cache, digit, ink)
        local text = cache[digit]
        if not text then
            text = UI.makeColoredText{ text = tostring(digit), face = face, fgcolor = ink, padding = 0 }
            cache[digit] = text
        end
        return text
    end

    -- Paints `digit` centred in a drum inside of inner_w x inner_h whose
    -- top-left sits at (ox, oy) in `view`, `shift` px below centre.
    local function paintDigit(view, text, shift, ox, oy, inner_w, inner_h)
        local size = text:getSize()
        text:paintTo(view, ox + math.floor((inner_w - size.w) / 2),
            oy + math.floor((inner_h - size.h) / 2) + shift)
    end

    function widget:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        for i = 1, count do
            local dx = x + (i - 1) * (drum_w + gap)
            local last = i == count
            if last then
                if not AAPaint.strokeRoundedRect(bb, dx, y, drum_w, drum_h, radius, border, color) then
                    bb:paintBorder(dx, y, drum_w, drum_h, border, color)
                end
            elseif not AAPaint.fillRoundedRect(bb, dx, y, drum_w, drum_h, radius, color, FULL_ALPHA) then
                AAPaint.fillRect(bb, dx, y, drum_w, drum_h, color, FULL_ALPHA)
            end
            -- The digit is clipped to the drum by painting it into a view of
            -- its inside, cut to the buffer: a view never exceeds its parent.
            local ix, iy = dx + border, y + border
            local inner_w, inner_h = drum_w - 2 * border, drum_h - 2 * border
            local vx, vy, vw, vh = Charts.clipRect(bb:getWidth(), bb:getHeight(), ix, iy, inner_w, inner_h)
            if vx then
                local view = bb:viewport(vx, vy, vw, vh)
                local ox, oy = ix - vx, iy - vy
                local digit = tonumber(digits:sub(i, i))
                if last then
                    paintDigit(view, digitText(outline_texts, digit, color), -roll, ox, oy, inner_w, inner_h)
                    if roll > 0 then
                        paintDigit(view, digitText(outline_texts, (digit + 1) % 10, color), pitch - roll,
                            ox, oy, inner_w, inner_h)
                    end
                else
                    paintDigit(view, digitText(filled_texts, digit, digit_color), 0, ox, oy, inner_w, inner_h)
                end
            end
        end
    end

    function widget:free()
        for _, cache in ipairs{ filled_texts, outline_texts } do
            for _, text in pairs(cache) do text:free() end
        end
        filled_texts, outline_texts = {}, {}
    end

    return widget
end

return Charts
