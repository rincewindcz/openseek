-- SPDX-License-Identifier: MIT
-- Copyright (c) 2026 Michal Genserek

local Class      = require "engine.core.class"
local json       = require "lib.json"
local StrictMath = require "lib.strict_math"
local Animation  = require "engine.core.animation"
local Config     = require "engine.core.config"
local Mathx      = require "engine.core.mathx"
local Score      = require "engine.game.score"
local Stats      = require "engine.game.stats"
local Shadow     = require "engine.game.shadow"
local AirStrike  = require "engine.game.air_strike"
local EnemyFire  = require "engine.game.enemy_fire"
local Difficulty = require "engine.game.difficulty"

-- Projectile

local Projectile = Class()

function Projectile:init(p)
    self.x          = p.x
    self.y          = p.y
    self.vx         = p.vx
    self.vy         = p.vy
    self.carry_vx   = p.carry_vx or 0  -- the shooter's motion, kept on top of its own
    self.carry_vy   = p.carry_vy or 0
    self.damage     = p.damage
    self.aoe        = p.aoe  or 0
    self.owner      = p.owner
    self.shooter    = p.shooter   -- firing Player (player rounds only), for score / friendly fire
    self.lifetime   = p.lifetime
    self.radius     = p.radius
    self.weapon_def = p.weapon_def
    self.weapon     = p.weapon      -- weapons.json key
    self.angle_rad  = p.angle_rad  -- Love2D draw rotation (radians)
    self.max_range  = p.max_range
    self.accel      = p.accel or 0  -- forward acceleration (px/s^2), e.g. tracers
    self.max_speed  = p.max_speed   -- speed cap for accelerating rounds (nil = uncapped)
    self.min_speed  = p.min_speed   -- speed floor for decelerating rounds (the enemy shell)
    self.traveled   = 0
    self.trail          = p.trail            -- effect clip dropped along the path
    self.trail_interval = p.trail_interval or 14
    self._trail_dist    = 0
    self.alive      = true
    self.scale      = 1
    -- A clip played once over the flight instead of on the clock (the flame
    -- thrower's puff, which blooms and thins out by its range).
    self.flight_anim = p.flight_anim or false
    -- Resolved draw sprite (the per-mission tracer streak overrides weapon_def.proj_sprite;
    -- false when none of a fallback list is in the game data).
    if p.sprite ~= nil then
        self.sprite = p.sprite
    else
        self.sprite = p.weapon_def and p.weapon_def.proj_sprite
    end
    -- Animated sprite (e.g. the growing tracer streak); plays once, holds last frame.
    if p.animate then self.anim = Animation.new(self.sprite) end
    -- Bomb: glides forward while falling away (the sprite shrinks). Both motions
    -- are eased, so it covers most of its forward distance early and creeps the
    -- rest while shrinking faster toward the end. It never collides in flight.
    if self.weapon_def and self.weapon_def.proj_type == "bomb_drop" then
        self.bomb_phase = "drop"
        self.bomb_t     = 0
        self.bomb_x0    = self.x
        self.bomb_y0    = self.y
        local speed_now = math.sqrt(self.vx * self.vx + self.vy * self.vy)
        self.bomb_dx    = speed_now > 0 and self.vx / speed_now or 0
        self.bomb_dy    = speed_now > 0 and self.vy / speed_now or 0
    end
end

-- A dropped bomb eases forward (fast then slow) while shrinking (slow then fast)
-- to fake a bomb thrown ahead and falling away from the camera. It never
-- collides in flight; CombatSystem detonates it where it lands.
local BOMB_MIN_SCALE = 0.15
function Projectile:_update_bomb(dt)
    self.bomb_t = self.bomb_t + dt
    local dur = self.weapon_def.fall_time or 0.6
    local t   = math.min(1, self.bomb_t / dur)
    local fwd = 1 - (1 - t) * (1 - t)              -- ease-out forward glide
    local dist = (self.weapon_def.fly_distance or 140) * fwd
    self.x = self.bomb_x0 + self.bomb_dx * dist
    self.y = self.bomb_y0 + self.bomb_dy * dist
    self.scale = 1 - (1 - BOMB_MIN_SCALE) * (t * t) -- ease-in shrink
    if self.anim then self.anim:update(dt) end
    if t >= 1 then self.alive = false end
end

function Projectile:update(dt)
    if self.bomb_phase then return self:_update_bomb(dt) end
    if self.accel ~= 0 then
        local speed_now = math.sqrt(self.vx * self.vx + self.vy * self.vy)
        if speed_now > 0 then
            local new_speed = speed_now + self.accel * dt
            if self.max_speed and new_speed > self.max_speed then new_speed = self.max_speed end
            if new_speed < (self.min_speed or 0) then new_speed = self.min_speed or 0 end
            self.vx = self.vx / speed_now * new_speed
            self.vy = self.vy / speed_now * new_speed
        end
    end
    local sdt = dt * Config.speed_scale
    local dx = self.vx * sdt
    local dy = self.vy * sdt
    -- The carried motion moves the round without using up its range, so the
    -- reach is measured from the moving shooter.
    self.x = self.x + dx + self.carry_vx * sdt
    self.y = self.y + dy + self.carry_vy * sdt
    local step = math.sqrt(dx * dx + dy * dy)
    self.traveled = self.traveled + step
    if self.trail then self._trail_dist = self._trail_dist + step end
    if self.max_range and self.traveled >= self.max_range then self.alive = false end
    if self.anim then self.anim:update(dt) end
    self.lifetime = self.lifetime - dt
    if self.lifetime <= 0 then self.alive = false end
end

-- Frame (1-based) of the sprite clip to draw: the animation's, or for a
-- flight_anim round the share of its range it has covered.
function Projectile:_frame(clip)
    if self.anim then return self.anim.frame end
    if self.flight_anim and self.max_range then
        local n = #clip.frames
        return math.min(n, math.floor(self.traveled / self.max_range * n) + 1)
    end
    return 1
end

function Projectile:get_image()
    if not self.sprite then return nil end
    if self.anim then return self.anim:current_image() end
    local clip = Animation.clip(self.sprite)
    if not clip or #clip.frames == 0 then return nil end
    return clip.frames[self:_frame(clip)]
end

-- Draw origin that centers the sprite's visible art on the projectile position.
function Projectile:get_anchor()
    if not self.sprite then return 0, 0 end
    local clip = Animation.clip(self.sprite)
    return Animation.frame_anchor(self.sprite, clip and self:_frame(clip) or 1)
end

-- CombatSystem

-- The enemy tracer streak ships under a different BIN per mission (mission 3 has
-- none, so it keeps the default). weapons.json names the generic "trace"; the
-- matching per-mission clip is swapped in at fire time from the world's mission.
local TRACER_SPRITE = { [0] = "trace", [1] = "strace", [2] = "jtrace", [4] = "rtrace" }

-- One of these bursts on the player's vehicle each time an enemy round connects.
local PLAYER_HIT_FX = { "fire", "missile_smoke", "smoke2" }

-- Fading steps of the EXTRA (aim_laser) line.
local AIM_LASER_SEGMENTS = 6

-- Blink rate of an armed remote mine's light (EXTRA remote_mine).
local MINE_BLINK_HZ = 2

local CombatSystem = Class()

function CombatSystem:init(world, camera)
    self.world       = world
    self.camera      = camera
    self.player      = nil
    self.players     = {}   -- all controllable players (1 normally, 2 in split screen)
    self.heli_sys    = nil  -- enemy helicopter system (set by main); its helis are hittable
    self.friendly_fire = false  -- co-op: a player's weapons also hurt the other players
    self.projectiles = {}
    self.effects     = {}   -- transient world anims (missile trails, napalm fire)
    self.weapons     = {}
    self._swing      = {}
    self._alt        = {}   -- per owner+weapon side toggle for alternate_side weapons
    self.air_strike  = AirStrike:new(world, self)
    self.enemy_fire  = nil  -- enemy firing rules (EnemyFire), built by load
end

-- Spawn a transient world-space effect. opts: {rot, scale, damage, radius,
-- lifetime, sound}. A damage effect applies its damage once to entities within
-- radius. lifetime bounds looping clips (napalm fire); non-looping clips also
-- cull when their anim ends. `sound` overrides the explosion event this effect
-- would otherwise emit (false silences it).
function CombatSystem:add_effect(clip_name, x, y, opts)
    opts = opts or {}
    -- Explosion clips (explosion_<size>) light the scene, pop a bright burst and
    -- sound off, and are drawn with the mission's own variant.
    local size = clip_name:match("^explosion_(%a+)")
    local anim = Animation.new(size and self.world:explosion_clip(size) or clip_name)
    if anim:is_done() then return end
    if size then
        self.world:explosion_light(x, y, size)
        if opts.sound ~= false then
            self.world:sound(opts.sound or ("explosion." .. size), x, y)
        end
    end
    self.effects[#self.effects + 1] = {
        anim     = anim,
        clip     = clip_name,
        x        = x,
        y        = y,
        rot      = opts.rot   or 0,
        scale    = opts.scale or 1,
        damage   = opts.damage,
        shooter  = opts.shooter,      -- firing Player of a damage effect, for friendly fire
        radius   = opts.radius or 0,
        lifetime = opts.lifetime,
        delay    = opts.delay or 0,   -- seconds before the effect ignites (napalm wave)
        shadow   = opts.shadow,       -- airborne puff (a missile trail) that casts a ground shadow (the weapon's flag)
        age      = 0,
        hit      = false,
    }
end

function CombatSystem:load(path)
    local raw = love.filesystem.read(path)
    if not raw then error("combat: missing " .. path) end
    self.weapons    = json.decode(raw)
    self.enemy_fire = EnemyFire:new(self.world, self)
end

-- Draw sprite for a weapon's projectile, swapping in the current mission's tracer.
-- A list names fallbacks: the first clip the game data has (the shareware
-- release lacks mine2), or false when it has none.
function CombatSystem:_resolve_sprite(weapon_def)
    local sprite = weapon_def.proj_sprite
    if type(sprite) == "table" then
        local pick = false
        for _, name in ipairs(sprite) do
            local clip = Animation.clip(name)
            if clip and #clip.frames > 0 then
                pick = name
                break
            end
        end
        return pick
    end
    if weapon_def.proj_type == "tracer" and self.world and self.world.stage_name then
        local name = TRACER_SPRITE[self.world:mission()]
        if name and Animation.clip(name) then sprite = name end
    end
    -- An enemy round drawn with whatever sprite the stage files under that
    -- projectile class (the same gun fires "ffr" in one mission, "bullet" in another).
    local stage = weapon_def.proj_class and self.world and self.world.stage
    local cls   = stage and stage.classes[weapon_def.proj_class + 1]
    local asset = cls and cls.asset and stage.assets[cls.asset + 1]
    if asset and asset.file then
        local name = asset.file:lower():gsub("%.bin$", "")
        local clip = Animation.clip(name)
        if clip and #clip.frames > 0 then sprite = name end
    end
    return sprite
end

-- The pod (1 right, -1 left) the next round of an alternate-side weapon leaves.
function CombatSystem:next_side(owner, weapon_name)
    return (self._alt[tostring(owner) .. weapon_name] == 1) and -1 or 1
end

-- Returns false when the shot was refused (an air strike already pending), so
-- the caller spends no ammo.
function CombatSystem:fire(x, y, angle_deg, weapon_name, owner, level_idx, range_override, shooter)
    local weapon_def = self.weapons[weapon_name]
    if not weapon_def then return end
    -- Crash picture trivia: the players' shots and the rounds fired at them.
    local tally = owner == "player" and "shots" or "rounds"
    if weapon_def.proj_type == "air_strike" then
        local called = self.air_strike:call(x, y, angle_deg, weapon_def, level_idx or 1, shooter)
        if called ~= false then self.world:count(tally) end
        return called
    end
    -- Muzzle flash and report at the gun for every shooter (player, ground AI,
    -- helis). The event is named after the weapon; data/audio.json decides which
    -- clip that is, and an unmapped weapon simply fires silently.
    self.world:muzzle_light(x, y)
    self.world:weapon_fired(x, y, weapon_name, shooter)
    self.world:sound("weapon." .. weapon_name, x, y, shooter and shooter.vehicle and { variant = shooter.vehicle })
    level_idx = level_idx or 1
    local level = (weapon_def.levels and weapon_def.levels[level_idx]) or weapon_def

    -- Forward direction in world space (angle_deg: 0=north CW)
    local rad     = (angle_deg - 90) * math.pi / 180
    local fwd_x   = StrictMath.cos(rad)
    local fwd_y   = StrictMath.sin(rad)
    -- Right-perpendicular (90 deg CW in Y-down screen space): (-fwd_y, fwd_x)
    local right_x = -fwd_y
    local right_y =  fwd_x

    -- Napalm and similar: a widening cone of ground fire ahead, no projectiles.
    if weapon_def.proj_type == "flame" then
        self.world:count(tally)
        return self:_fire_flame(x, y, fwd_x, fwd_y, rad, weapon_def, level, shooter)
    end

    -- Range cap: player shots carry the weapon's range so they cannot cross the
    -- map; enemies pass their attack range so their shots reach.
    local max_range = range_override or level.range or self:player_range(weapon_def)

    -- Multi-frame projectile sprites animate (the tracer streak that grows),
    -- unless the clip is paced by the flight instead (flight_anim).
    local sprite    = self:_resolve_sprite(weapon_def)
    local clip      = sprite and Animation.clip(sprite)
    local animate   = clip and #clip.frames > 1 and not weapon_def.flight_anim or false

    -- Enemy rounds deal the original's damage for the difficulty level.
    local damage = level.damage or weapon_def.damage or 10
    if owner ~= "player" and weapon_def.enemy_damage then
        damage = weapon_def.enemy_damage[Difficulty.damage_level()]
    end

    local speed      = weapon_def.speed or 0
    local spread     = (level.spread_deg or weapon_def.spread_deg or 0) * math.pi / 180
    local count      = level.count   or 1
    local streams    = level.streams or 1
    local side       = level.side_offset or 0
    local side_list  = level.side_offsets   -- explicit per-projectile lateral offsets (px)
    local total      = side_list and #side_list or math.max(count, streams)
    self.world:count(tally, total)

    local swing_off = 0
    if level.swing then
        local key   = tostring(owner) .. weapon_name
        local swing = level.swing_deg and level.swing_deg * math.pi / 180 or spread
        swing_off = StrictMath.sin(self._swing[key] or 0) * swing
    end

    -- Alternate-side weapons (mega missile) fire one round, swapping the muzzle
    -- between the left and right pod each trigger.
    local alt_sign = 0
    if weapon_def.alternate_side then
        alt_sign = self:next_side(owner, weapon_name)
        self._alt[tostring(owner) .. weapon_name] = alt_sign
    end

    -- Lock-on: locking missile levels (player) and homing enemy weapons steer
    -- toward a target each frame at a limited turn rate, so the shot can be
    -- evaded by quick maneuvering.
    local homing    = level.locking or weapon_def.homing or false
    local turn_rate = level.turn_rate or weapon_def.turn_rate or 90
    local target
    if homing then
        if owner == "player" then
            target = self:player_lock_target(x, y, angle_deg, max_range, weapon_def.target_kind,
                weapon_def.lock_arc)
        else
            -- A gun that has turned on a person sends its missile after them.
            target = (type(owner) == "table" and owner.person_target) or self:_nearest_player(x, y)
        end
        if not target then homing = false end
    end

    -- EXTRA (flame_momentum): the round keeps the weapon's `momentum` share of
    -- its shooter's speed along the aim, so a stream does not shorten ahead of
    -- a driving tank.
    local carry_vx, carry_vy = 0, 0
    if Config.flame_momentum and weapon_def.momentum and shooter and shooter.velocity then
        local vx, vy = shooter:velocity()
        local along  = (vx * fwd_x + vy * fwd_y) * weapon_def.momentum
        carry_vx, carry_vy = fwd_x * along, fwd_y * along
    end

    for i = 1, total do
        -- Angular spread offset
        local angle_off = swing_off
        if total > 1 and spread > 0 then
            angle_off = angle_off + (i - (total + 1) / 2) * spread / math.max(1, total - 1)
        end

        -- Lateral position offset (perpendicular to travel)
        local ox, oy = 0, 0
        if side_list then
            local dist = side_list[i]
            ox = right_x * dist
            oy = right_y * dist
        elseif side > 0 and total > 1 then
            local dist = (i - (total + 1) / 2) * side / math.max(1, total - 1)
            ox = right_x * dist
            oy = right_y * dist
        end
        if weapon_def.alternate_side then
            ox = right_x * side * alt_sign
            oy = right_y * side * alt_sign
        end

        local fire_rad = rad + angle_off
        local lifetime = weapon_def.lifetime or 2
        if weapon_def.lifetime_random then
            lifetime = lifetime + self.world.rng:random() * weapon_def.lifetime_random
        end
        local projectile = Projectile:new({
            x          = x + ox,
            y          = y + oy,
            vx         = StrictMath.cos(fire_rad) * speed,
            vy         = StrictMath.sin(fire_rad) * speed,
            carry_vx   = carry_vx,
            carry_vy   = carry_vy,
            damage     = damage,
            aoe        = weapon_def.aoe    or 0,
            owner      = owner,
            shooter    = shooter,
            lifetime   = lifetime,
            radius     = weapon_def.proj_radius or 3,
            weapon_def = weapon_def,
            weapon     = weapon_name,
            sprite     = sprite,
            max_range  = max_range,
            accel      = weapon_def.proj_accel or 0,
            max_speed  = weapon_def.max_speed,
            min_speed  = weapon_def.min_speed,
            animate    = animate,
            trail          = weapon_def.trail,
            trail_interval = weapon_def.trail_interval,
            flight_anim    = weapon_def.flight_anim,
            -- Rotation for drawing: angle_deg in our CW-from-north system maps to Love2D radians
            angle_rad  = angle_deg * math.pi / 180 + angle_off,
        })
        if homing then
            projectile.homing    = true
            projectile.turn_rate = turn_rate
            projectile.target    = target
            -- Enemy missiles only take a new bearing on their target now and then.
            if weapon_def.homing_refresh then
                projectile.refresh   = self.enemy_fire:homing_refresh(weapon_def.homing_refresh)
                projectile.refresh_t = 0
            end
        end
        -- A round from a gun that has turned on a person is meant for them.
        if type(owner) == "table" then projectile.person = owner.person_target end
        if weapon_def.proj_type == "mine" then
            -- EXTRA (remote_mine): the mine waits for the trigger instead of its fuse.
            projectile.mine   = true
            projectile.remote = Config.remote_mine
            if projectile.remote then projectile.lifetime = math.huge end
        end
        self.projectiles[#self.projectiles + 1] = projectile
    end
end

-- Napalm: along each of the level's angle offsets (relative to aim) and lateral
-- offsets (px), lay a ray of `count` fire patches that ignite outward from the
-- chopper (the wave). Level 1 = one tongue ahead, level 2 = three parallel
-- tongues, level 3 = an 8-way ring.
function CombatSystem:_fire_flame(x, y, _fwd_x, _fwd_y, rad, weapon_def, level, shooter)
    local angles   = level.angles  or { 0 }
    local offsets  = level.offsets or { 0 }
    local count    = level.count   or weapon_def.count   or 8
    local spacing  = level.spacing or weapon_def.spacing or 20
    local wave     = weapon_def.wave_delay or 0.04
    local dmg      = level.damage   or weapon_def.damage or 40
    local radius   = weapon_def.aoe       or 22
    local scale    = weapon_def.fire_scale or 1
    local lifetime = weapon_def.fire_lifetime or 1.0
    for _, a in ipairs(angles) do
        local dir    = rad + a * math.pi / 180
        local cx, cy = StrictMath.cos(dir), StrictMath.sin(dir)
        for _, off in ipairs(offsets) do
            local ox, oy = x - cy * off, y + cx * off
            for i = 1, count do
                local d = i * spacing
                self:add_effect(weapon_def.effect or "fire", ox + cx * d, oy + cy * d,
                    { damage = dmg, radius = radius, scale = scale, lifetime = lifetime, delay = (i - 1) * wave,
                      shooter = shooter })
            end
        end
    end
end

function CombatSystem:tick_swing(owner, weapon_name)
    local key = tostring(owner) .. weapon_name
    if not self._swing[key] then self._swing[key] = 0 end
end

-- Clear everything that lives for the length of one phase. The swing phase and
-- the alternate-side toggle are per-run firing state: left over from a previous
-- phase they would aim the first shots of the next one differently, which a
-- replay of that phase cannot reproduce.
function CombatSystem:reset_phase()
    self.projectiles = {}
    self.effects     = {}
    self._swing      = {}
    self._alt        = {}
    self.air_strike:reset()
end

-- Fire one volley from an entity along its current aim, the way its AI would.
-- Used by the debug panel's FIRE action. Returns true if it fired.
function CombatSystem:fire_entity(e)
    if not e or not e:is_alive() or not e:is_combatant() then return false end
    if e.has_turret and not e.turret_alive then return false end
    local aim = e.aim_angle or e.angle or 0
    if e.fire_routine then
        local spec = self.enemy_fire:routine(e.fire_routine)
        if not spec then return false end
        self.enemy_fire:volley(e, spec, aim)
    elseif e.fire_mode then
        local weapons = self.enemy_fire.data.soldier.weapons
        self:fire(e.x, e.y, aim, weapons[tostring(e.fire_mode)] or weapons["0"], e, 1)
    else
        return false
    end
    return true
end

-- Drive a hangar tank's ride (0x200302). Standing inside, it rides out once a
-- player has it within the ride cone of the vehicle's heading or is closer than
-- the ride's near distance; standing outside, it rides back in once neither
-- holds. A ride always runs to its end. Less than half way out the gun is
-- parked (e.hidden); right inside, a standing hut shields the tank.
function CombatSystem:_update_hangar(e, p, dt)
    local ride = self.world.enemy_rules.movement.ride
    if e.ride_dir == 0 and p then
        local dx, dy = self.world:delta(e.x, e.y, p.x, p.y)   -- from player toward tank
        local d2     = dx * dx + dy * dy
        local radius = self.enemy_fire:active_radius(e)
        if d2 <= radius * radius then
            local diff = ((Mathx.heading_deg(dx, dy) - (p.angle or 0) + 180) % 360) - 180
            local out  = math.abs(diff) < ride.cone or d2 < ride.near * ride.near
            if out and e.hide_pos <= 0 then
                e.ride_dir = 1
            elseif not out and e.hide_pos >= e.hide_extend then
                e.ride_dir = -1
            end
        end
    end
    if e.ride_dir ~= 0 then
        e.hide_pos = e.hide_pos + e.ride_dir * e.hide_speed * dt * Config.speed_scale
        if e.hide_pos <= 0 or e.hide_pos >= e.hide_extend then
            e.hide_pos = math.max(0, math.min(e.hide_extend, e.hide_pos))
            e.ride_dir = 0
        end
        e.x = e.hide_home.x + e.hide_axis.x * e.hide_pos
        e.y = e.hide_home.y + e.hide_axis.y * e.hide_pos
    end
    e.hidden        = e.hide_pos < e.hide_extend / 2
    e.hide_shielded = e.hide_pos < 4 and e.hideout ~= nil and e.hideout:is_alive()
end

-- Route units give way (0x200070): one stops while a player on the ground is
-- within the yield distance on both axes, and with it everyone sharing its
-- route. As in the original the stop only lifts while the nearest player is in
-- the air, so a tank that came this close holds the route up for good. A route
-- one of its units has finished stays stopped either way.
function CombatSystem:_update_routes()
    local reach = self.world.enemy_rules.movement.yield
    for _, e in ipairs(self.world.route_units) do
        if e:is_alive() then
            local p     = self:_nearest_player(e.x, e.y)
            local route = e.route_state
            local stop  = false
            if p then
                local dx, dy = self.world:delta(p.x, p.y, e.x, e.y)
                stop = math.abs(dx) < reach and math.abs(dy) < reach
            end
            if route.halts > 0 then stop = true end
            if p and p:is_airborne() then stop = false end
            if route.finished then stop = true end
            if stop ~= e.halted then
                e.halted    = stop
                route.halts = route.halts + (stop and 1 or -1)
            end
        end
    end
end

-- Nearest live player to a point, or nil if every player is down. Split screen
-- has two; enemies engage whichever is closer.
function CombatSystem:_nearest_player(x, y)
    local best, best_d2
    for _, p in ipairs(self.players) do
        if p and not p.death and (p.armor or 0) > 0 then
            local dx, dy = self.world:delta(p.x, p.y, x, y)
            local d2 = dx * dx + dy * dy
            if not best_d2 or d2 < best_d2 then best, best_d2 = p, d2 end
        end
    end
    return best
end

-- Half-angle (deg) of the forward cone a player's locking weapon acquires
-- within: the original only locks onto a target held in front of the vehicle.
local LOCK_ARC_DEG = 45

-- Lock-on priority of a ground target: armed vehicles/turrets that shoot back are
-- taken first, then buildings, then small fry (soldiers, decorative bits) last.
local function ground_lock_priority(e)
    local k = e.kind_name
    if k == "soldier" or k == "soldier_aggressive" then return 1 end
    if e:is_combatant() then return 3 end
    if k == "structure" or k == "radar" then return 2 end
    return 1
end

-- Nearest live enemy helicopter (air_to_air targets) within range and inside the
-- forward cone of arc_deg. Helicopters live in the heli system, not world.entities.
function CombatSystem:_lock_air(x, y, facing_deg, range, arc_deg)
    if not self.heli_sys then return nil end
    local best, best_d2
    local r2 = range and range * range or nil
    for _, h in ipairs(self.heli_sys.helis) do
        if h.state == "alive" then
            local dx, dy = self.world:delta(h.x, h.y, x, y)
            local d2 = dx * dx + dy * dy
            if not r2 or d2 <= r2 then
                local to_h = Mathx.heading_deg(dx, dy)
                local diff = ((to_h - facing_deg + 180) % 360) - 180
                if math.abs(diff) <= arc_deg and (not best_d2 or d2 < best_d2) then
                    best, best_d2 = h, d2
                end
            end
        end
    end
    return best
end

-- The target a player's locking weapon acquires from (x, y) while facing
-- facing_deg, within range and the forward cone of arc_deg (LOCK_ARC_DEG by
-- default; the tank's ground-to-air locks all around with 180). kind "air"
-- locks enemy helicopters (air_to_air); otherwise ground entities, ranked by
-- ground_lock_priority then distance. Shared by fire() (missile steering) and
-- the HUD sight reticle, so the reticle shows exactly where the missiles go.
function CombatSystem:player_lock_target(x, y, facing_deg, range, kind, arc_deg)
    arc_deg = arc_deg or LOCK_ARC_DEG
    if kind == "air" then return self:_lock_air(x, y, facing_deg, range, arc_deg) end
    local best, best_pri, best_d2
    local r2 = range and range * range or nil
    local near, n = self.world:hittable_near(x, y, range)
    for i = 1, n do
        local e = near[i]
        if e:is_alive() and not e.hide_shielded then
            local dx, dy = self.world:delta(e.x, e.y, x, y)
            local d2 = dx * dx + dy * dy
            if not r2 or d2 <= r2 then
                local to_ent = Mathx.heading_deg(dx, dy)
                local diff   = ((to_ent - facing_deg + 180) % 360) - 180
                if math.abs(diff) <= arc_deg then
                    local pri = ground_lock_priority(e)
                    if not best or pri > best_pri or (pri == best_pri and d2 < best_d2) then
                        best, best_pri, best_d2 = e, pri, d2
                    end
                end
            end
        end
    end
    self.world:release_hittable()
    return best
end

-- Range a player's shots reach, in world pixels, so they cannot cross the map.
-- Shared by fire() and the HUD sight so the reticle's lock range and the
-- missile's lock range agree. A weapon may override it with `range` in
-- data/weapons.json; the default is what the old viewport-derived formula
-- (1.5x the visible screen) produced at the shipped 1280x720 window and the
-- gameplay zoom. It is deliberately no longer read from the window: the
-- simulation may not depend on the view (a wider window used to shoot further,
-- and the two co-op halves disagreed with single player).
local DEFAULT_PLAYER_RANGE = 640

-- Guns this close to a person stepping into the open turn on them (0x1fe432).
local PERSON_ALERT_RADIUS = 200

function CombatSystem:player_range(weapon_def)
    return (weapon_def and weapon_def.range) or DEFAULT_PLAYER_RANGE
end

-- Rotate a homing projectile's velocity toward its (moving) target, capped at
-- its turn rate so a nimble player can shake it. A dead/landed target drops the
-- lock and the missile flies straight on.
function CombatSystem:_steer_homing(projectile, dt)
    local tgt = projectile.target
    if not tgt then return end
    local lost
    if tgt.is_alive then lost = not tgt:is_alive()              -- world entity
    elseif tgt.on_foot then lost = tgt.done == true             -- person in the open
    elseif tgt.state ~= nil then lost = tgt.state ~= "alive"    -- enemy helicopter
    else lost = (tgt.armor or 0) <= 0 or tgt.death ~= nil end   -- player
    if lost then projectile.target = nil; return end

    local desired
    if projectile.refresh then
        projectile.refresh_t = projectile.refresh_t - dt * Config.speed_scale
        if projectile.refresh_t <= 0 or not projectile.bearing then
            local dx, dy = self.world:delta(tgt.x, tgt.y, projectile.x, projectile.y)
            projectile.bearing   = StrictMath.atan2(dy, dx)
            projectile.refresh_t = projectile.refresh
        end
        desired = projectile.bearing
    else
        local dx, dy = self.world:delta(tgt.x, tgt.y, projectile.x, projectile.y)
        desired = StrictMath.atan2(dy, dx)
    end
    local cur      = StrictMath.atan2(projectile.vy, projectile.vx)
    local diff     = ((desired - cur + math.pi) % (2 * math.pi)) - math.pi
    local maxstep  = StrictMath.rad(projectile.turn_rate) * dt * Config.speed_scale
    if diff >  maxstep then diff =  maxstep end
    if diff < -maxstep then diff = -maxstep end
    local new_angle = cur + diff
    local speed_now = math.sqrt(projectile.vx * projectile.vx + projectile.vy * projectile.vy)
    projectile.vx = StrictMath.cos(new_angle) * speed_now
    projectile.vy = StrictMath.sin(new_angle) * speed_now
    projectile.angle_rad = new_angle + math.pi / 2   -- sprite points north at frame 0; align to travel
end

-- A person stepped into the open: a POW leaving a building, an agent leaving
-- the vehicle or a building. As in the original (0x1fe3e0) every gun within
-- PERSON_ALERT_RADIUS turns on them, and stays on them until they are aboard,
-- inside or dead. Difficulty option enemy_hunts_people.
function CombatSystem:person_out(person)
    if not Config.enemy_hunts_people then return end
    for _, e in ipairs(self.world.combatants) do
        if e.fire_routine and e:is_alive() then
            local dx, dy = self.world:delta(person.x, person.y, e.x, e.y)
            if dx * dx + dy * dy < PERSON_ALERT_RADIUS * PERSON_ALERT_RADIUS then e.person_target = person end
        end
    end
end

-- Drive enemy aiming and firing: each combatant within its active radius of the
-- nearest player turns on it and fires by the original's rules (EnemyFire), a
-- gun through its stage's firing routine, a soldier with its own weapon. Mines
-- wait for a player to come close.
function CombatSystem:_update_ai(dt)
    local fire = self.enemy_fire
    self:_update_routes()
    for _, e in ipairs(self.world.combatants) do
        local p = e:is_alive() and not e.silent and self:_nearest_player(e.x, e.y) or nil
        if e.hideable and e:is_alive() then self:_update_hangar(e, p, dt) end
        if p then
            local dx, dy = self.world:delta(p.x, p.y, e.x, e.y)
            local d2     = dx * dx + dy * dy
            local radius = fire:active_radius(e)
            if d2 <= radius * radius then
                if e.hideable and e.hidden then
                    fire:park(e, dt)
                elseif e.fire_routine then
                    -- A tank fires through its turret.
                    local can_fire = (not e.has_turret) or e.turret_alive
                    local person   = e.person_target
                    if person and person.done then person, e.person_target = nil, nil end
                    if person then
                        -- No range limit on a person; that one is the player's (0x201c67).
                        local px, py = self.world:delta(person.x, person.y, e.x, e.y)
                        fire:turret(e, px, py, 0, dt, can_fire)
                    else
                        fire:turret(e, dx, dy, d2, dt, can_fire)
                    end
                elseif e.fire_mode then
                    fire:soldier(e, dx, dy, dt)
                end
                -- Single-sprite turrets (flak) rotate the whole sprite via e.angle;
                -- two-part tanks keep the hull fixed and spin only the turret overlay,
                -- which the renderer draws from aim_angle.
                if not e.has_turret then e.angle = e.aim_angle end
            end
        end
    end
    for _, e in ipairs(self.world.mines) do
        if e:is_alive() and not e.silent then fire:mine(e, self:_nearest_player(e.x, e.y), dt) end
    end
end

function CombatSystem:update(dt)
    for k in pairs(self._swing) do
        self._swing[k] = self._swing[k] + dt * 5.0
    end

    self:_update_ai(dt)

    local alive = {}
    for _, projectile in ipairs(self.projectiles) do
        if projectile.homing then self:_steer_homing(projectile, dt) end
        projectile:update(dt)
        -- Drop a trail puff every trail_interval px travelled.
        if projectile.trail and projectile._trail_dist >= projectile.trail_interval then
            projectile._trail_dist = 0
            self:add_effect(projectile.trail, projectile.x, projectile.y,
                { shadow = projectile.weapon_def.shadow })
        end
        local ended
        if projectile.bomb_phase or projectile.mine then
            -- Bombs and mines do not collide; a bomb detonates when its fall
            -- completes, a mine when its fuse runs out (or on the trigger).
            if projectile.alive then alive[#alive + 1] = projectile else self:_detonate(projectile) end
        elseif projectile.alive then
            if self:_check_hit(projectile) then
                ended = true
                self:_ffr_shrapnel(projectile)
            else alive[#alive + 1] = projectile end
        else
            ended = true
        end
        if ended then self:_end_projectile(projectile) end
    end
    self.projectiles = alive

    self.air_strike:update()
    self:_update_effects(dt)
end

-- FFR (the rockets/"ffr" projectile) throws 1-3 fast METAL8 shards along its
-- travel direction wherever it connects, matching the original game's impact.
function CombatSystem:_ffr_shrapnel(projectile)
    if projectile.weapon_def.proj_sprite ~= "ffr" then return end
    local n = self.world.rng:random(0, 2)
    if n > 0 then
        self.world:spawn_debris(projectile.x, projectile.y, "ffr",
            { dx = projectile.vx, dy = projectile.vy, count = n })
    end
end

-- An enemy round bursts into its explosion clip when it hits the player or fades
-- out (e.g. flak/sgun -> flakani). Player impacts are handled by entity deaths.
function CombatSystem:_end_projectile(projectile)
    if projectile.owner == "player" then return end
    -- Tracers just fade to nothing (handled in draw); they do not burst.
    if projectile.weapon_def.proj_type == "tracer" then return end
    local explosion_clip = projectile.weapon_def.explosion
    if explosion_clip and explosion_clip ~= "explosion_none" then
        self:add_effect(explosion_clip, projectile.x, projectile.y, {})
    end
end

function CombatSystem:_update_effects(dt)
    local live = {}
    for _, effect in ipairs(self.effects) do
        effect.age = effect.age + dt
        if effect.age >= effect.delay then            -- ignited
            effect.anim:update(dt)
            if effect.damage and not effect.hit then
                effect.hit = true
                local radius = effect.radius or 0
                local r2     = radius * radius
                local near, n = self.world:hittable_near(effect.x, effect.y, radius)
                for i = 1, n do
                    local e = near[i]
                    if e:is_alive() and not e.hide_shielded then
                        local dx, dy = self.world:delta(e.x, e.y, effect.x, effect.y)
                        if dx * dx + dy * dy < r2 then
                            e:on_hit()
                            e:take_damage(effect.damage, dx, dy)
                        end
                    end
                end
                self.world:release_hittable()
                if effect.shooter then
                    self:_hurt_teammates(effect.shooter, effect.x, effect.y, effect.radius or 0, effect.damage)
                end
            end
        end
        local life    = effect.age - effect.delay
        local expired = (effect.lifetime and life >= effect.lifetime) or (life >= 0 and effect.anim:is_done())
        if not expired then live[#live + 1] = effect end
    end
    self.effects = live
end

-- Points for a destroyed entity: its class hit_points, the value the original
-- credits the moment anything dies (a tank is worth 200 because it has 200 HP).
-- A folded turret carries its own class value.
function CombatSystem:_kill_points(e, what)
    if what == "turret" then return e.turret_points or 0 end
    local cls = self.world.stage.classes[e.class_idx + 1]
    return (cls and cls.hit_points) or 0
end

-- Bank a kill on the player who landed the killing hit: points (with the
-- bonus-life ladder), the DESTRUCTION STATS column (co-op keeps a column per
-- player), and the kill-streak clock. what is "turret" or "hull". The player's
-- own base buildings (friendly fire) earn nothing.
function CombatSystem:_credit_kill(shooter, e, what)
    if not (shooter and shooter.stat_kills) or e.base_building then return end
    Score.award(shooter, self:_kill_points(e, what))
    local cat
    if what == "turret" then
        cat = Stats.class_category(e.turret_class)
    else
        cat = Stats.class_category(self.world.stage.classes[e.class_idx + 1])
    end
    if cat then shooter.stat_kills[cat] = (shooter.stat_kills[cat] or 0) + 1 end
    if shooter.register_kill then shooter:register_kill() end
end

-- World radius around the tank hull that flattens infantry driven over.
local CRUSH_RADIUS = 12

-- Flatten enemy infantry a moving tank drives over, the original's run-over kill.
-- Only foot units (soldiers) are crushable; buildings and vehicles are not. The
-- kill is credited to the driver like a landed shot.
function CombatSystem:crush_units(p)
    if not (p and p.vehicle == "tank") then return end
    if math.abs(p.speed or 0) < 5 then return end
    local near, n = self.world:hittable_near(p.x, p.y, CRUSH_RADIUS + self.world.max_hit_radius)
    for i = 1, n do
        local e = near[i]
        if e:is_alive() and e.type_data.sprite == "soldier" then
            local dx, dy = self.world:delta(e.x, e.y, p.x, p.y)
            local rr     = CRUSH_RADIUS + (e.type_data.hit_radius or 0)
            if dx * dx + dy * dy < rr * rr then
                -- lethal; nudges the corpse away from the tank
                local killed = e:take_damage(e.hp, dx, dy)
                self.world:sound("impact.crush", e.x, e.y)
                if killed then self:_credit_kill(p, e, killed) end
            end
        end
    end
    self.world:release_hittable()
end

-- The impact effect a weapon spawns on the entity it hits. A list picks at
-- random per hit (FFR alternates smoke/smoke2); a string is used as-is; nil lets
-- the entity fall back to its default.
function CombatSystem:_hit_clip(weapon_def)
    local h = weapon_def.hit_effect
    if type(h) == "table" then return h[self.world.rng:random(#h)] end
    return h
end

function CombatSystem:_check_hit(projectile)
    if projectile.owner == "player" then
        -- Guided weapons only strike their own domain: air_to_air (target_kind
        -- "air") ignores ground targets, air_to_ground ("ground") ignores
        -- helicopters. Unguided weapons (no target_kind) hit anything.
        local tk = projectile.weapon_def.target_kind
        if tk ~= "air" then
            -- The first entity in list order the round touches.
            local e
            local near, n = self.world:hittable_near(projectile.x, projectile.y,
                projectile.radius + self.world.max_hit_radius)
            for i = 1, n do
                local cand = near[i]
                if cand:is_alive() and not cand.hide_shielded then
                    local dx, dy = self.world:delta(cand.x, cand.y, projectile.x, projectile.y)
                    local reach  = projectile.radius + cand.type_data.hit_radius
                    if dx * dx + dy * dy < reach * reach
                        and not (projectile.pierced and projectile.pierced[cand]) then
                        e = cand
                        break
                    end
                end
            end
            self.world:release_hittable()
            if e then
                e:on_hit(self:_hit_clip(projectile.weapon_def))
                local killed = e:take_damage(projectile.damage, projectile.vx, projectile.vy)
                -- A round that carries no burst of its own still cracks off
                -- the target it did not kill; a kill has its own explosion.
                if e:is_alive() and (projectile.weapon_def.explosion or "explosion_none") == "explosion_none"
                    and projectile.weapon_def.ricochet ~= false then
                    self.world:sound("impact.ricochet", projectile.x, projectile.y)
                end
                if projectile.aoe > 0 then self:_apply_aoe(projectile) end
                if killed then self:_credit_kill(projectile.shooter, e, killed) end
                self.world:projectile_impact(projectile.x, projectile.y, projectile.weapon)
                -- A piercing round (power shell) flies on through what it kills;
                -- a folded turret's hull is still ahead of it.
                if killed and projectile.weapon_def.pierce then
                    if killed == "hull" then
                        projectile.pierced = projectile.pierced or {}
                        projectile.pierced[e] = true
                    end
                    return false
                end
                return true
            end
        end
        -- Airborne enemy helicopters (owned by the heli system, not world.entities).
        if tk ~= "ground" and self.heli_sys then
            for _, h in ipairs(self.heli_sys.helis) do
                if h.state == "alive" then
                    local dx, dy = self.world:delta(h.x, h.y, projectile.x, projectile.y)
                    local hit_range = (h.hit_radius or 13) + projectile.radius
                    if dx * dx + dy * dy < hit_range * hit_range then
                        self.heli_sys:hit(h, projectile.damage, projectile.shooter)
                        if projectile.aoe > 0 then self:_apply_aoe(projectile) end
                        self.world:projectile_impact(projectile.x, projectile.y, projectile.weapon)
                        return true
                    end
                end
            end
        end
        -- The player's own fire can kill a walking POW / saboteur when that option is on.
        if self.world.rescue and self.world.rescue:projectile_hit(projectile.x, projectile.y, projectile.radius, true, projectile.vx, projectile.vy) then
            return true
        end
        if self.world.saboteur and self.world.saboteur:projectile_hit(projectile.x, projectile.y, projectile.radius, true, projectile.vx, projectile.vy) then
            return true
        end
        if self:_hurt_teammates(projectile.shooter, projectile.x, projectile.y, projectile.radius,
                projectile.damage, "body") then
            return true
        end
    else
        for _, p in ipairs(self.players) do
            if p and p.armor > 0 and not p.death then
                local dx, dy = self.world:delta(p.x, p.y, projectile.x, projectile.y)
                local hit_range = (p.collision_radius or 12) + projectile.radius
                if dx * dx + dy * dy < hit_range * hit_range then
                    if not p.unlimited then
                        p.armor        = math.max(0, p.armor - projectile.damage * Config.enemy_damage)
                        p.damage_cause = projectile.weapon
                        self.world:count("hits")
                    end
                    self:_player_hit_fx(p)
                    return true
                end
            end
        end
        -- An enemy round hits what it was fired at and nothing else (0x1f86e0):
        -- it kills a person only when its gun had turned on them (person_out).
        local person = projectile.person
        if person and not person.done then
            if self.world.rescue and self.world.rescue:projectile_hit(projectile.x, projectile.y, projectile.radius, false, projectile.vx, projectile.vy, person) then
                return true
            end
            if self.world.saboteur and self.world.saboteur:projectile_hit(projectile.x, projectile.y, projectile.radius, false, projectile.vx, projectile.vy, person) then
                return true
            end
        end
    end
    return false
end

-- Friendly fire (co-op): shooter's weapon hurts every other player it reaches
-- at (x, y). shape "body" tests reach against the vehicle's own radius (a round
-- striking it), "box" reach on both axes (the square blast of a bomb or mine),
-- otherwise the vehicle's centre inside reach (splash, ground fire, a strike's
-- impact). Returns true if somebody was hit.
function CombatSystem:_hurt_teammates(shooter, x, y, reach, damage, shape)
    if not self.friendly_fire then return false end
    local hit = false
    for _, p in ipairs(self.players) do
        if p ~= shooter and p.armor > 0 and not p.death then
            local dx, dy = self.world:delta(p.x, p.y, x, y)
            local inside
            if shape == "box" then
                inside = math.abs(dx) < reach and math.abs(dy) < reach
            else
                local r = reach + (shape == "body" and (p.collision_radius or 12) or 0)
                inside  = dx * dx + dy * dy < r * r
            end
            if inside then
                if not p.unlimited then
                    p.armor        = math.max(0, p.armor - damage)
                    p.damage_cause = "friendly_fire"
                    self.world:count("hits")
                end
                self:_player_hit_fx(p)
                hit = true
            end
        end
    end
    return hit
end

-- A random scorch (fire / smoke) burst on the player's vehicle when it is hit.
-- Attached to the player so it draws on top of the vehicle, not under it.
function CombatSystem:_player_hit_fx(p)
    self.world:sound("impact.player", p.x, p.y)
    self.world:player_hit(p.x, p.y, p)
    local clip = PLAYER_HIT_FX[self.world.rng:random(#PLAYER_HIT_FX)]
    if p.add_hit_fx then
        p:add_hit_fx(clip, clip == "fire" and 0.6 or nil)
    else
        self:add_effect(clip, p.x, p.y, clip == "fire" and { lifetime = 0.6 } or {})
    end
end

-- The player's live mine (remote_mine), or nil.
function CombatSystem:player_mine(p)
    for _, projectile in ipairs(self.projectiles) do
        if projectile.mine and projectile.alive and projectile.shooter == p then return projectile end
    end
end

-- EXTRA (remote_mine): set off p's mines where they lie.
function CombatSystem:detonate_mines(p)
    local live = {}
    for _, projectile in ipairs(self.projectiles) do
        if projectile.mine and projectile.shooter == p then
            self:_detonate(projectile)
        else
            live[#live + 1] = projectile
        end
    end
    self.projectiles = live
end

-- A landed bomb or a mine: a big explosion, a scatter of iron/metal shrapnel,
-- and full damage to every ground entity within aoe px on both axes (the
-- original's square blast, 0x1f88b0). A remote mine also hits the players
-- inside it (EXTRA remote_mine); under friendly fire any player bomb or mine
-- hits the other players inside it.
function CombatSystem:_detonate(projectile)
    self:add_effect(projectile.weapon_def.explosion or "explosion_large", projectile.x, projectile.y,
        { scale = 1.5, sound = "explosion.bomb" })
    self.world:spawn_debris(projectile.x, projectile.y, "blast")
    local r = projectile.aoe > 0 and projectile.aoe or 120
    local near, n = self.world:hittable_near(projectile.x, projectile.y, r)
    for i = 1, n do
        local e = near[i]
        if e:is_alive() and not e.hide_shielded then
            local dx, dy = self.world:delta(e.x, e.y, projectile.x, projectile.y)
            if math.abs(dx) < r and math.abs(dy) < r then
                e:on_hit()
                local killed = e:take_damage(projectile.damage, dx, dy)
                if killed then self:_credit_kill(projectile.shooter, e, killed) end
            end
        end
    end
    self.world:release_hittable()
    local self_damage = projectile.weapon_def.self_damage or projectile.damage
    if not projectile.remote then
        if projectile.owner == "player" then
            self:_hurt_teammates(projectile.shooter, projectile.x, projectile.y, r, self_damage, "box")
        end
        return
    end
    for _, p in ipairs(self.players) do
        if p.armor > 0 and not p.death then
            local dx, dy = self.world:delta(p.x, p.y, projectile.x, projectile.y)
            if math.abs(dx) < r and math.abs(dy) < r then
                if not p.unlimited then
                    p.armor        = math.max(0, p.armor - self_damage)
                    p.damage_cause = "mine"
                    self.world:count("hits")
                end
                self:_player_hit_fx(p)
            end
        end
    end
end

-- Splash damage around a hit. Only hittable entities take it, like a direct hit:
-- markers (the POWHERE flag), decals, trees and scenery have nothing to destroy.
-- Under friendly fire the other players in it take it too.
function CombatSystem:_apply_aoe(projectile)
    local r2 = projectile.aoe * projectile.aoe
    local near, n = self.world:hittable_near(projectile.x, projectile.y, projectile.aoe)
    for i = 1, n do
        local e = near[i]
        if e:is_alive() and not e.hide_shielded then
            local dx, dy = self.world:delta(e.x, e.y, projectile.x, projectile.y)
            if dx * dx + dy * dy < r2 then
                local killed = e:take_damage(projectile.damage * 0.5)
                if killed then self:_credit_kill(projectile.shooter, e, killed) end
            end
        end
    end
    self.world:release_hittable()
    self:_hurt_teammates(projectile.shooter, projectile.x, projectile.y, projectile.aoe, projectile.damage * 0.5)
end

-- Share of the full flying height a weapon's `shadow` flag casts from: true is
-- the whole of it, a number that share (rounds fired along the ground).
local function shadow_height(flag)
    if not flag then return nil end
    return flag == true and 1 or flag
end

-- Ground shadows of airborne shots: the sprite and trail puffs of every weapon
-- flagged `shadow`, cast from the flag's height in the fixed world bottom-right
-- like the heli shadows. A falling bomb closes in on its shadow as it drops.
-- Presentation extra, drawn by the gameplay scenes inside the soft-shadow pass
-- (engine/game/postfx.lua).
function CombatSystem:draw_shadows()
    if #self.projectiles == 0 and #self.effects == 0 then return end
    if not self.world:shadows_enabled() then return end
    local g  = love.graphics
    local dx = Shadow.DIR_X * Shadow.OFFSET
    local dy = Shadow.DIR_Y * Shadow.OFFSET
    g.push()
    self.camera:apply()
    for _, t in ipairs(self.camera:tiles()) do
        g.push()
        g.translate(t.ox, t.oy)
        for _, effect in ipairs(self.effects) do
            local height = shadow_height(effect.shadow)
            local img    = height and effect.age >= effect.delay and effect.anim:current_image() or nil
            if img then
                local iw, ih = img:getDimensions()
                Shadow.draw(img, effect.x + dx * height, effect.y + dy * height, effect.rot,
                    effect.scale, effect.scale, iw / 2, ih / 2, Shadow.SMOKE_ALPHA)
            end
        end
        for _, projectile in ipairs(self.projectiles) do
            local weapon_def = projectile.weapon_def
            local height     = shadow_height(weapon_def.shadow)
            local img = height and weapon_def.proj_type ~= "bullet" and projectile:get_image() or nil
            if img then
                local extra  = (weapon_def.proj_sprite_rot or 0) * math.pi / 180
                local ax, ay = projectile:get_anchor()
                local scale  = projectile.scale or 1
                if projectile.bomb_phase then
                    height = height * math.max(0, 1 - projectile.bomb_t / (weapon_def.fall_time or 0.6))
                end
                Shadow.draw(img, projectile.x + dx * height, projectile.y + dy * height,
                    projectile.angle_rad + extra, scale, scale, ax, ay, Shadow.ALPHA)
            end
        end
        g.pop()
    end
    g.setColor(1, 1, 1)
    g.pop()
end

-- EXTRA (aim_laser): a short flickering line fading out ahead of the pod p's
-- next alternate-side round leaves (the weapon's aim_laser block, colored by
-- Config.aim_laser_color). Presentation only, drawn by the gameplay scenes over
-- the night pass.
function CombatSystem:draw_aim_laser(p)
    if not Config.aim_laser or p.death then return end
    local weapon_def = self.weapons[p.weapon_name]
    local laser      = weapon_def and weapon_def.alternate_side and weapon_def.aim_laser
    if not laser or not p:has_ammo(p.weapon_name) then return end
    local level  = weapon_def.levels and weapon_def.levels[p.weapon_level] or weapon_def
    local side   = (level.side_offset or 0) * self:next_side("player", p.weapon_name)
    local rad    = (p:fire_angle() - 90) * math.pi / 180
    local fwd_x  = math.cos(rad)
    local fwd_y  = math.sin(rad)
    local start  = laser.start  or 0
    local length = laser.length or 40
    local x0     = p.x - fwd_y * side + fwd_x * start
    local y0     = p.y + fwd_x * side + fwd_y * start
    local color  = laser.colors and laser.colors[Config.aim_laser_color] or { 1, 0, 0 }
    -- Flicker: the whole beam dims by a random amount each frame, each step a
    -- little more, so it shimmers rather than blinks.
    local flicker = laser.flicker or 0
    local alpha   = (Config.aim_laser_alpha or 0.3) * (1 - flicker * math.random())
    local g = love.graphics
    g.push()
    self.camera:apply()
    g.setLineWidth(1)
    for _, t in ipairs(self.camera:tiles()) do
        g.push()
        g.translate(t.ox, t.oy)
        for i = 0, AIM_LASER_SEGMENTS - 1 do
            local near = length * i / AIM_LASER_SEGMENTS
            local far  = length * (i + 1) / AIM_LASER_SEGMENTS
            local shimmer = 1 - flicker * 0.5 * math.random()
            g.setColor(color[1], color[2], color[3], alpha * shimmer * (1 - i / AIM_LASER_SEGMENTS))
            g.line(x0 + fwd_x * near, y0 + fwd_y * near, x0 + fwd_x * far, y0 + fwd_y * far)
        end
        g.pop()
    end
    g.setColor(1, 1, 1)
    g.pop()
end

function CombatSystem:draw()
    if #self.projectiles == 0 and #self.effects == 0 then return end
    local g       = love.graphics
    local mission = self.world and self.world.stage_name and self.world.env.art
    g.push()
    self.camera:apply()

    -- Projectiles fly in unbounded coordinates; tiling the pass keeps shots near a
    -- player at the wrapped map edge drawn next to that player.
    for _, t in ipairs(self.camera:tiles()) do
        g.push()
        g.translate(t.ox, t.oy)

        -- Transient effects (trails, napalm fire) draw under the projectiles.
        for _, effect in ipairs(self.effects) do
            local img = effect.age >= effect.delay and effect.anim:current_image() or nil
            if img then
                local iw, ih = img:getDimensions()
                g.setColor(1, 1, 1)
                g.draw(img, effect.x, effect.y, effect.rot, effect.scale, effect.scale, iw / 2, ih / 2)
            end
        end

        for _, projectile in ipairs(self.projectiles) do
            local weapon_def = projectile.weapon_def
            if weapon_def.proj_type == "bullet" then
                -- A per-mission color keeps the bullet readable on that mission's terrain.
                local by_mission = weapon_def.proj_color_missions
                local c  = (by_mission and by_mission[mission]) or weapon_def.proj_color or {1, 1, 1}
                local sz = weapon_def.proj_size  or 2
                g.setColor(c[1], c[2], c[3], 1)
                g.rectangle("fill", projectile.x - sz / 2, projectile.y - sz / 2, sz, sz)
            else
                local img = projectile:get_image()
                if img then
                    local extra    = (weapon_def.proj_sprite_rot or 0) * math.pi / 180
                    local ax, ay   = projectile:get_anchor()
                    -- Tracers fade out over their last moments instead of bursting.
                    local alpha = weapon_def.proj_type == "tracer" and math.min(1, projectile.lifetime / 0.4) or 1
                    local scale = projectile.scale or 1
                    g.setColor(1, 1, 1, alpha)
                    g.draw(img, projectile.x, projectile.y, projectile.angle_rad + extra, scale, scale, ax, ay)
                end
                -- EXTRA (remote_mine): an armed mine blinks red.
                if projectile.remote and math.floor(self.world.time * MINE_BLINK_HZ * 2) % 2 == 0 then
                    g.setColor(1, 0.15, 0.1, 1)
                    g.rectangle("fill", projectile.x - 1, projectile.y - 1, 2, 2)
                end
            end
        end

        g.pop()
    end

    g.setColor(1, 1, 1)
    g.pop()
end

return CombatSystem
