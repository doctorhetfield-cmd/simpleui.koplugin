-- sui_wifi.lua — Simple UI
-- Wi-Fi indicator state and the Wi-Fi quick action toggle. Single owner of
-- the optimistic state shown right after a toggle, before the device
-- reports the change.
local UIManager = require("ui/uimanager")
local Device    = require("device")
local logger    = require("logger")
local _         = require("infra/sui_i18n").translate
local UI        = require("infra/sui_core")

local M = {}

-- nil = report the real state; true/false = state shown after a toggle.
local _hint = nil
-- Counts network events, so a toggle knows when one already refreshed.
local _events = 0
local _available = nil
local _NetworkMgr = nil

local function getNetworkMgr()
    if not _NetworkMgr then
        local ok, nm = pcall(require, "ui/network/manager")
        if ok and nm then _NetworkMgr = nm end
    end
    return _NetworkMgr
end

function M.isAvailable()
    if _available == nil then
        local ok, v = pcall(function() return Device:hasWifiToggle() end)
        _available = ok and v == true
    end
    return _available
end

function M.isOn()
    if _hint ~= nil then return _hint == true end
    if not M.isAvailable() then return false end
    local NetworkMgr = getNetworkMgr()
    if not NetworkMgr then return false end
    local ok, on = pcall(function() return NetworkMgr:isWifiOn() end)
    return ok and on == true
end

-- True when Wi-Fi is on and the device has a network address. isOn() only
-- tells that the radio is on, which is also the case when no network was
-- joined after a resume. Reports "connected" when the state can't be read.
-- on: a known isOn() result, so it is not read again.
function M.isConnected(on)
    if on == nil then on = M.isOn() end
    if not on then return false end
    if _hint ~= nil then return true end
    local ok, connected = pcall(function() return getNetworkMgr():isConnected() end)
    return not ok or connected == true
end

-- Refreshes the topbar when it shows Wi-Fi.
local function _refreshTopbar(plugin)
    local ok_tb, Topbar = pcall(require, "screens/sui_topbar")
    if not (ok_tb and Topbar) then return end
    local cfg = require("infra/sui_config").getTopbarConfig()
    if (cfg.side["wifi"] or "hidden") ~= "hidden" then
        pcall(function() Topbar.refresh(plugin) end)
    end
end

-- Rebuilds every Wi-Fi indicator. After a toggle: bottom bars, the topbar
-- (when it shows Wi-Fi) and the live screens. After a network event: the
-- bottom bars only while the reader is open, otherwise also the live screens.
local function _refresh(plugin, from_toggle)
    if not plugin then return end
    local RUI = package.loaded["apps/reader/readerui"]
    plugin:_rebuildAllNavbars()
    if from_toggle then
        _refreshTopbar(plugin)
    elseif RUI and RUI.instance then
        return
    end
    -- Quick action icons are baked into ImageWidgets: rebuild whichever
    -- screen is live (Homescreen or a Custom Screen).
    local ScreenEngine = package.loaded["engines/sui_screen_engine"]
    if ScreenEngine then
        pcall(function() ScreenEngine.refreshAllLiveImmediate(false) end)
    end
end

-- Keeps the "on" hint only while KOReader's connectivity check runs; when it
-- ends without a network event (timeout), shows the real state.
local function _watch()
    if _hint == nil then return end
    local NetworkMgr = getNetworkMgr()
    if NetworkMgr and NetworkMgr.pending_connectivity_check == true then
        UIManager:scheduleIn(1, _watch)
        return
    end
    _hint = nil
    local on = M.isOn()
    -- Nothing to redraw when the real state matches what was shown.
    if on and M.isConnected(true) then return end
    -- The instance tapped may be gone by now (FM closed for a book).
    local plugin = UI.getLivePlugin()
    -- While suspended the screens are restored on resume.
    if not plugin or plugin._simpleui_suspended then return end
    -- On but not connected: only the topbar shows the link state.
    if on then
        _refreshTopbar(plugin)
    else
        _refresh(plugin, false)
    end
end

local function _stopWatch()
    UIManager:unschedule(_watch)
end

-- Toggles Wi-Fi and shows the expected state on every indicator at once.
function M.toggle(plugin)
    if not M.isAvailable() then
        UI.Notify.toast(_("WiFi not available on this device."), 2)
        return
    end
    local NetworkMgr = getNetworkMgr()
    if not NetworkMgr then
        UI.Notify.toast(_("Network manager unavailable."), 2)
        return
    end
    local ok_state, wifi_on = pcall(function() return NetworkMgr:isWifiOn() end)
    if not ok_state then wifi_on = false end
    _stopWatch()
    local events_before = _events
    -- Same calls as KOReader's own toggle: they send the network events and
    -- keep "Restore Wi-Fi connection on resume" in step.
    if wifi_on then
        _hint = false
        pcall(function() NetworkMgr:disableWifi(nil, true) end)
        UI.Notify.toast(_("Wi-Fi off"), 1)
    else
        _hint = true
        local ok_on, result = pcall(function() return NetworkMgr:enableWifi(nil, true) end)
        if not ok_on then
            logger.warn("simpleui: Wi-Fi turn-on error:", tostring(result))
        end
        if not ok_on or result == false then
            _hint = nil
        elseif NetworkMgr.pending_connectivity_check == true then
            UIManager:scheduleIn(1, _watch)
        else
            -- No attempt in flight (e.g. the network list was dismissed).
            _hint = nil
        end
    end
    -- An event during the call has already refreshed the indicators.
    if _events == events_before then _refresh(plugin, true) end
end

-- Network event from KOReader: drop the hint and refresh the indicators
-- (while suspended the screens are restored on resume).
function M.onNetworkEvent(plugin)
    _stopWatch()
    _hint = nil
    _events = _events + 1
    if plugin and plugin._simpleui_suspended then return end
    _refresh(plugin, false)
end

return M
