package voidengine

// ============================================================================
// rhythm: timing for rhythm games on the audio clock.
//
//   Tempo:   beats from a BPM and an offset, with tempo changes on beats
//            (rhythm_beat_time / rhythm_time_beat; bars from a meter).
//   Charts:  notes on beats in lanes, from JSON (rhythm_chart_parse).
//   Clock:   song time read from the Audio_Stream (the samples mixed, not
//            wall time), less the output latency and the player's audio
//            offset; input events mapped onto it by their SDL timestamps
//            (rhythm_song_time_at), so a press is judged at the moment it
//            happened, not at the frame it was read.
//   Judging: windows for perfect / great / good, a miss when a note passes
//            the last window, holds (release before the end drops the tail),
//            scoring with combo, accuracy and a grade.
//   Calibration: tap along to a click; the median of the tap offsets is the
//            audio offset (heard click) or the video offset (seen flash),
//            stored in Game_Settings (audio_offset_ms / video_offset_ms).
//
// Everything here is pure (no device): a virtual Audio_Stream gives the same
// times headless, so a whole chart can be played and judged in a test.
// ============================================================================

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import SDL "vendor:sdl2"

RHYTHM_MAX_LANES :: 8

Rhythm_Tempo :: struct {
    beat: f64, // where this tempo starts
    bpm:  f64,
}

Rhythm_Note :: struct {
    beat: f64,
    lane: int,
    len:  f64, // beats held (0: a tap)
    time: f64, // seconds (rhythm_chart_bake)
    end:  f64, // seconds the hold ends (= time for taps)
}

Rhythm_Chart :: struct {
    title:   string,
    song:    string, // the source / sound the chart plays over (free text)
    bpm:     f64,
    offset:  f64, // seconds from the start of the song to beat 0
    lanes:   int,
    meter:   int, // beats per bar (4)
    tempo:   [dynamic]Rhythm_Tempo, // sorted; tempo[0] is {0, bpm}
    notes:   [dynamic]Rhythm_Note,  // sorted by time
    length:  f64, // seconds (the last note's end plus a bar, unless given)
}

rhythm_chart_destroy :: proc(c: ^Rhythm_Chart) {
    delete(c.title)
    delete(c.song)
    delete(c.tempo)
    delete(c.notes)
    c^ = {}
}

// A chart with a single tempo (add notes with rhythm_chart_note, then bake).
rhythm_chart_make :: proc(bpm: f64, offset: f64 = 0, lanes := 4, meter := 4) -> (c: Rhythm_Chart) {
    c.bpm, c.offset, c.lanes, c.meter = bpm, offset, lanes, meter
    append(&c.tempo, Rhythm_Tempo{0, bpm})
    return
}

rhythm_chart_note :: proc(c: ^Rhythm_Chart, beat: f64, lane: int, len: f64 = 0) {
    append(&c.notes, Rhythm_Note{beat = beat, lane = lane, len = len})
}

// A tempo change at a beat (keeps the map sorted; replaces one on the same beat).
rhythm_chart_tempo :: proc(c: ^Rhythm_Chart, beat: f64, bpm: f64) {
    if beat == 0 { c.bpm = bpm }
    for &t in c.tempo { if t.beat == beat { t.bpm = bpm; return } }
    append(&c.tempo, Rhythm_Tempo{beat, bpm})
    slice.sort_by(c.tempo[:], proc(a, b: Rhythm_Tempo) -> bool { return a.beat < b.beat })
}

// Seconds of a beat (from the start of the song), through the tempo map.
rhythm_beat_time :: proc(c: ^Rhythm_Chart, beat: f64) -> f64 {
    if len(c.tempo) == 0 { return c.offset + beat * 60 / max(c.bpm, 1) }
    t := c.offset
    for i in 0 ..< len(c.tempo) {
        seg := c.tempo[i]
        next := i + 1 < len(c.tempo) ? c.tempo[i + 1].beat : math.INF_F64
        if beat < seg.beat && i == 0 { return t + (beat - seg.beat) * 60 / max(seg.bpm, 1) }
        if beat <= next { return t + (beat - seg.beat) * 60 / max(seg.bpm, 1) }
        t += (next - seg.beat) * 60 / max(seg.bpm, 1)
    }
    return t
}

