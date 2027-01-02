package tactics3d

// The opening cinematic and auto quality.
//
// Intro: scenes/intro.vseq.json (engine cine_seq.odin; built into the game
// with #load, so it ships inside the binary) flies the camera over the yard
// before the title: a fade in, the yard, the Wardens' line, the Reavers, a
// rise to the battle view and a dip to black. While it plays the game hands
// its camera to the sequence and draws only the letterbox, the fade, the
// title and captions; its "title" and "caption" events put text up, its cues
// are sound names in audio.odin, its must_fire "state battle" event hands
// over to the title menu (also on a skip: Esc, pad B or pad Start).
// `tactics3d --intro-check` plays it headless to the end and skipped, and
// --seed runs do the same as part of their check.
//
// Auto quality: an R3D_Quality_Auto governor (engine quality_auto.odin) on
// the profiler's frame times, set from the Settings page's Quality row
// (Auto, a fixed tier, Off) and stepping the look tier and render scale; F3
// shows its readout.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

INTRO_JSON :: #load("scenes/intro.vseq.json", string)
INTRO_TITLE_S :: f32(3.6)   // seconds a title stays up
INTRO_CAPTION_S :: f32(2.6) // and a caption
HANDOFF_S :: f32(0.8)       // fade back in after the intro

Intro :: struct {
    seq:       ve.R3D_Sequence,
    player:    ve.R3D_Seq_Player,
    on:        bool,
    title:     string,
    title_t:   f32,
    caption:   string,
    caption_t: f32,
    handoff:   f32, // seconds of fade-in left after the hand-off
    hold:      bool, // shots: the playhead stays where --intro put it
}

intro_load :: proc(it: ^Intro) -> string {
    return ve.r3d_seq_parse(INTRO_JSON, &it.seq)
}

intro_start :: proc(g: ^Game) {
    it := &g.intro
    ve.r3d_seq_play(&it.player, &it.seq)
    it.on = true
    ve.r3d_quality_hitch(1) // the first frames build shaders and targets
}

// Events and cues the sequence fired: text up, sounds, the hand-off.
intro_fire :: proc(g: ^Game, fired: []ve.R3D_Seq_Fired) {
    it := &g.intro
    for f in fired {
        switch f.kind {
        case .Event:
            e := f.event
            switch e.kind {
            case "title": it.title, it.title_t = e.args, INTRO_TITLE_S
            case "caption": it.caption, it.caption_t = e.args, INTRO_CAPTION_S
            case "state": if e.name == "battle" { intro_end(g) }
            }
        case .Cue:
            if !f.skipped && len(g.shot) == 0 { ve.game_sfx_play(&sfx, f.cue.cue, f.cue.volume) }
        case .Line, .Anim, .Move: // the intro has no subtitles, clips or move markers
        }
    }
}

intro_end :: proc(g: ^Game) {
    it := &g.intro
    if !it.on { return }
    it.on = false
    it.handoff = it.player.skipped ? HANDOFF_S * 0.5 : HANDOFF_S
    it.title_t, it.caption_t = 0, 0
    if len(g.shot) == 0 { menu_open(g, .Title) }
}

// One frame of the intro (play): skip input, the playhead, the text timers.
intro_step :: proc(g: ^Game, dt: f32) {
    it := &g.intro
    if !it.on { it.handoff = max(it.handoff - dt, 0); return }
    if it.hold { return }
    if ve.input_action_pressed(&g.controls, &g.e.input, "skip_intro") {
        if fired, ok := ve.r3d_seq_skip(&it.player); ok { intro_fire(g, fired) }
    } else {
        intro_fire(g, ve.r3d_seq_update(&it.player, dt))
    }
    it.title_t = max(it.title_t - dt, 0)
    it.caption_t = max(it.caption_t - dt, 0)
    if it.on && ve.r3d_seq_is_done(&it.player) { intro_end(g) } // a sequence without the state event
}

