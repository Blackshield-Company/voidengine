package dusk_chapel

// Window, input, drawing, animation, sound and HUD. Reads the simulation
// (game.odin) and never changes it except through sim_step with the player's
// input (and F9 loading a save).

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strconv"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

FETCHED :: "assets/fetched"
GENERATED :: "assets/generated"
BAKE_DIR :: GENERATED + "/bake" // `make bake` (tools/bake) writes the level's baked lighting here

no_bake: bool // --no-bake: the level without its baked lighting (comparison shots)
KNIGHT_HEIGHT :: f32(1.85)
// ground layers (Poly Haven sets): forest floor, rock (steep slopes), meadow grass, dirt path
GROUND_LAYERS :: [4]string{FETCHED + "/forrest_ground_01", FETCHED + "/rock_face_03", FETCHED + "/sparse_grass", FETCHED + "/rocky_trail"}
GROUND_UV :: [4]f32{0.2, 0.12, 0.2, 0.25}
SPLAT_RES :: 256
SUN_AZIMUTH_DEG :: 35 // direction the sunlight travels, from +Z toward +X (0 = straight at the spawn)
CANDLE :: R3D_Light_Style{radius = 4.5, color = {2.4, 1.25, 0.45}}
SCONCE :: R3D_Light_Style{radius = 7.5, color = {3.2, 1.6, 0.55}}

R3D_Light_Style :: struct { radius: f32, color: [3]f32 }

Mesh :: struct {
    model: ve.R3D_Model,
    gl:    ve.GL3D_Model,
    pose:  ve.R3D_Model_Pose,
}

// One animated knight: the shared rig with its own pose and clip player.
Knight :: struct {
    mesh:   Mesh,
    anim:   ve.R3D_Anim_Player,
    clip:   int,
    clips:  [Knight_Clip]int,
    scale:  f32,
    lods:   int, // authored LOD levels (the realistic knight: LOD1_, LOD2_ meshes)
    radius: f32, // level-0 bounding radius (model units)
    rag:    Knight_Rag, // hit reactions and death (ragdoll.odin)
    duel:   Duel_Pose,  // the fencing on the arms (duel_pose.odin)
    fx:     Knight_Fx,  // blow recoil, stagger, sword contact (fight_fx.odin)
}

// The realistic knight (INKXO, CC-BY 4.0, CMU motion capture; ASSETS.md),
// copied from the engine's examples/templar3d/assets by tools/fetch_assets.py.
// Without it the Quaternius King with the generated Templar kit stands in.
REAL_KNIGHT :: "knight_k2.glb"
KNIGHT_LOD_SIZES := [2]f32{0.035, 0.015} // radius / distance: LOD1 beyond ~28 m, LOD2 beyond ~65 m

Knight_Clip :: enum { Idle, Walk, Run, Slash, Hurt, Death, Block }

Game :: struct {
    e:        ^ve.Engine,
    r:        ^ve.GL3D_Renderer,
    pbr:      ve.GL3D_Pbr,
    env:      ve.GL3D_Env,
    look:     ve.R3D_Look,
    ter:      ve.R3D_Terrain,
    gter:     ve.GL3D_Terrain,
    chapel:   ^Mesh, // heap: a GL3D_Model points at its source model, so meshes never move
    props:    map[string]^Mesh,
    relic:    ^Mesh,
    grass:    ^Mesh,
    grass_at: [dynamic]linalg.Matrix4f32,
    hero, foe: ^Knight,
    bodies:   ve.R3D_Body_World, // the knights' ragdolls (ragdoll.odin)
    lights:   [dynamic]ve.R3D_Point_Light,
    flames:   [dynamic]ve.R3D_Emitter, // a small flame per candle and sconce, dust motes in the nave (engine particles)
    orbit:    ve.R3D_Orbit_Camera,
    cam:      ve.R3D_Camera,
    controls: ve.Input_Action_Map,
    ui:       ve.Ui,
    sim:      Sim,
    acc:      f64,
    time:     f32,
    data_dir: string,
    notices:  ve.Ui_Notices,
    hp_ghost, foe_ghost: ve.Ui_Bar_Ghost,
    mixer:    ve.Audio_Mixer,
    sound:    bool,
    shot, at: string,
    frames:   int,
    nav_debug: bool, // navmesh and the guardian's path drawn over the scene (--nav, F3)
    ent_labels: bool, // each level entity's name and kind over it (--ents, F4)
    // hot reload (hot.odin): build of the code now running, and for
    // --hot-check the library to switch to mid-run, the autopilot and the result
    code_version: int,
    hot_next:     string,
    hot_ok:       bool,
    scripted:     bool,
    ap:           Autopilot,
    // --showcase DIR: a scripted fight, every step saved (showcase in main.odin)
    showcase:     string,
    sc:           Showcase_Bot,
    // what each fighter telegraphs (ve.duel_tell; player, guardian) and the caption over its head
    tells:        [2]Duel_Show,
}

// A fighter's telegraph this frame and the caption it leaves (held a moment so it can be read).
Duel_Show :: struct {
    tell:  ve.Duel_Tell,
    side:  ve.Duel_Guard,
    cap:   ve.Duel_Tell,
    cap_s: f32,
    parries: int, // the fighter's parry count last frame (PARRY is captioned on a parry made, not on every raise)
    combo:   bool, // the riposte came out of this fighter's parry: "PARRY - RIPOSTE"
}

DUEL_CAPTION_S :: f32(0.9)

// The fencing brain behind the player, when a script fences for it (showcase, hot-check).
player_brain :: proc(g: ^Game) -> ^ve.Duel_Brain {
    if len(g.showcase) > 0 && g.sc.fencing { return &g.sc.fence }
    if g.scripted && g.ap.fencing { return &g.ap.fence }
    return nil
}

duel_show_update :: proc(g: ^Game, dt: f32) {
    s := &g.sim
    f := [2]^Fighter{&s.player, &s.foe}
    brain := [2]^ve.Duel_Brain{player_brain(g), &s.fence}
    for i in 0 ..< 2 {
        sh := &g.tells[i]
        sh.tell, sh.side = ve.duel_tell(&f[i].duel, &f[1 - i].duel, brain[i])
        if f[i].hp.dead { sh.tell = .None }
        sh.cap_s = max(sh.cap_s - dt, 0)
        // a parry made, or a riposte under way, takes over the caption; timing a parry shows while it lasts
        if f[i].duel.parries > sh.parries { sh.cap, sh.cap_s = .Parry, DUEL_CAPTION_S; sh.combo = false }
        sh.parries = f[i].duel.parries
        #partial switch sh.tell {
        case .Riposte:
            if sh.cap != .Riposte { sh.combo = sh.cap == .Parry && sh.cap_s > 0; sh.cap, sh.cap_s = .Riposte, DUEL_CAPTION_S } else { sh.cap_s = max(sh.cap_s, DUEL_CAPTION_S * 0.5) }
        case .Parry_Wait:
            if sh.cap_s <= 0 || sh.cap == .Parry_Wait { sh.cap, sh.cap_s = .Parry_Wait, 0.2 }
        }
    }
}

