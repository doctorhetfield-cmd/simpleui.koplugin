-- sui_day_screen.lua — Simple UI
-- The reading of one day: its time and pages, and the books read on it. Two
-- screens any SUIWindow can push:
--   screens       = { __root__ = buildRoot, day = DayScreen.screens.day, day_book = DayScreen.screens.day_book },
--   screen_titles = DayScreen.titles,
--   ctx.push("day", { day = "YYYY-MM-DD" })
-- "day_book" is the statistics screen of a book tapped there.

local Device          = require("device")
local VerticalSpan    = require("ui/widget/verticalspan")
local Screen          = Device.screen
local _               = require("infra/sui_i18n").translate
local N_              = require("infra/sui_i18n").ngettext
local Text            = require("infra/sui_text")
local UI              = require("infra/sui_core")
local DateNames       = require("infra/sui_datenames")
local BookStats       = require("infra/stats/sui_stats_book")
local Days            = require("infra/stats/sui_stats_days")
local Ledger          = require("infra/stats/sui_stats_ledger")
local Frames          = require("screens/insights/sui_insights_frames")
local BookStatsWindow = require("screens/stats/sui_book_stats_window")

local DayScreen = {}

local function fmtDay(day)
    local t = os.date("*t", Days.noon(day))
    return (_("{weekday}, {day} {month} {year}"):gsub("{([%w_]+)}", {
        weekday = DateNames.weekdayFull()[t.wday],
        day     = tostring(t.day),
        month   = DateNames.monthFull()[t.month],
        year    = tostring(t.year),
    }))
end

local function openBook(ctx, book)
    local filepath = BookStats.filepathOf(book.md5)
    if not filepath then
        UI.Notify.toast(_("The file of this book was not found."))
        return
    end
    local descriptor = BookStatsWindow.bookFor(filepath)
    local stats, err = BookStats.fetchDetail(descriptor)
    if not stats then
        UI.Notify.toast(err or _("No statistics found for this book."))
        return
    end
    ctx.push("day_book", { book = descriptor, stats = stats })
end

local function bookRow(SUIWindow, ctx, book)
    local pages = string.format(N_("%d page", "%d pages", book.pages), book.pages)
    return SUIWindow.ListRow{
        inner_w      = ctx.inner_w,
        title        = book.title ~= "" and book.title or _("Unknown"),
        subtitle     = book.authors ~= "" and book.authors .. " · " .. pages or pages,
        right_value  = Text.formatDuration(book.secs),
        show_chevron = true,
        separator    = true,
        on_tap       = function() openBook(ctx, book) end,
    }
end

-- The ledger's days and the books of the day on display are kept in the params
-- of the screen, so a repaint reads nothing again.
local function buildDay(ctx)
    local SUIWindow = require("engines/sui_window")
    local SZ, inner_w = ctx.SZ, ctx.inner_w
    local p = ctx.current().params
    if not p.list then
        local ledger = Ledger.get()
        p.list = ledger and ledger.list or {}
    end
    local entry = Days.entry(p.list, p.day)
    if p.books_day ~= p.day then
        p.books, p.books_day = entry and BookStats.fetchDay(entry) or {}, p.day
    end

    local prev, nxt = Days.adjacent(p.list, p.day)
    local function goTo(day)
        p.day = day
        ctx.repaint()
    end
    local gap = SZ(Screen:scaleBySize(12))
    local items = {
        VerticalSpan:new{ width = gap },
        SUIWindow.PeriodHeader{
            inner_w      = inner_w,
            label        = fmtDay(p.day),
            compact      = true,
            prev_enabled = prev ~= nil,
            next_enabled = nxt ~= nil,
            on_prev      = function() goTo(prev) end,
            on_next      = function() goTo(nxt) end,
        },
        VerticalSpan:new{ width = gap },
        Frames.tiles{ w = Frames.cardWidth(inner_w), SZ = SZ, items = {
            { icon = "clock", label = _("Total time"), value = Text.formatDuration(entry and entry.secs or 0) },
            { icon = "page",  label = _("Pages read"), value = tostring(entry and entry.pages or 0) },
        } },
        VerticalSpan:new{ width = gap },
    }
    for _i, book in ipairs(p.books) do items[#items + 1] = bookRow(SUIWindow, ctx, book) end
    if #p.books == 0 then
        items[#items + 1] = SUIWindow.ListRow{
            inner_w = inner_w, title = _("No reading on this day"), dim_only = true,
        }
    end
    return items
end

local function buildBook(ctx)
    local p = ctx.current().params
    return BookStatsWindow.buildScreen(ctx, p.book, p.stats)
end

DayScreen.screens = { day = buildDay, day_book = buildBook }
DayScreen.titles  = { day = _("Day"), day_book = _("Book Statistics") }

return DayScreen
