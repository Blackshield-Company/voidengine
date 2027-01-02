package voidengine

// ============================================================================
// tween: easing and tweens for 2D motion and UI (menus sliding in, a button
// pulsing, damage numbers rising, a sprite bobbing, squashing or flashing).
//
// Easing: ease(.Back_Out, t) maps 0..1 to 0..1 (Back and Elastic overshoot
// on the way). Tweens animate an f32, a vec2 or a vec4 (a colour) from one
// value to another over a duration, after an optional delay, optionally
// repeated (a count or forever) and yoyo (back and forth). A tween can write
// its value through a pointer each step, call a procedure when it ends, and
// be read by id (tween_value / tween_finished). Sequences run steps one
// after the other; a step can hold up to TWEEN_MAX_WAIT tweens that run in
// parallel; waits are steps too.
//
// Fixed step and deterministic: tweens_step(&ts, dt) with the game's fixed
// dt gives the same values on every machine. Tweens live in a pool reserved
// up front (tweens_init capacity): starting, stepping and ending tweens do
// not allocate in steady state, finished slots are reused. A finished tween
// stays readable for the step it ended in, then its slot is free and its
// old id reads as finished. timescale slows or speeds the whole pool.
//
//   ts: ve.Tweens
//   ve.tweens_init(&ts, 64)
//   id := ve.tween_f32(&ts, &panel_y, -200, 0, 0.35, .Back_Out)
//   ve.tween_repeat(&ts, pulse, -1, yoyo = true)
//   seq := ve.tween_sequence(&ts)
//   ve.tween_seq_add(&seq, ve.tween_f32(&ts, &alpha, 0, 1, 0.2))
//   ve.tween_seq_join(&seq, ve.tween_vec2(&ts, &pos, {0, 20}, {0, 0}, 0.2, .Cubic_Out))
//   ve.tween_seq_wait(&seq, 0.5)
//   ve.tween_seq_add(&seq, ve.tween_f32(&ts, &alpha, 1, 0, 0.3))
//   ve.tweens_step(&ts, 1.0 / 60)        // each fixed step
// ============================================================================

import "core:math"

Ease :: enum u8 {
    Linear,
    Quad_In, Quad_Out, Quad_In_Out,
    Cubic_In, Cubic_Out, Cubic_In_Out,
    Quart_In, Quart_Out, Quart_In_Out,
    Quint_In, Quint_Out, Quint_In_Out,
    Sine_In, Sine_Out, Sine_In_Out,
    Expo_In, Expo_Out, Expo_In_Out,
    Circ_In, Circ_Out, Circ_In_Out,
    Back_In, Back_Out, Back_In_Out,
    Elastic_In, Elastic_Out, Elastic_In_Out,
    Bounce_In, Bounce_Out, Bounce_In_Out,
}

