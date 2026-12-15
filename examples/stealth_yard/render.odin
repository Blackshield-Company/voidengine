package stealth_yard

// Window, input, drawing and HUD (gl3d: PBR surfaces generated in code,
// cascaded shadows under a moon, the guards' torches as spot lights, the
// gate lamp). The yard (game.odin) only changes through step(); menus.odin
// runs the menus, the intro and the round. The camera is the engine's
// over-the-shoulder rig (cover3d.odin): swept against the walls, shoulder
// swap, a closer aim while peeking. During the intro the sequence's camera
// takes over and blends back (r3d_seq_blend_camera). The handler and the
// agent wear the engine's procedural head (face3d.odin): blend shapes on the
// GPU on top of a skinned neck, driven by intro_faces (intro.odin).

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

LOOK :: "templar_night"
QUALITY :: ve.R3D_Quality.Medium
GATE_LAMP :: [3]f32{43.4, 3.1, 15}

Game :: struct {
    e:       ^ve.Engine,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    look:    ve.R3D_Look,
    ui:      ve.Ui,
    play:    Play,
    level, guard, agent, handler, lamp, rag_capsule, rag_sphere: ve.R3D_Model,
    level_gl, guard_gl, agent_gl, handler_gl, lamp_gl, rag_capsule_gl, rag_sphere_gl: ve.GL3D_Model,
    heads:      [2]ve.R3D_Model, // handler, agent (the intro's faces, in that order)
    heads_gl:   [2]ve.GL3D_Model,
    head_parts: [2]ve.R3D_Head_Parts,
    head_pose:  [2]ve.R3D_Model_Pose,
    face_t:     f32, // the agent's blink clock in play
    cam:     ve.R3D_Camera, // what is drawn
    game_cam: ve.R3D_Camera, // the shoulder camera
    acc:     f32,
    pending: Player_Input,
    spot_t, take_t: f32, // HUD flashes
    title_t: f32,
    shot:    string,
    shot_menu: int,
    shot_result: ve.Game_Outcome,
    view:    string, // --view: intro, talk, cover, faces
    at:      f32,    // --at: seconds into the intro
    export:  string, // --cutscene FILE.vev
    frames:  int,
    relative: bool,
    rs:      ve.Render_Settings, // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
    gfx:     ve.Scene_Gfx,       // probe GI over the yard, the live reflection probe, auto quality
}

run_window :: proc(width, height: i32, seed: u64, shot: string, shot_menu: int, shot_result: ve.Game_Outcome, view := "", at: f32 = -1, export := "") -> bool {
    g := new(Game)
    defer free(g)
    g.shot, g.shot_menu, g.shot_result, g.view, g.at, g.export = shot, shot_menu, shot_result, view, at, export
    g.rs = ve.render_settings_load_args(os.args)
    e := ve.engine_init(ve.EngineConfig{title = TITLE, width = width, height = height, target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "stealth_yard"})
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    g.play.seed = seed
    e.game_api = ve.GameAPI{init = game_init, update = proc(e: ^ve.Engine, dt: f64) {}, render = game_render, shutdown = game_shutdown, handle_event = game_handle_event}
    ve.engine_run(e)
    return true
}

