package voidengine

// Generated game sounds and music loops, so a new game of any genre has sound
// with no sample files to fetch or license (the footstep family lives in
// audio_synth.odin). Effects come as ready kinds (melee, impacts, UI, pickups,
// shots, explosions) or from an Audio_Sfx_Recipe a game fills in itself; music
// comes in styles (a modal drone with plucks, a synth pulse). All output is
// mono 16-bit at AUDIO_SYNTH_RATE and deterministic for its seed.
//
//   ve.audio_sfx_register(&e.audio, "shot", .Shot, 3)       // shot_0 .. shot_2
//   ve.audio_sfx_register_recipe(&e.audio, "door", door_recipe, 2)
//   ve.audio_music_register_style(&e.audio, "theme", .Synth_Pulse, seed = 7, bpm = 110)
//   ve.audio_mixer_music(&e.audio, &mixer, "theme", 0.7, fade_ms = 2000)

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import MIX "vendor:sdl2/mixer"

Audio_Sfx_Kind :: enum {
    Swing,     // melee whoosh (blade, staff, fist): swept band-passed noise
    Hit,       // impact on a body: thud plus crack
    Hurt,      // player takes damage: low falling thump with grit
    Pickup,    // item chime: two bright bell partials, a rising fifth
    Click,     // UI tick
    Death,     // a foe goes down: long low falling thud
    // recipe kinds (AUDIO_SFX_RECIPES)
    Shot,      // energy weapon: fast falling square zap over a noise crack
    Explosion, // low-passed noise burst over a falling thump
    Beep,      // terminal / UI confirm: short square blip
    Power_Up,  // rising chirp: pickups, upgrades, charge complete
}

Audio_Sfx_Wave :: enum u8 { Sine, Square, Saw, Triangle }

// A sound described as data: a tone (pitch glide, waveform, decay) plus a
// filtered noise layer (cut-off glide, decay), with an attack ramp. Seeds vary
// pitch and length a little (`spread`), so variants sound alike but not same.
Audio_Sfx_Recipe :: struct {
    length:          f32, // seconds
    attack:          f32, // seconds of fade-in (0 = instant)
    tone_gain:       f32,
    tone_wave:       Audio_Sfx_Wave,
    tone_hz:         [2]f32, // start, end (exponential glide)
    tone_decay:      f32,    // per second (exp(-decay * t)); 0 = held to the end
    noise_gain:      f32,
    noise_hz:        [2]f32, // band-pass centre start, end
    noise_q:         f32,    // 0.1 (narrow) .. 1 (wide); 0 -> 0.5
    noise_decay:     f32,
    spread:          f32,    // random pitch/length variation per seed (0.08 = 8 %)
}

// The recipes behind the recipe kinds (index by kind).
AUDIO_SFX_RECIPES := [Audio_Sfx_Kind]Audio_Sfx_Recipe{
    .Swing = {}, .Hit = {}, .Hurt = {}, .Pickup = {}, .Click = {}, .Death = {},
    .Shot = {length = 0.28, attack = 0.002, tone_gain = 0.5, tone_wave = .Square, tone_hz = {1900, 180}, tone_decay = 9,
             noise_gain = 0.6, noise_hz = {5000, 1500}, noise_q = 0.6, noise_decay = 40, spread = 0.1},
    .Explosion = {length = 1.4, attack = 0.003, tone_gain = 0.9, tone_wave = .Sine, tone_hz = {70, 32}, tone_decay = 3.5,
                  noise_gain = 1.6, noise_hz = {900, 120}, noise_q = 0.9, noise_decay = 2.6, spread = 0.12},
    .Beep = {length = 0.09, attack = 0.002, tone_gain = 0.35, tone_wave = .Square, tone_hz = {1320, 1320}, tone_decay = 8, spread = 0.03},
    .Power_Up = {length = 0.55, attack = 0.01, tone_gain = 0.45, tone_wave = .Triangle, tone_hz = {330, 1320}, tone_decay = 1.5,
                 noise_gain = 0.08, noise_hz = {3000, 6000}, noise_q = 0.3, noise_decay = 6, spread = 0.05},
}

