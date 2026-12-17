package voidengine_test

import "core:math"
import "core:testing"
import SDL "vendor:sdl2"
import engine "../src/core"

@(test)
test_rhythm_tempo_map :: proc(t: ^testing.T) {
    c := engine.rhythm_chart_make(120, 0.5)
    defer engine.rhythm_chart_destroy(&c)
    testing.expect(t, abs(engine.rhythm_beat_time(&c, 4) - 2.5) < 1e-9)
    testing.expect(t, abs(engine.rhythm_beat_time(&c, -1) - 0.0) < 1e-9) // before beat 0
    // 240 BPM from beat 8: beat 12 = 0.5 + 8 * 0.5 + 4 * 0.25
    engine.rhythm_chart_tempo(&c, 8, 240)
    testing.expect(t, abs(engine.rhythm_beat_time(&c, 12) - 5.5) < 1e-9)
    testing.expect(t, abs(engine.rhythm_time_beat(&c, 5.5) - 12) < 1e-9)
    testing.expect(t, abs(engine.rhythm_time_beat(&c, 2.5) - 4) < 1e-9)
    testing.expect_value(t, engine.rhythm_bpm_at(&c, 7.9), 120.0)
    testing.expect_value(t, engine.rhythm_bpm_at(&c, 8), 240.0)
    // round trip across the change for many beats
    for b in 0 ..< 40 {
        x := f64(b) * 0.37
        testing.expect(t, abs(engine.rhythm_time_beat(&c, engine.rhythm_beat_time(&c, x)) - x) < 1e-9)
    }
}

@(test)
test_rhythm_chart_json :: proc(t: ^testing.T) {
    text := `{
        // a comment is fine (JSON5)
        "title": "Test", "song": "rhythm_song", "bpm": 120, "offset": 1, "lanes": 4,
        "tempo": [{"beat": 4, "bpm": 60}],
        "notes": [[6, 1], {"beat": 0, "lane": 0}, [2, 3, 1.5],],
    }`
    c, errs := engine.rhythm_chart_parse(text)
    defer engine.rhythm_chart_destroy(&c)
    testing.expect_value(t, len(errs), 0)
    testing.expect_value(t, c.title, "Test")
    testing.expect_value(t, len(c.notes), 3)
    // sorted by beat, timed through the tempo map
    testing.expect_value(t, c.notes[0].beat, 0.0)
    testing.expect(t, abs(c.notes[1].time - 2.0) < 1e-9)
    testing.expect(t, abs(c.notes[1].end - 2.75) < 1e-9)
    testing.expect(t, abs(c.notes[2].time - (1 + 2 + 2)) < 1e-9) // beat 6: 4 beats at 120, 2 at 60
    // back to JSON and in again
    c2, errs2 := engine.rhythm_chart_parse(engine.rhythm_chart_json(&c))
    defer engine.rhythm_chart_destroy(&c2)
    testing.expect_value(t, len(errs2), 0)
    testing.expect_value(t, len(c2.notes), 3)
    for n, i in c.notes { testing.expect_value(t, c2.notes[i], n) }
    // Beat-zero tempo and an explicit length survive the round trip too.
    custom, cerr := engine.rhythm_chart_parse(`{"bpm":120,"length":42.5,"tempo":[{"beat":0,"bpm":90}],"notes":[[2,0]]}`)
    defer engine.rhythm_chart_destroy(&custom)
    testing.expect(t, len(cerr) == 0 && custom.bpm == 90 && custom.length == 42.5)
    testing.expect(t, abs(custom.notes[0].time - 4.0 / 3) < 1e-9)
    custom2, cerr2 := engine.rhythm_chart_parse(engine.rhythm_chart_json(&custom))
    defer engine.rhythm_chart_destroy(&custom2)
    testing.expect(t, len(cerr2) == 0 && custom2.bpm == 90 && custom2.length == 42.5)
    testing.expect_value(t, custom2.notes[0], custom.notes[0])
    // errors are named
    c3, errs3 := engine.rhythm_chart_parse(`{"bpm": 0, "notes": [[1, 9], "x"]}`)
    defer engine.rhythm_chart_destroy(&c3)
    testing.expect_value(t, len(errs3), 3)
    c4, errs4 := engine.rhythm_chart_parse(`{not json`)
    defer engine.rhythm_chart_destroy(&c4)
    testing.expect_value(t, len(errs4), 1)
}

