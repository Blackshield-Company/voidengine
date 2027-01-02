package voidengine

// Editor spatial oracle: a deterministic AABB overlap / clearance check over an
// editor document. The proposal layer (editor_proposal.odin) runs it against a
// shadow copy of the document to say whether a staged change is safe before it
// is applied.
//
// Bounds model: each node's box is axis-aligned in node space and carried to
// the world by the node's world transform (position, rotation and scale of the
// whole parent chain; rotation is R = Ry(yaw) * Rx(pitch) * Rz(roll) with
// rot_deg = [pitch, yaw, roll], as Studio draws it). The check uses the
// world-axis box around that rotated box.
//   box            = the node's "bounds" vec3 property as half-extents around
//                    its position, else its "bounds_min" / "bounds_max" vec3
//                    properties as a node-local box, else half-extents 0.4 on
//                    every axis (the cube Studio's SceneView draws for a node);
//                    the world scale applies to all three. A blockout piece
//                    (editor_level.odin) is a unit cube: half-extents 0.5.
//   not judged     = nodes with "aggregate" = true (mirror cell envelopes
//                    around many instanced props, not solid volumes),
//                    "oracle_ignore" = true (terrain, folders), a "light"
//                    property (lights) or a "fov_y_deg" property (cameras),
//                    and sculpted terrain. A node with no box of its own is a
//                    marker: it is not judged against a blockout piece (a
//                    player start stands on a floor, folders lie anywhere).
//   touching       = boxes that share a face do not overlap (ED_ORACLE_TOUCH).

import "core:fmt"
import "core:math"
import "core:math/linalg"

ED_ORACLE_DEFAULT_HALF :: f32(0.4)
ED_ORACLE_TOUCH :: f32(1e-4) // metres: rounding between two boxes that share a face

Ed_Oracle_Query :: struct {
    min_clearance_m: f32,     // <= 0: no clearance requirement
    ignore_ids:      []Ed_Id, // never compared against
}

Ed_Oracle_Overlap :: struct {
    a:             Ed_Id,
    b:             Ed_Id,
    penetration_m: f32, // smallest per-axis overlap depth
}

Ed_Oracle_Report :: struct {
    ok:              bool,
    min_clearance_m: f32, // smallest surface-to-surface gap among non-overlapping pairs; -1 = no pair checked
    overlaps:        [dynamic]Ed_Oracle_Overlap,
    summary:         string,
}

Ed_Aabb :: struct {
    min, max: [3]f32,
}

// World position and scale of a node (rotation ignored).
ed_world_pos_scale :: proc(e: ^Ed_Editor, id: Ed_Id) -> (pos: [3]f32, scale: [3]f32) {
    n := ed_node(e, id)
    if n == nil { return {}, {1, 1, 1} }
    pos = n.transform.pos
    scale = n.transform.scale
    cur := n.parent
    for guard := 0; cur != 0 && guard <= len(e.nodes); guard += 1 {
        par := ed_node(e, cur)
        if par == nil { break }
        pos = par.transform.pos + par.transform.scale * pos
        scale = par.transform.scale * scale
        cur = par.parent
    }
    return
}

@(private="file")
ed_oracle_vec3_prop :: proc(n: ^Ed_Node, key: string) -> ([3]f32, bool) {
    v, has := n.props[key]
    if !has { return {}, false }
    b, is_vec := v.([3]f32)
    return b, is_vec
}

@(private="file")
ed_oracle_bool_prop :: proc(n: ^Ed_Node, key: string) -> bool {
    v, has := n.props[key]
    if !has { return false }
    b, _ := v.(bool)
    return b
}

// Node-to-world affine transform: world = m * local + t.
Ed_Affine :: struct {
    m: matrix[3, 3]f32,
    t: [3]f32,
}

