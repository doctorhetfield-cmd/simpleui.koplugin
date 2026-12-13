-- sui_finished_books_window.lua — Simple UI
-- Finished Books window: the books finished in a year, one year at a time,
-- and the statistics screen of each one.

local _               = require("infra/sui_i18n").translate
local N_              = require("infra/sui_i18n").ngettext
local SUIStyle        = require("features/sui_style")
local UI              = require("infra/sui_core")
local Common          = require("screens/stats/sui_stats_common")
local BookStats       = require("infra/stats/sui_stats_book")
local BookStatsWindow = require("screens/stats/sui_book_stats_window")

local M = {}

--- Lists finished books one year at a time, with a year selector.
--- opts: { initial_year = number (default: current year), on_back = function }
function M.show(opts)
    opts = opts or {}
    local SUIWindow   = require("engines/sui_window")
    local Finished    = require("infra/stats/sui_stats_finished")
    local ManualBooks = require("features/sui_manual_books")

    local selected_year = opts.initial_year or tonumber(os.date("%Y"))
    local min_year, max_year, books_by_year, start_dates, book_date_range

    -- Reads the finished books and derives everything the list shows from
    -- them. Returns how many there are.
    local function loadBooks()
        local all_books = Finished.getFinishedBooks()
        min_year, max_year = Finished.getFinishedYears()
        selected_year = math.max(min_year, math.min(selected_year, max_year))

        -- Books per completion year; each list keeps Finished.getFinishedBooks' newest-first order.
        books_by_year = {}
        for _i, book in ipairs(all_books) do
            if book.year then
                local list = books_by_year[book.year] or {}
                list[#list + 1] = book
                books_by_year[book.year] = list
            end
        end

        start_dates     = BookStats.fetchStartTimes(all_books)
        book_date_range = {}
        for _i, book in ipairs(all_books) do
            book_date_range[book.key] = Common.fmtBookRange(book, start_dates)
        end
        return #all_books
    end

    if loadBooks() == 0 then
        UI.Notify.toast(_("No books finished"))
        return
    end

    -- Returns a callback that re-reads the books and repaints `ctx`'s screen.
    local function reloaderFor(ctx)
        return function()
            loadBooks()
            ctx.repaint()
        end
    end

    -- Returns a callback that re-reads the books and returns to the screen
    -- below the current one.
    local function reloaderAndPopFor(ctx)
        return function()
            loadBooks()
            ctx.pop()
        end
    end

    local function openAddBookMenu(ctx)
        ctx.push("nested_menu", {
            title = ManualBooks.menuTitle(),
            items = ManualBooks.makeEntryItems(reloaderAndPopFor(ctx)),
        })
    end

    -- Action sheet of a book tracked from its file, or of one whose file is
    -- gone: goal exclusion, toggled in place, and removal from the finished
    -- books, confirmed once the sheet has closed.
    local function showBookActions(book, reload)
        local ActionSheet = require("engines/sui_action_sheet")
        local excluded    = book.exclude_from_goals and true or false
        local sheet, sections

        local function setExcluded(value)
            if book.filepath then
                Common.writeSummaryExclude(book.filepath, value)
            else
                Finished.setGoneBookExcluded(book.md5, value)
            end
            excluded = value
            reload()
            sheet:update{ sections = sections() }
        end

        local function remove()
            if book.filepath then
                if Common.markBookReading(book.filepath) then reload() end
            else
                Finished.removeGoneBook(book.md5)
                reload()
            end
        end

        function sections()
            return { ActionSheet.list{
                {
                    text     = _("Exclude from goals"),
                    sui_icon = "goal",
                    toggle   = excluded,
                    callback = function() setExcluded(not excluded) end,
                },
                {
                    text     = _("Remove from finished books"),
                    sui_icon = "delete",
                    callback = function()
                        sheet:close()
                        require("features/dialogs/sui_dialogs").confirm{
                            text        = book.filepath
                                and _("Remove this book from the finished books? Its status will be set to reading.")
                                or  _("Remove this book from the finished books? Its file is no longer on the device."),
                            ok_text     = _("Remove"),
                            cancel_text = _("Cancel"),
                            ok_callback = remove,
                        }
                    end,
                },
            } }
        end

        sheet = ActionSheet.show{
            name     = "sui_win_finished_book",
            sections = sections(),
        }
    end

    -- Subtitle of a book row: authors, completion dates, then the exclusion mark.
    local function bookSubtitle(book)
        local parts = {}
        if book.authors and book.authors ~= "" then parts[#parts + 1] = book.authors end
        parts[#parts + 1] = book_date_range[book.key]
        if book.exclude_from_goals then parts[#parts + 1] = _("Excluded") end
        return table.concat(parts, " · ")
    end

    local function buildListScreen(ctx)
        local inner_w = ctx.inner_w
        local rows = {}
        local reload = reloaderFor(ctx)
        for _i, book in ipairs(books_by_year[selected_year] or {}) do
            local row = {
                inner_w      = inner_w,
                title        = book.title,
                subtitle     = bookSubtitle(book),
                dim_only     = book.exclude_from_goals,
                show_chevron = book.filepath ~= nil or book.manual,
                separator    = true,
            }
            if book.count then
                -- Books entered as a plain number: one row standing for all of them.
                row.title       = _("Manual Yearly Count")
                row.subtitle    = nil
                row.right_value = string.format(N_("%d book", "%d books", book.count), book.count)
                row.on_tap      = function() ManualBooks.showCountDialog(book.year, reload) end
            elseif book.manual then
                row.on_tap = function() ManualBooks.showBookDialog(book, reload) end
            else
                row.delete_icon = "book_actions"
                row.on_delete = function() showBookActions(book, reload) end
                if book.filepath then
                    row.on_tap = function()
                        local d, err = BookStats.fetchDetail(book)
                        if not d then
                            UI.Notify.toast(err or _("Unknown error."))
                            return
                        end
                        ctx.push("book_stats", { book = book, stats = d })
                    end
                end
            end
            rows[#rows + 1] = SUIWindow.ListRow(row)
        end
        if #rows == 0 then
            rows[1] = SUIWindow.ListRow{
                inner_w  = inner_w,
                title    = string.format(_("No books finished in %s"), tostring(selected_year)),
                dim_only = true,
            }
        end
        return rows
    end

    -- Year selector and the add-book button, fixed above the list on every page.
    local function buildListHeader(ctx)
        return SUIWindow.ToolbarRow{
            inner_w = ctx.inner_w,
            left    = SUIWindow.PeriodDropdown{
                compact   = true,
                options   = Common.yearOptions(min_year, max_year),
                selected  = selected_year,
                on_select = function(year)
                    selected_year = year
                    ctx.repaint()
                end,
            },
            right   = SUIWindow.SquareButton{
                glyph  = SUIStyle.icon("add_book"),
                on_tap = function() openAddBookMenu(ctx) end,
            },
        }
    end

    local function titleFn()
        local count = Finished.countFinished(books_by_year[selected_year] or {})
        return string.format(N_("%d book read", "%d books read", count), count)
    end

    local screens = SUIWindow.makeSettingsScreens(buildListScreen)
    screens.book_stats = function(ctx)
        local p = ctx.current().params
        local book = p.book
        -- Keeps the list's start date and date range of the book in step with
        -- the dates edited on its statistics screen.
        local function onDateSaved(fp, which, new_date, date_end_str)
            if which == "start" then
                start_dates[fp] = new_date
                book_date_range[book.key] = Common.fmtDateRange(new_date, book.date_finished or date_end_str)
            else
                book_date_range[book.key] = Common.fmtDateRange(book.date_started or start_dates[fp], new_date)
            end
        end
        return BookStatsWindow.buildScreen(ctx, book, p.stats, { on_date_saved = onDateSaved })
    end

    local win = SUIWindow:new{
        name           = "sui_win_reading_history",
        icon           = "chart",
        on_back        = opts.on_back,
        title          = titleFn,
        screen_titles  = {
            nested_menu = function(ctx) return ctx.current().params.title end,
        },
        -- Matches the Settings window's height (SUIWindow's own default,
        -- 23/30 of portrait height), same as Reading Insights/Streak.
        height         = math.floor((select(2, UI.getPortraitDims())) * 23 / 30),
        -- Hosts each book's statistics screen, laid out to a whole page.
        fit_height     = true,
        position       = "bottom",
        navpager_mode  = require("infra/sui_config").isNavpagerEnabled(),
        screens        = screens,
        screen_headers = {
            __root__   = buildListHeader,
        },
    }
    win:show()
end

return M
