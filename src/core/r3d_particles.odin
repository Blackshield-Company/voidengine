package voidengine

// 3D particles for any genre: fire, smoke, sparks, dust, rain, snow, magic,
// muzzle flashes. An emitter is data (R3D_Emitter_Def) plus a position; it
// simulates on the CPU with its own seeded Rng, so the same steps give the
// same particles (replays, tests, headless runs). gl3d_particles_submit draws
// it (gl3d_particles.odin): camera-facing soft quads, round or stretched along
// their velocity, alpha or additive, faded where they meet geometry.
//
//   fire := ve.r3d_emitter_make(ve.r3d_particles_fire(), {0, 0.2, 0}, seed = 1)
//   ve.r3d_emitter_step(&fire, dt)            // each frame (or fixed step)
//   ve.gl3d_particles_submit(r, &fire)        // between begin and end frame

import "core:math"
import "core:math/linalg"

R3D_Particle_Blend :: enum u8 {
    Alpha,    // smoke, dust, rain, snow: covers what is behind
    Additive, // fire, sparks, magic, flashes: adds light
}

R3D_Emitter_Def :: struct {
    rate:        f32,     // particles per second (0: bursts only)
    max:         int,     // live particles at most (0 -> 256)
    life:        [2]f32,  // seconds, random in range
    speed:       [2]f32,  // m/s along the emission cone
    direction:   [3]f32,  // cone axis (zero: up)
    spread:      f32,     // cone half angle, radians (math.PI: every direction)
    box:         [3]f32,  // spawn volume half extents around the emitter
    gravity:     [3]f32,  // m/s² (negative y falls, positive rises like heat)
    drag:        f32,     // velocity lost per second (0..)
    size_start:  [2]f32,  // metres, random in range
    size_end:    [2]f32,
    color_start: [4]f32,  // linear rgb (HDR, > 1 glows) and alpha
    color_end:   [4]f32,
    blend:       R3D_Particle_Blend,
    stretch:     f32,     // streak length in metres per m/s of speed (rain, sparks); 0 = round
    floor:       f32,     // particles below this height die (with floor_on)
    floor_on:    bool,
}

R3D_Particle :: struct {
    pos, vel:    [3]f32,
    age, life:   f32,
    size0, size1: f32,
}

R3D_Emitter :: struct {
    def:       R3D_Emitter_Def,
    pos:       [3]f32,
    on:        bool, // emits at `rate` while on (bursts work either way)
    particles: [dynamic]R3D_Particle,
    acc:       f32,
    rng:       Rng,
}

r3d_emitter_make :: proc(def: R3D_Emitter_Def, pos: [3]f32, seed: u64 = 1, allocator := context.allocator) -> R3D_Emitter {
    n := def.max > 0 ? def.max : 256
    return {def = def, pos = pos, on = true, particles = make([dynamic]R3D_Particle, 0, n, allocator), rng = rng_make(seed)}
}

r3d_emitter_destroy :: proc(e: ^R3D_Emitter) {
    delete(e.particles)
    e^ = {}
}

r3d_emitter_count :: proc "contextless" (e: ^R3D_Emitter) -> int { return len(e.particles) }

@(private = "file")
r3d_emitter_spawn :: proc(e: ^R3D_Emitter) {
    d := &e.def
    if len(e.particles) >= (d.max > 0 ? d.max : 256) { return }
    r := &e.rng
    p: R3D_Particle
    p.pos = e.pos + {rng_range_f(r, -1, 1) * d.box.x, rng_range_f(r, -1, 1) * d.box.y, rng_range_f(r, -1, 1) * d.box.z}
    axis := d.direction
    if linalg.length2(axis) < 1e-8 { axis = {0, 1, 0} }
    axis = linalg.normalize(axis)
    // a direction inside the cone: uniform in cos(theta), any azimuth
    cos_t := 1 - rng_f32(r) * (1 - math.cos(min(d.spread, math.PI)))
    sin_t := math.sqrt(max(0, 1 - cos_t * cos_t))
    phi := rng_f32(r) * 2 * math.PI
    t1 := abs(axis.y) < 0.99 ? linalg.normalize(linalg.cross(axis, [3]f32{0, 1, 0})) : [3]f32{1, 0, 0}
    t2 := linalg.cross(axis, t1)
    dir := axis * cos_t + (t1 * math.cos(phi) + t2 * math.sin(phi)) * sin_t
    p.vel = dir * rng_range_f(r, d.speed[0], max(d.speed[0], d.speed[1]))
    p.life = max(rng_range_f(r, d.life[0], max(d.life[0], d.life[1])), 0.01)
    p.size0 = rng_range_f(r, d.size_start[0], max(d.size_start[0], d.size_start[1]))
    p.size1 = rng_range_f(r, d.size_end[0], max(d.size_end[0], d.size_end[1]))
    append(&e.particles, p)
}

// Spawn n particles now (impacts, explosions, muzzle flashes).
r3d_emitter_burst :: proc(e: ^R3D_Emitter, n: int) {
    for _ in 0 ..< n { r3d_emitter_spawn(e) }
}

// Age, move and cull the particles, then emit at `rate` while on.
r3d_emitter_step :: proc(e: ^R3D_Emitter, dt: f32) {
    if dt <= 0 { return }
    d := &e.def
    keep := 0
    damp := math.exp(-max(d.drag, 0) * dt)
    for i in 0 ..< len(e.particles) {
        p := e.particles[i]
        p.age += dt
        if p.age >= p.life { continue }
        p.vel = (p.vel + d.gravity * dt) * damp
        p.pos += p.vel * dt
        if d.floor_on && p.pos.y < d.floor { continue }
        e.particles[keep] = p
        keep += 1
    }
    resize(&e.particles, keep)
    if e.on && d.rate > 0 {
        e.acc += d.rate * dt
        for e.acc >= 1 {
            e.acc -= 1
            r3d_emitter_spawn(e)
        }
    }
}

