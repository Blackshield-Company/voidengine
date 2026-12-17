package voidengine

// ============================================================================
// audio_stream: the engine's own software mix, run inside SDL_mixer's
// post-mix hook, for what SDL_mixer chunks cannot do: a sample-accurate audio
// clock (rhythm games, adaptive music, video sync), voices started and
// stopped on an exact sample, pitch (resampling: engines, doppler), per-voice
// low-pass (occlusion), a reverb send bus, snapshot mixes (bus gain and
// low-pass blends: a muffled pause menu), voice limiting by priority and a
// peak limiter so the sum never clips. SDL_mixer keeps playing its chunks
// (game_sfx, audio_mixer) as before; the stream is added on top.
//
//   st: ve.Audio_Stream
//   ve.audio_stream_init(&st)                      // a virtual clock until attached
//   ve.audio_stream_attach(&st, &e.audio)           // the device's clock from here on
//   src := ve.audio_stream_add_source(&st, "song", pcm, ve.AUDIO_SYNTH_RATE)
//   v := ve.audio_stream_play(&st, src, {bus = .Music, gain = 0.8, at = ve.audio_stream_now(&st) + 4410})
//   each frame: ve.audio_stream_sync_mixer(&st, &sfx.mixer)   // bus volumes and ducks
//   ve.audio_stream_time(&st)                      // seconds of audio mixed (smooth, for drawing)
//
// Without a device (headless runs, shots, scripted checks) the stream is
// virtual: audio_stream_advance(&st, dt) mixes into a scratch buffer, so
// voices, the clock and everything scheduled on it move exactly as with a
// device, deterministically.
//
// The mix itself (audio_stream_render) is pure and tested: sources are mono
// f32, mixed to stereo at the stream's rate.
// ============================================================================

import "base:runtime"
import "core:math"
import "core:sync"
import SDL "vendor:sdl2"
import MIX "vendor:sdl2/mixer"

AUDIO_STREAM_RATE :: 44100
AUDIO_STREAM_MAX_SOURCES :: 64
AUDIO_STREAM_MAX_VOICES :: 32
AUDIO_STREAM_BLOCK :: 256 // frames mixed per inner block (parameter smoothing step)
AUDIO_LIMIT_CEILING :: f32(0.944) // -0.5 dBFS: the limiter keeps every sample under it

Audio_Source :: struct {
    name: string,
    pcm:  []f32, // mono, -1..1 (owned)
    rate: int,
}

Audio_Voice_Params :: struct {
    bus:      Audio_Bus,
    gain:     f32,  // 0..1 (0 is allowed: fade in with audio_stream_voice_gain)
    pan:      f32,  // -1 left .. +1 right (equal power)
    pitch:    f32,  // playback rate (1 = as recorded; 0 = 1)
    loop:     bool,
    at:       u64,  // stream frame it starts on (0 or past = now)
    offset:   f64,  // source frame to start from
    priority: f32,  // voice limiting: a full stream steals the lowest priority voice at or below this
    lowpass:  f32,  // Hz, 0 = off (occlusion)
    send:     f32,  // reverb send 0..1
}

Audio_Voice :: struct {
    active:    bool,
    gen:       u32,
    src:       int,
    bus:       Audio_Bus,
    pos:       f64,  // source frame
    pitch:     f32,
    loop:      bool,
    start_at:  u64,
    stop_at:   u64,  // 0 = never
    priority:  f32,
    gain:      f32,  // target
    gain_now:  f32,
    ramp:      f32,  // gain change per frame toward the target (0: jump at the next block)
    stop_when_silent: bool, // a fade-out: free the voice when gain reaches 0
    pan:       f32,
    lowpass:   f32,  // Hz (0 off)
    lp_state:  f32,
    send:      f32,
    started:   u64,  // order of starting (oldest is stolen first among equals)
}

Audio_Voice_Handle :: struct {
    index: i32, // -1: none
    gen:   u32,
}

AUDIO_VOICE_NONE :: Audio_Voice_Handle{index = -1}

// A mix state blended to over time: per-bus gain and low-pass, and the
// reverb return level. AUDIO_SNAPSHOT_DEFAULT is "nothing changed".
Audio_Snapshot :: struct {
    gain:    [Audio_Bus]f32,
    lowpass: [Audio_Bus]f32, // Hz, 0 = off
    reverb:  f32,            // reverb return gain
}

