package puzzle

// Sound (engine game_sfx.odin): generated effects for what happens on the
// board (a gem picked, a swap, a match, a cascade, a swap that makes no match
// and snaps back, a reshuffle, score milestones) seen from one frame to the
// next, and a calm drone loop. Two hooks: sound_init once the window is up,
// sound_step once a frame. Headless runs never call them; without an audio
// device they do nothing. A settings page sets the volumes on sfx.mixer
// (ve.game_settings_apply_audio).

import ve "voidengine:core"

sfx: ve.Game_Sfx

SOUND_MILESTONE :: 1000 // points between two milestone chimes

// What the last frame looked like, to tell what changed since.
Sound_Seen :: struct {
    ready:    bool,
    picked:   bool,
    pick:     Vec2i,
    swapping: bool,
    score:    i32,
    board:    u64,
}

sound_seen: Sound_Seen

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "pick", .Click, variants = 2, gain = 0.45, gap = 0.04, bus = .Ui)
    ve.game_sfx_add(&sfx, "drop", .Click, variants = 1, gain = 0.25, gap = 0.04, bus = .Ui)
    ve.game_sfx_add(&sfx, "swap", .Swing, variants = 2, gain = 0.4, gap = 0.05)
    ve.game_sfx_add(&sfx, "no_match", .Hurt, variants = 1, gain = 0.3, gap = 0.2)
    ve.game_sfx_add(&sfx, "match", .Pickup, variants = 3, gain = 0.55, gap = 0.06)
    ve.game_sfx_add(&sfx, "cascade", .Power_Up, variants = 2, gain = 0.45, gap = 0.12)
    ve.game_sfx_add(&sfx, "shuffle", .Swing, variants = 1, gain = 0.5, gap = 0.3)
    ve.game_sfx_add(&sfx, "milestone", .Power_Up, variants = 1, gain = 0.7, gap = 0.5, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 13, bpm = 76, gain = 0.3)
}

sound_step :: proc(game: ^puzzle_game, dt: f32) {
    p := &sound_seen
    pick, picked := game.selected.?
    swapping := game.swap_a != nil
    board := u64(14695981039346656037)
    for row in game.grid { for gem in row { board = (board ~ u64(gem.color)) * 1099511628211 } }
    if p.ready {
        if picked && (!p.picked || pick != p.pick) { ve.game_sfx_play(&sfx, "pick") }
        if !picked && p.picked && !swapping { ve.game_sfx_play(&sfx, "drop") }
        if swapping && !p.swapping { ve.game_sfx_play(&sfx, "swap") }
        swap_done := p.swapping && !swapping
        if game.score > p.score {
            ve.game_sfx_play(&sfx, game.combo > 2 ? "cascade" : "match")
            if game.score / SOUND_MILESTONE > p.score / SOUND_MILESTONE { ve.game_sfx_play(&sfx, "milestone") }
        } else if swap_done {
            ve.game_sfx_play(&sfx, "no_match")
        } else if board != p.board && !swapping {
            ve.game_sfx_play(&sfx, "shuffle")
        }
    }
    p^ = {ready = true, picked = picked, pick = pick, swapping = swapping, score = game.score, board = board}
    ve.game_sfx_step(&sfx, dt)
}
