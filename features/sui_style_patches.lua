-- sui_style_patches.lua — SimpleUI
-- Hooks that apply the style settings to KOReader: the global text size, the
-- icon colours in night mode and the night mode change.

local UIManager = require("ui/uimanager")
local Device    = require("device")
local Screen    = Device.screen
local logger    = require("logger")
local Config    = require("infra/sui_config")
local SUISettings = require("infra/sui_store")
local SUIStyle    = require("features/sui_style")
local SUIWallpaper = require("features/sui_wallpaper")
local HookState    = require("infra/sui_hook_state")
local NavState     = require("infra/patches/sui_nav_state")

local M = {}

-- ---------------------------------------------------------------------------
-- Global Text Size (Style ▸ Global Text Size)
-- Patches ui/font.lua's Font:getFace() so Config.getFontScalePct() scales
-- EVERY KOReader UI text size drawn through it — native menus, dialogs,
-- titlebars, file browser AND SimpleUI's own FS_* widgets — from one choke
-- point, since Font:getFace() is what the UI Font picker's Font.fontmap
-- swap already flows through for every one of those surfaces. It does NOT
-- touch the actual e-book reading font size: that's rendered by crengine
-- via its own font-size setting, entirely separate from ui/font.lua.
--
-- No-op (never wraps getFace) when the setting is at its 100% default, so
-- users who never touch it pay zero extra cost on this very hot path.
-- Like the UI Font picker itself, a change only takes full effect after a
-- restart — the scale is captured once, at install time.
-- ---------------------------------------------------------------------------

local FONT_GETFACE_STATE = "_simpleui_getface"

function M.patchFontGetFace(plugin)
    local Font = require("ui/font")
    local scale = Config.getFontScalePct() / 100
    if scale == 1 then return end  -- default: leave getFace fully untouched

    local state = HookState.acquire(Font, FONT_GETFACE_STATE, plugin)
    if not state then return end

    local orig_getFace = Font.getFace
    Font._simpleui_native_getface = orig_getFace  -- for fixed-box glyph faces

    -- Reentrancy guard: Font:getFace() is not only called top-down by
    -- widgets — it is also called RECURSIVELY from within itself via
    -- ui/font.lua's _getFallbackFont(), which core's face_obj.getFallbackFont
    -- callback exposes to libkoreader-xtext.so. That C module calls this
    -- callback synchronously (lua_pcall) for every glyph missing from the
    -- primary font during a single HarfBuzz shaping pass, and each call can
    -- recurse back into THIS patched getFace for the next fallback candidate.
    -- This wrapper must therefore never recurse unboundedly: past a fixed
    -- depth it falls back to the *unpatched* getFace (no scale, no orig_size
    -- rewrite), so a pathological call pattern degrades to "wrong size"
    -- instead of "frozen UI".
    local MAX_REENTRY_DEPTH = 16
    local depth = 0

    -- Scales the requested size, then restores the caller's pre-scale value
    -- to face.orig_size: shrink-to-fit loops read it back, decrement it and
    -- call getFace() again, so it must stay in unscaled units.
    local function scaledGetFace(self, font, size, faceindex)
        local sz = size
        if not sz then sz = self.sizemap[font] end
        local requested = sz
        if sz then sz = math.max(1, math.floor(sz * scale)) end
        local face = orig_getFace(self, font, sz, faceindex)
        if face and face.orig_size ~= requested then
            face.orig_size = requested
        end
        -- Cached bold clones keep their own orig_size, and sizes that scale to
        -- the same pixel size share one clone: keep it in step with the face.
        if face and face.hash then
            for _i, suffix in ipairs({ "synthbold", "realbold" }) do
                local clone = self.faces[face.hash .. suffix]
                if clone then clone.orig_size = face.orig_size end
            end
        end
        return face
    end

    Font.getFace = function(self, font, size, faceindex)
        depth = depth + 1
        if depth > MAX_REENTRY_DEPTH then
            logger.warn("simpleui/style: Font:getFace reentrancy depth > "
                        .. MAX_REENTRY_DEPTH .. " for font:", tostring(font),
                        "- bypassing the scale patch to avoid a potential hang.")
            depth = depth - 1
            return orig_getFace(self, font, size, faceindex)
        end

        -- pcall so any error degrades to the native getFace instead of
        -- propagating out of a C->Lua callback.
        local ok, result = pcall(scaledGetFace, self, font, size, faceindex)

        depth = depth - 1

        if not ok then
            logger.warn("simpleui/style: Font:getFace patch failed, falling back to native:", result)
            return orig_getFace(self, font, size, faceindex)
        end
        return result
    end
    HookState.track(state, { { Font, "getFace", orig_getFace } })
end

function M.unpatchFontGetFace(plugin)
    local Font = package.loaded["ui/font"]
    if Font and HookState.release(Font, FONT_GETFACE_STATE, plugin, true) then
        Font._simpleui_native_getface = nil
    end
end

