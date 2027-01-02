package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

// Same seed, same steps: the same particles (replays and headless checks).
@(test)
test_particles_deterministic :: proc(t: ^testing.T) {
    a := engine.r3d_emitter_make(engine.r3d_particles_fire(), {1, 0, 2}, seed = 42)
    b := engine.r3d_emitter_make(engine.r3d_particles_fire(), {1, 0, 2}, seed = 42)
    c := engine.r3d_emitter_make(engine.r3d_particles_fire(), {1, 0, 2}, seed = 43)
    defer { engine.r3d_emitter_destroy(&a); engine.r3d_emitter_destroy(&b); engine.r3d_emitter_destroy(&c) }
    for _ in 0 ..< 90 {
        engine.r3d_emitter_step(&a, 1.0 / 60)
        engine.r3d_emitter_step(&b, 1.0 / 60)
        engine.r3d_emitter_step(&c, 1.0 / 60)
    }
    testing.expect(t, engine.r3d_emitter_count(&a) > 0)
    testing.expect_value(t, engine.r3d_emitter_count(&a), engine.r3d_emitter_count(&b))
    same, differs := true, false
    for i in 0 ..< engine.r3d_emitter_count(&a) {
        if a.particles[i] != b.particles[i] { same = false }
        if i < engine.r3d_emitter_count(&c) && a.particles[i].pos != c.particles[i].pos { differs = true }
    }
    testing.expect(t, same)
    testing.expect(t, differs)
}

// Rate, lifetime and the max cap; bursts work when off; a stopped emitter
// empties as its particles age out.
@(test)
test_particles_rate_life_cap :: proc(t: ^testing.T) {
    def := engine.R3D_Emitter_Def{rate = 100, max = 50, life = {1, 1}, speed = {1, 1}, size_start = {1, 1}, size_end = {1, 1}, color_start = {1, 1, 1, 1}}
    e := engine.r3d_emitter_make(def, {0, 0, 0}, seed = 9)
    defer engine.r3d_emitter_destroy(&e)
    engine.r3d_emitter_step(&e, 0.1)
    testing.expect_value(t, engine.r3d_emitter_count(&e), 10)
    engine.r3d_emitter_step(&e, 0.6)
    testing.expect_value(t, engine.r3d_emitter_count(&e), 50) // capped
    e.on = false
    engine.r3d_emitter_step(&e, 1.01)
    testing.expect_value(t, engine.r3d_emitter_count(&e), 0)  // all aged out
    engine.r3d_emitter_burst(&e, 7)
    testing.expect_value(t, engine.r3d_emitter_count(&e), 7)
}

// Directions stay inside the cone; gravity and the floor act; colour and size
// run from start to end over the life.
@(test)
test_particles_motion_and_look :: proc(t: ^testing.T) {
    def := engine.R3D_Emitter_Def{
        max = 500, life = {10, 10}, speed = {2, 2}, direction = {1, 0, 0}, spread = 0.2,
        size_start = {1, 1}, size_end = {3, 3}, color_start = {2, 0, 0, 1}, color_end = {0, 0, 2, 0},
    }
    e := engine.r3d_emitter_make(def, {0, 0, 0}, seed = 9)
    defer engine.r3d_emitter_destroy(&e)
    engine.r3d_emitter_burst(&e, 300)
    for p in e.particles {
        cosang := linalg.dot(linalg.normalize(p.vel), [3]f32{1, 0, 0})
        testing.expectf(t, cosang >= math.cos(f32(0.2)) - 1e-4, "outside the cone: %v", p.vel)
        testing.expect(t, abs(linalg.length(p.vel) - 2) < 1e-3)
    }
    p := e.particles[0]
    p.age = 5
    col, size := engine.r3d_particle_look(&e.def, p)
    testing.expect(t, abs(col.r - 1) < 1e-5 && abs(col.b - 1) < 1e-5 && abs(col.a - 0.5) < 1e-5)
    testing.expect(t, abs(size - 2) < 1e-5)

    rain := engine.r3d_particles_rain()
    rain.floor = 0
    r := engine.r3d_emitter_make(rain, {0, 5, 0}, seed = 3)
    defer engine.r3d_emitter_destroy(&r)
    engine.r3d_emitter_prewarm(&r, 3)
    testing.expect(t, engine.r3d_emitter_count(&r) > 100)
    for q in r.particles { testing.expect(t, q.pos.y >= 0) } // the floor removed the ones that landed
    lowest: f32 = 100
    for q in r.particles { lowest = min(lowest, q.pos.y) }
    testing.expect(t, lowest < 1) // and drops did reach it
}
