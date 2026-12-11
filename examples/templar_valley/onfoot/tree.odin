package onfoot

import "core:math"
import "core:math/linalg"
import "core:slice"
import ve "../../../src/core"

Tree_Trunk :: struct {
    center: [2]f32,
    y0, y1, r0, r1: f32,
}

radial_percentile :: proc(values: ^[dynamic]f32, q: f32) -> f32 {
    if len(values) == 0 { return 0 }
    slice.sort(values[:])
    return values[clamp(int(q * f32(len(values) - 1)), 0, len(values) - 1)]
}

tree_trunk_profile :: proc(model: ^ve.R3D_Model, pose: ^ve.R3D_Model_Pose) -> (profile: Tree_Trunk, ok: bool) {
    if len(model.prims) == 0 || model.prims[0].skin >= 0 || len(model.prims[0].vertices) == 0 { return }
    prim := &model.prims[0]
    local := linalg.MATRIX4F32_IDENTITY
    if prim.node >= 0 {
        if prim.node >= len(pose.global) { return }
        local = pose.global[prim.node]
    }
    lo := [3]f32{max(f32), max(f32), max(f32)}
    hi := [3]f32{min(f32), min(f32), min(f32)}
    for i in 0 ..< 8 {
        p := [3]f32{i & 1 != 0 ? prim.bounds_max.x : prim.bounds_min.x, i & 2 != 0 ? prim.bounds_max.y : prim.bounds_min.y, i & 4 != 0 ? prim.bounds_max.z : prim.bounds_min.z}
        q := ve.r3d_mat4_transform_point(local, p)
        lo = linalg.min(lo, q)
        hi = linalg.max(hi, q)
    }
    profile.y0, profile.y1 = lo.y, hi.y
    h := max(hi.y - lo.y, 0.001)
    base_lo, base_hi := lo.y + 0.10 * h, lo.y + 0.25 * h
    center: [3]f32
    count := 0
    for v in prim.vertices {
        p := ve.r3d_mat4_transform_point(local, v.pos)
        if p.y >= base_lo && p.y <= base_hi { center += p; count += 1 }
    }
    if count > 0 { center /= f32(count) } else { center = (lo + hi) * 0.5 }
    profile.center = {center.x, center.z}
    bottom, top: [dynamic]f32
    defer delete(bottom)
    defer delete(top)
    for v in prim.vertices {
        p := ve.r3d_mat4_transform_point(local, v.pos)
        d := linalg.length([2]f32{p.x - center.x, p.z - center.z})
        if p.y >= base_lo && p.y <= base_hi { append(&bottom, d) }
        if p.y >= lo.y + 0.30 * h && p.y <= lo.y + 0.45 * h { append(&top, d) }
    }
    profile.r0 = max(radial_percentile(&bottom, 0.75), 0.01)
    kept := 0
    for d in top {
        if d <= profile.r0 { top[kept] = d; kept += 1 }
    }
    resize(&top, kept)
    profile.r1 = radial_percentile(&top, 0.5)
    if profile.r1 <= 0.001 { profile.r1 = 0.65 * profile.r0 }
    profile.r1 = clamp(profile.r1, 0.01, profile.r0)
    return profile, true
}

add_trunk_cylinder :: proc(tris: ^[dynamic]ve.R3D_Tri, instance: linalg.Matrix4f32, profile: Tree_Trunk, mask: u32) {
    N :: 8
    bottom, top: [N][3]f32
    for j in 0 ..< N {
        a := math.TAU * f32(j) / N
        c, s := math.cos(a), math.sin(a)
        bottom[j] = ve.r3d_mat4_transform_point(instance, {profile.center.x + c * profile.r0, profile.y0, profile.center.y + s * profile.r0})
        top[j] = ve.r3d_mat4_transform_point(instance, {profile.center.x + c * profile.r1, profile.y1, profile.center.y + s * profile.r1})
    }
    bc := ve.r3d_mat4_transform_point(instance, {profile.center.x, profile.y0, profile.center.y})
    tc := ve.r3d_mat4_transform_point(instance, {profile.center.x, profile.y1, profile.center.y})
    for j in 0 ..< N {
        n := (j + 1) % N
        append(tris, ve.r3d_tri_make(bottom[j], top[j], top[n], mask), ve.r3d_tri_make(bottom[j], top[n], bottom[n], mask))
    }
    for j in 1 ..< N - 1 {
        append(tris, ve.r3d_tri_make(tc, top[j + 1], top[j], mask), ve.r3d_tri_make(bc, bottom[j], bottom[j + 1], mask))
    }
}

add_tree_trunk :: proc(tris: ^[dynamic]ve.R3D_Tri, model: ^ve.R3D_Model, pose: ^ve.R3D_Model_Pose, instance: linalg.Matrix4f32, mask: u32) -> (profile: Tree_Trunk, fitted: bool) {
    profile, fitted = tree_trunk_profile(model, pose)
    if fitted {
        add_trunk_cylinder(tris, instance, profile, mask)
        return
    }
    lo := [3]f32{-0.3, -0.5, -0.3}
    hi := [3]f32{0.3, 4, 0.3}
    c := [8][3]f32{{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z}, {lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z}}
    faces := [6][4]int{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 4, 7, 3}, {1, 2, 6, 5}, {3, 7, 6, 2}, {0, 1, 5, 4}}
    for f in faces {
        a := ve.r3d_mat4_transform_point(instance, c[f[0]])
        b := ve.r3d_mat4_transform_point(instance, c[f[1]])
        d := ve.r3d_mat4_transform_point(instance, c[f[2]])
        e := ve.r3d_mat4_transform_point(instance, c[f[3]])
        append(tris, ve.r3d_tri_make(a, b, d, mask), ve.r3d_tri_make(a, d, e, mask))
    }
    return
}
