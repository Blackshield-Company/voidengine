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
        dyaw := wrap_angle(math.atan2(d.z, d.x) - aim_yaw(me)) // the aim: the view plus the recoil
        dpitch := math.atan2(d.y, linalg.length([2]f32{d.x, d.z})) - aim_pitch(me)
        PX :: f32(0.0025)
        ve.input_script_mouse(input, i32(clamp(math.round(dyaw / PX), -48, 48)), i32(clamp(math.round(-dpitch / PX), -48, 48)))
        if abs(dyaw) < 0.04 && abs(dpitch) < 0.06 && (me.rig.shot_index < 5 || me.recoil.x < 1.2) { ve.input_script_hold(&p.controls, input, "fire") } // short bursts: the recoil settles between
        ve.input_script_hold(&p.controls, input, (a.steps / 50) % 2 == 0 ? "left" : "right")
        return
    }
    if near < 0 { return }
    if slot := ve.weapon_rig_slot(&me.rig); slot != nil && slot.mag < 15 && me.rig.phase == .Ready && a.steps % 2 == 0 { ve.input_script_hold(&p.controls, input, "reload") } // between fights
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
            if check_done(&p, &c) { break } // back on Title after the win and the loss: done
            title_frames += 1
            if title_frames % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
        case p.result.open:
            result_frames += 1
            last := len(c.outcomes) > 0 ? c.outcomes[len(c.outcomes) - 1] : ve.Game_Outcome.None
            // after the win: Play again; online a round the good pilot lost
            // (a peer client is in the fight, not only bots) is played again too
            if last == .Win || (p.online != nil && p.flow.wins == 0 && len(c.outcomes) < CHECK_TRIES) {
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
            play_step(&p, player_input(&p.controls, &input, DT))
            ev := p.arena.events
            n := p.haptics.count
            play_rumble(&p, &input, ev)
            if .Hurt in ev || .Died in ev {
                c.hurts += 1
                if p.haptics.count == n + 1 && p.haptics.last_low >= 0.7 * 0.8 - 0.001 { c.hurt_rumbles += 1 }
            }
            c.misplaced += misplaced(p.online != nil ? p.online.server.arena : p.arena) // online: the server's arena (a view interpolates)
            o := play_after_step(&p)
            if o != .None {
                append(&c.outcomes, o)
                if o == .Win { c.win_frags = p.arena.bots[0].frags }
                if o == .Lose { c.lose_best = p.arena.bots[best_bot(p.arena)].frags }
                c.hash = c.hash * 31 + arena_hash(p.arena)
            }
        }
        if p.flow.state == .Title && check_done(&p, &c) { break }
        free_all(context.temp_allocator)
    }
    c.restarts = p.restarts
    c.rumbles = p.haptics.count
    switch {
    case len(c.outcomes) < 2 || (p.online == nil && len(c.outcomes) != 2): c.why = fmt.tprintf("%d rounds ended in %d frames", len(c.outcomes), c.frames)
    case c.outcomes[len(c.outcomes) - 2] != .Win: c.why = "the good pilot did not win"
    case c.outcomes[len(c.outcomes) - 1] != .Lose: c.why = "the passive pilot did not lose"
    case p.flow.wins != 1 || p.flow.losses != len(c.outcomes) - 1: c.why = "flow counters"
    case c.restarts != len(c.outcomes) - 1: c.why = "no Play again"
    case p.flow.state != .Title || c.titles != 1: c.why = "result screen did not go back to Title"
    case c.misplaced > 0: c.why = "a fighter inside a box or outside"
    case c.hurts == 0 || c.hurt_rumbles != c.hurts: c.why = fmt.tprintf("hits on the player %d, rumbles for them %d", c.hurts, c.hurt_rumbles)
    case: c.ok = true
    }
    return
}

CHECK_TRIES :: 6 // online: rounds the good pilot may take to win

