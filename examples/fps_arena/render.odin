package fps_arena

// Window, input, drawing and HUD (gl3d: PBR surfaces generated in code,
// cascaded shadows, sky and grade from a look). The arena (game.odin) only
// changes through step(); menus.odin runs the menus and the round.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

LOOK :: "clear_day"
QUALITY :: ve.R3D_Quality.Medium

BOT_TINT := [FIGHTERS][3]f32{{0.75, 0.16, 0.12}, {0.15, 0.36, 0.85}, {0.92, 0.62, 0.12}, {0.2, 0.68, 0.24}}
BOT_INK := [FIGHTERS]ve.Ui_Color{{255, 120, 110, 255}, {120, 170, 255, 255}, {255, 200, 90, 255}, {140, 230, 140, 255}}

Game :: struct {
    e:       ^ve.Engine,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    look:    ve.R3D_Look,
    ui:      ve.Ui,
    play:    Play,
    level, tracer, my_tracer, rocket, blast: ve.R3D_Model,
    level_gl, tracer_gl, my_tracer_gl, rocket_gl, blast_gl: ve.GL3D_Model,
    guns:    [dynamic]ve.R3D_Model, // one per weapon of the db (viewmodel and pickups), with the arms
    guns_gl: [dynamic]ve.GL3D_Model,
    vm:      ve.Viewmodel, // the weapon's motion in view (shooter_view.odin)
    last_view: [2]f32,     // last frame's view angles (the viewmodel sway)
    recoil_debug: bool,    // --recoil-debug: the pattern of the weapon in hand over the crosshair
    shot_ads: bool,        // --ads: the shot is aimed down the sights
    body:    ve.R3D_Model, // the fighters' character (fighter_file), drawn once per fighter in its colour
    body_gl: ve.GL3D_Model,
    fighter: [FIGHTERS]ve.R3D_Character, // each fighter's pose
    bot_gun: int, // the weapon model in a bot's hands
    ragdoll_shot: string, // --ragdoll death|pile
    cam:     ve.R3D_Camera,
    acc:     f32,
    pending: Player_Input, // input gathered over render frames, given to the next arena step
    hit_t, hurt_t, flash_t, recoil_t, frag_t: f32, // HUD and view kick timers
    title_t: f32, // the title camera's drift
    shot:    string,
    shot_menu: int,
    shot_result: ve.Game_Outcome,
    frames:  int,
    relative: bool,
    rs:      ve.Render_Settings, // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
    gfx:     ve.Scene_Gfx,       // probe GI over the arena, the live reflection probe, auto quality
    look_tier: ve.R3D_Quality_Tier, // the tier the look was last applied at
}

run_window :: proc(width, height: i32, seed: u64, shot: string, shot_menu: int, shot_result: ve.Game_Outcome, shot_ads := false, recoil_debug := false, ragdoll := "") -> bool {
    ve.game_enter_dir("assets") // a packaged game starts anywhere, its files maybe in one pack
    g := new(Game)
    defer free(g)
    g.shot, g.shot_menu, g.shot_result = shot, shot_menu, shot_result
    g.rs = ve.render_settings_load_args(os.args)
    g.shot_ads, g.recoil_debug, g.ragdoll_shot = shot_ads, recoil_debug, ragdoll
    g.vm = ve.viewmodel_default()
    g.vm.hip = {0.17, -0.165, -0.44}
    g.vm.aimed = {0, -0.068, -0.32}
    e := ve.engine_init(ve.EngineConfig{title = TITLE, width = width, height = height, target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "fps_arena"})
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    g.play.seed = seed
    e.game_api = ve.GameAPI{init = game_init, update = proc(e: ^ve.Engine, dt: f64) {}, render = game_render, shutdown = game_shutdown, handle_event = game_handle_event}
    ve.engine_run(e)
    return true
}

basis_matrix :: proc(x, y, z, t: [3]f32) -> matrix[4, 4]f32 {
    return matrix[4, 4]f32{
        x.x, y.x, z.x, t.x,
        x.y, y.y, z.y, t.y,
        x.z, y.z, z.z, t.z,
        0, 0, 0, 1,
    }
}

