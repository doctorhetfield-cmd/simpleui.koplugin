-- sui_tag_pills.lua — Simple UI
-- One line of tag pills: up to TagPills.MAX outlined tags, then a "+N" pill
-- for the tags left out. The caller passes the tags, font size, colour and
-- width, and optionally a fill colour for filled pills.
--
-- Public API:
--   TagPills.MAX                                  -- most tags shown on a line
--   TagPills.tagList(keywords)                    -- "a\nb" -> { "a", "b" }
--   TagPills.fit(widths, avail_w, gap, more_w)    -- shown, hidden
--   TagPills.height(size)                         -- pill height for a font size
--   TagPills.build{ tags, size, color, max_w, fill } -- the line widget, or nil

local TagPills = {}

TagPills.MAX = 3

-- Tags of a "\n"-separated keywords string, trimmed, without empty entries.
function TagPills.tagList(keywords)
    local tags = {}
    if not keywords then return tags end
    for part in keywords:gmatch("[^\n]+") do
        local tag = part:match("^%s*(.-)%s*$")
        if tag ~= "" then tags[#tags + 1] = tag end
    end
    return tags
end

-- Number of pills of `widths` (in tag order) shown in `avail_w`, at most
-- TagPills.MAX, and the number left for the "+N" pill, `more_w(n)` wide.
-- Returns 0, 0 when not even one tag fits.
function TagPills.fit(widths, avail_w, gap, more_w)
    for n = math.min(#widths, TagPills.MAX), 1, -1 do
        local hidden = #widths - n
        local used = (n - 1) * gap
        for i = 1, n do used = used + widths[i] end
        if hidden > 0 then used = used + gap + more_w(hidden) end
        if used <= avail_w then return n, hidden end
    end
    return 0, 0
end

local function _padX() return require("device").screen:scaleBySize(6) end
local function _padY() return require("device").screen:scaleBySize(2) end
local function _face(size) return require("ui/font"):getFace(require("features/sui_style").FACE_REGULAR, size) end

function TagPills.height(size)
    local probe = require("ui/widget/textwidget"):new{ text = "Ag", face = _face(size) }
    local h = probe:getSize().h
    probe:free()
    return h + 2 * _padY()
end

-- Line of pills drawn straight into the target buffer. Created on first use.
local _Line
local function _lineClass()
    if _Line then return _Line end
    _Line = require("ui/widget/widget"):extend{}
    function _Line:paintTo(bb, x, y)
        local AAPaint = require("infra/sui_aa_paint")
        self.dimen.x, self.dimen.y = x, y
        local h = self.dimen.h
        local px = x
        for _, text in ipairs(self.texts) do
            local tsize = text:getSize()
            local w = tsize.w + 2 * self.pad_x
            if self.fill then
                if not AAPaint.fillRoundedRect(bb, px, y, w, h, math.floor(h / 3), self.fill, 255) then
                    AAPaint.fillRect(bb, px, y, w, h, self.fill, 255)
                end
            else
                AAPaint.strokeRoundedRect(bb, px, y, w, h, math.floor(h / 3), self.border, self.color)
            end
            text:paintTo(bb, px + self.pad_x, y + math.floor((h - tsize.h) / 2))
            px = px + w + self.gap
        end
    end
    function _Line:free()
        for _, text in ipairs(self.texts) do text:free() end
        self.texts = {}
    end
    return _Line
end

-- `opts`: tags (list), size (font size), color, max_w (line width), fill
-- (optional: fills the pills with this colour in place of the outline). Each
-- tag is cut with an ellipsis at a share of the line.
function TagPills.build(opts)
    if #opts.tags == 0 then return nil end
    local UI     = require("infra/sui_core")
    local Geom   = require("ui/geometry")
    local Screen = require("device").screen
    local pad_x, gap = _padX(), Screen:scaleBySize(6)
    local face = _face(opts.size)
    local function text(s, max_width)
        return UI.makeColoredText{ text = s, face = face, fgcolor = opts.color, max_width = max_width }
    end
    local cap = math.max(1, math.floor(opts.max_w * 0.4) - 2 * pad_x)
    local texts, widths = {}, {}
    for i, tag in ipairs(opts.tags) do
        if i > TagPills.MAX then break end
        texts[i] = text(tag, cap)
        widths[i] = texts[i]:getSize().w + 2 * pad_x
    end
    -- Widths of the tags past MAX do not matter: they always go to "+N".
    for i = #widths + 1, #opts.tags do widths[i] = 0 end
    local more_texts = {}
    local function moreWidth(n)
        if not more_texts[n] then more_texts[n] = text("+" .. n) end
        return more_texts[n]:getSize().w + 2 * pad_x
    end
    local shown, hidden = TagPills.fit(widths, opts.max_w, gap, moreWidth)
    local line = {}
    for i, t in ipairs(texts) do
        if i <= shown then line[#line + 1] = t else t:free() end
    end
    for n, t in pairs(more_texts) do
        if shown > 0 and n == hidden then line[#line + 1] = t else t:free() end
    end
    if shown == 0 then return nil end
    local w = (#line - 1) * gap
    for _, t in ipairs(line) do w = w + t:getSize().w + 2 * pad_x end
    return _lineClass():new{
        dimen  = Geom:new{ w = w, h = TagPills.height(opts.size) },
        texts  = line, color = opts.color, fill = opts.fill, gap = gap, pad_x = pad_x,
        border = math.max(1, Screen:scaleBySize(1)),
    }
end

return TagPills
