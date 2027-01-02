package modkit

// Window, camera, drawing and HUD: the keep's floor and its ring wall at
// dusk, braziers as point lights, the warden with a lantern and the sweep of
// a strike, wisps (glowing crystals in the colour game.json gives them, so a
// mod's colour shows) and brutes, bursts where they fall. The HUD shows the
// round, the mods' say() messages and the active mods; --view mods opens the
// mods panel (each mod's state, version, load order, what it patches and
// runs, problems and conflicts, the script budget in use). Reads the game and
// changes it only through play_frame (and the mods' reload between frames).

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
MOD_INK :: ve.Ui_Color{255, 196, 120, 255}

Mesh :: enum { Floor, Wall, Brazier, Warden, Sweep }

BRAZIERS :: 8

Game :: struct {
    e:        ^ve.Engine,
    r:        ^ve.GL3D_Renderer,
    pbr:      ve.GL3D_Pbr,
    env:      ve.GL3D_Env,
    ui:       ve.Ui,
    base:     ve.R3D_Look,
    models:   [Mesh]ve.R3D_Model,
    gls:      [Mesh]ve.GL3D_Model,
    kinds:    [dynamic]^Kind_Gl, // per enemy kind, remade each round (a mod may change the colours)
    burst:    ve.R3D_Emitter,
    embers:   ve.R3D_Emitter,
    cam:      ve.R3D_Camera,
    cam_pos:  [2]f32,
    play:     ^Play,
    round_seen: int,
    seed:     u64,
    shot:     Shot,
    rs:       ve.Render_Settings, // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
    gfx:      ve.Scene_Gfx,       // probe GI over the keep, the live reflection probe, auto quality
    look:     ve.R3D_Look,        // the dusk look (scene_gfx_look each frame)
    panel:    bool, // the mods panel (--view mods, F2 in a window)
    reloads:  int,
    frames:   int,
    frame_ms: [64]f64,
    time:     f32,
}

Kind_Gl :: struct { model: ve.R3D_Model, gm: ve.GL3D_Model }

