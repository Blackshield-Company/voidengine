package starlane

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each frame (Play.events) and a music loop. sound_init once the
// window is up, sound_step after each frame. Headless runs and shots never
// call them; without an audio device they do nothing. The Settings page sets
// the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "dock", .Power_Up, variants = 1, gain = 0.55)
    ve.game_sfx_add(&sfx, "undock", .Beep, variants = 1, gain = 0.4)
    ve.game_sfx_add(&sfx, "cruise", .Power_Up, variants = 1, gain = 0.45, gap = 0.3)
    ve.game_sfx_add(&sfx, "drop", .Beep, variants = 2, gain = 0.4, gap = 0.3)
    ve.game_sfx_add(&sfx, "bump", .Hit, variants = 3, gain = 0.6, gap = 0.15)
    ve.game_sfx_add(&sfx, "trade", .Pickup, variants = 2, gain = 0.4, gap = 0.05)
    ve.game_sfx_add(&sfx, "win", .Power_Up, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "lose", .Death, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.35, gap = 0.03, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 67, bpm = 84, gain = 0.18)
}

sound_step :: proc(p: ^Play, dt: f32) {
    ev := p.events
    if .Dock in ev { ve.game_sfx_play(&sfx, "dock") }
    if .Undock in ev { ve.game_sfx_play(&sfx, "undock") }
    if .Cruise in ev { ve.game_sfx_play(&sfx, "cruise") }
    if .Drop in ev { ve.game_sfx_play(&sfx, "drop") }
    if .Bump in ev { ve.game_sfx_play(&sfx, "bump") }
    if .Buy in ev || .Sell in ev || .Refuel in ev { ve.game_sfx_play(&sfx, "trade") }
    if .Win in ev { ve.game_sfx_play(&sfx, "win") }
    if .Lose in ev { ve.game_sfx_play(&sfx, "lose") }
    if p.click { ve.game_sfx_play(&sfx, "click") }
    ve.game_sfx_step(&sfx, dt)
}