// The beat at a time (the inverse of rhythm_beat_time).
rhythm_time_beat :: proc(c: ^Rhythm_Chart, time: f64) -> f64 {
    if len(c.tempo) == 0 { return (time - c.offset) * max(c.bpm, 1) / 60 }
    t := c.offset
    for i in 0 ..< len(c.tempo) {
        seg := c.tempo[i]
        spb := 60 / max(seg.bpm, 1)
        if i + 1 >= len(c.tempo) || time < t + (c.tempo[i + 1].beat - seg.beat) * spb {
            return seg.beat + (time - t) / spb
        }
        t += (c.tempo[i + 1].beat - seg.beat) * spb
    }
    return 0
}

// The BPM in force at a beat.
rhythm_bpm_at :: proc(c: ^Rhythm_Chart, beat: f64) -> f64 {
    bpm := c.bpm
    for t in c.tempo { if t.beat <= beat { bpm = t.bpm } }
    return bpm
}

// Sort the notes and give them times (after edits or loading).
rhythm_chart_bake :: proc(c: ^Rhythm_Chart) {
    if c.meter <= 0 { c.meter = 4 }
    if c.lanes <= 0 { c.lanes = 4 }
    if len(c.tempo) == 0 { append(&c.tempo, Rhythm_Tempo{0, c.bpm}) }
    slice.sort_by(c.notes[:], proc(a, b: Rhythm_Note) -> bool { return a.beat < b.beat || (a.beat == b.beat && a.lane < b.lane) })
    last := 0.0
    for &n in c.notes {
        n.time = rhythm_beat_time(c, n.beat)
        n.end = n.len > 0 ? rhythm_beat_time(c, n.beat + n.len) : n.time
        last = max(last, n.end)
    }
    if c.length <= 0 { c.length = last + 4 * 60 / max(rhythm_bpm_at(c, 1e9), 1) }
}

// Parse a chart from JSON (JSON5 is accepted: comments, trailing commas):
//
//   {"title": "Neon Steps", "song": "rhythm_song", "bpm": 120, "offset": 0.5,
//    "lanes": 4, "meter": 4, "length": 40,
//    "tempo": [{"beat": 64, "bpm": 140}],
//    "notes": [{"beat": 0, "lane": 0}, {"beat": 2, "lane": 3, "len": 1}]}
//
// "notes" may also hold [beat, lane] or [beat, lane, len] arrays. The chart
// owns its strings; errs (temp allocator) is empty on success.
rhythm_chart_parse :: proc(text: string) -> (c: Rhythm_Chart, errs: []string) {
    e := make([dynamic]string, context.temp_allocator)
    root, perr := json.parse_string(text, .JSON5, parse_integers = true, allocator = context.temp_allocator)
    if perr != .None {
        append(&e, fmt.tprintf("not valid JSON: %v", perr))
        return c, e[:]
    }
    top, ok := root.(json.Object)
    if !ok { append(&e, "the chart must be one object"); return c, e[:] }
    num :: proc(v: json.Value) -> (f64, bool) {
        #partial switch x in v {
        case json.Integer: return f64(x), true
        case json.Float:   return f64(x), true
        }
        return 0, false
    }
    field :: proc(o: json.Object, k: string, def: f64, e: ^[dynamic]string) -> f64 {
        v, has := o[k]
        if !has { return def }
        f, isnum := num(v)
        if !isnum { append(e, fmt.tprintf("%q: expected a number", k)); return def }
        return f
    }
    if s, isstr := top["title"].(json.String); isstr { c.title = strings.clone(s) }
    if s, isstr := top["song"].(json.String); isstr { c.song = strings.clone(s) }
    c.bpm = field(top, "bpm", 0, &e)
    if c.bpm <= 0 || c.bpm > 1000 { append(&e, "\"bpm\": must be above 0 (and at most 1000)") }
    c.offset = field(top, "offset", 0, &e)
    c.lanes = int(field(top, "lanes", 4, &e))
    if c.lanes < 1 || c.lanes > RHYTHM_MAX_LANES { append(&e, fmt.tprintf("\"lanes\": 1..%d", RHYTHM_MAX_LANES)); c.lanes = clampv(c.lanes, 1, RHYTHM_MAX_LANES) }
    c.meter = int(field(top, "meter", 4, &e))
    c.length = field(top, "length", 0, &e)
    append(&c.tempo, Rhythm_Tempo{0, max(c.bpm, 1)})
    if arr, isarr := top["tempo"].(json.Array); isarr {
        for v, i in arr {
            o, isobj := v.(json.Object)
            if !isobj { append(&e, fmt.tprintf("tempo[%d]: expected {\"beat\", \"bpm\"}", i)); continue }
            b := field(o, "beat", -1, &e)
            bpm := field(o, "bpm", 0, &e)
            if b < 0 || bpm <= 0 { append(&e, fmt.tprintf("tempo[%d]: needs beat >= 0 and bpm > 0", i)); continue }
            rhythm_chart_tempo(&c, b, bpm)
        }
    }
    arr, isarr := top["notes"].(json.Array)
    if !isarr { append(&e, "\"notes\": expected an array") }
    for v, i in arr {
        n: Rhythm_Note
        valid := true
        #partial switch x in v {
        case json.Object:
            n.beat = field(x, "beat", -1, &e)
            n.lane = int(field(x, "lane", -1, &e))
            n.len = field(x, "len", 0, &e)
        case json.Array:
            if len(x) < 2 { valid = false; break }
            b, ok1 := num(x[0])
            l, ok2 := num(x[1])
            n.beat, n.lane = b, int(l)
            valid = ok1 && ok2
            if len(x) > 2 { n.len, _ = num(x[2]) }
        case:
            valid = false
        }
        if !valid || n.beat < 0 || n.len < 0 || n.lane < 0 || n.lane >= c.lanes {
            append(&e, fmt.tprintf("notes[%d]: needs beat >= 0, lane 0..%d and len >= 0", i, c.lanes - 1))
            continue
        }
        append(&c.notes, n)
    }
    rhythm_chart_bake(&c)
    return c, e[:]
}

