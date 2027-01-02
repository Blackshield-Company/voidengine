package futsal

// Window, broadcast camera, drawing and HUD (gl3d: PBR, cascaded shadows,
// sky, grade). Reads the match (game.odin) through the Session (menus.odin);
// input reaches the game only through Session frames.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

LOOK :: "neutral_day"

Model_Kind :: enum u8 { Arena, Red, Red_Keeper, Gold, Gold_Keeper, Ball, Ring, Arrow }

Game :: struct {
    e:      ^ve.Engine,
    r:      ^ve.GL3D_Renderer,
    pbr:    ve.GL3D_Pbr,
    env:    ve.GL3D_Env,
    look:   ve.R3D_Look,
    ui:     ve.Ui,
    s:      Session,
    models: [Model_Kind]ve.R3D_Model,
    gls:    [Model_Kind]ve.GL3D_Model,
    cam:    ve.R3D_Camera,
    cam_x:  f32,
    seed:   u64,
    shot:   string,
    shot_menu: int,
    shot_result: ve.Game_Outcome,
    frames: int,
    time:   f32,
    rs:     ve.Render_Settings, // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
    gfx:    ve.Scene_Gfx,       // probe GI over the court, the live reflection probe, auto quality
    look_tier: ve.R3D_Quality_Tier, // the tier the look was last applied at
}

run_window :: proc(width, height: i32, seed: u64, shot: string, shot_menu: int, shot_result: ve.Game_Outcome) -> bool {
    g := new(Game)
    defer free(g)
    g.seed, g.shot, g.shot_menu, g.shot_result = seed, shot, shot_menu, shot_result
    g.rs = ve.render_settings_load_args(os.args)
    e := ve.engine_init(ve.EngineConfig{title = TITLE, width = width, height = height, target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "futsal"})
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, update = game_update, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
    return true
}

// ---- models -------------------------------------------------------------

new_mat :: proc(m: ^ve.R3D_Model, color: [3]f32, rough: f32, metal: f32 = 0, glow: [3]f32 = {}) -> int {
    mat := ve.r3d_default_material()
    mat.base_color = {color.r, color.g, color.b, 1}
    mat.roughness = rough
    mat.metallic = metal
    mat.emissive = glow
    append(&m.materials, mat)
    return len(m.materials) - 1
}

