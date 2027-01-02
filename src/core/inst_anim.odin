package voidengine

// ============================================================================
// inst_anim — baked pose palettes for animated instancing (genre Phase 6,
// docs/SCALE.md), and the mannequin: an engine-made skinned figure with
// idle / walk / run / attack / die clips, so crowds of animated units need no
// imported asset.
//
// A bake samples every clip of a model's first skin at `fps` into skinning
// matrices (global(joint) * inverse_bind), laid out as one flat palette of
// rows: clip c, frame f, joint j sits at row clip_first[c] * joints + f *
// joints + j. An instance draws with its palette base (r3d_anim_bake_row):
// the GPU reads its four joints' matrices from the palette (gl3d_inst.odin
// uploads it as a texture buffer), so thousands of units share one skeleton
// and one upload; per instance only a clip, a time and a tint change.
//
// Pose LOD: r3d_anim_bake_row takes a step: frames are taken on multiples of
// `step` (step 2 = half the pose rate, 4 = a quarter), so distant units move
// in coarser steps; Inst_Set (inst_set.odin) picks the step per LOD.
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:strings"

R3D_Anim_Bake :: struct {
    fps:        f32,
    joints:     int,                     // joints of skin 0 (rows per frame)
    clip_first: [dynamic]int,            // per clip: its first frame in the palette
    clip_count: [dynamic]int,            // per clip: frames
    clip_len:   [dynamic]f32,            // per clip: duration (s)
    rows:       [dynamic]linalg.Matrix4f32, // frames * joints skinning matrices
}

// Bake every clip of m (skin 0) at fps frames per second. A model without a
// skin bakes nothing (joints = 0) and every row is 0.
r3d_anim_bake :: proc(b: ^R3D_Anim_Bake, m: ^R3D_Model, fps: f32 = 30) {
    b.fps = max(fps, 1)
    if len(m.skins) == 0 { return }
    skin := &m.skins[0]
    b.joints = len(skin.joints)
    n := len(m.skeleton.parents)
    local := make([]R3D_Trs, n, context.temp_allocator)
    global := make([]linalg.Matrix4f32, n, context.temp_allocator)
    frame := 0
    for &c in m.clips {
        count := max(int(math.ceil(c.duration * b.fps)), 1) + 1 // both ends: loops wrap at count - 1
        append(&b.clip_first, frame)
        append(&b.clip_count, count)
        append(&b.clip_len, c.duration)
        for f in 0 ..< count {
            t := min(f32(f) / b.fps, c.duration)
            r3d_anim_clip_sample(&m.skeleton, &c, t, false, local)
            r3d_pose_global(&m.skeleton, local, global)
            for j in 0 ..< b.joints {
                append(&b.rows, global[skin.joints[j]] * skin.inverse_bind[j])
            }
        }
        frame += count
    }
}

r3d_anim_bake_destroy :: proc(b: ^R3D_Anim_Bake) {
    delete(b.clip_first)
    delete(b.clip_count)
    delete(b.clip_len)
    delete(b.rows)
    b^ = {}
}

// Frames in the palette (all clips).
r3d_anim_bake_frames :: proc "contextless" (b: ^R3D_Anim_Bake) -> int {
    return b.joints > 0 ? len(b.rows) / b.joints : 0
}

// The frame of a clip at time t (wrapped when looping, held at the end
// otherwise), snapped down to a multiple of step (pose LOD).
r3d_anim_bake_frame :: proc "contextless" (b: ^R3D_Anim_Bake, clip: int, t: f32, loop := true, step := 1) -> int {
    if clip < 0 || clip >= len(b.clip_first) { return 0 }
    d := b.clip_len[clip]
    count := b.clip_count[clip]
    tt := t
    if d <= 0 { tt = 0 } else if loop {
        tt = t - d * f32(int(t / d))
        if tt < 0 { tt += d }
    } else { tt = min(max(t, 0), d) }
    f := int(tt * b.fps + 0.5)
    if loop {
        last := max(count - 1, 1) // frame count - 1 equals frame 0 on a loop
        f %= last
    } else { f = min(f, count - 1) }
    s := max(step, 1)
    f -= f % s
    return b.clip_first[clip] + f
}