// A chart back to JSON (temp allocator); rhythm_chart_parse reads it back.
rhythm_chart_json :: proc(c: ^Rhythm_Chart) -> string {
    b := strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&b, "{{\n  \"title\": %q,\n  \"song\": %q,\n  \"bpm\": %v,\n  \"offset\": %v,\n  \"lanes\": %d,\n  \"meter\": %d,\n",
        c.title, c.song, c.bpm, c.offset, c.lanes, c.meter)
    if c.length > 0 { fmt.sbprintf(&b, "  \"length\": %v,\n", c.length) }
    if len(c.tempo) > 1 {
        strings.write_string(&b, "  \"tempo\": [")
        for t, i in c.tempo[1:] { fmt.sbprintf(&b, "%s{{\"beat\": %v, \"bpm\": %v}}", i > 0 ? ", " : "", t.beat, t.bpm) }
        strings.write_string(&b, "],\n")
    }
    strings.write_string(&b, "  \"notes\": [\n")
    for n, i in c.notes {
        if n.len > 0 { fmt.sbprintf(&b, "    [%v, %d, %v]", n.beat, n.lane, n.len) } else { fmt.sbprintf(&b, "    [%v, %d]", n.beat, n.lane) }
        strings.write_string(&b, i + 1 < len(c.notes) ? ",\n" : "\n")
    }
    strings.write_string(&b, "  ]\n}\n")
    return strings.to_string(b)
}

// ---------------------------------------------------------------------------
// The song clock
// ---------------------------------------------------------------------------

// Seconds into a song that started on stream frame start_frame, as heard:
// the stream time less the output buffer (what is still queued) and the
// player's audio offset (ms; positive = the sound reaches them later).
rhythm_song_time :: proc(st: ^Audio_Stream, start_frame: u64, audio_offset_ms: f64) -> f64 {
    return audio_stream_time(st) - f64(start_frame) / f64(max(st.rate, 1)) - rhythm_latency(st) - audio_offset_ms / 1000
}