AUDIO_SNAPSHOT_DEFAULT :: Audio_Snapshot{gain = {.Music = 1, .Sfx = 1, .Ui = 1, .Ambience = 1, .Voice = 1}, reverb = 1}
// The pause menu: the world muffled and lower, music a little lower, the UI as is.
AUDIO_SNAPSHOT_PAUSED :: Audio_Snapshot{
    gain = {.Music = 0.7, .Sfx = 0.45, .Ui = 1, .Ambience = 0.45, .Voice = 0.6},
    lowpass = {.Music = 2400, .Sfx = 650, .Ui = 0, .Ambience = 650, .Voice = 1200},
    reverb = 0.5,
}
// Under water / stunned: everything but the UI heavily muffled.
AUDIO_SNAPSHOT_MUFFLED :: Audio_Snapshot{
    gain = {.Music = 0.8, .Sfx = 0.8, .Ui = 1, .Ambience = 0.8, .Voice = 0.8},
    lowpass = {.Music = 500, .Sfx = 400, .Ui = 0, .Ambience = 400, .Voice = 500},
    reverb = 1.4,
}

Audio_Stream :: struct {
    mu:          sync.Mutex,
    rate:        int,
    audio:       ^AudioEngine, // when attached
    attached:    bool,
    format:      u16,
    channels:    i32,
    // the clock
    frames:      u64, // frames mixed so far
    cb_frames:   u64, // frames at the last device callback
    cb_ms:       f64, // SDL ticks (ms, sub-ms precise) at that callback
    block_frames: int, // frames per device callback (latency estimate)
    virtual_frac: f64, // audio_stream_advance remainder
    virtual_ms_base: f64, // the ticks (ms) a virtual stream's time 0 stands for
    // content
    sources:     [AUDIO_STREAM_MAX_SOURCES]Audio_Source,
    nsources:    int,
    voices:      [AUDIO_STREAM_MAX_VOICES]Audio_Voice,
    max_voices:  int, // the voice limit (<= AUDIO_STREAM_MAX_VOICES)
    started:     u64,
    stolen:      int, // voices stolen by the limit
    rejected:    int, // plays refused by the limit (nothing of lower priority to steal)
    // the mix
    bus_gain:    [Audio_Bus]f32, // from the Audio_Mixer (master * bus * duck)
    snap_from:   Audio_Snapshot,
    snap_to:     Audio_Snapshot,
    snap_t:      f32, // 0..1 progress
    snap_rate:   f32, // per second
    snap_now:    Audio_Snapshot,
    bus_lp:      [Audio_Bus][2]f32, // per-bus low-pass state (stereo)
    reverb:      Audio_Reverb,
    reverb_on:   bool,
    limit_gain:  f32,
    peak:        f32, // the largest output sample since audio_stream_meter_reset
    over:        int, // samples that would have clipped before the limiter
    // scratch (no allocation in the callback)
    mixbuf:      [AUDIO_STREAM_BLOCK * 2]f32,
    busbuf:      [Audio_Bus][AUDIO_STREAM_BLOCK * 2]f32,
    sendbuf:     [AUDIO_STREAM_BLOCK]f32,
    outbuf:      [4096 * 2]f32,
}

audio_stream_init :: proc(st: ^Audio_Stream, rate := AUDIO_STREAM_RATE) {
    audio_stream_destroy(st)
    st.rate = rate
    st.max_voices = AUDIO_STREAM_MAX_VOICES
    for &b in st.bus_gain { b = 1 }
    st.snap_from, st.snap_to, st.snap_now = AUDIO_SNAPSHOT_DEFAULT, AUDIO_SNAPSHOT_DEFAULT, AUDIO_SNAPSHOT_DEFAULT
    st.snap_t = 1
    st.limit_gain = 1
    st.block_frames = 1024
    audio_reverb_init(&st.reverb, AUDIO_REVERB_ROOM, rate)
    for &v in st.voices { v.gen = 1 }
}

audio_stream_destroy :: proc(st: ^Audio_Stream) {
    audio_stream_detach(st)
    for i in 0 ..< st.nsources { delete(st.sources[i].pcm); delete(st.sources[i].name) }
    audio_reverb_destroy(&st.reverb)
    st^ = {}
}

// ---------------------------------------------------------------------------
// Device
// ---------------------------------------------------------------------------

@(private = "file")
stream_ms_base: f64
@(private = "file")
stream_pc_base: u64

// SDL ticks in ms with sub-ms precision (the same scale as event.timestamp).
audio_ticks_ms :: proc "contextless" () -> f64 {
    if stream_pc_base == 0 {
        stream_pc_base = SDL.GetPerformanceCounter()
        stream_ms_base = f64(SDL.GetTicks())
    }
    return stream_ms_base + f64(SDL.GetPerformanceCounter() - stream_pc_base) * 1000 / f64(max(SDL.GetPerformanceFrequency(), 1))
}

