package tactics

// Sound (engine game_sfx.odin): generated effects for what the battle reports
// (Sim.events after each action, plus selection and phase changes seen from
// one frame to the next) and a calm drone loop. Two hooks: sound_init once the
// window is up, sound_step once a frame. Headless runs never call them;
// without an audio device they do nothing. A settings page sets the volumes
// on sfx.mixer (ve.game_settings_apply_audio).

import ve "voidengine:core"

sfx: ve.Game_Sfx

// What the last frame looked like, to tell what changed since.
Sound_Seen :: struct {
    ready:    bool,
    actions:  int,
    team:     int,
    round:    int,
    selected: int,
    moved_to: [2]int,
    winner:   int,
}

sound_seen: Sound_Seen

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "select", .Click, variants = 2, gain = 0.45, gap = 0.04, bus = .Ui)
    ve.game_sfx_add(&sfx, "plan", .Click, variants = 2, gain = 0.3, gap = 0.04, bus = .Ui)
    ve.game_sfx_add(&sfx, "step", .Swing, variants = 3, gain = 0.35, gap = 0.08)
    ve.game_sfx_add(&sfx, "wait", .Beep, variants = 1, gain = 0.25, gap = 0.1, bus = .Ui)
    ve.game_sfx_add(&sfx, "strike", .Hit, variants = 3, gain = 0.6, gap = 0.05)
    ve.game_sfx_add(&sfx, "wounded", .Hurt, variants = 2, gain = 0.7, gap = 0.1)
    ve.game_sfx_add(&sfx, "counter", .Hit, variants = 2, gain = 0.4, gap = 0.05)
    ve.game_sfx_add(&sfx, "fall", .Death, variants = 2, gain = 0.7, gap = 0.15)
    ve.game_sfx_add(&sfx, "phase", .Beep, variants = 1, gain = 0.4, gap = 0.2, bus = .Ui)
    ve.game_sfx_add(&sfx, "victory", .Power_Up, variants = 1, gain = 0.7, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "defeat", .Death, variants = 1, gain = 0.8, gap = 1, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 5, bpm = 66, gain = 0.3)
}

sound_step :: proc(g: ^Game, dt: f32) {
    s := &g.sim
    p := &sound_seen
    if p.ready {
        if g.selected != p.selected && g.selected >= 0 { ve.game_sfx_play(&sfx, "select") }
        if g.moved_to != p.moved_to && g.moved_to.x >= 0 { ve.game_sfx_play(&sfx, "plan") }
        if s.actions != p.actions {
            blue := s.last.unit >= 0 && s.last.unit < len(s.units) && s.units[s.last.unit].team == 0
            if .Moved in s.events { ve.game_sfx_play(&sfx, "step") }
            if .Attack in s.events { ve.game_sfx_play(&sfx, blue ? "strike" : "wounded") }
            if .Counter in s.events { ve.game_sfx_play(&sfx, "counter") }
            if .Unit_Down in s.events { ve.game_sfx_play(&sfx, "fall") }
            if s.events & {.Moved, .Attack} == {} { ve.game_sfx_play(&sfx, "wait") }
        }
        if s.winner >= 0 && p.winner < 0 {
            ve.game_sfx_play(&sfx, s.winner == 0 ? "victory" : "defeat")
        } else if s.turn.team != p.team || s.turn.round != p.round {
            ve.game_sfx_play(&sfx, "phase")
        }
    }
    p^ = {ready = true, actions = s.actions, team = s.turn.team, round = s.turn.round, selected = g.selected, moved_to = g.moved_to, winner = s.winner}
    ve.game_sfx_step(&sfx, dt)
}
