package fps_arena

// Arena-shooter genre sample (GENRES.md G8): four bots play free-for-all in a
// seeded arena of crates and cover walls. Each bot is a capsule character
// controller (kcc3d.odin) driven by one shared behaviour tree (behavior.odin):
// engage what it sees, investigate what it heard or last saw, otherwise patrol
// along A* paths (pathfind.odin). Senses come from perception.odin: a sight
// cone with line of sight through the collision world, footsteps and gunshots
// heard (attenuated through walls), awareness that builds and decays, last
// known position. Weapons are hitscan with spread: the ray stops at the first
// wall, so nobody is hit through cover. Dead bots respawn at the spawn point
// farthest from everyone else.
// The match is simulated twice from the seed and must be hash-identical; no bot
// may end inside a crate or outside the arena. The final moment is rendered
// top-down headless (cones, tracers, scoreboard).
//   fps_arena [--seed N] [--seconds N] [--shot out.bmp]
// Prints one ARENA summary line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import SDL "vendor:sdl2"
import ve "../../src/core"

SIZE :: 40 // arena, m (and nav cells)
BOTS :: 4
HZ :: 60
DT :: f32(1) / HZ
MASK :: ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA
EYE :: f32(1.6)
FIRE_DT :: f32(0.15)
DAMAGE :: 12

Box :: struct { lo, hi: [3]f32 }

Bot :: struct {
    k:       ve.R3D_Kcc,
    yaw:     f32, // facing: (cos yaw, 0, sin yaw)
    hp:      int,
    dead_s:  f32, // > 0 while waiting to respawn
    cool:    f32,
    frags, deaths, shots, hits: int,
    sense:   ve.Perception,
    bt:      ve.Bt_Instance,
    path:    [dynamic][2]int,
    path_at: int,
    goal:    [2]int,
    target:  int, // bot being engaged (-1 none)
    strafe:  f32,
    strafe_s: f32,
    rng:     ve.Rng,
    state:   string, // last BT leaf (for the panel)
}

Tracer :: struct { a, b: [3]f32, age: f32, hit: bool }

Arena :: struct {
    world:   ve.R3D_Collision_World,
    boxes:   [dynamic]Box,
    nav:     ve.Nav_Grid,
    spawns:  [dynamic][2]int,
    bots:    [BOTS]Bot,
    tree:    ve.Bt_Tree,
    tracers: [dynamic]Tracer,
    t:       f32,
    cur:     int, // bot the BT is ticking
    wall_blocked: int, // shots stopped by cover
}

box_tris :: proc(tris: ^[dynamic]ve.R3D_Tri, b: Box) {
    l, h := b.lo, b.hi
    v := [8][3]f32{{l.x, l.y, l.z}, {h.x, l.y, l.z}, {h.x, l.y, h.z}, {l.x, l.y, h.z}, {l.x, h.y, l.z}, {h.x, h.y, l.z}, {h.x, h.y, h.z}, {l.x, h.y, h.z}}
    faces := [5][4]int{{4, 7, 6, 5}, {0, 1, 5, 4}, {1, 2, 6, 5}, {2, 3, 7, 6}, {3, 0, 4, 7}}
    for f in faces {
        append(tris, ve.r3d_tri_make(v[f[0]], v[f[1]], v[f[2]], MASK), ve.r3d_tri_make(v[f[0]], v[f[2]], v[f[3]], MASK))
    }
}

