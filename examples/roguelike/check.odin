package roguelike

// The pilots and the checks. The good pilot plays like a careful player:
// fight what is next to it, drink when low in a fight, fetch items in sight,
// rest when hurt and alone, explore, take the stairs once the floor is mostly
// seen, and on the last floor walk to the amulet. The bad pilot dives: it
// heads for the stairs, never fights back and never drinks. The scripted
// input check drives the session through the bindings (ve.input_script_*):
// Title -> Play -> the good pilot plays runs (Play again after a death) until
// one is won -> Play again -> the bad pilot dies -> Title, and checks that
// the meta unlocks earned on the way change how the next run starts.

import "core:fmt"
import ve "voidengine:core"

@(private = "file")
dir_to :: proc(a, b: [2]int) -> [2]int { return {clamp_i(b.x - a.x), clamp_i(b.y - a.y)} }

@(private = "file")
clamp_i :: proc(v: int) -> int { return v < 0 ? -1 : (v > 0 ? 1 : 0) }

// The first step of an A* path toward goal as a direction ({} if none).
path_dir :: proc(g: ^Game, goal: [2]int) -> [2]int {
    h := g.actors[0]
    path, ok := ve.nav_find_path(&g.nav, h.pos, goal, 6000, context.temp_allocator)
    if !ok || len(path) < 2 { return {} }
    return path[1] - h.pos
}

// Toward the nearest unexplored cell (BFS over the real map); {} when all seen.
explore_dir :: proc(g: ^Game) -> [2]int {
    h := g.actors[0]
    prev := make([]i32, W * H, context.temp_allocator)
    for &p in prev { p = -2 }
    queue := make([dynamic][2]int, context.temp_allocator)
    append(&queue, h.pos)
    prev[h.pos.y * W + h.pos.x] = -1
    target := [2]int{-1, -1}
    for head := 0; head < len(queue); head += 1 {
        c := queue[head]
        if ve.fog_at(&g.fog, c.x, c.y) == .Unexplored { target = c; break }
        for o in DIR_VECS {
            q := c + o
            if ve.dungeon_is_wall(&g.d, q.x, q.y) || prev[q.y * W + q.x] != -2 || !step_ok(&g.nav, c, o) { continue }
            prev[q.y * W + q.x] = i32(c.y * W + c.x)
            append(&queue, q)
        }
    }
    if target.x < 0 { return {} }
    cur := target
    for {
        p := prev[cur.y * W + cur.x]
        if p < 0 || int(p) == h.pos.y * W + h.pos.x { break }
        cur = {int(p) % W, int(p) / W}
    }
    return cur - h.pos
}

@(private = "file")
nearest_foe :: proc(g: ^Game) -> (best, best_d: int) {
    h := g.actors[0]
    best, best_d = -1, 999
    for a, i in g.actors {
        if i == 0 || !a.alive || !seen(g, a.pos) { continue }
        if d := chebyshev(a.pos, h.pos); d < best_d { best, best_d = i, d }
    }
    return
}

// A direction that is free to walk (no actor there), else {}.
@(private = "file")
free_dir :: proc(g: ^Game, d: [2]int) -> [2]int {
    if d == {} { return {} }
    h := g.actors[0]
    if actor_at(g, h.pos + d) > 0 || !step_ok(&g.nav, h.pos, d) { return {} }
    return d
}

good_pilot :: proc(g: ^Game) -> Cmd {
    h := g.actors[0]
    foe, foe_d := nearest_foe(g)
    low := h.hp * 100 < h.max_hp * 45
    if low && g.potions > 0 && foe >= 0 && foe_d <= 2 { return {quaff = true} }
    if foe >= 0 && foe_d == 1 && step_ok(&g.nav, h.pos, g.actors[foe].pos - h.pos) { return {dir = g.actors[foe].pos - h.pos} }
    // known items with nothing close: the nearest by walking distance (stable:
    // each step brings the chosen one a step closer, so the choice holds)
    if foe < 0 || foe_d > 3 {
        dist := walk_dist(g, h.pos)
        near, near_d := -1, i32(max(i32))
        for it, i in g.items {
            if it.taken || ve.fog_at(&g.fog, it.pos.x, it.pos.y) == .Unexplored || (it.kind == .Amulet && foe >= 0) { continue }
            if d := dist[it.pos.y * W + it.pos.x]; d >= 0 && d < near_d { near, near_d = i, d }
        }
        if near >= 0 {
            if d := free_dir(g, downhill(g, g.items[near].pos)); d != {} { return {dir = d} }
        }
    }
    if foe >= 0 && foe_d <= 5 {
        if d := free_dir(g, path_dir(g, g.actors[foe].pos)); d != {} { return {dir = d} }
        return {wait = true} // let it come
    }
    // hurt and alone: rest
    if foe < 0 && h.hp * 100 < h.max_hp * 60 && g.floor_turns < 900 { return {wait = true} }
    // the amulet, once found
    if g.depth == FLOORS {
        for it in g.items {
            if it.kind != .Amulet || it.taken || ve.fog_at(&g.fog, it.pos.x, it.pos.y) == .Unexplored { continue }
            if d := free_dir(g, path_dir(g, it.pos)); d != {} { return {dir = d} }
        }
    }
    // the stairs, once the floor is mostly seen
    stairs_known := g.depth < FLOORS && ve.fog_at(&g.fog, g.stairs.x, g.stairs.y) != .Unexplored
    if stairs_known && (explored_pct(g) >= 80 || g.floor_turns > 700) {
        if h.pos == g.stairs { return {descend = true} }
        if d := free_dir(g, path_dir(g, g.stairs)); d != {} { return {dir = d} }
    }
    if d := free_dir(g, explore_dir(g)); d != {} { return {dir = d} }
    if stairs_known {
        if h.pos == g.stairs { return {descend = true} }
        if d := free_dir(g, path_dir(g, g.stairs)); d != {} { return {dir = d} }
    }
    return {wait = true}
}