add_box :: proc(m: ^ve.R3D_Model, lo, hi: [3]f32, mat: int) {
    mesh := ve.r3d_box_world_uv((lo + hi) / 2, (hi - lo) / 2, 0, 0.5)
    ve.r3d_model_add_mesh(m, "box", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

add_capsule :: proc(m: ^ve.R3D_Model, centre: [3]f32, radius, half_h: f32, mat: int) {
    mesh := ve.r3d_mesh_capsule(radius, half_h, 18, 6)
    for &v in mesh.vertices { v.pos += centre }
    ve.r3d_model_add_mesh(m, "capsule", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

// A line on the court: a thin white strip from a to b (ground plane).
add_line :: proc(m: ^ve.R3D_Model, a, b: [2]f32, mat: int, w: f32 = 0.08) {
    lo := [3]f32{min(a.x, b.x) - w / 2, 0.0, min(a.y, b.y) - w / 2}
    hi := [3]f32{max(a.x, b.x) + w / 2, 0.012, max(a.y, b.y) + w / 2}
    add_box(m, lo, hi, mat)
}

add_arc :: proc(m: ^ve.R3D_Model, c: [2]f32, r: f32, a0, a1: f32, mat: int) {
    N :: 32
    for i in 0 ..< N {
        t0 := a0 + (a1 - a0) * f32(i) / N
        t1 := a0 + (a1 - a0) * f32(i + 1) / N
        p := c + [2]f32{math.cos(t0), math.sin(t0)} * r
        q := c + [2]f32{math.cos(t1), math.sin(t1)} * r
        mid := (p + q) / 2
        d := q - p
        // a strip along the chord, rotated to it (local x maps to (cos yaw, -sin yaw))
        mesh := ve.r3d_box_world_uv({mid.x, 0.006, mid.y}, {linalg.length(d) / 2 + 0.03, 0.006, 0.04}, math.atan2(-d.y, d.x), 0.5)
        ve.r3d_model_add_mesh(m, "arc", &mesh, mat)
        ve.r3d_mesh_data_destroy(&mesh)
    }
}

build_arena :: proc(m: ^ve.R3D_Model) {
    hall := new_mat(m, {0.16, 0.17, 0.19}, 0.85)
    court := new_mat(m, {0.13, 0.33, 0.58}, 0.55)
    apron := new_mat(m, {0.55, 0.22, 0.16}, 0.6)
    line := new_mat(m, {0.92, 0.93, 0.95}, 0.5)
    board := new_mat(m, {0.88, 0.89, 0.9}, 0.4)
    board_top := new_mat(m, {0.1, 0.11, 0.13}, 0.5)
    post := new_mat(m, {0.96, 0.96, 0.96}, 0.3, 0.1)
    net := new_mat(m, {0.75, 0.76, 0.8}, 0.9)
    stand := new_mat(m, {0.22, 0.24, 0.3}, 0.8)
    add_box(m, {-14, -0.2, -14}, {L + 14, -0.02, Wd + 30}, hall)
    add_box(m, {-2.5, -0.02, -1.5}, {L + 2.5, -0.005, Wd + 1.5}, apron)
    add_box(m, {0, -0.02, 0}, {L, 0, Wd}, court)
    // markings
    add_line(m, {0, 0}, {L, 0}, line); add_line(m, {0, Wd}, {L, Wd}, line)
    add_line(m, {0, 0}, {0, Wd}, line); add_line(m, {L, 0}, {L, Wd}, line)
    add_line(m, {L / 2, 0}, {L / 2, Wd}, line)
    add_arc(m, {L / 2, Wd / 2}, 3, 0, 2 * math.PI, line)
    for side in 0 ..< 2 {
        x := side == 0 ? f32(0) : L
        d := side == 0 ? f32(1) : -1
        // the penalty area: quarter circles from each post joined by a line
        r := f32(6)
        g0, g1 := Wd / 2 - GOAL_W / 2, Wd / 2 + GOAL_W / 2
        if side == 0 {
            add_arc(m, {x, g0}, r, -math.PI / 2, 0, line)
            add_arc(m, {x, g1}, r, 0, math.PI / 2, line)
        } else {
            add_arc(m, {x, g0}, r, math.PI, 3 * math.PI / 2, line)
            add_arc(m, {x, g1}, r, math.PI / 2, math.PI, line)
        }
        add_line(m, {x + d * r, g0}, {x + d * r, g1}, line)
        add_box(m, {x + d * 6 - 0.1, 0, Wd / 2 - 0.1}, {x + d * 6 + 0.1, 0.013, Wd / 2 + 0.1}, line) // penalty spot
    }
    // boards (as the collision world: 1 m high, open at the goal mouths)
    T :: f32(0.5)
    add_box(m, {-T, 0, -T}, {L + T, 0.95, 0}, board); add_box(m, {-T, 0.95, -T}, {L + T, 1, 0}, board_top)
    add_box(m, {-T, 0, Wd}, {L + T, 0.95, Wd + T}, board); add_box(m, {-T, 0.95, Wd}, {L + T, 1, Wd + T}, board_top)
    g0, g1 := Wd / 2 - GOAL_W / 2, Wd / 2 + GOAL_W / 2
    for x in ([2]f32{-T, L}) {
        add_box(m, {x, 0, 0}, {x + T, 0.95, g0}, board); add_box(m, {x, 0.95, 0}, {x + T, 1, g0}, board_top)
        add_box(m, {x, 0, g1}, {x + T, 0.95, Wd}, board); add_box(m, {x, 0.95, g1}, {x + T, 1, Wd}, board_top)
    }
    // goals: posts and bar on the line, a net of thin cords behind
    P :: f32(0.06)
    for side in 0 ..< 2 {
        x := side == 0 ? f32(0) : L
        back := side == 0 ? -GOAL_D : L + GOAL_D
        add_box(m, {x - P, 0, g0 - P}, {x + P, 2, g0 + P}, post)
        add_box(m, {x - P, 0, g1 - P}, {x + P, 2, g1 + P}, post)
        add_box(m, {x - P, 2 - P, g0 - P}, {x + P, 2 + P, g1 + P}, post)
        C :: f32(0.012)
        for k in 0 ..= 10 { // back net: uprights and rows
            z := g0 + GOAL_W * f32(k) / 10
            add_box(m, {back - C, 0, z - C}, {back + C, 2, z + C}, net)
        }
        for k in 0 ..= 6 {
            y := 2 * f32(k) / 6
            add_box(m, {back - C, y - C, g0}, {back + C, y + C, g1}, net)
            xa, xb := min(x, back), max(x, back)
            add_box(m, {xa, y - C, g0 - C}, {xb, y + C, g0 + C}, net) // side nets
            add_box(m, {xa, y - C, g1 - C}, {xb, y + C, g1 + C}, net)
        }
        for k in 0 ..= 4 { // roof
            xx := x + (back - x) * f32(k) / 4
            add_box(m, {xx - C, 2 - C, g0}, {xx + C, 2 + C, g1}, net)
        }
    }
    wall := new_mat(m, {0.3, 0.31, 0.34}, 0.9)
    band := new_mat(m, {0.12, 0.3, 0.55}, 0.6)
    add_box(m, {-14, 0, -9.5}, {L + 14, 16, -8.8}, wall) // the far wall of the hall
    add_box(m, {-14, 3.6, -8.85}, {L + 14, 4.4, -8.7}, band)
    // a stand behind the far board
    for k in 0 ..< 4 {
        z := -2.5 - f32(k) * 1.2
        add_box(m, {-6, 0, z - 1.2}, {L + 6, 0.6 + f32(k) * 0.6, z}, stand)
    }
}

build_player :: proc(m: ^ve.R3D_Model, shirt: [3]f32, shorts: [3]f32) {
    s := new_mat(m, shirt, 0.65)
    sh := new_mat(m, shorts, 0.7)
    skin := new_mat(m, {0.72, 0.53, 0.4}, 0.6)
    sock := new_mat(m, shirt * 0.8, 0.7)
    add_capsule(m, {0, 0.32, 0}, 0.13, 0.2, sock)  // legs
    add_capsule(m, {0, 0.68, 0}, 0.24, 0.08, sh)   // shorts
    add_capsule(m, {0, 1.08, 0}, 0.27, 0.2, s)     // shirt
    add_capsule(m, {0, 1.6, 0}, 0.15, 0.0, skin)   // head
}

build_models :: proc(g: ^Game) {
    build_arena(&g.models[.Arena])
    build_player(&g.models[.Red], {0.82, 0.16, 0.12}, {0.95, 0.95, 0.95})
    build_player(&g.models[.Red_Keeper], {0.15, 0.62, 0.3}, {0.1, 0.1, 0.12})
    build_player(&g.models[.Gold], {0.95, 0.76, 0.12}, {0.1, 0.12, 0.3})
    build_player(&g.models[.Gold_Keeper], {0.5, 0.22, 0.7}, {0.1, 0.1, 0.12})
    {
        m := &g.models[.Ball]
        add_capsule(m, {}, 0.11, 0, new_mat(m, {0.95, 0.95, 0.92}, 0.45))
    }
    {
        m := &g.models[.Ring]
        glow := new_mat(m, {0.2, 0.9, 1.0}, 0.4, 0, {0.3, 1.6, 2.2})
        N :: 18
        for i in 0 ..< N {
            a := f32(i) / N * 2 * math.PI
            p := [2]f32{math.cos(a), math.sin(a)} * 0.62
            add_box(m, {p.x - 0.07, 0.015, p.y - 0.07}, {p.x + 0.07, 0.03, p.y + 0.07}, glow)
        }
    }
    {
        m := &g.models[.Arrow]
        glow := new_mat(m, {0.2, 0.9, 1.0}, 0.4, 0, {0.4, 1.8, 2.4})
        mesh := ve.r3d_mesh_crystal(4, 0.16, 0.0, 0.32)
        ve.r3d_model_add_mesh(m, "arrow", &mesh, glow)
        ve.r3d_mesh_data_destroy(&mesh)
    }
    for k in Model_Kind { g.gls[k] = ve.gl3d_model_upload(&g.models[k]) }
}

// ---- engine hooks ---------------------------------------------------------

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("futsal: renderer init failed"); os.exit(1) }
    ok: bool
    if g.pbr, ok = ve.gl3d_pbr_init(); !ok { os.exit(1) }
    if !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.look, _ = ve.r3d_look_by_name(LOOK)
    ve.ui_init(&g.ui)
    build_models(g)
    // probe GI over the court and the boards (the arena model), the live
    // reflection probe over the centre spot; the look at the start tier
    ve.scene_gfx_init(&g.gfx, g.rs, &g.env, {-4, -0.2, -4}, {L + 4, 6, Wd + 6}, len(g.shot) > 0, 1.5, {L / 2, 1.5, Wd / 2})
    ve.scene_gfx_add_model(&g.gfx, &g.models[.Arena], linalg.MATRIX4F32_IDENTITY)
    ve.scene_level_add_gi(&studio_level, &g.gfx)
    ve.scene_gfx_build(&g.gfx)
    g.look_tier = ve.scene_gfx_tier(&g.gfx)
    ve.scene_gfx_look(&g.gfx, g.r, &g.env, g.look)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(38)), near_z = 0.3, far_z = 400}
    shooting := len(g.shot) > 0
    data_dir := shooting ? "" : ve.game_data_dir("voidengine", "futsal") // shots never create the player's folder
    session_init(&g.s, g.seed, data_dir)
    if shooting {
        shot_prepare(g)
    } else {
        sound_init(e) // audio.odin
        ve.game_menu_load(&g.s.menu, &sfx.mixer, e.window)
        ve.game_menu_open(&g.s.menu, .Title)
    }
    g.cam_x = camera_target_x(g)
}

