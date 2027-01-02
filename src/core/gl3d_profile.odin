package voidengine

// GPU timing on the GL path for the profiler (profiler.odin): timestamp
// queries around named passes, read back four frames later without stalling.
// gl3d times "shadows", "scene", "post" and "ui" itself; games add their own:
//
//   ve.gl3d_prof_gpu_begin("water")
//   draw_water(r)
//   ve.gl3d_prof_gpu_end()
//
// Scopes nest (timestamps, not elapsed-time queries). Each frame's top-level
// scopes add up to the GPU frame time. One GL context per process, so the
// state is package-wide.

import gl "vendor:OpenGL"

GL3D_PROF_SLOTS :: 4  // frames in flight before a result is read
GL3D_PROF_MAX   :: 48 // scopes a frame

GL3D_Prof_Slot :: struct {
    queries: [GL3D_PROF_MAX * 2]u32,
    names:   [GL3D_PROF_MAX]string,
    depth:   [GL3D_PROF_MAX]u8,
    count:   int,
    pending: bool,
}

GL3D_Prof :: struct {
    slots:  [GL3D_PROF_SLOTS]GL3D_Prof_Slot,
    cur:    int,
    stack:  [16]int,
    depth:  int,
    shadow_open: bool, // the "shadows" scope spans the shadow passes of a frame
    failed: bool,      // no timer queries on this context
}

@(private)
gl3d_prof: GL3D_Prof

gl3d_prof_gpu_begin :: proc(name: string) {
    p := &gl3d_prof
    if p.failed || !prof_get().enabled { return }
    if p.depth >= len(p.stack) { p.depth += 1; return }
    s := &p.slots[p.cur]
    if s.pending { gl3d_prof_harvest(s) }
    if s.queries[0] == 0 {
        if gl.GenQueries == nil { p.failed = true; return }
        gl.GenQueries(i32(len(s.queries)), &s.queries[0])
    }
    if s.count >= GL3D_PROF_MAX { p.stack[p.depth] = -1; p.depth += 1; return }
    i := s.count
    s.count += 1
    s.names[i] = name
    s.depth[i] = u8(p.depth)
    gl.QueryCounter(s.queries[2 * i], gl.TIMESTAMP)
    p.stack[p.depth] = i
    p.depth += 1
}

gl3d_prof_gpu_end :: proc() {
    p := &gl3d_prof
    if p.failed || p.depth <= 0 { return }
    p.depth -= 1
    if p.depth >= len(p.stack) { return }
    i := p.stack[p.depth]
    if i < 0 { return }
    s := &p.slots[p.cur]
    gl.QueryCounter(s.queries[2 * i + 1], gl.TIMESTAMP)
}

// Ends a frame's GPU scopes: the slot waits GL3D_PROF_SLOTS frames for its
// results (called by gl3d_end_frame).
@(private)
gl3d_prof_frame_end :: proc() {
    p := &gl3d_prof
    if p.failed { return }
    for p.depth > 0 { gl3d_prof_gpu_end() }
    p.shadow_open = false
    s := &p.slots[p.cur]
    s.pending = s.count > 0
    p.cur = (p.cur + 1) % GL3D_PROF_SLOTS
    next := &p.slots[p.cur]
    if next.pending { gl3d_prof_harvest(next) }
}

@(private="file")
gl3d_prof_harvest :: proc(s: ^GL3D_Prof_Slot) {
    defer { s.count = 0; s.pending = false }
    if s.count == 0 { return }
    avail: u64
    gl.GetQueryObjectui64v(s.queries[2 * (s.count - 1) + 1], gl.QUERY_RESULT_AVAILABLE, &avail)
    if avail == 0 { return } // too slow a GPU for the ring: drop the frame rather than stall
    sums: [GL3D_PROF_MAX]f32
    total: f32
    for i in 0 ..< s.count {
        t0, t1: u64
        gl.GetQueryObjectui64v(s.queries[2 * i], gl.QUERY_RESULT, &t0)
        gl.GetQueryObjectui64v(s.queries[2 * i + 1], gl.QUERY_RESULT, &t1)
        ms := t1 > t0 ? f32(t1 - t0) / 1e6 : 0
        // same name twice in a frame (cascades, several passes): one sum
        first := i
        for j in 0 ..< i { if s.names[j] == s.names[i] { first = j; break } }
        sums[first] += ms
        if s.depth[i] == 0 { total += ms }
    }
    for i in 0 ..< s.count {
        seen := false
        for j in 0 ..< i { if s.names[j] == s.names[i] { seen = true; break } }
        if !seen { prof_gpu_report(s.names[i], sums[i]) }
    }
    prof_gpu_frame(total)
}

gl3d_prof_destroy :: proc() {
    for &s in gl3d_prof.slots {
        if s.queries[0] != 0 { gl.DeleteQueries(i32(len(s.queries)), &s.queries[0]) }
    }
    gl3d_prof = {}
}

// The "shadows" scope: opened by the first shadow pass of a frame, closed
// when the shadow passes end.
@(private)
gl3d_prof_shadows_begin :: proc() {
    if gl3d_prof.shadow_open { return }
    gl3d_prof.shadow_open = true
    gl3d_prof_gpu_begin("shadows")
}

@(private)
gl3d_prof_shadows_end :: proc() {
    if !gl3d_prof.shadow_open { return }
    gl3d_prof_gpu_end()
}
