-- sui_caption_strip_patches.lua — Simple UI
-- Captions of the library grid: a strip below each cover with the title and
-- author of a book, or the name of a folder. The strip is part of the cell:
-- the cover is laid out in the height left above it.

local BD         = require("ui/bidi")
local Blitbuffer = require("ffi/blitbuffer")
local Font       = require("ui/font")
local Geom       = require("ui/geometry")
local Screen     = require("device").screen
local TextWidget = require("ui/widget/textwidget")
local util       = require("util")

local Backdrop     = require("infra/sui_backdrop")
local HookState    = require("infra/sui_hook_state")
local Text         = require("infra/sui_text")
local UI           = require("infra/sui_core")
local SUIStyle     = require("features/sui_style")
local SUIWallpaper = require("features/sui_wallpaper")
local ItemClasses  = require("features/library/sui_cover_item_classes")
local Plan         = require("features/library/sui_folder_cover_plan")
local Settings     = require("features/library/sui_foldercovers_settings")

local STATE = "_simpleui_fc_strip"

local PAD = Screen:scaleBySize(3)
local GAP = Screen:scaleBySize(2)
-- Rounded backdrop behind the strip, inset from the cell's sides.
local BACKDROP_MARGIN_X = Screen:scaleBySize(2)
local BACKDROP_RADIUS   = Screen:scaleBySize(6)

local M = {}

local BookInfoManager  -- set by install
local strip            -- what measure() returned, set by install

local function textLine(text, size, bold, max_w)
    return TextWidget:new{
        text                   = text,
        face                   = Font:getFace(SUIStyle.FACE_REGULAR, size),
        bold                   = bold,
        padding                = 0,
        fgcolor                = Blitbuffer.COLOR_BLACK,
        max_width              = max_w,
        truncate_with_ellipsis = max_w and true or nil,
    }
end

local function lineHeight(size, bold)
    local tw = textLine("Ag", size, bold)
    local h = tw:getSize().h
    tw:free()
    return h
end

-- What the strip shows and its height: { h, title, author, title_h }, `h` 0
-- with the captions off; `title_h` is the height of the title line.
function M.measure()
    local title  = Settings.getCaptionsShow()
    local author = title and Settings.getCaptionsContent() == "title_author"
    local h, title_h = 0, 0
    if title then
        title_h = lineHeight(SUIStyle.FS_DETAIL, true)
        h = PAD + title_h + PAD
        if author then h = h + GAP + lineHeight(SUIStyle.FS_CAPTION, false) end
    end
    return { h = h, title = title, author = author, title_h = title_h }
end

-- The widget drawn as the cell's cover: the cover frame of a book, the cover
-- group (cover plus pile) of a folder with a generated cover, or the whole
-- frame of a plain folder tile.
local function coverWidget(item)
    local root = item[1] and item[1][1]
    if not root then return nil end
    if item.is_directory and not item._foldercover_processed then return root end
    return root[1]
end

-- Returns the cover's width and the y offset, from the cell top, of the first
-- row below the cover and its shadow. The cover is centred vertically in
-- `cover_area_h` minus the shadow's room, the part of the cell above the
-- strip. Falls back to the whole cell area when the cover widget cannot be
-- located.
local function coverMetrics(item, cover_area_h)
    local cover = coverWidget(item)
    if not cover then return item.width, cover_area_h end
    local inset  = ItemClasses.shadowInset(item)
    local area_h = cover_area_h - inset
    local size   = cover:getSize()
    local h      = math.min(size.h, area_h)
    return math.min(size.w, item.width), math.floor((area_h - h) / 2) + h + inset
end

local function newStrip(item, bb_type)
    local strip_bb = Blitbuffer.new(item.width, strip.h, bb_type)
    strip_bb:fill(Blitbuffer.COLOR_WHITE)
    return strip_bb
end

-- Paints `tw` centred in the strip at `y`, then frees it.
local function paintCentered(strip_bb, tw, y)
    tw:paintTo(strip_bb, math.floor((strip_bb:getWidth() - tw:getSize().w) / 2), y)
    tw:free()
end

-- Strip of a folder: its name, centred. Nil without a name.
local function folderStrip(item, bb_type, max_w)
    local name = Plan.folderName(item)
    if name == "" then return nil end
    local strip_bb = newStrip(item, bb_type)
    local tw = textLine(BD.auto(name), SUIStyle.FS_DETAIL, true, max_w)
    paintCentered(strip_bb, tw, math.floor((strip.h - tw:getSize().h) / 2))
    return strip_bb
end

-- Title and authors the user set for the book at `filepath`, nil where unset.
local function customCaption(filepath)
    local DocSettings = require("docsettings")
    local file = DocSettings.findCustomMetadataFile(DocSettings, filepath)
    if not (file and require("libs/libkoreader-lfs").attributes(file, "mode") == "file") then return nil end
    local settings = DocSettings.openSettingsFile(file)
    local props = settings and settings:readSetting("custom_props")
    if props then return props.title, props.authors end
