package stealth_yard

// Simulation: a walled yard at night in three courts, four guards and you.
// You (the controller of kcc3d.odin under the over-the-shoulder camera of
// cover3d.odin) cross from the west wall to the lit gate in the east wall.
// Crouching is slow and silent, walking is heard close by, running far.
// Cover (cover3d.odin) is found from the collision world alone: press into a
// wall to take it, slide to its edges, peek, vault the low ones.
// Guards share one behaviour tree (behavior.odin): chase what they see,
// investigate what they heard or half saw (and bodies they find), otherwise
// walk their patrol routes on A* paths (pathfind.odin). Their senses come
// from perception.odin: a sight cone blocked by the walls (crouching behind
// low cover hides you), footsteps heard through walls, awareness that rises
// while sensed and decays. A guard fully aware of you has caught you.
// From behind (or unnoticed) within reach you can take a guard down; a guard
// who finds a body searches harder. Win: reach the gate unseen. Lose: caught.
// Fixed 60 Hz, deterministic from the seed and the player's inputs.

import "core:math"
import "core:math/linalg"
import "core:mem"
import ve "voidengine:core"

W :: 44 // yard, m (and nav cells) along x
H :: 30 // along z
GUARDS :: 4
HZ :: 60
DT :: f32(1) / HZ
MASK :: ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA
WALL_H :: f32(3.5)
EYE :: f32(1.6)
CROUCH_EYE :: f32(1.0)
CROUCH_SPEED :: f32(1.8)
WALK_SPEED :: f32(2.6)
RUN_SPEED :: f32(4.6)
GUARD_WALK :: f32(1.35)
GUARD_RUN :: f32(3.2)
SIGHT_RANGE :: f32(14)
SIGHT_FOV :: f32(80)
TAKEDOWN_REACH :: f32(2.0)
TAKEDOWN_S :: f32(0.9) // the player is busy this long
DAWN_S :: f32(480)     // 8:00: the shift changes and you are found
EXIT_LO :: [2]f32{41.5, 12.5}
EXIT_HI :: [2]f32{44, 17.5}
START :: [3]f32{2.5, 0, 15}
PLAYER_ID :: u64(1)
BODY_ID :: u64(100) // + guard index: a body on the ground
NOISE_RUN :: f32(9)
NOISE_WALK :: f32(3.2)
NOISE_TAKEDOWN :: f32(4.5)

Box :: struct { lo, hi: [3]f32 }

Guard :: struct {
    k:        ve.R3D_Kcc,
    yaw:      f32, // facing: (cos yaw, 0, sin yaw)
    route:    [dynamic][3]f32, // patrol: x, z, look yaw at the stop (radians)
    wp:       int,
    wait:     f32,
    sense:    ve.Perception,
    bt:       ve.Bt_Instance,
    path:     [dynamic][2]int,
    path_at:  int,
    goal:     [2]int,
    look_t:   f32,  // looking around at an investigated spot
    state:    string,
    down:     bool, // taken down
    down_t:   f32,  // seconds since
    push:     [3]f32, // the takedown's direction (the fall)
    alerted:  bool, // found a body: wider eyes
    found:    bit_set[0 ..< GUARDS], // bodies already reported
    rng:      ve.Rng,
    walked:   f32,  // metres (the check)
}

Player :: struct {
    k:        ve.R3D_Kcc,
    yaw:      f32, // facing (cos yaw, 0, sin yaw)
    rig:      ve.R3D_Shoulder_Rig,
    cover:    ve.R3D_Cover,
    crouch:   bool,
    noise:    f32, // radius heard this step (m)
    busy:     f32, // > 0 while a takedown plays
    victim:   int,
    takedowns: int,
    vaults:   int,
    covers:   int,
}

Event :: enum u8 { Step, Crouch, Cover, Vault, Takedown, Spotted, Alarm, Body, Caught, Exit }

