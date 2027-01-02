package voidengine

import "core:math"
import "core:strings"

R3D_Anim3d_State_Kind :: enum u8 { Clip, Blend_1D, Blend_2D }
R3D_Anim3d_Root_Mode :: enum u8 { In_Place, Extract }
R3D_Anim3d_Condition_Op :: enum u8 { Greater, Greater_Equal, Less, Less_Equal, Equal, Not_Equal }
R3D_Anim3d_Event_Kind :: enum u8 { Enter, Marker }
R3D_Anim3d_Layer_Kind :: enum u8 { Override, Additive }

// A clip in a blend space: at `speed` on a 1D space, at `pos` on a 2D space
// (e.g. local velocity: x to the right, y forward, m/s). stride: metres per
// cycle (0: speed or |pos| times the clip's duration). phase_offset (1D and 2D):
// the clip plays at the shared phase plus this, so clips whose feet land at
// different points of their cycles land together when blended.
R3D_Anim3d_Blend_Point :: struct {
    clip: int,
    speed: f32,
    stride: f32,
    pos: [2]f32,
    phase_offset: f32,
}

// Most points a 2D blend space mixes in one evaluation (the heaviest win).
R3D_ANIM3D_BLEND2D_MAX :: 16

R3D_Anim3d_Marker :: struct {
    name: string,
    phase: f32,
}

R3D_Anim3d_State :: struct {
    name: string,
    kind: R3D_Anim3d_State_Kind,
    clip: int,
    points: [dynamic]R3D_Anim3d_Blend_Point,
    markers: [dynamic]R3D_Anim3d_Marker,
    loop: bool,
    rate: f32,
    root_mode: R3D_Anim3d_Root_Mode,
    root_bone: int,
}

R3D_Anim3d_Condition :: struct {
    parameter: string,
    op: R3D_Anim3d_Condition_Op,
    value: f32,
}

R3D_Anim3d_Transition :: struct {
    from: int,
    to: int,
    duration: f32,
    sync_phase: bool,
    conditions: [dynamic]R3D_Anim3d_Condition,
}

R3D_Anim3d_Parameter :: struct {
    name: string,
    value: f32,
}

R3D_Anim3d_Playback :: struct {
    state: int,
    phase: f32,
}

R3D_Anim3d_Root_Delta :: struct {
    translation: [3]f32,
    yaw: f32,
}

R3D_Anim3d_Event :: struct {
    kind: R3D_Anim3d_Event_Kind,
    state: int,
    name: string,
    phase: f32,
}

R3D_Anim3d_Layer :: struct {
    name: string,
    kind: R3D_Anim3d_Layer_Kind,
    weight: f32,
    enabled: bool,
    pose: [dynamic]R3D_Trs,
    reference: [dynamic]R3D_Trs,
    mask: [dynamic]f32,
}

R3D_Anim3d_Blend_Result :: struct {
    lo: int,
    hi: int,
    weight: f32,
    stride: f32,
    rate: f32,
}

R3D_Anim3d_Graph :: struct {
    states: [dynamic]R3D_Anim3d_State,
    transitions: [dynamic]R3D_Anim3d_Transition,
    parameters: [dynamic]R3D_Anim3d_Parameter,
    layers: [dynamic]R3D_Anim3d_Layer,
    events: [dynamic]R3D_Anim3d_Event,
    current: R3D_Anim3d_Playback,
    previous: R3D_Anim3d_Playback,
    fading: bool,
    frozen: bool,
    fade_time: f32,
    fade_duration: f32,
    speed: f32,
    blend2d: [2]f32, // where 2D blend states sample (r3d_anim3d_set_blend2d)
    root_delta: R3D_Anim3d_Root_Delta,
    frozen_pose: [dynamic]R3D_Trs,
    scratch_a: [dynamic]R3D_Trs,
    scratch_b: [dynamic]R3D_Trs,
}

r3d_anim3d_init :: proc(g: ^R3D_Anim3d_Graph) {
    g^ = {}
    g.current.state = -1
    g.previous.state = -1
}

r3d_anim3d_destroy :: proc(g: ^R3D_Anim3d_Graph) {
    for &s in g.states {
        delete(s.name)
        delete(s.points)
        for &m in s.markers { delete(m.name) }
        delete(s.markers)
    }
    for &tr in g.transitions {
        for &c in tr.conditions { delete(c.parameter) }
        delete(tr.conditions)
    }
    for &p in g.parameters { delete(p.name) }
    for &l in g.layers {
        delete(l.name)
        delete(l.pose)
        delete(l.reference)
        delete(l.mask)
    }
    delete(g.states)
    delete(g.transitions)
    delete(g.parameters)
    delete(g.layers)
    delete(g.events)
    delete(g.frozen_pose)
    delete(g.scratch_a)
    delete(g.scratch_b)
    g^ = {}
    g.current.state = -1
    g.previous.state = -1
}

