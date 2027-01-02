package voidengine

// ============================================================================
// projectile3d — ballistic projectiles (arrows, grenades, cannon balls,
// thrown rocks) for G4 / FPS / ARPG: exact constant-gravity integration per
// step (no Euler drift when drag is 0), optional linear drag, a swept test
// against the collision world (a sphere sweep when radius > 0, a ray when 0)
// and against target spheres (nearest wins, a target behind a wall is safe),
// bounces with restitution and friction, and a launch-angle solver (low and
// high arcs) for AI aiming.
// ============================================================================

import "core:math"
import "core:math/linalg"

R3D_Projectile :: struct {
    pos, vel:    [3]f32,
    radius:      f32,
    gravity:     f32, // m/s^2 down (9.8)
    drag:        f32, // 1/s linear drag (0 = none)
    bounces:     int, // bounces left; a hit with none left stops it
    restitution: f32, // normal speed kept on a bounce
    friction:    f32, // tangential speed lost on a bounce (0..1)
    life:        f32, // seconds left
    alive:       bool,
    mask:        u32,
}

R3D_Projectile_Hit :: struct {
    hit:     bool,
    target:  int, // index into targets; -1 = world
    point:   [3]f32,
    normal:  [3]f32,
    bounced: bool,
}

r3d_projectile_make :: proc(pos, vel: [3]f32, radius: f32 = 0, gravity: f32 = 9.8, mask: u32 = 0xffffffff, life: f32 = 10) -> R3D_Projectile {
    return {pos = pos, vel = vel, radius = radius, gravity = gravity, life = life, alive = true, mask = mask,
            restitution = 0.4, friction = 0.2}
}

// Advances one step; returns the first contact this step (world or target).
r3d_projectile_step :: proc(p: ^R3D_Projectile, w: ^R3D_Collision_World, dt: f32, targets: []R3D_Hit_Target = nil) -> (res: R3D_Projectile_Hit) {
    if !p.alive { return }
    p.life -= dt
    if p.life <= 0 { p.alive = false; return }
    g := [3]f32{0, -p.gravity, 0}
    next_vel := p.vel + g * dt
    motion := p.vel * dt + 0.5 * g * dt * dt
    if p.drag > 0 {
        k := math.exp(-p.drag * dt)
        next_vel = (p.vel - g / p.drag) * k + g / p.drag // exact for linear drag
        motion = g / p.drag * dt + (p.vel - g / p.drag) * (1 - k) / p.drag
    }
    mlen := linalg.length(motion)
    if mlen < 1e-9 { p.vel = next_vel; return }
    dir := motion / mlen
    // world
    t_world: f32 = 2
    n_world: [3]f32
    if w != nil {
        if p.radius > 0 {
            sw := r3d_sweep_sphere(w, p.pos, p.radius, motion, p.mask)
            if sw.hit { t_world = sw.t; n_world = sw.normal }
        } else {
            t, n, hit := r3d_raycast(w, p.pos, dir, mlen, p.mask)
            if hit { t_world = t / mlen; n_world = n }
        }
    }
    // targets (inflated by the projectile radius)
    t_tg: f32 = 2
    which := -1
    for tg, i in targets {
        t, hit := ray3d_sphere({origin = p.pos, dir = dir}, tg.center, tg.radius + p.radius)
        if hit && t >= 0 && t / mlen < t_tg && t <= mlen { t_tg = t / mlen; which = i }
    }
    if which >= 0 && t_tg <= t_world {
        p.pos += motion * t_tg
        p.alive = false
        n := linalg.normalize(p.pos - targets[which].center)
        return {hit = true, target = which, point = p.pos - n * p.radius, normal = n}
    }
    if t_world <= 1 {
        p.pos += motion * t_world
        v := p.vel + g * dt * t_world
        res = {hit = true, target = -1, point = p.pos - n_world * p.radius, normal = n_world}
        if p.bounces > 0 {
            p.bounces -= 1
            vn := linalg.dot(v, n_world) * n_world
            vt := v - vn
            p.vel = vt * (1 - p.friction) - vn * p.restitution
            p.pos += n_world * 1e-3
            res.bounced = true
        } else {
            p.vel = {}
            p.alive = false
        }
        return
    }
    p.pos += motion
    p.vel = next_vel
    return
}

// Launch directions that reach `target` from `origin` at `speed` under
// `gravity` (no drag): the low (flat) and high (lob) arcs. ok = false when
// the target is out of range.
r3d_ballistic_aim :: proc "contextless" (origin, target: [3]f32, speed, gravity: f32) -> (low, high: [3]f32, ok: bool) {
    d := target - origin
    flat := [2]f32{d.x, d.z}
    x := linalg.length(flat)
    y := d.y
    v2 := speed * speed
    if gravity <= 0 || x < 1e-6 {
        dir := linalg.normalize0(d)
        return dir, dir, x >= 1e-6 || abs(y) > 0
    }
    disc := v2 * v2 - gravity * (gravity * x * x + 2 * y * v2)
    if disc < 0 { return {}, {}, false }
    r := math.sqrt(disc)
    h := flat / x
    a_low := math.atan2(v2 - r, gravity * x)
    a_high := math.atan2(v2 + r, gravity * x)
    low = {h.x * math.cos(a_low), math.sin(a_low), h.y * math.cos(a_low)}
    high = {h.x * math.cos(a_high), math.sin(a_high), h.y * math.cos(a_high)}
    return low, high, true
}
