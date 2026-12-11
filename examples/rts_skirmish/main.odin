package rts_skirmish

// RTS genre sample (GENRES.md G8): two AI teams fight over a seeded map with
// rock fields and a river crossed by two bridges. Each base trains soldiers
// (melee) and archers (ranged). Units move along a per-team flow field
// (pathfind.odin: one field serves the whole team) toward a carrot a few
// metres ahead, local avoidance keeps them from overlapping (crowd.odin), and
// each team has its own fog of war (grid_fov.odin): units only engage enemies
// their team can see at the moment of the hit. A commander per team chooses Attack / Defend / Regroup
// with utility scores and hysteresis (behavior.odin).
// The run is simulated twice from the seed and must produce identical state
// hashes (lockstep-ready determinism); no unit may end inside rock or water.
// The final frame from team 0's view (fog applied) is rendered headless.
//   rts_skirmish [--seed N] [--seconds N] [--shot out.bmp]
// Prints one RTS summary line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import SDL "vendor:sdl2"
import ve "../../src/core"

W, H :: 64, 40
DT :: f32(0.1)
SIGHT :: 7
MAX_UNITS :: 24

Kind :: enum u8 { Soldier, Archer }
Order :: enum u8 { Attack, Defend, Regroup }

KIND := [Kind]struct { hp, dmg: int, range, cooldown, speed: f32 }{
    .Soldier = {24, 5, 0.95, 1.0, 1.6},
    .Archer  = {14, 3, 5.0, 1.6, 1.4},
}

Unit :: struct {
    team:  u8,
    kind:  Kind,
    hp:    int,
    cool:  f32,
    target: i32, // unit index this tick (-1 none)
}

Team :: struct {
    base:     [2]int,
    base_hp:  int,
    order:    Order,
    spawn_t:  f32,
    trained:  int,
    kills:    int,
    flow:     ve.Nav_Flow,
    flow_goal: [2]int,
    fog:      ve.Fog_Map,
}

World :: struct {
    nav:     ve.Nav_Grid,
    opaque:  []bool,
    crowd:   ve.Crowd,
    units:   [dynamic]Unit, // parallel to crowd.agents
    teams:   [2]Team,
    t:       f32,
    tick:    int,
    winner:  int,
    order_changes: int,
    lost_sight: int, // hits withheld because the target left the team's sight this tick
}

world_make :: proc(seed: u64) -> (w: World) {
    w.nav = ve.nav_grid_make(W, H)
    w.opaque = make([]bool, W * H)
    rng := ve.rng_make(seed)
    for &c in w.nav.cost { c = 1 }
    // river down the middle with two bridges
    for y in 0 ..< H {
        if abs(y - 10) <= 1 || abs(y - 29) <= 1 { continue }
        for x in 31 ..= 32 { w.nav.cost[y * W + x] = ve.NAV_BLOCKED }
    }
    // rock clusters (opaque), mirrored so neither side is favoured
    for _ in 0 ..< 9 {
        cx, cy := ve.rng_range_i(&rng, 8, 27), ve.rng_range_i(&rng, 2, H - 3)
        r := ve.rng_range_i(&rng, 1, 2)
        for y in cy - r ..= cy + r {
            for x in cx - r ..= cx + r {
                if x < 0 || y < 0 || x >= W || y >= H { continue }
                for mx in ([2]int{x, W - 1 - x}) {
                    w.nav.cost[y * W + mx] = ve.NAV_BLOCKED
                    w.opaque[y * W + mx] = true
                }
            }
        }
    }
    w.teams[0].base = {4, H / 2}
    w.teams[1].base = {W - 5, H / 2}
    for &t in w.teams {
        for y in t.base.y - 3 ..= t.base.y + 3 { for x in t.base.x - 3 ..= t.base.x + 3 { w.nav.cost[y * W + x] = 1; w.opaque[y * W + x] = false } }
        t.base_hp = 300
        t.flow_goal = {-1, -1}
        ve.fog_init(&t.fog, W, H)
    }
    ve.crowd_init(&w.crowd)
    w.crowd.neighbor_dist = 4
    w.winner = -1
    return
}

