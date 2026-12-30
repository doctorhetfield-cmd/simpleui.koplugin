-- sui_stats_common.lua — Simple UI
-- Helpers shared by the book statistics windows: date formatting, sidecar
-- summary writes and the date range card.

local Device          = require("device")
local Font            = require("ui/font")
local RoundedFrame    = require("infra/sui_backdrop").RoundedFrame
local Geom            = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local TextWidget      = require("ui/widget/textwidget")
local Screen          = Device.screen
local _               = require("infra/sui_i18n").translate
local SUIStyle        = require("features/sui_style")
local UI              = require("infra/sui_core")
local CenterContainer = require("ui/widget/container/centercontainer")

local Common = {}

local _MONTH_ABBR
local function _monthAbbr()
    if not _MONTH_ABBR then
        _MONTH_ABBR = {
            _("jan"), _("feb"), _("mar"), _("apr"), _("may"), _("jun"),
            _("jul"), _("aug"), _("sep"), _("oct"), _("nov"), _("dec"),
        }
    end
    return _MONTH_ABBR
end

local function _parseDate(val)
    if not val then return nil end
    local y, m, d
    if type(val) == "string" then
        y, m, d = val:match("^(%d%d%d%d)-(%d%d)-(%d%d)")
        y, m, d = tonumber(y), tonumber(m), tonumber(d)
    elseif type(val) == "number" then
        local t = os.date("*t", val)
        if t then y, m, d = t.year, t.month, t.day end
    end
    if y and m and d then return { y = y, m = m, d = d } end
    return nil
end

local function _fmtDateRange(start_ts, finish_str)
    local abbr = _monthAbbr()
    local sf   = _parseDate(finish_str)
    local ss   = _parseDate(start_ts)
    if not sf then return "\xe2\x80\x93" end
    local finish_part = string.format("%02d %s %d", sf.d, abbr[sf.m] or "?", sf.y)
    if not ss then return finish_part end
    if ss.y == sf.y then
        return string.format("%02d %s \xe2\x80\x93 %s", ss.d, abbr[ss.m] or "?", finish_part)
    else
        return string.format("%02d %s %d \xe2\x80\x93 %s",
            ss.d, abbr[ss.m] or "?", ss.y, finish_part)
    end
end

-- Formats a "YYYY-MM-DD" stamp as a short date, and a "YYYY" stamp as is.
local function _fmtStamp(stamp)
    local date = _parseDate(stamp)
    if not date then return stamp end
    return string.format("%02d %s %d", date.d, _monthAbbr()[date.m] or "?", date.y)
end

-- Date range of a finished book for the list: a manually entered book may
-- carry either stamp, or only a year.
local function _fmtBookRange(book, start_dates)
    if book.manual then
        if book.date_started and book.date_finished then
            return _fmtStamp(book.date_started) .. " \xe2\x80\x93 " .. _fmtStamp(book.date_finished)
        end
        if book.date_finished then return _fmtStamp(book.date_finished) end
        return string.format(_("Started %s"), _fmtStamp(book.date_started))
    end
    -- Preserved books have no file to read dates from; show the year only.
    if not book.filepath then return book.year and tostring(book.year) end
    return _fmtDateRange(start_dates[book.filepath], book.date_finished)
end

-- Validates a YYYY-MM-DD string; returns true if the date is well-formed.
local function _isValidDateStr(s)
    local _year, month = require("infra/stats/sui_stats_finished").parseStamp(s)
    return month ~= nil
end

-- Settings object of `filepath`: the reader's live one when the book is open
-- there (newer than the sidecar on disk, and written back on close), else one
-- opened from the sidecar. Returns it and whether it is the live one, or nil.
local function _openBookSettings(filepath)
    local ReaderUI = package.loaded["apps/reader/readerui"]
    local ui       = ReaderUI and ReaderUI.instance
    if ui and ui.doc_settings and ui.document and ui.document.file == filepath then
        return ui.doc_settings, true
    end
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if not ok_ds then return nil end
    local ok_open, ds = pcall(DocSettings.open, DocSettings, filepath)
    if not ok_open or not ds then return nil end
    return ds, false
end

-- Brings the library in line with a status written to the sidecar: the cached
-- status it sorts by, then its listing.
local function _syncLibraryStatus(filepath, status)
    require("ui/widget/booklist").setBookInfoCacheProperty(filepath, "status", status)
    require("infra/patches/sui_nav_state").relistWhenExposed()
end

