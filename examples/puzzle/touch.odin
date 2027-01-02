package puzzle

// Touch play (engine input_touch.odin): tap a gem then its neighbour, swipe
// a gem into its neighbour, or drag it there slowly; a long press shows the
// best swap. Settings > Touch controls On makes the mouse act as a finger
// (so swipes work with a mouse too); real touch screens work in any mode, and
// the clicks SDL makes from them are skipped so a tap does not count twice.
//
// touch_check (run by --seed) plays the same seeded game as the autopilot
// with synthetic finger events (SDL finger events through the engine's event
// path, and mouse events with the mouse as a finger): swipes, tap-tap, slow
// drags; a long press for the hint, a swipe that makes no match (reverted),
// a pinch, taps off the board and a swipe off its edge (all ignored). The
// board must end identical to the autopilot's.

import "core:fmt"
import SDL "vendor:sdl2"
import engine "voidengine:core"

Touch_Intent_Kind :: enum u8 { Pick, Swap, Select, Hint }

Touch_Intent :: struct {
    kind: Touch_Intent_Kind,
    a, b: Vec2i,
}

puzzle_touch_screen :: proc(e: ^engine.Engine) {
    engine.input_touch_set_screen(&e.input.touch, {f32(e.config.width), f32(e.config.height)})
    e.input.touch.from_mouse = puzzle_menu.settings.touch_controls == .On
}

// The board moves this frame's gestures ask for (temp allocated).
puzzle_touch_intents :: proc(game: ^puzzle_game, t: ^engine.Input_Touch) -> []Touch_Intent {
    out := make([dynamic]Touch_Intent, 0, 4, context.temp_allocator)
    gs := engine.input_touch_gestures(t)
    swiped :: proc(gs: []engine.Touch_Gesture, id: i64) -> bool {
        for g in gs { if g.kind == .Swipe && g.finger == id { return true } }
        return false
    }
    neighbour :: proc(a: Vec2i, d: [2]f32) -> (Vec2i, bool) {
        b := a
        if abs32(d.x) >= abs32(d.y) { b.x += d.x > 0 ? 1 : -1 } else { b.y += d.y > 0 ? 1 : -1 }
        return b, b.x >= 0 && b.y >= 0 && b.x < GRID_SIZE && b.y < GRID_SIZE
    }
    for g in gs {
        #partial switch g.kind {
        case .Tap:
            if c, ok := cell_at(g.pos); ok { append(&out, Touch_Intent{kind = .Pick, a = c}) }
        case .Drag_Begin:
            if c, ok := cell_at(g.start); ok { append(&out, Touch_Intent{kind = .Select, a = c}) }
        case .Swipe:
            a, ok := cell_at(g.start)
            if !ok { continue }
            if b, in_grid := neighbour(a, {f32(g.dir.x), f32(g.dir.y)}); in_grid { append(&out, Touch_Intent{kind = .Swap, a = a, b = b}) }
        case .Drag_End:
            // a slow drag: past half a cell it swaps with that neighbour
            if swiped(gs, g.finger) || max(abs32(g.delta.x), abs32(g.delta.y)) < CELL_SIZE * 0.5 { continue }
            a, ok := cell_at(g.start)
            if !ok { continue }
            if b, in_grid := neighbour(a, g.delta); in_grid { append(&out, Touch_Intent{kind = .Swap, a = a, b = b}) }
        case .Long_Press:
            if n, mv := best_move(game); n > 0 { append(&out, Touch_Intent{kind = .Hint, a = mv[0], b = mv[1]}) }
        }
    }
    return out[:]
}

// The finger on the board, for the overlay (a ring under it and a trail).
puzzle_touch_follow :: proc(game: ^puzzle_game, t: ^engine.Input_Touch) {
    game.finger_on = false
    for f in t.fingers {
        if !f.down || f.claimed { continue }
        game.finger_on, game.finger_from, game.finger_at = true, f.start, f.pos
        break
    }
}

abs32 :: proc(x: f32) -> f32 { return x < 0 ? -x : x }

// The hint and the finger, over the board (between ui_hud_begin and ui_end).
puzzle_touch_draw :: proc(ui: ^engine.Ui, game: ^puzzle_game, w, h: f32) {
    if game.touch_help {
        help := "tap, swipe or drag a gem into its neighbour  -  hold for a hint"
        engine.ui_text_scaled(ui, (w - engine.ui_text_size(ui, help, 1).x) / 2, h - 70, help, {200, 190, 220, 255}, 1)
    }
    if game.hint_t > 0 {
        a := u8(min(i32(game.hint_t * 200), 220))
        for c in game.hint {
            engine.ui_ring(ui, cell_centre(c), CELL_SIZE * 0.52, 4, {255, 240, 160, a})
        }
    }
    if !game.finger_on { return }
    from, at := game.finger_from, game.finger_at
    steps := 10
    for i in 0 ..< steps {
        k := f32(i) / f32(steps)
        engine.ui_disc(ui, from + (at - from) * k, 3 + 5 * k, {255, 255, 255, u8(40 + 100 * k)})
    }
    engine.ui_disc(ui, at, 26, {255, 255, 255, 60})
    engine.ui_ring(ui, at, 30, 3, {255, 255, 255, 200})
}