// The same for an input event's SDL timestamp (ms): when it happened, on
// the song's clock (judge presses with this, not the frame time).
rhythm_song_time_at :: proc(st: ^Audio_Stream, start_frame: u64, event_ms: f64, audio_offset_ms: f64) -> f64 {
    return audio_stream_time_at_ms(st, event_ms) - f64(start_frame) / f64(max(st.rate, 1)) - rhythm_latency(st) - audio_offset_ms / 1000
}

// The output latency the clock accounts for (0 for a virtual stream).
rhythm_latency :: proc(st: ^Audio_Stream) -> f64 {
    return st.attached ? audio_stream_latency(st) : 0
}

// Where to draw: notes are placed at song time + the video offset (ms;
// positive = the screen shows things later, so draw ahead).
rhythm_draw_time :: proc(song_time: f64, video_offset_ms: f64) -> f64 {
    return song_time + video_offset_ms / 1000
}

// ---------------------------------------------------------------------------
// Judging and scoring
// ---------------------------------------------------------------------------

Rhythm_Judgement :: enum u8 { None, Perfect, Great, Good, Miss }

RHYTHM_JUDGEMENT_NAMES := [Rhythm_Judgement]string{.None = "", .Perfect = "PERFECT", .Great = "GREAT", .Good = "GOOD", .Miss = "MISS"}

// Half-widths in seconds: a press within `perfect` of the note is perfect,
// and so on; a press up to `early` before a note that is outside `good`
// counts as a miss of it (no free mashing); a note is missed once the song
// is `good` past it.
Rhythm_Windows :: struct {
    perfect: f64,
    great:   f64,
    good:    f64,
    early:   f64,
}

RHYTHM_WINDOWS_DEFAULT :: Rhythm_Windows{perfect = 0.035, great = 0.070, good = 0.110, early = 0.150}

RHYTHM_POINTS := [Rhythm_Judgement]int{.None = 0, .Perfect = 300, .Great = 200, .Good = 100, .Miss = 0}
RHYTHM_ACCURACY_WEIGHT := [Rhythm_Judgement]f64{.None = 0, .Perfect = 1, .Great = 0.75, .Good = 0.5, .Miss = 0}

// The judgement of a press `delta` seconds from its note (negative = early).
rhythm_judge :: proc "contextless" (w: Rhythm_Windows, delta: f64) -> Rhythm_Judgement {
    d := abs(delta)
    switch {
    case d <= w.perfect: return .Perfect
    case d <= w.great:   return .Great
    case d <= w.good:    return .Good
    case d <= w.early:   return .Miss
    }
    return .None
}

Rhythm_Note_State :: enum u8 { Pending, Hit, Holding, Done, Missed }

Rhythm_Hit :: struct {
    note:      int,
    lane:      int,
    judgement: Rhythm_Judgement,
    delta:     f64, // seconds (press - note); 0 for passed misses
    time:      f64, // song time it was judged at
}

Rhythm_Play :: struct {
    chart:     ^Rhythm_Chart,
    windows:   Rhythm_Windows,
    state:     [dynamic]Rhythm_Note_State,
    next:      [RHYTHM_MAX_LANES]int, // first note per lane not yet judged
    held:      [RHYTHM_MAX_LANES]int, // note being held per lane (-1)
    score:     int,
    combo:     int,
    max_combo: int,
    counts:    [Rhythm_Judgement]int,
    judged:    int,
    weight:    f64,
    delta_sum: f64, // of hits (mean offset: a calibration hint)
    delta_n:   int,
    hits:      [dynamic]Rhythm_Hit, // every judgement in order
    last:      Rhythm_Hit,
    finished:  bool,
}

rhythm_play_init :: proc(p: ^Rhythm_Play, chart: ^Rhythm_Chart, windows := RHYTHM_WINDOWS_DEFAULT) {
    rhythm_play_destroy(p)
    p.chart = chart
    p.windows = windows
    resize(&p.state, len(chart.notes))
    for &s in p.state { s = .Pending }
    for &h in p.held { h = -1 }
    p.last = {note = -1}
    for &n, l in p.next { n = rhythm_lane_next(p, l, 0) }
}