// The captions over the fighters' heads.
duel_captions :: proc(g: ^Game, screen: [2]f32, sc: f32) {
    s := &g.sim
    vp := ve.r3d_camera_view_proj(&g.cam, screen.x / max(screen.y, 1), false)
    pos := [2][3]f32{s.player.body.pos, s.foe.body.pos}
    for i in 0 ..< 2 {
        sh := &g.tells[i]
        if sh.cap_s <= 0 { continue }
        text: string
        col := UI_INK
        #partial switch sh.cap {
        case .Parry_Wait: text, col = fmt.tprintf("reads %v", duel_side_name(sh.side)), {200, 210, 230, 230}
        case .Parry: text, col = "PARRY", {255, 226, 140, 255}
        case .Riposte: text, col = sh.combo ? "PARRY - RIPOSTE" : "RIPOSTE", {255, 150, 110, 255}
        case: continue
        }
        a := min(sh.cap_s / 0.25, 1)
        col.a = u8(f32(col.a) * a)
        p := pos[i] + {0, 2.2, 0}
        c := vp * [4]f32{p.x, p.y, p.z, 1}
        if c.w < 0.5 { continue }
        x, y := (c.x / c.w * 0.5 + 0.5) * screen.x, (0.5 - c.y / c.w * 0.5) * screen.y
        tw := ve.ui_text_size(&g.ui, text, 1.6 * sc)
        ve.ui_text_scaled(&g.ui, x - tw.x / 2, y, text, col, 1.6 * sc, {0, 0, 0, u8(170 * a)})
    }
}

duel_side_name :: proc(g: ve.Duel_Guard) -> string {
    switch g {
    case .Left: return "left"
    case .Right: return "right"
    case .High: return "high"
    case .Centre: return "thrust"
    }
    return ""
}

HOT_CHECK_SWITCH :: 200 // --hot-check: frame of the switch to the second build
HOT_CHECK_FRAMES :: 300 // and of the shot (one step per frame: mid-fight)

// hot: take the game code from game.so next to the executable (or hot_so)
// and reload it when it changes (hot.odin, `make hot`). hot_next: switch to
// that library mid-run, then shoot (--hot-check); returns whether it held.
run_window :: proc(width, height: i32, shot, at: string, nav_debug := false, ent_labels := false, hot := false, hot_so := "", hot_next := "", showcase := "") -> bool {
    g := new(Game)
    g.showcase = showcase
    g.shot, g.at = shot, at
    g.nav_debug, g.ent_labels = nav_debug, ent_labels
    g.hot_next = hot_next
    g.scripted = len(hot_next) > 0
    config := ve.EngineConfig{
        title = TITLE, width = width, height = height,
        target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1,
        app_id = "dusk_chapel",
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
    if len(showcase) > 0 { return g.sc.ok }
    ok := e.user_data != nil && (cast(^Game)e.user_data).hot_ok
    return ok
}

fail :: proc(msg: string, args: ..any) -> ! {
    fmt.eprint("dusk_chapel: ")
    fmt.eprintfln(msg, ..args)
    os.exit(1)
}

mesh_load :: proc(path: string) -> ^Mesh {
    m := new(Mesh)
    ok: bool
    m.model, ok = ve.r3d_model_load(path)
    if !ok { fail("cannot load %s (run tools/fetch_assets.py)", path) }
    m.gl = ve.gl3d_model_upload(&m.model)
    ve.r3d_model_pose_init(&m.pose, &m.model)
    return m
}

mesh_destroy :: proc(m: ^Mesh) {
    ve.gl3d_model_destroy(&m.gl)
    ve.r3d_model_pose_destroy(&m.pose)
    ve.r3d_model_destroy(&m.model)
}

@(export)
game_init :: proc(e: ^ve.Engine) {
    ve.engine_game_module_attach(e) // this code may be game.so (hot reload)
    if e.user_data == nil { e.user_data = new(Game) } // a reload after Game changed size starts fresh
    g := cast(^Game)e.user_data
    g.e = e
    g.code_version = HOT_CODE_VERSION
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fail("renderer init failed") }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok { os.exit(1) }
    if !ve.gl3d_env_init(&g.env, ve.r3d_quality_settings(QUALITY).shadow_res) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.look, _ = ve.r3d_look_by_name(LOOK)
    // art direction: the low sun behind the chapel, a little to the west, so the walk in is into the light
    {
        d := g.look.sun_direction
        h := linalg.length(d.xz)
        a := math.to_radians(f32(SUN_AZIMUTH_DEG))
        g.look.sun_direction = {math.sin(a) * h, d.y, math.cos(a) * h}
    }
    ve.gl3d_look_apply(g.r, &g.env, g.look, QUALITY)
    if !ve.gl3d_env_load_hdri(g.r, &g.env, FETCHED + "/hdri/spruit_sunrise_1k.hdr", g.look.sun_direction) {
        fmt.eprintln("dusk_chapel: no HDRI; analytic sky light only")
    }
    if ok, line := ve.input_action_map_load_text(&g.controls, CONTROLS); !ok { fmt.eprintln("dusk_chapel: bad CONTROLS line", line) }
    if err := sim_init(&g.sim); len(err) > 0 { fail("%s: %s", LEVEL_FILE, err) }
    if !no_bake { bake_apply(g) }
    if len(g.shot) > 0 && !g.scripted { shot_prepare(&g.sim, g.at) }

    // ground: the simulation's heightfield, four Poly Haven layers, a painted splat
    s := &g.sim
    if !ve.r3d_terrain_init(&g.ter, &s.hf, 64, 80) { fail("terrain init") }
    if !ve.gl3d_terrain_init(&g.gter, &g.ter) { os.exit(1) }
    LW :: 1024
    layers := GROUND_LAYERS
    albedo, normal, orm, lok := ve.r3d_ground_layers_load(layers[:], "_1k.jpg", LW)
    if !lok { fail("ground textures missing (run tools/fetch_assets.py)") }
    ve.gl3d_terrain_set_layers(&g.gter, albedo, normal, orm, LW, LW, 4)
    delete(albedo); delete(normal); delete(orm)
    g.gter.uv_scale = GROUND_UV * 0.5
    g.gter.layer_tint = {{1.0, 1.02, 0.95, 1}, {0.95, 0.95, 0.95, 1}, {0.72, 0.92, 0.5, 1}, {1.0, 0.97, 0.93, 1}} // the grass layer greened
    g.gter.macro = 0.55
    g.gter.normal_strength = 1.35
    g.gter.detail_normal = ve.r3d_quality_settings(QUALITY).detail_normal
    g.gter.cliff_layer = 2
    g.gter.cliff_slope = {0.9, 0.8}
    splat := paint_splat(s)
    ext := f32(HF_SIZE - 1) * HF_SPACING
    ve.gl3d_terrain_set_splat(&g.gter, splat, SPLAT_RES, SPLAT_RES, HF_ORIGIN, {ext, ext})
    delete(splat)

    // chapel, props, candles
    g.chapel = mesh_load(s.chapel_model)
    for p in sim_props(s) {
        if p.model in g.props { continue }
        path: string
        switch p.model {
        case "fir": path = FETCHED + "/real/fir_sapling_medium/fir_sapling_medium_1k.gltf"
        case "boulder": path = FETCHED + "/real/boulder_01/boulder_01_1k.gltf"
        case "stump": path = FETCHED + "/real/tree_stump_01/tree_stump_01_1k.gltf"
        case "fern": path = FETCHED + "/real/fern_02/fern_02_1k.gltf"
        case: fail("unknown prop model %q in %s", p.model, LEVEL_FILE)
        }
        g.props[p.model] = mesh_load(path)
    }
    load_candles(g)
    g.grass = grass_mesh()
    ve.gl3d_model_enable_instancing(&g.pbr, &g.grass.gl)
    grass_place(s, &g.grass_at)

    // knights: the King rig, a templar kit and a sword; the guardian in black
    g.hero = knight_load(false)
    g.foe = knight_load(true)
    ve.r3d_bodies_init(&g.bodies)
    knight_rag_init(g.hero, &g.bodies, 1)
    knight_rag_init(g.foe, &g.bodies, 2)
    g.relic = relic_mesh()

    // sound: all generated (the engine's audio_synth / audio_sfx_gen)
    a := &e.audio
    g.mixer = ve.audio_mixer_make()
    g.mixer.bus[.Music] = 0.55
    n := ve.audio_synth_register(a, "step", .Footstep, 4)
    n += ve.audio_sfx_register(a, "swing", .Swing, 3)
    n += ve.audio_sfx_register(a, "hit", .Hit, 3)
    n += ve.audio_sfx_register(a, "hurt", .Hurt, 2)
    n += ve.audio_sfx_register(a, "death", .Death, 1)
    n += ve.audio_sfx_register(a, "pickup", .Pickup, 1)
    n += ve.audio_sfx_register(a, "click", .Click, 1)
    g.sound = n == 15 && ve.audio_music_register(a, "theme", seed = 3)
    if g.sound && len(g.shot) == 0 { ve.audio_mixer_music(a, &g.mixer, "theme", 1, fade_ms = 3000) }

    g.orbit = ve.r3d_orbit_camera_default()
    g.orbit.want_dist = 5.5
    g.orbit.want_pitch = math.to_radians(f32(16))
    g.orbit.yaw = s.yaw
    g.orbit.pitch, g.orbit.distance = g.orbit.want_pitch, g.orbit.want_dist
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(55)), near_z = 0.1, far_z = 600}
    g.hp_ghost = ve.ui_bar_ghost_make(1)
    g.foe_ghost = ve.ui_bar_ghost_make(1)
    ve.ui_init(&g.ui)
    if len(g.shot) == 0 { ve.ui_notice_push(&g.notices, "The chapel's guardian bars the way", 4) }
}

