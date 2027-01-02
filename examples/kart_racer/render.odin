package kart_racer

// Window, camera, drawing and HUD (gl3d: PBR, cascaded shadows, sky, grade).
// Reads the race (game.odin) and the round (menus.odin); in play it hands
// the frame's input to play_frame and changes nothing else.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

QUALITY :: ve.R3D_Quality.Medium
LOOK :: "clear_day"

Shot :: struct {
    path:   string,
    menu:   int,             // a Game_Menu_Page to show, or -1
    result: ve.Game_Outcome, // a result screen to show (None: no)
    cam:    int,
    players: int,  // > 1: a split-screen local race with this many players
    join:    bool, // the join screen (two players seated)
}

// One local player's chase camera.
Follow_Cam :: struct {
    cam:  ve.R3D_Camera,
    pos:  [3]f32,
    look: [3]f32,
    set:  bool,
}

CAR_COLORS := [CARS][3]f32{{0.75, 0.08, 0.06}, {0.08, 0.25, 0.75}, {0.85, 0.62, 0.05}, {0.1, 0.55, 0.18}, {0.55, 0.18, 0.62}, {0.85, 0.85, 0.82}}

Game :: struct {
    e:        ^ve.Engine,
    r:        ^ve.GL3D_Renderer,
    pbr:      ve.GL3D_Pbr,
    env:      ve.GL3D_Env,
    look:     ve.R3D_Look,
    ui:       ve.Ui,
    p:        Play,
    seed:     u64,
    laps:     int,
    shot:     Shot,
    frames:   int,
    ground, track, scenery: ve.R3D_Model,
    ground_gl, track_gl, scenery_gl: ve.GL3D_Model,
    cars:     [CARS]ve.R3D_Model,
    cars_gl:  [CARS]ve.GL3D_Model,
    cam:      ve.R3D_Camera,
    cam_pos:  [3]f32,
    cam_look: [3]f32,
    cam_set:  bool,
    go_flash: f32, // seconds of "GO!" left
    views:    [MAX_HUMANS]Follow_Cam, // split screen: each local player's camera
    rs:       ve.Render_Settings, // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
    gfx:      ve.Scene_Gfx,       // probe GI over the course, the live reflection probe, auto quality
    look_tier: ve.R3D_Quality_Tier, // the tier the look was last applied at
}

run_window :: proc(width, height: i32, seed: u64, laps: int, shot: Shot) -> bool {
    g := new(Game)
    defer free(g)
    g.seed, g.laps, g.shot = seed, laps, shot
    g.rs = ve.render_settings_load_args(os.args)
    e := ve.engine_init(ve.EngineConfig{title = TITLE, width = width, height = height, target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "kart_racer"})
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, update = proc(e: ^ve.Engine, dt: f64) {}, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
    return true
}

// ---- models (generated in code) ----

plain :: proc(m: ^ve.R3D_Model, color: [3]f32, rough: f32, metal: f32 = 0, emissive: [3]f32 = {}) -> int {
    mat := ve.r3d_default_material()
    mat.base_color = {color.r, color.g, color.b, 1}
    mat.roughness = rough
    mat.metallic = metal
    mat.emissive = emissive
    append(&m.materials, mat)
    return len(m.materials) - 1
}

add_mesh :: proc(m: ^ve.R3D_Model, mesh: ^ve.R3D_Mesh_Data, mat: int) {
    ve.r3d_model_add_mesh(m, "part", mesh, mat)
    ve.r3d_mesh_data_destroy(mesh)
}

// A box in model space (axis-aligned, flat normals).
add_box :: proc(m: ^ve.R3D_Model, centre, half: [3]f32, mat: int) {
    mesh := ve.r3d_mesh_cube()
    for &v in mesh.vertices { v.pos = centre + v.pos * 2 * half }
    add_mesh(m, &mesh, mat)
}

ground_normal :: proc(t: ^Track, x, z: f32) -> [3]f32 {
    e :: f32(0.5)
    dx := hill_h(t, x + e, z) - hill_h(t, x - e, z)
    dz := hill_h(t, x, z + e) - hill_h(t, x, z - e)
    return linalg.normalize([3]f32{-dx, 2 * e, -dz})
}