r3d_anim3d_find_state :: proc(g: ^R3D_Anim3d_Graph, name: string) -> int {
    for s, i in g.states { if s.name == name { return i } }
    return -1
}

@(private="file")
anim3d_add_state :: proc(g: ^R3D_Anim3d_Graph, name: string, kind: R3D_Anim3d_State_Kind, clip: int, loop: bool, root_mode: R3D_Anim3d_Root_Mode) -> int {
    if i := r3d_anim3d_find_state(g, name); i >= 0 { return i }
    append(&g.states, R3D_Anim3d_State{
        name = strings.clone(name),
        kind = kind,
        clip = clip,
        loop = loop,
        rate = 1,
        root_mode = root_mode,
    })
    return len(g.states) - 1
}

r3d_anim3d_add_clip_state :: proc(g: ^R3D_Anim3d_Graph, name: string, clip: int, loop := true, root_mode := R3D_Anim3d_Root_Mode.In_Place) -> int {
    return anim3d_add_state(g, name, .Clip, clip, loop, root_mode)
}

r3d_anim3d_add_blend_state :: proc(g: ^R3D_Anim3d_Graph, name: string, loop := true, root_mode := R3D_Anim3d_Root_Mode.In_Place) -> int {
    return anim3d_add_state(g, name, .Blend_1D, -1, loop, root_mode)
}

r3d_anim3d_add_blend_point :: proc(g: ^R3D_Anim3d_Graph, state: int, point: R3D_Anim3d_Blend_Point) -> int {
    if state < 0 || state >= len(g.states) || g.states[state].kind != .Blend_1D { return -1 }
    points := &g.states[state].points
    at := len(points)
    for p, i in points {
        if p.speed == point.speed {
            points[i] = point
            return i
        }
        if point.speed < p.speed { at = i; break }
    }
    inject_at(points, at, point)
    return at
}

// A 2D blend space: its points (r3d_anim3d_add_blend2d_point) sit on a
// plane, typically local velocity (x right, y forward); the graph samples it
// at g.blend2d with gradient band weights, all clips at one shared phase.
r3d_anim3d_add_blend2d_state :: proc(g: ^R3D_Anim3d_Graph, name: string, loop := true, root_mode := R3D_Anim3d_Root_Mode.In_Place) -> int {
    return anim3d_add_state(g, name, .Blend_2D, -1, loop, root_mode)
}

// Adds (or replaces, at the same position) a clip of a 2D blend state.
r3d_anim3d_add_blend2d_point :: proc(g: ^R3D_Anim3d_Graph, state: int, clip: int, pos: [2]f32, stride: f32 = 0, phase_offset: f32 = 0) -> int {
    if state < 0 || state >= len(g.states) || g.states[state].kind != .Blend_2D { return -1 }
    points := &g.states[state].points
    point := R3D_Anim3d_Blend_Point{clip = clip, pos = pos, stride = stride, speed = linalg_len2(pos), phase_offset = phase_offset}
    for &p, i in points {
        if p.pos == pos { p = point; return i }
    }
    if len(points) >= R3D_ANIM3D_BLEND2D_MAX { return -1 }
    append(points, point)
    return len(points) - 1
}

// Where 2D blend states sample this frame (set before r3d_anim3d_update).
r3d_anim3d_set_blend2d :: proc(g: ^R3D_Anim3d_Graph, at: [2]f32) { g.blend2d = at }

@(private="file")
anim3d_offset_phase :: proc "contextless" (phase, offset: f32, loop: bool) -> f32 {
    if offset == 0 || !loop { return phase }
    x := phase + offset
    return x - math.floor(x)
}

@(private="file")
linalg_len2 :: proc "contextless" (v: [2]f32) -> f32 { return math.sqrt(v.x * v.x + v.y * v.y) }