add_box :: proc(m: ^ve.R3D_Model, centre, half: [3]f32, mat: int, tiling: f32 = 0.5, name := "box") {
    mesh := ve.r3d_box_world_uv(centre, half, 0, tiling)
    ve.r3d_model_add_mesh(m, name, &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

add_capsule :: proc(m: ^ve.R3D_Model, centre: [3]f32, radius, half_h: f32, mat: int) {
    mesh := ve.r3d_mesh_capsule(radius, half_h, 20, 6)
    for &v in mesh.vertices { v.pos += centre }
    ve.r3d_model_add_mesh(m, "capsule", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

plain :: proc(m: ^ve.R3D_Model, color: [3]f32, rough: f32, metal: f32 = 0, glow: [3]f32 = {}) -> int {
    mt := ve.r3d_default_material()
    mt.base_color = {color.r, color.g, color.b, 1}
    mt.roughness, mt.metallic, mt.emissive = rough, metal, glow
    append(&m.materials, mt)
    return len(m.materials) - 1
}

// Probe GI and the live reflection probe over the arena's boxes (the level
// model; the arena is reused every round), the look at the start tier.
gfx_init :: proc(g: ^Game, shot: bool) {
    lo, hi := [3]f32{max(f32), max(f32), max(f32)}, [3]f32{min(f32), min(f32), min(f32)}
    for b in g.play.arena.boxes { lo = linalg.min(lo, b.lo); hi = linalg.max(hi, b.hi) }
    if len(g.play.arena.boxes) == 0 { lo, hi = {-20, 0, -20}, {20, 6, 20} }
    floor := len(g.play.arena.boxes) > 0 ? g.play.arena.boxes[0].hi.y : 0
    lo.y, hi.y = floor - 0.5, min(hi.y, floor + 8)
    c := (lo + hi) * 0.5
    ve.scene_gfx_init(&g.gfx, g.rs, &g.env, lo, hi, shot, 1.5, {c.x, floor + 1.6, c.z})
    ve.scene_gfx_add_model(&g.gfx, &g.level, linalg.MATRIX4F32_IDENTITY)
    ve.scene_level_add_gi(&studio_level, &g.gfx)
    ve.scene_gfx_build(&g.gfx)
    g.look_tier = ve.scene_gfx_tier(&g.gfx)
    ve.scene_gfx_look(&g.gfx, g.r, &g.env, g.look)
}

// The live reflection probe's face: the arena and the fighters from the probe.
draw_probe :: proc(user: rawptr) {
    g := cast(^Game)user
    draw_scene(g, false)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
}

// The fighters' model (ASSETS.md): assets/character.glb on disk or in the game's
// pack (run_window enters its folder); the engine's own copy of this sample
// uses templar3d's.
FIGHTER_FILE :: "assets/character.glb"

fighter_file :: proc() -> string {
    ENGINE_COPY :: #directory + "/../templar3d/assets/quaternius_king.glb"
    return !ve.asset_exists(FIGHTER_FILE) && ve.asset_exists(ENGINE_COPY) ? ENGINE_COPY : FIGHTER_FILE
}

fighters_init :: proc(g: ^Game) {
    ok: bool
    file := fighter_file()
    if g.body, ok = ve.r3d_model_load(file); !ok { fmt.eprintln("fps_arena: cannot load", file); os.exit(1) }
    g.body_gl = ve.gl3d_model_upload(&g.body)
    for &p, i in g.body.prims { // soldiers, not kings: no crown
        if p.material >= 0 && g.body.materials[p.material].name == "Gold" { g.body_gl.hidden[i] = true }
    }
    k := ve.r3d_kcc_default()
    for &c in g.fighter {
        if !ve.r3d_character_init(&c, &g.body, &k) || !ve.r3d_character_hold(&c, "Idle_Gun_Pointing", "Abdomen") {
            fmt.eprintln("fps_arena: a clip is missing in", file); os.exit(1)
        }
    }
}

// The fighters' animation for this frame: they face where they aim and run
// any way, or fall with their ragdoll. While the arena is not stepping (menus,
// countdown, result) they stand: their controllers keep the last speed.
fighters_step :: proc(g: ^Game, dt: f32) {
    p := &g.play
    a := p.arena
    moving := ve.game_flow_playing(&p.flow) && (len(g.shot) > 0 || !p.menu.open && !p.result.open)
    for &b, i in a.bots {
        if b.dead_s > 0 {
            ve.r3d_character_fall(&g.fighter[i], &a.ragdolls[i], &a.rag_skel, b.k.pos, b.yaw)
        } else {
            k := b.k
            if !moving { k.vel = {} }
            ve.r3d_character_step(&g.fighter[i], &k, &a.world, math.PI / 2 - b.yaw, dt, strafe = true)
            ve.r3d_character_reach(&g.fighter[i], 0, (fighter_gun(g, i) * [4]f32{-0.03, -0.06, -0.2, 1}).xyz) // the left hand on the fore-end
        }
    }
}

// The rifle in the right hand, along the aim (its grip is the model's origin).
fighter_gun :: proc(g: ^Game, i: int) -> matrix[4, 4]f32 {
    hand, _ := ve.r3d_character_joint(&g.fighter[i], "Middle1.R")
    yaw := g.play.arena.bots[i].yaw
    return basis_matrix(right_of(yaw), {0, 1, 0}, -fwd_of(yaw), [3]f32{hand[0, 3], hand[1, 3], hand[2, 3]} + {0, 0.05, 0})
}

draw_fighter :: proc(g: ^Game, i: int, shadow: bool) {
    c := &g.fighter[i]
    for &m in g.body.materials { // the cloth in the fighter's colour
        if m.name == "Blue" || m.name == "DarkBrown" { m.base_color.rgb = BOT_TINT[i] * (m.name == "Blue" ? 1 : 0.45) }
    }
    if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.body_gl, &c.pose, c.world) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.body_gl, &c.pose, c.world) }
    if g.play.arena.bots[i].dead_s > 0 { return }
    gun := fighter_gun(g, i)
    gl := &g.guns_gl[g.bot_gun]
    ve.gl3d_model_set_visible(gl, "arms", false)
    if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, gl, nil, gun) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, gl, nil, gun) }
    ve.gl3d_model_set_visible(gl, "arms", true)
}

build_level :: proc(g: ^Game) {
    m := &g.level
    floor := ve.r3d_model_add_surface(m, .Flagstones, 256, 11, {0.62, 0.6, 0.56})
    outer := ve.r3d_model_add_surface(m, .Plaster, 256, 12, {0.78, 0.74, 0.66})
    wall := ve.r3d_model_add_surface(m, .Rock, 256, 13, {0.55, 0.53, 0.5})
    crate := ve.r3d_model_add_surface(m, .Planks, 256, 14, {0.66, 0.48, 0.3})
    for b, i in g.play.arena.boxes {
        c, h := (b.lo + b.hi) / 2, (b.hi - b.lo) / 2
        mat := i == 0 ? floor : i < 5 ? outer : b.hi.y > 2 ? wall : crate
        add_box(m, c, h, mat, i == 0 ? 0.25 : 0.5)
    }
    g.level_gl = ve.gl3d_model_upload(m)
    fighters_init(g)
    // tracers: a unit cube stretched along the shot, glowing
    cube := ve.r3d_mesh_cube()
    t1 := plain(&g.tracer, {1, 0.85, 0.5}, 1, 0, {6, 4.5, 1.6})
    ve.r3d_model_add_mesh(&g.tracer, "tracer", &cube, t1)
    ve.r3d_mesh_data_destroy(&cube)
    g.tracer_gl = ve.gl3d_model_upload(&g.tracer)
    mine := &g.my_tracer
    cube2 := ve.r3d_mesh_cube()
    t2 := plain(mine, {0.6, 0.95, 1}, 1, 0, {2.5, 5, 6})
    ve.r3d_model_add_mesh(mine, "tracer", &cube2, t2)
    ve.r3d_mesh_data_destroy(&cube2)
    g.my_tracer_gl = ve.gl3d_model_upload(mine)
    // the weapons in view, each with the arms holding it (weapon space:
    // x right, y up, -z along the barrel; the sights line up at y = 0.068)
    for &w in g.play.arena.weapons.weapons {
        m: ve.R3D_Model
        build_weapon(&m, w.look)
        append(&g.guns, m)
    }
    for &m in g.guns { append(&g.guns_gl, ve.gl3d_model_upload(&m)) }
    g.bot_gun = max(ve.weapon_find(&g.play.arena.weapons, "rifle"), 0)
    rk := plain(&g.rocket, {0.3, 0.3, 0.3}, 0.4, 0.8, {8, 3, 1})
    add_box(&g.rocket, {0, 0, 0}, {0.06, 0.06, 0.06}, rk)
    g.rocket_gl = ve.gl3d_model_upload(&g.rocket)
    bl := plain(&g.blast, {1, 0.6, 0.2}, 1, 0, {14, 6, 1.5})
    add_capsule(&g.blast, {0, 0, 0}, 1, 0.01, bl)
    g.blast_gl = ve.gl3d_model_upload(&g.blast)
}

