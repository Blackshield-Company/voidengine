package voidengine

// 2D projectiles, twin-stick aiming and enemy waves (shmups, twin-sticks,
// top-down shooters, bullet-hell patterns, tower defence):
//
//   Projectile2D_Pool  bullets with radius, damage, team, life and pierce;
//                      projectile2d_step moves them in sub-steps no longer
//                      than their radius (no tunnelling through thin walls)
//                      and removes those that hit a Solid tile or expire;
//                      projectile2d_collide tests them against circles of
//                      other teams and reports hits (each bullet hits a target
//                      once; pierce > 0 passes through that many).
//   aim2d              the aim direction from a right stick (with deadzone)
//                      or the mouse, keeping the last aim when neither moves.
//   aim2d_lead         where to shoot at a moving target (intercept).
//   Wave_Spawner       waves of N spawns at an interval, the next wave when
//                      the field is clear (or after a timeout).
// Deterministic: no hidden randomness; callers pass their own Rng.

import "core:math"

Projectile2D :: struct {
    pos, vel: [2]f32,
    radius:   f32,
    damage:   f32,
    life:     f32, // seconds left
    team:     u8,
    pierce:   u8,  // extra targets it may pass through
    hit_mask: u64, // targets (index < 64) already hit
    kind:     u8,  // game-defined (looks, effects)
}

Projectile2D_Pool :: struct {
    items:     [dynamic]Projectile2D,
    fired:     int,
    wall_hits: int,
}

Projectile2D_Hit :: struct {
    target:   int,
    damage:   f32,
    pos, vel: [2]f32, // the bullet at the hit (for sparks and knockback)
    kind:     u8,
}

// A wall impact this step (projectile2d_step returns them for effects).
Projectile2D_Impact :: struct { pos, vel: [2]f32, kind: u8 }

Circle2 :: struct {
    pos:    [2]f32,
    radius: f32,
    team:   u8,
}

projectile2d_destroy :: proc(p: ^Projectile2D_Pool) { delete(p.items); p^ = {} }

projectile2d_fire :: proc(p: ^Projectile2D_Pool, pos, dir: [2]f32, speed: f32, radius: f32 = 2, damage: f32 = 1, life: f32 = 1.5, team: u8 = 0, pierce: u8 = 0, kind: u8 = 0) {
    l := math.sqrt(dir.x * dir.x + dir.y * dir.y)
    d := l > 1e-5 ? dir / l : [2]f32{1, 0}
    append(&p.items, Projectile2D{pos = pos, vel = d * speed, radius = radius, damage = damage, life = life, team = team, pierce = pierce, kind = kind})
    p.fired += 1
}

// Spread of `count` bullets over `arc` radians centred on `dir` (shotguns, fans).
projectile2d_fire_spread :: proc(p: ^Projectile2D_Pool, pos, dir: [2]f32, count: int, arc, speed: f32, radius: f32 = 2, damage: f32 = 1, life: f32 = 1.5, team: u8 = 0, kind: u8 = 0) {
    base := math.atan2(dir.y, dir.x)
    for i in 0 ..< count {
        a := base
        if count > 1 { a = base - arc / 2 + arc * f32(i) / f32(count - 1) }
        projectile2d_fire(p, pos, {math.cos(a), math.sin(a)}, speed, radius, damage, life, team, 0, kind)
    }
}

@(private="file")
point_solid :: proc "contextless" (g: ^Collision_Grid, p: [2]f32) -> bool {
    tx := i32(math.floor(p.x / g.tile_size))
    ty := i32(math.floor(p.y / g.tile_size))
    return collision_grid_get(g, tx, ty) == .Solid
}

// Move every bullet; remove those that expire or hit a Solid tile (the
// bullet's centre entering it, tested at sub-steps of at most its radius).
// `grid` may be nil (open field). Returns the wall impacts of this step.
projectile2d_step :: proc(p: ^Projectile2D_Pool, grid: ^Collision_Grid, dt: f32, allocator := context.temp_allocator) -> []Projectile2D_Impact {
    impacts := make([dynamic]Projectile2D_Impact, allocator)
    i := 0
    for i < len(p.items) {
        b := &p.items[i]
        b.life -= dt
        dead := b.life <= 0
        if !dead {
            move := b.vel * dt
            dist := math.sqrt(move.x * move.x + move.y * move.y)
            n := max(1, int(math.ceil(dist / max(b.radius, 0.5))))
            for _ in 0 ..< n {
                next := b.pos + move / f32(n)
                if grid != nil && point_solid(grid, next) {
                    append(&impacts, Projectile2D_Impact{pos = b.pos, vel = b.vel, kind = b.kind})
                    p.wall_hits += 1
                    dead = true
                    break
                }
                b.pos = next
            }
        }
        if dead { unordered_remove(&p.items, i); continue }
        i += 1
    }
    return impacts[:]
}