arena_make :: proc(a: ^Arena, seed: u64) {
    rng := ve.rng_make(seed)
    S :: f32(SIZE)
    // floor + four outer walls
    append(&a.boxes, Box{{-1, -1, -1}, {S + 1, 0, S + 1}})
    append(&a.boxes, Box{{-1, 0, -1}, {0, 4, S + 1}}, Box{{S, 0, -1}, {S + 1, 4, S + 1}}, Box{{0, 0, -1}, {S, 4, 0}}, Box{{0, 0, S}, {S, 4, S + 1}})
    // cover: crates and walls, mirrored into four quadrants (fair spawns)
    for _ in 0 ..< 5 {
        x, z := f32(ve.rng_range_i(&rng, 3, 16)), f32(ve.rng_range_i(&rng, 3, 16))
        w, d := f32(1), f32(1)
        switch ve.rng_range_i(&rng, 0, 2) {
        case 0: w, d = 1.5, 1.5 // crate
        case 1: w, d = f32(ve.rng_range_i(&rng, 3, 6)), 0.6 // wall
        case 2: w, d = 0.6, f32(ve.rng_range_i(&rng, 3, 6))
        }
        hgt: f32 = w > 2 || d > 2 ? 2.4 : 1.2
        for q in 0 ..< 4 {
            bx := q % 2 == 0 ? x : S - x - w
            bz := q < 2 ? z : S - z - d
            append(&a.boxes, Box{{bx, 0, bz}, {bx + w, hgt, bz + d}})
        }
    }
    tris: [dynamic]ve.R3D_Tri
    for b in a.boxes { box_tris(&tris, b) }
    ve.r3d_world_add_mesh(&a.world, tris)
    // nav: a cell is open when the capsule (r 0.4 + margin) fits
    a.nav = ve.nav_grid_make(SIZE, SIZE)
    for z in 0 ..< SIZE {
        for x in 0 ..< SIZE {
            c := [2]f32{f32(x) + 0.5, f32(z) + 0.5}
            open := x > 0 && z > 0 && x < SIZE - 1 && z < SIZE - 1
            for b in a.boxes[1:] { if c.x > b.lo.x - 0.6 && c.x < b.hi.x + 0.6 && c.y > b.lo.z - 0.6 && c.y < b.hi.z + 0.6 { open = false } }
            a.nav.cost[z * SIZE + x] = open ? 1 : ve.NAV_BLOCKED
        }
    }
    for p in ([8][2]int{{3, 3}, {36, 3}, {3, 36}, {36, 36}, {20, 3}, {20, 36}, {3, 20}, {36, 20}}) {
        q := p
        for ve.nav_cost(&a.nav, q) == ve.NAV_BLOCKED { q.x += 1 }
        append(&a.spawns, q)
    }
    // the shared behaviour tree
    t := &a.tree
    engage := ve.bt_sequence(t, ve.bt_condition(t, "enemy in sight?", cond_enemy), ve.bt_leaf(t, "engage", act_engage))
    investigate := ve.bt_sequence(t, ve.bt_condition(t, "suspicious?", cond_suspicious), ve.bt_leaf(t, "investigate", act_investigate))
    ve.bt_selector(t, engage, investigate, ve.bt_leaf(t, "patrol", act_patrol))
    for &b, i in a.bots {
        b.rng = ve.rng_stream(seed, u64(10 + i))
        ve.perception_init(&b.sense)
        ve.bt_instance_init(&b.bt, t)
        b.target = -1
        spawn(a, i, a.spawns[i * 3 % len(a.spawns)])
    }
}

arena_destroy :: proc(a: ^Arena) {
    for &b in a.bots { ve.perception_destroy(&b.sense); ve.bt_instance_destroy(&b.bt); delete(b.path) }
    ve.bt_destroy(&a.tree)
    ve.nav_grid_destroy(&a.nav)
    ve.r3d_world_destroy(&a.world)
    delete(a.boxes); delete(a.spawns); delete(a.tracers)
}

spawn :: proc(a: ^Arena, i: int, cell: [2]int) {
    b := &a.bots[i]
    b.k = ve.r3d_kcc_default()
    b.k.mask = ve.R3D_COL_PLAYER
    ve.r3d_kcc_place(&b.k, &a.world, {f32(cell.x) + 0.5, 0.2, f32(cell.y) + 0.5})
    b.hp = 100
    b.dead_s = 0
    b.yaw = math.atan2(20 - b.k.pos.z, 20 - b.k.pos.x)
    clear(&b.path)
    b.target = -1
}

eye_of :: proc(b: ^Bot) -> [3]f32 { return b.k.pos + {0, EYE, 0} }
fwd_of :: proc(yaw: f32) -> [3]f32 { return {math.cos(yaw), 0, math.sin(yaw)} }
cell_of :: proc(p: [3]f32) -> [2]int { return {int(p.x), int(p.z)} }