@(private = "file")
audio_stream_postmix :: proc "c" (udata: rawptr, stream: [^]u8, length: i32) {
    context = runtime.default_context()
    st := (^Audio_Stream)(udata)
    if st == nil || length <= 0 { return }
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    bps := 2
    switch st.format {
    case SDL.AUDIO_F32LSB, SDL.AUDIO_S32LSB: bps = 4
    }
    ch := int(max(st.channels, 1))
    frames := int(length) / (bps * ch)
    st.cb_frames = st.frames
    st.cb_ms = audio_ticks_ms()
    st.block_frames = frames
    done := 0
    for done < frames {
        n := min(frames - done, len(st.outbuf) / 2)
        out := st.outbuf[:n * 2]
        for &x in out { x = 0 }
        audio_stream_render(st, out, n)
        for f in 0 ..< n {
            for c in 0 ..< ch {
                x := out[f * 2 + min(c, 1)]
                idx := (done + f) * ch + c
                switch st.format {
                case SDL.AUDIO_F32LSB:
                    p := ([^]f32)(stream)
                    p[idx] = math.clamp(p[idx] + x, -1, 1)
                case SDL.AUDIO_S32LSB:
                    p := ([^]i32)(stream)
                    p[idx] = i32(math.clamp(f64(p[idx]) + f64(x) * 2147483647, -2147483648, 2147483647))
                case:
                    p := ([^]i16)(stream)
                    p[idx] = i16(math.clamp(f32(p[idx]) + x * 32767, -32768, 32767))
                }
            }
        }
        done += n
    }
}

// Mix into the device from now on (SDL_mixer's post-mix hook): the clock
// becomes the device's. False without an audio device (the stream stays
// virtual). One stream per device.
audio_stream_attach :: proc(st: ^Audio_Stream, audio: ^AudioEngine) -> bool {
    if audio == nil || !audio.initialized || st.attached { return st.attached }
    freq: i32
    format: u16
    channels: i32
    if MIX.QuerySpec(&freq, &format, &channels) == 0 { return false }
    sync.mutex_lock(&st.mu)
    if int(freq) != st.rate {
        st.rate = int(freq)
        audio_reverb_init(&st.reverb, st.reverb.preset, st.rate)
    }
    st.format, st.channels = format, channels
    st.audio = audio
    st.attached = true
    sync.mutex_unlock(&st.mu)
    audio_ticks_ms()
    MIX.SetPostMix(audio_stream_postmix, st)
    return true
}

audio_stream_detach :: proc(st: ^Audio_Stream) {
    if !st.attached { return }
    MIX.SetPostMix(nil, nil)
    sync.mutex_lock(&st.mu)
    st.attached = false
    st.audio = nil
    sync.mutex_unlock(&st.mu)
}

// ---------------------------------------------------------------------------
// The clock
// ---------------------------------------------------------------------------

// Frames mixed so far: schedule on it (a voice's `at`, a bar boundary).
audio_stream_now :: proc(st: ^Audio_Stream) -> u64 {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    return st.frames
}

// Seconds of audio mixed, smooth between device callbacks (the frames at
// the last callback plus the time since, never past the block it mixed).
// Virtual streams: exactly frames / rate.
audio_stream_time :: proc(st: ^Audio_Stream) -> f64 {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    if !st.attached { return f64(st.frames) / f64(max(st.rate, 1)) }
    since := max(audio_ticks_ms() - st.cb_ms, 0) / 1000
    t := f64(st.cb_frames) / f64(st.rate) + min(since, f64(st.block_frames) / f64(st.rate))
    return t
}

// The stream time an SDL event happened at (event.timestamp, ms): input
// mapped onto the audio clock (rhythm judgement). Virtual streams use
// audio_stream_virtual_ms as their ticks.
audio_stream_time_at_ms :: proc(st: ^Audio_Stream, ticks_ms: f64) -> f64 {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    if !st.attached { return ticks_ms / 1000 - st.virtual_ms_base / 1000 }
    return f64(st.cb_frames) / f64(st.rate) + (ticks_ms - st.cb_ms) / 1000
}

// The output buffer's length in seconds (what the device has queued).
audio_stream_latency :: proc(st: ^Audio_Stream) -> f64 {
    return f64(st.block_frames) / f64(max(st.rate, 1))
}

// Virtual (headless) streams: mix dt seconds into a scratch buffer. Exact
// and deterministic; a no-op when attached (the device drives the clock).
audio_stream_advance :: proc(st: ^Audio_Stream, dt: f64) {
    if st.attached || dt <= 0 { return }
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    want := dt * f64(st.rate) + st.virtual_frac
    n := int(want)
    st.virtual_frac = want - f64(n)
    for n > 0 {
        k := min(n, len(st.outbuf) / 2)
        out := st.outbuf[:k * 2]
        for &x in out { x = 0 }
        audio_stream_render(st, out, k)
        n -= k
    }
}

// The ticks a virtual stream's time 0 corresponds to (scripted input stamps
// events with audio_stream_virtual_ms(st, t)).
audio_stream_virtual_ms :: proc "contextless" (st: ^Audio_Stream, t: f64) -> f64 { return st.virtual_ms_base + t * 1000 }

