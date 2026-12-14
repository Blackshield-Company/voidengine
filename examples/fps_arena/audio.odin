package fps_arena

// Sound (engine game_sfx.odin): generated effects for what the arena reports
// each step (Arena.events), the result sting and a synth music loop. The window
// calls sound_init once it is up and sound_step after each arena step; shots
// and headless runs never do. Settings set the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "fire", .Shot, variants = 3, gain = 0.35, gap = 0.05)
    ve.game_sfx_add(&sfx, "bot_fire", .Shot, variants = 3, gain = 0.12, gap = 0.08)
    ve.game_sfx_add(&sfx, "hit", .Hit, variants = 3, gain = 0.5, gap = 0.04)
    ve.game_sfx_add(&sfx, "hurt", .Hurt, variants = 2, gain = 0.8, gap = 0.2)
    ve.game_sfx_add(&sfx, "frag", .Death, variants = 2, gain = 0.7)
    ve.game_sfx_add(&sfx, "died", .Explosion, variants = 1, gain = 0.6)
    ve.game_sfx_add(&sfx, "reload", .Click, variants = 2, gain = 0.5)
    ve.game_sfx_add(&sfx, "empty", .Click, variants = 1, gain = 0.3, gap = 0.25)
    ve.game_sfx_add(&sfx, "jump", .Swing, variants = 2, gain = 0.35)
    ve.game_sfx_add(&sfx, "win", .Power_Up, variants = 1, gain = 0.7, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 1, gain = 0.4, bus = .Ui)
    ve.game_sfx_add(&sfx, "go", .Beep, variants = 1, gain = 0.5, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 7, bpm = 128, gain = 0.25)
}

sound_events :: proc(ev: bit_set[Event]) {
    if .Fire in ev { ve.game_sfx_play(&sfx, "fire") }
    if .Bot_Fire in ev { ve.game_sfx_play(&sfx, "bot_fire") }
    if .Hit in ev { ve.game_sfx_play(&sfx, "hit") }
    if .Hurt in ev { ve.game_sfx_play(&sfx, "hurt") }
    if .Frag in ev { ve.game_sfx_play(&sfx, "frag") }
    if .Died in ev { ve.game_sfx_play(&sfx, "died") }
    if .Reload in ev { ve.game_sfx_play(&sfx, "reload") }
    if .Empty in ev { ve.game_sfx_play(&sfx, "empty") }
    if .Jump in ev { ve.game_sfx_play(&sfx, "jump") }
}

sound_step :: proc(dt: f32) { ve.game_sfx_step(&sfx, dt) }
