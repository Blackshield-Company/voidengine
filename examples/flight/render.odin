package flight

// Window, cameras, drawing and HUD (gl3d: PBR, cascaded shadows, sky, grade).
// Reads the game (game.odin, menus.odin) and changes it only through
// play_frame with the frame's input.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

Mesh :: enum { White, Red, Dark, Glass, Grey, Glow, Ring_Next, Ring_Idle, Ring_Done, Ring_Finish, Rock, Star, Runway, Stripe, Planet }

Game :: struct {
    e:       ^ve.Engine,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    look:    [Course]ve.R3D_Look,
    shown:   Course, // the look applied
    ui:      ve.Ui,
    models:  [Mesh]ve.R3D_Model,
    gls:     [Mesh]ve.GL3D_Model,
    terrain: ve.R3D_Model,
    terrain_gl: ve.GL3D_Model,
    cam:     ve.R3D_Camera,
    chase:   ve.Fly_Chase,
    play:    ^Play,
    seed:    u64,
    shot:    Shot,
    frames:  int,
    time:    f32,
    sky:     Sky, // genre Phase 5: day-night and weather over the valley (sky.odin)
    rs:      ve.Render_Settings, // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
    gfx:     ve.Scene_Gfx,       // probe GI and a live reflection probe over the airfield, auto quality (gfx_setup)
    gfx_on:  bool,               // gfx set up (for gfx_course)
    gfx_course: Course,
}

