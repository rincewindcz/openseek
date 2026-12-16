-- SPDX-License-Identifier: MIT
-- Copyright (c) 2026 Michal Genserek

local Class      = require "engine.core.class"
local Animation  = require "engine.core.animation"
local InputFrame = require "engine.core.input_frame"
local Config     = require "engine.core.config"
local Camera     = require "engine.core.camera"
local Shadow     = require "engine.game.shadow"
local Score      = require "engine.game.score"
local Vehicles   = require "engine.game.vehicles"
local StrictMath = require "lib.strict_math"

local Player = Class()

-- sprite frame constants (0-indexed, matching exported assets)
local PITCH_NEUTRAL_FRAME = 7    -- choppit1 neutral frame
local PITCH_FRAME_COUNT   = 15
local BANK_NEUTRAL        = 4    -- chopbnk1 neutral frame
local BANK_MAX_R          = 7    -- chopbnk1 max-right frame used
local DROP_FRAME_COUNT    = 6    -- chopdrp1 total frames
local STRAFE_THRESHOLD    = 5    -- |strafe| threshold to switch bank/pitch mode
local ROTOR_MIN_SCALE     = 0.65  -- rotor scale factor when grounded (scales up to 1 airborne)

function Player:init(x, y)
    self.x          = x or 2048
    self.y          = y or 2048
    self.angle      = 0
    self.speed      = 0
    self.strafe     = 0
    self.land_state = "grounded"
    self.altitude   = 0.0

    self.fuel       = 100
    self.armor      = 100
    self.load_fuel  = 100
    self.load_armor = 100
    self.fire_released = true   -- fire let go since the last shot (remote mine trigger)

    self.world_size   = 4096
    self.weapon_idx   = 0       -- HUD sprite index (0-based)
    self.weapon_icon  = 0       -- WEAPONS.BIN frame for the current weapon
    self.vehicle      = "chopper"
    self.chopper_skin = 1       -- chopper variant (Vehicles.variant("chopper", i))
    self.tank_skin    = 1       -- tank variant (hull, turret and barrel layout)
    self.weapon_name  = "chaingun"
    self.weapon_level = 1
    self.fire_timer   = 0
    self.frame        = InputFrame.EMPTY   -- this tick's input, set by the gameplay scene

    self.ammo            = {}      -- weapon_name -> rounds left (absent = infinite)
    self.unlimited       = false   -- god mode: skip ammo/fuel/armor consumption
    self.medals          = 0
    self.pows            = 0       -- personnel aboard; also the phase-end rescue tally
    self.score           = 0       -- own kill/rescue score (co-op split screen)
    self.next_bonus_life = Score.BONUS_LIFE_STEP  -- score that earns the next spare vehicle
    self.index           = 1       -- input slot (1-based), set by begin_input; HUD label only
    self.stat_kills      = { ground = 0, building = 0, chopper = 0 }  -- per-player end-of-phase stats
    self.lives           = Score.START_LIVES      -- spare vehicles
    self.death           = nil     -- death sequence state (set by start_death)
    self.damage_cause    = nil     -- what last cost armor (weapons.json key or a named cause); crash picture only
    self.found_weapon    = nil     -- weapon last found as a pickup and world.time then (EXTRA weapon_finds); HUD notice only
    self.found_time      = 0

    self.badges          = 0    -- OK badges earned this phase (debriefing line 5)
    self.streak          = 0    -- chained kills so far, see register_kill
    self.streak_window   = 0    -- ticks left in which the next kill still chains
    self.streak_cooldown = 0    -- ticks left before another badge can be earned
    self.banner_t        = nil  -- OVERKILL banner animation clock, nil when idle

    self.turret_offset    = 0    -- tank turret heading relative to the hull (deg)
    self.tank_barrel      = 0    -- last-fired barrel, cycles through the variant's barrels
    self.turret_rate      = 140
    self.collision_radius = 8
    self.bump_bounce      = 1      -- share of the mirrored speed a tank keeps off an obstacle
    self.bump_back        = 0.029  -- seconds of travel it is set back by (2 original ticks)
    self.bump_arc         = 78.75  -- obstacle bearing off the travel direction that still bumps (deg)
    self.bump_min         = 0.25   -- share of top speed below which it stops or slides instead
    self.world            = nil  -- set in game mode for collision queries
    self.camera           = nil  -- set in game mode for screen placement

    -- Key bindings for this player. The gameplay scene builds an input source
    -- from them and matches keypressed against them; movement itself is read from
    -- the per-tick frame above, never from the keyboard.
    self.controls = {
        up    = { "w", "up" },    down  = { "s", "down" },
        left  = { "a", "left" },  right = { "d", "right" },
        modifier = { "lshift", "rshift" },
    }

    -- vehicle params (defaults; overridden by load_vehicle_def)
    self.sprite_scale   = 3
    self.rotor_y_offset = 0
    self.rotor_fps      = 40
    self.turn_rate      = 160
    self.accel          = 280
    self.decel          = 320
    self.brake          = 480
    self.max_fwd        = 260
    self.max_rev        = 100
    self.strafe_speed   = 140
    self.strafe_accel   = 400
    self.fuel_drain     = 1.3
    self.armor_base     = 20
    self.takeoff_time   = 0.65
    self.land_time      = 0.50

    self._smoke_puffs = {}     -- {x, y, anim}: world-space smoke left behind as a trail
    self._smoke_timer = 0
    self._hit_fx      = {}     -- {anim, age, lifetime}: scorch bursts on top of the vehicle when hit

    self.home_x     = nil      -- friendly base / heliport spawn; parking here refuels
    self.home_y     = nil
    self.home_r     = 48
    self.refuel_mode = "continuous"  -- "continuous" (refuel_rate/sec) or "instant" (original)
    self.refuel_rate = 25      -- fuel/sec restored while parked on the base

    self.turn_cursor = 0       -- HUD accel box: a small lateral nudge while the hull turns

    self._tank_anim    = Animation.new("tankbgrn")
    self._rotor_spin   = 0          -- spin phase within an 8-frame group (continuous)
    self._rotor_clip   = "bladep"   -- bladep (pitch) or bladeb (bank)
    self._rotor_group  = 0          -- active 8-frame group, by pitch/bank position

    self:_apply_config()
end

