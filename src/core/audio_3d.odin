package voidengine

// ============================================================================
// audio_3d: sounds in a 3D world on the Audio_Stream (audio_stream.odin),
// building on the listener and falloff of audio_spatial.odin.
//
//   Distance curves: inverse (as audio_spatial), linear, inverse square,
//                    logarithmic, or a custom table of points.
//   Doppler:         pitch from the listener's and the source's velocities
//                    along the line between them (speed of sound 343 m/s,
//                    a scale to exaggerate or calm it).
//   Occlusion:       a hook the game answers with a raycast (0 clear .. 1
//                    fully blocked); the sound is lowered and low-passed,
//                    smoothed so it does not click as walls pass.
//   Reverb zones:    boxes with a preset (room, hall, cave, outdoor); the
//                    listener's zone sets the stream's reverb, each emitter
//                    sends to it by its own amount.
//   Priority:        the stream's voice limit steals the lowest priority,
//                    then the quietest voice.
//
//   w: ve.Audio_World
//   ve.audio_world_init(&w, &stream)
//   w.occlusion, w.occlusion_user = my_raycast, &level   // optional
//   e := ve.audio_world_emit(&w, src, pos, {loop = true, gain = 0.8, falloff = ...})
//   each frame: ve.audio_world_listener(&w, listener, velocity)
//               ve.audio_world_move(&w, e, pos, vel)
//               ve.audio_world_update(&w, dt)
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"

AUDIO_SPEED_OF_SOUND :: f32(343)
AUDIO_WORLD_MAX_EMITTERS :: 32
AUDIO_WORLD_MAX_ZONES :: 16
AUDIO_OCCLUDED_GAIN :: f32(0.25)     // fully occluded: -12 dB ...
AUDIO_OCCLUDED_LOWPASS :: f32(700)   // ... and low-passed to 700 Hz
AUDIO_LOWPASS_OPEN :: f32(20000)

Audio_Curve :: enum u8 {
    Inverse,         // min / (min + rolloff (d - min)) (audio_spatial's model)
    Linear,          // straight down from min to max
    Inverse_Square,  // (min / d)^2 scaled by rolloff
    Log,             // 1 - log(d / min) / log(max / min): even loudness steps per doubling
    Custom,          // the points table
}

AUDIO_CURVE_MAX_POINTS :: 8

// A falloff with a curve. points: (distance, gain) pairs, distance rising,
// linear between them, for Custom. Every curve is 1 inside min_distance and
// 0 at max_distance (the last 10 % fades out, as audio_attenuation).
Audio_Falloff3D :: struct {
    using base: Audio_Falloff,
    curve:      Audio_Curve,
    points:     [AUDIO_CURVE_MAX_POINTS][2]f32,
    npoints:    int,
}

AUDIO_FALLOFF3D_DEFAULT :: Audio_Falloff3D{base = AUDIO_FALLOFF_DEFAULT, curve = .Inverse}

audio_curve_gain :: proc(distance: f32, falloff: Audio_Falloff3D) -> f32 {
    f := falloff
    lo := max(f.min_distance, 1e-4)
    hi := max(f.max_distance, lo + 1e-4)
    d := max(distance, 0)
    if f.curve == .Custom && f.npoints > 0 {
        p := f.points[:f.npoints]
        if d <= p[0].x { return clampv(p[0].y, f32(0), 1) }
        for i in 1 ..< len(p) {
            if d <= p[i].x {
                t := (d - p[i - 1].x) / max(p[i].x - p[i - 1].x, 1e-6)
                return clampv(p[i - 1].y + (p[i].y - p[i - 1].y) * t, f32(0), 1)
            }
        }
        return clampv(p[len(p) - 1].y, f32(0), 1)
    }
    if d <= lo { return 1 }
    if d >= hi { return 0 }
    g: f32
    switch f.curve {
    case .Inverse, .Custom: g = lo / (lo + max(f.rolloff, 0) * (d - lo))
    case .Linear: g = 1 - (d - lo) / (hi - lo)
    case .Inverse_Square:
        r := lo / (lo + max(f.rolloff, 0) * (d - lo))
        g = r * r
    case .Log: g = 1 - math.ln(d / lo) / math.ln(hi / lo)
    }
    edge := hi - 0.1 * (hi - lo)
    if d > edge { g *= (hi - d) / max(hi - edge, 1e-6) }
    return clampv(g, f32(0), 1)
}

