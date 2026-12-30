package kart_racer

// Split-screen drawing (engine gl3d_split.odin) and the scripted local
// multiplayer check. Each local player's view gets its own chase camera,
// its own shadow cascades (fitted to that camera) and its own HUD; the post
// pass, the menus and the result screen are shared over the whole frame.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import SDL "vendor:sdl2"
import ve "voidengine:core"

// The chase / bumper camera on a car (the same rule as the one-player camera).
follow_cam :: proc(t: ^Track, c: ^Car, mode: int, dt: f32, cam: ^ve.R3D_Camera, pos, look: ^[3]f32, set: ^bool) {
    fwd := ve.r3d_vehicle_forward(&c.v)
    want_pos, want_look: [3]f32
    if mode == 1 {
        want_pos = c.v.pos + fwd * 0.4 + {0, 0.75, 0}
        want_look = c.v.pos + fwd * 20 + {0, 0.4, 0}
    } else {
        want_pos = c.v.pos - fwd * 8 + {0, 3.2, 0}
        want_look = c.v.pos + fwd * 4 + {0, 0.8, 0}
    }
    k := 1 - math.exp(-dt * (mode == 1 ? 30 : 6))
    if !set^ || dt >= 1 { k = 1; set^ = true }
    pos^ += (want_pos - pos^) * k
    look^ += (want_look - look^) * min(k * 1.6, 1)
    pos.y = max(pos.y, hill_h(t, pos.x, pos.z) + 0.5)
    d := look^ - pos^
    cam.position = pos^
    cam.yaw = math.atan2(d.x, -d.z)
    cam.pitch = math.atan2(d.y, linalg.length(d.xz))
}

SPLIT_GAP :: 4

split_rects :: proc(g: ^Game) -> ([4]ve.Ui_Rect, int) {
    return ve.split_view_rects(g.p.race.humans, g.p.menu.settings.split, {f32(g.r.width), f32(g.r.height)}, SPLIT_GAP)
}

draw_split :: proc(g: ^Game) {
    r := g.r
    race := &g.p.race
    screen := [2]f32{f32(r.width), f32(r.height)}
    rects, n := split_rects(g)
    ve.gl3d_env_lights_clear(&g.env)
    gfx_frame(g, g.views[0].cam.position) // once a frame, not per view
    ve.scene_gfx_capture(&g.gfx, r, &g.env, g.views[0].cam.position, draw_probe, g)
    ve.gl3d_set_camera(r, &g.views[0].cam)
    ve.gl3d_begin_frame(r)
    for i in 0 ..< n {
        cam := &g.views[i].cam
        // this player's shadows: cascades fitted to their camera and view shape
        ve.gl3d_env_update_view(r, &g.env, cam, rects[i], screen)
        for c in 0 ..< ve.R3D_CSM_CASCADES {
            ve.gl3d_env_shadow_begin(&g.env, c)
            ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
            ve.scene_level_draw(&studio_level, g.r, &g.pbr, shadow = true)
            ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.scenery_gl, nil, linalg.MATRIX4F32_IDENTITY)
            for &car, k in race.cars { ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.cars_gl[k], nil, car_matrix(&car)) }
        }
        ve.gl3d_env_shadow_end(r)
        ve.gl3d_view_begin(r, rects[i], screen, cam)
        ve.gl3d_env_draw_sky(r, &g.env)
        ve.scene_level_draw(&studio_level, g.r, &g.pbr)
        ve.gl3d_pbr_draw_model(r, &g.pbr, &g.ground_gl, nil, linalg.MATRIX4F32_IDENTITY)
        ve.gl3d_pbr_draw_model(r, &g.pbr, &g.track_gl, nil, linalg.MATRIX4F32_IDENTITY)
        ve.gl3d_pbr_draw_model(r, &g.pbr, &g.scenery_gl, nil, linalg.MATRIX4F32_IDENTITY)
        for &car, k in race.cars { ve.gl3d_pbr_draw_model(r, &g.pbr, &g.cars_gl[k], nil, car_matrix(&car)) }
        ve.gl3d_view_end(r)
    }
    draw_hud(g)
    ve.gl3d_end_frame(r)
}

