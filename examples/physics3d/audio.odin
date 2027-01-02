package physics3d

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each frame (Play.events) and a calm music loop. sound_init once the
// window is up, sound_step after each frame. Headless runs and shots never
// call them; without an audio device they do nothing. The Settings page sets
// the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "launch", .Explosion, variants = 2, gain = 0.55, gap = 0.2)
    ve.game_sfx_add(&sfx, "impact", .Hit, variants = 3, gain = 0.6, gap = 0.08)
    ve.game_sfx_add(&sfx, "target", .Pickup, variants = 2, gain = 0.5, gap = 0.1)
    ve.game_sfx_add(&sfx, "clear", .Power_Up, variants = 1, gain = 0.55, bus = .Ui)
    ve.game_sfx_add(&sfx, "lose", .Death, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.35, gap = 0.03, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 5, bpm = 76, gain = 0.25)
}

sound_step :: proc(p: ^Play, dt: f32) {
    ev := p.events
    if .Launch in ev { ve.game_sfx_play(&sfx, "launch") }
    if .Impact in ev { ve.game_sfx_play(&sfx, "impact") }
    if .Target_Down in ev || .Pit in ev { ve.game_sfx_play(&sfx, "target") }
    if .Level_Clear in ev || .Win in ev { ve.game_sfx_play(&sfx, "clear") }
    if .Lose in ev { ve.game_sfx_play(&sfx, "lose") }
    if p.click || .Restart in ev { ve.game_sfx_play(&sfx, "click") }
    ve.game_sfx_step(&sfx, dt)
}
