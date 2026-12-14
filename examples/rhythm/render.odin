package rhythm

// Drawing (window and shots): four lanes with notes falling to the hit line,
// held notes as bars, lit keys, the judgement and combo, a progress bar,
// the calibration screen, the menus and the result screen. All through the
// engine's Ui (ui_rect / ui_text_scaled) drawn with ui_draw_sdl.

import "core:fmt"
import "core:math"
import SDL "vendor:sdl2"
import ve "voidengine:core"

SCREEN_W :: 800
SCREEN_H :: 600
LANE_W :: 92
HIT_Y :: 500
SCROLL :: 520 // pixels per second (a note shows ~1 s before its time)

LANE_COLORS := [LANES]ve.Ui_Color{{255, 92, 160, 255}, {80, 220, 255, 255}, {255, 214, 90, 255}, {150, 120, 255, 255}}
JUDGE_COLORS := [ve.Rhythm_Judgement]ve.Ui_Color{
    .None = {0, 0, 0, 0}, .Perfect = {120, 255, 220, 255}, .Great = {120, 200, 255, 255},
    .Good = {255, 220, 120, 255}, .Miss = {255, 90, 110, 255},
}

hud_ui: ve.Ui
hud_ready: bool

@(private = "file")
fade :: proc(c: ve.Ui_Color, a: f32) -> ve.Ui_Color {
    return {c.r, c.g, c.b, u8(clamp(f32(c.a) * a, 0, 255))}
}

@(private = "file")
mix :: proc(c: ve.Ui_Color, k: f32) -> ve.Ui_Color { // toward white
    return {u8(f32(c.r) + (255 - f32(c.r)) * k), u8(f32(c.g) + (255 - f32(c.g)) * k), u8(f32(c.b) + (255 - f32(c.b)) * k), c.a}
}

lane_x :: proc(lane: int) -> f32 { return f32(SCREEN_W) / 2 - f32(LANES) * LANE_W / 2 + f32(lane) * LANE_W }