@(private="file")
sfx_rand :: proc "contextless" (s: ^u32) -> f32 {
    x := s^
    x ~= x << 13; x ~= x >> 17; x ~= x << 5
    s^ = x
    return f32(x) / f32(max(u32)) * 2 - 1
}

@(private="file")
sfx_seed :: proc "contextless" (seed: u32, salt: u32) -> u32 {
    s := seed * 2654435761 + salt * 40503 + 12345
    return s == 0 ? 1 : s
}

// One sound from a recipe. Deterministic for (recipe, seed).
audio_sfx_recipe_samples :: proc(r: Audio_Sfx_Recipe, seed: u32, allocator := context.allocator) -> []i16 {
    rs := sfx_seed(seed, 77)
    spread := 1 + r.spread * sfx_rand(&rs)
    length := max(r.length, 0.005) * spread
    n := int(length * AUDIO_SYNTH_RATE)
    out := make([]i16, n, allocator)
    R :: f32(AUDIO_SYNTH_RATE)
    q := r.noise_q > 0 ? r.noise_q : 0.5
    lo, bp, phase: f32
    h0, h1 := max(r.tone_hz[0], 1) * spread, max(r.tone_hz[1], 1) * spread
    n0, n1 := max(r.noise_hz[0], 20), max(r.noise_hz[1], 20)
    for i in 0 ..< n {
        t := f32(i) / R
        u := t / length
        hz := h0 * math.pow(h1 / h0, u)
        phase += hz / R
        phase -= math.floor(phase)
        w: f32
        switch r.tone_wave {
        case .Sine: w = math.sin(2 * math.PI * phase)
        case .Square: w = phase < 0.5 ? 0.7 : -0.7
        case .Saw: w = (2 * phase - 1) * 0.8
        case .Triangle: w = (phase < 0.5 ? 4 * phase - 1 : 3 - 4 * phase)
        }
        v := w * r.tone_gain * math.exp(-r.tone_decay * t)
        if r.noise_gain > 0 {
            fc := n0 * math.pow(n1 / n0, u)
            f := 2 * math.sin(math.PI * min(fc, 8000) / R)
            hi := sfx_rand(&rs) - lo - q * bp
            bp += f * hi
            lo += f * bp
            v += bp * r.noise_gain * math.exp(-r.noise_decay * t)
        }
        if r.attack > 0 { v *= min(t / r.attack, 1) }
        tail := 1 - math.smoothstep(f32(0.9), f32(1), u)
        out[i] = i16(math.tanh(v * tail) * 30000)
    }
    return out
}

