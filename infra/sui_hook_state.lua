-- sui_hook_state.lua — Simple UI
--
-- Install and removal state for hooks on KOReader classes and modules.
--
-- KOReader creates one plugin instance per host UI (file manager, reader) and
-- recreates them on every book open and close. Every instance runs installAll;
-- teardownAll runs only when the plugin is unloaded, so most instances are
-- dropped without it. A hook that wraps a class function must therefore be
-- safe against repeated installs, out-of-order teardowns and no teardown at
-- all: hook state holds its users weakly and wrappers never capture an
-- instance.
--
-- Rules for any patch of a class or module function:
--   1. Install through acquire: it returns nil when the hooks already exist,
--      so a function is never wrapped twice.
--   2. Register each wrapper (add, or track for an assignment made in place)
--      so it can be removed.
--   3. Release through release in teardownAll, forced: the plugin is being
--      unloaded, so no hook may outlive it. Unforced, hooks are removed only
--      when the last instance using them is gone.
--   4. Keep hook state on the patched class, never on the plugin instance or
--      in a module local: instances and modules are recreated, classes are not.
--   5. Resolve the current plugin through the live plugin pointer inside
--      wrappers; the instance captured at install time may be stale.
--   6. Release hooks in the reverse order they were installed: a wrapper is
--      restored only while it is still the outermost one.
--   7. Wrappers must be idempotent per call and must restore any temporary
--      field they change, even on error.
--
-- Instance-level hooks die with their instance and keep a guard on it.
--
-- A patch that skips these rules stacks one wrapper per instance, and its
-- effect grows with every book opened.

local M = {}

-- Registers `owner` as a user of the hooks stored on `target` under
-- `state_key`. Returns a new state ({ users, hooks }) when the caller must
-- install the hooks, nil when they are already installed. Users are weak
-- keys, so a dropped instance does not keep its UI alive.
function M.acquire(target, state_key, owner)
    local state = rawget(target, state_key)
    if state then
        state.users[owner] = true
        return nil
    end
    state = { users = setmetatable({ [owner] = true }, { __mode = "k" }), hooks = {} }
    target[state_key] = state
    return state
end

-- Replaces target[key] with `wrapped` and records it in `state` for removal.
-- Returns the replaced function.
function M.add(state, target, key, wrapped)
    local orig = rawget(target, key)
    state.hooks[#state.hooks + 1] = { target = target, key = key, orig = orig, wrapped = wrapped }
    target[key] = wrapped
    return orig
end

-- Records hooks that were already assigned: each entry is { target, key, orig }
-- and the function currently stored at target[key] is taken as the wrapper.
function M.track(state, entries)
    for _, e in ipairs(entries) do
        state.hooks[#state.hooks + 1] = {
            target = e[1], key = e[2], orig = e[3], wrapped = rawget(e[1], e[2]),
        }
    end
end

-- The function a hook of the state replaced at target[key], or nil when the
-- state is not installed or holds no such hook.
function M.original(target, state_key, key)
    local state = rawget(target, state_key)
    if not state then return nil end
    for _, h in ipairs(state.hooks) do
        if h.target == target and h.key == key then return h.orig end
    end
    return nil
end

-- Unregisters `owner` and removes the hooks once no user is left, or at once
-- when `force` is set. Returns true when they were removed.
function M.release(target, state_key, owner, force)
    local state = rawget(target, state_key)
    if not state then return false end
    state.users[owner] = nil
    if not force and next(state.users) then return false end
    for i = #state.hooks, 1, -1 do
        local h = state.hooks[i]
        if rawget(h.target, h.key) == h.wrapped then h.target[h.key] = h.orig end
    end
    target[state_key] = nil
    return true
end

return M
