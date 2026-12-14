package fighter

// 2D polish (engine post2d, light2d, particles): the stage is lit by two warm
// overhead lamps and a rim light in each fighter's colour, a hit throws sparks
// at the defender (more for a heavier hit), a landing kicks up dust, and the
// frame gets the look's bloom and colour grade. One hook: polish_draw in place
// of draw (window and shot); the rollback match never draws, so hashes stay.
// F7 toggles the grade, F8 the lights.

import "core:math"
import SDL "vendor:sdl2"
import ve "voidengine:core"

POLISH_LOOK :: "neutral_day"

Polish :: struct {
    ready:     bool,
    post:      ve.Post2D,
    lights:    ve.Light2D_Map,
    sparks:    ve.ParticleEmitter,
    dust:      ve.ParticleEmitter,
    prev_hp:   [2]int,
    prev_air:  [2]bool,
    primed:    bool,
    time:      f32,
    light_on:  bool,
}

polish: Polish

@(private = "file")
polish_px :: proc(p: [2]f32) -> [2]f32 { return {480 + p.x * 90, 330 - p.y * 90} } // as draw's to_px

polish_setup :: proc() {
    p := &polish
    p.post.settings, _ = ve.post2d_from_look_name(POLISH_LOOK)
    p.post.settings.bloom_threshold = max(p.post.settings.bloom_threshold, 0.72) // keep the HUD text crisp
    p.sparks = ve.particle_preset_sparks(256, 0.8)
    p.dust = ve.particle_preset_dust({150, 136, 150}, 192, 0.8)
    ve.particle_emitter_seed(&p.sparks, 11)
    ve.particle_emitter_seed(&p.dust, 13)
    p.light_on = true
    p.ready = true
}

// Health lost and landings since the last frame, as particles.
@(private = "file")
polish_react :: proc(m: ^Match) {
    p := &polish
    for i in 0 ..< 2 {
        f := &m.f[i]
        if p.primed {
            if lost := p.prev_hp[i] - f.health; lost > 0 {
                ve.particle_burst(&p.sparks, polish_px(f.pos + {0, 1.15}), 6 + min(lost, 16))
            }
            if p.prev_air[i] && !f.airborne {
                ve.particle_burst(&p.dust, polish_px(f.pos), 12)
            }
        }
        p.prev_hp[i], p.prev_air[i] = f.health, f.airborne
    }
    p.primed = true
}

polish_draw :: proc(ren: ^SDL.Renderer, m: ^Match, stats: string) {
    p := &polish
    if !p.ready { polish_setup() }
    dt := f32(1.0 / 60) // the window renders at 60 Hz; a shot draws once
    p.time += dt
    keys := SDL.GetKeyboardState(nil)
    @(static) f7, f8: bool
    if keys != nil {
        if keys[SDL.Scancode.F7] != 0 && !f7 { p.post.settings.enabled = !p.post.settings.enabled }
        if keys[SDL.Scancode.F8] != 0 && !f8 { p.light_on = !p.light_on }
        f7, f8 = keys[SDL.Scancode.F7] != 0, keys[SDL.Scancode.F8] != 0
    }
    polish_react(m)
    ve.particle_emitter_step(&p.sparks, dt)
    ve.particle_emitter_step(&p.dust, dt)

    ve.post2d_begin(&p.post, ren, SW, SH)
    draw(ren, m, stats)
    if p.light_on {
        flicker := 1 + 0.03 * math.sin(p.time * 7)
        ve.light2d_begin(&p.lights, {150, 142, 156})
        ve.light2d_add(&p.lights, {pos = {300, 40}, radius = 420 * flicker, color = {255, 210, 160}, intensity = 1.0, glow = 0.15, glow_radius = 26})
        ve.light2d_add(&p.lights, {pos = {660, 40}, radius = 420 * flicker, color = {255, 210, 160}, intensity = 1.0, glow = 0.15, glow_radius = 26})
        rims := [2][3]u8{{120, 170, 255}, {255, 140, 100}}
        for i in 0 ..< 2 {
            c := polish_px(m.f[i].pos + {0, 1.0})
            ve.light2d_add(&p.lights, {pos = c, radius = 150, color = rims[i], intensity = 0.45})
        }
        ve.light2d_apply(&p.lights, ren, SW, SH, {})
    }
    ve.particle_emitter_draw(&p.dust, ren)
    ve.particle_emitter_draw(&p.sparks, ren)
    ve.post2d_end(&p.post, ren)
}
