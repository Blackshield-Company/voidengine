package fps_arena

// The scripted input check: a headless player goes through the real menus,
// bindings and rules. Each frame's InputState is built with the engine's
// input_script_* helpers from action names in CONTROLS, so the check uses the
// same keys, sticks and menu actions a person does:
//   Title (menu_confirm: Play) -> countdown -> the good pilot plays to a WIN
//   -> result screen (menu_confirm: Play again) -> the passive pilot stands
//   still until the bots win (a LOSS) -> result (menu_down, menu_confirm:
//   Title). The pilots are also used to stage --shot frames.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

CHECK_TARGET :: 3 // frags to win in the check (the game's rule with a smaller number)

// One frame of the good pilot: turn toward the nearest bot in sight and fire
// when on target; otherwise walk the nav path toward the nearest bot.
// Strafes a little in a fight.
pilot_good :: proc(p: ^Play, input: ^ve.InputState, path: ^[dynamic][2]int, path_t: ^int) {
    a := p.arena
    me := &a.bots[0]
    if me.dead_s > 0 { return }
    eye := eye_of(me)
    seen, near := -1, -1
    best_seen, best_near := f32(1e9), f32(1e9)
    for &v, j in a.bots {
        if j == 0 || v.dead_s > 0 { continue }
        chest := v.k.pos + {0, 1.2, 0}
        d := chest - eye
        l := linalg.length(d)
        if l < best_near { best_near, near = l, j }
        t, _, hit := ve.r3d_raycast(&a.world, eye, d / l, l, MASK)
        if (!hit || t >= l - 0.3) && l < best_seen { best_seen, seen = l, j }
    }
    turn :: proc(p: ^Play, input: ^ve.InputState, me: ^Fighter, d: [3]f32) -> (dyaw, dpitch: f32) {
        dyaw = wrap_angle(math.atan2(d.z, d.x) - me.yaw)
        dpitch = math.atan2(d.y, linalg.length([2]f32{d.x, d.z})) - me.pitch
        step := TURN_RATE * DT
        ve.input_script_axis(&p.controls, input, "turn_x", clamp(dyaw / step, -1, 1))
        ve.input_script_axis(&p.controls, input, "turn_y", clamp(-dpitch / step, -1, 1))
        return
    }
    if seen >= 0 {
        // in a fight the pilot aims with the mouse (look_x / look_y: radians per pixel), up to a fast flick
        v := &a.bots[seen]
        d := v.k.pos + {0, 1.15, 0} + v.k.vel * 0.05 - eye
        dyaw := wrap_angle(math.atan2(d.z, d.x) - me.yaw)
        dpitch := math.atan2(d.y, linalg.length([2]f32{d.x, d.z})) - me.pitch
        PX :: f32(0.0025)
        ve.input_script_mouse(input, i32(clamp(math.round(dyaw / PX), -48, 48)), i32(clamp(math.round(-dpitch / PX), -48, 48)))
        if abs(dyaw) < 0.04 && abs(dpitch) < 0.06 { ve.input_script_hold(&p.controls, input, "fire") }
        ve.input_script_hold(&p.controls, input, (a.steps / 50) % 2 == 0 ? "left" : "right")
        return
    }
    if near < 0 { return }
    if me.ammo < MAG / 2 && me.reload_s == 0 && a.steps % 2 == 0 { ve.input_script_hold(&p.controls, input, "reload") } // between fights
    // no one in sight: walk the A* path toward the nearest bot round the
    // cover with the left stick (move_x / move_y), facing the way it goes
    path_t^ -= 1
    if path_t^ <= 0 || len(path) == 0 {
        delete(path^)
        found: bool
        path^, found = ve.nav_find_path(&a.nav, open_cell(a, me.k.pos), open_cell(a, a.bots[near].k.pos), 4000)
        if !found { clear(path) }
        path_t^ = 10
    }
    next := len(path) > 0 ? path[min(len(path) - 1, 2)] : cell_of(a.bots[near].k.pos)
    to := [3]f32{f32(next.x) + 0.5 - me.k.pos.x, 0, f32(next.y) + 0.5 - me.k.pos.z}
    if l := linalg.length(to); l > 1e-3 {
        to /= l
        turn(p, input, me, to)
        ve.input_script_axis(&p.controls, input, "move_x", linalg.dot(to, right_of(me.yaw)))
        ve.input_script_axis(&p.controls, input, "move_y", linalg.dot(to, fwd_of(me.yaw)))
    }
}

// The nav cell under p, or the nearest open one (a capsule pressed against
// cover stands in a cell the nav grid marks blocked).
open_cell :: proc(a: ^Arena, p: [3]f32) -> [2]int {
    c := cell_of(p)
    if ve.nav_cost(&a.nav, c) != ve.NAV_BLOCKED { return c }
    best, best_d := c, f32(1e9)
    for dz in -2 ..= 2 {
        for dx in -2 ..= 2 {
            q := c + {dx, dz}
            if q.x < 0 || q.y < 0 || q.x >= SIZE || q.y >= SIZE || ve.nav_cost(&a.nav, q) == ve.NAV_BLOCKED { continue }
            d := linalg.length([2]f32{f32(q.x) + 0.5 - p.x, f32(q.y) + 0.5 - p.z})
            if d < best_d { best, best_d = q, d }
        }
    }
    return best
}

