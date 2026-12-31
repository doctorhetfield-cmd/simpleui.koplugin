-- sui_list_patches.lua — Simple UI
-- Rows of the library's list views: folders with their cover, a fan of covers
-- or text only, and books in the same style.

local BD              = require("ui/bidi")
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer  = require("ui/widget/container/framecontainer")
local Geom            = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local ImageWidget     = require("ui/widget/imagewidget")
local LeftContainer   = require("ui/widget/container/leftcontainer")
local OverlapGroup    = require("infra/sui_overlap_group")
local Screen          = require("device").screen
local filemanagerutil = require("apps/filemanager/filemanagerutil")
local util            = require("util")

local HookState      = require("infra/sui_hook_state")
local Placeholder    = require("engines/sui_cover_placeholder")
local CE             = require("features/sui_cover_elements")
local SUIStyle       = require("features/sui_style")
local BookRows       = require("features/library/sui_book_rows")
local CoverFinder    = require("features/library/sui_cover_finder")
local CoverOverrides = require("features/library/sui_cover_overrides")
local CoverWidgets   = require("features/library/sui_cover_widgets")
local FanCards       = require("features/library/sui_fan_cards")
local FolderFan      = require("features/library/sui_folder_fan")
local ItemClasses    = require("features/library/sui_cover_item_classes")
local ListRows       = require("features/library/sui_list_rows")
local Plan           = require("features/library/sui_folder_cover_plan")
local Settings       = require("features/library/sui_foldercovers_settings")
local TabViews       = require("features/library/sui_tab_views")
local _              = require("infra/sui_i18n").translate

local STATE = "_simpleui_fc_list"
local _LATERAL_PAD = Screen:scaleBySize(10)

local M = {}

local METHODS = {}     -- functions of the list item class, by name
local native  = {}     -- the class functions they call
local BookInfoManager  -- set by install

-- Room for the content of a row, between its separator lines.
local function contentDimen(self)
    return Geom:new{ w = self.width, h = self.height - 2 * (self.underline_h or 1) }
end