add_box :: proc(m: ^ve.R3D_Model, centre, half: [3]f32, mat: int, tiling: f32 = 0.5) {
    mesh := ve.r3d_box_world_uv(centre, half, 0, tiling)
    ve.r3d_model_add_mesh(m, "box", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

add_capsule :: proc(m: ^ve.R3D_Model, centre: [3]f32, radius, half_h: f32, mat: int, name := "capsule") {
    mesh := ve.r3d_mesh_capsule(radius, half_h, 20, 6)
    for &v in mesh.vertices { v.pos += centre }
    ve.r3d_model_add_mesh(m, name, &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

plain :: proc(m: ^ve.R3D_Model, color: [3]f32, rough: f32, metal: f32 = 0, glow: [3]f32 = {}) -> int {
    mt := ve.r3d_default_material()
    mt.base_color = {color.r, color.g, color.b, 1}
    mt.roughness, mt.metallic, mt.emissive = rough, metal, glow
    append(&m.materials, mt)
    return len(m.materials) - 1
}

// A figure facing +x (yaw 0): legs, a body, arms, a head; `kind` picks the
// clothes. Built at the origin, feet at y 0.
build_figure :: proc(m: ^ve.R3D_Model, coat, trim, skin: [3]f32, torch: bool, head := true) {
    cloth := plain(m, coat, 0.8)
    edge := plain(m, trim, 0.5, 0.2)
    face := plain(m, skin, 0.6)
    boots := plain(m, {0.05, 0.05, 0.05}, 0.7)
    for s in ([2]f32{-1, 1}) {
        add_box(m, {0, 0.42, s * 0.11}, {0.09, 0.42, 0.08}, cloth)   // leg
        add_box(m, {0.04, 0.05, s * 0.11}, {0.13, 0.05, 0.08}, boots)
        add_box(m, {0.02, 1.12, s * 0.27}, {0.07, 0.3, 0.07}, cloth)  // arm
    }
    add_box(m, {0, 1.15, 0}, {0.14, 0.33, 0.21}, cloth)               // body
    add_box(m, {0.0, 1.0, 0}, {0.15, 0.04, 0.22}, edge)                // belt
    if head { // the talking characters wear a face head instead (draw_head)
        add_capsule(m, {0, 1.64, 0}, 0.13, 0.04, face, "head")
        add_box(m, {0.11, 1.67, 0}, {0.03, 0.025, 0.09}, edge)          // eyes band / visor
    }
    if torch {
        glow := plain(m, {0.9, 0.9, 0.8}, 0.3, 0.4, {6, 5.5, 4})
        add_box(m, {0.2, 1.25, 0.2}, {0.06, 0.03, 0.03}, glow)
    }
}

build_level :: proc(g: ^Game) {
    m := &g.level
    floor := ve.r3d_model_add_surface(m, .Flagstones, 256, 21, {0.5, 0.5, 0.52})
    outer := ve.r3d_model_add_surface(m, .Rock, 256, 22, {0.55, 0.54, 0.52})
    part := ve.r3d_model_add_surface(m, .Plaster, 256, 23, {0.62, 0.6, 0.56})
    low := ve.r3d_model_add_surface(m, .Rock, 256, 24, {0.45, 0.44, 0.42})
    crate := ve.r3d_model_add_surface(m, .Planks, 256, 25, {0.6, 0.45, 0.3})
    for b, i in g.play.yard.boxes {
        c, h := (b.lo + b.hi) / 2, (b.hi - b.lo) / 2
        mat := i == 0 ? floor : i < 5 ? outer : b.hi.y >= WALL_H ? part : b.hi.y <= LOW + 0.01 ? low : crate
        add_box(m, c, h, mat, i == 0 ? 0.25 : 0.5)
    }
    // the gate: a frame in the east wall and the lamp over it, the exit marked on the ground
    frame := plain(m, {0.2, 0.18, 0.16}, 0.5, 0.7)
    add_box(m, {43.8, 1.6, EXIT_LO.y}, {0.25, 1.6, 0.2}, frame)
    add_box(m, {43.8, 1.6, EXIT_HI.y}, {0.25, 1.6, 0.2}, frame)
    add_box(m, {43.8, 3.3, 15}, {0.25, 0.15, 2.7}, frame)
    door := plain(m, {0.3, 0.22, 0.14}, 0.6, 0.3)
    add_box(m, {43.95, 1.5, 15}, {0.05, 1.5, 2.3}, door)
    mark := plain(m, {0.7, 0.55, 0.2}, 0.4, 0, {0.5, 0.35, 0.08})
    add_box(m, {(EXIT_LO.x + EXIT_HI.x) / 2, 0.005, 15}, {(EXIT_HI.x - EXIT_LO.x) / 2, 0.005, 2.5}, mark)
    g.level_gl = ve.gl3d_model_upload(m)
    build_figure(&g.guard, {0.16, 0.2, 0.26}, {0.6, 0.15, 0.1}, {0.55, 0.42, 0.34}, true)
    g.guard_gl = ve.gl3d_model_upload(&g.guard)
    build_figure(&g.agent, {0.08, 0.09, 0.1}, {0.1, 0.55, 0.6}, {0.45, 0.33, 0.27}, false, false)
    g.agent_gl = ve.gl3d_model_upload(&g.agent)
    build_figure(&g.handler, {0.35, 0.25, 0.16}, {0.7, 0.62, 0.4}, {0.6, 0.46, 0.38}, false, false)
    g.handler_gl = ve.gl3d_model_upload(&g.handler)
    // the faces: the handler older and grey, the agent dark haired
    styles := [2]ve.R3D_Head_Style{ve.r3d_head_style_default(), ve.r3d_head_style_default()}
    styles[0].scale, styles[0].skin, styles[0].hair, styles[0].brows = HEAD_SCALE, {0.6, 0.43, 0.34}, {0.32, 0.31, 0.3}, {0.25, 0.24, 0.23}
    styles[1].scale, styles[1].skin, styles[1].iris = HEAD_SCALE, {0.42, 0.29, 0.22}, {0.22, 0.14, 0.07}
    for i in 0 ..< 2 {
        g.head_parts[i] = ve.r3d_face_head_build(&g.heads[i], styles[i])
        g.heads_gl[i] = ve.gl3d_model_upload(&g.heads[i])
        ve.r3d_model_pose_init(&g.head_pose[i], &g.heads[i])
        ve.r3d_face_bind(&g.play.intro.faces[i].face, &g.heads[i])
    }
    lg := plain(&g.lamp, {1, 0.8, 0.5}, 0.4, 0, {30, 20, 8})
    add_box(&g.lamp, {0, 0, 0}, {0.12, 0.12, 0.12}, lg)
    g.lamp_gl = ve.gl3d_model_upload(&g.lamp)
    rag_mat := plain(&g.rag_capsule, {0.16, 0.2, 0.26}, 0.75)
    capsule := ve.r3d_mesh_capsule(1, 1, 16, 6)
    ve.r3d_model_add_mesh(&g.rag_capsule, "bone", &capsule, rag_mat)
    ve.r3d_mesh_data_destroy(&capsule)
    g.rag_capsule_gl = ve.gl3d_model_upload(&g.rag_capsule)
    sphere_mat := plain(&g.rag_sphere, {0.55, 0.42, 0.34}, 0.65)
    sphere := ve.r3d_mesh_capsule(1, 0.01, 16, 6)
    ve.r3d_model_add_mesh(&g.rag_sphere, "head", &sphere, sphere_mat)
    ve.r3d_mesh_data_destroy(&sphere)
    g.rag_sphere_gl = ve.gl3d_model_upload(&g.rag_sphere)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("stealth_yard: renderer init failed"); os.exit(1) }
    ok: bool
    if g.pbr, ok = ve.gl3d_pbr_init(); !ok { os.exit(1) }
    if !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.look, _ = ve.r3d_look_by_name(LOOK)
    ve.gl3d_look_apply(g.r, &g.env, g.look, QUALITY)
    ve.ui_init(&g.ui)
    shooting := len(g.shot) > 0 || len(g.export) > 0
    if !shooting { sound_init(e) } // audio.odin
    play_init(&g.play, g.play.seed, !shooting, &sfx.mixer, e.window)
    build_level(g)
    // probe GI over the walled yard (the walls stand a metre outside it); the live probe over the middle court
    ve.scene_gfx_init(&g.gfx, g.rs, &g.env, {-1.5, 0.35, -1.5}, {f32(W) + 1.5, WALL_H + 1, f32(H) + 1.5}, shooting, 1.5, {22, 1.6, 15})
    ve.scene_gfx_add_model(&g.gfx, &g.level, linalg.MATRIX4F32_IDENTITY)
    ve.scene_gfx_build(&g.gfx)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(65)), near_z = 0.05, far_z = 250}
    g.game_cam = g.cam
    p := &g.play
    if len(g.export) > 0 { export_intro(g); e.running = false; return }
    if !shooting {
        ve.game_menu_open(&p.menu, .Title)
        return
    }
    // shots: stage the moment with the pilots (check.odin)
    switch {
    case g.shot_result != .None:
        stage(p, g.shot_result == .Win, 0, true)
    case g.shot_menu >= 0 && ve.Game_Menu_Page(g.shot_menu) != .Pause:
        ve.game_menu_open(&p.menu, ve.Game_Menu_Page(g.shot_menu))
        g.title_t = 3
    case g.view == "intro" || g.view == "talk":
        intro_start(&p.intro)
        at := g.at >= 0 ? g.at : g.view == "talk" ? f32(12.4) : f32(4.2)
        intro_fire(&p.intro, ve.r3d_seq_seek(&p.intro.player, at))
        intro_faces(&p.intro, at)
    case g.view == "faces":
        p.flow.state = .Title // no round: only the heads
    case g.view == "cover":
        stage_cover(p)
    case:
        stage(p, true, g.at >= 0 ? g.at : 26)
        if g.shot_menu >= 0 { ve.game_menu_open(&p.menu, .Pause) }
    }
}

// --view cover: in cover behind the middle court's low wall, peeking, the
// round guard walking beyond it.
stage_cover :: proc(p: ^Play) {
    p.intro_seen = true
    round_start(p)
    p.flow.state, p.flow.countdown = .Play, 0
    y := p.yard
    me := &y.player
    ve.r3d_kcc_place(&me.k, &y.world, {19.6, 0.2, 16.6})
    me.crouch = true
    me.rig.yaw = math.to_radians(f32(-12)) // looking -z, over the wall
    me.rig.pitch = math.to_radians(f32(-6))
    g := &y.guards[1]
    ve.r3d_kcc_place(&g.k, &y.world, {22.5, 0.2, 11.5})
    g.yaw = math.PI
    step(y, {cover = true})
    for _ in 0 ..< 40 { step(y, {aim = true}) }
}

// The camera: a slow drift over the yard behind the Title; the shoulder rig
// in play; the intro's camera blended with it while the intro runs.
camera :: proc(g: ^Game, dt: f32) {
    p := &g.play
    y := p.yard
    me := &y.player
    aiming := me.cover.phase == .Peek || (len(g.shot) == 0 && ve.input_action_held(&p.controls, &g.e.input, "aim"))
    feet := me.k.pos
    if me.crouch || (me.cover.phase != .None && me.cover.spot.low) { feet.y -= 0.45 }
    ve.r3d_shoulder_rig_apply(&me.rig, &g.game_cam, &y.world, MASK, feet, aiming, g.frames == 0 ? 1 : dt)
    g.cam = g.game_cam
    if p.intro.on {
        s := ve.r3d_seq_sample(&p.intro.player)
        ve.r3d_seq_blend_camera(g.game_cam, s, s.weight, &g.cam)
        return
    }
    if p.flow.state == .Title && !p.intro.on {
        t := g.title_t * 0.04
        c := [3]f32{W / 2, 0, H / 2}
        pos := c + [3]f32{math.cos(t) * 30, 16, math.sin(t) * 22}
        d := linalg.normalize(c + {0, 1, 0} - pos)
        g.cam.position = pos
        g.cam.yaw = math.atan2(d.x, -d.z)
        g.cam.pitch = math.asin(d.y)
        g.cam.fov_y = math.to_radians(f32(55))
    }
}

HEAD_SCALE :: f32(1.12)
HEAD_NECK_Y :: f32(1.47) // the neck's base on the figure (the top of the body)

// A face head on a figure: the head built facing +z turned to the figure's
// +x, the neck at the top of the body (lowered, not squashed, when crouched);
// nod turns the head joint (skinning) while the face's weights morph it.
draw_head :: proc(g: ^Game, i: int, pos: [3]f32, yaw: f32, crouch: f32, nod: f32, face: ^ve.R3D_Face, shadow: bool) {
    pose := &g.head_pose[i]
    hn := g.head_parts[i].head_node
    copy(pose.local[:], g.heads[i].skeleton.rest[:])
    pose.local[hn].r = ve.r3d_quat_axis_angle({1, 0, 0}, nod)
    ve.r3d_model_pose_finish(pose, &g.heads[i])
    ve.r3d_face_write(face, pose)
    mat := figure_matrix(pos + {0, HEAD_NECK_Y * (1 - 0.35 * crouch), 0}, yaw) * linalg.matrix4_rotate_f32(math.PI / 2, {0, 1, 0})
    if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.heads_gl[i], pose, mat) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.heads_gl[i], pose, mat) }
}

