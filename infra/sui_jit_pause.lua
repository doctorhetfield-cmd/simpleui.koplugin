-- sui_jit_pause.lua — Simple UI
-- Pauses LuaJIT's compiler while KOReader starts on the Home Screen. A start
-- runs most loops too few times to win back the time spent compiling them.

local M = {}

-- Seconds from the first turn of the event loop to the end of the pause, which
-- covers the first paint of the Home Screen and a quick visit to the library.
local PAUSE = 1

local _done = false

-- Pauses the compiler, once per session. Leaves it alone when the start goes
-- to another screen, or when it is already off. The pause is counted from the
-- event loop, not from this call: on a slow device the start itself takes longer.
function M.begin(jit, settings, UIManager)
    if _done then return end
    _done = true
    if settings:readSetting("start_with") ~= "homescreen_simpleui" or not jit.status() then return end
    jit.off()
    UIManager:nextTick(function()
        UIManager:scheduleIn(PAUSE, function() jit.on() end)
    end)
end

return M
