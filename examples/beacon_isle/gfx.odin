package beacon_isle

// Render settings, probe GI and the live reflection probe (engine
// render_settings.odin; docs/AUTO-QUALITY.md, docs/PROBE-GI.md).
//
// The island is a bounded voxel world, so one static probe grid covers it.
// Its tracing mesh is the exposed faces of the loaded solid voxels (the
// voxel world's collision source), all with one ground albedo, cached per
// query box. Digging, building and streaming remesh chunks; at most every
// GFX_REMESH_S seconds the boxes round those chunks are queried again, the
// mesh's BVH is rebuilt and the probes there relight (no full rebake). The
// live reflection probe hangs over the middle of the island.

import "core:time"
import ve "voidengine:core"

GFX_REMESH_S :: f32(2)                 // the least time between GI mesh rebuilds
GFX_ALBEDO :: [3]f32{0.34, 0.40, 0.24} // the island's average ground colour (grass, dirt, stone, sand)
GFX_BOX :: i32(ve.VOX_N)               // voxels per side of one face query: a chunk (an edit requeries a few)

// The island's box in world metres: every column the world may hold, its full height.
island_box :: proc(vw: ^ve.Vox_World) -> (lo, hi: [3]f32) {
    ext := vw.desc.extent * ve.VOX_N
    top := vw.desc.height_chunks * ve.VOX_N
    lo = ve.vox_voxel_pos(vw, {-ext.x, 0, -ext.y})
    hi = ve.vox_voxel_pos(vw, {ext.x, top, ext.y})
    return
}

// The query boxes along x, y and z.
gfx_boxes :: proc(vw: ^ve.Vox_World) -> [3]i32 {
    ext := vw.desc.extent * ve.VOX_N
    top := vw.desc.height_chunks * ve.VOX_N
    return {(2 * ext.x + GFX_BOX - 1) / GFX_BOX, (top + GFX_BOX - 1) / GFX_BOX, (2 * ext.y + GFX_BOX - 1) / GFX_BOX}
}

// The exposed faces of the loaded voxels in one query box, into its cache.
gfx_query_box :: proc(g: ^Game, b: [3]i32) {
    vw := &g.play.sim.vw
    n := gfx_boxes(vw)
    if len(g.gfx_box_tris) != int(n.x * n.y * n.z) { return }
    out := &g.gfx_box_tris[b.x + n.x * (b.z + n.z * b.y)]
    clear(out)
    ext := vw.desc.extent * ve.VOX_N
    top := vw.desc.height_chunks * ve.VOX_N
    x, y, z := -ext.x + b.x * GFX_BOX, b.y * GFX_BOX, -ext.y + b.z * GFX_BOX
    // the box's inner corners: a query takes every voxel it touches
    lo := ve.vox_voxel_pos(vw, {x, y, z}) + 0.01
    hi := ve.vox_voxel_pos(vw, {min(x + GFX_BOX, ext.x), min(y + GFX_BOX, top), min(z + GFX_BOX, ext.y)}) - 0.01
    for src in vw.col.sources {
        if src.user == rawptr(vw) { src.query(src.user, lo, hi, 0, out) }
    }
    for &t in out { t.mask = 0 } // material 0: GFX_ALBEDO
}

// The GI mesh from the cached boxes (a BVH rebuild; no rebake).
gfx_build :: proc(g: ^Game) {
    g.gfx.tris = make([dynamic]ve.R3D_Tri)
    for bt in g.gfx_box_tris { append(&g.gfx.tris, ..bt[:]) }
    ve.scene_gfx_build(&g.gfx, rebake = false) // the changed chunks' probes relight through the update (gfx_edits marks them)
}

// Every box queried (a new round).
gfx_gather :: proc(g: ^Game) {
    vw := &g.play.sim.vw
    if vw.col == nil || !g.rs.gi { return }
    t0 := time.tick_now()
    n := gfx_boxes(vw)
    for &bt in g.gfx_box_tris { delete(bt) }
    delete(g.gfx_box_tris)
    g.gfx_box_tris = make([][dynamic]ve.R3D_Tri, n.x * n.y * n.z)
    for y in 0 ..< n.y { for z in 0 ..< n.z { for x in 0 ..< n.x { gfx_query_box(g, {x, y, z}) } } }
    gfx_build(g)
    g.gfx_gather_ms = time.duration_milliseconds(time.tick_since(t0))
}

// A new round's island (or the first frame).
gfx_round :: proc(g: ^Game, shooting: bool) {
    vw := &g.play.sim.vw
    ve.scene_gfx_destroy(&g.gfx)
    lo, hi := island_box(vw)
    mid := (lo + hi) * 0.5
    ve.scene_gfx_init(&g.gfx, g.rs, &g.env, lo, hi, shooting, 2, {mid.x, SEA + 8, mid.z})
    append(&g.gfx.albedo, GFX_ALBEDO)
    gfx_gather(g)
    clear(&g.gfx_dirty)
    g.gfx_round = g.play.rounds
    g.gfx_since = 0
}

// After the frame's remesh: the boxes round the changed chunks are queried
// again (throttled), the mesh rebuilt and their probes marked.
gfx_edits :: proc(g: ^Game, dt: f32) {
    vw := &g.play.sim.vw
    g.gfx_since += dt
    if !g.rs.gi { return }
    for k in vw.stats.remeshed_last { append(&g.gfx_dirty, k) }
    if len(g.gfx_dirty) == 0 || g.gfx_since < GFX_REMESH_S || len(g.gfx_box_tris) == 0 { return }
    t0 := time.tick_now()
    ext := vw.desc.extent * ve.VOX_N
    nb := gfx_boxes(vw)
    seen := make(map[[3]i32]bool, 16, context.temp_allocator)
    size := f32(ve.VOX_N) * vw.desc.voxel_size
    NEAR :: [7][3]i32{{0, 0, 0}, {-1, 0, 0}, {ve.VOX_N, 0, 0}, {0, -1, 0}, {0, ve.VOX_N, 0}, {0, 0, -1}, {0, 0, ve.VOX_N}}
    for k in g.gfx_dirty {
        v := k * ve.VOX_N
        // the chunk's box and the boxes of the faces against it
        for d in NEAR {
            w := v + d
            if w.x < -ext.x || w.z < -ext.y || w.y < 0 { continue }
            b := [3]i32{(w.x + ext.x) / GFX_BOX, w.y / GFX_BOX, (w.z + ext.y) / GFX_BOX}
            if b.x >= nb.x || b.y >= nb.y || b.z >= nb.z || b in seen { continue }
            seen[b] = true
            gfx_query_box(g, b)
        }
        ve.scene_gfx_mark_dirty(&g.gfx, ve.vox_voxel_pos(vw, v) + size * 0.5, size)
    }
    gfx_build(g)
    clear(&g.gfx_dirty)
    g.gfx_since = 0
    g.gfx_edit_ms = time.duration_milliseconds(time.tick_since(t0))
}

// The live reflection probe's face: the island and the actors from the probe (r.camera).
draw_probe :: proc(user: rawptr) {
    g := cast(^Game)user
    ve.scene_level_draw(&studio_level, g.r, &g.pbr, offset = g.play.sim.level.offset)
    s := &g.play.sim
    ve.gl3d_voxels_draw(g.r, &g.gv, &s.vw, &g.pbr, &g.r.camera, 1)
    draw_actors(g, false)
}