run_window :: proc(width, height: i32, seed: u64, shot: Shot) {
    g := new(Game)
    defer free(g)
    g.seed, g.shot = seed, shot
    g.rs = ve.render_settings_load_args(os.args)
    e := ve.engine_init(ve.EngineConfig{
        title = TITLE, width = width, height = height,
        target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "flight",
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

mesh_model :: proc(m: ^ve.R3D_Model, mesh: ^ve.R3D_Mesh_Data, mat: ve.R3D_Material) {
    append(&m.materials, mat)
    ve.r3d_model_add_mesh(m, "mesh", mesh, len(m.materials) - 1)
    ve.r3d_mesh_data_destroy(mesh)
}

// A torus around +Z (the ring's way through), radius R, tube r.
torus_mesh :: proc(R, r: f32, seg := 48, sides := 10) -> (m: ve.R3D_Mesh_Data) {
    for i in 0 ..= seg {
        a := f32(i) / f32(seg) * math.TAU
        ca, sa := math.cos(a), math.sin(a)
        for j in 0 ..= sides {
            b := f32(j) / f32(sides) * math.TAU
            cb, sb := math.cos(b), math.sin(b)
            n := [3]f32{ca * cb, sa * cb, sb}
            append(&m.vertices, ve.R3D_Vertex{pos = {ca * R, sa * R, 0} + n * r, normal = n, uv = {f32(i) / f32(seg), f32(j) / f32(sides)}})
        }
    }
    w := u32(sides + 1)
    for i in 0 ..< u32(seg) {
        for j in 0 ..< u32(sides) {
            a, b := i * w + j, (i + 1) * w + j
            append(&m.indices, a, b, a + 1, b, b + 1, a + 1)
        }
    }
    return
}

// The valley's ground from the heightfield: grass, rock on steep or high
// ground, snow on the tops; three meshes, one model.
terrain_build :: proc(g: ^Game, hf: ^ve.R3D_Heightfield) {
    meshes: [3]ve.R3D_Mesh_Data
    n := hf.size
    vert :: proc(hf: ^ve.R3D_Heightfield, i, j: int) -> ve.R3D_Vertex {
        x, z := hf.origin.x + f32(i) * hf.spacing, hf.origin.y + f32(j) * hf.spacing
        return {pos = {x, ve.r3d_hf_at(hf, i, j), z}, normal = ve.r3d_hf_normal(hf, x, z), uv = {x / 40, z / 40}}
    }
    for j in 0 ..< n - 1 {
        for i in 0 ..< n - 1 {
            v := [4]ve.R3D_Vertex{vert(hf, i, j), vert(hf, i + 1, j), vert(hf, i, j + 1), vert(hf, i + 1, j + 1)}
            h := (v[0].pos.y + v[1].pos.y + v[2].pos.y + v[3].pos.y) / 4
            up := (v[0].normal.y + v[3].normal.y) / 2
            k := 0
            if up < 0.82 || h > 150 { k = 1 }
            if h > 235 && up > 0.6 { k = 2 }
            m := &meshes[k]
            base := u32(len(m.vertices))
            append(&m.vertices, v[0], v[1], v[2], v[3])
            append(&m.indices, base, base + 2, base + 1, base + 1, base + 2, base + 3)
        }
    }
    mats := [3]ve.R3D_Material{material({0.22, 0.36, 0.14}, 0.95), material({0.36, 0.33, 0.3}, 0.9), material({0.9, 0.92, 0.95}, 0.6)}
    for k in 0 ..< 3 {
        append(&g.terrain.materials, mats[k])
        ve.r3d_model_add_mesh(&g.terrain, "ground", &meshes[k], k)
        ve.r3d_mesh_data_destroy(&meshes[k])
    }
    g.terrain_gl = ve.gl3d_model_upload(&g.terrain)
}

// The render settings for the course flown. The valley: probe GI and a live
// reflection probe over the airfield (the runway and the ground round it;
// the grid fades out to the sky ambient past its faces, over the rest of the
// 6 km valley). The orbit: no GI or live probe (space, one sun, the course
// rides the floating origin), the look and its tier only.
gfx_setup :: proc(g: ^Game) {
    course := g.play.sim.course
    if g.gfx_on && g.gfx_course == course { return }
    if g.gfx_on {
        ve.gl3d_refprobe_live_set_quality(&g.gfx.live, 0, 0, &g.env) // the env's reflection slot back to the sky
        ve.gl3d_env_set_probe_grid(&g.env, nil)
        ve.gl3d_env_upload_uniforms(&g.env)
        ve.scene_gfx_destroy(&g.gfx)
    }
    g.gfx_on, g.gfx_course = true, course
    shooting := len(g.shot.path) > 0
    rs := g.rs
    if course == .Orbit {
        rs.gi, rs.reflections = false, false
        ve.scene_gfx_init(&g.gfx, rs, &g.env, {}, {}, shooting)
        return
    }
    lo := [3]f32{-220, RUNWAY_Y - 12, RUNWAY_Z - RUNWAY_HALF.y - 60}
    hi := [3]f32{220, RUNWAY_Y + 90, RUNWAY_Z + RUNWAY_HALF.y + 60}
    ve.scene_gfx_init(&g.gfx, rs, &g.env, lo, hi, shooting, 6, {30, RUNWAY_Y + 6, RUNWAY_Z})
    ve.scene_gfx_add_model(&g.gfx, &g.terrain, linalg.MATRIX4F32_IDENTITY)
    ve.scene_gfx_add_model(&g.gfx, &g.models[.Runway], box({0, RUNWAY_Y + 0.02, RUNWAY_Z}, {RUNWAY_HALF.x * 2, 0.05, RUNWAY_HALF.y * 2}))
    ve.scene_level_add_gi(&studio_level, &g.gfx, LEVEL_AT)
    ve.scene_gfx_build(&g.gfx)
}

// The live reflection probe's face: the course from the probe (r.camera).
draw_probe :: proc(user: rawptr) {
    g := cast(^Game)user
    draw_scene(g, false)
    if g.play.sim.course == .Valley { ve.scene_level_draw(&studio_level, g.r, &g.pbr, offset = LEVEL_AT) }
}

looks_make :: proc(g: ^Game) {
    day, _ := ve.r3d_look_by_name("clear_day")
    day.env.fog_density = 0.00022
    day.env.fog_start = 400
    day.env.fog_falloff = 0.004
    g.look[.Valley] = day
    night, _ := ve.r3d_look_by_name("neon_night")
    night.sun_direction = linalg.normalize([3]f32{-0.5, -0.45, -0.7})
    night.sun_color = {2.4, 2.3, 2.1} // the sun, unfiltered
    night.ambient = {0.01, 0.012, 0.02}
    night.env.fog_density = 0
    night.env.vol_density = 0
    night.env.ambient_sky = 0.25
    g.look[.Orbit] = night
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("flight: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok || !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    looks_make(g)
    ve.ui_init(&g.ui)
    cubes := [?]struct { mesh: Mesh, mat: ve.R3D_Material }{
        {.White, material({0.88, 0.88, 0.86}, 0.45)},
        {.Red, material({0.8, 0.1, 0.08}, 0.45)},
        {.Dark, material({0.08, 0.08, 0.09}, 0.6)},
        {.Glass, material({0.1, 0.18, 0.28}, 0.1, 0.4)},
        {.Grey, material({0.42, 0.44, 0.48}, 0.4, 0.7)},
        {.Glow, material({0.3, 0.6, 1.0}, 0.5, 0, {2, 4.5, 9})},
        {.Runway, material({0.16, 0.16, 0.17}, 0.85)},
        {.Stripe, material({0.9, 0.9, 0.85}, 0.7)},
    }
    for c in cubes { m := ve.r3d_mesh_cube(); mesh_model(&g.models[c.mesh], &m, c.mat) }
    rings := [?]struct { mesh: Mesh, mat: ve.R3D_Material }{
        {.Ring_Next, material({1, 0.7, 0.1}, 0.4, 0, {9, 5, 0.6})},
        {.Ring_Idle, material({0.2, 0.6, 1}, 0.4, 0, {0.6, 1.6, 3.2})},
        {.Ring_Done, material({0.3, 0.9, 0.4}, 0.5, 0, {0.2, 0.9, 0.3})},
        {.Ring_Finish, material({1, 0.2, 0.6}, 0.4, 0, {9, 1.5, 5})},
    }
    for c in rings { m := torus_mesh(1, 0.07); mesh_model(&g.models[c.mesh], &m, c.mat) }
    rock := ve.r3d_mesh_capsule(1, 0, 18, 8)
    mesh_model(&g.models[.Rock], &rock, material({0.36, 0.32, 0.29}, 0.92))
    star := ve.r3d_mesh_capsule(1, 0, 6, 3)
    mesh_model(&g.models[.Star], &star, material({1, 1, 1}, 1, 0, {30, 30, 34}))
    planet := ve.r3d_mesh_capsule(1, 0, 64, 32)
    mesh_model(&g.models[.Planet], &planet, material({0.16, 0.32, 0.62}, 0.7, 0, {0.02, 0.05, 0.12}))
    for k in Mesh { g.gls[k] = ve.gl3d_model_upload(&g.models[k]) }
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(62)), near_z = 0.3, far_z = 9000}
    g.chase = ve.fly_chase_default()

    shooting := len(g.shot.path) > 0
    g.play = new(Play)
    play_init(g.play, g.seed, shooting ? "" : ve.game_data_dir("voidengine", "flight"), g.shot.course) // shots never create the player's folder
    terrain_build(g, &g.play.sim.hf)
    if g.play.sim.course != .Valley { // the valley's ground is built once from its own heightfield
        tmp: Sim
        sim_init(&tmp, g.seed, .Valley)
        ve.r3d_model_destroy(&g.terrain); g.terrain = {}
        ve.gl3d_model_destroy(&g.terrain_gl)
        terrain_build(g, &tmp.hf)
        sim_destroy(&tmp)
    }
    g.shown = g.play.course
    gfx_setup(g)
    ve.scene_gfx_look(&g.gfx, g.r, &g.env, g.look[g.shown])
    if g.shot.sky_hour >= 0 || g.shot.daynight || g.shot.weather >= 0 {
        sky_init(g, g.shot.sky_hour >= 0 ? g.shot.sky_hour : 15, g.shot.weather, !shooting && g.shot.daynight)
    }
    if !shooting {
        ve.game_menu_load(&g.play.menu, &sfx.mixer, e.window)
        ve.game_menu_open(&g.play.menu, .Title)
        sound_init(e)
        return
    }
    shot_setup(g)
}

// A believable moment for a shot: a round in progress (the good pilot at
// --at seconds), or played to a real end for --result (win: the good pilot
// through the finish; lose: a pilot circling the field until the time is up).
shot_setup :: proc(g: ^Game) {
    p := g.play
    p.cam = g.shot.cam
    if g.shot.menu == int(ve.Game_Menu_Page.Title) {
        ve.game_menu_open(&p.menu, .Title)
        return
    }
    play_new_round(p)
    pl := Pilot{good = true}
    at := g.shot.at >= 0 ? g.shot.at : (p.course == .Valley ? f32(38) : f32(21))
    // the lose shot's pilot: high over the ridges, back and forth along the valley until the time is up
    lazy := ve.fly_autopilot_make(700, 50)
    lazy.use_heading = true
    ways := [2][2]f32{{valley_x(-2500), -2500}, {0, 0}}
    way := 0
    for i := 0; i < 60 * 400 && p.sim.outcome == .None; i += 1 {
        in_ := pilot_input(&pl, &p.sim)
        if g.shot.result == .Lose && !p.sim.craft.on_ground && p.sim.craft.pos.y > RUNWAY_Y + 30 && !p.sim.assist {
            cp := p.sim.craft.pos
            if linalg.length(ways[way] - cp.xz) < 300 { way = 1 - way }
            lazy.heading = math.atan2(ways[way].x - cp.x, -(ways[way].y - cp.z))
            ctl := ve.fly_autopilot(&lazy, &p.sim.craft, STEP)
            in_.pitch, in_.roll, in_.yaw = ctl.pitch, ctl.roll, ctl.yaw
            in_.throttle = clamp((ctl.throttle - p.sim.throttle) * 20, -1, 1)
        }
        sim_step(&p.sim, in_)
        p.shift += p.sim.shift
        chase_step(g, STEP)
        if g.shot.result == .None && p.sim.time >= at { break }
    }
    if g.shot.result != .None && p.sim.outcome != .None {
        ve.game_flow_finish(&p.flow, p.sim.outcome)
        result_open(p)
    }
    if g.shot.menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(g.shot.menu)) }
}