function Player:load_vehicle_def(def)
    self.sprite_scale   = def.sprite_scale   or self.sprite_scale
    self.rotor_y_offset = def.rotor_y_offset or self.rotor_y_offset
    self.rotor_fps      = def.rotor_fps      ~= nil and def.rotor_fps or self.rotor_fps
    self.turn_rate      = def.turn_rate      or self.turn_rate
    self.accel          = def.accel          or self.accel
    self.decel          = def.decel          or self.decel
    self.brake          = def.brake          or self.brake
    self.max_fwd        = def.max_fwd        or self.max_fwd
    self.max_rev        = def.max_rev        or self.max_rev
    self.strafe_speed   = def.strafe_speed   or self.strafe_speed
    self.strafe_accel   = def.strafe_accel   or self.strafe_accel
    self.fuel_drain     = def.fuel_drain     or self.fuel_drain
    self.armor_base     = def.armor_base     or self.armor_base
    self.takeoff_time   = def.takeoff_time   or self.takeoff_time
    self.land_time      = def.land_time      or self.land_time
    self.turret_rate      = def.turret_rate      or self.turret_rate
    self.collision_radius = def.collision_radius or self.collision_radius
    self.bump_bounce      = def.bump_bounce      or self.bump_bounce
    self.bump_back        = def.bump_back        or self.bump_back
    self.bump_arc         = def.bump_arc         or self.bump_arc
    self.bump_min         = def.bump_min         or self.bump_min
    self:_apply_config()
    self.armor = self.max_armor
end

function Player:is_flyer()
    return self.vehicle ~= "tank"
end

-- Draw layer: off the ground, so above the world objects and the enemy flyers.
-- A tank never is; a chopper stops being one the moment it touches down, which
-- is what puts a landed chopper back under the trees and under a passing enemy
-- helicopter. Used by the gameplay scenes' draw order.
function Player:is_airborne()
    return self:is_flyer() and self.altitude > 0
end

-- Commanded velocity in px/s, before speed_scale: drive along the hull plus strafe.
function Player:velocity()
    local rad        = (self.angle - 90) * math.pi / 180
    local strafe_rad = rad + math.pi / 2
    return StrictMath.cos(rad) * self.speed + StrictMath.cos(strafe_rad) * self.strafe,
           StrictMath.sin(rad) * self.speed + StrictMath.sin(strafe_rad) * self.strafe
end

-- Heading projectiles travel along: the turret for tanks, the hull otherwise.
function Player:fire_angle()
    if self.vehicle == "tank" then return self.angle + self.turret_offset end
    return self.angle
end

-- The tank variant's hull / turret clips, pivots and barrel tips (see
-- engine/game/vehicles.lua).
function Player:tank_variant()
    return Vehicles.variant("tank", self.tank_skin)
end

-- Hull width and length in world units: art pixels at the fixed gameplay zoom.
function Player:tank_hull_size()
    local clip = Animation.clip(self:tank_variant().hull)
    local img  = clip and clip.frames[1]
    local w, h = 21, 34
    if img then w, h = img:getDimensions() end
    local k = self.sprite_scale / Camera.game_zoom()
    return w * k, h * k
end

