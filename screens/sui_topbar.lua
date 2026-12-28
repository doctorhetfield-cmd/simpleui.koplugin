-- sui_topbar.lua — Simple UI
-- Status bar rendered at the top of the screen: clock, Wi-Fi, battery,
-- brightness, disk usage and RAM. Supports left/right item placement.

local FrameContainer  = require("ui/widget/container/framecontainer")
local CenterContainer = require("ui/widget/container/centercontainer")
local datetime        = require("datetime")
local LeftContainer   = require("ui/widget/container/leftcontainer")
local RightContainer  = require("ui/widget/container/rightcontainer")
local OverlapGroup    = require("ui/widget/overlapgroup")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local TextWidget      = require("ui/widget/textwidget")
local Geom            = require("ui/geometry")
local Font            = require("ui/font")
local Blitbuffer      = require("ffi/blitbuffer")
local UIManager       = require("ui/uimanager")
local Device          = require("device")
local Screen          = Device.screen
local logger          = require("logger")
local _ = require("infra/sui_i18n").translate

local Config      = require("infra/sui_config")
local SUISettings = require("infra/sui_store")
local Backdrop    = require("infra/sui_backdrop")
local SUIStyle    = require("features/sui_style")
local Accent      = require("infra/sui_accent")
local Bluetooth   = require("screens/sui_bluetooth")
local Wifi        = require("infra/sui_wifi")
local BatteryIcon = require("screens/sui_topbar_battery")
local Registry    = require("screens/sui_topbar_registry")

local M = {}

-- ---------------------------------------------------------------------------
-- Bar surface: tone, opacity and frame (see infra/sui_backdrop.lua). The
-- bar paints it itself across the full screen width.
-- ---------------------------------------------------------------------------
local function _getBarSurface()
    local ok, WP = pcall(require, "features/sui_wallpaper")
    if ok and WP then return WP.resolveBar("statusbar") end
    return Backdrop.resolveDefault("statusbar")
end

-- ---------------------------------------------------------------------------
-- Hardware capability flags — queried once per session, never change at runtime.
-- nil = not yet tested; true/false = result cached.
-- ---------------------------------------------------------------------------
local _hw_has_battery = nil

local function hwHasBattery()
    if _hw_has_battery == nil then
        local ok, v = pcall(function() return Device:hasBattery() end)
        _hw_has_battery = ok and v == true
    end
    return _hw_has_battery
end

-- True when the platform can report Bluetooth state.
function M.isBluetoothAvailable()
    return Bluetooth.isAvailable()
end

-- ---------------------------------------------------------------------------
-- Dimensions
-- ---------------------------------------------------------------------------

local _dim = {}

local function _cached(key, fn)
    if not _dim[key] then _dim[key] = fn() end
    return _dim[key]
end

-- Topbar scale factor — cached inside _dim so getTopbarSizePct() (a readSetting
-- call) is only paid once per invalidation cycle, regardless of how many
-- dimension functions call _getTopbarScale(). Mirrors the same fix applied to
-- _getNavbarScale() in sui_bottombar.lua.
local function _getTopbarScale()
    return _cached("topbar_scale", function()
        return Config.getTopbarSizePct() / 100
    end)
end

-- Lazy upvalue for sui_core — resolved on first use to avoid a circular
-- require at load time, but stored so that layout lookups never pay a
-- require() lookup after the first call.
local _Core
local function _getCore()
    _Core = _Core or require("infra/sui_core")
    return _Core
end

function M.TOPBAR_H()
    return _cached("topbar_h", function()
        return math.floor(SUIStyle.FS_TITLE * _getTopbarScale())  -- 22: line height base (FS_TITLE)
    end)
end
function M.TOPBAR_FS()
    return _cached("topbar_fs", function()
        return math.floor(SUIStyle.FS_BODY * _getTopbarScale())   -- 18: text size (FS_BODY)
    end)
end
function M.TOPBAR_CHEVRON_FS()
    return _cached("tb_chev_fs", function()
        return math.floor(44 * _getTopbarScale())
    end)
