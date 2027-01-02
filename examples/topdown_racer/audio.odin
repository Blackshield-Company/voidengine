package topdown_racer

// Sound (engine game_sfx.odin): generated effects for the player's car (car
// 1) and the race, and a synth music loop. Two hooks: sound_init once the
// window is up, sound_step once a frame in game_update. The race has no event
// list, so sound_step compares the state with the previous frame (heard).
// Headless runs and shots never call them; without an audio device they do
// nothing. A settings page sets the volumes on sfx.mixer
// (ve.game_settings_apply_audio).

import ve "voidengine:core"

sfx: ve.Game_Sfx

// What sound_step saw last frame.
Sound_Seen :: struct {
    ready:    bool,
    ticks:    int,
    lap:      int,
    finished: bool,
    sliding:  bool,
    off:      bool,
    touching: u32,
    walls:    int,
    wait:     f32,
}

heard: Sound_Seen

ENGINE_HUM :: ve.Audio_Sfx_Recipe{length = 0.16, attack = 0.01, tone_gain = 0.5, tone_wave = .Saw, tone_hz = {72, 84}, tone_decay = 3,
    noise_gain = 0.15, noise_hz = {400, 300}, noise_q = 0.4, noise_decay = 6, spread = 0.04}
ENGINE_REV :: ve.Audio_Sfx_Recipe{length = 0.16, attack = 0.01, tone_gain = 0.45, tone_wave = .Saw, tone_hz = {130, 150}, tone_decay = 3,
    noise_gain = 0.15, noise_hz = {700, 500}, noise_q = 0.4, noise_decay = 6, spread = 0.04}
SKID :: ve.Audio_Sfx_Recipe{length = 0.26, attack = 0.01, tone_gain = 0.12, tone_wave = .Triangle, tone_hz = {900, 760}, tone_decay = 5,
    noise_gain = 0.9, noise_hz = {2200, 1500}, noise_q = 0.25, noise_decay = 5, spread = 0.08}
SAND_RUMBLE :: ve.Audio_Sfx_Recipe{length = 0.3, attack = 0.02, noise_gain = 1.1, noise_hz = {420, 220}, noise_q = 0.6, noise_decay = 4, spread = 0.1}
BARRIER_THUD :: ve.Audio_Sfx_Recipe{length = 0.3, attack = 0.002, tone_gain = 0.8, tone_wave = .Sine, tone_hz = {110, 50}, tone_decay = 10,
    noise_gain = 0.8, noise_hz = {900, 300}, noise_q = 0.8, noise_decay = 14, spread = 0.1}

sound_init :: proc(e: ^ve.Engine) {
    heard = {}
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add_recipe(&sfx, "engine", ENGINE_HUM, variants = 2, gain = 0.25, gap = 0.13)
    ve.game_sfx_add_recipe(&sfx, "engine_rev", ENGINE_REV, variants = 2, gain = 0.25, gap = 0.13)
    ve.game_sfx_add_recipe(&sfx, "skid", SKID, variants = 3, gain = 0.3, gap = 0.2)
    ve.game_sfx_add_recipe(&sfx, "sand", SAND_RUMBLE, variants = 2, gain = 0.4, gap = 0.25)
    ve.game_sfx_add_recipe(&sfx, "barrier", BARRIER_THUD, variants = 2, gain = 0.7, gap = 0.25)
    ve.game_sfx_add(&sfx, "car_bump", .Hit, variants = 3, gain = 0.55, gap = 0.15)
    ve.game_sfx_add(&sfx, "countdown", .Beep, variants = 1, gain = 0.5, gap = 0.3, bus = .Ui)
    ve.game_sfx_add(&sfx, "go", .Power_Up, variants = 1, gain = 0.6, gap = 0.5, bus = .Ui)
    ve.game_sfx_add(&sfx, "lap", .Pickup, variants = 1, gain = 0.6, gap = 0.5, bus = .Ui)
    ve.game_sfx_add(&sfx, "finish", .Power_Up, variants = 1, gain = 0.8, gap = 1, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 5, bpm = 128, gain = 0.28)
}

// Once a frame, before the frame's simulation steps (what they did is heard
// on the next frame, a frame late).
sound_step :: proc(g: ^Game, dt: f32) {
    s := &g.sim
    c := &s.cars[0]
    h := &heard
    if !h.ready || s.ticks < h.ticks || (g.wait > 0 && g.wait > h.wait) { // first frame or a restart (R)
        h^ = {ready = true, ticks = s.ticks, lap = c.lap.lap, finished = c.lap.finished, sliding = c.v.sliding, off = c.off,
            touching = s.touching, walls = s.walls, wait = g.wait}
        if g.wait > 0 { ve.game_sfx_play(&sfx, "countdown") }
        ve.game_sfx_step(&sfx, dt)
        return
    }
    // the countdown: a beep on each whole second, a rising chirp on go
    if g.wait > 0 {
        if int(g.wait) < int(h.wait) { ve.game_sfx_play(&sfx, "countdown") }
    } else if h.wait > 0 {
        ve.game_sfx_play(&sfx, "go")
    }
    if s.ticks > h.ticks && !c.lap.finished {
        speed := abs(ve.vehicle2d_speed(&c.v))
        throttle := ve.input_is_key_held(&g.e.input, .UP) || ve.input_is_key_held(&g.e.input, .W)
        if throttle || speed > 20 {
            k := min(speed / s.params.max_speed, 1)
            ve.game_sfx_play(&sfx, k > 0.55 ? "engine_rev" : "engine", 0.5 + 0.5 * k)
        }
        handbrake := ve.input_is_key_held(&g.e.input, .SPACE)
        braking := ve.input_is_key_held(&g.e.input, .DOWN) || ve.input_is_key_held(&g.e.input, .S)
        if (c.v.sliding && speed > 30) || ((handbrake || braking) && speed > 60) { ve.game_sfx_play(&sfx, "skid") }
        if c.off && speed > 20 { ve.game_sfx_play(&sfx, "sand") }
        // the player's barrier contact: the wall count rose and car 1 is at the barrier
        if s.walls > h.walls {
            pp := ve.track2d_project(&s.track, c.v.pos, c.hint)
            if abs(pp.offset) >= HALF_W + BARRIER - 1 { ve.game_sfx_play(&sfx, "barrier") }
        }
        // new contacts in the pairs with car 1 (bits 0..2: 1-2, 1-3, 1-4)
        if s.touching & ~h.touching & 0b111 != 0 { ve.game_sfx_play(&sfx, "car_bump") }
        if c.lap.lap > h.lap && !c.lap.finished && c.lap.lap > 0 { ve.game_sfx_play(&sfx, "lap") }
    }
    if c.lap.finished && !h.finished { ve.game_sfx_play(&sfx, "finish") }
    h^ = {ready = true, ticks = s.ticks, lap = c.lap.lap, finished = c.lap.finished, sliding = c.v.sliding, off = c.off,
        touching = s.touching, walls = s.walls, wait = g.wait}
    ve.game_sfx_step(&sfx, dt)
}