// Run the emitter for `seconds` in steps of `step`, so weather, smoke and
// dust are already in full flow on the first frame.
r3d_emitter_prewarm :: proc(e: ^R3D_Emitter, seconds: f32, step: f32 = 1.0 / 30) {
    if step <= 0 { return }
    for t: f32 = 0; t < seconds; t += step { r3d_emitter_step(e, step) }
}

// A particle's colour and size now (linear rgb, alpha; metres).
r3d_particle_look :: proc "contextless" (d: ^R3D_Emitter_Def, p: R3D_Particle) -> (color: [4]f32, size: f32) {
    t := p.life > 0 ? min(p.age / p.life, 1) : 1
    color = d.color_start + (d.color_end - d.color_start) * t
    size = p.size0 + (p.size1 - p.size0) * t
    return
}

// ---------------------------------------------------------------------------
// Presets: starting points to tune per game (copy and change any field).
// ---------------------------------------------------------------------------

// A campfire or torch flame (place at the base of the fire).
r3d_particles_fire :: proc "contextless" () -> R3D_Emitter_Def {
    return {
        rate = 90, max = 160, life = {0.5, 1.0}, speed = {0.3, 0.8}, spread = 0.3,
        box = {0.15, 0.03, 0.15}, gravity = {0, 2.4, 0}, drag = 1.4,
        size_start = {0.3, 0.42}, size_end = {0.05, 0.1},
        color_start = {5, 1.9, 0.45, 0.8}, color_end = {1.4, 0.2, 0.03, 0},
        blend = .Additive,
    }
}

// Rising grey smoke (above a fire, a chimney, a wreck).
r3d_particles_smoke :: proc "contextless" () -> R3D_Emitter_Def {
    return {
        rate = 10, max = 80, life = {3, 5}, speed = {0.3, 0.6}, spread = 0.3,
        box = {0.15, 0.05, 0.15}, gravity = {0.15, 0.35, 0}, drag = 0.6,
        size_start = {0.25, 0.4}, size_end = {1.2, 1.8},
        color_start = {0.22, 0.21, 0.2, 0.45}, color_end = {0.3, 0.3, 0.3, 0},
        blend = .Alpha,
    }
}

// Hot sparks: a burst on a hit, a grinder, a short circuit (r3d_emitter_burst).
r3d_particles_sparks :: proc "contextless" () -> R3D_Emitter_Def {
    return {
        rate = 0, max = 200, life = {0.3, 0.7}, speed = {3, 7}, spread = 1.1,
        gravity = {0, -9.8, 0}, drag = 0.8,
        size_start = {0.015, 0.025}, size_end = {0.01, 0.015},
        color_start = {12, 6, 2, 1}, color_end = {3, 0.6, 0.1, 0},
        blend = .Additive, stretch = 0.03,
    }
}

// Drifting dust motes in light (a room, a cave, a sunbeam).
r3d_particles_dust :: proc "contextless" () -> R3D_Emitter_Def {
    return {
        rate = 12, max = 120, life = {6, 10}, speed = {0.02, 0.08}, spread = math.PI,
        box = {3, 1.5, 3}, gravity = {0, -0.01, 0}, drag = 0.2,
        size_start = {0.01, 0.02}, size_end = {0.01, 0.02},
        color_start = {1.2, 1.1, 0.95, 0.5}, color_end = {1.2, 1.1, 0.95, 0},
        blend = .Additive,
    }
}

// Rain in a box around the emitter (move it with the camera); streaks. Set
// floor to the ground height so drops end there.
r3d_particles_rain :: proc "contextless" () -> R3D_Emitter_Def {
    return {
        rate = 900, max = 1500, life = {1.2, 1.4}, speed = {9, 11}, direction = {0.08, -1, 0}, spread = 0.03,
        box = {12, 0.5, 12}, gravity = {0, -2, 0},
        size_start = {0.006, 0.009}, size_end = {0.006, 0.009},
        color_start = {0.55, 0.6, 0.7, 0.22}, color_end = {0.55, 0.6, 0.7, 0.18},
        blend = .Alpha, stretch = 0.035, floor_on = true, floor = -20,
    }
}

// Snow in a box around the emitter (move it with the camera; floor = ground).
r3d_particles_snow :: proc "contextless" () -> R3D_Emitter_Def {
    return {
        rate = 220, max = 1500, life = {6, 8}, speed = {0.6, 1}, direction = {0.1, -1, 0.05}, spread = 0.4,
        box = {12, 0.5, 12}, drag = 0.1,
        size_start = {0.02, 0.035}, size_end = {0.02, 0.035},
        color_start = {0.95, 0.97, 1, 0.85}, color_end = {0.95, 0.97, 1, 0.6},
        blend = .Alpha, floor_on = true, floor = -20,
    }
}

// Glowing motes that swirl up (magic, energy, a pickup's shimmer).
r3d_particles_glow :: proc "contextless" () -> R3D_Emitter_Def {
    return {
        rate = 30, max = 90, life = {1, 2}, speed = {0.2, 0.5}, spread = 1.2,
        box = {0.3, 0.1, 0.3}, gravity = {0, 0.4, 0}, drag = 0.5,
        size_start = {0.04, 0.07}, size_end = {0.01, 0.02},
        color_start = {0.4, 2.5, 4, 1}, color_end = {1.5, 0.3, 3, 0},
        blend = .Additive,
    }
}
