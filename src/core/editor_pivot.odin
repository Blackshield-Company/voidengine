package voidengine

// Turning and scaling a selection around one point, as one undo step
// (ed_transform_about, protocol op `transform_about`): what a rotate or scale
// gizmo on several nodes sends. The nodes keep their place to each other.
//
// Turn, pivot and scale are in world space; the stored transforms are local, so
// the parent chain is taken out again. The scale is one factor for all axes: a
// turned node stretched along a world axis would be sheared, which position,
// rotation and scale cannot say. For the same reason a turn below an unevenly
// scaled parent is refused when it would shear the node.

import "core:math"
import "core:math/linalg"

@(private="file")
Mat3 :: matrix[3, 3]f64
@(private="file")
Vec3 :: [3]f64

// Turns the nodes `ids` by `rot_deg` (pitch, yaw, roll about the world axes,
// composed as in a node's own rot_deg) and scales them by `scale` (> 0), both
// around the world point `pivot`; without one, around the middle of the nodes'
// positions. One undo step, all or nothing (false with e.error). A node whose
// parent or grandparent is in `ids` too follows it and is not moved twice.
//
// A drag passes the same non-zero merge_key every time, and the WHOLE turn and
// scale since it began: they always count from the transforms before the step,
// so nothing adds up along the way (inside an open group, where nothing merges,
// from the current ones).
ed_transform_about :: proc(e: ^Ed_Editor, ids: []Ed_Id, rot_deg: [3]f32, scale: f32 = 1, pivot: Maybe([3]f32) = nil, label := "", merge_key: u64 = 0) -> bool {
    e.error = ""
    if !pivot_finite(rot_deg) || !pivot_finite(pivot.? or_else {}) { e.error = "the turn and the pivot must be finite numbers"; return false }
    if !(scale > 0) || math.is_inf(scale) { e.error = "the scale must be above 0"; return false }
    if !ed_selection_ok(e, ids) { return false }
    top := pivot_topmost(e, ids)

    // the transforms the turn starts from, and the world of each node's parent
    from := make([]Ed_Transform, len(top), context.temp_allocator)
    parents := make([]Pivot_Affine, len(top), context.temp_allocator)
    step := ed_continued_step(e, top, merge_key)
    middle: Vec3
    for id, i in top {
        n := ed_node(e, id)
        from[i] = step != nil ? step.cmds[i].prev_transform : n.transform
        parents[i] = pivot_world(e, n.parent)
        middle += (parents[i].m * linalg.array_cast(from[i].pos, f64) + parents[i].t) / f64(len(top))
    }
    if v, given := pivot.?; given { middle = linalg.array_cast(v, f64) }

    turned := rot_deg != {}
    r := pivot_rotation(rot_deg)
    s := f64(scale)
    to := make([]Ed_Transform, len(top), context.temp_allocator)
    for id, i in top {
        to[i] = from[i]
        if !turned && scale == 1 { continue } // back where the drag began, to the bit
        p := &parents[i]
        inv, regular := pivot_inverse(p.m)
        if !regular { e.error = "a parent is scaled to nothing"; return false }
        world := p.m * linalg.array_cast(from[i].pos, f64) + p.t
        pos := inv * (middle + s * (r * (world - middle)) - p.t)
        to[i].pos = linalg.array_cast(pos, f32)
        to[i].scale = linalg.array_cast(linalg.array_cast(from[i].scale, f64) * s, f32)
        if turned {
            q := inv * r * p.m // the same turn, seen from inside the parent
            if !pivot_is_rotation(q) { e.error = "the turn would shear a node: its parent is scaled unevenly"; return false }
            to[i].rot_deg = pivot_euler(q * pivot_rotation(from[i].rot_deg), from[i].rot_deg)
        }
        if !pivot_finite(to[i].pos) || !pivot_finite(to[i].rot_deg) || !pivot_finite(to[i].scale) { e.error = "the result is out of range"; return false }
    }
    return ed_set_transforms(e, top, to, len(label) > 0 ? label : turned ? (scale == 1 ? "Rotate" : "Transform") : "Scale", merge_key)
}

