package fps_arena

// Simulation: a seeded arena of crates and cover walls, four capsule fighters
// on the character controller (kcc3d.odin). Fighter 0 is the player (or a bot
// in the AI-vs-AI check); the others share one behaviour tree (behavior.odin):
// engage what they see, investigate what they heard or last saw, otherwise
// patrol along A* paths (pathfind.odin). Senses come from perception.odin
// (sight cone with line of sight, footsteps and gunshots heard through walls).
// Bots' weapons are hitscan with spread: the ray stops at the first wall.
// The player carries the engine's weapon layer (shooter.odin, data/weapons.json):
// a rifle and a pistol to start, a shotgun and a launcher lying in the yard
// as pickups (with ammo), aiming down sights, recoil patterns that kick the
// view and recover, reload with cancel, switching. The dead respawn after
// RESPAWN_S at the spawn farthest from everyone else.
// Fixed 60 Hz, deterministic from the seed and the player's inputs.
// Online (online.odin): the first `humans` fighters are players, each with
// its own weapons, events and inputs; the rest stay bots.

import "core:math"
import "core:math/linalg"
import "core:mem"
import ve "voidengine:core"

SIZE :: 40 // arena, m (and nav cells)
FIGHTERS :: 4
HZ :: 60
DT :: f32(1) / HZ
MASK :: ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA
EYE :: f32(1.6)
FIRE_DT :: f32(0.15)        // bots
PLAYER_FIRE_DT :: f32(0.13) // the player
DAMAGE :: 12                // a bot's hit
PLAYER_DAMAGE :: 25         // the player's hit (four to a frag)
MAG :: 12
RELOAD_S :: f32(1.2)
RESPAWN_S :: f32(2)
FRAG_TARGET :: 10
ROUND_S :: f32(240) // 4:00
TURN_RATE :: f32(3.2) // rad/s at full stick

WEAPONS_JSON :: #load("data/weapons.json", string)
START_WEAPONS :: [2]string{"rifle", "pistol"}
SPLASH :: f32(3.5) // launcher blast radius, m

NAMES := [FIGHTERS]string{"You", "Blue", "Amber", "Green"}
AI_NAMES := [FIGHTERS]string{"Red", "Blue", "Amber", "Green"}

Box :: struct { lo, hi: [3]f32 }

Fighter :: struct {
    k:        ve.R3D_Kcc,
    yaw:      f32, // facing: (cos yaw, 0, sin yaw)
    pitch:    f32, // the player's look up / down (radians, + up)
    hp:       int,
    dead_s:   f32, // > 0 while waiting to respawn
    cool:     f32,
    ammo:     int,
    reload_s: f32, // > 0 while reloading
    frags, deaths, shots, hits: int,
    sense:    ve.Perception,
    bt:       ve.Bt_Instance,
    path:     [dynamic][2]int,
    path_at:  int,
    goal:     [2]int,
    target:   int, // fighter being engaged (-1 none)
    strafe:   f32,
    strafe_s: f32,
    rng:      ve.Rng,
    state:    string, // last BT leaf (for the panel)
    rig:      ve.Weapon_Rig, // the player's weapons (shooter.odin)
    recoil:   [2]f32,        // the rig's recoil applied to the aim (degrees: pitch up, yaw right)
    hit_from: [3]f32,        // the direction of the shot that hit last (ragdoll push)
    hit_dmg:  int,
}

// A launcher round in flight (the player's projectile weapon).
Rocket :: struct {
    p:     ve.R3D_Projectile,
    def:   int,
    owner: int, // the fighter that fired it
}

Tracer :: struct { a, b: [3]f32, age: f32, hit: bool, mine: bool, who: int }

Event :: enum u8 { Fire, Bot_Fire, Hit, Hurt, Frag, Died, Reload, Jump, Empty, Respawn, Switch, Pickup, Explode, Reload_Cancel }