// A strip along the centre line between lateral offsets a and b (+ = left),
// lifted by lift; every `every` points switch between mats[0] and mats[1].
add_strip :: proc(m: ^ve.R3D_Model, t: ^Track, a, b, lift: f32, mats: [2]int, every: int = 0, uv_scale: f32 = 0.1) {
    meshes: [2]ve.R3D_Mesh_Data
    for i in 0 ..< N_PTS {
        k := every > 0 ? (i / every) % 2 : 0
        mesh := &meshes[k]
        j := (i + 1) % N_PTS
        quad: [4][3]f32
        uvs: [4][2]f32
        for q in 0 ..< 4 {
            idx := q < 2 ? i : j
            off := q % 2 == 0 ? a : b
            p := t.pts[idx] + track_left(t, idx) * off
            quad[q] = {p.x, hill_h(t, p.x, p.y) + lift, p.y}
            uvs[q] = {off * uv_scale * 2, t.s[q < 2 ? i : i + 1] * uv_scale}
        }
        base := u32(len(mesh.vertices))
        for q in 0 ..< 4 { append(&mesh.vertices, ve.R3D_Vertex{pos = quad[q], normal = ground_normal(t, quad[q].x, quad[q].z), uv = uvs[q]}) }
        // left offset a vs b decides the winding: keep the face up
        if a > b { append(&mesh.indices, base, base + 2, base + 3, base, base + 3, base + 1) } else { append(&mesh.indices, base, base + 1, base + 3, base, base + 3, base + 2) }
    }
    for k in 0 ..< 2 {
        if len(meshes[k].vertices) > 0 { add_mesh(m, &meshes[k], mats[k]) } else { ve.r3d_mesh_data_destroy(&meshes[k]) }
    }
}