// Eased progress of t (clamped to 0..1). Every curve starts at 0 and ends
// at 1; Back overshoots, Elastic rings around the end (Out) or start (In).
ease :: proc "contextless" (e: Ease, t: f32) -> f32 {
    t := t < 0 ? 0 : (t > 1 ? 1 : t)
    PI :: f32(math.PI)
    BACK :: f32(1.70158)
    BACK2 :: BACK * 1.525
    in_out :: #force_inline proc "contextless" (t: f32, f: proc "contextless" (f32) -> f32) -> f32 {
        return t < 0.5 ? f(2 * t) * 0.5 : 1 - f(2 - 2 * t) * 0.5
    }
    pow_in :: #force_inline proc "contextless" (t: f32, n: int) -> f32 {
        r: f32 = 1
        for _ in 0 ..< n { r *= t }
        return r
    }
    switch e {
    case .Linear: return t
    case .Quad_In: return t * t
    case .Quad_Out: return 1 - (1 - t) * (1 - t)
    case .Quad_In_Out: return t < 0.5 ? 2 * t * t : 1 - 2 * (1 - t) * (1 - t)
    case .Cubic_In: return pow_in(t, 3)
    case .Cubic_Out: return 1 - pow_in(1 - t, 3)
    case .Cubic_In_Out: return t < 0.5 ? 4 * pow_in(t, 3) : 1 - 4 * pow_in(1 - t, 3)
    case .Quart_In: return pow_in(t, 4)
    case .Quart_Out: return 1 - pow_in(1 - t, 4)
    case .Quart_In_Out: return t < 0.5 ? 8 * pow_in(t, 4) : 1 - 8 * pow_in(1 - t, 4)
    case .Quint_In: return pow_in(t, 5)
    case .Quint_Out: return 1 - pow_in(1 - t, 5)
    case .Quint_In_Out: return t < 0.5 ? 16 * pow_in(t, 5) : 1 - 16 * pow_in(1 - t, 5)
    case .Sine_In: return 1 - math.cos(t * PI / 2)
    case .Sine_Out: return math.sin(t * PI / 2)
    case .Sine_In_Out: return 0.5 - 0.5 * math.cos(t * PI)
    case .Expo_In: return t == 0 ? 0 : math.pow(2, 10 * t - 10)
    case .Expo_Out: return t == 1 ? 1 : 1 - math.pow(2, -10 * t)
    case .Expo_In_Out:
        if t == 0 || t == 1 { return t }
        return t < 0.5 ? math.pow(2, 20 * t - 10) * 0.5 : 1 - math.pow(2, 10 - 20 * t) * 0.5
    case .Circ_In: return 1 - math.sqrt(1 - t * t)
    case .Circ_Out: return math.sqrt(1 - (t - 1) * (t - 1))
    case .Circ_In_Out:
        return t < 0.5 ? (1 - math.sqrt(1 - 4 * t * t)) * 0.5 : (math.sqrt(1 - (2 - 2 * t) * (2 - 2 * t)) + 1) * 0.5
    case .Back_In: return (BACK + 1) * t * t * t - BACK * t * t
    case .Back_Out: u := t - 1; return 1 + (BACK + 1) * u * u * u + BACK * u * u
    case .Back_In_Out:
        if t < 0.5 { u := 2 * t; return u * u * ((BACK2 + 1) * u - BACK2) * 0.5 }
        u := 2 * t - 2
        return (u * u * ((BACK2 + 1) * u + BACK2) + 2) * 0.5
    case .Elastic_In:
        if t == 0 || t == 1 { return t }
        return -math.pow(2, 10 * t - 10) * math.sin((t * 10 - 10.75) * (2 * PI / 3))
    case .Elastic_Out:
        if t == 0 || t == 1 { return t }
        return math.pow(2, -10 * t) * math.sin((t * 10 - 0.75) * (2 * PI / 3)) + 1
    case .Elastic_In_Out:
        if t == 0 || t == 1 { return t }
        c := 2 * PI / 4.5
        if t < 0.5 { return -(math.pow(2, 20 * t - 10) * math.sin((20 * t - 11.125) * c)) * 0.5 }
        return math.pow(2, -20 * t + 10) * math.sin((20 * t - 11.125) * c) * 0.5 + 1
    case .Bounce_In: return 1 - ease_bounce_out(1 - t)
    case .Bounce_Out: return ease_bounce_out(t)
    case .Bounce_In_Out: return in_out(t, proc "contextless" (u: f32) -> f32 { return 1 - ease_bounce_out(1 - u) })
    }
    return t
}

@(private = "file")
ease_bounce_out :: proc "contextless" (t: f32) -> f32 {
    N :: f32(7.5625)
    D :: f32(2.75)
    switch {
    case t < 1 / D: return N * t * t
    case t < 2 / D: u := t - 1.5 / D; return N * u * u + 0.75
    case t < 2.5 / D: u := t - 2.25 / D; return N * u * u + 0.9375
    }
    u := t - 2.625 / D
    return N * u * u + 0.984375
}

// Linear blend of two values by an eased t.
ease_mix :: proc "contextless" (a, b: [4]f32, e: Ease, t: f32) -> [4]f32 {
    k := ease(e, t)
    return a + (b - a) * k
}

// A colour blend (Ui_Color, 0..255 per channel), rounded.
ease_color :: proc "contextless" (a, b: Ui_Color, e: Ease, t: f32) -> Ui_Color {
    k := ease(e, t)
    out: Ui_Color
    for i in 0 ..< 4 {
        v := f32(a[i]) + (f32(b[i]) - f32(a[i])) * k
        out[i] = u8(v < 0 ? 0 : (v > 255 ? 255 : v + 0.5))
    }
    return out
}