Player_Input :: struct {
    move:     [2]f32, // x right, y forward (-1..1)
    look:     [2]f32, // radians to turn this step: x right, y down
    run:      bool,   // held
    crouch:   bool,   // pressed: toggle
    cover:    bool,   // pressed: take / leave cover
    vault:    bool,   // pressed
    aim:      bool,   // held: peek
    takedown: bool,   // pressed
    swap:     bool,   // pressed: shoulder swap
}

Yard :: struct {
    world:    ve.R3D_Collision_World,
    boxes:    [dynamic]Box,
    nav:      ve.Nav_Grid,
    guards:   [GUARDS]Guard,
    player:   Player,
    tree:     ve.Bt_Tree,
    t:        f32,
    steps:    int,
    cur:      int,
    events:   bit_set[Event],
    caught_by: int, // -1 none
    escaped:  bool,
    spotted:  int,  // times a guard's awareness of you crossed one half
    bodies_found: int,
    peak:     f32,  // the highest awareness of you this round
    downs_now: [dynamic]int, // guards taken down this step (the window starts their ragdolls)
    intruder: bool, // false: the yard without a player (the patrol check)
    rag_world: ve.R3D_Body_World,
    rag_skeleton: ve.R3D_Skeleton,
    ragdolls: [GUARDS]ve.R3D_Ragdoll,
    rag_local: [ve.R3D_RAGDOLL_HUMANOID_NODES]ve.R3D_Trs,
    rag_global: [ve.R3D_RAGDOLL_HUMANOID_NODES]linalg.Matrix4f32,
}

box_tris :: proc(tris: ^[dynamic]ve.R3D_Tri, b: Box) {
    l, h := b.lo, b.hi
    v := [8][3]f32{{l.x, l.y, l.z}, {h.x, l.y, l.z}, {h.x, l.y, h.z}, {l.x, l.y, h.z}, {l.x, h.y, l.z}, {h.x, h.y, l.z}, {h.x, h.y, h.z}, {l.x, h.y, h.z}}
    faces := [5][4]int{{4, 7, 6, 5}, {0, 4, 5, 1}, {1, 5, 6, 2}, {2, 6, 7, 3}, {3, 7, 4, 0}} // wound outward (ragdolls rely on the face normals)
    for f in faces {
        append(tris, ve.r3d_tri_make(v[f[0]], v[f[1]], v[f[2]], MASK), ve.r3d_tri_make(v[f[0]], v[f[2]], v[f[3]], MASK))
    }
}

// The yard: outer walls, two partitions with gaps between the courts,
// low walls (vaultable, crouch behind them) and tall crates.
LOW :: f32(1.0)
TALL :: f32(2.3)
LAYOUT := [?][5]f32{ // x0, z0, x1, z1, height
    {14, 0, 14.6, 8, WALL_H}, {14, 12, 14.6, 24, WALL_H},                              // partition A (gaps z 8-12, 24-30)
    {29, 0, 29.6, 6, WALL_H}, {29, 10, 29.6, 20, WALL_H}, {29, 25, 29.6, 30, WALL_H},  // partition B (gaps z 6-10, 20-25)
    // west court
    {6, 9, 9, 9.6, LOW}, {6, 20.4, 9, 21, LOW}, {10, 13.6, 11.4, 15.0, TALL}, {4, 4, 5.4, 5.4, TALL}, {4, 25, 5.4, 26.4, TALL},
    // middle court
    {18, 15, 21, 15.6, LOW}, {22.4, 6, 23, 10, LOW}, {17, 9, 18.2, 10.2, LOW}, {19, 21, 20.5, 22.5, TALL}, {24, 17, 25.5, 18.5, TALL}, {17, 2.2, 18.4, 3.6, TALL},
    // east court
    {34, 12, 34.6, 16, LOW}, {31, 18, 33, 18.6, LOW}, {36, 5, 37.5, 6.5, TALL}, {36, 23, 37.5, 24.5, TALL}, {32.5, 8.6, 33.7, 9.8, LOW},
}

