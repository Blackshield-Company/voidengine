package crpg3d

// Sound (engine game_sfx.odin): generated effects for what the simulation
// exposes (counters, log, dialogue runner, encounter mode, initiative) compared
// with the last frame: footsteps while the party walks, move orders and member
// selection, dialogue lines and choices, d20 checks passed or failed, loot,
// the bandits spotting the party, turn changes, swings and bow shots, hits,
// misses on armour, criticals, heals, someone falling, and the fight won or
// lost; plus a modal drone. Two hooks in render.odin: sound_init once the
// window is up, sound_step once a frame. Headless runs and shots never call
// them; without an audio device they do nothing. A settings page sets the
// volumes on sfx.mixer (ve.game_settings_apply_audio).

import "core:strings"
import "core:math/linalg"
import ve "voidengine:core"

sfx: ve.Game_Sfx

// What the last frame looked like, to spot changes.
Sound_Watch :: struct {
    log:      int,
    attacks, hits, crits, heals, checks, passes: int,
    talking:  bool,
    lines, chosen: int,
    mode:     ve.Encounter_Mode,
    turn:     [2]int, // initiative current, round
    selected: [ve.PARTY_MAX]bool,
    target:   [3]f32, // the leader's move order
    has_target: bool,
    pos:      [dynamic][3]f32,
    done:     int,
}

sound_watch: Sound_Watch

// Boots on packed earth.
SND_STEP :: ve.Audio_Sfx_Recipe{length = 0.18, attack = 0.004, tone_gain = 0.4, tone_wave = .Sine, tone_hz = {95, 60}, tone_decay = 30,
    noise_gain = 1.2, noise_hz = {340, 130}, noise_q = 0.7, noise_decay = 25, spread = 0.12}
// A bowstring: a dull twang and the arrow's hiss.
SND_BOW :: ve.Audio_Sfx_Recipe{length = 0.35, attack = 0.002, tone_gain = 0.4, tone_wave = .Triangle, tone_hz = {180, 140}, tone_decay = 18,
    noise_gain = 0.7, noise_hz = {2500, 800}, noise_q = 0.5, noise_decay = 10, spread = 0.08}
// A blow turned by armour.
SND_CLANG :: ve.Audio_Sfx_Recipe{length = 0.4, attack = 0.001, tone_gain = 0.35, tone_wave = .Sine, tone_hz = {1250, 1150}, tone_decay = 12,
    noise_gain = 0.6, noise_hz = {3200, 2000}, noise_q = 0.4, noise_decay = 40, spread = 0.06}
// A prayer's warmth: a soft rising swell.
SND_HEAL :: ve.Audio_Sfx_Recipe{length = 0.9, attack = 0.15, tone_gain = 0.35, tone_wave = .Triangle, tone_hz = {294, 440}, tone_decay = 1.6,
    noise_gain = 0.05, noise_hz = {2000, 3000}, noise_q = 0.3, noise_decay = 3, spread = 0.03}
// A page turned: a new line of dialogue.
SND_PAGE :: ve.Audio_Sfx_Recipe{length = 0.14, attack = 0.01, tone_gain = 0, tone_wave = .Sine, tone_hz = {100, 100},
    noise_gain = 0.6, noise_hz = {3500, 2200}, noise_q = 0.4, noise_decay = 18, spread = 0.1}
// Dice in a cup.
SND_DICE :: ve.Audio_Sfx_Recipe{length = 0.25, attack = 0.002, tone_gain = 0.15, tone_wave = .Square, tone_hz = {700, 520}, tone_decay = 25,
    noise_gain = 0.9, noise_hz = {4500, 2500}, noise_q = 0.3, noise_decay = 14, spread = 0.1}
// A check passed: a plucked string, rising.
SND_PASS :: ve.Audio_Sfx_Recipe{length = 0.5, attack = 0.003, tone_gain = 0.45, tone_wave = .Triangle, tone_hz = {392, 587}, tone_decay = 5,
    spread = 0.02}
// A check failed: a dull falling knock.
SND_FAIL :: ve.Audio_Sfx_Recipe{length = 0.45, attack = 0.003, tone_gain = 0.55, tone_wave = .Sine, tone_hz = {180, 90}, tone_decay = 7,
    noise_gain = 0.4, noise_hz = {500, 200}, noise_q = 0.6, noise_decay = 15, spread = 0.03}
