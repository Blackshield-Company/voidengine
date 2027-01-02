package towerdef

// Sound (engine game_sfx.odin): generated effects for what each frame did
// (World.events) and a marching drone. sound_init once the window is up,
// sound_step after each frame; headless runs and shots never call them.
// The Settings page sets the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "build", .Pickup, variants = 2, gain = 0.4, gap = 0.05)
    ve.game_sfx_add(&sfx, "upgrade", .Power_Up, variants = 1, gain = 0.35, gap = 0.1)
    ve.game_sfx_add(&sfx, "sell", .Pickup, variants = 1, gain = 0.3, gap = 0.1, bus = .Ui)
    ve.game_sfx_add(&sfx, "deny", .Hurt, variants = 1, gain = 0.25, gap = 0.2, bus = .Ui)
    ve.game_sfx_add(&sfx, "bolt", .Click, variants = 3, gain = 0.16, gap = 0.04)
    ve.game_sfx_add(&sfx, "shell", .Explosion, variants = 2, gain = 0.3, gap = 0.08)
    ve.game_sfx_add(&sfx, "frost", .Swing, variants = 2, gain = 0.2, gap = 0.08)
    ve.game_sfx_add(&sfx, "spire", .Shot, variants = 2, gain = 0.25, gap = 0.1)
    ve.game_sfx_add(&sfx, "kill", .Hit, variants = 3, gain = 0.25, gap = 0.04)
    ve.game_sfx_add(&sfx, "leak", .Hurt, variants = 2, gain = 0.45, gap = 0.2)
    ve.game_sfx_add(&sfx, "wave", .Power_Up, variants = 1, gain = 0.45, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "won", .Power_Up, variants = 1, gain = 0.7, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "lost", .Death, variants = 1, gain = 0.6, gap = 1)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.45, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 41, bpm = 84, gain = 0.2)
}

sound_step :: proc(w: ^World, fr: Frame_Result, dt: f32) {
    if fr.click { ve.game_sfx_play(&sfx, "click") }
    ev := w.events
    names := [Event]string{.Build = "build", .Upgrade = "upgrade", .Sell = "sell", .Deny = "deny", .Bolt = "bolt", .Shell = "shell", .Frost = "frost", .Spire = "spire", .Kill = "kill", .Leak = "leak", .Wave = "wave", .Won = "won", .Lost = "lost"}
    for e in Event { if e in ev { ve.game_sfx_play(&sfx, names[e]) } }
    w.events = {}
    ve.game_sfx_step(&sfx, dt)
}