turn_to :: proc(b: ^Bot, dir: [3]f32, rate: f32) {
    want := math.atan2(dir.z, dir.x)
    d := math.mod(want - b.yaw + 3 * math.PI, 2 * math.PI) - math.PI
    b.yaw += min(max(d, -rate * DT), rate * DT)
}

// Follows the current path; returns true on arrival (or no path).
follow :: proc(a: ^Arena, b: ^Bot, goal: [2]int, speed: f32) -> (arrived: bool) {
    here := cell_of(b.k.pos)
    if goal != b.goal || len(b.path) == 0 {
        delete(b.path)
        path, ok := ve.nav_find_path(&a.nav, here, goal, 4000)
        b.path = path
        b.path_at = 1
        b.goal = goal
        if !ok { delete(b.path); b.path = nil; return true }
    }
    for b.path_at < len(b.path) {
        c := b.path[b.path_at]
        to := [3]f32{f32(c.x) + 0.5 - b.k.pos.x, 0, f32(c.y) + 0.5 - b.k.pos.z}
        if linalg.length(to) > 0.45 { break }
        b.path_at += 1
    }
    if b.path_at >= len(b.path) { ve.r3d_kcc_step(&b.k, &a.world, {}, DT); return true }
    c := b.path[b.path_at]
    to := linalg.normalize([3]f32{f32(c.x) + 0.5 - b.k.pos.x, 0, f32(c.y) + 0.5 - b.k.pos.z})
    turn_to(b, to, 8)
    ve.r3d_kcc_step(&b.k, &a.world, to * speed, DT)
    return false
}

// --- behaviour tree leaves (user = the arena, a.cur = the bot) ---------------

best_memory :: proc(b: ^Bot, seen_only: bool) -> (m: ve.Perception_Memory, ok: bool) {
    for x in b.sense.memories {
        if seen_only && !x.seen_now { continue }
        if !ok || x.awareness > m.awareness { m, ok = x, true }
    }
    return
}

cond_enemy :: proc(user: rawptr, dt: f32) -> ve.Bt_Status {
    a := (^Arena)(user)
    m, ok := best_memory(&a.bots[a.cur], true)
    return ok && m.awareness >= 0.5 && a.bots[m.target].dead_s == 0 ? .Success : .Failure
}

cond_suspicious :: proc(user: rawptr, dt: f32) -> ve.Bt_Status {
    a := (^Arena)(user)
    m, ok := best_memory(&a.bots[a.cur], false)
    return ok && m.awareness >= 0.15 ? .Success : .Failure
}

act_engage :: proc(user: rawptr, dt: f32) -> ve.Bt_Status {
    a := (^Arena)(user)
    b := &a.bots[a.cur]
    b.state = "engage"
    m, _ := best_memory(b, true)
    tgt := &a.bots[m.target]
    b.target = int(m.target)
    aim := tgt.k.pos + {0, 1.2, 0} - eye_of(b)
    turn_to(b, aim, 7)
    // strafe across the line of fire, flipping every 0.6-1.4 s
    b.strafe_s -= DT
    if b.strafe_s <= 0 { b.strafe = ve.rng_chance(&b.rng, 0.5) ? 1 : -1; b.strafe_s = ve.rng_range_f(&b.rng, 0.6, 1.4) }
    side := linalg.normalize([3]f32{-aim.z, 0, aim.x}) * b.strafe
    dist := linalg.length(aim)
    move := side * 0.7 + (dist > 14 ? linalg.normalize([3]f32{aim.x, 0, aim.z}) : {}) * 0.7
    ve.r3d_kcc_step(&b.k, &a.world, move * b.k.run_speed * 0.8, DT)
    fwd := fwd_of(b.yaw)
    flat := linalg.normalize([3]f32{aim.x, 0, aim.z})
    if b.cool == 0 && linalg.dot(fwd, flat) > 0.99 { fire(a, a.cur, aim / dist) }
    return .Running
}

