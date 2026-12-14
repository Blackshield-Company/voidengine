package voidengine

// ============================================================================
// adaptive_music: music that follows the game, on the Audio_Stream's clock.
//
//   Vertical:   a section is a set of layers (stems) of the same length that
//               loop together, sample-locked; an intensity 0..1 fades each
//               layer in or out (its threshold), starting on the next beat.
//   Horizontal: sections change on a musical boundary (the next beat, bar or
//               the end of the section's loop): the old layers stop and the
//               new ones start on the same sample, scheduled ahead on the
//               stream (sample-exact, not "about the next frame").
//   Stingers:   one-shots quantised to the next beat or bar, ducking the
//               music bus under them (when a mixer is given).
//   States:     named states (section + intensity) chosen from a game
//               parameter such as "danger" 0..1, with hysteresis so the music
//               does not flap at a threshold.
//
//   m: ve.Adaptive_Music
//   ve.adaptive_music_init(&m, &stream, bpm = 105, meter = 4, mixer = &sfx.mixer)
//   calm := ve.adaptive_music_section(&m, "calm", bars = 4, layers = {pad, arp, perc}, thresholds = {0, 0.3, 0.7})
//   ve.adaptive_music_state(&m, "explore", "calm", intensity = 0.2, enter = 0)
//   ve.adaptive_music_state(&m, "combat", "fight", intensity = 0.9, enter = 0.5)
//   ve.adaptive_music_start(&m, "explore")
//   each frame: ve.adaptive_music_set_param(&m, danger); ve.adaptive_music_update(&m)
//   ve.adaptive_music_stinger(&m, quest_src, .Bar)
//
// Sources are Audio_Stream sources (audio_stream_add_source); generated
// stems: music_stem_samples / music_stinger_samples below. At 44.1 kHz a
// tempo whose beat is a whole number of samples (105, 120, 126, 140 BPM ...)
// keeps every loop and boundary exact; others round each boundary to the
// nearest sample (never more than half a sample off the grid).
// ============================================================================

import "core:fmt"
import "core:math"

MUSIC_MAX_SECTIONS :: 8
MUSIC_MAX_LAYERS :: 6
MUSIC_MAX_STATES :: 8
MUSIC_LOG :: 16

Music_Quant :: enum u8 {
    Now,     // the next sample the mixer reaches (after the safety margin)
    Beat,
    Bar,
    Section, // the end of the current section's loop
}

Music_Section :: struct {
    name:       string,
    bars:       int,
    layers:     [MUSIC_MAX_LAYERS]int, // stream sources
    thresholds: [MUSIC_MAX_LAYERS]f32, // a layer plays while intensity >= its threshold
    gains:      [MUSIC_MAX_LAYERS]f32, // its level when on
    nlayers:    int,
}

Music_State :: struct {
    name:      string,
    section:   int,
    intensity: f32,
    enter:     f32, // the parameter at or above which this state is chosen (the highest wins)
}

Music_Event_Kind :: enum u8 { Start, Section, Layers, Stinger, State }

// What happened and when: `requested` is the stream frame of the call,
// `at` the frame it takes effect (a boundary).
Music_Event :: struct {
    kind:      Music_Event_Kind,
    from, to:  int, // sections or states
    requested: u64,
    at:        u64,
}

Adaptive_Music :: struct {
    st:        ^Audio_Stream,
    mixer:     ^Audio_Mixer, // stingers duck the Music bus here (nil: no ducking)
    bpm:       f64,
    meter:     int,
    bus:       Audio_Bus,
    gain:      f32,
    sections:  [MUSIC_MAX_SECTIONS]Music_Section,
    nsections: int,
    states:    [MUSIC_MAX_STATES]Music_State,
    nstates:   int,
    // playing
    playing:   bool,
    section:   int,  // current (-1 none)
    origin:    u64,  // frame the current section's loop started (beat 0)
    voices:    [MUSIC_MAX_LAYERS]Audio_Voice_Handle,
    pending:   int,  // section scheduled to start (-1 none)
    switch_at: u64,
    next_voices: [MUSIC_MAX_LAYERS]Audio_Voice_Handle,
    // intensity
    intensity: f32, // target
    layer_on:  [MUSIC_MAX_LAYERS]bool,
    fade_at:   u64,  // frame the pending layer change applies (0: none)
    fade_on:   [MUSIC_MAX_LAYERS]bool,
    fade_beats: f32, // a layer fades over this many beats (1)
    // states
    state:     int,
    param:     f32,
    hysteresis: f32, // leave a state only when the parameter falls this far under its enter
    // stingers
    stinger_duck: f32, // music duck under a stinger (0..1)
    duck_at:   u64,
    duck_hold: f32,
    // the log
    log:       [MUSIC_LOG]Music_Event,
    nlog:      int,  // total (the ring keeps the last MUSIC_LOG)
}

