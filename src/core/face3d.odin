package voidengine

// ============================================================================
// face3d — talking faces on blend shapes (morph3d.odin).
//
// A face is driven through eight named shapes (R3D_Face_Shape): jaw_open,
// wide, round, closed (the mouth), blink_l, blink_r, smile, brow_up. Any
// model whose primitive has targets with those names can be driven
// (r3d_face_bind); r3d_face_head_build makes a head that has them.
//
// Layers, summed each frame by r3d_face_eval:
//   - speech: a viseme track from the line's text (r3d_visemes_from_text,
//     one key per letter at the typewriter's rate, digraphs merged, rests at
//     spaces and punctuation; neighbouring visemes crossfade), and/or a
//     lip-sync track from the voice's samples (r3d_lipsync_from_pcm: the
//     loudness opens the jaw, the share of high-band energy picks wide over
//     round). With both, the text picks the mouth shape and the audio gates
//     how far it opens, so the mouth shuts in the voice's pauses.
//   - blinks: deterministic from a seed (2.2 to 5 s apart, 0.2 s long).
//   - an expression (neutral, smile, surprise, stern) crossfaded over a
//     fade time.
// r3d_face_write copies the result into a pose's weights for the bound
// primitive.
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:unicode/utf8"

R3D_Face_Shape :: enum u8 { Jaw_Open, Wide, Round, Closed, Blink_L, Blink_R, Smile, Brow_Up }

R3D_FACE_SHAPE_NAMES := [R3D_Face_Shape]string{
    .Jaw_Open = "jaw_open", .Wide = "wide", .Round = "round", .Closed = "closed",
    .Blink_L = "blink_l", .Blink_R = "blink_r", .Smile = "smile", .Brow_Up = "brow_up",
}

// Mouth shapes for speech. AA: open (a); EE: spread (e, i, y); OO: rounded
// (o, u, w, r); MBP: lips shut (m, b, p); FV: lip to teeth; LTD: tongue
// (l, t, d, n, th, k, g); S: teeth together (s, z, sh, ch, j).
R3D_Viseme :: enum u8 { Rest, AA, EE, OO, MBP, FV, LTD, S }

// Weights of the four mouth shapes {jaw_open, wide, round, closed} per viseme.
R3D_VISEME_MOUTH := [R3D_Viseme][4]f32{
    .Rest = {0, 0, 0, 0},
    .AA   = {0.8, 0.15, 0, 0},
    .EE   = {0.3, 0.75, 0, 0},
    .OO   = {0.35, 0, 0.9, 0},
    .MBP  = {0, 0, 0, 1},
    .FV   = {0.1, 0.3, 0, 0.55},
    .LTD  = {0.4, 0.25, 0, 0},
    .S    = {0.12, 0.6, 0, 0},
}

R3D_Viseme_Key :: struct {
    time:    f32, // seconds (same clock as the line's start)
    viseme:  R3D_Viseme,
}

R3D_VISEME_BLEND :: f32(0.07) // seconds a viseme takes to replace the one before

// Viseme of letter c (lower case) followed by next (0 at the end of a word);
// skip = the next letter is part of the same sound.
r3d_viseme_of :: proc "contextless" (c, next: u8) -> (v: R3D_Viseme, skip: bool) {
    switch c {
    case 't', 's', 'c':
        if next == 'h' { return c == 't' ? .LTD : .S, true }
    case 'p':
        if next == 'h' { return .FV, true }
    case 'o':
        if next == 'o' || next == 'u' { return .OO, true }
    case 'e':
        if next == 'e' { return .EE, true }
    }
    switch c {
    case 'a', 'h':                return .AA, false
    case 'e', 'i', 'y':           return .EE, false
    case 'o', 'u', 'w', 'r', 'q': return .OO, false
    case 'm', 'b', 'p':           return .MBP, false
    case 'f', 'v':                return .FV, false
    case 'l', 't', 'd', 'n', 'k', 'g', 'x': return .LTD, false
    case 's', 'z', 'c', 'j':      return .S, false
    }
    return .Rest, false
}

// Visemes for a line of text revealed at `cps` characters per second from
// `start` (the dialogue typewriter's rate: letter i shows at start + i / cps).
// Appends to keys; the track ends with a rest key after the last letter.
// Returns how many keys were added.
r3d_visemes_from_text :: proc(keys: ^[dynamic]R3D_Viseme_Key, text: string, start: f32, cps: f32 = 15) -> int {
    n0 := len(keys)
    step := 1 / max(cps, 1)
    lower := strings.to_lower(text, context.temp_allocator)
    runes := utf8.string_to_runes(lower, context.temp_allocator)
    last := R3D_Viseme.Rest
    add :: proc(keys: ^[dynamic]R3D_Viseme_Key, t: f32, v: R3D_Viseme, last: ^R3D_Viseme) {
        if v == last^ && len(keys) > 0 { return } // a held sound is one key
        append(keys, R3D_Viseme_Key{time = t, viseme = v})
        last^ = v
    }
    i := 0
    for i < len(runes) {
        t := start + f32(i) * step
        r := runes[i]
        if r >= 'a' && r <= 'z' {
            next: u8 = 0
            if i + 1 < len(runes) && runes[i + 1] >= 'a' && runes[i + 1] <= 'z' { next = u8(runes[i + 1]) }
            v, skip := r3d_viseme_of(u8(r), next)
            // a repeated letter in a word ("ll", "ss") is one sound
            if v == last && i > 0 && runes[i - 1] == r { i += 1; continue }
            if v == last && len(keys) > n0 {
                // the same shape again after another letter: re-key it so it opens again
                append(keys, R3D_Viseme_Key{time = t, viseme = v})
            } else {
                add(keys, t, v, &last)
            }
            i += skip ? 2 : 1
            continue
        }
        // spaces, digits and punctuation: the mouth relaxes
        add(keys, t, .Rest, &last)
        i += 1
    }
    add(keys, start + f32(len(runes)) * step, .Rest, &last)
    return len(keys) - n0
}

