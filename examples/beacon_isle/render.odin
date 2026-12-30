package beacon_isle

// Window, camera, drawing and HUD: the block island through gl3d_voxel (a
// greedy mesh per chunk, remeshed on the job pool when an edit dirties it),
// the sea through gl3d_water, the sky from the game clock (dawn, day, dusk,
// night), lamps and the beacon as point lights, the hero, the block under
// the crosshair outlined. Reads the game and changes it only through
// play_frame.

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

Mesh :: enum { Hero, Edge, Beam }

Game :: struct {
    e:       ^ve.Engine,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    ui:      ve.Ui,
    gv:      ve.GL3D_Voxels,
    gwt:     ve.GL3D_Water,
    ww:      ve.Water_World,
    jobs:    ve.Job_System,
    base:    ve.R3D_Look,
    models:  [Mesh]ve.R3D_Model,
    gls:     [Mesh]ve.GL3D_Model,
    cam:     ve.R3D_Camera,
    cam_pos: [3]f32,
    cam_set: bool,
    play:    ^Play,
    round_seen: int,
    seed:    u64,
    shot:    Shot,
    rs:      ve.Render_Settings, // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
    gfx:     ve.Scene_Gfx,       // probe GI over the island, the live reflection probe, auto quality (gfx.odin)
    gfx_round: int,              // the round gfx was set up for (-1: none)
    gfx_since: f32,              // seconds since the GI mesh was gathered
    gfx_dirty: [dynamic][3]i32,  // chunks remeshed since
    gfx_gather_ms: f64,          // the round start face gather
    gfx_edit_ms:   f64,          // the last edit requery and rebuild
    gfx_box_tris: [][dynamic]ve.R3D_Tri, // the GI faces per query box (gfx.odin)
    orbit:   bool,     // the edit view: a wide orbit round what the pilot built
    orbit_at: [3]f32,
    frames:  int,
    frame_ms: [64]f64, // the shot frames: CPU time of game_render, for the shot line
    time:    f32,
}

run_window :: proc(width, height: i32, seed: u64, shot: Shot) {
    g := new(Game)
    defer free(g)
    g.seed, g.shot = seed, shot
    g.rs = ve.render_settings_load_args(os.args)
    g.gfx_round = -1
    e := ve.engine_init(ve.EngineConfig{
        title = TITLE, width = width, height = height,
        target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "beacon_isle",
    })
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

Part :: struct { color: [3]f32, rough: f32, center, size: [3]f32, glow: [3]f32 }

boxes_model :: proc(m: ^ve.R3D_Model, parts: []Part) {
    for p in parts {
        mt := ve.r3d_default_material()
        mt.base_color = {p.color.r, p.color.g, p.color.b, 1}
        mt.roughness = p.rough
        mt.emissive = p.glow
        append(&m.materials, mt)
        c := ve.r3d_mesh_cube()
        for &v in c.vertices { v.pos = v.pos * p.size + p.center }
        ve.r3d_model_add_mesh(m, "part", &c, len(m.materials) - 1)
        ve.r3d_mesh_data_destroy(&c)
    }
}

models_make :: proc(g: ^Game) {
    hero := [?]Part{
        {{0.20, 0.42, 0.62}, 0.7, {0, 1.12, 0}, {0.56, 0.72, 0.32}, {}},
        {{0.25, 0.2, 0.15}, 0.8, {0, 0.74, 0}, {0.58, 0.12, 0.34}, {}},
        {{0.86, 0.68, 0.52}, 0.6, {0, 1.68, 0}, {0.32, 0.34, 0.32}, {}},
        {{0.22, 0.2, 0.2}, 0.8, {-0.14, 0.36, 0}, {0.2, 0.74, 0.24}, {}},
        {{0.22, 0.2, 0.2}, 0.8, {0.14, 0.36, 0}, {0.2, 0.74, 0.24}, {}},
        {{0.18, 0.36, 0.55}, 0.7, {-0.38, 1.1, 0}, {0.16, 0.62, 0.18}, {}},
        {{0.5, 0.5, 0.55}, 0.4, {0.38, 1.0, -0.3}, {0.12, 0.12, 0.7}, {}}, // a pick, held forward
        {{1, 0.8, 0.3}, 0.5, {0, 1.85, -0.1}, {0.36, 0.08, 0.3}, {2, 1.6, 0.6}}, // a head lamp
    }
    boxes_model(&g.models[.Hero], hero[:])
    edge := [?]Part{{{0.05, 0.05, 0.05}, 0.9, {0, 0, 0}, {1, 1, 1}, {}}}
    boxes_model(&g.models[.Edge], edge[:])
    beam := [?]Part{{{0.7, 0.9, 1}, 0.5, {0, 40, 0}, {0.5, 80, 0.5}, {6, 10, 16}}}
    boxes_model(&g.models[.Beam], beam[:])
    for k in Mesh { g.gls[k] = ve.gl3d_model_upload(&g.models[k]) }
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("beacon_isle: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok || !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.base, _ = ve.r3d_look_by_name("clear_day")
    g.base.env.fog_density = 0.0016
    g.base.exposure *= 0.8
    g.base.saturation = max(g.base.saturation, 1) * 1.2
    g.base.env.fog_start = 40
    ve.ui_init(&g.ui)
    models_make(g)
    ve.jobs_init(&g.jobs, 2)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(65)), near_z = 0.1, far_z = 1200}
    shooting := len(g.shot.path) > 0
    g.play = new(Play)
    play_init(g.play, g.seed, shooting ? "" : ve.game_data_dir("voidengine", "beacon_isle")) // shots never create the player's folder
    if !ve.gl3d_voxels_init(&g.gv, &g.play.sim.vw) { fmt.eprintln("beacon_isle: voxel view init failed"); os.exit(1) }
    if !ve.gl3d_water_init(&g.gwt) { fmt.eprintln("beacon_isle: water init failed"); os.exit(1) }
    ve.water_add_ocean(&g.ww, SEA - 0.15)
    g.ww.bodies[0].tint = {0.02, 0.12, 0.16}
    g.round_seen = g.play.rounds
    if !shooting {
        ve.game_menu_load(&g.play.menu, &sfx.mixer, e.window)
        ve.game_menu_open(&g.play.menu, .Title)
        sound_init(e)
        return
    }
    shot_setup(g)
}

