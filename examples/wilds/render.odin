package wilds

// Window, cameras, drawing and HUD: the streamed island through gl3d_world
// (terrain cells with LOD, props full near and as impostors far), the sea
// through gl3d_water, the hero, the raiders, the horse and the beacons as
// PBR models under cascaded shadows. Reads the game (game.odin, menus.odin)
// and changes it only through play_frame with the frame's input.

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

Mesh :: enum { Hero, Raider, Raider_Hit, Horse, Beacon_Stone, Beacon_Fire, Beacon_Cold, Tent, Crate }

Game :: struct {
    e:       ^ve.Engine,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    ui:      ve.Ui,
    gw:      ve.GL3D_World,
    gwt:     ve.GL3D_Water,
    models:  [Mesh]ve.R3D_Model,
    gls:     [Mesh]ve.GL3D_Model,
    cam:     ve.R3D_Camera,
    cam_pos: [3]f32,
    cam_set: bool,
    play:    ^Play,
    round_seen: int, // the round the GPU cells belong to (a new round is a new stream)
    seed:    u64,
    shot:    Shot,
    base:    ve.R3D_Look, // the island's look (the render settings go on top each frame)
    rs:      ve.Render_Settings, // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
    gfx:     ve.Scene_Gfx,       // probe GI over the streamed cells, the live reflection probe, auto quality
    gfx_round: int,              // the round gfx was set up for (-1: none)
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
        target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "wilds",
    })
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