run_window :: proc(width, height: i32, seed: u64, shot: Shot, mods_dir: string) {
    g := new(Game)
    defer free(g)
    g.seed, g.shot = seed, shot
    g.rs = ve.render_settings_load_args(os.args)
    g.panel = shot.view == "mods"
    e := ve.engine_init(ve.EngineConfig{
        title = TITLE, width = width, height = height,
        target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "modkit",
    })
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    run_mods_dir = mods_dir
    e.game_api = ve.GameAPI{init = game_init, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

run_mods_dir: string

Part :: struct { color: [3]f32, rough: f32, center, size: [3]f32, glow: [3]f32 }

boxes_model :: proc(m: ^ve.R3D_Model, parts: []Part, metallic: f32 = 0) {
    for p in parts {
        mt := ve.r3d_default_material()
        mt.base_color = {p.color.r, p.color.g, p.color.b, 1}
        mt.roughness = p.rough
        mt.metallic = metallic
        mt.emissive = p.glow
        append(&m.materials, mt)
        c := ve.r3d_mesh_cube()
        for &v in c.vertices { v.pos = v.pos * p.size + p.center }
        ve.r3d_model_add_mesh(m, "part", &c, len(m.materials) - 1)
        ve.r3d_mesh_data_destroy(&c)
    }
}

// A textured box: the surface's UVs tiled every `tile` metres.
surface_box :: proc(m: ^ve.R3D_Model, kind: ve.R3D_Surface_Kind, tint: [3]f32, center, size: [3]f32, tile: f32, seed: u32) {
    mi := ve.r3d_model_add_surface(m, kind, 256, seed, tint)
    c := ve.r3d_mesh_cube()
    for &v in c.vertices {
        v.pos = v.pos * size + center
        n := v.normal
        switch {
        case abs(n.y) > 0.5: v.uv = {v.pos.x, v.pos.z} / tile
        case abs(n.x) > 0.5: v.uv = {v.pos.z, v.pos.y} / tile
        case: v.uv = {v.pos.x, v.pos.y} / tile
        }
    }
    ve.r3d_model_add_mesh(m, "box", &c, mi)
    ve.r3d_mesh_data_destroy(&c)
}

models_make :: proc(g: ^Game) {
    surface_box(&g.models[.Floor], .Flagstones, {0.6, 0.58, 0.55}, {0, -0.5, 0}, {ARENA * 2 + 8, 1, ARENA * 2 + 8}, 2.5, 21)
    // one wall segment (the ring is 28 of them, turned)
    seg := 2 * math.PI * (ARENA + 0.6) / 28 + 0.15
    surface_box(&g.models[.Wall], .Flagstones, {0.5, 0.48, 0.46}, {0, 0.6, 0}, {seg, 1.2, 0.7}, 1.2, 22)
    brazier := [?]Part{
        {{0.18, 0.17, 0.16}, 0.6, {0, 0.6, 0}, {0.3, 1.2, 0.3}, {}},
        {{0.22, 0.2, 0.18}, 0.5, {0, 1.3, 0}, {0.7, 0.2, 0.7}, {}},
        {{1, 0.6, 0.25}, 0.5, {0, 1.5, 0}, {0.45, 0.2, 0.45}, {2.4, 1.1, 0.3}},
    }
    boxes_model(&g.models[.Brazier], brazier[:], 0.5)
    warden := [?]Part{
        {{0.16, 0.2, 0.3}, 0.7, {0, 0.75, 0}, {0.7, 1.1, 0.45}, {}},       // the cloak
        {{0.8, 0.68, 0.55}, 0.6, {0, 1.5, 0}, {0.34, 0.36, 0.34}, {}},     // the head
        {{0.1, 0.12, 0.2}, 0.7, {0, 1.72, 0}, {0.42, 0.12, 0.42}, {}},     // the hood
        {{0.55, 0.5, 0.42}, 0.4, {0.42, 0.9, -0.35}, {0.08, 0.08, 1.2}, {}}, // the staff
        {{1, 0.85, 0.5}, 0.3, {0.42, 1.55, -0.35}, {0.2, 0.22, 0.2}, {4, 3.2, 1.6}}, // the lantern
    }
    boxes_model(&g.models[.Warden], warden[:], 0.2)
    sweep := [?]Part{{{1, 0.9, 0.6}, 0.3, {0, 0.6, 0}, {1, 0.05, 0.12}, {3, 2.4, 1.2}}}
    boxes_model(&g.models[.Sweep], sweep[:])
    for k in Mesh { g.gls[k] = ve.gl3d_model_upload(&g.models[k]) }
}

// The enemy kinds' models, in the colours of this round's data.
kinds_make :: proc(g: ^Game) {
    kinds_forget(g)
    s := &g.play.sim
    for k in s.kinds {
        kg := new(Kind_Gl)
        c := k.def.color
        if k.name == "wisp" {
            mt := ve.r3d_default_material()
            mt.base_color = {c.r, c.g, c.b, 1}
            mt.roughness = 0.2
            mt.emissive = c * c * 1.6 // squared: saturated, so a mod's colour reads
            append(&kg.model.materials, mt)
            m := ve.r3d_mesh_crystal(6, k.def.radius * 1.3, k.def.radius * 2.2, k.def.radius * 1.6)
            ve.r3d_model_add_mesh(&kg.model, "wisp", &m, 0)
            ve.r3d_mesh_data_destroy(&m)
        } else {
            r := k.def.radius
            parts := [?]Part{
                {c * 0.6, 0.8, {0, r * 1.1, 0}, {r * 1.8, r * 2.2, r * 1.5}, {}},
                {c * 0.4, 0.8, {0, r * 2.5, -r * 0.2}, {r * 1.1, r * 0.8, r}, {}},
                {c, 0.3, {0, r * 2.55, -r * 0.72}, {r * 0.7, r * 0.15, 0.05}, c * 4}, // the eyes
            }
            boxes_model(&kg.model, parts[:])
        }
        kg.gm = ve.gl3d_model_upload(&kg.model)
        append(&g.kinds, kg)
    }
}

kinds_forget :: proc(g: ^Game) {
    for kg in g.kinds { ve.gl3d_model_destroy(&kg.gm); ve.r3d_model_destroy(&kg.model); free(kg) }
    clear(&g.kinds)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("modkit: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok || !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.base, _ = ve.r3d_look_by_name("clear_day")
    g.base.env.fog_density = 0.004
    g.base.env.fog_start = 30
    g.base.exposure *= 0.75
    g.base.saturation = max(g.base.saturation, 1) * 1.25
    clock: ve.Env_Clock
    ve.env_clock_set(&clock, 0, 19.3) // dusk: the braziers and the wisps carry the light
    g.look = ve.env_look_apply(g.base, ve.env_sky(clock), ve.Weather_Mix{cloud = 0.2, weight = 1, wind = 0.2})
    ve.ui_init(&g.ui)
    models_make(g)
    // the probes over the keep: the floor, the ring of wall and the braziers; the live probe over the middle
    ve.scene_gfx_init(&g.gfx, g.rs, &g.env, {-ARENA - 2, 0, -ARENA - 2}, {ARENA + 2, 5, ARENA + 2}, len(g.shot.path) > 0, 1.5, {0, 1.8, 0})
    ve.scene_gfx_add_model(&g.gfx, &g.models[.Floor], linalg.MATRIX4F32_IDENTITY)
    for i in 0 ..< 28 {
        a := f32(i) / 28 * math.TAU
        pos := [3]f32{math.sin(a), 0, math.cos(a)} * (ARENA + 0.6)
        ve.scene_gfx_add_model(&g.gfx, &g.models[.Wall], linalg.matrix4_translate_f32(pos) * linalg.matrix4_rotate_f32(a, {0, 1, 0}))
    }
    for i in 0 ..< BRAZIERS { ve.scene_gfx_add_model(&g.gfx, &g.models[.Brazier], linalg.matrix4_translate_f32(brazier_pos(i))) }
    ve.scene_level_add_gi(&studio_level, &g.gfx)
    ve.scene_gfx_build(&g.gfx)
    ve.scene_gfx_look(&g.gfx, g.r, &g.env, g.look)
    burst := ve.r3d_particles_sparks()
    burst.max = 500
    g.burst = ve.r3d_emitter_make(burst, {}, g.seed + 1)
    g.burst.on = false
    embers := ve.R3D_Emitter_Def{
        max = 240, rate = 40, life = {1, 2.2}, speed = {0.3, 1.1}, spread = 0.5, direction = {0, 1, 0}, box = {0.25, 0.05, 0.25},
        gravity = {0, 0.6, 0}, drag = 0.5, size_start = {0.05, 0.09}, size_end = {0.01, 0.03},
        color_start = {1, 0.6, 0.2, 1}, color_end = {1, 0.3, 0.05, 0}, blend = .Additive,
    }
    g.embers = ve.r3d_emitter_make(embers, {}, g.seed + 2)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(55)), near_z = 0.2, far_z = 400}
    shooting := len(g.shot.path) > 0
    g.play = new(Play)
    play_init(g.play, g.seed, shooting ? "" : ve.game_data_dir("voidengine", "modkit"), run_mods_dir) // shots never create the player's folder
    g.round_seen = g.play.rounds
    kinds_make(g)
    if !shooting {
        ve.game_menu_load(&g.play.menu, &sfx.mixer, e.window)
        ve.game_menu_open(&g.play.menu, .Title)
        sound_init(e)
        return
    }
    shot_setup(g)
}

// Bursts where enemies fell or reached the warden.
effects :: proc(g: ^Game, s: ^Sim) {
    for p in s.struck {
        g.burst.pos = {p.x, 0.6, p.y}
        ve.r3d_emitter_burst(&g.burst, 24)
    }
}

// A moment for a shot: by default 7 s in or later with enemies closing in
// (--at SECONDS stops at that time instead), a round played to a real end for
// --result, the second wave's scripted brute and its message for --view mods.
shot_setup :: proc(g: ^Game) {
    p := g.play
    if g.shot.menu == int(ve.Game_Menu_Page.Title) {
        ve.game_menu_open(&p.menu, .Title)
        return
    }
    play_new_round(p)
    g.round_seen = p.rounds
    kinds_make(g)
    pl := Pilot{good = g.shot.result != .Lose}
    s := &p.sim
    for i := 0; i < 60 * int(TIME_LIMIT + 5) && s.outcome == .None; i += 1 {
        sim_step(s, pilot_input(&pl, s))
        effects(g, s)
        ve.r3d_emitter_step(&g.burst, STEP)
        if g.shot.result != .None { continue }
        if g.panel {
            if s.wave >= 2 && s.mod_spawns > 0 && len(s.rt.messages) > 0 && s.rt.messages[len(s.rt.messages) - 1].left < 2.2 { break }
            continue
        }
        if g.shot.at >= 0 { if s.time >= g.shot.at { break } } else if s.time >= 7 && closing(s) >= 3 && s.swing < 0.1 { break }
    }
    if g.shot.result != .None && s.outcome != .None {
        if s.outcome == .Win { p.wins += 1 }
        ve.game_flow_finish(&p.flow, s.outcome)
        result_open(p)
    }
    if g.shot.menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(g.shot.menu)) }
}