// A rear sight: two glowing posts with the sight line (y 0.068) between.
rear_notch :: proc(m: ^ve.R3D_Model, z: f32, mat: int) {
    for x in ([2]f32{-0.009, 0.009}) { add_box(m, {x, 0.058, z}, {0.004, 0.01, 0.004}, mat) }
}

// A box between two points (arms): half width w across, from a to b.
add_beam :: proc(m: ^ve.R3D_Model, a, b: [3]f32, w: f32, mat: int) {
    mesh := ve.r3d_box_world_uv({0, 0, 0}, {w, w, 0.5}, 0, 0.5)
    z := b - a
    l := linalg.length(z)
    z /= l
    up := abs(z.y) > 0.9 ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0}
    x := linalg.normalize(linalg.cross(up, z))
    y := linalg.cross(z, x)
    c := (a + b) / 2
    for &v in mesh.vertices {
        p := v.pos
        v.pos = c + x * p.x + y * p.y + z * (p.z * l)
        n := v.normal
        v.normal = x * n.x + y * n.y + z * n.z
    }
    ve.r3d_model_add_mesh(m, "arms", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

// The weapon models: blocks of metal, polymer and wood by look, a trim in
// the player colour, glowing sight posts, and the two forearms with gloved
// hands on the grip and the fore-end (they go down and back out of view).
build_weapon :: proc(m: ^ve.R3D_Model, look: string) {
    dark := plain(m, {0.3, 0.31, 0.33}, 0.35, 0.9)
    poly := plain(m, {0.12, 0.12, 0.13}, 0.6, 0.1)
    wood := plain(m, {0.42, 0.26, 0.14}, 0.65)
    trim := plain(m, {0.75, 0.22, 0.14}, 0.5)
    sight := plain(m, {0.1, 0.1, 0.1}, 0.3, 0.5, {0.3, 2.2, 0.8})
    sleeve := plain(m, {0.16, 0.2, 0.17}, 0.85)
    glove := plain(m, {0.09, 0.08, 0.075}, 0.7)
    fore := [3]f32{0, -0.035, -0.24} // where the left hand holds
    switch look {
    case "pistol":
        add_box(m, {0, 0.028, -0.08}, {0.016, 0.022, 0.1}, dark)    // slide
        add_box(m, {0, 0.0, -0.07}, {0.015, 0.012, 0.085}, poly)    // frame
        add_box(m, {0, -0.06, 0.0}, {0.016, 0.05, 0.022}, poly)     // grip
        add_box(m, {0, -0.004, -0.13}, {0.017, 0.004, 0.03}, trim)
        rear_notch(m, 0.01, sight)
        add_box(m, {0, 0.062, -0.17}, {0.003, 0.006, 0.005}, sight)  // front
        fore = {-0.01, -0.07, -0.01}
    case "shotgun":
        add_box(m, {0, 0.0, -0.1}, {0.024, 0.032, 0.14}, dark)      // receiver
        add_box(m, {0, 0.012, -0.42}, {0.013, 0.013, 0.2}, dark)    // barrel
        add_box(m, {0, -0.022, -0.36}, {0.011, 0.011, 0.16}, dark)  // tube
        add_box(m, {0, -0.025, -0.27}, {0.026, 0.024, 0.08}, wood)  // pump
        add_box(m, {0, -0.05, 0.12}, {0.022, 0.04, 0.12}, wood)     // stock
        add_box(m, {0, -0.06, 0.0}, {0.017, 0.045, 0.02}, wood)     // grip
        add_box(m, {0, 0.064, -0.6}, {0.004, 0.004, 0.004}, sight)   // bead
        rear_notch(m, -0.02, sight)
        fore = {0, -0.04, -0.27}
    case "launcher":
        add_box(m, {0, 0.0, -0.15}, {0.045, 0.045, 0.32}, poly)     // tube
        add_box(m, {0, 0.0, -0.48}, {0.05, 0.05, 0.02}, trim)       // muzzle ring
        add_box(m, {0, -0.065, 0.0}, {0.018, 0.045, 0.022}, poly)   // grip
        rear_notch(m, -0.05, sight)
        add_box(m, {0.0, 0.062, -0.4}, {0.004, 0.006, 0.006}, sight)
        fore = {0, -0.06, -0.3}
    case: // rifle, carbine
        long := look == "rifle"
        add_box(m, {0, 0.0, -0.1}, {0.022, 0.03, 0.16}, dark)       // receiver
        add_box(m, {0, 0.008, long ? -0.4 : -0.34}, {0.01, 0.01, long ? 0.15 : 0.1}, dark) // barrel
        add_box(m, {0, -0.01, -0.28}, {0.024, 0.026, 0.09}, poly)   // fore-end
        add_box(m, {0, -0.075, -0.1}, {0.014, 0.05, 0.025}, poly)   // magazine
        add_box(m, {0, -0.03, 0.14}, {0.018, 0.035, 0.1}, poly)     // stock
        add_box(m, {0, -0.06, 0.0}, {0.016, 0.045, 0.02}, poly)     // grip
        add_box(m, {0, -0.012, -0.2}, {0.025, 0.005, 0.04}, trim)
        add_box(m, {0, 0.038, -0.04}, {0.012, 0.008, 0.02}, dark)   // rear sight block
        rear_notch(m, -0.04, sight)
        add_box(m, {0, 0.05, long ? -0.36 : -0.3}, {0.004, 0.012, 0.004}, dark)
        add_box(m, {0, 0.065, long ? -0.36 : -0.3}, {0.0025, 0.003, 0.004}, sight) // front post tip
    }
    // arms: the right hand on the grip, the left on the fore-end
    rh := [3]f32{0.0, -0.07, 0.01}
    add_box(m, rh, {0.03, 0.035, 0.035}, glove, name = "arms")
    add_beam(m, rh + {0.01, -0.02, 0.03}, {0.16, -0.3, 0.32}, 0.034, sleeve)
    add_box(m, fore, {0.03, 0.03, 0.04}, glove, name = "arms")
    add_beam(m, fore + {-0.01, -0.02, 0.02}, {-0.2, -0.32, 0.1}, 0.034, sleeve)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("fps_arena: renderer init failed"); os.exit(1) }
    ok: bool
    if g.pbr, ok = ve.gl3d_pbr_init(); !ok { os.exit(1) }
    if !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.look, _ = ve.r3d_look_by_name(LOOK)
    ve.ui_init(&g.ui)
    shooting := len(g.shot) > 0
    if !shooting { sound_init(e) } // audio.odin
    play_init(&g.play, g.play.seed, !shooting, FRAG_TARGET, ROUND_S, &sfx.mixer, e.window)
    if !shooting { arena_audio_init(&arena_audio, g.play.arena, &e.audio) } // audio3d.odin (the arena is reused every round)
    build_level(g)
    gfx_init(g, shooting)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(70)), near_z = 0.04, far_z = 200}
    if !shooting {
        ve.game_menu_open(&g.play.menu, .Title)
        return
    }
    // shots: stage the moment with the scripted pilots (check.odin)
    p := &g.play
    switch {
    case g.shot_result != .None:
        // online a peer client may take a round: play on until the outcome asked for
        for _ in 0 ..< CHECK_TRIES { if stage(p, g.shot_result == .Win, 0, true) == g.shot_result { break } }
        g.hit_t = 0
    case g.shot_menu >= 0 && ve.Game_Menu_Page(g.shot_menu) != .Pause:
        ve.game_menu_open(&p.menu, ve.Game_Menu_Page(g.shot_menu)) // the Title's arena overview
        g.title_t = 2
    case g.ragdoll_shot == "death":
        stage_ragdoll_death(p)
    case g.ragdoll_shot == "pile":
        stage_ragdoll_pile(p)
    case g.recoil_debug:
        stage(p, true, 9)
        stage_spray(p, 14) // hold the trigger in place: the pattern climbs
    case:
        stage(p, true, 9)
        stage_alive(p) // the frame shows the player up, weapon in hand
        g.hit_t = 0.15
        if g.shot_ads { stage_aim(p) }
        if g.shot_menu >= 0 { ve.game_menu_open(&p.menu, .Pause) }
    }
}