act_investigate :: proc(user: rawptr, dt: f32) -> ve.Bt_Status {
    a := (^Arena)(user)
    b := &a.bots[a.cur]
    b.state = "investigate"
    b.target = -1
    m, _ := best_memory(b, false)
    goal := cell_of(m.last_pos)
    if ve.nav_cost(&a.nav, goal) == ve.NAV_BLOCKED { return .Failure }
    if follow(a, b, goal, b.k.run_speed * 0.75) {
        // reached the last known position and nothing there: lower the guard
        for &x in b.sense.memories { if x.target == m.target { x.awareness = min(x.awareness, 0.1) } }
        return .Success
    }
    return .Running
}

act_patrol :: proc(user: rawptr, dt: f32) -> ve.Bt_Status {
    a := (^Arena)(user)
    b := &a.bots[a.cur]
    b.state = "patrol"
    b.target = -1
    if len(b.path) == 0 || b.path_at >= len(b.path) {
        for {
            g := [2]int{ve.rng_range_i(&b.rng, 1, SIZE - 2), ve.rng_range_i(&b.rng, 1, SIZE - 2)}
            if ve.nav_cost(&a.nav, g) != ve.NAV_BLOCKED { b.goal = g; clear(&b.path); break }
        }
    }
    if follow(a, b, b.goal, b.k.walk_speed * 1.8) { return .Success }
    return .Running
}

// Hitscan: spread, the first wall stops it, then the nearest bot capsule.
fire :: proc(a: ^Arena, i: int, dir: [3]f32) {
    b := &a.bots[i]
    b.cool = FIRE_DT
    b.shots += 1
    spread := 0.02 + 0.02 * ve.r3d_kcc_horizontal_speed(&b.k) / b.k.run_speed
    d := linalg.normalize(dir + {ve.rng_range_f(&b.rng, -spread, spread), ve.rng_range_f(&b.rng, -spread, spread), ve.rng_range_f(&b.rng, -spread, spread)})
    o := eye_of(b)
    wall_t, _, wall_hit := ve.r3d_raycast(&a.world, o, d, 60, MASK)
    if !wall_hit { wall_t = 60 }
    best, best_t := -1, wall_t
    behind_wall := false // the ray would have hit its target if the wall were not there
    for &v, j in a.bots {
        if j == i || v.dead_s > 0 { continue }
        // ray vs vertical cylinder (r 0.4, feet to head) in the ground plane
        p := [2]f32{o.x - v.k.pos.x, o.z - v.k.pos.z}
        dd := [2]f32{d.x, d.z}
        A := linalg.dot(dd, dd)
        B := linalg.dot(p, dd)
        C := linalg.dot(p, p) - v.k.radius * v.k.radius
        disc := B * B - A * C
        if A < 1e-8 || disc < 0 { continue }
        t := (-B - math.sqrt(disc)) / A
        if t <= 0 { continue }
        y := o.y + d.y * t
        if y < v.k.pos.y || y > v.k.pos.y + v.k.height { continue }
        if t >= wall_t { if j == b.target { behind_wall = true }; continue }
        if t < best_t { best, best_t = j, t }
    }
    if best < 0 && behind_wall { a.wall_blocked += 1 }
    append(&a.tracers, Tracer{a = o, b = o + d * best_t, hit = best >= 0})
    // the shot is loud: everyone may hear it
    for &v, j in a.bots {
        if j == i || v.dead_s > 0 { continue }
        pc := ve.Perceiver{eye = eye_of(&v), forward = fwd_of(v.yaw), sight_range = 30, fov_deg = 100, hearing = 1, mask = MASK}
        if s := ve.perceive_sound(&pc, &a.world, o, 35); s > 0 { ve.perception_sense(&v.sense, u64(i), b.k.pos, 0, s, DT) }
    }
    if best < 0 { return }
    v := &a.bots[best]
    b.hits += 1
    v.hp -= DAMAGE
    // getting shot tells you where from
    ve.perception_sense(&v.sense, u64(i), b.k.pos, 0, 1, DT)
    if v.hp <= 0 {
        v.dead_s = 2
        v.deaths += 1
        b.frags += 1
        for &x in b.sense.memories { if x.target == u64(best) { x.awareness = 0 } }
    }
}