// A model from boxes: each part a colour, a roughness, a centre and a size.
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
    person :: proc(body, trim: [3]f32) -> [7]Part {
        skin := [3]f32{0.78, 0.6, 0.48}
        return {
            {body, 0.7, {0, 1.15, 0}, {0.62, 0.75, 0.36}, {}},
            {trim, 0.6, {0, 0.75, 0}, {0.64, 0.12, 0.38}, {}},
            {skin, 0.6, {0, 1.72, 0}, {0.32, 0.34, 0.32}, {}},
            {{0.18, 0.15, 0.13}, 0.8, {-0.16, 0.38, 0}, {0.22, 0.76, 0.26}, {}},
            {{0.18, 0.15, 0.13}, 0.8, {0.16, 0.38, 0}, {0.22, 0.76, 0.26}, {}},
            {body * 0.85, 0.7, {-0.42, 1.12, 0}, {0.18, 0.66, 0.2}, {}},
            {{0.75, 0.75, 0.78}, 0.3, {0.44, 1.05, -0.45}, {0.08, 0.08, 1.1}, {}}, // a blade, held forward
        }
    }
    hero := person({0.16, 0.38, 0.62}, {0.85, 0.66, 0.2})
    boxes_model(&g.models[.Hero], hero[:])
    raider := person({0.45, 0.12, 0.1}, {0.15, 0.13, 0.12})
    boxes_model(&g.models[.Raider], raider[:])
    hit := person({1, 0.85, 0.75}, {1, 1, 1})
    boxes_model(&g.models[.Raider_Hit], hit[:])
    brown := [3]f32{0.42, 0.27, 0.15}
    horse := [?]Part{
        {brown, 0.7, {0, 1.25, 0}, {0.7, 0.75, 1.9}, {}},
        {brown, 0.7, {0, 1.75, -1.0}, {0.4, 0.8, 0.45}, {}},
        {brown * 0.9, 0.7, {0, 2.05, -1.35}, {0.32, 0.36, 0.7}, {}},
        {{0.12, 0.08, 0.05}, 0.8, {0, 2.0, -0.75}, {0.1, 0.5, 0.6}, {}},
        {brown * 0.8, 0.7, {-0.25, 0.45, -0.75}, {0.16, 0.9, 0.18}, {}},
        {brown * 0.8, 0.7, {0.25, 0.45, -0.75}, {0.16, 0.9, 0.18}, {}},
        {brown * 0.8, 0.7, {-0.25, 0.45, 0.75}, {0.16, 0.9, 0.18}, {}},
        {brown * 0.8, 0.7, {0.25, 0.45, 0.75}, {0.16, 0.9, 0.18}, {}},
        {{0.6, 0.15, 0.12}, 0.6, {0, 1.66, 0.1}, {0.74, 0.12, 0.7}, {}},
    }
    boxes_model(&g.models[.Horse], horse[:])
    stone := [?]Part{
        {{0.45, 0.43, 0.4}, 0.9, {0, 0.6, 0}, {3.2, 1.2, 3.2}, {}},
        {{0.5, 0.48, 0.45}, 0.9, {0, 3.2, 0}, {1.6, 4.4, 1.6}, {}},
        {{0.3, 0.28, 0.26}, 0.9, {0, 5.6, 0}, {2.2, 0.4, 2.2}, {}},
    }
    boxes_model(&g.models[.Beacon_Stone], stone[:])
    fire := [?]Part{{{1, 0.6, 0.2}, 0.5, {0, 6.4, 0}, {1.4, 1.2, 1.4}, {14, 6, 1.5}}}
    boxes_model(&g.models[.Beacon_Fire], fire[:])
    cold := [?]Part{{{0.12, 0.1, 0.09}, 0.9, {0, 6.0, 0}, {1.3, 0.4, 1.3}, {}}}
    boxes_model(&g.models[.Beacon_Cold], cold[:])
    tent := [?]Part{
        {{0.8, 0.72, 0.55}, 0.9, {0, 1.0, 0}, {3.6, 2.0, 4.2}, {}},
        {{0.6, 0.3, 0.15}, 0.8, {0, 2.1, 0}, {0.2, 0.3, 4.4}, {}},
        {{0.2, 0.14, 0.1}, 0.8, {0, 0.6, 2.12}, {1.0, 1.2, 0.05}, {}},
    }
    boxes_model(&g.models[.Tent], tent[:])
    crate := [?]Part{{{0.55, 0.4, 0.22}, 0.8, {0, 0.45, 0}, {0.9, 0.9, 0.9}, {}}}
    boxes_model(&g.models[.Crate], crate[:])
    for k in Mesh { g.gls[k] = ve.gl3d_model_upload(&g.models[k]) }
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("wilds: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok || !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    look, _ := ve.r3d_look_by_name("clear_day")
    look.env.fog_density = 0.0012
    look.env.fog_start = 90
    g.base = look
    ve.gl3d_look_apply(g.r, &g.env, look, .Medium)
    ve.ui_init(&g.ui)
    models_make(g)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(60)), near_z = 0.2, far_z = 2200}
    shooting := len(g.shot.path) > 0
    g.play = new(Play)
    play_init(g.play, g.seed, shooting ? "" : ve.game_data_dir("voidengine", "wilds")) // shots never create the player's folder
    if !ve.gl3d_world_init(&g.gw, &g.play.sim.ws) { fmt.eprintln("wilds: world view init failed"); os.exit(1) }
    shapes := [4]ve.R3D_World_Prop_Shape{.Conifer, .Broadleaf, .Boulder, .Bush}
    for s, i in shapes {
        m := ve.r3d_world_prop_model(s)
        ve.gl3d_world_kind_build(&g.gw, &g.pbr, i, &m, s != .Bush)
    }
    if !ve.gl3d_water_init(&g.gwt) { fmt.eprintln("wilds: water init failed"); os.exit(1) }
    if !shooting {
        ve.game_menu_load(&g.play.menu, &sfx.mixer, e.window)
        ve.game_menu_open(&g.play.menu, .Title)
        sound_init(e)
        return
    }
    shot_setup(g)
}