// Enemies within 6 m of the warden.
closing :: proc(s: ^Sim) -> int {
    n := 0
    for e in s.enemies { if linalg.length(e.pos - s.pos) < 6 { n += 1 } }
    return n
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
        a := g.time * 0.05 + 0.6
        look_at(&g.cam, {math.sin(a) * 26, 14, math.cos(a) * 26}, {0, 0, 0})
        return
    }
    // high behind the warden, following half way
    want := s.pos * 0.55
    if dt <= 0 { g.cam_pos = want }
    g.cam_pos = linalg.lerp(g.cam_pos, want, 1 - math.exp(-dt * 4))
    c := g.cam_pos
    look_at(&g.cam, {c.x, 13, c.y + 11.5}, {c.x, 0, c.y - 0.5})
}

// The live reflection probe's face: the keep from the probe (r.camera).
draw_probe :: proc(user: rawptr) {
    g := cast(^Game)user
    draw_scene(g, false)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
}

draw_scene :: proc(g: ^Game, shadow: bool) {
    s := &g.play.sim
    draw :: proc(g: ^Game, gm: ^ve.GL3D_Model, m: linalg.Matrix4f32, shadow: bool) {
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, gm, nil, m) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, gm, nil, m) }
    }
    if !shadow { draw(g, &g.gls[.Floor], linalg.MATRIX4F32_IDENTITY, false) }
    for i in 0 ..< 28 {
        a := f32(i) / 28 * math.TAU
        pos := [3]f32{math.sin(a), 0, math.cos(a)} * (ARENA + 0.6)
        draw(g, &g.gls[.Wall], linalg.matrix4_translate_f32(pos) * linalg.matrix4_rotate_f32(a, {0, 1, 0}), shadow)
    }
    for i in 0 ..< BRAZIERS {
        draw(g, &g.gls[.Brazier], linalg.matrix4_translate_f32(brazier_pos(i)), shadow)
    }
    if g.play.flow.state == .Title { return }
    w := linalg.matrix4_translate_f32({s.pos.x, 0, s.pos.y}) * linalg.matrix4_rotate_f32(-s.facing, {0, 1, 0})
    draw(g, &g.gls[.Warden], w, shadow)
    if !shadow && s.swing < 0.18 {
        // the sweep: a ring of bright slats out to the strike's reach, fading
        r := s.data.player.strike_radius
        k := 1 - s.swing / 0.18
        for i in 0 ..< 20 {
            a := f32(i) / 20 * math.TAU + s.swing * 8
            m := linalg.matrix4_translate_f32({s.pos.x + math.sin(a) * r * (0.6 + 0.4 * (1 - k)), 0, s.pos.y + math.cos(a) * r * (0.6 + 0.4 * (1 - k))}) *
                linalg.matrix4_rotate_f32(a + math.PI / 2, {0, 1, 0}) * linalg.matrix4_scale_f32({r * 0.32 * k + 0.05, 1, 1})
            draw(g, &g.gls[.Sweep], m, false)
        }
    }
    for e, i in s.enemies {
        if e.kind >= len(g.kinds) { continue }
        bob := f32(0)
        if s.kinds[e.kind].name == "wisp" { bob = 0.7 + 0.2 * math.sin(s.time * 5 + f32(i)) }
        to := s.pos - e.pos
        yaw := math.atan2(to.x, to.y)
        m := linalg.matrix4_translate_f32({e.pos.x, bob, e.pos.y}) * linalg.matrix4_rotate_f32(yaw + math.PI, {0, 1, 0})
        if e.flash > 0 { m = m * linalg.matrix4_scale_f32(1.15) }
        draw(g, &g.kinds[e.kind].gm, m, shadow)
    }
}

