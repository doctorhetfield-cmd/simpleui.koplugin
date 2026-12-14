-- sui_projection.lua — Simple UI (Reading Stats)
-- Year projection of the books finished: pure arithmetic, no UI or settings.
--
--   Projection.of(ytd, recent, recent_days, now) -> { books, trend }
--     ytd          books finished this year
--     recent       books finished in the last `recent_days` days
--     now          the time (os.time())
--     books        books expected by the end of the year (never below ytd)
--     trend        "up", "down" or "steady": the recent pace against the
--                  year's so far; "steady" in the first `recent_days` days of
--                  the year

local Projection = {}

-- Share by which the recent pace must differ from the year's to be a trend.
local TREND_MARGIN = 0.15

function Projection.of(ytd, recent, recent_days, now)
    local t = os.date("*t", now)
    local days_in_year = os.date("*t", os.time{ year = t.year, month = 12, day = 31, hour = 12 }).yday
    local per_day = recent / recent_days
    local books = math.max(ytd, math.floor(ytd + per_day * (days_in_year - t.yday) + 0.5))

    local trend = "steady"
    if t.yday > recent_days then
        local year_pace = ytd / t.yday
        if per_day > year_pace * (1 + TREND_MARGIN) then
            trend = "up"
        elseif per_day < year_pace * (1 - TREND_MARGIN) then
            trend = "down"
        end
    end
    return { books = books, trend = trend }
end

return Projection