// Local transform of `t` as an affine: T * Ry(yaw) * Rx(pitch) * Rz(roll) * S.
ed_transform_affine :: proc(t: Ed_Transform) -> Ed_Affine {
    rx := math.to_radians(t.rot_deg.x)
    ry := math.to_radians(t.rot_deg.y)
    rz := math.to_radians(t.rot_deg.z)
    cx, sx := math.cos(rx), math.sin(rx)
    cy, sy := math.cos(ry), math.sin(ry)
    cz, sz := math.cos(rz), math.sin(rz)
    r := matrix[3, 3]f32{
        cy * cz + sy * sx * sz, -cy * sz + sy * sx * cz, sy * cx,
        cx * sz,                cx * cz,                 -sx,
        -sy * cz + cy * sx * sz, sy * sz + cy * sx * cz, cy * cx,
    }
    sc := matrix[3, 3]f32{
        t.scale.x, 0, 0,
        0, t.scale.y, 0,
        0, 0, t.scale.z,
    }
    return {m = r * sc, t = t.pos}
}

// World transform of a node (the parent chain composed).
ed_node_world_affine :: proc(e: ^Ed_Editor, id: Ed_Id) -> Ed_Affine {
    n := ed_node(e, id)
    if n == nil { return {m = 1} }
    w := ed_transform_affine(n.transform)
    cur := n.parent
    for guard := 0; cur != 0 && guard <= len(e.nodes); guard += 1 {
        par := ed_node(e, cur)
        if par == nil { break }
        pa := ed_transform_affine(par.transform)
        w = {m = pa.m * w.m, t = pa.m * w.t + pa.t}
        cur = par.parent
    }
    return w
}

// Node-local box the oracle uses for a node (see the bounds model above).
ed_node_local_box :: proc(e: ^Ed_Editor, id: Ed_Id) -> (lo, hi: [3]f32) {
    lo = [3]f32{-ED_ORACLE_DEFAULT_HALF, -ED_ORACLE_DEFAULT_HALF, -ED_ORACLE_DEFAULT_HALF}
    hi = -lo
    if n := ed_node(e, id); n != nil {
        if ed_is_blockout(n) {
            return {-0.5, -0.5, -0.5}, {0.5, 0.5, 0.5}
        } else if b, ok := ed_oracle_vec3_prop(n, "bounds"); ok {
            hi = {abs(b.x), abs(b.y), abs(b.z)}
            lo = -hi
        } else if bmin, ok_min := ed_oracle_vec3_prop(n, "bounds_min"); ok_min {
            if bmax, ok_max := ed_oracle_vec3_prop(n, "bounds_max"); ok_max {
                lo = linalg.min(bmin, bmax)
                hi = linalg.max(bmin, bmax)
            }
        }
    }
    return
}

ed_node_aabb :: proc(e: ^Ed_Editor, id: Ed_Id) -> Ed_Aabb {
    w := ed_node_world_affine(e, id)
    lo, hi := ed_node_local_box(e, id)
    // world-axis box around the 8 transformed corners
    out := Ed_Aabb{min = {max(f32), max(f32), max(f32)}, max = {min(f32), min(f32), min(f32)}}
    for c in 0 ..< 8 {
        corner := [3]f32{c & 1 != 0 ? hi.x : lo.x, c & 2 != 0 ? hi.y : lo.y, c & 4 != 0 ? hi.z : lo.z}
        q := w.m * corner + w.t
        out.min = linalg.min(out.min, q)
        out.max = linalg.max(out.max, q)
    }
    return out
}

// False for nodes the oracle never judges (see the bounds model above).
ed_oracle_solid :: proc(e: ^Ed_Editor, id: Ed_Id) -> bool {
    n := ed_node(e, id)
    if n == nil { return false }
    if ed_oracle_bool_prop(n, "aggregate") || ed_oracle_bool_prop(n, "oracle_ignore") { return false }
    if "light" in n.props || "fov_y_deg" in n.props { return false }
    if ed_node_has_component(n, ED_TERRAIN) { return false }
    return true
}