build_world :: proc(g: ^Game) {
    t := &g.p.race.track
    // ground: the collision grid, textured dirt and grass
    {
        m := &g.ground
        grass := ve.r3d_model_add_surface(m, .Ground, 256, u32(g.seed) + 3, {0.42, 0.62, 0.3})
        mesh: ve.R3D_Mesh_Data
        n := int(2 * GROUND / GROUND_STEP)
        for j in 0 ..= n {
            for i in 0 ..= n {
                x, z := -GROUND + f32(i) * GROUND_STEP, -GROUND + f32(j) * GROUND_STEP
                append(&mesh.vertices, ve.R3D_Vertex{pos = {x, hill_h(t, x, z), z}, normal = ground_normal(t, x, z), uv = {x / 10, z / 10}})
            }
        }
        w := u32(n + 1)
        for j in 0 ..< u32(n) {
            for i in 0 ..< u32(n) {
                a := j * w + i
                append(&mesh.indices, a, a + w, a + w + 1, a, a + w + 1, a + 1)
            }
        }
        add_mesh(m, &mesh, grass)
    }
    // the track: tarmac, white edge lines, red and white kerbs, the start line
    {
        m := &g.track
        tarmac := ve.r3d_model_add_surface(m, .Rock, 256, u32(g.seed) + 5, {0.2, 0.2, 0.22})
        white := plain(m, {0.86, 0.86, 0.84}, 0.6)
        red := plain(m, {0.72, 0.07, 0.05}, 0.6)
        black := plain(m, {0.03, 0.03, 0.03}, 0.7)
        add_strip(m, t, HALF_W, -HALF_W, 0.05, {tarmac, tarmac}, 0, 0.12)
        add_strip(m, t, HALF_W - 0.35, HALF_W - 0.6, 0.07, {white, white})
        add_strip(m, t, -HALF_W + 0.6, -HALF_W + 0.35, 0.07, {white, white})
        add_strip(m, t, HALF_W + 1.1, HALF_W, 0.09, {red, white}, 3)
        add_strip(m, t, -HALF_W, -HALF_W - 1.1, 0.09, {white, red}, 3)
        // chequered start line across point 0
        p0 := t.pts[0]
        f := linalg.normalize(t.pts[1] - p0)
        l := [2]f32{f.y, -f.x}
        CELLS :: 14
        cw := 2 * HALF_W / CELLS
        for row in 0 ..< 2 {
            for c in 0 ..< CELLS {
                centre := p0 + l * (HALF_W - (f32(c) + 0.5) * cw) + f * (f32(row) - 0.5) * cw
                mesh := ve.r3d_box_world_uv({centre.x, hill_h(t, centre.x, centre.y) + 0.07, centre.y}, {cw / 2, 0.02, cw / 2}, math.atan2(f.x, f.y), 0.5)
                add_mesh(m, &mesh, (row + c) % 2 == 0 ? white : black)
            }
        }
    }
    // scenery: trees off the track, a gantry over the start, a grandstand
    {
        m := &g.scenery
        bark := plain(m, {0.3, 0.2, 0.12}, 0.9)
        leaves := plain(m, {0.12, 0.34, 0.12}, 0.8)
        steel := plain(m, {0.55, 0.56, 0.58}, 0.4, 0.8)
        board := plain(m, {0.1, 0.1, 0.12}, 0.5, 0, {0.0, 0.0, 0.0})
        seats := plain(m, {0.15, 0.3, 0.6}, 0.7)
        concrete := plain(m, {0.55, 0.54, 0.5}, 0.9)
        rng := ve.rng_stream(g.seed, 99)
        for placed := 0; placed < 140; {
            x := ve.rng_range_f(&rng, -GROUND + 6, GROUND - 6)
            z := ve.rng_range_f(&rng, -GROUND + 6, GROUND - 6)
            near := f32(1e9)
            for p in t.pts { near = min(near, linalg.length(p - {x, z})) }
            if near < HALF_W + 9 { continue }
            placed += 1
            y := hill_h(t, x, z)
            s := ve.rng_range_f(&rng, 0.8, 1.4)
            trunk := ve.r3d_mesh_capsule(0.18 * s, 0.9 * s, 8, 3)
            for &v in trunk.vertices { v.pos += {x, y + 0.9 * s, z} }
            add_mesh(m, &trunk, bark)
            crown := ve.r3d_mesh_crystal(7, 1.5 * s, 3.2 * s, 0.6 * s)
            for &v in crown.vertices { v.pos += {x, y + 2.4 * s, z} }
            add_mesh(m, &crown, leaves)
        }
        p0 := t.pts[0]
        f := linalg.normalize(t.pts[1] - p0)
        l := [2]f32{f.y, -f.x}
        yaw := math.atan2(f.x, f.y)
        for side in ([2]f32{-1, 1}) {
            q := p0 + l * side * (HALF_W + 1.8)
            mesh := ve.r3d_box_world_uv({q.x, hill_h(t, q.x, q.y) + 3, q.y}, {0.25, 3, 0.25}, yaw, 0.5)
            add_mesh(m, &mesh, steel)
        }
        beam := ve.r3d_box_world_uv({p0.x, hill_h(t, p0.x, p0.y) + 6.2, p0.y}, {0.5, 0.6, HALF_W + 2.1}, yaw + math.PI / 2, 0.5)
        add_mesh(m, &beam, board)
        // grandstand on the left of the start straight, a step back from the kerb
        for k in 0 ..< 4 {
            q := t.pts[(N_PTS - 18) % N_PTS] + l * (HALF_W + 7 + f32(k) * 1.6)
            gy := hill_h(t, q.x, q.y)
            step := ve.r3d_box_world_uv({q.x, gy + 0.5 + f32(k) * 0.8, q.y}, {0.8, 0.5 + f32(k) * 0.8, 16}, yaw + math.PI / 2, 0.5)
            add_mesh(m, &step, k % 2 == 0 ? seats : concrete)
        }
    }
    // the cars: body, cabin, wheels, wing (model space: +z forward, +x left)
    for i in 0 ..< CARS {
        m := &g.cars[i]
        paint := plain(m, CAR_COLORS[i], 0.3, 0.4)
        glass := plain(m, {0.05, 0.06, 0.08}, 0.1, 0.2)
        tyre := plain(m, {0.04, 0.04, 0.04}, 0.85)
        trim := plain(m, {0.12, 0.12, 0.13}, 0.6)
        lamp := plain(m, {0.9, 0.9, 0.85}, 0.3, 0, {1.5, 1.5, 1.3})
        add_box(m, {0, -0.12, -0.1}, {0.86, 0.22, 1.95}, paint)
        add_box(m, {0, 0.22, -0.35}, {0.7, 0.18, 0.95}, glass)
        add_box(m, {0, 0.41, -0.4}, {0.66, 0.03, 0.8}, paint)
        add_box(m, {0, 0.18, -1.9}, {0.85, 0.04, 0.18}, trim) // rear wing
        for sx in ([2]f32{-0.6, 0.6}) { add_box(m, {sx, 0.04, -1.9}, {0.04, 0.12, 0.08}, trim) }
        for sx in ([2]f32{-0.55, 0.55}) { add_box(m, {sx, -0.06, 1.86}, {0.18, 0.06, 0.04}, lamp) }
        for w in 0 ..< 4 {
            x := w % 2 == 0 ? f32(0.86) : -0.86
            z := w < 2 ? f32(1.2) : -1.4
            wheel := ve.r3d_mesh_capsule(0.34, 0, 16, 6)
            for &v in wheel.vertices {
                v.pos = {v.pos.x * 0.45, v.pos.y, v.pos.z} + {x, -0.28, z}
                v.normal = linalg.normalize([3]f32{v.normal.x / 0.45, v.normal.y, v.normal.z})
            }
            add_mesh(m, &wheel, tyre)
        }
    }
    g.ground_gl = ve.gl3d_model_upload(&g.ground)
    g.track_gl = ve.gl3d_model_upload(&g.track)
    g.scenery_gl = ve.gl3d_model_upload(&g.scenery)
    for i in 0 ..< CARS { g.cars_gl[i] = ve.gl3d_model_upload(&g.cars[i]) }
}

