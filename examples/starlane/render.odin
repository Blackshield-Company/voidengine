package starlane

// Window, cameras, drawing and HUD (gl3d: PBR, cascaded shadows, grade).
// Space: stars and dust round the camera (the dust streaks with speed), the
// planet and the sun far off in fixed directions, the stations near the
// ship (a hub with its docking slot, a ring, panels) and a beacon for each
// one too far to draw. Reads the game and changes it only through play_frame.

import "core:fmt"
import "core:slice"
import "core:time"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

INK :: ve.UI_HUD_INK
SHADE :: ve.UI_HUD_SHADOW

Mesh :: enum { White, Red, Dark, Grey, Glow, Green, Amber, Ring, Star, Planet, Sun, Mote, Beacon }

PLANET_DIR :: [3]f32{-0.42, -0.5, -0.76}

Game :: struct {
    e:       ^ve.Engine,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    look:    ve.R3D_Look,
    ui:      ve.Ui,
    models:  [Mesh]ve.R3D_Model,
    gls:     [Mesh]ve.GL3D_Model,
    cam:     ve.R3D_Camera,
    chase:   ve.Fly_Chase,
    play:    ^Play,
    seed:    u64,
    shot:    Shot,
    rs:      ve.Render_Settings, // scenes/main.vscene.json and --quality (engine render_settings.odin)
    gfx:     ve.Scene_Gfx,       // the look's tier and the auto quality governor
    frames:  int,
    frame_ms: [64]f64, // the shot frames: CPU time of game_render, for the shot line
    time:    f32,
}

