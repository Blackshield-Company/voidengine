package voidengine

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:unicode/utf8"

// ============================================================================
// cine_seq_tracks: the sequencer's genre Phase 3 tracks (CIN), on the same
// player, sample and firing rules as cine_seq.odin.
//
//   rails   R3D_Seq_Rail: from `time` to `end` the eye rides a centripetal
//           Catmull-Rom spline through `points` at constant speed (the
//           spline re-parametrised by arc length, then eased), looking at
//           `look_at` or at the position of the transform track `look_track`
//           (plus `look_offset`). Over the camera keys while active.
//   lines   R3D_Seq_Line: a subtitle / dialogue line: speaker, text, a voice
//           cue the game plays on its audio stream, and the face that speaks
//           (the game drives lip-sync from the text and the voice). Fired
//           once at its start, on screen until time + duration.
//           r3d_seq_add_dialogue lays the lines of a dialogue script label
//           (dialogue.odin) on the timeline, timed from their length.
//   anims   R3D_Seq_Anim: a clip on a character from `time` (loop, speed,
//           blend in). Fired at its start; r3d_seq_anim_at gives the clip,
//           its local time and the blend from the clip before at any time,
//           so scrubbing and offline export give the same pose.
//   moves   R3D_Seq_Move: a move-to marker: the target goes from where the
//           previous move left it (or `from`) to `to`, facing `face`.
//   blend   blend_in / blend_out: the camera's weight from the gameplay
//           camera into the sequence and back (r3d_seq_camera_weight,
//           r3d_seq_blend_camera).
//
// Clock: r3d_seq_follow_clock drives the playhead from an external clock
// (the audio stream's: audio_stream_time), so cues and voices stay on the
// sound; r3d_seq_cue_frame gives the stream frame a cue starts on. Export:
// r3d_seq_export renders a sequence offline at a fixed frame rate through a
// callback and encodes it to the engine's .vev video (video.odin).
// ============================================================================

R3D_Seq_Rail :: struct {
    time, end:   f32,
    points:      [dynamic][3]f32,
    look_at:     [3]f32,
    look_track:  string, // a transform track's target name ("" = look_at)
    look_offset: [3]f32,
    fov:         f32,    // degrees, 0 = keep
    ease:        R3D_Ease,
}

R3D_Seq_Line :: struct {
    time, duration: f32,
    speaker:  string,
    text:     string,
    voice:    string, // cue the game plays for the line ("" = none)
    face:     string, // who speaks (the game drives that face)
}

R3D_Seq_Line_Sample :: struct {
    active:   bool,
    index:    int,
    speaker, text, voice, face: string,
    elapsed:  f32, // seconds into the line
    progress: f32, // 0..1
}

R3D_Seq_Anim :: struct {
    time:   f32,
    target: string,
    clip:   string,
    loop:   bool,
    speed:  f32,
    blend:  f32, // seconds of crossfade from the clip before
}

R3D_Seq_Move :: struct {
    time, duration: f32,
    target:   string,
    from:     [3]f32,
    has_from: bool,
    to:       [3]f32,
    face:     f32, // yaw in degrees at the end (R3D_Camera convention)
    ease:     R3D_Ease,
}

seq_tracks_destroy :: proc(seq: ^R3D_Sequence) {
    for &r in seq.rails { delete(r.points); delete(r.look_track) }
    delete(seq.rails)
    for l in seq.lines { delete(l.speaker); delete(l.text); delete(l.voice); delete(l.face) }
    delete(seq.lines)
    for a in seq.anims { delete(a.target); delete(a.clip) }
    delete(seq.anims)
    for m in seq.moves { delete(m.target) }
    delete(seq.moves)
}

// ---------------------------------------------------------------------------
// Builders (they clone strings)
// ---------------------------------------------------------------------------

