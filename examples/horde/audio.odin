package horde

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each frame (Play.events) and a music loop. sound_init once the
// window is up, sound_step after each frame. Headless runs and shots never
// call them; without an audio device they do nothing. The Settings page sets
// the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "bolt", .Shot, variants = 3, gain = 0.25, gap = 0.08)
    ve.game_sfx_add(&sfx, "hit", .Hit, variants = 3, gain = 0.3, gap = 0.06)
    ve.game_sfx_add(&sfx, "kill", .Death, variants = 2, gain = 0.3, gap = 0.08)
    ve.game_sfx_add(&sfx, "hurt", .Hurt, variants = 2, gain = 0.5, gap = 0.3)
    ve.game_sfx_add(&sfx, "ember", .Pickup, variants = 2, gain = 0.25, gap = 0.07)
    ve.game_sfx_add(&sfx, "level", .Power_Up, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "nova", .Explosion, variants = 1, gain = 0.7, gap = 0.3)
    ve.game_sfx_add(&sfx, "dash", .Swing, variants = 2, gain = 0.45, gap = 0.2)
    ve.game_sfx_add(&sfx, "warden", .Beep, variants = 1, gain = 0.5, gap = 1)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.35, gap = 0.03, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 41, bpm = 124, gain = 0.22)
}

sound_step :: proc(p: ^Play, dt: f32) {
    ev := p.events
    if .Bolt in ev { ve.game_sfx_play(&sfx, "bolt") }
    if .Hit in ev { ve.game_sfx_play(&sfx, "hit") }
    if .Kill in ev { ve.game_sfx_play(&sfx, "kill") }
    if .Hurt in ev { ve.game_sfx_play(&sfx, "hurt") }
    if .Gem in ev { ve.game_sfx_play(&sfx, "ember") }
    if .Level in ev || .Win in ev { ve.game_sfx_play(&sfx, "level") }
    if .Nova in ev { ve.game_sfx_play(&sfx, "nova") }
    if .Dash in ev { ve.game_sfx_play(&sfx, "dash") }
    if .Warden in ev || .Lose in ev { ve.game_sfx_play(&sfx, "warden") }
    if p.click { ve.game_sfx_play(&sfx, "click") }
    ve.game_sfx_step(&sfx, dt)
}
