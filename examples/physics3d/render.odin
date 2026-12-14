package physics3d

// Window, camera, drawing and HUD (gl3d: PBR, cascaded shadows, sky, grade).
// Reads the game (game.odin, menus.odin) and changes it only through
// play_frame with the frame's input.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

Mesh :: enum { Cube_Wood, Cube_Target, Cube_Stone, Cube_Metal, Log_Demo, Log_Game, Ball, Stone, Barrel, Dot }

Game :: struct {
    e:      ^ve.Engine,
    r:      ^ve.GL3D_Renderer,
    pbr:    ve.GL3D_Pbr,
    env:    ve.GL3D_Env,
    look:   ve.R3D_Look,
    ui:     ve.Ui,
    models: [Mesh]ve.R3D_Model,
    gls:    [Mesh]ve.GL3D_Model,
    floor:  ve.R3D_Model,
    floor_gl: ve.GL3D_Model,
    cam:    ve.R3D_Camera,
    play:   ^Play,
    demo:   Scene,     // --at: the rigid-body demo scene
    demo_on: bool,
    view_yaw: f32,     // Q / E orbit
    cam_t:  f32,       // 0 behind the launcher .. 1 beside the stand (while a shot lands)
    seed:   u64,
    shot:   string,
    at:     f32,
    shot_menu: int,
    shot_result: ve.Game_Outcome,
    frames: int,
}

run_window :: proc(width, height: i32, seed: u64, shot: string, at: f32, shot_menu: int, shot_result: ve.Game_Outcome) {
    g := new(Game)
    defer free(g)
    g.seed, g.shot, g.at, g.shot_menu, g.shot_result = seed, shot, at, shot_menu, shot_result
    e := ve.engine_init(ve.EngineConfig{
        title = TITLE, width = width, height = height,
        target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "physics3d",
    })
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

material :: proc(color: [3]f32, rough: f32, metal: f32 = 0, glow: [3]f32 = {}) -> ve.R3D_Material {
    m := ve.r3d_default_material()
    m.base_color = {color.r, color.g, color.b, 1}
    m.roughness = rough
    m.metallic = metal
    m.emissive = glow
    return m
}

mesh_model :: proc(m: ^ve.R3D_Model, mesh: ^ve.R3D_Mesh_Data, mat: ve.R3D_Material, scale: [3]f32 = {1, 1, 1}) {
    for &v in mesh.vertices { v.pos *= scale }
    append(&m.materials, mat)
    ve.r3d_model_add_mesh(m, "mesh", mesh, 0)
    ve.r3d_mesh_data_destroy(mesh)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("physics3d: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok || !ve.gl3d_env_init(&g.env, ve.r3d_quality_settings(.Medium).shadow_res) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.look, _ = ve.r3d_look_by_name("neutral_day")
    ve.gl3d_look_apply(g.r, &g.env, g.look, .Medium)
    ve.ui_init(&g.ui)
    // unit cubes (scaled per body / box): weathered pine, the targets' painted
    // orange, concrete for the stands, dark steel for the launcher
    cubes := [4]struct { mesh: Mesh, mat: ve.R3D_Material }{
        {.Cube_Wood, material({0.46, 0.33, 0.2}, 0.78)},
        {.Cube_Target, material({0.95, 0.32, 0.08}, 0.5, 0, {0.35, 0.08, 0.0})},
        {.Cube_Stone, material({0.52, 0.51, 0.48}, 0.9)},
        {.Cube_Metal, material({0.24, 0.23, 0.22}, 0.5, 0.6)},
    }
    for c in cubes { cube := ve.r3d_mesh_cube(); mesh_model(&g.models[c.mesh], &cube, c.mat) }
    bark := material({0.27, 0.19, 0.13}, 0.9)
    log_demo := ve.r3d_mesh_capsule(LOG_R, LOG_H, 20, 6)
    mesh_model(&g.models[.Log_Demo], &log_demo, bark)
    log_game := ve.r3d_mesh_capsule(0.2, 1.1, 20, 6)
    mesh_model(&g.models[.Log_Game], &log_game, bark)
    ball := ve.r3d_mesh_capsule(BALL_R, 0, 28, 10)
    mesh_model(&g.models[.Ball], &ball, material({0.18, 0.18, 0.19}, 0.4, 0.9))
    stone := ve.r3d_mesh_capsule(0.12, 0, 16, 6)
    mesh_model(&g.models[.Stone], &stone, material({0.42, 0.41, 0.39}, 0.85))
    barrel := ve.r3d_mesh_capsule(0.17, BARREL / 2, 20, 6)
    mesh_model(&g.models[.Barrel], &barrel, material({0.3, 0.29, 0.27}, 0.38, 0.7))
    dot := ve.r3d_mesh_capsule(0.08, 0, 10, 4)
    mesh_model(&g.models[.Dot], &dot, material({1, 0.9, 0.4}, 0.5, 0, {4, 3, 0.8}))
    for k in Mesh { g.gls[k] = ve.gl3d_model_upload(&g.models[k]) }
    ground := ve.r3d_mesh_cube()
    for &v in ground.vertices { v.pos = v.pos * [3]f32{80, 0.2, 80} - {0, 0.1, 0} }
    append(&g.floor.materials, material({0.34, 0.37, 0.3}, 0.95))
    ve.r3d_model_add_mesh(&g.floor, "floor", &ground, 0)
    ve.r3d_mesh_data_destroy(&ground)
    g.floor_gl = ve.gl3d_model_upload(&g.floor)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(50)), near_z = 0.1, far_z = 300}

    shooting := len(g.shot) > 0
    if shooting && g.at >= 0 { // the demo scene at a moment
        g.demo_on = true
        scene_init(&g.demo)
        for g.demo.time < g.at { scene_step(&g.demo) }
        return
    }
    g.play = new(Play)
    play_init(g.play, g.seed, shooting ? "" : ve.game_data_dir("voidengine", "physics3d")) // shots never create the player's folder
    if !shooting {
        ve.game_menu_load(&g.play.menu, &sfx.mixer, e.window)
        ve.game_menu_open(&g.play.menu, .Title)
        sound_init(e)
        return
    }
    shot_setup(g)
}