// The win and then the loss are in (any lost tries before the win online).
check_done :: proc(p: ^Play, c: ^Check) -> bool {
    n := len(c.outcomes)
    return p.flow.wins == 1 && n >= 2 && c.outcomes[n - 1] == .Lose && c.outcomes[n - 2] == .Win || n >= CHECK_TRIES + 1
}

// Stage a moment for a shot: the good (or passive) pilot plays a round from
// the start for `seconds`, or to its end when to_end is set.
stage :: proc(p: ^Play, good: bool, seconds: f32, to_end := false) -> (o: ve.Game_Outcome) {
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
        play_step(p, player_input(&p.controls, &input, DT))
        if to_end { if o = play_after_step(p); o != .None { break } }
        free_all(context.temp_allocator)
    }
    return
}

// Shot staging: if the player is down, play on until they are back up and
// have walked a second.
stage_alive :: proc(p: ^Play) {
    input: ve.InputState
    path: [dynamic][2]int
    defer delete(path)
    path_t := 0
    up := 0 // steps alive so far
    for i := 0; i < 900 && up < 60 && p.arena.bots[0].dead_s > 0 || (i > 0 && up > 0 && up < 60); i += 1 {
        if p.arena.bots[0].dead_s > 0 { up = 0 } else { up += 1 }
        ve.input_script_frame(&input)
        pilot_good(p, &input, &path, &path_t)
        play_step(p, player_input(&p.controls, &input, DT))
        free_all(context.temp_allocator)
    }
}

// Shot staging: aim down the sights (the pilot stops, holds aim).
stage_aim :: proc(p: ^Play) {
    input: ve.InputState
    for _ in 0 ..< 30 {
        ve.input_script_frame(&input)
        ve.input_script_hold(&p.controls, &input, "aim")
        play_step(p, player_input(&p.controls, &input, DT))
        free_all(context.temp_allocator)
    }
}

// Shot staging: hold the trigger where the player stands for `rounds`
// rounds of the rifle, so the view climbs with the recoil pattern.
stage_spray :: proc(p: ^Play, rounds: int) {
    a := p.arena
    me := &a.bots[0]
    for &b, i in a.bots { if i > 0 { b.dead_s = 30 } } // an empty yard: only the pattern
    me.hp = 100
    input: ve.InputState
    start := me.rig.rounds
    for f := 0; f < 600 && me.rig.rounds - start < rounds; f += 1 {
        ve.input_script_frame(&input)
        ve.input_script_hold(&p.controls, &input, "fire")
        play_step(p, player_input(&p.controls, &input, DT))
        free_all(context.temp_allocator)
    }
}

