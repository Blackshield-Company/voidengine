package dusk_chapel

// The simulation: everything that decides what happens, with no window and no
// GPU, stepped at a fixed 60 Hz. main.odin runs it headless for `--smoke`;
// render.odin only reads it (and the events of the last steps for sound and
// HUD). Keep it that way and the game stays testable and replayable.
//
// The level is scenes/level.vscene.json (open the folder in Studio): a spawn,
// the chapel (assets/generated/church.glb, collision from its geometry), the
// guardian (a foe with a sword), the relic on the altar and the props. The
// ground is a generated meadow heightfield, flattened around the chapel.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import ve "voidengine:core"

STEP :: f32(1.0 / 60)

LEVEL_FILE :: "scenes/level.vscene.json"

// Meadow heightfield: 129^2 vertices at 1.25 m (160 m square, centred).
HF_SIZE :: 129
HF_SPACING :: f32(1.25)
HF_ORIGIN :: [2]f32{-80, -80}
// The levelled plot the chapel stands on (x, z) and its height.
PLOT_MIN :: [2]f32{-7, -26}
PLOT_MAX :: [2]f32{7, 4}
PLOT_Y :: f32(-0.03)
PLOT_BLEND :: f32(12) // metres back to the natural ground

PLAYER_HP :: f32(100)
FOE_HP :: f32(100)
RESPAWN_S :: f32(2.5)
// Navmesh over the plot and the meadow around it (the guardian paths on it).
NAV_MIN :: [3]f32{-30, -6, -36}
NAV_MAX :: [3]f32{30, 14, 30}
NAV_PARAMS :: ve.Nav_Mesh_Params{cell_size = 0.25, cell_height = 0.1, agent_radius = 0.45, agent_height = 1.8, max_climb = 0.35, max_slope_deg = 40, max_poly_cells = 48}
GUARD_SLOW :: f32(0.35)    // step speed with the guard up
BODY_RADIUS :: f32(0.45) // hit body of either fighter (melee_arc_hits target)
DUEL_LOCK :: f32(3.5)    // inside this distance a fighter squares up to the other

// The fight is the engine's melee_duel (src/core/melee_duel.odin): directional
// blows, shield and sword guards, timed parries and ripostes, stamina, glancing
// blows on plate. The player is a knight with a heater shield; the guardian a
// little slower and heavier-handed, in blackened plate.
PLAYER_DUEL :: ve.DUEL_KNIGHT
FOE_DUEL :: ve.Duel_Def{
    windup = 0.5, strike = 0.16, recover = 0.45, damage = 34, reach = 1.8,
    stamina = 110, regen = 22, regen_guard = 12, regen_delay = 0.6,
    cost_blow = 14, cost_block_shield = 0.35, cost_block_sword = 0.7, cost_parry = 6, cost_parried = 12,
    parry_window = 0.14, parry_relock = 0.5, riposte_window = 0.7, riposte_speed = 0.6,
    stagger = 0.5, parried_stagger = 0.65, broken = 1.2, recoil = 0.2,
    exhausted = 0.25, armour = 0.65,
}
// The guardian's fencing: reads four blows in five and times a parry on more than
// half of those it reads (it parries and ripostes in the showcase bout).
FOE_SKILL, FOE_PARRY, FOE_AGGRESSION :: f32(0.8), f32(0.6), f32(0.9)
FOE_SEED :: u64(0x6475736B) // "dusk"

// The reach test of a blow (melee_arc_hits): cuts sweep wide, the thrust is narrow.
duel_swing :: proc(def: ve.Duel_Def, d: ve.Duel_Dir) -> ve.Attack_Def {
    return {reach = def.reach, arc_deg = d == .Thrust ? 50 : 130, height = 1.9, damage = def.damage}
}

// What the player asked for this step (from the action map, a pad, a replay
// or the smoke autopilot).
Sim_Input :: struct {
    move:       [2]f32, // camera relative: x = right, y = forward, length <= 1
    run:        bool,
    jump:       bool,
    attack:     bool,
    attack_dir: ve.Duel_Dir, // the blow: forehand, backhand, overhead or thrust
    cam_turn:   f32,    // radians this step
    move_world: [3]f32, // when non-zero: world direction instead of `move` (autopilot)
    guard:      bool,   // held: raise the guard on guard_side (a blow from the front on that side is stopped)
    guard_side: ve.Duel_Guard,
}