// Every player's HUD in their own view, the gaps drawn as bars, and with
// three players the track map in the free quarter.
draw_split_hud :: proc(g: ^Game, ui: ^ve.Ui, screen: [2]f32) {
    p := &g.p
    r := &p.race
    rects, n := split_rects(g)
    ve.ui_rect(ui, {0, 0, screen.x, screen.y}, {0, 0, 0, 0})
    for i in 0 ..< n {
        rc := rects[i]
        k := max(min(rc.h / 720, rc.w / 1280) * 1.6, 0.5)
        me := &r.cars[i]
        col := PLAYER_COLORS[i]
        x, y, w, h := rc.x, rc.y, rc.w, rc.h
        ve.ui_rect(ui, {x, y, w, 4}, col) // the player's colour along the top
        ve.ui_rect(ui, {x + 12 * k, y + 14 * k, 230 * k, 70 * k}, PANEL)
        ve.ui_text_scaled(ui, x + 22 * k, y + 22 * k, fmt.tprintf("P%d", i + 1), col, 2.4 * k, SHADOW)
        lap := clamp(me.laps + 1, 1, r.laps)
        pos := p.local_pos[i] > 0 ? p.local_pos[i] : position_of(r, i)
        ve.ui_text_scaled(ui, x + 80 * k, y + 22 * k, fmt.tprintf("LAP %d/%d", lap, r.laps), INK, 1.5 * k, SHADOW)
        ve.ui_text_scaled(ui, x + 80 * k, y + 50 * k, fmt.tprintf("POS %d/%d", pos, CARS), pos <= PODIUM ? AMBER : INK, 1.5 * k, SHADOW)
        kmh := ve.r3d_vehicle_speed(&me.v) * 3.6
        text_right(ui, x + w - 20 * k, y + h - 76 * k, fmt.tprintf("%3.0f", kmh), INK, 3 * k)
        text_right(ui, x + w - 20 * k, y + h - 34 * k, "km/h", INK, 1.1 * k)
        cur := me.finished == 0 ? r.t - me.lap_start : me.finished
        text_right(ui, x + w - 20 * k, y + 20 * k, lap_text(cur), INK, 1.5 * k)
        cx := x + w / 2
        if p.flow.state == .Countdown {
            text_centre(ui, cx, y + h * 0.28, fmt.tprint(ve.game_flow_countdown_number(&p.flow)), AMBER, 6 * k)
        } else if g.go_flash > 0 {
            text_centre(ui, cx, y + h * 0.28, "GO!", {130, 235, 150, 255}, 6 * k)
        }
        if me.finished > 0 { text_centre(ui, cx, y + h * 0.3, fmt.tprintf("FINISHED %s", ordinal(p.local_pos[i])), AMBER, 2.4 * k) }
        if r.wrong[i] { text_centre(ui, cx, y + h * 0.2, "WRONG WAY", RED, 2 * k) }
        if p.players.players[i].lost { text_centre(ui, cx, y + h * 0.45, "Pad unplugged: plug one in", RED, 1.6 * k) }
    }
    // the seams
    if n >= 2 {
        for i in 0 ..< n {
            rc := rects[i]
            ve.ui_rect(ui, {rc.x, rc.y + rc.h, rc.w, SPLIT_GAP}, {8, 8, 10, 255})
            ve.ui_rect(ui, {rc.x + rc.w, rc.y, SPLIT_GAP, rc.h}, {8, 8, 10, 255})
        }
    }
    if spare, ok := ve.split_view_spare(n, screen, SPLIT_GAP); ok {
        ve.ui_rect(ui, spare, {14, 16, 20, 255})
        draw_minimap(g, ui, spare.x + 20, spare.y + 20, spare.w - 40, spare.h - 40)
    }
}

// ---- the scripted local check ----

