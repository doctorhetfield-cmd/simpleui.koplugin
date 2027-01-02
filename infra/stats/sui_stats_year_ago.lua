-- sui_stats_year_ago.lua — Simple UI (Stats)
-- The week around today's date one year back: date arithmetic only.
--
--   YearAgo.window(now) -> from_ts, to_ts
--     now       Clock.now() (infra/stats/sui_stats_clock)
--     from_ts   start of the day three days before the date a year ago
--     to_ts     start of the day four days after it (exclusive)
--     29 February counts as 28 February of the year before.

local Clock = require("infra/stats/sui_stats_clock")

local YearAgo = {}

local DAYS_BEFORE = 3
local DAYS_AFTER  = 4

function YearAgo.window(now)
    local t = os.date("*t", now)
    local day = (t.month == 2 and t.day == 29) and 28 or t.day
    local function at(offset)
        return Clock.dayStart(t.year - 1, t.month, day + offset)
    end
    return at(-DAYS_BEFORE), at(DAYS_AFTER)
end

return YearAgo