// The moment a shot shows, played through the real session with the scripted pilots (check.odin).
shot_prepare :: proc(g: ^Game) {
    s := &g.s
    input: ve.InputState
    switch g.shot_result {
    case .Win, .Lose, .Draw:
        s.length = g.shot_result == .Draw ? 1 : CHECK_LENGTH
        s.skill = g.shot_result == .Win ? {1, CHECK_WEAK} : g.shot_result == .Lose ? {CHECK_WEAK, 1} : {1, 1}
        session_start(s)
        for _ in 0 ..< 60 * 200 {
            ve.input_script_frame(&input)
            pilot_input(s, g.shot_result == .Lose ? .Passive : .Good, &input)
            session_frame(s, &input)
            if s.result.open { break }
            free_all(context.temp_allocator)
        }
    case .None:
        session_start(s)
        for _ in 0 ..< 60 * 9 { // nine seconds of play with the good pilot
            ve.input_script_frame(&input)
            pilot_input(s, .Good, &input)
            session_frame(s, &input)
            free_all(context.temp_allocator)
        }
        if g.shot_menu >= 0 {
            ve.game_menu_open(&s.menu, ve.Game_Menu_Page(g.shot_menu))
            if ve.Game_Menu_Page(g.shot_menu) != .Pause { ve.game_flow_to_title(&s.flow) } // title, settings, controls: as from the title screen
        }
    }
}