// The doppler pitch ratio heard at the listener: (c - v_l . u) / (c - v_s . u)
// with u the unit vector from source to listener; velocities along u are
// clamped to half the speed of sound. scale 0 turns it off, 1 is physical.
audio_doppler_ratio :: proc(listener_pos, listener_vel, source_pos, source_vel: [3]f32, c := AUDIO_SPEED_OF_SOUND, scale: f32 = 1) -> f32 {
    to := listener_pos - source_pos
    d := linalg.length(to)
    if d < 1e-4 || scale <= 0 { return 1 }
    u := to / d
    vl := clampv(linalg.dot(listener_vel, u) * scale, -c * 0.5, c * 0.5)
    vs := clampv(linalg.dot(source_vel, u) * scale, -c * 0.5, c * 0.5)
    return (c - vl) / (c - vs)
}

// Occlusion 0..1 between two points (the game's raycast). 0: clear.
Audio_Occlusion_Proc :: #type proc(user: rawptr, from, to: [3]f32) -> f32

Audio_Zone :: struct {
    lo, hi: [3]f32,
    preset: Audio_Reverb_Preset,
    send:   f32, // how wet sounds inside it are (0..1)
}

Audio_Emit_Params :: struct {
    bus:      Audio_Bus,
    gain:     f32,  // 0 means 1
    pitch:    f32,  // 0 means 1 (an engine's rev is pitch)
    loop:     bool,
    priority: f32,
    falloff:  Audio_Falloff3D, // zero means AUDIO_FALLOFF3D_DEFAULT
    doppler:  f32,  // 0 means 1
    send:     f32,  // reverb send at full (scaled by the zone); 0 means the zone's
    occludes: bool, // ask the occlusion hook for this one (default on through audio_world_emit)
}

Audio_Emitter :: struct {
    active:    bool,
    voice:     Audio_Voice_Handle,
    params:    Audio_Emit_Params,
    position:  [3]f32,
    velocity:  [3]f32,
    occlusion: f32, // smoothed
    // what was applied last update (debug, checks)
    gain, pan, ratio, lowpass, send, distance: f32,
}

Audio_World :: struct {
    st:              ^Audio_Stream,
    listener:        Audio_Listener,
    listener_vel:    [3]f32,
    occlusion:       Audio_Occlusion_Proc,
    occlusion_user:  rawptr,
    occlusion_rate:  f32, // how fast occlusion follows (per second)
    doppler_scale:   f32,
    speed_of_sound:  f32,
    emitters:        [AUDIO_WORLD_MAX_EMITTERS]Audio_Emitter,
    zones:           [AUDIO_WORLD_MAX_ZONES]Audio_Zone,
    nzones:          int,
    zone:            int, // the listener's (-1: none)
    zone_send:       f32,
    outdoor:         Audio_Reverb_Preset, // outside every zone
}

audio_world_init :: proc(w: ^Audio_World, st: ^Audio_Stream) {
    w^ = {st = st, listener = audio_listener_default(), occlusion_rate = 8, doppler_scale = 1,
          speed_of_sound = AUDIO_SPEED_OF_SOUND, zone = -2, outdoor = .Outdoor}
}

audio_world_zone :: proc(w: ^Audio_World, lo, hi: [3]f32, preset: Audio_Reverb_Preset, send: f32 = 0.35) -> int {
    if w.nzones >= AUDIO_WORLD_MAX_ZONES { return -1 }
    w.zones[w.nzones] = {lo = lo, hi = hi, preset = preset, send = send}
    w.nzones += 1
    return w.nzones - 1
}