// Keyboard players steer with keys: a sigma-delta turns the pilot's analog
// steering into key presses whose average is the same steering.
Sigma_Delta :: struct {
    steer: [MAX_HUMANS]f32,
    accel: [MAX_HUMANS]f32,
}

local_pilot :: proc(p: ^Play, input: ^ve.InputState, i: int, sd: ^Sigma_Delta) {
    r := &p.race
    me := &r.cars[i]
    if me.finished > 0 { return }
    tmp := me^
    tmp.skill = 1
    drive(r, &tmp)
    me.lane = tmp.lane
    speed := ve.r3d_vehicle_speed(&me.v)
    steer := clamp(-tmp.v.steer / steer_scale(speed), -1, 1)
    ps := &p.players
    if ps.players[i].device.kind == .Pad {
        ve.input_script_player_axis(ps, input, i, "steer", steer)
        ve.input_script_player_axis(ps, input, i, "accel", tmp.v.throttle)
        if tmp.v.brake > 0.06 { ve.input_script_player_axis(ps, input, i, "decel", tmp.v.brake) }
        return
    }
    sd.steer[i] += steer
    if sd.steer[i] >= 0.5 { ve.input_script_player_hold(ps, input, i, "steer_right"); sd.steer[i] -= 1 }
    if sd.steer[i] <= -0.5 { ve.input_script_player_hold(ps, input, i, "steer_left"); sd.steer[i] += 1 }
    sd.accel[i] += max(tmp.v.throttle, 0)
    if sd.accel[i] >= 0.5 { ve.input_script_player_hold(ps, input, i, "throttle"); sd.accel[i] -= 1 }
    if tmp.v.brake > 0.3 { ve.input_script_player_hold(ps, input, i, "brake") }
}

local_script_frame :: proc(p: ^Play, input: ^ve.InputState, sd: ^Sigma_Delta, actions: ..string) {
    ve.input_script_frame(input)
    for a in actions { ve.input_script_hold(&p.controls, input, a) }
    if p.flow.state == .Play && !p.menu.open && !p.result.open {
        for i in 0 ..< p.race.humans { local_pilot(p, input, i, sd) }
    }
    play_frame(p, input, FRAME)
    free_all(context.temp_allocator)
}

Local_Check :: struct {
    ok:       bool,
    why:      string,
    players:  int,
    pos:      [MAX_HUMANS]int,
    rumbles:  int,
    pause_ok: bool,
    plug_ok:  bool,
    hash:     u64,
}

