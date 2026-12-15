package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(private="file")
gi_props := [?]engine.World_Prop_Desc{
    {name = "tree", per_cell = 8, max_slope = 35, scale_min = 0.8, scale_max = 1.3, spacing = 4, radius = 0.5},
}

@(private="file")
gi_desc :: proc() -> engine.World_Desc {
    d := engine.world_desc_default()
    d.name = "gi"
    d.seed = 9
    d.cell_size = 64
    d.cell_quads = 16
    d.chunk_quads = 8
    d.load_radius = 130
    d.unload_radius = 170
    d.budget_mb = 64
    d.workers = 2
    d.origin_threshold = 256
    d.origin_snap = 64
    d.props = gi_props[:]
    return d
}

@(private="file")
SUN_HIGH :: [3]f32{-0.3, -0.9, -0.2} // the way the light travels

@(private="file")
gi_step :: proc(gi: ^engine.World_Gi, ws: ^engine.World_Stream, cam: [3]f32, sun: [3]f32, sun_color: [3]f32 = {3, 2.9, 2.7}) -> int {
    return engine.world_gi_update(gi, ws, cam, sun, sun_color, {0.25, 0.3, 0.4}, {0.08, 0.07, 0.06})
}

// The grid over streamed cells: a bake lights it, an edit in a cell under
// it relights that cell's probes within a few frames, the sun relights the
// whole grid (also a slow one, once it moved far enough), a rebase keeps it
// round the camera with the same light.
@(test)
test_world_gi_streamed :: proc(t: ^testing.T) {
    d := gi_desc()
    ws: engine.World_Stream
    testing.expect(t, engine.world_stream_init(&ws, d))
    defer engine.world_stream_destroy(&ws)
    js: engine.Job_System
    engine.jobs_init(&js, 2)
    defer engine.jobs_destroy(&js)
    cam := [3]f32{32, 0, 32}
    testing.expect(t, engine.world_stream_prime(&ws, cam))
    cam.y = engine.world_stream_height(&ws, cam.x, cam.z) + 2
    gi := new(engine.World_Gi) // the origin hook keeps its address
    defer free(gi)
    engine.world_gi_init(gi, &ws, &js, 4, {40, 16, 40}, 32)
    defer engine.world_gi_destroy(gi)
    engine.world_gi_bake(gi, &ws, cam, SUN_HIGH, {3, 2.9, 2.7}, {0.25, 0.3, 0.4}, {0.08, 0.07, 0.06})
    testing.expectf(t, gi.stats.cells >= 4 && gi.stats.tris > 1000, "cells %d tris %d", gi.stats.cells, gi.stats.tris)
    ground := [3]f32{cam.x, engine.world_stream_height(&ws, cam.x, cam.z) + 3, cam.z}
    // facing down: the sunlit ground bounces up, above the ambient alone
    lit, ok := engine.r3d_probegrid_eval(&gi.grid, ground, {0, -1, 0})
    testing.expectf(t, ok && lit.y > 0.2, "lit %v ok %v", lit, ok)
    // no change: nothing dirty, the mesh is kept
    rebuilds := gi.stats.rebuilds
    relights := gi.stats.cell_relights
    for _ in 0 ..< 5 { gi_step(gi, &ws, cam, SUN_HIGH) }
    testing.expectf(t, gi.stats.rebuilds == rebuilds && gi.stats.cell_relights == relights && gi.stats.pending_dirty == 0, "%v", gi.stats)

    // an edit in the cell under the camera: that cell relights, within a few frames
    engine.world_stream_edit_height(&ws, cam.x + 6, cam.z, 6, 5)
    engine.world_stream_update(&ws, cam)
    gi_step(gi, &ws, cam, SUN_HIGH)
    testing.expect(t, gi.stats.cell_relights == relights + 1 && gi.stats.rebuilds == rebuilds + 1)
    testing.expect(t, gi.stats.pending_dirty > 0 && gi.stats.pending_dirty < engine.r3d_probegrid_count(&gi.grid))
    for _ in 0 ..< 30 {
        if gi.stats.pending_dirty == 0 { break }
        gi_step(gi, &ws, cam, SUN_HIGH)
    }
    testing.expectf(t, gi.stats.pending_dirty == 0 && gi.stats.relight_frames > 0 && gi.stats.relight_frames <= 30, "relight frames %d", gi.stats.relight_frames)

    // the sun goes low: everything relights, the ground gets darker
    low := linalg.normalize([3]f32{-0.9, -0.15, -0.2})
    gi_step(gi, &ws, cam, low)
    testing.expect(t, gi.stats.sun_relights == 1)
    testing.expect(t, gi.stats.pending_dirty > engine.r3d_probegrid_count(&gi.grid) / 2)
    for _ in 0 ..< 80 {
        if gi.stats.pending_dirty == 0 { break }
        gi_step(gi, &ws, cam, low)
    }
    testing.expect(t, gi.stats.pending_dirty == 0)
    for _ in 0 ..< 40 { gi_step(gi, &ws, cam, low) } // hysteresis settles
    dusk, _ := engine.r3d_probegrid_eval(&gi.grid, ground, {0, -1, 0})
    testing.expectf(t, dusk.y < lit.y * 0.8, "dusk %v noon %v", dusk, lit)
    // a slow sun (0.01 rad a frame): relights each time it moved past the threshold, not every frame
    rel := gi.stats.sun_relights
    a := math.atan2(-low.y, -low.x)
    for i in 1 ..= 10 {
        s := a + f32(i) * 0.01
        gi_step(gi, &ws, cam, -{math.cos(s) * 0.98, math.sin(s) * 0.98, 0.2})
    }
    testing.expectf(t, gi.stats.sun_relights - rel >= 2 && gi.stats.sun_relights - rel <= 3, "slow sun relights %d", gi.stats.sun_relights - rel)

    // weather: an overcast sky (the sun dimmed, the ambient greyer) relights too
    rel = gi.stats.sun_relights
    last := -[3]f32{math.cos(a + 0.1) * 0.98, math.sin(a + 0.1) * 0.98, 0.2}
    engine.world_gi_update(gi, &ws, cam, last, {3, 2.9, 2.7}, {0.4, 0.42, 0.45}, {0.08, 0.07, 0.06})
    testing.expect(t, gi.stats.sun_relights == rel + 1)

    // travel 1 km east across rebases: the grid stays round the camera
    sun := linalg.normalize(SUN_HIGH)
    for _ in 0 ..< 250 {
        cam.x += 4
        engine.world_stream_update(&ws, cam)
        cam -= ws.shift
        cam.y = engine.world_stream_height(&ws, cam.x, cam.z) + 2
        gi_step(gi, &ws, cam, sun)
    }
    testing.expect(t, ws.stats.rebases >= 2)
    mn := gi.grid.origin
    mx := mn + [3]f32{f32(gi.grid.res.x - 1), f32(gi.grid.res.y - 1), f32(gi.grid.res.z - 1)} * gi.grid.spacing
    testing.expectf(t, cam.x > mn.x && cam.x < mx.x && cam.z > mn.z && cam.z < mx.z && cam.y > mn.y && cam.y < mx.y, "cam %v grid %v..%v", cam, mn, mx)
    testing.expect(t, gi.stats.cell_relights > relights + 4)
    for _ in 0 ..< 80 {
        if gi.stats.pending_dirty == 0 { break }
        gi_step(gi, &ws, cam, sun)
    }
    here := [3]f32{cam.x, engine.world_stream_height(&ws, cam.x, cam.z) + 3, cam.z}
    e, eok := engine.r3d_probegrid_eval(&gi.grid, here, {0, -1, 0})
    testing.expectf(t, eok && e.y > lit.y * 0.5, "after travel %v", e)
}