// What happened during a step: render.odin plays sounds and HUD notices.
Sim_Event :: enum u8 { Swing, Foe_Swing, Hit_Foe, Hit_Player, Foe_Died, Player_Died, Respawn, Pickup, Footstep, Blocked, Parried, Glance, Guard_Broken, Foe_Blocked, Foe_Parried }

// The last blow that landed or was stopped (render: sparks, recoil, the ragdoll push).
Blow :: struct {
    outcome:  ve.Duel_Outcome,
    by_foe:   bool,
    dir:      ve.Duel_Dir,
    damage:   f32,
    shield:   bool,
    step:     int, // sim step it happened on
}

// Component on the entities of kind "prop" (scene props "model", "collide").
Prop :: struct {
    model: string, // "fir", "boulder", "stump", "fern" (the entity's prop, owned by the entity world)
    world: linalg.Matrix4f32, // seated on the ground
}

Fighter :: struct {
    body:   ve.R3D_Kcc,
    facing: f32, // heading (radians, 0 = +Z)
    hp:     ve.Health,
    duel:   ve.Duel_Fighter,
    hurt_s: f32, // seconds since the last hit (animation)
    dead_s: f32, // seconds since death
}

Sim :: struct {
    hf:        ve.R3D_Heightfield,
    world:     ve.R3D_Collision_World,
    chapel:    linalg.Matrix4f32,
    chapel_model: string, // assets path (owned)
    ents:      ve.Ent_World, // the level's placed nodes as entities (Prop components on props)
    behaviours: ve.Ent_Behaviour_Registry, // behaviours the entities name in their "behaviour" prop
    relic_ent: ve.Ecs_Entity,
    start:     [3]f32,
    start_yaw: f32,
    player:    Fighter,
    yaw:       f32, // camera heading; movement is relative to it
    foe:       Fighter,
    brain:     ve.Foe_Brain,
    fence:     ve.Duel_Brain, // the guardian's fencing once it is in reach
    triggers:  [dynamic]ve.Trigger,
    relic_item: string, // owned
    relic_pos: [3]f32,
    inv:       ve.Inventory,
    deaths:    int,
    stride:    f32, // metres walked since the last footstep event
    time:      f32,
    steps:     int,
    events:    bit_set[Sim_Event], // this step only (not saved)
    blow:      Blow,               // the last blow (not saved)
    nav:       ve.Nav_Mesh,
    nav_ok:    bool,
    nav_cached: bool,              // loaded from the cache file
    foe_path:  [dynamic][3]f32,    // the guardian's current path (derived each step, not saved)
}

// Natural meadow height before levelling: low rolling swells rising toward the
// rim, so the level reads as a hollow with the chapel in it.
meadow_height :: proc(x, z: f32) -> f32 {
    h := 1.4 * math.sin(x * 0.045 + 0.7) * math.cos(z * 0.038 - 0.4)
    h += 0.7 * math.sin((x + z) * 0.085 + 1.3)
    h += 0.25 * math.sin(x * 0.21 + 0.5) * math.sin(z * 0.17 + 2.0)
    r := linalg.length([2]f32{x, z + 6})
    h += 0.0012 * r * r
    return h
}

// Distance from (x, z) to the plot rectangle (0 inside).
plot_distance :: proc(x, z: f32) -> f32 {
    dx := max(PLOT_MIN.x - x, 0, x - PLOT_MAX.x)
    dz := max(PLOT_MIN.y - z, 0, z - PLOT_MAX.y)
    return math.sqrt(dx * dx + dz * dz)
}

ground_height :: proc(x, z: f32) -> f32 {
    w := math.smoothstep(f32(0), PLOT_BLEND, plot_distance(x, z))
    return PLOT_Y + (meadow_height(x, z) - PLOT_Y) * w
}