-- Cards of a folder fan from its cover plan: the cached card of a book the
-- plan knew as cached, else its cover to fit and cache under `cardKey(path)`.
-- Nil when a known card is no longer cached.
local function _fanCards(plan, cardKey)
    local cards = {}
    for _i, c in ipairs(plan.covers) do
        local key = cardKey(c.path)
        if c.known then
            local image = FanCards.widget(key)
            if not image then
                for _j, card in ipairs(cards) do
                    if card.image then card.image:free() end
                end
                return nil
            end
            cards[#cards + 1] = { image = image }
        else
            cards[#cards + 1] = { bb = c.data, w = c.w, h = c.h, shared = not c.owned, key = key }
        end
    end
    return cards
end

-- The static `.cover.*` image of a real folder as a cover record
-- { cover_bb, cover_w, cover_h, ... } owned by the caller, or nil.
local function _dotCoverInfo(dir_path)
    local cover = Plan.dotCover(dir_path)
    if not cover then return nil end
    local ok, img = pcall(function()
        local iw = ImageWidget:new{ file = cover.file, scale_factor = 1,
            file_do_cache = cover.cache }
        iw:_render()
        local bb = iw._bb and iw._bb:copy()
        local ow = iw:getOriginalWidth()
        local oh = iw:getOriginalHeight()
        iw:free()
        return { cover_bb = bb, cover_w = ow, cover_h = oh,
                 has_cover = true, cover_fetched = true }
    end)
    if ok and img and img.cover_bb then return img end
end

-- List rows keep their cover in a square slot, centred by default. Anchors the
-- cover to the slot's left edge so it starts at the row's left margin; the text
-- column keeps its position.
local function _leftAlignListCover(item)
    if not item.do_cover_image then return end
    local group = item._underline_container and item._underline_container[1]
    local row   = group and group[2]
    local slot  = row and row[1]
    if not (slot and slot.dimen and slot[1])
            or slot.paintTo ~= CenterContainer.paintTo then
        return
    end
    row[1] = LeftContainer:new{ dimen = slot.dimen, slot[1] }
end

-- Folder rows show their name without a trailing slash, whether the folder is
-- real or virtual.
local function _stripListFolderSlash(item)
    if Plan.isFolderRow(item.entry) and item.text then
        item.text = (item.text:gsub("/$", ""))
    end
end

-- Count line of a folder row in the detailed list: "12 books", "3 folders ·
-- 12 books" for a real folder that holds folders, with a star for a folder
-- shortcut. Nil when the row has no count to show.
local function _folderCountLine(item)
    local entry, menu = item.entry, item.menu
    if not Plan.isFolderRow(entry) then return nil end
    local books, dirs = entry.nb_sub_files, 0
    local star = false
    if not books then
        if not (menu and menu.getList and entry.path and Plan.isRealFolder(entry)) then return nil end
        books, dirs = CoverFinder.countEntries(menu, entry.path)
        star = menu.ui and menu.ui.folder_shortcuts
            and menu.ui.folder_shortcuts:hasFolderShortcut(entry.path, true) or false
    end
    local text = ListRows.countText(books, dirs)
    return star and ("☆ " .. text) or text
end

-- Name, optional author line and count line of a folder row in the detailed
-- list.
local function _listFolderLines(item, dimen, main_w, author)
    return ListRows.lines(BD.directory(item.text), _folderCountLine(item), dimen, main_w,
        { author = author, fallback = item.mandatory })
end

-- Authors of a series folder's first book, on one line, in a tab's cover view;
-- nil elsewhere or when unknown.
local function seriesAuthor(self)
    local path = self.menu.path
    if not (TabViews.isCoverRoot(path) and TabViews.rootMode(path) == "series") then return nil end
    local paths = self.entry.cover_paths
    local info  = paths and paths[1] and BookInfoManager:getBookInfo(paths[1], false)
    local authors = info and info.authors
    if not authors or authors == "" then return nil end
    return (authors:gsub("\n", ", "))
end

-- The row's trailing chevron, flush with its end and centred vertically.
local function _trailingChevron(wchev, dimen)
    local size = wchev:getSize()
    wchev.overlap_offset = { dimen.w - size.w, math.floor((dimen.h - size.h) / 2) }
    return wchev
end

-- Left slot of a list row: the cover in a book-shaped box, flush with the
-- row's left edge, the same width on every row. The cover's bitmap is freed
-- with the slot.
-- Without a cover the generated one shows `title` and `authors`.
-- `on_hold` draws the pause badge in the middle of the cover.
-- `stack` draws the folder stack behind the cover; without it the
-- cover casts the list view shadow. The cover shrinks to leave room for
-- either inside the slot.
-- Returns the slot widget (nil without a cover or a title) and its width.
local function _listCoverSlot(bookinfo, dimen, title, authors, on_hold, stack)
    local border_size = SUIStyle.BADGE_BORDER_SZ
    local box_h  = dimen.h - 2 * Screen:scaleBySize(6)
    local slot_w = math.floor(box_h / 1.5)
    local backing = CoverWidgets.backingInset(SUIStyle.SHADOW_LIBRARY_LIST, not stack)
    local max_w = slot_w - backing.left - backing.right - 2 * border_size
    local max_h = box_h - backing.bottom - 2 * border_size
    local inner, inner_w, inner_h
    if bookinfo and bookinfo.cover_bb then
        inner = CoverWidgets.fitCover(bookinfo.cover_bb, bookinfo.cover_w,
            bookinfo.cover_h, max_w, max_h, Settings.getCoverMode() == "2_3", true)
        local size = inner:getSize()
        inner_w, inner_h = size.w, size.h
    elseif title then
        inner_w, inner_h = Placeholder.fitSize(max_w, max_h)
        inner = Placeholder.build(inner_w, inner_h, title, authors)
    else
        return nil, slot_w
    end
    local cover_w, cover_h = inner_w + 2 * border_size, inner_h + 2 * border_size
    local cover = FrameContainer:new{
        width      = cover_w,
        height     = cover_h,
        margin     = 0,
        padding    = 0,
        bordersize = border_size,
        inner,
    }
    if on_hold then
        local badge = CoverWidgets.buildPauseBadge(
            math.floor(cover_w * 0.4 * CE.getSizePct() / 100), CE.getColor("onhold"))
        local bsize = badge:getSize()
        badge.overlap_offset = { math.floor((cover_w - bsize.w) / 2), math.floor((cover_h - bsize.h) / 2) }
        cover = OverlapGroup:new{
            dimen = Geom:new{ w = cover_w, h = cover_h },
            allow_mirroring = false,
            cover, badge,
        }
    end
    local behind = CoverWidgets.buildBacking(cover_w, cover_h, backing)
    if behind then
        cover.overlap_offset = { backing.left, 0 }
        cover = OverlapGroup:new{
            dimen = Geom:new{
                w = cover_w + backing.left + backing.right,
                h = cover_h + backing.bottom,
            },
            allow_mirroring = false,
            behind, cover,
        }
    end
    return LeftContainer:new{ dimen = Geom:new{ w = slot_w, h = dimen.h }, cover }, slot_w
end

-- Draws the fan of a folder row: its static image `dot`, then its books, with
-- `lead` first.
local function drawFan(self, fan, dot, lead)
    local slots = dot and FolderFan.MAX - 1 or FolderFan.MAX
    local box_w, box_h = FolderFan.coverBox(fan)
    FanCards.sync()
    local function cardKey(path) return FanCards.key(path, box_w, box_h, fan.uniform) end
    local plan = Plan.forItem(self, BookInfoManager, slots, lead,
        function(path) return FanCards.has(cardKey(path)) end)
    local book_cards = plan.complete and _fanCards(plan, cardKey)
    if plan.complete and not book_cards then
        CoverFinder.freeCovers(plan)
        plan = Plan.forItem(self, BookInfoManager, slots, lead)
        book_cards = plan.complete and _fanCards(plan, cardKey)
    end
    if not plan.complete then
        CoverFinder.freeCovers(plan)
        if dot then dot.cover_bb:free() end
        Plan.await(self, BookInfoManager, plan.requests)
        return
    end
    local cards = {}
    if dot then
        cards[1] = { bb = dot.cover_bb, w = dot.cover_w, h = dot.cover_h }
    end
    for _i, card in ipairs(book_cards) do cards[#cards + 1] = card end
    if #cards == 0 then
        cards[1] = { title = Plan.showsEmpty(self.entry, plan) and _("Empty folder") or Plan.folderName(self) }
    end
    self:_setListFolderFan(cards, fan)
end

-- Draws the one cover of a folder row: its static image `dot`, else a book's,
-- `lead` first, else the generated one with the folder's name or "Empty folder".
local function drawSingle(self, dot, lead)
    if dot then
        self:_setListFolderCover(dot)
        return
    end
    local plan = Plan.forItem(self, BookInfoManager, 1, lead)
    local cover = plan.covers[1]
    if cover then
        self:_setListFolderCover({
            cover_bb = cover.data, cover_w = cover.w, cover_h = cover.h,
        })
    elseif not plan.complete then
        Plan.await(self, BookInfoManager, plan.requests)
    elseif Plan.isFolderRow(self.entry) then
        self:_setListFolderCover(nil,
            Plan.showsEmpty(self.entry, plan) and _("Empty folder") or Plan.folderName(self))
    end
end

-- Replaces the native content of a folder row: its covers, or its text when
-- the view shows none.
local function drawFolderRow(self)
    local entry, menu = self.entry, self.menu
    if menu and not self.do_cover_image and Plan.isFolderRow(entry) then
        self:_setListFolderText()
        return
    end
    if not (self.do_cover_image and Settings.isEnabled()) then return end
    if not menu or menu.no_refresh_covers or self._foldercover_processed then return end
    if not entry or entry.is_file or entry.file or not entry.path then return end

    -- A user-picked book leads and takes precedence over a static image.
    local lead = CoverOverrides.get(entry.path, true)
    local dot = not lead and Plan.isRealFolder(entry) and _dotCoverInfo(entry.path) or nil
    local fan = FolderFan.getMode() == "fan" and FolderFan.geometry(
        self.width, self.height - 2 * (self.underline_h or 1), {
            margin = Screen:scaleBySize(6),
            shadow = SUIStyle.coverShadowOffset(SUIStyle.SHADOW_LIBRARY_LIST),
            border = SUIStyle.BADGE_BORDER_SZ,
            min_h  = Screen:scaleBySize(40),
            uniform = Settings.getCoverMode() == "2_3",
        })
    if fan then
        drawFan(self, fan, dot, lead)
    else
        drawSingle(self, dot, lead)
    end
end

local function updateNativeRow(self, ...)
    native.update(self, ...)
    drawFolderRow(self)
end

function METHODS.update(self, ...)
    _stripListFolderSlash(self)
    local record
    if Plan.isFolderRow(self.entry) then
        ListRows.updateFolderBare(self, native.update, drawFolderRow)
    else
        record = ListRows.updateBare(self, BookInfoManager, updateNativeRow, ...)
    end
    self:_setListBookRow(record)
    if self.menu and self.menu.name == "filemanager" and not Settings.getHintOpened() then
        self.do_hint_opened = false
    end
    _leftAlignListCover(self)
end

-- Finished books of the "fade" mode are lightened over their whole row
-- content, below the separator lines.
function METHODS.paintTo(self, bb, x, y)
    native.paintTo(self, bb, x, y)
    if self._fc_fade then
        local line_h = self.underline_h or 1
        bb:lightenRect(x, y + line_h, self.width, self.height - 2 * line_h, self._fc_fade)
    end
end

-- Focus underline follows the library's "hide selection underline" option.
function METHODS.onFocus(self)
    self._underline_container.color = Settings.underlineColor()
    return true
end

-- Renders a folder as text: name over count line, and a chevron at the end.
function METHODS._setListFolderText(self)
    local dimen = contentDimen(self)
    ListRows.setContent(self, ListRows.trailingRow(dimen, SUIStyle.icon("chevron"), function(main_w)
        return _listFolderLines(self, dimen, main_w)
    end))
end

-- Redraws a known book's row in the list style of the folder rows. Rows
-- showing the file name and books whose metadata is ignored show the
-- file name as the title. The native row stays for books still loading,
-- deleted files and unsupported files. `record` is the book's record when
-- already read.
function METHODS._setListBookRow(self, record)
    self._fc_fade = nil
    if self.is_directory or self.file_deleted
            or not (self.bookinfo_found and self.filepath and self.menu) then
        return
    end
    local bookinfo = record or BookInfoManager:getBookInfo(self.filepath, self.do_cover_image)
    if not bookinfo then return end
    -- The cover buffer is a fresh copy; the widget that takes it frees it.
    if bookinfo.unsupported then
        if bookinfo.cover_bb then bookinfo.cover_bb:free() end
        return
    end
    if bookinfo.cover_bb and not (self.do_cover_image and bookinfo.has_cover
            and not bookinfo.ignore_cover) then
        bookinfo.cover_bb:free()
        bookinfo.cover_bb = nil
    end
    local dimen = contentDimen(self)
    local book_info = self.menu.getBookInfo(self.filepath)
    self._fc_fade = Settings.fadeFor(book_info.status)
    local _dir, filename = util.splitFilePathName(self.filepath)
    local _name, filetype = filemanagerutil.splitFileNameType(filename)
    -- Virtual folders put a context text in `mandatory`; the file's own
    -- text is kept apart.
    local file_text = (self.entry and self.entry.file_mandatory) or self.mandatory
    if Settings.getListFileSize() then file_text = Settings.listFileSizeText(self.entry, self.filepath) end
    local name_title = (self.do_filename_only or bookinfo.ignore_meta) and _name or nil
    local show_tags = not name_title and Settings.getListTags()
    local row = BookRows.build(self, dimen, {
        bookinfo   = bookinfo,
        book_info  = book_info,
        cover_slot = self.do_cover_image and function(info, d)
            return _listCoverSlot(info, d, name_title or info.title or _name,
                not name_title and BookRows.authorsLine(info.authors) or nil,
                book_info.status == "abandoned" and CE.isShown("onhold"))
        end or nil,
        font_size  = function(nominal, max) return ListRows.fontSize(dimen.h, nominal, max) end,
        settings   = {
            hide_page_info = BookInfoManager:getSetting("hide_page_info"),
            pages_read     = BookInfoManager:getSetting("show_pages_read_as_progress"),
            pages_left     = BookInfoManager:getSetting("show_pages_left_in_progress"),
            hide_file_info = BookInfoManager:getSetting("hide_file_info"),
            series_mode    = BookInfoManager:getSetting("series_mode"),
            progress_bar   = Settings.getListProgressBar() and Settings.getListProgressStyle() or nil,
            tags           = show_tags,
        },
        filename   = name_title,
        keywords   = show_tags and require("features/library/sui_metadata_source")
            .getBookKeywords(self.filepath, bookinfo.keywords) or nil,
        fileinfo   = BookRows.fileInfoText(BD.wrap(filetype),
            file_text and BD.wrap(file_text), book_info.has_annotations,
            bookinfo._no_provider),
    })
    ListRows.setContent(self, row)
end

-- Renders a cover thumbnail on the left, folder name + item count on the right.
-- Without `bookinfo` the slot shows the generated cover for
-- `placeholder_title`. In a tab's cover view a series shows its author.
function METHODS._setListFolderCover(self, bookinfo, placeholder_title)
    self._foldercover_processed = true
    self.bookinfo_found = true -- see CoverWidgets.installWidget

    local dimen = contentDimen(self)

    local wleft, slot_w = _listCoverSlot(bookinfo, dimen, placeholder_title,
        nil, nil, CE.isShown("stack"))

    local wchev, chev_w = ListRows.glyphWidget(dimen, SUIStyle.icon("chevron"))
    local text_x = slot_w + _LATERAL_PAD
    local main_w = dimen.w - text_x - chev_w
    local wmain  = _listFolderLines(self, dimen, main_w, seriesAuthor(self))

    local row = OverlapGroup:new{ dimen = dimen:copy() }
    if wleft then row[#row + 1] = wleft end
    row[#row + 1] = LeftContainer:new{
        dimen = dimen:copy(),
        HorizontalGroup:new{
            HorizontalSpan:new{ width = text_x },
            wmain,
        },
    }
    row[#row + 1] = _trailingChevron(wchev, dimen)
    ListRows.setContent(self, row)
end

-- Renders a folder as name and count at the left and a fan of its covers
-- at the right. The text is as wide on every row, whatever the fan holds.
function METHODS._setListFolderFan(self, cards, g)
    self._foldercover_processed = true
    self.bookinfo_found = true -- see CoverWidgets.installWidget

    local dimen = contentDimen(self)
    local wchev, chev_w = ListRows.glyphWidget(dimen, SUIStyle.icon("chevron"))
    local main_w = dimen.w - chev_w - FolderFan.width(g, FolderFan.MAX)
    local wmain  = _listFolderLines(self, dimen, main_w, seriesAuthor(self))

    -- Text and fan reach the row's edges, as the other list rows do.
    local widget = FolderFan.build(cards, g)
    widget.overlap_offset = { dimen.w - chev_w - widget:getSize().w, g.top }
    local row = OverlapGroup:new{ dimen = dimen:copy() }
    row[1] = LeftContainer:new{ dimen = dimen:copy(), wmain }
    row[2] = widget
    row[3] = _trailingChevron(wchev, dimen)
    ListRows.setContent(self, row)
end

function M.install(book_info_manager)
    local ListMenuItem = ItemClasses.list()
    local state = ListMenuItem and HookState.acquire(ListMenuItem, STATE)
    if not state then return end
    BookInfoManager = book_info_manager
    HookState.addMethods(state, ListMenuItem, METHODS, native)
end

function M.uninstall()
    local ListMenuItem = ItemClasses.list()
    if ListMenuItem then HookState.release(ListMenuItem, STATE) end
end

return M
