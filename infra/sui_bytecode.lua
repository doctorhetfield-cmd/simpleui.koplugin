-- sui_bytecode.lua — Simple UI
-- Loads the plugin's modules from compiled copies, so that a start does not
-- parse their source. A copy is used only while it matches its source file and
-- the running LuaJIT; otherwise KOReader's own loader reads the source and the
-- module is queued, to be compiled and written later.
--
-- Copy: one header line (magic, stamp, length, crc32), then the bytecode with
-- its debug info, which keeps source paths and line numbers.
--
-- An update writes over the files of the running plugin. The sources of the
-- modules not loaded yet are kept aside first, and the session goes on with
-- them until KOReader restarts, so old and new code never run together.

local ffi = require("ffi")
local lfs = require("libs/libkoreader-lfs")

local M = {}

local MAGIC = "SUIBC1"
-- Seconds from the start to the first write, between writes, and to wait
-- again after user input.
local START_DELAY, STEP_DELAY, INPUT_DELAY = 5, 0.05, 2

local _root, _dir, _libz
-- Names of the modules to write, in load order; nil once a write failed.
local _queue = {}
local _writes_scheduled = false
-- Whether modules load from the sources kept aside.
local _use_kept = false

local function sourcePath(name) return _root .. "/" .. name .. ".lua" end
local function copyPath(name) return _dir .. "/" .. name:gsub("/", "~") .. ".bc" end
local function keptPath(name) return _dir .. "/" .. name:gsub("/", "~") .. ".src" end
-- Holds "complete" once every source is kept, something else until then.
local function markerPath() return _dir .. "/kept" end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

local function writeFile(path, data)
    local f = io.open(path, "wb")
    if not f then return false end
    local ok = f:write(data)
    return (f:close() and ok) and true or false
end

-- Deletes the files of the copies folder whose name matches one of `patterns`.
local function removeFiles(patterns)
    pcall(function()
        for entry in lfs.dir(_dir) do
            for _i, pattern in ipairs(patterns) do
                if entry:match(pattern) then os.remove(_dir .. "/" .. entry) break end
            end
        end
    end)
end

-- LuaJIT does not verify bytecode, so a damaged copy must never reach it.
local function checksum(data)
    return string.format("%08x", tonumber(_libz.crc32(0, data, #data)))
end

-- Identifies the source file as it is now and the LuaJIT that compiles it;
-- nil when there is no such file.
local function sourceStamp(path)
    local attr = lfs.attributes(path)
    if not attr or attr.mode ~= "file" then return nil end
    return table.concat({ path, attr.size, attr.modification, jit.version, jit.arch }, "|")
end

local function readCopy(name, stamp)
    local f = io.open(copyPath(name), "rb")
    if not f then return nil end
    local header, data = f:read("*l"), f:read("*a")
    f:close()
    if not (header and data)
            or header ~= table.concat({ MAGIC, stamp, #data, checksum(data) }, "\t") then
        return nil
    end
    return loadstring(data)
end

local function writeCopy(name, stamp, data)
    local path = copyPath(name)
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then return false end
    local ok = f:write(table.concat({ MAGIC, stamp, #data, checksum(data) }, "\t"), "\n", data)
    ok = f:close() and ok
    if ok and os.rename(tmp, path) then return true end
    os.remove(tmp)
    return false
end

local function loader(name)
    if not name:match("^[%w_/]*sui_[%w_]*$") then return nil end
    if _use_kept then
        local source = readFile(keptPath(name))
        if source then return assert(loadstring(source, "@" .. sourcePath(name))) end
    end
    local stamp = sourceStamp(sourcePath(name))
    if not stamp then return nil end
    local chunk = readCopy(name, stamp)
    if not chunk and _queue then _queue[#_queue + 1] = name end
    return chunk
end

--- Serves the modules under `root` (no trailing slash) from the copies in
--- `dir`. Idempotent. Returns false, changing nothing, when the folder or zlib
--- is unavailable.
function M.install(root, dir)
    if _root then return true end
    if not require("util").makePath(dir) then return false end
    local ok, libz = pcall(function()
        require("ffi/zlib_h")
        local lib = ffi.loadlib and ffi.loadlib("z", 1) or ffi.load("z")
        return lib.crc32 and lib
    end)
    if not (ok and libz) then return false end
    _root, _dir, _libz = root, dir, libz
    if lfs.attributes(markerPath()) then removeFiles{ "%.src$", "^kept$" } end
    table.insert(package.loaders, 2, loader)
    return true
end

--- Compiles and writes one queued module. Returns true while more remain. A
--- failed write ends the writing for this session.
function M.writeNext()
    local name = _queue and table.remove(_queue, 1)
    if not name then return false end
    local path = sourcePath(name)
    -- Stamped before it is read: a file replaced in between gets a stale copy,
    -- never a wrong one.
    local stamp = sourceStamp(path)
    local chunk = stamp and loadfile(path)
    if chunk and not writeCopy(name, stamp, string.dump(chunk)) then
        _queue = nil
        return false
    end
    return #_queue > 0
end

--- Deletes every copy. No-op before install().
function M.clear()
    if not _dir then return end
    removeFiles{ "%.bc$", "%.bc%.tmp$" }
end

--- Keeps the sources of the modules not loaded yet, before an update writes
--- over them. Does nothing when they are kept already. May run in a
--- subprocess: useKeptSources() reads the result from disk.
function M.keepSources()
    if not _dir or readFile(markerPath()) == "complete" then return end
    if not writeFile(markerPath(), "partial") then return end
    local function keep(prefix)
        for entry in lfs.dir(_root .. "/" .. prefix) do
            local mode = entry:sub(1, 1) ~= "." and prefix .. entry ~= "scripts"
                and (lfs.attributes(_root .. "/" .. prefix .. entry) or {}).mode
            local name = mode == "file" and entry:match("^(sui_[%w_]*)%.lua$")
            if mode == "directory" then
                keep(prefix .. entry .. "/")
            elseif name and package.loaded[prefix .. name] == nil then
                local source = readFile(sourcePath(prefix .. name))
                assert(source and writeFile(keptPath(prefix .. name), source))
            end
        end
    end
    if pcall(keep, "") then writeFile(markerPath(), "complete") end
end

--- Loads modules from the kept sources from now on, if they are all there.
function M.useKeptSources()
    if _dir and readFile(markerPath()) == "complete" then _use_kept = true end
end

--- Writes the queued modules one per step while the user is idle.
--- `event_hook` is UIManager's, `schedule(delay, fn)` runs fn later, and
--- `stopped()` ends the writing. A call while one is pending does nothing.
function M.scheduleWrites(event_hook, schedule, stopped)
    if _writes_scheduled then return end
    _writes_scheduled = true
    local had_input = false
    local function onInput() had_input = true end
    event_hook:register("InputEvent", onInput)
    local function step()
        if not stopped() then
            if had_input then
                had_input = false
                return schedule(INPUT_DELAY, step)
            end
            if M.writeNext() then return schedule(STEP_DELAY, step) end
        end
        event_hook:unregister("InputEvent", onInput)
        _writes_scheduled = false
    end
    schedule(START_DELAY, step)
end

return M
