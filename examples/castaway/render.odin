package castaway

// Window, cameras, drawing and HUD: the streamed island through gl3d_world
// (terrain cells, props full near and as impostors far; the shelter and the
// campfire are prop kinds of their own), the sea through gl3d_water, the sky
// of the island's clock and weather laid over the base look every frame
// (env_look_apply), rain and snow round the camera, the campfire's light.
// Reads the game and changes it only through play_frame.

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

Mesh :: enum { Survivor }

Game :: struct {
    e:       ^ve.Engine,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    ui:      ve.Ui,
    gw:      ve.GL3D_World,
    gwt:     ve.GL3D_Water,
    base:    ve.R3D_Look,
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
        target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "castaway",
    })
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

Part :: struct { color: [3]f32, rough: f32, center, size: [3]f32, glow: [3]f32, slope: f32 } // slope: y rises by slope per metre of -z

boxes_model :: proc(m: ^ve.R3D_Model, parts: []Part) {
    for p in parts {
        mt := ve.r3d_default_material()
        mt.base_color = {p.color.r, p.color.g, p.color.b, 1}
        mt.roughness = p.rough
        mt.emissive = p.glow
        append(&m.materials, mt)
        c := ve.r3d_mesh_cube()
        for &v in c.vertices { v.pos = v.pos * p.size + p.center; v.pos.y -= p.slope * (v.pos.z - p.center.z) }
        ve.r3d_model_add_mesh(m, "part", &c, len(m.materials) - 1)
        ve.r3d_mesh_data_destroy(&c)
    }
}

models_make :: proc(g: ^Game) {
    skin := [3]f32{0.78, 0.6, 0.48}
    cloth := [3]f32{0.72, 0.62, 0.42}
    survivor := [?]Part{
        {cloth, 0.8, {0, 1.15, 0}, {0.6, 0.75, 0.34}, {}, 0},
        {{0.3, 0.22, 0.14}, 0.8, {0, 0.75, 0}, {0.62, 0.12, 0.36}, {}, 0},
        {skin, 0.6, {0, 1.72, 0}, {0.32, 0.34, 0.32}, {}, 0},
        {{0.35, 0.3, 0.22}, 0.9, {-0.16, 0.38, 0}, {0.22, 0.76, 0.26}, {}, 0},
        {{0.35, 0.3, 0.22}, 0.9, {0.16, 0.38, 0}, {0.22, 0.76, 0.26}, {}, 0},
        {cloth * 0.9, 0.8, {-0.4, 1.12, 0}, {0.17, 0.66, 0.2}, {}, 0},
        {cloth * 0.9, 0.8, {0.4, 1.12, 0}, {0.17, 0.66, 0.2}, {}, 0},
    }
    boxes_model(&g.models[.Survivor], survivor[:])
    for k in Mesh { g.gls[k] = ve.gl3d_model_upload(&g.models[k]) }
}

