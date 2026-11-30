-- SPDX-License-Identifier: MIT
-- Copyright (c) 2026 Michal Genserek

local Class   = require "engine.core.class"
local Font    = require "engine.core.font"
local json    = require "lib.json"
local Pointer = require "engine.ui.pointer"
local Layout  = require "engine.ui.layout"
local Log     = require "engine.core.log"

-- Pre-mission menu, styled after the original's MISSION/PHASE screen: the
-- STAGE0X_MS backdrop (its "MISSION 0X" title is baked in), the overlaid
-- "PHASE 0Y" title, the objective-icon column, the mission text, and a row of
-- five buttons (SAVE / LOAD / SHOP / PLAY / EXIT). Confirming a button calls
-- self.on_select(id); the caller (main.lua) decides what each does.
--
-- Buttons behave like real buttons: the focused one wears a SELFOCUS ring;
-- pressing (mouse/touch down, or keyboard) swaps to the button's down frame, and
-- the action only fires on release over the same button. The mission text is the
-- original per-phase briefing from assets/mission_text.json (see
-- tools/export_mission_text.py), not an invented one-liner.
--
-- Widgets come from tools/export_mission.py (assets/mission/); the backdrop and
-- objective-icon columns are the already-exported fullscreen / phase art.
--
-- A player-made map's name goes on a dark band over the backdrop's top edge,
-- which hides the "MISSION 0X" baked into it, in the gold MAIN font of the
-- original's mission pictures when that holds every letter and fits, else in
-- CHARSTIT.
--
-- The objective icon under the pointer lights up (not in the original): the
-- night mission's cards are drawn in its dark palette and are hard to read.
local MissionMenu = Class()

MissionMenu.SLOT_LINES = 6   -- lines of text that fill one box slot

local DW, DH = Layout.DESIGN_W, Layout.DESIGN_H

local TITLE_Y    = 26
local BAND_H     = 31      -- a map's title band: opaque down to here (the baked title ends at 29)
local BAND_FADE  = 10      -- then fading out over this many rows
local BAND_ALPHA = 0.9
local BAND_PAD   = 8       -- side margin of a map's name in the band
local AUTHOR_Y   = 37      -- a map's author, under its name
local AUTHOR_DIM = 0.7     -- drawn this much darker than the name
local CLOSED_DIM = 0.35    -- a button a map closed
local ICON_X, ICON_Y = 6, 52
local TEXT_Y = 54          -- top of the first box slot's text
local SLOT_PITCH = 54      -- vertical stride between box slots (matches the icon squares)
local SLOT_H = 47          -- height of one box slot's art
local TEXT_X0 = 82         -- text column start clearing a normal (65px) icon
local TEXT_GAP = 5         -- px between wide slot art and the text on that row
local TEXT_RIGHT = 6       -- right margin of the text column
local LINE_GAP = 1         -- 6 lines then fills exactly one 54px box slot
local BTN_Y = 224
local FOCUS_PAD = 2      -- design px the focus ring extends past the button
local CONFIRM_TIME = 0.3 -- fade-through-black before the action fires

-- Hovered icon: its art is added onto itself, by as much as lifts the card's
-- mean brightness to HOVER_TARGET (a dark night card several times over, a day
-- card barely), eased in and out over HOVER_TIME seconds.
local HOVER_TARGET = 0.5
local HOVER_MIN    = 0.2
local HOVER_MAX    = 1.5
local HOVER_TIME   = 0.12

-- Buttons left to right, with their design-space x. Order is the nav order.
local BUTTONS = {
    { id = "save", x = 2 },
    { id = "load", x = 50 },
    { id = "shop", x = 177 },
    { id = "play", x = 224 },
    { id = "exit", x = 270 },
}
local DEFAULT_CURSOR = 4  -- PLAY

local function img(path)
    if not love.filesystem.getInfo(path) then return nil end
    local ok, i = pcall(love.graphics.newImage, path)
    if ok then
        i:setFilter("nearest", "nearest")
        return i
    end
    Log.warn("missionmenu", "missing %s", path)
    return nil