// Patrol routes: x, z, the yaw to look along at the stop (degrees, + toward +z).
ROUTES := [GUARDS][]([3]f32){
    {{11.5, 3, 90}, {11.5, 27, -90}},                         // west: along the inside of partition A
    {{17, 5.5, 0}, {26.5, 5.5, 90}, {26.5, 26, 180}, {17, 26, -90}}, // middle: round the court
    {{32, 3, 90}, {32, 27, -90}},                             // east: along partition B
    {{39, 9, 90}, {39, 21, -90}},                             // the gate: pacing before it
}

yard_make :: proc(y: ^Yard, seed: u64, intruder := true) {
    y.caught_by = -1
    y.intruder = intruder
    // floor + outer walls
    append(&y.boxes, Box{{-1, -1, -1}, {W + 1, 0, H + 1}})
    append(&y.boxes, Box{{-1, 0, -1}, {0, WALL_H, H + 1}}, Box{{W, 0, -1}, {W + 1, WALL_H, H + 1}}, Box{{0, 0, -1}, {W, WALL_H, 0}}, Box{{0, 0, H}, {W, WALL_H, H + 1}})
    for b in LAYOUT { append(&y.boxes, Box{{b[0], 0, b[1]}, {b[2], b[4], b[3]}}) }
    tris: [dynamic]ve.R3D_Tri
    for b in y.boxes { box_tris(&tris, b) }
    ve.r3d_world_add_mesh(&y.world, tris)
    ve.scene_level_collide(&studio_level, &y.world, MASK)
    // nav: a cell is open when a capsule (r 0.4 + margin) fits
    y.nav = ve.nav_grid_make(W, H)
    for z in 0 ..< H {
        for x in 0 ..< W {
            c := [2]f32{f32(x) + 0.5, f32(z) + 0.5}
            open := true
            for b in y.boxes[1:] { if c.x > b.lo.x - 0.55 && c.x < b.hi.x + 0.55 && c.y > b.lo.z - 0.55 && c.y < b.hi.z + 0.55 { open = false } }
            // Level tab pieces: the guards walk round whatever they cannot step over
            if ve.scene_level_blocks(&studio_level, {c.x - 0.55, 0.4, c.y - 0.55}, {c.x + 0.55, 1.8, c.y + 0.55}) { open = false }
            y.nav.cost[z * W + x] = open ? 1 : ve.NAV_BLOCKED
        }
    }
    // the guards' shared tree
    t := &y.tree
    chase := ve.bt_sequence(t, ve.bt_condition(t, "sees you?", cond_sees), ve.bt_leaf(t, "chase", act_chase))
    search := ve.bt_sequence(t, ve.bt_condition(t, "suspicious?", cond_suspicious), ve.bt_leaf(t, "investigate", act_investigate))
    ve.bt_selector(t, chase, search, ve.bt_leaf(t, "patrol", act_patrol))
    for &g, i in y.guards {
        g.rng = ve.rng_stream(seed, u64(20 + i))
        ve.perception_init(&g.sense)
        g.sense.gain_sight = 1.25
        g.sense.decay = 0.12
        ve.bt_instance_init(&g.bt, t)
        for p in ROUTES[i] { append(&g.route, [3]f32{p.x, p.y, math.to_radians(p.z)}) }
        // the seed sets where along the route each guard starts and its pace
        g.wp = ve.rng_range_i(&g.rng, 0, len(g.route) - 1)
        a, b := g.route[g.wp], g.route[(g.wp + 1) % len(g.route)]
        s := ve.rng_range_f(&g.rng, 0.1, 0.7)
        at := linalg.lerp([2]f32{a.x, a.y}, [2]f32{b.x, b.y}, s)
        g.wp = (g.wp + 1) % len(g.route)
        g.k = ve.r3d_kcc_default()
        g.k.mask = ve.R3D_COL_PLAYER
        g.k.walk_speed = GUARD_WALK * ve.rng_range_f(&g.rng, 0.92, 1.08)
        g.k.run_speed = GUARD_RUN
        ve.r3d_kcc_place(&g.k, &y.world, {at.x, 0.2, at.y})
        g.yaw = math.atan2(b.y - a.y, b.x - a.x)
        g.state = "patrol"
    }
    p := &y.player
    p.k = ve.r3d_kcc_default()
    p.k.mask = ve.R3D_COL_PLAYER
    p.k.walk_speed, p.k.run_speed = WALK_SPEED, RUN_SPEED
    ve.r3d_kcc_place(&p.k, &y.world, START + {0, 0.2, 0})
    if !intruder { p.k.pos = {-5, 0, -5} } // out of the yard: the guards' patrol alone
    p.yaw = 0
    p.rig = ve.r3d_shoulder_rig_default()
    p.rig.yaw = math.PI / 2 // looking east (+x)
    p.rig.pitch = math.to_radians(f32(-12))
    p.victim = -1
    // One shared rigid-body world; each guard's group excludes only itself.
    ve.r3d_bodies_init(&y.rag_world)
    y.rag_world.mask = MASK
    ve.r3d_ragdoll_humanoid_skeleton(&y.rag_skeleton)
    for &g, i in y.guards {
        ve.r3d_ragdoll_humanoid_pose(&y.rag_skeleton, g.k.pos, g.yaw, y.rag_local[:], y.rag_global[:])
        ve.r3d_ragdoll_init(&y.ragdolls[i], &y.rag_world, y.rag_global[:], ve.R3D_RAGDOLL_HUMANOID_DEFS[:], u32(100 + i))
    }
}

