-- sui_book_stats_window.lua — Simple UI
-- Book Statistics window: the statistics screen of one book, opened from the
-- library.

local Device          = require("device")
local Font            = require("ui/font")
local FrameContainer  = require("ui/widget/container/framecontainer")
local RoundedFrame    = require("infra/sui_backdrop").RoundedFrame
local Geom            = require("ui/geometry")
local GestureRange    = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local InputContainer  = require("ui/widget/container/inputcontainer")
local LineWidget      = require("ui/widget/linewidget")
local TextWidget      = require("ui/widget/textwidget")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local Screen          = Device.screen
local _               = require("infra/sui_i18n").translate
local Text            = require("infra/sui_text")
local SUIStyle        = require("features/sui_style")
local UI              = require("infra/sui_core")
local CenterContainer = require("ui/widget/container/centercontainer")
local LeftContainer   = require("ui/widget/container/leftcontainer")
local RightContainer  = require("ui/widget/container/rightcontainer")
local Size            = require("ui/size")
local TextBoxWidget   = require("ui/widget/textboxwidget")
local BookStats       = require("infra/stats/sui_stats_book")
local Common          = require("screens/stats/sui_stats_common")

local M = {}

-- Book descriptor -> { finished, status } as the book was when its screen first
-- opened; the end date's Reset returns to it.
local _openedState = setmetatable({}, { __mode = "k" })

local function _fmtDuration(secs)
    return Text.formatDuration(secs, { seconds = true })
end

local function _fmtDate(ts)
    return os.date("%Y-%m-%d", ts)
end

-- Converts a "YYYY-MM-DD" string to a unix timestamp: start of day (00:00:00)
-- by default, or end of day (23:59:59) when end_of_day is true. Used to turn
-- an edited date-range boundary into SQL-filterable timestamps.
local function _dateStrToTs(date_str, end_of_day)
    if type(date_str) ~= "string" then return nil end
    local y, m, d = date_str:match("^(%d%d%d%d)-(%d%d)-(%d%d)$")
    if not y then return nil end
    return os.time{
        year = tonumber(y), month = tonumber(m), day = tonumber(d),
        hour = end_of_day and 23 or 0,
        min  = end_of_day and 59 or 0,
        sec  = end_of_day and 59 or 0,
    }
end

-- Opens a book from the stats detail screen.
-- Mirrors the openBook() logic in engines/sui_screen_engine.lua.
local function _openBookFromStats(filepath)
    if not filepath then return end
    local doOpen = function()
        local ReaderUI = package.loaded["apps/reader/readerui"]
                      or require("apps/reader/readerui")
        ReaderUI:showReader(filepath)
    end
    local Dialogs = require("features/dialogs/sui_dialogs")
    local BD        = require("ui/bidi")
    Dialogs.confirm{
        text        = _("Open this file?") .. "\n\n"
                      .. BD.filename(filepath:match("([^/]+)$")),
        ok_text     = _("Open"),
        cancel_text = _("Cancel"),
        ok_callback = doOpen,
    }
end

