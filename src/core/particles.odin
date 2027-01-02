package voidengine

import "core:math"
import "core:math/linalg"
import SDL "vendor:sdl2"

// ============================================================================
// Particle System — emitter component + update/render systems
// ============================================================================
// Attach a ParticleEmitter to any entity. If the entity also has a
// Transform, particles spawn at the transform position; otherwise at
// the emitter's own offset.
//
// CLEANUP: the emitter owns a dynamic array. Call particle_emitter_destroy
// before the owning entity/scene is torn down (engine component teardown
// frees the struct but not the array backing store).

ParticleEmitter :: struct {
    // Emission control
    rate: f32,              // particles per second (0 = manual bursts only)
    emit_accum: f32,
    max_particles: int,
    emitting: bool,
    offset: linalg.Vector2f32,

    // Particle shape
    lifetime_min: f32,
    lifetime_max: f32,
    speed_min: f32,
    speed_max: f32,
    angle_min: f32,         // radians; 0 = +X axis, PI/2 = +Y (down)
    angle_max: f32,
    size_start: f32,
    size_end: f32,
    color_start: SDL.Color,
    color_end: SDL.Color,
    gravity: linalg.Vector2f32,

    // Live particles
    particles: [dynamic]ParticleInstance,

    // Look and motion extras (zero = the plain behaviour above)
    additive:  bool,   // ADD blend: sparks, embers, magic (else alpha blend)
    drag:      f32,    // velocity damping per second (v *= 1 / (1 + drag * dt))
    stretch:   f32,    // > 0: drawn as a streak along the velocity, this many seconds long
    rng:       Rng,    // seeded with particle_emitter_seed: deterministic spawns (else global rand)
    seeded:    bool,
}

ParticleInstance :: struct {
    position: linalg.Vector2f32,
    velocity: linalg.Vector2f32,
    age: f32,
    lifetime: f32,
    size_scale: f32, // per-particle size variation (0 = 1)
}

make_particle_emitter :: proc(rate: f32, max_particles: int = 256) -> ParticleEmitter {
    return ParticleEmitter{
        rate = rate,
        max_particles = max_particles,
        emitting = true,
        lifetime_min = 0.4,
        lifetime_max = 0.8,
        speed_min = 40,
        speed_max = 120,
        angle_min = 0,
        angle_max = 2 * math.PI,
        size_start = 4,
        size_end = 1,
        color_start = SDL.Color{255, 220, 80, 255},
        color_end = SDL.Color{255, 60, 0, 0},
        gravity = {0, 0},
        particles = make([dynamic]ParticleInstance),
    }
}

particle_emitter_destroy :: proc(emitter: ^ParticleEmitter) {
    if emitter == nil {
        return
    }
    delete(emitter.particles)
    emitter.particles = nil
}

// particle_spawn emits a single particle from the emitter at world pos.
particle_spawn :: proc(emitter: ^ParticleEmitter, pos: linalg.Vector2f32) {
    if len(emitter.particles) >= emitter.max_particles {
        return
    }
    angle := particle_rand(emitter, emitter.angle_min, emitter.angle_max)
    speed := particle_rand(emitter, emitter.speed_min, emitter.speed_max)
    append(&emitter.particles, ParticleInstance{
        position = pos + emitter.offset,
        velocity = {math.cos(angle) * speed, math.sin(angle) * speed},
        age = 0,
        lifetime = particle_rand(emitter, emitter.lifetime_min, emitter.lifetime_max),
        size_scale = particle_rand(emitter, 0.7, 1.3),
    })
}

// Deterministic spawning from now on (same seed + same calls = same particles).
particle_emitter_seed :: proc(emitter: ^ParticleEmitter, seed: u64) {
    emitter.rng = rng_make(seed)
    emitter.seeded = true
}

@(private="file")
particle_rand :: proc(emitter: ^ParticleEmitter, lo, hi: f32) -> f32 {
    return emitter.seeded ? rng_range_f(&emitter.rng, lo, hi) : rand_range(lo, hi)
}

// particle_burst_dir emits `count` particles in a cone: `dir` radians (0 = +X,
// PI/2 = down) +- spread / 2. The emitter's angle range is left as it was.
particle_burst_dir :: proc(emitter: ^ParticleEmitter, pos: linalg.Vector2f32, count: int, dir, spread: f32) {
    a0, a1 := emitter.angle_min, emitter.angle_max
    emitter.angle_min, emitter.angle_max = dir - spread / 2, dir + spread / 2
    particle_burst(emitter, pos, count)
    emitter.angle_min, emitter.angle_max = a0, a1
}

// Hit sparks: fast, short-lived streaks that fall and slow, additive, hot
// white-yellow cooling to orange. Burst them with particle_burst_dir toward
// the hit direction (spread ~1.6 rad), 10-20 per hit. `scale` sizes speeds
// and gravity to the game's pixels per metre (1 = ~32 px / m pixel art).
particle_preset_sparks :: proc(max_particles := 256, scale: f32 = 1) -> ParticleEmitter {
    e := make_particle_emitter(0, max_particles)
    e.lifetime_min, e.lifetime_max = 0.12, 0.38
    e.speed_min, e.speed_max = 90 * scale, 260 * scale
    e.size_start, e.size_end = 1.6, 1
    e.color_start = {255, 246, 200, 255}
    e.color_end = {255, 110, 20, 0}
    e.gravity = {0, 520 * scale}
    e.drag = 3
    e.stretch = 0.022
    e.additive = true
    return e
}

