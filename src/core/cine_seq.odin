package voidengine

import "core:math"
import "core:math/linalg"
import "core:strings"

// ============================================================================
// cine_seq: the cinematic sequencer. An authored timeline (R3D_Sequence)
// played over a live 3D scene by an R3D_Seq_Player. Pure CPU and backend
// agnostic: the player only produces a sample (camera, fade, letterbox,
// transforms) and the events that fired this step; the game draws.
//
//   camera      keys {time, eye, target, fov, roll, ease}: eye and target
//               each follow a centripetal Catmull-Rom spline (alpha 0.5: no
//               overshoot on a step, no cusps or loops), the end segments
//               with their end points duplicated; the key's ease shapes the
//               way to the next key
//   transforms  per named target: keys {time, position, rotation (slerp),
//               scale, ease}
//   events      {time, kind, name, args, must_fire}: fired once when the
//               playhead crosses them (several in time order on a long dt;
//               once per cycle when looping; a backwards seek never re-fires;
//               r3d_seq_play re-arms them)
//   cues        {time, cue, volume, position?}: audio cues, fired like events
//               (the game plays them); never played on a skip
//   fade        keys {time, amount 0..1, colour, ease}
//   rails       camera rails (cine_seq_tracks.odin): from t0 to t1 the eye
//               rides a spline through points at constant speed (arc
//               length, eased), looking at a point or a transform track
//   lines       subtitles / dialogue lines {time, duration, speaker, text,
//               voice cue, face}: fired at their start (the game plays the
//               voice on the audio stream and drives the face), shown while
//               active; r3d_seq_add_dialogue builds them from a dialogue script
//   anims       character clips {time, target, clip, loop, speed, blend}:
//               fired at their start; r3d_seq_anim_at gives the clip and its
//               time at any playhead (scrubbing, export)
//   moves       move-to markers {time, duration, target, to, face, ease}
//   blend_in / blend_out: seconds the camera takes to blend from the
//               gameplay camera into the sequence and back out
//               (r3d_seq_camera_weight, r3d_seq_blend_camera)
//
// While a sequence plays the game hands its camera to the sample
// (r3d_seq_apply_camera) and its input to the skip check, then draws the
// letterbox and fade over the frame (r3d_seq_draw_overlay). Files:
// *.vseq.json (cine_seq_json.odin). Guide: docs/CINEMATICS.md.
// ============================================================================

R3D_SEQ_VERSION :: 1
R3D_SEQ_MAX_FIRED :: 64   // events + cues one update can report (more are dropped and counted)
R3D_SEQ_MAX_XFORMS :: 32  // transform tracks per sequence
R3D_SEQ_LETTERBOX_RAMP :: f32(0.6) // seconds the bars take to slide in and out

// Easing from one key to the next. Step jumps half way; Hold keeps the key's
// value until the next key.
R3D_Ease :: enum u8 {
    Linear,
    Smoothstep,
    Quad_In,
    Quad_Out,
    Quad_In_Out,
    Cubic_In,
    Cubic_Out,
    Cubic_In_Out,
    Step,
    Hold,
}

R3D_EASE_NAMES := [R3D_Ease]string{
    .Linear = "linear", .Smoothstep = "smoothstep",
    .Quad_In = "quad_in", .Quad_Out = "quad_out", .Quad_In_Out = "quad_in_out",
    .Cubic_In = "cubic_in", .Cubic_Out = "cubic_out", .Cubic_In_Out = "cubic_in_out",
    .Step = "step", .Hold = "hold",
}

R3D_Seq_Cam_Key :: struct {
    time:   f32,
    eye:    [3]f32,
    target: [3]f32,
    fov:    f32, // vertical, degrees; 0 = carry the previous key's (or the game's own)
    roll:   f32, // degrees
    ease:   R3D_Ease,
}

R3D_Seq_Xform_Key :: struct {
    time:     f32,
    position: [3]f32,
    rotation: R3D_Quat,
    scale:    [3]f32,
    ease:     R3D_Ease,
}

R3D_Seq_Xform_Track :: struct {
    target: string, // node or entity name the game resolves
    keys:   [dynamic]R3D_Seq_Xform_Key,
}

