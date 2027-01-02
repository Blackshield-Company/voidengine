package rhythm

// The whole game without a window: the chart, the song on the audio stream,
// the Title / Pause / Settings / Controls menus (ve.Game_Menu), the round flow
// (ve.Game_Flow), the result screen (ve.Game_Result) and the tap-along
// calibration. The window (main.odin) and the scripted check (check.odin)
// both drive it one 60 Hz frame at a time with an InputState and the frame's
// timestamped button events (ve.Rhythm_Input_Log), so the check presses the
// same bindings a player does and is judged by the same clock.
//
// Timing: everything is read from the Audio_Stream's clock (the samples mixed),
// never from frame counts or wall time. A press is judged at its event's SDL
// timestamp mapped onto that clock, less the player's audio offset; notes are
// drawn at the judged time plus the video offset (both from Settings ->
// Calibrate timing).

import "core:fmt"
import "core:math"
import "core:os"
import SDL "vendor:sdl2"
import ve "voidengine:core"

TITLE :: "VoidEngine — Rhythm"
APP_ID :: "voidengine-rhythm"

LANES :: 4
SONG_SEED :: 7
SONG_BPM :: 120.0
SONG_BARS :: 16
SONG_LEAD_BARS :: 1
CHART_FILE :: "data/chart.json"
CHART_BUILTIN :: #load("data/chart.json", string) // used when the file is not next to the game
CAL_BPM :: 100.0
CAL_TAPS :: 8

CONTROLS :: `
lane0: D LEFT PAD_DPAD_LEFT PAD_X
lane1: F DOWN PAD_DPAD_DOWN PAD_A
lane2: J UP PAD_DPAD_UP PAD_Y
lane3: K RIGHT PAD_DPAD_RIGHT PAD_B
pause: ESCAPE PAD_START
` + ve.UI_MENU_CONTROLS_DEFAULT

LANE_ACTIONS := [LANES]string{"lane0", "lane1", "lane2", "lane3"}
REBINDABLE := [?]string{"lane0", "lane1", "lane2", "lane3"}

Mode :: enum u8 { Menu, Play, Calibrate }

Cal_Phase :: enum u8 { Audio, Video, Done }

Session :: struct {
    chart:      ve.Rhythm_Chart,
    play:       ve.Rhythm_Play,
    stream:     ve.Audio_Stream,
    song_src:   int,
    click_src:  int,
    song:       ve.Audio_Voice_Handle,
    start:      u64, // stream frame the song started on (moved on resume)
    paused_pos: f64, // song frame when paused
    controls:   ve.Input_Action_Map,
    menu:       ve.Game_Menu,
    result:     ve.Game_Result,
    flow:       ve.Game_Flow,
    log:        ve.Rhythm_Input_Log,
    mode:       Mode,
    // calibration
    cal:        ve.Rhythm_Calibration,
    cal_phase:  Cal_Phase,
    cal_start:  u64,
    cal_voice:  ve.Audio_Voice_Handle,
    cal_last:   f64, // the last tap's offset (ms)
    cal_audio:  int, // results (ms)
    cal_video:  int,
    // what the screen shows
    now:        f64, // judged song time this frame
    glow:       [LANES]f32, // lane key lit (1 on press, fading)
    pop:        f32, // seconds left of the judgement text
    quit:       bool,
    rounds:     int,
    // the intro video before the title (intro.odin)
    intro:      ve.Video_Player,
    intro_data: []u8,
    intro_on:   bool,
}

