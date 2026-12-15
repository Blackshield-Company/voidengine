package voidengine

// ============================================================================
// world_gi: probe GI and live reflection probes over a streamed world
// (World_Stream, world_stream.odin), on the existing probe grid
// (r3d_probegrid.odin) and live probes (gl3d_refprobe.odin).
//
// Probe GI: one R3D_Probe_Grid follows the camera (r3d_probegrid_follow in
// x / z, whole cells up and down with the ground). Its tracing mesh is built
// from the loaded cells that touch the grid: each cell's terrain at a coarser
// step (albedo from its splat: grass, rock, sand, snow) and a box per prop
// (the kind's radius and height). Whenever a cell under the grid streams in,
// streams out or changes (an edit bumps its version), the mesh is rebuilt and
// the probes over that cell are marked dirty: they relight within a few
// frames through the grid's budget (dirty first), the rest of the grid keeps
// its light. A change of the sun (time of day, weather) beyond a small
// threshold marks the whole grid dirty, so a new hour relights in a grid's
// worth of budget instead of waiting for the rotating slice. A rebase moves
// the grid and the mesh with the origin (no relight: the light did not move).
//
// Reflections (World_Refl): two live probe slots leapfrog the camera: when
// it is `move` metres from the newest capture, the other slot is re-centred
// round the camera and captured; the env blends the two boxes by their
// influence, so the reflection crossfades from the old place to the new one
// instead of popping. A rebase shifts both boxes.
//
//   gi: World_Gi
//   world_gi_init(&gi, &ws, &jobs)                    // registers its origin hook
//   each frame after world_stream_update and gl3d_env_update:
//   world_gi_update(&gi, &ws, cam.position, sun_dir, sun_color, amb_up, amb_down)
//   gl3d_env_set_probe_grid(&env, &gi.grid)
//   refl: World_Refl; world_refl_update(&refl, &live, cam.position)   // before the live capture
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:time"

WORLD_GI_MATERIALS :: 4 // ground: grass, rock, sand, snow; props follow

World_Gi_Stats :: struct {
    rebuilds:       int,    // tracing meshes built
    rebuild_us:     f64,    // the last one
    tris:           int,
    cells:          int,    // cells in the mesh
    cell_relights:  int,    // cells that streamed in / out / changed under the grid
    sun_relights:   int,
    traced:         int,    // probes traced by the last update
    update_us:      f64,    // the last update (tracing included)
    relight_frames: int,    // frames the last cell relight took until its probes were all retraced
    relight_us:     f64,    // ... and the tracing time spent on them
    pending_dirty:  int,
    trace_us_total:   f64, // all tracing since init (per cell: / cell_relights while travelling)
    rebuild_us_total: f64,
    updates:        int,
}

World_Gi :: struct {
    grid:     R3D_Probe_Grid,
    mesh:     R3D_Tri_Mesh,
    have_mesh: bool,
    albedo:   [dynamic][3]f32,
    env:      R3D_Bake_Env,
    jobs:     ^Job_System,
    seen:     map[Stream_Key]u64, // cells in the mesh and their versions
    size:     [3]f32,             // grid extent (m)
    step:     int,                // terrain sampling step in heightfield quads
    sun_eps:  f32,                // sun change that relights everything (radians / relative colour)
    dirty_mesh: bool,
    ref_dir:  [3]f32,             // the sun of the last full relight
    ref_color: [3]f32,
    ref_amb:  [3]f32,             // the sky ambient then (weather)
    have_ref: bool,
    relight_start: int,           // frame a cell relight began (0: none in progress)
    relight_acc:   f64,
    frame:    int,
    stats:    World_Gi_Stats,
}

world_gi_init :: proc(gi: ^World_Gi, ws: ^World_Stream, jobs: ^Job_System, spacing: f32 = 4, size: [3]f32 = {96, 24, 96}, rays := R3D_PROBE_RAYS) {
    gi^ = {}
    gi.jobs = jobs
    gi.size = size
    gi.step = max(ws.desc.cell_quads / 16, 1)
    gi.sun_eps = 0.035
    c := ws.focus
    ground := world_stream_height(ws, c.x, c.z)
    r3d_probegrid_init(&gi.grid, {c.x - size.x / 2, ground - 4, c.z - size.z / 2}, {c.x + size.x / 2, ground - 4 + size.y, c.z + size.z / 2}, spacing, rays)
    gi.grid.budget = 96
    gi.grid.rotate = true
    // ground materials, then one per prop kind
    append(&gi.albedo, [3]f32{0.2, 0.3, 0.1}, [3]f32{0.36, 0.34, 0.31}, [3]f32{0.62, 0.55, 0.4}, [3]f32{0.85, 0.86, 0.9})
    for _ in ws.desc.props { append(&gi.albedo, [3]f32{0.18, 0.24, 0.12}) }
    gi.env.albedo = gi.albedo[:]
    gi.dirty_mesh = true
    world_origin_add_hook(&ws.origin, world_gi_origin_hook, gi)
}

