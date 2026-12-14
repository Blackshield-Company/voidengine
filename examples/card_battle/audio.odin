package card_battle

// Sound (engine game_sfx.odin): generated effects for what happens at the
// table (a card played, hits, block, heals, enemy turns, a foe falling,
// rewards, the end of the run) seen from one frame to the next, and a calm
// drone loop. Two hooks: sound_init once the window is up, sound_step once a
// frame. Headless runs never call them; without an audio device they do
// nothing. A settings page sets the volumes on sfx.mixer
// (ve.game_settings_apply_audio).

import ve "voidengine:core"

sfx: ve.Game_Sfx

// What the last frame looked like, to tell what changed since.
Sound_Seen :: struct {
    ready:    bool,
    seed:     u64,
    actions:  int,
    turn:     int,
    fight:    int,
    phase:    Phase,
    hp:       int,
    block:    int,
    foe_hp:   int,
    alive:    int,
    hover:    int,
    selected: int,
    target:   int,
    notices:  int,
}

sound_seen: Sound_Seen

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "hover", .Click, variants = 2, gain = 0.2, gap = 0.05, bus = .Ui)
    ve.game_sfx_add(&sfx, "pick", .Click, variants = 2, gain = 0.45, gap = 0.04, bus = .Ui)
    ve.game_sfx_add(&sfx, "aim", .Click, variants = 1, gain = 0.3, gap = 0.05, bus = .Ui)
    ve.game_sfx_add(&sfx, "card", .Swing, variants = 3, gain = 0.45, gap = 0.05)
    ve.game_sfx_add(&sfx, "hit", .Hit, variants = 3, gain = 0.65, gap = 0.05)
    ve.game_sfx_add(&sfx, "guard", .Beep, variants = 1, gain = 0.3, gap = 0.1)
    ve.game_sfx_add(&sfx, "heal", .Pickup, variants = 2, gain = 0.5, gap = 0.1)
    ve.game_sfx_add(&sfx, "hurt", .Hurt, variants = 2, gain = 0.85, gap = 0.2)
    ve.game_sfx_add(&sfx, "foe_down", .Death, variants = 2, gain = 0.7, gap = 0.15)
    ve.game_sfx_add(&sfx, "turn", .Beep, variants = 1, gain = 0.4, gap = 0.2, bus = .Ui)
    ve.game_sfx_add(&sfx, "notice", .Beep, variants = 1, gain = 0.3, gap = 0.2, bus = .Ui)
    ve.game_sfx_add(&sfx, "reward", .Power_Up, variants = 1, gain = 0.6, gap = 0.5, bus = .Ui)
    ve.game_sfx_add(&sfx, "take", .Pickup, variants = 1, gain = 0.6, gap = 0.2, bus = .Ui)
    ve.game_sfx_add(&sfx, "lost", .Death, variants = 1, gain = 0.8, gap = 1, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 11, bpm = 70, gain = 0.3)
}

sound_step :: proc(g: ^Game, dt: f32) {
    s := &g.sim
    p := &sound_seen
    foe_hp, alive := 0, 0
    for &en in s.enemies[:s.n_enemies] { foe_hp += en.hp; if en.alive { alive += 1 } }
    if p.ready {
        if g.seed != p.seed || s.actions < p.actions { // a new run
            ve.game_sfx_play(&sfx, "card")
        } else if s.fight != p.fight { // reward taken (or skipped): the next fight
            ve.game_sfx_play(&sfx, "take")
        } else if s.actions != p.actions {
            if s.turn == p.turn && s.phase == p.phase || s.phase == .Reward || s.phase == .Won { ve.game_sfx_play(&sfx, "card") }
            if foe_hp < p.foe_hp { ve.game_sfx_play(&sfx, "hit") }
            if alive < p.alive { ve.game_sfx_play(&sfx, "foe_down") }
            if s.block > p.block { ve.game_sfx_play(&sfx, "guard") }
            if s.hp > p.hp { ve.game_sfx_play(&sfx, "heal") }
            if s.hp < p.hp { ve.game_sfx_play(&sfx, "hurt") }
            if s.turn != p.turn && s.phase == .Player { ve.game_sfx_play(&sfx, "turn") }
            if s.phase != p.phase {
                #partial switch s.phase {
                case .Reward, .Won: ve.game_sfx_play(&sfx, "reward")
                case .Lost: ve.game_sfx_play(&sfx, "lost")
                }
            }
        }
        if g.selected != p.selected && g.selected >= 0 { ve.game_sfx_play(&sfx, "pick") }
        if g.hover != p.hover && g.hover >= 0 { ve.game_sfx_play(&sfx, "hover") }
        if g.target != p.target && g.target >= 0 && s.actions == p.actions { ve.game_sfx_play(&sfx, "aim") }
        if g.notices.count > p.notices { ve.game_sfx_play(&sfx, "notice") }
    }
    p^ = {ready = true, seed = g.seed, actions = s.actions, turn = s.turn, fight = s.fight, phase = s.phase, hp = s.hp, block = s.block,
        foe_hp = foe_hp, alive = alive, hover = g.hover, selected = g.selected, target = g.target, notices = g.notices.count}
    ve.game_sfx_step(&sfx, dt)
}
