-- sui_foldercovers_settings.lua — Simple UI
-- Settings of the library covers: folder and book covers, captions, the fade
-- of finished books and the details of the list rows.

local lfs          = require("libs/libkoreader-lfs")
local logger       = require("logger")
local util         = require("util")
local Backdrop     = require("infra/sui_backdrop")
local Config       = require("infra/sui_config")
local Paths        = require("infra/sui_paths")
local SUISettings  = require("infra/sui_store")
local CE           = require("features/sui_cover_elements")
local Finished     = require("features/library/sui_finished_books")
local SUIStyle     = require("features/sui_style")
local SUIWallpaper = require("features/sui_wallpaper")

local SK = {
    enabled           = "simpleui_fc_enabled",
    hide_underline    = "simpleui_fc_hide_underline",
    cover_mode        = "simpleui_fc_cover_mode",
    series_grouping   = "simpleui_fc_series_grouping",
    subfolder_cover   = "simpleui_fc_subfolder_cover",
    recursive_cover   = "simpleui_fc_recursive_cover",
    deep_folders      = "simpleui_fc_deep_folders",
    captions_show     = "simpleui_fc_captions_show",
    captions_content  = "simpleui_fc_captions_content",
    legacy_title_strip  = "simpleui_fc_show_title_strip",
    legacy_author_strip = "simpleui_fc_show_author_strip",
    fade_amount       = "simpleui_fc_fade_amount",
    hint_opened       = "simpleui_fc_hint_opened",
    list_progress_bar   = "simpleui_lib_list_progress_bar",
    list_tags           = "simpleui_lib_list_tags",
    list_file_size      = "simpleui_lib_list_file_size",
    list_progress_style = "simpleui_lib_list_progress_style",
}

local M = {}

local function _getFlag(key)    return SUISettings:readSetting(key) ~= false end
local function _setFlag(key, v) SUISettings:saveSetting(key, v)              end

-- Looks of the cover strip surface, with and without a wallpaper behind it.
-- Opacity applies over a wallpaper only; tone and frame always apply. Rebuilt
-- only when a setting changes, so they are shared and must not be modified.
local _stripLookOverWallpaper = SUISettings.memoize(function()
    return Backdrop.resolve(SUIWallpaper.COVER_STRIP, Backdrop.readStrength(SUIWallpaper.COVER_STRIP))
end)
local _stripLookSolid = SUISettings.memoize(function()
    return Backdrop.resolve(SUIWallpaper.COVER_STRIP, Backdrop.STRENGTH_MAX)
end)

-- Look of the cover strip surface, drawn over a wallpaper or not.
function M.stripLook(over_wallpaper)
    if over_wallpaper then return _stripLookOverWallpaper() end
    return _stripLookSolid()
end

-- Badge settings every book cell reads, read again only after a setting changes.
M.badgeSettings = SUISettings.memoize(function()
    return {
        progress_mode = CE.progressMode(),
        show_pages    = CE.isShown("pages"),
        show_series   = CE.isShown("series"),
        new_mode      = CE.isShown("new") and CE.getVariant("new") or nil,
        scale         = CE.getScale(),
        color_pages    = CE.getColor("pages"),
        color_series   = CE.getColor("series"),
        color_progress = CE.getColor("progress"),
        color_new      = CE.getColor("new"),
    }
end)

function M.isEnabled()   return SUISettings:isTrue(SK.enabled)  end
function M.setEnabled(v) SUISettings:saveSetting(SK.enabled, v) end

-- Dogear on the list rows of opened books in the library; off by default.
function M.getHintOpened()  return SUISettings:isTrue(SK.hint_opened) end
function M.setHintOpened(v) SUISettings:saveSetting(SK.hint_opened, v) end

function M.getHideUnderline()  return _getFlag(SK.hide_underline) end
function M.setHideUnderline(v) _setFlag(SK.hide_underline, v)     end

-- Focus underline of the library items.
function M.underlineColor()
    return M.getHideUnderline() and SUIStyle.COLOR.surface or SUIStyle.COLOR.text_primary
end

-- "default" = scale-to-fit; "2_3" = force 2:3 aspect ratio.
function M.getCoverMode()  return SUISettings:readSetting(SK.cover_mode) or "default" end
function M.setCoverMode(v) SUISettings:saveSetting(SK.cover_mode, v)                  end

-- Virtual series folders in the mosaic, enabled per browse mode (see
-- sui_library_browse.MODES): "normal" is the filesystem view.
local function _seriesGroupingKey(mode) return SK.series_grouping .. "_" .. mode end
function M.getSeriesGrouping(mode)    return SUISettings:isTrue(_seriesGroupingKey(mode)) end
function M.setSeriesGrouping(mode, v) _setFlag(_seriesGroupingKey(mode), v)               end

-- Placeholder cover for folders with no direct ebooks.
function M.getSubfolderCover()  return SUISettings:isTrue(SK.subfolder_cover) end
function M.setSubfolderCover(v) _setFlag(SK.subfolder_cover, v)               end

-- Scan up to 3 subfolder levels for a cached cover.
function M.getRecursiveCover()  return SUISettings:isTrue(SK.recursive_cover) end
function M.setRecursiveCover(v) _setFlag(SK.recursive_cover, v)               end