// ---------------------------------------------------------------------------
// Sources and voices
// ---------------------------------------------------------------------------

// A mono source from 16-bit PCM (or f32 with audio_stream_add_source_f32).
// The name is copied; a name already present is replaced. Returns the index
// or -1 when full. With an attached device the PCM is also registered as a
// sound so the audio check measures it.
audio_stream_add_source :: proc(st: ^Audio_Stream, name: string, pcm: []i16, rate := AUDIO_SYNTH_RATE) -> int {
    f := make([]f32, len(pcm))
    for s, i in pcm { f[i] = f32(s) / 32768 }
    idx := audio_stream_add_source_f32(st, name, f, rate)
    if idx >= 0 && st.audio != nil { audio_register_pcm(st.audio, name, pcm, rate) }
    return idx
}

// The same from f32 samples; takes ownership of pcm.
audio_stream_add_source_f32 :: proc(st: ^Audio_Stream, name: string, pcm: []f32, rate := AUDIO_SYNTH_RATE) -> int {
    if rate <= 0 { delete(pcm); return -1 }
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    for i in 0 ..< st.nsources {
        if st.sources[i].name != name { continue }
        for &v in st.voices { if v.active && v.src == i { v.active = false } }
        delete(st.sources[i].pcm)
        st.sources[i].pcm, st.sources[i].rate = pcm, rate
        return i
    }
    if st.nsources >= AUDIO_STREAM_MAX_SOURCES { delete(pcm); return -1 }
    st.sources[st.nsources] = {name = clone_string(name), pcm = pcm, rate = rate}
    st.nsources += 1
    return st.nsources - 1
}

@(private = "file")
clone_string :: proc(s: string) -> string {
    b := make([]u8, len(s))
    copy(b, s)
    return string(b)
}

audio_stream_find_source :: proc(st: ^Audio_Stream, name: string) -> int {
    for i in 0 ..< st.nsources { if st.sources[i].name == name { return i } }
    return -1
}

// Source length in seconds (0 for a bad index).
audio_stream_source_seconds :: proc(st: ^Audio_Stream, src: int) -> f64 {
    if src < 0 || src >= st.nsources { return 0 }
    s := &st.sources[src]
    return f64(len(s.pcm)) / f64(max(s.rate, 1))
}

@(private = "file")
voice_of :: proc(st: ^Audio_Stream, h: Audio_Voice_Handle) -> ^Audio_Voice {
    if h.index < 0 || int(h.index) >= AUDIO_STREAM_MAX_VOICES { return nil }
    v := &st.voices[h.index]
    if !v.active || v.gen != h.gen { return nil }
    return v
}

// Start a voice. When max_voices are playing, the lowest priority voice
// (among equals the quietest, then the oldest) is stolen if its priority is not above
// p.priority; otherwise the play is refused (AUDIO_VOICE_NONE).
audio_stream_play :: proc(st: ^Audio_Stream, src: int, p: Audio_Voice_Params) -> Audio_Voice_Handle {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    if src < 0 || src >= st.nsources { return AUDIO_VOICE_NONE }
    if st.sources[src].rate <= 0 || p.offset < 0 || math.is_nan(p.offset) || math.is_inf(p.offset) { return AUDIO_VOICE_NONE }
    playing, free_i := 0, -1
    for v, i in st.voices {
        if v.active { playing += 1 } else if free_i < 0 { free_i = i }
    }
    limit := clampv(st.max_voices, 1, AUDIO_STREAM_MAX_VOICES)
    if playing >= limit || free_i < 0 {
        victim := -1
        for v, i in st.voices {
            if !v.active || v.priority > p.priority { continue }
            w := &st.voices[max(victim, 0)]
            if victim < 0 || v.priority < w.priority ||
               (v.priority == w.priority && (v.gain_now < w.gain_now || (v.gain_now == w.gain_now && v.started < w.started))) { victim = i }
        }
        if victim < 0 { st.rejected += 1; return AUDIO_VOICE_NONE }
        st.voices[victim].active = false
        st.voices[victim].gen += 1
        st.stolen += 1
        free_i = victim
    }
    st.started += 1
    v := &st.voices[free_i]
    gen := v.gen + 1
    pitch := p.pitch > 0 ? p.pitch : 1
    v^ = {active = true, gen = gen, src = src, bus = p.bus, pos = p.offset, pitch = pitch, loop = p.loop,
          start_at = p.at, priority = p.priority, gain = p.gain, gain_now = p.gain, pan = p.pan,
          lowpass = p.lowpass, send = p.send, started = st.started}
    return {index = i32(free_i), gen = gen}
}

