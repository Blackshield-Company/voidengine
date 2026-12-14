package campaign3d

// Sound (engine game_sfx.odin): generated effects for what the campaign
// reports (Campaign.events: arrivals, ambushes, hunger, pay days, unpaid
// wages, deserters, hires, trade, contract rewards, battles won or fled),
// for the march (a day on the road, a day resting, a route set), for the
// player's own keys (node under the mouse, autopilot, a refused order) and
// for the ambush being watched (Squad_Battle.events: swings, hits, misses,
// falls, fire pots, cover broken, phases); plus a modal drone. Two hooks in
// render.odin: sound_init once the window is up, sound_step once a frame.
// Headless runs and shots never call them; without an audio device they do
// nothing. A settings page sets the volumes on sfx.mixer
// (ve.game_settings_apply_audio).

import SDL "vendor:sdl2"
import ve "voidengine:core"

sfx: ve.Game_Sfx

// What the last frame looked like, to spot changes.
Sound_Watch :: struct {
    events:    int, // campaign events already voiced
    day:       int,
    road_left: int,
    route_end: int, // last node of the route (-1: none)
    hover:     int,
    auto:      bool,
    battle:    ^ve.Squad_Battle,
    fight_events: int, // events of the watched ambush already voiced
    phase:     int,
}

sound_watch: Sound_Watch

// Boots on a dirt road.
SND_MARCH :: ve.Audio_Sfx_Recipe{length = 0.18, attack = 0.004, tone_gain = 0.4, tone_wave = .Sine, tone_hz = {90, 60}, tone_decay = 30,
    noise_gain = 1.2, noise_hz = {320, 120}, noise_q = 0.7, noise_decay = 25, spread = 0.12}
// Coins counted out.
SND_COINS :: ve.Audio_Sfx_Recipe{length = 0.3, attack = 0.001, tone_gain = 0.3, tone_wave = .Sine, tone_hz = {2300, 2200}, tone_decay = 14,
    noise_gain = 0.5, noise_hz = {6500, 5000}, noise_q = 0.3, noise_decay = 22, spread = 0.12}
// A town bell: arrived.
SND_BELL :: ve.Audio_Sfx_Recipe{length = 1.4, attack = 0.002, tone_gain = 0.45, tone_wave = .Sine, tone_hz = {523, 520}, tone_decay = 2.6,
    noise_gain = 0.08, noise_hz = {2600, 2400}, noise_q = 0.2, noise_decay = 12, spread = 0.02}
// A dull falling knock: unpaid wages, a deserter, a refused order.
SND_KNOCK :: ve.Audio_Sfx_Recipe{length = 0.45, attack = 0.003, tone_gain = 0.55, tone_wave = .Sine, tone_hz = {180, 90}, tone_decay = 7,
    noise_gain = 0.4, noise_hz = {500, 200}, noise_q = 0.6, noise_decay = 15, spread = 0.03}
// A war drum: a new day in camp, a new hand, a battle phase.
SND_DRUM :: ve.Audio_Sfx_Recipe{length = 0.35, attack = 0.002, tone_gain = 0.8, tone_wave = .Sine, tone_hz = {95, 60}, tone_decay = 9,
    noise_gain = 0.5, noise_hz = {400, 150}, noise_q = 0.7, noise_decay = 20, spread = 0.04}
// A low horn: ambush on the road.
SND_ALARM :: ve.Audio_Sfx_Recipe{length = 1.1, attack = 0.06, tone_gain = 0.45, tone_wave = .Saw, tone_hz = {110, 104}, tone_decay = 1.2,
    noise_gain = 0.05, noise_hz = {400, 300}, noise_q = 0.3, noise_decay = 3, spread = 0.02}
// The fight is won: a rising horn.
SND_VICTORY :: ve.Audio_Sfx_Recipe{length = 1.6, attack = 0.1, tone_gain = 0.45, tone_wave = .Triangle, tone_hz = {147, 220}, tone_decay = 0.8,
    noise_gain = 0.05, noise_hz = {500, 400}, noise_q = 0.3, noise_decay = 2, spread = 0.02}