session_init :: proc(s: ^Session, data_dir: string, audio: ^ve.AudioEngine = nil) -> (ok: bool) {
    text := CHART_BUILTIN
    if bytes, err := os.read_entire_file_from_path(CHART_FILE, context.temp_allocator); err == nil { text = string(bytes) }
    errs: []string
    s.chart, errs = ve.rhythm_chart_parse(text)
    for e in errs { fmt.eprintln("rhythm: chart:", e) }
    if len(errs) > 0 || s.chart.lanes != LANES { return false }
    if ok2, line := ve.input_action_map_load_text(&s.controls, CONTROLS); !ok2 { fmt.eprintln("rhythm: bad CONTROLS line", line) }
    ve.game_menu_init(&s.menu, TITLE, data_dir, &s.controls, CONTROLS, REBINDABLE[:])
    ve.game_menu_enable_calibration(&s.menu)
    ve.game_menu_enable_language(&s.menu)
    s.flow = ve.game_flow_make(0) // the song's count-in is the countdown
    ve.audio_stream_init(&s.stream)
    if audio != nil { ve.audio_stream_attach(&s.stream, audio) }
    song := ve.rhythm_song_samples(SONG_SEED, SONG_BPM, SONG_BARS, SONG_LEAD_BARS, context.temp_allocator)
    s.song_src = ve.audio_stream_add_source(&s.stream, "rhythm_song", song)
    click := ve.rhythm_click_samples(CAL_BPM, 4, 4, context.temp_allocator)
    s.click_src = ve.audio_stream_add_source(&s.stream, "rhythm_click", click)
    s.song = ve.AUDIO_VOICE_NONE
    s.cal_voice = ve.AUDIO_VOICE_NONE
    ve.game_menu_open(&s.menu, .Title)
    return true
}

session_destroy :: proc(s: ^Session) {
    intro_close(s)
    ve.rhythm_play_destroy(&s.play)
    ve.rhythm_chart_destroy(&s.chart)
    ve.rhythm_calibration_destroy(&s.cal)
    ve.audio_stream_destroy(&s.stream)
    ve.input_action_map_destroy(&s.controls)
}

audio_offset :: proc(s: ^Session) -> f64 { return f64(s.menu.settings.audio_offset_ms) }
video_offset :: proc(s: ^Session) -> f64 { return f64(s.menu.settings.video_offset_ms) }

// The judged song time now, and of an event's timestamp.
song_now :: proc(s: ^Session) -> f64 { return ve.rhythm_song_time(&s.stream, s.start, audio_offset(s)) }
song_at :: proc(s: ^Session, ms: f64) -> f64 { return ve.rhythm_song_time_at(&s.stream, s.start, ms, audio_offset(s)) }

// A fresh run of the chart: the song starts a little ahead on the stream
// (the count-in bar is in the song itself).
session_start :: proc(s: ^Session) {
    ve.rhythm_play_init(&s.play, &s.chart)
    ve.audio_stream_stop_all(&s.stream)
    s.start = ve.audio_stream_now(&s.stream) + u64(s.stream.rate / 10)
    s.song = ve.audio_stream_play(&s.stream, s.song_src, {bus = .Music, gain = 0.9, at = s.start, priority = 10})
    s.glow = {}
    s.pop = 0
    s.mode = .Play
    s.rounds += 1
    ve.game_flow_start(&s.flow)
}

@(private = "file")
song_pause :: proc(s: ^Session) {
    s.paused_pos = ve.audio_stream_voice_pos(&s.stream, s.song)
    ve.audio_stream_stop(&s.stream, s.song)
    s.song = ve.AUDIO_VOICE_NONE
}

@(private = "file")
song_resume :: proc(s: ^Session) {
    now := ve.audio_stream_now(&s.stream)
    if s.paused_pos < 0 { // paused before the song began: keep the same lead
        s.start = now + u64(s.stream.rate / 10)
        s.song = ve.audio_stream_play(&s.stream, s.song_src, {bus = .Music, gain = 0.9, at = s.start, priority = 10})
        return
    }
    s.start = now - u64(s.paused_pos)
    s.song = ve.audio_stream_play(&s.stream, s.song_src, {bus = .Music, gain = 0.9, at = now, offset = s.paused_pos, priority = 10})
}

// The calibration: first listen and tap on the click (audio offset), then
// watch and tap on the flash with the click silent (video offset).
calibration_open :: proc(s: ^Session) {
    ve.audio_stream_stop_all(&s.stream)
    ve.rhythm_calibration_init(&s.cal, .Audio, CAL_BPM, CAL_TAPS)
    s.cal_phase = .Audio
    s.cal_start = ve.audio_stream_now(&s.stream) + u64(s.stream.rate / 10)
    s.cal_voice = ve.audio_stream_play(&s.stream, s.click_src, {bus = .Ui, gain = 0.9, loop = true, at = s.cal_start, priority = 10})
    s.cal_last = 0
    s.mode = .Calibrate
    ve.game_menu_close(&s.menu)
}