-- World position of a barrel's muzzle: the given barrel (the flame thrower's
-- nozzle), else the next in turn, advancing the barrel cycle. Barrel
-- tips come from the variant, in turret art space (barrels point north) as
-- { lateral, forward } from the turret pivot. The
-- turret sprite is drawn screen-fixed (sprite_scale px per art px), so an art
-- offset spans (sprite_scale / zoom) world units. The zoom here is the fixed
-- gameplay reference, not the live camera: where a shell leaves the barrel is
-- simulation, and must not change when the player zooms. Only meaningful for the
-- tank.
function Player:tank_muzzle(barrel)
    local barrels = self:tank_variant().barrels
    local tip
    if barrel then
        tip = barrels[math.min(barrel, #barrels)]
    else
        self.tank_barrel = (self.tank_barrel % #barrels) + 1
        tip = barrels[self.tank_barrel]
    end
    local base = Camera.game_zoom()
    local k    = self.sprite_scale / base
    local fwd  = tip[2] * k
    local lat  = tip[1] * k
    local rad  = (self:fire_angle() - 90) * math.pi / 180
    local fx, fy = StrictMath.cos(rad), StrictMath.sin(rad)
    return self.x + fx * fwd - fy * lat, self.y + fy * fwd + fx * lat
end

-- ammo

-- Seed per-weapon ammo to full from the weapon table. Weapons without an
-- ammo_max (chaingun) stay absent and read as infinite. counts (optional,
-- weapon -> loaded bay count from the equip loadout) multiplies a weapon's
-- starting load: N bays of one weapon carry N x ammo, the original's rule.
function Player:seed_ammo(weapons, counts)
    self.ammo = {}
    for name, w in pairs(weapons) do
        if w.ammo_max then self.ammo[name] = w.ammo_max * (counts and counts[name] or 1) end
    end
end

function Player:has_ammo(name)
    return self.unlimited or self.ammo[name] == nil or self.ammo[name] > 0
end

function Player:consume_ammo(name, cost)
    if self.unlimited or self.ammo[name] == nil then return end
    self.ammo[name] = math.max(0, self.ammo[name] - (cost or 1))
end

-- Add ammo up to cap, which may exceed the starting load, as in the original.
function Player:add_ammo(name, amount, cap)
    if self.ammo[name] == nil then return end  -- not an ammo-tracked weapon
    self.ammo[name] = math.min(cap or math.huge, self.ammo[name] + amount)
end

-- OVERKILL banner / OK badge streak
-- The original chains kills rather than counting them in a window (0x1febd3):
-- every kill within STREAK_WINDOW ticks of the last one extends the streak, and
-- the link past STREAK_LINKS fires the banner, clears the streak and locks the
-- next badge out for STREAK_COOLDOWN ticks. The banner then runs a clock up by
-- BANNER_STEP a tick to BANNER_END, and the badge is only banked as that clock
-- passes BANNER_COUNT, so a phase that ends mid-banner does not score it.
-- Everything counts ticks, never seconds, so a replay earns the same badges.
local STREAK_WINDOW   = 60
local STREAK_COOLDOWN = 420
local STREAK_LINKS    = 2
local BANNER_STEP     = 15
local BANNER_COUNT    = 180
local BANNER_END      = 630

function Player:register_kill()
    if self.streak_window > 0 then
        if self.streak_cooldown == 0 then
            self.streak = self.streak + 1
            if self.streak > STREAK_LINKS then
                self.streak          = 0
                self.streak_cooldown = STREAK_COOLDOWN
                self.banner_t        = 0
            end
        end
    else
        self.streak = 0
    end
    self.streak_window = STREAK_WINDOW
end

function Player:_update_streak()
    if self.streak_window   > 0 then self.streak_window   = self.streak_window   - 1 end
    if self.streak_cooldown > 0 then self.streak_cooldown = self.streak_cooldown - 1 end
    local t = self.banner_t
    if t and t < BANNER_END then
        t = t + BANNER_STEP
        self.banner_t = t
        if t == BANNER_COUNT then
            self.badges = self.badges + 1
            if self.world then self.world:say("voice.overkill") end
        end
    end
end

function Player:overkill_active()
    return (self.banner_t or BANNER_END) < BANNER_END
end

-- Max armor is the original's (0x20f1e3): the equip armor slider (0..29, from
-- load_armor 0..100) plus 5, times the vehicle's armor base, over 15.
local ARMOR_SLIDER_MAX = 29

function Player:_apply_config()
    local slider   = math.floor(self.load_armor / 100 * ARMOR_SLIDER_MAX)
    self.max_fuel  = 40 + self.load_fuel  * 0.6
    self.max_armor = math.floor((slider + 5) * self.armor_base / 15)
    local total = self.load_fuel + self.load_armor
    self.speed_factor = math.max(0.25, math.min(2.0, 2.0 - total / 200.0))
    self.fuel  = math.min(self.fuel,  self.max_fuel)
    self.armor = math.min(self.armor, self.max_armor)
end

-- update

function Player:update(dt)
    if not self:_held("fire") then self.fire_released = true end
    self:_update_streak()
    if self.death then return self:_update_death(dt) end
    self:_update_altitude(dt)
    self:_apply_input(dt)
    if self.land_state == "airborne" or not self:is_flyer() then
        self:_move(dt)
    end
    if self.land_state ~= "grounded"
    or (not self:is_flyer() and math.abs(self.speed) > 1) then
        self:_drain_fuel(dt)
    end
    self:_update_anims(dt)
    self:_update_damage_smoke(dt)
    self:_update_hit_fx(dt)
    self:_update_base_refuel(dt)
    if self.fire_timer > 0 then
        self.fire_timer = self.fire_timer - dt
    end
end

-- Scorch bursts (fire / smoke) that play on top of the vehicle when an enemy
-- round connects. Looping clips (fire) expire on their lifetime; one-shot clips
-- when their animation ends.
function Player:add_hit_fx(clip, lifetime)
    self._hit_fx[#self._hit_fx + 1] = {
        anim = Animation.new(clip), age = 0, lifetime = lifetime,
        ox = (self.world.rng:random() - 0.5) * 24, oy = (self.world.rng:random() - 0.5) * 24,
    }
end

function Player:_update_hit_fx(dt)
    if #self._hit_fx == 0 then return end
    local live = {}
    for _, fx in ipairs(self._hit_fx) do
        fx.anim:update(dt)
        fx.age = fx.age + dt
        local expired = (fx.lifetime and fx.age >= fx.lifetime) or fx.anim:is_done()
        if not expired then live[#live + 1] = fx end
    end
    self._hit_fx = live
end

-- Parking on the friendly base (the spawn heliport) tops the fuel back up.
function Player:_update_base_refuel(dt)
    if not (self.home_x and self:is_stationary()) then return end
    local dx, dy
    if self.world then
        dx, dy = self.world:delta(self.x, self.y, self.home_x, self.home_y)
    else
        dx, dy = self.x - self.home_x, self.y - self.home_y
    end
    if dx * dx + dy * dy <= self.home_r * self.home_r then
        if self.refuel_mode == "instant" then
            self.fuel = self.max_fuel
        else
            self:refuel(self.refuel_rate * dt)
        end
    end
end

-- Smoke intensity scales with armor loss: ~2-3 puffs under 60% armor, ~5-7 under
-- 40%, ~8-12 under 20%. Puffs spawn one at a time with a randomized delay so the
-- animations are out of phase, and each picks (once) whether it sits in front of
-- or behind the vehicle, so the trail reads as volume instead of a flat layer.
function Player:_update_damage_smoke(dt)
    local max_armor = self.max_armor or 100
    local pct       = max_armor > 0 and (self.armor / max_armor) or 1
    local target = 0
    if pct < 0.6 then target = 3  end
    if pct < 0.4 then target = 7  end
    if pct < 0.2 then target = 12 end

    local live = {}
    for _, puff in ipairs(self._smoke_puffs) do
        puff.anim:update(dt)
        puff.x = puff.x + puff.vx * dt
        puff.y = puff.y + puff.vy * dt
        if not puff.anim:is_done() then live[#live + 1] = puff end
    end
    self._smoke_puffs = live

    if #self._smoke_puffs < target then
        self._smoke_timer = self._smoke_timer - dt
        if self._smoke_timer <= 0 then
            self._smoke_timer = 0.04 + self.world.rng:random() * 0.10
            -- Puffs drift along the vehicle's heading at a fraction of its current
            -- speed so the trail streams out behind a moving vehicle instead of
            -- hanging stationary in the air.
            local vx, vy = self:velocity()
            local drift  = 0.25 + self.world.rng:random() * 0.5
            self._smoke_puffs[#self._smoke_puffs + 1] = {
                x     = self.x + (self.world.rng:random() - 0.5) * 30,
                y     = self.y + (self.world.rng:random() - 0.5) * 30,
                vx    = vx * drift,
                vy    = vy * drift,
                front = self.world.rng:random() < 0.5,
                anim  = Animation.new("smoke"),
            }
        end
    end
end

-- World-space smoke trail behind the vehicle (drawn before the player sprite).
function Player:draw_world()
    self:_draw_smoke_layer(false)
end

-- Smoke that sits on top of the vehicle (drawn after the player sprite).
function Player:draw_world_front()
    self:_draw_smoke_layer(true)
    self:_draw_hit_fx()
end

function Player:_draw_hit_fx()
    if not self.camera or #self._hit_fx == 0 then return end
    local g = love.graphics
    g.push()
    self.camera:apply()
    for _, t in ipairs(self.camera:tiles()) do
        g.push()
        g.translate(t.ox, t.oy)
        for _, fx in ipairs(self._hit_fx) do
            local img = fx.anim:current_image()
            if img then
                local w, h = img:getDimensions()
                g.setColor(1, 1, 1)
                g.draw(img, self.x + fx.ox, self.y + fx.oy, 0, 1, 1, w / 2, h / 2)
            end
        end
        g.pop()
    end
    g.setColor(1, 1, 1)
    g.pop()
end

function Player:_draw_smoke_layer(front)
    if not self.camera or #self._smoke_puffs == 0 then return end
    local g = love.graphics
    g.push()
    self.camera:apply()
    for _, t in ipairs(self.camera:tiles()) do
        g.push()
        g.translate(t.ox, t.oy)
        for _, puff in ipairs(self._smoke_puffs) do
            if puff.front == front then
                local img = puff.anim:current_image()
                if img then
                    local w, h = img:getDimensions()
                    g.setColor(1, 1, 1, 0.8)
                    g.draw(img, puff.x, puff.y, 0, 1.2, 1.2, w / 2, h / 2)
                end
            end
        end
        g.pop()
    end
    g.setColor(1, 1, 1)
    g.pop()
end

-- death sequence

local FALL_TIME    = 1.25  -- seconds for a downed chopper to drop from full altitude
local TANK_BURN    = 1.6   -- seconds the tank burns before the turret blows
local BLAST_RADIUS = 90    -- radius of the player's death explosion damage
local BLAST_DAMAGE = 20    -- toughness damage to nearby entities, the bomb's blast

-- The player's death explosion damages everything around the wreck, like a bomb.
function Player:_death_blast()
    if not self.world then return end
    local r2 = BLAST_RADIUS * BLAST_RADIUS
    local near, n = self.world:hittable_near(self.x, self.y, BLAST_RADIUS)
    for i = 1, n do
        local e = near[i]
        if e:is_alive() then
            local dx, dy = self.world:delta(e.x, e.y, self.x, self.y)
            if dx * dx + dy * dy < r2 then
                e:take_damage(BLAST_DAMAGE, dx, dy)
            end
        end
    end
    self.world:release_hittable()
end

-- Begin the death sequence: a chopper falls and explodes on the ground; a tank
-- burns with explosions and smoke, then its turret blows. Idempotent.
function Player:start_death()
    if self.death then return end
    if self.world then self.world:say("voice.mayday") end
    if self:is_flyer() then
        -- Keep the current velocity: a downed chopper carries its momentum forward
        -- as it falls (see _update_death_chopper), instead of stopping dead.
        self.land_state = "landing"   -- drop frames driven by altitude
        self.death = { phase = "fall", t = 0, fx = {} }
    else
        self.speed  = 0
        self.strafe = 0
        self.death = { phase = "burn", t = 0, spawn = 0, fx = {}, turret_exploded = false }
    end
end

-- Respawn the same vehicle at (x, y) after a crash: a fresh, fully fuelled and
-- undamaged vehicle, parked facing north like a fresh spawn. Keeps score, lives,
-- weapon and ammo; the world (destroyed enemies, objective progress) is left
-- untouched by the caller. Carried POWs are lost with the wreck.
function Player:respawn(x, y)
    self.x, self.y   = x, y
    self.angle       = 0
    self.turret_offset = 0
    self.turn_cursor = 0
    self.speed       = 0
    self.strafe      = 0
    self.altitude    = 0
    self.land_state  = "grounded"
    self.death       = nil
    self.damage_cause = nil
    self.armor       = self.max_armor
    self.fuel        = self.max_fuel
    self.pows        = 0
    self.fire_timer  = 0
    self._smoke_puffs   = {}
    self._smoke_timer   = 0
    self._hit_fx        = {}
end

function Player:death_done()
    return self.death ~= nil and self.death.phase == "done"
end

-- Advance a death fx entry. Animation entries expire when their clip ends; ballistic
-- entries (a tossed turret / debris chunk with a velocity) integrate an arc under
-- gravity, spin, optionally trail smoke, and expire on their ttl.
function Player:_update_death_fx(d, e, dt)
    if e.anim then e.anim:update(dt) end
    if e.vx then
        e.ox = e.ox + e.vx * dt
        e.oy = e.oy + e.vy * dt
        e.vy = e.vy + (e.gravity or 0) * dt
        if e.spin then e.rot = (e.rot or 0) + e.spin * dt end
        if e.trail then
            e.trail_t = (e.trail_t or 0) - dt
            if e.trail_t <= 0 then
                e.trail_t = 0.03
                d.fx[#d.fx + 1] = { anim = Animation.new("smoke"), ox = e.ox, oy = e.oy, scale = 0.55 }
            end
        end
    end
    if e.anim then return e.anim:is_done() end
    e.age = (e.age or 0) + dt
    return e.age >= (e.ttl or 1)
end

function Player:_update_death(dt)
    local d = self.death
    d.t = d.t + dt
    local n = #d.fx   -- fixed so fx spawned this frame update next frame
    for i = n, 1, -1 do
        local e = d.fx[i]
        if self:_update_death_fx(d, e, dt) then
            -- A flung piece (the turret) detonates where it lands, rather than just
            -- vanishing at the end of its arc.
            if e.explode then
                d.fx[#d.fx + 1] = { anim = Animation.new(e.explode), ox = e.ox, oy = e.oy }
                if self.world then self.world:explosion_light(self.x, self.y, "medium") end
            end
            table.remove(d.fx, i)
        end
    end
    if self:is_flyer() then
        self:_update_death_chopper(dt, d)
    else
        self:_update_death_tank(dt, d)
    end
end

function Player:_update_death_chopper(dt, d)
    if d.phase == "fall" then
        self:_update_anims(dt)   -- rotor keeps spinning on the way down
        -- Carry the momentum forward, bleeding it off with drag, so the wreck flies
        -- on and the camera keeps panning instead of the heli stopping mid-air.
        local drag  = math.max(0, 1 - dt * 0.6)
        self.speed  = self.speed  * drag
        self.strafe = self.strafe * drag
        self:_move(dt)
        self.altitude = math.max(0, self.altitude - dt / FALL_TIME)
        if self.altitude <= 0 then
            d.phase = "boom"
            d.boom  = Animation.new("explosion_large")
            self:_death_blast()
            if self.world then
                self.world:spawn_debris(self.x, self.y, "player")
                self.world:player_death_light(self.x, self.y)
                self.world:sound("explosion.bomb", self.x, self.y)
            end
        end
    elseif d.phase == "boom" then
        if d.boom then
            d.boom:update(dt)
            if d.boom:is_done() then d.phase = "done" end
        else
            d.phase = "done"
        end
    end
end

function Player:_update_death_tank(dt, d)
    if d.phase == "burn" then
        d.spawn = d.spawn - dt
        if d.spawn <= 0 then
            d.spawn = 0.10
            local r    = self.world.rng:random()
            local clip = (r < 0.4 and "explosion_small")
                      or (r < 0.7 and "explosion_medium") or "smoke"
            d.fx[#d.fx + 1] = {
                anim = Animation.new(clip),
                ox   = (self.world.rng:random() - 0.5) * 44,
                oy   = (self.world.rng:random() - 0.5) * 36,
            }
        end
        if d.t >= TANK_BURN then
            d.phase           = "turret"
            d.turret_exploded = true
            self:_tank_blow(d)
        end
    elseif d.phase == "turret" then
        if d.t >= TANK_BURN + 1.6 and #d.fx == 0 then d.phase = "done" end
    end
end

-- The tank's final blast: a large detonation and death-light flash, the turret
-- flung off spinning and trailing smoke, and a spray of debris chunks arcing out.
function Player:_tank_blow(d)
    d.fx[#d.fx + 1] = { anim = Animation.new("explosion_large"), ox = 0, oy = -4 }
    self:_death_blast()
    if self.world then
        self.world:spawn_debris(self.x, self.y, "player")
        self.world:player_death_light(self.x, self.y)
        self.world:sound("explosion.bomb", self.x, self.y)
    end

    local turret = self:_frames(self:tank_variant().turret)[1]
    if turret then
        local dir = (self.world.rng:random() < 0.5) and -1 or 1
        d.fx[#d.fx + 1] = {
            img     = turret,
            ox      = 0, oy = -4,
            vx      = dir * (30 + self.world.rng:random() * 30),
            vy      = -(150 + self.world.rng:random() * 50),
            gravity = 260,
            rot     = 0, spin = dir * (6 + self.world.rng:random() * 4),
            trail   = true, trail_t = 0,
            ttl     = 1.3, explode = "explosion_medium",
        }
    end

    for _ = 1, 8 do
        local a  = self.world.rng:random() * math.pi * 2
        local sp = 60 + self.world.rng:random() * 90
        d.fx[#d.fx + 1] = {
            anim    = Animation.new(self.world.rng:random() < 0.5 and "explosion_small" or "explosion_flak"),
            ox      = 0, oy = -4,
            vx      = StrictMath.cos(a) * sp,
            vy      = StrictMath.sin(a) * sp - 60,
            gravity = 220,
            scale   = 0.5 + self.world.rng:random() * 0.4,
        }
    end
end

function Player:_update_altitude(dt)
    if not self:is_flyer() then return end
    if self.land_state == "taking_off" then
        local tt = self.takeoff_time > 0 and self.takeoff_time or 0.01
        self.altitude = math.min(1.0, self.altitude + dt / tt)
        if self.altitude >= 1.0 then
            self.altitude   = 1.0
            self.land_state = "airborne"
        end
    elseif self.land_state == "landing" then
        -- Abort the descent and climb back up if the spot is over an obstacle.
        if self.world and self.world:blocked(self.x, self.y, self.collision_radius) then
            self.land_state = "taking_off"
            return
        end
        local lt = self.land_time > 0 and self.land_time or 0.01
        self.altitude = math.max(0.0, self.altitude - dt / lt)
        self.speed = self.speed * math.max(0, 1 - dt * 3)
        if self.altitude <= 0.0 then
            self.altitude   = 0.0
            self.land_state = "grounded"
            self.speed      = 0
            self.strafe     = 0
        end
    end
end

-- True if the action is held in this tick's input frame. The frame is set by the
-- gameplay scene from the player's input source (keyboard, replay, later a
-- network peer); the player never reads the keyboard itself, so a run driven by
-- recorded frames behaves exactly like the live one.
function Player:_held(action)
    return InputFrame.held(self.frame, action)
end

function Player:_apply_input(dt)
    -- Turn rates are gameplay speeds, so they take the global multiplier (movement
    -- is scaled in _move); acceleration ramps below stay on real dt.
    local turn_dt = dt * Config.speed_scale
    -- An analog frame (touch stick) scales every turn and strafe rate by its
    -- deflection; a digital one turns at full rate.
    local analog  = InputFrame.turn(self.frame)
    local rotate  = analog
    if not analog then
        rotate = 0
        if self:_held("left")  then rotate = rotate - 1 end
        if self:_held("right") then rotate = rotate + 1 end
    end

    local modifier = self:_held("modifier")
    local hull_turn = 0

    if self.vehicle == "tank" then
        -- shift + turn rotates the turret; otherwise the hull
        if modifier then
            if rotate ~= 0 then
                self.turret_offset = (self.turret_offset + rotate * self.turret_rate * turn_dt) % 360
            end
        elseif rotate ~= 0 then
            self.angle = (self.angle + rotate * self.turn_rate * turn_dt) % 360
            hull_turn = rotate
        end
        self.strafe = 0
    else
        -- chopper: smooth strafe toward target while shift is held
        local strafe_target = 0
        if modifier and analog then
            strafe_target = analog * self.strafe_speed
        elseif modifier then
            if self:_held("left")  then strafe_target = -self.strafe_speed end
            if self:_held("right") then strafe_target =  self.strafe_speed end
        end
        local sa = self.strafe_accel > 0 and self.strafe_accel or 9999
        if self.strafe < strafe_target then
            self.strafe = math.min(strafe_target, self.strafe + sa * dt)
        elseif self.strafe > strafe_target then
            self.strafe = math.max(strafe_target, self.strafe - sa * dt)
        end
        -- rotation only when shift is not held
        if not modifier and rotate ~= 0 then
            self.angle = (self.angle + rotate * self.turn_rate * turn_dt) % 360
            hull_turn = rotate
        end
    end

    -- The accel box dot drifts a little toward the turn while the hull is rotating,
    -- as if turning carried a small lateral acceleration; it eases back to center
    -- when the turn stops.
    self.turn_cursor = self.turn_cursor + (hull_turn - self.turn_cursor) * math.min(1, 5 * dt)

    if self:is_flyer() and self.land_state ~= "airborne" then return end

    local max_fwd = self.max_fwd * self.speed_factor
    local max_rev = self.max_rev * self.speed_factor

    if self:_held("up") then
        self.speed = math.min(self.speed + self.accel * self.speed_factor * dt, max_fwd)
    elseif self:_held("down") then
        self.speed = math.max(self.speed - self.brake * dt, -max_rev)
    else
        if self.speed > 0 then
            self.speed = math.max(0, self.speed - self.decel * dt)
        elseif self.speed < 0 then
            self.speed = math.min(0, self.speed + self.decel * dt)
        end
    end
end

-- HP the tank loses per tree it bulldozes through (EXTRA: explosive_trees). Tiny.
local TREE_CRUSH_DAMAGE = 0.35

-- A tank held against a wall counts as stuck when sliding along it makes less
-- than this share of the step it attempted.
local STUCK_SHARE = 0.1

-- EXTRA (explosive_trees): whether e is a tree a tank can smash through.
local function crushable(e)
    return Config.explosive_trees and e and e.type_data and e.type_data.explosive_tree
end

-- Whether a hull-sized circle at (x, y) is blocked by a solid object. With the
-- explosive_trees extra on, a tank at speed instead pops a tree it drives into and
-- passes through it for a tiny armor cost, rather than being stopped; below the
-- crush-speed threshold (a fraction of top speed) the tree still blocks.
-- Returns the blocking object as well.
function Player:_solid_at(x, y, r)
    local blocked, e = self.world:blocked(x, y, r)
    if not blocked then return false end
    if crushable(e) then
        local top = self.max_fwd * self.speed_factor
        if math.abs(self.speed) >= Config.tree_crush_speed * top then
            self.world:crush_tree(e)
            if not self.unlimited then
                self.armor        = math.max(0, self.armor - TREE_CRUSH_DAMAGE)
                self.damage_cause = "tree"
            end
            return false
        end
    end
    return true, e
end

-- The tank drove into solid object e, travelling (vx, vy): as in the original
-- (0x1fc94c) it bounces off when e lies within bump_arc of where it is going.
-- Its speed flips to the same share of the opposite top speed and it is set
-- back by bump_back of travel, so the controls then ease it out of the bounce.
-- Returns false when it only stops or slides: a glancing touch, or a crawl
-- under bump_min of top speed (the original bounces at any speed, which the
-- slower ramps here would turn into a shiver).
function Player:_bump(e, vx, vy)
    local fwd = math.max(1, self.max_fwd * self.speed_factor)
    local rev = math.max(1, self.max_rev * self.speed_factor)
    local top = self.speed > 0 and fwd or rev
    if math.abs(self.speed) < self.bump_min * top then return false end

    local ox, oy = self.world:delta(e.x, e.y, self.x, self.y)
    local along  = ox * vx + oy * vy
    local reach  = math.sqrt((ox * ox + oy * oy) * (vx * vx + vy * vy))
    if reach <= 0 or along < reach * StrictMath.cos(self.bump_arc * math.pi / 180) then return false end

    local back   = self.bump_back * Config.speed_scale
    local bx, by = self.x - vx * back, self.y - vy * back
    if not self.world:blocked(bx, by, self.collision_radius) then self.x, self.y = bx, by end
    self.speed = -self.speed / top * (self.speed > 0 and rev or fwd) * self.bump_bounce
    return true
end

function Player:_move(dt)
    local sdt    = dt * Config.speed_scale
    local vx, vy = self:velocity()
    local dx     = vx * sdt
    local dy     = vy * sdt

    if self.world and not self:is_flyer() then
        -- A tree it may push through is no wall to it: it neither bounces off
        -- one nor loses the speed it builds up against it.
        local r      = self.collision_radius
        local hit, e = self:_solid_at(self.x + dx, self.y + dy, r)
        local wall   = hit and not crushable(e)
        if wall and self:_bump(e, vx, vy) then
            dx, dy = 0, 0
        else
            -- Axis-separated so the tank slides along obstacles instead of sticking.
            local step = dx * dx + dy * dy
            local nx   = self.x + dx
            if self:_solid_at(nx, self.y, r) then nx = self.x end
            local ny = self.y + dy
            if self:_solid_at(nx, ny, r) then ny = self.y end
            dx, dy = nx - self.x, ny - self.y
            self.x, self.y = nx, ny
            -- Held against a wall with next to nowhere to slide, it stands,
            -- and does not gather speed for another bump.
            if wall and dx * dx + dy * dy < STUCK_SHARE * STUCK_SHARE * step then self.speed = 0 end
        end
    else
        self.x = self.x + dx
        self.y = self.y + dy
    end
    if self.world then self.world:count("pixels", math.sqrt(dx * dx + dy * dy)) end

    -- Seamless wrap: leaving one edge re-enters from the opposite one.
    self.x = self.x % self.world_size
    self.y = self.y % self.world_size
end

function Player:_drain_fuel(dt)
    if self.unlimited then return end
    self.fuel = math.max(0, self.fuel - self.fuel_drain * dt)
end

function Player:_update_anims(dt)
    if self.vehicle == "tank" then
        if math.abs(self.speed) > 1 then self._tank_anim:update(dt) end
        return
    end
    -- The rotor sheets are grouped into 8-frame spin cycles, one cycle per pitch
    -- (bladep) or bank (bladeb) position. Pick the group matching the body's
    -- current pitch/bank, then spin only within that group's 8 frames so the blades
    -- rotate smoothly instead of jumping between positions each cycle.
    local bank = self:_using_bank()
    self._rotor_clip = bank and "bladeb" or "bladep"
    local clip   = Animation.clip(self._rotor_clip)
    local groups = clip and math.max(1, math.floor(clip:frame_count() / 8)) or 1
    local level  = bank and self:_bank_level01() or self:_pitch_level01()
    self._rotor_group = math.max(0, math.min(groups - 1, math.floor(level * (groups - 1) + 0.5)))
    if self.rotor_fps > 0 then
        self._rotor_spin = (self._rotor_spin + dt * self.rotor_fps) % 8
    end
end

-- state transitions

function Player:take_off()
    if not self:is_flyer() then return end
    if self.land_state ~= "grounded" then return end
    self.land_state = "taking_off"
end

function Player:land()
    if not self:is_flyer() then return end
    if self.land_state ~= "airborne" then return end
    self.land_state = "landing"
end

function Player:refuel(amount)
    self.fuel = math.min(self.max_fuel, self.fuel + (amount or self.max_fuel))
end

function Player:repair(amount)
    self.armor = math.min(self.max_armor, self.armor + (amount or self.max_armor))
end

-- Settled enough to load/unload people or plant a charge: a chopper must be
-- grounded; a tank must be nearly stopped (manual: land on or stop over a zone).
function Player:is_stationary()
    if self:is_flyer() then return self.land_state == "grounded" end
    return math.abs(self.speed) < 5
end

function Player:is_dead()
    if self.unlimited then return false end
    return self.armor <= 0 or self.fuel <= 0
end

function Player:camera_angle()
    return -self.angle * math.pi / 180
end

-- sprite helpers

-- Night missions ship a darker, palette-correct vehicle set under the same clip
-- name plus an "n" suffix; resolve to it when one exists, else the day sprite.
function Player:_clip(name)
    if self.world and self.world:dark_art() then
        local night = name .. "n"
        if Animation.clip(night) then return night end
    end
    return name
end

function Player:_frames(clip_name)
    local clip = Animation.clip(self:_clip(clip_name))
    return clip and clip.frames or {}
end

function Player:_using_bank()
    return math.abs(self.strafe) > STRAFE_THRESHOLD
end

-- Normalized pitch/bank position in [0,1] (0.5 = neutral), shared by the body
-- frame and the rotor group so the spinning rotor tracks the hull's tilt.
function Player:_pitch_level01()
    if self.speed >= 0 then
        local t = self.speed / math.max(1, self.max_fwd * self.speed_factor)
        return 0.5 - 0.5 * math.min(1, t)
    end
    local t = (-self.speed) / math.max(1, self.max_rev * self.speed_factor)
    return 0.5 + 0.5 * math.min(1, t)
end

function Player:_bank_level01()
    local t = self.strafe_speed > 0 and (self.strafe / self.strafe_speed) or 0
    return math.max(0, math.min(1, (t + 1) * 0.5))
end

-- Current rotor frame: the active group's base plus the spin phase, wrapped.
function Player:_rotor_image()
    local clip = Animation.clip(self:_clip(self._rotor_clip))
    if not clip or clip:is_empty() then return nil end
    local n   = clip:frame_count()
    local idx = self._rotor_group * 8 + (math.floor(self._rotor_spin) % 8)
    return clip.frames[(idx % n) + 1]
end

function Player:_chopper_body_frame()
    local skin = self.chopper_skin or 1

    if self.land_state == "landing" or self.land_state == "taking_off"
    or self.land_state == "grounded" then
        local frame_idx = math.floor((1.0 - self.altitude) * (DROP_FRAME_COUNT - 1) + 0.5) + 1
        local frames = self:_frames("chopdrp" .. skin)
        return frames[math.max(1, math.min(#frames, frame_idx))]
    end

    if self:_using_bank() then
        local t         = self.strafe_speed > 0 and (self.strafe / self.strafe_speed) or 0
        local frame_idx = math.floor(BANK_NEUTRAL + t * BANK_NEUTRAL + 0.5) + 1
        local frames = self:_frames("chopbnk" .. skin)
        return frames[math.max(1, math.min(BANK_MAX_R + 1, frame_idx))]
    end

    local n = PITCH_NEUTRAL_FRAME
    local frame_idx
    if self.speed >= 0 then
        local t = self.speed / math.max(1, self.max_fwd * self.speed_factor)
        frame_idx = math.floor(n - n * t + 0.5) + 1
    else
        local t = (-self.speed) / math.max(1, self.max_rev * self.speed_factor)
        frame_idx = math.floor(n + (PITCH_FRAME_COUNT - 1 - n) * t + 0.5) + 1
    end
    local frames = self:_frames("choppit" .. skin)
    return frames[math.max(1, math.min(#frames, frame_idx))]
end

-- draw

-- Ground shadow cast by the chopper, drawn before the vehicle and its smoke so it
-- sits on the terrain. The body is drawn upright at screen center (the world spins
-- around it), so the silhouette is upright too; the cast direction is the fixed
-- world bottom-right rotated by the camera angle, sliding out and fading in with
-- altitude (a landed chopper casts none). Skipped for tanks and night missions.
-- soft: inside the soft-shadow pass, where the rotor casts too.
function Player:draw_shadow(soft)
    if not self:is_flyer() then return end
    if not (self.world and self.world:shadows_enabled()) then return end
    local alt = self.altitude
    if alt <= 0 then return end
    local body = self:_chopper_body_frame()
    if not body then return end

    local g = love.graphics
    local cx, cy
    if self.camera then
        cx, cy = self.camera:screen_center()
    else
        local screen_w, screen_h = g.getDimensions()
        cx, cy = screen_w / 2, screen_h / 2
    end
    local s = self.sprite_scale
    if self.camera then s = s * self.camera:zoom_ratio() end

    local a  = (self.camera and self.camera.angle) or 0
    local dx = Shadow.DIR_X * math.cos(a) - Shadow.DIR_Y * math.sin(a)
    local dy = Shadow.DIR_X * math.sin(a) + Shadow.DIR_Y * math.cos(a)
    local shadow_offset = Shadow.OFFSET * s * alt
    local w, h = body:getDimensions()
    local sx, sy = cx + dx * shadow_offset, cy + dy * shadow_offset
    -- Photo mode turns the view away from the upright body: the camera angle
    -- above already carries that turn, the silhouette takes it here.
    local rot = (self.camera and self.camera.subject_rot) or 0
    Shadow.draw(body, sx, sy, rot, s, s, w / 2, h / 2, Shadow.ALPHA * alt)
    local rotor = soft and self:_rotor_image()
    if rotor then
        local rw, rh = rotor:getDimensions()
        local rs     = s * (ROTOR_MIN_SCALE + (1 - ROTOR_MIN_SCALE) * alt)
        local ry     = self.rotor_y_offset
        Shadow.draw(rotor, sx - math.sin(rot) * ry, sy + math.cos(rot) * ry, rot, rs, rs, rw / 2, rh / 2,
            Shadow.ROTOR_ALPHA * alt)
    end
    g.setColor(1, 1, 1)
end

-- Ground shadows of the chopper's damage smoke, cast from full flying height.
-- Soft-shadow pass only; a tank's smoke casts none.
function Player:draw_smoke_shadows()
    if not self.camera or #self._smoke_puffs == 0 or not self:is_flyer() then return end
    if not (self.world and self.world:shadows_enabled()) then return end
    local g  = love.graphics
    local dx = Shadow.DIR_X * Shadow.OFFSET
    local dy = Shadow.DIR_Y * Shadow.OFFSET
    g.push()
    self.camera:apply()
    for _, t in ipairs(self.camera:tiles()) do
        g.push()
        g.translate(t.ox, t.oy)
        for _, puff in ipairs(self._smoke_puffs) do
            local img = puff.anim:current_image()
            if img then
                local w, h = img:getDimensions()
                Shadow.draw(img, puff.x + dx, puff.y + dy, 0, 1.2, 1.2, w / 2, h / 2, Shadow.SMOKE_ALPHA)
            end
        end
        g.pop()
    end
    g.setColor(1, 1, 1)
    g.pop()
end

function Player:draw()
    local g      = love.graphics
    local cx, cy
    if self.camera then
        cx, cy = self.camera:screen_center()
    else
        local screen_w, screen_h = g.getDimensions()
        cx, cy = screen_w / 2, screen_h / 2
    end
    local s = self.sprite_scale
    if self.camera then s = s * self.camera:zoom_ratio() end

    -- The vehicle is drawn upright, the world turned around it. Photo mode turns
    -- the view further, so the upright drawing turns with it about the focus.
    local rot = self.camera and self.camera.subject_rot
    if rot then
        g.push()
        g.translate(cx, cy)
        g.rotate(rot)
        g.translate(-cx, -cy)
    end
    g.setColor(1, 1, 1)
    if self.death then
        self:_draw_death(g, cx, cy, s)
    elseif self.vehicle == "tank" then
        self:_draw_tank(g, cx, cy, s)
    else
        self:_draw_chopper(g, cx, cy, s)
    end
    g.setColor(1, 1, 1)
    if rot then g.pop() end
end

function Player:_draw_death(g, cx, cy, s)
    local d = self.death
    if self:is_flyer() then
        if d.phase == "fall" then
            local jx = (math.random() - 0.5) * 12   -- shake while plummeting
            local jy = (math.random() - 0.5) * 12
            self:_draw_chopper(g, cx + jx, cy + jy, s)
        elseif d.phase == "boom" and d.boom then
            local img = d.boom:current_image()
            if img then
                local w, h = img:getDimensions()
                g.draw(img, cx, cy, 0, s, s, w / 2, h / 2)
            end
        end
    else
        self:_draw_tank(g, cx, cy, s)   -- burning hull; turret skipped once exploded
    end
    -- explosions / smoke / flung debris around the wreck
    for _, e in ipairs(d.fx) do
        local img = e.img or (e.anim and e.anim:current_image())
        if img then
            local w, h = img:getDimensions()
            local es   = s * (e.scale or 1)
            g.setColor(1, 1, 1)
            g.draw(img, cx + e.ox * s, cy + e.oy * s, e.rot or 0, es, es, w / 2, h / 2)
        end
    end
    g.setColor(1, 1, 1)
end

function Player:_draw_centered(g, img, cx, cy, s)
    if not img then return end
    local w, h = img:getDimensions()
    g.draw(img, cx, cy, 0, s, s, w / 2, h / 2)
end

function Player:_draw_chopper(g, cx, cy, s)
    self:_draw_centered(g, self:_chopper_body_frame(), cx, cy, s)
    local rotor_img = self:_rotor_image()
    local rs = s * (ROTOR_MIN_SCALE + (1 - ROTOR_MIN_SCALE) * self.altitude)
    self:_draw_centered(g, rotor_img, cx, cy + self.rotor_y_offset, rs)
end

-- Draw this player as the co-op teammate, seen from another player's camera.
-- Positioned at our world point projected into cam, rotated to our heading in
-- that camera's frame (frame 0 points north; cam.angle re-aligns it). A ring in
-- the player's color makes the teammate easy to spot.
function Player:draw_remote(g, cam, color)
    if self.death then return end
    local sx, sy = cam:project(self.x, self.y)
    local s      = self.sprite_scale * cam:zoom_ratio()
    local base   = self.angle * math.pi / 180 + (cam.angle or 0)

    g.setColor(1, 1, 1)
    if self.vehicle == "tank" then
        local trot = (self.angle + self.turret_offset) * math.pi / 180 + (cam.angle or 0)
        self:_draw_tank_parts(g, sx, sy, s, base, trot, true)
    else
        local body = self:_chopper_body_frame()
        if body then
            local w, h = body:getDimensions()
            g.draw(body, sx, sy, base, s, s, w / 2, h / 2)
        end
        local rotor = self:_rotor_image()
        if rotor then
            local w, h = rotor:getDimensions()
            local rs   = s * (ROTOR_MIN_SCALE + (1 - ROTOR_MIN_SCALE) * self.altitude)
            g.draw(rotor, sx, sy, base, rs, rs, w / 2, h / 2)
        end
    end

    if color then
        g.setColor(color[1], color[2], color[3], 0.9)
        g.setLineWidth(2)
        g.circle("line", sx, sy, 14 * s / 3 + 6)
        g.setLineWidth(1)
    end
    g.setColor(1, 1, 1)
end

-- Ground shadow for this player seen as the co-op teammate in another player's
-- camera. Mirrors draw_remote's placement (projected to our world point, the body
-- silhouette turned to our heading in that camera's frame); the cast direction is
-- the fixed world bottom-right rotated by the camera angle, sliding out and fading
-- in with altitude. Skipped for tanks, night missions, and grounded/dead flyers.
-- soft: inside the soft-shadow pass, where the rotor casts too.
function Player:draw_remote_shadow(g, cam, soft)
    if self.death then return end
    if not self:is_flyer() then return end
    if not (self.world and self.world:shadows_enabled()) then return end
    local alt = self.altitude
    if alt <= 0 then return end
    local body = self:_chopper_body_frame()
    if not body then return end

    local sx, sy = cam:project(self.x, self.y)
    local s      = self.sprite_scale * cam:zoom_ratio()
    local base   = self.angle * math.pi / 180 + (cam.angle or 0)
    local a  = cam.angle or 0
    local dx = Shadow.DIR_X * math.cos(a) - Shadow.DIR_Y * math.sin(a)
    local dy = Shadow.DIR_X * math.sin(a) + Shadow.DIR_Y * math.cos(a)
    local shadow_offset = Shadow.OFFSET * s * alt
    local w, h          = body:getDimensions()
    local shx, shy      = sx + dx * shadow_offset, sy + dy * shadow_offset
    Shadow.draw(body, shx, shy, base, s, s, w / 2, h / 2, Shadow.ALPHA * alt)
    local rotor = soft and self:_rotor_image()
    if rotor then
        local rw, rh = rotor:getDimensions()
        local rs     = s * (ROTOR_MIN_SCALE + (1 - ROTOR_MIN_SCALE) * alt)
        Shadow.draw(rotor, shx, shy, base, rs, rs, rw / 2, rh / 2, Shadow.ROTOR_ALPHA * alt)
    end
    g.setColor(1, 1, 1)
end

function Player:_draw_tank(g, cx, cy, s)
    local turret = not (self.death and self.death.turret_exploded)
    self:_draw_tank_parts(g, cx, cy, s, 0, self.turret_offset * math.pi / 180, turret)
end

function Player:_draw_tank_parts(g, x, y, s, hull_rot, turret_rot, with_turret)
    -- EXTRA (tank_recoil): the turret sits back along its barrel after a shot.
    local detailfx = self.world and self.world.detailfx
    local kick     = detailfx and detailfx:recoil_kick(self) or 0
    Player.draw_tank_variant(g, self:tank_variant(), x, y, s, hull_rot, turret_rot, {
        frame     = self._tank_anim.frame,
        night     = self.world and self.world:dark_art(),
        turret    = with_turret,
        turret_dx = -math.sin(turret_rot) * kick * s,
        turret_dy =  math.cos(turret_rot) * kick * s,
    })
end

-- Hull and turret of tank variant v at (x, y), each turned to its own rotation;
-- shared with the vehicle select preview. The hull pivots on the variant's hull
-- anchor (else its image center) and shows tread frame opts.frame when the clip
-- has one; the turret is axis-aligned frame 0 (barrels north), runtime-rotated
-- about its anchor (else its art center) so it spins in place. opts.night picks
-- the "n" night clips where they exist, and dims a part that has none by the
-- variant's night_tint: the camo sets taken from other missions come in day
-- colours only. opts.turret false leaves the turret off.
function Player.draw_tank_variant(g, v, x, y, s, hull_rot, turret_rot, opts)
    opts = opts or {}
    local r, gr, b, a = g.getColor()
    local function clip_name(name)
        local tint = opts.night and v.night_tint
        if opts.night and Animation.clip(name .. "n") then name, tint = name .. "n", nil end
        if tint then g.setColor(r * tint[1], gr * tint[2], b * tint[3], a) else g.setColor(r, gr, b, a) end
        return name
    end
    local hull = Animation.clip(clip_name(v.hull))
    local body = hull and (hull.frames[opts.frame or 1] or hull.frames[1])
    if body then
        local w, h = body:getDimensions()
        local ha   = v.hull_anchor
        g.draw(body, x, y, hull_rot, s, s, ha and ha[1] or w / 2, ha and ha[2] or h / 2)
    end
    g.setColor(r, gr, b, a)
    if opts.turret == false then return end
    local turret_clip = clip_name(v.turret)
    local top = Animation.clip(turret_clip)
    local img = top and top.frames[1]
    if img then
        local ax, ay
        if v.turret_anchor then
            ax, ay = v.turret_anchor[1], v.turret_anchor[2]
        else
            ax, ay = Animation.frame_anchor(turret_clip, 1)
        end
        g.draw(img, x + (opts.turret_dx or 0), y + (opts.turret_dy or 0), turret_rot, s, s, ax, ay)
    end
    g.setColor(r, gr, b, a)
end

return Player
