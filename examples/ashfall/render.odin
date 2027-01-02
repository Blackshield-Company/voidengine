package ashfall

// Window, cameras, drawing and HUD: the streamed island through gl3d_world
// (terrain cells, props full near and as impostors far: dead trees, rubble,
// scrub and the salvage crates), the sea through gl3d_water, an ashen late
// afternoon that the storm darkens as it rolls in (a weather mix over the
// look: clouds, fog, rain round the camera), the husks, the ruins and the lift
// pads with their beams. Reads the game and changes it only through play_frame.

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

Mesh :: enum { Hero, Husk, Husk_Hit, Pad, Beam, Beam_Live, Wall }

Game :: struct {
    e:       ^ve.Engine,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    ui:      ve.Ui,
    gw:      ve.GL3D_World,
    gwt:     ve.GL3D_Water,
    base:    ve.R3D_Look,
    sky:     ve.Env_Sky,
    precip:  ve.Env_Precip_3D,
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
        target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "ashfall",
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
    person :: proc(body, trim, skin: [3]f32, glow: [3]f32 = {}) -> [7]Part {
        return {
            {body, 0.7, {0, 1.15, 0}, {0.62, 0.75, 0.36}, {}},
            {trim, 0.6, {0, 0.75, 0}, {0.64, 0.12, 0.38}, {}},
            {skin, 0.6, {0, 1.72, 0}, {0.32, 0.34, 0.32}, glow},
            {{0.18, 0.15, 0.13}, 0.8, {-0.16, 0.38, 0}, {0.22, 0.76, 0.26}, {}},
            {{0.18, 0.15, 0.13}, 0.8, {0.16, 0.38, 0}, {0.22, 0.76, 0.26}, {}},
            {body * 0.85, 0.7, {-0.42, 1.12, 0}, {0.18, 0.66, 0.2}, {}},
            {{0.7, 0.7, 0.72}, 0.3, {0.44, 1.05, -0.45}, {0.08, 0.08, 1.1}, {}}, // a bar, held forward
        }
    }
    hero := person({0.55, 0.42, 0.18}, {0.2, 0.22, 0.18}, {0.78, 0.6, 0.48})
    boxes_model(&g.models[.Hero], hero[:])
    husk := person({0.22, 0.24, 0.22}, {0.12, 0.12, 0.12}, {0.35, 0.38, 0.3}, {1.6, 0.4, 0.1})
    boxes_model(&g.models[.Husk], husk[:])
    hit := person({1, 0.85, 0.75}, {1, 1, 1}, {1, 1, 1})
    boxes_model(&g.models[.Husk_Hit], hit[:])
    pad := [?]Part{
        {{0.3, 0.32, 0.34}, 0.5, {0, 0.15, 0}, {9, 0.3, 9}, {}},
        {{0.9, 0.75, 0.2}, 0.5, {0, 0.32, 0}, {8, 0.04, 0.4}, {}},
        {{0.9, 0.75, 0.2}, 0.5, {0, 0.32, 0}, {0.4, 0.04, 8}, {}},
        {{0.25, 0.25, 0.27}, 0.5, {4.2, 2.2, 4.2}, {0.4, 4.4, 0.4}, {}},
        {{1, 0.3, 0.1}, 0.5, {4.2, 4.6, 4.2}, {0.6, 0.6, 0.6}, {8, 2, 0.5}},
    }
    boxes_model(&g.models[.Pad], pad[:])
    beam := [?]Part{{{0.6, 0.8, 1}, 0.5, {0, 30, 0}, {1.2, 60, 1.2}, {2.5, 4, 6}}}
    boxes_model(&g.models[.Beam], beam[:])
    live := [?]Part{{{0.6, 1, 0.7}, 0.5, {0, 30, 0}, {2.4, 60, 2.4}, {4, 12, 6}}}
    boxes_model(&g.models[.Beam_Live], live[:])
    wall := [?]Part{{{0.42, 0.38, 0.34}, 0.95, {0, 1.6, 0}, {1, 1, 1}, {}}}
    boxes_model(&g.models[.Wall], wall[:])
    for k in Mesh { g.gls[k] = ve.gl3d_model_upload(&g.models[k]) }
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("ashfall: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok || !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.base, _ = ve.r3d_look_by_name("clear_day")
    g.base.env.fog_density = 0.0022
    g.base.env.fog_start = 60
    g.base.saturation = 0.45 // ash: the colour drained
    g.base.grade.shadow_tint = {1.0, 0.95, 0.9}
    g.base.grade.highlight_tint = {1.08, 1.0, 0.9}
    // an ashen late afternoon
    clock: ve.Env_Clock
    ve.env_clock_set(&clock, 0, 16.8)
    g.sky = ve.env_sky(clock)
    ve.gl3d_look_apply(g.r, &g.env, ve.env_look_apply(g.base, g.sky, storm_mix(0)), .Medium)
    g.precip = ve.env_precip_3d_make(g.seed)
    ve.ui_init(&g.ui)
    models_make(g)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(60)), near_z = 0.2, far_z = 2000}
    shooting := len(g.shot.path) > 0
    g.play = new(Play)
    play_init(g.play, g.seed, shooting ? "" : ve.game_data_dir("voidengine", "ashfall")) // shots never create the player's folder
    if !ve.gl3d_world_init(&g.gw, &g.play.sim.ws) { fmt.eprintln("ashfall: world view init failed"); os.exit(1) }
    kinds := [?]struct { shape: ve.R3D_World_Prop_Shape, tint: [3]f32, impostor: bool }{
        {.Conifer, {0.32, 0.28, 0.24}, true},  // deadwood: charred
        {.Broadleaf, {0.45, 0.4, 0.3}, true},  // snags
        {.Boulder, {0.8, 0.76, 0.72}, true},   // rubble
        {.Bush, {0.55, 0.5, 0.36}, false},     // scrub
        {.Crate, {1, 0.85, 0.6}, false},       // salvage
    }
    for kd, i in kinds {
        m := ve.r3d_world_prop_model(kd.shape, kd.tint)
        ve.gl3d_world_kind_build(&g.gw, &g.pbr, i, &m, kd.impostor)
    }
    if !ve.gl3d_water_init(&g.gwt) { fmt.eprintln("ashfall: water init failed"); os.exit(1) }
    g.round_seen = g.play.rounds
    if !shooting {
        ve.game_menu_load(&g.play.menu, &sfx.mixer, e.window)
        ve.game_menu_open(&g.play.menu, .Title)
        sound_init(e)
        return
    }
    shot_setup(g)
}