// Bullets against target circles of other teams (index < 64 for the
// once-per-target mask). A bullet with no pierce left is removed on its hit.
projectile2d_collide :: proc(p: ^Projectile2D_Pool, targets: []Circle2, allocator := context.temp_allocator) -> []Projectile2D_Hit {
    hits := make([dynamic]Projectile2D_Hit, allocator)
    i := 0
    outer: for i < len(p.items) {
        b := &p.items[i]
        for t, ti in targets {
            if t.team == b.team || t.radius <= 0 { continue }
            if ti < 64 && b.hit_mask & (u64(1) << uint(ti)) != 0 { continue }
            d := t.pos - b.pos
            r := t.radius + b.radius
            if d.x * d.x + d.y * d.y > r * r { continue }
            append(&hits, Projectile2D_Hit{target = ti, damage = b.damage, pos = b.pos, vel = b.vel, kind = b.kind})
            if ti < 64 { b.hit_mask |= u64(1) << uint(ti) }
            if b.pierce == 0 {
                unordered_remove(&p.items, i)
                continue outer
            }
            b.pierce -= 1
        }
        i += 1
    }
    return hits[:]
}

// Aim direction (unit): the right stick when pushed past the deadzone, else
// toward the mouse (world position) when it moved, else the last aim.
aim2d :: proc "contextless" (stick: [2]f32, mouse_world: [2]f32, mouse_moved: bool, origin: [2]f32, last: [2]f32, deadzone: f32 = 0.3) -> [2]f32 {
    l := math.sqrt(stick.x * stick.x + stick.y * stick.y)
    if l > deadzone { return stick / l }
    if mouse_moved {
        d := mouse_world - origin
        dl := math.sqrt(d.x * d.x + d.y * d.y)
        if dl > 1 { return d / dl }
    }
    return last
}

// Direction to fire a bullet of `speed` from `from` to meet a target at
// `pos` moving at `vel` (first intercept); the direct line when none exists.
aim2d_lead :: proc "contextless" (from, pos, vel: [2]f32, speed: f32) -> [2]f32 {
    d := pos - from
    a := vel.x * vel.x + vel.y * vel.y - speed * speed
    b := 2 * (d.x * vel.x + d.y * vel.y)
    c := d.x * d.x + d.y * d.y
    t := f32(-1)
    if abs(a) < 1e-6 {
        if abs(b) > 1e-6 { t = -c / b }
    } else {
        disc := b * b - 4 * a * c
        if disc >= 0 {
            s := math.sqrt(disc)
            t1, t2 := (-b - s) / (2 * a), (-b + s) / (2 * a)
            t = min(t1, t2)
            if t < 0 { t = max(t1, t2) }
        }
    }
    aimp := t > 0 ? pos + vel * t : pos
    v := aimp - from
    l := math.sqrt(v.x * v.x + v.y * v.y)
    return l > 1e-5 ? v / l : {1, 0}
}

// ---------------------------------------------------------------------------
// Waves
// ---------------------------------------------------------------------------

Wave_Def :: struct {
    count:    int, // spawns in this wave
    interval: f32, // seconds between spawns
    kind:     u8,  // game-defined (what to spawn; a game may mix by index)
    timeout:  f32, // start the next wave after this long even if enemies remain (0 = wait for clear)
}

Wave_Spawner :: struct {
    waves:   []Wave_Def,
    wave:    int, // index of the current wave (len(waves) = all done)
    spawned: int, // in the current wave
    t:       f32, // since the last spawn
    age:     f32, // since the wave started
    rest:    f32, // pause between waves
    resting: f32,
}

wave_spawner_make :: proc "contextless" (waves: []Wave_Def, rest: f32 = 1.5) -> Wave_Spawner {
    return {waves = waves, rest = rest, resting = rest}
}

wave_spawner_done :: proc "contextless" (w: ^Wave_Spawner) -> bool { return w.wave >= len(w.waves) }

// Advance; returns how many to spawn now and of which kind. `alive` is how
// many enemies are on the field (the next wave waits for 0 or the timeout).
wave_spawner_step :: proc "contextless" (w: ^Wave_Spawner, dt: f32, alive: int) -> (spawn: int, kind: u8, wave_started: bool) {
    if wave_spawner_done(w) { return }
    if w.resting > 0 {
        w.resting -= dt
        if w.resting > 0 { return }
        w.spawned, w.t, w.age = 0, w.waves[w.wave].interval, 0 // first spawn right away
        wave_started = true
    }
    def := w.waves[w.wave]
    w.age += dt
    w.t += dt
    for w.spawned < def.count && w.t >= def.interval {
        w.t -= def.interval
        w.spawned += 1
        spawn += 1
    }
    kind = def.kind
    if spawn == 0 && w.spawned >= def.count && (alive == 0 || (def.timeout > 0 && w.age >= def.timeout)) {
        w.wave += 1
        w.resting = w.rest
        if w.resting <= 0 { w.resting = 1e-6 }
    }
    return
}