end
function M.TOPBAR_PAD_TOP()
    return _cached("tb_pad_top", function()
        return math.floor(Screen:scaleBySize(20) * _getTopbarScale())
    end)
end
function M.TOPBAR_PAD_BOT()
    return _cached("tb_pad_bot", function()
        return math.floor(Screen:scaleBySize(8) * _getTopbarScale())
    end)
end
function M.TOTAL_TOP_H()
    return M.TOPBAR_H() + M.TOPBAR_PAD_TOP() + M.TOPBAR_PAD_BOT()
end

-- ---------------------------------------------------------------------------
-- Slow-data caches — declared here so invalidateDimCache can reference them
-- ---------------------------------------------------------------------------

local _topbar_cfg_cache = nil   -- topbar config (invalidated on settings change)
local _topbar_disk_text = nil
local _topbar_disk_time = 0
local _topbar_ram_mb    = nil
local _topbar_ram_time  = 0

-- Cached result of "simpleui_topbar_enabled" setting.
-- This setting is read on every timer tick (shouldRunTimer) and on every
-- touch-zone registration. Caching it avoids repeated settings lookups on
-- the hot path. Invalidated by invalidateDimCache() on any settings change.
local _topbar_enabled_cache = nil
-- Set when the topbar hold zone takes a hold; its hold_release zone acts
-- only then. Module-level so every registered copy of the zones shares it.
local _topbar_hold_armed = false

-- Bumped whenever dimensions or configuration may have changed. It is part of
-- the bar shape (see resolveBar), so a bar built before the change is rebuilt
-- instead of having its labels updated in place.
local _layout_gen = 0

function M.invalidateDimCache()
    _dim = {}
    _layout_gen = _layout_gen + 1
    _topbar_enabled_cache = nil  -- settings may have changed
    _topbar_cfg_cache = nil  -- P5: settings may have changed, force re-read
    -- Also reset slow-data caches so they are refreshed on the next tick.
    _topbar_ram_mb    = nil
    _topbar_ram_time  = 0
    _topbar_disk_text = nil
    _topbar_disk_time = 0
    -- Hardware capability flags are session-stable, but reset them here so that
    -- a device state change gets a fresh read.
    _hw_has_battery = nil
    Bluetooth.reset()
end

-- ---------------------------------------------------------------------------
-- Topbar config cache — avoids re-parsing G_reader_settings on every minute-tick
-- ---------------------------------------------------------------------------

local function getTopbarConfigCached()
    if not _topbar_cfg_cache then
        _topbar_cfg_cache = Config.getTopbarConfig()
    end
    return _topbar_cfg_cache
end

function M.invalidateConfigCache()
    _topbar_cfg_cache = nil
    _layout_gen = _layout_gen + 1
end

-- ---------------------------------------------------------------------------
-- Disk-usage cache helpers
-- ---------------------------------------------------------------------------

function M.invalidateDiskCache()
    _topbar_disk_text = nil
    _topbar_disk_time = 0
end

-- ---------------------------------------------------------------------------
-- RAM-usage cache (refreshed every 5 minutes)
-- ---------------------------------------------------------------------------

function M.invalidateRamCache()
    _topbar_ram_mb   = nil
    _topbar_ram_time = 0
end

-- ---------------------------------------------------------------------------
-- System state readers
-- ---------------------------------------------------------------------------