rhythm_play_destroy :: proc(p: ^Rhythm_Play) {
    delete(p.state)
    delete(p.hits)
    p^ = {}
}

@(private = "file")
rhythm_lane_next :: proc(p: ^Rhythm_Play, lane: int, from: int) -> int {
    for i in from ..< len(p.chart.notes) {
        if p.chart.notes[i].lane == lane && p.state[i] == .Pending { return i }
    }
    return len(p.chart.notes)
}

@(private = "file")
rhythm_record :: proc(p: ^Rhythm_Play, note: int, j: Rhythm_Judgement, delta: f64, time: f64) {
    lane := note >= 0 ? p.chart.notes[note].lane : -1
    p.counts[j] += 1
    p.judged += 1
    p.weight += RHYTHM_ACCURACY_WEIGHT[j]
    if j == .Miss {
        p.combo = 0
    } else {
        p.combo += 1
        p.max_combo = max(p.max_combo, p.combo)
        // combo bonus: +1 % a step of 10, up to +50 %
        bonus := min(p.combo / 10, 50)
        p.score += RHYTHM_POINTS[j] * (100 + bonus) / 100
        p.delta_sum += delta
        p.delta_n += 1
    }
    h := Rhythm_Hit{note = note, lane = lane, judgement = j, delta = delta, time = time}
    append(&p.hits, h)
    p.last = h
}

// A lane pressed at song time t. Returns the judgement (None: nothing near).
rhythm_press :: proc(p: ^Rhythm_Play, lane: int, t: f64) -> Rhythm_Judgement {
    if lane < 0 || lane >= RHYTHM_MAX_LANES || p.chart == nil { return .None }
    rhythm_update(p, t)
    i := p.next[lane]
    if i >= len(p.chart.notes) { return .None }
    n := p.chart.notes[i]
    delta := t - n.time
    j := rhythm_judge(p.windows, delta)
    if j == .None { return .None }
    if n.len > 0 && j != .Miss {
        p.state[i] = .Holding
        p.held[lane] = i
    } else {
        p.state[i] = j == .Miss ? .Missed : .Hit
    }
    rhythm_record(p, i, j, delta, t)
    p.next[lane] = rhythm_lane_next(p, lane, i + 1)
    return j
}

// A lane released at t: a hold let go more than `good` before its end is
// dropped (a miss, the combo breaks); otherwise it completes.
rhythm_release :: proc(p: ^Rhythm_Play, lane: int, t: f64) -> Rhythm_Judgement {
    if lane < 0 || lane >= RHYTHM_MAX_LANES { return .None }
    i := p.held[lane]
    if i < 0 { return .None }
    p.held[lane] = -1
    n := p.chart.notes[i]
    if t < n.end - p.windows.good {
        p.state[i] = .Missed
        rhythm_record(p, i, .Miss, t - n.end, t)
        return .Miss
    }
    p.state[i] = .Done
    return .None
}

// Advance to song time t: notes that passed the last window are missed,
// holds held to their end complete. Call every frame.
rhythm_update :: proc(p: ^Rhythm_Play, t: f64) {
    if p.chart == nil { return }
    for lane in 0 ..< min(p.chart.lanes, RHYTHM_MAX_LANES) {
        for p.next[lane] < len(p.chart.notes) {
            i := p.next[lane]
            if t - p.chart.notes[i].time <= p.windows.good { break }
            p.state[i] = .Missed
            rhythm_record(p, i, .Miss, 0, t)
            p.next[lane] = rhythm_lane_next(p, lane, i + 1)
        }
        if h := p.held[lane]; h >= 0 && t >= p.chart.notes[h].end {
            p.state[h] = .Done
            p.held[lane] = -1
        }
    }
    if !p.finished && t >= p.chart.length { p.finished = true }
}

// 0..1: perfect 1, great 0.75, good 0.5, miss 0, over the notes judged.
rhythm_accuracy :: proc(p: ^Rhythm_Play) -> f64 {
    return p.judged > 0 ? p.weight / f64(p.judged) : 1
}

// The mean offset of hits in ms (positive = late): a hint to calibrate.
rhythm_mean_offset_ms :: proc(p: ^Rhythm_Play) -> f64 {
    return p.delta_n > 0 ? p.delta_sum / f64(p.delta_n) * 1000 : 0
}