-- ---------------------------------------------------------------------------
-- Icon colours in night mode (Style ▸ Icons ▸ Don't Invert Colored Icons in Night Mode)
-- Night mode inverts the whole frame, which also flips the hues of coloured
-- icons. ImageWidget:paintTo is wrapped so that an alpha icon holding a
-- coloured bitmap is composited in displayed space: the covered region is
-- inverted, the icon is painted as usual, and the region is inverted back.
-- Frame inversion then restores the original colours, and the alpha channel
-- keeps blending against the real background.
-- Monochrome icons are painted as usual so they keep following the UI colours.
-- ---------------------------------------------------------------------------

-- Minimum channel spread (0-255) for a pixel to count as coloured.
local _ICON_COLOR_SPREAD_MIN = 32

local ICON_NIGHT_STATE = "_simpleui_icon_night_colors"

function M.patchIconNightColors(plugin)
    local ImageWidget = require("ui/widget/imagewidget")
    local state = HookState.acquire(ImageWidget, ICON_NIGHT_STATE, plugin)
    if not state then return end

    local Blitbuffer = require("ffi/blitbuffer")
    local orig_paintTo = ImageWidget.paintTo

    local function isColorType(bb_type)
        return bb_type == Blitbuffer.TYPE_BBRGB16
            or bb_type == Blitbuffer.TYPE_BBRGB24
            or bb_type == Blitbuffer.TYPE_BBRGB32
    end

    -- Bitmaps are shared through ImageCache, so the scan result is cached per
    -- bitmap and released with it.
    local has_color = setmetatable({}, { __mode = "k" })
    local function hasColor(icon_bb)
        local cached = has_color[icon_bb]
        if cached ~= nil then return cached end
        local found = false
        if isColorType(icon_bb:getType()) then
            for py = 0, icon_bb:getHeight() - 1 do
                for px = 0, icon_bb:getWidth() - 1 do
                    local c = icon_bb:getPixel(px, py):getColorRGB32()
                    if c.alpha > 0
                       and math.max(c.r, c.g, c.b) - math.min(c.r, c.g, c.b) >= _ICON_COLOR_SPREAD_MIN then
                        found = true
                        break
                    end
                end
                if found then break end
            end
        end
        has_color[icon_bb] = found
        return found
    end

    ImageWidget.paintTo = function(self, bb, x, y)
        if not (self.is_icon and self.alpha and Screen.night_mode
                and SUIStyle.keepIconColorsInNight()
                and Screen:isColorEnabled() and isColorType(bb:getType())) then
            return orig_paintTo(self, bb, x, y)
        end
        local size = self:getSize()  -- renders the bitmap on first use
        if not (self._bb and hasColor(self._bb)) then
            return orig_paintTo(self, bb, x, y)
        end

        local w, h = size.w, size.h
        local region = Blitbuffer.new(w, h, bb:getType())
        region:blitFrom(bb, 0, 0, x, y, w, h)
        region:invertRect(0, 0, w, h)
        -- Dimming is applied after the round trip so it keeps lightening the
        -- frame rather than the displayed image.
        local dim = self.dim
        self.dim = nil
        orig_paintTo(self, region, 0, 0)
        self.dim = dim
        region:invertRect(0, 0, w, h)
        if dim then region:lightenRect(0, 0, w, h) end
        bb:blitFrom(region, x, y, 0, 0, w, h)
        region:free()
        self.dimen.x, self.dimen.y = x, y
    end
    HookState.track(state, { { ImageWidget, "paintTo", orig_paintTo } })
end

function M.unpatchIconNightColors(plugin)
    local ImageWidget = package.loaded["ui/widget/imagewidget"]
    if ImageWidget then HookState.release(ImageWidget, ICON_NIGHT_STATE, plugin, true) end
end

-- ---------------------------------------------------------------------------
-- Night mode change
-- UIManager:ToggleNightMode runs once per change, after the screen has
-- switched. The wallpaper cache and the homescreen layout are refreshed, the
-- looks derived from settings are resolved again, and the navbars are rebuilt
-- when a palette colour is on screen (it is pre-inverted at night and navbar
-- widgets keep the colour they were built with) or when a tab shows the night
-- mode action (its icon and label are built into the bar).
-- ---------------------------------------------------------------------------

local NIGHT_MODE_STATE = "_simpleui_night_mode"

-- True when a navbar tab shows the night mode action.
local function _navbarShowsNightMode()
    for _, id in ipairs(Config.loadTabConfig()) do
        if id == "night_mode" then return true end
    end
    return false
end

function M.patchNightMode(plugin)
    local orig = rawget(UIManager, "ToggleNightMode")
    if not orig then return end
    local state = HookState.acquire(UIManager, NIGHT_MODE_STATE, plugin)
    if not state then return end

    local Accent = require("infra/sui_accent")
    UIManager.ToggleNightMode = function(self, ...)
        local results = table.pack(orig(self, ...))
        SUIWallpaper.onNightModeChanged()
        SUISettings:invalidateDerived()
        local live = NavState.live_plugin
        local accent = Accent.color() or Accent.secondaryColor()
        if live and (accent or _navbarShowsNightMode()) then
            local ok, err = pcall(live._rebuildAllNavbars, live)
            if not ok then logger.warn("simpleui: night mode navbar rebuild failed:", tostring(err)) end
        end
        if live and accent then
            local ok_tb, TB = pcall(require, "screens/sui_titlebar")
            if ok_tb and TB then pcall(TB.refreshAccent) end
        end
        return table.unpack(results, 1, results.n)
    end
    HookState.track(state, { { UIManager, "ToggleNightMode", orig } })
end

function M.unpatchNightMode(plugin)
    HookState.release(UIManager, NIGHT_MODE_STATE, plugin, true)
end
function M.install(plugin)
    M.patchFontGetFace(plugin)
    M.patchIconNightColors(plugin)
    M.patchNightMode(plugin)
end

function M.uninstall(plugin)
    M.unpatchNightMode(plugin)
    M.unpatchIconNightColors(plugin)
    M.unpatchFontGetFace(plugin)
end

return M
