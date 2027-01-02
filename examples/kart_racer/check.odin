package kart_racer

// Headless checks. ai_check: six AI cars race; run twice from the seed the
// race must be hash-identical, every car must finish and stay on the track.
// input_check: a scripted player goes through the real frame logic
// (play_frame) with input built from action names: Title -> Play, the
// countdown, a race driven by a good pilot that must win (top three), Pause
// and Resume on the way, the result screen's Play again, a crawling pilot
// that must lose, and the result screen's Title. Run twice, it must end
// hash-identical too. map_shot: the old top-down picture of a finished race.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

Pilot :: enum u8 { Good, Crawl }

// This frame's scripted input for the player's car: the AI driver's logic
// (at full skill) turned into stick and trigger values, or a crawl.
pilot_input :: proc(p: ^Play, input: ^ve.InputState, pilot: Pilot) {
    r := &p.race
    if r.player < 0 { return }
    me := &r.cars[r.player]
    tmp := me^
    tmp.skill = 1
    drive(r, &tmp) // the steering and pedals the AI would use
    me.lane = tmp.lane
    speed := ve.r3d_vehicle_speed(&me.v)
    ve.input_script_axis(&p.controls, input, "steer", clamp(-tmp.v.steer / steer_scale(speed), -1, 1))
    if me.v.model == .Sim { // the sim car's manual box: up near the redline, down when the revs fall
        S := &me.v.sim
        road := ve.r3d_gear_rpm(&me.v, S.gear, me.v.vx) // the revs the road speed gives (the clutch may slip)
        if S.shift_t == 0 && S.gear >= 1 && S.gear < S.gearbox.count && road > S.gearbox.up_rpm - 300 { ve.input_script_hold(&p.controls, input, "shift_up") }
        if S.shift_t == 0 && S.gear > 1 && road < S.gearbox.down_rpm - 300 { ve.input_script_hold(&p.controls, input, "shift_down") }
    }
    switch pilot {
    case .Good:
        ve.input_script_axis(&p.controls, input, "accel", tmp.v.throttle)
        if tmp.v.brake > 0.06 { ve.input_script_axis(&p.controls, input, "decel", tmp.v.brake) }
    case .Crawl:
        if speed < 7 { ve.input_script_axis(&p.controls, input, "accel", 0.5) }
    }
}

FRAME :: f32(1) / 60

// One scripted frame: hold the named actions (menu or gameplay), or drive.
script_frame :: proc(p: ^Play, input: ^ve.InputState, pilot: Pilot, drive_car: bool, actions: ..string) {
    ve.input_script_frame(input)
    for a in actions { ve.input_script_hold(&p.controls, input, a) }
    if drive_car && p.flow.state == .Play && !p.menu.open && !p.result.open { pilot_input(p, input, pilot) }
    play_frame(p, input, FRAME)
    free_all(context.temp_allocator)
}

// Drive with pilot until the result screen opens (or a frame limit).
script_race :: proc(p: ^Play, input: ^ve.InputState, pilot: Pilot, max_frames := 60 * 400) -> bool {
    for _ in 0 ..< max_frames {
        script_frame(p, input, pilot, true)
        if p.result.open { return true }
    }
    return false
}

Input_Check :: struct {
    ok:        bool,
    why:       string,
    win_pos:   int,
    win_time:  f32,
    lose_pos:  int, // 0 = did not finish
    restarts:  int,
    paused_ok: bool,
    hash:      u64,
}