// S (95 % and no miss), A 90, B 80, C 70, D.
rhythm_grade :: proc(p: ^Rhythm_Play) -> string {
    a := rhythm_accuracy(p)
    switch {
    case a >= 0.95 && p.counts[.Miss] == 0: return "S"
    case a >= 0.90: return "A"
    case a >= 0.80: return "B"
    case a >= 0.70: return "C"
    }
    return "D"
}

// The best possible score of a chart (every note perfect, full combo).
rhythm_max_score :: proc(c: ^Rhythm_Chart) -> (s: int) {
    for i in 1 ..= len(c.notes) { s += RHYTHM_POINTS[.Perfect] * (100 + min(i / 10, 50)) / 100 }
    return
}

// One line for logs and checks.
rhythm_summary :: proc(p: ^Rhythm_Play) -> string {
    return fmt.tprintf("score=%d combo=%d acc=%.4f grade=%s perfect=%d great=%d good=%d miss=%d",
        p.score, p.max_combo, rhythm_accuracy(p), rhythm_grade(p),
        p.counts[.Perfect], p.counts[.Great], p.counts[.Good], p.counts[.Miss])
}

// ---------------------------------------------------------------------------
// Latency calibration
// ---------------------------------------------------------------------------

Rhythm_Calibration_Kind :: enum u8 { Audio, Video }

RHYTHM_CALIBRATION_TAPS :: 16

// Tap along to a steady click (Audio: listen) or flash (Video: watch).
// Each tap's distance to the nearest beat is kept; the median (robust to a
// stray tap) is the offset, in ms.
Rhythm_Calibration :: struct {
    kind:    Rhythm_Calibration_Kind,
    period:  f64, // seconds between clicks
    offsets: [dynamic]f64, // ms
    want:    int, // taps to collect
}

rhythm_calibration_init :: proc(c: ^Rhythm_Calibration, kind: Rhythm_Calibration_Kind, bpm: f64 = 100, taps := RHYTHM_CALIBRATION_TAPS) {
    delete(c.offsets)
    c^ = {kind = kind, period = 60 / max(bpm, 1), want = max(taps, 1)}
}

rhythm_calibration_destroy :: proc(c: ^Rhythm_Calibration) {
    delete(c.offsets)
    c^ = {}
}

// A tap at t seconds of the click track (beat 0 at t = 0). The first beat
// is a lead-in and ignored. Returns this tap's offset in ms.
rhythm_calibration_tap :: proc(c: ^Rhythm_Calibration, t: f64) -> f64 {
    if t < c.period * 0.5 || rhythm_calibration_done(c) { return 0 }
    beat := math.round(t / c.period)
    off := (t - beat * c.period) * 1000
    append(&c.offsets, off)
    return off
}

rhythm_calibration_done :: proc(c: ^Rhythm_Calibration) -> bool { return len(c.offsets) >= c.want }

// The median offset in ms (0 with no taps), rounded to a whole ms.
rhythm_calibration_result :: proc(c: ^Rhythm_Calibration) -> int {
    if len(c.offsets) == 0 { return 0 }
    s := slice.clone(c.offsets[:], context.temp_allocator)
    slice.sort(s)
    m := len(s) % 2 == 1 ? s[len(s) / 2] : (s[len(s) / 2 - 1] + s[len(s) / 2]) / 2
    return int(math.round(m))
}

// The spread of the taps (ms, the median absolute deviation): small means
// the player tapped steadily and the result can be trusted.
rhythm_calibration_spread :: proc(c: ^Rhythm_Calibration) -> f64 {
    if len(c.offsets) < 2 { return 0 }
    m := f64(rhythm_calibration_result(c))
    d := make([]f64, len(c.offsets), context.temp_allocator)
    for o, i in c.offsets { d[i] = abs(o - m) }
    slice.sort(d)
    return d[len(d) / 2]
}