// A colour as a vec4 in 0..255 (tween it with tween_vec4) and back.
tween_color_vec :: proc "contextless" (c: Ui_Color) -> [4]f32 { return {f32(c[0]), f32(c[1]), f32(c[2]), f32(c[3])} }
tween_vec_color :: proc "contextless" (v: [4]f32) -> Ui_Color {
    out: Ui_Color
    for i in 0 ..< 4 { out[i] = u8(v[i] < 0 ? 0 : (v[i] > 255 ? 255 : v[i] + 0.5)) }
    return out
}

TWEEN_MAX_WAIT :: 4 // tweens a tween can wait for (the parallel members of a sequence step)

Tween_Id :: struct {
    index: u32,
    gen:   u32, // 0 is never a live id
}

Tween_State :: enum u8 { Free, Waiting, Delay, Running, Done }

Tween :: struct {
    gen:       u32,
    state:     Tween_State,
    dims:      u8,  // 0 (a wait), 1, 2 or 4 components
    ease:      Ease,
    yoyo:      bool,
    from, to:  [4]f32,
    value:     [4]f32,
    duration:  f32,
    delay:     f32,
    time:      f32, // seconds into the current play (after the delay)
    delay_t:   f32,
    repeat:    i32, // extra plays: 0 once, -1 forever
    plays:     i32, // plays finished
    backward:  bool, // the current play runs to -> from (yoyo)
    waits:     [TWEEN_MAX_WAIT]Tween_Id,
    nwaits:    u8,
    out_f32:   ^f32,
    out_vec2:  ^[2]f32,
    out_vec4:  ^[4]f32,
    on_done:   proc(user: rawptr, id: Tween_Id),
    user:      rawptr,
}

Tweens :: struct {
    items:     [dynamic]Tween,
    timescale: f32, // 1 = real time; 0 freezes every tween
    started:   int, // tweens started since init (stats)
    finished:  int, // tweens that ran to their end
    grown:     int, // times the pool had to grow past its capacity (allocations)
}

// Reserves room for `capacity` tweens alive at once.
tweens_init :: proc(ts: ^Tweens, capacity := 64, allocator := context.allocator) {
    ts^ = {timescale = 1}
    ts.items = make([dynamic]Tween, 0, max(capacity, 1), allocator)
}

tweens_destroy :: proc(ts: ^Tweens) {
    delete(ts.items)
    ts^ = {}
}

// Ends every tween at once (nothing is written, no callbacks).
tweens_clear :: proc(ts: ^Tweens) {
    for &t in ts.items { if t.state != .Free { t.state = .Free; t.gen += 1 } }
}

// Tweens alive (waiting, in their delay or running).
tweens_active :: proc "contextless" (ts: ^Tweens) -> int {
    n := 0
    for t in ts.items { if t.state == .Waiting || t.state == .Delay || t.state == .Running { n += 1 } }
    return n
}

@(private = "file")
tween_get :: proc "contextless" (ts: ^Tweens, id: Tween_Id) -> ^Tween {
    if id.gen == 0 || int(id.index) >= len(ts.items) { return nil }
    t := &ts.items[id.index]
    if t.gen != id.gen || t.state == .Free { return nil }
    return t
}

@(private = "file")
tween_new :: proc(ts: ^Tweens, from, to: [4]f32, dims: u8, duration: f32, e: Ease, delay: f32) -> (Tween_Id, ^Tween) {
    idx := -1
    for t, i in ts.items { if t.state == .Free { idx = i; break } }
    if idx < 0 {
        if len(ts.items) == cap(ts.items) { ts.grown += 1 }
        append(&ts.items, Tween{})
        idx = len(ts.items) - 1
    }
    t := &ts.items[idx]
    gen := t.gen + 1
    if gen == 0 { gen = 1 }
    t^ = {gen = gen, state = delay > 0 ? .Delay : .Running, dims = dims, ease = e, from = from, to = to, value = from,
          duration = max(duration, 0), delay = max(delay, 0)}
    ts.started += 1
    return {u32(idx), gen}, t
}

