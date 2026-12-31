-- sui_mosaic_patches.lua — Simple UI
-- Cells of the library grid: covers of folders, and the size, shadow and
-- marks of book covers. The badges are in sui_mosaic_badges.lua and the
-- captions in sui_caption_strip_patches.lua.

local BD             = require("ui/bidi")
local Blitbuffer     = require("ffi/blitbuffer")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom           = require("ui/geometry")
local ImageWidget    = require("ui/widget/imagewidget")
local Screen         = require("device").screen
local Size           = require("ui/size")
local UIManager      = require("ui/uimanager")

local HookState        = require("infra/sui_hook_state")
local CoverPlaceholder = require("engines/sui_cover_placeholder")
local CoverShadow      = require("engines/sui_cover_shadow")
local CE               = require("features/sui_cover_elements")
local SUIStyle         = require("features/sui_style")
local Badges           = require("features/library/sui_mosaic_badges")
local CaptionStrip     = require("features/library/sui_caption_strip_patches")
local CoverOverrides   = require("features/library/sui_cover_overrides")
local CoverWidgets     = require("features/library/sui_cover_widgets")
local ItemClasses      = require("features/library/sui_cover_item_classes")
local Plan             = require("features/library/sui_folder_cover_plan")
local Settings         = require("features/library/sui_foldercovers_settings")
local _                = require("infra/sui_i18n").translate

local STATE = ItemClasses.MOSAIC_STATE

local M = {}

local METHODS = {}     -- functions of the grid item class, by name
local native  = {}     -- the class functions they call
local BookInfoManager  -- set by install
local ReadCollection   -- set by install
local strip            -- CaptionStrip.measure() of this session, set by install

-- True while the native init runs, which calls update() on a cell already
-- reduced by the strip.
local in_init = false

-- Room for the cover image in the cell being updated.
local target_w, target_h

-- KOReader's mark of books in a collection: its size and widget, locals of
-- the native paintTo. `size_i` and `widget_i` are their upvalue indices.
local mark = {}

-- Largest 2:3 size within max_w x max_h.
local function fit2x3(max_w, max_h)
    local ratio = 2 / 3
    if max_w / max_h > ratio then return math.floor(max_h * ratio), max_h end
    return max_w, math.floor(max_w / ratio)
end

-- ---------------------------------------------------------------------------
-- 2:3 book covers
-- ---------------------------------------------------------------------------

-- The ImageWidget class the native update builds covers with, while replaced:
-- { index, class }.
local replaced_image

-- Makes the native update build its covers in the 2:3 format when that cover
-- mode is set.
local function replaceImageWidget(userpatch)
    local class, index = userpatch.getUpValue(native.update, "ImageWidget")
    if not class then return end
    local StretchedImage = class:extend({})
    function StretchedImage:init()
        if class.init then class.init(self) end
        if Settings.getCoverMode() ~= "2_3" or not target_w then return end
        self.scale_factor = nil
        self.stretch_limit_percentage = 50
        self.width, self.height = fit2x3(target_w, target_h)
    end
    debug.setupvalue(native.update, index, StretchedImage)
    replaced_image = { index = index, class = class }
end

local function restoreImageWidget()
    if not replaced_image then return end
    debug.setupvalue(native.update, replaced_image.index, replaced_image.class)
    replaced_image = nil
end

-- ---------------------------------------------------------------------------
-- Folder covers
-- ---------------------------------------------------------------------------

-- Display settings every folder-cover builder consumes, read in one place.
local function readDisplay()
    local name = CE.getNameOptions()
    return {
        -- The caption strip already shows the folder's name.
        show_name     = strip.h == 0 and CE.isShown("name"),
        label_opacity = name.opacity,
        label_layout  = name.layout,
        label_pos     = name.position,
        label_color   = name.color,
        label_scale   = name.scale_pct / 100,
        badge = {
            hidden   = not CE.isShown("count"),
            scale    = CE.getScale(),
            color    = CE.getColor("count"),
            position = CE.getVariant("count"),
        },
    }
end

-- True when a visible SimpleUI screen puts the folder covers off: the screen
-- paints first, and the grid is updated on the next tick.
local function deferToScreen(menu)
    local function screenVisible()
        local ScreenEngine = package.loaded["engines/sui_screen_engine"]
        return ScreenEngine and #ScreenEngine.visibleScreenIds() > 0
    end
    if menu._fc_hs_deferred or not screenVisible() then return false end
    menu._fc_hs_deferred = true
    UIManager:nextTick(function()
        menu._fc_hs_deferred = false
        if screenVisible() then return end
        local FileManager = package.loaded["apps/filemanager/filemanager"]
        local fm = FileManager and FileManager.instance
        if fm and not fm.tearing_down then menu:updateItems() end
    end)
    return true