// Mouth weights {jaw_open, wide, round, closed} at time t: the key at or
// before t, crossfaded from the one before over R3D_VISEME_BLEND (smoothstep).
r3d_viseme_mouth_at :: proc(keys: []R3D_Viseme_Key, t: f32, blend: f32 = R3D_VISEME_BLEND) -> [4]f32 {
    if len(keys) == 0 || t < keys[0].time { return {} }
    lo, hi := 0, len(keys)
    for hi - lo > 1 {
        mid := (lo + hi) / 2
        if keys[mid].time <= t { lo = mid } else { hi = mid }
    }
    cur := R3D_VISEME_MOUTH[keys[lo].viseme]
    prev := lo > 0 ? R3D_VISEME_MOUTH[keys[lo - 1].viseme] : [4]f32{}
    u := blend > 0 ? clamp((t - keys[lo].time) / blend, 0, 1) : 1
    u = u * u * (3 - 2 * u)
    return prev + (cur - prev) * u
}

// ---------------------------------------------------------------------------
// Lip-sync from audio
// ---------------------------------------------------------------------------

// Mouth weights per analysis frame of a voice clip.
R3D_Lipsync_Track :: struct {
    hop:    f32,             // seconds per frame
    mouth:  [dynamic][4]f32, // {jaw_open, wide, round, closed}
    level:  [dynamic]f32,    // 0..1 loudness (the envelope the jaw follows)
}

r3d_lipsync_destroy :: proc(tr: ^R3D_Lipsync_Track) {
    delete(tr.mouth)
    delete(tr.level)
    tr^ = {}
}

R3D_LIPSYNC_SPLIT_HZ :: f32(1500) // the band split for the bright/dark measure

// Analyse mono 16-bit samples at `rate` into a lip-sync track, one frame per
// `hop` seconds: RMS loudness through an attack/release envelope, normalised
// by the clip's loud level (the 90th percentile of the voiced frames) and
// gated below 8 % of it, opens the jaw; the share of energy above
// R3D_LIPSYNC_SPLIT_HZ (a one-pole split) spreads the lips (bright: EE, S)
// or rounds them (dark: OO).
r3d_lipsync_from_pcm :: proc(pcm: []i16, rate: int, hop: f32 = 1.0 / 60) -> (tr: R3D_Lipsync_Track) {
    tr.hop = hop
    hop_n := max(int(f32(rate) * hop), 1)
    frames := (len(pcm) + hop_n - 1) / hop_n
    rms := make([]f32, frames, context.temp_allocator)
    bright := make([]f32, frames, context.temp_allocator)
    a := 1 - math.exp(-2 * math.PI * R3D_LIPSYNC_SPLIT_HZ / f32(max(rate, 1)))
    lp: f32
    for f in 0 ..< frames {
        e, eh: f32
        n := 0
        for k in f * hop_n ..< min((f + 1) * hop_n, len(pcm)) {
            x := f32(pcm[k]) / 32768
            lp += a * (x - lp)
            h := x - lp
            e += x * x
            eh += h * h
            n += 1
        }
        rms[f] = math.sqrt(e / f32(max(n, 1)))
        bright[f] = e > 1e-9 ? clamp(eh / e, 0, 1) : 0
    }
    // loud level: 90th percentile of the frames above a noise floor
    voiced := make([dynamic]f32, 0, frames, context.temp_allocator)
    for v in rms { if v > 1e-3 { append(&voiced, v) } }
    peak: f32 = 1e-3
    if len(voiced) > 0 {
        sorted_insert :: proc(xs: []f32) {
            for i in 1 ..< len(xs) {
                x := xs[i]
                j := i
                for j > 0 && xs[j - 1] > x { xs[j] = xs[j - 1]; j -= 1 }
                xs[j] = x
            }
        }
        sorted_insert(voiced[:])
        peak = max(voiced[min(int(f32(len(voiced)) * 0.9), len(voiced) - 1)], 1e-3)
    }
    resize(&tr.mouth, frames)
    resize(&tr.level, frames)
    env: f32
    attack := 1 - math.exp(-hop / 0.025)
    release := 1 - math.exp(-hop / 0.07)
    for f in 0 ..< frames {
        l := clamp(rms[f] / peak, 0, 1)
        if l < 0.08 { l = 0 }
        env += (l - env) * (l > env ? attack : release)
        tr.level[f] = clamp(env, 0, 1)
        b := bright[f]
        // the split's share of a voiced vowel sits around 0.1 .. 0.5
        wide := clamp((b - 0.18) / 0.25, 0, 1)
        round := clamp((0.18 - b) / 0.12, 0, 1)
        o := tr.level[f]
        tr.mouth[f] = {0.85 * o, 0.6 * wide * o, 0.8 * round * o, 0}
    }
    return
}

// Mouth weights of the track at t seconds into the clip (linear between
// frames; rest outside it).
r3d_lipsync_mouth_at :: proc(tr: ^R3D_Lipsync_Track, t: f32) -> [4]f32 {
    n := len(tr.mouth)
    if n == 0 || t < 0 || tr.hop <= 0 { return {} }
    x := t / tr.hop
    i := int(x)
    if i >= n - 1 { return i >= n ? [4]f32{} : tr.mouth[n - 1] }
    u := x - f32(i)
    return tr.mouth[i] + (tr.mouth[i + 1] - tr.mouth[i]) * u
}