R3D_Seq_Event :: struct {
    time:      f32,
    kind:      string, // free form: "title", "state", "spawn", ...
    name:      string,
    args:      string,
    must_fire: bool, // still fired (skipped = true) when the sequence is skipped: state changes
}

R3D_Seq_Cue :: struct {
    time:     f32,
    cue:      string, // sound name the game knows
    volume:   f32,
    has_pos:  bool,
    position: [3]f32, // 3D source when has_pos
}

R3D_Seq_Fade_Key :: struct {
    time:   f32,
    amount: f32, // 0 clear .. 1 solid colour
    color:  [3]f32,
    ease:   R3D_Ease,
}

R3D_Sequence :: struct {
    name:       string,
    duration:   f32,
    loop:       bool,
    letterbox:  f32, // height of each bar as a fraction of the screen (0..0.5)
    skippable:  bool,
    camera:     [dynamic]R3D_Seq_Cam_Key,
    transforms: [dynamic]R3D_Seq_Xform_Track,
    events:     [dynamic]R3D_Seq_Event,
    cues:       [dynamic]R3D_Seq_Cue,
    fade:       [dynamic]R3D_Seq_Fade_Key,
    // genre Phase 3 tracks (cine_seq_tracks.odin)
    blend_in, blend_out: f32, // seconds blending from / back to the gameplay camera
    rails:      [dynamic]R3D_Seq_Rail,
    lines:      [dynamic]R3D_Seq_Line,
    anims:      [dynamic]R3D_Seq_Anim,
    moves:      [dynamic]R3D_Seq_Move,
}

R3D_Seq_Fire_Kind :: enum u8 { Event, Cue, Line, Anim, Move }

R3D_Seq_Fired :: struct {
    kind:    R3D_Seq_Fire_Kind,
    index:   int, // into seq.events, cues, lines, anims or moves
    event:   ^R3D_Seq_Event, // kind == .Event
    cue:     ^R3D_Seq_Cue,   // kind == .Cue
    line:    ^R3D_Seq_Line,  // kind == .Line
    anim:    ^R3D_Seq_Anim,  // kind == .Anim
    move:    ^R3D_Seq_Move,  // kind == .Move
    skipped: bool, // fired by r3d_seq_skip / a forward seek, not by playback
}

R3D_Seq_Xform_Sample :: struct {
    target:   string,
    position: [3]f32,
    rotation: R3D_Quat,
    scale:    [3]f32,
}

R3D_Seq_Sample :: struct {
    has_camera: bool,
    eye:        [3]f32,
    target:     [3]f32,
    fov_y:      f32, // radians; 0 = keep the game's
    roll:       f32, // radians
    fade:       f32,
    fade_color: [3]f32,
    letterbox:  f32, // bar height fraction now (ramps in and out)
    transforms: []R3D_Seq_Xform_Sample, // into the player; valid until the next sample
    rail:       int, // the rail driving the camera (-1 none)
    line:       R3D_Seq_Line_Sample, // the subtitle on screen
    weight:     f32, // camera blend with the gameplay camera (1 = all sequence)
}

R3D_Seq_Player :: struct {
    seq:      ^R3D_Sequence,
    time:     f32,
    playing:  bool,
    finished: bool,
    skipped:  bool,
    speed:    f32, // 1 = real time
    cycle:    int, // completed loops
    next_event, next_cue: int, // first armed entry
    next_line, next_anim, next_move: int,
    clock_base: f64, // r3d_seq_follow_clock: the external clock's time at the playhead's 0
    dropped:  int, // fires lost to a full buffer (R3D_SEQ_MAX_FIRED)
    fired:    [R3D_SEQ_MAX_FIRED]R3D_Seq_Fired,
    fired_n:  int,
    xforms:   [R3D_SEQ_MAX_XFORMS]R3D_Seq_Xform_Sample,
}

// ---------------------------------------------------------------------------
// Easing
// ---------------------------------------------------------------------------

