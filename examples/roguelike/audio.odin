package roguelike

// Sound (engine game_sfx.odin): generated effects for the hero's turns and
// what the monsters do, and a modal drone music loop. Two hooks: sound_init
// once the window is up, sound_step at the start of each window frame. The
// game has no event list, so sound_step compares the state with the previous
// frame (heard): a command pressed on one frame is heard on the next. Headless
// runs and shots never call them; without an audio device they do nothing. A
// settings page sets the volumes on sfx.mixer (ve.game_settings_apply_audio).

import SDL "vendor:sdl2"
import ve "voidengine:core"

sfx: ve.Game_Sfx

// What sound_step saw last frame.
Sound_Seen :: struct {
    ready:      bool,
    seed:       u64,
    turns:      int,
    hero_turns: int,
    pos:        [2]int,
    hp, atk:    int,
    alive:      bool,
    foe_hp:     int, // all monsters' hp summed (only the hero hurts them)
    kills:      int,
    taken:      int,
    quaffs:     int,
    hunting:    int,
    move_key:   bool, // a move key was pressed (heard as a bump if no turn passed)
    quaff_key:  bool,
}

heard: Sound_Seen

FOOTSTEP :: ve.Audio_Sfx_Recipe{length = 0.07, attack = 0.002, tone_gain = 0.2, tone_wave = .Sine, tone_hz = {140, 90}, tone_decay = 35,
    noise_gain = 0.6, noise_hz = {1200, 700}, noise_q = 0.5, noise_decay = 50, spread = 0.15}
BUMP :: ve.Audio_Sfx_Recipe{length = 0.1, attack = 0.002, tone_gain = 0.5, tone_wave = .Sine, tone_hz = {90, 60}, tone_decay = 30,
    noise_gain = 0.3, noise_hz = {500, 300}, noise_q = 0.6, noise_decay = 40, spread = 0.08}
GULP :: ve.Audio_Sfx_Recipe{length = 0.35, attack = 0.01, tone_gain = 0.5, tone_wave = .Sine, tone_hz = {220, 520}, tone_decay = 4,
    noise_gain = 0.15, noise_hz = {800, 1600}, noise_q = 0.3, noise_decay = 8, spread = 0.06}
ALERT :: ve.Audio_Sfx_Recipe{length = 0.16, attack = 0.003, tone_gain = 0.35, tone_wave = .Square, tone_hz = {520, 700}, tone_decay = 8, spread = 0.04}

sound_init :: proc(e: ^ve.Engine) {
    heard = {}
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_settings_apply_audio((cast(^Window_Game)e.user_data).menu.settings, &sfx.mixer) // the menu loaded the player's volumes first
    ve.game_sfx_add_recipe(&sfx, "step", FOOTSTEP, variants = 4, gain = 0.3, gap = 0.05)
    ve.game_sfx_add_recipe(&sfx, "bump", BUMP, variants = 2, gain = 0.4, gap = 0.1)
    ve.game_sfx_add(&sfx, "swing", .Swing, variants = 3, gain = 0.45, gap = 0.05)
    ve.game_sfx_add(&sfx, "hit", .Hit, variants = 3, gain = 0.55, gap = 0.05)
    ve.game_sfx_add(&sfx, "kill", .Death, variants = 2, gain = 0.6, gap = 0.1)
    ve.game_sfx_add(&sfx, "hurt", .Hurt, variants = 2, gain = 0.8, gap = 0.12)
    ve.game_sfx_add(&sfx, "pickup", .Pickup, variants = 2, gain = 0.55, gap = 0.1)
    ve.game_sfx_add(&sfx, "blade", .Power_Up, variants = 1, gain = 0.6, gap = 0.3)
    ve.game_sfx_add_recipe(&sfx, "drink", GULP, variants = 2, gain = 0.55, gap = 0.15)
    ve.game_sfx_add_recipe(&sfx, "alert", ALERT, variants = 2, gain = 0.3, gap = 0.4)
    ve.game_sfx_add(&sfx, "hero_death", .Explosion, variants = 1, gain = 0.7, gap = 1)
    ve.game_sfx_add(&sfx, "wait", .Click, variants = 2, gain = 0.3, gap = 0.05, bus = .Ui)
    ve.game_sfx_add(&sfx, "denied", .Click, variants = 1, gain = 0.45, gap = 0.1, bus = .Ui)
    ve.game_sfx_add(&sfx, "save", .Beep, variants = 1, gain = 0.5, gap = 0.2, bus = .Ui)
    ve.game_sfx_add(&sfx, "new_run", .Power_Up, variants = 1, gain = 0.5, gap = 0.5, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 9, bpm = 60, gain = 0.3)
}

@(private = "file")
sound_look :: proc(g: ^Game) -> (h: Sound_Seen) {
    hero := g.actors[0]
    h = {ready = true, seed = g.seed, turns = g.turns, hero_turns = g.hero_turns, pos = hero.pos, hp = hero.hp, atk = hero.atk,
        alive = hero.alive, kills = g.kills, quaffs = g.quaffs}
    for a, i in g.actors {
        if i == 0 { continue }
        h.foe_hp += a.hp
        if a.alive && a.hunting { h.hunting += 1 }
    }
    for it in g.items { if it.taken { h.taken += 1 } }
    return
}

sound_step :: proc(e: ^ve.Engine, g: ^Game, dt: f32) {
    k :: proc(e: ^ve.Engine, s: SDL.Scancode) -> bool { return ve.input_is_key_pressed(&e.input, s) }
    now := sound_look(g)
    h := &heard
    if k(e, .F5) || k(e, .F9) { ve.game_sfx_play(&sfx, "save") }
    if h.ready && now.seed == h.seed && now.turns >= h.turns {
        acted := now.hero_turns > h.hero_turns
        if now.foe_hp < h.foe_hp { ve.game_sfx_play(&sfx, "swing"); ve.game_sfx_play(&sfx, "hit") }
        if now.kills > h.kills { ve.game_sfx_play(&sfx, "kill") }
        if now.hp < h.hp { ve.game_sfx_play(&sfx, "hurt") }
        if now.quaffs > h.quaffs { ve.game_sfx_play(&sfx, "drink") }
        if now.taken > h.taken { ve.game_sfx_play(&sfx, now.atk > h.atk ? "blade" : "pickup") }
        if now.pos != h.pos { ve.game_sfx_play(&sfx, "step") }
        if acted && now.pos == h.pos && now.foe_hp == h.foe_hp && now.quaffs == h.quaffs { ve.game_sfx_play(&sfx, "wait") }
        if !acted && h.move_key && now.alive { ve.game_sfx_play(&sfx, "bump") }
        if !acted && h.quaff_key && now.alive { ve.game_sfx_play(&sfx, "denied") }
        if now.hunting > h.hunting { ve.game_sfx_play(&sfx, "alert") }
        if h.alive && !now.alive { ve.game_sfx_play(&sfx, "hero_death") }
    } else if h.ready && now.seed != h.seed && !h.alive {
        ve.game_sfx_play(&sfx, "new_run") // Enter after a death: a new dungeon
    }
    // the keys pressed this frame, for the next frame (window.odin reads the same keys)
    now.move_key = false
    for s in ([?]SDL.Scancode{.LEFT, .RIGHT, .UP, .DOWN, .H, .J, .K, .L, .Y, .U, .B, .N, .KP_1, .KP_2, .KP_3, .KP_4, .KP_6, .KP_7, .KP_8, .KP_9}) {
        if k(e, s) { now.move_key = true }
    }
    now.quaff_key = k(e, .Q)
    h^ = now
    ve.game_sfx_step(&sfx, dt)
}
