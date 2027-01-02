package coop

// Sound (engine game_sfx.odin): generated effects for what each frame did
// (the view's events, from the snapshots) and a drone. sound_init once the
// window is up, sound_step after each frame; headless runs and shots never
// call them. The Settings page sets the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "shot", .Shot, variants = 3, gain = 0.16, gap = 0.06)
    ve.game_sfx_add(&sfx, "dash", .Swing, variants = 2, gain = 0.3, gap = 0.2)
    ve.game_sfx_add(&sfx, "hit", .Hurt, variants = 2, gain = 0.25, gap = 0.2)
    ve.game_sfx_add(&sfx, "kill", .Hit, variants = 3, gain = 0.14, gap = 0.06)
    ve.game_sfx_add(&sfx, "down", .Death, variants = 1, gain = 0.5, gap = 0.5)
    ve.game_sfx_add(&sfx, "revive", .Power_Up, variants = 1, gain = 0.45, gap = 0.5, bus = .Ui)
    ve.game_sfx_add(&sfx, "lob", .Swing, variants = 2, gain = 0.12, gap = 0.2)
    ve.game_sfx_add(&sfx, "splash", .Explosion, variants = 2, gain = 0.22, gap = 0.15)
    ve.game_sfx_add(&sfx, "lantern", .Hit, variants = 1, gain = 0.3, gap = 0.4)
    ve.game_sfx_add(&sfx, "wave", .Pickup, variants = 1, gain = 0.3, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "clear", .Power_Up, variants = 1, gain = 0.35, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "won", .Power_Up, variants = 1, gain = 0.7, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "lost", .Death, variants = 1, gain = 0.6, gap = 1)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.45, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 61, bpm = 84, gain = 0.2)
}

sound_step :: proc(w: ^World, fr: Frame_Result, dt: f32) {
    if fr.click { ve.game_sfx_play(&sfx, "click") }
    names := [Event]string{.Shot = "shot", .Dash = "dash", .Hit = "hit", .Kill = "kill", .Down = "down", .Revive = "revive", .Bleed_Out = "down", .Lob = "lob", .Splash = "splash", .Lantern_Hit = "lantern", .Wave = "wave", .Clear = "clear", .Won = "won", .Lost = "lost"}
    for e in Event { if e in w.events && len(names[e]) > 0 { ve.game_sfx_play(&sfx, names[e]) } }
    w.events = {}
    ve.game_sfx_step(&sfx, dt)
}