@(test)
test_rhythm_judge_windows :: proc(t: ^testing.T) {
    w := engine.RHYTHM_WINDOWS_DEFAULT
    testing.expect_value(t, engine.rhythm_judge(w, 0), engine.Rhythm_Judgement.Perfect)
    testing.expect_value(t, engine.rhythm_judge(w, -0.035), engine.Rhythm_Judgement.Perfect)
    testing.expect_value(t, engine.rhythm_judge(w, 0.050), engine.Rhythm_Judgement.Great)
    testing.expect_value(t, engine.rhythm_judge(w, -0.100), engine.Rhythm_Judgement.Good)
    testing.expect_value(t, engine.rhythm_judge(w, -0.130), engine.Rhythm_Judgement.Miss)
    testing.expect_value(t, engine.rhythm_judge(w, 0.3), engine.Rhythm_Judgement.None)
}

// Plays the generated chart on a virtual audio stream: every press is an
// input event stamped on the stream's clock at the note time + offset_ms.
@(private = "file")
play_chart :: proc(c: ^engine.Rhythm_Chart, offset_ms: f64, press: bool, audio_offset_ms: f64 = 0) -> (p: engine.Rhythm_Play) {
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    engine.audio_stream_advance(&st, 0.25) // the song starts a quarter second in
    start := engine.audio_stream_now(&st)
    engine.rhythm_play_init(&p, c)
    DT :: 1.0 / 60.0
    next := 0
    for !p.finished {
        engine.audio_stream_advance(&st, DT)
        now := engine.rhythm_song_time(&st, start, audio_offset_ms)
        // the events of this frame, in time order
        for press && next < len(c.notes) && c.notes[next].time + offset_ms / 1000 <= now {
            n := c.notes[next]
            // stamped as the device would: ms on the stream's clock (plus the offset the player has)
            ev_ms := engine.audio_stream_virtual_ms(&st, f64(start) / f64(st.rate) + n.time + offset_ms / 1000 + audio_offset_ms / 1000)
            te := engine.rhythm_song_time_at(&st, start, ev_ms, audio_offset_ms)
            engine.rhythm_press(&p, n.lane, te)
            next += 1
        }
        engine.rhythm_update(&p, now)
    }
    return
}

@(test)
test_rhythm_play_runs :: proc(t: ^testing.T) {
    c := engine.rhythm_chart_generate(1, 120, 8)
    defer engine.rhythm_chart_destroy(&c)
    testing.expect(t, len(c.notes) > 30)
    holds := 0
    for n in c.notes { if n.len > 0 { holds += 1 } }
    testing.expect(t, holds >= 1)

    // a perfect run: every note perfect, the best score, S
    p := play_chart(&c, 0, true)
    testing.expect_value(t, p.counts[.Perfect], len(c.notes))
    testing.expect_value(t, p.score, engine.rhythm_max_score(&c))
    testing.expect_value(t, p.max_combo, len(c.notes))
    testing.expect_value(t, engine.rhythm_grade(&p), "S")
    testing.expect(t, abs(engine.rhythm_mean_offset_ms(&p)) < 1)
    engine.rhythm_play_destroy(&p)

    // 50 ms late: all great; 90 ms early: all good
    p = play_chart(&c, 50, true)
    testing.expect_value(t, p.counts[.Great], len(c.notes))
    testing.expect(t, abs(engine.rhythm_mean_offset_ms(&p) - 50) < 1)
    testing.expect(t, abs(engine.rhythm_accuracy(&p) - 0.75) < 1e-9)
    engine.rhythm_play_destroy(&p)
    p = play_chart(&c, -90, true)
    testing.expect_value(t, p.counts[.Good], len(c.notes))
    engine.rhythm_play_destroy(&p)

    // no presses: every note missed, nothing scored
    p = play_chart(&c, 0, false)
    testing.expect_value(t, p.counts[.Miss], len(c.notes))
    testing.expect_value(t, p.score, 0)
    testing.expect_value(t, engine.rhythm_grade(&p), "D")
    engine.rhythm_play_destroy(&p)

    // a player whose sound arrives 80 ms late taps 80 ms late; with the
    // calibrated audio offset the run is perfect again
    p = play_chart(&c, 0, true, 80)
    testing.expect_value(t, p.counts[.Perfect], len(c.notes))
    engine.rhythm_play_destroy(&p)
}