// The two live reflection slots leapfrog the camera.
@(test)
test_world_refl_plan :: proc(t: ^testing.T) {
    rf := engine.World_Refl{half = {40, 20, 40}, move = 20}
    slot, c, move := engine.world_refl_plan(&rf, {0, 0, 0})
    testing.expect(t, move && slot == 0 && c == {0, 2, 0})
    live: engine.GL3D_Refprobe_Live
    engine.world_refl_update(&rf, &live, {0, 0, 0})
    testing.expect(t, live.probes[0].on && live.probes[1].on && rf.newest == 0)
    _, _, move = engine.world_refl_plan(&rf, {10, 5, 0})
    testing.expect(t, !move)
    engine.world_refl_update(&rf, &live, {25, 0, 0})
    testing.expect(t, rf.newest == 1 && live.probes[1].center == {25, 2, 0} && live.probes[0].center == {0, 2, 0})
    engine.world_refl_update(&rf, &live, {50, 0, 0})
    testing.expect(t, rf.newest == 0 && live.probes[0].center == {50, 2, 0} && rf.moves == 3)
    engine.world_refl_shift(&rf, &live, {64, 0, 0})
    testing.expect(t, rf.center == {-14, 2, 0} && live.probes[1].box_min.x == 25 - 64 - 40)
}