// The weapons check (every --seed run): the game's weapons file through the
// engine's weapon layer. The rifle's 30-round spray is the same twice from a
// seed and climbs as authored; pellets of the shotgun stay in the cone; the
// pistol reloads (tactical, empty) and cancels; switching goes rifle ->
// pistol; and in the arena the player walks onto a pickup and gets the
// weapon, then fires a launcher round that bursts. Prints one WEAPONS line.
weapons_check_line :: proc(seed: u64) -> bool {
    db, errs := ve.weapon_db_parse(WEAPONS_JSON)
    defer ve.weapon_db_destroy(&db)
    if len(errs) > 0 { fmt.printfln("WEAPONS FAIL %v", errs); return false }
    why := ""
    // the spray
    spray :: proc(db: ^ve.Weapon_Db, seed: u64) -> (climb: [2]f32, group: f32, hash: u64) {
        rig := ve.weapon_rig_make(seed)
        ve.weapon_rig_give(rig = &rig, db = db, def = ve.weapon_find(db, "rifle"), ammo = 0)
        pts: [dynamic][2]f32
        defer delete(pts)
        for i := 0; i < 400 && rig.rounds < 30; i += 1 {
            st := ve.weapon_rig_update(&rig, db, {trigger = true, switch_to = -1}, DT)
            for s in st.shots[:st.n] {
                p := rig.recoil + {s.pitch, s.yaw}
                append(&pts, p)
                hash = hash * 1099511628211 + u64(transmute(u32)p.x) * 31 + u64(transmute(u32)p.y)
            }
            climb = rig.recoil
        }
        // group: mean distance of the hits at 20 m from their centre (cm)
        c: [2]f32
        for p in pts { c += p }
        c /= f32(max(len(pts), 1))
        for p in pts { group += linalg.length(p - c) }
        group = group / f32(max(len(pts), 1)) * math.PI / 180 * 2000
        return
    }
    c1, g1, h1 := spray(&db, seed)
    _, _, h2 := spray(&db, seed)
    if h1 != h2 && why == "" { why = "spray differs on a rerun" }
    if c1.x < 5 && why == "" { why = "the rifle did not climb" }
    // shotgun pellets inside the cone
    sg := ve.weapon_find(&db, "shotgun")
    rig := ve.weapon_rig_make(seed)
    ve.weapon_rig_give(&rig, &db, sg, 0)
    st := ve.weapon_rig_update(&rig, &db, {trigger = true, switch_to = -1}, DT)
    cone := db.weapons[sg].spread_hip
    worst: f32
    for s in st.shots[:st.n] { worst = max(worst, linalg.length([2]f32{s.yaw, s.pitch})) }
    if (st.n != db.weapons[sg].pellets || worst > cone + 1e-3) && why == "" { why = "shotgun pellets" }
    // reload and cancel on the pistol, then switch
    ps := ve.weapon_find(&db, "pistol")
    r2 := ve.weapon_rig_make(seed)
    ve.weapon_rig_give(&r2, &db, ps, 24)
    ve.weapon_rig_give(&r2, &db, ve.weapon_find(&db, "rifle"), 30)
    seen: bit_set[ve.Weapon_Event]
    for i in 0 ..< 400 {
        in_ := ve.Weapon_Input{trigger = i % 10 == 0 && i < 150, switch_to = -1}
        if i == 40 || i == 200 { in_.reload = true }
        if i == 70 { in_.trigger = true } // cancel the tactical reload
        if i == 320 { in_.switch_to = 1 }
        seen += ve.weapon_rig_update(&r2, &db, in_, DT).events
    }
    for e in ([]ve.Weapon_Event{.Fire, .Reload_Start, .Reload_Cancel, .Reload_Done, .Switch_Start, .Switch_Done}) {
        if e not_in seen && why == "" { why = fmt.tprintf("pistol: no %v", e) }
    }
    if r2.current != 1 && why == "" { why = "no switch to the rifle" }
    // the arena: walk onto the shotgun pickup, then fire a launcher round
    p: Play
    play_init(&p, seed, false)
    defer play_destroy(&p)
    a := p.arena
    for &b, i in a.bots { if i > 0 { b.dead_s = 60 } }
    me := &a.bots[0]
    pk := &a.pickups[0]
    ve.r3d_kcc_place(&me.k, &a.world, {pk.pos.x, 0.2, pk.pos.z})
    step(a, {})
    got := ve.weapon_rig_find(&me.rig, pk.def) >= 0
    if !got && why == "" { why = "pickup not taken" }
    me.rig.count = 0
    ve.weapon_rig_give(&me.rig, &a.weapons, ve.weapon_find(&a.weapons, "launcher"), 2)
    step(a, {fire = true})
    burst := false
    for _ in 0 ..< 300 { step(a, {}); if .Explode in a.events { burst = true; break } }
    if !burst && why == "" { why = "the launcher round never burst" }
    ok := why == ""
    fmt.printfln("WEAPONS seed=%d weapons=%d rifle_spray30=climb %.1f/%.1f deg group20m=%.0fcm rerun_match=%v shotgun=%d pellets max %.2f/%.2f deg pistol=reload,cancel,empty,switch pickup=%v launcher_burst=%v %s%s",
        seed, len(db.weapons), c1.x, c1.y, g1, h1 == h2, st.n, worst, cone, got, burst, ok ? "OK" : "FAIL ", why)
    return ok
}