r3d_seq_add_rail :: proc(seq: ^R3D_Sequence, time, end: f32, points: [][3]f32, look_at: [3]f32 = {}, look_track := "", look_offset: [3]f32 = {}, fov: f32 = 0, ease := R3D_Ease.Smoothstep) -> ^R3D_Seq_Rail {
    r := R3D_Seq_Rail{time = time, end = end, look_at = look_at, look_track = strings.clone(look_track), look_offset = look_offset, fov = fov, ease = ease}
    append(&r.points, ..points)
    append(&seq.rails, r)
    return &seq.rails[len(seq.rails) - 1]
}

r3d_seq_add_line :: proc(seq: ^R3D_Sequence, time, duration: f32, speaker, text: string, voice := "", face := "") {
    append(&seq.lines, R3D_Seq_Line{time = time, duration = duration, speaker = strings.clone(speaker), text = strings.clone(text), voice = strings.clone(voice), face = strings.clone(face)})
}

r3d_seq_add_anim :: proc(seq: ^R3D_Sequence, time: f32, target, clip: string, loop := true, speed: f32 = 1, blend: f32 = 0.25) {
    append(&seq.anims, R3D_Seq_Anim{time = time, target = strings.clone(target), clip = strings.clone(clip), loop = loop, speed = speed, blend = blend})
}

r3d_seq_add_move :: proc(seq: ^R3D_Sequence, time, duration: f32, target: string, to: [3]f32, face: f32 = 0, from: Maybe([3]f32) = nil, ease := R3D_Ease.Smoothstep) {
    m := R3D_Seq_Move{time = time, duration = duration, target = strings.clone(target), to = to, face = face, ease = ease}
    if f, ok := from.?; ok { m.from, m.has_from = f, true }
    append(&seq.moves, m)
}

// How long a line stays up: a reading time from its length (cps characters
// a second) with a floor.
r3d_seq_line_seconds :: proc(text: string, cps: f32 = 15, min_s: f32 = 1.4) -> f32 {
    return max(f32(utf8.rune_count_in_string(text)) / max(cps, 1) + 0.6, min_s)
}

// Lay the spoken lines of a dialogue script from `label` on the timeline,
// starting at `start`, one after another with `gap` seconds between, timed
// by r3d_seq_line_seconds. Choices end it (a cutscene does not branch); the
// script's `cmd voice NAME` before a line names that line's voice cue.
// Each line's face is its speaker. Returns the time after the last line.
r3d_seq_add_dialogue :: proc(seq: ^R3D_Sequence, script: ^Dialogue_Script, label: string, start: f32, cps: f32 = 15, gap: f32 = 0.35) -> (end: f32, lines: int) {
    r: Dialogue_Runner
    defer dialogue_runner_destroy(&r)
    end = start
    if !dialogue_start(&r, script, label) { return }
    for guard := 0; r.state == .Line && guard < 1000; guard += 1 {
        voice := ""
        for c in dialogue_take_cmds(&r) {
            if strings.has_prefix(c, "voice ") { voice = strings.trim_space(c[6:]) }
        }
        d := r3d_seq_line_seconds(r.text, cps)
        r3d_seq_add_line(seq, end, d, r.speaker, r.text, voice, r.speaker)
        end += d + gap
        lines += 1
        if !dialogue_advance(&r) { dialogue_advance(&r) } // the first press only completes the typewriter
    }
    end -= gap
    return
}

// ---------------------------------------------------------------------------
// Sampling
// ---------------------------------------------------------------------------

@(private = "file")
rail_point :: proc(pts: [][3]f32, seg: int, u: f32) -> [3]f32 {
    n := len(pts)
    p0 := pts[max(seg - 1, 0)]
    p1 := pts[seg]
    p2 := pts[min(seg + 1, n - 1)]
    p3 := pts[min(seg + 2, n - 1)]
    return r3d_catmull_rom_centripetal(p0, p1, p2, p3, u)
}

R3D_RAIL_STEPS :: 24 // samples per segment for the arc length table