Player_Input :: struct {
    move:   [2]f32, // x right, y forward (-1..1)
    look:   [2]f32, // radians to turn this step: x right, y down
    jump:   bool,
    fire:   bool,   // held
    reload: bool,
    ads:    bool,   // held: aim down the sights
    slot:   int,    // pressed: switch to weapon slot (1-based; 0 none)
    next:   bool,   // pressed: the next weapon carried
}

Arena :: struct {
    world:   ve.R3D_Collision_World,
    boxes:   [dynamic]Box,
    nav:     ve.Nav_Grid,
    spawns:  [dynamic][2]int,
    bots:    [FIGHTERS]Fighter,
    tree:    ve.Bt_Tree,
    tracers: [dynamic]Tracer,
    t:       f32,
    cur:     int, // fighter the BT is ticking
    wall_blocked: int, // shots stopped by cover
    human:   bool, // fighter 0 is the player
    humans:  int,  // fighters [0, humans) are players (online: several)
    fev:     [FIGHTERS]bit_set[Event], // this step's events per player (online)
    // lag compensation (online): player i's shots this step hit the others
    // where that player saw them (lag_pos[i][j]), when lag_on[i]
    lag_pos: [FIGHTERS][FIGHTERS][3]f32,
    lag_on:  [FIGHTERS]bool,
    frag_target: int,
    time_limit:  f32,
    events:  bit_set[Event],
    killer:  int, // who fragged the player last (-1 none)
    steps:   int,
    weapons: ve.Weapon_Db,
    pickups: [dynamic]ve.Weapon_Pickup,
    rockets: [dynamic]Rocket,
    blasts:  [dynamic][4]f32, // xyz, age (drawn as a flash)
    deaths_now: [dynamic]int, // fighters killed this step (their ragdolls start)
    // ragdolls (engine ragdoll3d.odin): one per fighter in one body world,
    // switched on at death with the fighter's velocity and the shot's push,
    // off again at the respawn
    rag_world:  ve.R3D_Body_World,
    rag_skel:   ve.R3D_Skeleton,
    ragdolls:   [FIGHTERS]ve.R3D_Ragdoll,
    rag_local:  [ve.R3D_RAGDOLL_HUMANOID_NODES]ve.R3D_Trs,
    rag_global: [ve.R3D_RAGDOLL_HUMANOID_NODES]linalg.Matrix4f32,
    rag_started, rag_settled: int, // deaths that became ragdolls, and those asleep before the respawn
    rag_socket, rag_limit: f32,    // the worst joint errors seen (m, rad)
}

box_tris :: proc(tris: ^[dynamic]ve.R3D_Tri, b: Box) {
    l, h := b.lo, b.hi
    v := [8][3]f32{{l.x, l.y, l.z}, {h.x, l.y, l.z}, {h.x, l.y, h.z}, {l.x, l.y, h.z}, {l.x, h.y, l.z}, {h.x, h.y, l.z}, {h.x, h.y, h.z}, {l.x, h.y, h.z}}
    faces := [5][4]int{{4, 7, 6, 5}, {0, 4, 5, 1}, {1, 5, 6, 2}, {2, 6, 7, 3}, {3, 7, 4, 0}} // wound outward (ragdolls rely on the face normals)
    for f in faces {
        append(tris, ve.r3d_tri_make(v[f[0]], v[f[1]], v[f[2]], MASK), ve.r3d_tri_make(v[f[0]], v[f[2]], v[f[3]], MASK))
    }
}

// The first open cell from `cell` along its row, else the first one anywhere
// (a Level tab layout can fill a row); `cell` itself when the yard is full.
first_open :: proc(a: ^Arena, cell: [2]int) -> [2]int {
    for x in cell.x ..< SIZE { if ve.nav_cost(&a.nav, {x, cell.y}) != ve.NAV_BLOCKED { return {x, cell.y} } }
    for c, i in a.nav.cost { if c != ve.NAV_BLOCKED { return {i % SIZE, i / SIZE} } }
    return cell
}