// Weights of a 2D blend state's points at `at` (gradient band interpolation
// in polar space, for direction-and-speed layouts like local velocity): each
// point's weight falls off towards every other point along a line measured
// in relative speed and angle (so a diagonal mixes the two directions, not
// idle), a point at the origin is the "standing" point. Weights are >= 0 and
// sum to 1; a point's own position gives it weight 1. Returns how many were
// written (len of the points, at most len(weights)).
r3d_anim3d_blend2d_weights :: proc(state: ^R3D_Anim3d_State, at: [2]f32, weights: []f32) -> int {
    if state == nil { return 0 }
    n := min(len(state.points), len(weights))
    if n == 0 { return 0 }
    if n == 1 { weights[0] = 1; return 1 }
    ANGLE_SCALE :: 2 // radians count double against relative speed
    rx := linalg_len2(at)
    total: f32 = 0
    for i in 0 ..< n {
        pi := state.points[i].pos
        ri := linalg_len2(pi)
        w: f32 = 1
        for j in 0 ..< n {
            if j == i { continue }
            pj := state.points[j].pos
            rj := linalg_len2(pj)
            if ri < 1e-6 && rj < 1e-6 { continue }
            avg := (ri + rj) * 0.5
            aij, aix: f32
            if ri > 1e-6 && rj > 1e-6 {
                aij = anim3d_signed_angle(pi, pj)
                if rx > 1e-6 { aix = anim3d_signed_angle(pi, at) }
            } else if ri < 1e-6 && rx > 1e-6 {
                aix = 0 // the standing point: only speed counts
            }
            vij := [2]f32{(rj - ri) / avg, aij * ANGLE_SCALE}
            vix := [2]f32{(rx - ri) / avg, aix * ANGLE_SCALE}
            l2 := vij.x * vij.x + vij.y * vij.y
            if l2 < 1e-12 { continue }
            h := 1 - (vix.x * vij.x + vix.y * vij.y) / l2
            w = min(w, max(h, 0))
        }
        weights[i] = w
        total += w
    }
    if total <= 1e-8 { // outside every band: the nearest point
        best, bd := 0, max(f32)
        for i in 0 ..< n {
            d := state.points[i].pos - at
            if dd := d.x * d.x + d.y * d.y; dd < bd { best, bd = i, dd }
        }
        for i in 0 ..< n { weights[i] = i == best ? 1 : 0 }
        return n
    }
    for i in 0 ..< n { weights[i] /= total }
    return n
}

@(private="file")
anim3d_signed_angle :: proc "contextless" (a, b: [2]f32) -> f32 {
    return math.atan2(a.x * b.y - a.y * b.x, a.x * b.x + a.y * b.y)
}

// Phase rate (cycles per second) of a 2D blend state at `at`: moving points
// play so their feet keep pace with |at| (|at| / stride), standing points at
// their own clip rate, mixed by weight.
r3d_anim3d_blend2d_rate :: proc(state: ^R3D_Anim3d_State, clips: []R3D_Anim_Clip, at: [2]f32) -> f32 {
    weights: [R3D_ANIM3D_BLEND2D_MAX]f32
    n := r3d_anim3d_blend2d_weights(state, at, weights[:])
    v := linalg_len2(at)
    rate: f32 = 0
    for i in 0 ..< n {
        p := state.points[i]
        if weights[i] <= 0 || p.clip < 0 || p.clip >= len(clips) { continue }
        dur := clips[p.clip].duration
        stride := p.stride > 0 ? p.stride : p.speed * dur
        r: f32 = 0
        if p.speed > 1e-4 && stride > 1e-6 {
            r = v / stride
        } else if dur > 0 {
            r = 1 / dur
        }
        rate += weights[i] * r
    }
    return rate * max(state.rate, 0)
}

r3d_anim3d_add_marker :: proc(g: ^R3D_Anim3d_Graph, state: int, name: string, phase: f32) -> int {
    if state < 0 || state >= len(g.states) { return -1 }
    markers := &g.states[state].markers
    at := len(markers)
    for m, i in markers {
        if phase < m.phase { at = i; break }
    }
    inject_at(markers, at, R3D_Anim3d_Marker{name = strings.clone(name), phase = clamp(phase, 0, 1)})
    return at
}

r3d_anim3d_add_transition :: proc(g: ^R3D_Anim3d_Graph, from, to: string, duration: f32, sync_phase := true) -> int {
    a := r3d_anim3d_find_state(g, from)
    b := r3d_anim3d_find_state(g, to)
    if b < 0 || (a < 0 && from != "*") { return -1 }
    append(&g.transitions, R3D_Anim3d_Transition{from = a, to = b, duration = max(duration, 0), sync_phase = sync_phase})
    return len(g.transitions) - 1
}

r3d_anim3d_add_condition :: proc(g: ^R3D_Anim3d_Graph, transition: int, parameter: string, op: R3D_Anim3d_Condition_Op, value: f32) -> int {
    if transition < 0 || transition >= len(g.transitions) { return -1 }
    append(&g.transitions[transition].conditions, R3D_Anim3d_Condition{parameter = strings.clone(parameter), op = op, value = value})
    return len(g.transitions[transition].conditions) - 1
}

r3d_anim3d_set_param :: proc(g: ^R3D_Anim3d_Graph, name: string, value: f32) {
    for &p in g.parameters {
        if p.name == name { p.value = value; return }
    }
    append(&g.parameters, R3D_Anim3d_Parameter{name = strings.clone(name), value = value})
}

r3d_anim3d_get_param :: proc(g: ^R3D_Anim3d_Graph, name: string) -> f32 {
    for p in g.parameters { if p.name == name { return p.value } }
    return 0
}

r3d_anim3d_events_clear :: proc(g: ^R3D_Anim3d_Graph) {
    resize(&g.events, 0)
}

