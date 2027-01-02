-- sui_celebration.lua — Simple UI
-- Streak achievements of the Critter module: a streak longer than any before it
-- (record) or of a round length (milestone), celebrated once, on the day of
-- reading that reached it.

local SUISettings = require("infra/sui_store")
local Clock       = require("infra/stats/sui_stats_clock")

local Celebration = {}

-- Longest streak already celebrated, shared by every screen.
local BEST_STREAK_KEY = "simpleui_critter_best_streak"
local BEST_DAY_KEY    = "simpleui_critter_best_streak_day"
local CELEBRATED_KEY  = "simpleui_critter_celebrated"   -- token of the last achievement shown

-- A streak is a record from this length on, and a milestone at these lengths.
local MIN_RECORD_STREAK = 3
local MILESTONES = { [7] = true, [14] = true, [30] = true, [50] = true, [100] = true, [365] = true }

-- True on the day `streak` beat the longest streak of the reading history
-- (`longest`, which includes the current run). The first longest streak seen
-- only sets the mark; the one already celebrated and the day it was reached
-- are remembered. Without reading today (`today_secs`) a longer streak was
-- reached on a day before.
function Celebration.trackRecord(streak, longest, today_secs)
    if not (streak and longest) then return false end
    local today = Clock.today()
    local best = tonumber(SUISettings:get(BEST_STREAK_KEY))
    if best == nil or longest < best then
        SUISettings:setNoFlush(BEST_STREAK_KEY, longest)
        return false
    end
    if longest > best then
        SUISettings:setNoFlush(BEST_STREAK_KEY, longest)
        if streak < longest or (today_secs or 0) <= 0 then return false end
        SUISettings:setNoFlush(BEST_DAY_KEY, today)
        return streak >= MIN_RECORD_STREAK
    end
    return streak == longest and streak >= MIN_RECORD_STREAK and SUISettings:get(BEST_DAY_KEY) == today
end

-- Whether today's reading (`today_secs`) brought `streak` to a round length:
-- before it the streak is still that of the day before.
function Celebration.isMilestone(streak, today_secs)
    return streak ~= nil and MILESTONES[streak] == true and (today_secs or 0) > 0
end

-- Token of the achievement (streak record or milestone) the critter has still
-- to celebrate today, nil when there is none, it was already shown or the
-- figures may be those of the day before.
function Celebration.due(facts)
    if not facts.stats_fresh then return nil end
    local kind = (facts.streak_record and "record") or (facts.streak_milestone and "milestone")
    if not kind then return nil end
    local token = table.concat({ Clock.today(), kind, facts.streak }, ":")
    if SUISettings:get(CELEBRATED_KEY) == token then return nil end
    return token
end

-- Marks the achievement of `token` as celebrated.
function Celebration.shown(token)
    SUISettings:setNoFlush(CELEBRATED_KEY, token)
end

return Celebration