// human: fighter 0 takes Player_Input instead of the behaviour tree;
// humans > 0: that many fighters do (online).
arena_make :: proc(a: ^Arena, seed: u64, human := false, frag_target := FRAG_TARGET, time_limit := ROUND_S, humans := 0) {
    a.humans = humans > 0 ? min(humans, FIGHTERS) : (human ? 1 : 0)
    a.human, a.frag_target, a.time_limit = a.humans > 0, frag_target, time_limit
    a.killer = -1
    errs: []string
    a.weapons, errs = ve.weapon_db_parse(WEAPONS_JSON)
    assert(len(errs) == 0, "data/weapons.json does not load")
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
    ve.scene_level_collide(&studio_level, &a.world, MASK)
    // nav: a cell is open when the capsule (r 0.4 + margin) fits
    a.nav = ve.nav_grid_make(SIZE, SIZE)
    for z in 0 ..< SIZE {
        for x in 0 ..< SIZE {
            c := [2]f32{f32(x) + 0.5, f32(z) + 0.5}
            open := x > 0 && z > 0 && x < SIZE - 1 && z < SIZE - 1
            for b in a.boxes[1:] { if c.x > b.lo.x - 0.6 && c.x < b.hi.x + 0.6 && c.y > b.lo.z - 0.6 && c.y < b.hi.z + 0.6 { open = false } }
            // Level tab pieces: the bots walk round whatever they cannot step over
            if ve.scene_level_blocks(&studio_level, {c.x - 0.6, 0.4, c.y - 0.6}, {c.x + 0.6, 1.8, c.y + 0.6}) { open = false }
            a.nav.cost[z * SIZE + x] = open ? 1 : ve.NAV_BLOCKED
        }
    }
    for p in ([8][2]int{{3, 3}, {36, 3}, {3, 36}, {36, 36}, {20, 3}, {20, 36}, {3, 20}, {36, 20}}) {
        append(&a.spawns, first_open(a, p))
    }
    // weapons and ammo in the yard: the shotgun and the launcher on the
    // diagonal between the corner spawns, rifle ammo on the cross (respawning)
    pick :: proc(a: ^Arena, cell: [2]int, name: string, ammo: int, respawn: f32) {
        q := first_open(a, cell)
        append(&a.pickups, ve.Weapon_Pickup{pos = {f32(q.x) + 0.5, 0.6, f32(q.y) + 0.5}, def = ve.weapon_find(&a.weapons, name), ammo = ammo, respawn_s = respawn})
    }
    pick(a, {12, 12}, "shotgun", 0, 20)
    pick(a, {27, 27}, "shotgun", 0, 20)
    pick(a, {20, 20}, "launcher", 0, 30)
    pick(a, {12, 27}, "rifle", 60, 15)
    pick(a, {27, 12}, "pistol", 24, 15)
    // the shared behaviour tree
    t := &a.tree
    engage := ve.bt_sequence(t, ve.bt_condition(t, "enemy in sight?", cond_enemy), ve.bt_leaf(t, "engage", act_engage))
    investigate := ve.bt_sequence(t, ve.bt_condition(t, "suspicious?", cond_suspicious), ve.bt_leaf(t, "investigate", act_investigate))
    ve.bt_selector(t, engage, investigate, ve.bt_leaf(t, "patrol", act_patrol))
    ve.r3d_bodies_init(&a.rag_world)
    a.rag_world.mask = MASK
    ve.r3d_ragdoll_humanoid_skeleton(&a.rag_skel)
    for &r, i in a.ragdolls {
        ve.r3d_ragdoll_humanoid_pose(&a.rag_skel, {f32(i), 0, 0}, 0, a.rag_local[:], a.rag_global[:])
        ve.r3d_ragdoll_init(&r, &a.rag_world, a.rag_global[:], ve.R3D_RAGDOLL_HUMANOID_DEFS[:], u32(100 + i))
    }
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
    ve.weapon_db_destroy(&a.weapons)
    for &r in a.ragdolls { ve.r3d_ragdoll_destroy(&r) }
    ve.r3d_ragdoll_humanoid_skeleton_destroy(&a.rag_skel)
    ve.r3d_bodies_destroy(&a.rag_world)
    delete(a.boxes); delete(a.spawns); delete(a.tracers); delete(a.pickups); delete(a.rockets); delete(a.blasts); delete(a.deaths_now)
}