-- Applies `mutate(summary)` to the summary of `filepath` and flushes it,
-- unless `mutate` returns false (nothing to change). The stats provider is
-- then told the book changed, so the counts, the ledger and the screens
-- follow the edit.
local function _updateSummary(filepath, mutate)
    if not filepath then return false end
    local ds, live = _openBookSettings(filepath)
    if not ds then return false end

    local summary = ds:readSetting("summary") or {}
    local old_status = summary.status
    if mutate(summary) ~= false then
        ds:saveSetting("summary", summary)
        ds:flush()
    end
    if summary.status ~= old_status then _syncLibraryStatus(filepath, summary.status) end

    local Finished = package.loaded["infra/stats/sui_stats_finished"]
    if Finished then
        Finished.bookChanged(filepath, { doc_settings = live and ds or nil })
    end
    return true
end

-- Sets the completion date and marks the book complete.
local function _writeSummaryModified(filepath, date_str)
    if not _isValidDateStr(date_str) then return false end
    return _updateSummary(filepath, function(summary)
        summary.modified      = date_str
        summary.date_finished = date_str
        summary.status        = "complete"
    end)
end

-- Sets the start date. SimpleUI-only field; KOReader ignores unknown sidecar keys.
local function _writeSummaryStarted(filepath, date_str)
    if not _isValidDateStr(date_str) then return false end
    return _updateSummary(filepath, function(summary)
        summary.date_started = date_str
    end)
end

-- Rebuilds the screens on display after an edit made from a window over them.
local function _refreshShownScreens()
    local Finished = package.loaded["infra/stats/sui_stats_finished"]
    if Finished then Finished.refreshShownScreens() end
end

local function _writeSummaryExclude(filepath, excluded)
    local ok = _updateSummary(filepath, function(summary)
        summary.exclude_from_goals = excluded and true or nil
    end)
    if ok then _refreshShownScreens() end
    return ok
end

-- Sets the book's status (nil for none) the way KOReader's status buttons do.
-- `drop_completion` also removes the completion date.
local function _setBookStatus(filepath, status, drop_completion)
    if not filepath then return false end
    local ds, live = _openBookSettings(filepath)
    if not ds then return false end

    local summary = ds:readSetting("summary") or {}
    summary.status = status
    if drop_completion then summary.date_finished = nil end
    require("apps/filemanager/filemanagerutil").saveSummary(ds, summary)
    _syncLibraryStatus(filepath, status)

    local Finished = package.loaded["infra/stats/sui_stats_finished"]
    if Finished then
        Finished.bookChanged(filepath, { doc_settings = live and ds or nil, status_changed = true })
    end
    return true
end

-- Sets the book's status to "reading", so it leaves the finished books.
local function _markBookReading(filepath)
    local ok = _setBookStatus(filepath, "reading")
    if ok then _refreshShownScreens() end
    return ok
end

-- Removes keys from the summary (used by the Reset button to revert to the
-- DB-derived fallback).
local function _deleteSummaryFields(filepath, ...)
    local keys = { ... }
    return _updateSummary(filepath, function(summary)
        local changed = false
        for _, key in ipairs(keys) do
            if summary[key] ~= nil then
                summary[key] = nil
                changed      = true
            end
        end
        return changed
    end)
end

