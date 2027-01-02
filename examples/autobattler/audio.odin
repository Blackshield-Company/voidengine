package autobattler

// Sound (engine game_sfx.odin): generated effects for the client's events
// (from the server's state messages) and its battles, and a drone.
// sound_init once the window is up, sound_step after each frame; headless
// runs and shots never call them.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "buy", .Pickup, variants = 2, gain = 0.35, gap = 0.05, bus = .Ui)
    ve.game_sfx_add(&sfx, "sell", .Pickup, variants = 1, gain = 0.25, gap = 0.1, bus = .Ui)
    ve.game_sfx_add(&sfx, "merge", .Power_Up, variants = 1, gain = 0.45, gap = 0.2)
    ve.game_sfx_add(&sfx, "reroll", .Click, variants = 2, gain = 0.3, gap = 0.05, bus = .Ui)
    ve.game_sfx_add(&sfx, "deny", .Hurt, variants = 1, gain = 0.25, gap = 0.2, bus = .Ui)
    ve.game_sfx_add(&sfx, "ready", .Click, variants = 1, gain = 0.4, gap = 0.2, bus = .Ui)
    ve.game_sfx_add(&sfx, "battle", .Power_Up, variants = 1, gain = 0.35, gap = 1)
    ve.game_sfx_add(&sfx, "hit", .Hit, variants = 3, gain = 0.14, gap = 0.04)
    ve.game_sfx_add(&sfx, "fall", .Death, variants = 2, gain = 0.25, gap = 0.1)
    ve.game_sfx_add(&sfx, "round_won", .Power_Up, variants = 1, gain = 0.4, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "round_lost", .Hurt, variants = 1, gain = 0.4, gap = 1)
    ve.game_sfx_add(&sfx, "won", .Power_Up, variants = 1, gain = 0.7, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "lost", .Death, variants = 1, gain = 0.6, gap = 1)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.45, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 23, bpm = 100, gain = 0.2)
}

sound_step :: proc(c: ^Ab_Client, fr: Frame_Result, dt: f32, hits, falls: int) {
    if fr.click { ve.game_sfx_play(&sfx, "click") }
    names := [Event]string{.Buy = "buy", .Sell = "sell", .Merge = "merge", .Reroll = "reroll", .Deny = "deny", .Ready = "ready", .Battle = "battle", .Hit = "hit", .Fall = "fall", .Won_Round = "round_won", .Lost_Round = "round_lost", .Out = "lost", .Won = "won", .Lost = "lost"}
    for e in Event { if e in c.events { ve.game_sfx_play(&sfx, names[e]) } }
    c.events = {}
    if hits > 0 { ve.game_sfx_play(&sfx, "hit") }
    if falls > 0 { ve.game_sfx_play(&sfx, "fall") }
    ve.game_sfx_step(&sfx, dt)
}