world_destroy :: proc(w: ^World) {
    for &t in w.teams { ve.nav_flow_destroy(&t.flow); ve.fog_destroy(&t.fog) }
    ve.crowd_destroy(&w.crowd)
    delete(w.units)
    delete(w.opaque)
    ve.nav_grid_destroy(&w.nav)
}

cell_of :: proc(p: [2]f32) -> [2]int { return {int(p.x), int(p.y)} }
center :: proc(c: [2]int) -> [2]f32 { return {f32(c.x) + 0.5, f32(c.y) + 0.5} }
blocked :: proc(w: ^World, p: [2]f32) -> bool { return ve.nav_cost(&w.nav, cell_of(p)) == ve.NAV_BLOCKED }
team_sees :: proc(w: ^World, team: int, p: [2]f32) -> bool { c := cell_of(p); return ve.fog_at(&w.teams[team].fog, c.x, c.y) == .Visible }

kill_unit :: proc(w: ^World, i: int) {
    unordered_remove(&w.units, i)
    unordered_remove(&w.crowd.agents, i)
}

// Utility scores for the commander, evaluated every 2 s on what the team sees.
command :: proc(w: ^World, ti: int) {
    t := &w.teams[ti]
    own, near_base, seen := 0, 0, 0
    for u, i in w.units {
        p := w.crowd.agents[i].pos
        if int(u.team) == ti { own += 1; continue }
        if !team_sees(w, ti, p) { continue }
        seen += 1
        if linalg.length(p - center(t.base)) < 12 { near_base += 1 }
    }
    strength := f32(own) / f32(MAX_UNITS)
    scores := [Order]f32{
        .Attack  = ve.utility_curve(.Logistic, strength * 1.4 - f32(seen) * 0.03),
        .Defend  = ve.utility_curve(.Inverse_Quadratic, f32(near_base) / 4),
        .Regroup = ve.utility_curve(.Linear, 1 - strength * 2.5) * 0.6,
    }
    pick := Order(ve.utility_pick(slice.enumerated_array(&scores), int(t.order), 0.12))
    if pick != t.order { t.order = pick; w.order_changes += 1 }
    goal: [2]int
    enemy := w.teams[1 - ti].base
    switch t.order {
    case .Attack:  goal = enemy
    case .Defend:  goal = t.base + {ti == 0 ? 5 : -5, 0}
    case .Regroup: goal = t.base + {ti == 0 ? 10 : -10, 0}
    }
    if goal != t.flow_goal {
        ve.nav_flow_destroy(&t.flow)
        t.flow = ve.nav_flow_build(&w.nav, goal)
        t.flow_goal = goal
    }
}