// --ragdoll death: the good pilot plays until it drops a bot; the frame is
// a third of a second into that bot's fall, seen down the sights.
stage_ragdoll_death :: proc(p: ^Play) {
    round_start(p)
    p.flow.state, p.flow.countdown = .Play, 0
    a := p.arena
    input: ve.InputState
    path: [dynamic][2]int
    defer delete(path)
    path_t, after := 0, -1
    for i := 0; i < 60 * 60 * 3; i += 1 {
        ve.input_script_frame(&input)
        if after < 0 { pilot_good(p, &input, &path, &path_t) }
        step(a, player_input(&p.controls, &input, DT))
        for j in a.deaths_now { if j != 0 && after < 0 && linalg.length(a.bots[j].k.pos - a.bots[0].k.pos) < 10 { after = 0 } }
        if after >= 0 { after += 1; if after >= 20 { break } }
        free_all(context.temp_allocator)
    }
}

// --ragdoll pile: three bots dropped onto one spot in front of the player,
// three seconds later: separate ragdolls collide with each other and rest.
stage_ragdoll_pile :: proc(p: ^Play) {
    round_start(p)
    p.flow.state, p.flow.countdown = .Play, 0
    a := p.arena
    me := &a.bots[0]
    // an open spot: the nearest cell to the middle with 2 m clear all round
    spot := [2]int{20, 20}
    search: for r in 0 ..< 18 {
        for dz in -r ..= r { for dx in -r ..= r {
            c := [2]int{20 + dx, 20 + dz}
            clear_ := true
            for ez in -3 ..= 3 { for ex in -6 ..= 3 { if ve.nav_cost(&a.nav, c + {ex, ez}) == ve.NAV_BLOCKED { clear_ = false } } }
            if clear_ { spot = c; break search }
        } }
    }
    at := [3]f32{f32(spot.x) + 0.5, 0, f32(spot.y) + 0.5}
    ve.r3d_kcc_place(&me.k, &a.world, at - {4.2, -0.2, 0})
    me.yaw, me.pitch = 0, -0.32
    for j in 1 ..< FIGHTERS {
        b := &a.bots[j]
        b.dead_s = 1000
        b.k.pos = at
        k := f32(j - 1)
        ve.r3d_ragdoll_humanoid_pose(&a.rag_skel, at + {0.25 * k - 0.25, 0.25 + 0.75 * k, 0.2 * k}, 0.9 * k + 0.3, a.rag_local[:], a.rag_global[:])
        // tipped over sideways as they drop
        tip := [3]f32{0.6 - 0.5 * k, 0, 0.9 - 0.4 * k}
        ve.r3d_ragdoll_activate(&a.ragdolls[j], a.rag_global[:], tip, tip * 6, 1)
    }
    for _ in 0 ..< 60 * 3 { step(a, {}); free_all(context.temp_allocator) }
}