draw_frame :: proc(s: ^Session, ren: ^SDL.Renderer) {
    if s.intro_on { draw_intro(s, ren); return } // intro.odin
    if !hud_ready { ve.ui_init(&hud_ui); hud_ready = true }
    ui := &hud_ui
    ve.ui_hud_begin(ui)
    screen := [2]f32{SCREEN_W, SCREEN_H}
    // backdrop: a dark gradient with a soft pulse on the beat
    beat := ve.rhythm_time_beat(&s.chart, s.now)
    pulse := s.mode == .Play && beat >= 0 ? f32(math.exp(-6 * (beat - math.floor(beat)))) : 0
    for i in 0 ..< 12 {
        k := f32(i) / 11
        ve.ui_rect(ui, {0, f32(i) * SCREEN_H / 12, SCREEN_W, SCREEN_H / 12 + 1}, {u8(14 + 18 * k + 10 * pulse), u8(10 + 6 * k), u8(30 + 30 * k + 14 * pulse), 255})
    }
    switch {
    case s.mode == .Calibrate:
        draw_calibration(s, ui, screen)
    case:
        draw_lanes(s, ui)
        if s.mode == .Play || s.result.open { draw_hud(s, ui) }
        if s.flow.state == .Title && s.menu.open { draw_title_art(s, ui) }
    }
    ve.game_menu_draw(&s.menu, ui, screen, 2)
    if s.result.open {
        ve.ui_rect(ui, {0, 0, screen.x, screen.y}, {6, 4, 14, 150})
        ve.game_result_draw(&s.result, ui, screen, 2)
    }
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

@(private = "file")
draw_lanes :: proc(s: ^Session, ui: ^ve.Ui) {
    x0 := lane_x(0)
    ve.ui_rect(ui, {x0 - 6, 0, LANES * LANE_W + 12, SCREEN_H}, {8, 6, 18, 220})
    for l in 0 ..< LANES {
        x := lane_x(l)
        ve.ui_rect(ui, {x + LANE_W - 1, 0, 2, SCREEN_H}, {60, 50, 90, 160})
        // the key at the hit line, lit when pressed
        g := s.glow[l]
        c := LANE_COLORS[l]
        ve.ui_rect(ui, {x + 4, HIT_Y - 4, LANE_W - 8, 8}, fade(mix(c, 0.3 * g), 0.55 + 0.45 * g))
        if g > 0 { ve.ui_rect(ui, {x + 4, HIT_Y - 140 * g, LANE_W - 8, 140 * g}, fade(mix(c, 0.2), 0.22 * g)) }
        ve.ui_rect(ui, {x + 10, HIT_Y + 26, LANE_W - 20, 40}, fade(c, 0.18 + 0.5 * g))
        key := ve.input_action_key_text(&s.controls, LANE_ACTIONS[l])
        ks := ve.ui_text_size(ui, key, 2)
        ve.ui_text_scaled(ui, x + LANE_W / 2 - ks.x / 2, HIT_Y + 46 - ks.y / 2, key, {240, 236, 255, 255}, 2, {0, 0, 0, 160})
    }
    if s.play.chart == nil { return }
    t := draw_now(s)
    for n, i in s.chart.notes {
        st := s.play.state[i]
        if st == .Hit || st == .Done { continue }
        y := f32(HIT_Y - (n.time - t) * SCROLL)
        y_end := f32(HIT_Y - (n.end - t) * SCROLL)
        if y_end > SCREEN_H + 40 || y < -40 { continue }
        x := lane_x(n.lane)
        c := LANE_COLORS[n.lane]
        if st == .Missed { c = {110, 90, 120, 200} }
        if n.len > 0 {
            top := y_end
            bottom := st == .Holding ? f32(HIT_Y) : y
            ve.ui_rect(ui, {x + LANE_W / 2 - 14, top, 28, max(bottom - top, 0)}, fade(c, st == .Holding ? 0.85 : 0.5))
        }
        if st == .Holding { continue }
        ve.ui_rect(ui, {x + 8, y - 11, LANE_W - 16, 22}, c)
        ve.ui_rect(ui, {x + 12, y - 8, LANE_W - 24, 5}, fade(mix(c, 0.7), 0.8))
    }
}

@(private = "file")
draw_hud :: proc(s: ^Session, ui: ^ve.Ui) {
    p := &s.play
    ve.ui_text_scaled(ui, 24, 20, fmt.tprintf("%07d", p.score), {255, 240, 250, 255}, 3, {0, 0, 0, 170})
    ve.ui_text_scaled(ui, 24, 64, fmt.tprintf("%.2f%%", ve.rhythm_accuracy(p) * 100), {180, 200, 255, 255}, 2, {0, 0, 0, 160})
    title := s.chart.title
    ts := ve.ui_text_size(ui, title, 2)
    ve.ui_text_scaled(ui, SCREEN_W - 24 - ts.x, 20, title, {230, 210, 255, 255}, 2, {0, 0, 0, 160})
    bpm := fmt.tprintf("%.0f BPM", ve.rhythm_bpm_at(&s.chart, ve.rhythm_time_beat(&s.chart, s.now)))
    bs := ve.ui_text_size(ui, bpm, 1.5)
    ve.ui_text_scaled(ui, SCREEN_W - 24 - bs.x, 52, bpm, {160, 150, 200, 255}, 1.5)
    // progress through the song
    frac := f32(clamp(s.now / max(s.chart.length, 1), 0, 1))
    ve.ui_rect(ui, {0, SCREEN_H - 6, SCREEN_W, 6}, {30, 24, 50, 255})
    ve.ui_rect(ui, {0, SCREEN_H - 6, SCREEN_W * frac, 6}, {255, 92, 160, 255})
    // count-in
    if s.now < 0 && s.mode == .Play {
        n := int(math.ceil(-s.now / (60 / SONG_BPM)))
        if n >= 1 && n <= 4 {
            txt := fmt.tprintf("%d", n)
            sz := ve.ui_text_size(ui, txt, 6)
            ve.ui_text_scaled(ui, SCREEN_W / 2 - sz.x / 2, 220, txt, {255, 255, 255, 230}, 6, {0, 0, 0, 180})
        }
    }
    // judgement and combo, centred over the lanes
    if s.result.open { return } // the result screen says it all
    if s.pop > 0 && p.last.judgement != .None {
        a := min(s.pop / 0.3, 1)
        txt := ve.RHYTHM_JUDGEMENT_NAMES[p.last.judgement]
        sc := 3 + 0.6 * f32(math.max(s.pop - 0.45, 0) / 0.15)
        sz := ve.ui_text_size(ui, txt, sc)
        ve.ui_text_scaled(ui, SCREEN_W / 2 - sz.x / 2, 300, txt, fade(JUDGE_COLORS[p.last.judgement], a), sc, {0, 0, 0, u8(170 * a)})
        if p.last.judgement != .Miss && abs(p.last.delta) > 0.005 {
            d := fmt.tprintf("%s %.0f ms", p.last.delta < 0 ? "early" : "late", abs(p.last.delta) * 1000)
            ds := ve.ui_text_size(ui, d, 1.5)
            ve.ui_text_scaled(ui, SCREEN_W / 2 - ds.x / 2, 344, d, fade({200, 190, 230, 255}, a), 1.5)
        }
    }
    if p.combo >= 2 {
        txt := fmt.tprintf("%d", p.combo)
        sz := ve.ui_text_size(ui, txt, 4)
        ve.ui_text_scaled(ui, SCREEN_W / 2 - sz.x / 2, 200, txt, {255, 255, 255, 220}, 4, {0, 0, 0, 160})
        cs := ve.ui_text_size(ui, "COMBO", 1.5)
        ve.ui_text_scaled(ui, SCREEN_W / 2 - cs.x / 2, 252, "COMBO", {220, 200, 255, 200}, 1.5)
    }
}

@(private = "file")
draw_title_art :: proc(s: ^Session, ui: ^ve.Ui) {
    // a few static notes in the lanes behind the title menu
    for i in 0 ..< 10 {
        l := (i * 3 + 1) % LANES
        y := f32(60 + i * 46)
        x := lane_x(l)
        ve.ui_rect(ui, {x + 8, y, LANE_W - 16, 22}, fade(LANE_COLORS[l], 0.35))
    }
}

@(private = "file")
draw_calibration :: proc(s: ^Session, ui: ^ve.Ui, screen: [2]f32) {
    head := "Calibrate timing"
    hs := ve.ui_text_size(ui, head, 3)
    ve.ui_text_scaled(ui, screen.x / 2 - hs.x / 2, 40, head, {255, 230, 250, 255}, 3, {0, 0, 0, 170})
    step: string
    switch s.cal_phase {
    case .Audio: step = "1 / 2  Listen: tap any lane key on every click"
    case .Video: step = "2 / 2  Watch: tap any lane key when the ring flashes (no sound)"
    case .Done:  step = "Done: confirm to keep these offsets, back to cancel"
    }
    ss := ve.ui_text_size(ui, step, 1.5)
    ve.ui_text_scaled(ui, screen.x / 2 - ss.x / 2, 100, step, {200, 196, 230, 255}, 1.5)
    // the beat ring: flashes on the video phase, pulses with the click on the audio one
    centre := [2]f32{screen.x / 2, 270}
    f := s.cal_phase == .Done ? 0 : cal_flash(s)
    ve.ui_ring(ui, centre, 90, 6, {120, 100, 180, 255})
    if f > 0 { ve.ui_disc(ui, centre, 84 * (0.6 + 0.4 * f), fade({255, 92, 160, 255}, f)) }
    ve.ui_disc(ui, centre, 10, {240, 230, 255, 255})
    // the taps so far as ticks on a -150 .. +150 ms scale
    sx, sw: f32 = screen.x / 2 - 240, 480
    ve.ui_rect(ui, {sx, 400, sw, 4}, {70, 60, 110, 255})
    ve.ui_rect(ui, {sx + sw / 2 - 1, 388, 2, 28}, {200, 190, 240, 255})
    for o in s.cal.offsets {
        k := f32(clamp(o, -150, 150) / 300 + 0.5)
        ve.ui_rect(ui, {sx + sw * k - 2, 392, 4, 20}, {80, 220, 255, 255})
    }
    lbl := [3]string{"-150 ms (early)", "0", "+150 ms (late)"}
    for t, i in lbl {
        ts := ve.ui_text_size(ui, t, 1)
        ve.ui_text_scaled(ui, sx + sw * f32(i) / 2 - ts.x / 2, 422, t, {160, 150, 200, 255}, 1)
    }
    taps := fmt.tprintf("taps %d / %d   last %+.0f ms   median %+d ms", len(s.cal.offsets), s.cal.want, s.cal_last, ve.rhythm_calibration_result(&s.cal))
    ts := ve.ui_text_size(ui, taps, 1.5)
    ve.ui_text_scaled(ui, screen.x / 2 - ts.x / 2, 456, taps, {230, 220, 255, 255}, 1.5)
    cur := fmt.tprintf("audio offset %+d ms     video offset %+d ms", int(s.menu.settings.audio_offset_ms), int(s.menu.settings.video_offset_ms))
    cs := ve.ui_text_size(ui, cur, 2)
    ve.ui_text_scaled(ui, screen.x / 2 - cs.x / 2, 510, cur, {255, 214, 90, 255}, 2, {0, 0, 0, 160})
}