// Stop a voice: at a stream frame (0 = now), or fading out over fade_s.
audio_stream_stop :: proc(st: ^Audio_Stream, h: Audio_Voice_Handle, at: u64 = 0, fade_s: f32 = 0) {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    v := voice_of(st, h)
    if v == nil { return }
    if fade_s > 0 {
        v.gain = 0
        v.ramp = v.gain_now / max(fade_s * f32(st.rate), 1)
        v.stop_when_silent = true
        return
    }
    if at == 0 || at <= st.frames { v.active = false; v.gen += 1; return }
    v.stop_at = at
}

// Undo a scheduled stop (audio_stream_stop with `at`) that has not come yet.
audio_stream_cancel_stop :: proc(st: ^Audio_Stream, h: Audio_Voice_Handle) {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    if v := voice_of(st, h); v != nil { v.stop_at = 0 }
}

audio_stream_stop_all :: proc(st: ^Audio_Stream) {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    for &v in st.voices { if v.active { v.active = false; v.gen += 1 } }
}

audio_stream_playing :: proc(st: ^Audio_Stream, h: Audio_Voice_Handle) -> bool {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    return voice_of(st, h) != nil
}

// Move a voice's gain to `gain` over ramp_s seconds (0: at the next block).
audio_stream_voice_gain :: proc(st: ^Audio_Stream, h: Audio_Voice_Handle, gain: f32, ramp_s: f32 = 0) {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    v := voice_of(st, h)
    if v == nil { return }
    v.gain = max(gain, 0)
    v.ramp = ramp_s > 0 ? abs(v.gain - v.gain_now) / max(ramp_s * f32(st.rate), 1) : 0
    v.stop_when_silent = false
}

// Pan, pitch (playback rate), low-pass (Hz, 0 off) and reverb send of a voice.
audio_stream_voice_params :: proc(st: ^Audio_Stream, h: Audio_Voice_Handle, pan: f32, pitch: f32, lowpass: f32, send: f32) {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    v := voice_of(st, h)
    if v == nil { return }
    v.pan = clampv(pan, f32(-1), 1)
    v.pitch = pitch > 0 ? pitch : 1
    v.lowpass = max(lowpass, 0)
    v.send = clampv(send, f32(0), 1)
}

// Where a voice is in its source (frames; for syncing to a song).
audio_stream_voice_pos :: proc(st: ^Audio_Stream, h: Audio_Voice_Handle) -> f64 {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    v := voice_of(st, h)
    return v != nil ? v.pos : -1
}

audio_stream_voices_playing :: proc(st: ^Audio_Stream) -> (n: int) {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    for v in st.voices { if v.active { n += 1 } }
    return
}

// ---------------------------------------------------------------------------
// Mix controls
// ---------------------------------------------------------------------------

// The Audio_Mixer's bus volumes (master, bus, mute, ducks) onto the stream;
// once a frame after audio_mixer_step.
audio_stream_sync_mixer :: proc(st: ^Audio_Stream, m: ^Audio_Mixer) {
    g: [Audio_Bus]f32
    for b in Audio_Bus { g[b] = audio_mixer_bus_gain(m, b) }
    sync.mutex_lock(&st.mu)
    st.bus_gain = g
    sync.mutex_unlock(&st.mu)
}

// Blend to a snapshot over fade_s seconds (0: at once).
audio_stream_snapshot :: proc(st: ^Audio_Stream, snap: Audio_Snapshot, fade_s: f32 = 0.3) {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    st.snap_from = st.snap_now
    st.snap_to = snap
    st.snap_t = 0
    st.snap_rate = fade_s > 0 ? 1 / fade_s : 1e9
}

// A blend of two snapshots (t 0..1); low-pass blends in log frequency, off
// counting as 22 kHz.
audio_snapshot_lerp :: proc "contextless" (a, b: Audio_Snapshot, t: f32) -> (s: Audio_Snapshot) {
    k := min(max(t, 0), 1)
    for bus in Audio_Bus {
        s.gain[bus] = a.gain[bus] + (b.gain[bus] - a.gain[bus]) * k
        la := a.lowpass[bus] > 0 ? a.lowpass[bus] : 22000
        lb := b.lowpass[bus] > 0 ? b.lowpass[bus] : 22000
        f := math.exp(math.ln(la) + (math.ln(lb) - math.ln(la)) * k)
        s.lowpass[bus] = f >= 21999 ? 0 : f
    }
    s.reverb = a.reverb + (b.reverb - a.reverb) * k
    return
}

// The reverb on the send bus: a preset (AUDIO_REVERB_ROOM, _HALL, _CAVE,
// _OUTDOOR), or off.
audio_stream_reverb :: proc(st: ^Audio_Stream, preset: Audio_Reverb_Preset, on := true) {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    st.reverb_on = on
    if on && preset != st.reverb.preset { audio_reverb_set(&st.reverb, preset, st.rate) }
}