// The point at fraction s (0..1) of the rail's arc length: equal steps of s
// move equal distances along the curve (constant speed).
r3d_rail_point_at :: proc(pts: [][3]f32, s: f32) -> [3]f32 {
    n := len(pts)
    if n == 0 { return {} }
    if n == 1 { return pts[0] }
    segs := n - 1
    total := f32(0)
    lens := make([]f32, segs * R3D_RAIL_STEPS, context.temp_allocator)
    prev := pts[0]
    for sg in 0 ..< segs {
        for k in 1 ..= R3D_RAIL_STEPS {
            q := rail_point(pts, sg, f32(k) / R3D_RAIL_STEPS)
            total += linalg.length(q - prev)
            lens[sg * R3D_RAIL_STEPS + k - 1] = total
            prev = q
        }
    }
    if total < 1e-6 { return pts[0] }
    want := clamp(s, 0, 1) * total
    lo := f32(0)
    for d, i in lens {
        if d >= want {
            sg, k := i / R3D_RAIL_STEPS, i % R3D_RAIL_STEPS
            f := d > lo ? (want - lo) / (d - lo) : 0
            return rail_point(pts, sg, (f32(k) + f) / R3D_RAIL_STEPS)
        }
        lo = d
    }
    return pts[n - 1]
}

// The rail active at t (the last one that started), its eye and target.
r3d_seq_rail_at :: proc(seq: ^R3D_Sequence, t: f32) -> (eye, target: [3]f32, index: int, ok: bool) {
    index = -1
    for &r, i in seq.rails {
        if t < r.time || t > r.end || len(r.points) == 0 { continue }
        index = i
    }
    if index < 0 { return }
    r := &seq.rails[index]
    span := r.end - r.time
    u := span > 0 ? r3d_ease(r.ease, (t - r.time) / span) : 1
    eye = r3d_rail_point_at(r.points[:], u)
    target = r.look_at
    if len(r.look_track) > 0 {
        for &tr in seq.transforms {
            if tr.target == r.look_track { target = r3d_seq_xform_at(&tr, t).position; break }
        }
    }
    target += r.look_offset
    ok = true
    return
}

r3d_seq_line_at :: proc(seq: ^R3D_Sequence, t: f32) -> (s: R3D_Seq_Line_Sample) {
    s.index = -1
    for &l, i in seq.lines {
        if t >= l.time && t < l.time + l.duration {
            s = {active = true, index = i, speaker = l.speaker, text = l.text, voice = l.voice, face = l.face,
                 elapsed = t - l.time, progress = l.duration > 0 ? (t - l.time) / l.duration : 1}
        }
    }
    return
}

R3D_Seq_Anim_Sample :: struct {
    has:        bool,
    clip:       string,
    time:       f32, // the clip's local time (speed applied; the game wraps or clamps by loop)
    loop:       bool,
    prev_clip:  string, // "" = none
    prev_time:  f32,
    prev_loop:  bool,
    weight:     f32, // of clip over prev_clip (1 = clip alone)
}

// The clip a target plays at t and the crossfade from the one before: the
// same answer at any playhead, so a scrubbed or exported frame matches.
r3d_seq_anim_at :: proc(seq: ^R3D_Sequence, target: string, t: f32) -> (s: R3D_Seq_Anim_Sample) {
    cur, prev := -1, -1
    for &a, i in seq.anims {
        if a.target != target || a.time > t { continue }
        prev, cur = cur, i
    }
    if cur < 0 { return }
    a := &seq.anims[cur]
    s.has, s.clip, s.loop = true, a.clip, a.loop
    s.time = (t - a.time) * (a.speed > 0 ? a.speed : 1)
    s.weight = 1
    if prev >= 0 && a.blend > 0 && t - a.time < a.blend {
        b := &seq.anims[prev]
        s.prev_clip, s.prev_loop = b.clip, b.loop
        s.prev_time = (t - b.time) * (b.speed > 0 ? b.speed : 1)
        s.weight = r3d_ease(.Smoothstep, (t - a.time) / a.blend)
    }
    return
}