// A war drum: the next combatant's turn.
SND_DRUM :: ve.Audio_Sfx_Recipe{length = 0.35, attack = 0.002, tone_gain = 0.8, tone_wave = .Sine, tone_hz = {95, 60}, tone_decay = 9,
    noise_gain = 0.5, noise_hz = {400, 150}, noise_q = 0.7, noise_decay = 20, spread = 0.04}
// A low horn: the bandits have spotted the party.
SND_ALARM :: ve.Audio_Sfx_Recipe{length = 1.1, attack = 0.06, tone_gain = 0.45, tone_wave = .Saw, tone_hz = {110, 104}, tone_decay = 1.2,
    noise_gain = 0.05, noise_hz = {400, 300}, noise_q = 0.3, noise_decay = 3, spread = 0.02}
// The road is clear / the quest is done: a rising horn.
SND_VICTORY :: ve.Audio_Sfx_Recipe{length = 1.6, attack = 0.1, tone_gain = 0.45, tone_wave = .Triangle, tone_hz = {147, 220}, tone_decay = 0.8,
    noise_gain = 0.05, noise_hz = {500, 400}, noise_q = 0.3, noise_decay = 2, spread = 0.02}
// The party has fallen: a falling horn.
SND_DEFEAT :: ve.Audio_Sfx_Recipe{length = 1.6, attack = 0.1, tone_gain = 0.45, tone_wave = .Saw, tone_hz = {110, 73}, tone_decay = 0.9,
    noise_gain = 0.05, noise_hz = {300, 200}, noise_q = 0.3, noise_decay = 2, spread = 0.02}

sound_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    sound_remember(&g.sim)
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_settings_apply_audio(g.menu.settings, &sfx.mixer) // the menu loaded the player's volumes first
    ve.game_sfx_add(&sfx, "swing", .Swing, variants = 3, gain = 0.6, gap = 0.08)
    ve.game_sfx_add_recipe(&sfx, "bow", SND_BOW, variants = 2, gain = 0.55, gap = 0.08)
    ve.game_sfx_add(&sfx, "hit", .Hit, variants = 3, gain = 0.65, gap = 0.05)
    ve.game_sfx_add(&sfx, "crit", .Hurt, variants = 2, gain = 0.8, gap = 0.1)
    ve.game_sfx_add_recipe(&sfx, "miss", SND_CLANG, variants = 3, gain = 0.4, gap = 0.05)
    ve.game_sfx_add(&sfx, "down", .Death, variants = 2, gain = 0.75, gap = 0.2)
    ve.game_sfx_add_recipe(&sfx, "heal", SND_HEAL, variants = 1, gain = 0.5, gap = 0.2)
    ve.game_sfx_add_recipe(&sfx, "step", SND_STEP, variants = 3, gain = 0.5, gap = 0.12)
    ve.game_sfx_add_recipe(&sfx, "walk", SND_STEP, variants = 3, gain = 0.25, gap = 0.42)
    ve.game_sfx_add(&sfx, "order", .Click, variants = 2, gain = 0.35, gap = 0.05, bus = .Ui)
    ve.game_sfx_add(&sfx, "select", .Click, variants = 2, gain = 0.45, gap = 0.05, bus = .Ui)
    ve.game_sfx_add(&sfx, "pause", .Click, variants = 1, gain = 0.4, gap = 0.1, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "line", SND_PAGE, variants = 3, gain = 0.4, gap = 0.08, bus = .Ui)
    ve.game_sfx_add(&sfx, "choice", .Click, variants = 2, gain = 0.5, gap = 0.08, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "dice", SND_DICE, variants = 2, gain = 0.5, gap = 0.1, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "pass", SND_PASS, variants = 1, gain = 0.5, gap = 0.2, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "fail", SND_FAIL, variants = 1, gain = 0.55, gap = 0.2, bus = .Ui)
    ve.game_sfx_add(&sfx, "loot", .Pickup, variants = 1, gain = 0.45, gap = 0.3)
    ve.game_sfx_add_recipe(&sfx, "alarm", SND_ALARM, variants = 1, gain = 0.5, gap = 1)
    ve.game_sfx_add_recipe(&sfx, "turn", SND_DRUM, variants = 2, gain = 0.4, gap = 0.15, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "victory", SND_VICTORY, variants = 1, gain = 0.5, gap = 1, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "defeat", SND_DEFEAT, variants = 1, gain = 0.5, gap = 1, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 2, bpm = 60, gain = 0.28)
}

