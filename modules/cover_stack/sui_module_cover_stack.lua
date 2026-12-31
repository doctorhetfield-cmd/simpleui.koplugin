-- sui_module_cover_stack.lua — Simple UI
-- Cover Stack module: a row of 1–3 stacks of three book covers, each bound to
-- its own source (see sui_cover_stack_sources.lua), with a title and a
-- subtitle under it. Instanciable; the base id is the bare instance.
--
-- Settings, per instance (pfx .. inst_id .. suffix):
--   _slots             1 | 2 | 3 stacks in the row (default 2)
--   _slot1.._slot3     slot tables { src, coll?, sort?, show_finished? }

local Device           = require("device")
local Geom             = require("ui/geometry")
local GestureRange     = require("ui/gesturerange")
local HorizontalGroup  = require("ui/widget/horizontalgroup")
local HorizontalSpan   = require("ui/widget/horizontalspan")
local InputContainer   = require("ui/widget/container/inputcontainer")
local OverlapGroup     = require("infra/sui_overlap_group")
local VerticalGroup    = require("ui/widget/verticalgroup")
local VerticalSpan     = require("ui/widget/verticalspan")
local CoverPlaceholder = require("engines/sui_cover_placeholder")
local CoverStack       = require("engines/sui_cover_stack")
local Focus            = require("engines/sui_focus")
local StackSources     = require("modules/cover_stack/sui_cover_stack_sources")
local Config           = require("infra/sui_config")
local UI               = require("infra/sui_core")
local SUISettings      = require("infra/sui_store")
local SUIStyle         = require("features/sui_style")
local Chrome           = require("features/sui_module_chrome")
local _                = require("infra/sui_i18n").translate
local Screen           = Device.screen

local math_floor = math.floor
local math_max   = math.max

local BASE_ID     = "cover_stack"
local TEXT_ELEMS  = { "title", "subtitle" }
local SLOT_COUNTS = { 1, 2, 3 }
local DEFAULT_SLOTS = 2
local MAX_SLOTS   = 3
local SLOTS_KEY   = "_slots"
local SLOT_KEY    = "_slot"     -- .. slot index
local GAP         = 20          -- space between the stacks of a row
local TEXT_GAP    = 8           -- space between a stack and its title
local MAX_H_FRAC  = 0.35        -- stack height cap, as a fraction of the screen height
local MAX_SCALE_PCT = 100       -- the module's own scale stops here

local DEFAULT_SOURCES = { { src = "all" }, { src = "random_coll" }, { src = "recent" } }

-- ---------------------------------------------------------------------------
-- Settings
-- ---------------------------------------------------------------------------

local function countKey(id, pfx) return pfx .. id .. SLOTS_KEY end
local function slotKey(id, pfx, i) return pfx .. id .. SLOT_KEY .. i end

local function readCount(id, pfx)
    return Config.readChoice(countKey(id, pfx), SLOT_COUNTS, DEFAULT_SLOTS)
end

-- Stored slot table, or the slot's default. Never mutate the result: it may
-- be the table held by the settings store.
local function readSlot(id, pfx, i)
    local slot = SUISettings:readSetting(slotKey(id, pfx, i))
    if type(slot) == "table" and slot.src then return slot end
    return DEFAULT_SOURCES[i]
end

-- Module scale: its own stops at MAX_SCALE_PCT, past which the covers no
-- longer grow; a linked scale follows the global one as is.
local function readScale(id, pfx)
    local scale = Config.getModuleScale(id, pfx)
    if Config.isScaleLinked() then return scale end
    return math.min(MAX_SCALE_PCT / 100, scale)
end

-- Settings snapshot the screen engine keeps in ctx.cfg[id] between builds.
local function readCfg(id, pfx)
    local sources = {}
    for i = 1, MAX_SLOTS do sources[i] = readSlot(id, pfx, i) end
    return {
        slots   = readCount(id, pfx),
        sources = sources,
        scale   = readScale(id, pfx),
    }
end

local function cfgOf(id, ctx)
    return ctx.cfg and ctx.cfg[id] or readCfg(id, ctx.pfx or "")
end

-- ---------------------------------------------------------------------------
-- Layout
-- ---------------------------------------------------------------------------