yard_destroy :: proc(y: ^Yard) {
    for &g in y.guards { ve.perception_destroy(&g.sense); ve.bt_instance_destroy(&g.bt); delete(g.path); delete(g.route) }
    for &r in y.ragdolls { ve.r3d_ragdoll_destroy(&r) }
    ve.r3d_ragdoll_humanoid_skeleton_destroy(&y.rag_skeleton)
    ve.r3d_bodies_destroy(&y.rag_world)
    ve.bt_destroy(&y.tree)
    ve.nav_grid_destroy(&y.nav)
    ve.r3d_world_destroy(&y.world)
    delete(y.boxes); delete(y.downs_now)
}

fwd_of :: proc(yaw: f32) -> [3]f32 { return {math.cos(yaw), 0, math.sin(yaw)} }
cell_of :: proc(p: [3]f32) -> [2]int { return {int(p.x), int(p.z)} }
wrap_angle :: proc(a: f32) -> f32 { return math.mod(a + 3 * math.PI, 2 * math.PI) - math.PI }
flat :: proc(v: [3]f32) -> [3]f32 { return {v.x, 0, v.z} }

turn_to :: proc(yaw: ^f32, dir: [3]f32, rate: f32) {
    if dir.x * dir.x + dir.z * dir.z < 1e-8 { return }
    d := wrap_angle(math.atan2(dir.z, dir.x) - yaw^)
    yaw^ = wrap_angle(yaw^ + min(max(d, -rate * DT), rate * DT))
}

guard_eye :: proc(g: ^Guard) -> [3]f32 { return g.k.pos + {0, EYE, 0} }

// Where the player's head is (crouched, in low cover, peeking over it).
player_head :: proc(p: ^Player) -> [3]f32 {
    stand := p.crouch ? CROUCH_EYE : EYE
    return p.k.pos + {0, ve.r3d_cover_eye_height(&p.cover, stand), 0}
}