end

function MissionMenu:init()
    self.active     = false
    self.cursor     = DEFAULT_CURSOR   -- focused button
    self.pressed    = nil              -- button held down (mouse/touch/key), or nil
    self.confirming = nil              -- id of the button whose fade-out is playing
    self.confirm_t  = 0
    self.disabled   = {}               -- button id -> closed by the map being briefed
    self.font       = Font.get("charstit")

    self.buttons = {}
    for i, b in ipairs(BUTTONS) do
        local up = img("assets/mission/" .. b.id .. ".png")
        self.buttons[i] = {
            id   = b.id, x = b.x,
            up   = up,                                      -- released frame
            down = img("assets/mission/" .. b.id .. "_hi.png"),  -- pressed frame
            w    = up and up:getWidth()  or 0,
            h    = up and up:getHeight() or 0,
        }
    end

    self.focus = img("assets/hud/selfocus_f01.png")     -- ring around focused button

    local raw = love.filesystem.read("assets/mission_text.json")
    self.text = raw and json.decode(raw) or {}

    self.icon_hover = nil          -- box slot (0-2) under the pointer
    self.icon_light = { [0] = 0, [1] = 0, [2] = 0 }   -- eased hover amount per slot
    self.icon_gain  = 0            -- brightness a full hover adds to the icon
    self.icon_quads = {}           -- slot -> its strip of the icon column

    self._cache = {}       -- path -> image | false
    self._edge_cache = {}  -- icon path -> { slot -> rightmost opaque x, or -1; light = mean brightness }
end

function MissionMenu:is_active() return self.active end
function MissionMenu:close() self.active = false end

function MissionMenu:_img(path)
    if self._cache[path] == nil then
        self._cache[path] = img(path) or false
    end
    return self._cache[path] or nil
end

-- Rightmost opaque pixel x within each box slot's row band (slot * SLOT_PITCH ..
-- + SLOT_H), or -1 if the slot is blank. Used to inset a paragraph past any extra
-- art carried beside its box (a few phase icons are wider than one square).
-- light is the mean brightness of the card's opaque pixels.
function MissionMenu:_icon_slot_edges(path)
    local cached = self._edge_cache[path]
    if cached then return cached end
    local edges = { [0] = -1, [1] = -1, [2] = -1, light = HOVER_TARGET }
    local ok, data = false, nil
    if love.filesystem.getInfo(path) then ok, data = pcall(love.image.newImageData, path) end
    if ok then
        local w, h = data:getWidth(), data:getHeight()
        local sum, count = 0, 0
        for slot = 0, 2 do
            local y0 = slot * SLOT_PITCH
            local y1 = math.min(y0 + SLOT_H - 1, h - 1)
            local right = -1
            for y = y0, y1 do
                for x = 0, w - 1 do
                    local r, g, b, a = data:getPixel(x, y)
                    if a > 0.06 then
                        if x > right then right = x end
                        sum, count = sum + math.max(r, g, b), count + 1
                    end
                end
            end
            edges[slot] = right
        end
        if count > 0 then edges.light = sum / count end
    end
    self._edge_cache[path] = edges
    return edges
end