// Build the level. Returns an error message or "".
sim_init :: proc(s: ^Sim) -> string {
    // ground
    s.hf = ve.r3d_heightfield_make(HF_SIZE, HF_SPACING, HF_ORIGIN)
    for j in 0 ..< HF_SIZE {
        for i in 0 ..< HF_SIZE {
            s.hf.heights[j * HF_SIZE + i] = ground_height(HF_ORIGIN.x + f32(i) * HF_SPACING, HF_ORIGIN.y + f32(j) * HF_SPACING)
        }
    }
    s.world.hf = &s.hf
    s.world.hf_mask = ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA

    // every placed node (prefab instances expanded) becomes an entity; the
    // level is built from the entities' kinds and props
    doc, err := ve.scene_doc_load(LEVEL_FILE)
    if len(err) > 0 { return err }
    ve.ent_world_init(&s.ents)
    ve.ent_spawn_scene(&s.ents, &doc)
    ve.scene_doc_destroy(&doc)
    ents := &s.ents
    ve.ent_behaviour_registry_init(&s.behaviours)
    ve.ent_behaviours_register_builtin(&s.behaviours) // the relic spins and bobs ("spin bob" in the level)
    ve.ent_behaviours_attach_from_props(ents)
    have_spawn, have_chapel, have_foe, have_relic := false, false, false, false
    for e in ve.ent_all(ents, context.temp_allocator) {
        world := ve.ent_world(ents, e)
        switch ve.ent_prop_string(ents, e, "kind") {
        case "spawn":
            s.start = ve.ent_pos(ents, e)
            s.start.y = ground_height(s.start.x, s.start.z)
            s.start_yaw = ve.ent_yaw(ents, e)
            have_spawn = true
        case "chapel":
            s.chapel = world
            s.chapel_model = strings.clone(ve.ent_prop_string(ents, e, "model", "assets/generated/church.glb"))
            model, ok := ve.r3d_model_load(s.chapel_model)
            if !ok { return "cannot load the chapel model (run tools/fetch_assets.py and tools/gen_chapel.py)" }
            defer ve.r3d_model_destroy(&model)
            pose: ve.R3D_Model_Pose
            ve.r3d_model_pose_init(&pose, &model)
            defer ve.r3d_model_pose_destroy(&pose)
            tris: [dynamic]ve.R3D_Tri
            ve.r3d_model_static_tris(&model, &pose, s.chapel, ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA, &tris)
            ve.r3d_world_add_mesh(&s.world, tris)
            have_chapel = true
        case "foe":
            p := ve.ent_pos(ents, e)
            p.y = ground_height(p.x, p.z)
            s.brain = ve.foe_brain_make(p)
            s.brain.aggro_range = 9
            s.brain.attack_range = 2.1 // from here the fencing (s.fence) moves it
            s.brain.leash = 18
            s.brain.cooldown = 0.7
            s.foe = fighter_make(&s.world, p, ve.ent_yaw(ents, e), FOE_HP, FOE_DUEL)
            s.fence = ve.duel_brain_make(FOE_SEED, FOE_SKILL, FOE_PARRY, FOE_AGGRESSION)
            s.foe.body.walk_speed, s.foe.body.run_speed = 1.6, 3.4
            have_foe = true
        case "relic":
            s.relic_pos = ve.ent_pos(ents, e)
            s.relic_ent = e
            s.relic_item = strings.clone(ve.ent_prop_string(ents, e, "item", "relic"))
            append(&s.triggers, ve.trigger_sphere("relic", s.relic_pos, ve.ent_prop_f32(ents, e, "radius", 1.5), once = true))
            have_relic = true
        case "prop":
            w := world
            w[3].y = ground_height(w[3].x, w[3].z) - 0.05 // seated on the ground
            ve.ecs_add(&ents.ecs, e, Prop{model = ve.ent_prop_string(ents, e, "model"), world = w})
            if ve.ent_has_prop(ents, e, "collide") {
                half := ve.ent_prop_vec3(ents, e, "collide")
                tris: [dynamic]ve.R3D_Tri
                at := [3]f32{w[3].x, w[3].y + half.y, w[3].z}
                box_tris(&tris, linalg.matrix4_translate_f32(at) * linalg.matrix4_rotate_f32(ve.ent_yaw(ents, e), {0, 1, 0}), half)
                ve.r3d_world_add_mesh(&s.world, tris)
            }
        }
    }
    if !have_spawn || !have_chapel || !have_foe || !have_relic { return "the level needs a spawn, the chapel, a foe and the relic" }
    s.player = fighter_make(&s.world, s.start, s.start_yaw, PLAYER_HP, PLAYER_DUEL)
    // navmesh from the level's collision (terrain, chapel, prop boxes), cached
    // in the user data dir while the geometry is unchanged
    cache := ""
    if dir := ve.game_data_dir("voidengine", "dusk_chapel", context.temp_allocator); len(dir) > 0 { cache = fmt.tprintf("%slevel.vnav", dir) }
    s.nav, s.nav_cached, s.nav_ok = ve.nav_mesh_build_cached(&s.world, NAV_MIN, NAV_MAX, ve.R3D_COL_PLAYER, NAV_PARAMS, cache)
    s.yaw = camera_behind(s.start_yaw)
    return ""
}