// Probe GI over the course (ground, track and scenery; one course per run),
// the live reflection probe over the start grid, the look at the start tier.
gfx_init :: proc(g: ^Game, shot: bool) {
    t := &g.p.race.track
    lo, hi := [3]f32{-GROUND, -1, -GROUND}, [3]f32{GROUND, HILL + 8, GROUND}
    start := g.p.race.cars[0].v.pos
    ve.scene_gfx_init(&g.gfx, g.rs, &g.env, lo, hi, shot, 4, {start.x, hill_h(t, start.x, start.z) + 1.5, start.z})
    for m in ([]^ve.R3D_Model{&g.ground, &g.track, &g.scenery}) { ve.scene_gfx_add_model(&g.gfx, m, linalg.MATRIX4F32_IDENTITY) }
    ve.scene_level_add_gi(&studio_level, &g.gfx)
    ve.scene_gfx_build(&g.gfx)
    g.look_tier = ve.scene_gfx_tier(&g.gfx)
    ve.scene_gfx_look(&g.gfx, g.r, &g.env, g.look)
}

// Once a frame after the env update: the probes, the governor, a tier change onto the look.
gfx_frame :: proc(g: ^Game, cam: [3]f32) {
    ve.scene_gfx_frame(&g.gfx, g.r, &g.env, cam, len(g.shot.path) > 0 ? 1.0 / 60 : min(f32(g.e.delta_time), 0.1))
    if t := ve.scene_gfx_tier(&g.gfx); t != g.look_tier { g.look_tier = t; ve.scene_gfx_look(&g.gfx, g.r, &g.env, g.look) }
}

