package __NAME__

// Window, input and drawing. Reads the simulation (game.odin) and never
// changes it except through sim_step with the player's input.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

HERO_FILE :: "assets/character.glb" // ASSETS.md

SHOT_FRAMES :: 90 // frames drawn before a shot is taken

Game :: struct {
    e:        ^ve.Engine,
    r:        ^ve.GL3D_Renderer,
    pbr:      ve.GL3D_Pbr,
    level:    ve.R3D_Model,
    level_gl: ve.GL3D_Model,
    hero_model: ve.R3D_Model, // HERO_FILE
    hero_gl:  ve.GL3D_Model,
    hero:     ve.R3D_Character, // its pose, stepped with the simulation
    orbit:    ve.R3D_Orbit_Camera,
    cam:      ve.R3D_Camera,
    controls: ve.Input_Action_Map,
    ui:       ve.Ui,
    sim:      Sim,
    acc:      f64,
    data_dir: string, // per-user saves (ve.game_data_dir)
    notice:   string,
    notice_t: f32,
    shot:     string,
    shot_at:  f32, // --at: seconds into the smoke route
    frames:   int,
    mixer:    ve.Audio_Mixer, // buses: Music, Sfx, Ui (sounds are generated at start)
    env:      ve.GL3D_Env,    // sun, cascaded shadows, sky, fog, exposure, grade
    look:     ve.R3D_Look,    // LOOK (main.odin) or --look; ve.r3d_look_by_name
    look_name: string,
    // render settings: the Render and Environment nodes of scenes/main.vscene.json
    // (Studio's Render tab) and --gi / --refl / --quality (the engine's render_settings.odin)
    rs:       ve.Render_Settings,
    rs_loaded: bool,
    gfx:      ve.Scene_Gfx, // probe GI over the level, a live reflection probe, auto quality
    lamps:    ve.R3D_Model,   // two lamp posts lit in the look's accent colours
    lamps_gl: ve.GL3D_Model,
    lamp_pos: [2][3]f32,
    menu:     ve.Game_Menu,   // title / pause / settings / controls (menus.odin)
    shot_menu: int, // a Page to show in --shot, or -1
    // hot reload (hot.odin): build of the code now running, and for
    // --hot-check the library to switch to mid-run and the result
    code_version: int,
    hot_next:     string,
    hot_ok:       bool,
    scripted:     bool,
}

// hot: take the game code from game.so next to the executable (or hot_so)
// and reload it when it changes (hot.odin, `make hot`). hot_next: switch to
// that library mid-run, then shoot (--hot-check); returns whether it held.
run_window :: proc(width, height: i32, shot: string, look := LOOK, shot_menu := -1, hot := false, hot_so := "", hot_next := "", shot_at: f32 = 0) -> bool {
    g := new(Game)
    g.shot = shot
    g.shot_menu = shot_menu
    g.look_name = look
    g.rs = ve.render_settings_load_args(os.args)
    g.rs_loaded = true
    g.hot_next = hot_next
    g.shot_at = shot_at
    g.scripted = len(hot_next) > 0 || shot_at > 0
    config := ve.EngineConfig{
        title = TITLE, width = width, height = height,
        target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1,
        app_id = "__NAME__",
    }
    if hot {
        config.enable_hot_reload = true
        config.hot_reload_keep_old = true
        config.game_so_path = len(hot_so) > 0 ? hot_so : fmt.tprintf("%sgame.so", ve.game_base_dir(context.temp_allocator))
    }
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    if !hot { // with hot, the engine loads these from game.so on the first frame
        e.game_api = ve.GameAPI{
            init = game_init, update = game_update, render = game_render,
            shutdown = game_shutdown, handle_event = game_handle_event,
        }
    }
    ve.engine_run(e)
    ok := e.user_data != nil && (cast(^Game)e.user_data).hot_ok
    return ok
}