r3d_anim3d_set_state :: proc(g: ^R3D_Anim3d_Graph, state: int) -> bool {
    if state < 0 || state >= len(g.states) { return false }
    if g.current.state == state { return true }
    g.current = R3D_Anim3d_Playback{state = state}
    g.previous.state = -1
    g.fading = false
    g.frozen = false
    g.fade_time = 0
    g.fade_duration = 0
    g.root_delta = {}
    append(&g.events, R3D_Anim3d_Event{kind = .Enter, state = state, name = g.states[state].name})
    return true
}

r3d_anim3d_set_state_named :: proc(g: ^R3D_Anim3d_Graph, name: string) -> bool {
    return r3d_anim3d_set_state(g, r3d_anim3d_find_state(g, name))
}

r3d_anim3d_crossfade :: proc(g: ^R3D_Anim3d_Graph, s: ^R3D_Skeleton, clips: []R3D_Anim_Clip, state: int, duration: f32, sync_phase := true) -> bool {
    if state < 0 || state >= len(g.states) { return false }
    if g.current.state == state { return true }
    if g.current.state < 0 { return r3d_anim3d_set_state(g, state) }
    tr := R3D_Anim3d_Transition{from = g.current.state, to = state, duration = max(duration, 0), sync_phase = sync_phase}
    anim3d_begin_transition(g, s, clips, &tr)
    return true
}

r3d_anim3d_crossfade_named :: proc(g: ^R3D_Anim3d_Graph, s: ^R3D_Skeleton, clips: []R3D_Anim_Clip, name: string, duration: f32, sync_phase := true) -> bool {
    return r3d_anim3d_crossfade(g, s, clips, r3d_anim3d_find_state(g, name), duration, sync_phase)
}

r3d_anim3d_add_layer :: proc(g: ^R3D_Anim3d_Graph, name: string, kind: R3D_Anim3d_Layer_Kind, bones: int) -> int {
    append(&g.layers, R3D_Anim3d_Layer{name = strings.clone(name), kind = kind, weight = 1, enabled = true})
    l := &g.layers[len(g.layers) - 1]
    resize(&l.pose, max(bones, 0))
    resize(&l.mask, max(bones, 0))
    for i in 0 ..< len(l.pose) {
        l.pose[i] = R3D_TRS_IDENTITY
        l.mask[i] = 1
    }
    return len(g.layers) - 1
}

r3d_anim3d_set_layer_pose :: proc(g: ^R3D_Anim3d_Graph, layer: int, pose: []R3D_Trs, reference: []R3D_Trs = nil) {
    if layer < 0 || layer >= len(g.layers) { return }
    l := &g.layers[layer]
    if len(l.pose) != len(pose) { resize(&l.pose, len(pose)) }
    copy(l.pose[:], pose)
    if len(l.mask) != len(pose) {
        resize(&l.mask, len(pose))
        for &m in l.mask { m = 1 }
    }
    if len(reference) > 0 {
        if len(l.reference) != len(reference) { resize(&l.reference, len(reference)) }
        copy(l.reference[:], reference)
    } else {
        resize(&l.reference, 0)
    }
}

@(private="file")
anim3d_mask_weight :: proc(mask: []f32, bone: int, weight: f32) -> f32 {
    m := bone >= 0 && bone < len(mask) ? mask[bone] : 1
    return clamp(m * weight, 0, 1)
}

r3d_anim3d_override_pose :: proc(base, override: []R3D_Trs, mask: []f32, weight: f32, out: []R3D_Trs) {
    copy(out, base)
    n := min(len(out), len(override))
    for i in 0 ..< n {
        w := anim3d_mask_weight(mask, i, weight)
        if w > 0 { out[i] = r3d_trs_lerp(base[i], override[i], w) }
    }
}

@(private="file")
anim3d_quat_conjugate :: proc(q: R3D_Quat) -> R3D_Quat {
    return {-q.x, -q.y, -q.z, q.w}
}

r3d_anim3d_additive_pose :: proc(base, reference, additive: []R3D_Trs, mask: []f32, weight: f32, out: []R3D_Trs) {
    copy(out, base)
    n := min(len(out), len(reference), len(additive))
    for i in 0 ..< n {
        w := anim3d_mask_weight(mask, i, weight)
        if w <= 0 { continue }
        b := base[i]
        r := reference[i]
        a := additive[i]
        delta := r3d_quat_normalize(r3d_quat_mul(anim3d_quat_conjugate(r3d_quat_normalize(r.r)), r3d_quat_normalize(a.r)))
        full := r3d_quat_normalize(r3d_quat_mul(r3d_quat_normalize(b.r), delta))
        out[i].t = b.t + (a.t - r.t) * w
        out[i].r = r3d_quat_slerp(b.r, full, w)
        for c in 0 ..< 3 {
            ratio := math.abs(r.s[c]) > 1e-8 ? a.s[c] / r.s[c] : 1
            out[i].s[c] = b.s[c] * (1 + (ratio - 1) * w)
        }
    }
}