// Follow an A* path to goal at speed; true on arrival (or no path).
follow :: proc(y: ^Yard, g: ^Guard, goal: [2]int, speed: f32) -> (arrived: bool) {
    here := cell_of(g.k.pos)
    if goal != g.goal || len(g.path) == 0 {
        delete(g.path)
        path, ok := ve.nav_find_path(&y.nav, open_cell(y, g.k.pos), goal, 6000)
        g.path, g.path_at, g.goal = path, 1, goal
        if !ok { delete(g.path); g.path = nil; return true }
    }
    _ = here
    for g.path_at < len(g.path) {
        c := g.path[g.path_at]
        if linalg.length([3]f32{f32(c.x) + 0.5 - g.k.pos.x, 0, f32(c.y) + 0.5 - g.k.pos.z}) > 0.45 { break }
        g.path_at += 1
    }
    if g.path_at >= len(g.path) { ve.r3d_kcc_step(&g.k, &y.world, {}, DT); return true }
    c := g.path[g.path_at]
    to := linalg.normalize([3]f32{f32(c.x) + 0.5 - g.k.pos.x, 0, f32(c.y) + 0.5 - g.k.pos.z})
    turn_to(&g.yaw, to, 6)
    before := g.k.pos
    ve.r3d_kcc_step(&g.k, &y.world, to * speed, DT)
    g.walked += linalg.length(flat(g.k.pos - before))
    return false
}

// The nav cell under p, or the nearest open one.
open_cell :: proc(y: ^Yard, p: [3]f32) -> [2]int {
    c := cell_of(p)
    if ve.nav_cost(&y.nav, c) != ve.NAV_BLOCKED { return c }
    best, best_d := c, f32(1e9)
    for dz in -2 ..= 2 {
        for dx in -2 ..= 2 {
            q := c + {dx, dz}
            if ve.nav_cost(&y.nav, q) == ve.NAV_BLOCKED { continue }
            d := linalg.length([2]f32{f32(q.x) + 0.5 - p.x, f32(q.y) + 0.5 - p.z})
            if d < best_d { best, best_d = q, d }
        }
    }
    return best
}

// --- behaviour tree leaves (user = the yard, y.cur = the guard) -------------

awareness_of_player :: proc(g: ^Guard) -> (m: ve.Perception_Memory, ok: bool) { return ve.perception_get(&g.sense, PLAYER_ID) }

cond_sees :: proc(user: rawptr, dt: f32) -> ve.Bt_Status {
    y := (^Yard)(user)
    m, ok := awareness_of_player(&y.guards[y.cur])
    return ok && m.seen_now && m.awareness >= 0.5 ? .Success : .Failure
}

cond_suspicious :: proc(user: rawptr, dt: f32) -> ve.Bt_Status {
    y := (^Yard)(user)
    for m in y.guards[y.cur].sense.memories { if m.awareness >= 0.25 { return .Success } }
    return .Failure
}

act_chase :: proc(user: rawptr, dt: f32) -> ve.Bt_Status {
    y := (^Yard)(user)
    g := &y.guards[y.cur]
    g.state = "chase"
    m, _ := awareness_of_player(g)
    to := flat(m.last_pos - g.k.pos)
    turn_to(&g.yaw, to, 7)
    l := linalg.length(to)
    before := g.k.pos
    ve.r3d_kcc_step(&g.k, &y.world, l > 1.2 ? to / l * GUARD_RUN : {}, DT)
    g.walked += linalg.length(flat(g.k.pos - before))
    return .Running
}

act_investigate :: proc(user: rawptr, dt: f32) -> ve.Bt_Status {
    y := (^Yard)(user)
    g := &y.guards[y.cur]
    g.state = "investigate"
    best: ^ve.Perception_Memory
    for &m in g.sense.memories { if best == nil || m.awareness > best.awareness { best = &m } }
    goal := open_cell(y, best.last_pos)
    if g.look_t > 0 || follow(y, g, goal, GUARD_WALK * 1.4) {
        // there: look around (a slow turn), then lower the guard
        g.look_t += DT
        g.yaw = wrap_angle(g.yaw + 1.6 * DT)
        if best.target >= BODY_ID && int(best.target - BODY_ID) < GUARDS {
            j := int(best.target - BODY_ID)
            if j not_in g.found { g.found += {j}; g.alerted = true; y.bodies_found += 1; y.events += {.Body} }
        }
        if g.look_t > 3.5 {
            g.look_t = 0
            for &m in g.sense.memories { m.awareness = min(m.awareness, 0.1) }
            clear(&g.path)
            return .Success
        }
    }
    return .Running
}

