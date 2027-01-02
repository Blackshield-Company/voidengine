package shmup

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each step (Sim.events), and a synth music loop. sound_init once the
// window is up, sound_step after each step; headless runs and shots never
// call them. The Settings page sets the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "fire", .Shot, variants = 3, gain = 0.16, gap = 0.07)
    ve.game_sfx_add(&sfx, "enemy_hit", .Hit, variants = 3, gain = 0.3, gap = 0.05)
    ve.game_sfx_add(&sfx, "enemy_down", .Explosion, variants = 3, gain = 0.55, gap = 0.06)
    ve.game_sfx_add(&sfx, "player_hit", .Hurt, variants = 2, gain = 0.9, gap = 0.3)
    ve.game_sfx_add(&sfx, "pickup", .Pickup, variants = 2, gain = 0.6)
    ve.game_sfx_add(&sfx, "bomb", .Explosion, variants = 1, gain = 0.9, gap = 0.2)
    ve.game_sfx_add(&sfx, "wave", .Power_Up, variants = 1, gain = 0.5, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.5, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 11, bpm = 132, gain = 0.28)
}

sound_step :: proc(s: ^Sim, fr: Frame_Result, dt: f32) {
    if fr.click { ve.game_sfx_play(&sfx, "click") }
    if fr.stepped {
        if .Fire in s.events { ve.game_sfx_play(&sfx, "fire") }
        if .Enemy_Hit in s.events { ve.game_sfx_play(&sfx, "enemy_hit") }
        if .Enemy_Down in s.events { ve.game_sfx_play(&sfx, "enemy_down") }
        if .Player_Hit in s.events { ve.game_sfx_play(&sfx, "player_hit") }
        if .Pickup in s.events { ve.game_sfx_play(&sfx, "pickup") }
        if .Bomb in s.events || .Boss_Down in s.events { ve.game_sfx_play(&sfx, "bomb") }
        if .Wave in s.events || .Boss in s.events { ve.game_sfx_play(&sfx, "wave") }
    }
    ve.game_sfx_step(&sfx, dt)
}
