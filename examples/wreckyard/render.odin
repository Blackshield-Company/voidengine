package wreckyard

// Window, camera, drawing and HUD: the yard (a dirt floor, the concrete
// barrier and the mesh fence over it), the cover drawn piece by piece from
// fracture3d (intact pieces where they stand, loose ones where their bodies
// are), the cars, chips and dust where pieces break and sparks where cars hit
// (r3d_particles), soot marks on the ground (gl3d_decals), smoke from wrecks.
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

Mesh :: enum { Car0, Car1, Car2, Car3, Wreck, Floor, Barrier, Post, Rail }

CAR_COLORS := [CARS][3]f32{{0.85, 0.62, 0.12}, {0.62, 0.22, 0.12}, {0.15, 0.45, 0.55}, {0.35, 0.38, 0.32}}

Piece_Gl :: struct { id: u32, gm: ve.GL3D_Model, model: ve.R3D_Model }

Game :: struct {
    e:       ^ve.Engine,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    ui:      ve.Ui,
    base:    ve.R3D_Look,
    models:  [Mesh]ve.R3D_Model,
    gls:     [Mesh]ve.GL3D_Model,
    pieces:  [dynamic]^Piece_Gl, // one per fracture piece (by index; on the heap: the GL model keeps a pointer to its source)
    sparks:  ve.R3D_Emitter,
    chips:   ve.R3D_Emitter,
    dust:    ve.R3D_Emitter,
    smoke:   [CARS]ve.R3D_Emitter,
    decals:  [dynamic]ve.R3D_Decal,
    cam:     ve.R3D_Camera,
    cam_pos: [3]f32,
    cam_set: bool,
    play:    ^Play,
    round_seen: int,
    seed:    u64,
    shot:    Shot,
    rs:      ve.Render_Settings, // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
    gfx:     ve.Scene_Gfx,       // probe GI over the yard, the live reflection probe, auto quality
    gfx_static: int,             // static cover pieces in the probes' mesh (-1: not built)
    look:    ve.R3D_Look,        // the yard's late-afternoon look (scene_gfx_look each frame)
    focus:   [3]f32, // the fracture view: the break it looks at
    focus_on: bool,
    frames:  int,
    frame_ms: [64]f64,
    time:    f32,
}