adaptive_music_init :: proc(m: ^Adaptive_Music, st: ^Audio_Stream, bpm: f64, meter := 4, mixer: ^Audio_Mixer = nil, bus := Audio_Bus.Music, gain: f32 = 1) {
    m^ = {st = st, mixer = mixer, bpm = max(bpm, 1), meter = max(meter, 1), bus = bus, gain = gain,
          section = -1, pending = -1, state = -1, hysteresis = 0.1, fade_beats = 1, stinger_duck = 0.45}
    for &v in m.voices { v = AUDIO_VOICE_NONE }
    for &v in m.next_voices { v = AUDIO_VOICE_NONE }
}

// A section: `bars` bars of layers (sources of that length; they loop).
// thresholds[i]: the intensity layer i comes in at (0: always). Returns its
// index (-1 when full).
adaptive_music_section :: proc(m: ^Adaptive_Music, name: string, bars: int, layers: []int, thresholds: []f32, gains: []f32 = nil) -> int {
    if m.nsections >= MUSIC_MAX_SECTIONS { return -1 }
    s := &m.sections[m.nsections]
    s^ = {name = name, bars = max(bars, 1)}
    for src, i in layers {
        if i >= MUSIC_MAX_LAYERS { break }
        s.layers[i] = src
        s.thresholds[i] = i < len(thresholds) ? thresholds[i] : 0
        s.gains[i] = i < len(gains) ? gains[i] : 1
        s.nlayers += 1
    }
    m.nsections += 1
    return m.nsections - 1
}

adaptive_music_find_section :: proc(m: ^Adaptive_Music, name: string) -> int {
    for i in 0 ..< m.nsections { if m.sections[i].name == name { return i } }
    return -1
}

// A state: a section at an intensity, chosen when the parameter is at or
// above `enter` (the state with the highest enter that the parameter reaches).
adaptive_music_state :: proc(m: ^Adaptive_Music, name, section: string, intensity: f32, enter: f32) -> int {
    sec := adaptive_music_find_section(m, section)
    if sec < 0 || m.nstates >= MUSIC_MAX_STATES { return -1 }
    m.states[m.nstates] = {name = name, section = sec, intensity = clampv(intensity, f32(0), 1), enter = enter}
    m.nstates += 1
    return m.nstates - 1
}

adaptive_music_find_state :: proc(m: ^Adaptive_Music, name: string) -> int {
    for i in 0 ..< m.nstates { if m.states[i].name == name { return i } }
    return -1
}

// Frames per beat and per bar (fractional).
adaptive_music_beat_frames :: proc(m: ^Adaptive_Music) -> f64 { return 60 / m.bpm * f64(m.st.rate) }
adaptive_music_bar_frames :: proc(m: ^Adaptive_Music) -> f64 { return adaptive_music_beat_frames(m) * f64(m.meter) }

// The first boundary of kind q at or after frame `from`, on the grid of the
// current section (beat 0 = its origin).
adaptive_music_boundary :: proc(m: ^Adaptive_Music, q: Music_Quant, from: u64) -> u64 {
    if !m.playing || q == .Now { return from }
    step: f64
    switch q {
    case .Now: return from
    case .Beat: step = adaptive_music_beat_frames(m)
    case .Bar: step = adaptive_music_bar_frames(m)
    case .Section:
        bars := m.section >= 0 ? m.sections[m.section].bars : 1
        step = adaptive_music_bar_frames(m) * f64(bars)
    }
    if from <= m.origin { return m.origin }
    k := math.ceil((f64(from - m.origin) - 0.5) / step) // within half a sample of a boundary counts as on it
    return m.origin + u64(math.round(k * step))
}

// Frames that must lie between now and a scheduled change so the mixer has
// not passed it by the time both halves are scheduled (one device block; 0
// for a virtual stream, which only mixes when advanced).
@(private = "file")
music_margin :: proc(m: ^Adaptive_Music) -> u64 {
    return m.st.attached ? u64(m.st.block_frames) : 0
}