is_player :: proc(a: ^Arena, i: int) -> bool { return i < a.humans }

// An event of player i (fighter 0's also go to a.events, the single-player HUD and sound).
pev :: proc(a: ^Arena, i: int, e: Event) {
    a.fev[i] += {e}
    if i == 0 { a.events += {e} }
}

spawn :: proc(a: ^Arena, i: int, cell: [2]int) {
    b := &a.bots[i]
    b.k = ve.r3d_kcc_default()
    b.k.mask = ve.R3D_COL_PLAYER
    b.k.jump_height = 1.1
    ve.r3d_kcc_place(&b.k, &a.world, {f32(cell.x) + 0.5, 0.2, f32(cell.y) + 0.5})
    b.hp = 100
    b.dead_s = 0
    b.ammo = MAG
    b.reload_s = 0
    b.pitch = 0
    b.yaw = math.atan2(20 - b.k.pos.z, 20 - b.k.pos.x)
    clear(&b.path)
    b.target = -1
    b.recoil = {}
    if a.ragdolls[i].active {
        if ve.r3d_ragdoll_settled(&a.ragdolls[i]) { a.rag_settled += 1 }
        ve.r3d_ragdoll_deactivate(&a.ragdolls[i])
    }
    if is_player(a, i) { // a fresh loadout: the rifle in hand, the pistol on the side
        b.rig = ve.weapon_rig_make(u64(a.steps) * 7919 + u64(b.deaths) + 1)
        for n in START_WEAPONS { ve.weapon_rig_give(&b.rig, &a.weapons, ve.weapon_find(&a.weapons, n), n == "rifle" ? 90 : 36) }
    }
}

eye_of :: proc(b: ^Fighter) -> [3]f32 { return b.k.pos + {0, EYE, 0} }
fwd_of :: proc(yaw: f32) -> [3]f32 { return {math.cos(yaw), 0, math.sin(yaw)} }
right_of :: proc(yaw: f32) -> [3]f32 { return {-math.sin(yaw), 0, math.cos(yaw)} }
aim_of :: proc(b: ^Fighter) -> [3]f32 {
    p, y := aim_pitch(b), aim_yaw(b)
    c := math.cos(p)
    return {c * math.cos(y), math.sin(p), c * math.sin(y)}
}
// The aim: the view plus the weapon's recoil (the camera shows the same).
aim_yaw :: proc(b: ^Fighter) -> f32 { return b.yaw + math.to_radians(b.recoil.y) }
aim_pitch :: proc(b: ^Fighter) -> f32 { return clamp(b.pitch + math.to_radians(b.recoil.x), -1.45, 1.45) }
cell_of :: proc(p: [3]f32) -> [2]int { return {int(p.x), int(p.z)} }

wrap_angle :: proc(a: f32) -> f32 { return math.mod(a + 3 * math.PI, 2 * math.PI) - math.PI }

turn_to :: proc(b: ^Fighter, dir: [3]f32, rate: f32) {
    want := math.atan2(dir.z, dir.x)
    d := wrap_angle(want - b.yaw)
    b.yaw += min(max(d, -rate * DT), rate * DT)
}