// ---------------------------------------------------------------------------
// The scripted touch check
// ---------------------------------------------------------------------------

Touch_Run :: struct {
    game:     ^puzzle_game,
    input:    ^engine.InputState,
    ms:       u32,
    intents:  [dynamic]Touch_Intent,
    gestures: [engine.Touch_Gesture_Kind]int,
}

// One frame: the events, then the gestures and the intents they make.
@(private = "file")
run_frame :: proc(r: ^Touch_Run, events: []SDL.Event) {
    engine.input_update_prev_state(r.input)
    for &ev in events { engine.input_process_event(r.input, &ev) }
    engine.input_touch_tick(&r.input.touch, r.ms)
    for g in engine.input_touch_gestures(&r.input.touch) { r.gestures[g.kind] += 1 }
    for it in puzzle_touch_intents(r.game, &r.input.touch) {
        append(&r.intents, it)
        board_intent(r.game, it)
    }
    r.ms += 16
}

@(private = "file")
mouse_event :: proc(phase: engine.Touch_Phase, pos: [2]f32, ms: u32) -> (e: SDL.Event) {
    switch phase {
    case .Down, .Up:
        e.type = phase == .Down ? .MOUSEBUTTONDOWN : .MOUSEBUTTONUP
        e.button.type = e.type
        e.button.timestamp = ms
        e.button.button = 1
        e.button.state = phase == .Down ? 1 : 0
        e.button.x, e.button.y = i32(pos.x), i32(pos.y)
    case .Move:
        e.type = .MOUSEMOTION
        e.motion.type = e.type
        e.motion.timestamp = ms
        e.motion.x, e.motion.y = i32(pos.x), i32(pos.y)
    }
    return
}

@(private = "file")
finger :: proc(r: ^Touch_Run, id: i64, phase: engine.Touch_Phase, pos: [2]f32, mouse: bool) -> SDL.Event {
    return mouse ? mouse_event(phase, pos, r.ms) : engine.input_touch_sdl_event(&r.input.touch, id, phase, pos, r.ms)
}

// A finger from -> to over dur_ms in steps moves (one frame each), then up.
@(private = "file")
stroke :: proc(r: ^Touch_Run, id: i64, from, to: [2]f32, dur_ms: u32, steps: int, mouse := false) {
    dt := dur_ms / u32(steps + 1)
    run_frame(r, {finger(r, id, .Down, from, mouse)})
    for i in 1 ..= steps {
        r.ms += dt - 16
        run_frame(r, {finger(r, id, .Move, from + (to - from) * (f32(i) / f32(steps)), mouse)})
    }
    r.ms += dt - 16
    run_frame(r, {finger(r, id, .Up, to, mouse)})
}

@(private = "file")
tap :: proc(r: ^Touch_Run, id: i64, at: [2]f32) {
    run_frame(r, {finger(r, id, .Down, at, false)})
    r.ms += 60
    run_frame(r, {finger(r, id, .Up, at + {1, 0}, false)})
}

// The swap the touch started, finished as the window does when its animation
// ends: settled when it makes a match, put back when it does not.
@(private = "file")
finish_swap :: proc(r: ^Touch_Run, st: ^Play_Stats) -> (done: bool, mv: [2]Vec2i) {
    g := r.game
    a, aok := g.swap_a.?
    b, bok := g.swap_b.?
    if !g.animating || !aok || !bok { return }
    g.swap_a, g.swap_b, g.animating = nil, nil, false
    swap_gems(g, a, b)
    n := find_matches(g)
    for y in 0 ..< GRID_SIZE { for x in 0 ..< GRID_SIZE { g.grid[y][x].matched = false } }
    swap_gems(g, a, b)
    if n == 0 { return false, {a, b} }
    play_swap(g, st, {a, b})
    return true, {a, b}
}

@(private = "file")
same_move :: proc(m, n: [2]Vec2i) -> bool { return (m[0] == n[0] && m[1] == n[1]) || (m[0] == n[1] && m[1] == n[0]) }

@(private = "file")
count_kind :: proc(its: []Touch_Intent, k: Touch_Intent_Kind) -> (n: int) {
    for it in its { if it.kind == k { n += 1 } }
    return
}

TOUCH_MOVES :: 12
HOW_NAMES := [4]string{"swipe", "tap", "drag", "mouse"}