@(private = "file")
music_log :: proc(m: ^Adaptive_Music, e: Music_Event) {
    m.log[m.nlog % MUSIC_LOG] = e
    m.nlog += 1
}

// The last event of a kind (ok false when none is in the ring).
adaptive_music_last :: proc(m: ^Adaptive_Music, kind: Music_Event_Kind) -> (e: Music_Event, ok: bool) {
    for k in 0 ..< min(m.nlog, MUSIC_LOG) {
        i := (m.nlog - 1 - k) % MUSIC_LOG
        if m.log[i].kind == kind { return m.log[i], true }
    }
    return {}, false
}

@(private = "file")
music_layers_for :: proc(m: ^Adaptive_Music, sec: int, intensity: f32) -> (on: [MUSIC_MAX_LAYERS]bool) {
    s := &m.sections[sec]
    for i in 0 ..< s.nlayers { on[i] = intensity >= s.thresholds[i] }
    return
}

@(private = "file")
music_start_layers :: proc(m: ^Adaptive_Music, sec: int, at: u64) -> (vs: [MUSIC_MAX_LAYERS]Audio_Voice_Handle) {
    s := &m.sections[sec]
    on := music_layers_for(m, sec, m.intensity)
    for &v in vs { v = AUDIO_VOICE_NONE }
    for i in 0 ..< s.nlayers {
        g := on[i] ? s.gains[i] * m.gain : 0
        vs[i] = audio_stream_play(m.st, s.layers[i], {bus = m.bus, gain = g, loop = true, at = at, priority = 100})
    }
    return
}

// Start playing in a state (or a section by name when no state has it) on
// the next sample the mixer reaches.
adaptive_music_start :: proc(m: ^Adaptive_Music, state_or_section: string) -> bool {
    st := adaptive_music_find_state(m, state_or_section)
    sec := st >= 0 ? m.states[st].section : adaptive_music_find_section(m, state_or_section)
    if sec < 0 { return false }
    adaptive_music_stop(m, 0)
    if st >= 0 { m.state = st; m.intensity = m.states[st].intensity }
    now := audio_stream_now(m.st)
    at := now + music_margin(m)
    m.voices = music_start_layers(m, sec, at)
    m.layer_on = music_layers_for(m, sec, m.intensity)
    m.section, m.origin, m.playing, m.pending = sec, at, true, -1
    music_log(m, {kind = .Start, from = -1, to = sec, requested = now, at = at})
    return true
}

// Stop everything (fading over fade_s).
adaptive_music_stop :: proc(m: ^Adaptive_Music, fade_s: f32 = 0.5) {
    for &v in m.voices { audio_stream_stop(m.st, v, fade_s = fade_s); v = AUDIO_VOICE_NONE }
    for &v in m.next_voices { audio_stream_stop(m.st, v); v = AUDIO_VOICE_NONE }
    m.playing, m.pending, m.fade_at = false, -1, 0
}

// Change section on the next boundary of kind q: the current layers stop
// and the new ones start on that sample. Returns the frame (0: no change).
adaptive_music_goto :: proc(m: ^Adaptive_Music, section: int, q := Music_Quant.Bar) -> u64 {
    if section < 0 || section >= m.nsections { return 0 }
    if !m.playing {
        if !adaptive_music_start(m, m.sections[section].name) { return 0 }
        return m.origin
    }
    if section == m.section && m.pending < 0 { return 0 }
    if m.pending >= 0 { // a newer request replaces one not yet reached
        for &v in m.next_voices { audio_stream_stop(m.st, v); v = AUDIO_VOICE_NONE }
        for v in m.voices { audio_stream_cancel_stop(m.st, v) }
        m.pending = -1
        if section == m.section { return 0 }
    }
    now := audio_stream_now(m.st)
    at := adaptive_music_boundary(m, q, now + music_margin(m))
    for v in m.voices { audio_stream_stop(m.st, v, at = at) }
    m.next_voices = music_start_layers(m, section, at)
    m.pending, m.switch_at = section, at
    music_log(m, {kind = .Section, from = m.section, to = section, requested = now, at = at})
    return at
}

