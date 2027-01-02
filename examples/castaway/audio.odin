package castaway

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each frame (Play.events) and a music loop. sound_init once the
// window is up, sound_step after each frame. Headless runs and shots never
// call them; without an audio device they do nothing. The Settings page sets
// the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "gather", .Hit, variants = 3, gain = 0.35, gap = 0.1)
    ve.game_sfx_add(&sfx, "craft", .Pickup, variants = 2, gain = 0.5, gap = 0.1)
    ve.game_sfx_add(&sfx, "build", .Power_Up, variants = 1, gain = 0.6)
    ve.game_sfx_add(&sfx, "eat", .Pickup, variants = 1, gain = 0.4, gap = 0.2)
    ve.game_sfx_add(&sfx, "hurt", .Hurt, variants = 2, gain = 0.45, gap = 0.4)
    ve.game_sfx_add(&sfx, "dawn", .Beep, variants = 1, gain = 0.4, bus = .Ui)
    ve.game_sfx_add(&sfx, "win", .Power_Up, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "lose", .Death, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.35, gap = 0.03, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 53, bpm = 72, gain = 0.16)
}

sound_step :: proc(p: ^Play, dt: f32) {
    ev := p.events
    if .Gather in ev { ve.game_sfx_play(&sfx, "gather") }
    if .Craft in ev { ve.game_sfx_play(&sfx, "craft") }
    if .Build in ev { ve.game_sfx_play(&sfx, "build") }
    if .Eat in ev { ve.game_sfx_play(&sfx, "eat") }
    if .Hurt in ev { ve.game_sfx_play(&sfx, "hurt") }
    if .Dawn in ev { ve.game_sfx_play(&sfx, "dawn") }
    if .Win in ev { ve.game_sfx_play(&sfx, "win") }
    if .Lose in ev { ve.game_sfx_play(&sfx, "lose") }
    if p.click { ve.game_sfx_play(&sfx, "click") }
    ve.game_sfx_step(&sfx, dt)
}