@(export)
game_init :: proc(e: ^ve.Engine) {
    ve.engine_game_module_attach(e) // this code may be game.so (hot reload)
    if e.user_data == nil { // a reload after Game changed size starts fresh
        e.user_data = new(Game)
        (cast(^Game)e.user_data).look_name = LOOK
    }
    g := cast(^Game)e.user_data
    g.e = e
    g.code_version = HOT_CODE_VERSION
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("__NAME__: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok { os.exit(1) }
    // lighting, sky, fog, tonemap and grade from one named look (the engine's docs/RENDERING-LOOK.md)
    if !g.rs_loaded { g.rs, g.rs_loaded = ve.render_settings_load_args(os.args), true } // a fresh Game after a hot reload
    if !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    found: bool
    if g.look, found = ve.r3d_look_by_name(g.look_name); !found {
        fmt.eprintfln("__NAME__: unknown look %q, using %s (have %v)", g.look_name, g.look.name, ve.r3d_look_names())
    }
    ve.gl3d_look_apply(g.r, &g.env, g.look, QUALITY)
    // sound: all generated, nothing to license (swap in your own files with ve.audio_load_sound)
    g.mixer = ve.audio_mixer_make()
    g.mixer.bus[.Music] = 0.6
    ve.audio_synth_register(&e.audio, "land", .Land, 2)
    ve.audio_sfx_register(&e.audio, "click", .Click, 1)
    if ve.audio_music_register(&e.audio, "theme", seed = 3) { ve.audio_mixer_music(&e.audio, &g.mixer, "theme", 1, fade_ms = 2000) }
    if ok, line := ve.input_action_map_load_text(&g.controls, CONTROLS); !ok {
        fmt.eprintln("__NAME__: bad CONTROLS line", line)
    }
    settings_load(g) // volumes, window mode and rebound controls (settings.cfg, controls.cfg)
    // start on the title page (shots show the game, or the pause menu with --menu)
    if len(g.shot) == 0 { menu_open(g, .Title) } else if g.shot_menu >= 0 { menu_open(g, Page(g.shot_menu)) }
    if err := sim_init(&g.sim); len(err) > 0 { fmt.eprintln("__NAME__:", LEVEL_FILE, err); os.exit(1) }

    // level: one stone-grey box per block
    stone := ve.r3d_default_material()
    stone.base_color = {0.55, 0.53, 0.50, 1}
    stone.roughness = 0.85
    grass := stone
    grass.base_color = {0.24, 0.36, 0.16, 1}
    append(&g.level.materials, grass, stone)
    for b, i in g.sim.blocks { add_box(&g.level, b.name, b.world, b.half, i == 0 ? 0 : 1) }
    g.level_gl = ve.gl3d_model_upload(&g.level)

    // two lamp posts ahead of the start, lit in the look's accent colours (off when accent_light is 0)
    post := ve.r3d_default_material()
    post.base_color = {0.08, 0.08, 0.09, 1}
    post.metallic = 0.6
    post.roughness = 0.45
    append(&g.lamps.materials, post)
    for i in 0 ..< 2 {
        head := ve.r3d_default_material()
        a := g.look.accent[i]
        head.base_color = {0.9, 0.9, 0.9, 1}
        if g.look.accent_light > 0 { head.emissive = {math.pow(a.r, 1 / 2.2), math.pow(a.g, 1 / 2.2), math.pow(a.b, 1 / 2.2)} }
        append(&g.lamps.materials, head)
        base := g.sim.player.pos + {i == 0 ? -2.6 : 2.6, 0, -6}
        g.lamp_pos[i] = base + {0, 3.1, 0}
        add_box(&g.lamps, "post", translate(base + {0, 1.5, 0}), {0.07, 1.5, 0.07}, 0)
        add_box(&g.lamps, "head", translate(g.lamp_pos[i]), {0.16, 0.16, 0.16}, i + 1)
    }
    g.lamps_gl = ve.gl3d_model_upload(&g.lamps)

    // probe GI and the live reflection probe over the level's box (the hero moves, so it is left out)
    lo, hi := level_bounds(g)
    ve.scene_gfx_init(&g.gfx, g.rs, &g.env, lo, hi, len(g.shot) > 0)
    ve.scene_gfx_add_model(&g.gfx, &g.level, linalg.MATRIX4F32_IDENTITY)
    ve.scene_gfx_add_model(&g.gfx, &g.lamps, linalg.MATRIX4F32_IDENTITY)
    ve.scene_level_add_gi(&g.sim.level, &g.gfx)
    ve.scene_gfx_build(&g.gfx)

    // hero: an animated glTF model, scaled to the player's capsule. For your own
    // model pass a rig with its bone and clip names (ve.R3D_HUMANOID_RIG_MIXAMO).
    if g.hero_model, ok = ve.r3d_model_load(HERO_FILE); !ok { fmt.eprintln("__NAME__: cannot load", HERO_FILE); os.exit(1) }
    if !ve.r3d_character_init(&g.hero, &g.hero_model, &g.sim.player) { fmt.eprintln("__NAME__: no idle, walk and run clips in", HERO_FILE); os.exit(1) }
    g.hero_gl = ve.gl3d_model_upload(&g.hero_model)
    hero_step(g, STEP)
    for g.sim.steps < int(math.round(g.shot_at / STEP)) { play_step(g, smoke_input(g.sim.steps)) }

    g.orbit = ve.r3d_orbit_camera_default()
    g.orbit.want_dist = 4.5
    g.orbit.want_pitch = math.to_radians(f32(16))
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(60)), near_z = 0.1, far_z = 300}
    ve.ui_init(&g.ui)
}