// One sound effect. Deterministic for (kind, seed).
audio_sfx_samples :: proc(kind: Audio_Sfx_Kind, seed: u32, allocator := context.allocator) -> []i16 {
    #partial switch kind {
    case .Shot, .Explosion, .Beep, .Power_Up:
        return audio_sfx_recipe_samples(AUDIO_SFX_RECIPES[kind], seed + u32(kind) * 131, allocator)
    }
    rs := sfx_seed(seed, u32(kind) + 1)
    spread := 1 + 0.08 * sfx_rand(&rs)
    length: f32
    #partial switch kind {
    case .Swing:  length = 0.30
    case .Hit:    length = 0.22
    case .Hurt:   length = 0.35
    case .Pickup: length = 0.70
    case .Click:  length = 0.04
    case .Death:  length = 0.90
    }
    length *= spread
    n := int(length * AUDIO_SYNTH_RATE)
    out := make([]i16, n, allocator)
    R :: f32(AUDIO_SYNTH_RATE)
    // two-pole state-variable band-pass for the noise parts
    lo, bp: f32
    phase, phase2: f32
    for i in 0 ..< n {
        t := f32(i) / R
        u := t / length
        v: f32
        #partial switch kind {
        case .Swing:
            // centre sweeps 400 Hz -> 2.4 kHz -> 600 Hz, loudness peaks mid-swing
            fc := 400 + 2000 * math.sin(math.PI * u) * spread
            f := 2 * math.sin(math.PI * min(fc, 8000) / R)
            q := f32(0.35)
            hi := sfx_rand(&rs) - lo - q * bp
            bp += f * hi
            lo += f * bp
            env := math.pow(math.sin(math.PI * u), 1.6)
            v = bp * env * 0.9
        case .Hit:
            phase += 2 * math.PI * (110 * spread * (1 - 0.5 * u)) / R
            body := math.sin(phase) * math.exp(-22 * t) * 0.8
            f := 2 * math.sin(math.PI * f32(1800) / R)
            hi := sfx_rand(&rs) - lo - 0.6 * bp
            bp += f * hi
            lo += f * bp
            crack := bp * math.exp(-60 * t) * 1.4
            v = body + crack
        case .Hurt:
            phase += 2 * math.PI * (180 * spread * (1 - 0.6 * u)) / R
            tone := (math.sin(phase) + 0.3 * math.sin(2 * phase)) * math.exp(-9 * t) * 0.6
            lo = lo * 0.8 + sfx_rand(&rs) * 0.2
            v = tone + lo * math.exp(-14 * t) * 0.9
        case .Pickup:
            // a then a fifth above, each a bell (fundamental + inharmonic partial)
            base := f32(880) * spread
            phase += 2 * math.PI * base / R
            phase2 += 2 * math.PI * base * 1.5 / R
            n1 := (math.sin(phase) + 0.35 * math.sin(phase * 2.76)) * math.exp(-7 * t)
            t2 := t - 0.09
            n2: f32
            if t2 > 0 { n2 = (math.sin(phase2) + 0.35 * math.sin(phase2 * 2.76)) * math.exp(-5 * t2) }
            v = (n1 * 0.45 + n2 * 0.5) * min(t / 0.003, 1)
        case .Click:
            phase += 2 * math.PI * 2200 / R
            v = math.sin(phase) * math.exp(-120 * t) * 0.5 + sfx_rand(&rs) * math.exp(-300 * t) * 0.2
        case .Death:
            phase += 2 * math.PI * (90 * spread * (1 - 0.55 * u)) / R
            body := math.sin(phase) * math.exp(-4 * t) * 0.8
            lo = lo * 0.9 + sfx_rand(&rs) * 0.1
            v = body + lo * math.exp(-5 * t) * 1.6
        }
        tail := 1 - math.smoothstep(f32(0.9), f32(1), u) // no click at the cut
        out[i] = i16(clamp(v * tail, -1, 1) * 30000)
    }
    return out
}

// Midi note to Hz.
@(private="file")
note_hz :: proc "contextless" (midi: f32) -> f32 { return 440 * math.pow(2, (midi - 69) / 12) }

// A seamless ambient loop: a D dorian drone (root + fifth, slow swell) under a
// plucked arpeggio, `bars` bars of 4 beats at `bpm`. Drone frequencies are
// snapped to whole cycles over the loop and pluck tails wrap to the start, so
// it loops without a click. Deterministic for (seed, bpm, bars).
audio_music_samples :: proc(seed: u32 = 1, bpm: f32 = 72, bars: int = 8, allocator := context.allocator) -> []i16 {
    R :: f32(AUDIO_SYNTH_RATE)
    beat := 60 / max(bpm, 20)
    n := int(f32(max(bars, 1) * 4) * beat * R)
    loop_s := f32(n) / R
    acc := make([]f32, n, context.temp_allocator)
    // drone: D2 and A2 with a soft octave, each snapped to whole cycles
    snap :: proc "contextless" (hz, loop_s: f32) -> f32 { return math.round(hz * loop_s) / loop_s }
    drones := [3]f32{snap(note_hz(38), loop_s), snap(note_hz(45), loop_s), snap(note_hz(50), loop_s)}
    gains := [3]f32{0.22, 0.14, 0.08}
    for i in 0 ..< n {
        t := f32(i) / R
        swell := 0.75 + 0.25 * math.sin(2 * math.PI * t / loop_s) // one breath per loop
        s: f32
        for d, k in drones {
            s += math.sin(2 * math.PI * d * t) * gains[k]
        }
        acc[i] = s * swell
    }
    // arpeggio: per bar a chord from the dorian set, eighth notes, some rests
    rs := sfx_seed(seed, 99)
    chords := [4][4]f32{{62, 65, 69, 72}, {60, 64, 67, 72}, {58, 62, 65, 69}, {57, 60, 64, 69}} // Dm C Bb Am
    eighth := beat / 2
    pluck_len := int(1.6 * R)
    ARP := [8]int{0, 1, 2, 3, 2, 1, 2, 3}
    for bar in 0 ..< bars {
        chord := chords[(bar + int(seed)) % 4]
        for e in 0 ..< 8 {
            if e > 0 && sfx_rand(&rs) < -0.55 { continue } // ~22% rests, never the downbeat
            idx := ARP[e]
            hz := note_hz(chord[idx])
            vel := f32(0.16) + 0.05 * sfx_rand(&rs) + (e == 0 ? 0.06 : 0)
            start := int((f32(bar * 8 + e)) * eighth * R)
            ph: f32
            for j in 0 ..< pluck_len {
                tt := f32(j) / R
                ph += 2 * math.PI * hz / R
                // plucked string: bright attack decaying to the fundamental
                v := (math.sin(ph) + 0.4 * math.sin(2 * ph) * math.exp(-9 * tt) + 0.2 * math.sin(3 * ph) * math.exp(-14 * tt))
                v *= math.exp(-3.2 * tt) * min(tt / 0.004, 1) * vel
                acc[(start + j) % n] += v // tails wrap: seamless loop
            }
        }
    }
    out := make([]i16, n, allocator)
    for v, i in acc {
        out[i] = i16(math.tanh(v * 1.1) * 30000) // gentle soft clip
    }
    return out
}

