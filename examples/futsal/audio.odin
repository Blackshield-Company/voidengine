package futsal

// Sound (engine game_sfx.odin): generated effects for what the match reports
// each frame (Session.events: kicks, passes, shots, goals, the whistle,
// tackles, switching player) and menu clicks, plus a synth music loop. Two
// hooks in render.odin: sound_init once the window is up, sound_step once a
// frame. Headless runs and shots never call them; without an audio device
// they do nothing. A settings page sets the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

// A boot on the ball: a short low thump with a leather slap.
SND_KICK :: ve.Audio_Sfx_Recipe{length = 0.16, attack = 0.001, tone_gain = 0.7, tone_wave = .Sine, tone_hz = {150, 70}, tone_decay = 30,
    noise_gain = 0.9, noise_hz = {1800, 700}, noise_q = 0.6, noise_decay = 40, spread = 0.1}
// The referee's whistle: a bright trilled tone.
SND_WHISTLE :: ve.Audio_Sfx_Recipe{length = 0.55, attack = 0.01, tone_gain = 0.35, tone_wave = .Triangle, tone_hz = {2900, 2750}, tone_decay = 2,
    noise_gain = 0.15, noise_hz = {3200, 3000}, noise_q = 0.2, noise_decay = 3, spread = 0.02}
// The crowd for a goal: a swelling noise roar.
SND_ROAR :: ve.Audio_Sfx_Recipe{length = 1.6, attack = 0.25, tone_gain = 0.1, tone_wave = .Saw, tone_hz = {180, 220}, tone_decay = 1.2,
    noise_gain = 1.0, noise_hz = {900, 1400}, noise_q = 0.9, noise_decay = 1.6, spread = 0.05}

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add_recipe(&sfx, "kick", SND_KICK, variants = 3, gain = 0.6, gap = 0.05)
    ve.game_sfx_add_recipe(&sfx, "whistle", SND_WHISTLE, variants = 1, gain = 0.45, gap = 0.3)
    ve.game_sfx_add_recipe(&sfx, "roar", SND_ROAR, variants = 2, gain = 0.6, gap = 1)
    ve.game_sfx_add(&sfx, "tackle", .Swing, variants = 2, gain = 0.5, gap = 0.1)
    ve.game_sfx_add(&sfx, "switch", .Beep, variants = 1, gain = 0.25, gap = 0.1, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.4, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 11, bpm = 124, gain = 0.22)
}

sound_step :: proc(s: ^Session, click: bool, dt: f32) {
    ev := s.events
    if .Kick in ev || .Pass in ev || .Shot in ev { ve.game_sfx_play(&sfx, "kick", .Shot in ev ? 1 : 0.7) }
    if .Whistle in ev || .Full_Time in ev { ve.game_sfx_play(&sfx, "whistle") }
    if .Goal in ev { ve.game_sfx_play(&sfx, "roar") }
    if .Tackle in ev { ve.game_sfx_play(&sfx, "tackle") }
    if .Switch in ev { ve.game_sfx_play(&sfx, "switch") }
    if click { ve.game_sfx_play(&sfx, "click") }
    ve.game_sfx_step(&sfx, dt)
}