// Splat weights (forest floor, rock, grass, dirt): meadow grass, forest floor
// in patches and under the firs, a dirt path from the spawn to the door and a
// trodden yard around the chapel. Also places the grass tufts.
splat_weights :: proc(s: ^Sim, x, z: f32) -> [4]f32 {
    path_a, path_b := [2]f32{s.start.x, s.start.z}, [2]f32{0, 1.5}
    ab := path_b - path_a
    t := clamp(linalg.dot([2]f32{x, z} - path_a, ab) / linalg.dot(ab, ab), 0, 1)
    wob := 0.5 * math.sin(z * 0.35) + 0.25 * math.sin(z * 0.9 + 1)
    dpath := linalg.length([2]f32{x - wob, z} - (path_a + ab * t))
    path := 1 - math.smoothstep(f32(0.9), f32(1.8), dpath)
    yard := 1 - math.smoothstep(f32(0.5), f32(3.5), plot_distance(x, z))
    noise := 0.5 + 0.25 * math.sin(x * 0.31 + z * 0.17) + 0.25 * math.sin(x * 0.07 - z * 0.23 + 2)
    forest := math.smoothstep(f32(0.72), f32(0.95), noise) * 0.7
    for p in sim_props(s) {
        if p.model != "fir" { continue }
        d := linalg.length([2]f32{x - p.world[3].x, z - p.world[3].z})
        forest = max(forest, 1 - math.smoothstep(f32(2), f32(5), d))
    }
    dirt := max(path, yard * 0.55)
    forest *= 1 - dirt
    grass := max(1 - forest - dirt, 0)
    w := [4]f32{forest, 0, grass, dirt}
    return w / max(w.x + w.y + w.z + w.w, 1e-3)
}

paint_splat :: proc(s: ^Sim) -> []u8 {
    px := make([]u8, SPLAT_RES * SPLAT_RES * 4)
    ext := f32(HF_SIZE - 1) * HF_SPACING
    for j in 0 ..< SPLAT_RES {
        for i in 0 ..< SPLAT_RES {
            x := HF_ORIGIN.x + (f32(i) + 0.5) / SPLAT_RES * ext
            z := HF_ORIGIN.y + (f32(j) + 0.5) / SPLAT_RES * ext
            w := splat_weights(s, x, z)
            k := (j * SPLAT_RES + i) * 4
            for c in 0 ..< 4 { px[k + c] = u8(clamp(w[c] * 255 + 0.5, 0, 255)) }
        }
    }
    return px
}

// Generated grass: one tuft of tapered, bent blades (vertex colours from a
// dark base to a sunlit tip, swaying in the wind), instanced over the meadow
// where the splat is grass. Deterministic placement (hash of the cell).
GRASS_RANGE :: f32(42)  // metres from the chapel's door
GRASS_CELL :: f32(0.42) // one candidate tuft per cell

grass_mesh :: proc() -> (m: ^Mesh) {
    m = new(Mesh)
    mt := ve.r3d_default_material()
    mt.base_color = {0.62, 0.70, 0.34, 1}
    mt.roughness = 0.85
    mt.double_sided = true
    mt.vertex_color = true
    mt.wind, mt.wind_height = 0.07, 0.5
    mt.wrap = 0.4
    append(&m.model.materials, mt)
    p: ve.R3D_Model_Prim
    p.node, p.skin, p.material = -1, -1, 0
    p.bounds_min, p.bounds_max = {-0.3, 0, -0.3}, {0.3, 0.7, 0.3}
    seed := u32(7)
    rnd :: proc(s: ^u32) -> f32 { s^ = s^ * 1664525 + 1013904223; return f32(s^ >> 8) / f32(1 << 24) }
    BLADES :: 15
    SEG :: 3
    for b in 0 ..< BLADES {
        a := rnd(&seed) * 2 * math.PI
        r0 := rnd(&seed) * 0.16
        base := [3]f32{math.cos(a) * r0, 0, math.sin(a) * r0}
        face := rnd(&seed) * 2 * math.PI
        side := [3]f32{math.cos(face), 0, math.sin(face)}
        lean := [3]f32{-side.z, 0, side.x} * (0.08 + rnd(&seed) * 0.18)
        h := 0.16 + rnd(&seed) * 0.26
        w := 0.010 + rnd(&seed) * 0.008
        first := u32(len(p.vertices))
        for k in 0 ..= SEG {
            t := f32(k) / SEG
            c := base + lean * t * t + {0, h * t, 0}
            hw := w * (1 - t * 0.92)
            col := [4]f32{0.35 + 0.65 * t, 0.42 + 0.58 * t, 0.30 + 0.45 * t, 1}
            for sgn in ([2]f32{-1, 1}) {
                append(&p.vertices, ve.R3D_Skin_Vertex{pos = c + side * hw * sgn, normal = linalg.normalize([3]f32{0, 1, 0} + lean * 0.5), uv = {sgn * 0.5 + 0.5, t}, tangent = {1, 0, 0, 1}, weights = {1, 0, 0, 0}})
                append(&p.colors, col)
            }
        }
        for k in 0 ..< u32(SEG) {
            v := first + k * 2
            append(&p.indices, v, v + 1, v + 3, v, v + 3, v + 2)
        }
    }
    append(&m.model.prims, p)
    m.gl = ve.gl3d_model_upload(&m.model)
    ve.r3d_model_pose_init(&m.pose, &m.model)
    return
}