bad_pilot :: proc(g: ^Game) -> Cmd {
    h := g.actors[0]
    if g.depth < FLOORS && ve.fog_at(&g.fog, g.stairs.x, g.stairs.y) != .Unexplored {
        if h.pos == g.stairs { return {descend = true} }
        if d := free_dir(g, path_dir(g, g.stairs)); d != {} { return {dir = d} }
    }
    foe, foe_d := nearest_foe(g)
    if foe >= 0 && foe_d > 1 {
        if d := free_dir(g, path_dir(g, g.actors[foe].pos)); d != {} { return {dir = d} }
    }
    if foe >= 0 { return {wait = true} }
    if d := explore_dir(g); d != {} && !amulet_at(g, h.pos + d) {
        if fd := free_dir(g, d); fd != {} { return {dir = fd} }
    }
    return {wait = true}
}

// A whole run by a pilot (no menus); stops at the turn limit.
RUN_TURN_LIMIT :: 8000

autoplay :: proc(g: ^Game, good: bool, max_turns := RUN_TURN_LIMIT) -> string {
    for g.turns < max_turns && !game_over(g) {
        g.events = {}
        c := good ? good_pilot(g) : bad_pilot(g)
        if !advance(g, c) && !game_over(g) {
            // a refused command: wait instead (never stalls the run)
            if !advance(g, Cmd{wait = true}) && !game_over(g) { return "the pilot is stuck" }
        }
        if w := game_check(g); w != "" { return w }
        free_all(context.temp_allocator)
    }
    return ""
}

Check_Result :: struct {
    ok:       bool,
    why:      string,
    frames:   int,
    hash:     u64,
    wins, losses, restarts, titles: int,
    runs:     int, // rounds the good pilot needed to win
    unlocks:  Meta_Unlocks,
    satchel_applied: bool,
}

script_cmd :: proc(p: ^Session, input: ^ve.InputState, c: Cmd) {
    switch {
    case c.quaff: ve.input_script_hold(&p.controls, input, "quaff")
    case c.descend: ve.input_script_hold(&p.controls, input, "descend")
    case c.wait: ve.input_script_hold(&p.controls, input, "wait")
    case:
        for v, i in DIR_VECS { if v == c.dir { ve.input_script_hold(&p.controls, input, DIR_ACTIONS[i]) } }
    }
}