chase_step :: proc(g: ^Game, dt: f32) {
    p := g.play
    g.chase.pos -= p.shift
    g.chase.look -= p.shift
    p.shift = {}
    ve.fly_chase_update(&g.chase, &p.sim.craft, &g.cam, dt)
}

place_camera :: proc(g: ^Game, dt: f32) {
    p := g.play
    c := &p.sim.craft
    if p.flow.state == .Title {
        // the title: the craft from the front quarter, slowly circling
        a := g.time * 0.08 + 0.7
        from := c.pos + [3]f32{math.sin(a) * 18, 4, -math.cos(a) * 18}
        look_at(&g.cam, from, c.pos + [3]f32{math.cos(a) * 5, 4, math.sin(a) * 5})
        g.cam.roll = 0
        return
    }
    chase_step(g, dt)
    if p.cam == .Cockpit {
        ve.fly_cockpit_camera(c, {0, 0.75, -0.35}, &g.cam)
    }
}

look_at :: proc(cam: ^ve.R3D_Camera, from, at: [3]f32) {
    d := linalg.normalize(at - from)
    cam.position = from
    cam.yaw = math.atan2(d.x, -d.z)
    cam.pitch = math.asin(clamp(d.y, -1, 1))
}

draw :: proc(g: ^Game, mesh: Mesh, m: linalg.Matrix4f32, shadow: bool) {
    if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.gls[mesh], nil, m) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.gls[mesh], nil, m) }
}