// Follows the current path; returns true on arrival (or no path).
follow :: proc(a: ^Arena, b: ^Fighter, goal: [2]int, speed: f32) -> (arrived: bool) {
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

best_memory :: proc(b: ^Fighter, seen_only: bool) -> (m: ve.Perception_Memory, ok: bool) {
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

// Where a shot of fighter i starts: the eye, or for the player the muzzle
// of the gun in view (only the tracer; the ray itself leaves the eye).
muzzle_of :: proc(a: ^Arena, i: int) -> [3]f32 {
    b := &a.bots[i]
    if !is_player(a, i) { return eye_of(b) + fwd_of(b.yaw) * 0.5 - {0, 0.35, 0} }
    return eye_of(b) + aim_of(b) * 0.7 + right_of(b.yaw) * 0.2 - {0, 0.17, 0}
}

// A bot's hitscan: spread, the first wall stops it, then the nearest capsule.
fire :: proc(a: ^Arena, i: int, dir: [3]f32) {
    b := &a.bots[i]
    player := is_player(a, i)
    b.cool = player ? PLAYER_FIRE_DT : FIRE_DT
    b.shots += 1
    if player { pev(a, i, .Fire) } else { a.events += {.Bot_Fire} }
    spread := (player ? f32(0.006) : f32(0.02)) + 0.02 * ve.r3d_kcc_horizontal_speed(&b.k) / b.k.run_speed
    d := linalg.normalize(dir + {ve.rng_range_f(&b.rng, -spread, spread), ve.rng_range_f(&b.rng, -spread, spread), ve.rng_range_f(&b.rng, -spread, spread)})
    shoot_ray(a, i, d, player ? PLAYER_DAMAGE : DAMAGE, true)
}

// One ray of fighter i (a bot's shot or one of the player's pellets): the
// first wall stops it, then the nearest capsule takes `damage` (the
// player's weapons pass their falloff, see player_shot). loud: every bot
// may hear it (once per round, not per pellet).
shoot_ray :: proc(a: ^Arena, i: int, d: [3]f32, damage: int, loud: bool, range: f32 = 60) -> (landed: bool) {
    b := &a.bots[i]
    player := is_player(a, i)
    o := eye_of(b)
    wall_t, _, wall_hit := ve.r3d_raycast(&a.world, o, d, range, MASK)
    if !wall_hit { wall_t = range }
    best, best_t := -1, wall_t
    behind_wall := false // the ray would have hit its target if the wall were not there
    for &v, j in a.bots {
        if j == i || v.dead_s > 0 { continue }
        t, ok := ray_capsule(o, d, &v)
        if !ok { continue }
        if t >= wall_t { if j == b.target { behind_wall = true }; continue }
        if t < best_t { best, best_t = j, t }
    }
    if best < 0 && behind_wall { a.wall_blocked += 1 }
    append(&a.tracers, Tracer{a = muzzle_of(a, i), b = o + d * best_t, hit = best >= 0, mine = player, who = i})
    // the shot is loud: every bot may hear it
    for &v, j in a.bots { if !loud { break }
        if j == i || v.dead_s > 0 || is_player(a, j) { continue }
        pc := ve.Perceiver{eye = eye_of(&v), forward = fwd_of(v.yaw), sight_range = 30, fov_deg = 100, hearing = 1, mask = MASK}
        if s := ve.perceive_sound(&pc, &a.world, o, 35); s > 0 { ve.perception_sense(&v.sense, u64(i), b.k.pos, 0, s, DT) }
    }
    if best < 0 { return }
    if !player { b.hits += 1 }
    hurt(a, i, best, player ? damage : DAMAGE, d)
    return true
}

// Fighter i deals damage to fighter j (a shot or a blast from dir).
hurt :: proc(a: ^Arena, i, j: int, damage: int, dir: [3]f32) {
    b := &a.bots[i]
    v := &a.bots[j]
    if v.dead_s > 0 || damage <= 0 { return }
    player := is_player(a, i)
    v.hp -= damage
    v.hit_from = dir
    v.hit_dmg = damage
    if player { pev(a, i, .Hit) }
    if is_player(a, j) { pev(a, j, .Hurt) }
    // getting shot tells you where from
    if !is_player(a, j) { ve.perception_sense(&v.sense, u64(i), b.k.pos, 0, 1, DT) }
    if v.hp <= 0 {
        v.hp = 0
        v.dead_s = RESPAWN_S
        v.deaths += 1
        if i != j { b.frags += 1 } else { b.frags = max(b.frags - 1, 0) }
        append(&a.deaths_now, j)
        // down as a ragdoll: the fighter's run carries on, the shot pushes the chest
        ve.r3d_ragdoll_humanoid_pose(&a.rag_skel, v.k.pos, v.yaw, a.rag_local[:], a.rag_global[:])
        push := linalg.normalize0(dir) * min(1.2 + f32(damage) * 0.05, 6) // the whole body moves with the shot
        ve.r3d_ragdoll_activate(&a.ragdolls[j], a.rag_global[:], v.k.vel + push, push * 2, 1)
        a.rag_started += 1
        if player && i != j { pev(a, i, .Frag) }
        if is_player(a, j) { pev(a, j, .Died); if j == 0 { a.killer = i } }
        for &x in b.sense.memories { if x.target == u64(j) { x.awareness = 0 } }
    }
}

// Ray against a fighter's vertical cylinder (r, feet to head) in the ground plane.
ray_capsule :: proc(o, d: [3]f32, v: ^Fighter) -> (t: f32, ok: bool) {
    p := [2]f32{o.x - v.k.pos.x, o.z - v.k.pos.z}
    dd := [2]f32{d.x, d.z}
    A := linalg.dot(dd, dd)
    B := linalg.dot(p, dd)
    C := linalg.dot(p, p) - v.k.radius * v.k.radius
    disc := B * B - A * C
    if A < 1e-8 || disc < 0 { return 0, false }
    t = (-B - math.sqrt(disc)) / A
    if t <= 0 { return 0, false }
    y := o.y + d.y * t
    if y < v.k.pos.y || y > v.k.pos.y + v.k.height { return 0, false }
    return t, true
}

// The movement of one input: look, then the character controller. What an
// online client predicts for itself (it reads only the fighter and the
// static world), so it must stay a function of those and the input.
player_move :: proc(world: ^ve.R3D_Collision_World, p: ^Fighter, in_: Player_Input) -> (jumped: bool) {
    p.yaw = wrap_angle(p.yaw + in_.look.x)
    p.pitch = clamp(p.pitch - in_.look.y, -1.35, 1.35)
    m := in_.move
    if l := linalg.length(m); l > 1 { m /= l }
    wish := (right_of(p.yaw) * m.x + fwd_of(p.yaw) * m.y) * p.k.run_speed
    if in_.jump { ve.r3d_kcc_request_jump(&p.k) }
    jumps := p.k.jumps
    ve.r3d_kcc_step(&p.k, world, wish, DT)
    return p.k.jumps != jumps
}

// The weapon layer for one input: fire mode, spread, recoil, reload,
// switching. An online client predicts it too (the rig is plain data).
rig_step :: proc(db: ^ve.Weapon_Db, p: ^Fighter, in_: Player_Input) -> ve.Weapon_Step {
    to := in_.slot - 1
    if in_.next && p.rig.count > 1 { to = (p.rig.current + 1) % p.rig.count }
    win := ve.Weapon_Input{trigger = in_.fire, ads = in_.ads, reload = in_.reload, switch_to = to,
                           move = ve.r3d_kcc_horizontal_speed(&p.k) / p.k.run_speed, airborne = !p.k.on_floor}
    st := ve.weapon_rig_update(&p.rig, db, win, DT)
    p.recoil = p.rig.recoil
    return st
}

player_step :: proc(a: ^Arena, in_: Player_Input, who := 0) {
    i := who
    p := &a.bots[i]
    if player_move(&a.world, p, in_) { pev(a, i, .Jump) }
    st := rig_step(&a.weapons, p, in_)
    if .Fire in st.events {
        d := &a.weapons.weapons[st.def]
        // lag compensation: the others stand where this player saw them
        saved: [FIGHTERS][3]f32
        rewound := a.lag_on[i]
        if rewound { for &v, j in a.bots { saved[j] = v.k.pos; if j != i { v.k.pos = a.lag_pos[i][j] } } }
        defer if rewound { for &v, j in a.bots { if j != i { v.k.pos = saved[j] } } }
        p.shots += 1
        pev(a, i, .Fire)
        fwd := aim_of(p)
        landed := false
        for s, k in st.shots[:st.n] {
            dir := ve.weapon_shot_dir(fwd, {0, 1, 0}, s.yaw, s.pitch)
            if d.delivery == .Projectile {
                append(&a.rockets, Rocket{p = ve.weapon_projectile(d, muzzle_of(a, i), dir, MASK), def = st.def, owner = i})
                continue
            }
            // the damage at the range it lands: falloff from the weapon
            o := eye_of(p)
            wall_t, _, wall_hit := ve.r3d_raycast(&a.world, o, dir, d.range, MASK)
            dist := wall_hit ? wall_t : d.range
            for &v, j in a.bots { if j != i && v.dead_s == 0 { if t, ok := ray_capsule(o, dir, &v); ok && t < dist { dist = t } } }
            if shoot_ray(a, i, dir, int(ve.weapon_damage_at(d, dist) + 0.5), k == 0, d.range) { landed = true }
        }
        if landed { p.hits += 1 }
    }
    if .Reload_Start in st.events { pev(a, i, .Reload) }
    if .Reload_Cancel in st.events { pev(a, i, .Reload_Cancel) }
    if .Dry_Fire in st.events { pev(a, i, .Empty) }
    if .Switch_Start in st.events { pev(a, i, .Switch) }
    // pickups within reach of the feet
    if ve.weapon_pickups_update(a.pickups[:], &p.rig, &a.weapons, p.k.pos + {0, 0.6, 0}, 1.1, DT) != 0 { pev(a, i, .Pickup) }
}

// Launcher rounds: fly (gravity), burst on the first wall or fighter, and
// hurt everyone in SPLASH by distance (the shooter too).
rockets_step :: proc(a: ^Arena) {
    targets: [FIGHTERS]ve.R3D_Hit_Target
    for i := 0; i < len(a.rockets); {
        r := &a.rockets[i]
        for &b, j in a.bots { targets[j] = {center = b.k.pos + {0, 0.9, 0}, radius = b.dead_s > 0 || j == r.owner ? 0 : 0.55} }
        h := ve.r3d_projectile_step(&r.p, &a.world, DT, targets[:])
        if !h.hit && r.p.alive { i += 1; continue }
        at := h.hit ? h.point : r.p.pos
        d := &a.weapons.weapons[r.def]
        landed := false
        for &v, j in a.bots {
            if v.dead_s > 0 { continue }
            dist := linalg.length(v.k.pos + {0, 0.9, 0} - at)
            if dist > SPLASH { continue }
            if j != r.owner { landed = true }
            push := linalg.normalize0(v.k.pos + {0, 0.9, 0} - at)
            hurt(a, r.owner, j, int(d.damage * (1 - dist / SPLASH) + 0.5), push)
        }
        if landed { a.bots[r.owner].hits += 1 }
        append(&a.blasts, [4]f32{at.x, at.y, at.z, 0})
        a.events += {.Explode}
        ordered_remove(&a.rockets, i)
    }
    for &bl in a.blasts { bl.w += DT }
    for len(a.blasts) > 0 && a.blasts[0].w > 0.5 { ordered_remove(&a.blasts, 0) }
}

step :: proc(a: ^Arena, in_: Player_Input = {}) {
    ins := [1]Player_Input{in_}
    step_all(a, ins[:])
}

// One step with an input per player (ins[i] for fighter i < humans).
step_all :: proc(a: ^Arena, ins: []Player_Input) {
    a.events = {}
    a.fev = {}
    clear(&a.deaths_now)
    a.steps += 1
    a.t += DT
    for &tr in a.tracers { tr.age += DT }
    for len(a.tracers) > 0 && a.tracers[0].age > 0.4 { ordered_remove(&a.tracers, 0) }
    // senses (bots only)
    for &b, i in a.bots {
        if b.dead_s > 0 || is_player(a, i) { continue }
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
                // the spawn farthest from every living fighter
                best, best_d := 0, f32(-1)
                for s, si in a.spawns {
                    near := f32(1e9)
                    for &v, j in a.bots { if j != i && v.dead_s == 0 { near = min(near, linalg.length([2]f32{f32(s.x) - v.k.pos.x, f32(s.y) - v.k.pos.z})) } }
                    if near > best_d { best, best_d = si, near }
                }
                spawn(a, i, a.spawns[best])
                if is_player(a, i) { pev(a, i, .Respawn) }
            }
            continue
        }
        b.cool = max(b.cool - DT, 0)
        if is_player(a, i) { player_step(a, i < len(ins) ? ins[i] : {}, i); continue }
        a.cur = i
        ve.bt_tick(&a.tree, &b.bt, a, DT)
    }
    rockets_step(a)
    any_rag := false
    for &r in a.ragdolls { if r.active { any_rag = true } }
    if any_rag {
        ve.r3d_bodies_step(&a.rag_world, &a.world, DT)
        for &r in a.ragdolls {
            if !r.active { continue }
            r.age += DT
            s, l := ve.r3d_ragdoll_joint_error(&r)
            a.rag_socket, a.rag_limit = max(a.rag_socket, s), max(a.rag_limit, l)
        }
    }
    for &b, i in a.bots { if !is_player(a, i) { ve.perception_update(&b.sense, DT) } }
}

