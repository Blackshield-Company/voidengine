package rhythm

// The headless check (--seed N): a scripted player goes through the game's own
// menus and bindings on a virtual audio stream, with each press stamped as an
// input event at the moment it happens (as a keyboard would), so judging
// runs exactly as in the window. Runs:
//
//   perfect   every note on time: all PERFECT, the best score, grade S
//   late50    every press 50 ms late: all GREAT, the mean offset reads +50
//   early90   every press 90 ms early: all GOOD
//   miss      no presses: every note missed, the round is lost
//   jitter    presses off by a seeded -100..+100 ms: each judged as its offset says
//   pause     the perfect player with a pause and resume half way: still all PERFECT
//   calib     Settings -> Calibrate timing: a player who hears 45 ms late and
//             sees 20 ms early sets audio 45 / video -20; with those offsets the
//             same late player is all PERFECT (without them: all GREAT)
//   rerun     the perfect run again: the same hash
//
// Prints one RHYTHM line; exit code 1 when a check fails.

import "core:fmt"
import "core:math"
import ve "voidengine:core"

Script_Player :: struct {
    press:     bool,
    offset_ms: f64, // tap error (positive late)
    lag_ms:    f64, // the sound reaches this player late (they tap that much later)
    jitter:    u32, // seed for a -100..+100 ms error per note (0: none)
    pause_at:  f64, // song time to pause at (0: never)
    stop_at:   f64, // stop driving at this song time (0: run to the result)
}

Run :: struct {
    play:     ve.Rhythm_Play, // a copy of the counters (hits not kept)
    expect:   [ve.Rhythm_Judgement]int, // jitter runs: what each offset should give
    outcome:  ve.Game_Outcome,
    hash:     u64,
    paused:   bool,
    frames:   int,
    why:      string,
}

@(private = "file")
jitter_ms :: proc(seed: u32, i: int) -> f64 {
    x := seed * 2654435761 + u32(i) * 40503 + 1
    x ~= x >> 15
    x *= 2246822519
    x ~= x >> 13
    return f64(x % 2001) / 10 - 100 // -100.0 .. +100.0 in 0.1 ms steps
}

// Title -> Play through the menu (confirm, released between presses).
@(private = "file")
press_play :: proc(s: ^Session, input: ^ve.InputState) -> bool {
    for k in 0 ..< 12 {
        ve.input_script_frame(input)
        if k % 2 == 0 { ve.input_script_hold(&s.controls, input, "menu_confirm") }
        session_frame(s, input)
        if s.mode == .Play { return true }
    }
    return false
}

@(private = "file")
ms_at :: proc(s: ^Session, raw: f64) -> f64 { return ve.audio_stream_virtual_ms(&s.stream, raw) }

// Drive the round with a scripted player. The press of note i happens at raw
// stream time start + note.time + error + lag; the release of a hold at its end
// (plus the same error and lag).
drive :: proc(s: ^Session, pl: Script_Player, r: ^Run) {
    input: ve.InputState
    if !press_play(s, &input) { r.why = "Play on the title did not start a round"; return }
    next := 0
    release: [LANES]f64 // raw time to let go (0: not held)
    held_note: [LANES]bool
    rate := f64(s.stream.rate)
    err :: proc(pl: Script_Player, i: int) -> f64 {
        e := pl.offset_ms + pl.lag_ms
        if pl.jitter != 0 { e += jitter_ms(pl.jitter, i) }
        return e / 1000
    }
    limit := int((s.chart.length + 5) * 60)
    paused_frames := 0
    for f in 0 ..< limit {
        if s.result.open { break }
        if pl.stop_at > 0 && s.now >= pl.stop_at { break }
        r.frames = f
        ve.input_script_frame(&input)
        t_end := ve.audio_stream_time(&s.stream) + 1.0 / 60 // the clock after this frame's advance
        base := f64(s.start) / rate
        // a pause half way: Pause, three frames, then Resume (the first row)
        if pl.pause_at > 0 && !r.paused && s.now >= pl.pause_at {
            if paused_frames == 0 { ve.input_script_hold(&s.controls, &input, "pause") }
            if paused_frames == 4 { ve.input_script_hold(&s.controls, &input, "menu_confirm") }
            paused_frames += 1
            if paused_frames > 4 && !s.menu.open { r.paused = true }
            session_frame(s, &input)
            continue
        }
        if s.menu.open { session_frame(s, &input); continue }
        for l in 0 ..< LANES {
            if !held_note[l] { continue }
            if base + release[l] <= t_end {
                ve.rhythm_input_script(&s.log, &s.controls, &input, LANE_ACTIONS[l], ms_at(s, base + release[l]), down = false)
                held_note[l] = false
            } else {
                ve.input_script_hold(&s.controls, &input, LANE_ACTIONS[l])
            }
        }
        for pl.press && next < len(s.chart.notes) {
            n := s.chart.notes[next]
            at := base + n.time + err(pl, next)
            if at > t_end { break }
            ve.rhythm_input_script(&s.log, &s.controls, &input, LANE_ACTIONS[n.lane], ms_at(s, at))
            if n.len > 0 {
                held_note[n.lane] = true
                release[n.lane] = n.end + err(pl, next)
            }
            if pl.jitter != 0 {
                j := ve.rhythm_judge(s.play.windows, err(pl, next))
                r.expect[j] += 1
            }
            next += 1
        }
        session_frame(s, &input)
    }
    r.play = s.play
    r.outcome = s.flow.outcome
    h := u64(0xcbf29ce484222325)
    for hit in s.play.hits {
        h = (h ~ u64(hit.note + 1)) * 0x100000001b3
        h = (h ~ u64(hit.judgement)) * 0x100000001b3
        h = (h ~ u64(i64(math.round(hit.delta * 1e6)))) * 0x100000001b3
    }
    r.hash = (h ~ u64(s.play.score)) * 0x100000001b3
}