// The storm as a weather mix: clouds, fog, rain and dim rising together.
storm_mix :: proc(st: f32) -> ve.Weather_Mix {
    return {cloud = 0.45 + 0.55 * st, fog = 0.1 + 0.6 * st, rain = st, wind = 0.2 + 0.8 * st, dim = 0.15 + 0.55 * st, wetness = st, weight = 1, wind_dir = 0.8}
}

// A believable moment for a shot: by default the good pilot opening its third
// crate (--at SECONDS stops at that time instead), or a raid played to a real
// end for --result.
shot_setup :: proc(g: ^Game) {
    p := g.play
    if g.shot.menu == int(ve.Game_Menu_Page.Title) {
        ve.game_menu_open(&p.menu, .Title)
        return
    }
    play_new_round(p)
    pl := Pilot{good = g.shot.result != .Lose}
    s := &p.sim
    for i := 0; i < 60 * 60 * 10 && s.outcome == .None; i += 1 {
        sim_step(s, pilot_input(&pl, s))
        p.shift += s.shift
        if g.shot.result != .None { continue }
        if g.shot.at >= 0 { if s.time >= g.shot.at { break } } else if s.crates >= 2 && s.has_target && s.loot_t > 0.6 { break }
    }
    if g.shot.result != .None && s.outcome != .None {
        play_bank(p)
        ve.game_flow_finish(&p.flow, s.outcome)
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

place_camera :: proc(g: ^Game, dt: f32) {
    s := &g.play.sim
    if g.play.flow.state == .Title {
        ruin := s.ruins[0]
        a := g.time * 0.05 + 0.9
        from := ruin + {math.sin(a) * 34, 0, math.cos(a) * 34}
        from.y = max(ve.world_stream_height(&s.ws, from.x, from.z), 0) + 10
        look_at(&g.cam, from, ruin + {0, 3, 0})
        g.cam_set = false
        return
    }
    p := s.kcc.pos
    f := fwd_of(s.cam_yaw)
    want := p + {0, 2.6, 0} - f * 6.5
    want.y = max(want.y, max(ve.world_stream_height(&s.ws, want.x, want.z), s.desc.water_level) + 1.2)
    g.cam_pos += g.play.shift
    g.play.shift = {}
    if !g.cam_set || dt <= 0 { g.cam_pos = want; g.cam_set = true }
    g.cam_pos = linalg.lerp(g.cam_pos, want, 1 - math.exp(-dt * 8))
    look_at(&g.cam, g.cam_pos, p + {0, 1.6, 0} + f * 4)
}

model_at :: proc(pos: [3]f32, yaw: f32, scale: f32 = 1) -> linalg.Matrix4f32 {
    return linalg.matrix4_translate_f32(pos) * linalg.matrix4_rotate_f32(yaw, {0, 1, 0}) * linalg.matrix4_scale_f32({scale, scale, scale})
}

// The live reflection probe's face: the world and the actors from the probe (r.camera).
draw_probe :: proc(user: rawptr) {
    g := cast(^Game)user
    ve.scene_level_draw(&studio_level, g.r, &g.pbr, offset = g.play.sim.level.offset)
    s := &g.play.sim
    ve.gl3d_world_prepare(&g.gw, &s.ws, &g.r.camera, 1)
    ve.gl3d_world_draw(g.r, &g.gw, &s.ws, &g.pbr, &g.env)
    draw_actors(g, false)
}

draw_actors :: proc(g: ^Game, shadow: bool) {
    s := &g.play.sim
    draw :: proc(g: ^Game, mesh: Mesh, m: linalg.Matrix4f32, shadow: bool) {
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.gls[mesh], nil, m) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.gls[mesh], nil, m) }
    }
    // the ruins: broken walls round each (the same for every raid)
    for r, ri in s.ruins {
        if linalg.length((r - g.cam.position).xz) > 400 { continue }
        for k in 0 ..< 7 {
            h := u32(ri * 31 + k) * 2654435761
            a := f32(k) / 7 * math.TAU + f32(h % 100) / 200
            d := f32(14 + h % 7)
            c := r + {math.cos(a) * d, 0, math.sin(a) * d}
            c.y = ve.world_stream_height(&s.ws, c.x, c.z) - 0.3
            hgt := 1 + f32((h >> 8) % 5) * 0.5
            draw(g, .Wall, model_at(c, a + math.PI / 2) * linalg.matrix4_scale_f32({6 + f32((h >> 4) % 4), hgt, 0.7}), shadow)
        }
    }
    for l, i in s.lifts {
        draw(g, .Pad, model_at(l + {0, ve.world_stream_height(&s.ws, l.x, l.z) - l.y, 0}, 0), shadow)
        if !shadow { draw(g, s.lift == i ? .Beam_Live : .Beam, model_at(l, 0), false) }
    }
    m := model_at(s.kcc.pos + {0, s.kcc.swimming ? -0.9 : 0, 0}, s.yaw)
    if s.atk.phase == .Active || s.atk.phase == .Windup { m = m * linalg.matrix4_rotate_f32(s.atk.phase == .Active ? -0.35 : 0.25, {0, 1, 0}) }
    if s.has_target { m = m * linalg.matrix4_rotate_f32(math.sin(s.loot_t * 14) * 0.12, {1, 0, 0}) } // working the lid
    draw(g, .Hero, m, shadow)
    for &f in s.foes {
        if f.hp.dead { continue }
        if linalg.length((f.pos - g.cam.position).xz) > 260 { continue }
        draw(g, f.flash > 0 ? .Husk_Hit : .Husk, model_at(f.pos, f.yaw), shadow)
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
    if p.rounds != g.round_seen { ve.gl3d_world_forget(&g.gw); g.cam_set = false; g.round_seen = p.rounds }
    r := g.r
    if p.flow.state != .Play { ve.world_stream_update(&s.ws, s.kcc.pos) }
    ve.gl3d_world_sync(&g.gw, &s.ws)
    place_camera(g, shooting ? 0 : dt)
    mix := storm_mix(p.flow.state == .Title ? 0.15 : storm(s))
    if g.gfx_round != p.rounds { // a new round streams a new world: GI and the live probe start over
        ve.scene_gfx_destroy(&g.gfx)
        ve.scene_gfx_init_world(&g.gfx, g.rs, &g.env, &s.ws, shooting)
        g.gfx_round = p.rounds
    }
    ve.scene_gfx_look(&g.gfx, r, &g.env, ve.env_look_apply(g.base, g.sky, mix))
    ground := ve.world_stream_height(&s.ws, g.cam.position.x, g.cam.position.z)
    if shooting && g.frames == 0 { for t := f32(0); t < 4; t += 1.0 / 30 { ve.env_precip_3d_update(&g.precip, mix, g.cam.position, ground, 1.0 / 30) } }
    ve.env_precip_3d_update(&g.precip, mix, g.cam.position, ground, shooting ? 1.0 / 60 : dt)
    aspect := f32(r.width) / f32(r.height)
    ve.gl3d_env_lights_clear(&g.env)
    for l, i in s.lifts {
        if linalg.length(l - g.cam.position) < 200 { ve.gl3d_env_light_add(&g.env, {position = l + {0, 3, 0}, radius = 18, color = s.lift == i ? [3]f32{1, 4, 1.5} : [3]f32{1.2, 1.8, 3}}) }
    }
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, shooting ? 1.0 / 60 : dt)
    for cc in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, cc) { continue }
        ve.gl3d_env_shadow_begin(&g.env, cc)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[cc])
        ve.scene_level_draw(&studio_level, g.r, &g.pbr, shadow = true, offset = g.play.sim.level.offset)
        ve.gl3d_world_draw_shadow(r, &g.gw, &s.ws, &g.pbr, g.env.csm.light_vp[cc], g.cam.position)
        draw_actors(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    ve.scene_gfx_capture(&g.gfx, r, &g.env, g.cam.position, draw_probe, g)
    ve.gl3d_world_prepare(&g.gw, &s.ws, &g.cam, aspect)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr, offset = g.play.sim.level.offset)
    ve.gl3d_world_draw(r, &g.gw, &s.ws, &g.pbr, &g.env)
    draw_actors(g, false)
    ve.gl3d_water_draw(r, &g.gwt, &s.ww, &g.env)
    if w := ve.water_sample(&s.ww, g.cam.position.x, g.cam.position.z); w.ok && g.cam.position.y < w.height {
        ve.gl3d_water_underwater(r, &g.gwt, &s.ww, w.body, w.height - g.cam.position.y)
    }
    if g.precip.rain.on || len(g.precip.rain.particles) > 0 { ve.gl3d_particles_submit(r, &g.precip.rain) }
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
    if p.flow.state != .Title && !p.result.open {
        left := max(TIME_LIMIT - s.time, 0)
        ve.ui_text_scaled(ui, 24 * k, 18 * k, TITLE, INK, 2.2 * k, SHADE)
        storm_col := s.time > STORM_FROM ? ve.Ui_Color{255, 140, 110, 255} : INK
        ve.ui_text_scaled(ui, 24 * k, 52 * k, fmt.tprintf("Storm in %d:%02d%s", int(left) / 60, int(left) % 60, s.time > STORM_FROM ? "  ·  get out" : ""), storm_col, 1.4 * k, SHADE)
        ve.ui_text_scaled(ui, 24 * k, 80 * k, "Health", INK, 1.1 * k, SHADE)
        ve.ui_bar(ui, {90 * k, 82 * k, 200 * k, 12 * k}, ve.health_fraction(s.hp))
        // the bag and the stash, top right
        right := sw - 24 * k
        y := 18 * k
        line :: proc(ui: ^ve.Ui, right: f32, y: ^f32, k: f32, text: string, col := INK, scale: f32 = 1.3) {
            ts := ve.ui_text_size(ui, text, scale * k)
            ve.ui_text_scaled(ui, right - ts.x, y^, text, col, scale * k, SHADE)
            y^ += 22 * k
        }
        line(ui, right, &y, k, fmt.tprintf("Bag %d / %d  ·  worth %d", bag_count(&s.bag), BAG_CAP, loot_value(&s.bag)), INK, 1.5)
        bag := strings.builder_make(context.temp_allocator)
        for n, i in LOOT_NAMES { if c := ve.inventory_count(&s.bag, n); c > 0 { fmt.sbprintf(&bag, "%s%s %d", strings.builder_len(bag) > 0 ? "  ·  " : "", LOOT_NAMES[i], c) } }
        if strings.builder_len(bag) > 0 { line(ui, right, &y, k, strings.to_string(bag), {210, 214, 222, 235}, 1.15) }
        line(ui, right, &y, k, fmt.tprintf("Stash %d  ·  %d raids", loot_value(&p.stash), p.raids), {255, 210, 120, 235}, 1.15)
        // the lift pads on screen
        for l, i in s.lifts {
            if sp, ok := ve.r3d_project_to_screen(&g.cam, l + {0, 4, 0}, sw, sh); ok {
                d := linalg.length((l - s.kcc.pos).xz)
                t := fmt.tprintf("%s  %.0f m", i == 0 ? "north lift" : "east lift", d)
                ts := ve.ui_text_size(ui, t, 1.15 * k)
                ve.ui_text_scaled(ui, sp.x - ts.x / 2, sp.y - ts.y, t, {150, 210, 255, 235}, 1.15 * k, SHADE)
            }
        }
        // the prompt
        prompt := ""
        on := -1
        for l, i in s.lifts { if linalg.length((l - s.kcc.pos).xz) < LIFT_R { on = i } }
        switch {
        case s.lift >= 0: prompt = fmt.tprintf("Calling the lift... %d%%", int(s.lift_t / LIFT_S * 100))
        case on >= 0 && husk_near(s, s.lifts[on], LIFT_CLEAR): prompt = "Husks too close to call the lift"
        case on >= 0: prompt = fmt.tprintf("Hold %s to call the lift and extract", key(p, "interact"))
        case s.has_target && s.loot_t <= STEP: prompt = "The bag is full"
        case s.has_target: prompt = fmt.tprintf("Opening... %d%%", int(s.loot_t / LOOT_S * 100))
        case:
            if _, ok := crate_in_reach(s); ok { prompt = fmt.tprintf("Hold %s to open the crate", key(p, "interact")) }
        }
        if prompt == "" && s.hp.hp < 50 && ve.inventory_count(&s.bag, "medkit") > 0 { prompt = fmt.tprintf("%s: use a medkit", key(p, "heal")) }
        if prompt != "" {
            ts := ve.ui_text_size(ui, prompt, 1.6 * k)
            ve.ui_text_scaled(ui, (sw - ts.x) / 2, sh * 0.68, prompt, {255, 230, 160, 255}, 1.6 * k, SHADE)
        }
        hint := fmt.tprintf("%s%s%s%s move  ·  %s%s turn  ·  %s sprint  ·  %s strike  ·  %s open / extract  ·  %s medkit",
            key(p, "move_forward"), key(p, "move_left"), key(p, "move_back"), key(p, "move_right"), key(p, "look_left"), key(p, "look_right"),
            key(p, "sprint"), key(p, "attack"), key(p, "interact"), key(p, "heal"))
        hs := ve.ui_text_size(ui, hint, 1.1 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 12 * k, hint, {215, 218, 225, 230}, 1.1 * k, SHADE)
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
    if p.menu.open && ve.game_menu_page(&p.menu) == .Title {
        t := fmt.tprintf("Stash worth %d  ·  %d raids extracted  ·  %d medkits for the next raid", loot_value(&p.stash), p.raids, min(ve.inventory_count(&p.stash, "medkit"), KIT_MEDKITS))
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("ashfall: cannot write", path) }
    fmt.printfln("ASHFALL shot=%s", path)
    frame_line(g)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.env_precip_3d_destroy(&g.precip)
    ve.scene_gfx_destroy(&g.gfx)
    ve.gl3d_water_destroy(&g.gwt)
    ve.gl3d_world_destroy(&g.gw)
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
    fmt.printfln("ASHFALL frames=%d first_ms=%.2f frame_ms p50=%.2f p95=%.2f max=%.2f", n, g.frame_ms[0], v[len(v) / 2], v[len(v) * 95 / 100], v[len(v) - 1])
}