game_update :: proc(e: ^ve.Engine, dt: f64) {
    g := cast(^Game)e.user_data
    if len(g.shot) > 0 { return }
    click := session_frame(&g.s, &e.input, 1, &sfx.mixer, e.window)
    if g.s.quit { e.running = false }
    sound_step(&g.s, click, f32(dt)) // audio.odin
}

camera_target_x :: proc(g: ^Game) -> f32 {
    b := g.s.m.bodies.bodies[g.s.m.ball].pos
    return clamp(b.x, L / 2 - 9, L / 2 + 9)
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    dt := f32(e.delta_time)
    g.time += dt
    // broadcast camera: high on the near side, sliding along the touchline with the ball
    want := camera_target_x(g)
    g.cam_x += (want - g.cam_x) * (len(g.shot) > 0 ? 1 : min(dt * 2.5, 1))
    g.cam.position = {g.cam_x, 11.5, Wd + 12.5}
    g.cam.yaw = 0
    g.cam.pitch = -math.atan2(f32(11.5), f32(12.5 + Wd / 2 + 1.5))
    r := g.r
    ve.gl3d_env_lights_clear(&g.env)
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, len(g.shot) > 0 ? 1.0 / 60 : dt)
    if t := ve.scene_gfx_tier(&g.gfx); t != g.look_tier { g.look_tier = t; ve.scene_gfx_look(&g.gfx, r, &g.env, g.look) } // a tier change
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        ve.scene_level_draw(&studio_level, g.r, &g.pbr, shadow = true)
        draw_scene(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    ve.scene_gfx_capture(&g.gfx, r, &g.env, g.cam.position, draw_probe, g)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
    draw_scene(g, false)
    draw_hud(g)
    ve.gl3d_end_frame(r)
    g.frames += 1
    if len(g.shot) > 0 && g.frames >= 80 { // let auto exposure settle
        save_ppm(r, g.shot)
        e.running = false
    }
}

