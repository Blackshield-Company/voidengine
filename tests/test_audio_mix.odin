package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

@(test)
test_audio_mixer_bus_gain :: proc(t: ^testing.T) {
    m := engine.audio_mixer_make()
    testing.expect_value(t, engine.audio_mixer_bus_gain(&m, .Sfx), f32(1))
    m.master = 0.5
    m.bus[.Music] = 0.5
    testing.expect_value(t, engine.audio_mixer_bus_gain(&m, .Music), f32(0.25))
    testing.expect_value(t, engine.audio_mixer_bus_gain(&m, .Sfx), f32(0.5))
    m.muted[.Sfx] = true
    testing.expect_value(t, engine.audio_mixer_bus_gain(&m, .Sfx), f32(0))
    // a tracked channel multiplies its own and distance gain on top
    m.channels[3] = {active = true, bus = .Music, gain = 0.8, spatial = 0.5}
    testing.expect(t, abs(engine.audio_mixer_channel_gain(&m, 3) - 0.1) < 1e-6)
    testing.expect_value(t, engine.audio_mixer_channel_gain(&m, 4), f32(0))

    // settings round trip
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.audio_mixer_write(&w, &m)
    back := engine.audio_mixer_make()
    r := engine.ser_reader(w.buf[:])
    testing.expect(t, engine.audio_mixer_read(&r, &back))
    testing.expect_value(t, back.master, f32(0.5))
    testing.expect_value(t, back.bus[.Music], f32(0.5))
    testing.expect(t, back.muted[.Sfx])
    short := engine.ser_reader(w.buf[:3])
    testing.expect(t, !engine.audio_mixer_read(&short, &back))
}

@(test)
test_audio_mixer_duck :: proc(t: ^testing.T) {
    m := engine.audio_mixer_make()
    engine.audio_mixer_duck(&m, .Music, 0.6, hold = 1, attack = 0.1, release = 0.5)
    dt := f32(1.0 / 100)
    for _ in 0 ..< 5 { engine.audio_mixer_step(&m, dt) }
    mid := engine.audio_mixer_bus_gain(&m, .Music)
    testing.expect(t, mid < 1 && mid > 0.4, "attack ramps in")
    for _ in 0 ..< 50 { engine.audio_mixer_step(&m, dt) }
    testing.expect(t, abs(engine.audio_mixer_bus_gain(&m, .Music) - 0.4) < 1e-4, "full duck while holding")
    testing.expect_value(t, engine.audio_mixer_bus_gain(&m, .Sfx), f32(1)) // other buses untouched
    // a shallower duck during the hold does not lift it
    engine.audio_mixer_duck(&m, .Music, 0.2, hold = 0.1)
    engine.audio_mixer_step(&m, dt)
    testing.expect(t, abs(engine.audio_mixer_bus_gain(&m, .Music) - 0.4) < 1e-4)
    // hold ends, release brings it back to full
    for _ in 0 ..< 200 { engine.audio_mixer_step(&m, dt) }
    testing.expect_value(t, engine.audio_mixer_bus_gain(&m, .Music), f32(1))
    testing.expect_value(t, m.duck[.Music].amount, f32(0))
}

@(test)
test_audio_sfx_and_music_gen :: proc(t: ^testing.T) {
    for kind in engine.Audio_Sfx_Kind {
        a := engine.audio_sfx_samples(kind, 3, context.temp_allocator)
        b := engine.audio_sfx_samples(kind, 3, context.temp_allocator)
        c := engine.audio_sfx_samples(kind, 4, context.temp_allocator)
        testing.expect(t, len(a) > 0 && len(a) == len(b))
        same := true
        peak := 0
        for v, i in a {
            if v != b[i] { same = false }
            peak = max(peak, abs(int(v)))
        }
        testing.expect(t, same, "deterministic per seed")
        testing.expect(t, peak > 2000, "audible")
        testing.expect(t, abs(int(a[len(a) - 1])) < 200, "no click at the end")
        differs := len(a) != len(c)
        if !differs { for v, i in a { if v != c[i] { differs = true; break } } }
        testing.expect(t, differs, "seeds give variants")
    }

    bpm := f32(90)
    bars := 2
    mus := engine.audio_music_samples(5, bpm, bars, context.temp_allocator)
    want := int(f32(bars * 4) * 60 / bpm * engine.AUDIO_SYNTH_RATE)
    testing.expect_value(t, len(mus), want)
    // seamless: the jump across the loop point is no bigger than a normal step
    worst := 0
    for i in 1 ..< len(mus) { worst = max(worst, abs(int(mus[i]) - int(mus[i - 1]))) }
    seam := abs(int(mus[0]) - int(mus[len(mus) - 1]))
    testing.expect(t, seam <= worst, "loop point is click free")
    rms: f64
    for v in mus { rms += f64(v) * f64(v) }
    rms = math.sqrt(rms / f64(len(mus)))
    testing.expect(t, rms > 1500 && rms < 20000, "sensible level")
}

// Sounds as data (recipes) and the synth-pulse music style: deterministic,
// audible, and the loop is seamless.
@(test)
test_audio_recipe_and_music_styles :: proc(t: ^testing.T) {
    door := engine.Audio_Sfx_Recipe{length = 0.5, tone_gain = 0.6, tone_wave = .Saw, tone_hz = {90, 60}, tone_decay = 4,
                                     noise_gain = 0.5, noise_hz = {400, 200}, noise_decay = 5, spread = 0.05}
    a := engine.audio_sfx_recipe_samples(door, 1, context.temp_allocator)
    b := engine.audio_sfx_recipe_samples(door, 1, context.temp_allocator)
    testing.expect_value(t, len(a), len(b))
    peak := 0
    for v, i in a { testing.expect(t, v == b[i]); peak = max(peak, abs(int(v))) }
    testing.expect(t, peak > 2000)
    testing.expect(t, abs(f32(len(a)) / f32(engine.AUDIO_SYNTH_RATE) - 0.5) < 0.03)

    bpm := f32(110)
    mus := engine.audio_music_samples_style(.Synth_Pulse, 3, bpm, 2, context.temp_allocator)
    testing.expect_value(t, len(mus), int(f32(8) * 60 / bpm * engine.AUDIO_SYNTH_RATE))
    worst := 0
    for i in 1 ..< len(mus) { worst = max(worst, abs(int(mus[i]) - int(mus[i - 1]))) }
    testing.expect(t, abs(int(mus[0]) - int(mus[len(mus) - 1])) <= worst, "loop point is click free")
    rms: f64
    for v in mus { rms += f64(v) * f64(v) }
    rms = math.sqrt(rms / f64(len(mus)))
    testing.expect(t, rms > 1500 && rms < 20000, "sensible level")
    // the drone style is the classic generator
    d1 := engine.audio_music_samples_style(.Modal_Drone, 5, 90, 1, context.temp_allocator)
    d2 := engine.audio_music_samples(5, 90, 1, context.temp_allocator)
    testing.expect_value(t, len(d1), len(d2))
}