run_window :: proc(width, height: i32, seed: u64, shot: Shot) {
    g := new(Game)
    defer free(g)
    g.seed, g.shot = seed, shot
    g.rs = ve.render_settings_load_args(os.args)
    g.gfx_static = -1
    e := ve.engine_init(ve.EngineConfig{
        title = TITLE, width = width, height = height,
        target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "wreckyard",
    })
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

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
        // planar UVs from the face's axes, in metres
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
    car :: proc(body: [3]f32) -> [8]Part {
        dark := [3]f32{0.06, 0.06, 0.07}
        return {
            {body, 0.45, {0, 0.05, 0}, {1.8, 0.55, 4.0}, {}},              // the body
            {body * 0.7, 0.4, {0, 0.52, -0.3}, {1.5, 0.45, 1.8}, {}},      // the cabin
            {{0.15, 0.2, 0.25}, 0.15, {0, 0.55, 0.62}, {1.4, 0.32, 0.05}, {}}, // the windscreen
            {{0.5, 0.5, 0.52}, 0.35, {0, 0.05, 2.05}, {1.9, 0.35, 0.18}, {}},  // the ram bar
            {dark, 0.9, {0.95, -0.2, 1.2}, {0.3, 0.7, 0.7}, {}},
            {dark, 0.9, {-0.95, -0.2, 1.2}, {0.3, 0.7, 0.7}, {}},
            {dark, 0.9, {0.95, -0.2, -1.4}, {0.3, 0.7, 0.7}, {}},
            {dark, 0.9, {-0.95, -0.2, -1.4}, {0.3, 0.7, 0.7}, {}},
        }
    }
    for k in 0 ..< CARS {
        parts := car(CAR_COLORS[k])
        boxes_model(&g.models[Mesh(int(Mesh.Car0) + k)], parts[:], 0.4)
    }
    wreck := car({0.09, 0.08, 0.07})
    boxes_model(&g.models[.Wreck], wreck[:])
    surface_box(&g.models[.Floor], .Ground, {0.62, 0.52, 0.4}, {0, -0.5, 0}, {YARD * 2 + 60, 1, YARD * 2 + 60}, 6, 11)
    // the barrier: one side, along x
    surface_box(&g.models[.Barrier], .Flagstones, {0.62, 0.62, 0.6}, {0, BARRIER_H / 2, 0}, {YARD * 2 + 1.6, BARRIER_H, 0.8}, 2, 12)
    post := [?]Part{{{0.3, 0.3, 0.32}, 0.4, {0, FENCE_H / 2, 0}, {0.12, FENCE_H, 0.12}, {}}}
    boxes_model(&g.models[.Post], post[:], 0.8)
    rail := [?]Part{{{0.35, 0.35, 0.37}, 0.4, {0, 0, 0}, {1, 0.06, 0.06}, {}}}
    boxes_model(&g.models[.Rail], rail[:], 0.8)
    for k in Mesh { g.gls[k] = ve.gl3d_model_upload(&g.models[k]) }
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("wreckyard: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok || !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.base, _ = ve.r3d_look_by_name("clear_day")
    g.base.env.fog_density = 0.003
    g.base.env.fog_start = 50
    clock: ve.Env_Clock
    ve.env_clock_set(&clock, 0, 16.6) // late afternoon: long shadows across the yard
    g.look = ve.env_look_apply(g.base, ve.env_sky(clock), ve.Weather_Mix{cloud = 0.3, weight = 1, wind = 0.3})
    // the probes cover the yard inside the barrier, the live probe sits over its middle
    ve.scene_gfx_init(&g.gfx, g.rs, &g.env, {-YARD - 2, 0, -YARD - 2}, {YARD + 2, 7, YARD + 2}, len(g.shot.path) > 0, 2.5, {0, 2, 0})
    ve.scene_gfx_look(&g.gfx, g.r, &g.env, g.look)
    ve.ui_init(&g.ui)
    models_make(g)
    sparks := ve.r3d_particles_sparks()
    sparks.max = 400
    g.sparks = ve.r3d_emitter_make(sparks, {}, g.seed + 1)
    g.sparks.on = false
    chips := ve.R3D_Emitter_Def{
        max = 400, life = {0.6, 1.4}, speed = {2, 6}, spread = 1.2, gravity = {0, -9.8, 0}, drag = 0.4,
        size_start = {0.05, 0.11}, size_end = {0.04, 0.08}, color_start = {0.45, 0.25, 0.18, 1}, color_end = {0.35, 0.22, 0.16, 1},
        blend = .Alpha, floor = 0.02, floor_on = true,
    }
    g.chips = ve.r3d_emitter_make(chips, {}, g.seed + 2)
    g.chips.on = false
    dust := ve.R3D_Emitter_Def{
        max = 300, life = {1.5, 3}, speed = {0.3, 1.5}, spread = math.PI, box = {0.6, 0.4, 0.6}, gravity = {0, 0.3, 0}, drag = 0.9,
        size_start = {0.4, 0.8}, size_end = {1.4, 2.2}, color_start = {0.6, 0.55, 0.48, 0.45}, color_end = {0.6, 0.55, 0.5, 0},
        blend = .Alpha,
    }
    g.dust = ve.r3d_emitter_make(dust, {}, g.seed + 3)
    g.dust.on = false
    for &sm, i in g.smoke {
        d := ve.r3d_particles_smoke()
        sm = ve.r3d_emitter_make(d, {}, g.seed + 10 + u64(i))
        sm.on = false
    }
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(62)), near_z = 0.2, far_z = 900}
    shooting := len(g.shot.path) > 0
    g.play = new(Play)
    play_init(g.play, g.seed, shooting ? "" : ve.game_data_dir("voidengine", "wreckyard")) // shots never create the player's folder
    g.round_seen = g.play.rounds
    if !shooting {
        ve.game_menu_load(&g.play.menu, &sfx.mixer, e.window)
        ve.game_menu_open(&g.play.menu, .Title)
        sound_init(e)
        return
    }
    shot_setup(g)
}

