package puzzle

// 2D polish (engine post2d, light2d, particles): the board sits under a cool
// key light with a warm lamp on the selected gem, cleared gems throw sparks on
// top of the game's own shards, and the frame gets the look's bloom and colour
// grade. One hook: polish_render in place of puzzle_render (window and shot);
// headless runs never draw. F7 toggles the grade, F8 the lights.

import "core:math"
import SDL "vendor:sdl2"
import engine "voidengine:core"

POLISH_LOOK :: "neon_night"

Polish :: struct {
    ready:     bool,
    post:      engine.Post2D,
    lights:    engine.Light2D_Map,
    sparks:    engine.ParticleEmitter,
    prev_bits: int, // the game's particle count last frame (a clear appends shards)
    time:      f32,
    light_on:  bool,
}

polish: Polish

polish_setup :: proc() {
    p := &polish
    p.post.settings, _ = engine.post2d_from_look_name(POLISH_LOOK)
    p.post.settings.bloom_threshold = max(p.post.settings.bloom_threshold, 0.86) // bright gems glow a little, the score text stays crisp
    p.sparks = engine.particle_preset_sparks(384, 0.7)
    engine.particle_emitter_seed(&p.sparks, 0x9e3779b9)
    p.light_on = true
    p.ready = true
}

// New shards since the last frame mean a clear: sparks where they started.
@(private = "file")
polish_react :: proc(game: ^puzzle_game) {
    p := &polish
    n := len(game.particles)
    if n > p.prev_bits {
        for i := p.prev_bits; i < n; i += 8 { // a few bursts, not one per shard
            b := game.particles[i]
            engine.particle_burst(&p.sparks, {b.x, b.y}, 4)
        }
    }
    p.prev_bits = n
}

polish_render :: proc(game: ^puzzle_game, e: ^engine.Engine, ren: ^SDL.Renderer) {
    p := &polish
    if !p.ready { polish_setup() }
    dt := f32(1.0 / 60) // the window runs at 60 Hz; a shot draws once
    p.time += dt
    keys := SDL.GetKeyboardState(nil)
    @(static) f7, f8: bool
    if keys != nil {
        if keys[SDL.Scancode.F7] != 0 && !f7 { p.post.settings.enabled = !p.post.settings.enabled }
        if keys[SDL.Scancode.F8] != 0 && !f8 { p.light_on = !p.light_on }
        f7, f8 = keys[SDL.Scancode.F7] != 0, keys[SDL.Scancode.F8] != 0
    }
    polish_react(game)
    engine.particle_emitter_step(&p.sparks, dt)

    w, h := int(e.config.width), int(e.config.height)
    engine.post2d_begin(&p.post, ren, w, h)
    puzzle_render(game, e, ren)
    if p.light_on {
        board := f32(GRID_SIZE * CELL_SIZE)
        cx, cy := f32(GRID_OFFSET_X) + board / 2, f32(GRID_OFFSET_Y) + board / 2
        engine.light2d_begin(&p.lights, {196, 190, 210})
        engine.light2d_add(&p.lights, {pos = {cx, cy - board * 0.3}, radius = board * 1.2,
            color = {225, 232, 255}, intensity = 0.55})
        if sel, ok := game.selected.?; ok {
            sx := f32(sel.x * CELL_SIZE + GRID_OFFSET_X) + CELL_SIZE / 2
            sy := f32(sel.y * CELL_SIZE + GRID_OFFSET_Y) + CELL_SIZE / 2
            pulse := 1 + 0.08 * math.sin(p.time * 6)
            engine.light2d_add(&p.lights, {pos = {sx, sy}, radius = 2.2 * CELL_SIZE * pulse,
                color = {255, 214, 150}, intensity = 0.8, glow = 0.25, glow_radius = 0.6 * CELL_SIZE})
        }
        if game.clear_flash > 0 {
            engine.light2d_add(&p.lights, {pos = {cx, cy}, radius = board, color = {255, 255, 255}, intensity = game.clear_flash * 1.5})
        }
        engine.light2d_apply(&p.lights, ren, w, h, {})
    }
    engine.particle_emitter_draw(&p.sparks, ren)
    engine.post2d_end(&p.post, ren)
}
