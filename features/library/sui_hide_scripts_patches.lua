-- sui_hide_scripts_patches.lua — Simple UI
-- Optionally leaves shell scripts (.sh) out of the library's folder views,
-- such as the launcher scriptlet Kindle setups keep next to the books.
--
-- Applied by a gate on FileChooser:show_file, the check that every listing,
-- book count and folder cover goes through. Off by default.
--
-- Public API
-- ----------
--   HideScripts.isEnabled() / HideScripts.setEnabled(bool)
--   HideScripts.install() / HideScripts.uninstall()

local FileChooser = require("ui/widget/filechooser")
local HookState   = require("infra/sui_hook_state")
local SUISettings = require("infra/sui_store")

local HideScripts = {}

local SETTING_KEY = "simpleui_fc_hide_scripts"
local STATE       = "_simpleui_hide_scripts"

-- Memoized: the gate reads it once per listed file.
HideScripts.isEnabled = SUISettings.memoize(function()
    return SUISettings:isTrue(SETTING_KEY)
end)

function HideScripts.setEnabled(enabled)
    if enabled then
        SUISettings:set(SETTING_KEY, true)
    else
        SUISettings:del(SETTING_KEY)
    end
end

-- Hides .sh files from the file manager's listings while the option is on.
function HideScripts.install()
    local state = HookState.acquire(FileChooser, STATE, HideScripts)
    if not state then return end
    local orig_show_file = FileChooser.show_file

    HookState.add(state, FileChooser, "show_file", function(fc, filename, fullpath)
        if not orig_show_file(fc, filename, fullpath) then return false end
        if fc.name ~= "filemanager" or not HideScripts.isEnabled() then return true end
        return not filename:match("%.[sS][hH]$")
    end)
end

function HideScripts.uninstall()
    HookState.release(FileChooser, STATE, HideScripts, true)
end

return HideScripts