// Where a moved target is at t: false when no move of it has started. The
// first move without `from` starts at `start` (the game's own position).
r3d_seq_move_at :: proc(seq: ^R3D_Sequence, target: string, t: f32, start: [3]f32) -> (pos: [3]f32, face: f32, moving, ok: bool) {
    here := start
    for &m in seq.moves {
        if m.target != target { continue }
        if m.time > t { break }
        from := m.has_from ? m.from : here
        k := m.duration > 0 ? clamp((t - m.time) / m.duration, 0, 1) : 1
        pos = linalg.lerp(from, m.to, r3d_ease(m.ease, k))
        face = m.face
        moving = k < 1
        here = m.to
        ok = true
    }
    return
}

// ---------------------------------------------------------------------------
// Camera blend
// ---------------------------------------------------------------------------

// The sequence's share of the camera now: ramps 0 -> 1 over blend_in from
// the start and 1 -> 0 over blend_out before the end (1 without blends; 0
// once done or skipped).
r3d_seq_camera_weight :: proc(p: ^R3D_Seq_Player) -> f32 {
    s := p.seq
    if s == nil || (p.finished && (p.skipped || s.blend_out <= 0)) { return 0 }
    w := f32(1)
    if s.blend_in > 0 { w = min(w, p.time / s.blend_in) }
    if s.blend_out > 0 && !s.loop { w = min(w, (s.duration - p.time) / s.blend_out) }
    return r3d_ease(.Smoothstep, clamp(w, 0, 1))
}

// The camera between the game's and the sequence's by weight w: position
// lerped, direction turned the short way (yaw and pitch), fov lerped.
r3d_seq_blend_camera :: proc(game: R3D_Camera, s: R3D_Seq_Sample, w: f32, out: ^R3D_Camera) {
    out^ = game
    if !s.has_camera || w <= 0 { return }
    seq_cam := game
    r3d_seq_apply_camera(s, &seq_cam)
    k := clamp(w, 0, 1)
    out.position = linalg.lerp(game.position, seq_cam.position, k)
    dy := math.mod(seq_cam.yaw - game.yaw + 3 * math.PI, 2 * math.PI) - math.PI
    out.yaw = game.yaw + dy * k
    out.pitch = math.lerp(game.pitch, seq_cam.pitch, k)
    out.fov_y = math.lerp(game.fov_y, seq_cam.fov_y, k)
}

// ---------------------------------------------------------------------------
// Clock and cues on the audio stream
// ---------------------------------------------------------------------------

// Start following an external clock (seconds, e.g. audio_stream_time): the
// playhead's 0 is the clock now.
r3d_seq_follow_clock :: proc(p: ^R3D_Seq_Player, clock_now: f64) { p.clock_base = clock_now - f64(p.time) }

// Advance to where the external clock says (fires what it crossed, like
// r3d_seq_update): a hitch or a fast audio device never drifts the picture
// from the sound. A clock that went back holds the playhead.
r3d_seq_update_clock :: proc(p: ^R3D_Seq_Player, clock_now: f64) -> []R3D_Seq_Fired {
    want := f32(clock_now - p.clock_base)
    speed := p.speed
    p.speed = 1
    defer p.speed = speed
    return r3d_seq_update(p, max(want - p.time, 0))
}

// The stream frame a cue (or a line's voice) at sequence time t starts on,
// for audio_stream_play's `at`: sample exact on the stream clock.
r3d_seq_cue_frame :: proc(p: ^R3D_Seq_Player, t: f32, rate: int) -> u64 {
    return u64(max((p.clock_base + f64(t)) * f64(rate) + 0.5, 0))
}

// ---------------------------------------------------------------------------
// Subtitles
// ---------------------------------------------------------------------------