// A believable moment for a shot: a round in progress (the scripted player
// charging its first shot), or played to a real end for --result.
shot_setup :: proc(g: ^Game) {
    p := g.play
    if g.shot_menu == int(ve.Game_Menu_Page.Title) { // the title as the game opens on it: no round yet
        ve.game_menu_open(&p.menu, .Title)
        return
    }
    play_new_round(p)
    input: ve.InputState
    if g.shot_result == .Win || g.shot_result == .Lose {
        pl := Pilot{good = g.shot_result == .Win}
        for i := 0; i < 60 * 240 && !p.result.open; i += 1 { script_frame(p, &input, "", &pl) }
        g.cam_t = 1
    } else {
        pl := Pilot{good = true}
        for i := 0; i < 60 * 30; i += 1 {
            script_frame(p, &input, "", &pl)
            if p.sim.charging && pl.held >= pl.hold_n * 2 / 3 { break }
        }
        if g.shot_result == .Draw {
            ve.game_flow_finish(&p.flow, .Draw)
            ve.game_result_open(&p.result, .Draw, "Draw")
            ve.game_result_line(&p.result, "Levels cleared 1 / 3")
            ve.game_result_line(&p.result, "Shots fired 4")
        }
    }
    if g.shot_menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(g.shot_menu)) }
}

// Point the camera from `from` at `at` (yaw 0 looks down -z, + toward +x).
look_at :: proc(cam: ^ve.R3D_Camera, from, at: [3]f32) {
    d := linalg.normalize(at - from)
    cam.position = from
    cam.yaw = math.atan2(d.x, -d.z)
    cam.pitch = math.asin(clamp(d.y, -1, 1))
}

rot_y :: proc(v: [3]f32, a: f32) -> [3]f32 {
    c, s := math.cos(a), math.sin(a)
    return {v.x * c - v.z * s, v.y, v.x * s + v.z * c}
}

place_camera :: proc(g: ^Game, dt: f32) {
    if g.demo_on { // orbit around the demo scene, as the rigid-body sample showed it
        yaw := math.to_radians(f32(-28))
        pitch := math.to_radians(f32(16))
        target := [3]f32{0, 0.9, 0}
        look_at(&g.cam, target + [3]f32{math.sin(yaw) * math.cos(pitch), math.sin(pitch), math.cos(yaw) * math.cos(pitch)} * 9, target)
        return
    }
    s := &g.play.sim
    want := f32(s.phase == .Aim ? 0 : 1)
    if len(g.shot) == 0 { g.cam_t += clamp(want - g.cam_t, -dt * 1.6, dt * 1.6) }
    t := g.cam_t * g.cam_t * (3 - 2 * g.cam_t)
    fwd := [3]f32{math.cos(s.yaw), 0, math.sin(s.yaw)}
    right := [3]f32{-fwd.z, 0, fwd.x}
    aim_from := LAUNCHER + rot_y(-fwd * 4.2 + right * 1.5, g.view_yaw) + {0, 2.3, 0} // over the launcher's shoulder
    aim_at := LAUNCHER + fwd * 13 + {0, 0.9, 0}
    stand := [3]f32{8.4, 2.0, 0}
    side_from := stand + rot_y({-6.5, 2.8, 6.5}, g.view_yaw)
    look_at(&g.cam, linalg.lerp(aim_from, side_from, t), linalg.lerp(aim_at, stand, t))
}