input_check :: proc(seed: u64, laps: int) -> (c: Input_Check) {
    p := new(Play)
    defer { play_destroy(p); free(p) }
    play_init(p, seed, laps, "")
    input: ve.InputState
    fail :: proc(c: ^Input_Check, why: string) -> Input_Check { c.ok, c.why = false, why; return c^ }
    // Title: Play
    script_frame(p, &input, .Good, false)
    script_frame(p, &input, .Good, false, "menu_confirm")
    if p.flow.state != .Countdown { return fail(&c, "Play on the title did not start the countdown") }
    script_frame(p, &input, .Good, false) // release
    // the countdown holds the cars
    for _ in 0 ..< 60 { script_frame(p, &input, .Good, true) }
    if p.race.t != 0 { return fail(&c, "the race ran during the countdown") }
    // the first race: a good pilot, with a pause on the way
    for i := 0; p.flow.state != .Play && i < 600; i += 1 { script_frame(p, &input, .Good, true) }
    for _ in 0 ..< 600 { script_frame(p, &input, .Good, true) }
    t0 := p.race.t
    script_frame(p, &input, .Good, false, "pause")
    script_frame(p, &input, .Good, false)
    for _ in 0 ..< 30 { script_frame(p, &input, .Good, false) }
    c.paused_ok = p.menu.open && ve.game_menu_page(&p.menu) == .Pause && p.race.t == t0
    script_frame(p, &input, .Good, false, "menu_confirm") // Resume
    script_frame(p, &input, .Good, false)
    if p.menu.open { return fail(&c, "Resume did not close the pause menu") }
    if !c.paused_ok { return fail(&c, "the race ran while paused") }
    if !script_race(p, &input, .Good) { return fail(&c, "the good pilot's race never ended") }
    if p.flow.outcome != .Win { c.win_pos = p.finish_pos; return fail(&c, fmt.tprintf("the good pilot did not win (position %d, dnf %v)", p.finish_pos, p.dnf)) }
    c.win_pos, c.win_time = p.finish_pos, p.race.cars[0].finished
    // result: Play again
    script_frame(p, &input, .Good, false)
    script_frame(p, &input, .Good, false, "menu_confirm")
    if p.choice != .Play_Again || p.flow.state != .Countdown || p.race.t != 0 { return fail(&c, "Play again did not start a new race") }
    script_frame(p, &input, .Good, false)
    // the second race: a crawl, must lose
    if !script_race(p, &input, .Crawl) { return fail(&c, "the crawling pilot's race never ended") }
    if p.flow.outcome != .Lose { return fail(&c, "the crawling pilot did not lose") }
    c.lose_pos = p.finish_pos
    c.hash = race_hash(&p.race)
    // result: down to Title
    script_frame(p, &input, .Good, false)
    script_frame(p, &input, .Good, false, "menu_down")
    script_frame(p, &input, .Good, false)
    script_frame(p, &input, .Good, false, "menu_confirm")
    if p.choice != .Title || p.flow.state != .Title || !p.menu.open || ve.game_menu_page(&p.menu) != .Title { return fail(&c, "Title on the result screen did not return to the title") }
    if p.flow.wins != 1 || p.flow.losses != 1 { return fail(&c, fmt.tprintf("flow counted %s", ve.game_flow_summary(&p.flow))) }
    c.restarts = p.restarts
    c.ok = c.restarts == 1
    if !c.ok { c.why = "no restart counted" }
    return
}

// The sim car: on the title the car action picks it, Play, and the good pilot
// (with the manual box: up near the redline, down when the revs fall) must
// win; the gearbox must have been used and the revs stay under the limiter.
Sim_Check :: struct {
    ok:       bool,
    why:      string,
    pos:      int,
    time:     f32,
    shifts:   int,
    top_gear: int,
    max_rpm:  f32,
    max_kmh:  f32,
    pitch:    [2]f32, // the engine sound's pitch range (it follows the revs: audio3d.odin engine_pitch)
    hash:     u64,
}

sim_check :: proc(seed: u64, laps: int) -> (c: Sim_Check) {
    p := new(Play)
    defer { play_destroy(p); free(p) }
    play_init(p, seed, laps, "")
    input: ve.InputState
    fail :: proc(c: ^Sim_Check, why: string) -> Sim_Check { c.ok, c.why = false, why; return c^ }
    script_frame(p, &input, .Good, false)
    script_frame(p, &input, .Good, false, "car")
    script_frame(p, &input, .Good, false)
    if !p.sim { return fail(&c, "the car action on the title did not pick the sim car") }
    script_frame(p, &input, .Good, false, "menu_confirm")
    script_frame(p, &input, .Good, false)
    me := &p.race.cars[0]
    if me.v.model != .Sim { return fail(&c, "the player's car is not the sim car") }
    c.pitch = {99, 0}
    for i := 0; !p.result.open && i < 60 * 400; i += 1 {
        script_frame(p, &input, .Good, true)
        c.top_gear = max(c.top_gear, me.v.sim.gear)
        c.max_rpm = max(c.max_rpm, me.v.sim.rpm)
        c.max_kmh = max(c.max_kmh, me.v.vx * 3.6)
        if p.flow.state == .Play { pitch := engine_pitch(me); c.pitch = {min(c.pitch[0], pitch), max(c.pitch[1], pitch)} }
    }
    if !p.result.open { return fail(&c, "the sim car's race never ended") }
    c.pos, c.time, c.shifts = p.finish_pos, me.finished, me.v.sim.shifts
    c.hash = race_hash(&p.race)
    switch {
    case p.flow.outcome != .Win: return fail(&c, fmt.tprintf("the sim car did not win (position %d)", p.finish_pos))
    case c.top_gear < 3: return fail(&c, "the sim car never got past 2nd")
    case c.max_rpm > me.v.sim.engine.limiter_rpm + 1: return fail(&c, "the revs passed the limiter")
    case c.pitch[1] - c.pitch[0] < 0.8: return fail(&c, "the engine pitch did not follow the revs")
    }
    c.ok = true
    return
}