audio_stream_meter_reset :: proc(st: ^Audio_Stream) {
    sync.mutex_lock(&st.mu)
    defer sync.mutex_unlock(&st.mu)
    st.peak, st.over = 0, 0
}

// One-pole low-pass coefficient for cut-off hz at rate (y += (1-a)(x-y)).
audio_onepole_coef :: proc "contextless" (hz: f32, rate: int) -> f32 {
    if hz <= 0 { return 0 }
    return math.exp(-2 * math.PI * min(hz, f32(rate) * 0.49) / f32(max(rate, 1)))
}

// The magnitude response of that filter at f Hz (for tests and readouts).
audio_onepole_gain :: proc "contextless" (hz, f: f32, rate: int) -> f32 {
    if hz <= 0 { return 1 }
    a := audio_onepole_coef(hz, rate)
    w := 2 * math.PI * f / f32(rate)
    return (1 - a) / math.sqrt(1 - 2 * a * math.cos(w) + a * a)
}

// ---------------------------------------------------------------------------
// The mix (pure; the device callback and audio_stream_advance call it)
// ---------------------------------------------------------------------------

// Mix `frames` stereo frames into out (interleaved, added to what is there)
// and advance the clock. Not locked: callers hold st.mu.
audio_stream_render :: proc(st: ^Audio_Stream, out: []f32, frames: int) {
    done := 0
    for done < frames {
        n := min(frames - done, AUDIO_STREAM_BLOCK)
        audio_stream_render_block(st, out[done * 2:(done + n) * 2], n)
        done += n
    }
}

@(private = "file")
audio_stream_render_block :: proc(st: ^Audio_Stream, out: []f32, n: int) {
    block_start := st.frames
    block_end := block_start + u64(n)
    // the snapshot moves once per block
    if st.snap_t < 1 {
        st.snap_t = min(st.snap_t + st.snap_rate * f32(n) / f32(st.rate), 1)
        st.snap_now = audio_snapshot_lerp(st.snap_from, st.snap_to, st.snap_t)
    }
    for b in Audio_Bus { for &x in st.busbuf[b][:n * 2] { x = 0 } }
    for &x in st.sendbuf[:n] { x = 0 }
    any_send := false
    for &v in st.voices {
        if !v.active { continue }
        if v.start_at >= block_end { continue }
        src := &st.sources[v.src]
        if len(src.pcm) == 0 { v.active = false; v.gen += 1; continue }
        first := v.start_at > block_start ? int(v.start_at - block_start) : 0
        last := n
        if v.stop_at > 0 && v.stop_at < block_end {
            last = v.stop_at > block_start ? int(v.stop_at - block_start) : 0
        }
        step := f64(v.pitch) * f64(src.rate) / f64(st.rate)
        a := v.lowpass > 0 ? audio_onepole_coef(v.lowpass, st.rate) : 0
        ang := (clampv(v.pan, f32(-1), 1) + 1) * (math.PI / 4)
        gl, gr := math.cos(ang), math.sin(ang)
        buf := &st.busbuf[v.bus]
        plen := f64(len(src.pcm))
        for i in first ..< last {
            // gain ramp
            if v.gain_now != v.gain {
                if v.ramp <= 0 { v.gain_now = v.gain } else if v.gain_now < v.gain {
                    v.gain_now = min(v.gain_now + v.ramp, v.gain)
                } else {
                    v.gain_now = max(v.gain_now - v.ramp, v.gain)
                }
            }
            if v.pos >= plen {
                if !v.loop { v.active = false; break }
                v.pos = math.mod(v.pos, plen)
            }
            k := int(v.pos)
            fr := f32(v.pos - f64(k))
            s0 := src.pcm[k]
            s1 := k + 1 < len(src.pcm) ? src.pcm[k + 1] : (v.loop ? src.pcm[0] : 0)
            x := s0 + (s1 - s0) * fr
            if a > 0 { v.lp_state = x + (v.lp_state - x) * a; x = v.lp_state }
            x *= v.gain_now
            buf[i * 2] += x * gl
            buf[i * 2 + 1] += x * gr
            if v.send > 0 { st.sendbuf[i] += x * v.send; any_send = true }
            v.pos += step
        }
        if v.active && v.stop_at > 0 && v.stop_at <= block_end { v.active = false }
        if v.active && v.stop_when_silent && v.gain_now <= 0 { v.active = false }
        if !v.active { v.gen += 1 }
    }
    // buses: gain, snapshot gain and low-pass
    mix := st.mixbuf[:n * 2]
    for &x in mix { x = 0 }
    for b in Audio_Bus {
        g := st.bus_gain[b] * st.snap_now.gain[b]
        buf := st.busbuf[b][:n * 2]
        lp := st.snap_now.lowpass[b]
        if lp > 0 {
            a := audio_onepole_coef(lp, st.rate)
            s := &st.bus_lp[b]
            for i in 0 ..< n {
                s[0] = buf[i * 2] + (s[0] - buf[i * 2]) * a
                s[1] = buf[i * 2 + 1] + (s[1] - buf[i * 2 + 1]) * a
                mix[i * 2] += s[0] * g
                mix[i * 2 + 1] += s[1] * g
            }
        } else {
            st.bus_lp[b] = {}
            for i in 0 ..< n * 2 { mix[i] += buf[i] * g }
        }
    }
    // reverb return (sends are pre-bus: the Sfx bus gain scales them)
    if st.reverb_on && (any_send || st.reverb.tail > 0) {
        rg := st.snap_now.reverb * st.bus_gain[.Sfx]
        audio_reverb_process(&st.reverb, st.sendbuf[:n], mix, rg)
    }
    // limiter: instant attack, ~80 ms release; nothing leaves above the ceiling
    rel := 1 - math.exp(-1 / (0.08 * f32(st.rate)))
    for i in 0 ..< n {
        l, r := mix[i * 2], mix[i * 2 + 1]
        pk := max(abs(l), abs(r))
        if pk > 1 { st.over += 1 }
        if pk * st.limit_gain > AUDIO_LIMIT_CEILING { st.limit_gain = AUDIO_LIMIT_CEILING / pk }
        l *= st.limit_gain
        r *= st.limit_gain
        st.limit_gain += (1 - st.limit_gain) * rel
        out[i * 2] += l
        out[i * 2 + 1] += r
        st.peak = max(st.peak, abs(l), abs(r))
    }
    st.frames = block_end
}