// The zone holding a point (the last added wins where they overlap; -1 none).
audio_world_zone_at :: proc(w: ^Audio_World, p: [3]f32) -> int {
    for i := w.nzones - 1; i >= 0; i -= 1 {
        z := w.zones[i]
        if p.x >= z.lo.x && p.x <= z.hi.x && p.y >= z.lo.y && p.y <= z.hi.y && p.z >= z.lo.z && p.z <= z.hi.z { return i }
    }
    return -1
}

audio_world_listener :: proc(w: ^Audio_World, l: Audio_Listener, velocity: [3]f32 = {}) {
    w.listener = l
    w.listener_vel = velocity
}

// Start a sound at a position. Returns the emitter (-1: none free, or the
// stream refused the voice under its limit).
audio_world_emit :: proc(w: ^Audio_World, src: int, position: [3]f32, p: Audio_Emit_Params, velocity: [3]f32 = {}) -> int {
    slot := -1
    for e, i in w.emitters { if !e.active { slot = i; break } }
    if slot < 0 { return -1 }
    q := p
    if q.gain <= 0 { q.gain = 1 }
    if q.pitch <= 0 { q.pitch = 1 }
    if q.doppler <= 0 { q.doppler = 1 }
    if q.falloff.max_distance <= 0 { q.falloff = AUDIO_FALLOFF3D_DEFAULT }
    e := &w.emitters[slot]
    e^ = {active = true, params = q, position = position, velocity = velocity}
    e.occlusion = audio_world_occlusion(w, position, q)
    mix := audio_emitter_mix(w, e)
    e.voice = audio_stream_play(w.st, src, {bus = q.bus, gain = mix.gain, pan = mix.pan, pitch = mix.ratio * q.pitch,
        loop = q.loop, priority = q.priority, lowpass = mix.lowpass < AUDIO_LOWPASS_OPEN ? mix.lowpass : 0, send = mix.send})
    if e.voice == AUDIO_VOICE_NONE { e.active = false; return -1 }
    audio_emitter_store(e, mix)
    return slot
}

audio_world_move :: proc(w: ^Audio_World, e: int, position: [3]f32, velocity: [3]f32 = {}) {
    if e < 0 || e >= AUDIO_WORLD_MAX_EMITTERS || !w.emitters[e].active { return }
    w.emitters[e].position = position
    w.emitters[e].velocity = velocity
}

// An emitter's base gain and pitch (an engine: rev -> pitch, throttle -> gain).
audio_world_set :: proc(w: ^Audio_World, e: int, gain: f32, pitch: f32) {
    if e < 0 || e >= AUDIO_WORLD_MAX_EMITTERS || !w.emitters[e].active { return }
    w.emitters[e].params.gain = max(gain, 0)
    w.emitters[e].params.pitch = max(pitch, 0.05)
}

audio_world_stop :: proc(w: ^Audio_World, e: int, fade_s: f32 = 0.1) {
    if e < 0 || e >= AUDIO_WORLD_MAX_EMITTERS || !w.emitters[e].active { return }
    audio_stream_stop(w.st, w.emitters[e].voice, fade_s = fade_s)
    w.emitters[e].active = false
}

audio_world_stop_all :: proc(w: ^Audio_World) {
    for i in 0 ..< AUDIO_WORLD_MAX_EMITTERS { audio_world_stop(w, i, 0.05) }
}

Audio_Emitter_Mix :: struct { gain, pan, ratio, lowpass, send, distance: f32 }

@(private = "file")
audio_world_occlusion :: proc(w: ^Audio_World, pos: [3]f32, p: Audio_Emit_Params) -> f32 {
    if !p.occludes || w.occlusion == nil { return 0 }
    return clampv(w.occlusion(w.occlusion_user, w.listener.position, pos), f32(0), 1)
}