box :: proc(center, size: [3]f32) -> linalg.Matrix4f32 {
    return linalg.matrix4_translate_f32(center) * linalg.matrix4_scale_f32(size)
}

// The aircraft (valley) or the ship (orbit), from boxes in the body frame.
draw_craft :: proc(g: ^Game, shadow: bool, cockpit: bool) {
    s := &g.play.sim
    c := &s.craft
    m := ve.r3d_trs_matrix({t = c.pos, r = c.rot, s = {1, 1, 1}})
    part :: proc(g: ^Game, m: linalg.Matrix4f32, mesh: Mesh, center, size: [3]f32, shadow: bool) { draw(g, mesh, m * box(center, size), shadow) }
    if s.course == .Orbit {
        part(g, m, .Grey, {0, 0, 0.5}, {1.8, 0.9, 7}, shadow)
        part(g, m, .Dark, {0, 0.45, -1.4}, {0.9, 0.45, 1.8}, shadow)
        for sx in ([2]f32{-1, 1}) {
            part(g, m, .White, {sx * 1.9, -0.1, 1.2}, {1.2, 0.6, 4.5}, shadow)
            part(g, m, .Red, {sx * 3.2, -0.1, 1.5}, {1.6, 0.12, 2.6}, shadow)
            if !shadow { part(g, m, .Glow, {sx * 1.9, -0.1, 3.5}, {0.8, 0.4, 0.15}, false) }
        }
        if !shadow { part(g, m, .Glow, {0, 0, 4.05}, {1.1, 0.5, 0.15}, false) }
        return
    }
    if !cockpit { part(g, m, .White, {0, 0, 0.7}, {1.1, 1.1, 6.4}, shadow) }
    part(g, m, .Red, {0, -0.1, -2.05}, {1.0, 0.9, 1.2}, shadow)
    if !cockpit { part(g, m, .Glass, {0, 0.62, -0.45}, {0.8, 0.45, 1.4}, shadow) }
    part(g, m, .White, {0, 0, 0.2}, {9.8, 0.16, 1.6}, shadow)
    for sx in ([2]f32{-1, 1}) { part(g, m, .Red, {sx * 5.2, 0, 0.2}, {0.6, 0.17, 1.6}, shadow) }
    part(g, m, .White, {0, 0.1, 4.3}, {3.8, 0.1, 0.9}, shadow)
    part(g, m, .Red, {0, 0.85, 4.5}, {0.12, 1.5, 1.1}, shadow)
    // the propeller, turning with the throttle
    spin := g.time * (8 + s.throttle * 50)
    pm := m * linalg.matrix4_translate_f32({0, -0.1, -2.68}) * linalg.matrix4_rotate_f32(spin, {0, 0, 1})
    draw(g, .Dark, pm * linalg.matrix4_scale_f32({2.0, 0.16, 0.05}), shadow)
    // the gear (fixed)
    for gp in c.af.gear {
        part(g, m, .Dark, gp + {0, 0.45, 0}, {0.1, 0.9, 0.1}, shadow)
        part(g, m, .Dark, gp + {0, 0.25, 0}, {0.2, 0.5, 0.5}, shadow)
    }
}