// t in 0..1 (clamped) to eased 0..1. Every kind maps 0 -> 0 and 1 -> 1 and
// never decreases.
r3d_ease :: proc (kind: R3D_Ease, t: f32) -> f32 {
    x := clamp(t, 0, 1)
    switch kind {
    case .Linear: return x
    case .Smoothstep: return x * x * (3 - 2 * x)
    case .Quad_In: return x * x
    case .Quad_Out: return 1 - (1 - x) * (1 - x)
    case .Quad_In_Out: return x < 0.5 ? 2 * x * x : 1 - 2 * (1 - x) * (1 - x)
    case .Cubic_In: return x * x * x
    case .Cubic_Out: y := 1 - x; return 1 - y * y * y
    case .Cubic_In_Out: y := 1 - x; return x < 0.5 ? 4 * x * x * x : 1 - 4 * y * y * y
    case .Step: return x < 0.5 ? 0 : 1
    case .Hold: return x < 1 ? 0 : 1
    }
    return x
}

r3d_ease_from_name :: proc(name: string) -> (R3D_Ease, bool) {
    for n, k in R3D_EASE_NAMES { if n == name { return k, true } }
    return .Linear, false
}

// ---------------------------------------------------------------------------
// Centripetal Catmull-Rom (Barry-Goldman pyramid, alpha 0.5)
// ---------------------------------------------------------------------------

@(private = "file")
seq_knot :: proc "contextless" (a, b: [3]f32) -> f32 {
    d := b - a
    return math.sqrt(math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z)) // |b - a| ^ 0.5
}

@(private = "file")
seq_blend :: proc "contextless" (a, b: [3]f32, ta, tb, t: f32) -> [3]f32 {
    if tb - ta < 1e-6 { return b } // coincident knots: the points agree
    w := (t - ta) / (tb - ta)
    return a + (b - a) * w
}

// The point at u (0..1) between p1 and p2 with neighbours p0 and p3. Passes
// through p1 at 0 and p2 at 1. Duplicate p0 = p1 (or p3 = p2) at the ends.
r3d_catmull_rom_centripetal :: proc (p0, p1, p2, p3: [3]f32, u: f32) -> [3]f32 {
    t0 := f32(0)
    t1 := t0 + seq_knot(p0, p1)
    t2 := t1 + seq_knot(p1, p2)
    t3 := t2 + seq_knot(p2, p3)
    if t2 - t1 < 1e-6 { return p1 }
    t := t1 + (t2 - t1) * clamp(u, 0, 1)
    a1 := seq_blend(p0, p1, t0, t1, t)
    a2 := seq_blend(p1, p2, t1, t2, t)
    a3 := seq_blend(p2, p3, t2, t3, t)
    b1 := seq_blend(a1, a2, t0, t2, t)
    b2 := seq_blend(a2, a3, t1, t3, t)
    return seq_blend(b1, b2, t1, t2, t)
}

// ---------------------------------------------------------------------------
// Track sampling
// ---------------------------------------------------------------------------

// Segment of a key track at time t: keys i and i+1 and the eased fraction.
// Before the first key: (0, 0, 0); after the last: (n-1, n-1, 0).
@(private = "file")
seq_segment :: proc (keys: []$K, t: f32) -> (i, j: int, u: f32) {
    n := len(keys)
    if n == 0 { return -1, -1, 0 }
    if t <= keys[0].time { return 0, 0, 0 }
    if t >= keys[n - 1].time { return n - 1, n - 1, 0 }
    i = 0
    for i + 1 < n && keys[i + 1].time <= t { i += 1 }
    j = i + 1
    span := keys[j].time - keys[i].time
    raw := span > 0 ? (t - keys[i].time) / span : 1
    return i, j, r3d_ease(keys[i].ease, raw)
}

// The camera at time t (has = false without camera keys).
r3d_seq_camera_at :: proc(seq: ^R3D_Sequence, t: f32) -> (eye, target: [3]f32, fov_deg, roll_deg: f32, has: bool) {
    keys := seq.camera[:]
    n := len(keys)
    if n == 0 { return }
    has = true
    i, j, u := seq_segment(keys, t)
    fov_of :: proc (keys: []R3D_Seq_Cam_Key, i: int) -> f32 {
        for k := i; k >= 0; k -= 1 { if keys[k].fov > 0 { return keys[k].fov } }
        for k := i + 1; k < len(keys); k += 1 { if keys[k].fov > 0 { return keys[k].fov } }
        return 0
    }
    if i == j {
        return keys[i].eye, keys[i].target, fov_of(keys, i), keys[i].roll, true
    }
    p0 := keys[max(i - 1, 0)]
    p3 := keys[min(j + 1, n - 1)]
    eye = r3d_catmull_rom_centripetal(p0.eye, keys[i].eye, keys[j].eye, p3.eye, u)
    target = r3d_catmull_rom_centripetal(p0.target, keys[i].target, keys[j].target, p3.target, u)
    fa, fb := fov_of(keys, i), fov_of(keys, j)
    fov_deg = fa + (fb - fa) * u
    roll_deg = keys[i].roll + (keys[j].roll - keys[i].roll) * u
    return
}