@(private = "file")
sound_remember :: proc(s: ^Sim) {
    w := &sound_watch
    w.log = len(s.log)
    w.attacks, w.hits, w.crits, w.heals, w.checks, w.passes = s.attacks, s.hits, s.crits, s.heals, s.checks, s.passes
    w.talking, w.lines, w.chosen = s.talking, s.talk.lines, s.talk.chosen
    w.mode = s.enc.mode
    w.turn = {s.init.current, s.init.round}
    w.selected = s.party.selected
    l := leader(s)
    w.target, w.has_target = l.agent.target, l.agent.has_target
    if len(w.pos) != len(s.actors) { resize(&w.pos, len(s.actors)) }
    for a, i in s.actors { w.pos[i] = a.agent.pos }
    w.done = s.flags[.Done]
}

sound_step :: proc(g: ^Game, dt: f32) {
    w := &sound_watch
    s := &g.sim
    if len(w.pos) != len(s.actors) { sound_remember(s) }
    // the log: who swung (sword or bow), who fell, what was found
    if w.log > len(s.log) { w.log = len(s.log) }
    ranged := false
    for line in s.log[w.log:] {
        if i := strings.index(line, " attacks "); i > 0 {
            for a in s.actors { if a.name == line[:i] && a.range > REACH { ranged = true } }
        }
        if strings.has_suffix(line, " falls") { ve.game_sfx_play(&sfx, "down") }
        if strings.contains(line, "takes a ") { ve.game_sfx_play(&sfx, "loot") }
    }
    // attacks, outcomes, heals
    if s.attacks > w.attacks {
        ve.game_sfx_play(&sfx, ranged ? "bow" : "swing")
        if s.hits > w.hits { ve.game_sfx_play(&sfx, "hit") } else { ve.game_sfx_play(&sfx, "miss") }
        if s.crits > w.crits { ve.game_sfx_play(&sfx, "crit") }
    }
    if s.heals > w.heals { ve.game_sfx_play(&sfx, "heal") }
    // d20 checks
    if s.checks > w.checks {
        ve.game_sfx_play(&sfx, "dice")
        ve.game_sfx_play(&sfx, s.passes > w.passes ? "pass" : "fail")
    }
    // dialogue: a new conversation starts its line count again
    if s.talking && !w.talking { w.lines, w.chosen = 0, 0 }
    if s.talking {
        if s.talk.chosen > w.chosen { ve.game_sfx_play(&sfx, "choice") }
        if s.talk.lines > w.lines { ve.game_sfx_play(&sfx, "line") }
    }
    // the encounter: spotted, won, lost, paused
    if s.enc.mode != w.mode {
        switch {
        case s.enc.mode == .Turns: ve.game_sfx_play(&sfx, "alarm")
        case w.mode == .Turns: ve.game_sfx_play(&sfx, hostiles_left(s) == 0 ? "victory" : "defeat")
        case: ve.game_sfx_play(&sfx, "pause")
        }
    } else if s.enc.mode == .Turns && (s.init.current != w.turn[0] || s.init.round != w.turn[1]) {
        ve.game_sfx_play(&sfx, "turn")
    }
    if s.flags[.Done] != w.done && s.flags[.Done] == 1 { ve.game_sfx_play(&sfx, "victory") }
    // the player's own orders
    if s.party.selected != w.selected { ve.game_sfx_play(&sfx, "select") }
    l := leader(s)
    if l.agent.has_target && (!w.has_target || linalg.length(l.agent.target - w.target) > 0.3) { ve.game_sfx_play(&sfx, "order") }
    // movement: a turn's move lands at once; walking makes steady footsteps
    if s.enc.mode == .Turns {
        for a, i in s.actors {
            if a.alive && linalg.length(a.agent.pos - w.pos[i]) > 0.05 { ve.game_sfx_play(&sfx, "step") }
        }
    } else if s.enc.mode == .Explore && linalg.length(l.agent.vel.xz) > 0.6 {
        ve.game_sfx_play(&sfx, "walk")
    }
    sound_remember(s)
    ve.game_sfx_step(&sfx, dt)
}
