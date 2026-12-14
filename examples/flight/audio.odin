package flight

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each frame (Play.events) and a music loop. sound_init once the
// window is up, sound_step after each frame. Headless runs and shots never
// call them; without an audio device they do nothing. The Settings page sets
// the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "ring", .Pickup, variants = 2, gain = 0.6, gap = 0.2)
    ve.game_sfx_add(&sfx, "missed", .Beep, variants = 1, gain = 0.4, gap = 0.3)
    ve.game_sfx_add(&sfx, "stall", .Beep, variants = 2, gain = 0.5, gap = 0.4)
    ve.game_sfx_add(&sfx, "touch", .Hit, variants = 2, gain = 0.5, gap = 0.2)
    ve.game_sfx_add(&sfx, "crash", .Explosion, variants = 1, gain = 0.8, gap = 0.5)
    ve.game_sfx_add(&sfx, "win", .Power_Up, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.35, gap = 0.03, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 17, bpm = 110, gain = 0.22)
}

sound_step :: proc(p: ^Play, dt: f32) {
    ev := p.events
    if .Ring in ev { ve.game_sfx_play(&sfx, "ring") }
    if .Missed in ev { ve.game_sfx_play(&sfx, "missed") }
    if .Stall in ev { ve.game_sfx_play(&sfx, "stall") }
    if .Touchdown in ev { ve.game_sfx_play(&sfx, "touch") }
    if .Crash in ev { ve.game_sfx_play(&sfx, "crash") }
    if .Win in ev { ve.game_sfx_play(&sfx, "win") }
    if p.click || .Assist in ev { ve.game_sfx_play(&sfx, "click") }
    ve.game_sfx_step(&sfx, dt)
}
