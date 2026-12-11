package voidengine_test

import "core:testing"
import engine "../src/core"

// Synthesised one-shots: deterministic per seed, variants differ, sane
// length and level, start and end near silence (no clicks).
@(test)
test_audio_synth_footstep_deterministic :: proc(t: ^testing.T) {
    a := engine.audio_synth_samples(.Footstep, 3)
    defer delete(a)
    b := engine.audio_synth_samples(.Footstep, 3)
    defer delete(b)
    c := engine.audio_synth_samples(.Footstep, 4)
    defer delete(c)
    testing.expect(t, len(a) == len(b))
    same := true
    for v, i in a { if v != b[i] { same = false; break } }
    testing.expect(t, same)
    testing.expect(t, len(a) != len(c) || a[100] != c[100])
    n := len(a)
    testing.expect(t, n > int(0.08 * engine.AUDIO_SYNTH_RATE) && n < int(0.3 * engine.AUDIO_SYNTH_RATE))
    peak := 0
    for v in a { peak = max(peak, abs(int(v))) }
    testing.expect(t, peak > 4000 && peak <= 32000)
    testing.expect(t, abs(int(a[0])) < 2000 && abs(int(a[n - 1])) < 500)
}

@(test)
test_audio_synth_kinds_and_wav :: proc(t: ^testing.T) {
    for k in engine.Audio_Synth_Kind {
        s := engine.audio_synth_samples(k, 1)
        defer delete(s)
        testing.expectf(t, len(s) > 0, "%v empty", k)
        w := engine.audio_wav_bytes(s)
        defer delete(w)
        testing.expect(t, len(w) == 44 + 2 * len(s))
        testing.expect(t, string(w[0:4]) == "RIFF" && string(w[8:12]) == "WAVE" && string(w[36:40]) == "data")
        testing.expect(t, w[22] == 1 && w[34] == 16) // mono, 16-bit
    }
}

@(test)
test_audio_phase_crossed_wraps :: proc(t: ^testing.T) {
    testing.expect(t, engine.audio_phase_crossed(0.2, 0.3, 0.25))
    testing.expect(t, !engine.audio_phase_crossed(0.2, 0.3, 0.35))
    testing.expect(t, engine.audio_phase_crossed(0.9, 0.05, 0.0))  // wrapped through the downbeat
    testing.expect(t, engine.audio_phase_crossed(0.9, 0.05, 0.95))
    testing.expect(t, !engine.audio_phase_crossed(0.9, 0.05, 0.5))
    testing.expect(t, !engine.audio_phase_crossed(0.4, 0.4, 0.4))
}