// One step of the game: the simulation, then the hero's animation for it.
play_step :: proc(g: ^Game, in_: Sim_Input) {
    sim_step(&g.sim, in_)
    hero_step(g, STEP)
}

// Idle, walk, run or jump, whatever the player controller is doing now. still:
// the simulation is stopped, so the speed it last had means nothing.
hero_step :: proc(g: ^Game, dt: f32, still := false) {
    k := g.sim.player
    if still { k.vel = {} }
    ve.r3d_character_step(&g.hero, &k, &g.sim.world, g.sim.facing, dt)
}

translate :: proc(p: [3]f32) -> linalg.Matrix4f32 { return linalg.matrix4_translate_f32(p) }

// The level's box: every block and Level tab piece, with head room above for the probes.
level_bounds :: proc(g: ^Game) -> (lo, hi: [3]f32) {
    lo, hi = {max(f32), max(f32), max(f32)}, {min(f32), min(f32), min(f32)}
    for b in g.sim.blocks {
        c := [3]f32{b.world[0, 3], b.world[1, 3], b.world[2, 3]}
        r := [3]f32{abs(b.world[0, 0]) * b.half.x + abs(b.world[0, 1]) * b.half.y + abs(b.world[0, 2]) * b.half.z,
                    abs(b.world[1, 0]) * b.half.x + abs(b.world[1, 1]) * b.half.y + abs(b.world[1, 2]) * b.half.z,
                    abs(b.world[2, 0]) * b.half.x + abs(b.world[2, 1]) * b.half.y + abs(b.world[2, 2]) * b.half.z}
        lo, hi = linalg.min(lo, c - r), linalg.max(hi, c + r)
    }
    if lv := &g.sim.level; !ve.scene_level_empty(lv) { lo, hi = linalg.min(lo, lv.lo), linalg.max(hi, lv.hi) }
    if lo.x > hi.x { return {-10, 0, -10}, {10, 6, 10} }
    hi.y += 4
    return
}

// The live reflection probe's face: the level, the hero and the lamps from the probe (r.camera).
draw_probe :: proc(user: rawptr) {
    g := cast(^Game)user
    ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.level_gl, nil, linalg.MATRIX4F32_IDENTITY)
    ve.scene_level_draw(&g.sim.level, g.r, &g.pbr)
    ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.hero_gl, &g.hero.pose, g.hero.world)
    ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.lamps_gl, nil, linalg.MATRIX4F32_IDENTITY)
}

add_box :: proc(m: ^ve.R3D_Model, name: string, world: linalg.Matrix4f32, half: [3]f32, material: int) {
    cube := ve.r3d_mesh_cube() // unit cube centred on the origin
    nm := linalg.matrix3_inverse_transpose(linalg.Matrix3f32(world))
    for &v in cube.vertices {
        v.pos = (world * [4]f32{v.pos.x * 2 * half.x, v.pos.y * 2 * half.y, v.pos.z * 2 * half.z, 1}).xyz
        v.normal = linalg.normalize(nm * v.normal)
    }
    ve.r3d_model_add_mesh(m, name, &cube, material)
    ve.r3d_mesh_data_destroy(&cube)
}

@(export)
game_update :: proc(e: ^ve.Engine, dt: f64) {}

read_input :: proc(g: ^Game) -> (in_: Sim_Input) {
    held :: proc(g: ^Game, a: string) -> bool { return ve.input_action_held(&g.controls, &g.e.input, a) }
    // keys, d-pad and stick through the move axes (CONTROLS), length capped at 1
    in_.move = ve.input_axis_vector(&g.controls, &g.e.input, "move_side", "move_ahead")
    in_.run = held(g, "run")
    in_.jump = ve.input_action_pressed(&g.controls, &g.e.input, "jump")
    in_.cam_turn = ve.input_axis_value(&g.controls, &g.e.input, "turn") * 2 * STEP
    if held(g, "look_drag") { in_.cam_turn += ve.input_axis_value(&g.controls, &g.e.input, "mouse_look") * STEP }
    return
}