-- Geometry and faces of a row `w` wide. Shared by build() and getHeight().
local function rowLayout(id, w, ctx, c)
    -- Stacks, gaps and the titles under them share the width of the column,
    -- so they keep the factor of the columns on a landscape spread laid out
    -- larger: the titles would be truncated.
    local scale = c.scale * (ctx.column_factor or ctx.landscape_factor or 1)
    local n     = c.slots
    local gap   = math_floor(Screen:scaleBySize(GAP) * scale)
    local col_w = math_max(1, math_floor((w - (n - 1) * gap) / n))
    -- The stack fills the column at 100% and only shrinks with the scale: it
    -- and its shadow fit the scaled column and height cap.
    local cover_scale = math.min(1, c.scale)
    local L     = CoverStack.layout(math_max(1, math_floor(col_w * cover_scale)),
                                    math_floor(Screen:getHeight() * MAX_H_FRAC * cover_scale),
                                    SUIStyle.coverShadowOffset(SUIStyle.SHADOW_MODULES))

    local styles   = Config.resolveTextStyles(ctx, id, TEXT_ELEMS)
    local title_fs = math_max(8, math_floor(SUIStyle.FS_BODY * scale * styles.title.scale))
    local sub_fs   = math_max(7, math_floor(SUIStyle.FS_CAPTION * scale * styles.subtitle.scale))
    local title_face, title_bold = SUIStyle.getTextFace(styles.title, title_fs)
    local sub_face,   sub_bold   = SUIStyle.getTextFace(styles.subtitle, sub_fs)
    local text_gap = math_floor(Screen:scaleBySize(TEXT_GAP) * scale)
    local title_h  = SUIStyle.faceHeight(title_face)
    local sub_h    = SUIStyle.faceHeight(sub_face)

    return {
        n = n, gap = gap, col_w = col_w, L = L, styles = styles,
        title_face = title_face, title_bold = title_bold, title_h = title_h,
        sub_face = sub_face, sub_bold = sub_bold, sub_h = sub_h,
        text_gap = text_gap,
        h = L.box_h + text_gap + title_h + sub_h,
    }
end

-- Random kinds resolve after the fixed ones, to avoid what those show.
local RANDOM_KINDS = { random_coll = true }

-- Stack descriptions of the row's slots. Random picks are kept per slot for
-- the session and avoid each other and the fixed slots within the row. With
-- `built` (a built row), no book metadata is read: a slot whose covers would
-- need a read keeps what was built.
local function resolveRow(id, ctx, c, built)
    local used, descs = {}, {}
    local base_key = (ctx.pfx or "") .. id .. "_"
    local function resolveSlot(i)
        local desc = StackSources.resolve(c.sources[i], ctx, used, base_key .. i, built ~= nil)
        descs[i] = desc or {
            paths = built._cs_paths[i], count = built._cs_counts[i], configured = built._cs_configured[i],
            subtitle = built._cs_subtitles[i],
        }
    end
    -- Fixed slots first, then the random ones.
    for i = 1, c.slots do
        if not RANDOM_KINDS[c.sources[i].src] then resolveSlot(i) end
    end
    for i = 1, c.slots do
        if RANDOM_KINDS[c.sources[i].src] then resolveSlot(i) end
    end
    return descs
end

-- Label of a slot's kind; an unknown kind reads as not configured.
local function kindLabel(src)
    local label = StackSources.labelOf(src)
    return label ~= "" and label or _("Not configured")
end

-- One placeholder cover, the size of a front cover, for a slot with no books.
local function placeholderStack(L, label)
    return OverlapGroup:new{
        dimen = Geom:new{ w = L.col_w, h = L.box_h },
        allow_mirroring = false,
        CoverPlaceholder.build(L.w[1], L.h[1], label),
    }
end

local function textLine(text, face, bold, color, w)
    return UI.makeColoredText{ text = text, face = face, bold = bold, fgcolor = color, max_width = w }
end

-- ---------------------------------------------------------------------------
-- Module functions
-- ---------------------------------------------------------------------------

