-- sui_folder_cover_image.lua — Simple UI
-- A folder's own cover image: an image file copied into the folder as
-- `.cover.<ext>`, the static cover sui_cover_finder already reads.
--
-- Public API
-- ----------
--   FolderCoverImage.EXTENSIONS               -- { ext = true } accepted, for the asset browser
--   FolderCoverImage.set(dir_path, image_path) -> ok, err
--   FolderCoverImage.remove(dir_path)          -> ok

local ffiutil     = require("ffi/util")
local lfs         = require("libs/libkoreader-lfs")
local CoverFinder = require("features/library/sui_cover_finder")

local FolderCoverImage = {}

local EXTS = CoverFinder.DOT_COVER_EXTS

FolderCoverImage.EXTENSIONS = {}
for _, ext in ipairs(EXTS) do FolderCoverImage.EXTENSIONS[ext:sub(2)] = true end

-- Removes every `.cover.*` of dir_path except `keep`; false if one remains.
local function removeCovers(dir_path, keep)
    local ok = true
    for _, ext in ipairs(EXTS) do
        local path = dir_path .. "/.cover" .. ext
        if path ~= keep and lfs.attributes(path, "mode") == "file" then
            if not os.remove(path) then ok = false end
        end
    end
    CoverFinder.forgetDotCover(dir_path)
    return ok
end

-- Copies image_path to `dest` through a temporary file, so a failed or short
-- copy leaves `dest` untouched.
local function copyOver(image_path, dest)
    local tmp = dest .. ".part"
    local err = ffiutil.copyFile(image_path, tmp)
    if err == nil and lfs.attributes(tmp, "size") ~= lfs.attributes(image_path, "size") then
        err = "short copy"
    end
    if err == nil and not os.rename(tmp, dest) then err = "rename failed" end
    if err ~= nil then os.remove(tmp) end
    return err
end

-- Copies image_path into dir_path as its cover, then removes any other
-- `.cover.*` so the new one is the one found. A failed copy changes nothing.
function FolderCoverImage.set(dir_path, image_path)
    local ext = image_path:match("%.([^./]+)$")
    ext = ext and ext:lower()
    if not (ext and FolderCoverImage.EXTENSIONS[ext]) then return false, "unsupported" end
    local dest = dir_path .. "/.cover." .. ext
    if image_path ~= dest then
        local err = copyOver(image_path, dest)
        if err ~= nil then return false, err end
    end
    removeCovers(dir_path, dest)
    return true
end

function FolderCoverImage.remove(dir_path)
    return removeCovers(dir_path)
end

return FolderCoverImage