@(private = "file")
fresh :: proc(s: ^Session) -> bool {
    s^ = {}
    return session_init(s, "")
}

// Settings -> Calibrate timing through the menu, then tap: the audio phase
// on the click heard lag_ms late, the video phase on the flash seen
// video_ms off. Confirms the result (settings hold the offsets after).
calibrate :: proc(s: ^Session, lag_ms, video_ms: f64) -> string {
    input: ve.InputState
    ve.game_menu_open(&s.menu, .Title) // Title -> Settings, as a player gets there
    ve.ui_menu_push(&s.menu.ui, int(ve.Game_Menu_Page.Settings))
    ve.input_script_frame(&input)
    session_frame(s, &input) // builds the rows
    if s.menu.calibrate_item < 0 { return "no Calibrate timing row in Settings" }
    s.menu.ui.cursor[s.menu.ui.depth] = s.menu.calibrate_item
    ve.input_script_frame(&input)
    ve.input_script_hold(&s.controls, &input, "menu_confirm")
    session_frame(s, &input)
    if s.mode != .Calibrate { return "Calibrate timing did not open the calibration" }
    period := 60 / CAL_BPM
    beat := 1
    for f in 0 ..< 60 * 40 {
        if s.cal_phase == .Done { break }
        ve.input_script_frame(&input)
        t_end := ve.audio_stream_time(&s.stream) + 1.0 / 60
        base := f64(s.cal_start) / f64(s.stream.rate)
        off := s.cal_phase == .Audio ? lag_ms : f64(s.menu.settings.audio_offset_ms) + video_ms
        at := base + f64(beat) * period + off / 1000
        if at <= t_end {
            ve.rhythm_input_script(&s.log, &s.controls, &input, LANE_ACTIONS[beat % LANES], ms_at(s, at))
            beat += 1
        }
        session_frame(s, &input)
        _ = f
    }
    if s.cal_phase != .Done { return "the calibration did not finish" }
    for k in 0 ..< 4 { // confirm (released between)
        ve.input_script_frame(&input)
        if k % 2 == 1 { ve.input_script_hold(&s.controls, &input, "menu_confirm") }
        session_frame(s, &input)
        if s.mode == .Menu { break }
    }
    if s.mode != .Menu || ve.game_menu_page(&s.menu) != .Settings { return "confirming the calibration did not return to Settings" }
    // back out to the title for the next round
    for k in 0 ..< 6 {
        ve.input_script_frame(&input)
        if k % 2 == 1 { ve.input_script_hold(&s.controls, &input, "menu_back") }
        session_frame(s, &input)
        if ve.game_menu_page(&s.menu) == .Title { break }
    }
    return ""
}