// Register raw mono PCM as a named sound (replaces an existing one). False
// without an audio device.
audio_register_pcm :: proc(audio: ^AudioEngine, name: string, pcm: []i16, rate: int = AUDIO_SYNTH_RATE) -> bool {
    if audio == nil || !audio.initialized { return false }
    wav := audio_wav_bytes(pcm, rate, context.temp_allocator)
    chunk := MIX.LoadWAV_RW(SDL.RWFromConstMem(raw_data(wav), i32(len(wav))), true)
    if chunk == nil { return false }
    if old, ok := audio.sounds[name]; ok {
        MIX.FreeChunk(old)
        audio.sounds[name] = chunk
    } else {
        audio.sounds[strings.clone(name)] = chunk
    }
    return true
}

// Synthesise `variants` effects of `kind` as name_0 .. name_{variants-1}.
audio_sfx_register :: proc(audio: ^AudioEngine, name: string, kind: Audio_Sfx_Kind, variants: int) -> int {
    if audio == nil || !audio.initialized { return 0 }
    n := 0
    for v in 0 ..< variants {
        pcm := audio_sfx_samples(kind, u32(v + 1) * 7919, context.temp_allocator)
        if audio_register_pcm(audio, fmt.tprintf("%s_%d", name, v), pcm) { n += 1 }
    }
    return n
}

// Synthesise `variants` effects from a recipe as name_0 .. name_{variants-1}.
audio_sfx_register_recipe :: proc(audio: ^AudioEngine, name: string, recipe: Audio_Sfx_Recipe, variants: int) -> int {
    if audio == nil || !audio.initialized { return 0 }
    n := 0
    for v in 0 ..< variants {
        pcm := audio_sfx_recipe_samples(recipe, u32(v + 1) * 7919, context.temp_allocator)
        if audio_register_pcm(audio, fmt.tprintf("%s_%d", name, v), pcm) { n += 1 }
    }
    return n
}

Audio_Music_Style :: enum {
    Modal_Drone, // D dorian drone under a plucked arpeggio (calm, acoustic; audio_music_samples)
    Synth_Pulse, // A minor: pulsing saw bass, square arpeggio, soft kick and hats (sci-fi, city, action)
}