figure_matrix :: proc(pos: [3]f32, yaw: f32, crouch: f32 = 0) -> matrix[4, 4]f32 {
    return linalg.matrix4_translate_f32(pos) * linalg.matrix4_rotate_f32(-yaw, {0, 1, 0}) * linalg.matrix4_scale_f32({1, 1 - 0.35 * crouch, 1})
}

draw_ragdoll :: proc(g: ^Game, r: ^ve.R3D_Ragdoll, shadow: bool) {
    for rb in r.bones {
        if rb.body < 0 { continue }
        b := &r.world.bodies[rb.body]
        m := &g.rag_capsule_gl
        scale := [3]f32{b.radius, max(b.half.y, 0.01), b.radius}
        if b.shape == .Sphere { m = &g.rag_sphere_gl; scale = {b.radius, b.radius, b.radius} }
        mat := ve.r3d_body_matrix(b) * linalg.matrix4_scale_f32(scale)
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, m, nil, mat) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, m, nil, mat) }
    }
}

draw_scene :: proc(g: ^Game, shadow: bool) {
    p := &g.play
    y := p.yard
    draw :: proc(g: ^Game, m: ^ve.GL3D_Model, mat: matrix[4, 4]f32, shadow: bool) {
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, m, nil, mat) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, m, nil, mat) }
    }
    draw(g, &g.level_gl, linalg.MATRIX4F32_IDENTITY, shadow)
    for &gd, i in y.guards {
        if gd.down { draw_ragdoll(g, &y.ragdolls[i], shadow) } else { draw(g, &g.guard_gl, figure_matrix(gd.k.pos, gd.yaw), shadow) }
    }
    it := &p.intro
    if it.on {
        // the intro's two characters: their moves and clips
        ag := intro_actor(it, "agent", START, 0)
        bob := ag.clip.clip == "walk" ? abs(math.sin(it.player.time * 9)) * 0.04 : 0
        draw(g, &g.agent_gl, figure_matrix(ag.pos + {0, bob, 0}, ag.yaw), shadow)
        tt := it.player.time
        draw_head(g, 1, ag.pos + {0, bob, 0}, ag.yaw, 0, ag.talk * math.sin(tt * 5.3) * 0.05, &it.faces[1].face, shadow)
        h := intro_actor(it, "handler", HANDLER_POS, math.atan2(START.z - HANDLER_POS.z, START.x - HANDLER_POS.x))
        draw(g, &g.handler_gl, figure_matrix(h.pos, h.yaw), shadow)
        draw_head(g, 0, h.pos, h.yaw, 0, h.talk * math.sin(tt * 4.1) * 0.06 - 0.03, &it.faces[0].face, shadow)
    } else if p.flow.state != .Title {
        me := &y.player
        low := me.crouch || (me.cover.phase != .None && me.cover.spot.low && me.cover.phase != .Peek) ? f32(1) : 0
        draw(g, &g.agent_gl, figure_matrix(me.k.pos, me.yaw, low), shadow)
        f := &p.intro.faces[1].face
        if !shadow { ve.r3d_face_eval(f, g.face_t) }
        draw_head(g, 1, me.k.pos, me.yaw, low, 0, f, shadow)
    }
    if g.view == "faces" { draw_face_grid(g, shadow) }
    if shadow { return }
    draw(g, &g.lamp_gl, linalg.matrix4_translate_f32(GATE_LAMP), false)
}