-- Statistics screen of one book, as a list of widgets for a SUIWindow screen:
-- a top card (title, author, time, days and pages), rows of figures and the
-- editable date range card.
--   book   descriptor with filepath and, optionally, date_started/date_finished
--          and status (the sidecar's summary.status)
--   stats  BookStats.fetchDetail(book)
--   opts.on_date_saved(fp, which, new_date, date_end_str)  optional; `which` is
--          "start" or "end", called after the book's date is updated
function M.buildScreen(ctx, book, stats, opts)
    opts = opts or {}
    local inner_w = ctx.inner_w
    -- Recompute the date-range-dependent aggregates (days, avg/day,
    -- avg/page, total time, pages read) whenever the user has edited the
    -- start/end date on this book. `stats` (the full-history fetch) is the
    -- fallback when no date has been edited, which avoids re-querying the DB
    -- on every repaint for the common case.
    local d = stats
    if book and (type(book.date_started) == "string" or type(book.date_finished) == "string") then
        local start_ts = _dateStrToTs(book.date_started, false)
        local end_ts   = _dateStrToTs(book.date_finished, true)
        local filtered = BookStats.fetchDetail(book, start_ts, end_ts)
        if filtered then d = filtered end
    end

    local CLR_BORDER = SUIStyle.COLOR.gray
    local CLR_BLACK  = SUIStyle.COLOR.text_primary
    local PAD_H      = Size.padding.large
    local ICON_FS    = ctx.SZ(SUIStyle.FS_BODY)
    local ROW_H      = ctx.SZ(Screen:scaleBySize(52))

    -- ── cell geometry (3-col top metrics) ──────────────────────────
    local sep_w      = SUIStyle.BORDER_SZ
    local col_w      = math.floor((inner_w - 2 * (ctx.SZ(Screen:scaleBySize(10)))) / 3)
    local cell_v_pad = ctx.SZ(Screen:scaleBySize(16))
    local face_val   = Font:getFace(SUIStyle.FACE_REGULAR, ctx.SZ(SUIStyle.FS_TITLE))
    local face_lbl   = Font:getFace(SUIStyle.FACE_REGULAR, ctx.SZ(SUIStyle.FS_DETAIL))
    local lbl_h      = math.floor(face_lbl.size * 2.2)
    local val_h      = face_val.size + ctx.SZ(Screen:scaleBySize(2))
    local cell_h     = cell_v_pad * 2 + val_h + ctx.SZ(Screen:scaleBySize(2)) + lbl_h
    local card_gap   = ctx.SZ(Screen:scaleBySize(10))
    local text_max_w = inner_w - 2 * PAD_H

    -- ── helpers ────────────────────────────────────────────────────
    local function makeTopCell(value, label, w)
        local vg = VerticalGroup:new{
            align = "center",
            TextWidget:new{
                text      = tostring(value),
                face      = face_val,
                bold      = true,
                fgcolor   = CLR_BLACK,
                alignment = "center",
            },
            VerticalSpan:new{ width = ctx.SZ(Screen:scaleBySize(2)) },
            TextWidget:new{
                text      = label,
                face      = face_lbl,
                fgcolor   = CLR_BLACK,
                alignment = "center",
            },
        }
        return RoundedFrame:new{
            bordersize = SUIStyle.BORDER_SZ, color = CLR_BORDER,
            radius     = ctx.SZ(Screen:scaleBySize(12)),
            padding    = 0, margin = 0,
            CenterContainer:new{
                dimen = Geom:new{ w = w - 2 * SUIStyle.BORDER_SZ, h = cell_h },
                vg,
            },
        }
    end

    local pages_read_str = string.format("%d (%d%%)",
        d.total_read_pages,
        math.floor(100 * d.total_read_pages / (d.pages > 0 and d.pages or 1) + 0.5))

    local metrics_row = HorizontalGroup:new{
        makeTopCell(_fmtDuration(d.total_time_book), _("Total"),  col_w),
        HorizontalSpan:new{ width = card_gap },
        makeTopCell(tostring(d.total_days),           _("Days"),   col_w),
        HorizontalSpan:new{ width = card_gap },
        makeTopCell(pages_read_str,                   _("Pages"),  col_w),
    }

    local face_title  = Font:getFace(SUIStyle.FACE_REGULAR, ctx.SZ(SUIStyle.FS_SUBTITLE))
    local face_author = Font:getFace(SUIStyle.FACE_REGULAR, ctx.SZ(SUIStyle.FS_BODY))

    local title_author_group = VerticalGroup:new{
        align = "center",
        VerticalSpan:new{ width = ctx.SZ(Screen:scaleBySize(24)) },
        TextBoxWidget:new{
            text      = d.title,
            face      = face_title,
            bold      = true,
            fgcolor   = CLR_BLACK,
            width     = text_max_w,
            alignment = "center",
            height    = math.floor(1.3 * face_title.size + 0.5) * 1,
            height_adjust = true,
            max_lines = 1,
            height_overflow_show_ellipsis = true,
        },
        VerticalSpan:new{ width = ctx.SZ(Screen:scaleBySize(4)) },
        TextWidget:new{
            text      = d.authors or "",
            face      = face_author,
            fgcolor   = CLR_BLACK,
            max_width = text_max_w,
        },
        VerticalSpan:new{ width = ctx.SZ(Screen:scaleBySize(16)) },
    }

    local fp = book.filepath
    local tappable_title
    if fp then
        local ta_h = title_author_group:getSize().h
        local ic = InputContainer:new{
            dimen = Geom:new{ w = inner_w, h = ta_h },
            title_author_group,
        }
        ic.ges_events = {
            Tap = { GestureRange:new{
                ges   = "tap",
                range = function() return ic.dimen end,
            }},
        }
        function ic:onTap()
            _openBookFromStats(fp)
            return true
        end
        tappable_title = ic
    else
        tappable_title = title_author_group
    end

    local top_card = FrameContainer:new{
        bordersize = 0, padding = 0, margin = 0,
        VerticalGroup:new{
            align = "center",
            tappable_title,
            VerticalSpan:new{ width = ctx.SZ(Screen:scaleBySize(16)) },
            metrics_row,
        },
    }

    -- ── icon rows ──────────────────────────────────────────────────
    local on_tap_highlights, on_tap_notes
    if fp and (d.highlights > 0 or d.notes > 0) then
        local ok_bb = pcall(require, "ui/widget/bookmarkbrowser")
        if ok_bb then
            local function openBrowser()
                local BookmarkBrowser = require("ui/widget/bookmarkbrowser")
                -- The browser needs the open reader or file manager.
                local ReaderUI    = package.loaded["apps/reader/readerui"]
                local FileManager = package.loaded["apps/filemanager/filemanager"]
                local ui = (ReaderUI and ReaderUI.instance) or (FileManager and FileManager.instance)
                if ui then BookmarkBrowser:show({ [fp] = true }, ui) end
            end
            if d.highlights > 0 then on_tap_highlights = openBrowser end
            if d.notes      > 0 then on_tap_notes      = openBrowser end
        end
    end

    local icon_face = Font:getFace(SUIStyle.FACE_ICONS,   ICON_FS)
    local lbl_face  = Font:getFace(SUIStyle.FACE_REGULAR, ctx.SZ(SUIStyle.FS_BODY))
    local val_face  = Font:getFace(SUIStyle.FACE_REGULAR, ctx.SZ(SUIStyle.FS_BODY))
    local ICON_W    = ctx.SZ(Screen:scaleBySize(36))
    -- The rows sit inside the block's border on both sides.
    local row_inner = inner_w - 2 * PAD_H - 2 * SUIStyle.BORDER_SZ

    local function makeIconRow(icon_glyph, label, value_str, on_tap)
        local val_w = ctx.SZ(Screen:scaleBySize(160))
        local lbl_w = row_inner - ICON_W - val_w
        local row_content = HorizontalGroup:new{
            align = "center",
            CenterContainer:new{
                dimen = Geom:new{ w = ICON_W, h = ROW_H },
                UI.makeAccentText({ text = icon_glyph, face = icon_face }, CLR_BLACK),
            },
            LeftContainer:new{
                dimen = Geom:new{ w = lbl_w, h = ROW_H },
                TextWidget:new{ text = label, face = lbl_face, fgcolor = CLR_BLACK, max_width = lbl_w },
            },
            RightContainer:new{
                dimen = Geom:new{ w = val_w, h = ROW_H },
                TextWidget:new{
                    text      = tostring(value_str),
                    face      = val_face,
                    bold      = true,
                    fgcolor   = CLR_BLACK,
                    max_width = val_w,
                },
            },
        }
        local padded = FrameContainer:new{
            bordersize = 0, padding = 0,
            padding_left = PAD_H, padding_right = PAD_H,
            dimen = Geom:new{ w = inner_w, h = ROW_H },
            row_content,
        }
        if not on_tap then return padded end
        local ic = InputContainer:new{
            dimen = Geom:new{ w = inner_w, h = ROW_H },
            padded,
        }
        ic.ges_events = {
            Tap = { GestureRange:new{ ges = "tap", range = function() return ic.dimen end }},
        }
        function ic:onTap() on_tap(); return true end
        return ic
    end

    local function makeRowSep()
        return FrameContainer:new{
            bordersize = 0, padding = 0,
            padding_left = PAD_H, padding_right = PAD_H,
            LineWidget:new{
                dimen      = Geom:new{ w = row_inner, h = SUIStyle.BORDER_SZ },
                background = CLR_BORDER,
            },
        }
    end

    -- Two compact half-width cells sharing a single row, separated by a
    -- thin vertical divider (used for Highlights | Notes).
    local function makeDualIconRow(icon1, label1, value1, on_tap1,
                                    icon2, label2, value2, on_tap2)
        local sep_w   = SUIStyle.BORDER_SZ
        local sep_gap = ctx.SZ(Screen:scaleBySize(10))
        local half_w1 = math.floor((row_inner - sep_w - 2 * sep_gap) / 2)
        local half_w2 = row_inner - sep_w - 2 * sep_gap - half_w1
        local val_w   = ctx.SZ(Screen:scaleBySize(50))

        local function makeHalf(icon_glyph, label, value_str, w)
            local lbl_w = w - ICON_W - val_w
            return HorizontalGroup:new{
                align = "center",
                CenterContainer:new{
                    dimen = Geom:new{ w = ICON_W, h = ROW_H },
                    UI.makeAccentText({ text = icon_glyph, face = icon_face }, CLR_BLACK),
                },
                LeftContainer:new{
                    dimen = Geom:new{ w = lbl_w, h = ROW_H },
                    TextWidget:new{ text = label, face = lbl_face, fgcolor = CLR_BLACK, max_width = lbl_w },
                },
                RightContainer:new{
                    dimen = Geom:new{ w = val_w, h = ROW_H },
                    TextWidget:new{
                        text      = tostring(value_str),
                        face      = val_face,
                        bold      = true,
                        fgcolor   = CLR_BLACK,
                        max_width = val_w,
                    },
                },
            }
        end

        local function wrapTap(widget, w, on_tap)
            if not on_tap then return widget end
            local ic = InputContainer:new{
                dimen = Geom:new{ w = w, h = ROW_H },
                widget,
            }
            ic.ges_events = {
                Tap = { GestureRange:new{
                    ges   = "tap",
                    range = function() return ic.dimen end,
                }},
            }
            function ic:onTap() on_tap(); return true end
            return ic
        end

        local half1 = wrapTap(makeHalf(icon1, label1, value1, half_w1), half_w1, on_tap1)
        local half2 = wrapTap(makeHalf(icon2, label2, value2, half_w2), half_w2, on_tap2)

        local separator = CenterContainer:new{
            dimen = Geom:new{ w = sep_w, h = ROW_H },
            LineWidget:new{
                dimen      = Geom:new{ w = sep_w, h = math.floor(ROW_H * 0.6) },
                background = CLR_BORDER,
            },
        }

        local row_content = HorizontalGroup:new{
            align = "center",
            half1,
            HorizontalSpan:new{ width = sep_gap },
            separator,
            HorizontalSpan:new{ width = sep_gap },
            half2,
        }

        return FrameContainer:new{
            bordersize    = 0, padding = 0,
            padding_left  = PAD_H,
            padding_right = PAD_H,
            dimen         = Geom:new{ w = inner_w, h = ROW_H },
            row_content,
        }
    end

    local rows_block = RoundedFrame:new{
        bordersize = SUIStyle.BORDER_SZ,
        color      = CLR_BORDER,
        radius     = ctx.SZ(Screen:scaleBySize(12)),
        padding    = 0,
        VerticalGroup:new{
            align = "left",
            makeIconRow(SUIStyle.icon("clock"),      _("Average per day"),  _fmtDuration(d.avg_time_per_day)),
            makeRowSep(),
            makeIconRow(SUIStyle.icon("page"),       _("Average per page"), _fmtDuration(d.avg_time_per_page)),
            makeRowSep(),
            makeDualIconRow(
                SUIStyle.icon("highlights"), _("Highlights"), tostring(d.highlights), on_tap_highlights,
                SUIStyle.icon("notes"),      _("Notes"),      tostring(d.notes),      on_tap_notes
            ),
        },
    }

    -- ── date range card ────────────────────────────────────────────

    -- DB-derived fallbacks (used for display and as Reset targets). The end
    -- date has one only when the book was finished as the screen opened.
    local opened = _openedState[book]
    if not opened then
        opened = { finished = type(book.date_finished) == "string", status = book.status }
        _openedState[book] = opened
    end
    local original_start_str = _fmtDate(d.first_open)
    local original_end_str   = (opened.finished and d.last_open and _fmtDate(d.last_open)) or "\xe2\x80\x93"

    -- Prefer sidecar dates over raw DB timestamps.
    local date_start_str = (type(book.date_started) == "string" and book.date_started)
                           or original_start_str
    local date_end_str   = (type(book.date_finished) == "string" and book.date_finished)
                           or original_end_str

    local date_widget = Common.makeDateCard(
        inner_w, PAD_H,
        date_start_str, date_end_str,
        original_start_str, original_end_str,
        fp,
        function(new_date)   -- on_start_saved / on_start_reset
            book.date_started = (new_date ~= original_start_str) and new_date or nil
            if opts.on_date_saved then opts.on_date_saved(fp, "start", new_date, date_end_str) end
            ctx.repaint()
        end,
        function(new_date)   -- on_end_saved / on_end_reset
            book.date_finished = (new_date ~= original_end_str) and new_date or nil
            if opts.on_date_saved then opts.on_date_saved(fp, "end", new_date, date_end_str) end
            ctx.repaint()
        end,
        ctx.SZ,
        opened.status
    )

    local block_gap = VerticalSpan:new{ width = ctx.SZ(Screen:scaleBySize(10)) }
    return {
        VerticalSpan:new{ width = ctx.SZ(Screen:scaleBySize(6)) },
        top_card,
        block_gap,
        rows_block,
        block_gap,
        date_widget,
    }
end


-- Opens a window with the statistics screen of the book at opts.filepath.
-- opts: { filepath = string, on_back = function }
function M.show(opts)
    opts = opts or {}
    local filepath = opts.filepath
    if not filepath then return end

    -- Build a minimal book descriptor expected by BookStats.fetchDetail /
    -- M.buildScreen.  Title and authors are best-effort from the sidecar;
    -- BookStats.fetchDetail will overwrite them with DB values anyway.
    local book = { filepath = filepath }
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if ok_ds and DocSettings and DocSettings.hasSidecarFile
       and DocSettings:hasSidecarFile(filepath) then
        local ds, live = Common.openBookSettings(filepath)
        if ds then
            local doc_props = ds:readSetting("doc_props")
            if doc_props then
                book.title   = doc_props.title
                book.authors = doc_props.authors
            end
            -- Read date_finished and date_started so the
            -- date card shows the user-visible dates rather than raw DB timestamps.
            local summary = ds:readSetting("summary")
            if type(summary) == "table" then
                if summary.status == "complete" then
                    book.date_finished = (type(summary.date_finished) == "string" and summary.date_finished)
                                         or (type(summary.modified)   == "string" and summary.modified)
                                         or nil
                end
                book.status = summary.status
                if type(summary.date_started) == "string" then
                    book.date_started = summary.date_started
                end
                book.exclude_from_goals = summary.exclude_from_goals
            end
            if not live then pcall(function() ds:close() end) end
        end
    end
    if not book.title or book.title == "" then
        book.title = filepath:match("([^/]+)$") or filepath
    end

    -- Fetch statistics; bail with an InfoMessage if none exist.
    local d, err = BookStats.fetchDetail(book)
    if not d then
        UI.Notify.toast(err or _("No statistics found for this book."))
        return
    end

    local SUIWindow = require("engines/sui_window")

    local win = SUIWindow:new{
        name     = "sui_win_book_stats_standalone",
        icon     = "chart",
        on_back  = opts.on_back,
        title    = _("Book Statistics"),
        -- Matches the Settings window's height (SUIWindow's own default,
        -- 23/30 of portrait height), same as the other stats windows.
        height   = math.floor((select(2, UI.getPortraitDims())) * 23 / 30),
        position = "bottom",
        navpager_mode = require("infra/sui_config").isNavpagerEnabled(),
        screens  = { __root__ = function(ctx) return M.buildScreen(ctx, book, d) end },
    }
    win:show()
end

return M
