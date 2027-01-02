package visual_novel

// Sound (engine game_sfx.odin): generated effects for what the story runner
// does (the typewriter, a new line, a menu, a choice, a scene change, thunder,
// the ending) seen from one frame to the next, and a calm drone loop. Two
// hooks: sound_init once the window is up, sound_step once a frame. Headless
// runs never call them; without an audio device they do nothing. A settings
// page sets the volumes on sfx.mixer (ve.game_settings_apply_audio).

import ve "voidengine:core"

sfx: ve.Game_Sfx

// What the last frame looked like, to tell what changed since.
Sound_Seen :: struct {
    ready:   bool,
    state:   ve.Dialogue_State,
    lines:   int,
    chosen:  int,
    shown:   f32,
    pick:    int,
    bg:      string,
    flash:   f32,
    backlog: bool,
    notices: int,
}

sound_seen: Sound_Seen

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "type", .Click, variants = 3, gain = 0.2, gap = 0.07, bus = .Ui)
    ve.game_sfx_add(&sfx, "line", .Click, variants = 2, gain = 0.45, gap = 0.05, bus = .Ui)
    ve.game_sfx_add(&sfx, "finish", .Click, variants = 1, gain = 0.3, gap = 0.05, bus = .Ui)
    ve.game_sfx_add(&sfx, "menu", .Beep, variants = 1, gain = 0.3, gap = 0.2, bus = .Ui)
    ve.game_sfx_add(&sfx, "cursor", .Click, variants = 2, gain = 0.35, gap = 0.04, bus = .Ui)
    ve.game_sfx_add(&sfx, "choose", .Pickup, variants = 2, gain = 0.55, gap = 0.1, bus = .Ui)
    ve.game_sfx_add(&sfx, "scene", .Swing, variants = 2, gain = 0.4, gap = 0.3)
    ve.game_sfx_add(&sfx, "thunder", .Explosion, variants = 2, gain = 0.7, gap = 0.5)
    ve.game_sfx_add(&sfx, "page", .Swing, variants = 1, gain = 0.25, gap = 0.1, bus = .Ui)
    ve.game_sfx_add(&sfx, "notice", .Beep, variants = 1, gain = 0.35, gap = 0.2, bus = .Ui)
    ve.game_sfx_add(&sfx, "ending", .Power_Up, variants = 1, gain = 0.6, gap = 1, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 7, bpm = 60, gain = 0.3)
}

sound_step :: proc(g: ^Game, dt: f32) {
    r := &g.run
    p := &sound_seen
    state := ve.dialogue_state(r)
    if p.ready {
        new_line := r.lines != p.lines
        if g.flash > p.flash + 0.05 { ve.game_sfx_play(&sfx, "thunder") }
        if r.bg != p.bg { ve.game_sfx_play(&sfx, "scene") }
        if r.chosen != p.chosen { ve.game_sfx_play(&sfx, "choose") }
        if new_line && r.chosen == p.chosen { ve.game_sfx_play(&sfx, "line") }
        if state == .Line && !new_line {
            grown := r.shown - p.shown
            if grown > 3 { ve.game_sfx_play(&sfx, "finish") } else if grown > 0 { ve.game_sfx_play(&sfx, "type") }
        }
        if state == .Choice && p.state != .Choice { ve.game_sfx_play(&sfx, "menu") }
        if state == .Choice && p.state == .Choice && g.pick != p.pick { ve.game_sfx_play(&sfx, "cursor") }
        if g.backlog != p.backlog { ve.game_sfx_play(&sfx, "page") }
        if g.notices.count > p.notices { ve.game_sfx_play(&sfx, "notice") }
        if state == .End && p.state != .End { ve.game_sfx_play(&sfx, "ending") }
    }
    p^ = {ready = true, state = state, lines = r.lines, chosen = r.chosen, shown = r.shown, pick = g.pick, bg = r.bg, flash = g.flash, backlog = g.backlog, notices = g.notices.count}
    ve.game_sfx_step(&sfx, dt)
}