// Store the result in the settings (audio_offset_ms / video_offset_ms,
// clamped to +-500 like the settings file).
rhythm_calibration_apply :: proc(c: ^Rhythm_Calibration, s: ^Game_Settings) {
    v := f32(clampv(rhythm_calibration_result(c), -500, 500))
    switch c.kind {
    case .Audio: s.audio_offset_ms = v
    case .Video: s.video_offset_ms = v
    }
}

// ---------------------------------------------------------------------------
// Generated material: a song with a count-in, a click track, a chart
// ---------------------------------------------------------------------------

// A click track: `beats` clicks at bpm, the first of every `meter` accented
// (higher). Mono 16-bit at AUDIO_SYNTH_RATE. Deterministic.
rhythm_click_samples :: proc(bpm: f64, beats: int, meter := 4, allocator := context.allocator) -> []i16 {
    R :: f64(AUDIO_SYNTH_RATE)
    period := 60 / max(bpm, 1)
    n := int(f64(max(beats, 1)) * period * R)
    out := make([]i16, n, allocator)
    click_len := int(0.03 * R)
    for b in 0 ..< beats {
        start := int(f64(b) * period * R)
        hz := b % max(meter, 1) == 0 ? 1760.0 : 1320.0
        for j in 0 ..< click_len {
            if start + j >= n { break }
            t := f64(j) / R
            v := math.sin(2 * math.PI * hz * t) * math.exp(-t * 160) * min(t / 0.0008, 1)
            out[start + j] = i16(v * 22000)
        }
    }
    return out
}

// The song for a chart: `lead_bars` bars of count-in clicks, then `bars`
// bars of the Synth_Pulse style at bpm. Beat 0 of the chart is the first
// beat after the count-in: offset = lead_bars * meter * 60 / bpm.
rhythm_song_samples :: proc(seed: u32, bpm: f64, bars: int, lead_bars := 1, allocator := context.allocator) -> []i16 {
    lead := rhythm_click_samples(bpm, lead_bars * 4, 4, context.temp_allocator)
    body := audio_music_samples_style(.Synth_Pulse, seed, f32(bpm), bars, context.temp_allocator)
    // a short fade at the very end (the loop is seamless, the song is not)
    out := make([]i16, len(lead) + len(body), allocator)
    copy(out, lead)
    copy(out[len(lead):], body)
    fade := min(AUDIO_SYNTH_RATE / 2, len(body))
    for i in 0 ..< fade {
        k := len(out) - fade + i
        out[k] = i16(f32(out[k]) * f32(fade - i) / f32(fade))
    }
    return out
}

// A chart for rhythm_song_samples(seed, bpm, bars, lead_bars): taps on the
// kick (every beat) and on offbeat eighths, walking across the lanes in
// patterns, a hold now and then, denser in the second half. Deterministic.
rhythm_chart_generate :: proc(seed: u32, bpm: f64, bars: int, lead_bars := 1, lanes := 4) -> (c: Rhythm_Chart) {
    c = rhythm_chart_make(bpm, f64(lead_bars * 4) * 60 / max(bpm, 1), lanes)
    rs := seed * 2654435761 + 4242
    if rs == 0 { rs = 1 }
    PATTERNS := [4][4]int{{0, 1, 2, 3}, {3, 2, 1, 0}, {0, 2, 1, 3}, {1, 0, 3, 2}}
    for bar in 0 ..< bars {
        pat := PATTERNS[(bar + int(seed)) % 4]
        dense := bar >= bars / 2
        for b in 0 ..< 4 {
            beat := f64(bar * 4 + b)
            lane := pat[b] % lanes
            if bar % 4 == 3 && b == 0 && bar + 1 < bars {
                rhythm_chart_note(&c, beat, lane, 1.5) // a hold
                continue
            }
            if bar % 4 == 3 && b == 1 { continue } // inside the hold
            rhythm_chart_note(&c, beat, lane)
            if dense && b % 2 == 1 && rhythm_rand(&rs) > 0.4 {
                rhythm_chart_note(&c, beat + 0.5, (lane + 2) % lanes)
            }
        }
    }
    rhythm_chart_bake(&c)
    return
}

@(private = "file")
rhythm_rand :: proc "contextless" (s: ^u32) -> f32 {
    x := s^
    x ~= x << 13
    x ~= x >> 17
    x ~= x << 5
    s^ = x
    return f32(x & 0xffffff) / f32(0x1000000)
}