// The HUD reads the live action map, so its hints change with the bindings.
control_hint :: proc(controls: ^ve.Input_Action_Map) -> string {
    k :: ve.input_action_key_text
    return fmt.tprintf("%s%s%s%s move  ·  %s run  ·  %s jump  ·  %s/%s or right-drag camera  ·  %s save  ·  %s load  ·  %s menu",
        k(controls, "move_up"), k(controls, "move_left"), k(controls, "move_down"), k(controls, "move_right"),
        k(controls, "run"), k(controls, "jump"), k(controls, "turn_left"), k(controls, "turn_right"),
        k(controls, "save"), k(controls, "load"), k(controls, "pause"))
}

@(export)
game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    // menus first: while one is open the simulation waits (the HUD is in window pixels)
    paused := len(g.shot) == 0 && menu_update(g, 1)
    if !paused { quick_save_load(g) }
    g.notice_t = max(g.notice_t - f32(e.delta_time), 0)
    // fixed-step simulation, one step per 1/60 s of real time
    in_ := read_input(g)
    g.acc += e.delta_time
    if len(g.shot) > 0 { g.acc = g.shot_at > 0 ? 0 : f64(STEP) } // --at: game_init played up to that moment, hold it
    if paused { g.acc = 0; in_ = {} }
    if g.menu.open && ve.game_menu_page(&g.menu) == .Title { hero_step(g, f32(e.delta_time), still = true) } // breathing behind the title
    if g.scripted { in_ = smoke_input(g.sim.steps) } // --hot-check and --shot --at play the smoke route
    if in_.jump && g.sim.player.on_floor { ve.audio_mixer_play(&e.audio, &g.mixer, "land_0", .Sfx, 0.7) }
    for g.acc >= f64(STEP) {
        play_step(g, in_)
        in_.jump = false
        in_.cam_turn = 0
        g.acc -= f64(STEP)
    }

    ve.audio_mixer_step(&g.mixer, f32(e.delta_time))
    ve.audio_mixer_apply(&e.audio, &g.mixer)

    p := g.sim.player.pos
    g.orbit.target = p + {0, 1.4, 0}
    g.orbit.want_yaw = g.sim.yaw
    ve.r3d_orbit_camera_update(&g.orbit, f32(e.delta_time))
    ve.r3d_orbit_camera_apply(&g.orbit, &g.cam)

    r := g.r
    // the look with the render settings on it, at the quality tier's look
    ve.scene_gfx_look(&g.gfx, r, &g.env, g.look)
    // practical lights follow the look (ve.gl3d_env_light_add takes any point light)
    ve.gl3d_env_lights_clear(&g.env)
    if g.look.accent_light > 0 {
        for i in 0 ..< 2 { ve.gl3d_env_light_add(&g.env, {position = g.lamp_pos[i], color = g.look.accent[i] * g.look.accent_light, radius = 10}) }
    }
    // shadow cascades, then the frame: sky first, then the models
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, len(g.shot) > 0 ? f32(STEP) : f32(e.delta_time)) // probe GI, auto quality
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.level_gl, nil, linalg.MATRIX4F32_IDENTITY)
        ve.scene_level_draw(&g.sim.level, r, &g.pbr, shadow = true)
        ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.hero_gl, &g.hero.pose, g.hero.world)
        ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.lamps_gl, nil, linalg.MATRIX4F32_IDENTITY)
    }
    ve.gl3d_env_shadow_end(r)
    ve.scene_gfx_capture(&g.gfx, r, &g.env, g.cam.position, draw_probe, g) // a face of the live reflection probe
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.level_gl, nil, linalg.MATRIX4F32_IDENTITY)
    ve.scene_level_draw(&g.sim.level, r, &g.pbr)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.hero_gl, &g.hero.pose, g.hero.world)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.lamps_gl, nil, linalg.MATRIX4F32_IDENTITY)

    // HUD in the engine's HUD font (light ink, drop shadow); scale 1 = 12 px lines.
    // Every size and margin is in pixels of a 720p window times k, so it takes the
    // same share of the screen at any resolution.
    ui := &g.ui
    sw, sh := f32(r.width), f32(r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    ve.ui_text_scaled(ui, 24 * k, 20 * k, TITLE, ve.UI_HUD_INK, 2.5 * k, ve.UI_HUD_SHADOW)
    status := fmt.tprintf("%.1f m/s  ·  %s", ve.r3d_kcc_horizontal_speed(&g.sim.player), g.sim.player.on_floor ? "Grounded" : "Airborne")
    ve.ui_text_scaled(ui, 24 * k, 58 * k, status, ve.UI_HUD_INK, 1.75 * k, ve.UI_HUD_SHADOW)
    hint := control_hint(&g.controls)
    hs := ve.ui_text_size(ui, hint, 1.5 * k)
    ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 20 * k, hint, {200, 204, 212, 230}, 1.5 * k, ve.UI_HUD_SHADOW)
    if g.notice_t > 0 {
        ns := ve.ui_text_size(ui, g.notice, 2.5 * k)
        ve.ui_text_scaled(ui, (sw - ns.x) / 2, sh * 0.2, g.notice, ve.UI_HUD_INK, 2.5 * k, ve.UI_HUD_SHADOW)
    }
    menu_draw(g, ui, {sw, sh}, 2.25 * k)
    r.ui_cmds = ve.ui_end(ui)
    ve.gl3d_end_frame(r)

    g.frames += 1
    if len(g.hot_next) > 0 && g.frames == 45 { // --hot-check: new code from the next frame on
        e.hot_reload_request = g.hot_next
        g.hot_next = ""
    }
    if len(g.shot) > 0 && g.frames >= SHOT_FRAMES { // let auto exposure settle
        save_ppm(r, g.shot)
        e.running = false
        if e.config.enable_hot_reload { hot_check_report(g) }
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("__NAME__: cannot write", path) }
}