Check :: struct {
    ok:        bool,
    why:       string,
    outcomes:  [dynamic]ve.Game_Outcome,
    restarts:  int,
    titles:    int, // result -> Title
    frames:    int,
    hash:      u64,
    win_frags, lose_best: int,
    misplaced: int,
    hurts, hurt_rumbles: int, // steps the player was hit, and the rumbles they asked for (no pad: counted)
    rumbles:   int,
}

input_check :: proc(seed: u64) -> (c: Check) {
    p: Play
    play_init(&p, seed, false, CHECK_TARGET)
    defer play_destroy(&p)
    ve.game_menu_open(&p.menu, .Title)
    input: ve.InputState
    path: [dynamic][2]int
    defer delete(path)
    path_t := 0
    result_frames := 0
    title_frames := 0
    MAX_FRAMES :: 60 * 60 * 12
    for f in 0 ..< MAX_FRAMES {
        c.frames = f
        ve.input_script_frame(&input)
        switch {
        case p.menu.open:
            // the Title page: release, then menu_confirm (Play)
            if p.flow.rounds == 2 { break } // back on Title after both rounds: done
            title_frames += 1
            if title_frames % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
        case p.result.open:
            result_frames += 1
            if p.flow.losses == 0 { // after the win: Play again
                if result_frames == 2 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
            } else { // after the loss: down to Title, confirm
                if result_frames == 2 { ve.input_script_hold(&p.controls, &input, "menu_down") }
                if result_frames == 4 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
            }
        case p.flow.state == .Play:
            result_frames = 0
            if p.flow.wins == 0 { pilot_good(&p, &input, &path, &path_t) } // then the passive pilot: nothing held
        }
        fr := play_frame(&p, &input, DT)
        if p.result.open == false && result_frames > 0 && p.flow.state == .Title { c.titles += 1; result_frames = 0 }
        if fr.step {
            step(p.arena, player_input(&p.controls, &input, DT))
            ev := p.arena.events
            n := p.haptics.count
            play_rumble(&p, &input, ev)
            if .Hurt in ev || .Died in ev {
                c.hurts += 1
                if p.haptics.count == n + 1 && p.haptics.last_low >= 0.7 * 0.8 - 0.001 { c.hurt_rumbles += 1 }
            }
            c.misplaced += misplaced(p.arena)
            o := play_after_step(&p)
            if o != .None {
                append(&c.outcomes, o)
                if o == .Win { c.win_frags = p.arena.bots[0].frags }
                if o == .Lose { c.lose_best = p.arena.bots[best_bot(p.arena)].frags }
                c.hash = c.hash * 31 + arena_hash(p.arena)
            }
        }
        if p.flow.state == .Title && p.flow.rounds == 2 { break }
        free_all(context.temp_allocator)
    }
    c.restarts = p.restarts
    c.rumbles = p.haptics.count
    switch {
    case len(c.outcomes) != 2: c.why = fmt.tprintf("%d rounds ended in %d frames", len(c.outcomes), c.frames)
    case c.outcomes[0] != .Win: c.why = "the good pilot did not win"
    case c.outcomes[1] != .Lose: c.why = "the passive pilot did not lose"
    case p.flow.wins != 1 || p.flow.losses != 1: c.why = "flow counters"
    case c.restarts != 1: c.why = "no Play again"
    case p.flow.state != .Title || c.titles != 1: c.why = "result screen did not go back to Title"
    case c.misplaced > 0: c.why = "a fighter inside a box or outside"
    case c.hurts == 0 || c.hurt_rumbles != c.hurts: c.why = fmt.tprintf("hits on the player %d, rumbles for them %d", c.hurts, c.hurt_rumbles)
    case: c.ok = true
    }
    return
}

// Stage a moment for a shot: the good (or passive) pilot plays a round from
// the start for `seconds`, or to its end when to_end is set.
stage :: proc(p: ^Play, good: bool, seconds: f32, to_end := false) {
    round_start(p)
    p.flow.state, p.flow.countdown = .Play, 0
    input: ve.InputState
    path: [dynamic][2]int
    defer delete(path)
    path_t := 0
    for i := 0; i < int(60 * 60 * 30); i += 1 {
        if !to_end && f32(i) * DT >= seconds { break }
        ve.input_script_frame(&input)
        if good { pilot_good(p, &input, &path, &path_t) }
        step(p.arena, player_input(&p.controls, &input, DT))
        if to_end && play_after_step(p) != .None { break }
        free_all(context.temp_allocator)
    }
}