step :: proc(a: ^Arena) {
    a.t += DT
    for &tr in a.tracers { tr.age += DT }
    for len(a.tracers) > 0 && a.tracers[0].age > 0.4 { ordered_remove(&a.tracers, 0) }
    // senses
    for &b, i in a.bots {
        if b.dead_s > 0 { continue }
        pc := ve.Perceiver{eye = eye_of(&b), forward = fwd_of(b.yaw), sight_range = 30, fov_deg = 100, hearing = 1, mask = MASK}
        for &v, j in a.bots {
            if j == i || v.dead_s > 0 { continue }
            sight := ve.perceive_sight(&pc, &a.world, eye_of(&v) - {0, 0.3, 0})
            steps := ve.r3d_kcc_horizontal_speed(&v.k) > 3 ? ve.perceive_sound(&pc, &a.world, v.k.pos, 7) : 0
            ve.perception_sense(&b.sense, u64(j), v.k.pos, sight, steps, DT)
        }
    }
    // brains + movement
    for &b, i in a.bots {
        if b.dead_s > 0 {
            b.dead_s -= DT
            if b.dead_s <= 0 {
                // the spawn farthest from every living bot
                best, best_d := 0, f32(-1)
                for s, si in a.spawns {
                    near := f32(1e9)
                    for &v, j in a.bots { if j != i && v.dead_s == 0 { near = min(near, linalg.length([2]f32{f32(s.x) - v.k.pos.x, f32(s.y) - v.k.pos.z})) } }
                    if near > best_d { best, best_d = si, near }
                }
                spawn(a, i, a.spawns[best])
            }
            continue
        }
        b.cool = max(b.cool - DT, 0)
        a.cur = i
        ve.bt_tick(&a.tree, &b.bt, a, DT)
    }
    for &b in a.bots { ve.perception_update(&b.sense, DT) }
}

arena_hash :: proc(a: ^Arena) -> u64 {
    buf: [dynamic]u8
    defer delete(buf)
    for &b in a.bots {
        append(&buf, ..mem.ptr_to_bytes(&b.k.pos))
        append(&buf, ..mem.ptr_to_bytes(&b.hp))
        append(&buf, ..mem.ptr_to_bytes(&b.frags))
        append(&buf, ..mem.ptr_to_bytes(&b.shots))
    }
    return ve.ser_hash(buf[:])
}