// The palette row of the first joint of that frame (the instance's base).
r3d_anim_bake_row :: proc "contextless" (b: ^R3D_Anim_Bake, clip: int, t: f32, loop := true, step := 1) -> int {
    return r3d_anim_bake_frame(b, clip, t, loop, step) * b.joints
}

// ----------------------------------------------------------------------------
// The mannequin
// ----------------------------------------------------------------------------

// Joints (skin 0 joint index = skeleton node index).
R3D_Mannequin_Joint :: enum u8 { Root, Hips, Chest, Head, Arm_L, Arm_R, Leg_L, Leg_R, Weapon }

// Clips, in model.clips order.
R3D_Mannequin_Clip :: enum u8 { Idle, Walk, Run, Attack, Die }

R3D_Mannequin_Colors :: struct {
    body, skin, legs, gear: [4]f32,
}

R3D_MANNEQUIN_COLORS :: R3D_Mannequin_Colors{
    body = {0.82, 0.82, 0.84, 1}, // white so the instance tint reads as the team colour
    skin = {0.86, 0.70, 0.56, 1},
    legs = {0.30, 0.30, 0.34, 1},
    gear = {0.55, 0.56, 0.60, 1},
}

// Heights (metres) of the bind pose.
@(private = "file") MQ_HIP :: f32(0.92)
@(private = "file") MQ_CHEST :: f32(1.22)
@(private = "file") MQ_NECK :: f32(1.5)
@(private = "file") MQ_SHOULDER :: f32(1.42)

