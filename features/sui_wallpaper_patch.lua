-- sui_wallpaper_patch.lua — SimpleUI
-- Paints the wallpaper behind the file manager and the fullscreen overlays.
-- Installed last, so its wrappers sit over every other layer.

local Device    = require("device")
local Screen    = Device.screen
local UI        = require("infra/sui_core")
local Bottombar = require("screens/sui_bottombar")
local SUIStyle    = require("features/sui_style")
local SUIWallpaper = require("features/sui_wallpaper")
local Backdrop   = require("infra/sui_backdrop")
local HookState    = require("infra/sui_hook_state")

local M = {}

-- Widgets that receive wallpaper injection. Narrower than INJECT_NAMES:
-- utility overlays that merely cover the screen (sort widgets, path choosers)
-- keep their own background.
local WALLPAPER_NAMES = { collections = true, history = true, coll_list = true }

-- Wallpaper in File Manager and fullscreen overlays
-- Paints the SimpleUI homescreen wallpaper behind the FM, Collections,
-- History, and other fullscreen surfaces when the "Show in FM" setting is on.
--
-- Widget tree after wrapWithNavbar (FM case):
--   fm_self[1]              = simpleui FrameContainer  (background=COLOR_WHITE)
--   fm_self[1][1]           = OverlapGroup (navbar_container, no background)
--   fm_self[1][1][1]        = KOReader fm_ui FrameContainer (background=COLOR_WHITE)
--   fm_self[1][1][1][1]     = FileChooser (Menu subclass)
--   fm_self[1][1][1][1][1]  = Menu's inner FrameContainer (background=COLOR_WHITE)
--   fm_self._navbar_inner   = same as fm_self[1][1][1] (saved before wrapping)
--
-- Widget tree after wrapWithNavbar (fullscreen overlay -- Collections, History):
--   widget[1]               = simpleui FrameContainer  (background=COLOR_WHITE)
--   widget[1][1]            = OverlapGroup (navbar_container)
--   widget[1][1][1]         = original Menu widget
--   widget[1][1][1][1]      = Menu's inner FrameContainer (background=COLOR_WHITE)
--   widget._navbar_inner    = same as widget[1][1][1]
--
-- Fix: wrap paintTo on the outermost simpleui FrameContainer to paint wallpaper
-- first; clear background=nil on every FrameContainer in the chain so none of
-- them overwrite it with a white fill.  The _navbar_inner reference gives us
-- direct access to the KOReader-level widgets without walking the full tree.
-- ---------------------------------------------------------------------------

-- Paint the wallpaper onto bb, anchored at y=0 (top of screen), with its tint.
-- The library scrim covers the content area only, between the bars.
local function _paintWallpaper(bg_widget, bb, x, y)
    if not bg_widget then return end
    SUIWallpaper.paintBackground(bb, x)
    local top = UI.getTopInset()
    SUIWallpaper.paintLibraryScrim(bb, x, top, Screen:getWidth(),
        Screen:getHeight() - top - Bottombar.TOTAL_H())
end

-- Returns the wallpaper background widget when the file manager wallpaper is
-- active, else nil.
local function _wallpaperBg()
    if not SUIWallpaper.styleGetWallpaperShowInFM() then return nil end
    return SUIWallpaper.styleGetBgWidget()
end

-- Paints the wallpaper behind the status bar and the bottom bar only, for when
-- a bar is transparent but the wallpaper is not shown on all screens. It
-- clears what was on screen before (closed menus, other screens) and leaves
-- the content area to paint itself.
local function _paintBarBands(bb, x)
    if _wallpaperBg() or not SUIWallpaper.barsRevealWallpaper() then return end
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local bottom_h = Bottombar.TOTAL_H()
    SUIWallpaper.paintEraser(bb, x, 0, sw, UI.getTopInset(), 0)
    SUIWallpaper.paintEraser(bb, x, sh - bottom_h, sw, bottom_h, 0)
end

-- Recursively nil all COLOR_WHITE backgrounds in a widget tree.
-- Stops at depth 12 to avoid runaway traversal.
local function _clearWhiteBackgrounds(w, depth)
    if not w or type(w) ~= "table" or depth > 12 then return end
    if SUIStyle.isSurface(w.background) then
        w.background = nil
    end
    for i = 1, #w do
        _clearWhiteBackgrounds(w[i], depth + 1)
    end
end