act_patrol :: proc(user: rawptr, dt: f32) -> ve.Bt_Status {
    y := (^Yard)(user)
    g := &y.guards[y.cur]
    g.state = "patrol"
    g.look_t = 0
    w := g.route[g.wp]
    if g.wait > 0 {
        g.wait -= DT
        turn_to(&g.yaw, fwd_of(w.z), 1.5)
        ve.r3d_kcc_step(&g.k, &y.world, {}, DT)
        if g.wait <= 0 { g.wp = (g.wp + 1) % len(g.route); clear(&g.path) }
        return .Running
    }
    if follow(y, g, open_cell(y, {w.x, 0, w.y}), g.k.walk_speed) { g.wait = ve.rng_range_f(&g.rng, 1.6, 2.6) }
    return .Running
}

// --- the player --------------------------------------------------------------

// Switch a standing guard's animated pose to physical animation, carrying its
// velocity and the takedown push. The same function is used by play and shots.
guard_start_ragdoll :: proc(y: ^Yard, i: int, push: [3]f32) {
    g := &y.guards[i]
    ve.r3d_ragdoll_humanoid_pose(&y.rag_skeleton, g.k.pos, g.yaw, y.rag_local[:], y.rag_global[:])
    ve.r3d_ragdoll_activate(&y.ragdolls[i], y.rag_global[:], g.k.vel, push * 1.4, 0)
}

// A guard the player can take down now: standing, within reach, and either
// facing away or not yet onto the player. -1 none.
takedown_target :: proc(y: ^Yard) -> int {
    p := &y.player
    if p.busy > 0 || p.cover.phase == .Vault { return -1 }
    best, best_d := -1, TAKEDOWN_REACH
    for &g, i in y.guards {
        if g.down { continue }
        d := flat(p.k.pos - g.k.pos)
        l := linalg.length(d)
        if l > best_d || l < 1e-4 { continue }
        behind := linalg.dot(fwd_of(g.yaw), d / l) < 0.25
        m, _ := awareness_of_player(&g)
        if behind || m.awareness < 0.5 { best, best_d = i, l }
    }
    return best
}

