package rts_skirmish

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each step (World.events) and for the player's clicks and orders,
// a horn when a round is won or lost, and a modal drone. Two hooks in
// render.odin: sound_init once the window is up, sound_step once a frame.
// Shots and headless runs never call them; without an audio device they do
// nothing. The Settings page sets the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx
sound_outcome: ve.Game_Outcome

// Steel on steel and bowstrings, far off.
SND_CLASH :: ve.Audio_Sfx_Recipe{length = 0.25, attack = 0.001, tone_gain = 0.35, tone_wave = .Square, tone_hz = {1800, 1300}, tone_decay = 28,
    noise_gain = 0.8, noise_hz = {5000, 2500}, noise_q = 0.6, noise_decay = 30, spread = 0.12}
// Stone struck: the HQ under siege.
SND_SIEGE :: ve.Audio_Sfx_Recipe{length = 0.5, attack = 0.002, tone_gain = 0.6, tone_wave = .Sine, tone_hz = {95, 50}, tone_decay = 9,
    noise_gain = 1.1, noise_hz = {900, 200}, noise_q = 0.8, noise_decay = 10, spread = 0.1}
SND_VICTORY :: ve.Audio_Sfx_Recipe{length = 1.6, attack = 0.1, tone_gain = 0.45, tone_wave = .Triangle, tone_hz = {147, 220}, tone_decay = 0.8,
    noise_gain = 0.05, noise_hz = {500, 400}, noise_q = 0.3, noise_decay = 2, spread = 0.02}
SND_DEFEAT :: ve.Audio_Sfx_Recipe{length = 1.6, attack = 0.1, tone_gain = 0.45, tone_wave = .Saw, tone_hz = {110, 73}, tone_decay = 0.9,
    noise_gain = 0.05, noise_hz = {300, 200}, noise_q = 0.3, noise_decay = 2, spread = 0.02}

sound_init :: proc(g: ^Game) {
    if !ve.game_sfx_init(&sfx, &g.e.audio) { return }
    ve.game_settings_apply_audio(g.s.menu.settings, &sfx.mixer) // the menu loaded the player's volumes first
    g.s.mixer = &sfx.mixer
    ve.game_sfx_add_recipe(&sfx, "clash", SND_CLASH, variants = 3, gain = 0.3, gap = 0.12)
    ve.game_sfx_add_recipe(&sfx, "siege", SND_SIEGE, variants = 2, gain = 0.55, gap = 0.4)
    ve.game_sfx_add(&sfx, "down", .Death, variants = 2, gain = 0.5, gap = 0.2)
    ve.game_sfx_add(&sfx, "trained", .Power_Up, variants = 1, gain = 0.25, gap = 0.5, bus = .Ui)
    ve.game_sfx_add(&sfx, "order", .Beep, variants = 2, gain = 0.35, gap = 0.05, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.5, gap = 0.03, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "victory", SND_VICTORY, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "defeat", SND_DEFEAT, variants = 1, gain = 0.6, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 9, bpm = 66, gain = 0.3)
}

sound_step :: proc(g: ^Game, events: bit_set[Sim_Event], dt: f32) {
    if .Hit in events { ve.game_sfx_play(&sfx, "clash") }
    if .Base_Hit in events { ve.game_sfx_play(&sfx, "siege") }
    if .Unit_Down in events || .Enemy_Down in events { ve.game_sfx_play(&sfx, "down") }
    if .Trained in events { ve.game_sfx_play(&sfx, "trained") }
    if g.s.ordered { ve.game_sfx_play(&sfx, "order") }
    if g.s.clicks > 0 { ve.game_sfx_play(&sfx, "click") }
    o := g.s.result.open ? g.s.result.outcome : ve.Game_Outcome.None
    if o != sound_outcome {
        if o == .Win { ve.game_sfx_play(&sfx, "victory") }
        if o == .Lose || o == .Draw { ve.game_sfx_play(&sfx, "defeat") }
        sound_outcome = o
    }
    ve.game_sfx_step(&sfx, dt)
}