// Tweens *target from `from` to `to` over duration seconds (target may be nil:
// read tween_value). The target gets `from` at once unless there is a delay.
tween_f32 :: proc(ts: ^Tweens, target: ^f32, from, to: f32, duration: f32, e: Ease = .Quad_Out, delay: f32 = 0) -> Tween_Id {
    id, t := tween_new(ts, {from, 0, 0, 0}, {to, 0, 0, 0}, 1, duration, e, delay)
    t.out_f32 = target
    if target != nil && delay <= 0 { target^ = from }
    return id
}

tween_vec2 :: proc(ts: ^Tweens, target: ^[2]f32, from, to: [2]f32, duration: f32, e: Ease = .Quad_Out, delay: f32 = 0) -> Tween_Id {
    id, t := tween_new(ts, {from.x, from.y, 0, 0}, {to.x, to.y, 0, 0}, 2, duration, e, delay)
    t.out_vec2 = target
    if target != nil && delay <= 0 { target^ = from }
    return id
}

// A vec4, e.g. a colour in 0..255 (tween_color_vec / tween_vec_color).
tween_vec4 :: proc(ts: ^Tweens, target: ^[4]f32, from, to: [4]f32, duration: f32, e: Ease = .Quad_Out, delay: f32 = 0) -> Tween_Id {
    id, t := tween_new(ts, from, to, 4, duration, e, delay)
    t.out_vec4 = target
    if target != nil && delay <= 0 { target^ = from }
    return id
}

// A tween with no value that only takes time (a pause in a sequence).
tween_wait :: proc(ts: ^Tweens, seconds: f32) -> Tween_Id {
    id, _ := tween_new(ts, {}, {}, 0, seconds, .Linear, 0)
    return id
}

// count extra plays (0 once, -1 forever); yoyo plays back and forth.
tween_repeat :: proc "contextless" (ts: ^Tweens, id: Tween_Id, count: i32, yoyo := false) {
    if t := tween_get(ts, id); t != nil { t.repeat = count; t.yoyo = yoyo }
}

// Called once when the tween reaches its end (not when cancelled).
tween_on_done :: proc "contextless" (ts: ^Tweens, id: Tween_Id, callback: proc(user: rawptr, id: Tween_Id), user: rawptr = nil) {
    if t := tween_get(ts, id); t != nil { t.on_done = callback; t.user = user }
}

// The tween starts (its delay first) only after `other` has finished.
tween_after :: proc "contextless" (ts: ^Tweens, id, other: Tween_Id) -> bool {
    t := tween_get(ts, id)
    if t == nil || int(t.nwaits) >= TWEEN_MAX_WAIT { return false }
    t.waits[t.nwaits] = other
    t.nwaits += 1
    if t.state == .Delay || t.state == .Running { t.state = .Waiting }
    return true
}

// Stops a tween; snap writes its end value first. No callback.
tween_cancel :: proc "contextless" (ts: ^Tweens, id: Tween_Id, snap := false) {
    t := tween_get(ts, id)
    if t == nil { return }
    if snap {
        end := t.to
        if t.yoyo && t.repeat >= 0 && (t.repeat + 1) % 2 == 0 { end = t.from }
        t.value = end
        tween_write(t)
    }
    t.state = .Free
    t.gen += 1
}

// The tween's current value (its last value if it just finished).
tween_value :: proc "contextless" (ts: ^Tweens, id: Tween_Id) -> [4]f32 {
    if t := tween_get(ts, id); t != nil { return t.value }
    return {}
}

// True once the tween has ended (also for cancelled and unknown ids).
tween_finished :: proc "contextless" (ts: ^Tweens, id: Tween_Id) -> bool {
    t := tween_get(ts, id)
    return t == nil || t.state == .Done
}

// Plays finished so far (repeats count one each).
tween_plays :: proc "contextless" (ts: ^Tweens, id: Tween_Id) -> i32 {
    if t := tween_get(ts, id); t != nil { return t.plays }
    return 0
}

@(private = "file")
tween_write :: proc "contextless" (t: ^Tween) {
    if t.out_f32 != nil { t.out_f32^ = t.value[0] }
    if t.out_vec2 != nil { t.out_vec2^ = {t.value[0], t.value[1]} }
    if t.out_vec4 != nil { t.out_vec4^ = t.value }
}

