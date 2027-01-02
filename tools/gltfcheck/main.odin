package gltfcheck

// gltfcheck — proves a model that went through Blender and back
// (tools/blender/gltf_roundtrip.py) still loads, poses and looks like the
// original in the engine. Used by `make blender-check`:
//
//   gltfcheck ORIGINAL.glb ROUNDTRIP.glb [--material NAME=R,G,B]...
//
// Compared, by name (the round trip may reorder nodes, add an armature node
// or express bone rotations differently):
//   - materials: same names; base colour, metallic and roughness equal, except
//     those given with --material, which must have that base colour (an edit);
//   - triangles per material;
//   - clips: same names, durations within a frame (1/30 s);
//   - joints: world positions of every shared joint at 8 times of every clip;
//   - static (unskinned) parts in the rest pose;
//   - the posed mesh: world bounds per material at the same times (skinned
//     on the CPU like the renderer does), so a different rest or bind pose
//     that moves the mesh shows up.
//
//   GLTFCHECK king_red.glb materials=9 edited=1 tris=11110 clips=24 joints=62 worst_joint=0.0000 m worst_bounds=0.0000 m OK
//
// Exit 1 on a mismatch (each one printed).

import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import ve "../../src/core"

TOL_POS  :: 0.002 // m
TOL_COL  :: 0.002
SAMPLES  :: 8

Bounds :: struct { lo, hi: [3]f32, any: bool }

main :: proc() {
    args := os.args
    if len(args) < 3 {
        fmt.eprintln("usage: gltfcheck ORIGINAL.glb ROUNDTRIP.glb [--material NAME=R,G,B]...")
        os.exit(2)
    }
    edits := make(map[string][3]f32)
    for i := 3; i < len(args); i += 1 {
        if args[i] == "--material" && i + 1 < len(args) {
            kv := strings.split(args[i + 1], "=", context.temp_allocator)
            cs := strings.split(kv[len(kv) - 1], ",", context.temp_allocator)
            if len(kv) != 2 || len(cs) != 3 { fmt.eprintln("gltfcheck: --material NAME=R,G,B"); os.exit(2) }
            c: [3]f32
            for s, k in cs { v, _ := strconv.parse_f32(s); c[k] = v }
            edits[kv[0]] = c
            i += 1
        }
    }
    a, aok := ve.r3d_model_load(args[1])
    b, bok := ve.r3d_model_load(args[2])
    if !aok || !bok {
        fmt.eprintln("gltfcheck: cannot load", !aok ? args[1] : args[2])
        os.exit(1)
    }
    defer ve.r3d_model_destroy(&a)
    defer ve.r3d_model_destroy(&b)
    fails := 0
    fail :: proc(fails: ^int, format: string, v: ..any) {
        fmt.printf("GLTFCHECK mismatch: ")
        fmt.printfln(format, ..v)
        fails^ += 1
    }

    // materials
    for &ma in a.materials {
        mb := find_material(&b, ma.name)
        if mb == nil { fail(&fails, "material %s missing", ma.name); continue }
        want := ma.base_color.rgb
        if c, edited := edits[ma.name]; edited { want = c }
        if linalg.length(mb.base_color.rgb - want) > TOL_COL || abs(mb.metallic - ma.metallic) > TOL_COL || abs(mb.roughness - ma.roughness) > TOL_COL {
            fail(&fails, "material %s colour %v metal %.3f rough %.3f, want %v %.3f %.3f", ma.name, mb.base_color.rgb, mb.metallic, mb.roughness, want, ma.metallic, ma.roughness)
        }
    }
    for name in edits { if find_material(&a, name) == nil { fail(&fails, "edited material %s not in the original", name) } }
    if len(a.materials) != len(b.materials) { fail(&fails, "materials %d vs %d", len(a.materials), len(b.materials)) }
    // triangles per material
    tris := 0
    for &ma in a.materials {
        ta, tb := tris_of(&a, ma.name), tris_of(&b, ma.name)
        tris += ta
        if ta != tb { fail(&fails, "material %s triangles %d vs %d", ma.name, ta, tb) }
    }
    // clips
    for &ca in a.clips {
        cb := find_clip(&b, ca.name)
        if cb == nil { fail(&fails, "clip %s missing", ca.name); continue }
        if abs(ca.duration - cb.duration) > 1.0 / 30 + 1e-4 { fail(&fails, "clip %s duration %.3f vs %.3f", ca.name, ca.duration, cb.duration) }
    }
    if len(a.clips) != len(b.clips) { fail(&fails, "clips %d vs %d", len(a.clips), len(b.clips)) }

    // joints and posed bounds: the rest pose, then every clip
    shared := make([dynamic][2]int)
    defer delete(shared)
    for n, i in a.skeleton.names {
        if j := ve.r3d_skeleton_find(&b.skeleton, n); j >= 0 { append(&shared, [2]int{i, j}) }
    }
    joints := 0
    for p in shared { if is_joint(&a, p[0]) { joints += 1 } }
    worst_joint, worst_bounds: f32
    pa := Posed{}; pose_init(&pa, &a); defer pose_destroy(&pa)
    pb := Posed{}; pose_init(&pb, &b); defer pose_destroy(&pb)
    // rest: static parts only (a skinned file's node pose need not be its bind
    // pose, and Blender writes the bind pose as the rest; clips decide joints)
    compare :: proc(a, b: ^ve.R3D_Model, pa, pb: ^Posed, shared: [][2]int, worst_joint, worst_bounds: ^f32, rest := false) {
        for p in shared {
            if rest || !is_joint(a, p[0]) { continue }
            worst_joint^ = max(worst_joint^, linalg.length(pa.global[p[0]][3].xyz - pb.global[p[1]][3].xyz))
        }
        for &m in a.materials {
            ba, bb := posed_bounds(a, pa, m.name, rest), posed_bounds(b, pb, m.name, rest)
            if ba.any != bb.any { worst_bounds^ = max(worst_bounds^, 1e9); continue }
            if !ba.any { continue }
            worst_bounds^ = max(worst_bounds^, max(linalg.length(ba.lo - bb.lo), linalg.length(ba.hi - bb.hi)))
        }
    }
    pose_rest(&pa, &a); pose_rest(&pb, &b)
    compare(&a, &b, &pa, &pb, shared[:], &worst_joint, &worst_bounds, rest = true)
    if worst_joint > TOL_POS || worst_bounds > TOL_POS { fail(&fails, "rest pose: static bounds %.4f m", worst_bounds) }
    for &ca in a.clips {
        cb := find_clip(&b, ca.name)
        if cb == nil { continue }
        for k in 0 ..< SAMPLES {
            t := f32(k) / SAMPLES * min(ca.duration, cb.duration)
            pose_clip(&pa, &a, &ca, t); pose_clip(&pb, &b, cb, t)
            wj, wb := worst_joint, worst_bounds
            compare(&a, &b, &pa, &pb, shared[:], &worst_joint, &worst_bounds)
            if (worst_joint > TOL_POS && wj <= TOL_POS) || (worst_bounds > TOL_POS && wb <= TOL_POS) {
                fail(&fails, "clip %s at %.2f s: joint %.4f m bounds %.4f m", ca.name, t, worst_joint, worst_bounds)
            }
        }
    }
    if joints == 0 && len(a.skins) > 0 { fail(&fails, "no shared joints") }
    fmt.printfln("GLTFCHECK %s materials=%d edited=%d tris=%d clips=%d joints=%d worst_joint=%.4f m worst_bounds=%.4f m %s",
        filepath.base(args[2]), len(b.materials), len(edits), tris, len(b.clips), joints, worst_joint, worst_bounds, fails == 0 ? "OK" : "FAIL")
    if fails > 0 { os.exit(1) }
}