// The company flees: a falling horn.
SND_DEFEAT :: ve.Audio_Sfx_Recipe{length = 1.6, attack = 0.1, tone_gain = 0.45, tone_wave = .Saw, tone_hz = {110, 73}, tone_decay = 0.9,
    noise_gain = 0.05, noise_hz = {300, 200}, noise_q = 0.3, noise_decay = 2, spread = 0.02}
// A blow turned by a shield or armour.
SND_CLANG :: ve.Audio_Sfx_Recipe{length = 0.4, attack = 0.001, tone_gain = 0.35, tone_wave = .Sine, tone_hz = {1250, 1150}, tone_decay = 12,
    noise_gain = 0.6, noise_hz = {3200, 2000}, noise_q = 0.4, noise_decay = 40, spread = 0.06}
// A cart or wall smashed.
SND_RUBBLE :: ve.Audio_Sfx_Recipe{length = 0.9, attack = 0.003, tone_gain = 0.6, tone_wave = .Sine, tone_hz = {80, 40}, tone_decay = 5,
    noise_gain = 1.5, noise_hz = {700, 140}, noise_q = 0.9, noise_decay = 3.5, spread = 0.1}

sound_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    sound_remember(g)
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_settings_apply_audio(g.menu.settings, &sfx.mixer) // the menu loaded the player's volumes first
    ve.game_sfx_add_recipe(&sfx, "march", SND_MARCH, variants = 3, gain = 0.45, gap = 0.12)
    ve.game_sfx_add_recipe(&sfx, "camp_day", SND_DRUM, variants = 2, gain = 0.25, gap = 0.2, bus = .Ui)
    ve.game_sfx_add(&sfx, "route", .Click, variants = 2, gain = 0.45, gap = 0.08, bus = .Ui)
    ve.game_sfx_add(&sfx, "hover", .Click, variants = 2, gain = 0.2, gap = 0.08, bus = .Ui)
    ve.game_sfx_add(&sfx, "toggle", .Click, variants = 1, gain = 0.4, gap = 0.08, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "refused", SND_KNOCK, variants = 1, gain = 0.45, gap = 0.15, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "arrive", SND_BELL, variants = 1, gain = 0.4, gap = 0.5)
    ve.game_sfx_add_recipe(&sfx, "ambush", SND_ALARM, variants = 1, gain = 0.55, gap = 1)
    ve.game_sfx_add(&sfx, "hungry", .Hurt, variants = 2, gain = 0.5, gap = 0.4)
    ve.game_sfx_add_recipe(&sfx, "coins", SND_COINS, variants = 3, gain = 0.45, gap = 0.08)
    ve.game_sfx_add_recipe(&sfx, "unpaid", SND_KNOCK, variants = 1, gain = 0.6, gap = 0.3)
    ve.game_sfx_add(&sfx, "deserted", .Death, variants = 1, gain = 0.45, gap = 0.3)
    ve.game_sfx_add_recipe(&sfx, "hire", SND_DRUM, variants = 2, gain = 0.55, gap = 0.15)
    ve.game_sfx_add(&sfx, "reward", .Pickup, variants = 1, gain = 0.45, gap = 0.4)
    ve.game_sfx_add_recipe(&sfx, "victory", SND_VICTORY, variants = 1, gain = 0.5, gap = 1, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "defeat", SND_DEFEAT, variants = 1, gain = 0.5, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "swing", .Swing, variants = 3, gain = 0.55, gap = 0.08)
    ve.game_sfx_add(&sfx, "hit", .Hit, variants = 3, gain = 0.6, gap = 0.05)
    ve.game_sfx_add_recipe(&sfx, "miss", SND_CLANG, variants = 3, gain = 0.4, gap = 0.05)
    ve.game_sfx_add(&sfx, "down", .Death, variants = 2, gain = 0.7, gap = 0.2)
    ve.game_sfx_add(&sfx, "blast", .Explosion, variants = 1, gain = 0.6, gap = 0.2)
    ve.game_sfx_add_recipe(&sfx, "rubble", SND_RUBBLE, variants = 1, gain = 0.55, gap = 0.15)
    ve.game_sfx_add_recipe(&sfx, "phase", SND_DRUM, variants = 2, gain = 0.35, gap = 0.15, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 7, bpm = 66, gain = 0.28)
}

