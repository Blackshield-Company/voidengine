package voidengine

// Editor spatial oracle: a deterministic AABB overlap / clearance check over an
// editor document. The proposal layer (editor_proposal.odin) runs it against a
// shadow copy of the document to say whether a staged change is safe before it
// is applied.
//
// Bounds model (deliberately simple; rotation is ignored):
//   world position = parent world position + parent world scale * local pos
//   world scale    = parent world scale * local scale
//   box            = the node's "bounds" vec3 property as half-extents around
//                    its position, else its "bounds_min" / "bounds_max" vec3
//                    properties as a node-local box, else half-extents 0.4 on
//                    every axis (the cube Studio's SceneView draws for a node);
//                    the world scale applies to all three.
//   not judged     = nodes with "aggregate" = true (mirror cell envelopes
//                    around many instanced props, not solid volumes) or
//                    "oracle_ignore" = true (terrain, lights, cameras, folders).

import "core:fmt"
import "core:math"
import "core:math/linalg"

ED_ORACLE_DEFAULT_HALF :: f32(0.4)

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

ed_node_aabb :: proc(e: ^Ed_Editor, id: Ed_Id) -> Ed_Aabb {
    pos, scale := ed_world_pos_scale(e, id)
    lo := [3]f32{-ED_ORACLE_DEFAULT_HALF, -ED_ORACLE_DEFAULT_HALF, -ED_ORACLE_DEFAULT_HALF}
    hi := -lo
    if n := ed_node(e, id); n != nil {
        if b, ok := ed_oracle_vec3_prop(n, "bounds"); ok {
            hi = {abs(b.x), abs(b.y), abs(b.z)}
            lo = -hi
        } else if bmin, ok_min := ed_oracle_vec3_prop(n, "bounds_min"); ok_min {
            if bmax, ok_max := ed_oracle_vec3_prop(n, "bounds_max"); ok_max {
                lo = linalg.min(bmin, bmax)
                hi = linalg.max(bmin, bmax)
            }
        }
    }
    a := pos + scale * lo
    b := pos + scale * hi
    return {min = linalg.min(a, b), max = linalg.max(a, b)}
}

// False for nodes the oracle never judges (see the bounds model above).
ed_oracle_solid :: proc(e: ^Ed_Editor, id: Ed_Id) -> bool {
    n := ed_node(e, id)
    if n == nil { return false }
    return !ed_oracle_bool_prop(n, "aggregate") && !ed_oracle_bool_prop(n, "oracle_ignore")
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

@(private="file")
ed_oracle_contains :: proc(list: []Ed_Id, id: Ed_Id) -> bool {
    for x in list { if x == id { return true } }
    return false
}

// Checks every node in `touched`, and every alive descendant of one (a moved
// parent moves its children too), against every other alive node: overlaps
// are reported, otherwise the smallest gap is tracked. Ancestor/descendant
// pairs and `query.ignore_ids` are skipped, and a pair of two checked nodes is
// checked once. When `before` (the document as it was) is given, a pair that
// involves a descendant that was not itself touched is skipped when the
// change leaves that pair's boxes exactly where they were relative to each
// other (children that moved together with their parent are not judged
// against each other). The report's overlaps and summary live in `allocator`.
ed_oracle_check :: proc(e: ^Ed_Editor, touched: []Ed_Id, query: Ed_Oracle_Query, allocator := context.temp_allocator, before: ^Ed_Editor = nil) -> Ed_Oracle_Report {
    r := Ed_Oracle_Report{min_clearance_m = -1}
    r.overlaps = make([dynamic]Ed_Oracle_Overlap, allocator)

    // checked = touched (deduplicated, alive) followed by their descendants
    checked := make([dynamic]Ed_Id, context.temp_allocator)
    for id in touched {
        if ed_node(e, id) == nil || ed_oracle_contains(checked[:], id) { continue }
        append(&checked, id)
    }
    direct := len(checked)
    for &n in e.nodes {
        if !n.alive || ed_oracle_contains(checked[:], n.id) { continue }
        for root in checked[:direct] {
            if ed_oracle_is_ancestor(e, root, n.id) { append(&checked, n.id); break }
        }
    }

    for id, ci in checked {
        if ed_oracle_ignored(id, query.ignore_ids) || !ed_oracle_solid(e, id) { continue }
        implied := ci >= direct
        box := ed_node_aabb(e, id)
        for &other in e.nodes {
            if !other.alive || other.id == id { continue }
            if ed_oracle_ignored(other.id, query.ignore_ids) || !ed_oracle_solid(e, other.id) { continue }
            if ed_oracle_is_ancestor(e, other.id, id) || ed_oracle_is_ancestor(e, id, other.id) { continue }
            // a pair of checked nodes: only check it from the earlier one
            if ed_oracle_contains(checked[:ci], other.id) { continue }
            d := ed_aabb_axis_overlap(box, ed_node_aabb(e, other.id))
            if implied && before != nil && ed_node(before, id) != nil && ed_node(before, other.id) != nil {
                d0 := ed_aabb_axis_overlap(ed_node_aabb(before, id), ed_node_aabb(before, other.id))
                if abs(d.x - d0.x) < 1e-4 && abs(d.y - d0.y) < 1e-4 && abs(d.z - d0.z) < 1e-4 { continue }
            }
            if d.x > 0 && d.y > 0 && d.z > 0 {
                append(&r.overlaps, Ed_Oracle_Overlap{a = id, b = other.id, penetration_m = min(d.x, d.y, d.z)})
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
