package rhythm

// The intro: a two-second video before the title, played by the engine's
// video player (video.odin) on the session's audio stream, so its picture
// follows its sound. It is made at start by the engine's encoder from frames
// drawn here (the four lanes' lights coming on with a rising chord), so the
// game ships no video file; `--make-video FILE` writes it out and `--video
// FILE` plays a .vev file instead. Any lane key, Enter, Esc, a click or a tap
// skips it; `--no-intro` leaves it out.
//
// intro_check (run by --seed) prints the VIDEO line: the intro decodes back
// to the drawn frames exactly, plays through on the stream's clock with every
// shown frame the one for the sound's position, a key press skips it to the
// title without starting a round, a seek lands on the same pixels as playing
// through, and a written .vev file reads back the same.

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

INTRO_W :: 400
INTRO_H :: 240
INTRO_FPS :: 30
INTRO_FRAMES :: 60 // two seconds: four beats at the song's 120 BPM

intro_tex: ^SDL.Texture

// One frame of the intro (RGBA8): a still dark gradient, the four lane
// lights coming on one per beat and ringing out, the hit line sweeping in.
intro_draw :: proc(k: int, out: []u8) {
    t := f32(k) / INTRO_FPS
    beat := f32(60 / SONG_BPM)
    for y in 0 ..< INTRO_H {
        for x in 0 ..< INTRO_W {
            o := (y * INTRO_W + x) * 4
            g := f32(y) / INTRO_H
            r, gr, b := 14 + 18 * g, 10 + 6 * g, 30 + 30 * g
            for lane in 0 ..< LANES {
                on := f32(lane) * beat
                if t < on { continue }
                c := LANE_COLORS[lane]
                cx, cy := f32(INTRO_W) * (0.2 + 0.2 * f32(lane)), f32(INTRO_H) * 0.45
                dx, dy := f32(x) - cx, f32(y) - cy
                d := math.sqrt(dx * dx + dy * dy)
                age := t - on
                rad := 28 * min(age / 0.15, 1)                       // the light grows in
                ring := 28 + 90 * age                                // and a ring rings out
                glow := max(1 - abs(d - ring) / 4, 0) * max(1 - age / 1.2, 0)
                k2 := d < rad ? f32(1) : glow
                r = r * (1 - k2) + f32(c.r) * k2
                gr = gr * (1 - k2) + f32(c.g) * k2
                b = b * (1 - k2) + f32(c.b) * k2
            }
            // the hit line sweeps in from the left
            if y >= INTRO_H * 3 / 4 && y < INTRO_H * 3 / 4 + 3 && f32(x) < f32(INTRO_W) * min(t / 1.5, 1) { r, gr, b = 235, 238, 245 }
            out[o + 0], out[o + 1], out[o + 2], out[o + 3] = u8(min(r, 255)), u8(min(gr, 255)), u8(min(b, 255)), 255
        }
    }
}

// The intro as a .vev file's bytes (allocator's).
intro_video_bytes :: proc(allocator := context.allocator) -> []u8 {
    enc: ve.Video_Encoder
    ve.video_encoder_init(&enc, INTRO_W, INTRO_H, INTRO_FPS, 1, 15)
    defer ve.video_encoder_destroy(&enc)
    buf := make([]u8, INTRO_W * INTRO_H * 4)
    defer delete(buf)
    for k in 0 ..< INTRO_FRAMES {
        intro_draw(k, buf)
        ve.video_encoder_frame(&enc, buf)
    }
    ve.video_encoder_audio(&enc, ve.music_stinger_samples(.Rise, 57, SONG_BPM, context.temp_allocator))
    return ve.video_encoder_finish(&enc, allocator)
}

// Start the intro from a file's bytes (kept in the session until it closes).
intro_start :: proc(s: ^Session, data: []u8) -> bool {
    if err := ve.video_player_open(&s.intro, data, &s.stream, .Music, 0.8); err != .None {
        fmt.eprintln("rhythm: the intro video did not open:", err)
        delete(data)
        return false
    }
    s.intro_data = data
    s.intro_on = true
    ve.video_player_play(&s.intro)
    ve.video_player_update(&s.intro)
    return true
}