// Set the intensity (0..1): layers whose threshold it crosses fade in or out
// from the next beat, over fade_beats beats.
adaptive_music_set_intensity :: proc(m: ^Adaptive_Music, intensity: f32) {
    m.intensity = clampv(intensity, f32(0), 1)
    if !m.playing { return }
    sec := m.pending >= 0 ? m.pending : m.section
    want := music_layers_for(m, sec, m.intensity)
    if want == m.layer_on && m.fade_at == 0 { return }
    if m.fade_at != 0 && want == m.fade_on { return }
    now := audio_stream_now(m.st)
    m.fade_on = want
    m.fade_at = adaptive_music_boundary(m, .Beat, now + 1)
    music_log(m, {kind = .Layers, from = m.section, to = sec, requested = now, at = m.fade_at})
}

// The game parameter (danger 0..1, say): picks the state and with it the
// section and intensity. Leaving a state needs the parameter hysteresis
// under its enter.
adaptive_music_set_param :: proc(m: ^Adaptive_Music, value: f32, q := Music_Quant.Bar) {
    m.param = value
    if m.nstates == 0 { return }
    best := -1
    for i in 0 ..< m.nstates {
        s := m.states[i]
        enter := s.enter
        if i == m.state { enter -= m.hysteresis } // stay while within the hysteresis
        if value >= enter && (best < 0 || s.enter > m.states[best].enter) { best = i }
    }
    if best < 0 || best == m.state { return }
    adaptive_music_set_state(m, best, q)
}

adaptive_music_set_state :: proc(m: ^Adaptive_Music, state: int, q := Music_Quant.Bar) {
    if state < 0 || state >= m.nstates { return }
    from := m.state
    m.state = state
    s := m.states[state]
    now := audio_stream_now(m.st)
    music_log(m, {kind = .State, from = from, to = state, requested = now, at = now})
    if !m.playing { adaptive_music_start(m, s.name); return }
    m.intensity = s.intensity
    if s.section != (m.pending >= 0 ? m.pending : m.section) {
        adaptive_music_goto(m, s.section, q)
        m.fade_at = 0
    } else {
        adaptive_music_set_intensity(m, s.intensity)
    }
}

// A one-shot on the next boundary of kind q (Beat or Bar), at gain, on the
// Ui bus by default; the music ducks under it when the music has a mixer.
// Returns the frame it starts on.
adaptive_music_stinger :: proc(m: ^Adaptive_Music, src: int, q := Music_Quant.Beat, gain: f32 = 1, bus := Audio_Bus.Ui) -> u64 {
    now := audio_stream_now(m.st)
    at := adaptive_music_boundary(m, q, now + music_margin(m))
    if audio_stream_play(m.st, src, {bus = bus, gain = gain, at = at, priority = 90}) == AUDIO_VOICE_NONE { return 0 }
    m.duck_at = at
    m.duck_hold = f32(audio_stream_source_seconds(m.st, src)) * 0.6
    music_log(m, {kind = .Stinger, from = src, to = src, requested = now, at = at})
    return at
}

// Once a frame (after the stream advanced): applies layer fades that came
// due, completes section changes, ducks under stingers as they begin.
adaptive_music_update :: proc(m: ^Adaptive_Music) {
    if !m.playing { return }
    now := audio_stream_now(m.st)
    if m.pending >= 0 && now >= m.switch_at {
        m.voices = m.next_voices
        for &v in m.next_voices { v = AUDIO_VOICE_NONE }
        m.section, m.origin, m.pending = m.pending, m.switch_at, -1
        m.layer_on = music_layers_for(m, m.section, m.intensity)
    }
    if m.fade_at != 0 && now >= m.fade_at && m.pending < 0 {
        s := &m.sections[m.section]
        ramp := f32(60 / m.bpm) * m.fade_beats
        for i in 0 ..< s.nlayers {
            if m.fade_on[i] == m.layer_on[i] { continue }
            audio_stream_voice_gain(m.st, m.voices[i], m.fade_on[i] ? s.gains[i] * m.gain : 0, ramp)
        }
        m.layer_on = m.fade_on
        m.fade_at = 0
    }
    if m.duck_at != 0 && now >= m.duck_at {
        if m.mixer != nil { audio_mixer_duck(m.mixer, m.bus, m.stinger_duck, m.duck_hold, 0.05, 0.6) }
        m.duck_at = 0
    }
}