// ---------------------------------------------------------------------------
// Input timestamps: when a press happened, not which frame read it
// ---------------------------------------------------------------------------

RHYTHM_INPUT_LOG :: 64

Rhythm_Input_Event :: struct {
    key:   SDL.Scancode,             // .UNKNOWN when not a key
    pad:   SDL.GameControllerButton, // .INVALID when not a pad button
    mouse: u8,                       // 0 when not a mouse button
    down:  bool,
    ms:    f64,                      // SDL ticks (event.timestamp)
}

// The frame's button events with their timestamps: record them from the
// game's event hook (GameAPI.handle_event), read them with
// rhythm_input_stamp when an action is pressed or released, clear the log
// at the end of the frame.
Rhythm_Input_Log :: struct {
    events: [RHYTHM_INPUT_LOG]Rhythm_Input_Event,
    n:      int,
}

rhythm_input_record :: proc(log: ^Rhythm_Input_Log, ev: ^SDL.Event) {
    e := Rhythm_Input_Event{key = .UNKNOWN, pad = .INVALID}
    #partial switch ev.type {
    case .KEYDOWN, .KEYUP:
        if ev.key.repeat != 0 { return }
        e.key, e.down, e.ms = ev.key.keysym.scancode, ev.type == .KEYDOWN, f64(ev.key.timestamp)
    case .CONTROLLERBUTTONDOWN, .CONTROLLERBUTTONUP:
        e.pad, e.down, e.ms = SDL.GameControllerButton(ev.cbutton.button), ev.type == .CONTROLLERBUTTONDOWN, f64(ev.cbutton.timestamp)
    case .MOUSEBUTTONDOWN, .MOUSEBUTTONUP:
        if ev.button.which == SDL.TOUCH_MOUSEID { return }
        e.mouse, e.down, e.ms = ev.button.button, ev.type == .MOUSEBUTTONDOWN, f64(ev.button.timestamp)
    case:
        return
    }
    rhythm_input_push(log, e)
}

rhythm_input_push :: proc(log: ^Rhythm_Input_Log, e: Rhythm_Input_Event) {
    if log.n >= RHYTHM_INPUT_LOG { return }
    log.events[log.n] = e
    log.n += 1
}

rhythm_input_clear :: proc(log: ^Rhythm_Input_Log) { log.n = 0 }

// The timestamp (ms) of the earliest press (down) or release of any binding
// of the action this frame; ok false when no event matched (the press came
// from something without a timestamp: use the frame's time).
rhythm_input_stamp :: proc(log: ^Rhythm_Input_Log, m: ^Input_Action_Map, name: string, down := true) -> (ms: f64, ok: bool) {
    a := input_action_find(m, name)
    if a == nil { return 0, false }
    for i in 0 ..< log.n {
        e := log.events[i]
        if e.down != down { continue }
        hit := false
        if e.key != .UNKNOWN { for k in a.keys[:a.nkeys] { if k == e.key { hit = true } } }
        if e.pad != .INVALID { for b in a.pads[:a.npads] { if b == e.pad { hit = true } } }
        if e.mouse != 0 { for mb in a.mice[:a.nmice] { if u8(mb) == e.mouse { hit = true } } }
        if hit && (!ok || e.ms < ms) { ms, ok = e.ms, true }
    }
    return
}

// Scripted input: hold the action this frame (input_script_hold) and log
// its first binding's press at ms, as the device would.
rhythm_input_script :: proc(log: ^Rhythm_Input_Log, m: ^Input_Action_Map, input: ^InputState, name: string, ms: f64, down := true) -> bool {
    a := input_action_find(m, name)
    if a == nil { return false }
    e := Rhythm_Input_Event{key = .UNKNOWN, pad = .INVALID, down = down, ms = ms}
    switch {
    case a.nkeys > 0: e.key = a.keys[0]
    case a.nmice > 0: e.mouse = u8(a.mice[0])
    case a.npads > 0: e.pad = a.pads[0]
    }
    rhythm_input_push(log, e)
    return down ? input_script_hold(m, input, name) : true
}
