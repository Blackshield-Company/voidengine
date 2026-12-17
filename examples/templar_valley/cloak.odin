package templar_valley

// The Templar's white mantle: a small verlet cloth (ve.R3D_Cloth) pinned
// across the back of the shoulders, colliding with a torso capsule and, when
// mounted, the horse's back. Fixed 1/60 s step per drawn frame, render-only
// (headless fixtures never create it), drawn and shadowed as a double-sided
// cloth material.

import "core:math/linalg"
import ve "../../src/core"

CLOAK_W :: 11
CLOAK_H :: 25

Cloak :: struct {
    ready:  bool,
    failed: bool,
    cloth:  ve.R3D_Cloth,
    model:  ve.R3D_Model,
    gl:     ve.GL3D_Model,
    mesh:   ve.R3D_Mesh_Data,
    joints: [5]int, // UpperArm.L, UpperArm.R, Chest, Hips, Neck
}

cloak: Cloak

@(private="file")
joint_world :: proc(g: ^Game, rm: linalg.Matrix4f32, j: int) -> [3]f32 {
    return ve.r3d_mat4_transform_point(rm * g.king_pose.global[j], {0, 0, 0})
}

@(private="file")
cloak_pins :: proc(g: ^Game, rm: linalg.Matrix4f32, pins: ^[CLOAK_W][3]f32) -> (fwd: [3]f32) {
    l := joint_world(g, rm, cloak.joints[0])
    r := joint_world(g, rm, cloak.joints[1])
    neck := joint_world(g, rm, cloak.joints[4])
    // the rig faces +Z: forward in world from the rider matrix
    fwd = linalg.normalize(ve.r3d_mat4_transform_point(rm, {0, 0, 1}) - ve.r3d_mat4_transform_point(rm, {0, 0, 0}))
    mid := (l + r) * 0.5
    // pull the pin line in toward the neck (a mantle sits on the shoulder
    // tops, clasped at the collar) and a little behind the back
    l = mid + (l - mid) * 1.1; r = mid + (r - mid) * 1.1
    lift := [3]f32{0, max(neck.y - mid.y, 0) * 0.3 + 0.02, 0}
    for x in 0 ..< CLOAK_W {
        t := f32(x) / f32(CLOAK_W - 1)
        pins[x] = l + (r - l) * t + lift - fwd * 0.11
    }
    return
}