// The round's rule (player mode): first to frag_target frags wins; a bot
// there first means a loss; at the time limit the player wins only with
// strictly the most frags.
outcome :: proc(a: ^Arena) -> ve.Game_Outcome {
    if !a.human { return .None }
    best := best_bot(a)
    if a.bots[0].frags >= a.frag_target { return .Win }
    if a.bots[best].frags >= a.frag_target { return .Lose }
    if a.t >= a.time_limit { return a.bots[0].frags > a.bots[best].frags ? .Win : .Lose }
    return .None
}

// The bot with the most frags (lowest index on a tie).
best_bot :: proc(a: ^Arena) -> int {
    best := 1
    for i in 2 ..< FIGHTERS { if a.bots[i].frags > a.bots[best].frags { best = i } }
    return best
}

// The leader of everyone (player included).
leader :: proc(a: ^Arena) -> int {
    best := 0
    for i in 1 ..< FIGHTERS { if a.bots[i].frags > a.bots[best].frags { best = i } }
    return best
}

arena_hash :: proc(a: ^Arena) -> u64 {
    buf: [dynamic]u8
    defer delete(buf)
    for &b in a.bots {
        append(&buf, ..mem.ptr_to_bytes(&b.k.pos))
        append(&buf, ..mem.ptr_to_bytes(&b.hp))
        append(&buf, ..mem.ptr_to_bytes(&b.frags))
        append(&buf, ..mem.ptr_to_bytes(&b.shots))
        append(&buf, ..mem.ptr_to_bytes(&b.yaw))
        append(&buf, ..mem.ptr_to_bytes(&b.pitch))
    }
    return ve.ser_hash(buf[:])
}

// Living fighters inside a box or outside the arena (each is printed).
misplaced :: proc(a: ^Arena, print: proc(i: int, p: [3]f32, why: string) = nil) -> int {
    n := 0
    for &b, i in a.bots {
        if b.dead_s > 0 { continue }
        p := b.k.pos
        if p.x < 0 || p.z < 0 || p.x > SIZE || p.z > SIZE || p.y < -0.5 { n += 1; if print != nil { print(i, p, "outside the arena") } }
        for bx in a.boxes[1:] {
            if p.x > bx.lo.x + 0.05 && p.x < bx.hi.x - 0.05 && p.z > bx.lo.z + 0.05 && p.z < bx.hi.z - 0.05 && p.y < bx.hi.y - 0.05 { n += 1; if print != nil { print(i, p, "inside a box") } }
        }
    }
    return n
}