// Seconds on the click track: raw for the audio phase (its result is the
// audio offset), judged (less the audio offset just found) for the video one.
cal_time_at :: proc(s: ^Session, ms: f64, has_ms: bool) -> f64 {
    off := s.cal_phase == .Video ? audio_offset(s) : 0
    if !has_ms { return ve.rhythm_song_time(&s.stream, s.cal_start, off) }
    return ve.rhythm_song_time_at(&s.stream, s.cal_start, ms, off)
}

@(private = "file")
calibration_frame :: proc(s: ^Session, input: ^ve.InputState) -> (click: bool) {
    if ve.input_action_pressed(&s.controls, input, "pause") || ve.input_action_pressed(&s.controls, input, "menu_back") {
        calibration_close(s, false)
        return true
    }
    if s.cal_phase == .Done {
        if ve.input_action_pressed(&s.controls, input, "menu_confirm") { calibration_close(s, true); return true }
        return
    }
    for name in LANE_ACTIONS {
        if !ve.input_action_pressed(&s.controls, input, name) { continue }
        ms, has := ve.rhythm_input_stamp(&s.log, &s.controls, name)
        s.cal_last = ve.rhythm_calibration_tap(&s.cal, cal_time_at(s, ms, has))
        break
    }
    if !ve.rhythm_calibration_done(&s.cal) { return }
    ve.rhythm_calibration_apply(&s.cal, &s.menu.settings)
    if s.cal_phase == .Audio {
        s.cal_audio = ve.rhythm_calibration_result(&s.cal)
        ve.rhythm_calibration_init(&s.cal, .Video, CAL_BPM, CAL_TAPS)
        s.cal_phase = .Video
        ve.audio_stream_voice_gain(&s.stream, s.cal_voice, 0, 0.05) // watch only
    } else {
        s.cal_video = ve.rhythm_calibration_result(&s.cal)
        s.cal_phase = .Done
        ve.audio_stream_stop(&s.stream, s.cal_voice)
    }
    return true
}

calibration_close :: proc(s: ^Session, keep: bool) {
    ve.audio_stream_stop_all(&s.stream)
    if keep { ve.game_menu_save(&s.menu) } else { _ = ve.game_menu_load(&s.menu) } // cancelled: the saved offsets stand
    s.mode = .Menu
    // back where Calibrate timing was chosen: Settings over Title (or Pause)
    ve.game_menu_open(&s.menu, s.flow.state == .Title ? .Title : .Pause)
    ve.ui_menu_push(&s.menu.ui, int(ve.Game_Menu_Page.Settings))
    if s.menu.calibrate_item >= 0 { s.menu.ui.cursor[s.menu.ui.depth] = s.menu.calibrate_item }
    s.menu.wait_release = true
}

// One 60 Hz frame. mixer / window are nil headless. Returns true when a UI
// click should sound.
session_frame :: proc(s: ^Session, input: ^ve.InputState, view_scale: f32 = 1, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) -> (click: bool) {
    defer ve.rhythm_input_clear(&s.log)
    ve.audio_stream_advance(&s.stream, 1.0 / 60) // virtual streams only; a device moves its own clock
    if mixer != nil { ve.audio_stream_sync_mixer(&s.stream, mixer) }
    for &g in s.glow { g = max(g - 1.0 / 60 * 5, 0) }
    s.pop = max(s.pop - 1.0 / 60, 0)
    if s.intro_on { intro_frame(s, input); return } // the intro plays before the title (intro.odin)
    if s.result.open {
        choice, _, c := ve.game_result_update(&s.result, input, &s.controls, view_scale)
        click = c
        switch choice {
        case .Play_Again:
            ve.game_result_close(&s.result)
            session_start(s)
        case .Title:
            ve.game_flow_to_title(&s.flow)
            s.mode = .Menu
            ve.game_menu_open(&s.menu, .Title)
            s.menu.wait_release = true
        case .Quit:
            s.quit = true
        case .None:
        }
        return
    }
    if s.mode == .Calibrate { return calibration_frame(s, input) }
    was_title := s.flow.state == .Title
    was_open := s.menu.open
    res := ve.game_menu_update(&s.menu, input, view_scale, mixer, window)
    click = res.click
    if res.quit { s.quit = true }
    if res.calibrate { calibration_open(s); return true }
    if res.to_title {
        ve.audio_stream_stop_all(&s.stream)
        ve.game_flow_to_title(&s.flow)
        s.mode = .Menu
    }
    if res.opened && !was_open && s.mode == .Play { song_pause(s) }
    if res.closed && was_title { session_start(s); return }
    if res.closed && s.mode == .Play { song_resume(s) }
    if res.handled || s.menu.open { return }
    if s.flow.state == .Title { ve.game_menu_open(&s.menu, .Title); return }
    if s.mode != .Play { return }
    play_frame(s, input)
    return
}