// --view faces: the agent's head nine times, the rest pose and each face
// shape at full weight (blendshape-grid.png), lit by a key light.
FACE_GRID_AT :: [3]f32{3.2, 1.55, 15}
FACE_GRID_STEP :: [2]f32{0.36, 0.45}

face_grid_slot :: proc(i: int) -> [3]f32 {
    c, r := i % 3, i / 3
    return FACE_GRID_AT + {0, (1 - f32(r)) * FACE_GRID_STEP.y, (1 - f32(c)) * FACE_GRID_STEP.x} // looking -x: -z is to the right
}

draw_face_grid :: proc(g: ^Game, shadow: bool) {
    f: ve.R3D_Face
    ve.r3d_face_init(&f)
    defer ve.r3d_face_destroy(&f)
    f.target = g.play.intro.faces[1].face.target
    f.prim = g.play.intro.faces[1].face.prim
    for i in 0 ..< 9 {
        f.weights = {}
        if i > 0 { f.weights[ve.R3D_Face_Shape(i - 1)] = 1 }
        // facing +x (the camera); the neck base below the slot
        draw_head(g, 1, face_grid_slot(i) - {0, HEAD_NECK_Y + 0.12, 0}, 0, 0, 0, &f, shadow)
    }
}

face_grid_camera :: proc(g: ^Game) {
    g.cam.position = FACE_GRID_AT + {1.75, 0.03, 0}
    g.cam.yaw = -math.PI / 2 // looking -x
    g.cam.pitch = 0
    g.cam.fov_y = math.to_radians(f32(47))
}

