-- sui_stats_clock.lua — Simple UI
-- Start of the day of the reading statistics, the one KOReader's calendar uses:
-- midnight, or the time set there when the calendar follows it. A time `t`
-- belongs to the local day of `t - shift`.
--
-- PUBLIC API
--   Clock.shift() → seconds from midnight to the start of the day
--   Clock.now() → timestamp whose os.date fields are those of the current day
--   Clock.today() → "YYYY-MM-DD"
--   Clock.key() → "YYYY-MM-DD@<shift>", key of the caches kept for a day
--   Clock.dayStart(y, m, d) → timestamp; d may fall outside the month
--   Clock.sqlDay(column) → SQL expression with the "YYYY-MM-DD" day of a column

local Clock = {}

-- `value` when it is a whole number from 0 to `max`, 0 without one, else nil.
local function field(value, max)
    if value == nil then return 0 end
    if type(value) == "number" and value >= 0 and value <= max and value % 1 == 0 then return value end
end

function Clock.shift()
    local settings = G_reader_settings and G_reader_settings:readSetting("statistics")
    if type(settings) ~= "table" or not settings.calendar_use_day_time_shift then return 0 end
    local hour = field(settings.calendar_day_start_hour, 23)
    local minute = field(settings.calendar_day_start_minute, 59)
    return hour and minute and hour * 3600 + minute * 60 or 0
end

function Clock.now()
    return os.time() - Clock.shift()
end

function Clock.today()
    return os.date("%Y-%m-%d", Clock.now())
end

function Clock.key()
    return string.format("%s@%d", Clock.today(), Clock.shift())
end

function Clock.dayStart(y, m, d)
    return os.time{ year = y, month = m, day = d, hour = 0 } + Clock.shift()
end

function Clock.sqlDay(column)
    return string.format("date(%s - %d, 'unixepoch', 'localtime')", column, Clock.shift())
end

return Clock
