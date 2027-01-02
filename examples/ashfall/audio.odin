package ashfall

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each frame (Play.events) and a music loop. sound_init once the
// window is up, sound_step after each frame. Headless runs and shots never
// call them; without an audio device they do nothing. The Settings page sets
// the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "swing", .Swing, variants = 3, gain = 0.4, gap = 0.08)
    ve.game_sfx_add(&sfx, "hit", .Hit, variants = 3, gain = 0.6, gap = 0.05)
    ve.game_sfx_add(&sfx, "hurt", .Hurt, variants = 2, gain = 0.6, gap = 0.2)
    ve.game_sfx_add(&sfx, "down", .Explosion, variants = 1, gain = 0.3, gap = 0.2)
    ve.game_sfx_add(&sfx, "loot", .Pickup, variants = 2, gain = 0.5, gap = 0.1)
    ve.game_sfx_add(&sfx, "full", .Beep, variants = 1, gain = 0.4, gap = 0.5)
    ve.game_sfx_add(&sfx, "heal", .Power_Up, variants = 1, gain = 0.45)
    ve.game_sfx_add(&sfx, "splash", .Hit, variants = 1, gain = 0.3, gap = 0.5)
    ve.game_sfx_add(&sfx, "win", .Power_Up, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "lose", .Death, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.35, gap = 0.03, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 73, bpm = 104, gain = 0.18)
}

sound_step :: proc(p: ^Play, dt: f32) {
    ev := p.events
    if .Swing in ev { ve.game_sfx_play(&sfx, "swing") }
    if .Hit in ev { ve.game_sfx_play(&sfx, "hit") }
    if .Hurt in ev { ve.game_sfx_play(&sfx, "hurt") }
    if .Foe_Down in ev { ve.game_sfx_play(&sfx, "down") }
    if .Loot in ev { ve.game_sfx_play(&sfx, "loot") }
    if .Full in ev { ve.game_sfx_play(&sfx, "full") }
    if .Heal in ev { ve.game_sfx_play(&sfx, "heal") }
    if .Splash in ev { ve.game_sfx_play(&sfx, "splash") }
    if .Win in ev { ve.game_sfx_play(&sfx, "win") }
    if .Lose in ev { ve.game_sfx_play(&sfx, "lose") }
    if p.click { ve.game_sfx_play(&sfx, "click") }
    ve.game_sfx_step(&sfx, dt)
}
