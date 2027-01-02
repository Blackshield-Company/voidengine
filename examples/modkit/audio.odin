package modkit

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each frame (Play.events) and a music loop. sound_init once the
// window is up, sound_step after each frame. Headless runs and shots never
// call them; without an audio device they do nothing.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "strike", .Swing, variants = 3, gain = 0.4, gap = 0.08)
    ve.game_sfx_add(&sfx, "kill", .Hit, variants = 3, gain = 0.45, gap = 0.05)
    ve.game_sfx_add(&sfx, "hurt", .Hurt, variants = 2, gain = 0.55, gap = 0.12)
    ve.game_sfx_add(&sfx, "wave", .Power_Up, variants = 1, gain = 0.4, bus = .Ui)
    ve.game_sfx_add(&sfx, "say", .Pickup, variants = 1, gain = 0.35, gap = 0.3, bus = .Ui)
    ve.game_sfx_add(&sfx, "win", .Power_Up, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "lose", .Death, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.35, gap = 0.03, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 23, bpm = 84, gain = 0.16)
}

sound_step :: proc(p: ^Play, dt: f32) {
    ev := p.events
    if .Strike in ev { ve.game_sfx_play(&sfx, "strike") }
    if .Kill in ev { ve.game_sfx_play(&sfx, "kill") }
    if .Hurt in ev { ve.game_sfx_play(&sfx, "hurt") }
    if .Wave in ev { ve.game_sfx_play(&sfx, "wave") }
    if .Mod_Say in ev { ve.game_sfx_play(&sfx, "say") }
    if .Win in ev { ve.game_sfx_play(&sfx, "win") }
    if .Lose in ev { ve.game_sfx_play(&sfx, "lose") }
    if p.click { ve.game_sfx_play(&sfx, "click") }
    ve.game_sfx_step(&sfx, dt)
}