// The line on screen: a speaker name over the text, centred in the bottom
// letterbox bar (or near the bottom without one), wrapped to 70 % of the width.
r3d_seq_draw_subtitle :: proc(ui: ^Ui, s: R3D_Seq_Sample, screen: [2]f32) {
    l := s.line
    if !l.active { return }
    k := screen.y / 720
    scale := 1.55 * k
    // fade in and out over 0.15 s
    a := clamp(min(l.elapsed, (l.elapsed / max(l.progress, 1e-4)) - l.elapsed) / 0.15, 0, 1)
    if l.progress <= 0 { a = 0 }
    words := strings.fields(l.text, context.temp_allocator)
    lines := make([dynamic]string, context.temp_allocator)
    cur := ""
    for w in words {
        try := len(cur) == 0 ? w : strings.concatenate({cur, " ", w}, context.temp_allocator)
        if len(cur) > 0 && ui_text_size(ui, try, scale).x > screen.x * 0.7 { append(&lines, cur); cur = w } else { cur = try }
    }
    if len(cur) > 0 { append(&lines, cur) }
    lh := ui_text_size(ui, "Ag", scale).y + 4 * k
    bar := s.letterbox * screen.y
    total := f32(len(lines)) * lh + (len(l.speaker) > 0 ? lh : 0)
    y := bar > total + 8 * k ? screen.y - bar + (bar - total) / 2 : screen.y - total - 40 * k
    shade := Ui_Color{0, 0, 0, u8(200 * a)}
    if len(l.speaker) > 0 {
        sz := ui_text_size(ui, l.speaker, scale * 0.9)
        ui_text_scaled(ui, (screen.x - sz.x) / 2, y, l.speaker, {255, 205, 120, u8(255 * a)}, scale * 0.9, shade)
        y += lh
    }
    for t in lines {
        sz := ui_text_size(ui, t, scale)
        ui_text_scaled(ui, (screen.x - sz.x) / 2, y, t, {245, 245, 245, u8(255 * a)}, scale, shade)
        y += lh
    }
}

// ---------------------------------------------------------------------------
// Validation of the Phase 3 tracks (called by r3d_seq_validate)
// ---------------------------------------------------------------------------

seq_tracks_validate :: proc(seq: ^R3D_Sequence) -> string {
    d := seq.duration
    in_range :: proc(t, d: f32) -> bool { return t >= 0 && t <= d }
    if !(seq.blend_in >= 0 && seq.blend_out >= 0 && seq.blend_in + seq.blend_out <= d) {
        return fmt.tprintf("blend_in + blend_out (%v + %v) must fit in the duration (%v)", seq.blend_in, seq.blend_out, d)
    }
    for &r, i in seq.rails {
        if !in_range(r.time, d) { return fmt.tprintf("rails[%d].time: %v is outside the sequence (0..%v)", i, r.time, d) }
        if !(r.end > r.time && r.end <= d) { return fmt.tprintf("rails[%d].end: %v must be after time (%v) and inside the sequence", i, r.end, r.time) }
        if len(r.points) < 2 { return fmt.tprintf("rails[%d].points: a rail needs at least 2 points (got %d)", i, len(r.points)) }
        if i > 0 && r.time < seq.rails[i - 1].time { return fmt.tprintf("rails[%d].time: out of order (%v after %v)", i, r.time, seq.rails[i - 1].time) }
        if len(r.look_track) > 0 {
            found := false
            for &tr in seq.transforms { if tr.target == r.look_track { found = true } }
            if !found { return fmt.tprintf("rails[%d].look_track: no transform track %q", i, r.look_track) }
        }
        if r.fov < 0 || r.fov >= 180 { return fmt.tprintf("rails[%d].fov: %v degrees is not a field of view", i, r.fov) }
    }
    for l, i in seq.lines {
        if !in_range(l.time, d) { return fmt.tprintf("lines[%d].time: %v is outside the sequence (0..%v)", i, l.time, d) }
        if i > 0 && l.time < seq.lines[i - 1].time { return fmt.tprintf("lines[%d].time: out of order (%v after %v)", i, l.time, seq.lines[i - 1].time) }
        if !(l.duration > 0) || l.time + l.duration > d + 1e-4 { return fmt.tprintf("lines[%d].duration: %v must be above 0 and end inside the sequence", i, l.duration) }
        if len(l.text) == 0 { return fmt.tprintf("lines[%d].text: empty", i) }
    }
    for a, i in seq.anims {
        if !in_range(a.time, d) { return fmt.tprintf("anims[%d].time: %v is outside the sequence (0..%v)", i, a.time, d) }
        if i > 0 && a.time < seq.anims[i - 1].time { return fmt.tprintf("anims[%d].time: out of order (%v after %v)", i, a.time, seq.anims[i - 1].time) }
        if len(a.target) == 0 || len(a.clip) == 0 { return fmt.tprintf("anims[%d]: target and clip are required", i) }
        if a.speed < 0 || a.blend < 0 { return fmt.tprintf("anims[%d]: speed and blend must be 0 or more", i) }
    }
    for m, i in seq.moves {
        if !in_range(m.time, d) { return fmt.tprintf("moves[%d].time: %v is outside the sequence (0..%v)", i, m.time, d) }
        if i > 0 && m.time < seq.moves[i - 1].time { return fmt.tprintf("moves[%d].time: out of order (%v after %v)", i, m.time, seq.moves[i - 1].time) }
        if len(m.target) == 0 { return fmt.tprintf("moves[%d].target: empty", i) }
        if m.duration < 0 || m.time + m.duration > d + 1e-4 { return fmt.tprintf("moves[%d].duration: %v must be 0 or more and end inside the sequence", i, m.duration) }
    }
    return ""
}