// Where the music is: bar and beat (1-based) in the current section.
adaptive_music_position :: proc(m: ^Adaptive_Music) -> (bar: int, beat: int, frac: f64) {
    if !m.playing { return }
    now := audio_stream_now(m.st)
    if now < m.origin { return 1, 1, 0 }
    b := f64(now - m.origin) / adaptive_music_beat_frames(m)
    bars := m.sections[m.section].bars
    beat_i := int(b)
    return (beat_i / m.meter) % max(bars, 1) + 1, beat_i % m.meter + 1, b - f64(beat_i)
}

// Lines for a debug overlay (temp allocator).
adaptive_music_debug_lines :: proc(m: ^Adaptive_Music) -> []string {
    lines := make([dynamic]string, context.temp_allocator)
    state := m.state >= 0 ? m.states[m.state].name : "-"
    sec := m.section >= 0 ? m.sections[m.section].name : "-"
    bar, beat, _ := adaptive_music_position(m)
    append(&lines, fmt.tprintf("state %s   param %.2f   intensity %.2f", state, m.param, m.intensity))
    append(&lines, fmt.tprintf("section %s   bar %d beat %d   %.0f BPM %d/4", sec, bar, beat, m.bpm, m.meter))
    if m.pending >= 0 {
        append(&lines, fmt.tprintf("-> %s at frame %d (in %d)", m.sections[m.pending].name, m.switch_at, i64(m.switch_at) - i64(audio_stream_now(m.st))))
    }
    if e, ok := adaptive_music_last(m, .Section); ok {
        bar_f := adaptive_music_bar_frames(m)
        append(&lines, fmt.tprintf("last change: frame %d (requested %d, waited %.2f bars)", e.at, e.requested, f64(e.at - e.requested) / bar_f))
    }
    if e, ok := adaptive_music_last(m, .Stinger); ok {
        append(&lines, fmt.tprintf("last stinger: frame %d (requested %d)", e.at, e.requested))
    }
    return lines[:]
}

// The overlay: the lines and a bar per layer (its gain now).
adaptive_music_debug_draw :: proc(m: ^Adaptive_Music, ui: ^Ui, pos: [2]f32, scale: f32 = 1) {
    lines := adaptive_music_debug_lines(m)
    lh := 12 * scale
    w := 300 * scale
    nl := m.section >= 0 ? m.sections[m.section].nlayers : 0
    h := f32(len(lines)) * lh + f32(nl) * lh + 14 * scale
    ui_rect(ui, {pos.x, pos.y, w, h}, {8, 10, 20, 210})
    y := pos.y + 6 * scale
    for l in lines {
        ui_text_scaled(ui, pos.x + 6 * scale, y, l, {200, 230, 255, 255}, scale)
        y += lh
    }
    if m.section < 0 { return }
    s := &m.sections[m.section]
    for i in 0 ..< nl {
        g: f32
        sync_gain: {
            if m.voices[i].index < 0 { break sync_gain }
            v := &m.st.voices[m.voices[i].index]
            if v.active && v.gen == m.voices[i].gen { g = v.gain_now }
        }
        ui_text_scaled(ui, pos.x + 6 * scale, y, fmt.tprintf("L%d >=%.2f", i, s.thresholds[i]), {170, 180, 210, 255}, scale)
        bx := pos.x + 90 * scale
        bw := w - 100 * scale
        ui_rect(ui, {bx, y + 2 * scale, bw, lh - 4 * scale}, {40, 44, 70, 255})
        ui_rect(ui, {bx, y + 2 * scale, bw * clampv(g / max(s.gains[i] * m.gain, 0.001), f32(0), 1), lh - 4 * scale}, m.layer_on[i] ? Ui_Color{90, 220, 160, 255} : Ui_Color{200, 120, 90, 255})
        y += lh
    }
}

// ---------------------------------------------------------------------------
// Generated stems and stingers
// ---------------------------------------------------------------------------

Music_Stem_Kind :: enum u8 {
    Pad,    // soft sustained chords (sines with a slow swell)
    Arp,    // plucked eighth-note arpeggio
    Bass,   // saw bass on the root, eighths
    Drums,  // kick on 1 and 3, snare on 2 and 4, hats on eighths
    Pulse,  // soft kick on every beat and a shaker (light percussion)
    Lead,   // square lead riff, a two-bar phrase
}

Music_Stinger_Kind :: enum u8 {
    Rise,   // a bright rising arpeggio with a bell (success, quest complete)
    Hit,    // a low boom with a noise burst (danger, alarm)
}

