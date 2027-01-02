package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

@(private = "file")
sine_source :: proc(st: ^engine.Audio_Stream, name: string, hz: f32, seconds: f32 = 1) -> int {
    n := int(seconds * 44100)
    pcm := make([]f32, n)
    f := math.round(hz * seconds) / seconds // whole cycles: loops cleanly
    for &x, i in pcm { x = 0.5 * math.sin(2 * math.PI * f * f32(i) / 44100) }
    return engine.audio_stream_add_source_f32(st, name, pcm)
}

// RMS of the left channel over `frames` after `skip` frames of settling.
@(private = "file")
left_rms :: proc(st: ^engine.Audio_Stream, skip, frames: int) -> f32 {
    buf := make([]f32, 4096 * 2, context.temp_allocator)
    sum: f64
    count := 0
    total := skip + frames
    done := 0
    for done < total {
        k := min(4096, total - done)
        for &x in buf[:k * 2] { x = 0 }
        engine.audio_stream_render(st, buf[:k * 2], k)
        for i in 0 ..< k {
            if done + i >= skip { sum += f64(buf[i * 2]) * f64(buf[i * 2]); count += 1 }
        }
        done += k
    }
    return f32(math.sqrt(sum / f64(max(count, 1))))
}

@(private = "file")
zero_crossings_hz :: proc(st: ^engine.Audio_Stream, frames: int) -> f32 {
    buf := make([]f32, frames * 2, context.temp_allocator)
    engine.audio_stream_render(st, buf, frames)
    first, last, n := -1, -1, 0
    for i in 1 ..< frames {
        if buf[(i - 1) * 2] < 0 && buf[i * 2] >= 0 {
            if first < 0 { first = i } else { n += 1 }
            last = i
        }
    }
    return f32(n) / (f32(last - first) / 44100)
}

@(test)
test_audio_filter_response :: proc(t: ^testing.T) {
    for hz in ([]f32{250, 1000, 4000}) {
        st: engine.Audio_Stream
        engine.audio_stream_init(&st)
        src := sine_source(&st, "s", hz)
        engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 1, loop = true})
        open := left_rms(&st, 2000, 22050)
        engine.audio_stream_stop_all(&st)
        engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 1, loop = true, lowpass = 1000})
        filtered := left_rms(&st, 2000, 22050)
        want := engine.audio_onepole_gain(1000, hz, 44100)
        got := filtered / open
        testing.expectf(t, abs(got - want) < 0.03, "%v Hz through a 1 kHz low-pass: %v, expected %v", hz, got, want)
        if hz == 1000 { testing.expect(t, abs(20 * math.log10(got) + 3) < 0.6) } // about -3 dB at the cut-off
        engine.audio_stream_destroy(&st)
    }
}

@(test)
test_audio_reverb_tail :: proc(t: ^testing.T) {
    for preset in engine.Audio_Reverb_Preset {
        want := engine.AUDIO_REVERB_PRESETS[preset].rt60
        got := engine.audio_reverb_measure_rt60(preset)
        testing.expectf(t, got > want * 0.6 && got < want * 1.4, "%v: RT60 %v s, preset %v s", preset, got, want)
    }
    // longer presets ring longer
    testing.expect(t, engine.audio_reverb_measure_rt60(.Cave) > engine.audio_reverb_measure_rt60(.Hall))
    testing.expect(t, engine.audio_reverb_measure_rt60(.Hall) > engine.audio_reverb_measure_rt60(.Room))
    // the tail dies away: an impulse through the stream's send, silent a few seconds later
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    engine.audio_stream_reverb(&st, .Room)
    click := make([]f32, 64)
    click[0] = 1
    src := engine.audio_stream_add_source_f32(&st, "click", click)
    engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 1, send = 1})
    early := left_rms(&st, 0, 4410)
    late := left_rms(&st, 44100 * 2, 4410)
    testing.expect(t, early > 0 && late < early * 1e-3)
}

@(test)
test_audio_doppler :: proc(t: ^testing.T) {
    // a source closing at 30 m/s: 343 / (343 - 30)
    r := engine.audio_doppler_ratio({0, 0, 0}, {}, {0, 0, -50}, {0, 0, 30})
    testing.expect(t, abs(r - 343.0 / 313.0) < 1e-5)
    // going away; the listener moving toward a still source; across the line: none
    testing.expect(t, abs(engine.audio_doppler_ratio({}, {}, {0, 0, -50}, {0, 0, -30}) - 343.0 / 373.0) < 1e-5)
    testing.expect(t, abs(engine.audio_doppler_ratio({}, {0, 0, -20}, {0, 0, -50}, {}) - 363.0 / 343.0) < 1e-5)
    testing.expect(t, abs(engine.audio_doppler_ratio({}, {}, {0, 0, -50}, {30, 0, 0}) - 1) < 1e-5)
    // heard: a 440 Hz engine tone on a source closing at 30 m/s plays at 440 * r
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    src := sine_source(&st, "tone", 440)
    w: engine.Audio_World
    engine.audio_world_init(&w, &st)
    e := engine.audio_world_emit(&w, src, {0, 0, -20}, {loop = true, falloff = {base = {min_distance = 100, max_distance = 200, rolloff = 1, pan_width = 0}}}, {0, 0, 30})
    testing.expect(t, e >= 0)
    engine.audio_world_update(&w, 1.0 / 60)
    testing.expect(t, abs(w.emitters[e].ratio - r) < 1e-5)
    hz := zero_crossings_hz(&st, 22050)
    testing.expectf(t, abs(hz / 440 - r) < 0.003, "heard %v Hz, ratio %v, expected %v", hz, hz / 440, r)
}