draw_valley :: proc(g: ^Game, shadow: bool) {
    s := &g.play.sim
    if shadow {
        ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.terrain_gl, nil, linalg.MATRIX4F32_IDENTITY)
    } else {
        ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.terrain_gl, nil, linalg.MATRIX4F32_IDENTITY)
    }
    if !shadow {
        draw(g, .Runway, box({0, RUNWAY_Y + 0.02, RUNWAY_Z}, {RUNWAY_HALF.x * 2, 0.05, RUNWAY_HALF.y * 2}), false)
        for k in 0 ..< 18 {
            z := RUNWAY_Z - RUNWAY_HALF.y + 20 + f32(k) * 40
            draw(g, .Stripe, box({0, RUNWAY_Y + 0.06, z}, {0.8, 0.02, 14}), false)
        }
        draw_rings(g)
    }
}

draw_rings :: proc(g: ^Game) {
    s := &g.play.sim
    for k in 0 ..< RINGS {
        r := &s.rings[k]
        p := local_of(&s.origin, r.world)
        axis := linalg.cross([3]f32{0, 0, 1}, r.normal)
        q := ve.R3D_QUAT_IDENTITY
        if linalg.length(axis) > 1e-5 { q = ve.r3d_quat_axis_angle(linalg.normalize(axis), math.acos(clamp(r.normal.z, -1, 1))) }
        if k < s.next { continue } // flown: gone (a passed ring right behind the chase camera would fill the view)
        mesh := Mesh.Ring_Idle
        if k == s.next { mesh = k == RINGS - 1 ? .Ring_Finish : .Ring_Next }
        sz := r.radius
        draw(g, mesh, ve.r3d_trs_matrix({t = p, r = q, s = {sz, sz, sz * 0.6}}), false)
    }
}

draw_orbit :: proc(g: ^Game, shadow: bool) {
    s := &g.play.sim
    for &rk in s.rocks {
        p := local_of(&s.origin, rk.world)
        if linalg.length(p - g.cam.position) > 8000 { continue }
        draw(g, .Rock, ve.r3d_trs_matrix({t = p, r = ve.r3d_quat_axis_angle({0.3, 1, 0.2}, f32(rk.radius)), s = {rk.radius, rk.radius * 0.8, rk.radius * 0.9}}), shadow)
    }
    if shadow { return }
    draw_rings(g)
    // the planet far below and the stars on a shell round the camera (they never get closer)
    cp := g.cam.position
    draw(g, .Planet, linalg.matrix4_translate_f32(cp + {1500, -5200, -2600}) * linalg.matrix4_scale_f32({3600, 3600, 3600}), false)
    for i in 0 ..< 260 {
        h := u32(i) * 2654435761 + 12345
        u := f32(h % 10007) / 10007 * 2 - 1
        a := f32((h >> 12) % 6283) / 1000
        sr := math.sqrt(max(1 - u * u, 0))
        d := [3]f32{sr * math.cos(a), u, sr * math.sin(a)}
        if d.y < -0.35 { continue } // the planet covers the low sky
        sc := 6 + f32(h % 7)
        draw(g, .Star, linalg.matrix4_translate_f32(cp + d * 7000) * linalg.matrix4_scale_f32({sc, sc, sc}), false)
    }
    // the station the course starts from
    st := local_of(&s.origin, ORBIT_AT + {0, -70, 260})
    draw(g, .Grey, box(st, {200, 8, 14}), false)
    draw(g, .Grey, box(st, {14, 8, 200}), false)
    draw(g, .White, box(st + {0, 0, 0}, {40, 40, 40}), false)
    for sx in ([2]f32{-1, 1}) { draw(g, .Glow, box(st + {sx * 100, 0, 0}, {6, 10, 16}), false) }
}

draw_scene :: proc(g: ^Game, shadow: bool) {
    p := g.play
    cockpit := p.cam == .Cockpit && p.flow.state == .Play
    if p.sim.course == .Valley { draw_valley(g, shadow) } else { draw_orbit(g, shadow) }
    if !(cockpit && p.sim.course == .Orbit) { draw_craft(g, shadow, cockpit) }
}

INK :: ve.UI_HUD_INK
SHADE :: ve.UI_HUD_SHADOW

