package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

@(private = "file")
dc_source :: proc(st: ^engine.Audio_Stream, name: string, value: f32, frames: int) -> int {
    pcm := make([]f32, frames)
    for &x in pcm { x = value }
    return engine.audio_stream_add_source_f32(st, name, pcm)
}

// Render `frames` and return the left channel.
@(private = "file")
render_left :: proc(st: ^engine.Audio_Stream, frames: int) -> []f32 {
    out := make([]f32, frames * 2, context.temp_allocator)
    engine.audio_stream_render(st, out, frames)
    left := make([]f32, frames, context.temp_allocator)
    for i in 0 ..< frames { left[i] = out[i * 2] }
    return left
}

@(test)
test_music_section_change_on_the_bar :: proc(t: ^testing.T) {
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    BAR :: 88200 // 120 BPM, 4/4 at 44.1 kHz
    a := dc_source(&st, "a", 0.1, BAR * 4)
    b := dc_source(&st, "b", 0.3, BAR * 4)
    m: engine.Adaptive_Music
    engine.adaptive_music_init(&m, &st, 120)
    sa := engine.adaptive_music_section(&m, "calm", 4, {a}, {0})
    sb := engine.adaptive_music_section(&m, "fight", 4, {b}, {0})
    testing.expect(t, engine.adaptive_music_start(&m, "calm"))
    testing.expect_value(t, m.section, sa)
    engine.audio_stream_advance(&st, 1.3)
    origin := m.origin
    at := engine.adaptive_music_goto(&m, sb, .Bar)
    testing.expect_value(t, at, origin + BAR) // the next bar line (2.0 s), not "now"
    testing.expect_value(t, (at - origin) % BAR, u64(0))
    // render across it: the last sample of A and the first of B are neighbours, exactly on the bar
    now := engine.audio_stream_now(&st)
    left := render_left(&st, int(at - now) + 64)
    k := 0.1 * math.cos(f32(math.PI) / 4)
    first_b := -1
    for x, i in left { if x > k * 2 { first_b = i; break } }
    testing.expect_value(t, u64(first_b) + now, at)
    testing.expect(t, abs(left[first_b - 1] - k) < 1e-4) // A up to the sample before
    testing.expect(t, abs(left[first_b] - 3 * k) < 1e-4) // B alone from the bar
    engine.adaptive_music_update(&m)
    testing.expect_value(t, m.section, sb)
    testing.expect_value(t, m.origin, at)
    // the end of the loop: from 0.5 s into B, the next Section boundary is 4 bars after its origin
    engine.audio_stream_advance(&st, 0.5)
    testing.expect_value(t, engine.adaptive_music_boundary(&m, .Section, engine.audio_stream_now(&st)), at + 4 * BAR)
    // the log keeps the request and the boundary
    e, ok := engine.adaptive_music_last(&m, .Section)
    testing.expect(t, ok)
    testing.expect_value(t, e.at, at)
    testing.expect_value(t, e.requested, now)
}

@(test)
test_music_boundaries :: proc(t: ^testing.T) {
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    s := dc_source(&st, "x", 0, 1000)
    m: engine.Adaptive_Music
    engine.adaptive_music_init(&m, &st, 105) // a whole-sample beat: 25200 frames
    engine.adaptive_music_section(&m, "s", 1, {s}, {0})
    engine.adaptive_music_start(&m, "s")
    o := m.origin
    testing.expect_value(t, engine.adaptive_music_boundary(&m, .Beat, o + 1), o + 25200)
    testing.expect_value(t, engine.adaptive_music_boundary(&m, .Beat, o + 25200), o + 25200) // on a beat is that beat
    testing.expect_value(t, engine.adaptive_music_boundary(&m, .Bar, o + 25201), o + 100800)
    testing.expect_value(t, engine.adaptive_music_boundary(&m, .Bar, o + 100801), o + 2 * 100800)
    // 96 BPM: a beat is 27562.5 samples; boundaries round to the nearest sample, never drift
    engine.adaptive_music_init(&m, &st, 96)
    engine.adaptive_music_section(&m, "s", 1, {s}, {0})
    engine.adaptive_music_start(&m, "s")
    o = m.origin
    for k in 1 ..< 400 {
        b := engine.adaptive_music_boundary(&m, .Beat, o + u64(f64(k) * 27562.5) - 3)
        testing.expect(t, abs(f64(b - o) - f64(k) * 27562.5) <= 0.5)
    }
}