player_step :: proc(y: ^Yard, in_: Player_Input) {
    p := &y.player
    r := &p.rig
    r.yaw = wrap_angle(r.yaw + in_.look.x)
    r.pitch = clamp(r.pitch - in_.look.y, r.pitch_min, r.pitch_max)
    if in_.swap { ve.r3d_shoulder_rig_swap(r) }
    p.noise = 0
    if p.busy > 0 { // a takedown: hold still, face the guard
        p.busy -= DT
        if p.victim >= 0 { turn_to(&p.yaw, flat(y.guards[p.victim].k.pos - p.k.pos), 8) }
        ve.r3d_kcc_step(&p.k, &y.world, {}, DT)
        return
    }
    if in_.crouch { p.crouch = !p.crouch; y.events += {.Crouch} }
    fwd, right := ve.r3d_shoulder_rig_ground(r)
    m := in_.move
    if l := linalg.length(m); l > 1 { m /= l }
    // cover: the stick along the wall goes to the side the camera sees as right
    cin := ve.R3D_Cover_Input{take = in_.cover, aim = in_.aim, vault = in_.vault, facing = linalg.length(m) > 0.2 ? right * m.x + fwd * m.y : fwd}
    if p.cover.phase == .In || p.cover.phase == .Peek {
        into := -p.cover.spot.normal
        wall_right := linalg.cross(into, [3]f32{0, 1, 0})
        world := right * m.x + fwd * m.y
        cin.move = {linalg.dot(world, wall_right), linalg.dot(world, into)}
    }
    moved, ev := ve.r3d_cover_update(&p.cover, &p.k, &y.world, MASK, cin, DT)
    if .Entered in ev { p.covers += 1; y.events += {.Cover} }
    if .Vaulted in ev { p.vaults += 1; y.events += {.Vault} }
    if p.cover.phase != .None { p.noise = p.cover.phase == .Vault ? NOISE_WALK : 0 }
    if p.cover.phase == .In || p.cover.phase == .Peek { turn_to(&p.yaw, -p.cover.spot.normal, 10) }
    if !moved {
        running := in_.run && !p.crouch
        if in_.run && p.crouch { p.crouch = false }
        speed := p.crouch ? CROUCH_SPEED : running ? RUN_SPEED : WALK_SPEED
        wish := (right * m.x + fwd * m.y) * speed
        ve.r3d_kcc_step(&p.k, &y.world, wish, DT)
        if linalg.length(wish) > 0.1 { turn_to(&p.yaw, wish, 10) }
        v := ve.r3d_kcc_horizontal_speed(&p.k)
        if !p.crouch && v > 0.5 { p.noise = running && v > 3 ? NOISE_RUN : NOISE_WALK; if y.steps % 24 == 0 { y.events += {.Step} } }
    }
    // a takedown from behind
    if in_.takedown {
        if j := takedown_target(y); j >= 0 {
            g := &y.guards[j]
            g.down, g.down_t = true, 0
            g.push = linalg.normalize0(flat(g.k.pos - p.k.pos))
            g.state = "down"
            guard_start_ragdoll(y, j, g.push)
            p.busy, p.victim = TAKEDOWN_S, j
            p.takedowns += 1
            p.noise = NOISE_TAKEDOWN
            if p.cover.phase != .None { p.cover.phase = .None }
            append(&y.downs_now, j)
            y.events += {.Takedown}
        }
    }
    if p.k.pos.x >= EXIT_LO.x && p.k.pos.z >= EXIT_LO.y && p.k.pos.z <= EXIT_HI.y { y.escaped = true; y.events += {.Exit} }
}

// Sight of the player for guard g: the head point (crouched lower, behind
// low cover hidden), weaker for a crouched shape beyond a few metres and for
// a still one; up close nothing hides you.
sight_of_player :: proc(y: ^Yard, g: ^Guard, pc: ^ve.Perceiver) -> f32 {
    p := &y.player
    s := ve.perceive_sight(pc, &y.world, player_head(p))
    if s <= 0 {
        // the body: standing in the open shows the chest too
        if p.crouch || p.cover.phase != .None { return 0 }
        s = ve.perceive_sight(pc, &y.world, p.k.pos + {0, 1.0, 0})
        if s <= 0 { return 0 }
    }
    d := linalg.length(flat(p.k.pos - g.k.pos))
    vis: f32 = 1
    if p.crouch && d > 3 { vis *= 0.55 }
    if ve.r3d_kcc_horizontal_speed(&p.k) < 0.3 && d > 4 { vis *= 0.75 }
    if ve.r3d_kcc_horizontal_speed(&p.k) > 3 { vis *= 1.3 }
    return s * vis
}

perceiver_of :: proc(g: ^Guard) -> ve.Perceiver {
    return {eye = guard_eye(g), forward = fwd_of(g.yaw), sight_range = g.alerted ? SIGHT_RANGE + 3 : SIGHT_RANGE,
            fov_deg = g.alerted ? SIGHT_FOV + 25 : SIGHT_FOV, hearing = g.alerted ? 1.3 : 1, mask = MASK}
}