world_gi_destroy :: proc(gi: ^World_Gi) {
    r3d_probegrid_destroy(&gi.grid)
    if gi.have_mesh { r3d_tri_mesh_destroy(&gi.mesh) }
    delete(gi.albedo)
    delete(gi.seen)
    gi^ = {}
}

// The tint of a prop kind's occluder in the tracing mesh.
world_gi_set_prop_albedo :: proc(gi: ^World_Gi, kind: int, albedo: [3]f32) {
    i := WORLD_GI_MATERIALS + kind
    if i < len(gi.albedo) { gi.albedo[i] = albedo }
}

world_gi_origin_hook :: proc(shift: [3]f32, user: rawptr) {
    gi := (^World_Gi)(user)
    gi.grid.origin -= shift
    gi.grid.version += 1
    gi.dirty_mesh = true // the same triangles, in the new local space
}

@(private="file")
grid_rect :: proc(gi: ^World_Gi) -> (mn, mx: [3]f32) {
    g := &gi.grid
    mn = g.origin
    mx = g.origin + [3]f32{f32(g.res.x - 1), f32(g.res.y - 1), f32(g.res.z - 1)} * g.spacing
    return
}

// The cells under the grid (plus a margin for the probes' rays).
@(private="file")
cells_under :: proc(gi: ^World_Gi, ws: ^World_Stream, out: ^[dynamic]Stream_Key) {
    mn, mx := grid_rect(gi)
    m := r3d_probegrid_max_dist(&gi.grid) * 2
    a := local_to_world(&ws.origin, {mn.x - m, 0, mn.z - m})
    b := local_to_world(&ws.origin, {mx.x + m, 0, mx.z + m})
    k0 := world_stream_key_at(ws, a.x, a.z)
    k1 := world_stream_key_at(ws, b.x, b.z)
    for kz in k0.y ..= k1.y { for kx in k0.x ..= k1.x { append(out, Stream_Key{kx, kz}) } }
}

@(private="file")
build_mesh :: proc(gi: ^World_Gi, ws: ^World_Stream, keys: []Stream_Key) {
    t0 := time.tick_now()
    tris := make([dynamic]R3D_Tri)
    clear(&gi.seen)
    d := &ws.desc
    for k in keys {
        c := ws.cells[k] or_else nil
        if c == nil { continue }
        gi.seen[k] = c.version
        if len(c.hf.heights) > 0 {
            n := c.hf.size - 1
            st := gi.step
            for j := 0; j < n; j += st {
                for i := 0; i < n; i += st {
                    i1, j1 := min(i + st, n), min(j + st, n)
                    p :: proc(c: ^World_Cell, i, j: int) -> [3]f32 {
                        return {c.hf.origin[0] + f32(i) * c.hf.spacing, r3d_hf_at(&c.hf, i, j), c.hf.origin[1] + f32(j) * c.hf.spacing}
                    }
                    a, b, cc, dd := p(c, i, j), p(c, i1, j), p(c, i, j1), p(c, i1, j1)
                    // the dominant splat layer at the quad's centre
                    R :: WORLD_SPLAT_RES
                    si := min(max(int((f32(i + i1) * 0.5) / f32(n) * f32(R - 1) + 0.5), 0), R - 1)
                    sj := min(max(int((f32(j + j1) * 0.5) / f32(n) * f32(R - 1) + 0.5), 0), R - 1)
                    w := c.splat[(sj * int(R) + si) * 4:][:4]
                    mat := u32(0)
                    for l in 1 ..< 4 { if w[l] > w[mat] { mat = u32(l) } }
                    append(&tris, r3d_tri_make(a, cc, b, mat), r3d_tri_make(b, cc, dd, mat))
                }
            }
        }
        for &pr in c.props {
            if pr.hidden || int(pr.kind) >= len(d.props) { continue }
            kd := &d.props[pr.kind]
            r := max(kd.radius, 0.2) * pr.scale
            h := (kd.air_max > kd.air_min ? 2 * r : 3 * max(kd.radius, 0.2) * pr.scale)
            lp := world_prop_local(ws, c, &pr)
            world_gi_add_box(&tris, lp + {0, h * 0.5, 0}, {r, h * 0.5, r}, u32(WORLD_GI_MATERIALS + int(pr.kind)))
        }
    }
    if gi.have_mesh { r3d_tri_mesh_destroy(&gi.mesh) }
    gi.stats.tris = len(tris)
    gi.mesh = r3d_tri_mesh_build(tris)
    gi.have_mesh = true
    gi.stats.rebuilds += 1
    gi.stats.cells = len(gi.seen)
    gi.stats.rebuild_us = f64(time.duration_microseconds(time.tick_since(t0)))
    gi.stats.rebuild_us_total += gi.stats.rebuild_us
    gi.dirty_mesh = false
}

