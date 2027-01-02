package __NAME__

// The simulation: everything that decides what happens, with no window and no
// GPU, stepped at a fixed 60 Hz. main.odin runs it headless for `--smoke`;
// render.odin only reads it. Keep it that way and the game stays testable and
// replayable (engine docs/ai/CONVENTIONS.md: determinism).

import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import ve "voidengine:core"

STEP :: f32(1.0 / 60)

LEVEL_FILE :: "scenes/level.vscene.json" // edit it in Studio (open this folder) or by hand

// One block of level geometry (also drawn by render.odin): a box with half
// extents `half` placed by `world` (position, yaw/pitch/roll, scale).
Block :: struct {
    name:  string,
    world: linalg.Matrix4f32,
    half:  [3]f32,
}

// What the player asked for this step (from the action map, a pad, a replay
// or the smoke script).
Sim_Input :: struct {
    move:     [2]f32, // x = right, y = forward, length <= 1
    run:      bool,
    jump:     bool,
    cam_turn: f32,    // radians this step
}

Sim :: struct {
    blocks: [dynamic]Block,
    start:  [3]f32,
    level:  ve.Scene_Level, // what was built in Studio's Level tab: pieces and terrain (the engine's docs/LEVEL-TOOLS.md)
    world:  ve.R3D_Collision_World,
    player: ve.R3D_Kcc,
    yaw:    f32, // camera heading; movement is relative to it
    facing: f32, // player heading (radians, 0 = +Z)
    time:   f32,
    steps:  int,
}

// Build the level from the scene file: nodes with kind = "block" (bounds =
// half extents) and one kind = "spawn", plus the Level tab's pieces and terrain
// from it and from the main scene (--scene). Returns an error message or "".
sim_init :: proc(s: ^Sim) -> string {
    doc, err := ve.scene_doc_load(LEVEL_FILE)
    if len(err) > 0 { return err }
    defer ve.scene_doc_destroy(&doc)
    for &n in doc.nodes {
        switch ve.scene_doc_string(&n, "kind") {
        case "block":
            b := Block{name = strings.clone(n.name), world = n.world, half = ve.scene_doc_vec3(&n, "bounds", {0.5, 0.5, 0.5})}
            append(&s.blocks, b)
            tris: [dynamic]ve.R3D_Tri
            box_tris(&tris, b.world, b.half)
            ve.r3d_world_add_mesh(&s.world, tris)
        case "spawn":
            s.start = ve.scene_doc_pos(&n)
        }
    }
    s.level = ve.scene_level_load_args(os.args, LEVEL_FILE)
    ve.scene_level_collide(&s.level, &s.world, ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA)
    if len(s.blocks) == 0 && ve.scene_level_empty(&s.level) { return "the level has no blocks" }
    s.player = ve.r3d_kcc_default()
    ve.r3d_kcc_place(&s.player, &s.world, s.start)
    return ""
}

sim_destroy :: proc(s: ^Sim) {
    for b in s.blocks { delete(b.name) }
    delete(s.blocks)
    ve.r3d_world_destroy(&s.world)
    ve.scene_level_destroy(&s.level)
}

// After a hot reload of the game code (hot.odin): re-point anything in Sim
// that refers to code or package variables. Nothing yet; behaviour
// registries (ve.ent_behaviour_registry_clear + register) would go here.
sim_rebind :: proc(s: ^Sim) {}

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.yaw += in_.cam_turn
    if in_.jump { ve.r3d_kcc_request_jump(&s.player) }
    wish := ve.r3d_kcc_wish(&s.player, ve.r3d_radial_deadzone(in_.move, 0), in_.run, s.yaw)
    ve.r3d_kcc_step(&s.player, &s.world, wish, STEP)
    if wish.x * wish.x + wish.z * wish.z > 1e-4 { s.facing = math.atan2(wish.x, wish.z) }
    s.time += STEP
    s.steps += 1
}

// Box (half extents, placed by a matrix) as outward-facing collision triangles.
box_tris :: proc(out: ^[dynamic]ve.R3D_Tri, world: linalg.Matrix4f32, half: [3]f32) {
    v :: proc(m: linalg.Matrix4f32, h: [3]f32, i: int) -> [3]f32 {
        c := [4]f32{i & 1 != 0 ? h.x : -h.x, i & 2 != 0 ? h.y : -h.y, i & 4 != 0 ? h.z : -h.z, 1}
        return (m * c).xyz
    }
    // corner order per face, counter-clockwise seen from outside
    faces := [6][4]int{{0, 4, 6, 2}, {1, 3, 7, 5}, {0, 1, 5, 4}, {2, 6, 7, 3}, {0, 2, 3, 1}, {4, 5, 7, 6}}
    for f in faces {
        a, b, c, d := v(world, half, f[0]), v(world, half, f[1]), v(world, half, f[2]), v(world, half, f[3])
        append(out, ve.r3d_tri_make(a, b, c, ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA))
        append(out, ve.r3d_tri_make(a, c, d, ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA))
    }
}

// Saves: the state that sim_step changes, in a versioned container
// (ve.save_write / ve.save_read). Bump SAVE_VERSION when the layout changes
// and add a ve.Save_Migration step for the old one.
SAVE_MAGIC :: u32(0x4D41_4756) // "VGAM"
SAVE_VERSION :: u32(1)

sim_save :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    ve.r3d_kcc_write_state(w, &s.player)
    ve.ser_write_f32(w, s.yaw)
    ve.ser_write_f32(w, s.facing)
    ve.ser_write_f32(w, s.time)
    ve.ser_write_i32(w, i32(s.steps))
}

sim_load :: proc(s: ^Sim, payload: []u8) -> bool {
    r := ve.ser_reader(payload)
    k := s.player
    ve.r3d_kcc_read_state(&r, &k)
    yaw := ve.ser_read_f32(&r)
    facing := ve.ser_read_f32(&r)
    t := ve.ser_read_f32(&r)
    steps := int(ve.ser_read_i32(&r))
    if r.err { return false }
    s.player, s.yaw, s.facing, s.time, s.steps = k, yaw, facing, t, steps
    return true
}
