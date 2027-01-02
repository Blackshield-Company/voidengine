package stealth_yard

// Sound (engine game_sfx.odin and audio_stream.odin): generated effects for
// what the yard reports each step (Yard.events), a calm drone, the result
// stings; the intro on an Audio_Stream: its cues and the characters' voices
// (a murmur made from each line's text) are scheduled on the stream's frames
// (r3d_seq_cue_frame) and the intro's playhead follows the stream's clock,
// so sound and pictures stay together. The window calls sound_init once it
// is up and sound_step each frame; shots, exports and headless runs never do.

import "core:math"
import ve "voidengine:core"

sfx: ve.Game_Sfx

Sound :: struct {
    ready:  bool,
    stream: ve.Audio_Stream,
    wind, radio: int,
    lines:  [dynamic]int, // a voice source per intro line
}

snd: Sound

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "step", .Swing, variants = 3, gain = 0.12, gap = 0.2)
    ve.game_sfx_add(&sfx, "crouch", .Click, variants = 1, gain = 0.25)
    ve.game_sfx_add(&sfx, "cover", .Hit, variants = 2, gain = 0.25)
    ve.game_sfx_add(&sfx, "vault", .Swing, variants = 2, gain = 0.4)
    ve.game_sfx_add(&sfx, "takedown", .Hit, variants = 2, gain = 0.6)
    ve.game_sfx_add(&sfx, "spotted", .Beep, variants = 1, gain = 0.45, gap = 0.4)
    ve.game_sfx_add(&sfx, "body", .Power_Up, variants = 1, gain = 0.4)
    ve.game_sfx_add(&sfx, "caught", .Death, variants = 1, gain = 0.7)
    ve.game_sfx_add(&sfx, "win", .Power_Up, variants = 1, gain = 0.7, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 1, gain = 0.4, bus = .Ui)
    ve.game_sfx_add(&sfx, "go", .Beep, variants = 1, gain = 0.4, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 11, bpm = 64, gain = 0.22)
    ve.audio_stream_init(&snd.stream)
    if !ve.audio_stream_attach(&snd.stream, &e.audio) { ve.audio_stream_destroy(&snd.stream); return }
    snd.wind = ve.audio_stream_add_source(&snd.stream, "wind", ve.audio_sfx_samples(.Explosion, 5, context.temp_allocator))
    snd.radio = ve.audio_stream_add_source(&snd.stream, "radio", ve.audio_sfx_samples(.Beep, 9, context.temp_allocator))
    snd.ready = true
}

sound_destroy :: proc() {
    if snd.ready { ve.audio_stream_destroy(&snd.stream) }
    delete(snd.lines)
    snd = {}
}

// The intro's clock: the stream's time (-1 without sound: the intro runs on dt).
sound_clock :: proc() -> f64 { return snd.ready ? ve.audio_stream_time(&snd.stream) : -1 }

// The intro began this frame: follow the stream from here and make its voices.
sound_intro_start :: proc(p: ^Play) {
    if !snd.ready { return }
    ve.r3d_seq_follow_clock(&p.intro.player, ve.audio_stream_time(&snd.stream))
    if len(snd.lines) == 0 {
        for &l, i in p.intro.seq.lines {
            pcm := voice_samples(l.text, l.voice == "handler" ? 118 : 156, u32(i + 1), l.duration)
            append(&snd.lines, ve.audio_stream_add_source(&snd.stream, l.voice, pcm))
            delete(pcm)
        }
    }
}

// The intro's cues and voices at their times on the stream.
sound_intro :: proc(p: ^Play, fired: []ve.R3D_Seq_Fired) {
    if !snd.ready { return }
    for f in fired {
        if f.skipped { continue }
        switch f.kind {
        case .Cue:
            src := f.cue.cue == "wind" ? snd.wind : snd.radio
            ve.audio_stream_play(&snd.stream, src, {bus = .Sfx, gain = f.cue.volume, at = ve.r3d_seq_cue_frame(&p.intro.player, f.cue.time, ve.AUDIO_STREAM_RATE)})
        case .Line:
            if f.index < len(snd.lines) {
                ve.audio_stream_play(&snd.stream, snd.lines[f.index], {bus = .Voice, gain = 0.7, at = ve.r3d_seq_cue_frame(&p.intro.player, f.line.time, ve.AUDIO_STREAM_RATE)})
            }
        case .Event, .Anim, .Move:
        }
    }
    if p.intro.skipped { ve.audio_stream_stop_all(&snd.stream) }
}

// A murmur for a line: one voiced syllable per vowel group (a buzz through
// two formant-like resonances), pitch falling over the line, pauses at
// punctuation. Deterministic; at most `seconds` long.
voice_samples :: proc(text: string, pitch: f32, seed: u32, seconds: f32) -> []i16 {
    R := f32(ve.AUDIO_SYNTH_RATE)
    out := make([dynamic]i16, 0, int(seconds * R))
    rng := ve.rng_make(u64(seed))
    vowel :: proc(c: u8) -> bool { switch c | 0x20 { case 'a', 'e', 'i', 'o', 'u', 'y': return true }; return false }
    syl := 0
    for i := 0; i < len(text); i += 1 {
        c := text[i]
        if c == ',' || c == '.' || c == '?' || c == '!' { for _ in 0 ..< int(R * 0.12) { append(&out, 0) }; continue }
        if !vowel(c) || (i > 0 && vowel(text[i - 1])) { continue }
        syl += 1
        n := int(R * ve.rng_range_f(&rng, 0.09, 0.16))
        f0 := pitch * (1 - 0.15 * f32(i) / f32(max(len(text), 1))) * ve.rng_range_f(&rng, 0.94, 1.08)
        f1, f2 := ve.rng_range_f(&rng, 350, 800), ve.rng_range_f(&rng, 900, 2200)
        for k in 0 ..< n {
            t := f32(k) / R
            env := math.sin(math.PI * f32(k) / f32(n))
            s := 0.5 * math.sin(2 * math.PI * f0 * t) + 0.3 * math.sin(2 * math.PI * f1 * t) * math.sin(2 * math.PI * f0 * t * 0.5) + 0.15 * math.sin(2 * math.PI * f2 * t)
            append(&out, i16(s * env * 9000))
        }
        for _ in 0 ..< int(R * 0.025) { append(&out, 0) }
        if f32(len(out)) > seconds * R { break }
    }
    return out[:]
}

sound_events :: proc(ev: bit_set[Event]) {
    if .Step in ev { ve.game_sfx_play(&sfx, "step") }
    if .Crouch in ev { ve.game_sfx_play(&sfx, "crouch") }
    if .Cover in ev { ve.game_sfx_play(&sfx, "cover") }
    if .Vault in ev { ve.game_sfx_play(&sfx, "vault") }
    if .Takedown in ev { ve.game_sfx_play(&sfx, "takedown") }
    if .Spotted in ev { ve.game_sfx_play(&sfx, "spotted") }
    if .Body in ev { ve.game_sfx_play(&sfx, "body") }
}

sound_step :: proc(dt: f32) {
    ve.game_sfx_step(&sfx, dt)
    if snd.ready { ve.audio_stream_sync_mixer(&snd.stream, &sfx.mixer) }
}