face_grid_labels :: proc(g: ^Game, k: f32) {
    ui := &g.ui
    sw, sh := f32(g.r.width), f32(g.r.height)
    for i in 0 ..< 9 {
        name := i == 0 ? "rest" : ve.R3D_FACE_SHAPE_NAMES[ve.R3D_Face_Shape(i - 1)]
        at, vis := ve.r3d_project_to_screen(&g.cam, face_grid_slot(i) - {0, 0.13, 0}, sw, sh)
        if !vis { continue }
        ts := ve.ui_text_size(ui, name, 1.25 * k)
        ve.ui_text_scaled(ui, at.x - ts.x / 2, at.y, name, {235, 232, 222, 255}, 1.25 * k, shade)
    }
    title := "blend shapes: the procedural head's eight targets at weight 1"
    ts := ve.ui_text_size(ui, title, 1.3 * k)
    ve.ui_text_scaled(ui, (sw - ts.x) / 2, 16 * k, title, ink, 1.3 * k, shade)
}

lights :: proc(g: ^Game) {
    y := g.play.yard
    ve.gl3d_env_lights_clear(&g.env)
    if g.play.intro.on { // a warm lantern by the handler for the close shots
        ve.gl3d_env_light_add(&g.env, {position = HANDLER_POS + {-1.1, 2.1, 1.3}, color = {2.2, 1.7, 1.1}, radius = 5})
    }
    if g.view == "faces" {
        ve.gl3d_env_light_add(&g.env, {position = FACE_GRID_AT + {1.2, 0.9, -0.8}, color = {2.4, 2.2, 2.0}, radius = 6})
        ve.gl3d_env_light_add(&g.env, {position = FACE_GRID_AT + {1.0, -0.2, 1.2}, color = {0.6, 0.7, 0.95}, radius = 5})
    }
    ve.gl3d_env_light_add(&g.env, {position = GATE_LAMP + {-0.4, 0, 0}, color = {9, 6.5, 3}, radius = 16})
    ve.gl3d_env_light_add(&g.env, {position = {2, 3, 15}, color = {1.2, 1.3, 1.8}, radius = 9})
    for &gd in y.guards {
        if gd.down { continue }
        f := fwd_of(gd.yaw)
        ve.gl3d_env_light_add(&g.env, {position = gd.k.pos + {0, 1.25, 0} + f * 0.3, color = {7, 6.5, 5}, radius = SIGHT_RANGE,
                                        spot_dir = linalg.normalize(f + {0, -0.28, 0}), spot_outer = math.to_radians(SIGHT_FOV * 0.5), spot_inner = math.to_radians(SIGHT_FOV * 0.3)})
    }
}