@(test)
test_music_layers_and_states :: proc(t: ^testing.T) {
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    l0 := dc_source(&st, "l0", 0.05, 100800)
    l1 := dc_source(&st, "l1", 0.05, 100800)
    l2 := dc_source(&st, "l2", 0.05, 100800)
    f0 := dc_source(&st, "f0", 0.05, 100800)
    mixer := engine.audio_mixer_make()
    m: engine.Adaptive_Music
    engine.adaptive_music_init(&m, &st, 105, mixer = &mixer)
    calm := engine.adaptive_music_section(&m, "calm", 1, {l0, l1, l2}, {0, 0.3, 0.7})
    fight := engine.adaptive_music_section(&m, "fight", 1, {f0}, {0})
    engine.adaptive_music_state(&m, "explore", "calm", 0.1, 0)
    engine.adaptive_music_state(&m, "tense", "calm", 0.5, 0.3)
    engine.adaptive_music_state(&m, "combat", "fight", 1, 0.6)
    engine.adaptive_music_start(&m, "explore")
    testing.expect_value(t, m.layer_on, [engine.MUSIC_MAX_LAYERS]bool{true, false, false, false, false, false})
    // danger 0.35: tense, same section: layer 1 fades in from the next beat
    engine.audio_stream_advance(&st, 0.1)
    engine.adaptive_music_set_param(&m, 0.35)
    testing.expect_value(t, m.states[m.state].name, "tense")
    fade_at := m.fade_at
    testing.expect_value(t, (fade_at - m.origin) % 25200, u64(0))
    testing.expect(t, fade_at > engine.audio_stream_now(&st))
    for engine.audio_stream_now(&st) < fade_at { engine.audio_stream_advance(&st, 1.0 / 60) }
    engine.adaptive_music_update(&m)
    testing.expect(t, m.layer_on[1] && !m.layer_on[2])
    engine.audio_stream_advance(&st, 0.7) // more than the one-beat fade
    testing.expect(t, abs(st.voices[m.voices[1].index].gain_now - 1) < 1e-4)
    // 0.65: combat on the next bar; 0.55 holds it (hysteresis 0.1); 0.45 falls back to tense
    engine.adaptive_music_set_param(&m, 0.65)
    testing.expect_value(t, m.pending, fight)
    engine.adaptive_music_set_param(&m, 0.55)
    testing.expect_value(t, m.states[m.state].name, "combat")
    for engine.audio_stream_now(&st) < m.switch_at { engine.audio_stream_advance(&st, 1.0 / 60) }
    engine.adaptive_music_update(&m)
    testing.expect_value(t, m.section, fight)
    engine.adaptive_music_set_param(&m, 0.45)
    testing.expect_value(t, m.states[m.state].name, "tense")
    testing.expect_value(t, m.pending, calm)
    // a change asked for and taken back before its bar: nothing switches
    engine.adaptive_music_set_param(&m, 0.9)
    testing.expect_value(t, m.pending, -1)
    testing.expect_value(t, m.section, fight)
    engine.audio_stream_advance(&st, 3)
    engine.adaptive_music_update(&m)
    testing.expect_value(t, m.section, fight)
    testing.expect_value(t, engine.audio_stream_voices_playing(&st), 1) // only the fight layer
}

@(test)
test_music_stinger_quantised_and_ducks :: proc(t: ^testing.T) {
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    silent := dc_source(&st, "silent", 0, 100800)
    sting := dc_source(&st, "sting", 0.2, 4410)
    mixer := engine.audio_mixer_make()
    m: engine.Adaptive_Music
    engine.adaptive_music_init(&m, &st, 105, mixer = &mixer)
    engine.adaptive_music_section(&m, "s", 1, {silent}, {0})
    engine.adaptive_music_start(&m, "s")
    engine.audio_stream_advance(&st, 0.3)
    now := engine.audio_stream_now(&st)
    at := engine.adaptive_music_stinger(&m, sting, .Beat)
    testing.expect_value(t, at, m.origin + 25200)
    left := render_left(&st, int(at - now) + 10)
    first := -1
    for x, i in left { if x > 0.01 { first = i; break } }
    testing.expect_value(t, u64(first) + now, at)
    testing.expect_value(t, mixer.duck[.Music].level, f32(0))
    engine.adaptive_music_update(&m)
    engine.audio_mixer_step(&mixer, 0.1)
    testing.expect(t, mixer.duck[.Music].level > 0.3) // the music ducks under it
    // a bar stinger lands on the bar line
    at2 := engine.adaptive_music_stinger(&m, sting, .Bar)
    testing.expect_value(t, (at2 - m.origin) % 100800, u64(0))
}

@(test)
test_music_generated_stems :: proc(t: ^testing.T) {
    for kind in engine.Music_Stem_Kind {
        pcm := engine.music_stem_samples(kind, engine.MUSIC_CHORDS_CALM, 3, 105, 4, context.temp_allocator)
        testing.expect_value(t, len(pcm), 4 * 4 * 25200) // whole bars, exactly
        l := engine.audio_level_i16(pcm)
        testing.expect(t, l.clipped == 0 && l.peak < 0.75 && l.peak > 0.05)
        // deterministic
        again := engine.music_stem_samples(kind, engine.MUSIC_CHORDS_CALM, 3, 105, 4, context.temp_allocator)
        testing.expect(t, again[1000] == pcm[1000] && again[len(pcm) - 7] == pcm[len(pcm) - 7])
    }
    for kind in engine.Music_Stinger_Kind {
        pcm := engine.music_stinger_samples(kind, 62, 105, context.temp_allocator)
        l := engine.audio_level_i16(pcm)
        testing.expect(t, l.clipped == 0 && l.peak > 0.1)
    }
}