end

-- Texts of a book's strip as { title, authors }, false when it has none. A
-- book without a title takes its file name without the extension, as the
-- native grid does. Only the first author is shown.
local function bookCaption(item)
    if not item.bookinfo_found then return false end
    local info = BookInfoManager:getBookInfo(item.filepath, false)
    local title, authors
    if info and not info.ignore_meta then title, authors = info.title, info.authors end
    local ok, custom_title, custom_authors = pcall(customCaption, item.filepath)
    if ok then
        title, authors = custom_title or title, custom_authors or authors
    end
    if not title or title == "" then
        title = item.text and util.splitFileNameSuffix(item.text) or nil
        if title == "" then title = nil end
    end
    authors = Text.firstLine(authors)
    return (title or authors) and { title = title, authors = authors } or false
end

-- Strip of a book: its title and, when set, its author. Nil without either.
local function bookStrip(item, bb_type, max_w)
    if item._simpleui_strip_data == nil then item._simpleui_strip_data = bookCaption(item) end
    local caption = item._simpleui_strip_data
    if not caption then return nil end
    local strip_bb = newStrip(item, bb_type)
    local y = PAD
    if strip.title and caption.title then
        paintCentered(strip_bb, textLine(BD.auto(caption.title), SUIStyle.FS_DETAIL, true, max_w), y)
        y = y + strip.title_h + GAP
    end
    if strip.author and caption.authors then
        paintCentered(strip_bb, textLine(BD.auto(caption.authors), SUIStyle.FS_CAPTION, false, max_w), y)
    end
    return strip_bb
end

local function blitStrip(item, bb, x, y)
    bb:blitFrom(item._simpleui_strip_bb, x, y, 0, 0, item.width, strip.h)
end

-- Paints the strip of the cell at (x, y) directly below its cover. The strip
-- is drawn once and kept on the item until clear().
local function paintStrip(item, bb, x, y)
    if not item._simpleui_strip_bb then
        local max_w
        max_w, item._simpleui_strip_top = coverMetrics(item, item.height - strip.h)
        local build = item.is_directory and folderStrip or bookStrip
        item._simpleui_strip_bb = build(item, bb:getType(), max_w)
        if not item._simpleui_strip_bb then return end
    end

    local strip_y = y + item._simpleui_strip_top
    local over_wallpaper = SUIWallpaper.isWallpaperPaintedInFM()
    local look = Settings.stripLook(over_wallpaper)
    -- Plain white without a frame, over no wallpaper, is the cached bitmap
    -- itself.
    if over_wallpaper or look.frame or look.tone ~= Backdrop.TONE.WHITE then
        Backdrop.paintSurface(bb, x + BACKDROP_MARGIN_X, strip_y,
            item.width - 2 * BACKDROP_MARGIN_X, strip.h, look, BACKDROP_RADIUS)
        UI.paintWithAlphaMask(item, bb, x, strip_y, item.width, strip.h,
            look.foreground or Blitbuffer.COLOR_BLACK, blitStrip)
    else
        blitStrip(item, bb, x, strip_y)
    end
    -- Refreshes of this item alone (a cover loaded in the background) must
    -- also reach the strip, below self[1].
    item.refresh_dimen = (item.refresh_dimen or item[1].dimen):combine(
        Geom:new{ x = x, y = strip_y, w = item.width, h = strip.h })
end

-- Frees the strip of a cell; the next paint draws it again.
function M.clear(item)
    if item._simpleui_strip_bb then item._simpleui_strip_bb:free() end
    item._simpleui_strip_bb   = nil
    item._simpleui_strip_data = nil
end

local METHODS = {}  -- functions of the grid item class, by name
local native  = {}  -- the class functions they call

function METHODS.paintTo(self, bb, x, y)
    x, y = math.floor(x), math.floor(y)
    -- The cell's own marks are placed in the part above the strip.
    ItemClasses.shrunk(self, 0, strip.h, native.paintTo, bb, x, y)
    paintStrip(self, bb, x, y)
end

-- Draws the strip `measured` (see measure) over the cells. Must come after
-- the other paintTo hooks of the class.
function M.install(MosaicMenuItem, book_info_manager, measured)
    if measured.h == 0 then return end
    local state = HookState.acquire(MosaicMenuItem, STATE)
    if not state then return end
    BookInfoManager, strip = book_info_manager, measured
    HookState.addMethods(state, MosaicMenuItem, METHODS, native)
end

function M.uninstall()
    local MosaicMenuItem = ItemClasses.mosaic()
    if MosaicMenuItem then HookState.release(MosaicMenuItem, STATE) end
end

return M
