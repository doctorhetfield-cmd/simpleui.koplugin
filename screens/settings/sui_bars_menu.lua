-- sui_bars_menu.lua — Simple UI
-- Settings > Bars: the list of bars.

local _ = require("infra/sui_i18n").translate

local Menu = {}

function Menu.items(plugin, ctx_menu)
    -- Rows of one bar, built by its module when the bar is opened.
    local function section(module_name)
        return function() return require("screens/settings/" .. module_name).items(plugin, ctx_menu) end
    end
    return {
        { text = _("Status Bar"),     sub_item_table_func = section("sui_statusbar_menu") },
        { text = _("Navigation Bar"),  sub_item_table_func = section("sui_navbar_menu") },
        { text = _("Title Bar"),      sub_item_table_func = section("sui_titlebar_menu") },
        { text = _("Pagination Bar"), sub_item_table_func = section("sui_pagination_menu") },
        {
            text = _("Quick Settings Bar"),
            sub_item_table_func = function()
                local ok, QSBar = pcall(require, "screens/sui_quicksettings_bar")
                return ok and QSBar.makeMenuItems(ctx_menu) or {}
            end
        },
    }
end

return Menu
