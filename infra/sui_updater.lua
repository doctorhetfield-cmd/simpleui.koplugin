-- sui_updater.lua — Simple UI OTA Updater
--
-- Two modes of operation:
--   1. Automatic check on startup (24 h throttle via G_reader_settings).
--      A new version is offered once in the update dialog, outside the reader,
--      and a banner row tops the Settings window while it stays available.
--   2. Manual check triggered by the user ("Check for Updates" menu item).
--      Always hits the network, ignores the throttle.
--
-- Technical stack:
--   • socketutil with timeouts (avoids hangs on unstable networks)
--   • ltn12.sink.file for downloads (streams directly to disk, no ZIP in RAM)
--   • Native KOReader json.decode; regex fallback if unavailable
--   • Release notes shown before confirming install
--   • Trapper:dismissableRunInSubprocess (non-blocking UI, cancellable)
--   • State persisted in G_reader_settings (survives between sessions;
--     the update banner appears immediately on next startup)

local UIManager   = require("ui/uimanager")
local logger      = require("logger")
local util        = require("util")
local _           = require("infra/sui_i18n").translate
local UI          = require("infra/sui_core")
local Text        = require("infra/sui_text")

local Bytecode    = require("infra/sui_bytecode")

local function Dialogs() return require("features/dialogs/sui_dialogs") end

-- ---------------------------------------------------------------------------
-- Configuration
-- ---------------------------------------------------------------------------
local GITHUB_OWNER = "doctorhetfield-cmd"
local GITHUB_REPO  = "simpleui.koplugin"
local ASSET_NAME   = "simpleui.koplugin.zip"

local AUTO_CHECK_INTERVAL = 24 * 3600  -- seconds between automatic checks
local CHECK_NOTICE_SEC    = 45         -- manual check notice; the API request times out at 30 s

-- G_reader_settings keys — prefixed with "sui_upd_" to avoid collisions.
local GS_LAST_CHECK = "sui_upd_last_check"  -- number (timestamp)
local GS_HAS_UPDATE = "sui_upd_has_update"  -- boolean
local GS_LATEST_VER = "sui_upd_latest_ver"  -- string without "v"
local GS_DL_URL     = "sui_upd_dl_url"      -- string URL
local GS_NOTIFIED   = "sui_upd_notified_ver" -- version already offered by the auto-check

local _API_URL = string.format(
    "https://api.github.com/repos/%s/%s/releases/latest",
    GITHUB_OWNER, GITHUB_REPO
)

-- ---------------------------------------------------------------------------
-- Internals
-- ---------------------------------------------------------------------------

local M = {}

-- A forked child crashes on macOS (the emulator) as soon as it uses the
-- system network, so requests there run in the UI process. A subprocess that
-- ends without answering turns it off for the session.
M.subprocess_network = jit.os ~= "OSX"

-- Runs task in the UI process after its subprocess ended without answering,
-- and keeps the next requests of the session in the UI process.
local function _retryInProcess(task)
    logger.warn("simpleui updater: subprocess ended without answering, retrying in process")
    M.subprocess_network = false
    return task()
end

-- In-memory cache for the current session.
-- Initialised lazily by _load_persisted_state().
local _state_loaded = false
local _has_update   = false
local _latest_ver   = nil  -- string without "v", or nil
local _dl_url       = nil  -- URL for the asset ZIP, or nil
local _notes        = nil  -- release notes of the last check this session, or nil
local _auto_check_pending = false  -- an auto-check is scheduled or in flight

-- Plugin directory — resolved once at module load time.
local _plugin_dir = require("infra/sui_paths").getPluginDirNoSlash()
if not _plugin_dir or _plugin_dir == "" or _plugin_dir == "." then
    _plugin_dir = "/mnt/us/extensions/simpleui.koplugin"
end

-- ---------------------------------------------------------------------------
-- Helpers: version
-- ---------------------------------------------------------------------------

local function _currentVersion()
    -- dofile with the absolute path reads this plugin's _meta.lua; require
    -- would share one cache entry across every plugin's "_meta".
    local ok, meta = pcall(dofile, _plugin_dir .. "/_meta.lua")
    if ok and type(meta) == "table" and meta.version then return meta.version end
    return "0.0.0"