ink :: ve.UI_HUD_INK
shade :: ve.UI_HUD_SHADOW

draw_hud :: proc(g: ^Game) {
    ui := &g.ui
    p := &g.play
    y := p.yard
    sw, sh := f32(g.r.width), f32(g.r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    defer g.r.ui_cmds = ve.ui_end(ui)
    if g.view == "faces" { face_grid_labels(g, k); return }
    it := &p.intro
    if it.on {
        s := ve.r3d_seq_sample(&it.player)
        if !it.done { ve.r3d_seq_draw_overlay(ui, s, {sw, sh}) }
        if it.caption_t > 0 {
            a := u8(255 * min(it.caption_t, 1))
            cs := ve.ui_text_size(ui, it.caption, 1.7 * k)
            ve.ui_text_scaled(ui, (sw - cs.x) / 2, sh * 0.16, it.caption, {235, 225, 200, a}, 1.7 * k, shade)
        }
        if !it.done {
            hint := fmt.tprintf("%s skip", ve.input_action_key_text(&p.controls, "skip"))
            hs := ve.ui_text_size(ui, hint, 1.0 * k)
            ve.ui_text_scaled(ui, sw - hs.x - 18 * k, sh - hs.y - 12 * k, hint, {200, 200, 205, 170}, 1.0 * k, shade)
            return
        }
    }
    if p.flow.state == .Title {
        ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
        if ve.game_menu_page(&p.menu) == .Title {
            rule := "Cross the yard to the lit east gate  ·  four guards on their rounds  ·  seen is caught"
            rs := ve.ui_text_size(ui, rule, 1.3 * k)
            ve.ui_text_scaled(ui, (sw - rs.x) / 2, sh * 0.22, rule, {225, 230, 238, 255}, 1.3 * k, shade)
        }
        return
    }
    me := &y.player
    // awareness over each guard's head: fills yellow, then red
    for &gd in y.guards {
        if gd.down { continue }
        m, ok := awareness_of_player(&gd)
        if !ok || m.awareness < 0.03 { continue }
        at, vis := ve.r3d_project_to_screen(&g.cam, gd.k.pos + {0, 2.15, 0}, sw, sh)
        if !vis { continue }
        wdt, hgt := 34 * k, 7 * k
        ve.ui_rect(ui, {at.x - wdt / 2 - 2, at.y - 2, wdt + 4, hgt + 4}, {10, 10, 14, 170})
        c := m.awareness >= 0.5 ? ve.Ui_Color{255, 80, 60, 255} : ve.Ui_Color{255, 210, 80, 255}
        ve.ui_rect(ui, {at.x - wdt / 2, at.y, wdt * m.awareness, hgt}, c)
        mark := m.awareness >= 0.5 ? "!" : "?"
        ms := ve.ui_text_size(ui, mark, 2 * k)
        ve.ui_text_scaled(ui, at.x - ms.x / 2, at.y - ms.y - 3 * k, mark, c, 2 * k, shade)
    }
    // top: the objective and the clock
    obj := "Reach the lit gate in the east wall unseen"
    os_ := ve.ui_text_size(ui, obj, 1.35 * k)
    ve.ui_text_scaled(ui, (sw - os_.x) / 2, 14 * k, obj, ink, 1.35 * k, shade)
    tc := fmt.tprintf("%s  ·  takedowns %d", clock(y.t), me.takedowns)
    ts := ve.ui_text_size(ui, tc, 1.1 * k)
    ve.ui_text_scaled(ui, (sw - ts.x) / 2, 14 * k + os_.y + 4 * k, tc, {200, 206, 216, 220}, 1.1 * k, shade)
    // bottom left: stance and cover
    stance := me.cover.phase == .Peek ? "Peeking" : me.cover.phase == .In ? "In cover" : me.cover.phase == .Vault ? "Vaulting" : me.crouch ? "Crouched" : "Standing"
    noise := me.noise >= NOISE_RUN ? "loud" : me.noise > 0 ? "heard close by" : "silent"
    ve.ui_text_scaled(ui, 28 * k, sh - 78 * k, stance, ink, 2 * k, shade)
    ve.ui_text_scaled(ui, 28 * k, sh - 46 * k, fmt.tprintf("steps: %s", noise), {200, 204, 212, 220}, 1.2 * k, shade)
    // prompts
    key :: proc(p: ^Play, a: string) -> string { return ve.input_action_key_text(&p.controls, a) }
    prompt := ""
    if takedown_target(y) >= 0 { prompt = fmt.tprintf("%s  take down", key(p, "takedown")) }
    else if me.cover.phase != .None && me.cover.spot.vault { prompt = fmt.tprintf("%s  vault   ·   %s  peek   ·   %s  leave cover", key(p, "vault"), key(p, "aim"), key(p, "cover")) }
    if prompt != "" {
        ps := ve.ui_text_size(ui, prompt, 1.5 * k)
        ve.ui_rect(ui, {(sw - ps.x) / 2 - 12 * k, sh * 0.66 - 6 * k, ps.x + 24 * k, ps.y + 12 * k}, {10, 12, 16, 160})
        ve.ui_text_scaled(ui, (sw - ps.x) / 2, sh * 0.66, prompt, {255, 236, 180, 255}, 1.5 * k, shade)
    }
    if g.spot_t > 0 { ve.ui_rect(ui, {0, 0, sw, sh}, {200, 40, 20, u8(min(g.spot_t * 200, 70))}) }
    if n := ve.game_flow_countdown_number(&p.flow); n > 0 {
        t := fmt.tprintf("%d", n)
        s := ve.ui_text_size(ui, t, 5 * k)
        ve.ui_text_scaled(ui, (sw - s.x) / 2, sh * 0.3, t, ink, 5 * k, shade)
    }
    if !p.menu.open && !p.result.open && prompt == "" {
        hint := fmt.tprintf("%s%s%s%s move  ·  mouse look  ·  %s crouch  ·  %s run  ·  %s cover  ·  %s take down  ·  %s shoulder  ·  %s pause",
            key(p, "forward"), key(p, "left"), key(p, "back"), key(p, "right"), key(p, "crouch"), key(p, "run"), key(p, "cover"), key(p, "takedown"), key(p, "shoulder"), key(p, "pause"))
        hs := ve.ui_text_size(ui, hint, 1.05 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 8 * k, hint, {200, 204, 212, 200}, 1.05 * k, shade)
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
}

// One frame of the 3D scene into the back buffer (the window, the shots and the export).
render_frame :: proc(g: ^Game) {
    r := g.r
    lights(g)
    shooting := len(g.shot) > 0 || len(g.export) > 0
    ve.scene_gfx_look(&g.gfx, r, &g.env, g.look)
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, shooting ? 1.0 / 60 : f32(g.e.delta_time))
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        draw_scene(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    ve.scene_gfx_capture(&g.gfx, r, &g.env, g.cam.position, proc(user: rawptr) { draw_scene(cast(^Game)user, false) }, g)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    draw_scene(g, false)
    draw_hud(g)
    ve.gl3d_end_frame(r)
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    dt := f32(e.delta_time)
    p := &g.play
    if len(g.shot) == 0 {
        was := p.flow.state
        p.clock = sound_clock() // audio.odin: the stream's clock (or -1)
        fr := play_frame(p, &e.input, dt, &sfx.mixer, e.window)
        if fr.intro_started { sound_intro_start(p) }
        sound_intro(p, fr.fired)
        if fr.changed { ve.audio_mixer_apply(sfx.audio, &sfx.mixer) }
        if fr.click { ve.game_sfx_play(&sfx, "click") }
        if fr.began { ve.game_sfx_play(&sfx, "go") }
        if p.quit { e.running = false }
        if was != .Countdown && p.flow.state == .Countdown { g.acc = 0; g.pending = {} }
        want := (fr.step || p.intro.on) && !p.menu.open && !p.result.open
        if want != g.relative { SDL.SetRelativeMouseMode(want ? true : false); g.relative = want }
        if fr.step {
            in_ := player_input(&p.controls, &e.input, dt)
            g.pending.move, g.pending.run, g.pending.aim = in_.move, in_.run, in_.aim
            g.pending.look += in_.look
            g.pending.crouch |= in_.crouch
            g.pending.cover |= in_.cover
            g.pending.vault |= in_.vault
            g.pending.takedown |= in_.takedown
            g.pending.swap |= in_.swap
            g.acc += dt
            for g.acc >= DT && ve.game_flow_playing(&p.flow) {
                step(p.yard, g.pending)
                g.pending.look, g.pending.crouch, g.pending.cover, g.pending.vault, g.pending.takedown, g.pending.swap = {}, false, false, false, false, false
                react(g, p.yard.events)
                play_rumble(p, &e.input, p.yard.events)
                if o := play_after_step(p); o != .None { ve.game_sfx_play(&sfx, o == .Win ? "win" : "caught") }
                g.acc -= DT
            }
        } else {
            g.acc = 0
            g.pending = {}
        }
        sound_step(dt)
        g.spot_t = max(g.spot_t - dt, 0)
        g.title_t += dt
    }
    g.face_t += dt
    camera(g, dt)
    if g.view == "faces" { face_grid_camera(g) }
    render_frame(g)
    g.frames += 1
    if len(g.shot) > 0 && g.frames >= 90 { // let auto exposure settle
        save_ppm(g, g.shot)
        fmt.println(ve.scene_gfx_readout(&g.gfx))
        e.running = false
    }
}

react :: proc(g: ^Game, ev: bit_set[Event]) {
    if .Spotted in ev { g.spot_t = 0.35 }
    sound_events(ev)
}

// The screen (bottom-up rows from GL) into top-down RGBA.
read_rgba :: proc(g: ^Game, out: []u8) {
    w, h := int(g.r.width), int(g.r.height)
    pixels := make([]u8, w * h * 4, context.temp_allocator)
    ve.gl3d_read_screen(g.r, pixels)
    for y in 0 ..< h { copy(out[y * w * 4:][:w * 4], pixels[(h - 1 - y) * w * 4:][:w * 4]) }
}

save_ppm :: proc(g: ^Game, path: string) {
    w, h := int(g.r.width), int(g.r.height)
    rgba := make([]u8, w * h * 4, context.temp_allocator)
    read_rgba(g, rgba)
    sb := strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&sb, "P6\n%d %d\n255\n", w, h)
    for i := 0; i < len(rgba); i += 4 { strings.write_byte(&sb, rgba[i]); strings.write_byte(&sb, rgba[i + 1]); strings.write_byte(&sb, rgba[i + 2]) }
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("stealth_yard: cannot write", path); return }
    fmt.printfln("STEALTH shot=%s", path)
}