draw_body :: proc(g: ^Game, kind: Kind, b: ^ve.R3D_Body, shadow: bool) {
    m := ve.r3d_body_matrix(b)
    mesh: Mesh
    switch kind {
    case .Crate: mesh = .Cube_Wood
    case .Target: mesh = .Cube_Target
    case .Log: mesh = b.radius > 0.17 ? .Log_Game : .Log_Demo
    case .Ball: mesh = .Ball
    case .Stone: mesh = .Stone
    }
    if b.shape == .Box { m = m * linalg.matrix4_scale_f32(b.half * 2) }
    draw(g, mesh, m, shadow)
}

draw :: proc(g: ^Game, mesh: Mesh, m: linalg.Matrix4f32, shadow: bool) {
    if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.gls[mesh], nil, m) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.gls[mesh], nil, m) }
}

box_matrix :: proc(b: Box) -> linalg.Matrix4f32 {
    return linalg.matrix4_translate_f32((b.lo + b.hi) / 2) * linalg.matrix4_scale_f32(b.hi - b.lo)
}

draw_scene :: proc(g: ^Game, shadow: bool) {
    sc := g.demo_on ? &g.demo : &g.play.sim.scene
    for &b, i in sc.bodies.bodies { draw_body(g, sc.kinds[i], &b, shadow) }
    if g.demo_on { return }
    s := &g.play.sim
    for b, i in sc.boxes { draw(g, i == 1 ? .Cube_Metal : .Cube_Stone, box_matrix(b), shadow) }
    // the barrel, along the aim
    d := aim_dir(s.yaw, s.pitch)
    axis := linalg.cross([3]f32{0, 1, 0}, d)
    q := ve.r3d_quat_axis_angle(linalg.normalize(axis), math.acos(clamp(d.y, -1, 1)))
    draw(g, .Barrel, ve.r3d_trs_matrix({t = LAUNCHER + d * (BARREL / 2), r = q, s = {1, 1, 1}}), shadow)
    draw(g, .Cube_Metal, linalg.matrix4_translate_f32(LAUNCHER) * linalg.matrix4_scale_f32({0.55, 0.4, 0.55}), shadow)
    // the aim arc for the current power, while aiming
    if !shadow && s.phase == .Aim && g.play.flow.state == .Play {
        m := muzzle(s.yaw, s.pitch)
        v := d * launch_speed(s.power)
        for i in 1 ..= 16 {
            tt := f32(i) * 0.09
            p := m + v * tt + {0, -0.5 * GRAVITY * tt * tt, 0}
            if p.y < 0 { break }
            draw(g, .Dot, linalg.matrix4_translate_f32(p), false)
        }
    }
}

INK :: ve.UI_HUD_INK
SHADE :: ve.UI_HUD_SHADOW