function M.getTopbarInfo()
    local info = { time = datetime.secondsToHour(os.time(), G_reader_settings:isTrue("twelve_hour_clock")) }

    if hwHasBattery() then
        -- getPowerDevice() and its methods are stable KOReader APIs; wrap the
        -- entire section in a single pcall rather than one per method call.
        pcall(function()
            local powerd = Device:getPowerDevice()
            if not powerd then return end
            local cap = powerd:getCapacity()
            if type(cap) ~= "number" then return end
            info.battery     = cap
            info.charging    = powerd:isCharging() == true
            local chd        = powerd:isCharged()
            info.battery_sym = SUIStyle.batteryIcon(cap, info.charging, chd)
            info.battery_bolt = info.charging and not chd
            if Device:hasAuxBattery() and powerd:isAuxBatteryConnected() then
                local aux_cap = powerd:getAuxCapacity()
                if type(aux_cap) == "number" then
                    local aux_charging, aux_charged = powerd:isAuxCharging(), powerd:isAuxCharged()
                    info.aux_battery      = aux_cap
                    info.aux_battery_sym  = SUIStyle.batteryIcon(aux_cap, aux_charging, aux_charged)
                    info.aux_battery_bolt = aux_charging == true and not aux_charged
                end
            end
        end)
    end

    info.wifi = Wifi.isOn()
    -- Only read when the item is shown: it queries the network interface.
    info.wifi_connected = info.wifi
        and (getTopbarConfigCached().side["wifi"] or "hidden") ~= "hidden"
        and Wifi.isConnected(true)

    -- Only read when the item is shown: some backends spawn a process.
    if (getTopbarConfigCached().side["bluetooth"] or "hidden") ~= "hidden"
            and Bluetooth.isAvailable() then
        info.bluetooth = Bluetooth.isOn()
        info.has_bluetooth = true
    else
        info.bluetooth = false
        info.has_bluetooth = false
    end

    -- Brightness: single pcall wrapping the two-step lookup.
    -- Show the value when on, or "Off" when off (same as the patch).
    pcall(function()
        local pd = Device:getPowerDevice()
        if not pd then return end
        if pd:isFrontlightOn() then
            local br = pd:frontlightIntensity()
            if type(br) == "number" then
                info.brightness = br
            else
                local sc_br = Screen:getBrightness()
                if type(sc_br) == "number" then
                    info.brightness = sc_br > 1
                        and math.floor(sc_br / 255 * 100 + 0.5)
                        or  math.floor(sc_br * 100 + 0.5)
                end
            end
        else
            info.brightness_off = true  -- frontlight exists but is off
        end
    end)

    -- Warmth: native-scale value, shown only on devices with natural light.
    pcall(function()
        if not Device:hasNaturalLight() then return end
        local pd = Device:getPowerDevice()
        info.warmth = pd:toNativeWarmth(pd:frontlightWarmth())
    end)

    pcall(function()
        local now = os.time()
        -- TTL of 5s: /proc/self/statm is a kernel in-memory read (~microseconds),
        -- so reading it every minute-tick is safe. 5s gives useful feedback for
        -- profiling without measurable overhead.
        if _topbar_ram_mb and (now - _topbar_ram_time) < 5 then
            info.ram = _topbar_ram_mb
        else
            local f = io.open("/proc/self/statm", "r")
            if f then
                local line = f:read("*l"); f:close()
                if line then
                    local rss = line:match("%S+%s+(%d+)")
                    if rss then
                        local mb = math.floor(tonumber(rss) * 4 / 1024)
                        _topbar_ram_mb   = mb
                        _topbar_ram_time = now
                        info.ram         = mb
                    end
                end
            end
        end
    end)

    pcall(function()
        local now = os.time()
        if _topbar_disk_text and (now - (_topbar_disk_time or 0)) < 300 then
            info.disk = _topbar_disk_text; return
        end
        local ok_util, util = pcall(require, "util")
        if not ok_util or not util or type(util.diskUsage) ~= "function" then return end
        -- Device.home_dir is set per-device: /mnt/onboard (Kobo), /mnt/us (Kindle),
        -- /mnt/public (Cervantes), /mnt/ext1 (PocketBook), /home/root (Remarkable),
        -- android.getExternalStoragePath() (Android), $HOME (SDL/desktop).
        -- Falls back to "/" if home_dir is nil (e.g. Sony PRSTUX).
        local drive = Device.home_dir or "/"
        local ok_df, usage = pcall(util.diskUsage, drive)
        if ok_df and usage and type(usage.available) == "number" and usage.available > 0 then
            local text = string.format("%.1fG", usage.available / 1024 / 1024 / 1024)
            _topbar_disk_text = text
            _topbar_disk_time = now
            info.disk         = text
        end
    end)

    return info
end