@(private="file")
anim3d_point_stride :: proc(point: R3D_Anim3d_Blend_Point, clips: []R3D_Anim_Clip) -> f32 {
    if point.stride > 0 { return point.stride }
    if point.clip < 0 || point.clip >= len(clips) { return 0 }
    return max(point.speed, 0) * max(clips[point.clip].duration, 0)
}

r3d_anim3d_blend1d :: proc(state: ^R3D_Anim3d_State, clips: []R3D_Anim_Clip, speed: f32) -> (r: R3D_Anim3d_Blend_Result) {
    r.lo = -1
    r.hi = -1
    if state == nil || state.kind != .Blend_1D || len(state.points) == 0 { return }
    n := len(state.points)
    x := max(speed, 0)
    r.weight = 0
    if n == 1 || x <= state.points[0].speed {
        r.lo = 0
        r.hi = 0
    } else if x >= state.points[n - 1].speed {
        r.lo = n - 1
        r.hi = n - 1
    } else {
        for i in 0 ..< n - 1 {
            a := state.points[i]
            b := state.points[i + 1]
            if x <= b.speed {
                r.lo = i
                r.hi = i + 1
                r.weight = clamp((x - a.speed) / max(b.speed - a.speed, 1e-8), 0, 1)
                break
            }
        }
    }
    a := anim3d_point_stride(state.points[r.lo], clips)
    b := anim3d_point_stride(state.points[r.hi], clips)
    r.stride = a + (b - a) * r.weight
    if r.stride > 1e-8 { r.rate = x / r.stride * max(state.rate, 0) }
    return
}

@(private="file")
anim3d_phase_rate :: proc(g: ^R3D_Anim3d_Graph, p: R3D_Anim3d_Playback, clips: []R3D_Anim_Clip, speed: f32) -> f32 {
    if p.state < 0 || p.state >= len(g.states) { return 0 }
    s := &g.states[p.state]
    if s.kind == .Blend_1D { return r3d_anim3d_blend1d(s, clips, speed).rate }
    if s.kind == .Blend_2D { return r3d_anim3d_blend2d_rate(s, clips, g.blend2d) }
    if s.clip < 0 || s.clip >= len(clips) || clips[s.clip].duration <= 0 { return 0 }
    return max(s.rate, 0) / clips[s.clip].duration
}

r3d_anim3d_fade_weight :: proc(g: ^R3D_Anim3d_Graph) -> f32 {
    if !g.fading || g.fade_duration <= 0 { return 1 }
    x := clamp(g.fade_time / g.fade_duration, 0, 1)
    return x * x * (3 - 2 * x)
}

@(private="file")
anim3d_local_phase :: proc(p: R3D_Anim3d_Playback, loop: bool) -> f32 {
    if !loop { return clamp(p.phase, 0, 1) }
    x := p.phase - math.floor(p.phase)
    return clamp(x, 0, 1)
}

@(private="file")
anim3d_sample_state :: proc(g: ^R3D_Anim3d_Graph, s: ^R3D_Skeleton, clips: []R3D_Anim_Clip, p: R3D_Anim3d_Playback, speed: f32, scratch: []R3D_Trs, out: []R3D_Trs) {
    if p.state < 0 || p.state >= len(g.states) {
        copy(out, s.rest[:])
        return
    }
    st := &g.states[p.state]
    phase := anim3d_local_phase(p, st.loop)
    if st.kind == .Clip {
        clip: ^R3D_Anim_Clip
        if st.clip >= 0 && st.clip < len(clips) { clip = &clips[st.clip] }
        r3d_anim_clip_sample(s, clip, phase * (clip != nil ? clip.duration : 0), false, out)
    } else if st.kind == .Blend_2D {
        weights: [R3D_ANIM3D_BLEND2D_MAX]f32
        n := r3d_anim3d_blend2d_weights(st, g.blend2d, weights[:])
        acc: f32 = 0
        for i in 0 ..< n {
            w := weights[i]
            if w < 1e-4 { continue }
            p := st.points[i]
            c: ^R3D_Anim_Clip
            if p.clip >= 0 && p.clip < len(clips) { c = &clips[p.clip] }
            ph := anim3d_offset_phase(phase, p.phase_offset, st.loop)
            if acc == 0 {
                r3d_anim_clip_sample(s, c, ph * (c != nil ? c.duration : 0), false, out)
            } else {
                r3d_anim_clip_sample(s, c, ph * (c != nil ? c.duration : 0), false, scratch)
                r3d_pose_blend(out, scratch, w / (acc + w), out)
            }
            acc += w
        }
        if acc == 0 { copy(out, s.rest[:]) }
    } else {
        blend := r3d_anim3d_blend1d(st, clips, speed)
        if blend.lo < 0 {
            copy(out, s.rest[:])
        } else {
            a := &st.points[blend.lo]
            b := &st.points[blend.hi]
            ca: ^R3D_Anim_Clip
            cb: ^R3D_Anim_Clip
            if a.clip >= 0 && a.clip < len(clips) { ca = &clips[a.clip] }
            if b.clip >= 0 && b.clip < len(clips) { cb = &clips[b.clip] }
            pa := anim3d_offset_phase(phase, a.phase_offset, st.loop)
            r3d_anim_clip_sample(s, ca, pa * (ca != nil ? ca.duration : 0), false, out)
            if blend.hi != blend.lo {
                pb := anim3d_offset_phase(phase, b.phase_offset, st.loop)
                r3d_anim_clip_sample(s, cb, pb * (cb != nil ? cb.duration : 0), false, scratch)
                r3d_pose_blend(out, scratch, blend.weight, out)
            }
        }
    }
    if st.root_mode == .Extract && st.root_bone >= 0 && st.root_bone < len(out) {
        out[st.root_bone] = s.rest[st.root_bone]
    }
}