// Twelve triangles of an axis-aligned box (outward faces).
world_gi_add_box :: proc(tris: ^[dynamic]R3D_Tri, c, h: [3]f32, mat: u32) {
    v := [8][3]f32{}
    for i in 0 ..< 8 { v[i] = c + {i & 1 != 0 ? h.x : -h.x, i & 2 != 0 ? h.y : -h.y, i & 4 != 0 ? h.z : -h.z} }
    faces := [6][4]int{{0, 2, 6, 4}, {1, 5, 7, 3}, {0, 4, 5, 1}, {2, 3, 7, 6}, {0, 1, 3, 2}, {4, 6, 7, 5}}
    for f in faces {
        append(tris, r3d_tri_make(v[f[0]], v[f[1]], v[f[2]], mat), r3d_tri_make(v[f[0]], v[f[2]], v[f[3]], mat))
    }
}

// Marks the probes over an x / z rectangle (all heights) dirty, one probe
// step round it included.
@(private="file")
mark_rect :: proc(g: ^R3D_Probe_Grid, mn, mx: [2]f32) {
    i0 := max(int(math.floor((mn.x - g.origin.x) / g.spacing)), 0)
    i1 := min(int(math.ceil((mx.x - g.origin.x) / g.spacing)), g.res.x - 1)
    k0 := max(int(math.floor((mn.y - g.origin.z) / g.spacing)), 0)
    k1 := min(int(math.ceil((mx.y - g.origin.z) / g.spacing)), g.res.z - 1)
    for k in k0 ..= k1 { for j in 0 ..< g.res.y { for i in i0 ..= i1 { g.dirty[r3d_probegrid_index(g, i, j, k)] = true } } }
}

// One frame: follow the camera, rebuild the mesh when the cells under the
// grid changed (their probes marked dirty), relight everything on a sun
// change (direction, colour or sky ambient: time of day, weather), then the grid's incremental update. Returns the probes traced.
// sun_dir is the way the light travels (R3D_Bake_Env), not toward the sun.
world_gi_update :: proc(gi: ^World_Gi, ws: ^World_Stream, cam: [3]f32, sun_dir, sun_color, amb_up, amb_down: [3]f32) -> int {
    t0 := time.tick_now()
    gi.frame += 1
    g := &gi.grid
    // follow: x / z in whole cells; y when the ground under the camera left the grid's lower third
    if r3d_probegrid_follow(g, cam) {
        // the probes that came in at the leading edge trace first
        for id in 0 ..< len(g.dirty) { if g.state[id] & R3D_PROBE_TRACED == 0 { g.dirty[id] = true } }
    }
    ground := world_stream_height(ws, cam.x, cam.z)
    want_y := ground - 4
    if abs(want_y - g.origin.y) > g.spacing {
        dy := f32(math.round(f64((want_y - g.origin.y) / g.spacing))) * g.spacing
        g.origin.y += dy
        for &dd in g.dirty { dd = true }
        g.version += 1
    }
    // the cells under the grid: new, gone or changed ones relight their probes
    keys := make([dynamic]Stream_Key, context.temp_allocator)
    cells_under(gi, ws, &keys)
    changed := gi.dirty_mesh
    in_mesh := 0
    for k in keys {
        c := ws.cells[k] or_else nil
        ver, had := gi.seen[k]
        if c != nil { in_mesh += 1 }
        if (c != nil) == had && (c == nil || ver == c.version) { continue }
        changed = true
        // the cell's rectangle (and a probe step round it): its probes relight
        corner := world_stream_cell_corner(ws, k)
        lc := world_to_local(&ws.origin, {corner.x, 0, corner.y})
        mark_rect(g, {lc.x, lc.z}, {lc.x + ws.desc.cell_size, lc.z + ws.desc.cell_size})
        gi.stats.cell_relights += 1
        if gi.relight_start == 0 { gi.relight_start = gi.frame; gi.relight_acc = 0 }
    }
    if in_mesh != len(gi.seen) { changed = true }
    if changed { build_mesh(gi, ws, keys[:]) }
    // the sun (time of day, weather)
    // (against the sun of the last full relight, so a slow time of day
    // still relights once it has moved far enough)
    sd := linalg.normalize(sun_dir + {0, 1e-6, 0})
    if gi.have_ref {
        dc := linalg.length(sun_color - gi.ref_color) / max(linalg.length(gi.ref_color), 1e-3)
        da := linalg.length(amb_up - gi.ref_amb) / max(linalg.length(gi.ref_amb), 1e-3)
        if math.acos(clamp(linalg.dot(sd, gi.ref_dir), -1, 1)) > gi.sun_eps || dc > gi.sun_eps * 2 || da > gi.sun_eps * 2 {
            for &dd in g.dirty { dd = true }
            gi.stats.sun_relights += 1
            gi.ref_dir, gi.ref_color, gi.ref_amb = sd, sun_color, amb_up
        }
    } else {
        gi.ref_dir, gi.ref_color, gi.ref_amb, gi.have_ref = sd, sun_color, amb_up, true
    }
    gi.env.sun_dir, gi.env.sun_color, gi.env.amb_up, gi.env.amb_down = sd, sun_color, amb_up, amb_down
    tu := time.tick_now()
    traced := 0
    if gi.have_mesh { traced = r3d_probegrid_update(gi.jobs, g, &gi.mesh, &gi.env, cam) }
    trace_us := f64(time.duration_microseconds(time.tick_since(tu)))
    gi.stats.traced = traced
    gi.stats.trace_us_total += trace_us
    gi.stats.updates += 1
    pend := 0
    for dd in g.dirty { if dd { pend += 1 } }
    gi.stats.pending_dirty = pend
    if gi.relight_start > 0 {
        gi.relight_acc += trace_us
        if pend == 0 {
            gi.stats.relight_frames = gi.frame - gi.relight_start + 1
            gi.stats.relight_us = gi.relight_acc
            gi.relight_start = 0
        }
    }
    gi.stats.update_us = f64(time.duration_microseconds(time.tick_since(t0)))
    return traced
}

