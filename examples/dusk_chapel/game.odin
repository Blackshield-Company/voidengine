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
GUARD_ARC_COS :: f32(0.35) // a raised guard stops blows within ~70 degrees of the facing
GUARD_SLOW :: f32(0.35)    // step speed with the guard up
BODY_RADIUS :: f32(0.45) // hit body of either fighter (melee_arc_hits target)

PLAYER_SWORD :: ve.Attack_Def{windup = 0.22, active = 0.16, recovery = 0.32, damage = 25, reach = 1.7, arc_deg = 120, height = 1.8}
FOE_SWORD :: ve.Attack_Def{windup = 0.5, active = 0.16, recovery = 0.6, damage = 14, reach = 1.5, arc_deg = 90, height = 1.8}

// What the player asked for this step (from the action map, a pad, a replay
// or the smoke autopilot).
Sim_Input :: struct {
    move:       [2]f32, // camera relative: x = right, y = forward, length <= 1
    run:        bool,
    jump:       bool,
    attack:     bool,
    cam_turn:   f32,    // radians this step
    move_world: [3]f32, // when non-zero: world direction instead of `move` (autopilot)
    guard:      bool,   // held: raise the guard (blocks a blow from the front, slows the step)
}

// What happened during a step: render.odin plays sounds and HUD notices.
Sim_Event :: enum u8 { Swing, Foe_Swing, Hit_Foe, Hit_Player, Foe_Died, Player_Died, Respawn, Pickup, Footstep, Blocked }

// Component on the entities of kind "prop" (scene props "model", "collide").
Prop :: struct {
    model: string, // "fir", "boulder", "stump", "fern" (the entity's prop, owned by the entity world)
    world: linalg.Matrix4f32, // seated on the ground
}

Fighter :: struct {
    body:   ve.R3D_Kcc,
    facing: f32, // heading (radians, 0 = +Z)
    hp:     ve.Health,
    atk:    ve.Attack_State,
    hurt_s: f32, // seconds since the last hit (animation)
    dead_s: f32, // seconds since death
    guard:  bool, // guard raised this step (from the input; not saved)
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
    triggers:  [dynamic]ve.Trigger,
    relic_item: string, // owned
    relic_pos: [3]f32,
    inv:       ve.Inventory,
    deaths:    int,
    stride:    f32, // metres walked since the last footstep event
    time:      f32,
    steps:     int,
    events:    bit_set[Sim_Event], // this step only (not saved)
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
            s.brain.attack_range = 1.4
            s.brain.leash = 18
            s.brain.cooldown = 0.7
            s.foe = fighter_make(&s.world, p, ve.ent_yaw(ents, e), FOE_HP)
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
    s.player = fighter_make(&s.world, s.start, s.start_yaw, PLAYER_HP)
    // navmesh from the level's collision (terrain, chapel, prop boxes), cached
    // in the user data dir while the geometry is unchanged
    cache := ""
    if dir := ve.game_data_dir("voidengine", "dusk_chapel", context.temp_allocator); len(dir) > 0 { cache = fmt.tprintf("%slevel.vnav", dir) }
    s.nav, s.nav_cached, s.nav_ok = ve.nav_mesh_build_cached(&s.world, NAV_MIN, NAV_MAX, ve.R3D_COL_PLAYER, NAV_PARAMS, cache)
    s.yaw = camera_behind(s.start_yaw)
    return ""
}