draw_hud :: proc(g: ^Game) {
    ui := &g.ui
    sw, sh := f32(g.r.width), f32(g.r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    defer g.r.ui_cmds = ve.ui_end(ui)
    p := g.play
    s := &p.sim
    c := &s.craft
    key :: proc(p: ^Play, a: string) -> string { return ve.input_action_key_text(&p.controls, a) } // follows rebinding
    if p.flow.state != .Title {
        if p.cam == .Cockpit && p.flow.state == .Play { draw_cockpit(g, ui, k, sw, sh) }
        ve.ui_text_scaled(ui, 24 * k, 18 * k, TITLE, INK, 2.2 * k, SHADE)
        label := s.course == .Valley ? "Ring" : "Gate"
        ve.ui_text_scaled(ui, 24 * k, 52 * k, fmt.tprintf("%s  ·  %s %d / %d", COURSE_NAMES[s.course], label, min(s.next + 1, RINGS), RINGS), INK, 1.5 * k, SHADE)
        left := TIME_LIMIT[s.course] - s.time
        tc := left < 20 ? ve.Ui_Color{255, 120, 90, 255} : INK
        ve.ui_text_scaled(ui, 24 * k, 78 * k, fmt.tprintf("Time %.1f s  (%.0f left)", s.time, max(left, 0)), tc, 1.5 * k, SHADE)
        // the instruments, top right
        right := sw - 24 * k
        y := 18 * k
        line :: proc(ui: ^ve.Ui, right: f32, y: ^f32, k: f32, text: string, col := INK) {
            ts := ve.ui_text_size(ui, text, 1.45 * k)
            ve.ui_text_scaled(ui, right - ts.x, y^, text, col, 1.45 * k, SHADE)
            y^ += 25 * k
        }
        line(ui, right, &y, k, fmt.tprintf("Speed %.0f km/h", c.airspeed * 3.6))
        if s.course == .Valley {
            line(ui, right, &y, k, fmt.tprintf("Altitude %.0f m  (ground %.0f m below)", c.pos.y, c.agl))
            line(ui, right, &y, k, fmt.tprintf("Climb %+.1f m/s", c.vel.y))
            line(ui, right, &y, k, fmt.tprintf("Throttle %d%%%s", int(s.throttle * 100 + 0.5), s.flaps ? "  ·  flaps" : ""))
            line(ui, right, &y, k, fmt.tprintf("Alpha %.1f°  ·  %.1f g  ·  bank %.0f°", math.to_degrees(c.alpha), c.g_load, math.to_degrees(ve.fly_bank(c))))
            line(ui, right, &y, k, s.assist ? "Assist on" : "Assist off: raw airframe", s.assist ? ve.Ui_Color{150, 230, 255, 255} : ve.Ui_Color{255, 200, 120, 255})
            if c.stalled || (!c.on_ground && c.alpha > c.af.stall_alpha - math.to_radians(f32(2))) {
                msg := "STALL"
                ms := ve.ui_text_size(ui, msg, 3 * k)
                ve.ui_text_scaled(ui, (sw - ms.x) / 2, sh * 0.2, msg, ve.Ui_Color{255, 70, 60, 255}, 3 * k, SHADE)
            }
        } else {
            w := ve.fly_origin_to_world(&s.origin, c.pos)
            line(ui, right, &y, k, fmt.tprintf("Thrust %d%%%s", int(s.throttle * 100 + 0.5), s.assist ? " (speed hold)" : ""))
            line(ui, right, &y, k, fmt.tprintf("Spin %.2f rad/s", linalg.length(c.omega)))
            line(ui, right, &y, k, s.assist ? "Flight assist on" : "Flight assist off: Newtonian", s.assist ? ve.Ui_Color{150, 230, 255, 255} : ve.Ui_Color{255, 200, 120, 255})
            line(ui, right, &y, k, fmt.tprintf("World %.3f, %.3f, %.3f Mm", w.x / 1e6, w.y / 1e6, w.z / 1e6), {190, 200, 220, 230})
            line(ui, right, &y, k, fmt.tprintf("Origin moved %d times", s.origin.rebases), {190, 200, 220, 230})
        }
        draw_marker(g, ui, k, sw, sh)
        hint: string
        if s.course == .Valley {
            hint = fmt.tprintf("%s%s pitch  ·  %s%s roll  ·  %s%s rudder  ·  %s / %s throttle  ·  %s brake  ·  %s flaps  ·  %s assist  ·  %s camera",
                key(p, "pitch_down"), key(p, "pitch_up"), key(p, "roll_left"), key(p, "roll_right"), key(p, "yaw_left"), key(p, "yaw_right"),
                key(p, "throttle_up"), key(p, "throttle_down"), key(p, "brake"), key(p, "flaps"), key(p, "assist"), key(p, "camera"))
        } else {
            hint = fmt.tprintf("%s%s%s%s pitch / roll  ·  %s%s yaw  ·  %s / %s thrust  ·  %s%s%s%s strafe  ·  %s reverse  ·  %s assist  ·  %s camera",
                key(p, "pitch_down"), key(p, "roll_left"), key(p, "pitch_up"), key(p, "roll_right"), key(p, "yaw_left"), key(p, "yaw_right"),
                key(p, "throttle_up"), key(p, "throttle_down"), key(p, "lift_up"), key(p, "strafe_left"), key(p, "lift_down"), key(p, "strafe_right"),
                key(p, "brake"), key(p, "assist"), key(p, "camera"))
        }
        hs := ve.ui_text_size(ui, hint, 1.1 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 12 * k, hint, {215, 218, 225, 230}, 1.1 * k, SHADE)
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
    if p.menu.open && ve.game_menu_page(&p.menu) == .Title {
        t := fmt.tprintf("Course: %s  (%s to change)", COURSE_NAMES[p.course], key(p, "course"))
        ts := ve.ui_text_size(ui, t, 1.5 * k)
        ve.ui_text_scaled(ui, (sw - ts.x) / 2, sh - 96 * k, t, ve.Ui_Color{255, 210, 120, 255}, 1.5 * k, SHADE)
    }
}

// The next ring's marker: brackets round it on screen with its distance,
// or an arrow at the edge when it is behind or off screen.
draw_marker :: proc(g: ^Game, ui: ^ve.Ui, k, sw, sh: f32) {
    s := &g.play.sim
    if s.next >= RINGS || g.play.flow.state != .Play { return }
    r := &s.rings[s.next]
    p := local_of(&s.origin, r.world)
    dist := linalg.length(p - s.craft.pos)
    _, _, fwd := ve.r3d_camera_basis(&g.cam)
    sp, ok := ve.r3d_project_to_screen(&g.cam, p, sw, sh)
    col := ve.Ui_Color{255, 200, 80, 255}
    if ok && linalg.dot(p - g.cam.position, fwd) > 0 && sp.x > 0 && sp.x < sw && sp.y > 0 && sp.y < sh {
        b := 22 * k
        for sx in ([2]f32{-1, 1}) {
            for sy in ([2]f32{-1, 1}) {
                ve.ui_rect(ui, {sp.x + sx * b - (sx < 0 ? 0 : 10 * k), sp.y + sy * b - (sy < 0 ? 0 : 2 * k), 10 * k, 2 * k}, col)
                ve.ui_rect(ui, {sp.x + sx * b - (sx < 0 ? 0 : 2 * k), sp.y + sy * b - (sy < 0 ? 0 : 10 * k), 2 * k, 10 * k}, col)
            }
        }
        t := fmt.tprintf("%.0f m", dist)
        ts := ve.ui_text_size(ui, t, 1.2 * k)
        ve.ui_text_scaled(ui, sp.x - ts.x / 2, sp.y + b + 6 * k, t, col, 1.2 * k, SHADE)
        return
    }
    // off screen: which way to turn
    right, _, _ := ve.r3d_camera_basis(&g.cam)
    side := linalg.dot(p - g.cam.position, right) >= 0
    t := side ? fmt.tprintf("next %.0f m  >>", dist) : fmt.tprintf("<<  next %.0f m", dist)
    ts := ve.ui_text_size(ui, t, 1.5 * k)
    ve.ui_text_scaled(ui, side ? sw - ts.x - 30 * k : 30 * k, sh / 2, t, col, 1.5 * k, SHADE)
}

// The cockpit: a panel along the bottom with the gauges and a horizon line
// that banks against the aircraft.
draw_cockpit :: proc(g: ^Game, ui: ^ve.Ui, k, sw, sh: f32) {
    s := &g.play.sim
    c := &s.craft
    // the horizon: two far points at eye height either side of the heading,
    // projected like the scene, joined by a dotted line across the screen
    yaw := g.cam.yaw
    far :: f32(20000)
    a := g.cam.position + [3]f32{math.sin(yaw - 0.4), 0, -math.cos(yaw - 0.4)} * far
    b := g.cam.position + [3]f32{math.sin(yaw + 0.4), 0, -math.cos(yaw + 0.4)} * far
    pa, oka := ve.r3d_project_to_screen(&g.cam, a, sw, sh)
    pb, okb := ve.r3d_project_to_screen(&g.cam, b, sw, sh)
    if oka && okb && linalg.length(pb - pa) > 1 {
        dir := linalg.normalize(pb - pa)
        mid := (pa + pb) / 2
        for i in -60 ..= 60 {
            q := mid + dir * f32(i) * 14 * k
            if q.x < 0 || q.x > sw || q.y < 0 || q.y > sh * 0.8 { continue }
            ve.ui_rect(ui, {q.x - 3 * k, q.y - 1 * k, 6 * k, 2 * k}, {120, 255, 160, 200})
        }
    }
    // the aircraft symbol
    ve.ui_rect(ui, {sw / 2 - 60 * k, sh / 2 - 1.5 * k, 40 * k, 3 * k}, {255, 220, 90, 255})
    ve.ui_rect(ui, {sw / 2 + 20 * k, sh / 2 - 1.5 * k, 40 * k, 3 * k}, {255, 220, 90, 255})
    ve.ui_rect(ui, {sw / 2 - 3 * k, sh / 2 - 3 * k, 6 * k, 6 * k}, {255, 220, 90, 255})
    // the panel
    ph := sh * 0.2
    ve.ui_rect(ui, {0, sh - ph, sw, ph}, {18, 20, 24, 235})
    ve.ui_rect(ui, {0, sh - ph, sw, 3 * k}, {60, 64, 72, 255})
    gauges := [4]struct { name, value: string, frac: f32 }{
        {"SPEED", fmt.tprintf("%.0f km/h", c.airspeed * 3.6), c.airspeed / 80},
        {"ALT", fmt.tprintf("%.0f m", c.pos.y), c.pos.y / 400},
        {"THR", fmt.tprintf("%d%%", int(s.throttle * 100 + 0.5)), s.throttle},
        {"ALPHA", fmt.tprintf("%.1f°", math.to_degrees(c.alpha)), c.alpha / c.af.stall_alpha},
    }
    gw := sw / 4
    for gg, i in gauges {
        x := f32(i) * gw + gw * 0.15
        y := sh - ph + 20 * k
        ve.ui_text_scaled(ui, x, y, gg.name, {150, 160, 175, 255}, 1.2 * k, SHADE)
        ve.ui_text_scaled(ui, x, y + 24 * k, gg.value, INK, 1.7 * k, SHADE)
        col := i == 3 && gg.frac > 0.85 ? ve.Ui_Color{255, 80, 60, 255} : ve.Ui_Color{120, 220, 255, 255}
        ve.ui_bar(ui, {x, y + 60 * k, gw * 0.7, 10 * k}, clamp(gg.frac, 0, 1), 0, ve.Ui_Bar_Style{fill = col, back = {30, 34, 40, 220}, border = {90, 96, 108, 220}, border_px = 1})
    }
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    dt := f32(e.delta_time)
    p := g.play
    g.time += len(g.shot.path) > 0 ? 0 : dt
    if len(g.shot.path) == 0 {
        play_frame(p, &e.input, dt, &sfx.mixer, e.window)
        if p.quit { e.running = false }
        sound_step(p, dt)
        // the title shows the picked course
        if p.flow.state == .Title && p.sim.course != p.course { sim_destroy(&p.sim); sim_init(&p.sim, p.seed, p.course); g.chase.set = false }
    }
    if p.sim.course != g.shown { g.shown = p.sim.course; gfx_setup(g); g.chase.set = false }
    if len(g.shot.path) == 0 { place_camera(g, dt) } else if g.frames == 0 {
        shot_camera(g)
        if g.sky.on && p.flow.state == .Play && g.shot.result == .None { sky_shot_camera(g) }
    }
    if g.sky.on && p.sim.course == .Valley {
        shooting := len(g.shot.path) > 0
        sky_update(g, shooting ? 1.0 / 60 : dt, shooting && g.frames == 0 ? 6 : 0)
    }
    r := g.r
    if !(g.sky.on && p.sim.course == .Valley) { ve.scene_gfx_look(&g.gfx, r, &g.env, g.look[g.shown]) } // sky_update applies the sky's
    ve.gl3d_env_lights_clear(&g.env)
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, len(g.shot.path) > 0 ? 1.0 / 60 : dt)
    for cc in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, cc) { continue }
        ve.gl3d_env_shadow_begin(&g.env, cc)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[cc])
        if g.play.sim.course == .Valley { ve.scene_level_draw(&studio_level, g.r, &g.pbr, shadow = true, offset = LEVEL_AT) }
        draw_scene(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    ve.scene_gfx_capture(&g.gfx, r, &g.env, g.cam.position, draw_probe, g)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    if g.play.sim.course == .Valley { ve.scene_level_draw(&studio_level, g.r, &g.pbr, offset = LEVEL_AT) }
    draw_scene(g, false)
    if g.sky.on && p.sim.course == .Valley { sky_draw(g); sky_submit(g) }
    draw_hud(g)
    ve.gl3d_end_frame(r)
    g.frames += 1
    if len(g.shot.path) > 0 && g.frames >= 60 { // let auto exposure settle
        save_ppm(r, g.shot.path)
        e.running = false
    }
}

// The shot's camera: the chase camera as play left it, the cockpit, or the title's view.
shot_camera :: proc(g: ^Game) {
    p := g.play
    if p.flow.state == .Title {
        c := &p.sim.craft
        look_at(&g.cam, c.pos + {-13, 3.5, -15}, c.pos + {5, 4.2, -2}) // the aircraft low and to the left of the menu
        g.cam.roll = 0
        return
    }
    if p.cam == .Cockpit && p.flow.state == .Play { ve.fly_cockpit_camera(&p.sim.craft, {0, 0.75, -0.35}, &g.cam) }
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("flight: cannot write", path) }
    fmt.printfln("FLIGHT shot=%s", path)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.scene_gfx_destroy(&g.gfx)
    sky_destroy(g)
    if g.play != nil { play_destroy(g.play); free(g.play) }
    for k in Mesh { ve.gl3d_model_destroy(&g.gls[k]); ve.r3d_model_destroy(&g.models[k]) }
    ve.gl3d_model_destroy(&g.terrain_gl)
    ve.r3d_model_destroy(&g.terrain)
    ve.ui_destroy(&g.ui)
    ve.scene_level_destroy(&studio_level)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}