// The nodes of `ids` that have no parent, grandparent, ... in it, in their order.
@(private="file")
pivot_topmost :: proc(e: ^Ed_Editor, ids: []Ed_Id) -> []Ed_Id {
    chosen := make(map[Ed_Id]bool, context.temp_allocator)
    for id in ids { chosen[id] = true }
    out := make([dynamic]Ed_Id, 0, len(ids), context.temp_allocator)
    next: for id in ids {
        cur := ed_node(e, id).parent
        for guard := 0; cur != 0 && guard <= len(e.nodes); guard += 1 {
            if chosen[cur] { continue next }
            n := ed_node(e, cur)
            if n == nil { break }
            cur = n.parent
        }
        append(&out, id)
    }
    return out[:]
}

@(private="file")
pivot_finite :: proc(v: [3]f32) -> bool {
    for x in v { if math.is_nan(x) || math.is_inf(x) { return false } }
    return true
}

// Ed_Affine in double precision: a selection far from the origin turns about a
// near pivot without its nodes shaking against each other.
@(private="file")
Pivot_Affine :: struct { m: Mat3, t: Vec3 }

@(private="file")
pivot_world :: proc(e: ^Ed_Editor, id: Ed_Id) -> Pivot_Affine {
    w := Pivot_Affine{m = 1}
    cur := id
    for guard := 0; cur != 0 && guard <= len(e.nodes); guard += 1 {
        n := ed_node(e, cur)
        if n == nil { break }
        m := pivot_rotation(n.transform.rot_deg)
        for i in 0 ..< 3 { m[i] *= f64(n.transform.scale[i]) }
        w = {m = m * w.m, t = m * w.t + linalg.array_cast(n.transform.pos, f64)}
        cur = n.parent
    }
    return w
}

// Ry(yaw) * Rx(pitch) * Rz(roll), as ed_transform_affine.
@(private="file")
pivot_rotation :: proc(rot_deg: [3]f32) -> Mat3 {
    a := linalg.array_cast(rot_deg, f64) * math.RAD_PER_DEG
    cx, sx := math.cos(a.x), math.sin(a.x)
    cy, sy := math.cos(a.y), math.sin(a.y)
    cz, sz := math.cos(a.z), math.sin(a.z)
    return {
        cy * cz + sy * sx * sz, -cy * sz + sy * sx * cz, sy * cx,
        cx * sz,                cx * cz,                 -sx,
        -sy * cz + cy * sx * sz, sy * sz + cy * sx * cz, cy * cx,
    }
}

// The angles of a rotation. Every rotation has many; the ones nearest to `near`
// are taken, so a drag does not make the numbers jump.
@(private="file")
pivot_euler :: proc(r: Mat3, near: [3]f32) -> [3]f32 {
    old := linalg.array_cast(near, f64)
    cx := math.hypot(r[1, 0], r[1, 1])
    a := Vec3{math.atan2(-r[1, 2], cx), math.atan2(r[0, 2], r[2, 2]), math.atan2(r[1, 0], r[1, 1])} * math.DEG_PER_RAD
    if cx < 1e-7 { // straight up or down: yaw and roll turn about one axis, keep the roll
        both := math.atan2(-r[2, 0], r[0, 0]) * math.DEG_PER_RAD
        a.z = old.z
        a.y = r[1, 2] < 0 ? both + a.z : both - a.z
    }
    b := Vec3{180 - a.x, a.y + 180, a.z + 180} // the same rotation
    for i in 0 ..< 3 {
        a[i] += 360 * math.round((old[i] - a[i]) / 360)
        b[i] += 360 * math.round((old[i] - b[i]) / 360)
    }
    da, db := a - old, b - old
    best := linalg.dot(db, db) + 1e-6 < linalg.dot(da, da) ? b : a
    return linalg.array_cast(best, f32)
}

@(private="file")
pivot_inverse :: proc(m: Mat3) -> (inv: Mat3, ok: bool) {
    det := linalg.determinant(m)
    size := linalg.length(m[0]) * linalg.length(m[1]) * linalg.length(m[2])
    if !(abs(det) > 1e-9 * size) || size == 0 { return 1, false }
    return linalg.inverse(m), true
}

@(private="file")
pivot_is_rotation :: proc(q: Mat3) -> bool {
    d := linalg.transpose(q) * q
    for c in 0 ..< 3 { for r in 0 ..< 3 { if abs(d[r, c] - (r == c ? 1 : 0)) > 1e-4 { return false } } }
    return true
}