run_window :: proc(width, height: i32, seed: u64, shot: Shot) {
    g := new(Game)
    defer free(g)
    g.seed, g.shot = seed, shot
    g.rs = ve.render_settings_load_args(os.args)
    // Space has no probe GI or live reflection probe: one sun, a black sky,
    // nothing to bounce, and the stations ride the floating origin hundreds
    // of km apart. The render settings still set the look and its tier.
    g.rs.gi, g.rs.reflections = false, false
    e := ve.engine_init(ve.EngineConfig{
        title = TITLE, width = width, height = height,
        target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "starlane",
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

// A torus in the XZ plane (round +Y), radius R, tube r.
torus_mesh :: proc(R, r: f32, seg := 64, sides := 10) -> (m: ve.R3D_Mesh_Data) {
    for i in 0 ..= seg {
        a := f32(i) / f32(seg) * math.TAU
        ca, sa := math.cos(a), math.sin(a)
        for j in 0 ..= sides {
            b := f32(j) / f32(sides) * math.TAU
            cb, sb := math.cos(b), math.sin(b)
            n := [3]f32{ca * cb, sb, sa * cb}
            append(&m.vertices, ve.R3D_Vertex{pos = [3]f32{ca * R, 0, sa * R} + n * r, normal = n, uv = {f32(i) / f32(seg), f32(j) / f32(sides)}})
        }
    }
    w := u32(sides + 1)
    for i in 0 ..< u32(seg) {
        for j in 0 ..< u32(sides) {
            a, b := i * w + j, (i + 1) * w + j
            append(&m.indices, a, a + 1, b, b, a + 1, b + 1)
        }
    }
    return
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("starlane: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok || !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.look, _ = ve.r3d_look_by_name("neon_night")
    g.look.sun_direction = linalg.normalize([3]f32{-0.55, -0.35, -0.75})
    g.look.sun_color = {2.6, 2.45, 2.2} // the sun, unfiltered
    g.look.ambient = {0.07, 0.075, 0.095}
    g.look.env.fog_density = 0
    g.look.env.vol_density = 0
    g.look.env.ambient_sky = 0.7
    ve.scene_gfx_init(&g.gfx, g.rs, &g.env, {}, {}, len(g.shot.path) > 0)
    ve.scene_gfx_look(&g.gfx, g.r, &g.env, g.look)
    ve.ui_init(&g.ui)
    cubes := [?]struct { mesh: Mesh, mat: ve.R3D_Material }{
        {.White, material({0.86, 0.86, 0.84}, 0.45)},
        {.Red, material({0.75, 0.16, 0.1}, 0.45)},
        {.Dark, material({0.08, 0.08, 0.1}, 0.6, 0.3)},
        {.Grey, material({0.42, 0.44, 0.48}, 0.4, 0.7)},
        {.Glow, material({0.3, 0.6, 1.0}, 0.5, 0, {2, 4.5, 9})},
        {.Green, material({0.2, 1, 0.4}, 0.5, 0, {1, 8, 2.5})},
        {.Amber, material({1, 0.7, 0.2}, 0.5, 0, {8, 4.5, 0.8})},
        {.Mote, material({0.8, 0.85, 1}, 1, 0, {1.2, 1.3, 1.6})},
    }
    for c in cubes { m := ve.r3d_mesh_cube(); mesh_model(&g.models[c.mesh], &m, c.mat) }
    ring := torus_mesh(1, 0.035)
    mesh_model(&g.models[.Ring], &ring, material({0.55, 0.57, 0.6}, 0.35, 0.8))
    star := ve.r3d_mesh_capsule(1, 0, 6, 3)
    mesh_model(&g.models[.Star], &star, material({1, 1, 1}, 1, 0, {30, 30, 34}))
    planet := ve.r3d_mesh_capsule(1, 0, 64, 32)
    mesh_model(&g.models[.Planet], &planet, material({0.55, 0.38, 0.24}, 0.8, 0, {0.03, 0.02, 0.01}))
    sun := ve.r3d_mesh_capsule(1, 0, 24, 12)
    mesh_model(&g.models[.Sun], &sun, material({1, 1, 1}, 1, 0, {60, 52, 40}))
    beacon := ve.r3d_mesh_capsule(1, 0, 12, 6)
    mesh_model(&g.models[.Beacon], &beacon, material({1, 0.7, 0.2}, 1, 0, {14, 8, 2}))
    for k in Mesh { g.gls[k] = ve.gl3d_model_upload(&g.models[k]) }
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(62)), near_z = 0.5, far_z = 9000}
    g.chase = ve.fly_chase_default()
    g.chase.distance, g.chase.height = 24, 6
    shooting := len(g.shot.path) > 0
    g.play = new(Play)
    play_init(g.play, g.seed, shooting ? "" : ve.game_data_dir("voidengine", "starlane")) // shots never create the player's folder
    if !shooting {
        ve.game_menu_load(&g.play.menu, &sfx.mixer, e.window)
        ve.game_menu_open(&g.play.menu, .Title)
        sound_init(e)
        return
    }
    shot_setup(g)
}

// A believable moment for a shot: by default the good pilot's first approach
// to Corvin Works under the docking computer (--at SECONDS stops at that time
// instead), or a round played to a real end for --result.
shot_setup :: proc(g: ^Game) {
    p := g.play
    if g.shot.menu == int(ve.Game_Menu_Page.Title) {
        ve.game_menu_open(&p.menu, .Title)
        return
    }
    play_new_round(p)
    pl := Pilot{good = g.shot.result != .Lose}
    s := &p.sim
    for i := 0; i < 60 * 60 * 30 && s.outcome == .None; i += 1 {
        sim_step(s, pilot_input(&pl, s))
        p.shift += s.shift
        chase_step(g, STEP)
        if g.shot.result != .None { continue }
        if g.shot.at >= 0 {
            if s.time >= g.shot.at { break }
        } else if s.autodock && s.nav == 1 {
            st := ve.fly_dock_check(&s.craft, station_port(s, 1))
            if st.along < 160 && st.lateral < 3 { break }
        }
    }
    if g.shot.result != .None && s.outcome != .None {
        ve.game_flow_finish(&p.flow, s.outcome)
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

look_at :: proc(cam: ^ve.R3D_Camera, from, at: [3]f32) {
    d := linalg.normalize(at - from)
    cam.position = from
    cam.yaw = math.atan2(d.x, -d.z)
    cam.pitch = math.asin(clamp(d.y, -1, 1))
    cam.roll = 0
}

place_camera :: proc(g: ^Game, dt: f32) {
    p := g.play
    s := &p.sim
    if p.flow.state == .Title || s.docked >= 0 {
        // a slow orbit of the station the ship sits in, the slot in view
        i := max(s.docked, 0)
        port := station_port(s, i)
        side := linalg.cross([3]f32{0, 1, 0}, port.normal)
        a := math.sin(g.time * 0.07) * 0.6 + (p.flow.state == .Title ? 0.5 : 0)
        from := port.pos + port.normal * (p.flow.state == .Title ? 520 : 200 + port.half.z) + side * math.sin(a) * 200 + [3]f32{0, p.flow.state == .Title ? 140 : 55, 0}
        look_at(&g.cam, from, port.pos + side * (p.flow.state == .Title ? 260 : 0))
        g.chase.set = false
        p.shift = {}
        return
    }
    chase_step(g, dt)
}

draw :: proc(g: ^Game, mesh: Mesh, m: linalg.Matrix4f32, shadow: bool) {
    if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.gls[mesh], nil, m) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.gls[mesh], nil, m) }
}

box :: proc(center, size: [3]f32) -> linalg.Matrix4f32 {
    return linalg.matrix4_translate_f32(center) * linalg.matrix4_scale_f32(size)
}

draw_ship :: proc(g: ^Game, shadow: bool) {
    s := &g.play.sim
    c := &s.craft
    m := ve.r3d_trs_matrix({t = c.pos, r = c.rot, s = {1, 1, 1}})
    part :: proc(g: ^Game, m: linalg.Matrix4f32, mesh: Mesh, center, size: [3]f32, shadow: bool) { draw(g, mesh, m * box(center, size), shadow) }
    // a hauler: a cargo spine, the cab forward, engines aft
    part(g, m, .Grey, {0, 0, 0.8}, {2.6, 2.2, 9}, shadow)
    part(g, m, .White, {0, 0.4, -4.4}, {2.2, 1.6, 2.4}, shadow)
    part(g, m, .Dark, {0, 0.85, -5.3}, {1.6, 0.6, 0.9}, shadow)
    for sx in ([2]f32{-1, 1}) {
        part(g, m, .Red, {sx * 2.3, -0.2, 1.5}, {1.3, 1.6, 5.5}, shadow)
        part(g, m, .White, {sx * 3.6, -0.3, 2.2}, {2.0, 0.18, 3.2}, shadow)
        if !shadow { part(g, m, s.cruise ? .Amber : .Glow, {sx * 2.3, -0.2, 4.3}, {0.9, 1.0, 0.2}, false) }
    }
    if !shadow { part(g, m, s.cruise ? .Amber : .Glow, {0, 0, 5.35}, {1.6, 1.4, 0.2}, false) }
}

draw_station :: proc(g: ^Game, i: int, shadow: bool) {
    s := &g.play.sim
    st := &s.stations[i]
    m := ve.r3d_trs_matrix({t = station_local(s, i), r = station_rot(st), s = {1, 1, 1}})
    part :: proc(g: ^Game, m: linalg.Matrix4f32, mesh: Mesh, center, size: [3]f32, shadow: bool) { draw(g, mesh, m * box(center, size), shadow) }
    // the hub round the slot (x -20..20, y -12..12, z 10..70)
    part(g, m, .White, {0, 0, -30}, {140, 90, 80}, shadow)
    part(g, m, .White, {-45, 0, 40}, {50, 90, 60}, shadow)
    part(g, m, .White, {45, 0, 40}, {50, 90, 60}, shadow)
    part(g, m, .Grey, {0, 28.5, 40}, {40, 33, 60}, shadow)
    part(g, m, .Grey, {0, -28.5, 40}, {40, 33, 60}, shadow)
    // the ring on its spokes, the panels, a mast
    draw(g, .Ring, m * linalg.matrix4_translate_f32({0, 0, -30}) * linalg.matrix4_scale_f32({210, 210, 210}), shadow)
    for k in 0 ..< 4 {
        a := f32(k) * math.PI / 2 + math.PI / 4
        d := [3]f32{math.cos(a), 0, math.sin(a)}
        part(g, m, .Grey, d * 140 + {0, 0, -30}, {abs(d.x) * 140 + 6, 6, abs(d.z) * 140 + 6}, shadow)
    }
    for sx in ([2]f32{-1, 1}) { part(g, m, .Dark, {sx * 190, 0, -160}, {220, 3, 70}, shadow) }
    part(g, m, .Grey, {0, 90, -30}, {8, 100, 8}, shadow)
    if shadow { return }
    // the slot's lights: green round the mouth, amber at the back wall
    for sx in ([2]f32{-1, 1}) {
        part(g, m, .Green, {sx * 21.5, 0, 70.5}, {2, 26, 2}, false)
        part(g, m, .Green, {0, sx * 13.5, 70.5}, {44, 2, 2}, false)
        for k in 0 ..< 4 { part(g, m, .Glow, {sx * 19.5, 11, 18 + f32(k) * 15}, {0.6, 0.6, 5}, false) }
    }
    part(g, m, .Amber, {0, 0, 10.4}, {36, 20, 0.6}, false)
    part(g, m, .Red, {0, 141, -30}, {4, 4, 4}, false)
    // the station's colour band
    tint := [STATIONS]Mesh{.Amber, .Glow, .Green}
    part(g, m, tint[i], {0, 46, -30}, {142, 2, 82}, false)
}

// Things at "infinity": the stars, the planet and the sun on shells round the
// camera, far stations as beacons, dust that streaks with the ship's speed.
draw_space :: proc(g: ^Game) {
    s := &g.play.sim
    cp := g.cam.position
    pd := linalg.normalize(PLANET_DIR)
    draw(g, .Planet, linalg.matrix4_translate_f32(cp + pd * 7400) * linalg.matrix4_scale_f32({2300, 2300, 2300}), false)
    sd := -linalg.normalize(g.look.sun_direction)
    draw(g, .Sun, linalg.matrix4_translate_f32(cp + sd * 8000) * linalg.matrix4_scale_f32({90, 90, 90}), false)
    for i in 0 ..< 320 {
        h := u32(i) * 2654435761 + 12345
        u := f32(h % 10007) / 10007 * 2 - 1
        a := f32((h >> 12) % 6283) / 1000
        sr := math.sqrt(max(1 - u * u, 0))
        d := [3]f32{sr * math.cos(a), u, sr * math.sin(a)}
        if linalg.dot(d, pd) > 0.93 { continue } // behind the planet
        sc := 5 + f32(h % 7)
        draw(g, .Star, linalg.matrix4_translate_f32(cp + d * 7000) * linalg.matrix4_scale_f32({sc, sc, sc}), false)
    }
    for i in 0 ..< STATIONS {
        to := station_local(s, i) - cp
        d := linalg.length(to)
        if d < 8000 { continue }
        sc := f32(i == s.nav ? 26 : 16)
        draw(g, .Beacon, linalg.matrix4_translate_f32(cp + to / d * 6000) * linalg.matrix4_scale_f32({sc, sc, sc}), false)
    }
    // dust in a 400 m box that wraps round the camera in world coordinates
    v := s.craft.vel
    speed := linalg.length(v)
    if speed < 2 { return }
    dir := v / speed
    q := quat_from_z(dir)
    stretch := clamp(speed * 0.012, 0.25, 40)
    world := s.origin.offset + [3]f64{f64(cp.x), f64(cp.y), f64(cp.z)}
    W :: 400.0
    for i in 0 ..< 160 {
        h := u64(i) * 0x9E3779B97F4A7C15 + 77
        base := [3]f64{f64(h % 4001) / 10, f64((h >> 16) % 4001) / 10, f64((h >> 32) % 4001) / 10}
        rel: [3]f32
        for k in 0 ..< 3 {
            o := math.mod(base[k] - world[k], W)
            if o < 0 { o += W }
            rel[k] = f32(o - W / 2)
        }
        if linalg.length(rel) < 6 { continue }
        draw(g, .Mote, ve.r3d_trs_matrix({t = cp + rel, r = q, s = {0.12, 0.12, stretch}}), false)
    }
}

// The rotation taking +Z to d.
quat_from_z :: proc(d: [3]f32) -> ve.R3D_Quat {
    z := [3]f32{0, 0, 1}
    axis := linalg.cross(z, d)
    l := linalg.length(axis)
    if l < 1e-5 { return linalg.dot(z, d) > 0 ? ve.R3D_QUAT_IDENTITY : ve.r3d_quat_axis_angle({0, 1, 0}, math.PI) }
    return ve.r3d_quat_axis_angle(axis / l, math.atan2(l, linalg.dot(z, d)))
}

draw_scene :: proc(g: ^Game, shadow: bool) {
    s := &g.play.sim
    for i in 0 ..< STATIONS {
        if linalg.length(station_local(s, i) - g.cam.position) < 8500 { draw_station(g, i, shadow) }
    }
    draw_ship(g, shadow)
    if !shadow { draw_space(g) }
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    t0 := time.tick_now()
    dt := f32(e.delta_time)
    p := g.play
    shooting := len(g.shot.path) > 0
    g.time += shooting ? 0 : dt
    if !shooting {
        play_frame(p, &e.input, dt, &sfx.mixer, e.window)
        if p.quit { e.running = false }
        sound_step(p, dt)
        place_camera(g, dt)
    } else if g.frames == 0 && (p.flow.state == .Title || p.sim.docked >= 0) {
        place_camera(g, 0)
    }
    r := g.r
    s := &p.sim
    ve.scene_gfx_look(&g.gfx, r, &g.env, g.look)
    ve.gl3d_env_lights_clear(&g.env)
    for i in 0 ..< STATIONS {
        port := station_port(s, i)
        if linalg.length(port.pos - g.cam.position) < 3000 {
            ve.gl3d_env_light_add(&g.env, {position = port.pos + port.normal * (port.half.z + 8), radius = 140, color = {0.6, 3.2, 1.2}})
        }
    }
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, shooting ? 1.0 / 60 : dt)
    for cc in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, cc) { continue }
        ve.gl3d_env_shadow_begin(&g.env, cc)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[cc])
        ve.scene_level_draw(&studio_level, g.r, &g.pbr, shadow = true, offset = level_at(&g.play.sim))
        draw_scene(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr, offset = level_at(&g.play.sim))
    draw_scene(g, false)
    draw_hud(g)
    ve.gl3d_end_frame(r)
    if g.frames < len(g.frame_ms) { g.frame_ms[g.frames] = time.duration_milliseconds(time.tick_since(t0)) }
    g.frames += 1
    if shooting && g.frames >= 60 { // let auto exposure settle
        save_ppm(g, r, g.shot.path)
        e.running = false
    }
}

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
        ve.ui_text_scaled(ui, 24 * k, 18 * k, TITLE, INK, 2.2 * k, SHADE)
        ve.ui_text_scaled(ui, 24 * k, 52 * k, fmt.tprintf("Credits %d / %d  ·  loan due in %.0f s", s.credits, GOAL, max(TIME_LIMIT - s.time, 0)), INK, 1.4 * k, SHADE)
        ve.ui_text_scaled(ui, 24 * k, 80 * k, "Hull", INK, 1.1 * k, SHADE)
        ve.ui_bar(ui, {80 * k, 82 * k, 200 * k, 12 * k}, s.hull / HULL)
        ve.ui_text_scaled(ui, 24 * k, 100 * k, "Fuel", INK, 1.1 * k, SHADE)
        ve.ui_bar(ui, {80 * k, 102 * k, 200 * k, 12 * k}, s.fuel / TANK, style = ve.UI_BAR_STAMINA)
        hold := strings.builder_make(context.temp_allocator)
        fmt.sbprintf(&hold, "Hold %d / %d", cargo(s), CAPACITY)
        for g_, i in GOOD_NAMES { if n := ve.inventory_count(&s.hold, g_); n > 0 { fmt.sbprintf(&hold, "  ·  %s %d", GOOD_NAMES[i], n) } }
        ve.ui_text_scaled(ui, 24 * k, 122 * k, strings.to_string(hold), INK, 1.2 * k, SHADE)
        if p.result.open || p.menu.open {
        } else if s.docked >= 0 {
            draw_market(g, ui, k, sw, sh)
        } else {
            draw_flight_hud(g, ui, k, sw, sh)
        }
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
    if p.menu.open && ve.game_menu_page(&p.menu) == .Title {
        t := fmt.tprintf("Haul goods between three stations and pay off the ship: %d credits", GOAL)
        ts := ve.ui_text_size(ui, t, 1.4 * k)
        ve.ui_text_scaled(ui, (sw - ts.x) / 2, sh - 96 * k, t, ve.Ui_Color{255, 210, 120, 255}, 1.4 * k, SHADE)
    }
    _ = c
}