@(test)
test_audio_occlusion :: proc(t: ^testing.T) {
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    src := sine_source(&st, "tone", 1000)
    wall := [][2][3]f32{{{-5, -5, -6}, {5, 5, -4}}} // between the listener and the source
    occ := engine.Audio_Box_Occluders{boxes = wall, per_wall = 1}
    w: engine.Audio_World
    engine.audio_world_init(&w, &st)
    testing.expect_value(t, engine.audio_box_occlusion(&occ, {0, 0, 0}, {0, 0, -10}), f32(1))
    testing.expect_value(t, engine.audio_box_occlusion(&occ, {0, 0, 0}, {20, 0, -10}), f32(0)) // around it
    far := engine.Audio_Falloff3D{base = {min_distance = 50, max_distance = 100, rolloff = 1}}
    e := engine.audio_world_emit(&w, src, {0, 0, -10}, {loop = true, falloff = far, occludes = true})
    engine.audio_world_update(&w, 1)
    clear := left_rms(&st, 4000, 22050)
    w.occlusion, w.occlusion_user = engine.audio_box_occlusion, &occ
    for _ in 0 ..< 60 { engine.audio_world_update(&w, 1.0 / 60) } // smoothed in
    testing.expect(t, w.emitters[e].occlusion > 0.99)
    blocked := left_rms(&st, 4000, 22050)
    db := 20 * math.log10(blocked / clear)
    want := 20 * math.log10(engine.AUDIO_OCCLUDED_GAIN * engine.audio_onepole_gain(w.emitters[e].lowpass, 1000, 44100))
    testing.expectf(t, abs(db - want) < 0.5, "occluded %v dB, expected %v dB", db, want)
    testing.expect(t, db < -15)
}

@(test)
test_audio_distance_curves :: proc(t: ^testing.T) {
    for curve in engine.Audio_Curve {
        if curve == .Custom { continue }
        f := engine.Audio_Falloff3D{base = {min_distance = 2, max_distance = 32, rolloff = 1}, curve = curve}
        testing.expect_value(t, engine.audio_curve_gain(1, f), f32(1))
        testing.expect_value(t, engine.audio_curve_gain(32, f), f32(0))
        prev := f32(1)
        for d := f32(2); d <= 32; d += 0.5 {
            g := engine.audio_curve_gain(d, f)
            testing.expect(t, g <= prev + 1e-6)
            prev = g
        }
    }
    lin := engine.Audio_Falloff3D{base = {min_distance = 0, max_distance = 100}, curve = .Linear}
    testing.expect(t, abs(engine.audio_curve_gain(40, lin) - 0.6) < 1e-5)
    lg := engine.Audio_Falloff3D{base = {min_distance = 1, max_distance = 100}, curve = .Log}
    testing.expect(t, abs(engine.audio_curve_gain(10, lg) - 0.5) < 1e-5) // half way in log distance
    sq := engine.Audio_Falloff3D{base = {min_distance = 1, max_distance = 100, rolloff = 1}, curve = .Inverse_Square}
    testing.expect(t, abs(engine.audio_curve_gain(4, sq) - 1.0 / 16) < 1e-5)
    cu := engine.Audio_Falloff3D{base = {min_distance = 1, max_distance = 50}, curve = .Custom, npoints = 3}
    cu.points[0], cu.points[1], cu.points[2] = {5, 1}, {10, 0.2}, {30, 0}
    testing.expect(t, abs(engine.audio_curve_gain(7.5, cu) - 0.6) < 1e-5)
    testing.expect_value(t, engine.audio_curve_gain(40, cu), f32(0))
}

@(test)
test_audio_steal_quietest :: proc(t: ^testing.T) {
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    src := sine_source(&st, "s", 200)
    st.max_voices = 3
    a := engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 0.5, loop = true, priority = 1})
    b := engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 0.05, loop = true, priority = 1}) // a distant one
    c := engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 0.4, loop = true, priority = 1})
    d := engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 0.3, loop = true, priority = 1})
    testing.expect(t, engine.audio_stream_playing(&st, a) && engine.audio_stream_playing(&st, c) && engine.audio_stream_playing(&st, d))
    testing.expect(t, !engine.audio_stream_playing(&st, b)) // the quietest went, not the oldest
}

@(test)
test_audio_snapshot_muffles :: proc(t: ^testing.T) {
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    src := sine_source(&st, "hi", 3000)
    engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 1, loop = true})
    open := left_rms(&st, 0, 8820)
    engine.audio_stream_snapshot(&st, engine.AUDIO_SNAPSHOT_PAUSED, 0.1)
    paused := left_rms(&st, 8820, 8820) // after the blend
    want := engine.AUDIO_SNAPSHOT_PAUSED.gain[.Sfx] * engine.audio_onepole_gain(engine.AUDIO_SNAPSHOT_PAUSED.lowpass[.Sfx], 3000, 44100)
    testing.expect(t, abs(paused / open - want) < 0.03)
    // the UI bus is untouched by the pause snapshot
    s := engine.audio_snapshot_lerp(engine.AUDIO_SNAPSHOT_DEFAULT, engine.AUDIO_SNAPSHOT_PAUSED, 1)
    testing.expect_value(t, s.gain[.Ui], f32(1))
    testing.expect_value(t, s.lowpass[.Ui], f32(0))
    engine.audio_stream_snapshot(&st, engine.AUDIO_SNAPSHOT_DEFAULT, 0.1)
    back := left_rms(&st, 8820, 8820)
    testing.expect(t, abs(back / open - 1) < 0.01)
}
