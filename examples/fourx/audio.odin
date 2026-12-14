package fourx

// Sound (engine game_sfx.odin): generated effects for what each frame of
// orders did (World.events) and a slow drone. sound_init once the window is
// up, sound_step after each frame; headless runs and shots never call them.
// The Settings page sets the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "move", .Swing, variants = 2, gain = 0.25, gap = 0.05)
    ve.game_sfx_add(&sfx, "attack", .Hit, variants = 3, gain = 0.5, gap = 0.06)
    ve.game_sfx_add(&sfx, "kill", .Death, variants = 2, gain = 0.5, gap = 0.1)
    ve.game_sfx_add(&sfx, "found", .Power_Up, variants = 1, gain = 0.5, gap = 0.3)
    ve.game_sfx_add(&sfx, "captured", .Explosion, variants = 1, gain = 0.55, gap = 0.4)
    ve.game_sfx_add(&sfx, "built", .Pickup, variants = 2, gain = 0.4, gap = 0.1)
    ve.game_sfx_add(&sfx, "turn", .Beep, variants = 1, gain = 0.35, gap = 0.2, bus = .Ui)
    ve.game_sfx_add(&sfx, "deny", .Hurt, variants = 1, gain = 0.3, gap = 0.2)
    ve.game_sfx_add(&sfx, "won", .Power_Up, variants = 1, gain = 0.7, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "lost", .Death, variants = 1, gain = 0.6, gap = 1)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.45, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 21, bpm = 70, gain = 0.25)
}

sound_step :: proc(w: ^World, fr: Frame_Result, dt: f32) {
    if fr.click { ve.game_sfx_play(&sfx, "click") }
    ev := w.events
    if .Moved in ev { ve.game_sfx_play(&sfx, "move") }
    if .Attack in ev || .Hit in ev { ve.game_sfx_play(&sfx, "attack") }
    if .Kill in ev { ve.game_sfx_play(&sfx, "kill") }
    if .Founded in ev { ve.game_sfx_play(&sfx, "found") }
    if .Captured in ev { ve.game_sfx_play(&sfx, "captured") }
    if .Built in ev || .Grew in ev { ve.game_sfx_play(&sfx, "built") }
    if .Turn in ev { ve.game_sfx_play(&sfx, "turn") }
    if .Deny in ev { ve.game_sfx_play(&sfx, "deny") }
    if .Won in ev { ve.game_sfx_play(&sfx, "won") }
    if .Lost in ev { ve.game_sfx_play(&sfx, "lost") }
    w.events = {}
    ve.game_sfx_step(&sfx, dt)
}
