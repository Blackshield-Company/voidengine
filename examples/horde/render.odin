package horde

// Window, camera, drawing and HUD (gl3d: PBR, cascaded shadows, sky; the
// horde through the instancing path, gl3d_inst.odin). Reads the game
// (game.odin, menus.odin) and changes it only through play_frame with the
// frame's input. The auto quality governor (quality_auto.odin) runs on the
// frame times in Auto unless the Settings page locks it; its tier sets the
// instance knobs and the shadow cascades redrawn (quality_scale.odin). The
// simulation's crowd rate stays fixed so a seed plays the same at any tier.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import ctime "core:time"
import gl "vendor:OpenGL"
import SDL "vendor:sdl2"
import ve "voidengine:core"

Kind :: enum { Man, Ember, Heart, Bolt, Blade, Stone }

Game :: struct {
    e:       ^ve.Engine,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    look:    ve.R3D_Look,
    ui:      ve.Ui,
    man:     ve.R3D_Model,
    bake:    ve.R3D_Anim_Bake,
    pal:     ve.GL3D_Anim_Palette,
    models:  [Kind]ve.R3D_Model,
    gls:     [Kind]ve.GL3D_Model,
    kind_id: [Kind]int,
    ground:  ve.R3D_Model,
    ground_gl: ve.GL3D_Model,
    inst:    ve.Inst_Set,
    quality: ve.R3D_Quality_Auto,
    cam:     ve.R3D_Camera,
    focus:   [2]f32,
    play:    ^Play,
    seed:    u64,
    shot:    Shot,
    frames:  int,
    time:    f32,
    rs:      ve.Render_Settings, // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
    gfx:     ve.Scene_Gfx,       // probe GI over the ring, the live reflection probe (its tier follows g.quality)
    cap_models: []^ve.GL3D_Model, // this frame's instanced draw, for the live probe
    cap_pals:   []^ve.GL3D_Anim_Palette,
    // bench
    b_ms:    [dynamic]f64,
    b_last:  ctime.Tick,
}