fighter_make :: proc(w: ^ve.R3D_Collision_World, at: [3]f32, facing: f32, hp: f32, duel: ve.Duel_Def) -> (f: Fighter) {
    f.body = ve.r3d_kcc_default()
    f.body.radius = 0.35
    ve.r3d_kcc_place(&f.body, w, at)
    f.facing = facing
    f.hp = ve.health_make(hp)
    f.duel = ve.duel_fighter_make(duel)
    f.hurt_s, f.dead_s = 99, 0
    return
}

// After a hot reload of the game code (hot.odin): the behaviour registry holds
// procs from the old code; register them again from the new one. Entities
// keep their behaviour names and state, so the next step runs the new procs.
sim_rebind :: proc(s: ^Sim) {
    ve.ent_behaviour_registry_clear(&s.behaviours)
    ve.ent_behaviours_register_builtin(&s.behaviours)
}

sim_destroy :: proc(s: ^Sim) {
    ve.ent_world_destroy(&s.ents)
    ve.ent_behaviour_registry_destroy(&s.behaviours)
    delete(s.triggers)
    delete(s.chapel_model)
    delete(s.relic_item)
    ve.inventory_destroy(&s.inv)
    ve.r3d_world_destroy(&s.world)
    ve.r3d_heightfield_destroy(&s.hf)
    ve.nav_mesh_destroy(&s.nav)
    delete(s.foe_path)
}

// The brain says where to go (a straight direction); on the navmesh the
// guardian heads for the next corner of the shortest path instead, around
// boulders, trees and the chapel walls. Recomputed from the current positions
// every step, so a loaded save replays the same moves.
nav_steer :: proc(s: ^Sim, from, goal: [3]f32, move: [3]f32) -> [3]f32 {
    clear(&s.foe_path)
    if !s.nav_ok || linalg.length2(move) < 1e-8 { return move }
    path, found := ve.nav_mesh_find_path(&s.nav, from, goal, context.temp_allocator)
    if !found || len(path) < 2 { return move }
    for c in path { append(&s.foe_path, c) }
    for c in path[1:] {
        d := c - from
        d.y = 0
        if l := linalg.length(d); l > 0.3 { return d / l }
    }
    return move
}

// The props, in level order.
sim_props :: proc(s: ^Sim) -> []Prop {
    if ve.ecs_count(&s.ents.ecs, Prop) == 0 { return nil }
    return ve.ecs_pool(&s.ents.ecs, Prop).data[:]
}

// Camera yaw that looks along a heading (camera yaw y looks along (sin y, 0, -cos y)).
camera_behind :: proc(facing: f32) -> f32 { return math.atan2(math.sin(facing), -math.cos(facing)) }

heading_dir :: proc(facing: f32) -> [3]f32 { return {math.sin(facing), 0, math.cos(facing)} }