fighter_make :: proc(w: ^ve.R3D_Collision_World, at: [3]f32, facing: f32, hp: f32) -> (f: Fighter) {
    f.body = ve.r3d_kcc_default()
    f.body.radius = 0.35
    ve.r3d_kcc_place(&f.body, w, at)
    f.facing = facing
    f.hp = ve.health_make(hp)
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
    if !p.hp.dead {
        if linalg.length2(in_.move_world) > 1e-6 {
            d := linalg.normalize([3]f32{in_.move_world.x, 0, in_.move_world.z})
            wish = d * (in_.run ? p.body.run_speed : p.body.walk_speed)
        } else {
            wish = ve.r3d_kcc_wish(&p.body, ve.r3d_radial_deadzone(in_.move, 0), in_.run, s.yaw)
        }
        if in_.jump && !ve.attack_busy(&p.atk) { ve.r3d_kcc_request_jump(&p.body) }
        p.guard = in_.guard && !ve.attack_busy(&p.atk)
        if p.guard {
            wish *= GUARD_SLOW
            // face the guardian when it is close, so the guard is where its blows come from
            d := foe.body.pos - p.body.pos
            if !foe.hp.dead && linalg.length(d.xz) < 3.5 { p.facing = math.atan2(d.x, d.z) }
        }
        if in_.attack && !p.guard && ve.attack_start(&p.atk, PLAYER_SWORD) {
            s.events += {.Swing}
            // soft lock-on: turn toward the foe when it is close
            if !foe.hp.dead {
                d := foe.body.pos - p.body.pos
                if linalg.length(d.xz) < PLAYER_SWORD.reach + 1.2 { p.facing = math.atan2(d.x, d.z) }
            }
        }
        if ve.attack_busy(&p.atk) { wish *= 0.25 } // committed to the swing
        if wish.x * wish.x + wish.z * wish.z > 1e-4 && p.atk.phase != .Active && !p.guard { p.facing = math.atan2(wish.x, wish.z) }
    } else {
        p.guard = false
    }
    before := p.body.pos
    ve.r3d_kcc_step(&p.body, &s.world, wish, STEP)
    if p.body.on_floor {
        s.stride += linalg.length((p.body.pos - before).xz)
        if s.stride > (linalg.length(p.body.vel.xz) > 3 ? f32(1.6) : f32(0.8)) { s.stride = 0; s.events += {.Footstep} }
    }

    // foe
    sees := !p.hp.dead && linalg.length((p.body.pos - foe.body.pos).xz) < s.brain.aggro_range
    move, attack := ve.foe_brain_step(&s.brain, foe.body.pos, p.body.pos, sees, ve.attack_busy(&foe.atk), foe.hp.dead, STEP)
    move = nav_steer(s, foe.body.pos, s.brain.state == .Return ? s.brain.home : p.body.pos, move)
    fwish: [3]f32
    if !foe.hp.dead {
        running := s.brain.state == .Chase
        fwish = move * (running ? foe.body.run_speed : foe.body.walk_speed)
        if ve.attack_busy(&foe.atk) { fwish = {} }
        if attack && ve.attack_start(&foe.atk, FOE_SWORD) { s.events += {.Foe_Swing} }
        if s.brain.state == .Attack || ve.attack_busy(&foe.atk) {
            d := p.body.pos - foe.body.pos
            if foe.atk.phase != .Active && linalg.length(d.xz) > 0.01 { foe.facing = math.atan2(d.x, d.z) }
        } else if fwish.x * fwish.x + fwish.z * fwish.z > 1e-4 {
            foe.facing = math.atan2(fwish.x, fwish.z)
        }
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

    // swings
    if phase, hitting := ve.attack_step(&p.atk, STEP); hitting && !foe.hp.dead {
        _ = phase
        targets := [1]ve.R3D_Hit_Target{body_target(foe)}
        for _ in ve.melee_arc_hits(p.body.pos, heading_dir(p.facing), p.atk.def, targets[:], &p.atk.hit_mask) {
            if applied, killed := ve.health_damage(&foe.hp, p.atk.def.damage); applied > 0 {
                s.events += {.Hit_Foe}
                foe.hurt_s = 0
                if killed { s.events += {.Foe_Died}; foe.atk = {} }
            }
        }
    }
    if _, hitting := ve.attack_step(&foe.atk, STEP); hitting && !p.hp.dead && !foe.hp.dead {
        targets := [1]ve.R3D_Hit_Target{body_target(p)}
        for _ in ve.melee_arc_hits(foe.body.pos, heading_dir(foe.facing), foe.atk.def, targets[:], &foe.atk.hit_mask) {
            to_foe := foe.body.pos - p.body.pos
            if p.guard && linalg.length(to_foe.xz) > 1e-4 && linalg.dot(heading_dir(p.facing).xz, linalg.normalize(to_foe.xz)) > GUARD_ARC_COS {
                s.events += {.Blocked} // caught on the guard
                continue
            }
            if applied, killed := ve.health_damage(&p.hp, foe.atk.def.damage); applied > 0 {
                s.events += {.Hit_Player}
                p.hurt_s = 0
                if killed { s.events += {.Player_Died}; s.deaths += 1; p.atk = {} }
            }
        }
    }
    for f in ([]^Fighter{p, foe}) {
        ve.health_tick(&f.hp, STEP)
        f.hurt_s += STEP
        if f.hp.dead { f.dead_s += STEP } else { f.dead_s = 0 }
    }

    // a fallen player gets up at the spawn; the guardian heals and goes home
    if p.hp.dead && p.dead_s >= RESPAWN_S {
        p^ = fighter_make(&s.world, s.start, s.start_yaw, PLAYER_HP)
        s.yaw = camera_behind(s.start_yaw)
        if !foe.hp.dead {
            foe.hp = ve.health_make(FOE_HP)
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
SAVE_VERSION :: u32(1)

fighter_write :: proc(w: ^ve.Ser_Writer, f: ^Fighter) {
    ve.r3d_kcc_write_state(w, &f.body)
    ve.ser_write_f32(w, f.facing)
    ve.health_write(w, &f.hp)
    ve.attack_write(w, &f.atk)
    ve.ser_write_f32(w, f.hurt_s)
    ve.ser_write_f32(w, f.dead_s)
}

fighter_read :: proc(r: ^ve.Ser_Reader, f: ^Fighter, def: ve.Attack_Def) {
    ve.r3d_kcc_read_state(r, &f.body)
    f.facing = ve.ser_read_f32(r)
    ve.health_read(r, &f.hp)
    ve.attack_read(r, &f.atk, def)
    f.hurt_s = ve.ser_read_f32(r)
    f.dead_s = ve.ser_read_f32(r)
}

sim_save :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    fighter_write(w, &s.player)
    fighter_write(w, &s.foe)
    ve.foe_brain_write(w, &s.brain)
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
    p, foe, brain := s.player, s.foe, s.brain
    fighter_read(&r, &p, PLAYER_SWORD)
    fighter_read(&r, &foe, FOE_SWORD)
    ve.foe_brain_read(&r, &brain)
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
    s.player, s.foe, s.brain = p, foe, brain
    copy(s.triggers[:], trig)
    ve.inventory_destroy(&s.inv)
    s.inv = inv
    s.yaw, s.deaths, s.stride, s.time, s.steps = yaw, deaths, stride, t, steps
    return true
}