@(private = "file")
play_frame :: proc(s: ^Session, input: ^ve.InputState) {
    ve.game_flow_tick(&s.flow, 1.0 / 60)
    s.now = song_now(s)
    for name, lane in LANE_ACTIONS {
        if ve.input_action_pressed(&s.controls, input, name) {
            ms, has := ve.rhythm_input_stamp(&s.log, &s.controls, name)
            t := has ? song_at(s, ms) : s.now
            s.glow[lane] = 1
            if ve.rhythm_press(&s.play, lane, t) != .None { s.pop = 0.6 }
        } else if !ve.input_action_held(&s.controls, input, name) && s.play.held[lane] >= 0 {
            ms, has := ve.rhythm_input_stamp(&s.log, &s.controls, name, down = false)
            if ve.rhythm_release(&s.play, lane, has ? song_at(s, ms) : s.now) == .Miss { s.pop = 0.6 }
        }
    }
    misses := s.play.counts[.Miss]
    ve.rhythm_update(&s.play, s.now)
    if s.play.counts[.Miss] > misses { s.pop = 0.6 }
    if s.play.finished { finish(s) }
}

@(private = "file")
finish :: proc(s: ^Session) {
    p := &s.play
    outcome := ve.rhythm_accuracy(p) >= 0.7 ? ve.Game_Outcome.Win : ve.Game_Outcome.Lose
    if !ve.game_flow_finish(&s.flow, outcome) { return }
    ve.audio_stream_stop(&s.stream, s.song, fade_s = 0.5)
    s.mode = .Menu
    grade := ve.rhythm_grade(p)
    ve.game_result_open(&s.result, outcome, fmt.tprintf("%s  -  grade %s", outcome == .Win ? "Cleared" : "Failed", grade))
    ve.game_result_line(&s.result, fmt.tprintf("Score %d   Accuracy %.2f%%", p.score, ve.rhythm_accuracy(p) * 100))
    ve.game_result_line(&s.result, fmt.tprintf("Max combo %d / %d", p.max_combo, len(s.chart.notes)))
    ve.game_result_line(&s.result, fmt.tprintf("Perfect %d   Great %d   Good %d   Miss %d", p.counts[.Perfect], p.counts[.Great], p.counts[.Good], p.counts[.Miss]))
    off := ve.rhythm_mean_offset_ms(p)
    hint := abs(off) < 10 ? "on time" : (off > 0 ? "late" : "early")
    ve.game_result_line(&s.result, fmt.tprintf("Mean offset %+.0f ms (%s)", off, hint))
}

// The judged time a note reaches the hit line on screen (draw it at this).
draw_now :: proc(s: ^Session) -> f64 { return ve.rhythm_draw_time(s.now, video_offset(s)) }

// The calibration's flash: on for 0.12 s from each beat of the judged click.
cal_flash :: proc(s: ^Session) -> f32 {
    t := ve.rhythm_draw_time(cal_time_at(s, 0, false), s.cal_phase == .Video ? 0 : video_offset(s))
    period := 60 / CAL_BPM
    if t < 0 { return 0 }
    ph := t - math.floor(t / period) * period
    return ph < 0.12 ? f32(1 - ph / 0.12) : 0
}