// A believable moment for a shot: by default the good pilot digging its first
// crystal out (--at SECONDS stops at that time instead), a round played to a
// real end for --result, the built pillar and the dug pits seen from outside
// for --view edit.
shot_setup :: proc(g: ^Game) {
    p := g.play
    if g.shot.menu == int(ve.Game_Menu_Page.Title) {
        ve.game_menu_open(&p.menu, .Title)
        return
    }
    play_new_round(p)
    g.round_seen = p.rounds
    pl := Pilot{good = g.shot.result != .Lose}
    s := &p.sim
    edit := g.shot.view == "edit"
    for i := 0; i < 60 * 60 * 15 && s.outcome == .None; i += 1 {
        sim_step(s, pilot_input(&pl, s))
        if g.shot.result != .None { continue }
        if edit {
            continue // played to the lit beacon; no result screen
        }
        if g.shot.at >= 0 { if s.time >= g.shot.at { break } } else if s.dug >= 3 && s.digging { break }
    }
    if g.shot.result != .None && s.outcome != .None {
        if s.outcome == .Win && (p.best == 0 || s.time < p.best) { p.best = s.time }
        ve.game_flow_finish(&p.flow, s.outcome)
        result_open(p)
    }
    if edit {
        g.orbit = true
        g.orbit_at = s.kcc.pos + {0, -6, 0}
    }
    if g.shot.menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(g.shot.menu)) }
}

look_at :: proc(cam: ^ve.R3D_Camera, from, at: [3]f32) {
    d := linalg.normalize(at - from)
    cam.position = from
    cam.yaw = math.atan2(d.x, -d.z)
    cam.pitch = math.asin(clamp(d.y, -1, 1))
}

place_camera :: proc(g: ^Game, dt: f32) {
    s := &g.play.sim
    if g.play.flow.state == .Title {
        a := g.time * 0.04 + 0.6
        from := [3]f32{math.sin(a) * 58, 42, math.cos(a) * 58}
        look_at(&g.cam, from, {0, 14, 0})
        g.cam_set = false
        return
    }
    if g.orbit {
        a := f32(0.7)
        from := g.orbit_at + {math.sin(a) * 15, 9, math.cos(a) * 15}
        look_at(&g.cam, from, g.orbit_at + {0, -3, 0})
        return
    }
    // over the shoulder: behind, above and a little right of the eye, pulled in where blocks are in the way
    eye := eye_of(s)
    fwd := look_dir(s.yaw, 0)
    right := [3]f32{math.cos(s.yaw), 0, -math.sin(s.yaw)}
    back := -fwd * 4.2 + right * 0.7 + {0, 1.7, 0}
    dist := linalg.length(back)
    dir := back / dist
    if h := ve.vox_raycast(&s.vw, eye, dir, dist + 0.3); h.hit { dist = max(h.t - 0.3, 0.4) }
    want := eye + dir * dist
    at := eye + look_dir(s.yaw, clamp(s.pitch, -0.75, 0.6)) * 5
    if dist < 1.2 {
        // boxed in (down a shaft, in a tunnel): look down on the hero from above instead
        up := f32(12)
        if h := ve.vox_raycast(&s.vw, eye, {0.02, 1, 0.03}, up + 0.3); h.hit { up = max(h.t - 0.3, 0.8) }
        want = eye + {0.05, up, 0.08}
        at = s.kcc.pos
    }
    if !g.cam_set || dt <= 0 { g.cam_pos = want; g.cam_set = true }
    g.cam_pos = linalg.lerp(g.cam_pos, want, 1 - math.exp(-dt * 14))
    look_at(&g.cam, g.cam_pos, at)
}

