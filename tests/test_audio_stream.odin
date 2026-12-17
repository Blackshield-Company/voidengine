package voidengine_test

import "core:fmt"
import "core:math"
import "core:testing"
import engine "../src/core"

@(test)
test_audio_stream_rejects_invalid_sources_and_offsets :: proc(t: ^testing.T) {
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    bad_pcm := make([]f32, 8)
    testing.expect_value(t, engine.audio_stream_add_source_f32(&st, "bad-rate", bad_pcm, 0), -1)
    good_pcm := make([]f32, 8)
    for &x in good_pcm { x = 0.25 }
    src := engine.audio_stream_add_source_f32(&st, "good", good_pcm)
    testing.expect(t, src >= 0)
    for offset in ([]f64{-1, math.nan_f64(), math.inf_f64(1)}) {
        testing.expect_value(t, engine.audio_stream_play(&st, src, {offset = offset}), engine.AUDIO_VOICE_NONE)
    }
    testing.expect(t, engine.audio_stream_play(&st, src, {}).index >= 0)
    // A full source table frees a rejected source instead of leaking its PCM.
    for i in 1 ..< engine.AUDIO_STREAM_MAX_SOURCES {
        pcm := make([]f32, 1)
        testing.expect(t, engine.audio_stream_add_source_f32(&st, fmt.tprintf("fill-%d", i), pcm) >= 0)
    }
    overflow := make([]f32, 1)
    testing.expect_value(t, engine.audio_stream_add_source_f32(&st, "overflow", overflow), -1)
    engine.audio_stream_advance(&st, 0.01)
}

@(test)
test_audio_reverb_tail_uses_device_rate :: proc(t: ^testing.T) {
    rv: engine.Audio_Reverb
    engine.audio_reverb_init(&rv, .Hall, 96_000)
    defer engine.audio_reverb_destroy(&rv)
    send := [1]f32{1}
    out: [2]f32
    engine.audio_reverb_process(&rv, send[:], out[:], 1)
    want := int(rv.params.rt60 * 96_000 * 1.2) + len(rv.comb[0][3])
    testing.expect_value(t, rv.tail, want)
}
