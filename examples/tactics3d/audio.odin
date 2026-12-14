package tactics3d

// Sound (engine game_sfx.odin): generated effects for what the battle reports
// (Squad_Battle.events: shots, hits, misses, crits, overwatch fire, cover
// chipped and broken, grenades, units down, phase changes) and for the
// player's own clicks (select, target, grenade aim), plus a modal drone.
// Two hooks in render.odin: sound_init once the window is up, sound_step once
// a frame. Headless runs and shots never call them; without an audio device
// they do nothing. A settings page sets the volumes on sfx.mixer
// (ve.game_settings_apply_audio).

import ve "voidengine:core"

sfx: ve.Game_Sfx

// What the last frame looked like, to spot changes.
Sound_Watch :: struct {
    events: int,  // battle events already voiced
    sel:    int,
    target: int,
    aim:    bool,
    winner: int,
}

sound_watch: Sound_Watch

// Rifle report: a sharp noise crack over a low falling thump.
SND_RIFLE :: ve.Audio_Sfx_Recipe{length = 0.45, attack = 0.001, tone_gain = 0.8, tone_wave = .Sine, tone_hz = {140, 45}, tone_decay = 14,
    noise_gain = 1.4, noise_hz = {3500, 600}, noise_q = 0.8, noise_decay = 22, spread = 0.08}
// Boots on gravel.
SND_STEP :: ve.Audio_Sfx_Recipe{length = 0.18, attack = 0.004, tone_gain = 0.4, tone_wave = .Sine, tone_hz = {90, 60}, tone_decay = 30,
    noise_gain = 1.2, noise_hz = {320, 120}, noise_q = 0.7, noise_decay = 25, spread = 0.12}
// A round whining past or off stone.
SND_MISS :: ve.Audio_Sfx_Recipe{length = 0.4, attack = 0.003, tone_gain = 0.25, tone_wave = .Sine, tone_hz = {2600, 1100}, tone_decay = 7,
    noise_gain = 0.3, noise_hz = {6000, 3000}, noise_q = 0.3, noise_decay = 30, spread = 0.1}
// Stone chipped by a stray shot.
SND_CHIP :: ve.Audio_Sfx_Recipe{length = 0.2, attack = 0.001, tone_gain = 0.3, tone_wave = .Sine, tone_hz = {220, 120}, tone_decay = 30,
    noise_gain = 1.0, noise_hz = {2000, 900}, noise_q = 0.5, noise_decay = 35, spread = 0.1}
// Cover collapsing into rubble.
SND_RUBBLE :: ve.Audio_Sfx_Recipe{length = 0.9, attack = 0.003, tone_gain = 0.6, tone_wave = .Sine, tone_hz = {80, 40}, tone_decay = 5,
    noise_gain = 1.5, noise_hz = {700, 140}, noise_q = 0.9, noise_decay = 3.5, spread = 0.1}
// Rifle bolt worked: going on overwatch.
SND_BOLT :: ve.Audio_Sfx_Recipe{length = 0.12, attack = 0.001, tone_gain = 0.2, tone_wave = .Square, tone_hz = {900, 700}, tone_decay = 60,
    noise_gain = 0.8, noise_hz = {4000, 2500}, noise_q = 0.4, noise_decay = 50, spread = 0.06}
// A low horn: a new phase.
SND_HORN :: ve.Audio_Sfx_Recipe{length = 0.9, attack = 0.08, tone_gain = 0.45, tone_wave = .Saw, tone_hz = {110, 112}, tone_decay = 1.5,
    noise_gain = 0.05, noise_hz = {400, 300}, noise_q = 0.3, noise_decay = 3, spread = 0.02}
// The yard is won: a rising horn.
SND_VICTORY :: ve.Audio_Sfx_Recipe{length = 1.6, attack = 0.1, tone_gain = 0.45, tone_wave = .Triangle, tone_hz = {147, 220}, tone_decay = 0.8,
    noise_gain = 0.05, noise_hz = {500, 400}, noise_q = 0.3, noise_decay = 2, spread = 0.02}
// The yard is lost: a falling horn.
SND_DEFEAT :: ve.Audio_Sfx_Recipe{length = 1.6, attack = 0.1, tone_gain = 0.45, tone_wave = .Saw, tone_hz = {110, 73}, tone_decay = 0.9,
    noise_gain = 0.05, noise_hz = {300, 200}, noise_q = 0.3, noise_decay = 2, spread = 0.02}