run_window :: proc(width, height: i32, seed: u64, shot: Shot) {
    g := new(Game)
    defer free(g)
    g.seed, g.shot = seed, shot
    g.rs = ve.render_settings_load_args(os.args)
    e := ve.engine_init(ve.EngineConfig{
        title = TITLE, width = width, height = height,
        target_fps = shot.bench ? 1000 : 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = shot.bench ? 0 : 1, app_id = "horde",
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

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("horde: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok || !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.look, _ = ve.r3d_look_by_name("templar_dusk")
    ve.gl3d_look_apply(g.r, &g.env, g.look, .Medium)
    ve.ui_init(&g.ui)
    // the horde: the engine mannequin, baked once, drawn instanced
    ve.r3d_mannequin_build(&g.man)
    ve.r3d_anim_bake(&g.bake, &g.man, 30)
    g.gls[.Man] = ve.gl3d_model_upload(&g.man)
    g.pal = ve.gl3d_anim_palette_upload(&g.bake)
    ve.inst_set_init(&g.inst)
    rigid := [?]struct { k: Kind, mat: ve.R3D_Material }{
        {.Ember, material({1, 0.55, 0.15}, 0.4, 0, {6, 2.6, 0.5})},
        {.Heart, material({1, 0.15, 0.2}, 0.4, 0, {7, 0.8, 1.2})},
        {.Bolt, material({0.5, 0.9, 1}, 0.3, 0, {3, 7, 9})},
        {.Blade, material({1, 0.85, 0.4}, 0.3, 0.6, {8, 5, 1.2})},
        {.Stone, material({0.38, 0.37, 0.36}, 0.92)},
    }
    for c in rigid { m := ve.r3d_mesh_cube(); mesh_model(&g.models[c.k], &m, c.mat); g.gls[c.k] = ve.gl3d_model_upload(&g.models[c.k]) }
    for k in Kind {
        ve.gl3d_model_enable_instancing_ext(&g.pbr, &g.gls[k])
        g.kind_id[k] = k == .Man ? ve.inst_kind_from_model(&g.inst, "mannequin", &g.man, &g.bake) : ve.inst_kind_from_model(&g.inst, fmt.tprint(k), &g.models[k])
    }
    // the ground: a moor in the dusk
    plane := ve.r3d_mesh_plane(220, 8)
    mesh_model(&g.ground, &plane, material({0.2, 0.24, 0.15}, 0.97))
    g.ground_gl = ve.gl3d_model_upload(&g.ground)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(55)), near_z = 0.3, far_z = 600}

    shooting := len(g.shot.path) > 0 || g.shot.bench
    // probe GI over the moor inside the stone ring (the ground and the standing stones); the live probe over the middle.
    // One governor: g.quality drives Scene_Gfx's tier (game_render).
    ve.scene_gfx_init(&g.gfx, g.rs, &g.env, {-ARENA_R - 4, 0.3, -ARENA_R - 4}, {ARENA_R + 4, 6, ARENA_R + 4}, true, 2, {0, 1.6, 0})
    ve.scene_gfx_add_model(&g.gfx, &g.ground, linalg.MATRIX4F32_IDENTITY)
    for k in 0 ..< STONES { ve.scene_gfx_add_model(&g.gfx, &g.models[.Stone], stone_matrix(k)) }
    ve.scene_level_add_gi(&studio_level, &g.gfx)
    ve.scene_gfx_build(&g.gfx)
    g.play = new(Play)
    play_init(g.play, g.seed, shooting ? "" : ve.game_data_dir("voidengine", "horde")) // shots never create the player's folder
    // the render settings start the governor (tier, range, mode); the player's Settings page still overrides them in play
    ve.r3d_quality_auto_init(&g.quality, g.rs.tier, g.rs.target_fps > 0 ? f32(g.rs.target_fps) : 60)
    g.quality.min_tier, g.quality.max_tier = g.rs.tier_min, g.rs.tier_max
    if g.rs.quality == .Fixed { g.quality.mode = .Fixed }
    if shooting && !g.shot.bench {
        g.quality.mode = .Fixed
        shot_setup(g) // shots hold the High tier: the same picture on every machine
        return
    }
    if g.shot.bench {
        play_new_round(g.play)
        fmt.printfln("HORDE gl renderer=%s version=%s offscreen=%s", gl.GetString(gl.RENDERER), gl.GetString(gl.VERSION), os.get_env("SDL_VIDEODRIVER", context.temp_allocator))
        g.b_last = ctime.tick_now()
        return
    }
    ve.game_menu_load(&g.play.menu, &sfx.mixer, e.window)
    ve.r3d_quality_auto_configure(&g.quality, g.play.menu.settings, 0)
    title_preroll(g.play)
    ve.game_menu_open(&g.play.menu, .Title)
    sound_init(e)
}

// A believable moment for a shot: the title over a round under way, a round
// at --at seconds (the good pilot), or played to a real end for --result
// (win: the good pilot until dawn; lose: the keeper stops fighting at 55 s).
shot_setup :: proc(g: ^Game) {
    p := g.play
    if g.shot.menu == int(ve.Game_Menu_Page.Title) {
        title_preroll(p)
        ve.game_menu_open(&p.menu, .Title)
        g.focus = p.sim.player.pos
        return
    }
    play_new_round(p)
    pl := Pilot{good = true}
    at := g.shot.at >= 0 ? g.shot.at : f32(72)
    for i := 0; i < int(DAWN / STEP) * 2 && p.sim.outcome == .None; i += 1 {
        in_ := pilot_input(&pl, &p.sim)
        if g.shot.result == .Lose && p.sim.time > 55 && !p.sim.choosing { in_ = {} }
        sim_step(&p.sim, in_)
        if g.shot.result == .None && p.sim.time >= at && !p.sim.choosing { break }
    }
    if g.shot.result != .None && p.sim.outcome != .None {
        ve.game_flow_finish(&p.flow, p.sim.outcome)
        result_open(p)
    }
    if g.shot.menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(g.shot.menu)) }
    g.focus = p.sim.player.pos
}

look_at :: proc(cam: ^ve.R3D_Camera, from, at: [3]f32) {
    d := linalg.normalize(at - from)
    cam.position = from
    cam.yaw = math.atan2(d.x, -d.z)
    cam.pitch = math.asin(clamp(d.y, -1, 1))
}