// Play the intro from the top to `seconds` in fixed steps (shots).
intro_advance :: proc(g: ^Game, seconds: f32) {
    it := &g.intro
    intro_start(g)
    for it.on && it.player.time + 1e-4 < seconds {
        step := min(f32(1.0 / 60), seconds - it.player.time)
        intro_fire(g, ve.r3d_seq_update(&it.player, step))
        it.title_t = max(it.title_t - step, 0)
        it.caption_t = max(it.caption_t - step, 0)
    }
    it.hold = true
}

// The camera while the intro plays.
intro_camera :: proc(g: ^Game) -> bool {
    if !g.intro.on { return false }
    s := ve.r3d_seq_sample(&g.intro.player)
    return ve.r3d_seq_apply_camera(s, &g.cam)
}

// Letterbox, fade, title and caption (instead of the battle HUD).
intro_draw :: proc(g: ^Game, ui: ^ve.Ui, sw, sh, k: f32) {
    it := &g.intro
    if !it.on {
        if it.handoff > 0 { ve.ui_rect(ui, {0, 0, sw, sh}, {3, 3, 4, u8(clamp(it.handoff / HANDOFF_S, 0, 1) * 255)}) }
        return
    }
    s := ve.r3d_seq_sample(&it.player)
    alpha :: proc(t, total: f32) -> u8 { // in quickly, out slowly
        a := min((total - t) / 0.5, t / 0.9, 1)
        return u8(clamp(a, 0, 1) * 255)
    }
    if it.title_t > 0 {
        a := alpha(it.title_t, INTRO_TITLE_S)
        ts := ve.ui_text_size(ui, it.title, 4.2 * k)
        ve.ui_text_scaled(ui, (sw - ts.x) / 2, sh * 0.36, it.title, {236, 230, 214, a}, 4.2 * k, {0, 0, 0, a / 2})
    }
    if it.caption_t > 0 {
        a := alpha(it.caption_t, INTRO_CAPTION_S)
        cs := ve.ui_text_size(ui, it.caption, 1.7 * k)
        bar := s.letterbox * sh
        ve.ui_text_scaled(ui, (sw - cs.x) / 2, sh - bar - cs.y - 18 * k, it.caption, {226, 228, 232, a}, 1.7 * k, {0, 0, 0, a / 2})
    }
    ve.r3d_seq_draw_overlay(ui, s, {sw, sh})
    if len(g.shot) == 0 {
        hint := fmt.tprintf("%s skip", ve.input_action_key_text(&g.controls, "skip_intro"))
        hs := ve.ui_text_size(ui, hint, 1.1 * k)
        ve.ui_text_scaled(ui, sw - hs.x - 18 * k, sh - hs.y - 10 * k, hint, {180, 184, 190, 200}, 1.1 * k, ve.UI_HUD_SHADOW)
    }
}

// Headless: the intro parses, plays to its end at 60 fps firing every event
// and cue once in order with a sane camera, and a skip fires only the
// hand-off. Returns a summary and whether it held.
intro_check :: proc() -> (summary: string, ok: bool) {
    seq: ve.R3D_Sequence
    if err := ve.r3d_seq_parse(INTRO_JSON, &seq); len(err) > 0 { return fmt.tprintf("intro=bad(%s)", err), false }
    defer ve.r3d_seq_destroy(&seq)
    p: ve.R3D_Seq_Player
    ve.r3d_seq_play(&p, &seq)
    order := strings.builder_make(context.temp_allocator)
    events, cues, frames := 0, 0, 0
    sane := true
    first_fade, mid_fade := f32(-1), f32(-1)
    for !ve.r3d_seq_is_done(&p) && frames < 60 * 600 {
        for f in ve.r3d_seq_update(&p, 1.0 / 60) {
            if f.kind == .Event { events += 1; fmt.sbprintf(&order, "%s ", f.event.name) } else { cues += 1 }
        }
        s := ve.r3d_seq_sample(&p)
        for v in ([6]f32{s.eye.x, s.eye.y, s.eye.z, s.target.x, s.target.y, s.target.z}) {
            if math.is_nan(v) || math.is_inf(v) || abs(v) > 500 { sane = false }
        }
        if s.eye.y < 0.5 || s.letterbox < 0 || s.letterbox > 0.5 { sane = false }
        if frames == 0 { first_fade = s.fade }
        if abs(p.time - 5) < 0.5 / 60 { mid_fade = s.fade }
        frames += 1
    }
    played := ve.r3d_seq_is_done(&p) && !p.skipped && events == len(seq.events) && cues == len(seq.cues) && strings.has_suffix(strings.to_string(order), "battle ")
    // skipped a second in: only the must_fire hand-off, flagged
    ve.r3d_seq_play(&p, &seq)
    ve.r3d_seq_update(&p, 1)
    fired, sok := ve.r3d_seq_skip(&p)
    skip := sok && len(fired) == 1 && fired[0].skipped && fired[0].event.name == "battle"
    ok = played && sane && skip && first_fade > 0.9 && mid_fade == 0
    return fmt.tprintf("intro=%s(%.2fs,%d frames,%d events,%d cues,skip %s)", ok ? "ok" : "FAIL", p.seq.duration, frames, events, cues, skip ? "ok" : "bad"), ok
}