touch_check :: proc(seed: u64) -> bool {
    ref, _ := play(seed, TOUCH_MOVES)
    defer free(ref)
    rng = engine.rng_make(seed)
    r := Touch_Run{game = new(puzzle_game), input = new(engine.InputState), ms = 1000}
    defer { free(r.game); free(r.input); delete(r.intents) }
    engine.input_touch_set_screen(&r.input.touch, {600, 720})
    new_board(r.game)
    st: Play_Stats
    why := ""
    by: [4]int // swipe, tap-tap, drag, mouse drag
    hint_ok, reject_ok, pinch_ok, off_ok := false, false, false, false
    for i in 0 ..< TOUCH_MOVES {
        if why != "" { break }
        n, mv := best_move(r.game)
        if n == 0 { why = "no move on a live board"; break }
        a, b := cell_centre(mv[0]), cell_centre(mv[1])
        // extras between the moves (none of them may change the board)
        switch i {
        case 3: // long press: the hint is the best move, and no tap
            clear(&r.intents)
            run_frame(&r, {finger(&r, 5, .Down, a, false)})
            for _ in 0 ..< 45 { run_frame(&r, nil) }
            run_frame(&r, {finger(&r, 5, .Up, a, false)})
            hint_ok = count_kind(r.intents[:], .Hint) == 1 && count_kind(r.intents[:], .Pick) == 0 &&
                same_move(r.game.hint, mv) && r.game.hint_t > 0
        case 5: // a swipe that makes no match is put back
            clear(&r.intents)
            h0, s0 := board_hash(r.game), r.game.score
            found := false
            for y in 0 ..< GRID_SIZE {
                for x in 0 ..< GRID_SIZE - 1 {
                    p, q := Vec2i{i32(x), i32(y)}, Vec2i{i32(x) + 1, i32(y)}
                    swap_gems(r.game, p, q)
                    m := find_matches(r.game)
                    for yy in 0 ..< GRID_SIZE { for xx in 0 ..< GRID_SIZE { r.game.grid[yy][xx].matched = false } }
                    swap_gems(r.game, p, q)
                    if m > 0 { continue }
                    stroke(&r, 6, cell_centre(p), cell_centre(q), 120, 3)
                    done, got := finish_swap(&r, &st)
                    reject_ok = !done && same_move(got, {p, q}) && board_hash(r.game) == h0 && r.game.score == s0
                    found = true
                    break
                }
                if found { break }
            }
        case 7: // a pinch, a tap off the board and a swipe off its edge do nothing
            clear(&r.intents)
            h0 := board_hash(r.game)
            pinches := r.gestures[.Pinch]
            p1, p2 := [2]f32{200, 300}, [2]f32{400, 420}
            run_frame(&r, {finger(&r, 7, .Down, p1, false), finger(&r, 8, .Down, p2, false)})
            for k in 1 ..= 6 {
                s := f32(k) * 12
                run_frame(&r, {finger(&r, 7, .Move, p1 - {s, s}, false), finger(&r, 8, .Move, p2 + {s, s}, false)})
            }
            run_frame(&r, {finger(&r, 7, .Up, p1 - {72, 72}, false), finger(&r, 8, .Up, p2 + {72, 72}, false)})
            tap(&r, 9, {300, 40})                                    // the score bar
            stroke(&r, 10, cell_centre({0, 0}), cell_centre({0, 0}) - {90, 0}, 120, 3) // off the left edge
            pinch_ok = r.gestures[.Pinch] > pinches && count_kind(r.intents[:], .Swap) == 0 && count_kind(r.intents[:], .Pick) == 0
            off_ok = board_hash(r.game) == h0 && !r.game.animating
            r.game.selected = nil
        }
        clear(&r.intents)
        how := i % 4
        swipes := r.gestures[.Swipe]
        switch how {
        case 0: stroke(&r, 1, a, b, 140, 4)                // a quick swipe
        case 1: tap(&r, 2, a); r.ms += 200; tap(&r, 3, b)  // tap one, tap its neighbour
        case 2: stroke(&r, 4, a, b, 900, 12)               // a slow drag (no swipe)
        case 3:                                           // the mouse as a finger, dragging
            r.input.touch.from_mouse = true
            stroke(&r, engine.TOUCH_MOUSE_FINGER, a, b, 800, 10, mouse = true)
            r.input.touch.from_mouse = false
        }
        done, got := finish_swap(&r, &st)
        if !done || !same_move(got, mv) { why = fmt.tprintf("move %d (%s) did not swap the best move", i, HOW_NAMES[how]); break }
        if (how == 2 || how == 3) && r.gestures[.Swipe] != swipes { why = "a slow drag was taken as a swipe" }
        by[how] += 1
    }
    if why == "" && !hint_ok { why = "the long press did not show the best move" }
    if why == "" && !reject_ok { why = "a swipe with no match was not put back" }
    if why == "" && !pinch_ok { why = "a pinch or a tap off the board moved a gem" }
    if why == "" && !off_ok { why = "a swipe off the edge changed the board" }
    if why == "" && (board_hash(r.game) != board_hash(ref) || r.game.score != ref.score) { why = "the touch game differs from the autopilot's" }
    ok := why == ""
    g := r.gestures
    fmt.printfln("TOUCH seed=%d moves=%d swipe=%d tap=%d drag=%d mouse=%d gestures=tap:%d,swipe:%d,drag:%d,long:%d,pinch:%d hint=%v reject=%v pinch_ignored=%v score=%d hash=%16x %s%s",
        seed, st.moves, by[0], by[1], by[2], by[3], g[.Tap], g[.Swipe], g[.Drag_End], g[.Long_Press], g[.Pinch],
        hint_ok, reject_ok, pinch_ok, r.game.score, board_hash(r.game), ok ? "OK" : "FAIL ", why)
    free_all(context.temp_allocator)
    return ok
}
