package voidengine

// Procedural one-shot sounds: footsteps on dirt/stone and hoof beats,
// synthesised at load time (no sample files to fetch or license). Each sound
// is a short mono 16-bit buffer: a low body thump (decaying sine with a pitch
// drop) plus band-limited noise for the grit/crunch, shaped by an attack/decay
// envelope. Variants come from the seed (pitch, length, grit), so repeated
// steps do not sound like one sample looped.
//
//   audio_synth_register(&e.audio, "step", .Footstep, 4)  // step_0 .. step_3
//   audio_play_sound_at(&e.audio, "step_2", listener, foot_pos)

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import MIX "vendor:sdl2/mixer"

AUDIO_SYNTH_RATE :: 44100

Audio_Synth_Kind :: enum {
    Footstep,      // boot on packed dirt
    Footstep_Stone,
    Hoof,          // shod hoof on a dirt road
    Land,          // jump landing: heavier footstep
}

Audio_Synth_Params :: struct {
    length_s:    f32, // total length
    body_hz:     f32, // thump start pitch
    body_drop:   f32, // pitch at the end as a fraction of the start
    body_decay:  f32, // 1/s
    body_gain:   f32,
    grit_gain:   f32, // noise
    grit_decay:  f32, // 1/s
    grit_smooth: f32, // 0..1 one-pole low-pass on the noise (higher = darker)
    click_gain:  f32, // short bright transient (hoof iron, boot heel)
}

audio_synth_params :: proc "contextless" (kind: Audio_Synth_Kind) -> Audio_Synth_Params {
    switch kind {
    case .Footstep:       return {length_s = 0.16, body_hz = 95,  body_drop = 0.6, body_decay = 38, body_gain = 0.55, grit_gain = 0.35, grit_decay = 30, grit_smooth = 0.72, click_gain = 0.08}
    case .Footstep_Stone: return {length_s = 0.14, body_hz = 140, body_drop = 0.7, body_decay = 45, body_gain = 0.40, grit_gain = 0.30, grit_decay = 40, grit_smooth = 0.45, click_gain = 0.22}
    case .Hoof:           return {length_s = 0.20, body_hz = 70,  body_drop = 0.5, body_decay = 26, body_gain = 0.75, grit_gain = 0.30, grit_decay = 24, grit_smooth = 0.65, click_gain = 0.30}
    case .Land:           return {length_s = 0.28, body_hz = 60,  body_drop = 0.5, body_decay = 18, body_gain = 0.85, grit_gain = 0.45, grit_decay = 16, grit_smooth = 0.70, click_gain = 0.06}
    }
    return {}
}

// xorshift32: deterministic per seed
@(private="file")
synth_rand :: proc "contextless" (s: ^u32) -> f32 {
    x := s^
    x ~= x << 13; x ~= x >> 17; x ~= x << 5
    s^ = x
    return f32(x) / f32(max(u32)) * 2 - 1
}

// Mono 16-bit samples at AUDIO_SYNTH_RATE. Deterministic for (kind, seed).
audio_synth_samples :: proc(kind: Audio_Synth_Kind, seed: u32, allocator := context.allocator) -> []i16 {
    p := audio_synth_params(kind)
    rs := seed * 2654435761 + 12345
    if rs == 0 { rs = 1 }
    // per-variant spread
    pitch := 1 + 0.12 * synth_rand(&rs)
    length := p.length_s * (1 + 0.15 * synth_rand(&rs))
    grit := p.grit_gain * (1 + 0.25 * synth_rand(&rs))
    n := int(length * AUDIO_SYNTH_RATE)
    out := make([]i16, n, allocator)
    phase: f32
    lp: f32
    attack := f32(0.002)
    for i in 0 ..< n {
        t := f32(i) / AUDIO_SYNTH_RATE
        u := t / length
        f := p.body_hz * pitch * (1 - (1 - p.body_drop) * u)
        phase += 2 * math.PI * f / AUDIO_SYNTH_RATE
        env_a := min(t / attack, 1)
        body := math.sin(phase) * math.exp(-p.body_decay * t) * p.body_gain
        lp = lp * p.grit_smooth + synth_rand(&rs) * (1 - p.grit_smooth)
        noise := lp * math.exp(-p.grit_decay * t) * grit * 2.5
        click := t < 0.004 ? synth_rand(&rs) * p.click_gain * (1 - t / 0.004) : 0
        tail := 1 - math.smoothstep(f32(0.85), f32(1), u) // no click at the cut
        v := (body + noise + click) * env_a * tail
        out[i] = i16(clamp(v, -1, 1) * 32000)
    }
    return out
}

// Wrap mono 16-bit PCM in a minimal RIFF/WAVE so SDL_mixer converts it to the
// device format (rate, channels) on load.
audio_wav_bytes :: proc(samples: []i16, rate: int = AUDIO_SYNTH_RATE, allocator := context.allocator) -> []u8 {
    data := len(samples) * 2
    b := make([]u8, 44 + data, allocator)
    put32 :: proc(b: []u8, at: int, v: u32) { b[at] = u8(v); b[at+1] = u8(v >> 8); b[at+2] = u8(v >> 16); b[at+3] = u8(v >> 24) }
    put16 :: proc(b: []u8, at: int, v: u16) { b[at] = u8(v); b[at+1] = u8(v >> 8) }
    copy(b[0:], "RIFF"); put32(b, 4, u32(36 + data)); copy(b[8:], "WAVE")
    copy(b[12:], "fmt "); put32(b, 16, 16); put16(b, 20, 1); put16(b, 22, 1)
    put32(b, 24, u32(rate)); put32(b, 28, u32(rate * 2)); put16(b, 32, 2); put16(b, 34, 16)
    copy(b[36:], "data"); put32(b, 40, u32(data))
    for s, i in samples { put16(b, 44 + i * 2, u16(s)) }
    return b
}

// Synthesise `variants` sounds of `kind` as name_0 .. name_{variants-1}.
// Returns how many were registered (0 without an audio device).
audio_synth_register :: proc(audio: ^AudioEngine, name: string, kind: Audio_Synth_Kind, variants: int) -> int {
    if audio == nil || !audio.initialized { return 0 }
    n := 0
    for v in 0 ..< variants {
        pcm := audio_synth_samples(kind, u32(v + 1) * 7919 + u32(kind) * 104729, context.temp_allocator)
        wav := audio_wav_bytes(pcm, AUDIO_SYNTH_RATE, context.temp_allocator)
        chunk := MIX.LoadWAV_RW(SDL.RWFromConstMem(raw_data(wav), i32(len(wav))), true)
        if chunk == nil { continue }
        key := fmt.tprintf("%s_%d", name, v)
        if old, ok := audio.sounds[key]; ok {
            MIX.FreeChunk(old)
            audio.sounds[key] = chunk
        } else {
            audio.sounds[strings.clone(key)] = chunk // key lives as long as the sound
        }
        n += 1
    }
    return n
}

// Did a looping phase (0..1) pass `beat` going from a to b? Handles the wrap
// at 1 (a > b). Used to fire footfall sounds from an animation phase.
audio_phase_crossed :: proc "contextless" (a, b, beat: f32) -> bool {
    if a == b { return false }
    if b > a { return beat > a && beat <= b }
    return beat > a || beat <= b
}