// An engine-made skinned figure about 1.75 m tall facing +z: LOD 0 (rounded
// limbs, ~900 triangles), LOD 1 (boxes, 108 triangles) skinned to the same
// skeleton, and LOD 2: one rigid box (12 triangles, no skin) for the farthest
// units. Every part is rigidly bound to one joint (weight 1). Colours are
// vertex colours (the material has vertex_color on), so one material and one
// draw per LOD cover the whole figure.
r3d_mannequin_build :: proc(m: ^R3D_Model, colors := R3D_MANNEQUIN_COLORS) {
    J :: R3D_Mannequin_Joint
    names := [J]string{.Root = "root", .Hips = "hips", .Chest = "chest", .Head = "head", .Arm_L = "arm_l", .Arm_R = "arm_r", .Leg_L = "leg_l", .Leg_R = "leg_r", .Weapon = "weapon"}
    parent := [J]int{.Root = -1, .Hips = 0, .Chest = 1, .Head = 2, .Arm_L = 2, .Arm_R = 2, .Leg_L = 1, .Leg_R = 1, .Weapon = int(J.Arm_R)}
    world := [J][3]f32{
        .Root = {0, 0, 0}, .Hips = {0, MQ_HIP, 0}, .Chest = {0, MQ_CHEST, 0}, .Head = {0, MQ_NECK, 0},
        .Arm_L = {0.24, MQ_SHOULDER, 0}, .Arm_R = {-0.24, MQ_SHOULDER, 0},
        .Leg_L = {0.1, MQ_HIP, 0}, .Leg_R = {-0.1, MQ_HIP, 0}, .Weapon = {-0.26, 0.8, 0.08},
    }
    for j in J {
        append(&m.skeleton.names, strings.clone(names[j]))
        append(&m.skeleton.parents, parent[j])
        rest := R3D_TRS_IDENTITY
        rest.t = parent[j] >= 0 ? world[j] - world[J(parent[j])] : world[j]
        append(&m.skeleton.rest, rest)
    }
    skin := R3D_Skin{name = strings.clone("mannequin")}
    for j in J {
        append(&skin.joints, int(j))
        append(&skin.inverse_bind, linalg.matrix4_translate_f32(-world[j]))
    }
    append(&m.skins, skin)
    mt := r3d_default_material()
    mt.base_color = {1, 1, 1, 1}
    mt.roughness = 0.7
    mt.vertex_color = true
    append(&m.materials, mt)
    mat := len(m.materials) - 1

    Part :: struct { joint: J, centre, half: [3]f32, color: [4]f32, round: bool }
    parts := [?]Part{
        {.Hips, {0, MQ_HIP + 0.05, 0}, {0.17, 0.1, 0.11}, colors.legs, false},
        {.Chest, {0, MQ_CHEST + 0.06, 0}, {0.2, 0.2, 0.12}, colors.body, false},
        {.Head, {0, MQ_NECK + 0.14, 0}, {0.1, 0.12, 0.1}, colors.skin, true},
        {.Arm_L, {0.27, MQ_SHOULDER - 0.3, 0}, {0.055, 0.3, 0.055}, colors.body, true},
        {.Arm_R, {-0.27, MQ_SHOULDER - 0.3, 0}, {0.055, 0.3, 0.055}, colors.body, true},
        {.Leg_L, {0.1, MQ_HIP - 0.45, 0}, {0.07, 0.45, 0.07}, colors.legs, true},
        {.Leg_R, {-0.1, MQ_HIP - 0.45, 0}, {0.07, 0.45, 0.07}, colors.legs, true},
        {.Weapon, {-0.27, 0.75, 0.32}, {0.025, 0.025, 0.34}, colors.gear, false},
    }
    for lod in 0 ..< 2 {
        p := R3D_Model_Prim{name = strings.clone(lod == 0 ? "mannequin" : "mannequin_lod1"), node = 0, skin = 0, material = mat, lod = u8(lod)}
        for part in parts {
            mesh: R3D_Mesh_Data
            if lod == 0 && part.round {
                r := min(part.half.x, part.half.z)
                mesh = r3d_mesh_capsule(r, max(part.half.y - r, 0.01), 10, 3)
                for &v in mesh.vertices { v.pos += part.centre }
            } else {
                mesh = r3d_box_world_uv(part.centre, part.half, 0, 1)
            }
            base := u32(len(p.vertices))
            for v in mesh.vertices {
                append(&p.vertices, R3D_Skin_Vertex{pos = v.pos, normal = v.normal, uv = v.uv, joints = {u16(part.joint), 0, 0, 0}, weights = {1, 0, 0, 0}})
                append(&p.colors, part.color)
            }
            for i in mesh.indices { append(&p.indices, base + i) }
            r3d_mesh_data_destroy(&mesh)
        }
        r3d_fix_winding(p.vertices[:], p.indices[:])
        r3d_generate_tangents(p.vertices[:], p.indices[:])
        r3d_prim_bounds(&p)
        append(&m.prims, p)
    }
    { // LOD 2: one rigid box the size of the figure
        mesh := r3d_box_world_uv({0, 0.88, 0}, {0.2, 0.88, 0.12}, 0, 1)
        p := R3D_Model_Prim{name = strings.clone("mannequin_lod2"), node = 0, skin = -1, material = mat, lod = 2}
        for v in mesh.vertices {
            append(&p.vertices, R3D_Skin_Vertex{pos = v.pos, normal = v.normal, uv = v.uv})
            append(&p.colors, v.pos.y > 1.45 ? colors.skin : v.pos.y < 0.9 ? colors.legs : colors.body)
        }
        for i in mesh.indices { append(&p.indices, i) }
        r3d_mesh_data_destroy(&mesh)
        r3d_fix_winding(p.vertices[:], p.indices[:])
        r3d_generate_tangents(p.vertices[:], p.indices[:])
        r3d_prim_bounds(&p)
        append(&m.prims, p)
    }
    mannequin_clips(m)
}

// Triangles of the primitives of exactly one LOD (r3d_model_lod_triangles also counts skinned level-0 prims).
r3d_model_lod_tris_exact :: proc(m: ^R3D_Model, lod: u8) -> (n: int) {
    for &p in m.prims { if p.lod == lod { n += len(p.indices) / 3 } }
    return
}

// Primitives (draw calls per instanced batch) of one LOD.
r3d_model_lod_prims :: proc(m: ^R3D_Model, lod: u8) -> (n: int) {
    for &p in m.prims { if p.lod == lod && len(p.indices) > 0 { n += 1 } }
    return
}