// Title -> Local multiplayer -> P1 joins on the keyboard (Enter), P2 on pad 1
// (A), P2 starts (A again) -> the countdown -> both drive (keys and stick)
// -> P2's Start pauses, Resume -> P2's pad is pulled (pause) and another
// plugged in (control back) -> both finish -> the result has both places.
local_check :: proc(seed: u64, laps: int) -> (c: Local_Check) {
    p := new(Play)
    defer { play_destroy(p); free(p) }
    play_init(p, seed, laps, "")
    input := new(ve.InputState)
    defer free(input)
    sd: Sigma_Delta
    fail :: proc(c: ^Local_Check, why: string) -> Local_Check { c.ok, c.why = false, why; return c^ }
    ve.input_pad_attach_virtual(input, 1)
    local_script_frame(p, input, &sd)
    local_script_frame(p, input, &sd, "menu_down")
    local_script_frame(p, input, &sd)
    local_script_frame(p, input, &sd, "menu_confirm") // Local multiplayer
    local_script_frame(p, input, &sd)
    if !p.join_open { return fail(&c, "Local multiplayer did not open the join screen") }
    local_script_frame(p, input, &sd, "menu_confirm") // Enter: P1 on the arrow keys
    local_script_frame(p, input, &sd)
    ve.input_script_frame(input)
    ve.input_script_pad_button(input, 1, .A)
    play_frame(p, input, FRAME) // pad 1 A: P2
    local_script_frame(p, input, &sd)
    if ve.input_players_count(&p.players) != 2 { return fail(&c, fmt.tprintf("%d players joined, want 2", ve.input_players_count(&p.players))) }
    ve.input_script_frame(input)
    ve.input_script_pad_button(input, 1, .A)
    play_frame(p, input, FRAME) // A again: start
    if !p.local || p.flow.state != .Countdown || p.race.humans != 2 { return fail(&c, "the second press did not start a two-player race") }
    c.players = p.race.humans
    for i := 0; p.flow.state != .Play && i < 600; i += 1 { local_script_frame(p, input, &sd) }
    for _ in 0 ..< 60 * 8 { local_script_frame(p, input, &sd) }
    // P2 pauses with their pad's Start
    t0 := p.race.t
    ve.input_script_frame(input)
    ve.input_script_pad_button(input, 1, .START)
    play_frame(p, input, FRAME)
    for _ in 0 ..< 20 { local_script_frame(p, input, &sd) }
    c.pause_ok = p.menu.open && ve.game_menu_page(&p.menu) == .Pause && p.race.t == t0
    local_script_frame(p, input, &sd, "menu_confirm") // Resume
    local_script_frame(p, input, &sd)
    if !c.pause_ok || p.menu.open { return fail(&c, "P2's Start did not pause, or Resume did not close the menu") }
    for _ in 0 ..< 60 * 4 { local_script_frame(p, input, &sd) }
    // P2's pad is pulled: pause; a pad plugged in (another slot): P2 again
    ve.input_pad_detach(input, 1)
    local_script_frame(p, input, &sd)
    lost_paused := p.menu.open && p.players.players[1].lost
    ve.input_pad_attach_virtual(input, 2)
    local_script_frame(p, input, &sd)
    local_script_frame(p, input, &sd, "menu_confirm") // Resume
    local_script_frame(p, input, &sd)
    // the next hotplug pass (in play) gives P2 the new pad
    for _ in 0 ..< 2 { local_script_frame(p, input, &sd) }
    c.plug_ok = lost_paused && !p.players.players[1].lost && p.players.players[1].device.pad == 2
    if !c.plug_ok { return fail(&c, "unplugging P2's pad did not pause, or the new pad did not give control back") }
    for i := 0; !p.result.open && i < 60 * 400; i += 1 { local_script_frame(p, input, &sd) }
    if !p.result.open { return fail(&c, "the local race never ended") }
    for i in 0 ..< 2 {
        c.pos[i] = p.local_pos[i]
        if c.pos[i] == 0 { return fail(&c, fmt.tprintf("P%d did not finish", i + 1)) }
    }
    if p.result.nlines < 2 { return fail(&c, "the result does not list both players") }
    c.rumbles = p.haptics.count
    if c.rumbles == 0 { return fail(&c, "no rumble was asked for (bumps, resets)") }
    c.hash = race_hash(&p.race)
    // result -> Title
    local_script_frame(p, input, &sd)
    local_script_frame(p, input, &sd, "menu_down")
    local_script_frame(p, input, &sd)
    local_script_frame(p, input, &sd, "menu_confirm")
    if p.flow.state != .Title || p.local { return fail(&c, "Title on the result did not end the local round") }
    c.ok = true
    return
}

local_check_line :: proc(seed: u64) -> bool {
    a := local_check(seed, 1)
    b := local_check(seed, 1)
    ok := a.ok && b.ok && a.hash == b.hash
    why := a.why
    if a.ok && !b.ok { why = b.why } else if a.ok && b.ok && a.hash != b.hash { why = "local rerun differs" }
    fmt.printfln("LOCAL seed=%d players=%d p1=%s p2=%s pause=%v hotplug=%v rumbles=%d hash=%x rerun_match=%v %s%s",
        seed, a.players, ordinal(max(a.pos[0], 0)), ordinal(max(a.pos[1], 0)), a.pause_ok, a.plug_ok, a.rumbles, a.hash, a.hash == b.hash, ok ? "OK" : "FAIL ", why)
    return ok
}

_ :: SDL