// A believable moment for a shot: a round in progress (the good pilot at
// --at seconds: by default on the way up the first beacon hill), or played to
// a real end for --result (win: the good pilot; lose: the bad pilot).
shot_setup :: proc(g: ^Game) {
    p := g.play
    if g.shot.menu == int(ve.Game_Menu_Page.Title) {
        ve.game_menu_open(&p.menu, .Title)
        return
    }
    play_new_round(p)
    pl := Pilot{good = g.shot.result != .Lose}
    at := g.shot.at >= 0 ? g.shot.at : f32(46)
    for i := 0; i < 60 * int(TIME_LIMIT + 5) && p.sim.outcome == .None; i += 1 {
        sim_step(&p.sim, pilot_input(&pl, &p.sim))
        if g.shot.result == .None && p.sim.time >= at { break }
    }
    if g.shot.result != .None && p.sim.outcome != .None {
        ve.game_flow_finish(&p.flow, p.sim.outcome)
        result_open(p)
    }
    if g.shot.menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(g.shot.menu)) }
}

look_at :: proc(cam: ^ve.R3D_Camera, from, at: [3]f32) {
    d := linalg.normalize(at - from)
    cam.position = from
    cam.yaw = math.atan2(d.x, -d.z)
    cam.pitch = math.asin(clamp(d.y, -1, 1))
}

// Behind the hero along the camera yaw, above the ground, smoothed.
place_camera :: proc(g: ^Game, dt: f32) {
    s := &g.play.sim
    if g.play.flow.state == .Title {
        // the title: the camp from the hill side, slowly turning
        camp := ve.world_stream_poi_local(&s.ws, 0)
        a := g.time * 0.05 + 0.6
        from := camp + {math.sin(a) * 38, 0, math.cos(a) * 38}
        from.y = max(ve.world_stream_height(&s.ws, from.x, from.z), 0) + 14
        look_at(&g.cam, from, camp + {0, 3, 0})
        g.cam_set = false
        return
    }
    p := player_pos(s)
    f := fwd_of(s.cam_yaw)
    dist := s.riding ? f32(9) : f32(6.5)
    want := p + {0, s.riding ? 3.6 : 2.6, 0} - f * dist
    ground := max(ve.world_stream_height(&s.ws, want.x, want.z), s.desc.water_level)
    want.y = max(want.y, ground + 1.2)
    g.cam_pos += g.play.shift
    if !g.cam_set || dt <= 0 { g.cam_pos = want; g.cam_set = true }
    g.cam_pos = linalg.lerp(g.cam_pos, want, 1 - math.exp(-dt * 8))
    look_at(&g.cam, g.cam_pos, p + {0, 1.7, 0} + f * 4)
}

model_at :: proc(pos: [3]f32, yaw: f32, scale: f32 = 1) -> linalg.Matrix4f32 {
    return linalg.matrix4_translate_f32(pos) * linalg.matrix4_rotate_f32(yaw, {0, 1, 0}) * linalg.matrix4_scale_f32({scale, scale, scale})
}

// The live reflection probe's face: the world and the actors from the probe (r.camera).
draw_probe :: proc(user: rawptr) {
    g := cast(^Game)user
    s := &g.play.sim
    ve.gl3d_world_prepare(&g.gw, &s.ws, &g.r.camera, 1)
    ve.gl3d_world_draw(g.r, &g.gw, &s.ws, &g.pbr, &g.env)
    draw_actors(g, false)
}