@(test)
test_rhythm_holds_and_mash :: proc(t: ^testing.T) {
    c := engine.rhythm_chart_make(120)
    defer engine.rhythm_chart_destroy(&c)
    engine.rhythm_chart_note(&c, 0, 0, 2) // a hold 0 .. 1 s
    engine.rhythm_chart_note(&c, 4, 0)    // 2 s
    engine.rhythm_chart_bake(&c)
    p: engine.Rhythm_Play
    engine.rhythm_play_init(&p, &c)
    defer engine.rhythm_play_destroy(&p)
    testing.expect_value(t, engine.rhythm_press(&p, 0, 0.01), engine.Rhythm_Judgement.Perfect)
    // let go half way: the tail is dropped
    testing.expect_value(t, engine.rhythm_release(&p, 0, 0.5), engine.Rhythm_Judgement.Miss)
    testing.expect_value(t, p.combo, 0)
    // a press far from any note does nothing; one just early of the window is a miss
    testing.expect_value(t, engine.rhythm_press(&p, 0, 1.2), engine.Rhythm_Judgement.None)
    testing.expect_value(t, engine.rhythm_press(&p, 0, 1.87), engine.Rhythm_Judgement.Miss)
    testing.expect_value(t, p.counts[.Miss], 2)
    engine.rhythm_update(&p, c.length)
    testing.expect(t, p.finished)
}

@(test)
test_rhythm_calibration :: proc(t: ^testing.T) {
    cal: engine.Rhythm_Calibration
    engine.rhythm_calibration_init(&cal, .Audio, 100, 9)
    defer engine.rhythm_calibration_destroy(&cal)
    period := 0.6
    // a player who hears the click 40 ms late, tapping with +-6 ms of jitter and one stray tap
    jitter := [9]f64{3, -6, 1, 5, -2, 0, 120, -4, 2}
    for j, i in jitter {
        engine.rhythm_calibration_tap(&cal, f64(i + 1) * period + (40 + j) / 1000)
    }
    testing.expect(t, engine.rhythm_calibration_done(&cal))
    testing.expect_value(t, engine.rhythm_calibration_result(&cal), 41)
    testing.expect(t, engine.rhythm_calibration_spread(&cal) < 6)
    s := engine.GAME_SETTINGS_DEFAULT
    engine.rhythm_calibration_apply(&cal, &s)
    testing.expect_value(t, s.audio_offset_ms, f32(41))
    // early taps give a negative offset; video goes to its own key
    engine.rhythm_calibration_init(&cal, .Video, 120, 4)
    for i in 1 ..= 4 { engine.rhythm_calibration_tap(&cal, f64(i) * 0.5 - 0.025) }
    engine.rhythm_calibration_apply(&cal, &s)
    testing.expect_value(t, s.video_offset_ms, f32(-25))
    testing.expect_value(t, s.audio_offset_ms, f32(41))
}

@(test)
test_audio_stream_clock_and_schedule :: proc(t: ^testing.T) {
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    // exact frames over many uneven steps
    for _ in 0 ..< 600 { engine.audio_stream_advance(&st, 1.0 / 60.0) }
    testing.expect_value(t, engine.audio_stream_now(&st), u64(441000))
    testing.expect(t, abs(engine.audio_stream_time(&st) - 10) < 1e-9)
    // a voice scheduled on a frame starts exactly there
    pcm := make([]f32, 1000)
    for &x in pcm { x = 0.5 }
    src := engine.audio_stream_add_source_f32(&st, "dc", pcm)
    at := engine.audio_stream_now(&st) + 300
    engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 1, at = at})
    out := make([]f32, 1024 * 2)
    defer delete(out)
    engine.audio_stream_render(&st, out, 1024)
    first := -1
    for i in 0 ..< 1024 { if out[i * 2] != 0 { first = i; break } }
    testing.expect_value(t, first, 300)
    // the source plays its 1000 frames and frees the voice
    engine.audio_stream_render(&st, out, 1024)
    testing.expect_value(t, engine.audio_stream_voices_playing(&st), 0)
}