-- Builds a date range card with independently tappable start/end halves.
--
-- Parameters:
--   inner_w           – full inner width
--   PAD_H             – horizontal padding (passed in to match caller's layout)
--   date_start_str    – string to display on the left  (YYYY-MM-DD or "–")
--   date_end_str      – string to display on the right (YYYY-MM-DD or "–")
--   original_start_str – DB-derived fallback for start (shown on Reset)
--   original_end_str   – DB-derived fallback for end   (shown on Reset)
--   filepath          – used for sidecar writes; if nil the card is read-only
--   on_start_saved    – function(new_date) called after a valid start edit or reset
--   on_end_saved      – function(new_date) called after a valid end edit or reset
--   reset_status      – status the book had before it got an end date, restored
--                       when the end date is reset to none (original_end_str "–")
--   tapable           – function(widget, handlers, dimen) of the window, which
--                       makes a widget a tap and D-pad target
--
-- Returns a FrameContainer with each date half its own tap and D-pad target,
-- which opens the text prompt with Cancel / Reset / Save.
-- SZ is threaded in by the caller (ctx.SZ) since this is a standalone helper,
-- not itself a screen builder with ctx in scope; falls back to UI.SZ if ever
-- called without one (identical value during a synchronous window build).
local function _makeDateCard(inner_w, PAD_H,
                             date_start_str, date_end_str,
                             original_start_str, original_end_str,
                             filepath,
                             on_start_saved, on_end_saved, SZ, reset_status, tapable)
    SZ = SZ or UI.SZ
    local face_date  = Font:getFace(SUIStyle.FACE_REGULAR, SZ(SUIStyle.FS_BODY))
    local face_arrow = Font:getFace(SUIStyle.FACE_ICONS,   SZ(SUIStyle.FS_BODY))
    local CLR_BLACK  = SUIStyle.COLOR.text_primary
    local ARROW      = SUIStyle.icon("arrow_right")
    local date_inner = inner_w - 2 * PAD_H
    local date_third = math.floor(date_inner / 3)
    local date_row_h = SZ(Screen:scaleBySize(24))

    -- Helper: open a prompt for a single date field.
    -- delete_fn  – called with filepath on Reset to remove the sidecar field
    -- original   – the DB fallback value passed to on_saved after a reset
    -- has_custom – true when the displayed value came from the sidecar (not DB)
    local function openDateDialog(title, current, write_fn, delete_fn,
                                  original, has_custom, on_saved)
        local format_error = _("Please enter a date in YYYY-MM-DD format.")
        require("features/dialogs/sui_dialogs").prompt{
            title       = title,
            value       = current or os.date("%Y-%m-%d"),
            hint        = "YYYY-MM-DD",
            ok_text     = _("Save"),
            empty_error = format_error,
            validate    = function(text)
                if not _isValidDateStr(text) then return format_error end
            end,
            on_submit   = function(text)
                if write_fn(filepath, text) then
                    on_saved(text)
                    _refreshShownScreens()
                end
            end,
            buttons     = {
                {
                    text     = _("Reset"),
                    enabled  = has_custom,
                    callback = function()
                        delete_fn(filepath)
                        on_saved(original)
                        _refreshShownScreens()
                    end,
                },
            },
        }
    end

    -- Build each of the three columns.  Start/end are tappable when filepath
    -- is set; the arrow column is always passive.
    local function makeSideTappable(display_str, title_str, write_fn,
                                    delete_fn, original_str, on_saved_cb)
        local tw = TextWidget:new{
            text    = display_str,
            face    = face_date,
            fgcolor = CLR_BLACK,
        }
        local cc = CenterContainer:new{
            dimen = Geom:new{ w = date_third, h = date_row_h },
            tw,
        }
        if not filepath then return cc end
        -- has_custom: the displayed value differs from the DB fallback, meaning
        -- a sidecar value is in effect and Reset makes sense.
        local has_custom = (display_str ~= original_str)
        return tapable(cc, {
            on_tap = function()
                openDateDialog(title_str, display_str, write_fn, delete_fn,
                               original_str, has_custom, on_saved_cb)
            end,
        }, Geom:new{ w = date_third, h = date_row_h })
    end

    local start_widget = makeSideTappable(
        date_start_str, _("Date started"),
        _writeSummaryStarted,
        function(fp) _deleteSummaryFields(fp, "date_started") end,
        original_start_str,
        on_start_saved)

    local end_widget = makeSideTappable(
        date_end_str, _("Date finished"),
        _writeSummaryModified,
        -- A finished book keeps a completion date on Reset: the one the card
        -- falls back to, so the book stays in its year's finished books. A book
        -- that was not finished returns to its status, without a completion date.
        function(fp)
            if _isValidDateStr(original_end_str) then
                _writeSummaryModified(fp, original_end_str)
            else
                _setBookStatus(fp, reset_status, true)
            end
        end,
        original_end_str,
        on_end_saved)

    return RoundedFrame:new{
        bordersize     = 0,
        radius         = SZ(Screen:scaleBySize(12)),
        background     = SUIStyle.COLOR.surface_flat,
        padding_top    = SZ(Screen:scaleBySize(14)),
        padding_bottom = SZ(Screen:scaleBySize(14)),
        padding_left   = PAD_H,
        padding_right  = PAD_H,
        HorizontalGroup:new{
            align = "center",
            start_widget,
            CenterContainer:new{
                dimen = Geom:new{ w = date_inner - 2 * date_third, h = date_row_h },
                UI.makeAccentText({ text = ARROW, face = face_arrow }, CLR_BLACK),
            },
            end_widget,
        },
    }
end

-- Year-dropdown options covering min_year..max_year, newest first.
local function _yearOptions(min_year, max_year)
    local options = {}
    for year = max_year, min_year, -1 do
        options[#options + 1] = { value = year, text = tostring(year) }
    end
    return options
end

Common.fmtDateRange          = _fmtDateRange
Common.fmtBookRange          = _fmtBookRange
Common.openBookSettings      = _openBookSettings
Common.writeSummaryExclude   = _writeSummaryExclude
Common.markBookReading       = _markBookReading
Common.makeDateCard          = _makeDateCard
Common.yearOptions           = _yearOptions

return Common