@(export)
game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.ui_destroy(&g.ui)
    ve.input_action_map_destroy(&g.controls)
    sim_destroy(&g.sim)
    ve.scene_gfx_destroy(&g.gfx)
    ve.gl3d_model_destroy(&g.level_gl)
    ve.gl3d_model_destroy(&g.hero_gl)
    ve.gl3d_model_destroy(&g.lamps_gl)
    ve.r3d_model_destroy(&g.level)
    ve.r3d_character_destroy(&g.hero)
    ve.r3d_model_destroy(&g.hero_model)
    ve.r3d_model_destroy(&g.lamps)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
    if e.config.enable_hot_reload { // the next code may have another Game layout
        free(g)
        e.user_data = nil
    }
}

@(export)
game_handle_event :: proc(e: ^ve.Engine, event: ^SDL.Event) -> bool {
    g := cast(^Game)e.user_data
    if event.type == .WINDOWEVENT && event.window.event == .RESIZED && g.r != nil {
        w, h := event.window.data1, event.window.data2
        if w > 0 && h > 0 { ve.gl3d_resize(g.r, w, h) }
    }
    return true
}

// F5 / F9: quick save and load in the per-user data directory.
quick_save_load :: proc(g: ^Game) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "__NAME__") }
    if ve.input_action_pressed(&g.controls, &g.e.input, "save") {
        w: ve.Ser_Writer
        defer ve.ser_writer_destroy(&w)
        sim_save(&g.sim, &w)
        err := ve.save_write(g.data_dir, "quick", SAVE_MAGIC, SAVE_VERSION, fmt.tprintf("%.0f s", g.sim.time), w.buf[:])
        g.notice = err == .None ? "Saved" : "Save failed"
        g.notice_t = 2
        ve.audio_mixer_play(&g.e.audio, &g.mixer, "click_0", .Ui)
    }
    if ve.input_action_pressed(&g.controls, &g.e.input, "load") {
        slot, err := ve.save_read(g.data_dir, "quick", SAVE_MAGIC)
        if err == .None {
            g.notice = slot.version == SAVE_VERSION && sim_load(&g.sim, slot.payload) ? (slot.recovered ? "Loaded (from backup)" : "Loaded") : "That save is from another version"
            ve.save_slot_destroy(&slot)
        } else {
            g.notice = err == .Not_Found ? fmt.tprintf("No save yet (%s)", ve.input_action_key_text(&g.controls, "save")) : "Save damaged"
        }
        g.notice_t = 2
        ve.audio_mixer_play(&g.e.audio, &g.mixer, "click_0", .Ui)
    }
}