run_headless :: proc(seed: u64) -> bool {
    why := ""
    fail :: proc(why: ^string, msg: string) { if why^ == "" { why^ = msg } }
    s: Session
    defer session_destroy(&s)
    if !fresh(&s) { fmt.println("RHYTHM FAIL the chart did not load"); return false }
    notes := len(s.chart.notes)
    best := ve.rhythm_max_score(&s.chart)
    if abs(s.chart.offset - f64(SONG_LEAD_BARS * 4) * 60 / SONG_BPM) > 1e-9 { fail(&why, "the chart's offset is not the song's count-in") }

    perfect: Run
    drive(&s, {press = true}, &perfect)
    if perfect.play.counts[.Perfect] != notes { fail(&why, fmt.tprintf("perfect run: %d of %d perfect", perfect.play.counts[.Perfect], notes)) }
    if perfect.play.score != best { fail(&why, "perfect run: not the best score") }
    if perfect.outcome != .Win { fail(&why, "perfect run: not won") }
    grade := ve.rhythm_grade(&s.play)
    if grade != "S" { fail(&why, "perfect run: not grade S") }
    session_destroy(&s); fresh(&s)

    late: Run
    drive(&s, {press = true, offset_ms = 50}, &late)
    if late.play.counts[.Great] != notes { fail(&why, "late run: not all great") }
    late_mean := ve.rhythm_mean_offset_ms(&s.play)
    if abs(late_mean - 50) > 0.5 { fail(&why, "late run: the mean offset is not +50 ms") }
    session_destroy(&s); fresh(&s)

    early: Run
    drive(&s, {press = true, offset_ms = -90}, &early)
    if early.play.counts[.Good] != notes { fail(&why, "early run: not all good") }
    session_destroy(&s); fresh(&s)

    miss: Run
    drive(&s, {press = false}, &miss)
    if miss.play.counts[.Miss] != notes || miss.play.score != 0 { fail(&why, "miss run: not every note missed") }
    if miss.outcome != .Lose { fail(&why, "miss run: not lost") }
    session_destroy(&s); fresh(&s)

    jit: Run
    drive(&s, {press = true, jitter = u32(seed) + 1}, &jit)
    for j in ve.Rhythm_Judgement {
        if jit.play.counts[j] != jit.expect[j] { fail(&why, fmt.tprintf("jitter run: %v %d, expected %d", j, jit.play.counts[j], jit.expect[j])) }
    }
    jit_summary := ve.rhythm_summary(&s.play)
    session_destroy(&s); fresh(&s)

    pause: Run
    drive(&s, {press = true, pause_at = s.chart.length / 2}, &pause)
    if !pause.paused { fail(&why, "pause run: did not pause and resume") }
    if pause.play.counts[.Perfect] != notes { fail(&why, "pause run: a pause broke the timing") }
    session_destroy(&s); fresh(&s)

    uncal: Run
    drive(&s, {press = true, lag_ms = 45}, &uncal)
    if uncal.play.counts[.Great] != notes { fail(&why, "uncalibrated late player: not all great") }
    session_destroy(&s); fresh(&s)

    if w := calibrate(&s, 45, -20); w != "" { fail(&why, w) }
    audio_ms, video_ms := int(s.menu.settings.audio_offset_ms), int(s.menu.settings.video_offset_ms)
    if audio_ms != 45 { fail(&why, fmt.tprintf("calibration: audio offset %d, expected 45", audio_ms)) }
    if video_ms != -20 { fail(&why, fmt.tprintf("calibration: video offset %d, expected -20", video_ms)) }
    cal: Run
    drive(&s, {press = true, lag_ms = 45}, &cal)
    if cal.why != "" { fail(&why, cal.why) }
    if cal.play.counts[.Perfect] != notes { fail(&why, fmt.tprintf("calibrated late player: not all perfect (%s, page %v open %v)", ve.rhythm_summary(&s.play), ve.game_menu_page(&s.menu), s.menu.open)) }
    session_destroy(&s); fresh(&s)

    again: Run
    drive(&s, {press = true}, &again)
    if again.hash != perfect.hash { fail(&why, "rerun differs") }

    ok := why == ""
    fmt.printfln("RHYTHM seed=%d notes=%d perfect=%d/%d score=%d grade=%s late50=great:%d mean=%+.1fms early90=good:%d miss=%d jitter=[%s] pause=%v uncal45=great:%d calib=audio:%+d,video:%+d cal45=perfect:%d hash=%16x %s%s",
        seed, notes, perfect.play.counts[.Perfect], notes, perfect.play.score, grade, late.play.counts[.Great], late_mean,
        early.play.counts[.Good], miss.play.counts[.Miss], jit_summary, pause.paused, uncal.play.counts[.Great],
        audio_ms, video_ms, cal.play.counts[.Perfect], perfect.hash, ok ? "OK" : "FAIL ", why)
    return ok
}