find_material :: proc(m: ^ve.R3D_Model, name: string) -> ^ve.R3D_Material {
    for &x in m.materials { if x.name == name { return &x } }
    return nil
}

find_clip :: proc(m: ^ve.R3D_Model, name: string) -> ^ve.R3D_Anim_Clip {
    for &x in m.clips { if x.name == name { return &x } }
    return nil
}

material_of :: proc(m: ^ve.R3D_Model, p: ^ve.R3D_Model_Prim) -> string {
    return p.material >= 0 && p.material < len(m.materials) ? m.materials[p.material].name : ""
}

tris_of :: proc(m: ^ve.R3D_Model, material: string) -> int {
    n := 0
    for &p in m.prims { if p.lod == 0 && material_of(m, &p) == material { n += len(p.indices) / 3 } }
    return n
}

// a node some skin uses as a joint
is_joint :: proc(m: ^ve.R3D_Model, node: int) -> bool {
    for &s in m.skins { for j in s.joints { if j == node { return true } } }
    return false
}

Posed :: struct {
    local:  []ve.R3D_Trs,
    global: []linalg.Matrix4f32,
    skin:   [][]linalg.Matrix4f32,
}

pose_init :: proc(p: ^Posed, m: ^ve.R3D_Model) {
    n := len(m.skeleton.names)
    p.local = make([]ve.R3D_Trs, n)
    p.global = make([]linalg.Matrix4f32, n)
    p.skin = make([][]linalg.Matrix4f32, len(m.skins))
    for &s, i in m.skins { p.skin[i] = make([]linalg.Matrix4f32, len(s.joints)) }
}

pose_destroy :: proc(p: ^Posed) {
    delete(p.local); delete(p.global)
    for s in p.skin { delete(s) }
    delete(p.skin)
}

pose_finish :: proc(p: ^Posed, m: ^ve.R3D_Model) {
    ve.r3d_pose_global(&m.skeleton, p.local, p.global)
    for &s, i in m.skins { ve.r3d_skin_matrices(&s, p.global, p.skin[i]) }
}

pose_rest :: proc(p: ^Posed, m: ^ve.R3D_Model) {
    copy(p.local, m.skeleton.rest[:])
    pose_finish(p, m)
}

pose_clip :: proc(p: ^Posed, m: ^ve.R3D_Model, c: ^ve.R3D_Anim_Clip, t: f32) {
    ve.r3d_anim_clip_sample(&m.skeleton, c, t, true, p.local)
    pose_finish(p, m)
}

// World bounds of a material's triangles in the current pose.
posed_bounds :: proc(m: ^ve.R3D_Model, p: ^Posed, material: string, static_only := false) -> Bounds {
    b := Bounds{lo = max(f32), hi = -max(f32)}
    for &pr in m.prims {
        if pr.lod != 0 || material_of(m, &pr) != material || (static_only && pr.skin >= 0) { continue }
        for v in pr.vertices {
            w: [3]f32
            if pr.skin >= 0 {
                w = ve.r3d_skin_point(p.skin[pr.skin], v.pos, v.joints, v.weights)
            } else {
                w = (p.global[pr.node] * [4]f32{v.pos.x, v.pos.y, v.pos.z, 1}).xyz
            }
            b.lo = linalg.min(b.lo, w)
            b.hi = linalg.max(b.hi, w)
            b.any = true
        }
    }
    return b
}
