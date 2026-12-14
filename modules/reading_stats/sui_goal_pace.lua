-- sui_goal_pace.lua — Simple UI (Reading Stats)
-- Goal pace arithmetic: pure, no UI, settings or strings.
--
--   GoalPace.year(done, goal, now) -> { done, goal, expected, ahead, left, met } | nil
--     expected   goal share the year's date calls for (float)
--     ahead      done minus the rounded expected; negative = behind
--   GoalPace.period(done, goal, elapsed) -> { done, goal, frac, left, met, mark } | nil
--     elapsed    share of the period already gone (0..1), nil = no mark
--     mark       the goal amount expected by now, nil without `elapsed`
--   GoalPace.monthElapsed(now) -> share of the month already gone (0..1)
--   Both return nil when there is no goal (goal <= 0).

local GoalPace = {}

function GoalPace.year(done, goal, now)
    if goal <= 0 then return nil end
    local t = os.date("*t", now)
    local days_in_year = os.date("*t", os.time{ year = t.year, month = 12, day = 31, hour = 12 }).yday
    local expected = goal * t.yday / days_in_year
    return {
        done = done, goal = goal, expected = expected,
        ahead = done - math.floor(expected + 0.5),
        left = math.max(0, goal - done),
        met = done >= goal,
    }
end

function GoalPace.period(done, goal, elapsed)
    if goal <= 0 then return nil end
    return {
        done = done, goal = goal,
        frac = math.min(1, done / goal),
        left = math.max(0, goal - done),
        met = done >= goal,
        mark = elapsed and goal * elapsed or nil,
    }
end

function GoalPace.monthElapsed(now)
    local t = os.date("*t", now)
    local days = os.date("*t", os.time{ year = t.year, month = t.month + 1, day = 0, hour = 12 }).day
    return (t.day - 1 + (t.hour * 3600 + t.min * 60 + t.sec) / 86400) / days
end

return GoalPace