end

-- Gives a folder cell its cover.
local function drawFolderCover(self)
    local entry, menu = self.entry, self.menu
    if self._foldercover_processed or menu.no_refresh_covers then return end
    if not (self.do_cover_image and Settings.isEnabled()) then return end
    if entry.is_file or entry.file or not self.mandatory then return end
    if deferToScreen(menu) or not entry.path then return end

    local display = readDisplay()
    local quad = Plan.resolveStyle(menu, entry.path, entry) == "quad"
    -- A user-picked book leads a single cover and takes precedence over a
    -- static image; in quad the static image takes precedence.
    local lead = not quad and CoverOverrides.get(entry.path, true) or nil
    local image = not lead and Plan.isRealFolder(entry) and Plan.dotCover(entry.path)
    if image then
        self:_setFolderCover(image, display)
        return
    end
    self:_applyCoverPlan(
        Plan.forItem(self, BookInfoManager, quad and Plan.QUAD_SLOTS or 1, lead),
        quad, display)
end

-- Builds and installs a single-image cover widget.
-- `img` = { file=path, cache=bool } or { data=blitbuffer, w=n, h=n, owned=bool }
-- (owned: freed with the widget)
function METHODS._setFolderCover(self, img, display, complete)
    display = display or readDisplay()
    local border, backing, max_w, max_h = CoverWidgets.computeCellGeometry(self, not CE.isShown("stack"))
    local options = { stretch_limit_percentage = 50 }
    options.width, options.height = fit2x3(max_w, max_h)
    if img.file then
        options.file          = img.file
        options.file_do_cache = img.cache ~= false
    end
    if img.data then
        options.image            = img.data
        options.image_disposable = img.owned == true
    end
    local image   = ImageWidget:new(options)
    local size    = image:getSize()
    local content = FrameContainer:new{ padding = 0, bordersize = border, image }
    CoverWidgets.installWidget(self,
        CoverWidgets.assembleCoverWidget(self, content, size, border, backing, display), complete)
end

-- Placeholder cover showing `title`, with the same framed layout as books
-- without a cover.
function METHODS._setPlaceholderCover(self, display, title)
    display = display or readDisplay()
    self._foldercover_processed = true
    local border, backing, max_w, max_h = CoverWidgets.computeCellGeometry(self, not CE.isShown("stack"))
    local w, h    = CoverPlaceholder.fitSize(max_w, max_h)
    local content = FrameContainer:new{ padding = 0, bordersize = border,
        CoverPlaceholder.build(w, h, title, nil) }
    CoverWidgets.installWidget(self,
        CoverWidgets.assembleCoverWidget(self, content, Geom:new{ w = w, h = h }, border, backing, display))
end

-- Paints the covers a plan has ready and keeps the cell waiting for the
-- rest: an incomplete cover is repainted, and refreshed on screen, as more
-- of its books are extracted. A folder whose books have no cover art
-- (none, or ignored) gets the placeholder with its name; a bookless folder
-- gets the "Empty folder" placeholder when that option is on (Plan.showsEmpty).
function METHODS._applyCoverPlan(self, plan, quad, display)
    local ready = #plan.covers
    if ready > 0 then
        if quad then
            local border, backing, max_w, max_h =
                CoverWidgets.computeCellGeometry(self, not CE.isShown("stack"))
            local widget = CoverWidgets.buildQuadCover(
                self, plan.covers, border, backing, max_w, max_h, display)
            if widget then CoverWidgets.installWidget(self, widget, plan.complete) end
        else
            self:_setFolderCover(plan.covers[1], display, plan.complete)
        end
        -- Inside a periodic update pass the menu refreshes only completed
        -- cells, so a cover that grew while incomplete requests its own.
        if self._fc_queued and not plan.complete and ready > (self._fc_painted or 0) then
            UIManager:setDirty(self.menu.show_parent, function()
                return "ui", self.refresh_dimen or self[1].dimen,
                    self.menu.show_parent.dithered
            end)
        end
        self._fc_painted = ready
    elseif plan.complete and plan.seen > 0 then
        self:_setPlaceholderCover(display, Plan.folderName(self))
    elseif plan.complete and Plan.showsEmpty(self.entry, plan) then
        self:_setPlaceholderCover(display, _("Empty folder"))
    end
    if not plan.complete then
        Plan.await(self, BookInfoManager, plan.requests)
    end
end

-- ---------------------------------------------------------------------------
-- Building a cell
-- ---------------------------------------------------------------------------

