package voidengine

// ============================================================================
// Snapshot interpolation (genre Phase 7, docs/ONLINE.md): how a client draws
// the entities it does not predict (other players, minions, projectiles).
//
//   Net_Snap_Buffer  the last NET_SNAP_RING snapshots by server tick, kept in
//                    order (unreliable packets arrive late, twice or out of
//                    order: late and duplicate ones are dropped).
//   Net_Snap_Clock   maps local time to server time from snapshot arrivals
//                    and picks the interpolation delay: about two snapshot
//                    intervals plus twice the measured lateness (jitter),
//                    slewed so it never jumps; the render time it returns
//                    never runs backwards.
//   net_snap_sample  an entity at a render time: between the two snapshots
//                    that bracket it (yaw on the short arc); past the newest
//                    snapshot it extrapolates from the last velocity up to
//                    `extrap_cap` seconds and then holds.
//
// Entities go on the wire quantised: 16 bits per axis inside the game's
// bounds, 16 bits of yaw, a uvar of game bits (animation, health, team).
// Hitscan lag compensation on the server stays with R3D_Lag_Track
// (camera_rigs.odin): record each target per tick, rewind to the time the
// shooter saw (render time from the input packet).
// ============================================================================

import "core:math"
import "core:slice"

NET_SNAP_RING :: 32

Net_Snap_Entity :: struct {
    id:   u32,
    pos:  [3]f32,
    yaw:  f32,
    bits: u32, // game data: animation state, health bucket, team ...
}

Net_Snap :: struct {
    tick: u32,
    time: f64, // server seconds
    ents: [dynamic]Net_Snap_Entity, // by id
}

Net_Snap_Buffer :: struct {
    snaps:    [NET_SNAP_RING]Net_Snap, // oldest first, `count` of them
    count:    int,
    received: int,
    late:     int, // older than everything held, or a duplicate
}

Net_Interp_Mode :: enum u8 { None, Interp, Extrap, Hold }

net_snap_buffer_destroy :: proc(b: ^Net_Snap_Buffer) {
    for &s in b.snaps { delete(s.ents) }
    b^ = {}
}

net_snap_newest :: proc "contextless" (b: ^Net_Snap_Buffer) -> ^Net_Snap {
    return b.count > 0 ? &b.snaps[b.count - 1] : nil
}

// Adds a snapshot (entities copied and sorted). false: late or duplicate.
net_snap_push :: proc(b: ^Net_Snap_Buffer, tick: u32, time: f64, ents: []Net_Snap_Entity) -> bool {
    b.received += 1
    at := b.count
    for i in 0 ..< b.count {
        if b.snaps[i].tick == tick { b.late += 1; return false }
        if b.snaps[i].tick > tick { at = i; break }
    }
    if b.count == NET_SNAP_RING {
        if at == 0 { b.late += 1; return false }
        // drop the oldest
        old := b.snaps[0].ents
        copy(b.snaps[:NET_SNAP_RING - 1], b.snaps[1:])
        b.snaps[NET_SNAP_RING - 1] = {ents = old}
        b.count -= 1
        at -= 1
    }
    spare := b.snaps[b.count].ents // reuse the free slot's array
    for i := b.count; i > at; i -= 1 { b.snaps[i] = b.snaps[i - 1] }
    clear(&spare)
    append(&spare, ..ents)
    slice.sort_by(spare[:], proc(a, c: Net_Snap_Entity) -> bool { return a.id < c.id })
    b.snaps[at] = {tick = tick, time = time, ents = spare}
    b.count += 1
    return true
}

@(private="file")
find_ent :: proc "contextless" (s: ^Net_Snap, id: u32) -> (Net_Snap_Entity, bool) {
    lo, hi := 0, len(s.ents)
    for lo < hi {
        m := (lo + hi) / 2
        if s.ents[m].id < id { lo = m + 1 } else { hi = m }
    }
    if lo < len(s.ents) && s.ents[lo].id == id { return s.ents[lo], true }
    return {}, false
}

net_angle_lerp :: proc "contextless" (a, b, t: f32) -> f32 {
    d := math.mod(b - a + math.PI, 2 * math.PI)
    if d < 0 { d += 2 * math.PI }
    return a + (d - math.PI) * t
}

// Entity `id` at server time `t` (see the header).
net_snap_sample :: proc(b: ^Net_Snap_Buffer, t: f64, id: u32, extrap_cap: f64 = 0.1) -> (e: Net_Snap_Entity, mode: Net_Interp_Mode) {
    if b.count == 0 { return {}, .None }
    // newest snapshot at or before t, and the first after it, that hold id
    prev, next := -1, -1
    for i in 0 ..< b.count {
        if _, ok := find_ent(&b.snaps[i], id); !ok { continue }
        if b.snaps[i].time <= t { prev = i } else if next < 0 { next = i; break }
    }
    switch {
    case prev >= 0 && next >= 0:
        a, _ := find_ent(&b.snaps[prev], id)
        c, _ := find_ent(&b.snaps[next], id)
        span := b.snaps[next].time - b.snaps[prev].time
        f := f32(span > 0 ? (t - b.snaps[prev].time) / span : 0)
        e = a
        e.pos = a.pos + (c.pos - a.pos) * f
        e.yaw = net_angle_lerp(a.yaw, c.yaw, f)
        if f >= 0.5 { e.bits = c.bits }
        return e, .Interp
    case prev >= 0:
        a, _ := find_ent(&b.snaps[prev], id)
        // velocity from the snapshot before it, if any
        for j := prev - 1; j >= 0; j -= 1 {
            p, ok := find_ent(&b.snaps[j], id)
            if !ok { continue }
            dt := b.snaps[prev].time - b.snaps[j].time
            ahead := t - b.snaps[prev].time
            if dt <= 0 || ahead <= 0 { break }
            k := f32(min(ahead, extrap_cap) / dt)
            e = a
            e.pos = a.pos + (a.pos - p.pos) * k
            return e, ahead > extrap_cap ? .Hold : .Extrap
        }
        return a, t > b.snaps[prev].time ? .Hold : .Interp
    case next >= 0:
        c, _ := find_ent(&b.snaps[next], id)
        return c, .Hold
    }
    return {}, .None
}

