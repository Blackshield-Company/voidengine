package physpuzzle

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each step (Sim.events), and a calm music loop. sound_init once the
// window is up, sound_step after each step; headless runs and shots never
// call them. The Settings page sets the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "place", .Beep, variants = 2, gain = 0.4, gap = 0.05)
    ve.game_sfx_add(&sfx, "remove", .Swing, variants = 2, gain = 0.35, gap = 0.05)
    ve.game_sfx_add(&sfx, "deny", .Hurt, variants = 1, gain = 0.3, gap = 0.2)
    ve.game_sfx_add(&sfx, "go", .Power_Up, variants = 1, gain = 0.45, gap = 0.2)
    ve.game_sfx_add(&sfx, "hit", .Hit, variants = 3, gain = 0.35, gap = 0.06)
    ve.game_sfx_add(&sfx, "score", .Pickup, variants = 2, gain = 0.5, gap = 0.08)
    ve.game_sfx_add(&sfx, "cleared", .Power_Up, variants = 1, gain = 0.7, gap = 0.3, bus = .Ui)
    ve.game_sfx_add(&sfx, "failed", .Death, variants = 1, gain = 0.5, gap = 0.3)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.5, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 5, bpm = 84, gain = 0.25)
}

sound_step :: proc(s: ^Sim, fr: Frame_Result, dt: f32) {
    if fr.click { ve.game_sfx_play(&sfx, "click") }
    if fr.stepped {
        if .Place in s.events { ve.game_sfx_play(&sfx, "place") }
        if .Remove in s.events { ve.game_sfx_play(&sfx, "remove") }
        if .Deny in s.events { ve.game_sfx_play(&sfx, "deny") }
        if .Go in s.events { ve.game_sfx_play(&sfx, "go") }
        if .Hit in s.events { ve.game_sfx_play(&sfx, "hit") }
        if .Score in s.events { ve.game_sfx_play(&sfx, "score") }
        if .Cleared in s.events || .Won in s.events { ve.game_sfx_play(&sfx, "cleared") }
        if .Failed in s.events { ve.game_sfx_play(&sfx, "failed") }
    }
    ve.game_sfx_step(&sfx, dt)
}