place_camera :: proc(g: ^Game, dt: f32) {
    p := g.play
    pp := p.sim.player.pos
    g.focus += (pp - g.focus) * min(dt * 6, 1)
    if g.frames == 0 { g.focus = pp }
    f := [3]f32{g.focus.x, 0, g.focus.y}
    if p.flow.state == .Title {
        a := g.time * 0.05 + 0.6
        look_at(&g.cam, f + [3]f32{math.sin(a) * 26, 15, math.cos(a) * 26}, f + {0, 1, 0})
        return
    }
    look_at(&g.cam, f + {0, 19, 12.5}, f + {0, 0, 1.2})
}

FOE_TINT := [Foe_Kind][4]f32{
    .Grunt  = {0.55, 0.5, 0.48, 1},
    .Runner = {0.85, 0.45, 0.2, 1},
    .Brute  = {0.45, 0.3, 0.6, 1},
    .Warden = {0.25, 0.08, 0.1, 1},
}

xform :: proc(pos: [2]f32, y, yaw, scale: f32) -> linalg.Matrix4f32 {
    return linalg.matrix4_translate_f32({pos.x, y, pos.y}) * linalg.matrix4_rotate_f32(yaw, {0, 1, 0}) * linalg.matrix4_scale_f32({scale, scale, scale})
}

// Everything that moves into the instance set: the horde, the keeper, the
// fallen (their death clip once), embers, hearts, bolts, blades, the stones.
fill_instances :: proc(g: ^Game) {
    s := &g.play.sim
    is := &g.inst
    ve.inst_set_clear(is)
    C :: ve.R3D_Mannequin_Clip
    man := g.kind_id[.Man]
    t := s.time
    for &f, i in s.foes {
        a := &s.crowd.agents[i]
        st := FOE[f.kind]
        speed := linalg.length(a.vel)
        clip := C.Idle
        ct := t + f.phase
        switch {
        case f.attacking: clip = .Attack
        case speed > 2.8: clip = .Run; ct = t * speed / 3.2 + f.phase
        case speed > 0.3: clip = .Walk; ct = t * speed / 1.5 + f.phase
        }
        tint := FOE_TINT[f.kind]
        v := 0.85 + 0.3 * f32((int(f.id) * 2654435761) >> 7 & 255) / 255
        tint.rgb *= v
        if f.flash > 0 { tint = {2.2, 2, 1.8, 1} }
        ve.inst_set_add(is, man, xform(a.pos, 0, f.yaw, st.scale), tint, int(clip), ct)
    }
    for c in s.corpses {
        tint := FOE_TINT[c.kind] * {0.6, 0.6, 0.6, 1}
        sink := max(c.t - 1.0, 0) * 0.9 // into the ground after the fall
        ve.inst_set_add(is, man, xform(c.pos, -sink, c.yaw, FOE[c.kind].scale), tint, int(C.Die), c.t, true)
    }
    p := &s.player
    speed := linalg.length(p.vel)
    pclip := speed > 6 ? C.Run : (speed > 0.3 ? C.Walk : C.Idle)
    ptint := [4]f32{1.25, 1.05, 0.6, 1}
    if p.hurt < 0.15 { ptint = {2.4, 0.6, 0.5, 1} }
    ve.inst_set_add(is, man, xform(p.pos, 0, p.facing, 1.05), ptint, int(pclip), t * max(speed, 1.5) / 1.5)
    for gm in s.gems {
        k := gm.heart ? Kind.Heart : Kind.Ember
        sz: f32 = gm.heart ? 0.42 : (gm.xp > 1 ? 0.38 : 0.24)
        h := f32(u32(transmute(u32)gm.pos.x * 2654435761) >> 20) / 4096
        m := linalg.matrix4_translate_f32({gm.pos.x, 0.35 + 0.1 * math.sin(t * 3 + h * 6), gm.pos.y}) * linalg.matrix4_rotate_f32(t * 2 + h * 6, {0, 1, 0}) *
            linalg.matrix4_rotate_f32(0.6, {1, 0, 1}) * linalg.matrix4_scale_f32({sz, sz, sz})
        ve.inst_set_add(is, g.kind_id[k], m)
    }
    for b in s.bolts {
        yaw := math.atan2(b.vel.x, b.vel.y)
        m := linalg.matrix4_translate_f32({b.pos.x, 1.1, b.pos.y}) * linalg.matrix4_rotate_f32(yaw, {0, 1, 0}) * linalg.matrix4_scale_f32({0.12, 0.12, 0.9})
        ve.inst_set_add(is, g.kind_id[.Bolt], m)
    }
    nb := p.ups[.Blades]
    for k in 0 ..< nb {
        bp := blade_pos(p, k, nb)
        m := linalg.matrix4_translate_f32({bp.x, 0.9, bp.y}) * linalg.matrix4_rotate_f32(t * 9, {0, 1, 0}) * linalg.matrix4_scale_f32({0.9, 0.08, 0.22})
        ve.inst_set_add(is, g.kind_id[.Blade], m)
    }
    for k in 0 ..< STONES { ve.inst_set_add(is, g.kind_id[.Stone], stone_matrix(k)) }
}