// Every entity of the snapshot nearest `t` from above, sampled at t (the
// set to draw this frame). Appends to out; returns how many extrapolated.
net_snap_sample_all :: proc(b: ^Net_Snap_Buffer, t: f64, out: ^[dynamic]Net_Snap_Entity, extrap_cap: f64 = 0.1) -> (extrapolated: int) {
    if b.count == 0 { return }
    ref := b.count - 1
    for i in 0 ..< b.count { if b.snaps[i].time > t { ref = i; break } }
    for e0 in b.snaps[ref].ents {
        e, mode := net_snap_sample(b, t, e0.id, extrap_cap)
        if mode == .None { continue }
        if mode == .Extrap || mode == .Hold { extrapolated += 1 }
        append(out, e)
    }
    return
}

// ---------------------------------------------------------------------------
// Clock and delay
// ---------------------------------------------------------------------------

Net_Snap_Clock :: struct {
    have:        bool,
    offset:      f64, // server time ~= local time + offset (from the least-delayed arrivals)
    interval:    f64, // server time between snapshots (smoothed)
    jitter:      f64, // lateness of arrivals behind the best one (smoothed, quick to rise)
    delay:       f64, // interpolation delay now
    min_delay:   f64,
    max_delay:   f64,
    last_server: f64,
    last_render: f64,
    extrap_cap:  f64,
}

net_snap_clock_make :: proc "contextless" (interval: f64, min_delay: f64 = 0.04, max_delay: f64 = 0.35, extrap_cap: f64 = 0.1) -> Net_Snap_Clock {
    return {interval = interval, delay = max(2 * interval, min_delay), min_delay = min_delay, max_delay = max_delay, extrap_cap = extrap_cap}
}

// The delay the clock aims for: two snapshot intervals (one lost snapshot
// still leaves one to interpolate to) plus twice the lateness.
net_snap_clock_target :: proc "contextless" (c: ^Net_Snap_Clock) -> f64 {
    return min(max(2 * c.interval + 2 * c.jitter, c.min_delay), c.max_delay)
}

net_snap_clock_on_snapshot :: proc "contextless" (c: ^Net_Snap_Clock, server_time, local_time: f64) {
    s := server_time - local_time
    if !c.have {
        c.have = true
        c.offset = s
        c.last_server = server_time
        c.last_render = server_time - c.delay
        return
    }
    if s > c.offset { c.offset = s } else { c.offset -= min(c.offset - s, 0.00005) } // drift down slowly
    late := c.offset - s
    if late > c.jitter { c.jitter = c.jitter * 0.7 + late * 0.3 } else { c.jitter = c.jitter * 0.98 + late * 0.02 }
    if server_time > c.last_server {
        iv := server_time - c.last_server
        if iv < 1 { c.interval = c.interval * 0.9 + iv * 0.1 }
        c.last_server = server_time
    }
    c.delay += (net_snap_clock_target(c) - c.delay) * 0.05
}

// Server time to draw remote entities at; never runs backwards.
net_snap_clock_render_time :: proc "contextless" (c: ^Net_Snap_Clock, local_time: f64) -> f64 {
    if !c.have { return 0 }
    t := local_time + c.offset - c.delay
    if t < c.last_render { t = c.last_render }
    c.last_render = t
    return t
}

// ---------------------------------------------------------------------------
// Wire format of an entity list
// ---------------------------------------------------------------------------

net_snap_write_entities :: proc(w: ^Ser_Writer, ents: []Net_Snap_Entity, lo, hi: [3]f32) {
    ser_write_uvar(w, u64(len(ents)))
    for e in ents {
        ser_write_uvar(w, u64(e.id))
        for k in 0 ..< 3 { ser_write_u16(w, u16(ser_quantize(e.pos[k], lo[k], hi[k], 16))) }
        yaw := math.mod(e.yaw, 2 * math.PI)
        if yaw < 0 { yaw += 2 * math.PI }
        ser_write_u16(w, u16(ser_quantize(yaw, 0, 2 * math.PI, 16)))
        ser_write_uvar(w, u64(e.bits))
    }
}

net_snap_read_entities :: proc(r: ^Ser_Reader, lo, hi: [3]f32, out: ^[dynamic]Net_Snap_Entity) -> bool {
    n := ser_read_uvar(r)
    if r.err || n > 4096 { return false }
    for _ in 0 ..< n {
        e: Net_Snap_Entity
        id := ser_read_uvar(r)
        if r.err || id > u64(max(u32)) { return false }
        e.id = u32(id)
        for k in 0 ..< 3 { e.pos[k] = ser_dequantize(u32(ser_read_u16(r)), lo[k], hi[k], 16) }
        e.yaw = ser_dequantize(u32(ser_read_u16(r)), 0, 2 * math.PI, 16)
        bits := ser_read_uvar(r)
        if r.err || bits > u64(max(u32)) { return false }
        e.bits = u32(bits)
        append(out, e)
    }
    return true
}

// The position a quantised round trip gives (what the client will see).
net_snap_quantize :: proc "contextless" (p: [3]f32, lo, hi: [3]f32) -> (q: [3]f32) {
    for k in 0 ..< 3 { q[k] = ser_dequantize(ser_quantize(p[k], lo[k], hi[k], 16), lo[k], hi[k], 16) }
    return
}