-- Inject the wallpaper paint hook into a fullscreen overlay widget
-- (Collections, History, etc.) after wrapWithNavbar has run.
--
-- For overlays the widget object itself is stable — KOReader reuses the same
-- Lua table across opens.  The hook is placed on widget[1] (the outer
-- FrameContainer produced by wrapWithNavbar) guarded by _sui_wallpaper_patched
-- so we only wrap paintTo once.  Backgrounds in the chain are cleared so
-- they do not paint white over the wallpaper.
--
-- NOTE: This function is NOT used for the FM — see patchWallpaperFM below,
-- which wraps paintTo on the FileManager instance itself (the stable object
-- that sits in UIManager._window_stack and is never recreated).
local function _injectWallpaperIntoWidget(widget)
    if not widget then return end
    local outer = widget[1]   -- simpleui outer FrameContainer
    if not outer then return end
    -- Bar bands are checked live on every paint, so a later setting change applies.
    if not outer._sui_bands_patched then
        outer._sui_bands_patched = true
        local bands_pt = outer.paintTo
        function outer:paintTo(bb, x, y)
            _paintBarBands(bb, x)
            bands_pt(self, bb, x, y)
        end
    end
    if outer._sui_wallpaper_patched or not _wallpaperBg() then return end
    outer._sui_wallpaper_patched = true

    -- Clear opaque backgrounds in the widget chain.
    outer.background = nil
    local ni = widget._navbar_inner
    if ni then
        ni.background = nil
        local ni1 = ni[1]
        if ni1 then
            ni1.background = nil
            if ni1[1] then ni1[1].background = nil end
        end
    end

    -- Deep-clear nested backgrounds (Button frames, item wrappers, etc.)
    if ni then
        _clearWhiteBackgrounds(ni, 0)
    else
        _clearWhiteBackgrounds(outer, 0)
    end

    -- Wrap paintTo on the outer FrameContainer.
    local _orig_pt = outer.paintTo
    function outer:paintTo(bb, x, y)
        local live_bg = _wallpaperBg()
        if live_bg then _paintWallpaper(live_bg, bb, x, y) end
        _orig_pt(self, bb, x, y)
    end
end

local WALLPAPER_STATE = "_simpleui_wallpaper"

