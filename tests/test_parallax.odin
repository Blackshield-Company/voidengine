package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

@(test)
test_parallax_layers :: proc(t: ^testing.T) {
    sky := engine.Parallax_Layer{factor = {0, 0}, offset = {0, 0}}
    play := engine.Parallax_Layer{factor = {1, 1}, offset = {0, 0}}
    hills := engine.Parallax_Layer{factor = {0.5, 0.25}, offset = {10, 40}, width = 300}
    cam := [2]f32{200, 80}
    // the sky stays glued to the screen; the play layer moves with the world
    testing.expect_value(t, engine.parallax_screen_pos(sky, cam), [2]f32{0, 0})
    testing.expect_value(t, engine.parallax_screen_pos(play, cam), [2]f32{-200, -80})
    testing.expect_value(t, engine.parallax_world_pos(play, cam), [2]f32{0, 0})
    testing.expect_value(t, engine.parallax_world_pos(sky, cam), cam)
    // distant scenery moves at its factor per axis
    testing.expect_value(t, engine.parallax_screen_pos(hills, cam), [2]f32{10 - 100, 40 - 20})
    // repeat: copies start at or left of the screen edge and cover the whole view
    for cx in ([]f32{-950, -1, 0, 1, 123.5, 599, 600, 5000}) {
        first, count := engine.parallax_repeat(hills, {cx, 0}, 1280)
        testing.expectf(t, first <= 0 && first > -hills.width, "cam %v: first copy at %v", cx, first)
        testing.expectf(t, first + f32(count) * hills.width >= 1280, "cam %v: %d copies from %v do not cover", cx, count, first)
        testing.expectf(t, first + f32(count - 1) * hills.width < 1280, "cam %v: one copy too many", cx)
        // the copies line up with the layer's own position (no seam jumps)
        sx := engine.parallax_screen_pos(hills, {cx, 0}).x
        k := (sx - first) / hills.width
        testing.expectf(t, abs(k - math.round(k)) < 1e-3, "cam %v: copies off the layer grid", cx)
    }
    // no width: a single copy at the layer position
    first, count := engine.parallax_repeat(sky, cam, 1280)
    testing.expect(t, first == 0 && count == 1)
}

@(test)
test_particles_cap_and_gravity :: proc(t: ^testing.T) {
    scene := engine.Scene{entities = make([dynamic]^engine.Entity)}
    defer engine.scene_cleanup(&scene)
    entity := engine.entity_create(&scene)
    emitter := new(engine.ParticleEmitter)
    emitter^ = engine.make_particle_emitter(0, 8)
    emitter.lifetime_min, emitter.lifetime_max = 10, 10
    emitter.speed_min, emitter.speed_max = 0, 0
    emitter.gravity = {0, 100}
    defer engine.particle_emitter_destroy(emitter)
    engine.entity_add_component(entity, engine.ParticleEmitter, emitter)
    // a burst larger than the cap stops at the cap
    engine.particle_burst(emitter, {50, 50}, 20)
    testing.expect_value(t, len(emitter.particles), 8)
    // gravity accelerates them (semi-implicit Euler: v += g dt, then x += v dt)
    for _ in 0 ..< 10 { engine.particle_update(&scene, 0.1) }
    for p in emitter.particles {
        testing.expectf(t, abs(p.velocity.y - 100) < 1e-3 && p.velocity.x == 0, "velocity %v", p.velocity)
        testing.expectf(t, abs(p.position.y - (50 + 55)) < 1e-2 && p.position.x == 50, "position %v", p.position)
    }
    // a paused emitter with a rate spawns nothing
    emitter.rate = 1000
    emitter.emitting = false
    engine.particle_update(&scene, 0.5)
    testing.expect_value(t, len(emitter.particles), 8)
}
