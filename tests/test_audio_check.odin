package voidengine_test

import "core:fmt"
import "core:testing"
import engine "../src/core"

@(test)
test_audio_level_i16 :: proc(t: ^testing.T) {
    // half-scale square wave: peak and rms both -6.02 dBFS, nothing clipped
    sq := make([]i16, 1000, context.temp_allocator)
    for &s, i in sq { s = i % 2 == 0 ? 16384 : -16384 }
    l := engine.audio_level_i16(sq)
    testing.expect_value(t, l.clipped, 0)
    testing.expect(t, abs(engine.audio_dbfs(l.peak) + 6.02) < 0.01)
    testing.expect(t, abs(engine.audio_dbfs(l.rms) + 6.02) < 0.01)
    // full scale counts as clipped; a judged entry fails
    sq[10] = 32767
    sq[11] = -32768
    l = engine.audio_level_i16(sq)
    testing.expect_value(t, l.clipped, 2)
    e := engine.Audio_Check_Entry{name = "x", kind = "sound", level = l}
    engine.audio_check_judge(&e)
    testing.expect(t, !e.ok)
    // near-silence fails, empty is silent
    quiet := []i16{3, -2, 4, 1}
    e = {name = "q", kind = "sound", level = engine.audio_level_i16(quiet)}
    engine.audio_check_judge(&e)
    testing.expect(t, !e.ok && e.why == "silent")
    testing.expect_value(t, engine.audio_dbfs(0), f32(-200))
}

// Every generated effect (each kind, several seeds) and every music style the
// engine synthesises peaks below 0 dBFS without a clipped sample and is not
// silent: the sounds every template and starter use pass the audio check.
@(test)
test_audio_generated_levels :: proc(t: ^testing.T) {
    for kind in engine.Audio_Sfx_Kind {
        for seed in u32(1) ..= 6 {
            pcm := engine.audio_sfx_samples(kind, seed * 7919, context.temp_allocator)
            e := engine.Audio_Check_Entry{name = fmt.tprint(kind), kind = "sound", level = engine.audio_level_i16(pcm)}
            engine.audio_check_judge(&e)
            testing.expectf(t, e.ok, "%v seed %d: peak %.2f dBFS, %s", kind, seed, e.peak_dbfs, e.why)
        }
    }
    for style in engine.Audio_Music_Style {
        for seed in u32(1) ..= 3 {
            pcm := engine.audio_music_samples_style(style, seed, 110, 4, context.temp_allocator)
            e := engine.Audio_Check_Entry{name = fmt.tprint(style), kind = "music", level = engine.audio_level_i16(pcm)}
            engine.audio_check_judge(&e)
            testing.expectf(t, e.ok, "%v seed %d: peak %.2f dBFS, %s", style, seed, e.peak_dbfs, e.why)
        }
    }
}
