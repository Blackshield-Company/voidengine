package voidengine

// Scene-view mirror (E-2b): helpers that let a running game publish its whole
// scene through the editor document on the live link (editor_link.odin), not
// just a few hand-picked nodes.
//
// - Live state (a moving camera, a walking character) changes every frame.
//   ed_mirror_set_transform / ed_mirror_set_prop update a node WITHOUT a
//   history entry or an event (the game is the source of truth for those);
//   they bump Ed_Proto.live_revision and remember the id so the next
//   `mirror_sync` request can return just what changed.
// - Instanced content (30k+ trees, rocks, clutter) is aggregated: one node per
//   (kind, grid cell) whose transform is a pivot at the members' centroid and
//   whose props say how many instances it holds and their bounds. Moving,
//   turning or scaling the aggregate node moves every member: the host maps
//   each member matrix through ed_mirror_delta(old, new). Undo works because
//   the host keeps the last applied transform per group (Ed_Mirror_Group.last).
// - Hosts answer extra ops (mirror_sync, screenshot, stats, ...) through
//   Ed_Proto.host_op; their names are listed in `hello` (Ed_Proto.host_ops).
//
// Aggregate node props (all read by the studio scene view for drawing):
//   aggregate (bool) true, instances (int), bounds_min / bounds_max (vec3,
//   relative to the node position), kind (string).

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:strings"

// Updates a node transform outside the history (live state). Returns false for a dead id.
ed_mirror_set_transform :: proc(p: ^Ed_Proto, id: Ed_Id, t: Ed_Transform) -> bool {
    if !ed_transform_finite(t) { return false }
    n := ed_node(&p.ed, id)
    if n == nil || !n.alive { return false }
    if n.transform == t { return true }
    n.transform = t
    ed_mirror_touch(p, id)
    return true
}

// Updates (or adds) a node property outside the history (live state).
ed_mirror_set_prop :: proc(p: ^Ed_Proto, id: Ed_Id, key: string, value: Ed_Value) -> bool {
    if len(key) == 0 || !ed_value_finite(value) { return false }
    n := ed_node(&p.ed, id)
    if n == nil || !n.alive { return false }
    if old, ok := n.props[key]; ok {
        if ed_value_equal(old, value) { return true }
        n.props[key] = ed_mirror_clone(value, p.ed.alloc)
    } else {
        n.props[strings.clone(key, p.ed.alloc)] = ed_mirror_clone(value, p.ed.alloc)
    }
    ed_mirror_touch(p, id)
    return true
}

@(private="file")
ed_mirror_clone :: proc(v: Ed_Value, a: mem.Allocator) -> Ed_Value {
    if s, ok := v.(string); ok { return strings.clone(s, a) }
    return v
}

@(private="file")
ed_mirror_touch :: proc(p: ^Ed_Proto, id: Ed_Id) {
    p.live_revision += 1
    for x in p.live_changed { if x == id { return } }
    append(&p.live_changed, id)
}

ed_value_equal :: proc(a, b: Ed_Value) -> bool {
    switch x in a {
    case bool: y, ok := b.(bool); return ok && x == y
    case i64: y, ok := b.(i64); return ok && x == y
    case f64: y, ok := b.(f64); return ok && x == y
    case string: y, ok := b.(string); return ok && x == y
    case [3]f32: y, ok := b.([3]f32); return ok && x == y
    }
    return b == nil
}

// Takes the ids changed by ed_mirror_* since the last call (temp allocator).
ed_mirror_take_changed :: proc(p: ^Ed_Proto) -> []Ed_Id {
    out := make([]Ed_Id, len(p.live_changed), context.temp_allocator)
    copy(out, p.live_changed[:])
    clear(&p.live_changed)
    return out
}

// The matrix that carries a member from aggregate transform `from` to `to`:
// translate the pivot, turn by the yaw difference, scale by the uniform
// (scale.x) ratio about the pivot. Pitch/roll of aggregates are ignored.
ed_mirror_delta :: proc(from, to: Ed_Transform) -> linalg.Matrix4f32 {
    dyaw := math.to_radians(to.rot_deg.y - from.rot_deg.y)
    s := from.scale.x != 0 ? to.scale.x / from.scale.x : 1
    c, sn := math.cos(dyaw), math.sin(dyaw)
    // T(to.pos) * Ry(dyaw) * S(s) * T(-from.pos)
    r := linalg.Matrix4f32{
        c * s, 0, sn * s, 0,
        0, s, 0, 0,
        -sn * s, 0, c * s, 0,
        0, 0, 0, 1,
    }
    fp := from.pos
    rp := [3]f32{r[0, 0] * fp.x + r[0, 2] * fp.z, s * fp.y, r[2, 0] * fp.x + r[2, 2] * fp.z}
    r[0, 3] = to.pos.x - rp.x
    r[1, 3] = to.pos.y - rp.y
    r[2, 3] = to.pos.z - rp.z
    return r
}

Ed_Mirror_Group :: struct {
    node:       Ed_Id,
    cell:       [2]i32,
    members:    [dynamic]i32,    // host indices
    last:       Ed_Transform,    // transform the host last applied (ed_mirror_delta source)
    bmin, bmax: [3]f32,          // member bounds (world, at bind time)
}

// Groups instances by grid cell under `parent` and creates one aggregate node
// per non-empty cell ("<label> <cx>,<cz>"). Call inside the binding group.
// centers/radii are per instance; cells are `cell` metres from `origin`.
ed_mirror_build_groups :: proc(ed: ^Ed_Editor, parent: Ed_Id, label, kind: string, centers: [][3]f32, radii: []f32,
                               cell: f32, origin: [2]f32, allocator := context.allocator) -> [dynamic]Ed_Mirror_Group {
    groups := make([dynamic]Ed_Mirror_Group, allocator)
    index := make(map[[2]i32]int, 64, context.temp_allocator)
    for c, i in centers {
        k := [2]i32{i32(math.floor((c.x - origin.x) / cell)), i32(math.floor((c.z - origin.y) / cell))}
        gi, ok := index[k]
        if !ok {
            gi = len(groups)
            index[k] = gi
            append(&groups, Ed_Mirror_Group{cell = k, members = make([dynamic]i32, allocator),
                bmin = {max(f32), max(f32), max(f32)}, bmax = {min(f32), min(f32), min(f32)}})
        }
        gr := &groups[gi]
        append(&gr.members, i32(i))
        r := i < len(radii) ? radii[i] : 0
        gr.bmin = linalg.min(gr.bmin, c - r)
        gr.bmax = linalg.max(gr.bmax, c + r)
    }
    for &gr in groups {
        sum: [3]f32
        for m in gr.members { sum += centers[m] }
        pivot := sum / f32(len(gr.members))
        gr.last = Ed_Transform{pos = pivot, scale = {1, 1, 1}}
        id, ok := ed_create_node(ed, parent, fmt.tprintf("%s %d,%d", label, gr.cell.x, gr.cell.y), gr.last)
        if !ok { continue }
        gr.node = id
        ed_set_prop(ed, id, "aggregate", true)
        ed_set_prop(ed, id, "kind", kind)
        ed_set_prop(ed, id, "instances", i64(len(gr.members)))
        ed_set_prop(ed, id, "bounds_min", gr.bmin - pivot)
        ed_set_prop(ed, id, "bounds_max", gr.bmax - pivot)
    }
    return groups
}

ed_mirror_groups_destroy :: proc(groups: ^[dynamic]Ed_Mirror_Group) {
    for &gr in groups { delete(gr.members) }
    delete(groups^)
    groups^ = nil
}