// ---------------------------------------------------------------------------
// Reverb: a small algorithmic reverb (parallel damped combs into series
// all-passes, per channel with a stereo spread) on the send bus
// ---------------------------------------------------------------------------

Audio_Reverb_Preset :: enum u8 { Room, Hall, Cave, Outdoor }

Audio_Reverb_Params :: struct {
    rt60:    f32, // seconds for the tail to fall 60 dB (sets the comb feedback)
    damp:    f32, // 0..1 high-frequency loss in the tail
    wet:     f32, // return level
    predelay: f32, // seconds
}

AUDIO_REVERB_PRESETS := [Audio_Reverb_Preset]Audio_Reverb_Params{
    .Room    = {rt60 = 0.6, damp = 0.45, wet = 0.35, predelay = 0.008},
    .Hall    = {rt60 = 1.9, damp = 0.3, wet = 0.4, predelay = 0.02},
    .Cave    = {rt60 = 3.2, damp = 0.15, wet = 0.5, predelay = 0.03},
    .Outdoor = {rt60 = 0.25, damp = 0.6, wet = 0.15, predelay = 0.0},
}
AUDIO_REVERB_ROOM :: Audio_Reverb_Preset.Room
AUDIO_REVERB_HALL :: Audio_Reverb_Preset.Hall
AUDIO_REVERB_CAVE :: Audio_Reverb_Preset.Cave
AUDIO_REVERB_OUTDOOR :: Audio_Reverb_Preset.Outdoor

@(private = "file")
REVERB_COMBS := [4]int{1116, 1188, 1277, 1356} // at 44.1 kHz
@(private = "file")
REVERB_ALLPASS := [2]int{556, 441}
@(private = "file")
REVERB_SPREAD :: 23

Audio_Reverb :: struct {
    preset:  Audio_Reverb_Preset,
    params:  Audio_Reverb_Params,
    comb:    [2][4][]f32,
    comb_i:  [2][4]int,
    comb_fb: [4]f32,
    comb_lp: [2][4]f32,
    ap:      [2][2][]f32,
    ap_i:    [2][2]int,
    pre:     []f32,
    pre_i:   int,
    tail:    int, // frames of tail left to run after the last send
    rate:    int, // device rate used for tail bookkeeping
}

audio_reverb_init :: proc(rv: ^Audio_Reverb, preset: Audio_Reverb_Preset, rate: int) {
    audio_reverb_destroy(rv)
    scale := f64(rate) / 44100
    for c in 0 ..< 2 {
        for k in 0 ..< 4 { rv.comb[c][k] = make([]f32, max(int(f64(REVERB_COMBS[k] + c * REVERB_SPREAD) * scale), 1)) }
        for k in 0 ..< 2 { rv.ap[c][k] = make([]f32, max(int(f64(REVERB_ALLPASS[k] + c * REVERB_SPREAD) * scale), 1)) }
    }
    rv.pre = make([]f32, max(int(0.05 * f64(rate)), 1))
    rv.rate = rate
    audio_reverb_set(rv, preset, rate)
}