grass_place :: proc(s: ^Sim, out: ^[dynamic]linalg.Matrix4f32) {
    hash :: proc(i, j: i32) -> u32 {
        h := u32(i) * 73856093 ~ u32(j) * 19349663
        h ~= h >> 13; h *= 0x5bd1e995; h ~= h >> 15
        return h
    }
    n := i32(math.floor(GRASS_RANGE / GRASS_CELL))
    for j in -n ..= n {
        for i in -n ..= n {
            h := hash(i, j)
            x := (f32(i) + f32(h & 0xff) / 255) * GRASS_CELL
            z := (f32(j) + f32((h >> 8) & 0xff) / 255) * GRASS_CELL + 4
            if x * x + (z - 4) * (z - 4) > GRASS_RANGE * GRASS_RANGE { continue }
            w := splat_weights(s, x, z)
            keep := w[2] * 0.9 + w[0] * 0.25
            if f32((h >> 16) & 0xff) / 255 > keep || plot_distance(x, z) < 0.3 { continue }
            sc := 0.7 + f32((h >> 24) & 0x7f) / 127 * 0.7
            y := ground_height(x, z) - 0.02
            m := linalg.matrix4_translate_f32({x, y, z}) * linalg.matrix4_rotate_f32(f32(h % 628) * 0.01, {0, 1, 0}) * linalg.matrix4_scale_f32({sc, sc * (0.8 + w[2] * 0.4), sc})
            append(out, m)
        }
    }
}

load_candles :: proc(g: ^Game) {
    bytes, ok := ve.asset_read(GENERATED + "/church_lights.txt", context.temp_allocator) // packs or disk
    if !ok { return }
    text := string(bytes)
    centre: [3]f32
    n := 0
    for line in strings.split_lines_iterator(&text) {
        if len(line) == 0 || line[0] == '#' { continue }
        f := strings.fields(line, context.temp_allocator)
        if len(f) < 4 { continue }
        x, _ := strconv.parse_f32(f[0]); y, _ := strconv.parse_f32(f[1]); z, _ := strconv.parse_f32(f[2])
        st := f[3] == "sconce" ? SCONCE : CANDLE
        p := g.sim.chapel * [4]f32{x, y, z, 1}
        append(&g.lights, ve.R3D_Point_Light{position = p.xyz, radius = st.radius, color = st.color})
        // the flame itself: the engine's fire preset at candle scale
        k: f32 = f[3] == "sconce" ? 2.2 : 1
        fl := ve.r3d_particles_fire()
        fl.rate, fl.max = 45, 30
        fl.life, fl.speed = {0.18, 0.32}, {0.04, 0.12}
        fl.box, fl.gravity, fl.spread = {0.004 * k, 0, 0.004 * k}, {0, 0.7 * k, 0}, 0.2
        fl.size_start, fl.size_end = {0.022 * k, 0.03 * k}, {0.004 * k, 0.008 * k}
        fl.color_start = {7, 3, 0.9, 0.9}
        append(&g.flames, ve.r3d_emitter_make(fl, p.xyz - {0, 0.02, 0}, u64(len(g.flames) + 1)))
        centre += p.xyz
        n += 1
    }
    if n > 0 { // slow dust in the candle light
        dust := ve.r3d_particles_dust()
        dust.color_start, dust.color_end = {1.4, 1.0, 0.6, 0.45}, {1.4, 1.0, 0.6, 0}
        append(&g.flames, ve.r3d_emitter_make(dust, centre / f32(n) + {0, 0.6, 0}, 99))
    }
    for &f in g.flames { ve.r3d_emitter_prewarm(&f, 4) }
}

// A box into a mesh, from lo to hi (model space).
@(private="file")
mesh_box :: proc(m: ^ve.R3D_Mesh_Data, lo, hi: [3]f32) {
    c := ve.r3d_mesh_cube()
    defer ve.r3d_mesh_data_destroy(&c)
    base := u32(len(m.vertices))
    for v in c.vertices { append(&m.vertices, ve.R3D_Vertex{pos = (lo + hi) * 0.5 + v.pos * (hi - lo), normal = v.normal, uv = v.uv}) }
    for i in c.indices { append(&m.indices, base + i) }
}