// The view: first person in play; a slow drift over the yard behind the Title.
camera :: proc(g: ^Game) {
    p := &g.play
    if p.flow.state == .Title {
        t := g.title_t * 0.05
        c := [3]f32{SIZE / 2, 0, SIZE / 2}
        pos := c + [3]f32{math.cos(t) * 24, 11, math.sin(t) * 24}
        d := linalg.normalize(c + {0, 1, 0} - pos)
        g.cam.position = pos
        g.cam.yaw = math.atan2(d.x, -d.z)
        g.cam.pitch = math.asin(d.y)
        return
    }
    me := &p.arena.bots[0]
    eye := eye_of(me)
    pitch := me.pitch
    if me.dead_s > 0 { // fallen: the view drops to the floor and tilts
        k := 1 - me.dead_s / RESPAWN_S
        eye.y -= 1.2 * min(k * 3, 1)
        pitch -= 0.3 * min(k * 3, 1)
    }
    f := fwd_of(aim_yaw(me))
    g.cam.position = eye
    g.cam.yaw = math.atan2(f.x, -f.z) // the camera's yaw 0 looks down -z
    g.cam.pitch = pitch + (aim_pitch(me) - me.pitch) // the weapon's recoil kicks the view
    g.cam.fov_y = ve.weapon_fov(&me.rig, &p.arena.weapons, math.to_radians(f32(70)))
}

draw_scene :: proc(g: ^Game, shadow: bool) {
    r := g.r
    a := g.play.arena
    draw :: proc(g: ^Game, m: ^ve.GL3D_Model, mat: matrix[4, 4]f32, shadow: bool) {
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, m, nil, mat) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, m, nil, mat) }
    }
    draw(g, &g.level_gl, linalg.MATRIX4F32_IDENTITY, shadow)
    first_person := g.play.flow.state != .Title
    for &b, i in a.bots {
        if b.dead_s > 0 {
            if a.ragdolls[i].active && !(i == 0 && first_person) { draw_fighter(g, i, shadow) }
            continue
        }
        if i == 0 && first_person { continue }
        draw_fighter(g, i, shadow)
    }
    for &pk in a.pickups {
        if !ve.weapon_pickup_available(&pk) || pk.def < 0 { continue }
        spin := a.t * 1.6 + pk.pos.x
        bob := math.sin(a.t * 2 + pk.pos.z) * 0.06
        mat := linalg.matrix4_translate_f32(pk.pos + {0, bob, 0}) * linalg.matrix4_rotate_f32(spin, {0, 1, 0}) * linalg.matrix4_scale_f32({2, 2, 2})
        ve.gl3d_model_set_visible(&g.guns_gl[pk.def], "arms", false) // the weapon alone
        draw(g, &g.guns_gl[pk.def], mat, shadow)
        ve.gl3d_model_set_visible(&g.guns_gl[pk.def], "arms", true)
    }
    if shadow { return }
    for &rk in a.rockets { draw(g, &g.rocket_gl, linalg.matrix4_translate_f32(rk.p.pos), false) }
    for bl in a.blasts {
        s := 0.4 + bl.w * 6
        draw(g, &g.blast_gl, linalg.matrix4_translate_f32(bl.xyz) * linalg.matrix4_scale_f32({s, s, s}), false)
    }
    for tr in a.tracers {
        d := tr.b - tr.a
        l := linalg.length(d)
        if l < 0.05 { continue }
        x := d / l
        up := abs(x.y) > 0.9 ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0}
        y := linalg.normalize(linalg.cross(up, x))
        z := linalg.cross(x, y)
        w := f32(0.014) * (1 - tr.age / 0.4) + 0.006
        // the near part of a tracer is a streak toward the hit
        from := tr.a + d * min(tr.age * 2.5, 0.8)
        mid := (from + tr.b) / 2
        draw(g, tr.mine ? &g.my_tracer_gl : &g.tracer_gl, basis_matrix(x * linalg.length(tr.b - from), y * w, z * w, mid), false)
    }
    _ = r
}

// The weapon in hand and the arms in their own pass (shooter_view.odin and
// gl3d_viewmodel.odin): own FOV, depth cleared, so they never clip into a
// wall; sway, bob, kick, aim, reload and switch motions from the weapon rig.
viewmodel_step :: proc(g: ^Game, dt: f32) {
    me := &g.play.arena.bots[0]
    view := [2]f32{g.cam.yaw, g.cam.pitch}
    d := view - g.last_view
    d.x = wrap_angle(d.x)
    g.last_view = view
    if abs(d.x) > 0.5 || abs(d.y) > 0.5 || g.frames == 0 { d = {} } // a respawn or a cut
    ve.viewmodel_update(&g.vm, &me.rig, &g.play.arena.weapons, {d.x, -d.y}, ve.r3d_kcc_horizontal_speed(&me.k) / me.k.run_speed, me.k.on_floor, dt)
}

draw_gun :: proc(g: ^Game) {
    me := &g.play.arena.bots[0]
    if g.play.flow.state == .Title || me.dead_s > 0 || me.rig.count == 0 { return }
    def := me.rig.slots[me.rig.current].def
    ve.gl3d_viewmodel_begin(g.r, &g.cam, g.vm.fov_y)
    ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.guns_gl[def], nil, ve.viewmodel_matrix(&g.vm, &g.cam))
    ve.gl3d_viewmodel_end(g.r)
}

ink :: ve.UI_HUD_INK
shade :: ve.UI_HUD_SHADOW