brazier_pos :: proc(i: int) -> [3]f32 {
    a := (f32(i) + 0.5) / BRAZIERS * math.TAU
    return {math.sin(a), 0, math.cos(a)} * (ARENA - 1.2)
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    t0 := time.tick_now()
    dt := f32(e.delta_time)
    p := g.play
    shooting := len(g.shot.path) > 0
    g.time += shooting ? 0 : dt
    if !shooting {
        if ve.input_action_pressed(&p.controls, &e.input, "mods_panel") { g.panel = !g.panel }
        // mods edited on disk play at once (the scripts reload, the data on the next round)
        if p.sim.mods_on && ve.mod_runtime_poll_reload(&p.sim.rt) { g.reloads += 1 }
        play_frame(p, &e.input, dt, &sfx.mixer, e.window)
        if p.quit { e.running = false }
        sound_step(p, dt)
        effects(g, &p.sim)
    }
    s := &p.sim
    if p.rounds != g.round_seen {
        kinds_make(g)
        g.round_seen = p.rounds
    }
    r := g.r
    ve.r3d_emitter_step(&g.burst, shooting ? 0 : dt)
    // embers over the braziers (one emitter walked round them)
    for i in 0 ..< BRAZIERS {
        g.embers.pos = brazier_pos(i) + {0, 1.6, 0}
        ve.r3d_emitter_step(&g.embers, shooting ? (g.frames == 0 ? 0.25 : 0) : dt / BRAZIERS)
    }
    place_camera(g, shooting ? 0 : dt)
    ve.scene_gfx_look(&g.gfx, r, &g.env, g.look)
    ve.gl3d_env_lights_clear(&g.env)
    for i in 0 ..< BRAZIERS { ve.gl3d_env_light_add(&g.env, {position = brazier_pos(i) + {0, 1.9, 0}, radius = 8, color = {2.0, 1.2, 0.5}}) }
    if p.flow.state != .Title {
        ve.gl3d_env_light_add(&g.env, {position = {s.pos.x + 0.4, 1.7, s.pos.y}, radius = 6, color = {1.6, 1.3, 0.8}})
        // the nearest wisps glow on the floor
        Near :: struct { d: f32, i: int }
        near := make([dynamic]Near, context.temp_allocator)
        for en, i in s.enemies { if s.kinds[en.kind].name == "wisp" { append(&near, Near{linalg.length(en.pos - s.pos), i}) } }
        slice.sort_by(near[:], proc(a, b: Near) -> bool { return a.d < b.d })
        for n in near[:min(len(near), 10)] {
            en := s.enemies[n.i]
            c := s.kinds[en.kind].def.color
            ve.gl3d_env_light_add(&g.env, {position = {en.pos.x, 0.9, en.pos.y}, radius = 3.5, color = c * 1.4})
        }
    }
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, shooting ? 1.0 / 60 : dt)
    for cc in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, cc) { continue }
        ve.gl3d_env_shadow_begin(&g.env, cc)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[cc])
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
    ve.gl3d_particles_submit(r, &g.embers)
    ve.gl3d_particles_submit(r, &g.burst)
    draw_hud(g)
    ve.gl3d_end_frame(r)
    if g.frames < len(g.frame_ms) { g.frame_ms[g.frames] = time.duration_milliseconds(time.tick_since(t0)) }
    g.frames += 1
    if shooting && g.frames >= 60 {
        save_ppm(g, r, g.shot.path)
        e.running = false
    }
}