body_target :: proc(f: ^Fighter) -> ve.R3D_Hit_Target { return {center = f.body.pos + {0, 0.9, 0}, radius = BODY_RADIUS} }

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    p, foe := &s.player, &s.foe
    s.yaw += in_.cam_turn

    // player
    wish: [3]f32
    pd := &p.duel
    if !p.hp.dead {
        if linalg.length2(in_.move_world) > 1e-6 {
            d := linalg.normalize([3]f32{in_.move_world.x, 0, in_.move_world.z})
            wish = d * (in_.run ? p.body.run_speed : p.body.walk_speed) * min(linalg.length(in_.move_world), 1)
        } else {
            wish = ve.r3d_kcc_wish(&p.body, ve.r3d_radial_deadzone(in_.move, 0), in_.run, s.yaw)
        }
        if in_.jump && ve.duel_can_act(pd) { ve.r3d_kcc_request_jump(&p.body) }
        ve.duel_guard_set(pd, in_.guard, in_.guard_side)
        if in_.attack && ve.duel_attack(pd, in_.attack_dir) { s.events += {.Swing} }
        to_foe := foe.body.pos - p.body.pos
        squared := !foe.hp.dead && linalg.length(to_foe.xz) < DUEL_LOCK
        if pd.state == .Guard { wish *= GUARD_SLOW }
        if ve.duel_busy(pd) { wish *= 0.25 } // committed to the blow
        if pd.state == .Stagger || pd.state == .Broken { wish *= 0.15 }
        // squared up to the guardian (guard, blow, or close by on foot): face it;
        // the blade sweeps, it does not turn the body mid-strike
        if squared && (pd.state != .Ready || linalg.length(to_foe.xz) < 2.6) {
            if pd.state != .Strike { p.facing = math.atan2(to_foe.x, to_foe.z) }
        } else if wish.x * wish.x + wish.z * wish.z > 1e-4 && pd.state != .Strike {
            p.facing = math.atan2(wish.x, wish.z)
        }
    } else {
        ve.duel_guard_set(pd, false, .Left)
    }
    before := p.body.pos
    ve.r3d_kcc_step(&p.body, &s.world, wish, STEP)
    if p.body.on_floor {
        s.stride += linalg.length((p.body.pos - before).xz)
        if s.stride > (linalg.length(p.body.vel.xz) > 3 ? f32(1.6) : f32(0.8)) { s.stride = 0; s.events += {.Footstep} }
    }

    // foe: the guardian's brain walks it up; in reach the fencing decides
    fd := &foe.duel
    sees := !p.hp.dead && linalg.length((p.body.pos - foe.body.pos).xz) < s.brain.aggro_range
    move, _ := ve.foe_brain_step(&s.brain, foe.body.pos, p.body.pos, sees, ve.duel_busy(fd), foe.hp.dead, STEP)
    move = nav_steer(s, foe.body.pos, s.brain.state == .Return ? s.brain.home : p.body.pos, move)
    fwish: [3]f32
    if !foe.hp.dead {
        running := s.brain.state == .Chase
        fwish = move * (running ? foe.body.run_speed : foe.body.walk_speed)
        to_p := p.body.pos - foe.body.pos
        dist := linalg.length(to_p.xz)
        if s.brain.state == .Attack && !p.hp.dead {
            it := ve.duel_brain_step(&s.fence, fd, pd, dist, STEP)
            ve.duel_guard_set(fd, it.guard, it.side)
            if it.attack && ve.duel_attack(fd, it.dir) { s.events += {.Foe_Swing} }
            fwish = dist > 1e-3 ? [3]f32{to_p.x, 0, to_p.z} / dist * it.advance * foe.body.walk_speed : {}
        } else {
            ve.duel_guard_set(fd, false, .Left)
        }
        if fd.state == .Guard { fwish *= GUARD_SLOW }
        if ve.duel_busy(fd) { fwish *= 0.25 }
        if fd.state == .Stagger || fd.state == .Broken { fwish *= 0.15 }
        if (s.brain.state == .Attack || ve.duel_busy(fd)) && dist > 0.01 {
            if fd.state != .Strike { foe.facing = math.atan2(to_p.x, to_p.z) }
        } else if fwish.x * fwish.x + fwish.z * fwish.z > 1e-4 {
            foe.facing = math.atan2(fwish.x, fwish.z)
        }
    } else {
        ve.duel_guard_set(fd, false, .Left)
    }
    ve.r3d_kcc_step(&foe.body, &s.world, fwish, STEP)

    // the two bodies do not overlap (push apart horizontally, half each)
    d := p.body.pos - foe.body.pos
    dist := linalg.length(d.xz)
    min_d := p.body.radius + foe.body.radius
    if dist < min_d && !foe.hp.dead {
        n := dist > 1e-4 ? [3]f32{d.x, 0, d.z} / dist : [3]f32{0, 0, 1}
        push := (min_d - dist) * 0.5
        p.body.pos += n * push
        foe.body.pos -= n * push
    }

    // blows: each in its strike window, once it reaches the other's body
    blow_step(s, p, foe, false)
    blow_step(s, foe, p, true)
    for f in ([]^Fighter{p, foe}) {
        ve.health_tick(&f.hp, STEP)
        f.hurt_s += STEP
        if f.hp.dead { f.dead_s += STEP } else { f.dead_s = 0 }
    }

    // a fallen player gets up at the spawn; the guardian heals and goes home
    if p.hp.dead && p.dead_s >= RESPAWN_S {
        p^ = fighter_make(&s.world, s.start, s.start_yaw, PLAYER_HP, PLAYER_DUEL)
        s.yaw = camera_behind(s.start_yaw)
        if !foe.hp.dead {
            foe.hp = ve.health_make(FOE_HP)
            foe.duel = ve.duel_fighter_make(FOE_DUEL)
            s.brain.state = .Return
        }
        s.events += {.Respawn}
    }

    // pickups
    if !p.hp.dead {
        for ev in ve.triggers_update(s.triggers[:], p.body.pos + {0, 0.9, 0}, p.body.radius) {
            if ev.kind == .Enter && s.triggers[ev.trigger].name == "relic" {
                ve.inventory_add(&s.inv, s.relic_item)
                s.events += {.Pickup}
            }
        }
    }
    s.time += STEP
    s.steps += 1
    // entity behaviours (functions of the clock, so a loaded save agrees)
    ve.ent_behaviours_update(&s.ents, &s.behaviours, STEP, s.time, s)
}