@(private = "file")
audio_emitter_store :: proc(e: ^Audio_Emitter, m: Audio_Emitter_Mix) {
    e.gain, e.pan, e.ratio, e.lowpass, e.send, e.distance = m.gain, m.pan, m.ratio, m.lowpass, m.send, m.distance
}

// What an emitter sounds like from the listener now (pure: no voices touched).
audio_emitter_mix :: proc(w: ^Audio_World, e: ^Audio_Emitter) -> (m: Audio_Emitter_Mix) {
    p := e.params
    sp := audio_spatialize(w.listener, e.position, p.falloff.base)
    m.distance = sp.distance
    occ := e.occlusion
    m.gain = audio_curve_gain(sp.distance, p.falloff) * p.gain * (1 - occ * (1 - AUDIO_OCCLUDED_GAIN))
    m.pan = sp.pan
    m.ratio = audio_doppler_ratio(w.listener.position, w.listener_vel, e.position, e.velocity, w.speed_of_sound, w.doppler_scale * p.doppler)
    // occlusion low-pass: log-interpolated from open to the occluded cut-off
    m.lowpass = occ > 0.001 ? math.exp(math.ln(AUDIO_LOWPASS_OPEN) + (math.ln(AUDIO_OCCLUDED_LOWPASS) - math.ln(AUDIO_LOWPASS_OPEN)) * occ) : AUDIO_LOWPASS_OPEN
    send := p.send > 0 ? p.send : 1
    m.send = clampv(send * w.zone_send * (0.5 + 0.5 * min(sp.distance / max(p.falloff.max_distance * 0.5, 0.01), 1)), f32(0), 1) // farther: wetter
    return
}

// Once a frame: the listener's zone sets the reverb; every emitter gets its
// gain, pan, pitch (doppler), low-pass (occlusion) and send. Voices that
// ended free their emitters.
audio_world_update :: proc(w: ^Audio_World, dt: f32) {
    z := audio_world_zone_at(w, w.listener.position)
    if z != w.zone {
        w.zone = z
        if z >= 0 {
            audio_stream_reverb(w.st, w.zones[z].preset)
            w.zone_send = w.zones[z].send
        } else {
            audio_stream_reverb(w.st, w.outdoor)
            w.zone_send = 0.12
        }
    }
    k := min(w.occlusion_rate * dt, 1)
    for &e in w.emitters {
        if !e.active { continue }
        if !audio_stream_playing(w.st, e.voice) { e.active = false; continue }
        target := audio_world_occlusion(w, e.position, e.params)
        e.occlusion += (target - e.occlusion) * k
        m := audio_emitter_mix(w, &e)
        audio_stream_voice_params(w.st, e.voice, m.pan, m.ratio * e.params.pitch, m.lowpass < AUDIO_LOWPASS_OPEN ? m.lowpass : 0, m.send)
        audio_stream_voice_gain(w.st, e.voice, m.gain, 0.03)
        audio_emitter_store(&e, m)
    }
}

// A ray against axis-aligned boxes (walls): occlusion grows with the walls
// crossed (each `per_wall`, up to 1). A ready hook for box levels; games with
// their own collision answer the hook with their own raycast.
Audio_Box_Occluders :: struct {
    boxes:    [][2][3]f32, // lo, hi
    per_wall: f32,
}

audio_box_occlusion :: proc(user: rawptr, from, to: [3]f32) -> f32 {
    o := (^Audio_Box_Occluders)(user)
    if o == nil { return 0 }
    walls: f32
    d := to - from
    for b in o.boxes {
        t0, t1: f32 = 0, 1
        hit := true
        for a in 0 ..< 3 {
            if abs(d[a]) < 1e-6 {
                if from[a] < b[0][a] || from[a] > b[1][a] { hit = false; break }
                continue
            }
            ta := (b[0][a] - from[a]) / d[a]
            tb := (b[1][a] - from[a]) / d[a]
            if ta > tb { ta, tb = tb, ta }
            t0 = max(t0, ta)
            t1 = min(t1, tb)
            if t0 > t1 { hit = false; break }
        }
        if hit { walls += 1 }
    }
    per := o.per_wall > 0 ? o.per_wall : 0.7
    return min(walls * per, 1)
}