// A node that names no box: drawn as a small cube, but not a volume.
@(private="file")
ed_oracle_marker :: proc(n: ^Ed_Node) -> bool {
    return !ed_is_blockout(n) && !("bounds" in n.props) && !("bounds_min" in n.props && "bounds_max" in n.props)
}

// Overlap depth on each axis (negative = gap on that axis).
@(private="file")
ed_aabb_axis_overlap :: proc(a, b: Ed_Aabb) -> [3]f32 {
    out: [3]f32
    for i in 0 ..< 3 { out[i] = min(a.max[i], b.max[i]) - max(a.min[i], b.min[i]) }
    return out
}

@(private="file")
ed_oracle_ignored :: proc(id: Ed_Id, ignore: []Ed_Id) -> bool {
    for x in ignore { if x == id { return true } }
    return false
}

// True when `anc` is a parent, grandparent, ... of `id`.
@(private="file")
ed_oracle_is_ancestor :: proc(e: ^Ed_Editor, anc, id: Ed_Id) -> bool {
    n := ed_node(e, id)
    if n == nil { return false }
    cur := n.parent
    for guard := 0; cur != 0 && guard <= len(e.nodes); guard += 1 {
        if cur == anc { return true }
        par := ed_node(e, cur)
        if par == nil { break }
        cur = par.parent
    }
    return false
}