step :: proc(w: ^World) {
    w.tick += 1
    w.t += DT
    // training
    for &t, ti in w.teams {
        t.spawn_t -= DT
        count := 0
        for u in w.units { if int(u.team) == ti { count += 1 } }
        if t.spawn_t <= 0 && count < MAX_UNITS && t.base_hp > 0 {
            t.spawn_t = 3
            kind: Kind = t.trained % 3 == 2 ? .Archer : .Soldier
            p := center(t.base) + {ti == 0 ? 2.2 : -2.2, f32(t.trained % 5) - 2}
            append(&w.units, Unit{team = u8(ti), kind = kind, hp = KIND[kind].hp, target = -1})
            ve.crowd_add(&w.crowd, p, p, 0.35, KIND[kind].speed)
            t.trained += 1
        }
    }
    // fog: every unit and the base reveal for their team
    if w.tick % 3 == 1 {
        for &t, ti in w.teams {
            ve.fog_begin(&t.fog)
            ve.fog_reveal(&t.fog, w.opaque, t.base.x, t.base.y, SIGHT + 2)
            for u, i in w.units {
                if int(u.team) != ti { continue }
                c := cell_of(w.crowd.agents[i].pos)
                ve.fog_reveal(&t.fog, w.opaque, c.x, c.y, SIGHT)
            }
        }
    }
    if w.tick % 20 == 1 { command(w, 0); command(w, 1) }
    // targeting + goals
    for &u, i in w.units {
        a := &w.crowd.agents[i]
        u.target = -1
        best := f32(SIGHT)
        for v, j in w.units {
            if v.team == u.team { continue }
            q := w.crowd.agents[j].pos
            d := linalg.length(q - a.pos)
            if d < best && team_sees(w, int(u.team), q) { best = d; u.target = i32(j) }
        }
        enemy_base := center(w.teams[1 - u.team].base)
        k := KIND[u.kind]
        if u.target >= 0 {
            q := w.crowd.agents[u.target].pos
            a.goal = linalg.length(q - a.pos) <= k.range * 0.9 ? a.pos : q
        } else if w.teams[u.team].order == .Attack && linalg.length(enemy_base - a.pos) < k.range + 1.5 {
            a.goal = a.pos // siege the base
        } else {
            t := &w.teams[u.team]
            dir := ve.nav_flow_sample(&w.nav, &t.flow, a.pos)
            a.goal = dir == {} ? center(t.flow_goal) : a.pos + dir * 2
        }
    }
    prev := make([][2]f32, len(w.units), context.temp_allocator)
    for a, i in w.crowd.agents { prev[i] = a.pos }
    ve.crowd_step(&w.crowd, DT)
    for &a, i in w.crowd.agents {
        if blocked(w, a.pos) {
            // slide along the wall: keep whichever axis stays free
            if !blocked(w, {a.pos.x, prev[i].y}) { a.pos.y = prev[i].y } else if !blocked(w, {prev[i].x, a.pos.y}) { a.pos.x = prev[i].x } else { a.pos = prev[i] }
            a.vel = {}
        }
        a.pos = {min(max(a.pos.x, 0.3), W - 0.3), min(max(a.pos.y, 0.3), H - 0.3)}
    }
    // combat (damage applied after everyone chose, so order does not matter)
    dmg := make([]int, len(w.units), context.temp_allocator)
    for &u, i in w.units {
        u.cool = max(u.cool - DT, 0)
        k := KIND[u.kind]
        p := w.crowd.agents[i].pos
        if u.target >= 0 {
            q := w.crowd.agents[u.target].pos
            if !team_sees(w, int(u.team), q) {
                w.lost_sight += 1 // the target stepped out of view this tick: no shot
            } else if linalg.length(q - p) <= k.range + 0.7 && u.cool == 0 {
                dmg[u.target] += k.dmg
                u.cool = k.cooldown
            }
        } else if u.cool == 0 {
            eb := &w.teams[1 - u.team]
            if linalg.length(center(eb.base) - p) <= k.range + 1.5 && eb.base_hp > 0 { eb.base_hp -= k.dmg; u.cool = k.cooldown }
        }
    }
    for i := len(w.units) - 1; i >= 0; i -= 1 {
        w.units[i].hp -= dmg[i]
        if w.units[i].hp <= 0 { w.teams[1 - w.units[i].team].kills += 1; kill_unit(w, i) }
    }
    for t, ti in w.teams { if t.base_hp <= 0 && w.winner < 0 { w.winner = 1 - ti } }
}

world_hash :: proc(w: ^World) -> u64 {
    buf: [dynamic]u8
    defer delete(buf)
    for &a in w.crowd.agents { append(&buf, ..mem.ptr_to_bytes(&a.pos)) }
    for &u in w.units { append(&buf, ..mem.ptr_to_bytes(&u.hp)) }
    for &t in w.teams { append(&buf, ..mem.ptr_to_bytes(&t.base_hp)); append(&buf, ..mem.ptr_to_bytes(&t.kills)) }
    return ve.ser_hash(buf[:])
}

run :: proc(w: ^World, seconds: int) {
    for w.tick < seconds * 10 && w.winner < 0 {
        step(w)
        free_all(context.temp_allocator)
    }
}