// The live reflection probe's face: the arena, the players and the ball.
draw_probe :: proc(user: rawptr) {
    g := cast(^Game)user
    draw_scene(g, false)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
}

player_kind :: proc(p: ^Player) -> Model_Kind {
    if p.team == 0 { return p.keeper ? .Red_Keeper : .Red }
    return p.keeper ? .Gold_Keeper : .Gold
}

draw_scene :: proc(g: ^Game, shadow: bool) {
    r := g.r
    draw :: proc(g: ^Game, k: Model_Kind, mat: linalg.Matrix4f32, shadow: bool) {
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.gls[k], nil, mat) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.gls[k], nil, mat) }
    }
    _ = r
    m := &g.s.m
    if !shadow { draw(g, .Arena, linalg.MATRIX4F32_IDENTITY, false) }
    for &p in m.players {
        a := m.crowd.agents[p.agent]
        draw(g, player_kind(&p), linalg.matrix4_translate([3]f32{a.pos.x, 0, a.pos.y}), shadow)
    }
    b := m.bodies.bodies[m.ball]
    draw(g, .Ball, linalg.matrix4_translate(b.pos + {0, 0.06, 0}) * linalg.matrix4_scale([3]f32{1.6, 1.6, 1.6}), shadow) // drawn larger than it is: readable from the stands
    if !shadow && m.human >= 0 && ve.game_flow_playing(&g.s.flow) {
        a := m.crowd.agents[m.players[m.human].agent]
        draw(g, .Ring, linalg.matrix4_translate([3]f32{a.pos.x, 0, a.pos.y}), false)
        bob := 2.15 + math.sin(g.time * 5) * 0.06
        draw(g, .Arrow, linalg.matrix4_translate([3]f32{a.pos.x, bob, a.pos.y}), false)
    }
}

// World point to screen pixels (false behind the camera).
project :: proc(g: ^Game, p: [3]f32) -> ([2]f32, bool) {
    sw, sh := f32(g.r.width), f32(g.r.height)
    vp := ve.r3d_camera_view_proj(&g.cam, sw / sh, false)
    c := vp * [4]f32{p.x, p.y, p.z, 1}
    if c.w <= 0.01 { return {}, false }
    n := c.xyz / c.w
    return {(n.x + 1) / 2 * sw, (1 - n.y) / 2 * sh}, true
}

ink :: ve.UI_HUD_INK
shadow_c :: ve.UI_HUD_SHADOW
RED_INK :: ve.Ui_Color{255, 120, 100, 255}
GOLD_INK :: ve.Ui_Color{255, 215, 90, 255}