// Chords as MIDI notes, one per bar (cycled).
MUSIC_CHORDS_CALM := [4][3]f32{{62, 65, 69}, {58, 62, 65}, {65, 69, 72}, {60, 64, 67}} // Dm Bb F C
MUSIC_CHORDS_TENSE := [4][3]f32{{57, 60, 64}, {53, 57, 60}, {55, 59, 62}, {52, 56, 59}} // Am F G E

@(private = "file")
midi_hz :: proc "contextless" (n: f32) -> f32 { return 440 * math.pow(2, (n - 69) / 12) }

@(private = "file")
stem_rand :: proc "contextless" (s: ^u32) -> f32 {
    x := s^
    x ~= x << 13
    x ~= x >> 17
    x ~= x << 5
    s^ = x
    return f32(x & 0xffffff) / f32(0x800000) - 1 // -1..1
}

@(private = "file")
stem_note :: proc(acc: []f32, start: int, hz, length, gain: f32, wave: Audio_Sfx_Wave, bright: f32, attack: f32 = 0.004) {
    R :: f32(AUDIO_SYNTH_RATE)
    n := len(acc)
    count := int(length * R)
    ph, lp: f32
    for j in 0 ..< count {
        tt := f32(j) / R
        ph += hz / R
        ph -= math.floor(ph)
        w: f32
        switch wave {
        case .Saw: w = 2 * ph - 1
        case .Square: w = ph < 0.5 ? 0.8 : -0.8
        case .Triangle: w = 4 * abs(ph - 0.5) - 1
        case .Sine: w = math.sin(2 * math.PI * ph)
        }
        a := bright * math.exp(-5 * tt) + 0.03
        lp += min(a, 1) * (w - lp)
        env := min(tt / attack, 1) * math.exp(-tt / max(length * 0.5, 0.01))
        acc[(start + j) %% n] += lp * env * gain // wraps: the loop is seamless
    }
}