mod_state_name :: proc(st: ve.Mod_State) -> string {
    switch st {
    case .Ok: return "on"
    case .Disabled: return "off"
    case .Broken: return "broken"
    case .Missing_Dependency: return "missing a dependency"
    case .Duplicate: return "duplicate"
    case .Cycle: return "load order cycle"
    }
    return "?"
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
    playing := p.flow.state != .Title && !p.result.open
    if playing {
        ve.ui_text_scaled(ui, 24 * k, 18 * k, TITLE, INK, 2.2 * k, SHADE)
        wave := s.wave > 0 ? fmt.tprintf("Wave %d of %d", s.wave, len(s.data.waves)) : "The first wave is coming"
        ve.ui_text_scaled(ui, 24 * k, 52 * k, fmt.tprintf("%s  ·  %d left  ·  %d struck down  ·  score %d", wave, len(s.enemies) + len(s.queue), s.kills, s.score), INK, 1.35 * k, SHADE)
        ve.ui_text_scaled(ui, 24 * k, 80 * k, "Health", INK, 1.2 * k, SHADE)
        ve.ui_bar(ui, {100 * k, 83 * k, 220 * k, 12 * k}, s.hp / s.data.player.hp)
        // the mods' messages, top middle
        if s.mods_on {
            y := 22 * k
            for m in s.rt.messages {
                t := fmt.tprintf("%s   [%s]", m.text, m.mod)
                ts := ve.ui_text_size(ui, t, 1.45 * k)
                a := u8(clamp(m.left * 2, 0, 1) * 255)
                ve.ui_rect(ui, {(sw - ts.x) / 2 - 10 * k, y - 5 * k, ts.x + 20 * k, ts.y + 10 * k}, {20, 14, 10, a / 2})
                ve.ui_text_scaled(ui, (sw - ts.x) / 2, y, t, {MOD_INK.r, MOD_INK.g, MOD_INK.b, a}, 1.45 * k, SHADE)
                y += ts.y + 14 * k
            }
        }
        // the active mods, bottom left
        ml := mods_line(s)
        ve.ui_text_scaled(ui, 24 * k, sh - 64 * k, ml, s.mods_on ? MOD_INK : ve.Ui_Color{200, 200, 205, 220}, 1.1 * k, SHADE)
        hint := fmt.tprintf("%s%s%s%s move  ·  %s strike  ·  %s mods  ·  hold every wave",
            key(p, "up"), key(p, "left"), key(p, "down"), key(p, "right"), key(p, "strike"), key(p, "mods_panel"))
        hs := ve.ui_text_size(ui, hint, 1.05 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 12 * k, hint, {215, 218, 225, 230}, 1.05 * k, SHADE)
    }
    if g.panel && p.flow.state != .Title { mods_panel(g, k) }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
    if p.menu.open && ve.game_menu_page(&p.menu) == .Title {
        t := p.wins > 0 ? fmt.tprintf("Wins this session: %d", p.wins) : s.data.title_line
        ts := ve.ui_text_size(ui, t, 1.4 * k)
        ve.ui_text_scaled(ui, (sw - ts.x) / 2, sh - 110 * k, t, ve.Ui_Color{255, 210, 120, 255}, 1.4 * k, SHADE)
        ml := mods_line(s)
        ms := ve.ui_text_size(ui, ml, 1.1 * k)
        ve.ui_text_scaled(ui, (sw - ms.x) / 2, sh - 80 * k, ml, MOD_INK, 1.1 * k, SHADE)
    }
}