knight_load :: proc(dark: bool) -> (k: ^Knight) {
    k = new(Knight)
    m := &k.mesh.model
    ok: bool
    real := os.exists(FETCHED + "/" + REAL_KNIGHT)
    if real {
        // plate armour, its own longsword (joint Blade) and scabbard
        m^, ok = ve.r3d_model_load(FETCHED + "/" + REAL_KNIGHT)
        if !ok { fail("cannot load %s/%s", FETCHED, REAL_KNIGHT) }
        k.lods = ve.r3d_model_tag_authored_lods(m)
        k.radius = ve.r3d_model_lod_radius(m)
    } else {
        m^, ok = ve.r3d_model_load(FETCHED + "/king.glb")
        if !ok { fail("cannot load %s/king.glb (run tools/fetch_assets.py)", FETCHED) }
        knight_gear_apply(m)
    }
    // a sword in the right fist: grip along +Z (forward in the bind pose), blade beyond
    if wrist := ve.r3d_skeleton_find(&m.skeleton, "Wrist.R"); wrist >= 0 && !real {
        wp, _ := ve.r3d_model_joint_bind_pos(m, wrist)
        steel := ve.r3d_default_material()
        steel.name = strings.clone("Sword_Steel")
        steel.base_color = {0.56, 0.56, 0.57, 1}; steel.metallic = 1; steel.roughness = 0.5
        leather := ve.r3d_default_material()
        leather.name = strings.clone("Sword_Grip")
        leather.base_color = {0.09, 0.05, 0.03, 1}; leather.roughness = 0.8
        append(&m.materials, steel, leather)
        ms, ml := len(m.materials) - 2, len(m.materials) - 1
        g := [3]f32{-0.67, 1.425, 0.10} - wp // fist centre relative to the wrist
        blade, grip: ve.R3D_Mesh_Data
        mesh_box(&grip, g + {-0.016, -0.016, -0.11}, g + {0.016, 0.016, 0.08})              // grip
        mesh_box(&blade, g + {-0.025, -0.025, -0.15}, g + {0.025, 0.025, -0.11})            // pommel
        mesh_box(&blade, g + {-0.02, -0.12, 0.08}, g + {0.02, 0.12, 0.11})                  // crossguard
        mesh_box(&blade, g + {-0.005, -0.028, 0.11}, g + {0.005, 0.028, 0.92})              // blade
        mesh_box(&blade, g + {-0.003, -0.014, 0.92}, g + {0.003, 0.014, 0.98})              // tip
        ve.r3d_model_attach_rigid(m, "sword_blade", &blade, ms, wrist)
        ve.r3d_model_attach_rigid(m, "sword_grip", &grip, ml, wrist)
        ve.r3d_mesh_data_destroy(&blade)
        ve.r3d_mesh_data_destroy(&grip)
    }
    if dark && real {
        // the guardian: blackened, oiled plate; the plume in dried blood
        for &mt in m.materials {
            if mt.name == "FeatherRed" { mt.base_color = {0.3, 0.03, 0.03, 1}; continue }
            mt.base_color = {mt.base_color.x * 0.22, mt.base_color.y * 0.22, mt.base_color.z * 0.24, mt.base_color.w}
            mt.roughness = min(mt.roughness * 1.15, 1)
        }
    } else if dark {
        // the guardian: blackened steel, a dark surcoat, the cross in dried blood
        for &mt in m.materials {
            switch mt.name {
            case "Templar_Surcoat": mt.base_color = {0.035, 0.033, 0.035, 1}
            case "Templar_Cross": mt.base_color = {0.16, 0.01, 0.01, 1}
            case "Templar_Helm", "Sword_Steel": mt.base_color = {0.12, 0.12, 0.13, 1}; mt.roughness = 0.5
            case "Templar_Mail": mt.base_color = {0.08, 0.08, 0.085, 1}
            case "Skin": mt.base_color = {0.25, 0.2, 0.17, 1}
            }
        }
    }
    k.mesh.gl = ve.gl3d_model_upload(m)
    knight_gear_hide(m, &k.mesh.gl)
    ve.r3d_model_pose_init(&k.mesh.pose, m)
    names := [Knight_Clip]string{.Idle = "Idle_Sword", .Walk = "Walk", .Run = "Run", .Slash = "Sword_Slash", .Hurt = "HitRecieve", .Death = "Death", .Block = "Block"}
    for name, c in names {
        k.clips[c] = ve.r3d_anim_find_clip(m.clips[:], name)
        if k.clips[c] < 0 { k.clips[c] = ve.r3d_anim_find_clip(m.clips[:], "Idle") }
    }
    ve.r3d_anim_player_init(&k.anim, k.clips[.Idle])
    k.clip = k.clips[.Idle]
    top: f32 = 0
    for &p in m.prims { if p.skin >= 0 && !p.gear && p.lod == 0 { top = max(top, p.bounds_max.y) } }
    k.scale = top > 0 ? KNIGHT_HEIGHT / top : 1
    if real { k.scale = 1 } // authored in metres (1.72 m to the top of the great helm)
    return
}

// The relic: a small gilded reliquary box with a cross on the lid.
relic_mesh :: proc() -> (m: ^Mesh) {
    m = new(Mesh)
    gold := ve.r3d_default_material()
    gold.base_color = {1.0, 0.72, 0.30, 1}; gold.metallic = 1; gold.roughness = 0.25
    gold.emissive = {0.25, 0.16, 0.05}
    append(&m.model.materials, gold)
    d: ve.R3D_Mesh_Data
    mesh_box(&d, {-0.16, 0, -0.1}, {0.16, 0.16, 0.1})
    mesh_box(&d, {-0.18, 0.16, -0.12}, {0.18, 0.2, 0.12})
    mesh_box(&d, {-0.015, 0.2, -0.015}, {0.015, 0.36, 0.015})
    mesh_box(&d, {-0.06, 0.29, -0.015}, {0.06, 0.32, 0.015})
    ve.r3d_model_add_mesh(&m.model, "relic", &d, 0)
    ve.r3d_mesh_data_destroy(&d)
    m.gl = ve.gl3d_model_upload(&m.model)
    ve.r3d_model_pose_init(&m.pose, &m.model)
    return
}

// Pick and advance the clip for a fighter, then pose the rig.
knight_animate :: proc(k: ^Knight, f: ^Fighter, dt: f32) {
    want, loop, speed := k.clips[.Idle], true, f32(1)
    fade := f32(0.2)
    hs := linalg.length(f.body.vel.xz)
    switch {
    case f.hp.dead:
        want, loop, fade = k.clips[.Death], false, 0.15
    case ve.duel_busy(&f.duel) || f.duel.state == .Guard:
        // standing to fence: the arms are posed per blow and guard in duel_pose.odin
        want, loop, fade = k.clips[.Idle], true, 0.12
    case (f.duel.state == .Stagger || f.duel.state == .Broken) && !k.rag.on:
        // the realistic knights react with the struck limb, the spine recoil and the
        // fencing layer's off-balance arms instead (ragdoll.odin, fight_fx.odin, duel_pose.odin)
        want, loop, fade = k.clips[.Hurt], false, 0.06
    case f.hurt_s < 0.35 && !k.rag.on: // the realistic knights react with the struck limb instead (ragdoll.odin)
        want, loop, fade = k.clips[.Hurt], false, 0.06
    case hs > 2.6: want = k.clips[.Run]
    case hs > 0.25: want = k.clips[.Walk]
    }
    m := &k.mesh.model
    if want != k.clip {
        ve.r3d_anim_play(&k.anim, m.clips[:], want, fade, loop, speed)
        k.clip = want
    }
    ve.r3d_anim_update(&k.anim, dt)
    ve.r3d_anim_evaluate(&k.anim, &m.skeleton, m.clips[:], k.mesh.pose.local[:])
    ve.r3d_model_pose_finish(&k.mesh.pose, m)
}

knight_matrix :: proc(k: ^Knight, f: ^Fighter) -> linalg.Matrix4f32 {
    return ve.r3d_trs_matrix(ve.R3D_Trs{t = f.body.pos, r = ve.r3d_quat_axis_angle({0, 1, 0}, f.facing), s = {k.scale, k.scale, k.scale}})
}

@(export)
game_update :: proc(e: ^ve.Engine, dt: f64) {}