// Effects for what happened (the breaks of this frame, the hits).
effects :: proc(g: ^Game, breaks: []ve.Frac_Event, events: bit_set[Sim_Event]) {
    s := &g.play.sim
    for ev in breaks {
        g.chips.pos = ev.pos
        g.chips.def.direction = ev.normal + {0, 0.6, 0}
        ve.r3d_emitter_burst(&g.chips, 10)
        g.dust.pos = ev.pos
        ve.r3d_emitter_burst(&g.dust, ev.kind == .Crumble ? 6 : 3)
        if ev.kind == .Break && len(g.decals) < 48 {
            h := u32(ev.piece) * 2654435761
            append(&g.decals, ve.R3D_Decal{center = {ev.pos.x, 0, ev.pos.z}, half = {1.1 + ev.size, 0.6, 1.1 + ev.size}, yaw = f32(h % 628) / 100, kind = .Soot, opacity = 0.7, seed = f32(h % 97)})
        }
    }
    if .Hit in events {
        // sparks between the two nearest cars
        best, bd := [2]int{0, 1}, f32(1e9)
        for i in 0 ..< CARS { for j in i + 1 ..< CARS {
            d := linalg.length(s.cars[i].v.pos - s.cars[j].v.pos)
            if d < bd { best, bd = {i, j}, d }
        } }
        g.sparks.pos = (s.cars[best[0]].v.pos + s.cars[best[1]].v.pos) / 2 + {0, 0.4, 0}
        ve.r3d_emitter_burst(&g.sparks, 40)
    }
}

// A believable moment for a shot: by default another car right in front of
// yours, 6 s in or later (--at SECONDS
// stops at that time instead), a round played to a real end for --result,
// a wall the moment a car smashes through it for --view fracture.
shot_setup :: proc(g: ^Game) {
    p := g.play
    if g.shot.menu == int(ve.Game_Menu_Page.Title) {
        ve.game_menu_open(&p.menu, .Title)
        return
    }
    play_new_round(p)
    g.round_seen = p.rounds
    pl := Pilot{good = g.shot.result != .Lose, target = -1}
    s := &p.sim
    frac := g.shot.view == "fracture"
    after := -1
    for i := 0; i < 60 * int(TIME_LIMIT + 5) && s.outcome == .None; i += 1 {
        sim_step(s, pilot_input(&pl, s))
        // the last second of effects, so the shot has its chips, dust and sparks in the air
        effects(g, s.breaks[:], s.events)
        ve.r3d_emitter_step(&g.sparks, STEP); ve.r3d_emitter_step(&g.chips, STEP); ve.r3d_emitter_step(&g.dust, STEP)
        if g.shot.result != .None { continue }
        if frac {
            if after < 0 {
                for ev in s.breaks { if ev.kind == .Break && s.fw.stats.breaks >= 4 { after = 10; g.focus = ev.pos } }
            } else {
                after -= 1
                if after == 0 { break }
            }
            continue
        }
        if g.shot.at >= 0 { if s.time >= g.shot.at { break } } else if s.time >= 6 && near_fight(s) { break }
    }
    if frac { g.focus_on = true }
    if g.shot.result != .None && s.outcome != .None {
        if s.outcome == .Win { p.wins += 1 }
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
        a := g.time * 0.05 + 0.5
        look_at(&g.cam, {math.sin(a) * 46, 22, math.cos(a) * 46}, {0, 0, 0})
        g.cam_set = false
        return
    }
    if g.focus_on {
        // side-on to the break, a little above
        d := g.focus.xz
        l := linalg.length(d)
        out := l > 1 ? d / l : [2]f32{0, 1}
        side := [2]f32{-out.y, out.x}
        from := g.focus + {side.x * 7 + out.x * 3, 2.6, side.y * 7 + out.y * 3}
        look_at(&g.cam, from, g.focus + {0, 0.6, 0})
        return
    }
    c := &s.cars[0]
    f := ve.r3d_vehicle_forward(&c.v)
    want := c.v.pos - f * 9 + {0, 4, 0}
    lim := YARD + 6
    want.x = clamp(want.x, -lim, lim)
    want.z = clamp(want.z, -lim, lim)
    if !g.cam_set || dt <= 0 { g.cam_pos = want; g.cam_set = true }
    g.cam_pos = linalg.lerp(g.cam_pos, want, 1 - math.exp(-dt * 5))
    look_at(&g.cam, g.cam_pos, c.v.pos + f * 5 + {0, 0.5, 0})
}