mods_line :: proc(s: ^Sim) -> string {
    if !s.mods_on { return "No mods: the game as shipped" }
    if s.mods.found == 0 { return "No mods found" }
    sb := strings.builder_make(context.temp_allocator)
    strings.write_string(&sb, s.mods.active == 1 ? "1 mod: " : fmt.tprintf("%d mods: ", s.mods.active))
    for mi, n in s.set.order {
        m := &s.set.mods[mi]
        if n > 0 { strings.write_string(&sb, ", ") }
        fmt.sbprintf(&sb, "%s %s", m.manifest.name != "" ? m.manifest.name : m.manifest.id, m.manifest.version)
    }
    if s.mods.active < s.mods.found { fmt.sbprintf(&sb, "  (%d off or broken)", s.mods.found - s.mods.active) }
    return strings.to_string(sb)
}

// The mods panel: every mod found, in load order first.
mods_panel :: proc(g: ^Game, k: f32) {
    ui := &g.ui
    s := &g.play.sim
    sw := f32(g.r.width)
    w, x, y := 520 * k, sw - 544 * k, 120 * k
    lines := make([dynamic]struct { t: string, c: ve.Ui_Color, sc: f32 }, context.temp_allocator)
    add :: proc(l: ^[dynamic]struct { t: string, c: ve.Ui_Color, sc: f32 }, t: string, c: ve.Ui_Color, sc: f32 = 1.1) { append(l, struct { t: string, c: ve.Ui_Color, sc: f32 }{t, c, sc}) }
    add(&lines, "Mods", INK, 1.6)
    if !s.mods_on {
        add(&lines, "Playing without mods (--no-mods)", INK)
    } else {
        add(&lines, fmt.tprintf("Folder: %s", short_path(s.set.dir)), {190, 192, 200, 230}, 0.95)
        listed := make([dynamic]int, context.temp_allocator)
        for mi in s.set.order { append(&listed, mi) }
        for _, mi in s.set.mods { if !slice.contains(listed[:], mi) { append(&listed, mi) } }
        for mi, n in listed {
            m := &s.set.mods[mi]
            mf := &m.manifest
            ok := m.state == .Ok
            add(&lines, fmt.tprintf("%d. %s %s  (%s)  %s", n + 1, mf.name != "" ? mf.name : mf.id, mf.version, mf.id, mod_state_name(m.state)), ok ? MOD_INK : ve.Ui_Color{255, 120, 110, 255}, 1.2)
            if len(mf.description) > 0 { add(&lines, fmt.tprintf("   %s", mf.description), {205, 205, 210, 230}, 0.9) }
            for name, file in mf.data { add(&lines, fmt.tprintf("   patches %s with %s", name, file), {205, 215, 230, 240}, 0.95) }
            for f in mf.scripts { add(&lines, fmt.tprintf("   runs %s", f), {205, 215, 230, 240}, 0.95) }
            for pr in m.problems { add(&lines, fmt.tprintf("   ! %s", pr), {255, 130, 120, 255}, 0.95) }
        }
        for c in s.set.conflicts { add(&lines, fmt.tprintf("Conflict: %s %s: %s over %s", c.file, c.key, c.second, c.first), {255, 170, 110, 255}, 0.95) }
        for r in s.set.report { add(&lines, fmt.tprintf("! %s", r), {255, 130, 120, 255}, 0.95) }
        add(&lines, fmt.tprintf("Scripts: %d running  ·  peak %d of %d instructions a step  ·  loaded in %.2f ms", s.mods.scripts, s.script_peak, s.rt.limits.instructions, s.mods.load_us / 1000), {205, 215, 230, 240}, 0.95)
        for e in s.rt.errors { add(&lines, fmt.tprintf("! %s", e), {255, 130, 120, 255}, 0.9) }
        wa := s.kinds[max(kind_index(s, "wisp"), 0)].def
        add(&lines, fmt.tprintf("This round: %d waves  ·  wisps at %.1f m/s  ·  reach %.1f m  ·  healed %.0f  ·  %d spawned by scripts",
            len(s.data.waves), wa.speed, s.data.player.strike_radius, s.mod_heal, s.mod_spawns), {205, 215, 230, 240}, 0.95)
    }
    h := f32(24) * k
    for l in lines { h += ve.ui_text_size(ui, l.t, l.sc * k).y + 7 * k }
    ve.ui_rect(ui, {x - 14 * k, y - 12 * k, w + 28 * k, h}, {12, 12, 18, 205})
    for l in lines {
        t := l.t
        // keep long lines inside the panel
        for len(t) > 8 && ve.ui_text_size(ui, t, l.sc * k).x > w { t = fmt.tprintf("%s…", t[:len(t) - 5]) }
        ve.ui_text_scaled(ui, x, y, t, l.c, l.sc * k, SHADE)
        y += ve.ui_text_size(ui, t, l.sc * k).y + 7 * k
    }
}