sound_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    sound_watch = {events = len(g.sim.b.events), sel = g.sel, target = g.target, aim = g.aim_blast, winner = ve.squad_winner(&g.sim.b)}
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_settings_apply_audio(g.menu.settings, &sfx.mixer) // the menu loaded the player's volumes first
    ve.game_sfx_add_recipe(&sfx, "rifle", SND_RIFLE, variants = 3, gain = 0.55, gap = 0.05)
    ve.game_sfx_add_recipe(&sfx, "step", SND_STEP, variants = 3, gain = 0.5, gap = 0.1)
    ve.game_sfx_add(&sfx, "hit", .Hit, variants = 3, gain = 0.6, gap = 0.05)
    ve.game_sfx_add(&sfx, "crit", .Hurt, variants = 2, gain = 0.8, gap = 0.1)
    ve.game_sfx_add_recipe(&sfx, "miss", SND_MISS, variants = 3, gain = 0.35, gap = 0.05)
    ve.game_sfx_add_recipe(&sfx, "chip", SND_CHIP, variants = 3, gain = 0.4, gap = 0.05)
    ve.game_sfx_add_recipe(&sfx, "rubble", SND_RUBBLE, variants = 2, gain = 0.6, gap = 0.15)
    ve.game_sfx_add(&sfx, "down", .Death, variants = 2, gain = 0.75, gap = 0.2)
    ve.game_sfx_add(&sfx, "blast", .Explosion, variants = 2, gain = 0.8, gap = 0.2)
    ve.game_sfx_add_recipe(&sfx, "bolt", SND_BOLT, variants = 2, gain = 0.5, gap = 0.1)
    ve.game_sfx_add_recipe(&sfx, "phase", SND_HORN, variants = 1, gain = 0.35, gap = 0.5, bus = .Ui)
    ve.game_sfx_add(&sfx, "select", .Click, variants = 2, gain = 0.45, gap = 0.05, bus = .Ui)
    ve.game_sfx_add(&sfx, "target", .Click, variants = 2, gain = 0.25, gap = 0.08, bus = .Ui)
    ve.game_sfx_add(&sfx, "aim", .Click, variants = 1, gain = 0.35, gap = 0.05, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "victory", SND_VICTORY, variants = 1, gain = 0.5, gap = 1, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "defeat", SND_DEFEAT, variants = 1, gain = 0.5, gap = 1, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 5, bpm = 64, gain = 0.28)
}

sound_step :: proc(g: ^Game, dt: f32) {
    w := &sound_watch
    b := &g.sim.b
    if w.events > len(b.events) { w.events = len(b.events) }
    for ; w.events < len(b.events); w.events += 1 {
        ev := b.events[w.events]
        #partial switch ev.kind {
        case .Turn: ve.game_sfx_play(&sfx, "phase")
        case .Move: ve.game_sfx_play(&sfx, "step")
        case .Shot, .Reaction:
            ve.game_sfx_play(&sfx, "rifle", ev.kind == .Reaction ? 0.85 : 1)
            switch {
            case ev.hit && ev.crit: ve.game_sfx_play(&sfx, "crit"); ve.game_sfx_play(&sfx, "hit")
            case ev.hit: ve.game_sfx_play(&sfx, "hit")
            case: ve.game_sfx_play(&sfx, "miss")
            }
        case .Overwatch: ve.game_sfx_play(&sfx, "bolt")
        case .Cover_Hit: ve.game_sfx_play(&sfx, "chip")
        case .Cover_Broken: ve.game_sfx_play(&sfx, "rubble")
        case .Kill: ve.game_sfx_play(&sfx, "down")
        case .Blast: ve.game_sfx_play(&sfx, "blast")
        }
    }
    if g.sel != w.sel && g.sel >= 0 && b.units[g.sel].team == 0 { ve.game_sfx_play(&sfx, "select") }
    if g.target != w.target && g.target >= 0 { ve.game_sfx_play(&sfx, "target") }
    if g.aim_blast != w.aim { ve.game_sfx_play(&sfx, "aim") }
    win := ve.squad_winner(b)
    if win != w.winner && win >= 0 { ve.game_sfx_play(&sfx, win == 0 ? "victory" : "defeat") }
    w.sel, w.target, w.aim, w.winner = g.sel, g.target, g.aim_blast, win
    ve.game_sfx_step(&sfx, dt)
}
