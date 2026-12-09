-- sui_search_action.lua — Simple UI
--
-- Picks what the library title bar's search button opens: KOReader's File
-- Search, the plugin's library search, or Calibre's metadata search. An
-- unavailable choice falls back to File Search. A long press on the button
-- shows the choices in a sheet (showChooser).

local _           = require("infra/sui_i18n").translate
local Config      = require("infra/sui_config")
local SUISettings = require("infra/sui_store")

local SearchAction = {}

SearchAction.KEY = "simpleui_tb_search_action"

local VALUES  = { "file", "library", "calibre" }
local DEFAULT = "file"

function SearchAction.get()
    return Config.readChoice(SearchAction.KEY, VALUES, DEFAULT)
end

function SearchAction.set(value)
    SUISettings:set(SearchAction.KEY, value)
end

-- Whether the Calibre plugin is loaded in this FileManager.
function SearchAction.isCalibreAvailable(fm)
    return fm ~= nil and fm.calibre ~= nil
end

-- The choice the button acts on for `fm`: the stored one, or "file" while
-- Calibre is chosen but not loaded. The stored choice is kept.
function SearchAction.getEffective(fm)
    local choice = SearchAction.get()
    if choice == "calibre" and not SearchAction.isCalibreAvailable(fm) then
        return DEFAULT
    end
    return choice
end

-- The searches the button can open, in menu order: { value, label,
-- enabled_func }. Calibre is enabled only while its plugin is loaded in `fm`.
function SearchAction.options(fm)
    local function always() return true end
    return {
        { value = "file",    label = _("File search"),    enabled_func = always },
        { value = "library", label = _("Library search"), enabled_func = always },
        { value = "calibre", label = _("Calibre metadata search"),
          enabled_func = function() return SearchAction.isCalibreAvailable(fm) end },
    }
end

local function openFileSearch(fm)
    local fs = fm.filesearcher
    if fs and fs.onShowFileSearch then fs:onShowFileSearch() end
end

-- Opens the chosen search for `fm`.
function SearchAction.run(fm)
    local choice = SearchAction.getEffective(fm)
    if choice == "calibre" then
        -- Scoped, so the input dialog Calibre shows gets the Simple UI look.
        local Event        = require("ui/event")
        local NativeInputs = require("features/dialogs/sui_native_inputs")
        NativeInputs.scoped(function()
            fm:handleEvent(Event:new("CalibreSearch"))
        end)()
        return
    end
    if choice == "library" then
        local ok, LibrarySearch = pcall(require, "features/library/sui_library_search")
        if ok and LibrarySearch then
            LibrarySearch.show()
            return
        end
    end
    openFileSearch(fm)
end

-- Sheet of the searches, the effective one ticked; a tap stores the choice
-- and opens that search.
function SearchAction.showChooser(fm)
    local current = SearchAction.getEffective(fm)
    local rows = {}
    for _i, option in ipairs(SearchAction.options(fm)) do
        local value = option.value
        rows[#rows + 1] = { {
            text     = option.label,
            checked  = value == current,
            enabled  = option.enabled_func(),
            callback = function()
                SearchAction.set(value)
                SearchAction.run(fm)
            end,
        } }
    end
    require("engines/sui_action_sheet").show{
        title      = _("Search"),
        auto_close = true,
        sections   = { { type = "rows", rows = rows } },
    }
end

return SearchAction
