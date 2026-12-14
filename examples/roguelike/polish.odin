package roguelike

// 2D polish (engine post2d, light2d, particles): the dungeon is lit by the
// hero's torch (warm, flickering, walls cast shadows) over a dim ambient, hits
// throw sparks and kills a burst of blood, and the frame gets the look's bloom
// and colour grade. One hook: polish_draw in place of draw (window and shot);
// headless runs never draw. F7 toggles the grade, F8 the torch light.

import "core:math"
import SDL "vendor:sdl2"
import ve "voidengine:core"

POLISH_LOOK :: "neutral_day"

Polish :: struct {
    ready:    bool,
    post:     ve.Post2D,
    lights:   ve.Light2D_Map,
    sparks:   ve.ParticleEmitter,
    blood:    ve.ParticleEmitter,
    prev_hp:  [dynamic]int, // per actor, last frame (hits)
    prev_alive: [dynamic]bool,
    time:     f32,
    light_on: bool,
}

polish: Polish

polish_setup :: proc(g: ^Game) {
    p := &polish
    p.post.settings, _ = ve.post2d_from_look_name(POLISH_LOOK)
    p.post.settings.bloom_threshold = max(p.post.settings.bloom_threshold, 0.72) // keep the panel text crisp
    p.sparks = ve.particle_preset_sparks(256, 0.6)
    p.blood = ve.particle_preset_sparks(256, 0.5)
    p.blood.color_start = {190, 30, 28, 255}
    p.blood.color_end = {90, 10, 10, 0}
    p.blood.lifetime_max = 0.45
    ve.particle_emitter_seed(&p.sparks, g.seed)
    ve.particle_emitter_seed(&p.blood, g.seed + 3)
    p.light_on = true
    p.ready = true
}

// Hits and kills since the last frame, as particles at the actor.
@(private = "file")
polish_react :: proc(g: ^Game) {
    p := &polish
    if len(p.prev_hp) != len(g.actors) {
        resize(&p.prev_hp, len(g.actors))
        resize(&p.prev_alive, len(g.actors))
        for a, i in g.actors { p.prev_hp[i], p.prev_alive[i] = a.hp, a.alive }
        return
    }
    for a, i in g.actors {
        c := [2]f32{(f32(a.pos.x) + 0.5) * CELL, (f32(a.pos.y) + 0.5) * CELL}
        seen := g.vis[a.pos.y * W + a.pos.x]
        if a.hp < p.prev_hp[i] && seen { ve.particle_burst(&p.sparks, c, 8) }
        if p.prev_alive[i] && !a.alive && seen { ve.particle_burst(&p.blood, c, 22) }
        p.prev_hp[i], p.prev_alive[i] = a.hp, a.alive
    }
}

polish_draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    p := &polish
    if !p.ready { polish_setup(g) }
    // per frame (the window runs at 60 Hz; a shot draws once)
    dt := f32(1.0 / 60)
    p.time += dt
    keys := SDL.GetKeyboardState(nil)
    @(static) f7, f8: bool
    if keys != nil {
        if keys[SDL.Scancode.F7] != 0 && !f7 { p.post.settings.enabled = !p.post.settings.enabled }
        if keys[SDL.Scancode.F8] != 0 && !f8 { p.light_on = !p.light_on }
        f7, f8 = keys[SDL.Scancode.F7] != 0, keys[SDL.Scancode.F8] != 0
    }
    polish_react(g)
    ve.particle_emitter_step(&p.sparks, dt)
    ve.particle_emitter_step(&p.blood, dt)

    ve.post2d_begin(&p.post, ren, SW, SH)
    draw(g, ren)
    if p.light_on && len(g.actors) > 0 {
        // the torch: light the map area only (the side panel keeps its colours)
        hero := g.actors[0]
        flicker := 1 + 0.05 * math.sin(p.time * 11) + 0.03 * math.sin(p.time * 23 + 1.3)
        ve.light2d_begin(&p.lights, {128, 122, 132}) // remembered tiles stay readable
        ve.light2d_add(&p.lights, {pos = {(f32(hero.pos.x) + 0.5) * CELL, (f32(hero.pos.y) + 0.5) * CELL}, radius = f32(SIGHT + 2) * CELL * flicker,
            color = {255, 196, 130}, intensity = 1.35, glow = 0.12, glow_radius = 2.5 * CELL})
        ve.light2d_set_occluders(&p.lights, g.d.wall, W, H, CELL)
        view := SDL.Rect{0, 0, W * CELL, H * CELL}
        SDL.RenderSetViewport(ren, &view)
        ve.light2d_apply(&p.lights, ren, W * CELL, H * CELL, {})
        SDL.RenderSetViewport(ren, nil)
    }
    ve.particle_emitter_draw(&p.sparks, ren)
    ve.particle_emitter_draw(&p.blood, ren)
    ve.post2d_end(&p.post, ren)
}
