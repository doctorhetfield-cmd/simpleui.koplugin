-- sui_stats_year_ago.lua — Simple UI (Stats)
-- The week around today's date one year back: pure date arithmetic.
--
--   YearAgo.window(now) -> from_ts, to_ts
--     from_ts   00:00 three days before the date a year ago
--     to_ts     00:00 four days after it (exclusive)
--     29 February counts as 28 February of the year before.

local YearAgo = {}

local DAYS_BEFORE = 3
local DAYS_AFTER  = 4

function YearAgo.window(now)
    local t = os.date("*t", now)
    local day = (t.month == 2 and t.day == 29) and 28 or t.day
    local function at(offset)
        return os.time{ year = t.year - 1, month = t.month, day = day + offset, hour = 0 }
    end
    return at(-DAYS_BEFORE), at(DAYS_AFTER)
end

return YearAgo