@(private="file")
anim3d_ensure_poses :: proc(g: ^R3D_Anim3d_Graph, n: int) {
    if len(g.frozen_pose) != n { resize(&g.frozen_pose, n) }
    if len(g.scratch_a) != n { resize(&g.scratch_a, n) }
    if len(g.scratch_b) != n { resize(&g.scratch_b, n) }
}

@(private="file")
anim3d_evaluate_base :: proc(g: ^R3D_Anim3d_Graph, s: ^R3D_Skeleton, clips: []R3D_Anim_Clip, out: []R3D_Trs) {
    n := min(len(out), len(s.rest))
    anim3d_ensure_poses(g, len(s.rest))
    if g.current.state < 0 || g.current.state >= len(g.states) {
        copy(out, s.rest[:])
        return
    }
    if g.fading && !g.frozen {
        anim3d_sample_state(g, s, clips, g.previous, g.speed, g.scratch_b[:], g.scratch_a[:])
    }
    anim3d_sample_state(g, s, clips, g.current, g.speed, g.scratch_b[:], out)
    if g.fading {
        if g.frozen {
            r3d_pose_blend(g.frozen_pose[:], out[:n], r3d_anim3d_fade_weight(g), out[:n])
        } else {
            r3d_pose_blend(g.scratch_a[:], out[:n], r3d_anim3d_fade_weight(g), out[:n])
        }
    }
}

r3d_anim3d_evaluate :: proc(g: ^R3D_Anim3d_Graph, s: ^R3D_Skeleton, clips: []R3D_Anim_Clip, out: []R3D_Trs) {
    anim3d_evaluate_base(g, s, clips, out)
    for &l in g.layers {
        if !l.enabled || l.weight <= 0 { continue }
        switch l.kind {
        case .Override:
            r3d_anim3d_override_pose(out, l.pose[:], l.mask[:], l.weight, out)
        case .Additive:
            ref := len(l.reference) > 0 ? l.reference[:] : s.rest[:]
            r3d_anim3d_additive_pose(out, ref, l.pose[:], l.mask[:], l.weight, out)
        }
    }
}

@(private="file")
anim3d_condition_met :: proc(g: ^R3D_Anim3d_Graph, c: R3D_Anim3d_Condition) -> bool {
    v := r3d_anim3d_get_param(g, c.parameter)
    switch c.op {
    case .Greater: return v > c.value
    case .Greater_Equal: return v >= c.value
    case .Less: return v < c.value
    case .Less_Equal: return v <= c.value
    case .Equal: return math.abs(v - c.value) <= 1e-6
    case .Not_Equal: return math.abs(v - c.value) > 1e-6
    }
    return false
}

@(private="file")
anim3d_find_transition :: proc(g: ^R3D_Anim3d_Graph) -> int {
    for tr, i in g.transitions {
        if tr.from >= 0 && tr.from != g.current.state { continue }
        if tr.to == g.current.state || tr.to < 0 || tr.to >= len(g.states) { continue }
        met := true
        for c in tr.conditions {
            if !anim3d_condition_met(g, c) { met = false; break }
        }
        if met { return i }
    }
    return -1
}