audio_reverb_destroy :: proc(rv: ^Audio_Reverb) {
    for c in 0 ..< 2 {
        for k in 0 ..< 4 { delete(rv.comb[c][k]) }
        for k in 0 ..< 2 { delete(rv.ap[c][k]) }
    }
    delete(rv.pre)
    rv^ = {}
}

// Change the preset (buffers kept; the feedback follows the RT60).
audio_reverb_set :: proc(rv: ^Audio_Reverb, preset: Audio_Reverb_Preset, rate: int) {
    rv.preset = preset
    rv.rate = rate
    rv.params = AUDIO_REVERB_PRESETS[preset]
    for k in 0 ..< 4 {
        // a comb of delay D loses -60 dB after rt60 when fb^(rt60 * rate / D) = 0.001
        d := f32(len(rv.comb[0][k]))
        rv.comb_fb[k] = math.pow(f32(0.001), d / (max(rv.params.rt60, 0.05) * f32(rate)))
    }
}

// Process a block: send (mono) in, out (stereo interleaved) gets the wet
// signal added, times gain.
audio_reverb_process :: proc(rv: ^Audio_Reverb, send: []f32, out: []f32, gain: f32) {
    if len(rv.pre) == 0 { return }
    p := rv.params
    pre_n := clampv(int(p.predelay * f32(len(rv.pre)) / 0.05), 0, len(rv.pre) - 1)
    longest := len(rv.comb[0][3])
    any_in := false
    for i in 0 ..< len(send) {
        x := send[i]
        if x != 0 { any_in = true }
        // pre-delay line
        rv.pre[rv.pre_i] = x
        j := rv.pre_i - pre_n
        if j < 0 { j += len(rv.pre) }
        xin := rv.pre[j] * 0.15
        rv.pre_i = (rv.pre_i + 1) % len(rv.pre)
        for c in 0 ..< 2 {
            acc: f32
            for k in 0 ..< 4 {
                buf := rv.comb[c][k]
                ix := rv.comb_i[c][k]
                y := buf[ix]
                rv.comb_lp[c][k] = y * (1 - p.damp) + rv.comb_lp[c][k] * p.damp
                buf[ix] = xin + rv.comb_lp[c][k] * rv.comb_fb[k]
                rv.comb_i[c][k] = (ix + 1) % len(buf)
                acc += y
            }
            for k in 0 ..< 2 {
                buf := rv.ap[c][k]
                ix := rv.ap_i[c][k]
                bo := buf[ix]
                y := -acc + bo
                buf[ix] = acc + bo * 0.5
                rv.ap_i[c][k] = (ix + 1) % len(buf)
                acc = y
            }
            out[i * 2 + c] += acc * p.wet * gain
        }
    }
    // keep running a while after the last send so the tail rings out
    if any_in { rv.tail = int(p.rt60 * f32(max(rv.rate, 1)) * 1.2) + longest } else { rv.tail = max(rv.tail - len(send), 0) }
}

// The reverb's decay time for a preset, measured: an impulse into the send,
// the tail's energy integrated backward (Schroeder), the time from -5 to
// -35 dB doubled (T30 -> RT60). For tests and readouts.
audio_reverb_measure_rt60 :: proc(preset: Audio_Reverb_Preset, rate := AUDIO_STREAM_RATE) -> f32 {
    rv: Audio_Reverb
    audio_reverb_init(&rv, preset, rate)
    defer audio_reverb_destroy(&rv)
    n := int((AUDIO_REVERB_PRESETS[preset].rt60 * 1.6 + 0.6) * f32(rate))
    BLOCK :: 512
    send := make([]f32, BLOCK, context.temp_allocator)
    out := make([]f32, BLOCK * 2, context.temp_allocator)
    energy := make([]f64, n, context.temp_allocator)
    for done := 0; done < n; done += BLOCK {
        k := min(BLOCK, n - done)
        for &x in send { x = 0 }
        for &x in out { x = 0 }
        if done == 0 { send[0] = 1 }
        audio_reverb_process(&rv, send[:k], out[:k * 2], 1)
        for i in 0 ..< k { energy[done + i] = f64(out[i * 2]) * f64(out[i * 2]) + f64(out[i * 2 + 1]) * f64(out[i * 2 + 1]) }
    }
    // backward integration
    acc := 0.0
    for i := n - 1; i >= 0; i -= 1 { acc += energy[i]; energy[i] = acc }
    if energy[0] <= 0 { return 0 }
    t5, t35 := -1, -1
    for i in 0 ..< n {
        db := 10 * math.log10(max(energy[i] / energy[0], 1e-30))
        if t5 < 0 && db <= -5 { t5 = i }
        if t35 < 0 && db <= -35 { t35 = i; break }
    }
    if t5 < 0 || t35 < 0 { return 0 }
    return 2 * f32(t35 - t5) / f32(rate)
}
