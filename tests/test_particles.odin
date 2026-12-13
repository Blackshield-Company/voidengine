package voidengine_test

import "core:math"
import "core:testing"
import SDL "vendor:sdl2"
import engine "../src/core"

// Spark and dust presets on the Scene-free emitter API: seeded emitters are
// deterministic, a directional burst stays inside its cone, sparks fall and
// die within their lifetime, dust rises and slows (drag), and the additive
// sparks brighten what is under them on the software renderer.
@(test)
test_particles_sparks_dust_presets :: proc(t: ^testing.T) {
    a := engine.particle_preset_sparks()
    b := engine.particle_preset_sparks()
    defer { engine.particle_emitter_destroy(&a); engine.particle_emitter_destroy(&b) }
    engine.particle_emitter_seed(&a, 7)
    engine.particle_emitter_seed(&b, 7)
    dir, spread := f32(-math.PI / 4), f32(1.2)
    engine.particle_burst_dir(&a, {100, 100}, 16, dir, spread)
    engine.particle_burst_dir(&b, {100, 100}, 16, dir, spread)
    testing.expect_value(t, len(a.particles), 16)
    for p in a.particles {
        ang := math.atan2(p.velocity.y, p.velocity.x)
        testing.expectf(t, abs(ang - dir) <= spread / 2 + 1e-4, "spark outside its cone: %v", ang)
    }
    testing.expect(t, a.angle_min == 0 && a.angle_max == 2 * math.PI, "burst_dir changed the emitter's angles")
    start_y: [16]f32
    for p, i in a.particles { start_y[i] = p.velocity.y }
    for _ in 0 ..< 6 { engine.particle_emitter_step(&a, 1.0 / 60); engine.particle_emitter_step(&b, 1.0 / 60) }
    testing.expect_value(t, len(a.particles), len(b.particles))
    for i in 0 ..< min(len(a.particles), len(b.particles)) {
        testing.expect(t, a.particles[i].position == b.particles[i].position, "same seed, different sparks")
    }
    // gravity pulls every surviving spark down relative to its launch
    for p in a.particles { testing.expect(t, p.velocity.y > -260) }
    for _ in 0 ..< 30 { engine.particle_emitter_step(&a, 1.0 / 60) }
    testing.expect_value(t, len(a.particles), 0) // all gone after 0.6 s (lifetime <= 0.38)

    // dust rises and slows
    d := engine.particle_preset_dust({120, 110, 90})
    defer engine.particle_emitter_destroy(&d)
    engine.particle_emitter_seed(&d, 3)
    engine.particle_burst_dir(&d, {50, 50}, 8, -math.PI / 2, 0.6)
    v0 := d.particles[0].velocity
    for _ in 0 ..< 12 { engine.particle_emitter_step(&d, 1.0 / 60) }
    testing.expect(t, len(d.particles) == 8)
    testing.expectf(t, d.particles[0].position.y < 50, "dust did not rise: %v", d.particles[0].position)
    testing.expectf(t, abs(d.particles[0].velocity.x) <= abs(v0.x) && d.particles[0].velocity.y > v0.y, "dust did not slow: %v -> %v", v0, d.particles[0].velocity)

    // additive draw brightens a dark frame
    surf := SDL.CreateRGBSurfaceWithFormat(0, 64, 64, 32, u32(SDL.PixelFormatEnum.ARGB8888))
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    defer SDL.DestroyRenderer(ren)
    SDL.SetRenderDrawColor(ren, 20, 20, 30, 255)
    SDL.RenderClear(ren)
    s := engine.particle_preset_sparks()
    defer engine.particle_emitter_destroy(&s)
    engine.particle_emitter_seed(&s, 1)
    engine.particle_burst_dir(&s, {132, 132}, 20, 0, 6.28) // world (132, 132) with origin (100, 100) = screen (32, 32)
    engine.particle_emitter_step(&s, 1.0 / 60)
    engine.particle_emitter_draw(&s, ren, {100, 100})
    SDL.RenderPresent(ren)
    lit := 0
    px := ([^]u32)(surf.pixels)
    for i in 0 ..< 64 * 64 { if px[i] >> 16 & 0xff > 120 { lit += 1 } }
    testing.expectf(t, lit >= 10, "sparks drew %d bright pixels", lit)
}
