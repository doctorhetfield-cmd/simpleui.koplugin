-- sui_goals.lua — Simple UI
-- Single source of truth for the reading goals: storage keys, defaults,
-- value ranges, edit dialogs and the settings menu entries.
--
-- Every goal is declared once in SPECS; getters, setters, dialogs, menu rows
-- and the persisted key list are all derived from that table.
--
-- Values are stored in the unit the consumers need (books, or seconds for
-- time goals) and edited in the unit shown to the user (books, hours,
-- minutes). Goals.get() returns the stored value; Goals.getUnits() and
-- Goals.setUnits() work in the edit unit.
--
-- Public API:
--   Goals.IDS                          ordered goal ids
--   Goals.KEYS                         ordered persisted settings keys
--   Goals.label(id)                    translated goal name
--   Goals.get(id)                      stored value (books or seconds)
--   Goals.getUnits(id)                 value in the edit unit
--   Goals.setUnits(id, units)          persists, then refreshes dependents
--   Goals.showDialog(id, on_confirm)   spin dialog bound to the goal
--   Goals.statusText(id, pace)         progress against the pace (GoalPace) in
--                                      words, nil without a goal
--   Goals.makeMenuItems()              one stepper row per goal

local SUISettings = require("infra/sui_store")
local _           = require("infra/sui_i18n").translate
local N_          = require("infra/sui_i18n").ngettext
local T           = require("ffi/util").template

local Goals = {}

local function _year() return os.date("%Y") end

-- Fields:
--   key        persisted settings key
--   default    value when never set (stored unit)
--   max        upper bound in the edit unit
--   step       dialog step in the edit unit (default 1)
--   unit_secs  seconds per edit unit; absent for plain counts
--   unit       suffix shown after the value
--   label      menu row text
--   title/info dialog texts
--   to_go      text of the amount still to read (stored unit); absent for
--              the annual goal, which tells its pace instead
local SPECS = {
    annual = {
        key     = "simpleui_reading_goal",
        default = 12,   -- one book a month
        max     = 365,
        value_label = function(n)
            return string.format(N_("%d book", "%d books", n), n)
        end,
        label   = function() return _("Annual Goal") end,
        title   = function() return _("Annual Reading Goal") end,
        info    = function() return string.format(_("Books to read in %s:"), _year()) end,
    },
    monthly = {
        key       = "simpleui_monthly_reading_goal_secs",
        default   = 0,
        max       = 350,
        unit_secs = 3600,
        unit      = _(" hr"),
        label     = function() return _("Monthly Goal") end,
        title     = function() return _("Monthly Reading Goal") end,
        info      = function() return _("Hours per month:") end,
        to_go     = function(left) return T(_("%1 to go"), require("infra/sui_text").formatDuration(left)) end,
    },
    daily = {
        key       = "simpleui_daily_reading_goal_secs",
        default   = 0,
        max       = 720,
        step      = 5,
        unit_secs = 60,
        unit      = _(" min"),
        label     = function() return _("Daily Goal") end,
        title     = function() return _("Daily Reading Goal") end,
        info      = function() return _("Minutes per day:") end,
        to_go     = function(left) return T(_("%1 to go"), require("infra/sui_text").formatDuration(left)) end,
    },
    pages_daily = {
        key     = "simpleui_daily_pages_goal",
        default = 0,
        max     = 1000,
        step    = 5,
        unit    = _(" pages"),
        label   = function() return _("Daily Pages Goal") end,
        title   = function() return _("Daily Pages Goal") end,
        info    = function() return _("Pages per day:") end,
        to_go   = function(left) return T(N_("%1 page to go", "%1 pages to go", left), left) end,
    },
    days_weekly = {
        key     = "simpleui_weekly_days_goal",
        default = 0,
        max     = 7,
        unit    = _(" days"),
        label   = function() return _("Weekly Days Goal") end,
        title   = function() return _("Weekly Days Goal") end,
        info    = function() return _("Days with reading per week:") end,
        to_go   = function(left) return T(N_("%1 day to go", "%1 days to go", left), left) end,
    },
}

Goals.IDS = { "annual", "monthly", "daily", "pages_daily", "days_weekly" }
Goals.KEYS = {}
for _i, id in ipairs(Goals.IDS) do Goals.KEYS[#Goals.KEYS + 1] = SPECS[id].key end

local function _spec(id)
    return assert(SPECS[id], "unknown reading goal: " .. tostring(id))
end

-- Drops the cached statistics and repaints the Home Screen.
local function _notifyChanged()
    local SP = package.loaded["infra/stats/sui_stats_provider"]
    if SP then SP.invalidate() end
    local SE = package.loaded["engines/sui_screen_engine"]
    if SE then SE.refreshAllLiveImmediate(false) end
end

function Goals.label(id)
    return _spec(id).label()
end

function Goals.get(id)
    local spec = _spec(id)
    return tonumber(SUISettings:readSetting(spec.key)) or spec.default
end

function Goals.getUnits(id)
    return math.floor(Goals.get(id) / (_spec(id).unit_secs or 1))
end

function Goals.setUnits(id, units)
    local spec = _spec(id)
    SUISettings:saveSetting(spec.key, math.floor(units) * (spec.unit_secs or 1))
    _notifyChanged()
end

function Goals.showDialog(id, on_confirm)
    local spec = _spec(id)
    require("features/dialogs/sui_dialogs").spin{
        title    = spec.title(),
        info     = spec.info(),
        value    = Goals.getUnits(id),
        min      = 0,
        max      = spec.max,
        step     = spec.step or 1,
        ok_text  = _("Save"),
        on_apply = function(value)
            Goals.setUnits(id, value)
            if on_confirm then on_confirm() end
        end,
    }
end

function Goals.statusText(id, pace)
    if not pace then return nil end
    if pace.met then return _("Goal met") end
    local to_go = _spec(id).to_go
    if to_go then return to_go(pace.left) end
    local ahead = pace.ahead
    if ahead > 0 then
        return T(N_("%1 book ahead of pace", "%1 books ahead of pace", ahead), ahead)
    elseif ahead == 0 then
        return _("On pace")
    end
    return T(N_("%1 book behind pace", "%1 books behind pace", -ahead), -ahead)
end

--- One stepper row per goal, for the Stats settings menu.
function Goals.makeMenuItems()
    local Config = require("infra/sui_config")
    local items  = {}
    for _i, id in ipairs(Goals.IDS) do
        local spec = _spec(id)
        items[#items + 1] = Config.makeSpinItem{
            text_func   = spec.label,
            title       = spec.title(),
            info        = spec.info(),
            unit        = spec.unit,
            value_min   = 0,
            value_max   = spec.max,
            value_step  = spec.step,
            default_value = math.floor(spec.default / (spec.unit_secs or 1)),
            get         = function() return Goals.getUnits(id) end,
            set         = function(v) Goals.setUnits(id, v) end,
            value_func  = function()
                local n = Goals.getUnits(id)
                if spec.value_label then return spec.value_label(n) end
                return tostring(n) .. (spec.unit or "")
            end,
        }
    end
    return items
end

return Goals