cloak_update_and_upload :: proc(g: ^Game, rm, hm: linalg.Matrix4f32) {
    if g.headless || cloak.failed { return }
    if !cloak.ready {
        k := &g.assets[g.king].model
        names := [5]string{"UpperArm.L", "UpperArm.R", "Chest", "Hips", "Neck"}
        for n, i in names {
            cloak.joints[i] = ve.r3d_skeleton_find(&k.skeleton, n)
            if cloak.joints[i] < 0 { cloak.failed = true; return }
        }
        pins: [CLOAK_W][3]f32
        fwd := cloak_pins(g, rm, &pins)
        spacing := linalg.length(pins[CLOAK_W - 1] - pins[0]) / f32(CLOAK_W - 1)
        ve.r3d_cloth_init(&cloak.cloth, CLOAK_W, CLOAK_H, pins[0], pins[CLOAK_W - 1] - pins[0], {0, -1, 0} - fwd * 0.15, spacing * 1.05)
        cloak.cloth.damping = 0.97
        ve.r3d_cloth_mesh(&cloak.cloth, &cloak.mesh)
        mt := ve.r3d_default_material()
        mt.base_color = {0.60, 0.57, 0.50, 1}
        mt.roughness = 0.9; mt.double_sided = true; mt.sheen = 0.6; mt.wrap = 0.35; mt.vertex_color = true
        append(&cloak.model.materials, mt)
        ve.r3d_model_add_mesh(&cloak.model, "templar_mantle", &cloak.mesh, 0)
        // the red cross between the shoulder blades, painted per vertex
        // (linear; the base colour is the white wool)
        red := [4]f32{0.53 / 0.60, 0.007 / 0.57, 0.014 / 0.50, 1}
        for y in 0 ..< CLOAK_H {
            for x in 0 ..< CLOAK_W {
                vbar := (x == 4 || x == 5 || x == 6) && y >= 3 && y <= 12
                hbar := (y == 6 || y == 7) && x >= 2 && x <= 8
                append(&cloak.model.prims[0].colors, vbar || hbar ? red : [4]f32{1, 1, 1, 1})
            }
        }
        cloak.gl = ve.gl3d_model_upload(&cloak.model)
        cloak.ready = true
    }
    pins: [CLOAK_W][3]f32
    fwd := cloak_pins(g, rm, &pins)
    chest := joint_world(g, rm, cloak.joints[2])
    hips := joint_world(g, rm, cloak.joints[3])
    caps: [3]ve.R3D_Cloth_Capsule
    n := 0
    // torso (a touch behind the joints: the back of the ribcage) and the seat
    caps[n] = {a = chest - fwd * 0.02, b = hips - fwd * 0.03, radius = 0.17}; n += 1
    if g.mounted && !g.mmo.use_m && g.horse_back_node >= 0 { // not while climbing on / off
        hb := ve.r3d_mat4_transform_point(hm * g.horse_pose.global[g.horse_back_node], {0, 0, 0})
        hf := linalg.normalize(ve.r3d_mat4_transform_point(hm, {0, 0, 1}) - ve.r3d_mat4_transform_point(hm, {0, 0, 0}))
        // rump: from the saddle back toward the tail, just under the back line
        caps[n] = {a = hb - {0, 0.22, 0}, b = hb - hf * 0.75 - {0, 0.28, 0}, radius = 0.3}; n += 1
    }
    wind := [3]f32{g.pbr.wind_dir.x, 0, g.pbr.wind_dir.y} * 0.8
    // live play and the benches: one fixed step per drawn frame. Still
    // captures only draw now and then, so they let the cloak settle on the
    // current pose first (1.5 s). The benches are deterministic too, but they
    // draw every step: settling there cost 90 steps (~5 ms) per frame.
    steps := cloak_still_capture(g) ? 90 : 1
    for _ in 0 ..< steps {
        ve.r3d_cloth_set_pins(&cloak.cloth, pins[:], 0.75)
        ve.r3d_cloth_step(&cloak.cloth, 1.0 / 60, caps[:n], wind)
    }
    ve.r3d_cloth_mesh(&cloak.cloth, &cloak.mesh)
    p := &cloak.model.prims[0]
    for v, i in cloak.mesh.vertices {
        p.vertices[i].pos = v.pos
        p.vertices[i].normal = v.normal
    }
    ve.gl3d_model_update_vertices(&cloak.gl, 0)
}

// Still captures (--shots, --fixture-shots, --onfoot-shots, --leg-shots) are
// deterministic and draw single frames; the benches draw every frame.
cloak_still_capture :: proc(g: ^Game) -> bool {
    return g.deterministic && g.bench == 0 && g.bench_onfoot == 0
}

cloak_draw :: proc(r: ^ve.GL3D_Renderer, g: ^Game) {
    if !cloak.ready { return }
    ve.gl3d_pbr_draw_model(r, &g.pbr, &cloak.gl, nil, linalg.MATRIX4F32_IDENTITY)
}

cloak_draw_shadow :: proc(r: ^ve.GL3D_Renderer, g: ^Game) {
    if !cloak.ready { return }
    ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &cloak.gl, nil, linalg.MATRIX4F32_IDENTITY)
}

cloak_destroy :: proc() {
    if !cloak.ready { return }
    ve.gl3d_model_destroy(&cloak.gl)
    ve.r3d_model_destroy(&cloak.model)
    ve.r3d_mesh_data_destroy(&cloak.mesh)
    ve.r3d_cloth_destroy(&cloak.cloth)
    cloak = {}
}