draw_hud :: proc(g: ^Game) {
    ui := &g.ui
    s := &g.s
    m := &s.m
    sw, sh := f32(g.r.width), f32(g.r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    playing := s.flow.state == .Countdown || s.flow.state == .Play // Title and the result screen own the screen
    if playing {
        // shirt numbers over the outfield players, YOU over yours
        for &p, i in m.players {
            a := m.crowd.agents[p.agent]
            at, ok := project(g, {a.pos.x, 2.0, a.pos.y})
            if !ok { continue }
            label := i == m.human ? "YOU" : fmt.tprintf("%d", i % PER_TEAM + 1)
            sc := (i == m.human ? 1.3 : 1.05) * k
            ts := ve.ui_text_size(ui, label, sc)
            col := p.team == 0 ? RED_INK : GOLD_INK
            if i == m.human { col = {140, 235, 255, 255} }
            ve.ui_text_scaled(ui, at.x - ts.x / 2, at.y - ts.y - (i == m.human ? 18 : 0) * k, label, col, sc, shadow_c)
        }
        // the scoreboard
        left := clock_left(m)
        clock := fmt.tprintf("%02d:%02d", int(left) / 60, int(left) % 60)
        bw, bh := 420 * k, 54 * k
        bx := (sw - bw) / 2
        ve.ui_rect(ui, {bx, 14 * k, bw, bh}, {10, 12, 18, 200})
        ve.ui_rect(ui, {bx, 14 * k, 10 * k, bh}, {210, 45, 35, 255})
        ve.ui_rect(ui, {bx + bw - 10 * k, 14 * k, 10 * k, bh}, {240, 190, 30, 255})
        ve.ui_text_scaled(ui, bx + 24 * k, 28 * k, TEAM_NAMES[0], RED_INK, 2.0 * k, shadow_c)
        gn := ve.ui_text_size(ui, TEAM_NAMES[1], 2.0 * k)
        ve.ui_text_scaled(ui, bx + bw - 24 * k - gn.x, 28 * k, TEAM_NAMES[1], GOLD_INK, 2.0 * k, shadow_c)
        sc := fmt.tprintf("%d - %d", m.score[0], m.score[1])
        ss := ve.ui_text_size(ui, sc, 2.4 * k)
        ve.ui_text_scaled(ui, (sw - ss.x) / 2, 22 * k, sc, ink, 2.4 * k, shadow_c)
        cs := ve.ui_text_size(ui, clock, 1.4 * k)
        ve.ui_text_scaled(ui, (sw - cs.x) / 2, 14 * k + bh + 6 * k, clock, ink, 1.4 * k, shadow_c)
        // banners
        if s.banner > 0 {
            text := s.banner_team == 0 ? "GOAL!" : "Gold score"
            bs := ve.ui_text_size(ui, text, 5 * k)
            ve.ui_text_scaled(ui, (sw - bs.x) / 2, sh * 0.32, text, s.banner_team == 0 ? ve.Ui_Color{140, 255, 160, 255} : GOLD_INK, 5 * k, shadow_c)
        } else if m.wait > 0 && !s.result.open {
            text := "Kick-off"
            bs := ve.ui_text_size(ui, text, 3 * k)
            ve.ui_text_scaled(ui, (sw - bs.x) / 2, sh * 0.34, text, ink, 3 * k, shadow_c)
        }
        // shot power
        if m.charging {
            ve.ui_text_scaled(ui, sw / 2 - 110 * k, sh - 104 * k, "Power", ink, 1.2 * k, shadow_c)
            ve.ui_bar(ui, {sw / 2 - 110 * k, sh - 84 * k, 220 * k, 12 * k}, m.charge)
        }
        // controls from the action map (follows rebinding)
        key :: proc(s: ^Session, a: string) -> string { return ve.input_action_key_text(&s.controls, a) }
        hint := fmt.tprintf("%s%s%s%s move  ·  %s pass  ·  %s hold shoot  ·  %s tackle  ·  %s switch  ·  %s sprint  ·  %s pause",
            key(s, "up"), key(s, "left"), key(s, "down"), key(s, "right"), key(s, "pass"), key(s, "shoot"), key(s, "tackle"), key(s, "switch"), key(s, "sprint"), key(s, "pause"))
        hs := ve.ui_text_size(ui, hint, 1.15 * k)
        ve.ui_rect(ui, {(sw - hs.x) / 2 - 12 * k, sh - hs.y - 22 * k, hs.x + 24 * k, hs.y + 12 * k}, {10, 12, 18, 150})
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 16 * k, hint, {214, 220, 230, 235}, 1.15 * k, shadow_c)
    }
    ve.game_result_draw(&s.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&s.menu, ui, {sw, sh}, 2.25 * k)
    g.r.ui_cmds = ve.ui_end(ui)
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("futsal: cannot write", path) }
    fmt.printfln("FUTSAL shot=%s", path)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    session_destroy(&g.s)
    ve.scene_gfx_destroy(&g.gfx)
    for k in Model_Kind { ve.gl3d_model_destroy(&g.gls[k]); ve.r3d_model_destroy(&g.models[k]) }
    ve.ui_destroy(&g.ui)
    ve.scene_level_destroy(&studio_level)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}