@(private="file")
anim3d_begin_transition :: proc(g: ^R3D_Anim3d_Graph, s: ^R3D_Skeleton, clips: []R3D_Anim_Clip, tr: ^R3D_Anim3d_Transition) {
    old := g.current
    if old.state < 0 {
        r3d_anim3d_set_state(g, tr.to)
        return
    }
    if tr.duration > 0 {
        if g.fading {
            anim3d_ensure_poses(g, len(s.rest))
            if g.frozen {
                anim3d_sample_state(g, s, clips, g.current, g.speed, g.scratch_b[:], g.scratch_a[:])
                r3d_pose_blend(g.frozen_pose[:], g.scratch_a[:], r3d_anim3d_fade_weight(g), g.scratch_a[:])
                copy(g.frozen_pose[:], g.scratch_a[:])
            } else {
                anim3d_evaluate_base(g, s, clips, g.frozen_pose[:])
            }
            g.frozen = true
            g.previous.state = -1
        } else {
            g.frozen = false
            g.previous = old
        }
        g.fading = true
        g.fade_time = 0
        g.fade_duration = tr.duration
    } else {
        g.previous.state = -1
        g.fading = false
        g.frozen = false
        g.fade_time = 0
        g.fade_duration = 0
    }
    phase: f32
    if tr.sync_phase && old.state >= 0 && old.state < len(g.states) {
        phase = anim3d_local_phase(old, g.states[old.state].loop)
    }
    g.current = R3D_Anim3d_Playback{state = tr.to, phase = phase}
    append(&g.events, R3D_Anim3d_Event{kind = .Enter, state = tr.to, name = g.states[tr.to].name})
}

@(private="file")
anim3d_clip_root :: proc(s: ^R3D_Skeleton, clip: ^R3D_Anim_Clip, bone: int, phase: f32) -> (x: R3D_Trs) {
    if bone < 0 || bone >= len(s.rest) { return R3D_TRS_IDENTITY }
    x = s.rest[bone]
    if clip == nil { return }
    tt := clamp(phase, 0, 1) * clip.duration
    for &tr in clip.tracks {
        if tr.node != bone { continue }
        v := r3d_track_sample(&tr, tt)
        switch tr.path {
        case .Translation: x.t = v.xyz
        case .Rotation: x.r = v
        case .Scale: x.s = v.xyz
        }
    }
    return
}

@(private="file")
anim3d_state_root :: proc(g: ^R3D_Anim3d_Graph, s: ^R3D_Skeleton, clips: []R3D_Anim_Clip, p: R3D_Anim3d_Playback, speed: f32, phase: f32) -> R3D_Trs {
    st := &g.states[p.state]
    if st.kind == .Clip {
        clip: ^R3D_Anim_Clip
        if st.clip >= 0 && st.clip < len(clips) { clip = &clips[st.clip] }
        return anim3d_clip_root(s, clip, st.root_bone, phase)
    }
    if st.kind == .Blend_2D {
        weights: [R3D_ANIM3D_BLEND2D_MAX]f32
        n := r3d_anim3d_blend2d_weights(st, g.blend2d, weights[:])
        acc: f32 = 0
        root := s.rest[st.root_bone]
        for i in 0 ..< n {
            w := weights[i]
            if w < 1e-4 { continue }
            c: ^R3D_Anim_Clip
            if st.points[i].clip >= 0 && st.points[i].clip < len(clips) { c = &clips[st.points[i].clip] }
            r := anim3d_clip_root(s, c, st.root_bone, anim3d_offset_phase(phase, st.points[i].phase_offset, st.loop))
            root = acc == 0 ? r : r3d_trs_lerp(root, r, w / (acc + w))
            acc += w
        }
        return root
    }
    blend := r3d_anim3d_blend1d(st, clips, speed)
    if blend.lo < 0 { return s.rest[st.root_bone] }
    a := &st.points[blend.lo]
    b := &st.points[blend.hi]
    ca: ^R3D_Anim_Clip
    cb: ^R3D_Anim_Clip
    if a.clip >= 0 && a.clip < len(clips) { ca = &clips[a.clip] }
    if b.clip >= 0 && b.clip < len(clips) { cb = &clips[b.clip] }
    ra := anim3d_clip_root(s, ca, st.root_bone, anim3d_offset_phase(phase, a.phase_offset, st.loop))
    if blend.lo == blend.hi { return ra }
    rb := anim3d_clip_root(s, cb, st.root_bone, anim3d_offset_phase(phase, b.phase_offset, st.loop))
    return r3d_trs_lerp(ra, rb, blend.weight)
}

@(private="file")
anim3d_yaw :: proc(q: R3D_Quat) -> f32 {
    return math.atan2(2 * (q.w * q.y + q.x * q.z), 1 - 2 * (q.y * q.y + q.z * q.z))
}

@(private="file")
anim3d_wrap_angle :: proc(a: f32) -> f32 {
    x := math.mod(a + math.PI, 2 * math.PI)
    if x < 0 { x += 2 * math.PI }
    return x - math.PI
}