// Dust: slow, soft puffs that rise a little, grow and fade; alpha blended so
// they read on bright and dark ground. Burst at the feet on landings, turns,
// skids and impacts (particle_burst_dir up, spread ~2.4 rad, 6-12 puffs);
// tint is the ground colour.
particle_preset_dust :: proc(tint: [3]u8 = {176, 164, 146}, max_particles := 256, scale: f32 = 1) -> ParticleEmitter {
    e := make_particle_emitter(0, max_particles)
    e.lifetime_min, e.lifetime_max = 0.35, 0.8
    e.speed_min, e.speed_max = 12 * scale, 46 * scale
    e.size_start, e.size_end = 2.5, 6
    e.color_start = {tint.r, tint.g, tint.b, 150}
    e.color_end = {tint.r, tint.g, tint.b, 0}
    e.gravity = {0, -14 * scale}
    e.drag = 4
    return e
}

// Scene-free update: emit (rate) at `spawn_pos`, age, integrate.
particle_emitter_step :: proc(emitter: ^ParticleEmitter, dt: f32, spawn_pos: linalg.Vector2f32 = {}) {
    if emitter.emitting && emitter.rate > 0 {
        emitter.emit_accum += emitter.rate * dt
        for emitter.emit_accum >= 1.0 {
            emitter.emit_accum -= 1.0
            particle_spawn(emitter, spawn_pos)
        }
    }
    damp := emitter.drag > 0 ? 1 / (1 + emitter.drag * dt) : 1
    i := 0
    for i < len(emitter.particles) {
        p := &emitter.particles[i]
        p.age += dt
        if p.age >= p.lifetime {
            unordered_remove(&emitter.particles, i)
            continue
        }
        p.velocity += emitter.gravity * dt
        p.velocity *= damp
        p.position += p.velocity * dt
        i += 1
    }
}

// Scene-free draw: rects (or streaks when stretch > 0) at world position minus
// `origin` (the camera's view origin). Restores alpha blending.
particle_emitter_draw :: proc(emitter: ^ParticleEmitter, renderer: ^SDL.Renderer, origin: linalg.Vector2f32 = {}) {
    SDL.SetRenderDrawBlendMode(renderer, emitter.additive ? .ADD : .BLEND)
    for &p in emitter.particles {
        t := clamp(p.age / p.lifetime, 0, 1)
        r := u8(lerp(f32(emitter.color_start.r), f32(emitter.color_end.r), t))
        g := u8(lerp(f32(emitter.color_start.g), f32(emitter.color_end.g), t))
        b := u8(lerp(f32(emitter.color_start.b), f32(emitter.color_end.b), t))
        a := u8(lerp(f32(emitter.color_start.a), f32(emitter.color_end.a), t))
        size := lerp(emitter.size_start, emitter.size_end, t) * (p.size_scale > 0 ? p.size_scale : 1)
        x, y := p.position.x - origin.x, p.position.y - origin.y
        SDL.SetRenderDrawColor(renderer, r, g, b, a)
        if emitter.stretch > 0 {
            tail := p.velocity * emitter.stretch
            SDL.RenderDrawLineF(renderer, x - tail.x, y - tail.y, x, y)
            if size >= 1.5 { SDL.RenderDrawLineF(renderer, x - tail.x, y - tail.y + 1, x, y + 1) }
            continue
        }
        rect := SDL.FRect{x - size / 2, y - size / 2, max(size, 1), max(size, 1)}
        SDL.RenderFillRectF(renderer, &rect)
    }
    SDL.SetRenderDrawBlendMode(renderer, .BLEND)
}

// particle_burst emits `count` particles immediately (explosions, impacts).
particle_burst :: proc(emitter: ^ParticleEmitter, pos: linalg.Vector2f32, count: int) {
    for _ in 0..<count {
        particle_spawn(emitter, pos)
    }
}

// particle_update integrates and ages every emitter in the scene.
// Call once per fixed update.
particle_update :: proc(scene: ^Scene, dt: f64) {
    dt_f32 := f32(dt)
    for entity in scene.entities {
        if !entity.active {
            continue
        }
        emitter := entity_get_component(entity, ParticleEmitter)
        if emitter == nil {
            continue
        }

        transform := entity_get_component(entity, Transform)
        spawn_pos: linalg.Vector2f32
        if transform != nil {
            spawn_pos = transform.position
        }

        particle_emitter_step(emitter, dt_f32, spawn_pos)
    }
}

// particle_render draws all particles as size/alpha-lerped rects.
particle_render :: proc(scene: ^Scene, renderer: ^SDL.Renderer) {
    for entity in scene.entities {
        if !entity.active {
            continue
        }
        emitter := entity_get_component(entity, ParticleEmitter)
        if emitter == nil {
            continue
        }
        for &p in emitter.particles {
            t := clamp(p.age / p.lifetime, 0, 1)
            r := u8(lerp(f32(emitter.color_start.r), f32(emitter.color_end.r), t))
            g := u8(lerp(f32(emitter.color_start.g), f32(emitter.color_end.g), t))
            b := u8(lerp(f32(emitter.color_start.b), f32(emitter.color_end.b), t))
            a := u8(lerp(f32(emitter.color_start.a), f32(emitter.color_end.a), t))
            size := lerp(emitter.size_start, emitter.size_end, t)
            half := i32(size / 2)
            SDL.SetRenderDrawColor(renderer, r, g, b, a)
            rect := SDL.Rect{
                x = i32(p.position.x) - half,
                y = i32(p.position.y) - half,
                w = max(i32(size), 1),
                h = max(i32(size), 1),
            }
            SDL.RenderFillRect(renderer, &rect)
        }
    }
}