draw_flight_hud :: proc(g: ^Game, ui: ^ve.Ui, k, sw, sh: f32) {
    p := g.play
    s := &p.sim
    c := &s.craft
    key :: proc(p: ^Play, a: string) -> string { return ve.input_action_key_text(&p.controls, a) }
    // speed and the drive, top right
    right := sw - 24 * k
    line :: proc(ui: ^ve.Ui, right: f32, y: ^f32, k: f32, text: string, col := INK, scale: f32 = 1.3) {
        ts := ve.ui_text_size(ui, text, scale * k)
        ve.ui_text_scaled(ui, right - ts.x, y^, text, col, scale * k, SHADE)
        y^ += 24 * k
    }
    y := 18 * k
    speed := linalg.length(c.vel)
    line(ui, right, &y, k, speed > 1000 ? fmt.tprintf("%.2f km/s", speed / 1000) : fmt.tprintf("%.0f m/s", speed), INK, 1.8)
    _, near := nearest_station(s)
    drive := "Cruise ready"
    col := ve.Ui_Color{150, 240, 150, 255}
    switch {
    case s.cruise: drive, col = "CRUISE", ve.Ui_Color{255, 200, 90, 255}
    case near < MASS_LOCK: drive, col = "Mass locked", ve.Ui_Color{190, 190, 200, 230}
    case s.fuel <= 0: drive, col = "No fuel", ve.Ui_Color{255, 120, 110, 255}
    }
    line(ui, right, &y, k, fmt.tprintf("%s (%s)", drive, key(p, "cruise")), col)
    target := station_local(s, s.nav)
    d := linalg.length(target - c.pos)
    line(ui, right, &y, k, fmt.tprintf("Nav: %s  %s  (%s)", s.stations[s.nav].name, d > 1000 ? fmt.tprintf("%.1f km", d / 1000) : fmt.tprintf("%.0f m", d), key(p, "nav")))
    wants := s.stations[s.nav].wants
    line(ui, right, &y, k, fmt.tprintf("makes %s, wants %s", GOOD_NAMES[s.stations[s.nav].makes], GOOD_NAMES[wants]), {200, 205, 215, 230}, 1.1)
    if s.autodock {
        line(ui, right, &y, k, fmt.tprintf("Docking computer on (%s)", key(p, "autodock")), {120, 220, 255, 255})
    } else if d < DOCK_RANGE && !s.cruise {
        line(ui, right, &y, k, fmt.tprintf("%s: docking computer", key(p, "autodock")), {200, 205, 215, 230})
    }
    // the nav marker
    if sp, ok := ve.r3d_project_to_screen(&g.cam, target, sw, sh); ok {
        ui_frame(ui, {sp.x - 14 * k, sp.y - 14 * k, 28 * k, 28 * k}, {255, 200, 90, 230}, 2 * k)
        ve.ui_text_scaled(ui, sp.x + 18 * k, sp.y - 8 * k, s.stations[s.nav].name, {255, 210, 120, 230}, 1.1 * k, SHADE)
    }
    // the slot when close
    if d < 2500 {
        st := ve.fly_dock_check(c, station_port(s, s.nav))
        ok_col :: proc(b: bool) -> ve.Ui_Color { return b ? ve.Ui_Color{150, 240, 150, 255} : ve.Ui_Color{255, 170, 120, 255} }
        t := fmt.tprintf("Slot: %.0f m out  ·  %.0f m off axis  ·  %.1f m/s", max(st.along, 0), st.lateral, st.speed)
        ts := ve.ui_text_size(ui, t, 1.4 * k)
        ve.ui_text_scaled(ui, (sw - ts.x) / 2, sh * 0.72, t, ok_col(st.lateral < 8 && st.slow), 1.4 * k, SHADE)
        t2 := fmt.tprintf("nose %s  ·  under %.0f m/s inside the slot docks", st.aligned ? "aligned" : "off", 6.0)
        ts2 := ve.ui_text_size(ui, t2, 1.1 * k)
        ve.ui_text_scaled(ui, (sw - ts2.x) / 2, sh * 0.72 + 26 * k, t2, ok_col(st.aligned), 1.1 * k, SHADE)
    }
    hint := fmt.tprintf("%s%s thrust  ·  %s%s strafe  ·  %s%s lift  ·  arrows pitch / yaw  ·  %s%s roll",
        key(p, "thrust_forward"), key(p, "thrust_back"), key(p, "strafe_left"), key(p, "strafe_right"), key(p, "lift_up"), key(p, "lift_down"), key(p, "roll_left"), key(p, "roll_right"))
    hs := ve.ui_text_size(ui, hint, 1.1 * k)
    ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 12 * k, hint, {215, 218, 225, 230}, 1.1 * k, SHADE)
}