car_matrix :: proc(v: ^ve.R3D_Vehicle) -> linalg.Matrix4f32 {
    return linalg.matrix4_translate_f32(v.pos) * linalg.matrix4_rotate_f32(v.yaw, {0, 1, 0}) *
        linalg.matrix4_rotate_f32(-v.pitch, {1, 0, 0}) * linalg.matrix4_rotate_f32(v.roll, {0, 0, 1})
}

PIECE_COLORS := [2][3]f32{{0.56, 0.27, 0.19}, {0.55, 0.55, 0.53}}

// The GL model of piece i (made when first seen; remade when another piece takes the index: ids are unique).
piece_gl :: proc(g: ^Game, i: int) -> ^ve.GL3D_Model {
    fw := &g.play.sim.fw
    for len(g.pieces) <= i { append(&g.pieces, new(Piece_Gl)) }
    pg := g.pieces[i]
    p := &fw.pieces[i]
    if pg.id == p.id + 1 { return &pg.gm }
    if pg.id != 0 { ve.gl3d_model_destroy(&pg.gm); ve.r3d_model_destroy(&pg.model) }
    pg^ = {}
    kind := cover_kind(p.structure)
    mt := ve.r3d_default_material()
    // a little variation per piece, like bricks of one wall
    h := f32((p.id * 2654435761) % 100) / 100
    c := PIECE_COLORS[kind] * (0.85 + 0.3 * h)
    mt.base_color = {c.r, c.g, c.b, 1}
    mt.roughness = 0.9
    append(&pg.model.materials, mt)
    m := ve.frac_piece_mesh(p)
    ve.r3d_model_add_mesh(&pg.model, "piece", &m, 0)
    ve.r3d_mesh_data_destroy(&m)
    pg.gm = ve.gl3d_model_upload(&pg.model)
    pg.id = p.id + 1
    return &pg.gm
}

pieces_forget :: proc(g: ^Game) {
    for pg in g.pieces {
        if pg.id != 0 { ve.gl3d_model_destroy(&pg.gm); ve.r3d_model_destroy(&pg.model) }
        free(pg)
    }
    clear(&g.pieces)
}

// The probes' mesh: the floor, the four barriers and every cover piece still
// standing. Rebuilt when cover breaks or falls; the probes round the breaks
// relight over the next frames (the rest keep their light).
gfx_static :: proc(g: ^Game) {
    s := &g.play.sim
    n := 0
    for &p in s.fw.pieces { if p.state == .Static { n += 1 } }
    if n == g.gfx_static || !g.rs.gi { return }
    first := g.gfx_static < 0
    g.gfx_static = n
    ve.scene_gfx_clear_static(&g.gfx)
    ve.scene_gfx_add_model(&g.gfx, &g.models[.Floor], linalg.MATRIX4F32_IDENTITY)
    for side in 0 ..< 4 {
        a := f32(side) * math.PI / 2
        mid := linalg.matrix4_translate_f32({math.sin(a) * (YARD + 0.4), 0, math.cos(a) * (YARD + 0.4)})
        ve.scene_gfx_add_model(&g.gfx, &g.models[.Barrier], mid * linalg.matrix4_rotate_f32(a, {0, 1, 0}))
    }
    for &p, i in s.fw.pieces {
        if p.state != .Static { continue }
        piece_gl(g, i)
        ve.scene_gfx_add_model(&g.gfx, &g.pieces[i].model, ve.frac_piece_matrix(&s.fw, &s.bw, i))
    }
    ve.scene_level_add_gi(&studio_level, &g.gfx)
    ve.scene_gfx_build(&g.gfx, rebake = first) // after a break keep the light: only the probes round the breaks retrace
    if first { return }
    for ev in g.play.breaks { ve.scene_gfx_mark_dirty(&g.gfx, ev.pos, 4) }
}