local function nativeInit(self)
    in_init = true
    local ok, err = pcall(native.init, self)
    in_init = false
    if not ok then error(err, 0) end
end

-- The cell is laid out in the height the strip leaves free, then takes its
-- full grid slot again.
function METHODS.init(self)
    ItemClasses.shrunk(self, 0, strip.h, nativeInit)
end

-- Runs the native update on a cell reduced to its cover's room. Returns the
-- series index of the record it read, if any, when `badges` shows it: no
-- second query, and never older than that record.
local function updateReduced(self, badges, ...)
    target_w, target_h = self.width - 2 * Size.border.thin, self.height - 2 * Size.border.thin
    local series_index
    local getBookInfo = BookInfoManager.getBookInfo
    if badges.show_series and self.filepath then
        BookInfoManager.getBookInfo = function(bim, filepath, ...)
            local info = getBookInfo(bim, filepath, ...)
            if filepath == self.filepath and info and info.series then series_index = info.series_index end
            return info
        end
    end
    local ok, err = pcall(native.update, self, ...)
    BookInfoManager.getBookInfo = getBookInfo
    if not ok then error(err, 0) end
    return series_index
end

-- Runs the native update without the cover's shadow's room. Returns what
-- updateReduced does.
local function nativeUpdate(self, badges, ...)
    local inset = ItemClasses.shadowInset(self)
    local series_index = ItemClasses.shrunk(self, inset, inset, updateReduced, badges, ...)

    -- The native update decides on the progress bar from the reduced height:
    -- its own condition is applied again for the full cell.
    if not in_init and strip.h > 0 and not self.show_progress_bar and self.percent_finished
            and self.status ~= "complete" and self.status ~= "dnf"
            and BookInfoManager:getSetting("show_progress_in_mosaic") then
        self.show_progress_bar = true
    end
    return series_index
end

-- Reads KOReader's collection mark, which it makes anew when the grid changes.
local function readCollectionMark()
    if not mark.searched then
        mark.searched = true
        local i = 1
        local name = debug.getupvalue(native.paintTo, i)
        while name do
            if name == "corner_mark_size" then mark.size_i = i end
            if name == "collection_mark"  then mark.widget_i = i end
            i = i + 1
            name = debug.getupvalue(native.paintTo, i)
        end
    end
    local _name
    if mark.size_i   then _name, mark.size   = debug.getupvalue(native.paintTo, mark.size_i) end
    if mark.widget_i then _name, mark.widget = debug.getupvalue(native.paintTo, mark.widget_i) end
end

local function updateCell(self, ...)
    local badges = Settings.badgeSettings()
    self._fc_progress_mode = badges.progress_mode
    CaptionStrip.clear(self)
    local series_index = nativeUpdate(self, badges, ...)
    readCollectionMark()
    if not self.is_directory and not self.file_deleted and self.filepath then
        Badges.prepare(self, badges, series_index, ReadCollection)
    end
    drawFolderCover(self)
end

-- The cell is updated in the height above the strip, which init has already
-- taken off.
function METHODS.update(self, ...)
    ItemClasses.shrunk(self, 0, in_init and 0 or strip.h, updateCell, ...)
end

function METHODS.free(self)
    Badges.clear(self)
    CaptionStrip.clear(self)
    if native.free then native.free(self) end
end

function METHODS.onFocus(self)
    self._underline_container.color = self._fc_underline_color or Settings.underlineColor()
    return true
end

-- ---------------------------------------------------------------------------
-- Painting a cell
-- ---------------------------------------------------------------------------

-- The cover frame of a book cell.
local function coverFrame(item)
    return item[1] and item[1][1] and item[1][1][1]
end

-- Screen area of a book's cover, nil when it has none. The frame knows its
-- place once painted, else the cover is centred in the cell at (x, y).
local function coverRect(item, x, y)
    local frame = coverFrame(item)
    local dimen = frame and frame.dimen
    if not dimen then return nil end
    if dimen.x and dimen.x ~= 0 then return dimen end
    return Geom:new{
        x = x + math.floor((item.width - dimen.w) / 2 + 0.5),
        y = y + math.floor((item.height - dimen.h) / 2 + 0.5),
        w = dimen.w, h = dimen.h,
    }
end

