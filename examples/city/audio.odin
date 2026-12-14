package city

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each frame (Play.events) and a music loop. sound_init once the
// window is up, sound_step after each frame. Headless runs and shots never
// call them; without an audio device they do nothing. The Settings page sets
// the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "build", .Hit, variants = 3, gain = 0.4, gap = 0.05)
    ve.game_sfx_add(&sfx, "grow", .Pickup, variants = 2, gain = 0.2, gap = 0.25)
    ve.game_sfx_add(&sfx, "month", .Beep, variants = 1, gain = 0.25, gap = 1)
    ve.game_sfx_add(&sfx, "denied", .Hurt, variants = 1, gain = 0.35, gap = 0.2)
    ve.game_sfx_add(&sfx, "clear", .Swing, variants = 2, gain = 0.4, gap = 0.08)
    ve.game_sfx_add(&sfx, "win", .Power_Up, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "lose", .Death, variants = 1, gain = 0.5, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.35, gap = 0.03, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 23, bpm = 96, gain = 0.2)
}

sound_step :: proc(p: ^Play, dt: f32) {
    ev := p.events
    if .Build in ev { ve.game_sfx_play(&sfx, "build") }
    if .Grow in ev { ve.game_sfx_play(&sfx, "grow") }
    if .Month in ev { ve.game_sfx_play(&sfx, "month") }
    if .Denied in ev { ve.game_sfx_play(&sfx, "denied") }
    if .Clear in ev { ve.game_sfx_play(&sfx, "clear") }
    if .Win in ev { ve.game_sfx_play(&sfx, "win") }
    if .Lose in ev { ve.game_sfx_play(&sfx, "lose") }
    if p.click { ve.game_sfx_play(&sfx, "click") }
    ve.game_sfx_step(&sfx, dt)
}