// One fighter's blow: while it can land and the other's body is in its reach,
// the duel resolves it (parry, block, guard break, glance or hit) and the
// damage goes to the other's health.
blow_step :: proc(s: ^Sim, att, def: ^Fighter, by_foe: bool) {
    if !ve.duel_step(&att.duel, STEP) || att.hp.dead || def.hp.dead { return }
    a := &att.duel
    mask: u64
    targets := [1]ve.R3D_Hit_Target{body_target(def)}
    if len(ve.melee_arc_hits(att.body.pos, heading_dir(att.facing), duel_swing(a.def, a.dir), targets[:], &mask)) == 0 { return }
    geo := ve.duel_blow_geometry(a.dir, att.body.pos, heading_dir(att.facing), def.body.pos, heading_dir(def.facing), ve.duel_landing(a, &def.duel))
    r := ve.duel_resolve(a, &def.duel, geo)
    s.blow = {outcome = r.outcome, by_foe = by_foe, dir = a.dir, damage = r.damage, shield = r.shield, step = s.steps}
    switch r.outcome {
    case .Parried: s.events += {by_foe ? .Parried : .Foe_Parried}
    case .Blocked: s.events += {by_foe ? .Blocked : .Foe_Blocked}
    case .Guard_Broken: s.events += {.Guard_Broken}
    case .Glance: s.events += {.Glance}
    case .Hit, .None:
    }
    if r.damage <= 0 { return }
    applied, killed := ve.health_damage(&def.hp, r.damage, 0.2)
    if applied <= 0 { return }
    def.hurt_s = 0
    s.events += {by_foe ? .Hit_Player : .Hit_Foe}
    if killed {
        if by_foe { s.events += {.Player_Died}; s.deaths += 1 } else { s.events += {.Foe_Died} }
        def.duel.state = .Ready
    }
}

relic_taken :: proc(s: ^Sim) -> bool { return ve.inventory_count(&s.inv, s.relic_item) > 0 }