STONES :: 44

// The k-th standing stone of the ring.
stone_matrix :: proc(k: int) -> linalg.Matrix4f32 {
    a := f32(k) / STONES * math.TAU
    h := 2.2 + 1.1 * f32((k * 7919) % 5) / 4
    pos := [2]f32{math.cos(a), math.sin(a)} * (ARENA_R + 1.2)
    return linalg.matrix4_translate_f32({pos.x, h / 2 - 0.2, pos.y}) * linalg.matrix4_rotate_f32(-a + 0.2 * f32(k % 3), {0, 1, 0}) * linalg.matrix4_scale_f32({1.1, h, 2.2})
}

draw_world :: proc(g: ^Game) {
    r := g.r
    s := &g.play.sim
    k := ve.r3d_quality_scale(&g.quality)
    ve.r3d_quality_scale_apply_inst(k, &g.inst)
    fill_instances(g)
    vp := ve.r3d_camera_view_proj(&g.cam, f32(r.width) / f32(r.height), false)
    fr := ve.r3d_frustum_from_matrix(vp)
    ve.inst_set_build(&g.inst, g.cam.position, &fr, jobs_get())
    models := make([]^ve.GL3D_Model, len(Kind), context.temp_allocator)
    pals := make([]^ve.GL3D_Anim_Palette, len(Kind), context.temp_allocator)
    for kk in Kind { models[g.kind_id[kk]] = &g.gls[kk] }
    pals[g.kind_id[.Man]] = &g.pal
    g.cap_models, g.cap_pals = models, pals
    g.gfx.quality.tier = g.quality.tier // the one governor
    ve.scene_gfx_look(&g.gfx, r, &g.env, g.look)
    ve.gl3d_env_lights_clear(&g.env)
    p := &s.player
    ve.gl3d_env_light_add(&g.env, ve.R3D_Point_Light{position = {p.pos.x, 2.4, p.pos.y}, radius = 14, color = {4.5, 2.6, 0.9}})
    if p.nova_t >= 0 {
        ve.gl3d_env_light_add(&g.env, ve.R3D_Point_Light{position = {p.pos.x, 1.2, p.pos.y}, radius = nova_radius(p) * 2, color = {6, 4, 1.5} * (1 - p.nova_t / 0.45)})
    }
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, f32(g.e.delta_time)) // the tier comes from g.quality (Fixed here)
    ground := linalg.MATRIX4F32_IDENTITY
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        ve.scene_level_draw(&studio_level, g.r, &g.pbr, shadow = true)
        if c < k.shadow_cascades { ve.gl3d_inst_draw(r, &g.pbr, &g.inst, models, pals, true) }
    }
    ve.gl3d_env_shadow_end(r)
    ve.scene_gfx_capture(&g.gfx, r, &g.env, g.cam.position, proc(user: rawptr) {
        g := cast(^Game)user
        ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.ground_gl, nil, linalg.MATRIX4F32_IDENTITY)
        ve.scene_level_draw(&studio_level, g.r, &g.pbr)
        ve.gl3d_inst_draw(g.r, &g.pbr, &g.inst, g.cap_models, g.cap_pals)
    }, g)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.ground_gl, nil, ground)
    ve.gl3d_inst_draw(r, &g.pbr, &g.inst, models, pals)
    // the nova's ring, the pickup reach
    if p.nova_t >= 0 { ring(r, p.pos, nova_radius(p) * min(p.nova_t / 0.2, 1), {3, 2.2, 0.8, 1}, 0.15) }
    ring(r, p.pos, p.magnet, {0.9, 0.6, 0.2, 0.35}, 0.04)
}