// The live reflection probe's face: the yard from the probe (r.camera).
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
    // the barrier and the fence
    for side in 0 ..< 4 {
        a := f32(side) * math.PI / 2
        rot := linalg.matrix4_rotate_f32(a, {0, 1, 0})
        mid := linalg.matrix4_translate_f32({math.sin(a) * (YARD + 0.4), 0, math.cos(a) * (YARD + 0.4)})
        draw(g, &g.gls[.Barrier], mid * rot, shadow)
        if shadow { continue }
        for k := -YARD; k <= YARD; k += 4 {
            pos := [3]f32{math.sin(a) * (YARD + 0.4), 0, math.cos(a) * (YARD + 0.4)} + [3]f32{math.cos(a), 0, -math.sin(a)} * k
            draw(g, &g.gls[.Post], linalg.matrix4_translate_f32(pos), false)
        }
        for y in ([2]f32{2.6, FENCE_H}) {
            draw(g, &g.gls[.Rail], linalg.matrix4_translate_f32({math.sin(a) * (YARD + 0.4), y, math.cos(a) * (YARD + 0.4)}) * rot * linalg.matrix4_scale_f32({YARD * 2, 1, 1}), false)
        }
    }
    // the cover, piece by piece
    for &p, i in s.fw.pieces {
        if p.state == .Gone { continue }
        c := ve.frac_piece_centre(&s.fw, &s.bw, i)
        if linalg.length(c - g.cam.position) > 160 { continue }
        draw(g, piece_gl(g, i), ve.frac_piece_matrix(&s.fw, &s.bw, i), shadow)
    }
    if g.play.flow.state == .Title && !g.focus_on { return }
    for &c, i in s.cars {
        mesh := c.dead ? Mesh.Wreck : Mesh(int(Mesh.Car0) + i)
        draw(g, &g.gls[mesh], car_matrix(&c.v), shadow)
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
        effects(g, p.breaks[:], p.events)
    }
    s := &p.sim
    if p.rounds != g.round_seen {
        pieces_forget(g)
        clear(&g.decals)
        g.cam_set = false
        g.round_seen = p.rounds
        g.gfx_static = -1 // a new yard: the probes bake again
        ve.scene_gfx_rebake(&g.gfx)
    }
    r := g.r
    fdt := shooting ? f32(0) : dt
    ve.r3d_emitter_step(&g.sparks, fdt); ve.r3d_emitter_step(&g.chips, fdt); ve.r3d_emitter_step(&g.dust, fdt)
    for &sm, i in g.smoke {
        sm.on = s.cars[i].dead && p.flow.state != .Title
        sm.pos = s.cars[i].v.pos + {0, 0.8, 0}
        ve.r3d_emitter_step(&sm, shooting ? (g.frames == 0 ? 2.0 : 0) : dt)
    }
    place_camera(g, shooting ? 0 : dt)
    aspect := f32(r.width) / f32(r.height)
    gfx_static(g)
    ve.scene_gfx_look(&g.gfx, r, &g.env, g.look)
    ve.gl3d_env_lights_clear(&g.env)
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
    _ = aspect
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
    draw_scene(g, false)
    if p.flow.state != .Title { ve.gl3d_decals_submit(r, g.decals[:]) }
    ve.gl3d_particles_submit(r, &g.dust)
    ve.gl3d_particles_submit(r, &g.chips)
    ve.gl3d_particles_submit(r, &g.sparks)
    for &sm in g.smoke { if len(sm.particles) > 0 { ve.gl3d_particles_submit(r, &sm) } }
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
    if p.flow.state != .Title && !p.result.open && !g.focus_on {
        left := max(TIME_LIMIT - s.time, 0)
        ve.ui_text_scaled(ui, 24 * k, 18 * k, TITLE, INK, 2.2 * k, SHADE)
        ve.ui_text_scaled(ui, 24 * k, 52 * k, fmt.tprintf("%d:%02d  ·  %d cars running", int(left) / 60, int(left) % 60, alive_count(s)), INK, 1.4 * k, SHADE)
        // every car's health, top right
        for &c, i in s.cars {
            y := 18 * k + f32(i) * 26 * k
            x := sw - 300 * k
            col := CAR_COLORS[i]
            name := c.dead ? fmt.tprintf("%s  (wrecked)", CAR_NAMES[i]) : CAR_NAMES[i]
            ve.ui_rect(ui, {x, y + 2 * k, 12 * k, 12 * k}, {u8(col.r * 255), u8(col.g * 255), u8(col.b * 255), 255})
            ve.ui_text_scaled(ui, x + 18 * k, y, name, c.dead ? ve.Ui_Color{170, 170, 170, 220} : INK, 1.15 * k, SHADE)
            ve.ui_bar(ui, {x + 150 * k, y + 3 * k, 130 * k, 10 * k}, c.hp / HP_MAX)
        }
        me := &s.cars[0]
        intact, total := cover_left(s)
        ve.ui_text_scaled(ui, 24 * k, 80 * k, fmt.tprintf("%.0f km/h  ·  dealt %.0f  ·  smashed %d  ·  cover %d / %d", ve.r3d_vehicle_speed(&me.v) * 3.6, me.dealt, me.smashed, intact, total), {220, 222, 228, 240}, 1.15 * k, SHADE)
        hint := fmt.tprintf("%s accelerate  ·  %s reverse  ·  %s%s steer  ·  %s handbrake  ·  hit them with your nose",
            key(p, "accelerate"), key(p, "reverse"), key(p, "steer_left"), key(p, "steer_right"), key(p, "handbrake"))
        hs := ve.ui_text_size(ui, hint, 1.05 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 12 * k, hint, {215, 218, 225, 230}, 1.05 * k, SHADE)
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
    if p.menu.open && ve.game_menu_page(&p.menu) == .Title {
        t := p.wins > 0 ? fmt.tprintf("Wins this session: %d", p.wins) : "Four cars, one yard: last car standing"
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("wreckyard: cannot write", path) }
    fmt.printfln("WRECK shot=%s", path)
    frame_line(g)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.scene_gfx_destroy(&g.gfx)
    pieces_forget(g)
    delete(g.pieces)
    delete(g.decals)
    ve.r3d_emitter_destroy(&g.sparks); ve.r3d_emitter_destroy(&g.chips); ve.r3d_emitter_destroy(&g.dust)
    for &sm in g.smoke { ve.r3d_emitter_destroy(&sm) }
    if g.play != nil { play_destroy(g.play); free(g.play) }
    for k in Mesh { ve.gl3d_model_destroy(&g.gls[k]); ve.r3d_model_destroy(&g.models[k]) }
    ve.ui_destroy(&g.ui)
    ve.scene_level_destroy(&studio_level)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}

// frame_line prints the CPU time of the shot frames (frame 0, which uploads the pieces, apart).
frame_line :: proc(g: ^Game) {
    n := min(g.frames, len(g.frame_ms))
    if n < 2 { return }
    v := make([]f64, n - 1, context.temp_allocator)
    copy(v, g.frame_ms[1:n])
    slice.sort(v)
    st := &g.play.sim.fw.stats
    fmt.printfln("WRECK frames=%d first_ms=%.2f frame_ms p50=%.2f p95=%.2f max=%.2f pieces=%d static=%d debris=%d breaks=%d",
        n, g.frame_ms[0], v[len(v) / 2], v[len(v) * 95 / 100], v[len(v) - 1], len(g.play.sim.fw.pieces), st.static_, st.live, st.breaks)
}

// Another car running within 12 m in front of yours: a fight on screen.
near_fight :: proc(s: ^Sim) -> bool {
    me := &s.cars[0]
    f := xz(ve.r3d_vehicle_forward(&me.v))
    for &c, i in s.cars {
        if i == 0 || c.dead { continue }
        d := xz(c.v.pos) - xz(me.v.pos)
        if l := linalg.length(d); l < 12 && l > 3 && linalg.dot(d / l, f) > 0.7 { return true }
    }
    return false
}