read_input :: proc(g: ^Game) -> (in_: Sim_Input) {
    held :: proc(g: ^Game, a: string) -> bool { return ve.input_action_held(&g.controls, &g.e.input, a) }
    if held(g, "move_up") { in_.move.y += 1 }
    if held(g, "move_down") { in_.move.y -= 1 }
    if held(g, "move_right") { in_.move.x += 1 }
    if held(g, "move_left") { in_.move.x -= 1 }
    sx, sy := ve.input_pad_move(&g.e.input)
    if abs(sx) + abs(sy) > 0.2 { in_.move = {sx, -sy} }
    if linalg.length(in_.move) > 1 { in_.move = linalg.normalize(in_.move) }
    in_.run = held(g, "run")
    in_.jump = ve.input_action_pressed(&g.controls, &g.e.input, "jump")
    // blows: F forehand, G backhand, T overhead, V thrust
    pressed :: proc(g: ^Game, a: string) -> bool { return ve.input_action_pressed(&g.controls, &g.e.input, a) }
    switch {
    case pressed(g, "attack"): in_.attack, in_.attack_dir = true, .Right
    case pressed(g, "attack_back"): in_.attack, in_.attack_dir = true, .Left
    case pressed(g, "attack_over"): in_.attack, in_.attack_dir = true, .Over
    case pressed(g, "attack_thrust"): in_.attack, in_.attack_dir = true, .Thrust
    }
    // guard: R held; the move keys pick the side (A shield side, D sword side,
    // W high, none or S the shield square in front) and the knight holds his ground
    in_.guard = held(g, "guard")
    if in_.guard {
        mv := in_.move
        in_.guard_side = .Centre
        switch {
        case mv.y > 0.5: in_.guard_side = .High
        case mv.x < -0.5: in_.guard_side = .Left
        case mv.x > 0.5: in_.guard_side = .Right
        }
        in_.move = {}
    }
    if held(g, "turn_left") { in_.cam_turn -= 2 * STEP }
    if held(g, "turn_right") { in_.cam_turn += 2 * STEP }
    return
}

// Sounds and notices for what happened in the last steps.
react :: proc(g: ^Game, ev: bit_set[Sim_Event]) {
    s := &g.sim
    a := &g.e.audio
    if ev == {} { return }
    if .Pickup in ev { ve.ui_notice_push(&g.notices, "The relic is yours", 4) }
    if .Foe_Died in ev { ve.ui_notice_push(&g.notices, "The guardian falls", 3) }
    if .Player_Died in ev { ve.ui_notice_push(&g.notices, "You fall...", 2.5) }
    if .Respawn in ev { ve.ui_notice_push(&g.notices, "You rise again on the path", 3) }
    if !g.sound { return }
    l := ve.audio_listener_from_camera(&g.cam)
    near := ve.Audio_Falloff{min_distance = 8, max_distance = 45, rolloff = 1, pan_width = 0.5}
    pick :: proc(base: string, n: int, t: f32) -> string { return fmt.tprintf("%s_%d", base, int(t * 977) % n) }
    pp, fp := s.player.body.pos + {0, 1, 0}, s.foe.body.pos + {0, 1, 0}
    if .Footstep in ev { ve.audio_mixer_play_at(a, &g.mixer, pick("step", 4, g.time), .Sfx, l, pp, near, 0.5) }
    if .Swing in ev { ve.audio_mixer_play_at(a, &g.mixer, pick("swing", 3, g.time), .Sfx, l, pp, near, 0.8) }
    if .Foe_Swing in ev { ve.audio_mixer_play_at(a, &g.mixer, pick("swing", 3, g.time + 0.5), .Sfx, l, fp, near, 0.7) }
    if .Hit_Foe in ev { ve.audio_mixer_play_at(a, &g.mixer, pick("hit", 3, g.time), .Sfx, l, fp, near) }
    if .Hit_Player in ev {
        ve.audio_mixer_play_at(a, &g.mixer, pick("hit", 3, g.time + 0.3), .Sfx, l, pp, near)
        ve.audio_mixer_play(a, &g.mixer, pick("hurt", 2, g.time), .Sfx, 0.8)
    }
    if .Foe_Died in ev || .Player_Died in ev {
        ve.audio_mixer_play_at(a, &g.mixer, "death_0", .Sfx, l, .Foe_Died in ev ? fp : pp, near)
        ve.audio_mixer_duck(&g.mixer, .Music, 0.5, 1.2)
    }
    if .Pickup in ev {
        ve.audio_mixer_play(a, &g.mixer, "pickup_0", .Ui)
        ve.audio_mixer_duck(&g.mixer, .Music, 0.6, 1.0)
    }
}