input_check :: proc(seed: u64) -> (c: Check_Result) {
    p: Session
    session_init(&p, seed, false)
    defer session_destroy(&p)
    input: ve.InputState
    MAX :: 200_000
    MAX_GOOD_RUNS :: 12
    stage := 0 // 0 title, 1 good runs, 2 result (lost: again), 3 win result, 4 bad run, 5 its result, 6 done
    menu_t := 0
    for c.frames = 0; c.frames < MAX && stage < 6; c.frames += 1 {
        ve.input_script_frame(&input)
        menu_t += 1
        press := menu_t % 2 == 0
        switch stage {
        case 0: if menu_t > 3 && press { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
        case 1, 4:
            if press {
                cmd := stage == 1 ? good_pilot(p.g) : bad_pilot(p.g)
                // a command the game would refuse: wait instead (as a player would)
                if cmd.dir != {} && !step_ok(&p.g.nav, p.g.actors[0].pos, cmd.dir) { cmd = {wait = true} }
                script_cmd(&p, &input, cmd)
            }
        case 2, 3: if menu_t > 30 && press { ve.input_script_hold(&p.controls, &input, "menu_confirm") } // Play again
        case 5:
            if menu_t == 32 { ve.input_script_hold(&p.controls, &input, "menu_down") }
            if menu_t > 34 && press { ve.input_script_hold(&p.controls, &input, "menu_confirm") } // Title
        }
        before := p.flow.state
        fr := session_update(&p, &input)
        if fr.acted {
            if w := game_check(p.g); w != "" { c.why = w; break }
            if p.g.turns > RUN_TURN_LIMIT { c.why = "a run went past the turn limit"; break }
        }
        switch {
        case stage == 0 && p.flow.state == .Play: stage, menu_t = 1, 0
        case stage == 1 && fr.ended:
            c.runs += 1
            if p.flow.outcome == .Win { stage = 3 } else if c.runs >= MAX_GOOD_RUNS { c.why = "the good pilot never won"; stage = 6 } else { stage = 2 }
            menu_t = 0
        case (stage == 2 || stage == 3) && before == .Result && p.flow.state == .Play:
            // the run that just began must carry the unlocks earned so far
            if .Satchel in p.meta.unlocks && p.g.potions >= 1 && p.g.turns == 0 { c.satchel_applied = true }
            stage = stage == 2 ? 1 : 4
            menu_t = 0
        case stage == 4 && fr.ended:
            if p.flow.outcome != .Lose { c.why = "the bad pilot did not lose"; stage = 6; break }
            stage, menu_t = 5, 0
        case stage == 5 && p.flow.state == .Title && !p.result.open: stage = 6
        }
        if p.quit { c.why = "quit chosen"; break }
        free_all(context.temp_allocator)
    }
    c.wins, c.losses, c.restarts, c.titles = p.flow.wins, p.flow.losses, p.restarts, p.titles
    c.unlocks = p.meta.unlocks
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    ve.ser_write_u64(&w, game_hash(p.g))
    for v in ([]int{c.frames, c.wins, c.losses, c.restarts, c.runs, p.meta.runs, p.meta.best_depth}) { ve.ser_write_i32(&w, i32(v)) }
    c.hash = ve.ser_hash(w.buf[:])
    if c.why == "" {
        switch {
        case stage < 6: c.why = fmt.tprintf("stopped at stage %d", stage)
        case c.wins != 1: c.why = "expected one win"
        case c.losses != c.runs: c.why = "expected a loss for every lost good run and the bad run"
        case c.restarts != c.runs: c.why = "Play again not taken after each run"
        case .Whetstone not_in c.unlocks: c.why = "a win did not unlock the whetstone"
        case !c.satchel_applied: c.why = "the satchel unlock did not reach the next run"
        case c.titles != 1 || !p.menu.open || ve.game_menu_page(&p.menu) != .Title: c.why = "did not return to Title"
        }
    }
    c.ok = c.why == ""
    return
}

// The first run of this session seed the good pilot wins (index), and how
// that run ended; for the --result win shot and the measurements.
first_win :: proc(seed: u64, max_runs := 12) -> (run: int, ok: bool) {
    meta: Meta
    for r in 0 ..< max_runs {
        g := new(Game)
        game_init(g, ve.rng_seed_derive(seed, u64(r)), meta.unlocks)
        autoplay(g, true)
        won := g.won
        meta_after_run(&meta, g)
        game_destroy(g)
        free(g)
        if won { return r, true }
    }
    return
}

@(private = "file")
amulet_at :: proc(g: ^Game, p: [2]int) -> bool {
    i := item_at(g, p)
    return i >= 0 && g.items[i].kind == .Amulet
}

// Steps (8-connected, no corner cutting) from a cell; -1 where unreachable.
walk_dist :: proc(g: ^Game, from: [2]int) -> []i32 {
    dist := make([]i32, W * H, context.temp_allocator)
    for &v in dist { v = -1 }
    q := make([dynamic][2]int, 0, 512, context.temp_allocator)
    dist[from.y * W + from.x] = 0
    append(&q, from)
    for head := 0; head < len(q); head += 1 {
        c := q[head]
        for o in DIR_VECS {
            n := c + o
            if ve.dungeon_is_wall(&g.d, n.x, n.y) || dist[n.y * W + n.x] >= 0 || !step_ok(&g.nav, c, o) { continue }
            dist[n.y * W + n.x] = dist[c.y * W + c.x] + 1
            append(&q, n)
        }
    }
    return dist
}

// The step that walks downhill on the distance field of goal ({} if none).
downhill :: proc(g: ^Game, goal: [2]int) -> [2]int {
    h := g.actors[0]
    dist := walk_dist(g, goal)
    here := dist[h.pos.y * W + h.pos.x]
    if here <= 0 { return {} }
    for o in DIR_VECS {
        n := h.pos + o
        if ve.dungeon_is_wall(&g.d, n.x, n.y) || !step_ok(&g.nav, h.pos, o) { continue }
        if dist[n.y * W + n.x] == here - 1 { return o }
    }
    return {}
}