@(private = "file")
sound_remember :: proc(g: ^Game) {
    w := &sound_watch
    c := &g.sim.c
    w.events, w.day, w.road_left = len(c.events), c.day, c.road_left
    w.route_end = len(c.route) > 0 ? c.route[len(c.route) - 1] : -1
    w.hover, w.auto = g.hover, g.auto
    w.fight_events = g.battle != nil ? len(g.battle.events) : 0
    w.battle = g.battle
    w.phase = g.battle_phase
}

sound_step :: proc(g: ^Game, dt: f32) {
    w := &sound_watch
    s := &g.sim
    c := &s.c
    in_ := &g.e.input
    // the campaign's own reports
    if w.events > len(c.events) { w.events = len(c.events) }
    got: bit_set[ve.Campaign_Event_Kind]
    for ev in c.events[w.events:] {
        got += {ev.kind}
        switch ev.kind {
        case .Arrived: ve.game_sfx_play(&sfx, "arrive")
        case .Encounter: ve.game_sfx_play(&sfx, "ambush")
        case .Hungry: ve.game_sfx_play(&sfx, "hungry")
        case .Paid, .Bought, .Sold: ve.game_sfx_play(&sfx, "coins")
        case .Unpaid: ve.game_sfx_play(&sfx, "unpaid")
        case .Deserted: ve.game_sfx_play(&sfx, "deserted")
        case .Hired: ve.game_sfx_play(&sfx, "hire"); ve.game_sfx_play(&sfx, "coins")
        case .Reward: ve.game_sfx_play(&sfx, "reward"); ve.game_sfx_play(&sfx, "coins")
        case .Battle: ve.game_sfx_play(&sfx, ev.value >= 0 ? "victory" : "defeat")
        }
    }
    // the march: a day on the road, a day in camp, a new route
    if c.day != w.day { ve.game_sfx_play(&sfx, c.road_left != w.road_left || ve.campaign_travelling(c) ? "march" : "camp_day") }
    route_end := len(c.route) > 0 ? c.route[len(c.route) - 1] : -1
    if route_end != w.route_end && route_end >= 0 { ve.game_sfx_play(&sfx, "route") }
    // the player's keys on the map (not while an ambush is being watched)
    if w.battle == nil && g.battle == nil {
        if g.hover != w.hover && g.hover >= 0 { ve.game_sfx_play(&sfx, "hover") }
        refused := false
        if ve.input_is_mouse_pressed(in_, 1) && g.hover >= 0 && route_end == w.route_end { refused = true }
        if ve.input_is_key_pressed(in_, .F) && .Bought not_in got { refused = true }
        if ve.input_is_key_pressed(in_, .H) && .Sold not_in got && c.cargo[.Hides] > 0 { refused = true }
        for i in 0 ..< 3 {
            if ve.input_is_key_pressed(in_, SDL.Scancode(int(SDL.Scancode.NUM1) + i)) && .Hired not_in got { refused = true }
        }
        if refused { ve.game_sfx_play(&sfx, "refused") }
    }
    if g.auto != w.auto { ve.game_sfx_play(&sfx, "toggle") }
    // the ambush being watched, phase by phase
    if g.battle != w.battle {
        if g.battle == nil { ve.game_sfx_play(&sfx, "toggle") }
        w.fight_events = g.battle != nil ? len(g.battle.events) : 0
    }
    if b := g.battle; b != nil {
        if w.fight_events > len(b.events) { w.fight_events = len(b.events) }
        for ev in b.events[w.fight_events:] {
            #partial switch ev.kind {
            case .Shot, .Reaction:
                ve.game_sfx_play(&sfx, "swing")
                ve.game_sfx_play(&sfx, ev.hit ? "hit" : "miss")
            case .Kill: ve.game_sfx_play(&sfx, "down")
            case .Blast: ve.game_sfx_play(&sfx, "blast")
            case .Cover_Broken: ve.game_sfx_play(&sfx, "rubble")
            }
        }
        if g.battle_phase != w.phase { ve.game_sfx_play(&sfx, "phase") }
    }
    sound_remember(g)
    ve.game_sfx_step(&sfx, dt)
}
