package voidengine

// Editor spatial oracle: a deterministic AABB overlap / clearance check over an
// editor document. The proposal layer (editor_proposal.odin) runs it against a
// shadow copy of the document to say whether a staged change is safe before it
// is applied.
//
// Bounds model (deliberately simple; rotation is ignored):
//   world position = parent world position + parent world scale * local pos
//   world scale    = parent world scale * local scale
//   half-extents   = abs(world scale) * B, where B is the node's "bounds" vec3
//                    property if it has one, else 0.4 on every axis (the unit
//                    cube Studio's SceneView draws for a node).

import "core:fmt"
import "core:math"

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

ed_node_aabb :: proc(e: ^Ed_Editor, id: Ed_Id) -> Ed_Aabb {
    pos, scale := ed_world_pos_scale(e, id)
    half := [3]f32{ED_ORACLE_DEFAULT_HALF, ED_ORACLE_DEFAULT_HALF, ED_ORACLE_DEFAULT_HALF}
    if n := ed_node(e, id); n != nil {
        if v, has := n.props["bounds"]; has {
            if b, is_vec := v.([3]f32); is_vec { half = {abs(b.x), abs(b.y), abs(b.z)} }
        }
    }
    h := [3]f32{abs(scale.x), abs(scale.y), abs(scale.z)} * half
    return {min = pos - h, max = pos + h}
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

// Checks every node in `touched` against every other alive node: overlaps are
// reported, otherwise the smallest gap is tracked. Direct parent/child pairs
// and `query.ignore_ids` are skipped. A pair of two touched nodes is checked
// once. The report's overlaps and summary live in `allocator`.
ed_oracle_check :: proc(e: ^Ed_Editor, touched: []Ed_Id, query: Ed_Oracle_Query, allocator := context.temp_allocator) -> Ed_Oracle_Report {
    r := Ed_Oracle_Report{min_clearance_m = -1}
    r.overlaps = make([dynamic]Ed_Oracle_Overlap, allocator)
    for id, ti in touched {
        n := ed_node(e, id)
        if n == nil || ed_oracle_ignored(id, query.ignore_ids) { continue }
        // skip a duplicate entry in touched
        dup := false
        for prev in touched[:ti] { if prev == id { dup = true; break } }
        if dup { continue }
        box := ed_node_aabb(e, id)
        for &other in e.nodes {
            if !other.alive || other.id == id { continue }
            if other.parent == id || n.parent == other.id { continue }
            if ed_oracle_ignored(other.id, query.ignore_ids) { continue }
            // a pair of touched nodes: only check it from the earlier one
            seen := false
            for prev in touched[:ti] { if prev == other.id { seen = true; break } }
            if seen { continue }
            d := ed_aabb_axis_overlap(box, ed_node_aabb(e, other.id))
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
        r.summary = fmt.aprintf("Clearance %.1f m is below the required %.1f m", r.min_clearance_m, query.min_clearance_m, allocator = allocator)
    case r.min_clearance_m < 0:
        r.summary = fmt.aprintf("Preview ready (no neighbours)", allocator = allocator)
    case:
        r.summary = fmt.aprintf("Preview ready (clearance %.1f m)", r.min_clearance_m, allocator = allocator)
    }
    return r
}