@(export)
game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    s := &g.sim
    if ve.input_action_pressed(&g.controls, &e.input, "quit") { e.running = false }
    dt := len(g.shot) > 0 || len(g.showcase) > 0 ? STEP : f32(e.delta_time)
    g.time += dt

    quick_save_load(g)
    ve.ui_notices_tick(&g.notices, dt)
    // fixed-step simulation, one step per 1/60 s of real time (frozen for shots)
    ev: bit_set[Sim_Event]
    if len(g.showcase) > 0 { // --showcase: the scripted fight, one step per frame
        sim_step(s, showcase_input(s, &g.sc))
        ev += s.events
    } else if g.scripted { // --hot-check: the smoke autopilot, one step per frame
        sim_step(s, autopilot_input(s, &g.ap))
        ev += s.events
    } else if len(g.shot) == 0 {
        in_ := read_input(g)
        g.acc += e.delta_time
        for g.acc >= f64(STEP) {
            sim_step(s, in_)
            ev += s.events
            in_.jump, in_.attack, in_.cam_turn = false, false, 0
            g.acc -= f64(STEP)
        }
    }
    react(g, ev)
    knights_react(g, ev)
    ve.audio_mixer_step(&g.mixer, dt)
    ve.audio_mixer_apply(&e.audio, &g.mixer)

    knight_animate(g.hero, &s.player, dt)
    knight_animate(g.foe, &s.foe, dt)
    duel_show_update(g, dt) // telegraphs: parry timing, parry, riposte
    pt, ft := g.tells[0], g.tells[1]
    if !s.foe.hp.dead && !s.player.hp.dead {
        squared := linalg.length((s.player.body.pos - s.foe.body.pos).xz) < DUEL_LOCK
        knight_duel_pose(g.hero, &s.player, squared, pt.tell, pt.side, dt) // the fencing on the arms (duel_pose.odin)
        knight_duel_pose(g.foe, &s.foe, squared, ft.tell, ft.side, dt)
    } else {
        knight_duel_pose(g.hero, &s.player, false, .None, .Left, dt)
        knight_duel_pose(g.foe, &s.foe, false, .None, .Left, dt)
    }
    knights_physics(g, dt)
    knights_contacts(g) // swords stop on the other knight (fight_fx.odin)
    hm := knight_matrix(g.hero, &s.player)
    fm := knight_matrix(g.foe, &s.foe)
    for kn in ([2]struct{ k: ^Knight, m: linalg.Matrix4f32 }{{g.hero, hm}, {g.foe, fm}}) {
        if kn.k.lods == 0 { continue }
        d := max(linalg.length(g.cam.position - [3]f32{kn.m[3].x, kn.m[3].y, kn.m[3].z}), 0.1)
        kn.k.mesh.gl.lod = ve.r3d_lod_select(kn.k.mesh.gl.lod, kn.k.radius * kn.k.scale / d, KNIGHT_LOD_SIZES[:], kn.k.lods)
    }

    p := s.player.body.pos
    g.orbit.target = p + {0, 1.5, 0}
    g.orbit.want_yaw = s.yaw
    ve.r3d_orbit_camera_update(&g.orbit, dt)
    ve.r3d_orbit_camera_apply(&g.orbit, &g.cam)
    if len(g.shot) > 0 { shot_camera(g) }
    if len(g.showcase) > 0 { showcase_camera(g, dt) } // closer, front-lit fight framing (showcase.odin)

    r := g.r
    eye := g.cam.position
    ve.gl3d_env_lights_clear(&g.env)
    for l, i in g.lights {
        fi := f32(i)
        flick := 0.9 + 0.06 * math.sin(g.time * 11.3 + fi * 2.3) + 0.04 * math.sin(g.time * 27.1 + fi * 5.7)
        ll := l
        ll.color *= flick
        ve.gl3d_env_light_add(&g.env, ll)
    }
    // the relic entity's pose (its "spin" and "bob" behaviours)
    relic_m := linalg.matrix4_translate_f32({0, -0.05, 0}) * ve.ent_world(&s.ents, s.relic_ent)
    show_relic := !relic_taken(s)

    ve.gl3d_env_update(r, &g.env, &g.cam)
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        lvp := g.env.csm.light_vp[c]
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_terrain_draw_shadow(&g.gter, &g.ter, lvp, eye)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, lvp)
        ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.chapel.gl, &g.chapel.pose, s.chapel)
        draw_props(g, true)
        ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.hero.mesh.gl, &g.hero.mesh.pose, hm)
        ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.foe.mesh.gl, &g.foe.mesh.pose, fm)
    }
    ve.gl3d_env_shadow_end(r)

    aspect := f32(r.width) / f32(max(r.height, 1))
    fr := ve.r3d_frustum_from_matrix(ve.r3d_camera_view_proj(&g.cam, aspect, false), true)
    ve.r3d_terrain_update(&g.ter, eye, &fr)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.gl3d_terrain_draw(r, &g.gter, &g.ter, &g.env)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.chapel.gl, &g.chapel.pose, s.chapel)
    draw_props(g, false)
    g.pbr.wind_time = g.time
    ve.gl3d_pbr_draw_model_instanced(r, &g.pbr, &g.grass.gl, &g.grass.pose, g.grass_at[:])
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.hero.mesh.gl, &g.hero.mesh.pose, hm)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.foe.mesh.gl, &g.foe.mesh.pose, fm)
    if show_relic { ve.gl3d_pbr_draw_model(r, &g.pbr, &g.relic.gl, &g.relic.pose, relic_m) }
    for &f in g.flames {
        ve.r3d_emitter_step(&f, 1.0 / 60) // cosmetic: one fixed step per frame
        ve.gl3d_particles_submit(r, &f)
    }

    if g.nav_debug && s.nav_ok { ve.gl3d_nav_mesh_debug(r, &s.nav, s.foe_path[:]) }
    hud(g, dt)
    ve.gl3d_end_frame(r)

    g.frames += 1
    if len(g.hot_next) > 0 && g.frames == HOT_CHECK_SWITCH { // --hot-check: new code from the next frame on
        e.hot_reload_request = g.hot_next
        g.hot_next = ""
    }
    if len(g.showcase) > 0 && !showcase_frame(g) { e.running = false }
    if len(g.shot) > 0 && g.frames >= (g.scripted ? HOT_CHECK_FRAMES : 90) { // let auto exposure settle
        save_ppm(r, g.shot)
        e.running = false
        if g.scripted { hot_check_report(g) }
    }
}

draw_props :: proc(g: ^Game, shadow: bool) {
    for &p in sim_props(&g.sim) {
        m := g.props[p.model] or_continue
        if shadow {
            if p.model == "fern" { continue } // too small to matter
            ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &m.gl, &m.pose, p.world)
        } else {
            ve.gl3d_pbr_draw_model(g.r, &g.pbr, &m.gl, &m.pose, p.world)
        }
    }
}

// Shots: a fixed framing per moment (--at), looking at what matters.
shot_camera :: proc(g: ^Game) {
    s := &g.sim
    eye, look: [3]f32
    switch g.at {
    case "fight":
        mid := (s.player.body.pos + s.foe.body.pos) * 0.5
        side := linalg.normalize(linalg.cross(s.foe.body.pos - s.player.body.pos, [3]f32{0, 1, 0}))
        eye = mid + side * 4.2 + {0, 1.6, 0} + linalg.normalize(s.player.body.pos - s.foe.body.pos) * 1.5
        look = mid + {0, 1.1, 0}
    case "nav": // above and behind the guardian, looking down over the boulder at the player
        eye = s.foe.body.pos + {3.5, 7.5, -4.0}
        look = (s.foe.body.pos + s.player.body.pos) * 0.5
    case "overview": // the plot from high above the meadow
        eye = {14, 34, 34}
        look = {0, 0, 2}
    case "chapel", "relic", "altar":
        eye = s.player.body.pos + {1.4, 2.0, 3.2}
        look = s.relic_pos + {0, 0.3, 0}
    case:
        eye = s.player.body.pos + {2.5, 2.4, 6.5}
        look = {0, 4, -6}
    }
    d := look - eye
    g.cam.position = eye
    g.cam.yaw = math.atan2(d.x, -d.z)
    g.cam.pitch = math.atan2(d.y, linalg.length(d.xz))
}

// Debug: the level's entities (Ent_World) labelled where they stand.
entity_labels :: proc(g: ^Game, screen: [2]f32, sc: f32) {
    s := &g.sim
    vp := ve.r3d_camera_view_proj(&g.cam, screen.x / max(screen.y, 1), false)
    for e in ve.ent_all(&s.ents, context.temp_allocator) {
        p := ve.ent_pos(&s.ents, e)
        if ve.ecs_has(&s.ents.ecs, e, Prop) { p.y = ground_height(p.x, p.z) }
        c := vp * [4]f32{p.x, p.y + 1.2, p.z, 1}
        if c.w < 0.5 { continue }
        x, y := (c.x / c.w * 0.5 + 0.5) * screen.x, (0.5 - c.y / c.w * 0.5) * screen.y
        if x < 0 || y < 0 || x > screen.x || y > screen.y { continue }
        info := ve.ent_info(&s.ents, e)
        text := fmt.tprintf("%s [%s]%s", info.name, ve.ent_prop_string(&s.ents, e, "kind"), info.instance != 0 ? " (prefab)" : "")
        if b := ve.ecs_get(&s.ents.ecs, e, ve.Ent_Behaviours); b != nil {
            for i in 0 ..< b.count { text = fmt.tprintf("%s +%s", text, b.slots[i].name) }
        }
        tw := ve.ui_text_size(&g.ui, text, 1.1 * sc)
        ve.ui_text_scaled(&g.ui, x - tw.x / 2, y, text, {150, 220, 255, 255}, 1.1 * sc, UI_SHADOW)
    }
}

UI_INK :: ve.Ui_Color{240, 232, 210, 255}
UI_SHADOW :: ve.Ui_Color{0, 0, 0, 170}