// Lines for a debug overlay (temp allocator): the zone and each emitter's
// distance, gain (dB), pan, doppler ratio, occlusion and low-pass.
audio_world_debug_lines :: proc(w: ^Audio_World) -> []string {
    lines := make([dynamic]string, context.temp_allocator)
    zone := w.zone >= 0 ? fmt.tprintf("%v", w.zones[w.zone].preset) : fmt.tprintf("%v (outside)", w.outdoor)
    append(&lines, fmt.tprintf("reverb %s  send %.2f  voices %d/%d  stolen %d", zone, w.zone_send, audio_stream_voices_playing(w.st), w.st.max_voices, w.st.stolen))
    for e, i in w.emitters {
        if !e.active { continue }
        db := e.gain > 1e-5 ? 20 * math.log10(e.gain) : -99
        append(&lines, fmt.tprintf("#%d %5.1fm %+6.1fdB pan %+.2f doppler %.3f occ %.2f lp %5.0f", i, e.distance, db, e.pan, e.ratio, e.occlusion, e.lowpass))
    }
    return lines[:]
}

audio_world_debug_draw :: proc(w: ^Audio_World, ui: ^Ui, pos: [2]f32, scale: f32 = 1, max_lines := 10) {
    lines := audio_world_debug_lines(w)
    n := min(len(lines), max_lines)
    lh := 12 * scale
    ui_rect(ui, {pos.x, pos.y, 430 * scale, f32(n) * lh + 10 * scale}, {8, 10, 20, 205})
    for l, i in lines[:n] {
        ui_text_scaled(ui, pos.x + 6 * scale, pos.y + 5 * scale + f32(i) * lh, l, i == 0 ? Ui_Color{255, 214, 120, 255} : Ui_Color{200, 230, 255, 255}, scale)
    }
}

// ---------------------------------------------------------------------------
// Generated loops for 3D sources
// ---------------------------------------------------------------------------

// An engine loop: a sawtooth fundamental with harmonics and a firing
// rumble, `seconds` long and seamless (whole cycles), at base_hz. Pitch it
// with the emitter's pitch for revs. Mono 16-bit at AUDIO_SYNTH_RATE.
audio_engine_loop_samples :: proc(base_hz: f32 = 55, seconds: f32 = 1, allocator := context.allocator) -> []i16 {
    R :: f32(AUDIO_SYNTH_RATE)
    n := int(seconds * R)
    hz := math.round(base_hz * seconds) / seconds // whole cycles in the loop
    out := make([]i16, n, allocator)
    for i in 0 ..< n {
        t := f32(i) / R
        ph := hz * t
        saw := 2 * (ph - math.floor(ph)) - 1
        v := saw * 0.35 + math.sin(2 * math.PI * hz * 2 * t) * 0.2 + math.sin(2 * math.PI * hz * 0.5 * t) * 0.25
        fire := 0.6 + 0.4 * math.sin(2 * math.PI * hz * 0.25 * t) // a firing pulse at a quarter of it
        out[i] = i16(math.tanh(v * fire * 1.3) * 0.6 * 32767)
    }
    return out
}

// A steady tone loop (hum, alarm, machinery) of whole cycles.
audio_tone_loop_samples :: proc(hz: f32, seconds: f32 = 1, gain: f32 = 0.5, allocator := context.allocator) -> []i16 {
    R :: f32(AUDIO_SYNTH_RATE)
    n := int(seconds * R)
    f := math.round(hz * seconds) / seconds
    out := make([]i16, n, allocator)
    for i in 0 ..< n {
        t := f32(i) / R
        v := math.sin(2 * math.PI * f * t) + 0.3 * math.sin(2 * math.PI * f * 2 * t) + 0.15 * math.sin(2 * math.PI * f * 3 * t)
        out[i] = i16(v / 1.45 * gain * 32767)
    }
    return out
}
