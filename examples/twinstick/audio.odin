package twinstick

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each step (Sim.events), and a synth music loop. Two hooks: sound_init
// once the window is up, sound_step after each simulation step. Headless runs
// never call them; without an audio device they do nothing. A settings page
// sets the volumes on sfx.mixer (ve.game_settings_apply_audio).

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "fire", .Shot, variants = 3, gain = 0.28, gap = 0.08)
    ve.game_sfx_add(&sfx, "enemy_hit", .Hit, variants = 3, gain = 0.5, gap = 0.04)
    ve.game_sfx_add(&sfx, "enemy_down", .Explosion, variants = 2, gain = 0.6, gap = 0.08)
    ve.game_sfx_add(&sfx, "player_hit", .Hurt, variants = 2, gain = 0.9, gap = 0.3)
    ve.game_sfx_add(&sfx, "dash", .Swing, variants = 2, gain = 0.6)
    ve.game_sfx_add(&sfx, "wall", .Click, variants = 2, gain = 0.25, gap = 0.06)
    ve.game_sfx_add(&sfx, "wave", .Power_Up, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 3, bpm = 118, gain = 0.3)
}

sound_step :: proc(s: ^Sim, dt: f32) {
    if .Fire in s.events { ve.game_sfx_play(&sfx, "fire") }
    if .Enemy_Hit in s.events { ve.game_sfx_play(&sfx, "enemy_hit") }
    if .Enemy_Down in s.events { ve.game_sfx_play(&sfx, "enemy_down") }
    if .Player_Hit in s.events { ve.game_sfx_play(&sfx, "player_hit") }
    if .Dash in s.events { ve.game_sfx_play(&sfx, "dash") }
    if .Wall_Hit in s.events { ve.game_sfx_play(&sfx, "wall") }
    if .Wave in s.events { ve.game_sfx_play(&sfx, "wave") }
    ve.game_sfx_step(&sfx, dt)
}