// Trace every probe now (a level start, a teleport): two bounces.
world_gi_bake :: proc(gi: ^World_Gi, ws: ^World_Stream, cam: [3]f32, sun_dir, sun_color, amb_up, amb_down: [3]f32) {
    world_gi_update(gi, ws, cam, sun_dir, sun_color, amb_up, amb_down)
    if gi.have_mesh { r3d_probegrid_bake(gi.jobs, &gi.grid, &gi.mesh, &gi.env, 2) }
    for &dd in gi.grid.dirty { dd = false }
    gi.relight_start = 0
}

// ---------------------------------------------------------------------------
// Reflections that follow the camera

World_Refl :: struct {
    newest:   int,     // slot of the newest capture (0 or 1)
    center:   [3]f32,  // its capture point (local)
    half:     [3]f32,  // box half extents (0: {60, 30, 60})
    move:     f32,     // re-centre past this distance (0: half.x * 0.5)
    lift:     f32,     // capture point above the camera (m)
    fade:     f32,
    started:  bool,
    moves:    int,
}

// Decides where the live probes sit this frame (pure, testable):
// returns the slot to re-centre and its new centre, if any.
world_refl_plan :: proc(rf: ^World_Refl, cam: [3]f32) -> (slot: int, center: [3]f32, move: bool) {
    half := rf.half != {} ? rf.half : [3]f32{60, 30, 60}
    dist := rf.move > 0 ? rf.move : half.x * 0.5
    c := cam + {0, rf.lift > 0 ? rf.lift : 2, 0}
    if !rf.started { return 0, c, true }
    if linalg.length((cam - rf.center).xz) < dist { return }
    return 1 - rf.newest, c, true
}

world_refl_update :: proc(rf: ^World_Refl, live: ^GL3D_Refprobe_Live, cam: [3]f32) {
    slot, c, move := world_refl_plan(rf, cam)
    if !move { return }
    half := rf.half != {} ? rf.half : [3]f32{60, 30, 60}
    gl3d_refprobe_live_add(live, slot, c, c - half, c + half, rf.fade > 0 ? rf.fade : half.x * 0.5)
    // the new box is captured next (the schedule cursor moves to it); the env
    // keeps the slot.s old cube and box until the new cube is complete
    live.sched.slot, live.sched.face = slot, 0
    if !rf.started {
        // both slots start at the same place: the blend is the one capture
        gl3d_refprobe_live_add(live, 1, c, c - half, c + half, rf.fade > 0 ? rf.fade : half.x * 0.5)
        rf.started = true
    }
    rf.newest, rf.center = slot, c
    rf.moves += 1
}

// Floating origin: both boxes move with the world.
world_refl_shift :: proc(rf: ^World_Refl, live: ^GL3D_Refprobe_Live, shift: [3]f32) {
    rf.center -= shift
    for i in 0 ..< 2 {
        p := &live.probes[i]
        if !p.on { continue }
        p.center -= shift
        p.box_min -= shift
        p.box_max -= shift
    }
}