draw_hud :: proc(g: ^Game) {
    ui := &g.ui
    sw, sh := f32(g.r.width), f32(g.r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    defer g.r.ui_cmds = ve.ui_end(ui)
    if g.demo_on {
        ve.ui_text_scaled(ui, 24 * k, 18 * k, "Rigid bodies: the demo scene", INK, 1.8 * k, SHADE)
        return
    }
    p := g.play
    s := &p.sim
    if p.flow.state != .Title {
        ve.ui_text_scaled(ui, 24 * k, 18 * k, TITLE, INK, 2.6 * k, SHADE)
        ve.ui_text_scaled(ui, 24 * k, 58 * k, fmt.tprintf("Level %d / %d  ·  %s", s.level + 1, len(LEVELS), LEVELS[s.level].name), INK, 1.6 * k, SHADE)
        // shots as pips, then the target count
        right := sw - 24 * k
        st := fmt.tprintf("Shots %d / %d", s.shots_left, SHOTS)
        ts := ve.ui_text_size(ui, st, 1.6 * k)
        ve.ui_text_scaled(ui, right - ts.x, 18 * k, st, INK, 1.6 * k, SHADE)
        for i in 0 ..< SHOTS {
            c := i < s.shots_left ? ve.Ui_Color{240, 200, 90, 255} : ve.Ui_Color{80, 80, 86, 200}
            ve.ui_rect(ui, {right - f32(SHOTS - i) * 22 * k, 46 * k, 16 * k, 16 * k}, c)
        }
        tl := fmt.tprintf("Targets standing %d / %d", targets_left(s), len(s.targets))
        tls := ve.ui_text_size(ui, tl, 1.6 * k)
        ve.ui_text_scaled(ui, right - tls.x, 72 * k, tl, ve.Ui_Color{255, 150, 90, 255}, 1.6 * k, SHADE)
        // the power meter
        if s.phase == .Aim {
            bw := 420 * k
            x, y := (sw - bw) / 2, sh - 96 * k
            label := s.charging ? fmt.tprintf("Power %d%%", int(s.power * 100 + 0.5)) : "Hold fire to charge, let go to launch"
            ls := ve.ui_text_size(ui, label, 1.3 * k)
            ve.ui_text_scaled(ui, (sw - ls.x) / 2, y - 26 * k, label, INK, 1.3 * k, SHADE)
            ve.ui_bar(ui, {x, y, bw, 18 * k}, s.power, 0, ve.UI_BAR_STAMINA)
        }
        if s.phase == .Clear {
            msg := "Level clear"
            ms := ve.ui_text_size(ui, msg, 3.2 * k)
            ve.ui_text_scaled(ui, (sw - ms.x) / 2, sh * 0.3, msg, ve.Ui_Color{150, 240, 160, 255}, 3.2 * k, SHADE)
        }
        key :: proc(p: ^Play, a: string) -> string { return ve.input_action_key_text(&p.controls, a) } // follows rebinding
        hint := fmt.tprintf("%s%s%s%s aim (or hold %s + mouse)  ·  %s charge / launch  ·  %s restart level  ·  %s / %s orbit  ·  %s pause",
            key(p, "aim_up"), key(p, "aim_left"), key(p, "aim_down"), key(p, "aim_right"), key(p, "mouse_aim"), key(p, "fire"),
            key(p, "restart"), key(p, "orbit_left"), key(p, "orbit_right"), key(p, "pause"))
        hs := ve.ui_text_size(ui, hint, 1.15 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 14 * k, hint, {205, 208, 215, 225}, 1.15 * k, SHADE)
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    dt := f32(e.delta_time)
    if len(g.shot) == 0 && g.play != nil {
        p := g.play
        play_frame(p, &e.input, dt, &sfx.mixer, e.window)
        if !p.menu.open && !p.result.open { g.view_yaw = clamp(g.view_yaw + ve.input_axis_value(&p.controls, &e.input, "orbit") * dt * 1.2, -1.3, 1.3) }
        if p.quit { e.running = false }
        sound_step(p, dt)
    }
    place_camera(g, dt)
    r := g.r
    ve.gl3d_env_lights_clear(&g.env)
    ve.gl3d_env_update(r, &g.env, &g.cam)
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        draw_scene(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.floor_gl, nil, linalg.MATRIX4F32_IDENTITY)
    draw_scene(g, false)
    draw_hud(g)
    ve.gl3d_end_frame(r)
    g.frames += 1
    if len(g.shot) > 0 && g.frames >= 60 { // let auto exposure settle
        save_ppm(r, g.shot)
        e.running = false
    }
}

save_ppm :: proc(r: ^ve.GL3D_Renderer, path: string) {
    w, h := int(r.width), int(r.height)
    pixels := make([]u8, w * h * 4, context.temp_allocator)
    ve.gl3d_read_screen(r, pixels)
    sb := strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&sb, "P6\n%d %d\n255\n", w, h)
    for y in 0 ..< h {
        row := (h - 1 - y) * w
        for x in 0 ..< w {
            i := (row + x) * 4
            strings.write_byte(&sb, pixels[i]); strings.write_byte(&sb, pixels[i + 1]); strings.write_byte(&sb, pixels[i + 2])
        }
    }
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("physics3d: cannot write", path) }
    fmt.printfln("PHYSICS3D shot=%s", path)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    if g.play != nil { play_destroy(g.play); free(g.play) }
    if g.demo_on { scene_destroy(&g.demo) }
    for k in Mesh { ve.gl3d_model_destroy(&g.gls[k]); ve.r3d_model_destroy(&g.models[k]) }
    ve.gl3d_model_destroy(&g.floor_gl)
    ve.r3d_model_destroy(&g.floor)
    ve.ui_destroy(&g.ui)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}
