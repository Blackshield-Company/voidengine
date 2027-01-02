package roguelike

// Sound (engine game_sfx.odin): generated effects for what each hero turn did
// (Game.events: steps, bumps, hits, kills, pickups, the stairs...) and a modal
// drone music loop. sound_init once the window is up, sound_step after each
// frame; headless runs and shots never call them; without an audio device
// they do nothing. The Settings page sets the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

FOOTSTEP :: ve.Audio_Sfx_Recipe{length = 0.07, attack = 0.002, tone_gain = 0.2, tone_wave = .Sine, tone_hz = {140, 90}, tone_decay = 35,
    noise_gain = 0.6, noise_hz = {1200, 700}, noise_q = 0.5, noise_decay = 50, spread = 0.15}
BUMP :: ve.Audio_Sfx_Recipe{length = 0.1, attack = 0.002, tone_gain = 0.5, tone_wave = .Sine, tone_hz = {90, 60}, tone_decay = 30,
    noise_gain = 0.3, noise_hz = {500, 300}, noise_q = 0.6, noise_decay = 40, spread = 0.08}
GULP :: ve.Audio_Sfx_Recipe{length = 0.35, attack = 0.01, tone_gain = 0.5, tone_wave = .Sine, tone_hz = {220, 520}, tone_decay = 4,
    noise_gain = 0.15, noise_hz = {800, 1600}, noise_q = 0.3, noise_decay = 8, spread = 0.06}
ALERT :: ve.Audio_Sfx_Recipe{length = 0.16, attack = 0.003, tone_gain = 0.35, tone_wave = .Square, tone_hz = {520, 700}, tone_decay = 8, spread = 0.04}

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add_recipe(&sfx, "step", FOOTSTEP, variants = 4, gain = 0.3, gap = 0.05)
    ve.game_sfx_add_recipe(&sfx, "bump", BUMP, variants = 2, gain = 0.4, gap = 0.1)
    ve.game_sfx_add(&sfx, "swing", .Swing, variants = 3, gain = 0.45, gap = 0.05)
    ve.game_sfx_add(&sfx, "hit", .Hit, variants = 3, gain = 0.55, gap = 0.05)
    ve.game_sfx_add(&sfx, "kill", .Death, variants = 2, gain = 0.6, gap = 0.1)
    ve.game_sfx_add(&sfx, "hurt", .Hurt, variants = 2, gain = 0.8, gap = 0.12)
    ve.game_sfx_add(&sfx, "pickup", .Pickup, variants = 2, gain = 0.55, gap = 0.1)
    ve.game_sfx_add(&sfx, "gear", .Power_Up, variants = 1, gain = 0.6, gap = 0.3)
    ve.game_sfx_add_recipe(&sfx, "drink", GULP, variants = 2, gain = 0.55, gap = 0.15)
    ve.game_sfx_add_recipe(&sfx, "alert", ALERT, variants = 2, gain = 0.3, gap = 0.4)
    ve.game_sfx_add(&sfx, "descend", .Power_Up, variants = 1, gain = 0.5, gap = 0.5)
    ve.game_sfx_add(&sfx, "hero_death", .Explosion, variants = 1, gain = 0.7, gap = 1)
    ve.game_sfx_add(&sfx, "won", .Power_Up, variants = 1, gain = 0.7, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "wait", .Click, variants = 2, gain = 0.3, gap = 0.05, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.45, gap = 0.05, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 9, bpm = 60, gain = 0.3)
}

// What the last frame's command did (Game.events), as sounds.
sound_step :: proc(g: ^Game, fr: Frame_Result, dt: f32) {
    if fr.click { ve.game_sfx_play(&sfx, "click") }
    if fr.tried {
        ev := g.events
        if .Step in ev { ve.game_sfx_play(&sfx, "step") }
        if .Bump in ev { ve.game_sfx_play(&sfx, "bump") }
        if .Hit in ev { ve.game_sfx_play(&sfx, "swing"); ve.game_sfx_play(&sfx, "hit") }
        if .Kill in ev { ve.game_sfx_play(&sfx, "kill") }
        if .Hurt in ev { ve.game_sfx_play(&sfx, "hurt") }
        if .Pickup in ev { ve.game_sfx_play(&sfx, "pickup") }
        if .Gear in ev { ve.game_sfx_play(&sfx, "gear") }
        if .Drink in ev { ve.game_sfx_play(&sfx, "drink") }
        if .Alert in ev { ve.game_sfx_play(&sfx, "alert") }
        if .Descend in ev { ve.game_sfx_play(&sfx, "descend") }
        if .Wait in ev { ve.game_sfx_play(&sfx, "wait") }
        if .Died in ev { ve.game_sfx_play(&sfx, "hero_death") }
        if .Won in ev { ve.game_sfx_play(&sfx, "won") }
    }
    ve.game_sfx_step(&sfx, dt)
}