-- Folders that search every subfolder level for a cover: { [dir_path] = true },
-- loaded lazily, mutated in place, saved on every write.
local _deep_folders
local function _deepFolders()
    if not _deep_folders then
        _deep_folders = SUISettings:readSetting(SK.deep_folders) or {}
    end
    return _deep_folders
end
function M.getDeepSearch(dir_path) return _deepFolders()[dir_path] == true end
function M.setDeepSearch(dir_path, on)
    _deepFolders()[dir_path] = on and true or nil
    SUISettings:saveSetting(SK.deep_folders, _deep_folders)
end

-- Moves the deep-search flags of `path` and its subfolders to `new_path`, or
-- drops them when `new_path` is nil (folder deleted).
function M.moveDeepSearch(path, new_path)
    local folders, moved = _deepFolders(), {}
    for dir in pairs(folders) do
        if Paths.rebase(dir, path, path) then moved[#moved + 1] = dir end
    end
    if #moved == 0 then return end
    for _, dir in ipairs(moved) do folders[dir] = nil end
    if new_path then
        for _, dir in ipairs(moved) do folders[Paths.rebase(dir, path, new_path)] = true end
    end
    SUISettings:saveSetting(SK.deep_folders, folders)
end

-- Library captions: the title (and author) strip below mosaic covers.
-- "title_author" is the default content. A restart applies a change, since
-- the strip patches the mosaic item at install.
local CAPTIONS_CONTENT = { "title", "title_author" }
function M.getCaptionsShow()    return SUISettings:isTrue(SK.captions_show) end
function M.setCaptionsShow(v)   SUISettings:saveSetting(SK.captions_show, v) end
function M.getCaptionsContent()
    return Config.readChoice(SK.captions_content, CAPTIONS_CONTENT, "title_author")
end
function M.setCaptionsContent(v) SUISettings:saveSetting(SK.captions_content, v) end

-- Moves the two strip flags of earlier versions to the captions keys.
function M.migrateLegacyCaptions()
    local title, author = SUISettings:get(SK.legacy_title_strip), SUISettings:get(SK.legacy_author_strip)
    if title ~= nil or author ~= nil then
        local shown = title == true or author == true
        if SUISettings:get(SK.captions_show) == nil then SUISettings:setNoFlush(SK.captions_show, shown) end
        if shown and SUISettings:get(SK.captions_content) == nil then
            SUISettings:setNoFlush(SK.captions_content, author == true and "title_author" or "title")
        end
    end
    SUISettings:delNoFlush(SK.legacy_title_strip)
    SUISettings:delNoFlush(SK.legacy_author_strip)
    logger.info("simpleui: migration v13 — library captions settings moved to the captions keys")
end

-- Fade intensity of finished book covers in mosaic view (the "fade" mode of
-- sui_finished_books.lua): integer percentage 10–90, default 50.
-- Stored and exposed as an integer % so the spin dialog needs no unit conversion.
M.FADE_AMOUNT_MIN  = 10
M.FADE_AMOUNT_MAX  = 90
M.FADE_AMOUNT_DEF  = 50
M.FADE_AMOUNT_STEP = 5

function M.getFadeAmountPct()
    local v = SUISettings:readSetting(SK.fade_amount)
    return (v and tonumber(v)) or M.FADE_AMOUNT_DEF
end
function M.setFadeAmountPct(v)
    v = math.max(M.FADE_AMOUNT_MIN, math.min(M.FADE_AMOUNT_MAX, math.floor(tonumber(v) or M.FADE_AMOUNT_DEF)))
    SUISettings:saveSetting(SK.fade_amount, v)
end
-- lightenRect expects a 0.0–1.0 float.
function M.getFadeAmount() return M.getFadeAmountPct() / 100 end

-- Fade of a book with this status, nil when it is drawn as it is.
function M.fadeFor(status)
    return status == "complete" and Finished.isFaded() and M.getFadeAmount() or nil
end

-- Progress bar of the list rows: on by default, drawn as the Style menu's
-- bar ("style") or as dots.
M.LIST_PROGRESS_STYLES = { "style", "dots" }
function M.getListProgressBar() return SUISettings:nilOrTrue(SK.list_progress_bar) end
function M.setListProgressBar(on) SUISettings:saveSetting(SK.list_progress_bar, on and true or false) end
function M.getListTags() return SUISettings:nilOrTrue(SK.list_tags) end
function M.setListTags(on) SUISettings:saveSetting(SK.list_tags, on and true or false) end
-- File info of the list rows shows the file size whatever the sort order
-- (on by default); off, the sort order picks the detail shown.
function M.getListFileSize() return SUISettings:nilOrTrue(SK.list_file_size) end
function M.setListFileSize(on) SUISettings:saveSetting(SK.list_file_size, on and true or false) end
-- File size of a list row, with the file browser's collection mark.
function M.listFileSizeText(entry, path)
    local attr = entry and entry.attr
    local text = util.getFriendlySize((attr and attr.size) or lfs.attributes(path, "size") or 0)
    if require("readcollection"):isFileInCollections(path) then text = "\u{2606} " .. text end
    return text
end
function M.getListProgressStyle()
    return Config.readChoice(SK.list_progress_style, M.LIST_PROGRESS_STYLES, "style")
end
function M.setListProgressStyle(style)
    SUISettings:saveSetting(SK.list_progress_style,
        Config.resolveChoice(style, M.LIST_PROGRESS_STYLES, "style"))
end

return M