draw_actors :: proc(g: ^Game, shadow: bool) {
    s := &g.play.sim
    r := g.r
    draw :: proc(g: ^Game, mesh: Mesh, m: linalg.Matrix4f32, shadow: bool) {
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.gls[mesh], nil, m) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.gls[mesh], nil, m) }
    }
    _ = r
    camp := ve.world_stream_poi_local(&s.ws, 0)
    draw(g, .Tent, model_at(camp + {-6, ve.world_stream_height(&s.ws, camp.x - 6, camp.z - 4) - camp.y, -4}, 0.3), shadow)
    for k in 0 ..< 3 {
        c := camp + {f32(k) * 1.2 - 9, 0, 3}
        c.y = ve.world_stream_height(&s.ws, c.x, c.z)
        draw(g, .Crate, model_at(c, f32(k) * 0.4), shadow)
    }
    for &b in s.beacons {
        draw(g, .Beacon_Stone, model_at(b.pos, 0), shadow)
        draw(g, b.lit ? .Beacon_Fire : .Beacon_Cold, model_at(b.pos, 0), shadow)
    }
    // the hero faces -z at yaw 0 in the model; the sim's yaw turns the same way
    hero_yaw := s.yaw
    if s.riding {
        draw(g, .Horse, model_at(s.horse.pos, hero_yaw), shadow)
        draw(g, .Hero, model_at(s.horse.pos + {0, 1.05, 0.15}, hero_yaw, 0.95), shadow)
    } else {
        draw(g, .Horse, model_at(s.horse.pos, yaw_of(ve.r3d_horse_forward(s.horse.yaw))), shadow)
        lift := f32(0)
        if s.kcc.swimming { lift = -0.9 }
        m := model_at(s.kcc.pos + {0, lift, 0}, hero_yaw)
        if s.atk.phase == .Active || s.atk.phase == .Windup { m = m * linalg.matrix4_rotate_f32(s.atk.phase == .Active ? -0.35 : 0.25, {0, 1, 0}) }
        draw(g, .Hero, m, shadow)
    }
    for &f in s.foes {
        if f.hp.dead { continue }
        if linalg.length((f.pos - g.cam.position).xz) > 260 { continue }
        draw(g, f.flash > 0 ? .Raider_Hit : .Raider, model_at(f.pos, f.yaw), shadow)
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
    // a new round is a new stream: its cells upload again
    if p.rounds != g.round_seen { ve.gl3d_world_forget(&g.gw); g.cam_set = false; g.round_seen = p.rounds }
    r := g.r
    if s.outcome == .None && p.flow.state != .Play { ve.world_stream_update(&s.ws, player_pos(s)) } // the title view streams too
    ve.gl3d_world_sync(&g.gw, &s.ws)
    place_camera(g, shooting ? 0 : dt)
    if g.gfx_round != p.rounds { // a new round streams a new world: GI and the live probe start over
        ve.scene_gfx_destroy(&g.gfx)
        ve.scene_gfx_init_world(&g.gfx, g.rs, &g.env, &s.ws, shooting)
        g.gfx_round = p.rounds
    }
    ve.scene_gfx_look(&g.gfx, r, &g.env, g.base)
    aspect := f32(r.width) / f32(r.height)
    ve.gl3d_env_lights_clear(&g.env)
    for &b in s.beacons {
        if b.lit { ve.gl3d_env_light_add(&g.env, {position = b.pos + {0, 7, 0}, radius = 26, color = {9, 4.5, 1.4}}) }
    }
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, shooting ? 1.0 / 60 : dt)
    for cc in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, cc) { continue }
        ve.gl3d_env_shadow_begin(&g.env, cc)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[cc])
        ve.gl3d_world_draw_shadow(r, &g.gw, &s.ws, &g.pbr, g.env.csm.light_vp[cc], g.cam.position)
        draw_actors(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    ve.scene_gfx_capture(&g.gfx, r, &g.env, g.cam.position, draw_probe, g)
    ve.gl3d_world_prepare(&g.gw, &s.ws, &g.cam, aspect)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.gl3d_world_draw(r, &g.gw, &s.ws, &g.pbr, &g.env)
    draw_actors(g, false)
    ve.gl3d_water_draw(r, &g.gwt, &s.ww, &g.env)
    if w := ve.water_sample(&s.ww, g.cam.position.x, g.cam.position.z); w.ok && g.cam.position.y < w.height {
        ve.gl3d_water_underwater(r, &g.gwt, &s.ww, w.body, w.height - g.cam.position.y)
    }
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
    key :: proc(p: ^Play, a: string) -> string { return ve.input_action_key_text(&p.controls, a) } // follows rebinding
    if p.flow.state != .Title {
        ve.ui_text_scaled(ui, 24 * k, 18 * k, TITLE, INK, 2.2 * k, SHADE)
        ve.ui_text_scaled(ui, 24 * k, 52 * k, fmt.tprintf("Beacons lit %d / %d  ·  raiders left %d  ·  time %.0f s", beacons_lit(s), BEACONS, len(s.foes) - s.kills, max(TIME_LIMIT - s.time, 0)), INK, 1.4 * k, SHADE)
        ve.ui_bar(ui, {24 * k, 80 * k, 260 * k, 14 * k}, ve.health_fraction(s.hp))
        ve.ui_text_scaled(ui, 292 * k, 78 * k, fmt.tprintf("%.0f", s.hp.hp), INK, 1.2 * k, SHADE)
        ve.ui_quest_tracker(ui, &s.quest, {sw - 24 * k, 20 * k}, 1.4 * k, .Top_Right, 300 * k)
        // the unlit beacons on screen, with their distance
        pp := player_pos(s)
        for &b in s.beacons {
            if b.lit { continue }
            sp, ok := ve.r3d_project_to_screen(&g.cam, b.pos + {0, 8, 0}, sw, sh)
            if !ok || sp.x < 0 || sp.x > sw || sp.y < 0 || sp.y > sh { continue }
            t := fmt.tprintf("%s  %.0f m", b.name, linalg.length((b.pos - pp).xz))
            ts := ve.ui_text_size(ui, t, 1.2 * k)
            ve.ui_text_scaled(ui, sp.x - ts.x / 2, sp.y - ts.y, t, {255, 200, 120, 255}, 1.2 * k, SHADE)
        }
        // what can be done here
        prompt := ""
        for &b, i in s.beacons {
            if b.lit || linalg.length((pp - b.pos).xz) > BEACON_REACH + 2 { continue }
            prompt = beacon_guarded(s, i) ? "Raiders still hold this hill" : fmt.tprintf("Hold %s to light the beacon  (%d%%)", key(p, "interact"), int(b.charge / CHARGE_S * 100))
        }
        if prompt == "" && !s.riding && linalg.length((s.horse.pos - pp).xz) < 3 { prompt = fmt.tprintf("%s to ride", key(p, "mount")) }
        if prompt == "" && s.kcc.swimming { prompt = "Swimming" }
        if prompt != "" {
            ts := ve.ui_text_size(ui, prompt, 1.6 * k)
            ve.ui_text_scaled(ui, (sw - ts.x) / 2, sh * 0.68, prompt, {255, 230, 160, 255}, 1.6 * k, SHADE)
        }
        hint := fmt.tprintf("%s%s%s%s move  ·  %s%s turn  ·  %s sprint  ·  %s strike  ·  %s light  ·  %s ride / dismount",
            key(p, "move_forward"), key(p, "move_left"), key(p, "move_back"), key(p, "move_right"), key(p, "look_left"), key(p, "look_right"),
            key(p, "sprint"), key(p, "attack"), key(p, "interact"), key(p, "mount"))
        hs := ve.ui_text_size(ui, hint, 1.1 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 12 * k, hint, {215, 218, 225, 230}, 1.1 * k, SHADE)
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("wilds: cannot write", path) }
    fmt.printfln("WILDS shot=%s", path)
    frame_line(g)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.scene_gfx_destroy(&g.gfx)
    ve.gl3d_water_destroy(&g.gwt)
    ve.gl3d_world_destroy(&g.gw)
    if g.play != nil { play_destroy(g.play); free(g.play) }
    for k in Mesh { ve.gl3d_model_destroy(&g.gls[k]); ve.r3d_model_destroy(&g.models[k]) }
    ve.ui_destroy(&g.ui)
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
    fmt.printfln("WILDS frames=%d first_ms=%.2f frame_ms p50=%.2f p95=%.2f max=%.2f", n, g.frame_ms[0], v[len(v) / 2], v[len(v) * 95 / 100], v[len(v) - 1])
}