r3d_seq_xform_at :: proc(tr: ^R3D_Seq_Xform_Track, t: f32) -> (s: R3D_Seq_Xform_Sample) {
    s.target, s.rotation, s.scale = tr.target, {0, 0, 0, 1}, {1, 1, 1}
    n := len(tr.keys)
    if n == 0 { return }
    i, j, u := seq_segment(tr.keys[:], t)
    a, b := tr.keys[i], tr.keys[j]
    s.position = a.position + (b.position - a.position) * u
    s.rotation = r3d_quat_slerp(r3d_quat_normalize(a.rotation), r3d_quat_normalize(b.rotation), u)
    s.scale = a.scale + (b.scale - a.scale) * u
    return
}

r3d_seq_fade_at :: proc(seq: ^R3D_Sequence, t: f32) -> (amount: f32, color: [3]f32) {
    n := len(seq.fade)
    if n == 0 { return }
    i, j, u := seq_segment(seq.fade[:], t)
    a, b := seq.fade[i], seq.fade[j]
    return clamp(a.amount + (b.amount - a.amount) * u, 0, 1), a.color + (b.color - a.color) * u
}

// ---------------------------------------------------------------------------
// Sequence lifetime
// ---------------------------------------------------------------------------

// Frees every track and string (strings are owned: the loader and the
// builders clone them).
r3d_seq_destroy :: proc(seq: ^R3D_Sequence) {
    delete(seq.name)
    delete(seq.camera)
    for &tr in seq.transforms { delete(tr.target); delete(tr.keys) }
    delete(seq.transforms)
    for e in seq.events { delete(e.kind); delete(e.name); delete(e.args) }
    delete(seq.events)
    for c in seq.cues { delete(c.cue) }
    delete(seq.cues)
    delete(seq.fade)
    seq_tracks_destroy(seq)
    seq^ = {}
}

// Builders for sequences made in code: they clone strings, so a built
// sequence frees with r3d_seq_destroy like a loaded one. Keep keys in time
// order and run r3d_seq_validate before playing.
r3d_seq_make :: proc(name: string, duration: f32, loop := false, letterbox: f32 = 0, skippable := true) -> R3D_Sequence {
    return {name = strings.clone(name), duration = duration, loop = loop, letterbox = letterbox, skippable = skippable}
}

r3d_seq_add_camera :: proc(seq: ^R3D_Sequence, k: R3D_Seq_Cam_Key) { append(&seq.camera, k) }

r3d_seq_add_fade :: proc(seq: ^R3D_Sequence, time, amount: f32, color: [3]f32 = {}, ease := R3D_Ease.Linear) {
    append(&seq.fade, R3D_Seq_Fade_Key{time = time, amount = amount, color = color, ease = ease})
}

r3d_seq_add_event :: proc(seq: ^R3D_Sequence, time: f32, kind: string, name := "", args := "", must_fire := false) {
    append(&seq.events, R3D_Seq_Event{time = time, kind = strings.clone(kind), name = strings.clone(name), args = strings.clone(args), must_fire = must_fire})
}

r3d_seq_add_cue :: proc(seq: ^R3D_Sequence, time: f32, cue: string, volume: f32 = 1, position: Maybe([3]f32) = nil) {
    c := R3D_Seq_Cue{time = time, cue = strings.clone(cue), volume = volume}
    if pos, ok := position.?; ok { c.position, c.has_pos = pos, true }
    append(&seq.cues, c)
}

// A transform track for target (keys: append R3D_Seq_Xform_Key values;
// rotation {0, 0, 0, 1} and scale {1, 1, 1} for none).
r3d_seq_add_xform_track :: proc(seq: ^R3D_Sequence, target: string) -> ^R3D_Seq_Xform_Track {
    append(&seq.transforms, R3D_Seq_Xform_Track{target = strings.clone(target)})
    return &seq.transforms[len(seq.transforms) - 1]
}