// The live reflection probe's face: the course and the cars from the probe.
draw_probe :: proc(user: rawptr) {
    g := cast(^Game)user
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
    for m in ([]^ve.GL3D_Model{&g.ground_gl, &g.track_gl, &g.scenery_gl}) { ve.gl3d_pbr_draw_model(g.r, &g.pbr, m, nil, linalg.MATRIX4F32_IDENTITY) }
    for &car, i in g.p.race.cars { ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.cars_gl[i], nil, car_matrix(&car)) }
}

car_matrix :: proc(c: ^Car) -> linalg.Matrix4f32 {
    v := &c.v
    return linalg.matrix4_translate_f32(v.pos) * linalg.matrix4_rotate_f32(v.yaw, {0, 1, 0}) *
        linalg.matrix4_rotate_f32(-v.pitch, {1, 0, 0}) * linalg.matrix4_rotate_f32(v.roll, {0, 0, 1})
}

// ---- engine hooks ----

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("kart_racer: renderer init failed"); os.exit(1) }
    ok: bool
    if g.pbr, ok = ve.gl3d_pbr_init(); !ok { os.exit(1) }
    if !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.look, _ = ve.r3d_look_by_name(LOOK)
    ve.ui_init(&g.ui)
    shooting := len(g.shot.path) > 0
    data_dir := shooting ? "" : ve.game_data_dir("voidengine", "kart_racer") // shots never create the player's folder
    if !shooting { sound_init(e) } // audio.odin
    play_init(&g.p, g.seed, g.laps, data_dir, shooting ? nil : &sfx.mixer, shooting ? nil : e.window)
    g.p.sim = start_sim
    build_world(g)
    gfx_init(g, shooting)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(62)), near_z = 0.2, far_z = 700}
    for &v in g.views { v.cam = g.cam }
    if shooting { shot_prepare(g) }
}

// Bring the round to the moment the shot shows (scripted, like the check).
shot_prepare :: proc(g: ^Game) {
    p := &g.p
    s := g.shot
    p.cam_mode = s.cam
    input: ve.InputState
    switch {
    case s.result != .None:
        play_start(p)
        script_race(p, &input, s.result == .Win || s.result == .Draw ? .Good : .Crawl)
        if s.result == .Draw { // racing has no draws; show the screen anyway
            ve.game_result_open(&p.result, .Draw, "Dead heat")
            ve.game_result_line(&p.result, fmt.tprintf("Finished level with the car ahead"))
            ve.game_result_line(&p.result, fmt.tprintf("Race time %s", lap_text(p.race.cars[0].finished)))
        }
    case s.join:
        p.join_open = true
        ve.game_menu_close(&p.menu)
        input.pads[0].connected, input.pads[0].virtual = true, true
        ve.input_players_join(&p.players, {kind = .Keyboard_Right})
        ve.input_players_join(&p.players, {kind = .Pad, pad = 0})
        for _ in 0 ..< 60 * 4 { attract(p, FRAME) }
    case s.players > 1:
        // a split-screen race well under way: every player driven by the scripted pilot
        n := min(s.players, MAX_HUMANS)
        for k in 0 ..< n { ve.input_pad_attach_virtual(&input, k) }
        for k in 0 ..< n { ve.input_players_join(&p.players, {kind = .Pad, pad = k}) }
        local_start(p)
        sd := Sigma_Delta{}
        for _ in 0 ..< 60 * 22 { local_script_frame(p, &input, &sd) }
    case s.menu == int(ve.Game_Menu_Page.Title):
        for _ in 0 ..< 60 * 14 { script_frame(p, &input, .Good, false) } // the attract race under the title
    case:
        play_start(p)
        if audio_debug { car_audio_init(&car_audio, nil) } // a virtual stream, heard from behind the car
        for _ in 0 ..< 60 * 13 {
            script_frame(p, &input, .Good, true)
            if audio_debug { pc := &p.race.cars[max(p.race.player, 0)]; car_audio_step(&car_audio, &p.race, chase_listener(pc), car_velocity(pc), 1.0 / 60, false, nil) }
        }
        if s.menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(s.menu)) }
    }
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    p := &g.p
    dt := min(f32(e.delta_time), 0.1)
    shooting := len(g.shot.path) > 0
    if !shooting {
        was := p.flow.state
        click := play_frame(p, &e.input, dt, &sfx.mixer, e.window)
        if p.menu_changed { ve.audio_mixer_apply(sfx.audio, &sfx.mixer) } // volumes apply while the menu is open
        if click { ve.game_sfx_play(&sfx, "click") }
        if was == .Countdown && p.flow.state == .Play { g.go_flash = 1 }
        if p.quit { e.running = false }
        sound_step(g, dt) // audio.odin
    }
    g.go_flash = max(g.go_flash - dt, 0)
    camera_update(g, shooting ? 1 : dt)
    draw_frame(g)
    g.frames += 1
    if shooting && g.frames >= 60 { // let auto exposure settle
        save_ppm(g.r, g.shot.path)
        e.running = false
    }
}