r3d_lipsync_level_at :: proc(tr: ^R3D_Lipsync_Track, t: f32) -> f32 {
    n := len(tr.level)
    if n == 0 || t < 0 || tr.hop <= 0 { return 0 }
    x := t / tr.hop
    i := int(x)
    if i >= n - 1 { return i >= n ? 0 : tr.level[n - 1] }
    u := x - f32(i)
    return tr.level[i] + (tr.level[i + 1] - tr.level[i]) * u
}

// ---------------------------------------------------------------------------
// Blinks and expressions
// ---------------------------------------------------------------------------

R3D_BLINK_CLOSE :: f32(0.07) // seconds closing
R3D_BLINK_HOLD  :: f32(0.04)
R3D_BLINK_OPEN  :: f32(0.11)

// Lid closure (0 open .. 1 shut) at time t for a face with `seed`: blinks
// 2.2 to 5 s apart (the first within 0.5 .. 2.5 s), each close, hold, open.
r3d_face_blink_at :: proc(seed: u64, t: f32) -> f32 {
    if t < 0 { return 0 }
    rng := rng_make(seed ~ 0x9e3779b97f4a7c15)
    at := rng_range_f(&rng, 0.5, 2.5)
    for at <= t {
        d := t - at
        if d < R3D_BLINK_CLOSE { u := d / R3D_BLINK_CLOSE; return u * u * (3 - 2 * u) }
        d -= R3D_BLINK_CLOSE
        if d < R3D_BLINK_HOLD { return 1 }
        d -= R3D_BLINK_HOLD
        if d < R3D_BLINK_OPEN { u := 1 - d / R3D_BLINK_OPEN; return u * u * (3 - 2 * u) }
        at += rng_range_f(&rng, 2.2, 5.0)
    }
    return 0
}

R3D_Expression :: enum u8 { Neutral, Smile, Surprise, Stern }

// Shape weights an expression holds (the speech and blink layers add to them).
r3d_expression_shapes :: proc "contextless" (e: R3D_Expression) -> (w: [R3D_Face_Shape]f32) {
    switch e {
    case .Neutral:
    case .Smile:    w[.Smile] = 0.85; w[.Brow_Up] = 0.15
    case .Surprise: w[.Brow_Up] = 1; w[.Jaw_Open] = 0.25; w[.Round] = 0.2
    case .Stern:    w[.Smile] = -0.45; w[.Brow_Up] = -0.6; w[.Closed] = 0.25
    }
    return
}

// ---------------------------------------------------------------------------
// The face controller
// ---------------------------------------------------------------------------

R3D_Face_Speech :: enum u8 { Text, Audio, Both }

R3D_Face :: struct {
    prim:       int, // the primitive whose targets it drives (-1 = unbound)
    target:     [R3D_Face_Shape]int, // target index per shape (-1 = the mesh lacks it)
    seed:       u64, // blinks
    blinks:     bool,
    // speech
    visemes:    [dynamic]R3D_Viseme_Key,
    audio:      ^R3D_Lipsync_Track, // not owned
    audio_at:   f32,  // the clip's start on the face's clock
    speech:     R3D_Face_Speech,
    // expression crossfade
    expr, expr_from: R3D_Expression,
    expr_at, expr_fade: f32,
    // the last r3d_face_eval
    weights:    [R3D_Face_Shape]f32,
}

r3d_face_init :: proc(f: ^R3D_Face, seed: u64 = 1) {
    f^ = {}
    f.prim = -1
    for &t in f.target { t = -1 }
    f.seed = seed
    f.blinks = true
    f.expr_fade = 0.25
}

r3d_face_destroy :: proc(f: ^R3D_Face) {
    delete(f.visemes)
    f^ = {}
}

// Bind the face to the primitive of `m` that has the most face shapes (or
// to `prim`). Returns how many of the eight shapes it found.
r3d_face_bind :: proc(f: ^R3D_Face, m: ^R3D_Model, prim := -1) -> int {
    best, best_n := -1, 0
    for &p, pi in m.prims {
        if prim >= 0 && pi != prim { continue }
        n := 0
        for name in R3D_FACE_SHAPE_NAMES { if r3d_morph_target_index(&p, name) >= 0 { n += 1 } }
        if n > best_n { best, best_n = pi, n }
    }
    f.prim = best
    for s in R3D_Face_Shape {
        f.target[s] = best >= 0 ? r3d_morph_target_index(&m.prims[best], R3D_FACE_SHAPE_NAMES[s]) : -1
    }
    return best_n
}

// Speak a line: visemes from its text starting at `start` (face clock), at
// the typewriter's `cps`. Replaces the previous line's visemes.
r3d_face_say :: proc(f: ^R3D_Face, text: string, start: f32, cps: f32 = 15) {
    clear(&f.visemes)
    r3d_visemes_from_text(&f.visemes, text, start, cps)
    if f.audio == nil { f.speech = .Text }
}

// Drive the mouth from a voice clip's lip-sync track starting at `start`
// (nil stops it). speech picks Audio alone or Both (text shape, audio level).
r3d_face_say_audio :: proc(f: ^R3D_Face, tr: ^R3D_Lipsync_Track, start: f32, speech := R3D_Face_Speech.Both) {
    f.audio = tr
    f.audio_at = start
    f.speech = tr == nil ? .Text : speech
}