-- Paints a book cell without the native marks the plugin's own replace: the
-- dog-ear in the "banner" and "none" progress modes, and in "banner" the
-- collection mark too. They are hidden through the fields the native paintTo
-- reads.
local function paintNative(self, bb, x, y)
    local mode, menu = self._fc_progress_mode, self.menu
    if self.is_directory or not (mode == "banner" or mode == "none") then
        native.paintTo(self, bb, x, y)
        return
    end
    local hint, icon, opened = self.do_hint_opened, self.shortcut_icon, self.been_opened
    local menu_name = menu and menu.name
    self.do_hint_opened = false
    if mode == "banner" then
        self.shortcut_icon = nil
        -- The native grid draws no collection mark in the collections window.
        if menu then menu.name = "collections" end
        -- The progress bar stops short of the collection mark as it does of
        -- the dog-ear, which a book not opened has none of.
        if self.show_progress_bar and self._fc_in_collection then
            self.do_hint_opened = true
            self.been_opened    = false
        end
    end
    local ok, err = pcall(native.paintTo, self, bb, x, y)
    self.do_hint_opened, self.shortcut_icon, self.been_opened = hint, icon, opened
    if menu then menu.name = menu_name end
    if not ok then error(err, 0) end
end

-- Collection mark of the "banner" mode, in the cover's bottom corner at the
-- end of the line.
local function paintCollectionMark(self, bb, x, y)
    if self.is_directory or self._fc_progress_mode ~= "banner" or not self._fc_in_collection then return end
    local menu_name = self.menu and self.menu.name
    if not menu_name or menu_name == "collections" then return end
    local frame = coverFrame(self)
    if not (mark.size and mark.widget and frame and frame.dimen) then return end
    local w, h = frame.dimen.w, frame.dimen.h
    local mx = BD.mirroredUILayout() and math.floor((self.width - w) / 2)
        or self.width - math.ceil((self.width - w) / 2) - mark.size
    local my = self.height - math.ceil((self.height - h) / 2) - mark.size
    local size = mark.size - frame.bordersize
    bb:paintRect(x + mx, y + my + frame.bordersize, size, size, SUIStyle.COLOR.gray_soft)
    mark.widget:paintTo(bb, x + mx, y + my)
end

local function paintWithMarks(self, bb, x, y)
    x, y = math.floor(x), math.floor(y)
    paintNative(self, bb, x, y)
    paintCollectionMark(self, bb, x, y)
    if self.is_directory or self.file_deleted then return end
    local cover = coverRect(self, x, y)
    if cover then Badges.paint(self, bb, cover, mark.size) end
end

-- Repaints the description hint on the cover's right edge over the shadow,
-- on a solid background so the shadow does not show through it.
local function paintDescriptionHint(item, bb, cover)
    if not item.has_description or BookInfoManager:getSetting("no_hint_description") then return end
    local w = Screen:scaleBySize(3)
    local h = math.ceil(cover.h / 8)
    local x = BD.mirroredUILayout() and (cover.x - w + 1) or (cover.x + cover.w - 1)
    bb:paintRect(x, cover.y, w, h, Blitbuffer.COLOR_WHITE)
    bb:paintBorder(x, cover.y, w, h, 1)
end

-- Book covers are painted in the cell minus their shadow's room, so the
-- cover and its marks centre on the cover; the shadow is then cast beside it.
function METHODS.paintTo(self, bb, x, y)
    local inset = ItemClasses.shadowInset(self)
    if inset == 0 then return paintWithMarks(self, bb, x, y) end
    ItemClasses.shrunk(self, inset, inset, paintWithMarks, bb, x, y)
    local frame = coverFrame(self)
    local cover = frame and frame.dimen
    if cover then
        CoverShadow.paintRect(bb, cover.x, cover.y, cover.w, cover.h, inset)
        paintDescriptionHint(self, bb, cover)
    end
end

-- ---------------------------------------------------------------------------
-- Install
-- ---------------------------------------------------------------------------

-- Returns the grid item class and the caption strip its cells leave room for
-- (see CaptionStrip.measure), nil without the grid or when already installed.
function M.install(book_info_manager)
    local MosaicMenuItem, userpatch = ItemClasses.mosaic()
    local state = MosaicMenuItem and HookState.acquire(MosaicMenuItem, STATE)
    if not state then return nil end
    BookInfoManager = book_info_manager
    local ok_rc, collections = pcall(require, "readcollection")
    ReadCollection = ok_rc and collections or nil
    -- The strip takes its height from every cell, for this session.
    strip = CaptionStrip.measure()
    MosaicMenuItem._simpleui_strip_h = strip.h
    HookState.addMethods(state, MosaicMenuItem, METHODS, native)
    mark = {}
    replaceImageWidget(userpatch)
    return MosaicMenuItem, strip
end

function M.uninstall()
    local MosaicMenuItem = ItemClasses.mosaic()
    if not (MosaicMenuItem and HookState.release(MosaicMenuItem, STATE)) then return end
    restoreImageWidget()
    MosaicMenuItem._simpleui_strip_h = nil
end

return M
