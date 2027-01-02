package voidengine

// ============================================================================
// perception — what an AI agent notices (G5): sight (range, field-of-view
// cone, line of sight through the collision world, faster detection up
// close), hearing (sound events with a loudness radius, attenuated through
// walls), and a per-target memory with awareness that rises while sensed and
// decays otherwise, keeping the last known position for search behaviour
// (feeds behavior.odin conditions: "aware?", "suspicious?").
// ============================================================================

import "core:math"
import "core:math/linalg"

Perceiver :: struct {
    eye:         [3]f32,
    forward:     [3]f32, // unit, horizontal or not
    sight_range: f32,
    fov_deg:     f32,    // full cone angle
    hearing:     f32,    // multiplier on sound radii (1 = normal)
    mask:        u32,    // occluders for line of sight
}

Perception_Memory :: struct {
    target:      u64,
    awareness:   f32,    // 0..1: 0 unaware, >= 0.5 suspicious, 1 aware
    last_pos:    [3]f32,
    last_seen_s: f32,    // seconds since last sensed
    seen_now:    bool,
    heard_now:   bool,
}

Perception :: struct {
    memories:    [dynamic]Perception_Memory,
    gain_sight:  f32, // awareness per second at point-blank (scaled down with distance)
    gain_sound:  f32, // awareness per loud-enough sound
    decay:       f32, // awareness lost per second when not sensed
    forget_s:    f32, // drop the memory after this long unsensed at 0 awareness
}

perception_init :: proc(p: ^Perception) {
    p.gain_sight = 2.5
    p.gain_sound = 0.35
    p.decay = 0.15
    p.forget_s = 30
}

perception_destroy :: proc(p: ^Perception) { delete(p.memories); p^ = {} }

// Can the perceiver see a point? Returns the sight strength (0 = not seen,
// 1 = point blank, falling to ~0.2 at the edge of range).
perceive_sight :: proc(pc: ^Perceiver, w: ^R3D_Collision_World, target: [3]f32) -> f32 {
    d := target - pc.eye
    dist := linalg.length(d)
    if dist > pc.sight_range || dist < 1e-4 { return dist < 1e-4 ? 1 : 0 }
    dir := d / dist
    if linalg.dot(dir, pc.forward) < math.cos(math.to_radians(pc.fov_deg * 0.5)) { return 0 }
    if w != nil {
        if t, _, hit := r3d_raycast(w, pc.eye, dir, dist, pc.mask); hit && t < dist - 0.05 { return 0 }
    }
    return 1 - 0.8 * dist / pc.sight_range
}

// Loudness heard (0..1) from a sound at `at` audible within `radius`;
// halved per wall between (up to 2 counted).
perceive_sound :: proc(pc: ^Perceiver, w: ^R3D_Collision_World, at: [3]f32, radius: f32) -> f32 {
    r := radius * pc.hearing
    dist := linalg.length(at - pc.eye)
    if dist >= r { return 0 }
    level := 1 - dist / r
    if w != nil && dist > 1e-3 {
        dir := (at - pc.eye) / dist
        o := pc.eye
        left := dist
        for _ in 0 ..< 2 {
            t, _, hit := r3d_raycast(w, o, dir, left, pc.mask)
            if !hit || t >= left - 0.05 { break }
            level *= 0.5
            o += dir * (t + 0.3) // step through the wall
            left -= t + 0.3
            if left <= 0 { break }
        }
    }
    return level
}

@(private="file")
perception_mem :: proc(p: ^Perception, target: u64) -> ^Perception_Memory {
    for &m in p.memories { if m.target == target { return &m } }
    append(&p.memories, Perception_Memory{target = target})
    return &p.memories[len(p.memories) - 1]
}

// Feed this frame's senses for one target (sight strength and/or a heard
// loudness), then call perception_update once per frame.
perception_sense :: proc(p: ^Perception, target: u64, pos: [3]f32, sight: f32, sound: f32, dt: f32) {
    if sight <= 0 && sound <= 0 { return }
    m := perception_mem(p, target)
    if sight > 0 {
        m.awareness = min(m.awareness + p.gain_sight * sight * dt, 1)
        m.seen_now = true
    }
    if sound > 0.05 {
        m.awareness = min(m.awareness + p.gain_sound * sound, 1)
        m.heard_now = true
    }
    m.last_pos = pos
    m.last_seen_s = 0
}

perception_update :: proc(p: ^Perception, dt: f32) {
    for i := len(p.memories) - 1; i >= 0; i -= 1 {
        m := &p.memories[i]
        if !m.seen_now && !m.heard_now {
            m.awareness = max(m.awareness - p.decay * dt, 0)
            m.last_seen_s += dt
            if m.awareness == 0 && m.last_seen_s > p.forget_s { unordered_remove(&p.memories, i); continue }
        }
        m.seen_now, m.heard_now = false, false
    }
}

perception_get :: proc(p: ^Perception, target: u64) -> (m: Perception_Memory, ok: bool) {
    for x in p.memories { if x.target == target { return x, true } }
    return {}, false
}