// Stop talking (the mouth relaxes over the viseme blend).
r3d_face_hush :: proc(f: ^R3D_Face) {
    clear(&f.visemes)
    f.audio = nil
    f.speech = .Text
}

// Change expression at time t, crossfading over `fade` seconds.
r3d_face_set_expression :: proc(f: ^R3D_Face, e: R3D_Expression, t: f32, fade: f32 = 0.25) {
    if e == f.expr { return }
    // start the fade from where the old one stands
    f.expr_from = f.expr
    f.expr = e
    f.expr_at = t
    f.expr_fade = fade
}

// The mouth weights {jaw_open, wide, round, closed} the speech layers give at t.
r3d_face_mouth_at :: proc(f: ^R3D_Face, t: f32) -> [4]f32 {
    text := r3d_viseme_mouth_at(f.visemes[:], t)
    if f.audio == nil || f.speech == .Text { return text }
    at := t - f.audio_at
    if f.speech == .Audio { return r3d_lipsync_mouth_at(f.audio, at) }
    // both: the text shapes the mouth, the voice's loudness opens it
    lvl := r3d_lipsync_level_at(f.audio, at)
    open := 0.25 + 0.95 * lvl
    m := text
    m[0] *= open
    m[1] *= min(open, 1)
    m[2] *= min(open, 1)
    // silence inside a line: let the lips meet
    if lvl < 0.05 && text[0] > 0 { m[3] = max(m[3], 0.3) }
    return m
}

// Evaluate every layer at t into f.weights (and return them).
r3d_face_eval :: proc(f: ^R3D_Face, t: f32) -> [R3D_Face_Shape]f32 {
    w: [R3D_Face_Shape]f32
    // expression
    u := f.expr_fade > 0 ? clamp((t - f.expr_at) / f.expr_fade, 0, 1) : 1
    u = u * u * (3 - 2 * u)
    a, b := r3d_expression_shapes(f.expr_from), r3d_expression_shapes(f.expr)
    for s in R3D_Face_Shape { w[s] = a[s] + (b[s] - a[s]) * u }
    // speech adds to the mouth
    m := r3d_face_mouth_at(f, t)
    w[.Jaw_Open] += m[0]
    w[.Wide] += m[1]
    w[.Round] += m[2]
    w[.Closed] += m[3]
    // a spread mouth flattens the smile a little, a rounded one cancels it
    w[.Smile] *= 1 - 0.6 * clamp(m[2], 0, 1)
    if f.blinks {
        k := r3d_face_blink_at(f.seed, t)
        w[.Blink_L] = max(w[.Blink_L], k)
        w[.Blink_R] = max(w[.Blink_R], k)
    }
    for s in R3D_Face_Shape { w[s] = clamp(w[s], -1, 1.2) }
    f.weights = w
    return w
}

// Copy f.weights into the pose's weights of the bound primitive. Returns
// false when unbound.
r3d_face_write :: proc(f: ^R3D_Face, pose: ^R3D_Model_Pose) -> bool {
    if f.prim < 0 || f.prim >= len(pose.weights) { return false }
    pw := pose.weights[f.prim][:]
    for s in R3D_Face_Shape {
        k := f.target[s]
        if k >= 0 && k < len(pw) { pw[k] = f.weights[s] }
    }
    return true
}

// ---------------------------------------------------------------------------
// A procedural head with the eight face shapes
// ---------------------------------------------------------------------------

R3D_Head_Style :: struct {
    scale:  f32,       // 1 = a 0.25 m tall head
    skin:   [3]f32,    // linear colours
    lips:   [3]f32,
    hair:   [3]f32,
    iris:   [3]f32,
    brows:  [3]f32,
}

r3d_head_style_default :: proc "contextless" () -> R3D_Head_Style {
    return {scale = 1, skin = {0.62, 0.42, 0.32}, lips = {0.45, 0.18, 0.16}, hair = {0.08, 0.05, 0.035},
            iris = {0.18, 0.28, 0.36}, brows = {0.1, 0.06, 0.04}}
}

// Prim indices of a head built by r3d_face_head_build.
R3D_Head_Parts :: struct {
    head, eyes, mouth, hair, neck: int,
    neck_node, head_node: int,
    center: [3]f32, // head centre in model space (bind pose)
}

@(private = "file")
Head_Params :: struct {
    jaw, wide, round, closed, smile, brow: f32,
    eye_l, eye_r: f32, // 1 open (the rest pose), 0 shut
}

@(private = "file") HEAD_RX :: f32(0.092)
@(private = "file") HEAD_RY :: f32(0.125)
@(private = "file") HEAD_RZ :: f32(0.108)
@(private = "file") HEAD_EYE_T :: f32(0.47 * math.PI)   // the eye line (polar angle from the top)
@(private = "file") HEAD_MOUTH_T :: f32(0.66 * math.PI)
@(private = "file") HEAD_EYE_P :: f32(0.36)             // eye centres at +-phi (rad, +x = the face's left)
@(private = "file") HEAD_EYE_HALF :: f32(0.17)
@(private = "file") HEAD_MOUTH_HALF :: f32(0.42)
@(private = "file") HEAD_NECK :: f32(0.045)              // head joint above the neck joint
@(private = "file") HEAD_UP :: f32(0.105)               // head centre above the head joint

@(private = "file")
smooth01 :: proc "contextless" (x: f32) -> f32 { u := min(max(x, 0), 1); return u * u * (3 - 2 * u) }

@(private = "file")
window :: proc "contextless" (x, half: f32) -> f32 { // 1 at 0, 0 from |x| >= half (parabolic)
    u := x / half
    return u * u < 1 ? 1 - u * u : 0
}