hud :: proc(g: ^Game, dt: f32) {
    s := &g.sim
    r := g.r
    ui := &g.ui
    screen := [2]f32{f32(r.width), f32(r.height)}
    sc := max(f32(r.height) / 720, 1)
    ve.ui_hud_begin(ui)
    // objective
    obj := !s.foe.hp.dead ? "Defeat the chapel's guardian" : (!relic_taken(s) ? "Take the relic from the altar" : "The relic is safe. Well fought.")
    ve.ui_text_scaled(ui, 24 * sc, 22 * sc, obj, UI_INK, 2 * sc, UI_SHADOW)
    ve.ui_icon_label(ui, 24 * sc, 48 * sc, ve.ui_icon(.Gem), fmt.tprintf("Relics: %d", ve.inventory_count(&s.inv, s.relic_item)), 1.5 * sc, UI_INK, UI_SHADOW)
    // player health, bottom left
    frac := ve.health_fraction(s.player.hp)
    ve.ui_bar_ghost_update(&g.hp_ghost, frac, dt)
    br := ve.ui_anchor_rect(.Bottom_Left, 300 * sc, 18 * sc, screen, 24 * sc)
    br.y -= 14 * sc // room for the stamina bar under it
    ve.ui_icon_label(ui, br.x, br.y - 22 * sc, ve.ui_icon(.Heart), "Templar", 1.5 * sc, {222, 64, 60, 255}, UI_SHADOW)
    ve.ui_bar(ui, br, frac, g.hp_ghost.value)
    // stamina under it: blows, blocks and parries spend it; dim while exhausted
    pd := &s.player.duel
    st := ve.UI_BAR_STAMINA
    if ve.duel_exhausted(pd) { st.fill = {120, 120, 96, 255} }
    ve.ui_bar(ui, {br.x, br.y + br.h + 4 * sc, br.w * 0.8, 10 * sc}, pd.stamina / max(pd.def.stamina, 1), 0, st)
    // guardian health, top centre, while it is near
    if !s.foe.hp.dead && linalg.length((s.foe.body.pos - s.player.body.pos).xz) < 14 {
        ff := ve.health_fraction(s.foe.hp)
        ve.ui_bar_ghost_update(&g.foe_ghost, ff, dt)
        fr := ve.ui_anchor_rect(.Top, 420 * sc, 14 * sc, screen, 64 * sc)
        name := "The Chapel Guardian"
        tw := ve.ui_text_size(ui, name, 1.5 * sc)
        ve.ui_text_scaled(ui, fr.x + (fr.w - tw.x) / 2, fr.y - 20 * sc, name, UI_INK, 1.5 * sc, UI_SHADOW)
        ve.ui_bar(ui, fr, ff, g.foe_ghost.value)
    }
    if g.ent_labels { entity_labels(g, screen, sc) }
    duel_captions(g, screen, sc)
    ve.ui_notices_draw(ui, &g.notices, .Center, screen, 24 * sc, 2.5 * sc, UI_INK)
    hint := "WASD move  Shift run  F/G/T/V cut, backhand, overhead, thrust  R guard (+W/A/D)  Space jump  Q/E camera  F5 save  F9 load  F3 navmesh  F4 entities"
    hw := ve.ui_text_size(ui, hint, 1.25 * sc)
    ve.ui_text_scaled(ui, screen.x - hw.x - 24 * sc, screen.y - 30 * sc, hint, {220, 214, 196, 200}, 1.25 * sc, UI_SHADOW)
    r.ui_cmds = ve.ui_end(ui)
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("dusk_chapel: cannot write", path) }
}

@(export)
game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.ui_destroy(&g.ui)
    ve.input_action_map_destroy(&g.controls)
    sim_destroy(&g.sim)
    for &f in g.flames { ve.r3d_emitter_destroy(&f) }
    delete(g.flames)
    for _, m in g.props { mesh_destroy(m); free(m) }
    delete(g.props)
    mesh_destroy(g.chapel); free(g.chapel)
    mesh_destroy(g.relic); free(g.relic)
    mesh_destroy(g.grass); free(g.grass)
    delete(g.grass_at)
    for k in ([]^Knight{g.hero, g.foe}) {
        knight_rag_destroy(k)
        mesh_destroy(&k.mesh)
        ve.r3d_anim_player_destroy(&k.anim)
        free(k)
    }
    delete(g.lights)
    ve.r3d_bodies_destroy(&g.bodies)
    ve.r3d_terrain_destroy(&g.ter)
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
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "dusk_chapel") }
    click := false
    if ve.input_action_pressed(&g.controls, &g.e.input, "nav_debug") { g.nav_debug = !g.nav_debug }
    if ve.input_action_pressed(&g.controls, &g.e.input, "entity_labels") { g.ent_labels = !g.ent_labels }
    if ve.input_action_pressed(&g.controls, &g.e.input, "save") {
        w: ve.Ser_Writer
        defer ve.ser_writer_destroy(&w)
        sim_save(&g.sim, &w)
        summary := fmt.tprintf("%.0f s, guardian %s, relic %s", g.sim.time, g.sim.foe.hp.dead ? "down" : "standing", relic_taken(&g.sim) ? "taken" : "on the altar")
        err := ve.save_write(g.data_dir, "quick", SAVE_MAGIC, SAVE_VERSION, summary, w.buf[:])
        ve.ui_notice_push(&g.notices, err == .None ? "Saved" : "Save failed")
        click = true
    }
    if ve.input_action_pressed(&g.controls, &g.e.input, "load") {
        slot, err := ve.save_read(g.data_dir, "quick", SAVE_MAGIC)
        if err == .None {
            loaded := slot.version == SAVE_VERSION && sim_load(&g.sim, slot.payload)
            ve.ui_notice_push(&g.notices, loaded ? (slot.recovered ? "Loaded (from backup)" : "Loaded") : "That save is from another version")
            ve.save_slot_destroy(&slot)
        } else {
            ve.ui_notice_push(&g.notices, err == .Not_Found ? "No save yet (F5)" : "Save damaged")
        }
        click = true
    }
    if click && g.sound { ve.audio_mixer_play(&g.e.audio, &g.mixer, "click_0", .Ui) }
}

// Baked lighting the level places (bake_volume, reflection_probe and
// bake_lighting nodes in scenes/level.vscene.json), baked offline by
// `make bake`: sky visibility and bounce light in and around the chapel, and a
// reflection probe in the nave. Missing or stale files leave the level on the
// renderer's sky light alone and say so.
bake_apply :: proc(g: ^Game) {
    doc, err := ve.scene_doc_load(LEVEL_FILE)
    if len(err) > 0 { return }
    defer ve.scene_doc_destroy(&doc)
    plan := ve.bake_scene_plan(&doc)
    defer ve.bake_plan_destroy(&plan)
    if len(plan.volumes) + len(plan.probes) == 0 { return }
    data, ok := ve.bake_scene_build(&plan, "", BAKE_DIR, .Load_Only)
    defer ve.bake_scene_data_destroy(&data)
    n := ve.bake_scene_apply(g.r, &g.env, &data)
    if !ok { fmt.eprintfln("dusk_chapel: baked lighting missing or stale (%d of %d items): run make bake", len(data.reports) - n, len(data.reports)) }
}