render :: proc(w: ^World, hash_ok: bool, path: string) -> bool {
    C :: 12
    PANEL :: 260
    SW, SH :: W * C + PANEL, H * C
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    SDL.SetRenderDrawColor(ren, 6, 6, 8, 255)
    SDL.RenderClear(ren)
    fog := &w.teams[0].fog
    for y in 0 ..< H {
        for x in 0 ..< W {
            st := ve.fog_at(fog, x, y)
            if st == .Unexplored { continue }
            col: [3]u8 = {64, 92, 48}
            if w.opaque[y * W + x] { col = {110, 104, 96} } else if w.nav.cost[y * W + x] == ve.NAV_BLOCKED { col = {40, 70, 130} }
            if st == .Explored { col = col / 2 }
            SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], 255)
            r := SDL.Rect{i32(x * C), i32(y * C), C, C}
            SDL.RenderFillRect(ren, &r)
        }
    }
    team_col := [2][3]u8{{90, 160, 255}, {255, 100, 70}}
    for t, ti in w.teams {
        if ti == 1 && ve.fog_at(fog, t.base.x, t.base.y) == .Unexplored { continue }
        c := team_col[ti] / 2
        SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], 255)
        r := SDL.Rect{i32((t.base.x - 1) * C), i32((t.base.y - 1) * C), 3 * C, 3 * C}
        SDL.RenderFillRect(ren, &r)
    }
    for u, i in w.units {
        p := w.crowd.agents[i].pos
        if u.team == 1 && !team_sees(w, 0, p) { continue }
        c := team_col[u.team]
        SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], 255)
        s := i32(u.kind == .Archer ? 6 : 8)
        r := SDL.Rect{i32(p.x * C) - s / 2, i32(p.y * C) - s / 2, s, s}
        SDL.RenderFillRect(ren, &r)
    }
    ui: ve.Ui
    th := ve.UI_THEME_DEFAULT
    th.text_scale = 1.5
    ve.ui_init(&ui, th)
    defer ve.ui_destroy(&ui)
    ve.ui_begin(&ui, {}, f32(W * C + 8), 8, PANEL - 16)
    ve.ui_label(&ui, "VoidEngine RTS skirmish")
    ve.ui_label(&ui, fmt.tprintf("time %d s", int(w.t)))
    names := [2]string{"blue (you)", "red"}
    for t, ti in w.teams {
        n := 0
        for u in w.units { if int(u.team) == ti { n += 1 } }
        ve.ui_label(&ui, names[ti])
        ve.ui_label(&ui, fmt.tprintf("  base %d  units %d", max(t.base_hp, 0), n))
        ve.ui_label(&ui, fmt.tprintf("  kills %d  order %v", t.kills, t.order))
    }
    ve.ui_label(&ui, w.winner < 0 ? "no winner yet" : fmt.tprintf("winner: %s", names[w.winner]))
    ve.ui_label(&ui, fmt.tprintf("rerun identical: %v", hash_ok))
    ve.ui_draw_sdl(ve.ui_end(&ui), ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

main :: proc() {
    seed: u64 = 5
    seconds := 300
    shot := "rts_skirmish.bmp"
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v
        case args[i] == "--seconds" && i + 1 < len(args): i += 1; v, _ := strconv.parse_int(args[i]); seconds = v
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        }
    }
    hashes: [2]u64
    w: World
    for pass in 0 ..< 2 {
        if pass == 1 { world_destroy(&w) }
        w = world_make(seed)
        run(&w, seconds)
        hashes[pass] = world_hash(&w)
    }
    defer world_destroy(&w)
    bad := 0
    if hashes[0] != hashes[1] { bad += 1; fmt.eprintln("rerun differs") }
    stuck := 0
    for a in w.crowd.agents { if blocked(&w, a.pos) { stuck += 1 } }
    bad += stuck
    saved := render(&w, hashes[0] == hashes[1], shot)
    n := [2]int{}
    for u in w.units { n[u.team] += 1 }
    fmt.printfln("RTS seed=%d time=%ds winner=%d base_hp=%d/%d units=%d/%d trained=%d/%d kills=%d/%d order_changes=%d min_gap=%.2f in_rock=%d lost_sight=%d hash=%x rerun_match=%v shot=%s%s",
        seed, int(w.t), w.winner, max(w.teams[0].base_hp, 0), max(w.teams[1].base_hp, 0), n[0], n[1], w.teams[0].trained, w.teams[1].trained,
        w.teams[0].kills, w.teams[1].kills, w.order_changes, w.crowd.min_gap, stuck, w.lost_sight, hashes[0], hashes[0] == hashes[1], shot, saved ? "" : " (not saved)")
    if bad > 0 { os.exit(1) }
}