// Point of the head surface at polar angle t, azimuth p (0 = the front, +z);
// upper = the vertex sits on the upper edge of a cut line (lid / lip row).
@(private = "file")
head_point :: proc(t0, p0: f32, upper: bool, hp: Head_Params) -> [3]f32 {
    t, p := t0, p0
    above_eye := t0 < HEAD_EYE_T || (t0 == HEAD_EYE_T && upper)
    above_mouth := t0 < HEAD_MOUTH_T || (t0 == HEAD_MOUTH_T && upper)
    // --- eyes: lids open by pushing the rows above up, below down ---
    for side in 0 ..< 2 {
        ec: f32 = side == 0 ? HEAD_EYE_P : -HEAD_EYE_P
        open := side == 0 ? hp.eye_l : hp.eye_r
        w := window(p0 - ec, HEAD_EYE_HALF * 1.05)
        if w <= 0 { continue }
        d := abs(t0 - HEAD_EYE_T)
        k := math.exp(-(d / 0.085) * (d / 0.085))
        if above_eye {
            t -= (0.062 * open + 0.02 * hp.brow * open) * w * k
        } else {
            t += 0.028 * open * w * k
        }
        // brows: the rows above the lids
        bw := window(p0 - ec * 1.1, 0.42)
        bd := (t0 - (HEAD_EYE_T - 0.2)) / 0.13
        t -= 0.075 * hp.brow * bw * math.exp(-bd * bd)
    }
    // --- mouth: spread / round move the lip band sideways ---
    md := (t0 - HEAD_MOUTH_T) / 0.11
    km := math.exp(-md * md)
    wm := window(p0, HEAD_MOUTH_HALF)
    mw := window(p0, 0.95)
    p += p0 * (0.24 * hp.wide - 0.36 * hp.round) * mw * km
    // round: the lips part into an O
    if above_mouth { t -= 0.022 * hp.round * wm * km } else { t += 0.03 * hp.round * wm * km }
    // smile: the corners go up and out
    cd := (abs(p0) - HEAD_MOUTH_HALF * 0.95) / 0.22
    kc := math.exp(-cd * cd) * math.exp(-md * md * 0.8)
    t -= 0.075 * hp.smile * kc
    p += (p0 >= 0 ? 1 : -1) * 0.05 * hp.smile * kc

    st, ct := math.sin(t), math.cos(t)
    sp, cp := math.sin(p), math.cos(p)
    // a narrower jaw and chin below the middle
    nx := 1 - 0.1 * smooth01((t - 0.55 * math.PI) / (0.4 * math.PI))
    pos := [3]f32{HEAD_RX * nx * st * sp, HEAD_RY * ct, HEAD_RZ * st * cp}
    nrm := linalg.normalize([3]f32{pos.x / (HEAD_RX * HEAD_RX), pos.y / (HEAD_RY * HEAD_RY), pos.z / (HEAD_RZ * HEAD_RZ)})
    // radial relief: nose, brow ridge, cheeks, lips (pushed or pressed)
    bump: f32 = 0
    nd := [2]f32{(t - 0.57 * math.PI) / 0.1, p / 0.13}
    bump += 0.016 * math.exp(-(nd.x * nd.x + nd.y * nd.y))
    ridge := (t - (HEAD_EYE_T - 0.13)) / 0.07
    bump += 0.004 * math.exp(-ridge * ridge) * window(p, 0.8)
    for side in 0 ..< 2 {
        ec: f32 = side == 0 ? 0.5 : -0.5
        cd2 := [2]f32{(t - (HEAD_MOUTH_T - 0.14)) / 0.14, (p - ec) / 0.25}
        bump += (0.004 + 0.006 * max(hp.smile, 0)) * math.exp(-(cd2.x * cd2.x + cd2.y * cd2.y))
    }
    lips := km * window(p, HEAD_MOUTH_HALF * 1.15)
    bump += (0.006 + 0.008 * hp.round - 0.004 * hp.closed) * lips
    pos += nrm * bump
    // --- jaw: the lower face turns about a hinge in front of the ears ---
    g := 1 - smooth01((abs(p0) - 0.6) / 0.8)
    r: f32
    if above_mouth {
        r = g * (1 - wm) * math.exp(-((HEAD_MOUTH_T - t0) / 0.1) * ((HEAD_MOUTH_T - t0) / 0.1))
    } else {
        r = g * (1 - smooth01((t0 - 0.9 * math.PI) / (0.1 * math.PI)))
    }
    a := (0.22 * hp.jaw + 0.03 * hp.round) * r
    if a != 0 {
        hinge := [3]f32{0, HEAD_RY * -0.12, -HEAD_RZ * 0.25}
        q := pos - hinge
        ca, sa := math.cos(a), math.sin(a)
        q = {q.x, q.y * ca - q.z * sa, q.y * sa + q.z * ca}
        pos = hinge + q
    }
    // closed: lips press in a little and meet
    if hp.closed != 0 {
        pos.z -= 0.003 * hp.closed * lips
    }
    return pos
}

