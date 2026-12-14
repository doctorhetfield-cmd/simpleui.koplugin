-- sui_library_counts.lua — Simple UI (Library)
-- Counts of the library by author and series, and the share of it read.
--
--   LibraryCounts.get()               -> { authors, series, top_authors, top_series }
--                                        (top_*: up to TOP_N names, the biggest groups first)
--   LibraryCounts.top(groups, n)      -> the names of the `n` biggest groups
--   LibraryCounts.readShare(read, total) -> "37%", "<1%" or "99%" (never "100%" until all are read)
-- Only books with metadata are counted in authors and series.

local LibraryCounts = {}

local TOP_N = 3

function LibraryCounts.top(groups, n)
    local order = {}
    for i, g in ipairs(groups) do order[i] = { i = i, name = g.name, count = g.count } end
    table.sort(order, function(a, b)
        if a.count ~= b.count then return a.count > b.count end
        return a.i < b.i
    end)
    local names = {}
    for i = 1, math.min(n, #order) do names[i] = order[i].name end
    return names
end

function LibraryCounts.get()
    local FacetGroups = require("features/library/sui_facet_groups")
    local authors, series = FacetGroups.list("author"), FacetGroups.list("series")
    return {
        authors = #authors, series = #series,
        top_authors = LibraryCounts.top(authors, TOP_N),
        top_series = LibraryCounts.top(series, TOP_N),
    }
end

function LibraryCounts.readShare(read, total)
    if total <= 0 then return "0%" end
    local pct = read * 100 / total
    if read > 0 and pct < 0.5 then return "<1%" end
    if read < total and pct >= 99.5 then return "99%" end
    return math.floor(pct + 0.5) .. "%"
end

return LibraryCounts