ring :: proc(r: ^ve.GL3D_Renderer, c: [2]f32, radius: f32, col: [4]f32, y: f32) {
    N :: 40
    for i in 0 ..< N {
        a0 := f32(i) / N * math.TAU
        a1 := f32(i + 1) / N * math.TAU
        ve.gl3d_debug_line(r, {c.x + math.cos(a0) * radius, y, c.y + math.sin(a0) * radius}, {c.x + math.cos(a1) * radius, y, c.y + math.sin(a1) * radius}, col)
    }
}

INK :: ve.Ui_Color{236, 232, 222, 255}
DIM :: ve.Ui_Color{170, 165, 155, 255}
SHADE :: ve.Ui_Color{0, 0, 0, 210}

draw_hud :: proc(g: ^Game) {
    ui := &g.ui
    p := g.play
    s := &p.sim
    pl := &s.player
    sw, sh := f32(g.r.width), f32(g.r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    defer g.r.ui_cmds = ve.ui_end(ui)
    key :: proc(p: ^Play, a: string) -> string { return ve.input_action_key_text(&p.controls, a) } // follows rebinding
    if p.flow.state != .Title {
        ve.ui_text_scaled(ui, 24 * k, 16 * k, TITLE, INK, 2.1 * k, SHADE)
        left := max(DAWN - s.time, 0)
        ve.ui_text_scaled(ui, 24 * k, 50 * k, fmt.tprintf("Dawn in %d:%02d", int(left) / 60, int(left) % 60), {255, 205, 120, 255}, 1.6 * k, SHADE)
        // health and embers
        bx, by, bw := 24 * k, 84 * k, 300 * k
        ve.ui_bar(ui, {bx, by, bw, 16 * k}, clamp(pl.hp / pl.max_hp, 0, 1), 0, ve.Ui_Bar_Style{fill = {220, 70, 60, 255}, back = {30, 20, 20, 220}, border = {120, 90, 80, 220}, border_px = 1})
        ve.ui_text_scaled(ui, bx + bw + 10 * k, by - 1 * k, fmt.tprintf("%.0f / %.0f", max(pl.hp, 0), pl.max_hp), INK, 1.15 * k, SHADE)
        ve.ui_bar(ui, {bx, by + 24 * k, bw, 10 * k}, clamp(f32(pl.xp) / f32(pl.next_xp), 0, 1), 0, ve.Ui_Bar_Style{fill = {255, 170, 60, 255}, back = {30, 24, 14, 220}, border = {120, 100, 70, 220}, border_px = 1})
        ve.ui_text_scaled(ui, bx + bw + 10 * k, by + 20 * k, fmt.tprintf("Level %d", pl.level), INK, 1.15 * k, SHADE)
        ve.ui_text_scaled(ui, bx, by + 44 * k, fmt.tprintf("Felled %d  ·  foes %d", s.kills, len(s.foes)), DIM, 1.2 * k, SHADE)
        // abilities
        ab :: proc(ui: ^ve.Ui, x, y, k: f32, name, keyname: string, cd, full: f32) {
            ready := cd <= 0
            col := ready ? ve.Ui_Color{150, 230, 255, 255} : ve.Ui_Color{120, 120, 130, 255}
            ve.ui_text_scaled(ui, x, y, fmt.tprintf("%s [%s] %s", name, keyname, ready ? "ready" : fmt.tprintf("%.1f s", cd)), col, 1.2 * k, SHADE)
        }
        ab(ui, bx, by + 70 * k, k, "Nova", key(p, "nova"), pl.nova_cd, NOVA_COOLDOWN)
        ab(ui, bx, by + 92 * k, k, "Dash", key(p, "dash"), pl.dash_cd, DASH_COOLDOWN)
        // the Warden's health, top middle
        for &f in s.foes {
            if f.kind != .Warden { continue }
            ww := 420 * k
            ve.ui_text_scaled(ui, (sw - ve.ui_text_size(ui, "THE WARDEN", 1.4 * k).x) / 2, 14 * k, "THE WARDEN", {255, 120, 110, 255}, 1.4 * k, SHADE)
            ve.ui_bar(ui, {(sw - ww) / 2, 42 * k, ww, 12 * k}, f.hp / FOE[.Warden].hp, 0, ve.Ui_Bar_Style{fill = {200, 40, 50, 255}, back = {30, 14, 16, 220}, border = {140, 80, 80, 220}, border_px = 1})
        }
        // quality and the instancing stats, top right
        st := g.inst.stats
        lines := [?]string{
            fmt.tprintf("Quality %s  ·  %v", g.quality.mode == .Auto ? "Auto" : (g.quality.mode == .Fixed ? "Fixed" : "Off"), g.quality.tier),
            fmt.tprintf("%d units  ·  %d visible  ·  %d draws", st.submitted, st.visible, st.draw_calls),
            fmt.tprintf("LOD %d / %d / %d / %d", st.by_lod[0], st.by_lod[1], st.by_lod[2], st.by_lod[3]),
        }
        y := 16 * k
        for l in lines {
            ts := ve.ui_text_size(ui, l, 1.1 * k)
            ve.ui_text_scaled(ui, sw - ts.x - 24 * k, y, l, DIM, 1.1 * k, SHADE)
            y += 20 * k
        }
        if s.choosing && !p.result.open { draw_offer(g, ui, k, sw, sh) }
        hint := fmt.tprintf("%s%s%s%s move  ·  %s dash  ·  %s nova  ·  bolts and blades fire on their own  ·  %s pause",
            key(p, "up"), key(p, "left"), key(p, "down"), key(p, "right"), key(p, "dash"), key(p, "nova"), key(p, "pause"))
        hs := ve.ui_text_size(ui, hint, 1.1 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 12 * k, hint, {215, 212, 205, 230}, 1.1 * k, SHADE)
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
    if p.menu.open && ve.game_menu_page(&p.menu) == .Title {
        t := "Hold the lantern until dawn: the horde comes on its own; you move, dash and set off the nova"
        ts := ve.ui_text_size(ui, t, 1.3 * k)
        ve.ui_text_scaled(ui, (sw - ts.x) / 2, sh - 70 * k, t, {255, 210, 140, 255}, 1.3 * k, SHADE)
    }
}

// The level-up offer: three cards, picked with pick_1..3.
draw_offer :: proc(g: ^Game, ui: ^ve.Ui, k, sw, sh: f32) {
    p := g.play
    s := &p.sim
    cw, ch := 300 * k, 120 * k
    gap := 24 * k
    x0 := (sw - 3 * cw - 2 * gap) / 2
    y0 := sh * 0.36
    head := "Level up: pick one"
    hs := ve.ui_text_size(ui, head, 2 * k)
    ve.ui_text_scaled(ui, (sw - hs.x) / 2, y0 - 50 * k, head, {255, 215, 130, 255}, 2 * k, SHADE)
    for i in 0 ..< 3 {
        u := s.offer[i]
        x := x0 + f32(i) * (cw + gap)
        ve.ui_rect(ui, {x, y0, cw, ch}, {20, 16, 12, 225})
        ve.ui_rect(ui, {x, y0, cw, 3 * k}, {255, 170, 60, 255})
        ve.ui_text_scaled(ui, x + 14 * k, y0 + 14 * k, fmt.tprintf("[%s]  %s", ve.input_action_key_text(&p.controls, fmt.tprintf("pick_%d", i + 1)), UPGRADE_NAMES[u]), INK, 1.45 * k)
        ve.ui_text_scaled(ui, x + 14 * k, y0 + 48 * k, UPGRADE_TEXT[u], DIM, 1.15 * k)
        ve.ui_text_scaled(ui, x + 14 * k, y0 + 80 * k, fmt.tprintf("rank %d / %d", s.player.ups[u], UPGRADE_MAX), DIM, 1.05 * k)
    }
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    dt := f32(e.delta_time)
    p := g.play
    shooting := len(g.shot.path) > 0
    if g.shot.bench {
        bench_frame(g, e)
        return
    }
    g.time += shooting ? 0 : dt
    if !shooting {
        play_frame(p, &e.input, dt, &sfx.mixer, e.window)
        if p.quit { e.running = false }
        if p.quality_changed {
            p.quality_changed = false
            ve.r3d_quality_auto_configure(&g.quality, p.menu.settings, g.quality.target_fps)
        }
        if ve.game_flow_playing(&p.flow) && !p.menu.open { ve.r3d_quality_auto_frame(&g.quality, dt * 1000, -1, dt) }
        sound_step(p, dt)
    }
    place_camera(g, shooting ? 0 : dt)
    draw_world(g)
    draw_hud(g)
    ve.gl3d_end_frame(g.r)
    g.frames += 1
    if shooting && g.frames >= 60 { // let auto exposure settle
        save_ppm(g.r, g.shot.path)
        st := g.inst.stats
        fmt.printfln("HORDE shot foes=%d time=%.1fs tier=%v %s", len(p.sim.foes), p.sim.time, g.quality.tier, ve.inst_stats_line(st))
        fmt.println(ve.scene_gfx_readout(&g.gfx))
        e.running = false
    }
}

// The bench: one simulation step a frame with the good pilot, the governor in
// Auto on the measured frame time (glFinish), from the High tier.
bench_frame :: proc(g: ^Game, e: ^ve.Engine) {
    p := g.play
    s := &p.sim
    pl := Pilot{good = true}
    sim_step(s, pilot_input(&pl, s))
    for s.choosing { sim_step(s, pilot_input(&pl, s)) }
    g.time = s.time
    place_camera(g, STEP)
    draw_world(g)
    draw_hud(g)
    ve.gl3d_end_frame(g.r)
    gl.Finish()
    now := ctime.tick_now()
    ms := ctime.duration_milliseconds(ctime.tick_diff(g.b_last, now))
    g.b_last = now
    g.frames += 1
    if g.frames > 30 {
        before := g.quality.tier
        if ve.r3d_quality_auto_frame(&g.quality, f32(ms), -1, f32(ms) / 1000) {
            fmt.printfln("HORDE quality step t=%.1fs foes=%d %v -> %v reason=\"%s\"", s.time, len(s.foes), before, g.quality.tier, ve.r3d_quality_reason(&g.quality))
        }
        append(&g.b_ms, ms)
    }
    at := g.shot.at >= 0 ? g.shot.at : DAWN - 1
    if s.time >= at || s.outcome != .None {
        v := slice.clone(g.b_ms[:], context.temp_allocator)
        slice.sort(v)
        pct :: proc(v: []f64, q: f64) -> f64 { return len(v) == 0 ? 0 : v[min(len(v) - 1, int(f64(len(v)) * q))] }
        fmt.printfln("HORDE bench seed=%d sim=%.1fs frames=%d peak_foes=%d end_tier=%v steps=%d frame_p50_ms=%.2f frame_p95_ms=%.2f crowd_ms=%.2f %s",
            g.seed, s.time, g.frames, s.peak, g.quality.tier, g.quality.steps, pct(v, 0.5), pct(v, 0.95), s.crowd.step_ms, ve.inst_stats_line(g.inst.stats))
        e.running = false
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("horde: cannot write", path) }
    fmt.printfln("HORDE shot=%s", path)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    if g.play != nil { play_destroy(g.play); free(g.play) }
    delete(g.b_ms)
    ve.inst_set_destroy(&g.inst)
    ve.gl3d_anim_palette_destroy(&g.pal)
    ve.r3d_anim_bake_destroy(&g.bake)
    for k in Kind { ve.gl3d_model_destroy(&g.gls[k]); ve.r3d_model_destroy(&g.models[k]) }
    ve.r3d_model_destroy(&g.man)
    ve.gl3d_model_destroy(&g.ground_gl)
    ve.r3d_model_destroy(&g.ground)
    ve.ui_destroy(&g.ui)
    ve.scene_gfx_destroy(&g.gfx)
    ve.scene_level_destroy(&studio_level)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}