// ---------------------------------------------------------------------------
// Auto quality
// ---------------------------------------------------------------------------

quality_init :: proc(g: ^Game) {
    // the render settings start the governor: the default start (high) keeps the look the game ships with
    // (Ultra: QUALITY high, native size); another start tier, or a fixed quality, comes from the scene or --quality
    start := g.rs.tier == .High && g.rs.quality == .Auto ? ve.R3D_Quality_Tier.Ultra : g.rs.tier
    ve.r3d_quality_auto_init(&g.quality, start)
    refresh := f32(0)
    mode: SDL.DisplayMode
    if g.e.window != nil && SDL.GetWindowDisplayMode(g.e.window, &mode) == 0 { refresh = f32(mode.refresh_rate) }
    ve.r3d_quality_auto_configure(&g.quality, g.menu.settings, refresh)
    if g.rs.quality == .Fixed { g.quality.mode, g.quality.tier = .Fixed, g.rs.tier } // until the Settings page changes it
    quality_apply(g)
}

// The tier onto the renderer; Off: native size and the game's own look.
quality_apply :: proc(g: ^Game) {
    ve.gl3d_quality_apply(g.r, &g.env, g.look, &g.quality, g.out_w, g.out_h)
    if g.quality.mode == .Off {
        ve.gl3d_look_apply(g.r, &g.env, g.look, g.look_q)
        if g.r.width != g.out_w || g.r.height != g.out_h { ve.gl3d_resize(g.r, g.out_w, g.out_h) }
        ve.gl3d_set_upscale(g.r, g.out_w, g.out_h)
    }
    if !g.rs.shadows { sun := g.r.sun; sun.cast_shadows = false; ve.gl3d_set_sun(g.r, sun) } // render settings: shadows off
    // the tier's probe GI and reflection settings (gi.odin)
    gi_apply_settings(g, g.quality.mode == .Off ? ve.r3d_probe_settings(g.look_q) : ve.r3d_probe_settings_for_tier(g.quality.tier))
}

// Once a frame: the profiler's times into the governor, a step onto the GL.
quality_step :: proc(g: ^Game, dt: f32) {
    cpu, gpu := ve.r3d_quality_profiler_sample()
    if ve.r3d_quality_auto_frame(&g.quality, cpu, gpu, dt) || g.quality.changed { quality_apply(g) }
}

// The Settings page changed the Quality row.
quality_settings_changed :: proc(g: ^Game) {
    ve.r3d_quality_auto_configure(&g.quality, g.menu.settings, g.quality.target_fps)
    quality_apply(g)
}

// Window pixels to frame pixels (the frame is smaller under a render scale).
window_to_frame :: proc(g: ^Game) -> f32 {
    return g.out_w > 0 ? f32(g.r.width) / f32(g.out_w) : 1
}