draw_hud :: proc(g: ^Game) {
    ui := &g.ui
    p := &g.play
    a := p.arena
    sw, sh := f32(g.r.width), f32(g.r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    defer g.r.ui_cmds = ve.ui_end(ui)
    if p.flow.state == .Title {
        ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
        if ve.game_menu_page(&p.menu) == .Title {
            rule := fmt.tprintf("Free for all against three bots  ·  first to %d frags  ·  4:00 on the clock", FRAG_TARGET)
            if p.online != nil { rule = fmt.tprintf("Online on 127.0.0.1: you, a bot client and two server bots  ·  first to %d frags  ·  4:00", FRAG_TARGET) }
            rs := ve.ui_text_size(ui, rule, 1.3 * k)
            ve.ui_text_scaled(ui, (sw - rs.x) / 2, sh * 0.22, rule, {225, 230, 238, 255}, 1.3 * k, shade)
        }
        return
    }
    me := &a.bots[0]
    // the network panel (online: --net-stats or F3): ping, loss, corrections, interpolation delay
    if p.online != nil && net_stats_on { ve.net_overlay_draw(ui, online_overlay(p.online, 0), 16 * k, sh * 0.26, k, "Network (client 1)") }
    // damage flash
    if g.hurt_t > 0 { ve.ui_rect(ui, {0, 0, sw, sh}, {200, 20, 10, u8(min(g.hurt_t * 300, 110))}) }
    // crosshair and hit marker
    cx, cy := math.round(sw / 2), math.round(sh / 2)
    wd := ve.weapon_rig_def(&me.rig, &a.weapons)
    if me.dead_s == 0 && wd != nil {
        // the gap shows the spread cone (degrees to pixels at the current FOV)
        cone := ve.weapon_spread(&me.rig, wd, ve.r3d_kcc_horizontal_speed(&me.k) / me.k.run_speed, !me.k.on_floor)
        px_per_deg := sh / 2 / math.tan(g.cam.fov_y / 2) * math.PI / 180
        gap, len_, th := math.round(max(cone * px_per_deg, 5 * k)), math.round(9 * k), max(math.round(2 * k), 2)
        ch := ve.Ui_Color{240, 250, 255, u8(230 * (1 - me.rig.ads * 0.85))}
        ve.ui_rect(ui, {cx - gap - len_, cy - th / 2, len_, th}, ch)
        ve.ui_rect(ui, {cx + gap, cy - th / 2, len_, th}, ch)
        ve.ui_rect(ui, {cx - th / 2, cy - gap - len_, th, len_}, ch)
        ve.ui_rect(ui, {cx - th / 2, cy + gap, th, len_}, ch)
        if me.rig.ads > 0.5 { ve.ui_rect(ui, {cx - th, cy - th, th * 2, th * 2}, {255, 90, 70, 240}) }
        if g.recoil_debug { draw_recoil_debug(g, ui, cx, cy, px_per_deg, k) }
        if g.hit_t > 0 {
            hc := g.frag_t > 0 ? ve.Ui_Color{255, 90, 70, 255} : ve.Ui_Color{255, 255, 255, 255}
            for s in ([4][2]f32{{-1, -1}, {1, -1}, {-1, 1}, {1, 1}}) {
                for j in 0 ..< 4 {
                    d := (14 + f32(j) * 2.5) * k
                    ve.ui_rect(ui, {cx + s.x * d - th / 2, cy + s.y * d - th / 2, th + 1, th + 1}, hc)
                }
            }
        }
    }
    // top: the clock, your frags and the leader
    left := max(a.time_limit - a.t, 0)
    tc := clock(left)
    ts := ve.ui_text_size(ui, tc, 2.4 * k)
    ve.ui_text_scaled(ui, (sw - ts.x) / 2, 14 * k, tc, left < 30 ? ve.Ui_Color{255, 150, 120, 255} : ink, 2.4 * k, shade)
    goal := fmt.tprintf("first to %d", a.frag_target)
    gs := ve.ui_text_size(ui, goal, 1.1 * k)
    ve.ui_text_scaled(ui, (sw - gs.x) / 2, 14 * k + ts.y + 2 * k, goal, {200, 206, 216, 220}, 1.1 * k, shade)
    // scoreboard, top right
    order := [FIGHTERS]int{0, 1, 2, 3}
    for i in 1 ..< FIGHTERS { for j := i; j > 0 && a.bots[order[j]].frags > a.bots[order[j - 1]].frags; j -= 1 { order[j], order[j - 1] = order[j - 1], order[j] } }
    bx, by := sw - 230 * k, 18 * k
    ve.ui_rect(ui, {bx - 12 * k, by - 8 * k, 222 * k, (24 * FIGHTERS + 12) * k}, {10, 12, 16, 150})
    for idx, row in order {
        b := &a.bots[idx]
        ry := by + f32(row) * 24 * k
        ve.ui_rect(ui, {bx, ry + 5 * k, 10 * k, 10 * k}, BOT_INK[idx])
        col := idx == 0 ? ve.Ui_Color{255, 255, 255, 255} : ve.Ui_Color{210, 214, 222, 235}
        ve.ui_text_scaled(ui, bx + 18 * k, ry, NAMES[idx], col, 1.45 * k, shade)
        n := fmt.tprintf("%d", b.frags)
        ns := ve.ui_text_size(ui, n, 1.45 * k)
        ve.ui_text_scaled(ui, bx + 120 * k - ns.x, ry, n, col, 1.45 * k, shade)
        if b.dead_s > 0 { ve.ui_text_scaled(ui, bx + 140 * k, ry + 3 * k, "down", {170, 170, 170, 220}, 1.1 * k, shade) }
    }
    // bottom left: health; bottom right: ammo
    ve.ui_text_scaled(ui, 28 * k, sh - 74 * k, fmt.tprintf("%d", me.hp), me.hp > 35 ? ink : ve.Ui_Color{255, 120, 100, 255}, 2.6 * k, shade)
    ve.ui_text_scaled(ui, 28 * k + 70 * k, sh - 64 * k, "health", {200, 204, 212, 220}, 1.2 * k, shade)
    ve.ui_bar(ui, {28 * k, sh - 34 * k, 220 * k, 10 * k}, f32(me.hp) / 100)
    if slot := ve.weapon_rig_slot(&me.rig); slot != nil && wd != nil {
        reloading := me.rig.phase == .Reloading
        ammo := reloading ? "reloading" : fmt.tprintf("%d", slot.mag)
        as := ve.ui_text_size(ui, ammo, 2.6 * k)
        rs := fmt.tprintf("/ %d", slot.reserve)
        rsz := ve.ui_text_size(ui, rs, 1.5 * k)
        ve.ui_text_scaled(ui, sw - as.x - rsz.x - 36 * k, sh - 74 * k, ammo, slot.mag == 0 && !reloading ? ve.Ui_Color{255, 120, 100, 255} : ink, 2.6 * k, shade)
        ve.ui_text_scaled(ui, sw - rsz.x - 28 * k, sh - 64 * k, rs, {200, 204, 212, 230}, 1.5 * k, shade)
        if me.rig.phase != .Ready { ve.ui_bar(ui, {sw - 188 * k, sh - 34 * k, 160 * k, 8 * k}, ve.weapon_rig_phase_progress(&me.rig)) }
        // the weapons carried, the one in hand bright
        y := sh - 104 * k
        for i := me.rig.count - 1; i >= 0; i -= 1 {
            s := &me.rig.slots[i]
            name := fmt.tprintf("%d  %s", i + 1, a.weapons.weapons[s.def].name)
            ns := ve.ui_text_size(ui, name, 1.25 * k)
            on := i == me.rig.current
            ve.ui_text_scaled(ui, sw - ns.x - 28 * k, y, name, on ? ve.Ui_Color{255, 230, 160, 255} : ve.Ui_Color{180, 186, 196, 200}, 1.25 * k, shade)
            y -= ns.y + 4 * k
        }
    }
    // your frags under the health
    fs := fmt.tprintf("Frags %d", me.frags)
    ve.ui_text_scaled(ui, 28 * k, sh - 110 * k, fs, ink, 1.6 * k, shade)
    // fallen / countdown
    if me.dead_s > 0 && p.flow.state == .Play {
        who := a.killer >= 0 ? fmt.tprintf("Fragged by %s", NAMES[a.killer]) : "Fragged"
        ws := ve.ui_text_size(ui, who, 2.2 * k)
        ve.ui_text_scaled(ui, (sw - ws.x) / 2, sh * 0.36, who, BOT_INK[max(a.killer, 0)], 2.2 * k, shade)
        rs := fmt.tprintf("respawning in %.1f", me.dead_s)
        r2 := ve.ui_text_size(ui, rs, 1.4 * k)
        ve.ui_text_scaled(ui, (sw - r2.x) / 2, sh * 0.36 + ws.y + 6 * k, rs, ink, 1.4 * k, shade)
    }
    if n := ve.game_flow_countdown_number(&p.flow); n > 0 {
        t := fmt.tprintf("%d", n)
        s := ve.ui_text_size(ui, t, 6 * k)
        ve.ui_text_scaled(ui, (sw - s.x) / 2, sh * 0.3, t, ink, 6 * k, shade)
        h := fmt.tprintf("First to %d frags wins", a.frag_target)
        hs := ve.ui_text_size(ui, h, 1.6 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh * 0.3 + s.y + 10 * k, h, ink, 1.6 * k, shade)
    }
    if !p.menu.open && !p.result.open {
        key :: proc(p: ^Play, a: string) -> string { return ve.input_action_key_text(&p.controls, a) } // follows rebinding
        hint := fmt.tprintf("%s%s%s%s move  ·  mouse look  ·  left click / %s fire  ·  right click aim  ·  %s reload  ·  1-4 / %s weapon  ·  %s jump  ·  %s pause",
            key(p, "forward"), key(p, "left"), key(p, "back"), key(p, "right"), key(p, "fire"), key(p, "reload"), key(p, "weapon_next"), key(p, "jump"), key(p, "pause"))
        hs := ve.ui_text_size(ui, hint, 1.05 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 8 * k, hint, {200, 204, 212, 200}, 1.05 * k, shade)
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
}

// Effects and sound for what the last arena step reported.
react :: proc(g: ^Game, ev: bit_set[Event], sound: bool) {
    if .Fire in ev { g.recoil_t = 1; g.flash_t = 0.05 }
    if .Hit in ev { g.hit_t = 0.18 }
    if .Frag in ev { g.frag_t = 0.4; g.hit_t = 0.4 }
    if .Hurt in ev { g.hurt_t = 0.35 }
    if sound { sound_events(ev) }
}

tick :: proc(g: ^Game, dt: f32) {
    g.hit_t = max(g.hit_t - dt, 0)
    g.frag_t = max(g.frag_t - dt, 0)
    g.hurt_t = max(g.hurt_t - dt, 0)
    g.flash_t = max(g.flash_t - dt, 0)
    g.recoil_t = max(g.recoil_t - dt * 9, 0)
    g.title_t += dt
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    dt := f32(e.delta_time)
    p := &g.play
    if len(g.shot) == 0 {
        was := p.flow.state
        fr := play_frame(p, &e.input, dt, &sfx.mixer, e.window)
        if fr.changed { ve.audio_mixer_apply(sfx.audio, &sfx.mixer) }
        if fr.click { ve.game_sfx_play(&sfx, "click") }
        if fr.began { ve.game_sfx_play(&sfx, "go") }
        if p.quit { e.running = false }
        if was != .Countdown && p.flow.state == .Countdown { g.acc = 0; g.pending = {} }
        // mouse look: the pointer is captured only while playing
        want := fr.step && !p.menu.open && !p.result.open
        if want != g.relative { SDL.SetRelativeMouseMode(want ? true : false); g.relative = want }
        if fr.step {
            in_ := player_input(&p.controls, &e.input, dt)
            g.pending.move, g.pending.fire = in_.move, in_.fire
            g.pending.look += in_.look
            g.pending.jump |= in_.jump
            g.pending.reload |= in_.reload
            g.acc += dt
            for g.acc >= DT && ve.game_flow_playing(&p.flow) {
                play_step(p, g.pending)
                g.pending.look, g.pending.jump, g.pending.reload = {}, false, false
                react(g, p.arena.events, true)
                play_rumble(p, &e.input, p.arena.events) // menus.odin
                if o := play_after_step(p); o != .None {
                    ve.game_sfx_play(&sfx, o == .Win ? "win" : "died")
                }
                g.acc -= DT
            }
        } else {
            g.acc = 0
            g.pending = {}
        }
        sound_step(dt)
        arena_audio_step(&arena_audio, arena_listener(&p.arena.bots[0]), dt, p.menu.open, &sfx.mixer)
        tick(g, dt)
    }
    camera(g)
    if !p.menu.open || p.flow.state == .Title || g.frames == 0 { fighters_step(g, len(g.shot) > 0 ? DT : dt) }
    if p.flow.state != .Title { viewmodel_step(g, dt) }
    r := g.r
    ve.gl3d_env_lights_clear(&g.env)
    if g.flash_t > 0 { // the muzzle flash
        right, up, fwd := ve.r3d_camera_basis(&g.cam)
        ve.gl3d_env_light_add(&g.env, {position = g.cam.position + fwd * 0.8 + right * 0.2 - up * 0.1, color = {6, 4.5, 2}, radius = 6})
    }
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, len(g.shot) > 0 ? 1.0 / 60 : dt)
    if t := ve.scene_gfx_tier(&g.gfx); t != g.look_tier { g.look_tier = t; ve.scene_gfx_look(&g.gfx, r, &g.env, g.look) } // a tier change
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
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
    draw_gun(g)
    draw_hud(g)
    ve.gl3d_end_frame(r)
    g.frames += 1
    if len(g.shot) > 0 && g.frames >= 90 { // let auto exposure settle
        save_ppm(g, g.shot)
        e.running = false
    }
}

// --recoil-debug: the recoil pattern of the weapon in hand drawn over the
// crosshair (each shot's offset, summed, in degrees to pixels), the view's
// recoil now (red), the spread cone (circle) and the numbers.
draw_recoil_debug :: proc(g: ^Game, ui: ^ve.Ui, cx, cy, px_per_deg, k: f32) {
    me := &g.play.arena.bots[0]
    a := g.play.arena
    d := ve.weapon_rig_def(&me.rig, &a.weapons)
    if d == nil { return }
    ve.ui_rect(ui, {cx - 250 * k, cy - 330 * k, 500 * k, 360 * k}, {8, 10, 14, 120})
    sum: [2]f32
    for i in 0 ..< 30 {
        sum += d.recoil[min(i, len(d.recoil) - 1)]
        x, y := cx + sum.y * px_per_deg, cy - sum.x * px_per_deg
        c := ve.Ui_Color{120, 220, 255, 230}
        if i == 0 { c = {255, 255, 255, 255} }
        ve.ui_rect(ui, {x - 3 * k, y - 3 * k, 6 * k, 6 * k}, c)
        if i < 9 || i % 5 == 4 { ve.ui_text_scaled(ui, x + 6 * k, y - 8 * k, fmt.tprintf("%d", i + 1), {200, 230, 255, 220}, 1 * k, ve.UI_HUD_SHADOW) }
    }
    // the view's recoil now
    rx, ry := cx + me.recoil.y * px_per_deg, cy - me.recoil.x * px_per_deg
    ve.ui_rect(ui, {rx - 5 * k, ry - 5 * k, 10 * k, 10 * k}, {255, 70, 60, 255})
    // the spread cone
    cone := ve.weapon_spread(&me.rig, d, 0, false) * px_per_deg
    for s in 0 ..< 48 {
        t := f32(s) / 48 * 2 * math.PI
        ve.ui_rect(ui, {cx + math.cos(t) * cone - 1, cy + math.sin(t) * cone - 1, 2, 2}, {255, 220, 120, 220})
    }
    lines := [?]string{
        fmt.tprintf("%s  ·  %s  ·  %.0f rpm", d.name, ve.WEAPON_MODE_NAMES[d.mode], 60 / d.interval),
        fmt.tprintf("30-round climb %.1f° up, %.1f° side; recovers %.0f°/s after %.2f s", sum.x, sum.y, d.recoil_recover, d.recoil_delay),
        fmt.tprintf("spread hip %.2f° aimed %.2f° bloom %.2f°/shot (max %.1f°)", d.spread_hip, d.spread_ads, d.spread_bloom, d.spread_max),
        fmt.tprintf("view recoil now %.2f° up %.2f° side, round %d", me.recoil.x, me.recoil.y, me.rig.shot_index),
    }
    y := cy + 40 * k
    for l in lines {
        s := ve.ui_text_size(ui, l, 1.15 * k)
        ve.ui_text_scaled(ui, cx - s.x / 2, y, l, {225, 232, 240, 255}, 1.15 * k, ve.UI_HUD_SHADOW)
        y += s.y + 3 * k
    }
}

save_ppm :: proc(g: ^Game, path: string) {
    r := g.r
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("fps_arena: cannot write", path); return }
    fmt.printfln("ARENA shot=%s", path)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    if g.relative { SDL.SetRelativeMouseMode(false) }
    arena_audio_destroy(&arena_audio)
    ve.ui_destroy(&g.ui)
    for &m in ([]^ve.GL3D_Model{&g.level_gl, &g.tracer_gl, &g.my_tracer_gl, &g.rocket_gl, &g.blast_gl}) { ve.gl3d_model_destroy(m) }
    for &m in ([]^ve.R3D_Model{&g.level, &g.tracer, &g.my_tracer, &g.rocket, &g.blast}) { ve.r3d_model_destroy(m) }
    for &m in g.guns_gl { ve.gl3d_model_destroy(&m) }
    for &m in g.guns { ve.r3d_model_destroy(&m) }
    delete(g.guns_gl); delete(g.guns)
    for &c in g.fighter { ve.r3d_character_destroy(&c) }
    ve.gl3d_model_destroy(&g.body_gl); ve.r3d_model_destroy(&g.body)
    play_destroy(&g.play)
    ve.scene_gfx_destroy(&g.gfx)
    ve.scene_level_destroy(&studio_level)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}

game_handle_event :: proc(e: ^ve.Engine, event: ^SDL.Event) -> bool {
    g := cast(^Game)e.user_data
    if event.type == .KEYDOWN && event.key.keysym.sym == .F3 && event.key.repeat == 0 { net_stats_on = !net_stats_on }
    if event.type == .WINDOWEVENT && event.window.event == .RESIZED && g.r != nil {
        w, h := event.window.data1, event.window.data2
        if w > 0 && h > 0 { ve.gl3d_resize(g.r, w, h) }
    }
    return true
}