@(private = "file")
mannequin_clips :: proc(m: ^R3D_Model) {
    J :: R3D_Mannequin_Joint
    X :: [3]f32{1, 0, 0}
    Clip_Def :: struct { name: string, duration: f32 }
    // rotation track about an axis: angles (radians) at evenly spaced keys
    rot :: proc(c: ^R3D_Anim_Clip, j: J, axis: [3]f32, angles: []f32) {
        tr := R3D_Anim_Track{node = int(j), path = .Rotation, interp = .Linear}
        tr.times = make([]f32, len(angles))
        tr.values = make([]f32, len(angles) * 4)
        for a, k in angles {
            tr.times[k] = c.duration * f32(k) / f32(max(len(angles) - 1, 1))
            q := r3d_quat_axis_angle(axis, a)
            tr.values[k * 4 + 0], tr.values[k * 4 + 1], tr.values[k * 4 + 2], tr.values[k * 4 + 3] = q.x, q.y, q.z, q.w
        }
        append(&c.tracks, tr)
    }
    move :: proc(c: ^R3D_Anim_Clip, j: J, base: [3]f32, offsets: [][3]f32) {
        tr := R3D_Anim_Track{node = int(j), path = .Translation, interp = .Linear}
        tr.times = make([]f32, len(offsets))
        tr.values = make([]f32, len(offsets) * 3)
        for o, k in offsets {
            tr.times[k] = c.duration * f32(k) / f32(max(len(offsets) - 1, 1))
            p := base + o
            tr.values[k * 3 + 0], tr.values[k * 3 + 1], tr.values[k * 3 + 2] = p.x, p.y, p.z
        }
        append(&c.tracks, tr)
    }
    hips := [3]f32{0, MQ_HIP, 0}
    s :: math.PI / 180
    { // idle: breathing, arms hang and sway
        c := R3D_Anim_Clip{name = strings.clone("idle"), duration = 2}
        rot(&c, .Chest, X, {0, 3 * s, 0})
        rot(&c, .Arm_L, {0, 0, 1}, {4 * s, 7 * s, 4 * s})
        rot(&c, .Arm_R, {0, 0, 1}, {-4 * s, -7 * s, -4 * s})
        move(&c, .Hips, hips, {{0, 0, 0}, {0, -0.015, 0}, {0, 0, 0}})
        append(&m.clips, c)
    }
    { // walk: legs and arms swing in opposition, a small bob
        c := R3D_Anim_Clip{name = strings.clone("walk"), duration = 1}
        a := f32(28 * s)
        rot(&c, .Leg_L, X, {-a, 0, a, 0, -a})
        rot(&c, .Leg_R, X, {a, 0, -a, 0, a})
        rot(&c, .Arm_L, X, {a * 0.7, 0, -a * 0.7, 0, a * 0.7})
        rot(&c, .Arm_R, X, {-a * 0.7, 0, a * 0.7, 0, -a * 0.7})
        move(&c, .Hips, hips, {{0, 0, 0}, {0, 0.03, 0}, {0, 0, 0}, {0, 0.03, 0}, {0, 0, 0}})
        append(&m.clips, c)
    }
    { // run: wider swing, leaning forward
        c := R3D_Anim_Clip{name = strings.clone("run"), duration = 0.6}
        a := f32(48 * s)
        rot(&c, .Leg_L, X, {-a, 0, a, 0, -a})
        rot(&c, .Leg_R, X, {a, 0, -a, 0, a})
        rot(&c, .Arm_L, X, {a, 0, -a, 0, a})
        rot(&c, .Arm_R, X, {-a, 0, a, 0, -a})
        rot(&c, .Chest, X, {14 * s, 12 * s, 14 * s, 12 * s, 14 * s})
        move(&c, .Hips, hips, {{0, 0, 0}, {0, 0.06, 0}, {0, 0, 0}, {0, 0.06, 0}, {0, 0, 0}})
        append(&m.clips, c)
    }
    { // attack: the right arm winds up and swings down
        c := R3D_Anim_Clip{name = strings.clone("attack"), duration = 0.7}
        rot(&c, .Arm_R, X, {0, -150 * s, -160 * s, 20 * s, 0})
        rot(&c, .Chest, {0, 1, 0}, {0, -20 * s, -25 * s, 25 * s, 0})
        append(&m.clips, c)
    }
    { // die: knees give, the body falls back (not looped)
        c := R3D_Anim_Clip{name = strings.clone("die"), duration = 0.9}
        rot(&c, .Hips, X, {0, -20 * s, -80 * s, -88 * s})
        move(&c, .Hips, hips, {{0, 0, 0}, {0, -0.2, 0}, {0, -0.7, 0}, {0, -0.78, 0}})
        rot(&c, .Arm_L, {0, 0, 1}, {0, 40 * s, 70 * s, 75 * s})
        rot(&c, .Arm_R, {0, 0, 1}, {0, -40 * s, -70 * s, -75 * s})
        append(&m.clips, c)
    }
}