-- ---------------------------------------------------------------------------
-- Widget construction
-- ---------------------------------------------------------------------------

-- Collects what a registered item's fn returned: `text` or `icon, text`.
local function _collectExternal(key, ok, ...)
    if not ok then
        logger.warn("simpleui: topbar item failed:", key, tostring((...)))
        return nil, nil
    end
    if select("#", ...) >= 2 then return (...), (select(2, ...)) end
    return nil, (...)
end

-- Builds an item registered by another plugin, like custom_text: its width
-- is capped to half the bar.
local function externalItem(key)
    local icon, text = _collectExternal(key, pcall(Registry.get(key).fn))
    if type(icon) ~= "string" or icon == "" then icon = nil end
    if type(text) ~= "string" or text == "" then text = nil end
    if not icon and not text then return nil, nil end
    local nerd_char = icon and Config.nerdIconChar(icon)
    local max_w = math.floor(_getCore().getUsableW(Screen:getWidth()) / 2)
    return nerd_char or icon, text and icon and (" " .. text) or text, nerd_char ~= nil, max_w
end

-- Resolves what the bar shows right now into plain data:
--   zones  — visible items per zone, each { icon, label, nerd, max_w }, or
--            { parts } for drawn batteries: a list of { battery = { level,
--            charging, style } } and { text } entries
--   labels — every label text, in build order (left, right, center)
--   batteries — every drawn battery's charge level, in build order
--   shape  — everything that determines the rendered layout except the label
--            texts; two bars with the same shape differ only in their labels
local function resolveBar()
    local Core      = _getCore()
    local screen_w  = Screen:getWidth()
    local info      = M.getTopbarInfo()
    local tb_cfg    = getTopbarConfigCached()

    local item_builders = {
        clock = function()
            return nil, info.time, false
        end,
        wifi = function()
            if info.wifi_connected then
                return SUIStyle.icon("wifi"), nil, true
            elseif Wifi.isAvailable() then
                if not info.wifi and Config.getWifiHideWhenOff() then
                    return nil, nil             -- hide when off
                end
                return SUIStyle.icon("wifi_off"), nil, true
            end
            return nil, nil
        end,
        bluetooth = function()
            if not info.has_bluetooth then return nil, nil end
            return SUIStyle.icon(info.bluetooth and "bluetooth" or "bluetooth_off"), nil, true
        end,
        brightness = function()
            if info.brightness then
                return SUIStyle.icon("brightness"), " " .. info.brightness, true
            elseif info.brightness_off then
                return SUIStyle.icon("brightness"), " " .. _("Off"), true
            end
            return nil, nil
        end,
        warmth = function()
            if type(info.warmth) ~= "number" then return nil, nil end
            if info.brightness_off then
                return SUIStyle.icon("warmth"), " " .. _("Off"), true
            end
            return SUIStyle.icon("warmth"), " " .. info.warmth, true
        end,
        battery = function()
            if not info.battery then return nil, nil end
            local style   = Config.getTopbarBatteryStyle()
            local percent = Config.getTopbarBatteryPercent()
            if style ~= "glyph" then
                -- Drawn batteries: charge inside each one ("number"), or
                -- optionally as a label after it ("fill").
                local parts = {}
                local function add(level, bolt)
                    level = math.floor(level)
                    parts[#parts + 1] = { battery = { level = level, charging = bolt, style = style } }
                    if style == "fill" and percent then parts[#parts + 1] = { text = " " .. level .. "%" } end
                end
                add(info.battery, info.battery_bolt)
                if info.aux_battery then
                    parts[#parts + 1] = { text = " +" }
                    add(info.aux_battery, info.aux_battery_bolt)
                end
                return nil, nil, false, nil, parts
            end
            local label = percent and (info.battery .. "%") or ""
            if info.aux_battery then
                label = label .. " +" .. (info.aux_battery_sym or "") .. (percent and (info.aux_battery .. "%") or "")
            end
            return info.battery_sym, label, true
        end,
        disk = function()
            if not info.disk then return nil, nil end
            return SUIStyle.icon("disk"), " " .. info.disk, true
        end,
        ram = function()
            if not info.ram then return nil, nil end
            return SUIStyle.icon("ram"), " " .. info.ram .. "M", true
        end,
        custom_text = function()
            local t = Config.getTopbarCustomText()
            if not t or t == "" then return nil, nil end
            -- max_width caps the rendered width to half the bar so it cannot
            -- collide with items on the opposite side. TextWidget will append
            -- an ellipsis automatically when the text exceeds this limit.
            local max_w = math.floor(Core.getUsableW(screen_w) / 2)
            return nil, t, false, max_w
        end,
    }

    local function resolveZone(order)
        local items = {}
        for _, key in ipairs(order) do
            local builder = item_builders[key] or (Registry.get(key) and externalItem)
            if builder and (tb_cfg.side[key] or "hidden") ~= "hidden" then
                local icon, label, nerd, max_w, parts = builder(key)
                if label == "" then label = nil end
                if parts then
                    items[#items + 1] = { parts = parts }
                elseif icon or label then
                    items[#items + 1] = { icon = icon, label = label, nerd = nerd, max_w = max_w }
                end
            end
        end
        return items
    end

    -- Items assigned to "center" replace the swipe chevron.
    local order_center = tb_cfg.order_center or {}
    local center_has_items = false
    for _, key in ipairs(order_center) do
        if (tb_cfg.side[key] or "hidden") == "center" then
            center_has_items = true
            break
        end
    end

    local bar = {
        zones = {
            left   = resolveZone(tb_cfg.order_left),
            right  = resolveZone(tb_cfg.order_right),
            center = center_has_items and resolveZone(order_center) or nil,
        },
        show_swipe = (not center_has_items) and SUISettings:nilOrTrue("simpleui_topbar_swipe_indicator"),
        labels     = {},
        batteries  = {},
    }
    bar.surface = _getBarSurface()

    local surface = bar.surface
    local shapes = { _layout_gen,
                     table.concat({ surface.tone, surface.strength, surface.border_sz,
                                    SUIStyle.isPaletteChoice(surface.tone) and Accent.stamp() or "" }, ":"),
                     bar.show_swipe and "swipe" or "noswipe" }
    for _, zone in ipairs({ "left", "right", "center" }) do
        local parts = {}
        for i, item in ipairs(bar.zones[zone] or {}) do
            if item.parts then
                -- Labels and charge levels change in place; the rest is shape.
                local kinds = {}
                for j, part in ipairs(item.parts) do
                    if part.battery then
                        kinds[j] = "B" .. part.battery.style .. (part.battery.charging and "+" or "")
                        bar.batteries[#bar.batteries + 1] = part.battery.level
                    else
                        kinds[j] = "L"
                        bar.labels[#bar.labels + 1] = part.text
                    end
                end
                parts[i] = table.concat(kinds, ",")
            else
                parts[i] = table.concat({ item.icon or "", item.nerd and "n" or "t",
                                          item.label and "L" or "-", item.max_w or "" }, "|")
                if item.label then bar.labels[#bar.labels + 1] = item.label end
            end
        end
        shapes[#shapes + 1] = table.concat(parts, ";")
    end
    bar.shape = table.concat(shapes, "#")
    return bar
end

-- Builds the bar widget from a resolved bar (resolved on the spot when omitted).
function M.buildTopbarWidget(bar)
    bar = bar or resolveBar()
    local screen_w  = Screen:getWidth()
    local Core      = _getCore()
    local side_m    = Core.SIDE_M()
    local pad_top   = M.TOPBAR_PAD_TOP()
    local pad_bot   = M.TOPBAR_PAD_BOT()
    local total_h   = M.TOPBAR_H() + pad_top + pad_bot
    local face      = Font:getFace(SUIStyle.FACE_REGULAR, M.TOPBAR_FS())
    local icon_face = Font:getFace(SUIStyle.FACE_ICONS, M.TOPBAR_FS())
    local fg        = Backdrop.contentColors(bar.surface)

    -- Label and battery widgets in the order of bar.labels and bar.batteries,
    -- kept for in-place updates.
    local label_widgets, battery_widgets = {}, {}

    local function addLabel(group, text, max_w)
        local label = Core.trackDimen(TextWidget:new{
            text      = text,
            face      = face,
            fgcolor   = fg,
            max_width = max_w,
        })
        group[#group + 1] = label
        label_widgets[#label_widgets + 1] = label
    end

    local function buildSideGroup(items)
        local group = HorizontalGroup:new{}
        for i, item in ipairs(items) do
            if i > 1 then
                group[#group + 1] = TextWidget:new{
                    text = "  ", face = face, fgcolor = fg,
                }
            end
            if item.icon then
                group[#group + 1] = TextWidget:new{
                    text    = item.icon,
                    face    = item.nerd and icon_face or face,
                    fgcolor = fg,
                }
            end
            if item.label then addLabel(group, item.label, item.max_w) end
            for _, part in ipairs(item.parts or {}) do
                if part.battery then
                    local battery = BatteryIcon:new{
                        style    = part.battery.style,
                        level    = part.battery.level,
                        charging = part.battery.charging,
                        face     = face,
                        fgcolor  = fg,
                    }
                    group[#group + 1] = battery
                    battery_widgets[#battery_widgets + 1] = battery
                else
                    addLabel(group, part.text)
                end
            end
        end
        return group
    end

    local inner_w = Core.getUsableW(screen_w)

    local left_w = LeftContainer:new{
        dimen = Geom:new{ w = inner_w, h = total_h },
        buildSideGroup(bar.zones.left),
    }
    local right_w = RightContainer:new{
        dimen = Geom:new{ w = inner_w, h = total_h },
        buildSideGroup(bar.zones.right),
    }

    local center_w
    if bar.zones.center then
        center_w = CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = total_h },
            buildSideGroup(bar.zones.center),
        }
    elseif bar.show_swipe then
        center_w = CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = total_h },
            FrameContainer:new{
                bordersize = 0, margin = 0, padding = 0,
                padding_top = math.floor(Screen:scaleBySize(10) * _getTopbarScale()),
                TextWidget:new{
                    text    = "\xef\xb9\x80",
                    face    = Font:getFace(SUIStyle.FACE_REGULAR, M.TOPBAR_CHEVRON_FS()),
                    fgcolor = fg,
                },
            },
        }
    end

    local row = OverlapGroup:new{
        dimen  = Geom:new{ w = inner_w, h = total_h },
        left_w, right_w, center_w,
    }

    local root = FrameContainer:new{
        bordersize    = 0, padding = 0, margin = 0,
        padding_left  = side_m, padding_right = side_m,
        background    = nil,
        row,
    }
    root._sui_bar = { shape = bar.shape, labels = label_widgets, batteries = battery_widgets }
    local surface = bar.surface
    if surface.strength > 0 or surface.border_sz > 0 then
        local orig_paint = root.paintTo
        function root:paintTo(bb, x, y)
            local dimen = self.dimen or self[1] and self[1].dimen
            local h = (dimen and dimen.h) or M.TOPBAR_H()
            -- Full screen width: the bar content is inset with side margins,
            -- but the surface spans edge to edge.
            Backdrop.paintBar(bb, y, h, surface, "bottom")
            return orig_paint(self, bb, x, y)
        end
    end
    return root
end

-- Updates the label texts of a built bar in place. Returns the label widgets
-- whose text changed (possibly none), or nil when the bar must be rebuilt: it
-- was built from a different layout, or a label changed size and would shift
-- its neighbours.
local function patchLabels(topbar, bar)
    local built = topbar._sui_bar
    if not built or built.shape ~= bar.shape then return nil end
    local updates = {}
    for i, widget in ipairs(built.labels) do
        updates[i] = { widget = widget, text = bar.labels[i] }
    end
    local changed = _getCore().setTextsInPlace(updates)
    if not changed then return nil end
    for i, widget in ipairs(built.batteries) do
        if widget:setLevel(bar.batteries[i]) then changed[#changed + 1] = widget end
    end
    return changed
end

local function _showTopbarSettingsWindow(plugin)
    local SUIWindow = require("engines/sui_window")

    local function buildRoot(ctx)
        plugin:_ensureMenus()
        local ctx_menu = SUIWindow.makeCtxMenu(ctx)
        return SUIWindow.MenuTable{
            items          = plugin._makeTopbarMenu(ctx_menu),
            inner_w        = ctx.inner_w,
            repaint        = function() ctx.repaint() end,
            push_stack     = function(id, params)
                if type(id) == "string" then ctx.push(id, params) else ctx.push("nested_menu", params) end
            end,
            on_close       = function() end,
        }
    end

    local win = SUIWindow:new{
        name           = "sui_win_context",
        title          = SUIWindow.makeSettingsTitle(_("Top Bar")),
        screens        = SUIWindow.makeSettingsScreens(buildRoot),
        navpager_mode  = Config.isNavpagerEnabled(),
        position       = "bottom",
        has_settings_btn = true,
    }
    win:show()
end
-- ---------------------------------------------------------------------------

function M.registerTouchZones(plugin, fm_self)
    if fm_self.unRegisterTouchZones then
        fm_self:unRegisterTouchZones({
            { id = "navbar_topbar_hold_start"    },
            { id = "navbar_topbar_hold_settings" },
            { id = "navbar_title_hold_start"     },
            { id = "navbar_title_hold_settings"  },
        })
    end

    if _topbar_enabled_cache == nil then
        _topbar_enabled_cache = SUISettings:nilOrTrue("simpleui_topbar_enabled")
    end
    if not _topbar_enabled_cache then return end

    local screen_h    = Screen:getHeight()
    local topbar_h    = M.TOTAL_TOP_H()
    local topbar_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = topbar_h / screen_h }

    fm_self:registerTouchZones({
        {
            id          = "navbar_topbar_hold_start",
            ges         = "hold",
            screen_zone = topbar_zone,
            handler     = function(_ges)
                _topbar_hold_armed = true
                return true
            end,
        },
        {
            id          = "navbar_topbar_hold_settings",
            ges         = "hold_release",
            screen_zone = topbar_zone,
            handler = function(_ges)
                -- Act only on the release of a hold the topbar took; when a
                -- hold corner gesture consumed the hold, let it through.
                if not _topbar_hold_armed then return false end
                _topbar_hold_armed = false
                if not SUISettings:nilOrTrue("simpleui_topbar_settings_on_hold") then
                    return true
                end
                _showTopbarSettingsWindow(_getCore().getLivePlugin(plugin))
                return true
            end,
        },
    })
end

-- ---------------------------------------------------------------------------
-- Refresh timer
-- ---------------------------------------------------------------------------

-- Returns true when the topbar is enabled and it is safe to refresh it.
-- Does NOT check whether the clock item is visible — that is only relevant
-- for deciding whether to *reschedule* the recurring timer after a tick.
local function shouldRefreshTopbar(plugin)
    if _topbar_enabled_cache == nil then
        _topbar_enabled_cache = SUISettings:nilOrTrue("simpleui_topbar_enabled")
    end
    if not _topbar_enabled_cache then return false end
    -- Use package.loaded to avoid any pcall overhead; ReaderUI is only present
    -- while a book is open, and the timer is cancelled before that anyway.
    local RUI = package.loaded["apps/reader/readerui"]
    if RUI and RUI.instance then return false end
    -- Do not run while the device is suspended — the timer may fire during
    -- the suspend transition on some devices (Kobo) before the scheduler pauses.
    -- Also guard against screen_saver_mode, which is set before broadcastEvent("Suspend")
    -- fires on Kindle (framework mode) and closes the race window where the timer
    -- is already dequeued but _simpleui_suspended has not yet been set.
    if plugin and plugin._simpleui_suspended then return false end
    local Device = require("device")
    if Device.screen_saver_mode then return false end
    return true
end

-- Returns true when the recurring minute-tick timer should keep rescheduling.
-- Requires the clock or the Wi-Fi item to be visible: the clock ticks, and
-- Wi-Fi can lose its network without a network event. A tick that changes
-- nothing does not refresh the screen.
local function shouldRunTimer(plugin)
    if not shouldRefreshTopbar(plugin) then return false end
    local cfg = getTopbarConfigCached()
    return (cfg.side["clock"] or "hidden") ~= "hidden"
        or (cfg.side["wifi"] or "hidden") ~= "hidden"
end

function M.scheduleRefresh(plugin, delay)
    if plugin._topbar_timer then
        UIManager:unschedule(plugin._topbar_timer)
        plugin._topbar_timer = nil
    end
    if not shouldRefreshTopbar(plugin) then return end
    plugin._topbar_timer = function() M.refresh(plugin) end
    UIManager:scheduleIn(delay, plugin._topbar_timer)
end

function M.refresh(plugin)
    if not shouldRefreshTopbar(plugin) then return end
    -- shouldRefreshTopbar already checks _simpleui_suspended and screen_saver_mode,
    -- but there is a narrow race on Kobo: the UIManager may have already dequeued
    -- this timer for execution in the current event-loop tick *before* onSuspend ran
    -- and set _simpleui_suspended = true. shouldRefreshTopbar therefore passed with
    -- the flag still false. Re-check immediately after, before doing any work,
    -- so we never build a widget or call setDirty during the suspend transition.
    local Device = require("device")
    if (plugin and plugin._simpleui_suspended) or Device.screen_saver_mode then return end
    local UI    = require("infra/sui_core")
    local stack = UI.getWindowStack()  -- read once
    local bar   = resolveBar()
    -- Re-check suspended state after resolveBar() — the device may have
    -- suspended during that call. If so, do not touch any widget, setDirty
    -- or reschedule: onResume will restart the chain cleanly.
    if (plugin and plugin._simpleui_suspended) or Device.screen_saver_mode then return end

    -- A bar whose layout is unchanged only has its label texts swapped, and
    -- only the boxes of the labels that changed are refreshed (nothing at all
    -- when no text changed). Otherwise the bar is replaced by a new one, built
    -- once and shared by every widget that needs it, and refreshed as a whole.
    local new_topbar
    local patched = {}  -- topbar instance -> changed label widgets, or false when it needs a rebuild
    local seen = {}
    local function refreshWidget(w)
        if not w or not w._navbar_container or seen[w] then return end
        seen[w] = true
        -- Covered windows are not painted: their bars are updated without a
        -- refresh and show the new texts once uncovered.
        local visible = UI.isUncovered(w)
        local current = w._navbar_topbar
        local changed = patched[current]
        if changed == nil and current then
            changed = patchLabels(current, bar) or false
            patched[current] = changed
        end
        if changed then
            if visible then UI.refreshBoxes(w, changed) end
            return
        end
        new_topbar = new_topbar or M.buildTopbarWidget(bar)
        UI.replaceTopbar(w, new_topbar)
        if not visible then return end
        -- Scope the e-ink refresh to the topbar's own region instead of the
        -- whole screen (same convention as sui_module_clock.lua's surgical clock
        -- tick and ScreenWidget:_refreshBookModSlot). The dimen is read
        -- lazily via the callback, after the paint pass has positioned
        -- new_topbar, so it reflects its real on-screen coordinates.
        UIManager:setDirty(w, function() return "ui", new_topbar.dimen end)
    end
    refreshWidget(plugin.ui)
    for _, entry in ipairs(stack) do
        local ok, err = pcall(refreshWidget, entry.widget)
        if not ok then logger.warn("simpleui: topbar refreshWidget failed:", tostring(err)) end
    end
    -- Only keep the recurring minute-tick alive when the topbar clock or
    -- Wi-Fi is visible.  One-shot refreshes (brightness, wifi, battery events) arrive
    -- via M.scheduleRefresh(plugin, 0) from main.lua and are not affected —
    -- they bypass this rescheduling path entirely.
    if shouldRunTimer(plugin) then
        local delay = 60 - (os.time() % 60) + 1
        M.scheduleRefresh(plugin, delay)
    end
end

return M