// The camera follows the player's car (in the title, the leader); in a
// split-screen race every player's camera follows their own car.
camera_update :: proc(g: ^Game, dt: f32) {
    r := &g.p.race
    if g.p.local && r.humans > 1 {
        for i in 0 ..< r.humans {
            v := &g.views[i]
            follow_cam(&r.track, &r.cars[i], g.p.local_cam[i], dt, &v.cam, &v.pos, &v.look, &v.set)
        }
    }
    follow := r.player >= 0 ? r.player : r.order[0]
    if r.player < 0 { sort_order(r) }
    c := &r.cars[follow]
    fwd := ve.r3d_vehicle_forward(&c.v)
    t := &r.track
    want_pos, want_look: [3]f32
    if g.p.cam_mode == 1 && r.player >= 0 {
        want_pos = c.v.pos + fwd * 0.4 + {0, 0.75, 0}
        want_look = c.v.pos + fwd * 20 + {0, 0.4, 0}
    } else {
        want_pos = c.v.pos - fwd * 8 + {0, 3.2, 0}
        want_look = c.v.pos + fwd * 4 + {0, 0.8, 0}
    }
    k := 1 - math.exp(-dt * (g.p.cam_mode == 1 ? 30 : 6))
    if !g.cam_set || dt >= 1 { k = 1; g.cam_set = true }
    g.cam_pos += (want_pos - g.cam_pos) * k
    g.cam_look += (want_look - g.cam_look) * min(k * 1.6, 1)
    g.cam_pos.y = max(g.cam_pos.y, hill_h(t, g.cam_pos.x, g.cam_pos.z) + 0.5)
    d := g.cam_look - g.cam_pos
    g.cam.position = g.cam_pos
    g.cam.yaw = math.atan2(d.x, -d.z)
    g.cam.pitch = math.atan2(d.y, linalg.length(d.xz))
}

draw_frame :: proc(g: ^Game) {
    r := g.r
    race := &g.p.race
    if g.p.local && race.humans > 1 && !g.p.join_open { draw_split(g); return }
    ve.gl3d_env_lights_clear(&g.env)
    ve.gl3d_env_update(r, &g.env, &g.cam)
    gfx_frame(g, g.cam.position)
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        ve.scene_level_draw(&studio_level, g.r, &g.pbr, shadow = true)
        ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.scenery_gl, nil, linalg.MATRIX4F32_IDENTITY)
        for &car, i in race.cars { ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.cars_gl[i], nil, car_matrix(&car)) }
    }
    ve.gl3d_env_shadow_end(r)
    ve.scene_gfx_capture(&g.gfx, r, &g.env, g.cam.position, draw_probe, g)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.ground_gl, nil, linalg.MATRIX4F32_IDENTITY)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.track_gl, nil, linalg.MATRIX4F32_IDENTITY)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.scenery_gl, nil, linalg.MATRIX4F32_IDENTITY)
    for &car, i in race.cars { ve.gl3d_pbr_draw_model(r, &g.pbr, &g.cars_gl[i], nil, car_matrix(&car)) }
    draw_hud(g)
    ve.gl3d_end_frame(r)
}

// ---- HUD ----