// A seamless loop in a style, `bars` bars of 4 beats at `bpm`. Deterministic.
audio_music_samples_style :: proc(style: Audio_Music_Style, seed: u32 = 1, bpm: f32 = 72, bars: int = 8, allocator := context.allocator) -> []i16 {
    if style == .Modal_Drone { return audio_music_samples(seed, bpm, bars, allocator) }
    R :: f32(AUDIO_SYNTH_RATE)
    beat := 60 / max(bpm, 20)
    nb := max(bars, 1)
    n := int(f32(nb * 4) * beat * R)
    acc := make([]f32, n, context.temp_allocator)
    rs := sfx_seed(seed, 313)
    // add a note (wraps at the loop end, so the loop is seamless)
    note :: proc(acc: []f32, start: int, hz, length, gain, bright: f32, wave: Audio_Sfx_Wave) {
        R :: f32(AUDIO_SYNTH_RATE)
        n := len(acc)
        m := int(length * R)
        ph, lp: f32
        for j in 0 ..< m {
            tt := f32(j) / R
            ph += hz / R
            ph -= math.floor(ph)
            w: f32
            #partial switch wave {
            case .Saw: w = 2 * ph - 1
            case .Square: w = ph < 0.5 ? 1 : -1
            case: w = math.sin(2 * math.PI * ph)
            }
            // one-pole low-pass that closes over the note (a plucked synth)
            a := bright * math.exp(-6 * tt) + 0.02
            lp += a * (w - lp)
            env := min(tt / 0.003, 1) * math.exp(-tt / max(length * 0.45, 0.01))
            acc[(start + j) % n] += lp * env * gain
        }
    }
    chords := [4][3]f32{{57, 60, 64}, {53, 57, 60}, {55, 59, 62}, {52, 55, 59}} // Am F G Em
    sixteenth := beat / 4
    ARP := [8]int{0, 1, 2, 1, 0, 2, 1, 2}
    for bar in 0 ..< nb {
        ch := chords[(bar + int(seed)) % 4]
        root := ch[0] - 24
        for e in 0 ..< 8 { // bass: eighth notes on the root, octave jump on the offbeat of beat 4
            hz := note_hz(e == 7 ? root + 12 : root)
            note(acc, int(f32(bar * 8 + e) * (beat / 2) * R), hz, beat * 0.45, 0.22, 0.25, .Saw)
        }
        for s in 0 ..< 16 { // arpeggio: sixteenths, a few rests, up an octave on the last beat
            if s % 4 != 0 && sfx_rand(&rs) < -0.6 { continue }
            idx := ARP[s % 8]
            m := ch[idx] + 12 + (s >= 12 ? 12 : 0)
            note(acc, int(f32(bar * 16 + s) * sixteenth * R), note_hz(m), sixteenth * 1.8, 0.07 + 0.02 * sfx_rand(&rs), 0.35, .Square)
        }
        for b in 0 ..< 4 { // kick on every beat, hat on the offbeats
            ks := int(f32(bar * 4 + b) * beat * R)
            kp: f32
            for j in 0 ..< AUDIO_SYNTH_RATE * 18 / 100 {
                tt := f32(j) / R
                kp += (45 + 90 * math.exp(-30 * tt)) / R
                acc[(ks + j) % n] += math.sin(2 * math.PI * kp) * math.exp(-14 * tt) * 0.35
            }
            hs := int((f32(bar * 4 + b) + 0.5) * beat * R)
            hp: f32
            for j in 0 ..< AUDIO_SYNTH_RATE / 20 {
                tt := f32(j) / R
                x := sfx_rand(&rs)
                hp = x - hp * 0.2 // crude high-pass tilt
                acc[(hs + j) % n] += (x - hp * 0.5) * math.exp(-70 * tt) * 0.05
            }
        }
    }
    out := make([]i16, n, allocator)
    for v, i in acc { out[i] = i16(math.tanh(v * 1.2) * 30000) }
    return out
}

// Synthesise a music loop in a style as `name`.
audio_music_register_style :: proc(audio: ^AudioEngine, name: string, style: Audio_Music_Style, seed: u32 = 1, bpm: f32 = 72, bars: int = 8) -> bool {
    if audio == nil || !audio.initialized { return false }
    pcm := audio_music_samples_style(style, seed, bpm, bars, context.temp_allocator)
    return audio_register_pcm(audio, name, pcm)
}

// Synthesise the music loop as `name` (the Modal_Drone style).
audio_music_register :: proc(audio: ^AudioEngine, name: string, seed: u32 = 1, bpm: f32 = 72, bars: int = 8) -> bool {
    if audio == nil || !audio.initialized { return false }
    pcm := audio_music_samples(seed, bpm, bars, context.temp_allocator)
    return audio_register_pcm(audio, name, pcm)
}