Ai_Check :: struct {
    r:      ^Race,
    hashes: [2]u64,
    bad:    int,
    off, dnf: int,
    best:   f32,
    air:    f32,
}

ai_check :: proc(seed: u64, laps: int) -> (c: Ai_Check) {
    c.r = new(Race)
    r := c.r
    for pass in 0 ..< 2 {
        if pass == 1 { race_destroy(r) }
        race_make(r, seed, laps, -1)
        run(r)
        c.hashes[pass] = race_hash(r)
    }
    if c.hashes[0] != c.hashes[1] { c.bad += 1; fmt.eprintln("rerun differs") }
    for &car in r.cars {
        c.off += car.off_track
        if car.finished == 0 { c.dnf += 1 }
        if car.best_lap > 0 && (c.best == 0 || car.best_lap < c.best) { c.best = car.best_lap }
        c.air = max(c.air, car.max_air)
    }
    if c.dnf > 0 { c.bad += 1; fmt.eprintfln("%d cars did not finish", c.dnf) }
    if c.off > 0 { c.bad += 1; fmt.eprintfln("%d ticks off the track", c.off) }
    if c.bad > 0 { for &car, i in r.cars { fmt.eprintfln("  car #%d laps %d off %d seg %d skill %.2f speed %.1f", i + 1, car.laps, car.off_track, car.seg, car.skill, ve.r3d_vehicle_speed(&car.v)) } }
    return
}

// --seed N: the AI race invariants, then the scripted player (one lap per race).
headless_check :: proc(seed: u64, laps: int, map_path: string) -> bool {
    a := ai_check(seed, laps)
    defer { race_destroy(a.r); free(a.r) }
    r := a.r
    i1 := input_check(seed, 1)
    i2 := input_check(seed, 1)
    local_ok := local_check_line(seed) // split screen: two local players (split.odin)
    audio_ok := car_audio_check_line(seed) // 3D engines: doppler on passes (audio3d.odin)
    s1 := sim_check(seed, 1)
    s2 := sim_check(seed, 1)
    fmt.printfln("SIM seed=%d car=sim pos=%d time=%.2fs shifts=%d top_gear=%d max_rpm=%.0f max_kmh=%.0f engine_pitch=%.2f..%.2f hash=%x rerun_match=%v %s%s",
        seed, s1.pos, s1.time, s1.shifts, s1.top_gear, s1.max_rpm, s1.max_kmh, s1.pitch[0], s1.pitch[1], s1.hash, s1.hash == s2.hash, s1.ok && s1.hash == s2.hash ? "OK" : "FAIL ", s1.why)
    sim_ok := s1.ok && s2.ok && s1.hash == s2.hash
    ok := a.bad == 0 && i1.ok && i2.ok && i1.hash == i2.hash && local_ok && audio_ok && sim_ok
    why := ""
    switch {
    case !i1.ok: why = i1.why
    case !i2.ok: why = i2.why
    case i1.hash != i2.hash: why = "input check rerun differs"
    case a.bad > 0: why = "AI race invariant"
    case !local_ok: why = "local multiplayer check"
    case !audio_ok: why = "3D audio check"
    case !sim_ok: why = "sim car check"
    }
    saved := ""
    if len(map_path) > 0 { saved = fmt.tprintf(" map=%s%s", map_path, map_shot(r, a.hashes[0] == a.hashes[1], map_path) ? "" : " (not saved)") }
    w := &r.cars[r.order[0]]
    fmt.printfln("RACE seed=%d laps=%d track=%.0fm winner=#%d time=%.2fs best_lap=%.2fs avg_speed=%.1fm/s gap_last=%.2fs overtakes=%d bumps=%d off_track_ticks=%d dnf=%d max_air=%.2fm hash=%x rerun_match=%v input_check=win,lose win_pos=%d lose_pos=%s restarts=%d pause=%v input_hash=%x%s %s%s",
        seed, laps, r.track.length, r.order[0] + 1, w.finished, a.best, r.track.length * f32(laps) / max(w.finished, 1), r.cars[r.order[CARS - 1]].finished - w.finished,
        r.overtakes, r.bumps, a.off, a.dnf, a.air, a.hashes[0], a.hashes[0] == a.hashes[1], i1.win_pos, i1.lose_pos > 0 ? fmt.tprint(i1.lose_pos) : "dnf", i1.restarts, i1.paused_ok, i1.hash, saved,
        ok ? "OK" : "FAIL ", why)
    return ok
}

