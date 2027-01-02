package moba

// Sound (engine game_sfx.odin): generated effects for what each frame did
// (the view's events, from the snapshots) and a drone. sound_init once the
// window is up, sound_step after each frame; headless runs and shots never
// call them. The Settings page sets the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "attack", .Click, variants = 3, gain = 0.18, gap = 0.05)
    ve.game_sfx_add(&sfx, "flare", .Shot, variants = 2, gain = 0.3, gap = 0.1)
    ve.game_sfx_add(&sfx, "ward", .Power_Up, variants = 1, gain = 0.3, gap = 0.2)
    ve.game_sfx_add(&sfx, "rush", .Swing, variants = 2, gain = 0.3, gap = 0.2)
    ve.game_sfx_add(&sfx, "cinder", .Explosion, variants = 2, gain = 0.4, gap = 0.2)
    ve.game_sfx_add(&sfx, "minion", .Hit, variants = 3, gain = 0.12, gap = 0.08)
    ve.game_sfx_add(&sfx, "hero_down", .Death, variants = 1, gain = 0.5, gap = 0.5)
    ve.game_sfx_add(&sfx, "tower", .Explosion, variants = 1, gain = 0.6, gap = 0.5)
    ve.game_sfx_add(&sfx, "level", .Power_Up, variants = 1, gain = 0.4, gap = 0.5, bus = .Ui)
    ve.game_sfx_add(&sfx, "wave", .Pickup, variants = 1, gain = 0.25, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "hurt", .Hurt, variants = 2, gain = 0.2, gap = 0.25)
    ve.game_sfx_add(&sfx, "respawn", .Power_Up, variants = 1, gain = 0.3, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "won", .Power_Up, variants = 1, gain = 0.7, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "lost", .Death, variants = 1, gain = 0.6, gap = 1)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.45, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 57, bpm = 92, gain = 0.2)
}

sound_step :: proc(w: ^World, fr: Frame_Result, dt: f32) {
    if fr.click { ve.game_sfx_play(&sfx, "click") }
    names := [Event]string{.Attack = "attack", .Flare = "flare", .Ward = "ward", .Rush = "rush", .Cinder = "cinder", .Minion_Down = "minion", .Hero_Down = "hero_down", .Tower_Down = "tower", .Level_Up = "level", .Wave = "wave", .Won = "won", .Lost = "lost", .Deny = "", .Respawn = "respawn", .Hurt = "hurt"}
    for e in Event { if e in w.events && len(names[e]) > 0 { ve.game_sfx_play(&sfx, names[e]) } }
    w.events = {}
    ve.game_sfx_step(&sfx, dt)
}