// A loopable stem: `bars` bars of 4 beats at bpm over the chords. Mono 16-bit
// at AUDIO_SYNTH_RATE, peak under -3 dBFS. Deterministic for its arguments.
music_stem_samples :: proc(kind: Music_Stem_Kind, chords: [4][3]f32, seed: u32, bpm: f64, bars: int, allocator := context.allocator) -> []i16 {
    R :: f64(AUDIO_SYNTH_RATE)
    beat := 60 / max(bpm, 20)
    nb := max(bars, 1)
    n := int(math.round(f64(nb * 4) * beat * R))
    acc := make([]f32, n, context.temp_allocator)
    rs := seed * 2654435761 + u32(kind) * 97 + 1
    at :: proc(beats: f64, beat: f64) -> int { return int(math.round(beats * beat * f64(AUDIO_SYNTH_RATE))) }
    switch kind {
    case .Pad:
        for bar in 0 ..< nb {
            ch := chords[bar % 4]
            for k in 0 ..< 3 {
                hz := midi_hz(ch[k])
                start := at(f64(bar * 4), beat)
                length := int(4 * beat * R)
                for j in 0 ..< length + int(0.3 * R) { // a short overlap into the next bar
                    t := f32(j) / f32(R)
                    env := min(t / 0.4, 1) * (j < length ? 1 : f32(1 - f64(j - length) / (0.3 * R)))
                    s := math.sin(2 * math.PI * hz * t) + 0.3 * math.sin(2 * math.PI * hz * 2.003 * t)
                    acc[(start + j) %% n] += s * env * 0.09
                }
            }
        }
    case .Arp:
        ARP := [8]int{0, 1, 2, 1, 0, 2, 1, 2}
        for bar in 0 ..< nb {
            ch := chords[bar % 4]
            for e in 0 ..< 8 {
                if e % 2 == 1 && stem_rand(&rs) < -0.5 { continue }
                m := ch[ARP[e]] + 12
                stem_note(acc, at(f64(bar * 4) + f64(e) * 0.5, beat), midi_hz(m), f32(beat * 0.9), 0.16, .Triangle, 0.5)
            }
        }
    case .Bass:
        for bar in 0 ..< nb {
            root := chords[bar % 4][0] - 24
            for e in 0 ..< 8 {
                m := e == 7 ? root + 12 : root
                stem_note(acc, at(f64(bar * 4) + f64(e) * 0.5, beat), midi_hz(m), f32(beat * 0.45), 0.28, .Saw, 0.22)
            }
        }
    case .Drums, .Pulse:
        for bar in 0 ..< nb {
            for b in 0 ..< 4 {
                kick := kind == .Pulse || b % 2 == 0
                if kick {
                    ks := at(f64(bar * 4 + b), beat)
                    kp: f32
                    for j in 0 ..< int(0.2 * R) {
                        tt := f32(j) / f32(R)
                        kp += (48 + 100 * math.exp(-28 * tt)) / f32(R)
                        acc[(ks + j) %% n] += math.sin(2 * math.PI * kp) * math.exp(-12 * tt) * (kind == .Pulse ? 0.3 : 0.5)
                    }
                }
                if kind == .Drums && b % 2 == 1 { // snare: noise and a tone
                    ss := at(f64(bar * 4 + b), beat)
                    for j in 0 ..< int(0.18 * R) {
                        tt := f32(j) / f32(R)
                        x := stem_rand(&rs)
                        acc[(ss + j) %% n] += (x * 0.28 + math.sin(2 * math.PI * 190 * tt) * 0.15) * math.exp(-18 * tt)
                    }
                }
                for h in 0 ..< 2 { // hats (Drums) / shaker (Pulse) on the eighths
                    hs := at(f64(bar * 4 + b) + f64(h) * 0.5, beat)
                    prev: f32
                    g: f32 = kind == .Drums ? 0.12 : 0.06
                    decay: f32 = kind == .Drums ? 60 : 30
                    for j in 0 ..< int(0.06 * R) {
                        tt := f32(j) / f32(R)
                        x := stem_rand(&rs)
                        hp := x - prev // a crude high-pass
                        prev = x
                        acc[(hs + j) %% n] += hp * math.exp(-decay * tt) * g * (h == 1 ? 1 : 0.6)
                    }
                }
            }
        }
    case .Lead:
        RIFF := [8]int{0, 2, 1, 2, 0, 1, 2, -1} // chord tones per eighth; -1 rest
        for bar in 0 ..< nb {
            ch := chords[bar % 4]
            for e in 0 ..< 8 {
                k := RIFF[(e + bar * 3) % 8]
                if k < 0 { continue }
                m := ch[k] + 12 + (bar % 2 == 1 && e >= 4 ? 12 : 0)
                stem_note(acc, at(f64(bar * 4) + f64(e) * 0.5, beat), midi_hz(m), f32(beat * 0.4), 0.11, .Square, 0.35)
            }
        }
    }
    out := make([]i16, n, allocator)
    for v, i in acc { out[i] = i16(math.tanh(v) * 0.7 * 32767) }
    return out
}

// A stinger in the key of root (MIDI), about a bar long at bpm.
music_stinger_samples :: proc(kind: Music_Stinger_Kind, root: f32, bpm: f64, allocator := context.allocator) -> []i16 {
    R :: f64(AUDIO_SYNTH_RATE)
    beat := 60 / max(bpm, 20)
    n := int(beat * 4 * R)
    acc := make([]f32, n + int(0.5 * R), context.temp_allocator)
    switch kind {
    case .Rise:
        STEPS := [6]f32{0, 4, 7, 12, 16, 19}
        for s, i in STEPS {
            start := int(f64(i) * beat * 0.25 * R)
            hz := midi_hz(root + 12 + s)
            for j in 0 ..< int(1.2 * R) {
                if start + j >= len(acc) { break }
                t := f32(j) / f32(R)
                v := math.sin(2 * math.PI * hz * t) + 0.35 * math.sin(2 * math.PI * hz * 3.01 * t) * math.exp(-6 * t)
                acc[start + j] += v * math.exp(-3 * t) * min(t / 0.003, 1) * 0.22
            }
        }
    case .Hit:
        rs := u32(0x9e3779b9)
        p: f32
        for j in 0 ..< len(acc) {
            t := f32(j) / f32(R)
            p += (38 + 60 * math.exp(-10 * t)) / f32(R)
            boom := math.sin(2 * math.PI * p) * math.exp(-3.5 * t) * 0.7
            noise := stem_rand(&rs) * math.exp(-14 * t) * 0.35
            acc[j] += boom + noise
        }
    }
    out := make([]i16, len(acc), allocator)
    for v, i in acc { out[i] = i16(math.tanh(v) * 0.75 * 32767) }
    return out
}
