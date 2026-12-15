package beacon_isle

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each frame (Play.events) and a music loop. sound_init once the
// window is up, sound_step after each frame. Headless runs and shots never
// call them; without an audio device they do nothing.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "dig", .Hit, variants = 3, gain = 0.25, gap = 0.1)
    ve.game_sfx_add(&sfx, "break", .Explosion, variants = 2, gain = 0.25, gap = 0.05)
    ve.game_sfx_add(&sfx, "place", .Click, variants = 2, gain = 0.5, gap = 0.05)
    ve.game_sfx_add(&sfx, "jump", .Swing, variants = 1, gain = 0.25, gap = 0.2)
    ve.game_sfx_add(&sfx, "hurt", .Hurt, variants = 2, gain = 0.45, gap = 0.4)
    ve.game_sfx_add(&sfx, "burn", .Hurt, variants = 1, gain = 0.6, gap = 0.3)
    ve.game_sfx_add(&sfx, "night", .Beep, variants = 1, gain = 0.4)
    ve.game_sfx_add(&sfx, "full", .Beep, variants = 1, gain = 0.3, gap = 0.5)
    ve.game_sfx_add(&sfx, "win", .Power_Up, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "lose", .Death, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.35, gap = 0.03, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 29, bpm = 76, gain = 0.18)
}

sound_step :: proc(p: ^Play, dt: f32) {
    ev := p.events
    if .Dig in ev { ve.game_sfx_play(&sfx, "dig") }
    if .Break in ev { ve.game_sfx_play(&sfx, "break") }
    if .Place in ev || .Select in ev { ve.game_sfx_play(&sfx, "place") }
    if .Jump in ev { ve.game_sfx_play(&sfx, "jump") }
    if .Hurt in ev { ve.game_sfx_play(&sfx, "hurt") }
    if .Burn in ev { ve.game_sfx_play(&sfx, "burn") }
    if .Night in ev { ve.game_sfx_play(&sfx, "night") }
    if .Full in ev { ve.game_sfx_play(&sfx, "full") }
    if .Win in ev { ve.game_sfx_play(&sfx, "win") }
    if .Lose in ev { ve.game_sfx_play(&sfx, "lose") }
    if p.click { ve.game_sfx_play(&sfx, "click") }
    ve.game_sfx_step(&sfx, dt)
}