// The last two parts of a path (".../modkit/mods"): enough to tell which folder, without the user's home.
short_path :: proc(p: string) -> string {
    seps := 0
    for i := len(p) - 1; i >= 0; i -= 1 {
        if p[i] == '/' || p[i] == '\\' {
            seps += 1
            if seps == 2 { return fmt.tprintf("...%s", p[i:]) }
        }
    }
    return p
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("modkit: cannot write", path) }
    fmt.printfln("KEEP shot=%s", path)
    frame_line(g)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.scene_gfx_destroy(&g.gfx)
    kinds_forget(g)
    delete(g.kinds)
    ve.r3d_emitter_destroy(&g.burst); ve.r3d_emitter_destroy(&g.embers)
    if g.play != nil { play_destroy(g.play); free(g.play) }
    for k in Mesh { ve.gl3d_model_destroy(&g.gls[k]); ve.r3d_model_destroy(&g.models[k]) }
    ve.ui_destroy(&g.ui)
    ve.scene_level_destroy(&studio_level)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}

// frame_line prints the CPU time of the shot frames (frame 0 apart).
frame_line :: proc(g: ^Game) {
    n := min(g.frames, len(g.frame_ms))
    if n < 2 { return }
    v := make([]f64, n - 1, context.temp_allocator)
    copy(v, g.frame_ms[1:n])
    slice.sort(v)
    s := &g.play.sim
    fmt.printfln("KEEP frames=%d first_ms=%.2f frame_ms p50=%.2f p95=%.2f max=%.2f enemies=%d mods=%d scripts=%d",
        n, g.frame_ms[0], v[len(v) / 2], v[len(v) * 95 / 100], v[len(v) - 1], len(s.enemies), s.mods.active, s.mods.scripts)
}