// ---------------------------------------------------------------------------
// Player
// ---------------------------------------------------------------------------

// Start (or restart) seq from the top: every event and cue is armed again.
r3d_seq_play :: proc(p: ^R3D_Seq_Player, seq: ^R3D_Sequence, speed: f32 = 1) {
    p^ = {seq = seq, playing = true, speed = max(speed, 0)}
}

r3d_seq_pause :: proc "contextless" (p: ^R3D_Seq_Player) { if !p.finished { p.playing = false } }
r3d_seq_resume :: proc "contextless" (p: ^R3D_Seq_Player) { if p.seq != nil && !p.finished { p.playing = true } }
r3d_seq_is_done :: proc "contextless" (p: ^R3D_Seq_Player) -> bool { return p.seq == nil || p.finished }

@(private = "file")
seq_emit :: proc(p: ^R3D_Seq_Player, f: R3D_Seq_Fired) {
    if p.fired_n >= len(p.fired) { p.dropped += 1; return }
    p.fired[p.fired_n] = f
    p.fired_n += 1
}

// Fire every armed event, cue, line, clip and move up to time t in time
// order (on a tie: events, cues, lines, clips, moves). skip_mode: only
// must_fire events, flagged skipped; nothing else (no cue or voice plays).
@(private = "file")
seq_fire_upto :: proc(p: ^R3D_Seq_Player, t: f32, skip_mode := false) {
    s := p.seq
    for {
        best := -1
        bt := max(f32)
        times := [5]f32{max(f32), max(f32), max(f32), max(f32), max(f32)}
        if p.next_event < len(s.events) { times[0] = s.events[p.next_event].time }
        if p.next_cue < len(s.cues) { times[1] = s.cues[p.next_cue].time }
        if p.next_line < len(s.lines) { times[2] = s.lines[p.next_line].time }
        if p.next_anim < len(s.anims) { times[3] = s.anims[p.next_anim].time }
        if p.next_move < len(s.moves) { times[4] = s.moves[p.next_move].time }
        for x, k in times { if x <= t && x < bt { best, bt = k, x } }
        switch best {
        case -1: return
        case 0:
            e := &s.events[p.next_event]
            if !skip_mode || e.must_fire { seq_emit(p, {kind = .Event, index = p.next_event, event = e, skipped = skip_mode}) }
            p.next_event += 1
        case 1:
            if !skip_mode { seq_emit(p, {kind = .Cue, index = p.next_cue, cue = &s.cues[p.next_cue]}) }
            p.next_cue += 1
        case 2:
            if !skip_mode { seq_emit(p, {kind = .Line, index = p.next_line, line = &s.lines[p.next_line]}) }
            p.next_line += 1
        case 3:
            if !skip_mode { seq_emit(p, {kind = .Anim, index = p.next_anim, anim = &s.anims[p.next_anim]}) }
            p.next_anim += 1
        case 4:
            if !skip_mode { seq_emit(p, {kind = .Move, index = p.next_move, move = &s.moves[p.next_move]}) }
            p.next_move += 1
        }
    }
}

// Advance by dt (seconds, times speed). Returns what fired this step in time
// order, in the player's buffer (valid until the next call). A looping
// sequence wraps; a one-shot one stops at its end and is done.
r3d_seq_update :: proc(p: ^R3D_Seq_Player, dt: f32) -> []R3D_Seq_Fired {
    p.fired_n = 0
    if p.seq == nil || !p.playing || p.finished { return nil }
    s := p.seq
    t := p.time + max(dt, 0) * p.speed
    for guard := 0; ; guard += 1 {
        if t < s.duration {
            seq_fire_upto(p, t)
            p.time = t
            break
        }
        seq_fire_upto(p, s.duration)
        if !s.loop || s.duration <= 0 || guard > 1000 {
            p.time = s.duration
            p.finished, p.playing = true, false
            break
        }
        t -= s.duration
        p.cycle += 1
        p.next_event, p.next_cue = 0, 0
        p.next_line, p.next_anim, p.next_move = 0, 0, 0
    }
    return p.fired[:p.fired_n]
}