-- Wraps text to width w (design px) using the font's advances. A line break
-- in the text (a map's own briefing may hold them) starts a new line.
local function wrap(font, text, w)
    local lines = {}
    for part in (text .. "\n"):gmatch("([^\n]*)\n") do
        local line = ""
        for word in part:gmatch("%S+") do
            local try = (line == "") and word or (line .. " " .. word)
            if line ~= "" and font:width(try) > w then
                lines[#lines + 1] = line
                line = word
            else
                line = try
            end
        end
        lines[#lines + 1] = line
    end
    while #lines > 0 and lines[#lines] == "" do table.remove(lines) end
    return lines
end

-- Where a paragraph's text starts: right of the art in its slot, whose
-- rightmost pixel is `edge` (-1 for none).
local function text_x(edge)
    return math.max(TEXT_X0, ICON_X + (edge or -1) + TEXT_GAP)
end

-- The lines a paragraph is set in beside a card `card_w` pixels wide (nil for
-- none), for the map editor to say how full a slot is. A slot holds
-- MissionMenu.SLOT_LINES of them before the text runs into the next one.
function MissionMenu.lines(text, card_w)
    return wrap(Font.get("charstit"), tostring(text or ""):upper(), DW - text_x((card_w or 0) - 1) - TEXT_RIGHT)
end

-- stage_name is "stageMP": M = mission (0-4), P = phase (0-3). The backdrop,
-- phase title and objective icons are 1-based on the phase, and the mission
-- text is keyed by the raw stage name in mission_text.json.
-- A player-made map passes own = { mission, name, author, paragraphs, cards,
-- disabled }: the backdrop of its art set's mission, its name for a title with
-- its author under it, its own text, for icons its own cards ({ [slot] =
-- { image, w } }, slots 0-2), if any, and the buttons it closes ({ shop =
-- true }): those are drawn darkened and take neither pointer nor keys.
function MissionMenu:open(stage_name, own)
    local m = own and own.mission or tonumber(stage_name:sub(6, 6)) or 0
    local p = tonumber(stage_name:sub(7, 7)) or 0

    local icon_path = own and "" or string.format("assets/phase/stage%d_phase%d_f00.png", m, p + 1)
    self.backdrop   = self:_img(string.format("assets/fullscreen/STAGE0%d_MS.png", m))
    self.title      = not own and self:_img(string.format("assets/mission/title_phase0%d.png", p + 1)) or nil
    self.title_text = own and tostring(own.name or ""):upper() or nil
    local big       = Font.get("main")
    self.title_font = self.title_text and big:covers(self.title_text)
                      and big:width(self.title_text) <= DW - 2 * BAND_PAD and big or self.font
    local author    = own and tostring(own.author or ""):upper() or ""
    self.author     = author:match("%S") and ("BY " .. author) or nil
    self.disabled   = own and own.disabled or {}
    self.icon       = not own and self:_img(icon_path) or nil

    -- Original briefing text: one paragraph per box slot, carrying its slot index
    -- (0-2) from mission_text.json. Each paragraph snaps to its slot's box
    -- (TEXT_Y + slot * SLOT_PITCH) so it aligns even when that box art is blank
    -- (an "invisible" square), and starts just right of any extra art in that slot
    -- so wide icons never overlap the text. A paragraph taller than a slot pushes
    -- the next one down so nothing overlaps. Already upper case to match CHARSTIT.
    local edges = self:_icon_slot_edges(icon_path)
    self.own_cards = own and own.cards or nil
    if self.own_cards then
        edges = { [0] = -1, [1] = -1, [2] = -1, light = edges.light }
        for slot, card in pairs(self.own_cards) do edges[slot] = card.w - 1 end
    end
    self.icon_edges = edges
    self.icon_gain  = math.max(HOVER_MIN, math.min(HOVER_MAX, HOVER_TARGET / edges.light - 1))
    self.icon_hover = nil
    self.icon_quads = {}
    for slot = 0, 2 do
        self.icon_light[slot] = 0
        if self.icon and edges[slot] >= 0 then
            local w, h = self.icon:getDimensions()
            local y    = slot * SLOT_PITCH
            self.icon_quads[slot] = love.graphics.newQuad(0, y, w, math.min(SLOT_H, h - y), w, h)
        end
    end
    self.paragraphs = {}
    local info = self.text[stage_name]
    if own then
        info = { paragraphs = {} }
        for i, text in ipairs(own.paragraphs or {}) do
            info.paragraphs[i] = { slot = i - 1, text = tostring(text):upper() }
        end
    end
    if info and info.paragraphs then
        for _, para in ipairs(info.paragraphs) do
            local slot = para.slot or (#self.paragraphs)
            local x = text_x(edges[slot])
            self.paragraphs[#self.paragraphs + 1] = {
                slot  = slot,
                x     = x,
                lines = wrap(self.font, para.text, DW - x - TEXT_RIGHT),
            }
        end
    end

    local pitch = self.font.line_height + LINE_GAP
    self.para_y = {}
    local flow = TEXT_Y
    for i, para in ipairs(self.paragraphs) do
        local top = math.max(TEXT_Y + para.slot * SLOT_PITCH, flow)
        self.para_y[i] = top
        flow = top + #para.lines * pitch
    end

    self.cursor     = DEFAULT_CURSOR
    self.pressed    = nil
    self.confirming = nil
    self.confirm_t  = 0
    self.active     = true
end

-- Index of the button under a design-space point, or nil.
function MissionMenu:_button_at(dx, dy)
    for i, b in ipairs(self.buttons) do
        if b.up and not self.disabled[b.id] and dx >= b.x and dx <= b.x + b.w and dy >= BTN_Y and dy <= BTN_Y + b.h then
            return i
        end
    end
    return nil
end

-- Start the confirm fade-out for a button; the action fires in update() once the
-- fade finishes. idx (optional) keeps that button shown pressed during the fade.
function MissionMenu:_confirm(id, idx)
    self.confirming = id
    self.confirm_t  = 0
    self.pressed    = idx
end

-- Mouse/touch, window coords. Hover moves focus; press arms a button; release
-- over the same button confirms it (down-on-press, action on release). Input is
-- ignored once a confirm fade is playing.
-- Box slot (0-2) whose icon art is under a design-space point, or nil.
function MissionMenu:_icon_at(dx, dy)
    for slot, _ in pairs(self.icon_quads) do
        local top = ICON_Y + slot * SLOT_PITCH
        if dx >= ICON_X and dx <= ICON_X + self.icon_edges[slot] and dy >= top and dy < top + SLOT_H then
            return slot
        end
    end
    return nil
end

function MissionMenu:hover(x, y)
    if not self.active or self.confirming then return end
    local dx, dy = Pointer.to_design(x, y, DW, DH)
    local i = self:_button_at(dx, dy)
    if i then self.cursor = i end
    self.icon_hover = self:_icon_at(dx, dy)
end

function MissionMenu:press(x, y)
    if not self.active or self.confirming then return end
    local i = self:_button_at(Pointer.to_design(x, y, DW, DH))
    if i then self.cursor = i; self.pressed = i end
end

function MissionMenu:release(x, y)
    if not self.active or self.confirming then return end
    local i = self:_button_at(Pointer.to_design(x, y, DW, DH))
    local was = self.pressed
    self.pressed = nil
    if was and i == was then
        self:_confirm(self.buttons[was].id, was)
    end
end

-- Move the focus to the next button that is not closed.
function MissionMenu:_step(dir)
    for _ = 1, #self.buttons do
        self.cursor = (self.cursor - 1 + dir) % #self.buttons + 1
        if not self.disabled[self.buttons[self.cursor].id] then return end
    end
end

function MissionMenu:keypressed(key)
    if not self.active or self.confirming then return end
    if key == "left" then
        self:_step(-1)
    elseif key == "right" then
        self:_step(1)
    elseif key == "return" or key == "space" or key == "kpenter" then
        self:_confirm(self.buttons[self.cursor].id, self.cursor)
    elseif key == "escape" then
        self:_confirm("exit")
    end
end

function MissionMenu:update(dt)
    local step = dt / HOVER_TIME
    for slot = 0, 2 do
        local to = (self.icon_hover == slot) and 1 or 0
        local at = self.icon_light[slot]
        self.icon_light[slot] = at < to and math.min(to, at + step) or math.max(to, at - step)
    end
    if not self.confirming then return end
    self.confirm_t = self.confirm_t + dt
    if self.confirm_t >= CONFIRM_TIME then
        local id = self.confirming
        self.confirming = nil
        self.pressed = nil
        if self.on_select then self.on_select(id) end
    end
end

-- Whole-screen opacity: 1 normally, easing to 0 (through the black fill) while a
-- confirm is playing so the choice fades out before the caller acts.
function MissionMenu:_fade()
    if self.confirming then
        return math.max(0, 1 - self.confirm_t / CONFIRM_TIME)
    end
    return 1
end

function MissionMenu:draw()
    local g                  = love.graphics
    local screen_w, screen_h = g.getDimensions()
    local scale, ox, oy      = Layout.fit(screen_w, screen_h)
    local fade               = self:_fade()  -- content alpha; dissolves into the black fill

    g.setColor(0, 0, 0, 1)
    g.rectangle("fill", 0, 0, screen_w, screen_h)

    g.push()
    g.translate(ox, oy)
    g.scale(scale, scale)

    g.setColor(1, 1, 1, fade)
    if self.backdrop then
        g.draw(self.backdrop, 0, 0, 0, DW / self.backdrop:getWidth(), DH / self.backdrop:getHeight())
    end
    if self.title then
        g.draw(self.title, (DW - self.title:getWidth()) / 2, TITLE_Y)
    elseif self.title_text then
        self:_draw_band(fade)
        local font = self.title_font
        font:print(self.title_text, math.floor((DW - font:width(self.title_text)) / 2),
            math.floor((BAND_H - font.line_height) / 2), { color = { 1, 1, 1, fade } })
        if self.author then
            self.font:print(self.author, (DW - self.font:width(self.author)) / 2, AUTHOR_Y,
                { color = { AUTHOR_DIM, AUTHOR_DIM, AUTHOR_DIM, fade } })
        end
    end
    for slot, card in pairs(self.own_cards or {}) do
        g.draw(card.image, ICON_X, ICON_Y + slot * SLOT_PITCH)
    end
    if self.icon then
        g.draw(self.icon, ICON_X, ICON_Y)
        g.setBlendMode("add")
        for slot, quad in pairs(self.icon_quads) do
            local amount = self.icon_gain * self.icon_light[slot] * fade
            while amount > 0 do
                local k = math.min(1, amount)
                g.setColor(k, k, k, 1)
                g.draw(self.icon, quad, ICON_X, ICON_Y + slot * SLOT_PITCH)
                amount = amount - 1
            end
        end
        g.setBlendMode("alpha")
        g.setColor(1, 1, 1, fade)
    end

    local pitch = self.font.line_height + LINE_GAP
    for i, para in ipairs(self.paragraphs) do
        local y = self.para_y[i]
        for _, l in ipairs(para.lines) do
            self.font:print(l, para.x, y, { color = { 1, 1, 1, fade } })
            y = y + pitch
        end
    end

    for i, b in ipairs(self.buttons) do
        local sprite = (self.pressed == i) and b.down or b.up
        if sprite then
            local dim = self.disabled[b.id] and CLOSED_DIM or 1
            g.setColor(dim, dim, dim, fade)
            g.draw(sprite, b.x, BTN_Y)
        end
    end

    -- Focus ring around the focused button (drawn on top; SELFOCUS is a hollow
    -- rectangle, so the button stays visible). Stretched to the button bounds.
    local fb = self.buttons[self.cursor]
    if self.focus and fb and fb.up then
        g.setColor(1, 1, 1, fade)
        g.draw(self.focus, fb.x - FOCUS_PAD, BTN_Y - FOCUS_PAD, 0,
            (fb.w + FOCUS_PAD * 2) / self.focus:getWidth(),
            (fb.h + FOCUS_PAD * 2) / self.focus:getHeight())
    end

    g.pop()
    g.setColor(1, 1, 1, 1)
end

-- The band a map's name sits on: opaque over the baked-in title, then fading
-- into the picture.
function MissionMenu:_draw_band(fade)
    local g = love.graphics
    g.setColor(0, 0, 0, BAND_ALPHA * fade)
    g.rectangle("fill", 0, 0, DW, BAND_H)
    for i = 1, BAND_FADE do
        g.setColor(0, 0, 0, BAND_ALPHA * fade * (1 - i / (BAND_FADE + 1)))
        g.rectangle("fill", 0, BAND_H + i - 1, DW, 1)
    end
    g.setColor(1, 1, 1, fade)
end

return MissionMenu
