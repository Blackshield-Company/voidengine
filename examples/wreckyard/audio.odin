package wreckyard

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each frame (Play.events) and a music loop. sound_init once the
// window is up, sound_step after each frame. Headless runs and shots never
// call them; without an audio device they do nothing.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "hit", .Hit, variants = 3, gain = 0.55, gap = 0.08)
    ve.game_sfx_add(&sfx, "crash", .Hit, variants = 2, gain = 0.35, gap = 0.15)
    ve.game_sfx_add(&sfx, "smash", .Explosion, variants = 3, gain = 0.45, gap = 0.1)
    ve.game_sfx_add(&sfx, "wreck", .Explosion, variants = 1, gain = 0.7, gap = 0.3)
    ve.game_sfx_add(&sfx, "debris", .Click, variants = 2, gain = 0.2, gap = 0.12)
    ve.game_sfx_add(&sfx, "win", .Power_Up, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "lose", .Death, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.35, gap = 0.03, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 41, bpm = 124, gain = 0.16)
}

sound_step :: proc(p: ^Play, dt: f32) {
    ev := p.events
    if .Hit in ev { ve.game_sfx_play(&sfx, "hit") }
    if .Crash in ev { ve.game_sfx_play(&sfx, "crash") }
    if .Smash in ev { ve.game_sfx_play(&sfx, "smash") }
    if .Wreck in ev { ve.game_sfx_play(&sfx, "wreck") }
    if .Debris in ev { ve.game_sfx_play(&sfx, "debris") }
    if .Win in ev { ve.game_sfx_play(&sfx, "win") }
    if .Lose in ev { ve.game_sfx_play(&sfx, "lose") }
    if p.click { ve.game_sfx_play(&sfx, "click") }
    ve.game_sfx_step(&sfx, dt)
}