function M.patchWallpaperFM(plugin)
    local FileManager = require("apps/filemanager/filemanager")

    local state = HookState.acquire(FileManager, WALLPAPER_STATE, plugin)
    if not state then return end
    local installed = {}   -- { target, key, orig } of every hook set below

    -- -----------------------------------------------------------------------
    -- Core approach: wrap paintTo on the FileManager CLASS, not on transient
    -- inner widgets.
    --
    -- Why inner widgets don't work:
    --   Every setupLayout call (e.g. after closing a book) calls wrapWithNavbar,
    --   which creates brand-new FrameContainer and OverlapGroup objects.  Any
    --   paintTo hook installed on those objects is silently discarded the moment
    --   setupLayout runs again — the FM's self[1] now points to the new objects
    --   and the old ones (with the hook) are garbage-collected.
    --
    -- Why wrapping the class works:
    --   UIManager._repaint() calls widget:paintTo() on the object that was
    --   passed to UIManager:show() — the FileManager *instance*.  That instance
    --   is never replaced (only its self[1] child changes).  By wrapping the
    --   CLASS-level paintTo we intercept every repaint before any child widget
    --   is painted, regardless of how many times setupLayout rebuilds self[1].
    --
    -- Flow per repaint:
    --   1. Our hook fires first → _paintWallpaper() draws wallpaper onto Screen.bb
    --   2. original WidgetContainer:paintTo → self[1]:paintTo (the outer FC)
    --        → outer FC paints nothing (background=nil, bordersize=0, padding=0)
    --        → OverlapGroup:paintTo → KOReader fm_ui FC (background=nil) → etc.
    --
    --   setupLayout also clears backgrounds in the chain (same as before) so
    --   no white rectangle is drawn on top of the wallpaper.
    -- -----------------------------------------------------------------------
    local orig_fm_paintTo = FileManager.paintTo  -- nil: inherits WidgetContainer:paintTo
    local base_wc_paintTo                        -- resolved lazily on first call

    -- Recorded raw: nil when the class inherits WidgetContainer:paintTo.
    installed[#installed + 1] = { FileManager, "paintTo", rawget(FileManager, "paintTo") }

    FileManager.paintTo = function(fm_self, bb, x, y)
        -- Only intercept the FileManager instance (not subclasses / other callers).
        local _live_bg_fm = _wallpaperBg()
        if _live_bg_fm then _paintWallpaper(_live_bg_fm, bb, x, y) else _paintBarBands(bb, x) end
        -- Call the original paintTo (WidgetContainer:paintTo).
        if orig_fm_paintTo then
            orig_fm_paintTo(fm_self, bb, x, y)
        else
            if not base_wc_paintTo then
                local WC = require("ui/widget/container/widgetcontainer")
                base_wc_paintTo = WC.paintTo
            end
            base_wc_paintTo(fm_self, bb, x, y)
        end
    end

    -- Chain after patchFileManagerClass.setupLayout so the widget tree is
    -- already wrapped by wrapWithNavbar when our code runs.
    -- The sole job of this setupLayout wrapper is now to clear the white
    -- backgrounds in the newly-built widget chain so nothing paints a white
    -- rectangle on top of the wallpaper that was already drawn by paintTo.
    local base_setupLayout = FileManager.setupLayout
    installed[#installed + 1] = { FileManager, "setupLayout", base_setupLayout }

    FileManager.setupLayout = function(fm_self)
        base_setupLayout(fm_self)

        if not SUIWallpaper.styleGetWallpaperShowInFM() then return end

        -- Clear all opaque backgrounds in the freshly-built widget chain.
        -- wrapWithNavbar sets outer.background = COLOR_WHITE when the navbar
        -- is not transparent; KOReader's setupLayout sets fm_ui.background =
        -- COLOR_WHITE.  Nil them all so paintTo (above) can show through.
        local outer = fm_self[1]
        if outer then
            outer.background = nil
            local ni = fm_self._navbar_inner
            if ni then
                ni.background = nil
                local ni1 = ni[1]
                if ni1 then
                    ni1.background = nil
                    if ni1[1] then ni1[1].background = nil end
                end
                _clearWhiteBackgrounds(ni, 0)
            else
                _clearWhiteBackgrounds(outer, 0)
            end
        end
    end

    -- -----------------------------------------------------------------------
    -- Button frame background patch
    -- button.lua always sets frame.background = COLOR_WHITE when the Button
    -- has no explicit self.background colour (the else branch, line ~226).
    -- This makes chevrons, coll_back, and other icon Buttons paint a white
    -- rectangle behind them even with bordersize=0.
    -- Fix: wrap Button:paintTo to temporarily nil frame.background while
    -- wallpaper-in-FM or a bar surface behind native controls is active, then
    -- restore it after the paint call.
    -- We guard against double-patching by saving our own orig ref.
    -- -----------------------------------------------------------------------
    local ok_btn, Button = pcall(require, "ui/widget/button")
    if ok_btn and Button then
        local orig_btn_pt = Button.paintTo
        installed[#installed + 1] = { Button, "paintTo", orig_btn_pt }

        Button.paintTo = function(btn_self, bb, x, y)
            -- Only intercept when: a backdrop shows behind the button, no
            -- explicit button colour, and the frame FrameContainer exists and
            -- has a background.
            if not btn_self.background and btn_self[1] and btn_self[1].background
                    and (SUIWallpaper.styleGetWallpaperShowInFM()
                         or SUIWallpaper.paintsBehindNativeControls()) then
                local saved = btn_self[1].background
                btn_self[1].background = nil
                orig_btn_pt(btn_self, bb, x, y)
                btn_self[1].background = saved
            else
                orig_btn_pt(btn_self, bb, x, y)
            end
        end
    end

    -- -----------------------------------------------------------------------
    -- IconWidget alpha patch
    -- Button:paintTo above already nils frame.background to avoid painting the
    -- white rectangle of the FrameContainer. But the IconWidget inside the Button
    -- (chevrons, coll_back) and inside the native KOReader TitleBar IconButton
    -- (home, hamburger, plus) was rendered with alpha=false by default:
    -- the lazy _render() composites the icon onto a white BB and caches this
    -- "flat" version — the white pixels get baked in.
    -- Even with frame.background=nil, IconWidget:paintTo calls blitFrom()
    -- (without alpha-blending) and paints those white pixels directly over
    -- the wallpaper.
    --
    -- Fix: wrap IconWidget:init to set self.alpha = true when the FM wallpaper
    -- is active. Since _render() is lazy (called on the first paintTo via
    -- getSize()), the flag is read BEFORE the cache lookup, forcing the
    -- "...|alpha" hash and compositing with the alpha channel intact, without
    -- touching the background already painted by the wallpaper.
    -- The same alpha is requested when icon night-mode colours are kept
    -- (see patchIconNightColors), which composites over the real background.
    --
    -- original_in_nightmode=false: native ImageWidget/KOReader field.
    -- When alpha=true and the screen is in night mode, ImageWidget:paintTo
    -- inverts the image again (to cancel out the global screen inversion).
    -- For icons over wallpapers this is undesirable — we disable it here.
    -- Guard: only acts if iw_self.alpha is still false, avoiding overwriting
    -- explicit configurations set by the widgets themselves.
    -- -----------------------------------------------------------------------
    local ok_iw, IconWidget = pcall(require, "ui/widget/iconwidget")
    if ok_iw and IconWidget then
        local orig_iw_init = IconWidget.init
        installed[#installed + 1] = { IconWidget, "init", orig_iw_init }
        -- Expose the unwrapped init so that the icon-registration upvalue scan in
        -- sui_menu.lua and sui_quicksettings_bar.lua can find ICONS_PATH / ICONS_DIRS
        -- even after this patch replaces IconWidget.init.  Without this, rawget(iw,"init")
        -- returns our wrapper, whose upvalues don't include ICONS_PATH/ICONS_DIRS, causing
        -- Strategy 3 / Layer 3 to fire on every normal build and double-wrap init again.
        IconWidget._simpleui_orig_init_for_scan = orig_iw_init

        IconWidget.init = function(iw_self, ...)
            orig_iw_init(iw_self, ...)
            -- Only intervenes when the icon does not yet have an explicit alpha
            -- defined by the instantiating widget. The FM wallpaper needs the
            -- alpha channel to show through; the night-mode colour option needs
            -- it to composite the icon over the real background, and so does a
            -- bar surface behind native controls.
            if not iw_self.alpha then
                if SUIWallpaper.styleGetWallpaperShowInFM() then
                    iw_self.alpha = true
                    iw_self.original_in_nightmode = false
                elseif SUIStyle.keepIconColorsInNight() or SUIWallpaper.paintsBehindNativeControls() then
                    iw_self.alpha = true
                end
            end
        end
    end


-- Text colours of content on the pagination surface, or nil when it has no
-- foreground (plain white or gray): then nothing is recoloured.
local function _paginationInk()
    local surface = SUIWallpaper.resolveBar("pagination")
    if surface.foreground then return Backdrop.contentColors(surface) end
end

-- Paints the pagination surface (tone, opacity and frame) behind the page
-- info and draws its text and arrows in the surface's text colour. Both are
-- read on every paint, so a menu created before a change still reflects it,
-- and a menu created while the surface was not painted still picks up a later
-- change.
local function _applyPaginationScrim(menu_self)
    local page_info = menu_self and menu_self.page_info
    if not page_info or page_info._sui_pagination_scrim then return end
    page_info._sui_pagination_scrim = true
    local orig_paint = page_info.paintTo
    function page_info:paintTo(bb, x, y)
        local h = (self.dimen and self.dimen.h) or 0
        if h <= 0 then
            local sz = self.getSize and self:getSize()
            h = sz and sz.h or 0
        end
        SUIWallpaper.paintPaginationBar(bb, y, h)
        local fg, dim = _paginationInk()
        if not fg then return orig_paint(self, bb, x, y) end
        local label = menu_self.page_info_text and menu_self.page_info_text.label_widget
        local texts = label and not label.update and { label } or {}
        local icons = {}
        for _, key in ipairs({ "page_info_first_chev", "page_info_left_chev",
                               "page_info_right_chev", "page_info_last_chev" }) do
            icons[#icons + 1] = menu_self[key]
        end
        return UI.paintInk(fg, dim, texts, icons, orig_paint, self, bb, x, y)
    end

    -- The return arrow sits in the same bar but outside the page info.
    local arrow = menu_self.page_return_arrow
    if arrow and not arrow._sui_pagination_ink then
        arrow._sui_pagination_ink = true
        local orig_arrow_paint = arrow.paintTo
        function arrow:paintTo(bb, x, y)
            local fg, dim = _paginationInk()
            if not fg then return orig_arrow_paint(self, bb, x, y) end
            return UI.paintInkIcon(self, bb, x, y, self.enabled == false and dim or fg,
                orig_arrow_paint)
        end
    end
end

    -- -----------------------------------------------------------------------
    -- Menu.init background patch
    -- Menu:init (menu.lua ~913) always creates self[1] = FrameContainer with
    -- background = COLOR_WHITE. _injectWallpaperIntoWidget nils it once, but
    -- every setupLayout call re-creates the full widget tree via Menu:init.
    -- Wrap Menu.init so fullscreen FM-style menus always get nil backgrounds
    -- when wallpaper is active, and paint the pagination bar surface (tone,
    -- opacity and frame) whether or not one is.  We chain on top of whatever
    -- Menu.init is current (may already be wrapped by
    -- patchMenuInitForPagination).
    -- -----------------------------------------------------------------------
    local ok_menu, Menu = pcall(require, "ui/widget/menu")
    if ok_menu and Menu then
        local orig_menu_init = Menu.init
        installed[#installed + 1] = { Menu, "init", orig_menu_init }

        Menu.init = function(menu_self, ...)
            orig_menu_init(menu_self, ...)
            -- Covers two cases:
            --   1. Fullscreen borderless overlays (Collections, History, etc.)
            --   2. FM FileChooser (name == "filemanager") — does not have
            --      covers_fullscreen or is_borderless but occupies the whole screen.
            --      Without this, Menu:init resets background=COLOR_WHITE on every
            --      file list rebuild and the original condition never catches it.
            local is_fm_file_chooser   = (menu_self.name == "filemanager")
            -- Gate by the same name allowlist used for the actual wallpaper-image
            -- injection (WALLPAPER_NAMES). Without
            -- this, ANY covers_fullscreen+is_borderless Menu gets its background
            -- nil'd — including ReaderSearch's "all results" Menu (readersearch.lua
            -- sets covers_fullscreen=true, is_borderless=true too), which has
            -- nothing painting a backdrop behind it, leaving the book page behind
            -- it visible through the now-transparent search results list.
            local is_fullscreen_overlay = menu_self.covers_fullscreen
                                       and menu_self.is_borderless
                                       and menu_self.name
                                       and WALLPAPER_NAMES[menu_self.name]
            if (is_fm_file_chooser or is_fullscreen_overlay) and menu_self[1] then
                if SUIWallpaper.styleGetWallpaperShowInFM() then
                    -- Clear the outer FrameContainer KOReader always builds white.
                    menu_self[1].background = nil
                    -- Also clear the inner OverlapGroup's first FrameContainer child.
                    local inner = menu_self[1][1]
                    if inner and inner[1] then
                        inner[1].background = nil
                    end
                end
                -- Surface behind the native page/pagination bar.
                pcall(_applyPaginationScrim, menu_self)
            end
        end
    end

    -- -----------------------------------------------------------------------
    -- UnderlineContainer colour patch
    -- UnderlineContainer (used by MosaicMenuItem and ListMenuItem as the
    -- per-item root widget) defaults to color = COLOR_WHITE so its focus
    -- indicator line is invisible by default.  Against a white Menu background
    -- that's fine, but against a wallpaper the white line is very visible
    -- under every book item even when the item is not focused.
    -- Fix: wrap UnderlineContainer:paintTo so that when wallpaper is active
    -- and color == COLOR_WHITE (the "hidden / unfocused" state), we skip the
    -- bb:paintRect call that draws the white line.
    -- -----------------------------------------------------------------------
    local ok_uc, UnderlineContainer = pcall(require, "ui/widget/container/underlinecontainer")
    if ok_uc and UnderlineContainer then
        local Blitbuffer = require("ffi/blitbuffer")
        local orig_uc_pt = UnderlineContainer.paintTo
        installed[#installed + 1] = { UnderlineContainer, "paintTo", orig_uc_pt }

        UnderlineContainer.paintTo = function(uc_self, bb, x, y)
            if SUIWallpaper.styleGetWallpaperShowInFM() and SUIStyle.isSurface(uc_self.color) then
                -- Paint only the child, skip the white underline.
                local container_size = uc_self:getSize()
                if not uc_self.dimen then
                    local Geom = require("ui/geometry")
                    uc_self.dimen = Geom:new{ x = x, y = y, w = container_size.w, h = container_size.h }
                else
                    uc_self.dimen.x = x
                    uc_self.dimen.y = y
                end
                local content_size = uc_self[1]:getSize()
                uc_self[1]:paintTo(bb, x, y)
            else
                orig_uc_pt(uc_self, bb, x, y)
            end
        end
    end

    -- -----------------------------------------------------------------------
    -- TextBoxWidget transparent-composite patch
    -- TextBoxWidget fills its internal blitbuffer (_bb) with
    -- self.bgcolor = COLOR_WHITE before each paintTo, even with
    -- bordersize=0 and without FrameContainer. This causes an opaque white
    -- background on book titles in "Detailed" and "Detailed with Cover" views,
    -- on the pagination bar text, and in any TextBoxWidget inside
    -- the FM when the wallpaper is active.
    --
    -- Reuses the same technique as UI.makeAlphaTextBox (sui_core.lua):
    --   1. renders the TBW into a shared 8-bit scratch buffer with bgcolor=white (normal)
    --   2. inverts the scratch buffer (text=white/mask, background=black/transparent)
    --   3. colorblitFromRGB32 composites with the original fgcolor over the
    --      destination bb (which already has the wallpaper painted underneath)
    --
    -- Only intervenes when: active wallpaper AND bgcolor == COLOR_WHITE (i.e.
    -- the default white background — custom bgcolors are respected).
    -- -----------------------------------------------------------------------
    local ok_tbw, TextBoxWidget = pcall(require, "ui/widget/textboxwidget")
    if ok_tbw and TextBoxWidget then
        local orig_tbw_pt = TextBoxWidget.paintTo
        installed[#installed + 1] = { TextBoxWidget, "paintTo", orig_tbw_pt }

        TextBoxWidget.paintTo = function(tbw_self, bb, x, y)
            if not (SUIWallpaper.styleGetWallpaperShowInFM()
                    and SUIStyle.isSurface(tbw_self.bgcolor)) then
                return orig_tbw_pt(tbw_self, bb, x, y)
            end

            local dimen = tbw_self:getSize()
            local w, h  = dimen.w, dimen.h
            if w <= 0 or h <= 0 then
                return orig_tbw_pt(tbw_self, bb, x, y)
            end

            local fgcolor = tbw_self.fgcolor or SUIStyle.COLOR.text_primary
            UI.paintWithAlphaMask(tbw_self, bb, x, y, w, h, fgcolor, orig_tbw_pt)
        end
    end

    -- -----------------------------------------------------------------------
    -- ProgressWidget bgcolor patch
    -- ProgressWidget (reading progress bar in mosaic and list views)
    -- is created with bgcolor = COLOR_WHITE and paints a background rectangle
    -- directly in paintTo, without going through FrameContainer.
    -- Fix: temporarily replace bgcolor with nil during paint to omit the
    -- white fill; the border and the fill bar (fillcolor/bordercolor)
    -- are drawn over the existing wallpaper.
    -- -----------------------------------------------------------------------
    local ok_pw, ProgressWidget = pcall(require, "ui/widget/progresswidget")
    if ok_pw and ProgressWidget then
        local Blitbuffer = require("ffi/blitbuffer")
        local orig_pw_pt = ProgressWidget.paintTo
        installed[#installed + 1] = { ProgressWidget, "paintTo", orig_pw_pt }

        ProgressWidget.paintTo = function(pw_self, bb, x, y)
            if SUIWallpaper.styleGetWallpaperShowInFM()
                    and SUIStyle.isSurface(pw_self.bgcolor) then
                local saved = pw_self.bgcolor
                pw_self.bgcolor = nil
                orig_pw_pt(pw_self, bb, x, y)
                pw_self.bgcolor = saved
            else
                orig_pw_pt(pw_self, bb, x, y)
            end
        end
    end

    HookState.track(state, installed)
end

-- Called by the wallpaper step of the window hooks after a fullscreen overlay (Collections,
-- History, etc.) has been wrapped with wrapWithNavbar and shown.
function M.injectWallpaperIntoFullscreenWidget(widget)
    if not widget then return end
    -- Only inject wallpaper into the known FM-style overlay widgets.
    -- Utility overlays that happen to set covers_fullscreen (SortWidget,
    -- PathChooser, etc.) must be left untouched.
    if not WALLPAPER_NAMES[widget.name] then return end
    _injectWallpaperIntoWidget(widget)
end

function M.install(plugin)
    M.patchWallpaperFM(plugin)
end

function M.uninstall(plugin)
    local FileManager = package.loaded["apps/filemanager/filemanager"]
    if FileManager and HookState.release(FileManager, WALLPAPER_STATE, plugin, true) then
        local IconWidget = package.loaded["ui/widget/iconwidget"]
        if IconWidget then IconWidget._simpleui_orig_init_for_scan = nil end
    end
end

return M