render :: proc(a: ^Arena, rerun_ok: bool, path: string) -> bool {
    C :: 14
    PANEL :: 300
    SW, SH :: SIZE * C + PANEL, SIZE * C
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    SDL.SetRenderDrawColor(ren, 52, 54, 58, 255)
    SDL.RenderClear(ren)
    px :: proc(p: [3]f32) -> [2]i32 { return {i32(p.x * C), i32(p.z * C)} }
    border := SDL.Rect{0, 0, SIZE * C, SIZE * C}
    SDL.SetRenderDrawColor(ren, 150, 140, 125, 255)
    SDL.RenderDrawRect(ren, &border)
    for b in a.boxes[5:] { // cover only (0 = floor, 1-4 = outer walls)
        tall := b.hi.y > 2
        c: u8 = tall ? 150 : 115
        SDL.SetRenderDrawColor(ren, c, c - 10, c - 25, 255)
        lo, hi := px(b.lo), px(b.hi)
        r := SDL.Rect{lo.x, lo.y, max(hi.x - lo.x, 1), max(hi.y - lo.y, 1)}
        SDL.RenderFillRect(ren, &r)
    }
    colors := [BOTS][3]u8{{240, 80, 70}, {80, 150, 250}, {250, 210, 70}, {110, 220, 110}}
    for tr in a.tracers {
        p, q := px(tr.a), px(tr.b)
        SDL.SetRenderDrawColor(ren, 255, tr.hit ? 90 : 240, 90, 255)
        SDL.RenderDrawLine(ren, p.x, p.y, q.x, q.y)
    }
    for &b, i in a.bots {
        if b.dead_s > 0 { continue }
        c := colors[i]
        p := px(b.k.pos)
        // sight cone edges
        SDL.SetRenderDrawColor(ren, c[0] / 2, c[1] / 2, c[2] / 2, 255)
        for s in ([2]f32{-1, 1}) {
            e := px(b.k.pos + fwd_of(b.yaw + s * math.to_radians(f32(50))) * 6)
            SDL.RenderDrawLine(ren, p.x, p.y, e.x, e.y)
        }
        SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], 255)
        r := SDL.Rect{p.x - 6, p.y - 6, 12, 12}
        SDL.RenderFillRect(ren, &r)
        f := px(b.k.pos + fwd_of(b.yaw) * 1.2)
        SDL.RenderDrawLine(ren, p.x, p.y, f.x, f.y)
    }
    ui: ve.Ui
    th := ve.UI_THEME_DEFAULT
    th.text_scale = 1.5
    ve.ui_init(&ui, th)
    defer ve.ui_destroy(&ui)
    ve.ui_begin(&ui, {}, f32(SIZE * C + 8), 8, PANEL - 16)
    ve.ui_label(&ui, "VoidEngine arena (free for all)")
    ve.ui_label(&ui, fmt.tprintf("time %.0f s", a.t))
    ve.ui_label(&ui, "bot frags deaths acc  state")
    for &b, i in a.bots {
        ve.ui_rect(&ui, {f32(SIZE * C + 14), ui.cursor.y + 3, 10, 10}, {colors[i][0], colors[i][1], colors[i][2], 255})
        ui.cursor.x += 18
        acc := b.shots > 0 ? 100 * b.hits / b.shots : 0
        ve.ui_label(&ui, fmt.tprintf("%d  %3d  %3d  %2d%%  %s", i + 1, b.frags, b.deaths, acc, b.dead_s > 0 ? "dead" : b.state))
        ui.cursor.x -= 18
    }
    ve.ui_label(&ui, fmt.tprintf("shots stopped by cover %d", a.wall_blocked))
    ve.ui_label(&ui, fmt.tprintf("rerun identical: %v", rerun_ok))
    ve.ui_draw_sdl(ve.ui_end(&ui), ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

main :: proc() {
    seed: u64 = 2
    seconds := 120
    shot := "fps_arena.bmp"
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v
        case args[i] == "--seconds" && i + 1 < len(args): i += 1; v, _ := strconv.parse_int(args[i]); seconds = max(v, 1)
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        }
    }
    hashes: [2]u64
    a := new(Arena)
    defer free(a)
    for pass in 0 ..< 2 {
        if pass == 1 { arena_destroy(a); a^ = {} }
        arena_make(a, seed)
        for a.t < f32(seconds) { step(a); free_all(context.temp_allocator) }
        hashes[pass] = arena_hash(a)
    }
    defer arena_destroy(a)
    bad := 0
    if hashes[0] != hashes[1] { bad += 1; fmt.eprintln("rerun differs") }
    inside := 0
    frags, shots, hits := 0, 0, 0
    for &b, i in a.bots {
        frags += b.frags; shots += b.shots; hits += b.hits
        if b.dead_s > 0 { continue }
        p := b.k.pos
        if p.x < 0 || p.z < 0 || p.x > SIZE || p.z > SIZE || p.y < -0.5 { inside += 1; fmt.eprintfln("bot %d outside the arena at %v", i, p) }
        for bx in a.boxes[1:] {
            if p.x > bx.lo.x + 0.05 && p.x < bx.hi.x - 0.05 && p.z > bx.lo.z + 0.05 && p.z < bx.hi.z - 0.05 && p.y < bx.hi.y - 0.05 { inside += 1; fmt.eprintfln("bot %d inside a box at %v", i, p) }
        }
    }
    bad += inside
    if frags == 0 { bad += 1; fmt.eprintln("nobody scored") }
    saved := render(a, hashes[0] == hashes[1], shot)
    fmt.printfln("ARENA seed=%d time=%ds frags=%d/%d/%d/%d shots=%d hits=%d acc=%d%% cover_saves=%d inside=%d hash=%x rerun_match=%v shot=%s%s",
        seed, seconds, a.bots[0].frags, a.bots[1].frags, a.bots[2].frags, a.bots[3].frags, shots, hits, shots > 0 ? 100 * hits / shots : 0, a.wall_blocked, inside, hashes[0], hashes[0] == hashes[1], shot, saved ? "" : " (not saved)")
    if bad > 0 { os.exit(1) }
}