// The shelter (a lean-to of logs and a leaf roof) and the campfire (a stone
// ring and glowing embers) as world prop kinds, drawn with the island's props.
camp_kinds :: proc(g: ^Game) {
    wood := [3]f32{0.4, 0.27, 0.15}
    leaf := [3]f32{0.32, 0.42, 0.18}
    shelter := new(ve.R3D_Model)
    parts := [?]Part{
        {wood, 0.9, {-1.5, 1.1, -1.2}, {0.18, 2.2, 0.18}, {}, 0},
        {wood, 0.9, {1.5, 1.1, -1.2}, {0.18, 2.2, 0.18}, {}, 0},
        {wood, 0.9, {0, 2.15, -1.2}, {3.3, 0.18, 0.18}, {}, 0},
        {leaf, 0.9, {0, 1.1, 0.05}, {3.4, 0.14, 2.9}, {}, 0.72},
        {wood * 0.8, 0.9, {0, 0.06, -0.1}, {3.0, 0.12, 2.2}, {}, 0},
    }
    boxes_model(shelter, parts[:])
    fire := new(ve.R3D_Model)
    stones := [?]Part{
        {{0.42, 0.4, 0.38}, 0.9, {0.6, 0.15, 0}, {0.3, 0.3, 0.3}, {}, 0},
        {{0.42, 0.4, 0.38}, 0.9, {-0.6, 0.15, 0}, {0.3, 0.3, 0.3}, {}, 0},
        {{0.42, 0.4, 0.38}, 0.9, {0, 0.15, 0.6}, {0.3, 0.3, 0.3}, {}, 0},
        {{0.42, 0.4, 0.38}, 0.9, {0, 0.15, -0.6}, {0.3, 0.3, 0.3}, {}, 0},
        {wood * 0.6, 0.9, {0, 0.12, 0}, {0.9, 0.12, 0.2}, {}, 0},
        {{1, 0.55, 0.15}, 0.6, {0, 0.35, 0}, {0.45, 0.4, 0.45}, {12, 5, 1}, 0},
    }
    boxes_model(fire, stones[:])
    ve.gl3d_world_kind_build(&g.gw, &g.pbr, KIND_SHELTER, shelter, false)
    ve.gl3d_world_kind_build(&g.gw, &g.pbr, KIND_CAMPFIRE, fire, false)
    ve.r3d_model_destroy(shelter); free(shelter)
    ve.r3d_model_destroy(fire); free(fire)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("castaway: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok || !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.base, _ = ve.r3d_look_by_name("clear_day")
    g.base.env.fog_density = 0.0014
    g.base.env.fog_start = 80
    ve.gl3d_look_apply(g.r, &g.env, g.base, .Medium)
    g.precip = ve.env_precip_3d_make(g.seed)
    ve.ui_init(&g.ui)
    models_make(g)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(60)), near_z = 0.2, far_z = 2000}
    shooting := len(g.shot.path) > 0
    g.play = new(Play)
    play_init(g.play, g.seed, shooting ? "" : ve.game_data_dir("voidengine", "castaway")) // shots never create the player's folder
    if !ve.gl3d_world_init(&g.gw, &g.play.sim.ws) { fmt.eprintln("castaway: world view init failed"); os.exit(1) }
    shapes := [4]ve.R3D_World_Prop_Shape{.Conifer, .Broadleaf, .Boulder, .Bush}
    for s, i in shapes {
        m := ve.r3d_world_prop_model(s, i == KIND_BUSH ? [3]f32{1, 0.75, 0.8} : {1, 1, 1})
        ve.gl3d_world_kind_build(&g.gw, &g.pbr, i, &m, s != .Bush)
    }
    camp_kinds(g)
    if !ve.gl3d_water_init(&g.gwt) { fmt.eprintln("castaway: water init failed"); os.exit(1) }
    g.round_seen = g.play.rounds
    if !shooting {
        ve.game_menu_load(&g.play.menu, &sfx.mixer, e.window)
        ve.game_menu_open(&g.play.menu, .Title)
        sound_init(e)
        return
    }
    shot_setup(g)
}

// A believable moment for a shot: by default the good pilot's first dusk at
// the finished camp (--at SECONDS stops earlier or later), or a round played
// to a real end for --result. --hour and --weather then set the clock and the
// sky for the frame.
shot_setup :: proc(g: ^Game) {
    p := g.play
    if g.shot.menu == int(ve.Game_Menu_Page.Title) {
        ve.game_menu_open(&p.menu, .Title)
        return
    }
    play_new_round(p)
    pl := Pilot{good = g.shot.result != .Lose}
    s := &p.sim
    for i := 0; i < 60 * 60 * 20 && s.outcome == .None; i += 1 {
        sim_step(s, pilot_input(&pl, s))
        if g.shot.result != .None { continue }
        if g.shot.at >= 0 { if s.time >= g.shot.at { break } } else if card(s.built) == 2 && s.warm && s.env.clock.hour >= 17.5 && s.env.clock.hour < 21 { break }
    }
    if g.shot.result != .None && s.outcome != .None {
        ve.game_flow_finish(&p.flow, s.outcome)
        result_open(p)
    }
    if g.shot.hour >= 0 { ve.env_clock_set(&s.env.clock, s.env.clock.day, g.shot.hour); s.env.sky = ve.env_sky(s.env.clock, s.env.params) }
    if g.shot.weather >= 0 {
        ve.env_weather_force(&s.env.weather, ve.Weather(g.shot.weather), 0, 1000)
        ve.env_weather_mix_update(&s.env.weather)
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
        land := ve.world_stream_poi_local(&s.ws, 0)
        a := g.time * 0.05 + 2.2
        from := land + {math.sin(a) * 30, 0, math.cos(a) * 30}
        from.y = max(ve.world_stream_height(&s.ws, from.x, from.z), 0) + 9
        look_at(&g.cam, from, land + {0, 2, 0})
        g.cam_set = false
        return
    }
    p := s.kcc.pos
    f := fwd_of(s.cam_yaw)
    want := p + {0, 2.6, 0} - f * 6.5
    want.y = max(want.y, max(ve.world_stream_height(&s.ws, want.x, want.z), s.desc.water_level) + 1.2)
    g.cam_pos += g.play.shift
    if !g.cam_set || dt <= 0 { g.cam_pos = want; g.cam_set = true }
    g.cam_pos = linalg.lerp(g.cam_pos, want, 1 - math.exp(-dt * 8))
    look_at(&g.cam, g.cam_pos, p + {0, 1.6, 0} + f * 4)
}

