package voidengine

import "core:math"

// ============================================================================
// Floating origin for large worlds. Positions the simulation and renderer use
// stay f32 and near zero ("local"); the absolute position of the local origin
// is kept in f64 ("world" = origin + local). When the focus (player, camera)
// drifts past `threshold` from the local origin, the origin jumps by a
// snapped step and every system shifts its local positions by -shift:
// registered hooks are called with the shift (physics worlds, particle
// systems, camera histories, TAA reset), and the caller moves its own
// entities. Snapping (default 64 m) keeps grid-aligned data (terrain chunks,
// nav cells, texture tiling) aligned across rebases.
//
// At 100 km from zero an f32 position has ~8 mm resolution; local positions
// within 2 km keep ~0.2 mm.
// ============================================================================

Origin_Hook :: struct {
    fn:   proc(shift: [3]f32, user: rawptr),
    user: rawptr,
}

World_Origin :: struct {
    offset:    [3]f64, // world position of local (0, 0, 0)
    threshold: f32,    // rebase when the focus is farther than this (metres); 0 = 2048
    snap:      f32,    // shift step (metres); 0 = 64
    rebases:   int,
    hooks:     [dynamic]Origin_Hook,
}

world_origin_destroy :: proc(o: ^World_Origin) {
    delete(o.hooks)
    o.hooks = nil
}

world_origin_add_hook :: proc(o: ^World_Origin, fn: proc(shift: [3]f32, user: rawptr), user: rawptr = nil) {
    append(&o.hooks, Origin_Hook{fn, user})
}

world_to_local :: proc "contextless" (o: ^World_Origin, p: [3]f64) -> [3]f32 {
    return {f32(p.x - o.offset.x), f32(p.y - o.offset.y), f32(p.z - o.offset.z)}
}

local_to_world :: proc "contextless" (o: ^World_Origin, p: [3]f32) -> [3]f64 {
    return {o.offset.x + f64(p.x), o.offset.y + f64(p.y), o.offset.z + f64(p.z)}
}

// Checks the focus (local position); rebases if it is past the threshold.
// Returns the shift that was applied (subtract it from your local positions)
// and whether it happened. Hooks have already run when this returns.
world_origin_update :: proc(o: ^World_Origin, focus: [3]f32) -> (shift: [3]f32, rebased: bool) {
    th := o.threshold > 0 ? o.threshold : 2048
    sn := o.snap > 0 ? o.snap : 64
    if abs(focus.x) <= th && abs(focus.y) <= th && abs(focus.z) <= th { return }
    for i in 0 ..< 3 { shift[i] = f32(math.round(f64(focus[i]) / f64(sn)) * f64(sn)) }
    o.offset += {f64(shift.x), f64(shift.y), f64(shift.z)}
    o.rebases += 1
    for h in o.hooks { h.fn(shift, h.user) }
    return shift, true
}

// Convenience for the caller's own arrays.
world_origin_shift_points :: proc "contextless" (points: [][3]f32, shift: [3]f32) {
    for &p in points { p -= shift }
}