end

-- Returns true if version `a` is strictly greater than `b`.
-- Supports "v1.2.3", "1.2.3", "1.2.3-beta1" (suffixes are ignored).
local function _versionGt(a, b)
    local function parts(v)
        v = (v or ""):match("^v?(.-)[-+]") or (v or ""):match("^v?(.+)$") or ""
        local t = {}
        for n in (v .. "."):gmatch("(%d+)%.") do t[#t + 1] = tonumber(n) or 0 end
        while #t < 3 do t[#t + 1] = 0 end
        return t
    end
    local pa, pb = parts(a), parts(b)
    for i = 1, 3 do
        if pa[i] > pb[i] then return true end
        if pa[i] < pb[i] then return false end
    end
    return false
end

local function _isValidAssetUrl(url)
    return type(url) == "string"
        and url:find("/releases/download/", 1, true) ~= nil
end

-- ---------------------------------------------------------------------------
-- G_reader_settings accessor — guarded for use outside KOReader (e.g. tests)
-- ---------------------------------------------------------------------------

local function _gs()
    local ok, gs = pcall(function() return G_reader_settings end)
    return ok and gs or nil
end

-- ---------------------------------------------------------------------------
-- Persistence
-- ---------------------------------------------------------------------------

local function _load_persisted_state()
    if _state_loaded then return end
    _state_loaded = true

    local gs = _gs()
    if not gs then return end

    _has_update = gs:readSetting(GS_HAS_UPDATE) == true
    local ver   = gs:readSetting(GS_LATEST_VER)
    _latest_ver = (type(ver) == "string" and ver ~= "") and ver or nil
    local url   = gs:readSetting(GS_DL_URL)
    _dl_url     = _isValidAssetUrl(url) and url or nil

    -- Discard stale state (e.g. update already installed).
    if _has_update and not _versionGt(_latest_ver or "", _currentVersion()) then
        _has_update = false
        _latest_ver = nil
        _dl_url     = nil
        gs:saveSetting(GS_HAS_UPDATE, false)
        gs:saveSetting(GS_LATEST_VER, "")
        gs:saveSetting(GS_DL_URL,     "")
        pcall(gs.flush, gs)
    end
end

local function _persist_state(now)
    local gs = _gs()
    if not gs then return end
    if now then gs:saveSetting(GS_LAST_CHECK, now) end
    gs:saveSetting(GS_HAS_UPDATE, _has_update)
    gs:saveSetting(GS_LATEST_VER, _latest_ver or "")
    gs:saveSetting(GS_DL_URL,     _dl_url     or "")
    pcall(gs.flush, gs)
end

local function _clear_update_state()
    _has_update = false
    _latest_ver = nil
    _dl_url     = nil
    local gs = _gs()
    if not gs then return end
    gs:saveSetting(GS_HAS_UPDATE, false)
    gs:saveSetting(GS_LATEST_VER, "")
    gs:saveSetting(GS_DL_URL,     "")
    pcall(gs.flush, gs)
end

-- ---------------------------------------------------------------------------
-- HTTP
-- ---------------------------------------------------------------------------

local function _httpGet(url)
    local ok_su, socketutil = pcall(require, "socketutil")
    local http   = require("socket/http")
    local ltn12  = require("ltn12")
    local socket = require("socket")

    if ok_su then
        socketutil:set_timeout(
            socketutil.LARGE_BLOCK_TIMEOUT,
            socketutil.LARGE_TOTAL_TIMEOUT
        )
    end

    local chunks = {}
    local code, headers, status = socket.skip(1, http.request({
        url     = url,
        method  = "GET",
        headers = {
            ["User-Agent"] = "KOReader-SimpleUI-Updater/2.0",
            ["Accept"]     = "application/vnd.github.v3+json",
        },
        sink     = ltn12.sink.table(chunks),
        redirect = true,
    }))

    if ok_su then socketutil:reset_timeout() end

    if ok_su and (
        code == socketutil.TIMEOUT_CODE or
        code == socketutil.SSL_HANDSHAKE_CODE or
        code == socketutil.SINK_TIMEOUT_CODE
    ) then
        return nil, "timeout (" .. tostring(code) .. ")"
    end

    if headers == nil then
        return nil, "network error (" .. tostring(code or status) .. ")"
    end

    if code == 200 then return table.concat(chunks) end
    return nil, string.format("HTTP %s", tostring(code))
end

local function _httpGetToFile(url, dest_path)
    local ok_su, socketutil = pcall(require, "socketutil")
    local http   = require("socket/http")
    local ltn12  = require("ltn12")
    local socket = require("socket")

    local fh, err_open = io.open(dest_path, "wb")
    if not fh then return nil, "cannot create file: " .. tostring(err_open) end

    if ok_su then
        socketutil:set_timeout(
            socketutil.FILE_BLOCK_TIMEOUT,
            socketutil.FILE_TOTAL_TIMEOUT
        )
    end

    local code, headers, status = socket.skip(1, http.request({
        url     = url,
        method  = "GET",
        headers = { ["User-Agent"] = "KOReader-SimpleUI-Updater/2.0" },
        sink    = ltn12.sink.file(fh),   -- stream directly to disk
        redirect = true,
    }))

    if ok_su then socketutil:reset_timeout() end
    -- ltn12.sink.file closes fh automatically.

    if ok_su and (
        code == socketutil.TIMEOUT_CODE or
        code == socketutil.SSL_HANDSHAKE_CODE or
        code == socketutil.SINK_TIMEOUT_CODE
    ) then
        pcall(os.remove, dest_path)
        return nil, "timeout (" .. tostring(code) .. ")"
    end

    if headers == nil then
        pcall(os.remove, dest_path)
        return nil, "network error (" .. tostring(code or status) .. ")"
    end

    if code == 200 then return true end
    pcall(os.remove, dest_path)
    return nil, string.format("HTTP %s", tostring(code))
end

-- ---------------------------------------------------------------------------
-- GitHub API response parsing
-- ---------------------------------------------------------------------------

local function _parseRelease(body)
    local ok_j, json = pcall(require, "json")

    if not ok_j then
        -- Regex fallback for KOReader builds that lack the json module.
        logger.warn("simpleui updater: json module unavailable, using regex fallback")
        local function jsonStr(key)
            return body:match('"' .. key .. '"%s*:%s*"([^"]*)"')
        end
        local tag = jsonStr("tag_name")
        if not tag then return nil, "could not parse tag_name" end
        local asset_pat = '"browser_download_url"%s*:%s*"([^"]*'
            .. ASSET_NAME:gsub("%.", "%%.") .. '[^"]*)"'
        local download_url = body:match(asset_pat)
        local notes = body:match('"body"%s*:%s*"(.-)"%s*[,}]')
        if notes then
            notes = notes:gsub("\\n", "\n"):gsub("\\r", "")
                        :gsub('\\"', '"'):gsub("\\\\", "\\")
        end
        return {
            version      = tag:match("v?(.*)"),
            download_url = download_url,
            notes        = (notes and notes ~= "") and notes or nil,
        }
    end

    local ok_d, data = pcall(json.decode, body)
    if not ok_d or type(data) ~= "table" then
        return nil, "JSON parse error: " .. tostring(data)
    end

    local tag = data.tag_name
    if not tag then return nil, "tag_name missing from API response" end

    local download_url
    for _, asset in ipairs(data.assets or {}) do
        if asset.name == ASSET_NAME then
            download_url = asset.browser_download_url
            break
        end
    end

    local notes = data.body
    if notes and notes ~= "" then
        notes = notes:gsub("#+%s*", "")           -- headings markdown
        notes = notes:gsub("%*%*(.-)%*%*", "%1")  -- bold **
        notes = notes:gsub("`(.-)`", "%1")         -- code inline
        notes = notes:gsub("\r\n", "\n"):gsub("\r", "\n")
        notes = Text.truncate(notes, 600)
        notes = util.trim(notes)
    end

    return {
        version      = tag:match("v?(.*)"),
        download_url = download_url,
        notes        = (notes and notes ~= "") and notes or nil,
        html_url     = data.html_url,
    }
end

-- ---------------------------------------------------------------------------
-- Unzip
-- ---------------------------------------------------------------------------

-- Extract the update ZIP using KOReader's built-in archive reader
-- (ffi/archiver, exposed via Device:unpackArchive). This is the same
-- mechanism KOReader itself uses for its own OTA self-update, so it works
-- on every platform without shelling out to a system "unzip" binary.
-- Some platforms (notably Android, where KOReader runs sandboxed with no
-- command-line tools available to the process) have no "unzip" executable
-- at all, which made the previous os.execute()-based approach fail with
-- exit 127 ("command not found").
--
-- with_stripped_root = false: the release ZIP already contains a top-level
-- "simpleui.koplugin/" directory, and dest_dir is the *parent* of the
-- plugin directory, so the archive's own root must be preserved.
local function _unzip(zip_path, dest_dir)
    local ok_dev, Device = pcall(require, "device")
    if ok_dev and Device and Device.unpackArchive then
        local ok, err = Device:unpackArchive(zip_path, dest_dir, false)
        if not ok then
            return nil, tostring(err or "unpackArchive failed")
        end
        return true
    end

    -- Fallback for the unlikely case that ffi/archiver is unavailable
    -- (e.g. an unusual custom build). Only useful on desktop-like targets
    -- where a system "unzip" is actually on PATH.
    logger.warn("simpleui updater: ffi/archiver unavailable, falling back to system unzip")
    local ret = os.execute(string.format("unzip -o -q %q -d %q", zip_path, dest_dir))
    if ret ~= 0 and ret ~= true then
        return nil, "unzip failed (exit " .. tostring(ret) .. ")"
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Temporary path for the update ZIP
-- ---------------------------------------------------------------------------

local function _tmpZipPath()
    -- Candidate paths in preference order.
    -- Each is probed with "wb" (binary write) — the same mode used by the
    -- actual download — so a successful probe guarantees the download will
    -- also succeed.  Using "w" (text) for the probe masked failures on some
    -- devices where text-mode open succeeded but binary-mode open did not.
    local candidates = {}

    local ok, DS = pcall(require, "datastorage")
    if ok and DS then
        local dir = DS:getSettingsDir()
        if dir then candidates[#candidates + 1] = dir .. "/simpleui_update.zip" end
    end
    candidates[#candidates + 1] = "/tmp/simpleui_update.zip"
    candidates[#candidates + 1] = _plugin_dir .. "/simpleui_update.zip"

    for _, path in ipairs(candidates) do
        local fh = io.open(path, "wb")
        if fh then fh:close(); os.remove(path); return path end
    end

    -- Last-resort fallback: return the plugin dir path even without a
    -- successful probe (the download will fail with a clear error if it
    -- really is not writable, rather than returning nil here).
    return _plugin_dir .. "/simpleui_update.zip"
end

-- ---------------------------------------------------------------------------
-- UI helpers
-- ---------------------------------------------------------------------------

local function _closeWidget(w)
    if w then UIManager:close(w) end
end

-- ---------------------------------------------------------------------------
-- Pure fetch — intended to run inside a subprocess
-- ---------------------------------------------------------------------------

local function _doFetch()
    local body, err = _httpGet(_API_URL)
    if not body then return { error = err } end
    local release, parse_err = _parseRelease(body)
    if not release then return { error = "parse error: " .. tostring(parse_err) } end
    return release
end

-- ---------------------------------------------------------------------------
-- Download and installation
-- ---------------------------------------------------------------------------

local function _applyUpdate(download_url, new_version)
    local tmp_zip    = _tmpZipPath()
    local parent_dir = _plugin_dir:match("^(.+)/[^/]+$") or _plugin_dir

    local progress_msg = UI.Notify.toast(string.format(_("Downloading Simple UI %s…"), new_version), 120)

    local ok_tr, Trapper = pcall(require, "ui/trapper")

    local function doDownloadAndInstall()
        local dl_ok, dl_err = _httpGetToFile(download_url, tmp_zip)
        if not dl_ok then
            return { success = false, stage = "download", err = dl_err }
        end
        Bytecode.keepSources()
        local uz_ok, uz_err = _unzip(tmp_zip, parent_dir)
        os.remove(tmp_zip)
        if not uz_ok then
            return { success = false, stage = "unzip", err = uz_err }
        end
        return { success = true }
    end

    local function handleInstallResult(result)
        Bytecode.useKeptSources()
        _closeWidget(progress_msg)
        if not result or not result.success then
            local stage = result and result.stage or "unknown"
            local err   = result and result.err   or "unknown error"
            logger.err("simpleui updater: failed in", stage, "-", err)
            UI.Notify.toast(stage == "download"
                    and (_("Download error: ") .. tostring(err))
                    or  (_("Extraction error: ") .. tostring(err)), 4)
            return
        end
        _clear_update_state()
        Dialogs().askRestart{
            text = string.format(
                _("Simple UI %s installed.\n\nRestart KOReader to apply the update?"),
                new_version
            ),
        }
    end

    if M.subprocess_network and ok_tr and Trapper and Trapper.dismissableRunInSubprocess then
        -- The subprocess only runs off the UI loop inside a Trapper coroutine.
        Trapper:wrap(function()
            local completed, result = Trapper:dismissableRunInSubprocess(
                doDownloadAndInstall, progress_msg)
            if completed then
                result = result or _retryInProcess(doDownloadAndInstall)
                UIManager:scheduleIn(0.2, function() handleInstallResult(result) end)
            elseif completed == false then
                Bytecode.useKeptSources()
                _closeWidget(progress_msg)
                pcall(os.remove, tmp_zip)
                UI.Notify.toast(_("Update cancelled."), 4)
            end
        end)
    else
        -- Synchronous fallback (no Trapper): avoids blocking the UI via scheduleIn.
        UIManager:scheduleIn(0.3, function()
            handleInstallResult(doDownloadAndInstall())
        end)
    end
end

-- ---------------------------------------------------------------------------
-- Confirmation dialog with release notes
-- ---------------------------------------------------------------------------

local function _showUpdateDialog(release, current, cancel_text)
    local latest       = release.version
    local download_url = release.download_url
    local notes        = release.notes

    if not _versionGt(latest, current) then
        logger.info("simpleui updater: already up to date (" .. current .. ")")
        UI.Notify.toast(string.format(_("Simple UI is up to date (%s)."), current), 4)
        return
    end

    logger.info("simpleui updater: new version available:", latest)
    local gs = _gs()
    if gs then gs:saveSetting(GS_NOTIFIED, latest) end
    cancel_text = cancel_text or _("Cancel")

    local header     = string.format(_("Simple UI %s is available!\nYou have %s."), latest, current)
    local notes_block = notes and ("\n\n" .. _("What's new:") .. "\n" .. notes) or ""

    if not download_url then
        Dialogs().confirm{
            text        = header .. notes_block
                       .. "\n\n" .. _("No download file found.\n\nOpen the releases page?"),
            ok_text     = _("Open in browser"),
            cancel_text = cancel_text,
            ok_callback = function()
                local Device = require("device")
                if Device:canOpenLink() then
                    Device:openLink(string.format(
                        "https://github.com/%s/%s/releases/latest",
                        GITHUB_OWNER, GITHUB_REPO
                    ))
                end
            end,
        }
        return
    end

    Dialogs().confirm{
        text        = header .. notes_block .. "\n\n" .. _("Download and install now?"),
        ok_text     = _("Download and install"),
        cancel_text = cancel_text,
        ok_callback = function() _applyUpdate(download_url, latest) end,
    }
end

-- ---------------------------------------------------------------------------
-- Background check with result persistence
-- ---------------------------------------------------------------------------

local FETCH_POLL_SEC = 1  -- seconds between checks for the fetch subprocess

-- Runs _doFetch in a subprocess and calls on_done(release) from the UI loop,
-- so a slow network never blocks the UI; in the UI process where
-- subprocess_network is off.
local function _fetchInBackground(on_done)
    if not M.subprocess_network then
        on_done(_doFetch())
        return
    end
    local ffiutil = require("ffi/util")
    local buffer  = require("string.buffer")
    local pid, read_fd = ffiutil.runInSubProcess(function(_pid, write_fd)
        local ok, release = pcall(_doFetch)
        if not ok then release = { error = tostring(release) } end
        local ok_enc, str = pcall(buffer.encode, release)
        ffiutil.writeToFD(write_fd, ok_enc and str or "", true)
    end, true)
    if not pid then
        on_done(_retryInProcess(_doFetch))
        return
    end
    local function poll()
        local done  = ffiutil.isSubProcessDone(pid)
        local ready = ffiutil.getNonBlockingReadSize(read_fd) ~= 0
        if not (done or ready) then
            UIManager:scheduleIn(FETCH_POLL_SEC, poll)
            return
        end
        local str = ffiutil.readAllFromFD(read_fd)
        -- The child exits right after writing; reap it so it is no zombie.
        if not done then
            local function reap()
                if not ffiutil.isSubProcessDone(pid) then UIManager:scheduleIn(1, reap) end
            end
            reap()
        end
        local ok, release = pcall(buffer.decode, str)
        if not (ok and type(release) == "table") then release = _retryInProcess(_doFetch) end
        on_done(release)
    end
    UIManager:scheduleIn(FETCH_POLL_SEC, poll)
end

local function _storeCheckResult(release)
    if release.error then
        logger.warn("simpleui updater: check error:", release.error)
        return
    end

    local current = _currentVersion()
    _latest_ver   = release.version
    _dl_url       = _isValidAssetUrl(release.download_url) and release.download_url or nil
    _notes        = release.notes
    _has_update   = _versionGt(_latest_ver, current)

    if _has_update then
        logger.info("simpleui updater: new version available:", _latest_ver, "current:", current)
    else
        logger.dbg("simpleui updater: up to date:", current)
    end

    _persist_state(os.time())
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

--- Returns true when a newer version has been detected.
--- Uses the in-memory cache (no I/O after the first call).
function M.hasUpdate()
    _load_persisted_state()
    return _has_update
end

--- Returns the latest detected version string (without "v" prefix), or nil.
function M.latestVersion()
    _load_persisted_state()
    return _latest_ver
end

-- Offers the known update once per version, outside the reader; a version
-- found while reading is offered on the next FileManager start.
local function _notifyIfDue()
    if not _has_update then return end
    local RUI = package.loaded["apps/reader/readerui"]
    if RUI and RUI.instance then return end
    local gs = _gs()
    if not gs or gs:readSetting(GS_NOTIFIED) == _latest_ver then return end
    _showUpdateDialog({ version = _latest_ver, download_url = _dl_url, notes = _notes },
        _currentVersion(), _("Later"))
end

--- Automatic check — called once on plugin startup.
---
--- • Always loads persisted state so hasUpdate() is correct immediately.
--- • Only hits the network if more than AUTO_CHECK_INTERVAL seconds have
---   elapsed since the last successful check.
--- • The result is written to G_reader_settings; a known update is offered
---   once per version outside the reader (_notifyIfDue).
function M.scheduleAutoCheck()
    -- Opt-in only: skip silently if the user has not enabled auto-check.
    -- SUISettings:isTrue() returns false for missing keys → disabled by default.
    local ok_s, SUISettings = pcall(require, "infra/sui_store")
    if not ok_s or not SUISettings then return end
    if not SUISettings:isTrue("simpleui_updater_auto_check") then
        logger.dbg("simpleui updater: auto-check disabled — skipping")
        return
    end

    _load_persisted_state()

    local gs   = _gs()
    local now  = os.time()
    local last = (gs and gs:readSetting(GS_LAST_CHECK)) or 0
    if type(last) ~= "number" then last = 0 end

    if (now - last) < AUTO_CHECK_INTERVAL then
        logger.dbg("simpleui updater: auto-check within throttle — skip")
        _notifyIfDue()
        return
    end
    -- Every plugin instance schedules a check; only one may be in flight.
    if _auto_check_pending then return end
    _auto_check_pending = true

    -- Network call: runs 5 s after startup to avoid delaying the first paint.
    -- IMPORTANT: for the silent auto-check we must NEVER prompt the user to
    -- connect Wi-Fi. runWhenOnline calls beforeWifiAction when offline, which
    -- shows a dialog or turns Wi-Fi on automatically — both are unacceptable
    -- for a background check the user did not explicitly trigger.
    -- Instead: only proceed if the network is already online. If it is not,
    -- skip silently. The 24-hour throttle ensures we try again on the next
    -- startup where the device happens to be connected already.
    UIManager:scheduleIn(5, function()
        local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
        local already_online = ok_nm and NetworkMgr
            and (NetworkMgr.isOnline and NetworkMgr:isOnline()
                or (NetworkMgr.isConnected and NetworkMgr:isConnected()))
        if not already_online then
            logger.dbg("simpleui updater: auto-check skip — network not online")
            _auto_check_pending = false
            _notifyIfDue()
            return
        end
        _fetchInBackground(function(release)
            _auto_check_pending = false
            _storeCheckResult(release)
            _notifyIfDue()
        end)
    end)

end

--- Manual check — triggered by the "Check for Updates" menu item.
--- Always hits the network (ignores throttle) and shows UI with the result.
function M.checkForUpdates()
    local current = _currentVersion()
    local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
    if ok_nm and NetworkMgr and NetworkMgr.runWhenOnline then
        NetworkMgr:runWhenOnline(function()
            M._doManualCheck(current)
        end)
        return
    end
    M._doManualCheck(current)
end

--- Internal logic for the manual check (kept separate to keep checkForUpdates
--- clean and to allow direct calls in tests).
function M._doManualCheck(current)
    local ok_tr, Trapper = pcall(require, "ui/trapper")
    -- The notice is the check's trap: its timeout cancels the check, so it
    -- outlasts the request's own total timeout.
    local checking_msg   = UI.Notify.toast(_("Checking for updates…"), CHECK_NOTICE_SEC)

    local function handleCheckResult(release)
        _closeWidget(checking_msg)
        if not release then
            UI.Notify.toast(_("Error checking for updates."), 4)
            return
        end
        if release.error then
            logger.err("simpleui updater:", release.error)
            UI.Notify.toast(_("Error checking for updates: ") .. tostring(release.error), 4)
            return
        end
        -- Persist the result so the next startup can show the banner
        -- without needing a network request.
        _latest_ver = release.version
        _dl_url     = _isValidAssetUrl(release.download_url) and release.download_url or nil
        _has_update = _versionGt(_latest_ver, current)
        _persist_state(os.time())

        _showUpdateDialog(release, current)
    end

    if M.subprocess_network and ok_tr and Trapper and Trapper.dismissableRunInSubprocess then
        -- The subprocess only runs off the UI loop inside a Trapper coroutine.
        Trapper:wrap(function()
            local completed, result = Trapper:dismissableRunInSubprocess(_doFetch, checking_msg)
            if completed then
                result = result or _retryInProcess(_doFetch)
                UIManager:scheduleIn(0.2, function() handleCheckResult(result) end)
            elseif completed == false then
                _closeWidget(checking_msg)
                UI.Notify.toast(_("Update check cancelled."), 4)
            end
        end)
    else
        UIManager:scheduleIn(0.3, function()
            handleCheckResult(_doFetch())
        end)
    end
end

--- Returns a menu item when an update is available; nil otherwise.
--- Called when building the About menu — uses in-memory cache (zero I/O).
function M.build_update_banner_item()
    _load_persisted_state()
    if not _has_update then return nil end
    local label = _latest_ver and ("v" .. _latest_ver) or _("latest")
    return {
        text           = string.format(_("⬆ Update available: %s"), label),
        keep_menu_open = true,
        callback       = function()
            M.checkForUpdates()
        end,
    }
end

return M