// ---------------------------------------------------------------------------
// Export: a sequence baked to the engine's .vev video
// ---------------------------------------------------------------------------

// Renders one frame of the sequence at time t into rgba (width x height x 4,
// top row first) and returns false to stop.
R3D_Seq_Render_Proc :: #type proc(user: rawptr, p: ^R3D_Seq_Player, s: R3D_Seq_Sample, rgba: []u8) -> bool

R3D_Seq_Export_Stats :: struct {
    frames:  int,
    bytes:   int,
    fired:   int, // events, cues, lines, clips and moves fired during the bake
    seconds: f32,
}

// Play seq from its start at exactly 1 / fps per frame (no real time: the
// bake is the same on any machine), call render for each frame, encode the
// frames (and pcm, when given: the mixed soundtrack at AUDIO_SYNTH_RATE) to
// .vev bytes (allocator). The player's fired lists go to on_fired so the
// game can drive its scene the way playback does.
r3d_seq_export :: proc(seq: ^R3D_Sequence, width, height: int, fps: u32, render: R3D_Seq_Render_Proc, user: rawptr,
                       on_fired: proc(user: rawptr, f: []R3D_Seq_Fired) = nil, pcm: []i16 = nil, key_interval := 30,
                       allocator := context.allocator) -> (data: []u8, st: R3D_Seq_Export_Stats) {
    enc: Video_Encoder
    video_encoder_init(&enc, width, height, fps, 1, key_interval)
    defer video_encoder_destroy(&enc)
    rgba := make([]u8, width * height * 4)
    defer delete(rgba)
    p: R3D_Seq_Player
    r3d_seq_play(&p, seq)
    dt := 1 / f32(max(fps, 1))
    fired := r3d_seq_update(&p, 0) // what fires at 0
    for {
        st.fired += len(fired)
        if on_fired != nil && len(fired) > 0 { on_fired(user, fired) }
        s := r3d_seq_sample(&p)
        if !render(user, &p, s, rgba) { break }
        video_encoder_frame(&enc, rgba)
        st.frames += 1
        if r3d_seq_is_done(&p) || st.frames > 60 * 60 * 30 { break }
        fired = r3d_seq_update(&p, dt)
    }
    if len(pcm) > 0 { video_encoder_audio(&enc, pcm) }
    data = video_encoder_finish(&enc, allocator)
    st.bytes = len(data)
    st.seconds = f32(st.frames) * dt
    return
}