// Jump to the end. Events marked must_fire that had not fired yet fire with
// skipped = true; nothing else fires and no cue plays. ok is false (and
// nothing changes) when the sequence is not skippable, unless force.
r3d_seq_skip :: proc(p: ^R3D_Seq_Player, force := false) -> (fired: []R3D_Seq_Fired, ok: bool) {
    p.fired_n = 0
    if p.seq == nil || p.finished { return nil, true }
    if !p.seq.skippable && !force { return nil, false }
    seq_fire_upto(p, p.seq.duration, skip_mode = true)
    p.time = p.seq.duration
    p.finished, p.skipped, p.playing = true, true, false
    return p.fired[:p.fired_n], true
}

// Move the playhead to t (clamped to 0..duration). Forward over armed
// events: like a skip over that stretch (only must_fire events fire, flagged
// skipped). Backwards: nothing re-fires until r3d_seq_play re-arms.
r3d_seq_seek :: proc(p: ^R3D_Seq_Player, t: f32) -> []R3D_Seq_Fired {
    p.fired_n = 0
    if p.seq == nil { return nil }
    nt := clamp(t, 0, p.seq.duration)
    if nt > p.time { seq_fire_upto(p, nt, skip_mode = true) }
    p.time = nt
    if nt < p.seq.duration && p.finished && !p.skipped { p.finished = false }
    return p.fired[:p.fired_n]
}

// Everything the scene needs at the playhead. Transforms point into the
// player and are valid until the next sample.
r3d_seq_sample :: proc(p: ^R3D_Seq_Player) -> (out: R3D_Seq_Sample) {
    s := p.seq
    if s == nil { return }
    t := p.time
    fov, roll: f32
    out.eye, out.target, fov, roll, out.has_camera = r3d_seq_camera_at(s, t)
    out.fov_y = math.to_radians(fov)
    out.roll = math.to_radians(roll)
    out.fade, out.fade_color = r3d_seq_fade_at(s, t)
    lb := s.letterbox
    if !s.loop && R3D_SEQ_LETTERBOX_RAMP > 0 {
        lb *= clamp(min(t, s.duration - t) / R3D_SEQ_LETTERBOX_RAMP, 0, 1)
    }
    out.letterbox = clamp(lb, 0, 0.5)
    n := min(len(s.transforms), len(p.xforms))
    for i in 0 ..< n { p.xforms[i] = r3d_seq_xform_at(&s.transforms[i], t) }
    out.transforms = p.xforms[:n]
    // a rail drives the camera while it is active (over the camera keys)
    out.rail = -1
    if eye, target, ri, ok := r3d_seq_rail_at(s, t); ok {
        out.eye, out.target, out.has_camera, out.rail = eye, target, true, ri
        if s.rails[ri].fov > 0 { out.fov_y = math.to_radians(s.rails[ri].fov) }
    }
    out.line = r3d_seq_line_at(s, t)
    out.weight = r3d_seq_camera_weight(p)
    return
}

// Hand the camera to the sample: position, yaw and pitch (R3D_Camera
// convention) and the fov when the sequence sets one. Roll is in the sample
// for renderers or games that apply it. False without camera keys.
r3d_seq_apply_camera :: proc (s: R3D_Seq_Sample, cam: ^R3D_Camera) -> bool {
    if !s.has_camera { return false }
    d := s.target - s.eye
    l := math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z)
    cam.position = s.eye
    if l > 1e-6 {
        cam.yaw = math.atan2(d.x, -d.z)
        cam.pitch = math.asin(clamp(d.y / l, -1, 1))
    }
    if s.fov_y > 0 { cam.fov_y = s.fov_y }
    return true
}

// Letterbox bars and the fade over the frame (between ui_hud_begin and
// ui_end, after the scene and before the menu).
r3d_seq_draw_overlay :: proc(ui: ^Ui, s: R3D_Seq_Sample, screen: [2]f32) {
    if s.letterbox > 0 {
        bar := s.letterbox * screen.y
        ui_rect(ui, {0, 0, screen.x, bar}, {0, 0, 0, 255})
        ui_rect(ui, {0, screen.y - bar, screen.x, bar}, {0, 0, 0, 255})
    }
    if s.fade > 0 {
        c := linalg.clamp(s.fade_color, 0, 1) * 255
        ui_rect(ui, {0, 0, screen.x, screen.y}, {u8(c.r), u8(c.g), u8(c.b), u8(clamp(s.fade, 0, 1) * 255 + 0.5)})
    }
    if s.line.active { r3d_seq_draw_subtitle(ui, s, screen) } // over the fade: a line can play on black
}