intro_close :: proc(s: ^Session) {
    if !s.intro_on { return }
    ve.video_player_destroy(&s.intro)
    delete(s.intro_data)
    s.intro_data = nil
    s.intro_on = false
    s.menu.wait_release = true // the key that skipped does not also press Play
}

// One frame of the intro: the picture follows the sound; any key skips.
intro_frame :: proc(s: ^Session, input: ^ve.InputState) {
    ve.video_player_update(&s.intro)
    skip := input.mouse_buttons[1] && !input.mouse_buttons_prev[1]
    for a in ([]string{"lane0", "lane1", "lane2", "lane3", "pause", "menu_confirm", "menu_back"}) {
        if ve.input_action_pressed(&s.controls, input, a) { skip = true }
    }
    for g in ve.input_touch_gestures(&input.touch) { if g.kind == .Tap { skip = true } }
    if skip || s.intro.done { intro_close(s) }
}

// The frame, scaled up and centred, with the title and a skip hint over it.
draw_intro :: proc(s: ^Session, ren: ^SDL.Renderer) {
    SDL.SetRenderDrawColor(ren, 6, 4, 14, 255)
    SDL.RenderClear(ren)
    if ve.video_player_sdl_texture(&s.intro, ren, &intro_tex) {
        sc := min(f32(SCREEN_W) / INTRO_W, f32(SCREEN_H) / INTRO_H)
        w, h := i32(INTRO_W * sc), i32(INTRO_H * sc)
        dst := SDL.Rect{(SCREEN_W - w) / 2, (SCREEN_H - h) / 2, w, h}
        SDL.RenderCopy(ren, intro_tex, nil, &dst)
    }
    if !hud_ready { ve.ui_init(&hud_ui); hud_ready = true }
    ui := &hud_ui
    ve.ui_hud_begin(ui)
    title := TITLE
    ts := ve.ui_text_size(ui, title, 3)
    ve.ui_text_scaled(ui, (SCREEN_W - ts.x) / 2, 40, title, {240, 238, 250, 255}, 3, {0, 0, 0, 160})
    hint := "any key skips"
    hs := ve.ui_text_size(ui, hint, 1.4)
    ve.ui_text_scaled(ui, SCREEN_W - hs.x - 20, SCREEN_H - hs.y - 16, hint, {200, 196, 220, 220}, 1.4)
    // the time bar, from the player's clock
    d := ve.video_duration(s.intro.video.info)
    k := d > 0 ? f32(ve.video_player_time(&s.intro) / d) : 0
    ve.ui_rect(ui, {20, SCREEN_H - 8, SCREEN_W - 40, 3}, {60, 56, 80, 255})
    ve.ui_rect(ui, {20, SCREEN_H - 8, (SCREEN_W - 40) * k, 3}, {235, 238, 245, 255})
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

intro_shutdown :: proc() {
    if intro_tex != nil { SDL.DestroyTexture(intro_tex); intro_tex = nil }
}

// ---------------------------------------------------------------------------
// The VIDEO check
// ---------------------------------------------------------------------------

intro_check :: proc(seed: u64) -> bool {
    why := ""
    fail :: proc(why: ^string, msg: string) { if why^ == "" { why^ = msg } }
    data := intro_video_bytes()
    size := len(data)
    raw := INTRO_W * INTRO_H * 3 * INTRO_FRAMES
    // lossless: every decoded frame is the drawn one
    exact := 0
    {
        v, err := ve.video_open(data)
        defer ve.video_close(&v)
        if err != .None { fail(&why, fmt.tprintf("the intro does not open: %v", err)) }
        rgb := make([]u8, INTRO_W * INTRO_H * 3)
        defer delete(rgb)
        want := make([]u8, INTRO_W * INTRO_H * 4)
        defer delete(want)
        for k in 0 ..< v.info.frames {
            if !ve.video_decode_frame(&v, k, rgb) { break }
            intro_draw(k, want)
            same := true
            for i in 0 ..< INTRO_W * INTRO_H { if rgb[i * 3] != want[i * 4] || rgb[i * 3 + 1] != want[i * 4 + 1] || rgb[i * 3 + 2] != want[i * 4 + 2] { same = false; break } }
            if same { exact += 1 }
        }
    }
    if exact != INTRO_FRAMES { fail(&why, fmt.tprintf("%d of %d frames decode exactly", exact, INTRO_FRAMES)) }
    // a file on disk reads back the same
    file_ok := false
    {
        base, _ := os.temp_directory(context.temp_allocator)
        path := fmt.tprintf("%s/rhythm-intro-%d-%d.vev", strings.trim_right(len(base) > 0 ? base : ".", "/\\"), os.get_pid(), seed)
        if os.write_entire_file(path, data) == nil {
            back, err := os.read_entire_file_from_path(path, context.temp_allocator)
            v, verr := ve.video_open(back)
            file_ok = err == nil && verr == .None && len(back) == len(data) && v.info.frames == INTRO_FRAMES
            ve.video_close(&v)
            os.remove(path)
        }
    }
    if !file_ok { fail(&why, "the written .vev file did not read back") }
    // play through on a session: each frame shown is the one for the sound's position
    s := new(Session)
    defer free(s)
    played, dropped, frames := 0, 0, 0
    max_av := 0.0
    if !session_init(s, "") { fail(&why, "no session") } else {
        defer session_destroy(s)
        input: ve.InputState
        if !intro_start(s, data) { fail(&why, "the intro did not start") }
        data = nil
        for frames = 0; frames < 60 * 5 && s.intro_on; frames += 1 {
            ve.input_script_frame(&input)
            session_frame(s, &input)
            if !s.intro_on { break }
            sound := ve.audio_stream_voice_pos(&s.stream, s.intro.voice) / f64(ve.AUDIO_SYNTH_RATE)
            if sound >= 0 {
                if s.intro.shown != int(sound * INTRO_FPS + 1e-9) { fail(&why, fmt.tprintf("frame %d shown at %.4f s of sound", s.intro.shown, sound)) }
                max_av = max(max_av, (sound - f64(s.intro.shown) / INTRO_FPS) * 1000)
            }
            played, dropped = s.intro.presented, s.intro.dropped
        }
        if s.intro_on { fail(&why, "the intro did not end") }
        if !s.menu.open || ve.game_menu_page(&s.menu) != .Title || s.flow.state != .Title { fail(&why, "the intro did not end on the title") }
    }
    // skip: a key press half way closes it on the title, and no round starts
    skip_ok := false
    seek_ok := false
    s2 := new(Session)
    defer free(s2)
    if session_init(s2, "") {
        defer session_destroy(s2)
        input: ve.InputState
        intro_start(s2, intro_video_bytes())
        // seek: to 1.2 s the same pixels as playing through
        ve.video_player_seek(&s2.intro, 1.2)
        ve.video_player_update(&s2.intro)
        want := make([]u8, INTRO_W * INTRO_H * 4)
        defer delete(want)
        intro_draw(36, want)
        seek_ok = s2.intro.shown == 36
        for i in 0 ..< INTRO_W * INTRO_H * 4 { if s2.intro.rgba[i] != want[i] { seek_ok = false; break } }
        for _ in 0 ..< 10 { ve.input_script_frame(&input); session_frame(s2, &input) }
        ve.input_script_frame(&input)
        ve.input_script_hold(&s2.controls, &input, "menu_confirm")
        session_frame(s2, &input)
        closed := !s2.intro_on
        for _ in 0 ..< 3 { ve.input_script_frame(&input); ve.input_script_hold(&s2.controls, &input, "menu_confirm"); session_frame(s2, &input) } // still held: the title waits for a release
        skip_ok = closed && s2.flow.state == .Title && s2.mode == .Menu && s2.menu.open
    }
    if !seek_ok { fail(&why, "a seek did not land on the played-through pixels") }
    if !skip_ok { fail(&why, "a key did not skip to the title") }
    ok := why == ""
    fmt.printfln("VIDEO seed=%d frames=%d size=%d bytes (%.1f%% of raw RGB) lossless=%d/%d played=%d dropped=%d max_av=%.1fms in %d updates skip=%v seek=%v file=%v %s%s",
        seed, INTRO_FRAMES, size, 100 * f64(size) / f64(raw), exact, INTRO_FRAMES, played, dropped, max_av, frames, skip_ok, seek_ok, file_ok, ok ? "OK" : "FAIL ", why)
    return ok
}