// --input-check: the scripted player alone.
input_check_only :: proc(seed: u64) -> bool {
    a := input_check(seed, 1)
    b := input_check(seed, 1)
    ok := a.ok && b.ok && a.hash == b.hash && local_check_line(seed)
    fmt.printfln("RACE seed=%d input_check=win,lose win_pos=%d win_time=%.2fs lose_pos=%s restarts=%d pause=%v hash=%x rerun_match=%v %s%s",
        seed, a.win_pos, a.win_time, a.lose_pos > 0 ? fmt.tprint(a.lose_pos) : "dnf", a.restarts, a.paused_ok, a.hash, a.hash == b.hash, ok ? "OK" : "FAIL ", a.why)
    return ok
}

// The finish from above (software renderer, no window), as the sample drew it.
map_shot :: proc(r: ^Race, rerun_ok: bool, path: string) -> bool {
    PANEL :: 300
    SW, SH :: 820 + PANEL, 560
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    SC :: f32(3.0)
    to_px :: proc(p: [2]f32) -> [2]f32 { return {410 + p.x * SC, 280 + p.y * SC} }
    for y: i32 = 0; y < SH; y += 4 {
        for x: i32 = 0; x < SW - PANEL; x += 4 {
            wx, wz := (f32(x) - 410) / SC, (f32(y) - 280) / SC
            h := hill_h(&r.track, wx, wz) / 3.5
            SDL.SetRenderDrawColor(ren, u8(40 + 40 * h), u8(78 + 50 * h), u8(40 + 20 * h), 255)
            rc := SDL.Rect{x, y, 4, 4}
            SDL.RenderFillRect(ren, &rc)
        }
    }
    SDL.SetRenderDrawColor(ren, 70, 70, 76, 255)
    rad := i32(math.round(HALF_W * SC))
    for p in r.track.pts {
        q := to_px(p)
        for dy := -rad; dy <= rad; dy += 1 {
            dx := i32(math.sqrt(f32(rad * rad - dy * dy)))
            SDL.RenderDrawLine(ren, i32(q.x) - dx, i32(q.y) + dy, i32(q.x) + dx, i32(q.y) + dy)
        }
    }
    t := &r.track
    fwd := linalg.normalize(t.pts[1] - t.pts[0])
    left := [2]f32{fwd.y, -fwd.x}
    a, b := to_px(t.pts[0] + left * HALF_W), to_px(t.pts[0] - left * HALF_W)
    SDL.SetRenderDrawColor(ren, 240, 240, 240, 255)
    SDL.RenderDrawLine(ren, i32(a.x), i32(a.y), i32(b.x), i32(b.y))
    for &c, i in r.cars {
        f := xz(ve.r3d_vehicle_forward(&c.v))
        l := [2]f32{f.y, -f.x}
        p := xz(c.v.pos)
        corners := [5][2]f32{p + f * 2.2 + l, p + f * 2.2 - l, p - f * 2.2 - l, p - f * 2.2 + l, p + f * 2.2 + l}
        pts: [5]SDL.Point
        for q, k in corners { s := to_px(q); pts[k] = {i32(s.x), i32(s.y)} }
        col := CAR_COLORS_U8[i]
        SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], 255)
        SDL.RenderDrawLines(ren, &pts[0], 5)
        n := to_px(p + f * 3.5); m := to_px(p)
        SDL.RenderDrawLine(ren, i32(m.x), i32(m.y), i32(n.x), i32(n.y))
    }
    ui: ve.Ui
    th := ve.UI_THEME_DEFAULT
    th.text_scale = 1.5
    ve.ui_init(&ui, th)
    defer ve.ui_destroy(&ui)
    ve.ui_begin(&ui, {}, f32(SW - PANEL + 8), 8, PANEL - 16)
    ve.ui_label(&ui, TITLE)
    ve.ui_label(&ui, fmt.tprintf("track %.0f m   race %.1f s", r.track.length, r.t))
    ve.ui_label(&ui, "pos car   finish   best lap")
    for ci, pos in r.order {
        c := &r.cars[ci]
        ve.ui_rect(&ui, {f32(SW - PANEL + 14), ui.cursor.y + 3, 10, 10}, {CAR_COLORS_U8[ci][0], CAR_COLORS_U8[ci][1], CAR_COLORS_U8[ci][2], 255})
        ui.cursor.x += 18
        ve.ui_label(&ui, fmt.tprintf("%d  #%d  %6.2f  %6.2f", pos + 1, ci + 1, c.finished, c.best_lap))
        ui.cursor.x -= 18
    }
    ve.ui_label(&ui, fmt.tprintf("bumps %d", r.bumps))
    ve.ui_label(&ui, fmt.tprintf("rerun identical: %v", rerun_ok))
    ve.ui_draw_sdl(ve.ui_end(&ui), ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

CAR_COLORS_U8 := [CARS][3]u8{{230, 60, 50}, {60, 130, 240}, {250, 210, 60}, {80, 200, 90}, {220, 120, 230}, {240, 240, 240}}