model_at :: proc(pos: [3]f32, yaw: f32, scale: f32 = 1) -> linalg.Matrix4f32 {
    return linalg.matrix4_translate_f32(pos) * linalg.matrix4_rotate_f32(yaw, {0, 1, 0}) * linalg.matrix4_scale_f32({scale, scale, scale})
}

draw_actors :: proc(g: ^Game, shadow: bool) {
    s := &g.play.sim
    if g.play.flow.state == .Title { return }
    draw :: proc(g: ^Game, mesh: Mesh, m: linalg.Matrix4f32, shadow: bool) {
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.gls[mesh], nil, m) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.gls[mesh], nil, m) }
    }
    m := model_at(s.kcc.pos, s.yaw)
    if s.digging { m = m * linalg.matrix4_rotate_f32(math.sin(s.time * 18) * 0.12, {1, 0, 0}) }
    draw(g, .Hero, m, shadow)
    if s.lit && !shadow { draw(g, .Beam, linalg.matrix4_translate_f32(ve.vox_voxel_pos(&s.vw, s.beacon) + {0.5, 1, 0.5}), false) }
    // the block under the crosshair: its twelve edges
    if shadow || !s.target.hit || g.orbit { return }
    lo := ve.vox_voxel_pos(&s.vw, s.target.voxel)
    t := f32(0.035)
    for axis in 0 ..< 3 {
        for k in 0 ..< 4 {
            c := lo + 0.5
            sz := [3]f32{t, t, t}
            sz[axis] = 1 + t
            a, b := (axis + 1) % 3, (axis + 2) % 3
            c[a] = lo[a] + f32(k & 1)
            c[b] = lo[b] + f32(k >> 1)
            draw(g, .Edge, linalg.matrix4_translate_f32(c) * linalg.matrix4_scale_f32(sz), false)
        }
    }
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
    }
    s := &p.sim
    if p.rounds != g.round_seen { ve.gl3d_voxels_forget(&g.gv); g.cam_set = false; g.round_seen = p.rounds }
    r := g.r
    focus := p.flow.state == .Title ? [3]f32{0, 14, 0} : s.kcc.pos
    if p.flow.state != .Play { ve.vox_world_update(&s.vw, focus) }
    ve.vox_world_remesh(&s.vw, &g.jobs)
    ve.gl3d_voxels_sync(&g.gv, &s.vw)
    if g.gfx_round != p.rounds { gfx_round(g, shooting) } else { gfx_edits(g, shooting ? 1.0 / 60 : dt) }
    ve.water_step(&g.ww, shooting ? 1.0 / 60 : dt)
    place_camera(g, shooting ? 0 : dt)
    clock := s.clock
    if p.flow.state == .Title { ve.env_clock_set(&clock, 0, 17.2) }
    sky := ve.env_sky(clock)
    ve.scene_gfx_look(&g.gfx, r, &g.env, ve.env_look_apply(g.base, sky, ve.Weather_Mix{cloud = 0.25, weight = 1, wind = 0.3, wind_dir = 0.6}))
    aspect := f32(r.width) / f32(r.height)
    ve.gl3d_env_lights_clear(&g.env)
    if p.flow.state != .Title {
        // the nearest lamps, then the beacon
        Near :: struct { d: f32, v: [3]i32 }
        near := make([dynamic]Near, 0, len(s.lamps), context.temp_allocator)
        for l in s.lamps { append(&near, Near{linalg.length(ve.vox_voxel_pos(&s.vw, l) - g.cam.position), l}) }
        slice.sort_by(near[:], proc(a, b: Near) -> bool { return a.d < b.d })
        for n, i in near {
            if i >= 6 { break }
            c := ve.vox_voxel_pos(&s.vw, n.v) + 0.5
            beacon := block_at(s, n.v) == .Beacon
            ve.gl3d_env_light_add(&g.env, {position = c, radius = beacon ? 30 : LAMP_R + 2, color = beacon ? [3]f32{3, 5, 8} : [3]f32{3.2, 2.4, 1.2}})
        }
        if is_night(s.clock.hour) { ve.gl3d_env_light_add(&g.env, {position = eye_of(s) + {0, 0.4, 0}, radius = 5, color = {0.8, 0.7, 0.5}}) }
    }
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, shooting ? 1.0 / 60 : dt)
    for cc in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, cc) { continue }
        ve.gl3d_env_shadow_begin(&g.env, cc)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[cc])
        ve.scene_level_draw(&studio_level, g.r, &g.pbr, shadow = true, offset = g.play.sim.level.offset)
        ve.gl3d_voxels_draw_shadow(r, &g.gv, &s.vw, &g.pbr, g.env.csm.light_vp[cc], g.cam.position)
        draw_actors(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    ve.scene_gfx_capture(&g.gfx, r, &g.env, g.cam.position, draw_probe, g)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr, offset = g.play.sim.level.offset)
    ve.gl3d_voxels_draw(r, &g.gv, &s.vw, &g.pbr, &g.cam, aspect)
    draw_actors(g, false)
    ve.gl3d_water_draw(r, &g.gwt, &g.ww, &g.env)
    if g.cam.position.y < SEA - 0.15 { ve.gl3d_water_underwater(r, &g.gwt, &g.ww, 0, SEA - 0.15 - g.cam.position.y) }
    draw_hud(g)
    ve.gl3d_end_frame(r)
    if g.frames < len(g.frame_ms) { g.frame_ms[g.frames] = time.duration_milliseconds(time.tick_since(t0)) }
    g.frames += 1
    if shooting && g.frames >= 60 {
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
    key :: proc(p: ^Play, a: string) -> string { return ve.input_action_key_text(&p.controls, a) }
    if p.flow.state != .Title && !p.result.open && !g.orbit {
        hour := s.clock.hour
        ve.ui_text_scaled(ui, 24 * k, 18 * k, TITLE, INK, 2.2 * k, SHADE)
        night := is_night(hour)
        tcol := night ? ve.Ui_Color{170, 190, 255, 255} : INK
        ve.ui_text_scaled(ui, 24 * k, 52 * k, fmt.tprintf("Day %d  %02d:%02d%s", s.clock.day + 1, int(hour), int((hour - f32(int(hour))) * 60),
            night ? (lamp_near(s, s.kcc.pos, LAMP_R) ? "  ·  night, by a lamp" : "  ·  night: the cold bites") : ""), tcol, 1.4 * k, SHADE)
        ve.ui_text_scaled(ui, 24 * k, 80 * k, "Health", INK, 1.1 * k, SHADE)
        ve.ui_bar(ui, {90 * k, 82 * k, 200 * k, 12 * k}, s.hp / HP_MAX)
        feet := ve.vox_voxel_at(&s.vw, s.kcc.pos + {0, 0.02, 0})
        ve.ui_text_scaled(ui, 24 * k, 104 * k, fmt.tprintf("Height %d / %d  ·  crystal %d", feet.y, BEACON_Y, s.bag[.Crystal]), {150, 220, 255, 240}, 1.2 * k, SHADE)
        // the hotbar, bottom centre
        slot_w := 92 * k
        x0 := (sw - slot_w * 5) / 2
        y0 := sh - 96 * k
        for b, i in HOTBAR {
            x := x0 + f32(i) * slot_w
            sel := i == s.slot
            ve.ui_rect(ui, {x + 3 * k, y0, slot_w - 6 * k, 52 * k}, sel ? ve.Ui_Color{255, 220, 120, 200} : ve.Ui_Color{20, 24, 30, 170})
            c := BLOCKS[b].color
            ve.ui_rect(ui, {x + 10 * k, y0 + 8 * k, 22 * k, 22 * k}, {u8(c.r * 255), u8(c.g * 255), u8(c.b * 255), 255})
            ve.ui_text_scaled(ui, x + 38 * k, y0 + 10 * k, fmt.tprintf("%d", s.bag[b]), sel ? ve.Ui_Color{20, 20, 20, 255} : INK, 1.4 * k)
            ve.ui_text_scaled(ui, x + 10 * k, y0 + 34 * k, fmt.tprintf("%d %s", i + 1, BLOCKS[b].name), sel ? ve.Ui_Color{30, 30, 30, 255} : ve.Ui_Color{200, 205, 215, 230}, 0.9 * k)
        }
        // the crosshair at the target block's face, the dig progress, the target's name
        if s.target.hit {
            pt := eye_of(s) + look_dir(s.yaw, s.pitch) * s.target.t
            if sp, ok := ve.r3d_project_to_screen(&g.cam, pt, sw, sh); ok {
                ve.ui_rect(ui, {sp.x - 7 * k, sp.y - 1 * k, 14 * k, 2 * k}, INK)
                ve.ui_rect(ui, {sp.x - 1 * k, sp.y - 7 * k, 2 * k, 14 * k}, INK)
                b := Block(s.target.block)
                name := BLOCKS[b].name
                if BLOCKS[b].hardness >= 50 { name = fmt.tprintf("%s (too hard)", name) }
                ts := ve.ui_text_size(ui, name, 1.1 * k)
                ve.ui_text_scaled(ui, sp.x - ts.x / 2, sp.y + 12 * k, name, INK, 1.1 * k, SHADE)
                if s.digging && BLOCKS[b].hardness > 0 {
                    ve.ui_bar(ui, {sp.x - 40 * k, sp.y + 32 * k, 80 * k, 8 * k}, min(s.dig_t / BLOCKS[b].hardness, 1))
                }
            }
        }
        goal := s.bag[.Crystal] == 0 ? "Dig crystal out of the ground" : fmt.tprintf("Build up to height %d and place a crystal: the beacon lights", BEACON_Y)
        gs := ve.ui_text_size(ui, goal, 1.3 * k)
        ve.ui_text_scaled(ui, sw - gs.x - 24 * k, 18 * k, goal, {255, 230, 160, 255}, 1.3 * k, SHADE)
        hint := fmt.tprintf("%s%s%s%s move  ·  %s%s turn  ·  %s jump  ·  %s dig  ·  %s place  ·  %s / 1-5 block",
            key(p, "move_forward"), key(p, "move_left"), key(p, "move_back"), key(p, "move_right"), key(p, "look_left"), key(p, "look_right"),
            key(p, "jump"), key(p, "dig"), key(p, "place"), key(p, "slot_next"))
        hs := ve.ui_text_size(ui, hint, 1.0 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 12 * k, hint, {215, 218, 225, 230}, 1.0 * k, SHADE)
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
    if p.menu.open && ve.game_menu_page(&p.menu) == .Title {
        t := p.best > 0 ? fmt.tprintf("Fastest beacon this session: %.0f s", p.best) : "Dig crystal, build high, light the beacon before the cold takes you"
        ts := ve.ui_text_size(ui, t, 1.4 * k)
        ve.ui_text_scaled(ui, (sw - ts.x) / 2, sh - 96 * k, t, ve.Ui_Color{255, 210, 120, 255}, 1.4 * k, SHADE)
    }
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("beacon_isle: cannot write", path) }
    fmt.printfln("BEACON shot=%s", path)
    frame_line(g)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.scene_gfx_destroy(&g.gfx)
    delete(g.gfx_dirty)
    for &bt in g.gfx_box_tris { delete(bt) }
    delete(g.gfx_box_tris)
    ve.gl3d_water_destroy(&g.gwt)
    ve.water_destroy(&g.ww)
    ve.gl3d_voxels_destroy(&g.gv)
    if g.play != nil { play_destroy(g.play); free(g.play) }
    ve.jobs_destroy(&g.jobs)
    for k in Mesh { ve.gl3d_model_destroy(&g.gls[k]); ve.r3d_model_destroy(&g.models[k]) }
    ve.ui_destroy(&g.ui)
    ve.scene_level_destroy(&studio_level)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}

// frame_line prints the CPU time of the shot frames (frame 0, which meshes and uploads the first chunks, apart).
frame_line :: proc(g: ^Game) {
    n := min(g.frames, len(g.frame_ms))
    if n < 2 { return }
    v := make([]f64, n - 1, context.temp_allocator)
    copy(v, g.frame_ms[1:n])
    slice.sort(v)
    st := &g.play.sim.vw.stats
    fmt.printfln("BEACON frames=%d first_ms=%.2f frame_ms p50=%.2f p95=%.2f max=%.2f chunks=%d tris=%d gpu_chunks=%d uploads=%d",
        n, g.frame_ms[0], v[len(v) / 2], v[len(v) * 95 / 100], v[len(v) - 1], st.chunks, st.tris, g.gv.stats.chunks, g.gv.stats.uploads_total)
    fmt.printfln("%s gi_tris=%d gather_ms=%.1f edit_ms=%.1f", ve.scene_gfx_readout(&g.gfx), len(g.gfx.mesh.tris), g.gfx_gather_ms, g.gfx_edit_ms)
}