// --cutscene FILE.vev: the intro rendered offscreen at 24 frames a second
// (engine r3d_seq_export) into the engine's video format, with its own
// player (the same sampling as the game: the export and the game agree).
EXPORT_FPS :: 24

export_intro :: proc(g: ^Game) {
    p := &g.play
    render :: proc(user: rawptr, sp: ^ve.R3D_Seq_Player, s: ve.R3D_Seq_Sample, rgba: []u8) -> bool {
        g := (^Game)(user)
        it := &g.play.intro
        it.player = sp^ // draw the characters and overlay at the export's playhead
        it.on = true
        intro_faces(it, sp.time)
        camera(g, 1.0 / EXPORT_FPS)
        render_frame(g)
        read_rgba(g, rgba)
        free_all(context.temp_allocator)
        return true
    }
    on_fired :: proc(user: rawptr, f: []ve.R3D_Seq_Fired) { intro_fire(&(^Game)(user).play.intro, f) }
    intro_start(&p.intro)
    data, st := ve.r3d_seq_export(&p.intro.seq, int(g.r.width), int(g.r.height), EXPORT_FPS, render, g, on_fired)
    defer delete(data)
    if os.write_entire_file(g.export, data) != nil { fmt.eprintln("stealth_yard: cannot write", g.export); os.exit(1) }
    fmt.printfln("STEALTH cutscene=%s size=%dx%d fps=%d frames=%d seconds=%.2f bytes=%d fired=%d lines=%d", g.export, g.r.width, g.r.height, EXPORT_FPS, st.frames, st.seconds, st.bytes, st.fired, p.intro.fired[.Line])
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    if g.relative { SDL.SetRelativeMouseMode(false) }
    sound_destroy()
    ve.ui_destroy(&g.ui)
    for m in ([]^ve.GL3D_Model{&g.level_gl, &g.guard_gl, &g.agent_gl, &g.handler_gl, &g.lamp_gl, &g.rag_capsule_gl, &g.rag_sphere_gl}) { ve.gl3d_model_destroy(m) }
    for i in 0 ..< 2 {
        ve.gl3d_model_destroy(&g.heads_gl[i])
        ve.r3d_model_pose_destroy(&g.head_pose[i])
        ve.r3d_model_destroy(&g.heads[i])
    }
    for m in ([]^ve.R3D_Model{&g.level, &g.guard, &g.agent, &g.handler, &g.lamp, &g.rag_capsule, &g.rag_sphere}) { ve.r3d_model_destroy(m) }
    play_destroy(&g.play)
    ve.scene_gfx_destroy(&g.gfx)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}

game_handle_event :: proc(e: ^ve.Engine, event: ^SDL.Event) -> bool {
    g := cast(^Game)e.user_data
    if event.type == .WINDOWEVENT && event.window.event == .RESIZED && g.r != nil {
        w, h := event.window.data1, event.window.data2
        if w > 0 && h > 0 { ve.gl3d_resize(g.r, w, h) }
    }
    return true
}
