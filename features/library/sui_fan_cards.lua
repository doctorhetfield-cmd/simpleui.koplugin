-- sui_fan_cards.lua — Simple UI
-- Byte-budgeted cache of the scaled covers drawn as cards in the folder fans
-- of the list with covers, so a page of fans shown again neither decodes nor
-- scales its covers.
--
-- A card is keyed by its book, the box it is fitted in and the look it is
-- fitted with. Widgets get their own copy of a cached card, never the cached
-- buffer, so evicting a card never frees a buffer that is on screen. sync(),
-- called once before each fan is planned, drops every card when the book-info
-- database changed, since a cover may have been extracted again.
--
-- Public API
-- ----------
--   FanCards.sync()                           -> drops every card after a database change
--   FanCards.key(path, max_w, max_h, uniform) -> key of a card
--   FanCards.has(key)                         -> whether the card is cached
--   FanCards.widget(key)                      -> rendered ImageWidget owning a copy
--       of the card, or nil when it is not cached
--   FanCards.store(key, image_widget)         -> caches a copy of the rendered
--       buffer of image_widget, laid out at its size
--   FanCards.clear()                          -> frees every card

local LRU      = require("infra/sui_lru")
local Memory   = require("infra/sui_memory")
local BimStamp = require("features/library/sui_bim_stamp")

local FanCards = {}

-- Entries are { bb = Blitbuffer, w = layout width, h = layout height }.
local _cards = LRU.new{
    max_bytes = Memory.budgets().fan,
    free      = function(card) card.bb:free() end,
}

-- Stamp of the book-info database the cached cards were read from.
local _stamp = nil

function FanCards.sync()
    local stamp = BimStamp.get() or ""
    if stamp ~= _stamp then
        if _stamp ~= nil then _cards:clear() end
        _stamp = stamp
    end
end

function FanCards.key(path, max_w, max_h, uniform)
    local night = G_reader_settings:isTrue("night_mode") and "n" or "d"
    return table.concat({ path, max_w, max_h, uniform and "u" or "f", night }, "\31")
end

function FanCards.has(key)
    return _cards:has(key)
end

-- The copy lays out at the size the card was fitted at (a cover fitted in a
-- 2:3 box may be smaller than the box) and is not scaled again.
function FanCards.widget(key)
    local card = _cards:get(key)
    if not card then return nil end
    local image = require("ui/widget/imagewidget"):new{
        image = card.bb:copy(), image_disposable = true,
        width = card.w, height = card.h, scale_factor = 1,
    }
    image:_render()
    return image
end

function FanCards.store(key, image_widget)
    local bb = image_widget._bb
    if not bb then return end
    local size = image_widget:getSize()
    local copy = bb:copy()
    _cards:put(key, { bb = copy, w = size.w, h = size.h }, Memory.bbBytes(copy))
end

function FanCards.clear()
    _cards:clear()
end

Memory.onReset(FanCards.clear)

return FanCards
