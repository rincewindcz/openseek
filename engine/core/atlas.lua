-- SPDX-License-Identifier: MIT
-- Copyright (c) 2026 Michal Genserek

-- Packs image files into atlas pages, so draws that would each bind a texture
-- of their own share one and LOVE batches them. Shelf packing, tallest first,
-- on pages PAGE_WIDTH wide that grow to fit, up to the GPU's texture size. Each
-- image is ringed by GUTTER copies of its edge pixels, so a rotated or scaled
-- draw that samples just past an edge sees what a standalone image (clamped)
-- would show there, never a neighbour.
local Atlas = {}

local PAGE_WIDTH = 512
local GUTTER     = 2

-- Copy src into page at (x, y), then repeat its edge pixels GUTTER deep around it.
local function place(page, src, x, y)
    local w, h = src:getDimensions()
    page:paste(src, x, y, 0, 0, w, h)
    for k = 1, GUTTER do
        page:paste(src, x - k, y, 0, 0, 1, h)
        page:paste(src, x + w - 1 + k, y, w - 1, 0, 1, h)
        page:paste(src, x, y - k, 0, 0, w, 1)
        page:paste(src, x, y + h - 1 + k, 0, h - 1, w, 1)
    end
    local corners = {
        { 0, 0, -1, -1 }, { w - 1, 0, 1, -1 }, { 0, h - 1, -1, 1 }, { w - 1, h - 1, 1, 1 },
    }
    for _, c in ipairs(corners) do
        local r, g, b, a = src:getPixel(c[1], c[2])
        for i = 1, GUTTER do
            for j = 1, GUTTER do
                page:setPixel(x + c[1] + c[3] * i, y + c[2] + c[4] * j, r, g, b, a)
            end
        end
    end
end

-- files: Image -> the path it was loaded from. Returns Image -> { image, quad }:
-- the page and the quad that draw it. An image that cannot be read again or
-- does not fit a page is left out; its owner draws it on its own.
function Atlas.pack(files)
    local limit = love.graphics.getSystemLimits().texturesize
    local width = math.min(PAGE_WIDTH, limit)
    local items = {}
    for image, path in pairs(files) do
        local ok, data = pcall(love.image.newImageData, path)
        if ok and data and data:getFormat() == "rgba8" then
            local w, h = data:getDimensions()
            if w + 2 * GUTTER <= width and h + 2 * GUTTER <= limit then
                items[#items + 1] = { image = image, path = path, data = data, w = w, h = h }
            end
        end
    end
    table.sort(items, function(a, b)
        if a.h ~= b.h then return a.h > b.h end
        return a.path < b.path
    end)

    -- Shelves: x, y of each item on its page, and each page's height.
    local pages = {}
    local page, shelf_y, shelf_h, x
    for _, item in ipairs(items) do
        local w, h = item.w + 2 * GUTTER, item.h + 2 * GUTTER
        if page and x + w > width then
            shelf_y, shelf_h, x = shelf_y + shelf_h, 0, 0
        end
        if not page or shelf_y + h > limit then
            page = { height = 0, items = {} }
            pages[#pages + 1] = page
            shelf_y, shelf_h, x = 0, 0, 0
        end
        item.x, item.y = x + GUTTER, shelf_y + GUTTER
        page.items[#page.items + 1] = item
        page.height = math.max(page.height, shelf_y + h)
        shelf_h = math.max(shelf_h, h)
        x = x + w
    end

    local pieces = {}
    for _, p in ipairs(pages) do
        local data = love.image.newImageData(width, p.height)
        for _, item in ipairs(p.items) do place(data, item.data, item.x, item.y) end
        local image = love.graphics.newImage(data)
        image:setFilter("nearest", "nearest")
        for _, item in ipairs(p.items) do
            pieces[item.image] = {
                image = image,
                quad  = love.graphics.newQuad(item.x, item.y, item.w, item.h, width, p.height),
            }
        end
    end
    return pieces
end

return Atlas