ui_frame :: proc(ui: ^ve.Ui, r: ve.Ui_Rect, c: ve.Ui_Color, w: f32) {
    ve.ui_rect(ui, {r.x, r.y, r.w, w}, c)
    ve.ui_rect(ui, {r.x, r.y + r.h - w, r.w, w}, c)
    ve.ui_rect(ui, {r.x, r.y, w, r.h}, c)
    ve.ui_rect(ui, {r.x + r.w - w, r.y, w, r.h}, c)
}

draw_market :: proc(g: ^Game, ui: ^ve.Ui, k, sw, sh: f32) {
    p := g.play
    s := &p.sim
    key :: proc(p: ^Play, a: string) -> string { return ve.input_action_key_text(&p.controls, a) }
    here := &s.stations[s.docked]
    m := &here.market
    pw, ph := 560 * k, 300 * k
    x, y := sw - pw - 24 * k, 150 * k
    ve.ui_rect(ui, {x, y, pw, ph}, {12, 14, 22, 215})
    ui_frame(ui, {x, y, pw, ph}, {120, 140, 170, 200}, 2 * k)
    ve.ui_text_scaled(ui, x + 18 * k, y + 14 * k, fmt.tprintf("Docked at %s", here.name), INK, 1.6 * k, SHADE)
    cols := [?]f32{18, 170, 240, 310, 390, 450} // good, buy, sell, stock, hold, note
    heads := [?]string{"good", "buy", "sell", "stock", "hold", ""}
    for h, i in heads { ve.ui_text_scaled(ui, x + cols[i] * k, y + 46 * k, h, {180, 185, 200, 230}, 1.2 * k, SHADE) }
    goods := [?]string{"good_1", "good_2", "good_3"}
    for gi in 0 ..< GOODS {
        ry := y + (76 + f32(gi) * 30) * k
        if gi == s.sel { ve.ui_rect(ui, {x + 10 * k, ry - 4 * k, pw - 20 * k, 28 * k}, {60, 80, 120, 160}) }
        note := ""
        if gi == here.makes { note = "cheap here" } else if gi == here.wants { note = "wanted here" }
        col := gi == s.sel ? INK : ve.Ui_Color{210, 214, 222, 235}
        cells := [?]string{
            fmt.tprintf("%s  %s", key(p, goods[gi]), GOOD_NAMES[gi]),
            fmt.tprint(ve.trade_ask(m, gi)), fmt.tprint(ve.trade_bid(m, gi)), fmt.tprint(m.goods[gi].stock),
            fmt.tprint(ve.inventory_count(&s.hold, GOOD_NAMES[gi])), note,
        }
        for c, i in cells { ve.ui_text_scaled(ui, x + cols[i] * k, ry, c, i == 5 ? ve.Ui_Color{255, 210, 120, 230} : col, 1.25 * k, SHADE) }
    }
    ve.ui_text_scaled(ui, x + 18 * k, y + 178 * k, fmt.tprintf("Fuel %.0f / %.0f  ·  %d credits a unit", s.fuel, TANK, FUEL_PRICE), INK, 1.2 * k, SHADE)
    keys := fmt.tprintf("%s buy 5  ·  %s sell 5  ·  %s refuel  ·  %s undock", key(p, "buy"), key(p, "sell"), key(p, "refuel"), key(p, "undock"))
    ve.ui_text_scaled(ui, x + 18 * k, y + 214 * k, keys, {255, 210, 120, 255}, 1.25 * k, SHADE)
    ve.ui_text_scaled(ui, x + 18 * k, y + 246 * k, fmt.tprintf("Next: %s (%s to change)", s.stations[s.nav].name, key(p, "nav")), {200, 205, 215, 230}, 1.15 * k, SHADE)
}

save_ppm :: proc(g: ^Game, r: ^ve.GL3D_Renderer, path: string) {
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("starlane: cannot write", path) }
    fmt.printfln("STARLANE shot=%s", path)
    frame_line(g)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.scene_gfx_destroy(&g.gfx)
    if g.play != nil { play_destroy(g.play); free(g.play) }
    for k in Mesh { ve.gl3d_model_destroy(&g.gls[k]); ve.r3d_model_destroy(&g.models[k]) }
    ve.ui_destroy(&g.ui)
    ve.scene_level_destroy(&studio_level)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}

// frame_line prints the CPU time of the shot frames (frame 0, which builds the first cells, apart).
frame_line :: proc(g: ^Game) {
    n := min(g.frames, len(g.frame_ms))
    if n < 2 { return }
    v := make([]f64, n - 1, context.temp_allocator)
    copy(v, g.frame_ms[1:n])
    slice.sort(v)
    fmt.printfln("STARLANE frames=%d first_ms=%.2f frame_ms p50=%.2f p95=%.2f max=%.2f", n, g.frame_ms[0], v[len(v) / 2], v[len(v) * 95 / 100], v[len(v) - 1])
}