@(private = "file")
tween_eval :: proc "contextless" (t: ^Tween) {
    k := t.duration > 0 ? t.time / t.duration : 1
    if t.backward { k = 1 - k }
    t.value = ease_mix(t.from, t.to, t.ease, k)
}

// Advances every tween by dt * timescale seconds (the game's fixed step).
// Three passes, so the result does not depend on where tweens sit in the
// pool: tweens that ended last step free their slot; waiting tweens whose
// tweens have all ended start (at this step's start: a sequence step begins
// on the step after the one before it ends); then every live tween moves.
tweens_step :: proc(ts: ^Tweens, dt: f32) {
    dt := dt * ts.timescale
    if dt < 0 { dt = 0 }
    for &t in ts.items {
        if t.state == .Done { t.state = .Free; t.gen += 1 }
    }
    for &t in ts.items {
        if t.state != .Waiting { continue }
        ready := true
        for w in t.waits[:t.nwaits] { if !tween_finished(ts, w) { ready = false } }
        if !ready { continue }
        t.state = t.delay > 0 ? .Delay : .Running
        if t.state == .Running { t.value = t.from; tween_write(&t) }
    }
    for i in 0 ..< len(ts.items) {
        t := &ts.items[i]
        if t.state != .Delay && t.state != .Running { continue }
        left := dt
        if t.state == .Delay {
            t.delay_t += left
            if t.delay_t < t.delay { continue }
            left = t.delay_t - t.delay
            t.state = .Running
        }
        t.time += left
        for t.time >= t.duration {
            // one play ended
            t.plays += 1
            if t.repeat >= 0 && t.plays > t.repeat {
                t.time = t.duration
                tween_eval(t)
                tween_write(t)
                t.state = .Done
                ts.finished += 1
                if t.on_done != nil {
                    t.on_done(t.user, {u32(i), t.gen}) // may start tweens (the pool may move)
                    t = &ts.items[i]
                }
                break
            }
            t.time -= t.duration
            if t.yoyo { t.backward = !t.backward }
            if t.duration <= 0 { t.time = 0; break } // zero length and forever: one play a step
        }
        if t.state == .Running {
            tween_eval(t)
            tween_write(t)
        }
    }
}

// ---------------------------------------------------------------------------
// Sequences: steps one after another; a step's tweens run in parallel.
// ---------------------------------------------------------------------------

Tween_Seq :: struct {
    ts:    ^Tweens,
    prev:  [TWEEN_MAX_WAIT]Tween_Id, // the step before the current one
    nprev: int,
    cur:   [TWEEN_MAX_WAIT]Tween_Id, // the current (last) step
    ncur:  int,
}

tween_sequence :: proc "contextless" (ts: ^Tweens) -> Tween_Seq { return {ts = ts} }

// Adds a step: the tween starts when every tween of the last step is done.
tween_seq_add :: proc "contextless" (s: ^Tween_Seq, id: Tween_Id) {
    s.prev, s.nprev = s.cur, s.ncur
    for w in s.prev[:s.nprev] { tween_after(s.ts, id, w) }
    s.cur[0] = id
    s.ncur = 1
}

// Runs the tween alongside the last step (same start); false when the step
// is full (TWEEN_MAX_WAIT tweens).
tween_seq_join :: proc "contextless" (s: ^Tween_Seq, id: Tween_Id) -> bool {
    if s.ncur == 0 { tween_seq_add(s, id); return true }
    if s.ncur >= TWEEN_MAX_WAIT { return false }
    for w in s.prev[:s.nprev] { tween_after(s.ts, id, w) }
    s.cur[s.ncur] = id
    s.ncur += 1
    return true
}

// A pause as its own step.
tween_seq_wait :: proc(s: ^Tween_Seq, seconds: f32) {
    tween_seq_add(s, tween_wait(s.ts, seconds))
}

// True when the last step has finished (the whole sequence).
tween_seq_done :: proc "contextless" (s: ^Tween_Seq) -> bool {
    for id in s.cur[:s.ncur] { if !tween_finished(s.ts, id) { return false } }
    return true
}