@(test)
test_audio_stream_limit_and_steal :: proc(t: ^testing.T) {
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    pcm := make([]f32, 44100)
    for &x, i in pcm { x = math.sin(f32(i) * 0.05) }
    src := engine.audio_stream_add_source_f32(&st, "sine", pcm)
    // twelve full-scale voices in phase: the limiter keeps the sum under the ceiling
    for _ in 0 ..< 12 { engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 1, priority = 1}) }
    engine.audio_stream_advance(&st, 0.5)
    testing.expect(t, st.over > 0) // it would have clipped
    testing.expect(t, st.peak <= engine.AUDIO_LIMIT_CEILING + 1e-6)
    // voice limit 4 with priorities: a low one is stolen, a lower one refused
    engine.audio_stream_stop_all(&st)
    st.max_voices = 4
    a := engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 0.1, priority = 1})
    b := engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 0.1, priority = 5})
    c := engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 0.1, priority = 5})
    d := engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 0.1, priority = 3})
    e := engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 0.1, priority = 4})
    testing.expect(t, !engine.audio_stream_playing(&st, a)) // the lowest went
    testing.expect(t, engine.audio_stream_playing(&st, e))
    f := engine.audio_stream_play(&st, src, {bus = .Sfx, gain = 0.1, priority = 2})
    testing.expect_value(t, f, engine.AUDIO_VOICE_NONE) // nothing at or below 2 to steal
    testing.expect_value(t, st.stolen, 1)
    testing.expect_value(t, st.rejected, 1)
    _, _ = b, c
    testing.expect(t, engine.audio_stream_playing(&st, d))
}

@(test)
test_rhythm_input_stamps :: proc(t: ^testing.T) {
    m: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&m)
    engine.input_action_map_load_text(&m, "lane0: D PAD_DPAD_LEFT\nlane1: F\n")
    log: engine.Rhythm_Input_Log
    // a key press and a pad press in one frame: the earliest binding wins
    ev: SDL.Event
    ev.type = .KEYDOWN
    ev.key.keysym.scancode = .D
    ev.key.timestamp = 1250
    engine.rhythm_input_record(&log, &ev)
    ev = {}
    ev.type = .CONTROLLERBUTTONDOWN
    ev.cbutton.button = u8(SDL.GameControllerButton.DPAD_LEFT)
    ev.cbutton.timestamp = 1240
    engine.rhythm_input_record(&log, &ev)
    ms, ok := engine.rhythm_input_stamp(&log, &m, "lane0")
    testing.expect(t, ok)
    testing.expect_value(t, ms, 1240.0)
    _, ok = engine.rhythm_input_stamp(&log, &m, "lane1")
    testing.expect(t, !ok)
    _, ok = engine.rhythm_input_stamp(&log, &m, "lane0", down = false)
    testing.expect(t, !ok)
    // key repeats are not presses
    ev = {}
    ev.type = .KEYDOWN
    ev.key.keysym.scancode = .F
    ev.key.repeat = 1
    engine.rhythm_input_record(&log, &ev)
    testing.expect_value(t, log.n, 2)
    engine.rhythm_input_clear(&log)
    // scripted: held through the action map and stamped
    input: engine.InputState
    engine.input_script_frame(&input)
    testing.expect(t, engine.rhythm_input_script(&log, &m, &input, "lane1", 5000.5))
    testing.expect(t, engine.input_action_pressed(&m, &input, "lane1"))
    ms, ok = engine.rhythm_input_stamp(&log, &m, "lane1")
    testing.expect_value(t, ms, 5000.5)
}