// The live reflection probe's face: the island and the actors from the probe (r.camera).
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
    m := linalg.matrix4_translate_f32(s.kcc.pos + {0, s.kcc.swimming ? -0.9 : 0, 0}) * linalg.matrix4_rotate_f32(s.yaw, {0, 1, 0})
    if s.has_target { m = m * linalg.matrix4_rotate_f32(math.sin(s.gather_t * 18) * 0.15, {1, 0, 0}) } // working
    if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.gls[.Survivor], nil, m) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.gls[.Survivor], nil, m) }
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
    // the island's sky over the base look, the rain and snow round the camera
    if shooting { ve.env_weather_tick_fx(&s.env.weather, 1.0 / 60) }
    if g.gfx_round != p.rounds { // a new round streams a new island: GI and the live probe start over
        ve.scene_gfx_destroy(&g.gfx)
        ve.scene_gfx_init_world(&g.gfx, g.rs, &g.env, &s.ws, shooting)
        g.gfx_round = p.rounds
    }
    look := ve.env_look_apply(g.base, s.env.sky, s.env.weather.mix)
    ve.scene_gfx_look(&g.gfx, r, &g.env, look)
    ground := ve.world_stream_height(&s.ws, g.cam.position.x, g.cam.position.z)
    if shooting && g.frames == 0 { for t := f32(0); t < 4; t += 1.0 / 30 { ve.env_precip_3d_update(&g.precip, s.env.weather.mix, g.cam.position, ground, 1.0 / 30) } }
    ve.env_precip_3d_update(&g.precip, s.env.weather.mix, g.cam.position, ground, shooting ? 1.0 / 60 : dt)
    aspect := f32(r.width) / f32(r.height)
    ve.gl3d_env_lights_clear(&g.env)
    if .Fire in s.built {
        flick := 1 + 0.08 * math.sin(g.time * 13) + 0.05 * math.sin(g.time * 29)
        ve.gl3d_env_light_add(&g.env, {position = fire_local(s) + {0, 0.8, 0}, radius = 14, color = [3]f32{4.5, 2.2, 0.7} * flick})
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
    if g.precip.snow.on || len(g.precip.snow.particles) > 0 { ve.gl3d_particles_submit(r, &g.precip.snow) }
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
    if p.flow.state != .Title {
        c := s.env.clock
        ve.ui_text_scaled(ui, 24 * k, 18 * k, TITLE, INK, 2.2 * k, SHADE)
        ve.ui_text_scaled(ui, 24 * k, 52 * k, fmt.tprintf("Day %d  ·  %02d:%02d  ·  %s  ·  nights %d / %d", c.day + 1, int(c.hour), int((c.hour - f32(int(c.hour))) * 60),
            ve.WEATHER_NAMES[ve.env_weather_now(&s.env.weather)], s.nights, NIGHTS_TO_WIN), INK, 1.4 * k, SHADE)
        ve.ui_text_scaled(ui, 24 * k, 78 * k, "Health", INK, 1.1 * k, SHADE)
        ve.ui_bar(ui, {90 * k, 80 * k, 200 * k, 12 * k}, ve.health_fraction(s.hp))
        ve.ui_text_scaled(ui, 24 * k, 98 * k, "Food", INK, 1.1 * k, SHADE)
        ve.ui_bar(ui, {90 * k, 100 * k, 200 * k, 12 * k}, s.hunger / 100, style = ve.UI_BAR_STAMINA)
        status := s.warm ? "warm" : (s.cold ? "freezing" : "")
        if status != "" { ve.ui_text_scaled(ui, 300 * k, 78 * k, status, s.cold ? ve.Ui_Color{150, 200, 255, 255} : ve.Ui_Color{255, 190, 120, 255}, 1.2 * k, SHADE) }
        // the bag and the recipes, top right
        right := sw - 24 * k
        y := 18 * k
        line :: proc(ui: ^ve.Ui, right: f32, y: ^f32, k: f32, text: string, col := INK) {
            ts := ve.ui_text_size(ui, text, 1.3 * k)
            ve.ui_text_scaled(ui, right - ts.x, y^, text, col, 1.3 * k, SHADE)
            y^ += 22 * k
        }
        bag := strings.builder_make(context.temp_allocator)
        for st, i in s.inv.stacks { fmt.sbprintf(&bag, "%s%s %d", i > 0 ? "  ·  " : "", st.id, st.count) }
        line(ui, right, &y, k, len(s.inv.stacks) > 0 ? strings.to_string(bag) : "the bag is empty")
        y += 6 * k
        acts := [?]string{"craft_axe", "craft_shelter", "craft_fire", "craft_stew"}
        for r, i in RECIPES {
            need := strings.builder_make(context.temp_allocator)
            for in_ in r.inputs { if in_.count > 0 { fmt.sbprintf(&need, " %d %s", in_.count, in_.id) } }
            st := ve.craft_check(&s.inv, r, stations(s))
            col := st == .Ok ? ve.Ui_Color{150, 240, 150, 255} : ve.Ui_Color{185, 188, 196, 230}
            at := r.station != "" ? fmt.tprintf(" (at the %s)", r.station) : ""
            line(ui, right, &y, k, fmt.tprintf("%s  %s:%s%s", key(p, acts[i]), r.name, strings.to_string(need), at), col)
        }
        prompt := ""
        if s.has_target {
            prompt = fmt.tprintf("Gathering... %d%%", int(s.gather_t / GATHER_S * 100))
        } else if _, ok := gather_target(s); ok { prompt = fmt.tprintf("Hold %s to gather", key(p, "gather")) }
        if prompt == "" && ve.inventory_count(&s.inv, "shelter kit") > 0 && .Shelter not_in s.built { prompt = fmt.tprintf("%s to build the shelter here", key(p, "build")) }
        if prompt == "" && ve.inventory_count(&s.inv, "campfire kit") > 0 && .Fire not_in s.built { prompt = fmt.tprintf("%s to build the campfire", key(p, "build")) }
        if prompt == "" && s.cold { prompt = .Shelter in s.built ? "Freezing: get to the shelter or the fire" : "Freezing: build a shelter" }
        if prompt != "" {
            ts := ve.ui_text_size(ui, prompt, 1.6 * k)
            ve.ui_text_scaled(ui, (sw - ts.x) / 2, sh * 0.68, prompt, {255, 230, 160, 255}, 1.6 * k, SHADE)
        }
        hint := fmt.tprintf("%s%s%s%s move  ·  %s%s turn  ·  %s sprint  ·  %s gather  ·  %s build  ·  %s eat",
            key(p, "move_forward"), key(p, "move_left"), key(p, "move_back"), key(p, "move_right"), key(p, "look_left"), key(p, "look_right"),
            key(p, "sprint"), key(p, "gather"), key(p, "build"), key(p, "eat"))
        hs := ve.ui_text_size(ui, hint, 1.1 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 12 * k, hint, {215, 218, 225, 230}, 1.1 * k, SHADE)
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
    if p.menu.open && ve.game_menu_page(&p.menu) == .Title {
        t := len(p.saved) > 0 ? fmt.tprintf("Island: %s  (%s to change)", p.resume ? "continue the saved one" : "a new one", key(p, "continue")) : "A new island"
        ts := ve.ui_text_size(ui, t, 1.5 * k)
        ve.ui_text_scaled(ui, (sw - ts.x) / 2, sh - 96 * k, t, ve.Ui_Color{255, 210, 120, 255}, 1.5 * k, SHADE)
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("castaway: cannot write", path) }
    fmt.printfln("CASTAWAY shot=%s", path)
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
    fmt.printfln("CASTAWAY frames=%d first_ms=%.2f frame_ms p50=%.2f p95=%.2f max=%.2f", n, g.frame_ms[0], v[len(v) / 2], v[len(v) * 95 / 100], v[len(v) - 1])
}