@(private = "file")
add_ellipsoid :: proc(p: ^R3D_Model_Prim, c, r: [3]f32, rows, cols: int, color: proc(n: [3]f32, user: rawptr) -> [4]f32, user: rawptr, joint: u16) {
    base := u32(len(p.vertices))
    for i in 0 ..= rows {
        t := f32(i) / f32(rows) * math.PI
        for j in 0 ..= cols {
            ph := (f32(j) / f32(cols) * 2 - 1) * math.PI
            n := [3]f32{math.sin(t) * math.sin(ph), math.cos(t), math.sin(t) * math.cos(ph)}
            pos := c + n * r
            nn := linalg.normalize(n / r)
            append(&p.vertices, R3D_Skin_Vertex{pos = pos, normal = nn, uv = {f32(j) / f32(cols), f32(i) / f32(rows)}, joints = {joint, 0, 0, 0}, weights = {1, 0, 0, 0}})
            append(&p.colors, color(n, user))
        }
    }
    for i in 0 ..< rows {
        for j in 0 ..< cols {
            a := base + u32(i * (cols + 1) + j)
            b := a + u32(cols + 1)
            append(&p.indices, a, b, a + 1, a + 1, b, b + 1)
        }
    }
}

// Build a head (skinned to a two-joint neck, bind pose upright facing +z,
// the model origin at the neck's base) into m: the face mesh with the eight
// R3D_FACE_SHAPE_NAMES targets (position and normal deltas), eyes behind
// lid slits, a dark mouth behind a lip slit with a row of upper teeth, and
// a hair cap. Materials use vertex colours. Adds its own nodes and skin.
r3d_face_head_build :: proc(m: ^R3D_Model, style := R3D_Head_Style{}) -> (parts: R3D_Head_Parts) {
    st := style
    if st.scale == 0 { st = r3d_head_style_default() }
    s := st.scale
    // --- skeleton: root -> neck -> head ---
    root := len(m.skeleton.parents)
    append(&m.skeleton.names, strings.clone("head_root"), strings.clone("neck"), strings.clone("head"))
    append(&m.skeleton.parents, -1, root, root + 1)
    append(&m.skeleton.rest, R3D_TRS_IDENTITY, R3D_TRS_IDENTITY, R3D_Trs{t = {0, HEAD_NECK * s, 0}, r = {0, 0, 0, 1}, s = {1, 1, 1}})
    parts.neck_node, parts.head_node = root + 1, root + 2
    sk := R3D_Skin{name = strings.clone("head")}
    append(&sk.joints, root + 1, root + 2)
    append(&sk.inverse_bind, linalg.MATRIX4F32_IDENTITY, linalg.matrix4_translate([3]f32{0, -HEAD_NECK * s, 0}))
    append(&m.skins, sk)
    skin := len(m.skins) - 1
    centre := [3]f32{0, (HEAD_NECK + HEAD_UP) * s, 0}
    parts.center = centre

    mat :: proc(m: ^R3D_Model, name: string, rough: f32, wrap: f32 = 0, sss: f32 = 0) -> int {
        mt := r3d_default_material()
        mt.name = strings.clone(name)
        mt.roughness = rough
        mt.vertex_color = true
        mt.wrap = wrap
        mt.subsurface = sss
        append(&m.materials, mt)
        return len(m.materials) - 1
    }
    skin_mat := mat(m, "head_skin", 0.62, 0.35, 0.8)
    eye_mat := mat(m, "head_eyes", 0.18)
    mouth_mat := mat(m, "head_mouth", 0.55)
    hair_mat := mat(m, "head_hair", 0.85, 0.2)

    // --- face mesh: a polar grid with doubled rows at the eye and mouth lines ---
    ROWS :: 44
    COLS :: 64
    Row :: struct { t: f32, upper: bool, cut: int } // cut: 0 none, 1 eye line, 2 mouth line (the upper copy)
    rows := make([dynamic]Row, 0, ROWS + 4, context.temp_allocator)
    // rows twice as dense over the face as at the crown and under the chin
    for i in 0 ..= ROWS {
        v := f32(i) / f32(ROWS)
        t := math.PI * (v - 0.4 * math.sin(2 * math.PI * v) / (2 * math.PI))
        dt := math.PI * (1 - 0.4 * math.cos(2 * math.PI * v)) / f32(ROWS)
        t = clamp(t, 0.015, math.PI - 0.03)
        if abs(t - HEAD_EYE_T) < 0.4 * dt || abs(t - HEAD_MOUTH_T) < 0.4 * dt { continue }
        append(&rows, Row{t = t})
    }
    insert_sorted :: proc(rows: ^[dynamic]Row, r: Row) {
        k := 0
        for k < len(rows) && rows[k].t <= r.t { k += 1 }
        inject_at(rows, k, r)
    }
    insert_sorted(&rows, Row{t = HEAD_EYE_T, upper = true, cut = 1})
    insert_sorted(&rows, Row{t = HEAD_EYE_T, upper = false})
    insert_sorted(&rows, Row{t = HEAD_MOUTH_T, upper = true, cut = 2})
    insert_sorted(&rows, Row{t = HEAD_MOUTH_T, upper = false})
    nr := len(rows)

    face := R3D_Model_Prim{name = strings.clone("head"), node = parts.head_node, skin = skin, material = skin_mat}
    rest := Head_Params{eye_l = 1, eye_r = 1}
    // columns 2.2 times as dense at the front as at the back
    phi_of :: proc(j: int) -> f32 { u := f32(j) / f32(COLS) * 2 - 1; return math.PI * (0.45 * u + 0.55 * u * u * u) }
    for i in 0 ..< nr {
        rw := rows[i]
        for j in 0 ..= COLS {
            ph := phi_of(j)
            pos := head_point(rw.t, ph, rw.upper, rest) * s + centre
            // the lowest rows follow the neck a little
            wn := smooth01((rw.t - 0.82 * math.PI) / (0.15 * math.PI)) * 0.6
            append(&face.vertices, R3D_Skin_Vertex{pos = pos, uv = {f32(j) / f32(COLS), rw.t / math.PI}, joints = {1, 0, 0, 0}, weights = {1 - wn, wn, 0, 0}})
            // colours: skin, lips, brows, a little warmth on the cheeks
            c := st.skin
            md := (rw.t - HEAD_MOUTH_T) / 0.075
            lw := window(ph, HEAD_MOUTH_HALF * 1.12)
            if lw > 0 && md * md < lw * 1.1 { c = linalg.lerp(c, st.lips, 0.85) }
            for side in 0 ..< 2 {
                ec: f32 = side == 0 ? HEAD_EYE_P : -HEAD_EYE_P
                bt := HEAD_EYE_T - 0.19 - 0.035 * window(ph - ec, 0.22)
                bd := (rw.t - bt) / 0.028
                bw := window(ph - ec * 1.08, 0.24)
                c = linalg.lerp(c, st.brows, min(1.4 * bw * math.exp(-bd * bd), 1))
                ck := [2]f32{(rw.t - (HEAD_MOUTH_T - 0.15)) / 0.12, (ph - (side == 0 ? 0.55 : -0.55)) / 0.2}
                c = linalg.lerp(c, [3]f32{0.7, 0.32, 0.28}, 0.18 * math.exp(-(ck.x * ck.x + ck.y * ck.y)))
            }
            append(&face.colors, [4]f32{c.x, c.y, c.z, 1})
        }
    }
    W :: COLS + 1
    for i in 0 ..< nr - 1 {
        for j in 0 ..< COLS {
            pc := (phi_of(j) + phi_of(j + 1)) * 0.5
            if rows[i].cut == 1 && (abs(pc - HEAD_EYE_P) < HEAD_EYE_HALF || abs(pc + HEAD_EYE_P) < HEAD_EYE_HALF) { continue }
            if rows[i].cut == 2 && abs(pc) < HEAD_MOUTH_HALF { continue }
            a := u32(i * W + j)
            b := a + W
            append(&face.indices, a, b, a + 1, a + 1, b, b + 1)
        }
    }
    // the doubled rows: where the two copies meet (outside the slits) they
    // share one normal, so the cut lines leave no crease
    weld :: proc(verts: []R3D_Skin_Vertex, rows: []Row) {
        for i in 0 ..< len(rows) - 1 {
            if rows[i].cut == 0 { continue }
            for j in 0 ..= COLS {
                a, b := &verts[i * W + j], &verts[(i + 1) * W + j]
                d := a.pos - b.pos
                if d.x * d.x + d.y * d.y + d.z * d.z > 1e-12 { continue }
                n := linalg.normalize0(a.normal + b.normal)
                a.normal, b.normal = n, n
            }
        }
    }
    r3d_generate_normals(face.vertices[:], face.indices[:])
    weld(face.vertices[:], rows[:])
    base_n := make([][3]f32, len(face.vertices), context.temp_allocator)
    for v, i in face.vertices { base_n[i] = v.normal }
    // targets: the surface with one parameter changed, minus the rest
    shapes := [R3D_Face_Shape]Head_Params{
        .Jaw_Open = {jaw = 1, eye_l = 1, eye_r = 1},
        .Wide     = {wide = 1, eye_l = 1, eye_r = 1},
        .Round    = {round = 1, eye_l = 1, eye_r = 1},
        .Closed   = {closed = 1, eye_l = 1, eye_r = 1},
        .Blink_L  = {eye_l = 0, eye_r = 1},
        .Blink_R  = {eye_l = 1, eye_r = 0},
        .Smile    = {smile = 1, eye_l = 1, eye_r = 1},
        .Brow_Up  = {brow = 1, eye_l = 1, eye_r = 1},
    }
    nv := len(face.vertices)
    dpos := make([][3]f32, nv, context.temp_allocator)
    dnrm := make([][3]f32, nv, context.temp_allocator)
    tmp := make([]R3D_Skin_Vertex, nv, context.temp_allocator)
    for sh in R3D_Face_Shape {
        hp := shapes[sh]
        for i in 0 ..< nr {
            rw := rows[i]
            for j in 0 ..= COLS {
                v := i * W + j
                tmp[v] = face.vertices[v]
                tmp[v].pos = head_point(rw.t, phi_of(j), rw.upper, hp) * s + centre
                dpos[v] = tmp[v].pos - face.vertices[v].pos
            }
        }
        r3d_generate_normals(tmp, face.indices[:])
        weld(tmp, rows[:])
        for v in 0 ..< nv { dnrm[v] = tmp[v].normal - base_n[v] }
        r3d_morph_add_target(&face, R3D_FACE_SHAPE_NAMES[sh], dpos, dnrm)
    }
    r3d_generate_tangents(face.vertices[:], face.indices[:])
    r3d_prim_bounds(&face)
    append(&m.prims, face)
    parts.head = len(m.prims) - 1

    // --- eyes: balls just under the surface behind the lid slits ---
    Eye_User :: struct { st: ^R3D_Head_Style, fwd: [3]f32 }
    eyes := R3D_Model_Prim{name = strings.clone("head_eyes"), node = parts.head_node, skin = skin, material = eye_mat}
    for side in 0 ..< 2 {
        ec: f32 = side == 0 ? HEAD_EYE_P : -HEAD_EYE_P
        sp := head_point(HEAD_EYE_T, ec, true, Head_Params{})
        n := linalg.normalize([3]f32{sp.x / (HEAD_RX * HEAD_RX), sp.y / (HEAD_RY * HEAD_RY), sp.z / (HEAD_RZ * HEAD_RZ)})
        re := f32(0.021)
        c := (sp - n * re * 1.12) * s + centre
        u := Eye_User{st = &st, fwd = linalg.normalize([3]f32{ec * 0.15, 0, 1})}
        add_ellipsoid(&eyes, c, {re, re, re} * s, 14, 20, proc(n: [3]f32, user: rawptr) -> [4]f32 {
            eu := (^Eye_User)(user)
            d := linalg.dot(n, eu.fwd)
            if d > 0.955 { return {0.02, 0.02, 0.025, 1} }
            if d > 0.86 { return {eu.st.iris.x, eu.st.iris.y, eu.st.iris.z, 1} }
            return {0.82, 0.8, 0.76, 1}
        }, &u, 1)
    }
    r3d_generate_tangents(eyes.vertices[:], eyes.indices[:])
    r3d_prim_bounds(&eyes)
    append(&m.prims, eyes)
    parts.eyes = len(m.prims) - 1

    // --- mouth: a dark pocket behind the lips, the upper teeth along its roof ---
    mouth := R3D_Model_Prim{name = strings.clone("head_mouth"), node = parts.head_node, skin = skin, material = mouth_mat}
    mc := [3]f32{0, HEAD_RY * math.cos(HEAD_MOUTH_T) - 0.008, 0.035}
    add_ellipsoid(&mouth, mc * s + centre, [3]f32{0.05, 0.026, 0.048} * s, 12, 20, proc(n: [3]f32, user: rawptr) -> [4]f32 {
        // teeth: a band across the front, just under the lip line
        if n.z > 0.55 && n.y > 0.05 && n.y < 0.42 { return {0.78, 0.76, 0.7, 1} }
        if n.z > 0.4 && n.y < -0.45 { return {0.32, 0.08, 0.08, 1} } // tongue
        return {0.08, 0.02, 0.02, 1}
    }, nil, 1)
    r3d_generate_tangents(mouth.vertices[:], mouth.indices[:])
    r3d_prim_bounds(&mouth)
    append(&m.prims, mouth)
    parts.mouth = len(m.prims) - 1

    // --- hair: a cap over the crown, the hairline higher at the front ---
    hair := R3D_Model_Prim{name = strings.clone("head_hair"), node = parts.head_node, skin = skin, material = hair_mat}
    HR :: 14
    for i in 0 ..= HR {
        for j in 0 ..= COLS {
            ph := phi_of(j)
            limit := 0.3 * math.PI + 0.33 * math.PI * (1 - math.cos(ph)) * 0.5
            t := max(f32(i) / f32(HR) * limit, 0.015)
            pos := head_point(t, ph, true, Head_Params{eye_l = 1, eye_r = 1})
            n := linalg.normalize([3]f32{pos.x / (HEAD_RX * HEAD_RX), pos.y / (HEAD_RY * HEAD_RY), pos.z / (HEAD_RZ * HEAD_RZ)})
            lift := 0.009 * (1 - smooth01((f32(i) / f32(HR) - 0.75) / 0.25)) + 0.0015
            pos = (pos + n * lift) * s + centre
            append(&hair.vertices, R3D_Skin_Vertex{pos = pos, normal = n, uv = {f32(j) / f32(COLS), f32(i) / f32(HR)}, joints = {1, 0, 0, 0}, weights = {1, 0, 0, 0}})
            shade := 0.85 + 0.15 * math.sin(f32(j) * 1.7) * math.sin(f32(i) * 0.9)
            append(&hair.colors, [4]f32{st.hair.x * shade, st.hair.y * shade, st.hair.z * shade, 1})
        }
    }
    for i in 0 ..< HR {
        for j in 0 ..< COLS {
            a := u32(i * W + j)
            b := a + W
            append(&hair.indices, a, b, a + 1, a + 1, b, b + 1)
        }
    }
    r3d_generate_normals(hair.vertices[:], hair.indices[:])
    r3d_generate_tangents(hair.vertices[:], hair.indices[:])
    r3d_prim_bounds(&hair)
    append(&m.prims, hair)
    parts.hair = len(m.prims) - 1

    // --- neck: a tube from the neck joint up into the head, blended over the two joints ---
    neck := R3D_Model_Prim{name = strings.clone("head_neck"), node = parts.head_node, skin = skin, material = skin_mat}
    NR :: 6
    NS :: 24
    top := HEAD_NECK + HEAD_UP - 0.62 * HEAD_RY
    for i in 0 ..= NR {
        v := f32(i) / f32(NR)
        for j in 0 ..= NS {
            a := f32(j) / f32(NS) * 2 * math.PI
            n := [3]f32{math.sin(a), 0, math.cos(a)}
            pos := [3]f32{0.047 * n.x, top * v - 0.01, 0.052 * n.z - 0.012} * s
            w := smooth01((v - 0.2) / 0.6)
            append(&neck.vertices, R3D_Skin_Vertex{pos = pos, normal = n, uv = {f32(j) / f32(NS), v}, joints = {0, 1, 0, 0}, weights = {1 - w, w, 0, 0}})
            append(&neck.colors, [4]f32{st.skin.x * 0.92, st.skin.y * 0.92, st.skin.z * 0.92, 1})
        }
    }
    for i in 0 ..< NR {
        for j in 0 ..< NS {
            a := u32(i * (NS + 1) + j)
            b := a + NS + 1
            append(&neck.indices, a, a + 1, b, a + 1, b + 1, b)
        }
    }
    r3d_generate_tangents(neck.vertices[:], neck.indices[:])
    r3d_prim_bounds(&neck)
    append(&m.prims, neck)
    parts.neck = len(m.prims) - 1
    return
}