local function build(id, w, ctx)
    local c   = cfgOf(id, ctx)
    local R   = rowLayout(id, w, ctx, c)
    local ink = ctx.ink or Chrome.PLAIN_INK
    local title_color = SUIStyle.textColor(R.styles.title, ctx.palette, ink.blk)
    local sub_color   = SUIStyle.textColor(R.styles.subtitle, ctx.palette, ink.sub)
    local hold_on = SUISettings:nilOrTrue("simpleui_hs_settings_on_hold")

    local descs = resolveRow(id, ctx, c)
    local row = HorizontalGroup:new{ align = "top" }
    local stacks, paths, counts, subtitles, configured, srcs = {}, {}, {}, {}, {}, {}
    for i, desc in ipairs(descs) do
        if i > 1 then row[#row + 1] = HorizontalSpan:new{ width = R.gap } end

        local stack
        if #desc.paths > 0 then
            stack = CoverStack.build(desc.paths, R.L)
            stacks[#stacks + 1] = stack
        else
            stack = placeholderStack(R.L, kindLabel(c.sources[i].src))
        end

        local title, subtitle = desc.title, desc.subtitle
        if not desc.configured and not hold_on then
            if desc.missing then subtitle = _("Not configured") else title = _("Not configured") end
        end
        local col = VerticalGroup:new{
            align = "left",
            stack,
            VerticalSpan:new{ width = R.text_gap },
            textLine(title, R.title_face, R.title_bold, title_color, R.col_w),
            subtitle and subtitle ~= "" and textLine(subtitle, R.sub_face, R.sub_bold, sub_color, R.col_w)
                or VerticalSpan:new{ width = R.sub_h },
        }

        local cell = InputContainer:new{ dimen = Geom:new{ w = R.col_w, h = R.h }, col }
        if desc.configured and desc.open then
            local open = desc.open
            cell.ges_events = {
                TapStack = { GestureRange:new{ ges = "tap", range = function() return cell.dimen end } },
            }
            function cell:onTapStack() open(); return true end
            -- The column (text included) is taller than the cell: ring and refresh cover all of it.
            local function full(d) return Geom:new{ x = d.x, y = d.y, w = d.w, h = math.max(d.h, col:getSize().h) } end
            function cell:focusRegion() return full(self.dimen) end
            Focus.stop(cell, { id = id .. ":slot" .. i, on_select = function() open() end, ring_box = full })
        end
        row[#row + 1] = cell
        paths[i], counts[i], configured[i], srcs[i] = desc.paths, desc.count, desc.configured, c.sources[i].src
        subtitles[i] = desc.subtitle
    end
    row._cs_stacks     = stacks
    row._cs_paths      = paths
    row._cs_counts     = counts
    row._cs_subtitles  = subtitles
    row._cs_configured = configured
    row._cs_srcs       = srcs
    return row
end

local function getHeight(id, ctx)
    ctx = ctx or {}
    local w = (ctx.col_w or UI.getInnerW()) - UI.PAD * 2
    return rowLayout(id, w, ctx, cfgOf(id, ctx)).h
end

-- Patches in the covers that arrived since build().
local function updateCovers(widget)
    local all_done, changed = true, false
    for _i, stack in ipairs(widget and widget._cs_stacks or {}) do
        local done, ch = CoverStack.updateCovers(stack)
        all_done = all_done and done
        changed  = changed or ch
    end
    return all_done, changed
end

local function samePaths(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do
        if a[i] ~= b[i] then return false end
    end
    return true
end

-- Rebuilds the page when a slot now shows other books (e.g. a closed book
-- moved Recent), another count or subtitle (e.g. how long ago Recent's front
-- book was read), or changed between configured and not.
local function onResume(id, content, ctx)
    if not (content and content._cs_paths) then return false end
    local c = cfgOf(id, ctx)
    if c.slots ~= #content._cs_paths then return "rebuild" end
    for i = 1, c.slots do
        if c.sources[i].src ~= content._cs_srcs[i] then return "rebuild" end
    end
    local descs = resolveRow(id, ctx, c, content)
    for i, desc in ipairs(descs) do
        if desc.configured ~= content._cs_configured[i]
           or desc.count ~= content._cs_counts[i]
           or desc.subtitle ~= content._cs_subtitles[i]
           or not samePaths(desc.paths, content._cs_paths[i]) then
            return "rebuild"
        end
    end
    return false
end

-- Short name of what a slot shows, without resolving it.
local function slotName(slot)
    if slot.src == "coll" and slot.coll then return slot.coll end
    return kindLabel(slot.src)
end

-- ---------------------------------------------------------------------------
-- Instanciable base (see modules/sui_moduleregistry.lua)
-- ---------------------------------------------------------------------------

local M = {}

M.id            = BASE_ID
M.name          = _("Cover Stack")
M.category      = "books"
M.instanciable  = true
M.bare_instance = true
M.instances_key = "simpleui_cover_stack_instances"
M.text_elems    = TEXT_ELEMS

M.setting_suffixes = { SLOTS_KEY }
for i = 1, MAX_SLOTS do M.setting_suffixes[#M.setting_suffixes + 1] = SLOT_KEY .. i end

-- Settings access for the menu.
M.settings = {
    MAX_SLOTS   = MAX_SLOTS,
    SLOT_COUNTS = SLOT_COUNTS,
    MAX_SCALE_PCT = MAX_SCALE_PCT,
    countKey    = countKey,
    slotKey     = slotKey,
    readCount   = readCount,
    readSlot    = readSlot,
    TEXT_ELEMS  = TEXT_ELEMS,
}

-- Descriptor of stack row `inst_id`.
function M.makeInstance(inst_id)
    -- The title is bold until the user picks another variant.
    Config.declareTextVariants(inst_id, { title = "bold" })
    local D = {
        id          = inst_id,
        name        = M.name,
        category    = M.category,
        enabled_key = inst_id .. "_enabled",
        default_on  = false,
        has_covers  = true,   -- activates e-ink dithering and cover poll
        is_book_mod = true,
        needs       = { recent = 15 },
        text_elems  = TEXT_ELEMS,
    }
    function D.build(w, ctx) return build(inst_id, w, ctx) end
    function D.getHeight(ctx) return getHeight(inst_id, ctx) end
    function D.updateCovers(widget) return updateCovers(widget) end
    function D.onResume(content, ctx) return onResume(inst_id, content, ctx) end
    function D.readCfg(pfx) return readCfg(inst_id, pfx) end
    function D.getMenuItems(ctx_menu)
        return require("modules/cover_stack/sui_cover_stack_menu").build(inst_id, ctx_menu, M.settings)
    end
    return D
end

-- Layout-editor summary: what the shown slots hold.
function M.getSummary(inst_id, pfx)
    local names = {}
    for i = 1, readCount(inst_id, pfx) do names[i] = slotName(readSlot(inst_id, pfx, i)) end
    return table.concat(names, " · ")
end

return M