// Box (half extents, placed by a matrix) as outward-facing collision triangles.
box_tris :: proc(out: ^[dynamic]ve.R3D_Tri, world: linalg.Matrix4f32, half: [3]f32) {
    v :: proc(m: linalg.Matrix4f32, h: [3]f32, i: int) -> [3]f32 {
        c := [4]f32{i & 1 != 0 ? h.x : -h.x, i & 2 != 0 ? h.y : -h.y, i & 4 != 0 ? h.z : -h.z, 1}
        return (m * c).xyz
    }
    faces := [6][4]int{{0, 4, 6, 2}, {1, 3, 7, 5}, {0, 1, 5, 4}, {2, 6, 7, 3}, {0, 2, 3, 1}, {4, 5, 7, 6}}
    for f in faces {
        a, b, c, d := v(world, half, f[0]), v(world, half, f[1]), v(world, half, f[2]), v(world, half, f[3])
        append(out, ve.r3d_tri_make(a, b, c, ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA))
        append(out, ve.r3d_tri_make(a, c, d, ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA))
    }
}

// Saves: everything sim_step changes, in a versioned container (ve.save_write /
// ve.save_read). Bump SAVE_VERSION when the layout changes and add a
// ve.Save_Migration step for the old one.
SAVE_MAGIC :: u32(0x4C484344) // "DCHL"
SAVE_VERSION :: u32(2) // 2: the duel state replaced the plain attack timeline (version 1 saves are refused)

fighter_write :: proc(w: ^ve.Ser_Writer, f: ^Fighter) {
    ve.r3d_kcc_write_state(w, &f.body)
    ve.ser_write_f32(w, f.facing)
    ve.health_write(w, &f.hp)
    ve.duel_fighter_write(w, &f.duel)
    ve.ser_write_f32(w, f.hurt_s)
    ve.ser_write_f32(w, f.dead_s)
}

fighter_read :: proc(r: ^ve.Ser_Reader, f: ^Fighter, def: ve.Duel_Def) {
    ve.r3d_kcc_read_state(r, &f.body)
    f.facing = ve.ser_read_f32(r)
    ve.health_read(r, &f.hp)
    ve.duel_fighter_read(r, &f.duel, def)
    f.hurt_s = ve.ser_read_f32(r)
    f.dead_s = ve.ser_read_f32(r)
}

sim_save :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    fighter_write(w, &s.player)
    fighter_write(w, &s.foe)
    ve.foe_brain_write(w, &s.brain)
    ve.duel_brain_write(w, &s.fence)
    ve.trigger_state_write(w, s.triggers[:])
    ve.inventory_write(w, &s.inv)
    ve.ser_write_f32(w, s.yaw)
    ve.ser_write_i32(w, i32(s.deaths))
    ve.ser_write_f32(w, s.stride)
    ve.ser_write_f32(w, s.time)
    ve.ser_write_i32(w, i32(s.steps))
}

// Loads into a scratch copy first, so a damaged save leaves the game as it was.
sim_load :: proc(s: ^Sim, payload: []u8) -> bool {
    r := ve.ser_reader(payload)
    p, foe, brain, fence := s.player, s.foe, s.brain, s.fence
    fighter_read(&r, &p, PLAYER_DUEL)
    fighter_read(&r, &foe, FOE_DUEL)
    ve.foe_brain_read(&r, &brain)
    ve.duel_brain_read(&r, &fence)
    trig := make([]ve.Trigger, len(s.triggers), context.temp_allocator)
    copy(trig, s.triggers[:])
    if !ve.trigger_state_read(&r, trig) { return false }
    inv: ve.Inventory
    if !ve.inventory_read(&r, &inv) { ve.inventory_destroy(&inv); return false }
    yaw := ve.ser_read_f32(&r)
    deaths := int(ve.ser_read_i32(&r))
    stride := ve.ser_read_f32(&r)
    t := ve.ser_read_f32(&r)
    steps := int(ve.ser_read_i32(&r))
    if r.err { ve.inventory_destroy(&inv); return false }
    s.player, s.foe, s.brain, s.fence = p, foe, brain, fence
    copy(s.triggers[:], trig)
    ve.inventory_destroy(&s.inv)
    s.inv = inv
    s.yaw, s.deaths, s.stride, s.time, s.steps = yaw, deaths, stride, t, steps
    return true
}
