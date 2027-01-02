-- sui_stats_days.lua — Simple UI
-- Figures taken from the ledger's list of days (infra/stats/sui_stats_ledger):
-- entries { day = "YYYY-MM-DD", secs, ... }, oldest first. No database access.
--
-- PUBLIC API
--   Days.records(list) → { day, week, month }, by reading time; a tie keeps the
--       oldest one and a record is nil without any reading
--         day   = { day = "YYYY-MM-DD", secs }
--         week  = { from, to, secs }   Monday to Sunday, "YYYY-MM-DD"
--         month = { month = "YYYY-MM", secs }
--   Days.adjacent(list, day) → previous, next day with reading time, or nil
--   Days.entry(list, day) → entry | nil
--   Days.noon(day) → timestamp of the noon of a "YYYY-MM-DD" day

local Days = {}

-- Noon of the day `offset` days after `day`; noon is the same date whatever
-- the daylight saving time.
local function noon(day, offset)
    local y, m, d = day:match("^(%d+)-(%d+)-(%d+)$")
    return os.time{ year = tonumber(y), month = tonumber(m), day = tonumber(d) + (offset or 0), hour = 12 }
end

function Days.noon(day) return noon(day) end

-- Monday and Sunday of the week of `day`.
local function weekOf(day)
    local since_monday = (tonumber(os.date("%w", noon(day))) + 6) % 7
    return os.date("%Y-%m-%d", noon(day, -since_monday)), os.date("%Y-%m-%d", noon(day, 6 - since_monday))
end

function Days.records(list)
    local best = {}
    local week, month
    local function keep(key, candidate)
        if candidate.secs > (best[key] and best[key].secs or 0) then best[key] = candidate end
    end
    for _i, e in ipairs(list) do
        if e.secs > 0 then
            keep("day", { day = e.day, secs = e.secs })
            if not week or e.day > week.to then
                if week then keep("week", week) end
                local from, to = weekOf(e.day)
                week = { from = from, to = to, secs = 0 }
            end
            week.secs = week.secs + e.secs
            local ym = e.day:sub(1, 7)
            if not month or month.month ~= ym then
                if month then keep("month", month) end
                month = { month = ym, secs = 0 }
            end
            month.secs = month.secs + e.secs
        end
    end
    if week then keep("week", week) end
    if month then keep("month", month) end
    return best
end

function Days.adjacent(list, day)
    local prev
    for _i, e in ipairs(list) do
        if e.secs > 0 then
            if e.day > day then return prev, e.day end
            if e.day < day then prev = e.day end
        end
    end
    return prev, nil
end

function Days.entry(list, day)
    for _i, e in ipairs(list) do
        if e.day == day then return e end
    end
end

return Days
