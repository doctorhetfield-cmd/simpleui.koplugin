-- sui_book_status.lua — Simple UI
-- The reading statuses of a book, as KOReader stores them in summary.status:
-- "reading", "abandoned" (shown as On hold), "complete" (Finished) and, in the
-- KOReader versions that have it, "dnf" (Abandoned).
--
-- Public API
--   BookStatus.list() -> { status, ... }      statuses a book can be given in this
--                                             KOReader version, in display order
--   BookStatus.isSupported(status) -> boolean whether list() has `status`
--   BookStatus.isMarked(status) -> boolean    whether the status is shown in place
--                                             of the reading progress, even for a
--                                             book without any

local BookStatus = {}

local MARKED = { abandoned = true, complete = true, dnf = true }

function BookStatus.list()
    local BookList = require("ui/widget/booklist")
    if BookList.getBookStatuses then return BookList.getBookStatuses() end
    return { "reading", "abandoned", "complete" }
end

function BookStatus.isSupported(status)
    for _i, listed in ipairs(BookStatus.list()) do
        if listed == status then return true end
    end
    return false
end

function BookStatus.isMarked(status)
    return MARKED[status] == true
end

return BookStatus