INK :: ve.UI_HUD_INK
SHADOW :: ve.UI_HUD_SHADOW
PANEL :: ve.Ui_Color{10, 12, 16, 150}
AMBER :: ve.Ui_Color{255, 200, 80, 255}
RED :: ve.Ui_Color{255, 90, 80, 255}

text_right :: proc(ui: ^ve.Ui, right, y: f32, s: string, c: ve.Ui_Color, scale: f32) {
    w := ve.ui_text_size(ui, s, scale).x
    ve.ui_text_scaled(ui, right - w, y, s, c, scale, SHADOW)
}

text_centre :: proc(ui: ^ve.Ui, cx, y: f32, s: string, c: ve.Ui_Color, scale: f32) {
    w := ve.ui_text_size(ui, s, scale).x
    ve.ui_text_scaled(ui, cx - w / 2, y, s, c, scale, SHADOW)
}

draw_hud :: proc(g: ^Game) {
    ui := &g.ui
    p := &g.p
    r := &p.race
    sw, sh := f32(g.r.width), f32(g.r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    if p.join_open {
        ve.ui_join_screen_draw(ui, &p.players, {sw, sh}, "Local race: join in", PLAYER_COLORS[:], k)
    } else if p.local && r.humans > 1 {
        draw_split_hud(g, ui, {sw, sh})
    } else if r.player >= 0 {
        me := &r.cars[r.player]
        // lap and position
        ve.ui_rect(ui, {16 * k, 16 * k, 250 * k, 104 * k}, PANEL)
        lap := clamp(me.laps + 1, 1, r.laps)
        ve.ui_text_scaled(ui, 30 * k, 26 * k, fmt.tprintf("LAP  %d/%d", lap, r.laps), INK, 2.4 * k, SHADOW)
        pos := me.finished > 0 && p.finish_pos > 0 ? p.finish_pos : position_of(r, r.player)
        ve.ui_text_scaled(ui, 30 * k, 70 * k, fmt.tprintf("POS  %d/%d", pos, CARS), pos <= PODIUM ? AMBER : INK, 2.4 * k, SHADOW)
        // times
        ve.ui_rect(ui, {sw - 266 * k, 16 * k, 250 * k, 104 * k}, PANEL)
        cur := me.laps >= 0 && me.finished == 0 ? r.t - me.lap_start : 0
        text_right(ui, sw - 30 * k, 24 * k, fmt.tprintf("TIME  %s", lap_text(cur)), INK, 1.6 * k)
        text_right(ui, sw - 30 * k, 54 * k, fmt.tprintf("LAST  %s", lap_text(me.last_lap)), INK, 1.6 * k)
        text_right(ui, sw - 30 * k, 84 * k, fmt.tprintf("BEST  %s", lap_text(me.best_lap)), AMBER, 1.6 * k)
        // speed
        kmh := ve.r3d_vehicle_speed(&me.v) * 3.6
        text_right(ui, sw - 30 * k, sh - 110 * k, fmt.tprintf("%3.0f", kmh), INK, 4 * k)
        text_right(ui, sw - 30 * k, sh - 58 * k, "km/h", INK, 1.4 * k)
        // the sim car's telemetry and, with --tyre-plot, the tyre curves large
        if me.v.model == .Sim {
            draw_telemetry(ui, &me.v, sw - 476 * k, sh - 282 * k, k)
            if tyre_plot { draw_tyre_plot(ui, &me.v, 16 * k, 132 * k, sw - 32 * k, 300 * k, k) }
        }
        // the minimap
        draw_minimap(g, ui, 16 * k, sh - 176 * k, 230 * k, 150 * k)
        if audio_debug { car_audio_debug_draw(&car_audio, ui, {280 * k, sh - 150 * k}, 1.1 * k) }
        // centre messages
        if p.flow.state == .Countdown {
            text_centre(ui, sw / 2, sh * 0.3, fmt.tprint(ve.game_flow_countdown_number(&p.flow)), AMBER, 9 * k)
        } else if g.go_flash > 0 {
            text_centre(ui, sw / 2, sh * 0.3, "GO!", {130, 235, 150, 255}, 9 * k)
        }
        if r.wrong_way { text_centre(ui, sw / 2, sh * 0.22, "WRONG WAY", RED, 3 * k) }
        if me.recover_t > 0.6 && me.finished == 0 {
            text_centre(ui, sw / 2, sh * 0.3, fmt.tprintf("Back on the track in %.0f", math.ceil(RECOVER_S - me.recover_t)), AMBER, 2 * k)
        }
        if !p.menu.open && !p.result.open {
            key :: proc(p: ^Play, a: string) -> string { return ve.input_action_key_text(&p.controls, a) } // follows rebinding
            hint := fmt.tprintf("%s throttle  ·  %s brake / reverse  ·  %s %s steer  ·  %s handbrake  ·  %s reset  ·  %s camera  ·  %s pause",
                key(p, "throttle"), key(p, "brake"), key(p, "steer_left"), key(p, "steer_right"), key(p, "handbrake"), key(p, "reset"), key(p, "camera"), key(p, "pause"))
            if me.v.model == .Sim { hint = fmt.tprintf("%s / %s gear up / down  ·  %s", key(p, "shift_up"), key(p, "shift_down"), hint) }
            text_centre(ui, sw / 2, sh - 28 * k, hint, {205, 208, 215, 220}, 1.1 * k)
        }
    }
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
    if p.menu.open && ve.game_menu_page(&p.menu) == .Title { // the car choice, under the menu panel
        car := p.sim ? "GT sim car (manual gears, tyre slip, telemetry)" : "Kart (arcade handling)"
        text_centre(ui, sw / 2, sh - 92 * k, fmt.tprintf("Car: %s   ·   %s to change", car, ve.input_action_key_text(&p.controls, "car")), AMBER, 1.4 * k)
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    g.r.ui_cmds = ve.ui_end(ui)
}

// The track map: the engine minimap widget fitted to the track (north-up),
// the centre line as dots, the start line and the cars (the player outlined).
draw_minimap :: proc(g: ^Game, ui: ^ve.Ui, x, y, w, h: f32) {
    r := &g.p.race
    t := &r.track
    m := ve.minimap_make({x, y, w, h})
    m.background, m.border = PANEL, {}
    lo, hi := [2]f32{1e9, 1e9}, [2]f32{-1e9, -1e9}
    for p in t.pts { lo = linalg.min(lo, p); hi = linalg.max(hi, p) }
    ve.minimap_fit(&m, lo, hi, w * 0.08)
    ve.minimap_begin(ui, &m)
    ve.minimap_polyline(ui, &m, t.pts[:], {200, 204, 210, 200}, dot = 3, every = 3)
    ve.minimap_marker(ui, &m, t.pts[0], .Square, INK, 6)
    for i := CARS - 1; i >= 0; i -= 1 {
        c := CAR_COLORS[i]
        q := xz(r.cars[i].v.pos)
        d := f32(i == r.player ? 9 : 6)
        if i == r.player { ve.minimap_marker(ui, &m, q, .Square, INK, d + 3) }
        ve.minimap_marker(ui, &m, q, .Square, {u8(c.r * 255), u8(c.g * 255), u8(c.b * 255), 255}, d)
    }
    ve.minimap_end(ui, &m)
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("kart_racer: cannot write", path); return }
    fmt.printfln("RACE shot=%s", path)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.ui_destroy(&g.ui)
    car_audio_destroy(&car_audio)
    play_destroy(&g.p)
    ve.scene_gfx_destroy(&g.gfx)
    for &m in ([]^ve.GL3D_Model{&g.ground_gl, &g.track_gl, &g.scenery_gl}) { ve.gl3d_model_destroy(m) }
    for &m in ([]^ve.R3D_Model{&g.ground, &g.track, &g.scenery}) { ve.r3d_model_destroy(m) }
    for i in 0 ..< CARS { ve.gl3d_model_destroy(&g.cars_gl[i]); ve.r3d_model_destroy(&g.cars[i]) }
    ve.scene_level_destroy(&studio_level)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}