step :: proc(y: ^Yard, in_: Player_Input = {}) {
    y.events = {}
    clear(&y.downs_now)
    y.steps += 1
    y.t += DT
    if y.intruder { player_step(y, in_) }
    p := &y.player
    // senses: the player (sight, footsteps), bodies in sight
    for &g, i in y.guards {
        if g.down { g.down_t += DT; continue }
        pc := perceiver_of(&g)
        if y.intruder {
            sight := sight_of_player(y, &g, &pc)
            sound := p.noise > 0 ? ve.perceive_sound(&pc, &y.world, p.k.pos, p.noise) : 0
            before, _ := awareness_of_player(&g)
            ve.perception_sense(&g.sense, PLAYER_ID, p.k.pos, sight, sound, DT)
            after, _ := awareness_of_player(&g)
            if before.awareness < 0.5 && after.awareness >= 0.5 { y.spotted += 1; y.events += {.Spotted} }
            y.peak = max(y.peak, after.awareness)
            if after.awareness >= 1 && y.caught_by < 0 { y.caught_by = i; y.events += {.Caught} }
        }
        for &b, j in y.guards {
            if !b.down || j == i || j in g.found { continue }
            if s := ve.perceive_sight(&pc, &y.world, b.k.pos + {0, 0.35, 0}); s > 0 { ve.perception_sense(&g.sense, BODY_ID + u64(j), b.k.pos, s * 0.8, 0, DT) }
        }
    }
    // brains and feet
    for &g, i in y.guards {
        if g.down { continue }
        y.cur = i
        ve.bt_tick(&y.tree, &g.bt, y, DT)
    }
    for &g in y.guards { if !g.down { ve.perception_update(&g.sense, DT) } }
    any_rag := false
    for &r in y.ragdolls { if r.active { r.age += DT; any_rag = true } }
    if any_rag { ve.r3d_bodies_step(&y.rag_world, &y.world, DT) }
}

// The round's rule: out through the gate unseen wins; caught (a guard fully
// aware of you) or dawn loses.
outcome :: proc(y: ^Yard) -> ve.Game_Outcome {
    if !y.intruder { return .None }
    if y.caught_by >= 0 { return .Lose }
    if y.escaped { return .Win }
    if y.t >= DAWN_S { return .Lose }
    return .None
}

yard_hash :: proc(y: ^Yard) -> u64 {
    buf: [dynamic]u8
    defer delete(buf)
    for &g in y.guards {
        append(&buf, ..mem.ptr_to_bytes(&g.k.pos))
        append(&buf, ..mem.ptr_to_bytes(&g.yaw))
        append(&buf, ..mem.ptr_to_bytes(&g.down))
        for &m in g.sense.memories { append(&buf, ..mem.ptr_to_bytes(&m.awareness)) }
    }
    append(&buf, ..mem.ptr_to_bytes(&y.player.k.pos))
    append(&buf, ..mem.ptr_to_bytes(&y.player.yaw))
    for &b in y.rag_world.bodies { append(&buf, ..mem.ptr_to_bytes(&b.pos)); append(&buf, ..mem.ptr_to_bytes(&b.rot)) }
    return ve.ser_hash(buf[:])
}

// Characters inside a box or outside the yard (each is printed).
misplaced :: proc(y: ^Yard, print: proc(who: string, p: [3]f32, why: string) = nil) -> int {
    n := 0
    check :: proc(y: ^Yard, who: string, p: [3]f32, n: ^int, print: proc(who: string, p: [3]f32, why: string)) {
        if p.x < 0 || p.z < 0 || p.x > W || p.z > H || p.y < -0.5 { n^ += 1; if print != nil { print(who, p, "outside the yard") } }
        for bx in y.boxes[1:] {
            if p.x > bx.lo.x + 0.05 && p.x < bx.hi.x - 0.05 && p.z > bx.lo.z + 0.05 && p.z < bx.hi.z - 0.05 && p.y < bx.hi.y - 0.05 { n^ += 1; if print != nil { print(who, p, "inside a box") } }
        }
    }
    for &g in y.guards { if !g.down { check(y, "guard", g.k.pos, &n, print) } }
    if y.intruder && y.player.cover.phase != .Vault { check(y, "player", y.player.k.pos, &n, print) }
    return n
}