@(private="file")
anim3d_root_delta :: proc(g: ^R3D_Anim3d_Graph, s: ^R3D_Skeleton, clips: []R3D_Anim_Clip, p: R3D_Anim3d_Playback, speed: f32, old_phase, new_phase: f32) -> (d: R3D_Anim3d_Root_Delta) {
    st := &g.states[p.state]
    if st.root_mode != .Extract || st.root_bone < 0 || st.root_bone >= len(s.rest) || new_phase == old_phase { return }
    if !st.loop {
        a := anim3d_state_root(g, s, clips, p, speed, old_phase)
        b := anim3d_state_root(g, s, clips, p, speed, new_phase)
        d.translation = b.t - a.t
        d.yaw = anim3d_wrap_angle(anim3d_yaw(b.r) - anim3d_yaw(a.r))
        return
    }
    r0 := anim3d_state_root(g, s, clips, p, speed, 0)
    r1 := anim3d_state_root(g, s, clips, p, speed, 1)
    cycle_t := r1.t - r0.t
    co := math.floor(old_phase)
    cn := math.floor(new_phase)
    ao := anim3d_state_root(g, s, clips, p, speed, old_phase - co)
    bo := anim3d_state_root(g, s, clips, p, speed, new_phase - cn)
    d.translation = bo.t + cycle_t * cn - ao.t - cycle_t * co
    if co == cn {
        d.yaw = anim3d_wrap_angle(anim3d_yaw(bo.r) - anim3d_yaw(ao.r))
        return
    }
    cycle_yaw := anim3d_wrap_angle(anim3d_yaw(r1.r) - anim3d_yaw(r0.r))
    d.yaw = anim3d_wrap_angle(anim3d_yaw(r1.r) - anim3d_yaw(ao.r))
    d.yaw += (cn - co - 1) * cycle_yaw
    d.yaw += anim3d_wrap_angle(anim3d_yaw(bo.r) - anim3d_yaw(r0.r))
    return
}

@(private="file")
anim3d_emit_markers :: proc(g: ^R3D_Anim3d_Graph, p: R3D_Anim3d_Playback, old_phase, new_phase: f32) {
    if new_phase <= old_phase { return }
    st := &g.states[p.state]
    first := int(math.floor(old_phase))
    last := int(math.floor(new_phase))
    if !st.loop { first = 0; last = 0 }
    for cycle := first; cycle <= last; cycle += 1 {
        for m in st.markers {
            at := f32(cycle) + m.phase
            if at > old_phase && at <= new_phase {
                append(&g.events, R3D_Anim3d_Event{kind = .Marker, state = p.state, name = m.name, phase = m.phase})
            }
        }
    }
}

@(private="file")
anim3d_advance :: proc(g: ^R3D_Anim3d_Graph, s: ^R3D_Skeleton, clips: []R3D_Anim_Clip, p: ^R3D_Anim3d_Playback, speed, dt: f32) -> R3D_Anim3d_Root_Delta {
    if p.state < 0 || p.state >= len(g.states) { return {} }
    old := p.phase
    rate := anim3d_phase_rate(g, p^, clips, speed)
    p.phase = old + rate * dt
    loop := g.states[p.state].loop
    if !loop { p.phase = clamp(p.phase, 0, 1) }
    anim3d_emit_markers(g, p^, old, p.phase)
    delta := anim3d_root_delta(g, s, clips, p^, speed, old, p.phase)
    if loop { p.phase -= math.floor(p.phase) }
    return delta
}

r3d_anim3d_update :: proc(g: ^R3D_Anim3d_Graph, s: ^R3D_Skeleton, clips: []R3D_Anim_Clip, dt, speed: f32) {
    r3d_anim3d_events_clear(g)
    g.root_delta = {}
    if g.current.state < 0 || g.current.state >= len(g.states) { g.speed = speed; return }
    if i := anim3d_find_transition(g); i >= 0 {
        anim3d_begin_transition(g, s, clips, &g.transitions[i])
    }
    g.speed = speed
    step := max(dt, 0)
    previous_delta: R3D_Anim3d_Root_Delta
    if g.fading && !g.frozen {
        previous_delta = anim3d_advance(g, s, clips, &g.previous, speed, step)
    }
    current_delta := anim3d_advance(g, s, clips, &g.current, speed, step)
    if g.fading {
        g.fade_time = min(g.fade_time + step, g.fade_duration)
        w := r3d_anim3d_fade_weight(g)
        if g.frozen {
            g.root_delta.translation = current_delta.translation * w
            g.root_delta.yaw = current_delta.yaw * w
        } else {
            g.root_delta.translation = previous_delta.translation + (current_delta.translation - previous_delta.translation) * w
            g.root_delta.yaw = previous_delta.yaw + (current_delta.yaw - previous_delta.yaw) * w
        }
        if g.fade_time >= g.fade_duration {
            g.fading = false
            g.frozen = false
            g.previous.state = -1
            g.root_delta = current_delta
        }
    } else {
        g.root_delta = current_delta
    }
}