// ---------------------------------------------------------------------------
// Shot helpers
// ---------------------------------------------------------------------------

// How much of the vertical view the subject fills: establishing and wide
// shots put it small in its surroundings, full shows all of it, medium /
// close / extreme close fill the view with its upper part.
R3D_Shot_Framing :: enum u8 { Establishing, Wide, Full, Medium, Close, Extreme_Close }

R3D_SHOT_FILL := [R3D_Shot_Framing]f32{
    .Establishing = 0.12, .Wide = 0.3, .Full = 0.8, .Medium = 1.7, .Close = 3.2, .Extreme_Close = 6,
}

// Eye and target framing the AABB lo..hi from yaw (R3D_Camera convention:
// 0 looks down -Z) and pitch (degrees above the subject, the camera looks
// down) with a vertical fov in degrees. Fill <= 1 keeps the whole box in the
// view (its bounding sphere fits the fraction); above 1 the view closes in
// on the top of the subject (head and shoulders).
r3d_seq_frame_shot :: proc (lo, hi: [3]f32, framing: R3D_Shot_Framing, yaw_deg, pitch_deg: f32, fov_deg: f32 = 45) -> (eye, target: [3]f32) {
    centre := (lo + hi) * 0.5
    ext := (hi - lo) * 0.5
    radius := max(math.sqrt(ext.x * ext.x + ext.y * ext.y + ext.z * ext.z), 0.01)
    fill := R3D_SHOT_FILL[framing]
    half := math.to_radians(clamp(fov_deg, 1, 170)) * 0.5
    dist: f32
    target = centre
    if fill <= 1 {
        // the sphere's tangent cone spans fill of the half view
        dist = radius / math.sin(math.atan(fill * math.tan(half)))
    } else {
        // the view shows 1/fill of the subject's height (a sphere for flat things)
        height := max(hi.y - lo.y, radius)
        view_h := height / fill
        dist = (view_h * 0.5) / math.tan(half)
        target.y = clamp(hi.y - view_h * 0.45, centre.y, hi.y)
    }
    yaw, pitch := math.to_radians(yaw_deg), math.to_radians(pitch_deg)
    fwd := [3]f32{math.sin(yaw) * math.cos(pitch), -math.sin(pitch), -math.cos(yaw) * math.cos(pitch)}
    eye = target - fwd * dist
    return
}

R3D_Shot_Move :: enum u8 { Static, Dolly_In, Dolly_Out, Orbit_Left, Orbit_Right, Crane_Up, Crane_Down }

// A start and an end camera key for a move from a framed shot. amount:
// dolly = fraction of the distance (0.3 = 30 % closer / farther), orbit =
// degrees around the target's vertical axis, crane = metres up or down (the
// camera keeps looking at the target).
r3d_seq_shot_move :: proc (eye, target: [3]f32, move: R3D_Shot_Move, amount: f32, t0, t1: f32, fov_deg: f32 = 0, ease := R3D_Ease.Smoothstep) -> (a, b: R3D_Seq_Cam_Key) {
    a = {time = t0, eye = eye, target = target, fov = fov_deg, ease = ease}
    b = {time = t1, eye = eye, target = target, fov = fov_deg, ease = ease}
    off := eye - target
    switch move {
    case .Static:
    case .Dolly_In: b.eye = target + off * (1 - clamp(amount, 0, 0.95))
    case .Dolly_Out: b.eye = target + off * (1 + max(amount, 0))
    case .Orbit_Left, .Orbit_Right:
        ang := math.to_radians(amount) * (move == .Orbit_Left ? -1 : 1)
        c, s := math.cos(ang), math.sin(ang)
        b.eye = target + {off.x * c - off.z * s, off.y, off.x * s + off.z * c}
    case .Crane_Up: b.eye = eye + {0, amount, 0}
    case .Crane_Down: b.eye = eye - {0, amount, 0}
    }
    return
}