// Checks every node in `touched`, and every alive descendant of one (a moved
// parent moves its children too), against every other alive node: overlaps
// are reported, otherwise the smallest gap is tracked. Ancestor/descendant
// pairs, nodes that are not solid and `query.ignore_ids` are skipped, and a
// pair of two checked nodes is checked once.
//
// When `before` (the document as it was) is given, the check judges what the
// change makes worse:
//   - a pair involving a descendant that was not itself touched is skipped
//     when the change leaves the two boxes exactly where they were relative
//     to each other (children that move together are not judged against
//     each other);
//   - an overlap that already existed is not reported unless it got deeper
//     (a rider already sitting on a horse is not a new collision).
// The report's overlaps and summary live in `allocator`. Cost: one box per
// node, then (checked nodes x alive nodes) box tests.
ed_oracle_check :: proc(e: ^Ed_Editor, touched: []Ed_Id, query: Ed_Oracle_Query, allocator := context.temp_allocator, before: ^Ed_Editor = nil) -> Ed_Oracle_Report {
    r := Ed_Oracle_Report{min_clearance_m = -1}
    r.overlaps = make([dynamic]Ed_Oracle_Overlap, allocator)
    count := len(e.nodes)

    // world boxes, solidity and what kind of volume it is, once per node
    // (index = id - 1): looking these up for every pair is slow in a big scene
    boxes := make([]Ed_Aabb, count, context.temp_allocator)
    solid := make([]bool, count, context.temp_allocator)
    blockout := make([]bool, count, context.temp_allocator)
    marker := make([]bool, count, context.temp_allocator)
    for &n, i in e.nodes {
        if !n.alive { continue }
        solid[i] = ed_oracle_solid(e, n.id) && !ed_oracle_ignored(n.id, query.ignore_ids)
        if !solid[i] { continue }
        boxes[i] = ed_node_aabb(e, n.id)
        blockout[i] = ed_is_blockout(&n)
        marker[i] = ed_oracle_marker(&n)
    }
    before_boxes: []Ed_Aabb
    before_alive: []bool
    if before != nil {
        before_boxes = make([]Ed_Aabb, len(before.nodes), context.temp_allocator)
        before_alive = make([]bool, len(before.nodes), context.temp_allocator)
        for &n, i in before.nodes {
            if !n.alive { continue }
            before_alive[i] = true
            before_boxes[i] = ed_node_aabb(before, n.id)
        }
    }

    // checked = touched (deduplicated, alive) followed by their descendants;
    // order[id - 1] = position in checked, -1 = not checked
    order := make([]int, count, context.temp_allocator)
    for &o in order { o = -1 }
    checked := make([dynamic]Ed_Id, context.temp_allocator)
    for id in touched {
        if ed_node(e, id) == nil || order[id - 1] >= 0 { continue }
        order[id - 1] = len(checked)
        append(&checked, id)
    }
    direct := len(checked)
    for &n in e.nodes {
        if !n.alive || order[n.id - 1] >= 0 { continue }
        cur := n.parent
        for guard := 0; cur != 0 && guard <= count; guard += 1 {
            o := order[cur - 1]
            if o >= 0 && o < direct {
                order[n.id - 1] = len(checked)
                append(&checked, n.id)
                break
            }
            par := ed_node(e, cur)
            if par == nil { break }
            cur = par.parent
        }
    }

    for id, ci in checked {
        if !solid[id - 1] { continue }
        implied := ci >= direct
        box := boxes[id - 1]
        had_before := before != nil && int(id) <= len(before_alive) && before_alive[id - 1]
        for &other in e.nodes {
            if !other.alive || other.id == id || !solid[other.id - 1] { continue }
            // a pair of checked nodes: only check it from the earlier one
            if o := order[other.id - 1]; o >= 0 && o < ci { continue }
            if (blockout[id - 1] && marker[other.id - 1]) || (blockout[other.id - 1] && marker[id - 1]) { continue }
            if ed_oracle_is_ancestor(e, other.id, id) || ed_oracle_is_ancestor(e, id, other.id) { continue }
            d := ed_aabb_axis_overlap(box, boxes[other.id - 1])
            both_before := had_before && int(other.id) <= len(before_alive) && before_alive[other.id - 1]
            d0: [3]f32
            if both_before { d0 = ed_aabb_axis_overlap(before_boxes[id - 1], before_boxes[other.id - 1]) }
            if implied && both_before && abs(d.x - d0.x) < 1e-4 && abs(d.y - d0.y) < 1e-4 && abs(d.z - d0.z) < 1e-4 { continue }
            if min(d.x, d.y, d.z) > ED_ORACLE_TOUCH {
                depth := min(d.x, d.y, d.z)
                if both_before && d0.x > 0 && d0.y > 0 && d0.z > 0 && depth <= min(d0.x, d0.y, d0.z) + 1e-4 { continue }
                append(&r.overlaps, Ed_Oracle_Overlap{a = id, b = other.id, penetration_m = depth})
                continue
            }
            gap := [3]f32{max(-d.x, 0), max(-d.y, 0), max(-d.z, 0)}
            dist := math.sqrt(gap.x * gap.x + gap.y * gap.y + gap.z * gap.z)
            if r.min_clearance_m < 0 || dist < r.min_clearance_m { r.min_clearance_m = dist }
        }
    }
    clearance_ok := query.min_clearance_m <= 0 || r.min_clearance_m < 0 || r.min_clearance_m >= query.min_clearance_m
    r.ok = len(r.overlaps) == 0 && clearance_ok
    switch {
    case len(r.overlaps) > 0:
        deepest: f32
        for o in r.overlaps { deepest = max(deepest, o.penetration_m) }
        noun := len(r.overlaps) == 1 ? "overlap" : "overlaps"
        r.summary = fmt.aprintf("%d %s detected (max %.2f m)", len(r.overlaps), noun, deepest, allocator = allocator)
    case !clearance_ok:
        r.summary = fmt.aprintf("Clearance %.2f m is below the required %.2f m", r.min_clearance_m, query.min_clearance_m, allocator = allocator)
    case r.min_clearance_m < 0:
        r.summary = fmt.aprintf("Preview ready (no neighbours)", allocator = allocator)
    case:
        r.summary = fmt.aprintf("Preview ready (clearance %.1f m)", r.min_clearance_m, allocator = allocator)
    }
    return r
}
