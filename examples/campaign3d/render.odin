package campaign3d

// Window, input and drawing (gl3d: PBR, cascaded shadows, sky, fog, grade).
// The overworld is one baked model (ground, roads, towns, camps, ruins,
// woods); the company walks it as a band of figures under a banner. The last
// ambush can be watched again on its battlefield, phase by phase.
// Click a node to march there, Space: next day, F: buy food, H: sell hides,
// 1-3: hire, P: autopilot, V: watch the last ambush, Q/E turn, WASD pan.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

QUALITY :: ve.R3D_Quality.High
MAP_HALF :: f32(80) // the overworld is 160 m across, centred
TILE :: f32(2)
DAY_TIME :: f32(0.45)  // seconds per day on autopilot
PHASE_TIME :: f32(0.6) // seconds per battle phase when watching

Fig :: enum u8 { Company, Raider }

Game :: struct {
    e:       ^ve.Engine,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    look:    ve.R3D_Look,
    look_name: string,
    ui:      ve.Ui,
    controls: ve.Input_Action_Map,
    menu:    ve.Game_Menu,
    sim:     Sim,
    world:   ve.R3D_Model,
    world_gl: ve.GL3D_Model,
    figs:    [Fig]ve.R3D_Model,
    figs_gl: [Fig]ve.GL3D_Model,
    banner:  ve.R3D_Model,
    banner_gl: ve.GL3D_Model,
    field:   ve.R3D_Model, // the battlefield being watched
    field_gl: ve.GL3D_Model,
    field_ok: bool,
    battle:  ^ve.Squad_Battle,
    battle_phase: int,
    battles_seen: int,
    view:    ve.R3D_Squad_Cam,
    cam:     ve.R3D_Camera,
    hover:   int, // node under the mouse, -1 none
    auto:    bool,
    t:       f32,
    shot:    string,
    at:      string,
    shot_menu: int, // a Page to show in --shot, or -1
    frames:  int,
    rs:      ve.Render_Settings, // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
    gfx:     ve.Scene_Gfx,       // probe GI over the overworld or the battlefield, the live reflection probe, auto quality
    field_gen: int,              // battlefields built (build_field)
    gfx_gen: int,                // what gfx was set up for: 0 the overworld, else the field_gen of a battlefield; -1 none
}

world_pos :: proc(p: [2]f32) -> [3]f32 { return {p.x - MAP_HALF, 0, p.y - MAP_HALF} }

// Where the company is: on its node, or part way along the road it walks.
company_pos :: proc(s: ^Sim) -> [3]f32 {
    c := &s.c
    a := world_pos(c.world.nodes[c.at].pos)
    if len(c.route) == 0 { return a }
    b := world_pos(c.world.nodes[c.route[0]].pos)
    days := c.world.roads[ve.overworld_road(&c.world, c.at, c.route[0])].days
    f := f32(days - c.road_left) / f32(max(days, 1))
    return linalg.lerp(a, b, math.clamp(f + 0.12, 0, 0.9))
}

run_window :: proc(width, height: i32, seed: u64, shot, at: string, day: int, look: string, shot_menu := -1) -> bool {
    g := new(Game)
    g.shot, g.at, g.look_name, g.shot_menu = shot, at, look, shot_menu
    g.hover = -1
    sim_init(&g.sim, seed)
    g.rs = ve.render_settings_load_args(os.args)
    // the campaign is tuned for the High look tier: auto starts at Very high (the High look at native size)
    if g.rs.quality == .Auto && g.rs.tier == .High { g.rs.tier = .Very_High }
    g.gfx_gen = -1
    if len(shot) > 0 { shot_moment(g, at, day) }
    g.battles_seen = len(g.sim.battles)
    e := ve.engine_init(ve.EngineConfig{title = TITLE, width = width, height = height, target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "campaign3d"})
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, update = proc(e: ^ve.Engine, dt: f64) {}, render = game_render, shutdown = game_shutdown, handle_event = game_handle_event}
    ve.engine_run(e)
    return len(g.sim.bad) == 0
}

// Run the autopilot to the moment a shot shows: on the road (map), resting
// in a town (town), or the first ambush (battle), from day `day` on.
shot_moment :: proc(g: ^Game, at: string, day: int) {
    s := &g.sim
    battles := len(s.battles)
    for s.c.day < DAYS && len(s.c.roster) > 0 {
        if s.c.day >= day {
            switch at {
            case "town": if !ve.campaign_travelling(&s.c) && s.c.world.nodes[s.c.at].kind == .Town { return }
            case "battle": if len(s.battles) > battles && s.battles[len(s.battles) - 1].danger >= 3 { g.battle_phase = 2; return }
            case: if ve.campaign_travelling(&s.c) && linalg.length(company_pos(s) - world_pos(s.c.world.nodes[s.c.at].pos)) > 16 && linalg.length(company_pos(s) - world_pos(s.c.world.nodes[s.c.route[0]].pos)) > 16 { return }
            }
        } else { battles = len(s.battles) }
        autopilot_day(s)
    }
}

surface :: proc(m: ^ve.R3D_Model, kind: ve.R3D_Surface_Kind, seed: u32, tint: [3]f32, metallic: f32 = 0) -> int {
    return ve.r3d_model_add_surface(m, kind, 256, seed, tint, metallic)
}

add_box :: proc(m: ^ve.R3D_Model, centre, half: [3]f32, mat: int, yaw: f32 = 0, tiling: f32 = 0.5) {
    mesh := ve.r3d_box_world_uv(centre, half, yaw, tiling)
    ve.r3d_model_add_mesh(m, "box", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

add_capsule :: proc(m: ^ve.R3D_Model, centre: [3]f32, radius, half_h: f32, mat: int, squash: [3]f32 = {1, 1, 1}) {
    mesh := ve.r3d_mesh_capsule(radius, half_h, 16, 5)
    for &v in mesh.vertices {
        v.pos = centre + v.pos * squash
        v.normal = linalg.normalize(v.normal / squash)
    }
    ve.r3d_model_add_mesh(m, "capsule", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

seg_dist :: proc(p, a, b: [3]f32) -> f32 {
    ab := b - a
    t := math.clamp(linalg.dot(p - a, ab) / max(linalg.dot(ab, ab), 1e-6), 0, 1)
    d := p - (a + ab * t)
    return math.sqrt(d.x * d.x + d.z * d.z)
}

// A house: limewashed walls, a stepped plank roof, a chimney.
add_house :: proc(m: ^ve.R3D_Model, p: [3]f32, half: [2]f32, yaw: f32, plaster, roof, stone: int) {
    h := f32(1.4)
    add_box(m, p + {0, h, 0}, {half.x, h, half.y}, plaster, yaw, 0.5)
    for k in 0 ..< 3 {
        f := f32(k)
        add_box(m, p + {0, 2 * h + 0.18 + f * 0.36, 0}, {half.x + 0.25 - f * 0.12, 0.18, half.y + 0.25 - f * (half.y * 0.32)}, roof, yaw, 0.6)
    }
    c, s := math.cos(yaw), math.sin(yaw)
    off := [3]f32{half.x * 0.5 * c, 0, -half.x * 0.5 * s}
    add_box(m, p + off + {0, 2 * h + 1.0, 0}, {0.3, 0.6, 0.3}, stone, yaw, 0.8)
}

build_world :: proc(g: ^Game) {
    m := &g.world
    c := &g.sim.c
    ground := surface(m, .Ground, 81, {0.25, 0.27, 0.16})
    road := surface(m, .Ground, 82, {0.46, 0.39, 0.29})
    flag := surface(m, .Flagstones, 83, {0.40, 0.38, 0.34})
    plaster := surface(m, .Plaster, 84, {0.66, 0.61, 0.52})
    roof := surface(m, .Planks, 85, {0.30, 0.17, 0.10})
    stone := surface(m, .Rock, 86, {0.38, 0.36, 0.33})
    wood := surface(m, .Planks, 87, {0.32, 0.22, 0.13})
    canvas := surface(m, .Cloth, 88, {0.52, 0.46, 0.34})
    leaves := surface(m, .Cloth, 89, {0.13, 0.22, 0.08})
    leaves2 := surface(m, .Cloth, 90, {0.18, 0.24, 0.09})
    add_box(m, {0, -0.5, 0}, {MAP_HALF + 90, 0.5, MAP_HALF + 90}, ground, 0, 0.12)
    for rd in c.world.roads {
        a, b := world_pos(c.world.nodes[rd.a].pos), world_pos(c.world.nodes[rd.b].pos)
        d := b - a
        l := math.sqrt(d.x * d.x + d.z * d.z)
        add_box(m, (a + b) / 2 + {0, -0.47, 0}, {1.8, 0.5, l / 2}, road, math.atan2(d.x, d.z), 0.25)
    }
    r := ve.rng_make(g.sim.seed * 31 + 5)
    for nd in c.world.nodes {
        p := world_pos(nd.pos)
        switch nd.kind {
        case .Town:
            add_box(m, p + {0, -0.46, 0}, {5.5, 0.5, 5.5}, flag, 0, 0.2)
            n := ve.rng_range_i(&r, 5, 7)
            for k in 0 ..< n {
                a := f32(k) / f32(n) * math.TAU + ve.rng_range_f(&r, -0.2, 0.2)
                rad := ve.rng_range_f(&r, 8, 11)
                hp := p + {math.cos(a) * rad, 0, math.sin(a) * rad}
                add_house(m, hp, {ve.rng_range_f(&r, 1.8, 2.6), ve.rng_range_f(&r, 1.5, 2.1)}, -a + math.PI / 2, plaster, roof, stone)
            }
            add_box(m, p + {0, 0.5, 0}, {0.9, 0.5, 0.9}, stone, 0.3, 0.8) // the well
            add_box(m, p + {0, 1.6, 0}, {1.0, 0.08, 0.15}, wood, 0.3, 1)
        case .Camp:
            for k in 0 ..< 3 {
                a := f32(k) * 2.1
                tp := p + {math.cos(a) * 4, 0, math.sin(a) * 4}
                add_box(m, tp + {0, 0.55, 0}, {1.3, 0.55, 1.6}, canvas, a, 0.6)
                add_box(m, tp + {0, 1.3, 0}, {0.75, 0.25, 1.65}, canvas, a, 0.6)
                add_box(m, tp + {0, 1.65, 0}, {0.25, 0.12, 1.7}, canvas, a, 0.6)
            }
            for k in 0 ..< 7 {
                a := f32(k) / 7 * math.TAU
                add_box(m, p + {math.cos(a) * 0.8, 0.12, math.sin(a) * 0.8}, {0.2, 0.12, 0.15}, stone, a, 1)
            }
            add_box(m, p + {2.2, 1.6, -2.4}, {0.08, 1.6, 0.08}, wood, 0, 1) // palisade post and rail
            add_box(m, p + {-5, 0.9, 2}, {3, 0.9, 0.18}, wood, 0.4, 0.6)
        case .Ruin:
            for k in 0 ..< 5 {
                a := f32(k) / 5 * math.TAU
                wp := p + {math.cos(a) * 5, 0, math.sin(a) * 5}
                hh := ve.rng_range_f(&r, 0.6, 2.6)
                add_box(m, wp + {0, hh, 0}, {ve.rng_range_f(&r, 1.5, 3), hh, 0.45}, stone, -a + math.PI / 2, 0.5)
            }
            add_box(m, p + {0, 2.5, 0}, {1.2, 2.5, 1.2}, stone, 0.5, 0.5) // the broken tower
            for k in 0 ..< 6 {
                add_box(m, p + {ve.rng_range_f(&r, -4, 4), 0.25, ve.rng_range_f(&r, -4, 4)}, {0.35, 0.25, 0.3}, stone, f32(k), 1)
            }
        case .Crossroads:
            add_box(m, p + {0, 1.5, 0}, {0.1, 1.5, 0.1}, wood, 0, 1)
            add_box(m, p + {0.6, 2.6, 0}, {0.7, 0.16, 0.04}, wood, 0.4, 1)
            add_box(m, p + {-0.5, 2.2, 0}, {0.6, 0.16, 0.04}, wood, -1.1, 1)
        }
    }
    // woods: clear of the roads and the places
    for _ in 0 ..< 420 {
        p := [3]f32{ve.rng_range_f(&r, -MAP_HALF - 30, MAP_HALF + 30), 0, ve.rng_range_f(&r, -MAP_HALF - 30, MAP_HALF + 30)}
        clear_ok := true
        for nd in c.world.nodes { if linalg.length(p - world_pos(nd.pos)) < 14 { clear_ok = false; break } }
        for rd in c.world.roads {
            if !clear_ok { break }
            if seg_dist(p, world_pos(c.world.nodes[rd.a].pos), world_pos(c.world.nodes[rd.b].pos)) < 4 { clear_ok = false }
        }
        if !clear_ok { continue }
        s := ve.rng_range_f(&r, 0.8, 1.4)
        add_box(m, p + {0, 1.2 * s, 0}, {0.18 * s, 1.2 * s, 0.18 * s}, wood, 0, 1)
        if ve.rng_chance(&r, 0.5) {
            add_capsule(m, p + {0, 3.4 * s, 0}, 1.5 * s, 0.6 * s, leaves, {1, 1.1, 1})
        } else { // a fir
            add_capsule(m, p + {0, 2.6 * s, 0}, 1.4 * s, 0.1, leaves2, {1, 0.7, 1})
            add_capsule(m, p + {0, 3.6 * s, 0}, 1.0 * s, 0.1, leaves2, {1, 0.7, 1})
            add_capsule(m, p + {0, 4.5 * s, 0}, 0.6 * s, 0.1, leaves2, {1, 0.8, 1})
        }
    }
    g.world_gl = ve.gl3d_model_upload(m)
}

build_figures :: proc(g: ^Game) {
    tints := [Fig][3]f32{.Company = {0.42, 0.10, 0.06}, .Raider = {0.16, 0.17, 0.13}}
    for k in Fig {
        m := &g.figs[k]
        cloth := surface(m, .Cloth, u32(91 + int(k)), tints[k])
        skin := ve.r3d_default_material()
        skin.base_color = {0.62, 0.45, 0.36, 1}
        skin.roughness = 0.6
        append(&m.materials, skin)
        steel := ve.r3d_default_material()
        steel.base_color = {0.55, 0.55, 0.57, 1}
        steel.metallic, steel.roughness = 0.9, 0.3
        append(&m.materials, steel)
        skin_i, steel_i := len(m.materials) - 2, len(m.materials) - 1
        add_capsule(m, {-0.13, 0.45, 0}, 0.11, 0.33, cloth)
        add_capsule(m, {0.13, 0.45, 0}, 0.11, 0.33, cloth)
        add_capsule(m, {0, 1.12, 0}, 0.26, 0.22, cloth, {1, 1, 0.75})
        add_capsule(m, {-0.34, 1.1, 0.04}, 0.08, 0.26, cloth)
        add_capsule(m, {0.34, 1.1, 0.04}, 0.08, 0.26, cloth)
        add_capsule(m, {0, 1.62, 0}, 0.13, 0.04, skin_i)
        if k == .Raider { add_capsule(m, {0, 1.68, -0.03}, 0.16, 0.05, cloth, {1, 0.9, 1}) }
        add_box(m, {0.38, 1.0, 0.4}, {0.03, 0.03, 0.55}, steel_i)
        g.figs_gl[k] = ve.gl3d_model_upload(m)
    }
    b := &g.banner
    wood := surface(b, .Planks, 95, {0.30, 0.20, 0.12})
    red := surface(b, .Cloth, 96, {0.55, 0.10, 0.06})
    add_box(b, {0, 1.6, 0}, {0.05, 1.6, 0.05}, wood, 0, 1)
    add_box(b, {0, 2.75, 0.45}, {0.02, 0.4, 0.45}, red, 0, 1)
    g.banner_gl = ve.gl3d_model_upload(b)
}

battle_tile_pos :: proc(p: [2]int) -> [3]f32 {
    return {(f32(p.x) - f32(BATTLE_W) / 2 + 0.5) * TILE, 0, (f32(p.y) - f32(BATTLE_H) / 2 + 0.5) * TILE}
}

// Set the last ambush up again and play it to the phase being watched; the
// field model follows its cover.
watch_battle :: proc(g: ^Game, phase: int) {
    s := &g.sim
    if len(s.last_team) == 0 { return }
    if g.battle != nil { ve.squad_battle_destroy(g.battle); free(g.battle) }
    g.battle = battle_make(s.last_team[:], s.last_danger, s.last_seed)
    for p := 0; p < phase && ve.squad_winner(g.battle) < 0; p += 1 { ve.squad_ai_phase(g.battle) }
    g.battle_phase = phase
    build_field(g)
}

build_field :: proc(g: ^Game) {
    if g.field_ok { ve.gl3d_model_destroy(&g.field_gl); ve.r3d_model_destroy(&g.field) }
    g.field = {}
    m := &g.field
    b := g.battle
    ground := surface(m, .Ground, 101, {0.27, 0.25, 0.16})
    road := surface(m, .Ground, 102, {0.36, 0.30, 0.22})
    wood := surface(m, .Planks, 103, {0.34, 0.23, 0.13})
    stone := surface(m, .Rock, 104, {0.40, 0.38, 0.35})
    leaves := surface(m, .Cloth, 105, {0.14, 0.22, 0.08})
    add_box(m, {0, -0.5, 0}, {80, 0.5, 80}, ground, 0, 0.15)
    add_box(m, {0, -0.47, 0}, {f32(BATTLE_W) * TILE / 2 + 20, 0.5, 2.2}, road, 0, 0.25)
    for y in 0 ..< BATTLE_H {
        for x in 0 ..< BATTLE_W {
            p := [2]int{x, y}
            c := battle_tile_pos(p)
            switch ve.squad_obstacle_at(&b.m, p) {
            case .Half:
                add_box(m, c + {0, 0.5, 0}, {0.85, 0.5, 0.6}, wood, f32(x * 7 + y) * 0.3, 0.7) // a cart bed / crates
            case .Full:
                add_box(m, c + {0, 1.25, 0}, {0.95, 1.25, 0.95}, stone, f32(x + y) * 0.2, 0.5) // a wall stub / boulder
            case .None:
            }
        }
    }
    r := ve.rng_make(g.sim.last_seed)
    for _ in 0 ..< 60 {
        p := [3]f32{ve.rng_range_f(&r, -50, 50), 0, ve.rng_range_f(&r, -40, 40)}
        if abs(p.x) < f32(BATTLE_W) * TILE / 2 + 4 && abs(p.z) < f32(BATTLE_H) * TILE / 2 + 4 { continue }
        s := ve.rng_range_f(&r, 0.8, 1.4)
        add_box(m, p + {0, 1.2 * s, 0}, {0.18 * s, 1.2 * s, 0.18 * s}, wood, 0, 1)
        add_capsule(m, p + {0, 3.4 * s, 0}, 1.5 * s, 0.6 * s, leaves, {1, 1.1, 1})
    }
    g.field_gl = ve.gl3d_model_upload(m)
    g.field_ok = true
    g.field_gen += 1
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("campaign3d: renderer init failed"); os.exit(1) }
    ok: bool
    if g.pbr, ok = ve.gl3d_pbr_init(); !ok { os.exit(1) }
    if !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    found: bool
    if g.look, found = ve.r3d_look_by_name(g.look_name); !found { fmt.eprintfln("campaign3d: unknown look %q (have %v)", g.look_name, ve.r3d_look_names()) }
    ve.gl3d_look_apply(g.r, &g.env, g.look, QUALITY)
    ve.ui_init(&g.ui)
    if ok, line := ve.input_action_map_load_text(&g.controls, CONTROLS); !ok {
        fmt.eprintln("campaign3d: bad CONTROLS line", line)
    }
    menu_setup(g, len(g.shot) == 0)
    if len(g.shot) == 0 {
        menu_open(g, .Title)
    } else if g.shot_menu >= 0 {
        menu_open(g, Page(g.shot_menu))
    }
    build_world(g)
    build_figures(g)
    if g.at == "battle" { watch_battle(g, g.battle_phase) }
    height := g.at == "town" ? f32(26) : g.at == "battle" ? f32(22) : f32(100)
    g.view = ve.r3d_squad_cam_make(focus_point(g), math.to_radians(f32(215)), height)
    g.view.rig.pitch = math.to_radians(f32(g.at == "map" ? 52 : 44))
    g.cam = ve.R3D_Camera{near_z = 0.3, far_z = 900}
    if len(g.shot) == 0 { sound_init(e) } // audio.odin
}

focus_point :: proc(g: ^Game) -> [3]f32 {
    if g.battle != nil { return {0, 0, 0} }
    return company_pos(&g.sim)
}

draw_scene :: proc(g: ^Game, shadow: bool) {
    draw :: proc(g: ^Game, m: ^ve.GL3D_Model, mat: linalg.Matrix4f32, shadow: bool) {
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, m, nil, mat) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, m, nil, mat) }
    }
    fig :: proc(g: ^Game, k: Fig, p: [3]f32, yaw: f32, down: bool, shadow: bool, scale: f32 = 1) {
        rot := ve.r3d_quat_axis_angle({0, 1, 0}, yaw)
        q := p
        if down {
            rot = ve.r3d_quat_mul(rot, ve.r3d_quat_axis_angle({1, 0, 0}, -math.PI / 2))
            q.y += 0.25
        }
        draw(g, &g.figs_gl[k], ve.r3d_trs_matrix(ve.R3D_Trs{t = q, r = rot, s = scale}), shadow)
    }
    if g.battle != nil {
        draw(g, &g.field_gl, linalg.MATRIX4F32_IDENTITY, shadow)
        for u in g.battle.units {
            fig(g, u.team == 0 ? .Company : .Raider, battle_tile_pos(u.tile), u.team == 0 ? math.PI / 2 : -math.PI / 2, !u.alive, shadow)
        }
        return
    }
    draw(g, &g.world_gl, linalg.MATRIX4F32_IDENTITY, shadow)
    s := &g.sim
    p := company_pos(s)
    yaw := f32(0)
    if len(s.c.route) > 0 {
        d := world_pos(s.c.world.nodes[s.c.route[0]].pos) - p
        yaw = math.atan2(d.x, d.z)
    }
    fwd := [3]f32{math.sin(yaw), 0, math.cos(yaw)}
    side := [3]f32{fwd.z, 0, -fwd.x}
    // a map token: the band at 1.6x with the company banner over it
    for i in 0 ..< len(s.c.roster) {
        row, col := f32(i / 2), f32(i % 2) - 0.5
        fig(g, .Company, p - fwd * (row * 2.0) + side * (col * 1.9), yaw, false, shadow, 1.6)
    }
    draw(g, &g.banner_gl, ve.r3d_trs_matrix(ve.R3D_Trs{t = p + fwd * 1.6 + side * 1.4, r = ve.r3d_quat_axis_angle({0, 1, 0}, yaw), s = 2.2}), shadow)
}

ring :: proc(g: ^Game, c: [3]f32, r: f32, color: [4]f32) {
    N :: 48
    for i in 0 ..< N {
        a0, a1 := f32(i) / N * math.TAU, f32(i + 1) / N * math.TAU
        ve.gl3d_debug_line(g.r, c + {math.cos(a0) * r, 0.1, math.sin(a0) * r}, c + {math.cos(a1) * r, 0.1, math.sin(a1) * r}, color)
    }
}

// The march ahead, danger rings on the places, the hovered node.
draw_overlays :: proc(g: ^Game) {
    s := &g.sim
    if g.battle != nil {
        for u in g.battle.units {
            if !u.alive { continue }
            ring(g, battle_tile_pos(u.tile), 0.7, u.team == 0 ? [4]f32{0.3, 0.9, 1.4, 1} : [4]f32{1.2, 0.25, 0.2, 1})
        }
        return
    }
    for nd, i in s.c.world.nodes {
        if nd.danger == 0 && i != g.hover { continue }
        d := f32(nd.danger) / 5
        ring(g, world_pos(nd.pos), 13, i == g.hover ? [4]f32{1.4, 1.3, 0.6, 1} : [4]f32{0.5 + d, 0.9 - d * 0.7, 0.2, 0.8})
    }
    prev := company_pos(s)
    for n in s.c.route {
        q := world_pos(s.c.world.nodes[n].pos)
        ve.gl3d_debug_line(g.r, prev + {0, 0.25, 0}, q + {0, 0.25, 0}, {1.6, 1.2, 0.3, 1})
        prev = q
    }
}

ink :: ve.UI_HUD_INK
shadow_c :: ve.UI_HUD_SHADOW

event_text :: proc(s: ^Sim, e: ve.Campaign_Event) -> string {
    switch e.kind {
    case .Arrived: return fmt.tprintf("Day %d: reached %s", e.day, node_name(&s.c, e.node))
    case .Encounter: return fmt.tprintf("Day %d: ambush on the road (danger %d)", e.day, e.value)
    case .Hungry: return fmt.tprintf("Day %d: %d went hungry", e.day, e.value)
    case .Paid: return fmt.tprintf("Day %d: paid %d gold in wages", e.day, e.value)
    case .Unpaid: return fmt.tprintf("Day %d: could not pay %d gold", e.day, e.value)
    case .Deserted: return fmt.tprintf("Day %d: %s deserted", e.day, NAMES[(e.member & 0xff) % len(NAMES)])
    case .Hired: return fmt.tprintf("Day %d: hired %s for %d gold", e.day, NAMES[(e.member & 0xff) % len(NAMES)], e.value)
    case .Bought: return fmt.tprintf("Day %d: bought supplies for %d gold", e.day, e.value)
    case .Sold: return fmt.tprintf("Day %d: sold goods for %d gold", e.day, e.value)
    case .Reward: return fmt.tprintf("Day %d: contract done, paid %d gold", e.day, e.value)
    case .Battle: return e.value >= 0 ? fmt.tprintf("Day %d: won the fight, %d gold loot", e.day, e.value) : fmt.tprintf("Day %d: fled the fight, lost %d gold", e.day, -e.value)
    }
    return ""
}

panel :: proc(ui: ^ve.Ui, x, y, w, h: f32) { ve.ui_rect(ui, {x, y, w, h}, {10, 12, 16, 160}) }

draw_hud :: proc(g: ^Game) {
    ui := &g.ui
    s := &g.sim
    c := &s.c
    sw, sh := f32(g.r.width), f32(g.r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    ve.ui_text_scaled(ui, 24 * k, 18 * k, TITLE, ink, 2.4 * k, shadow_c)
    if g.battle != nil {
        b := g.battle
        last := s.battles[len(s.battles) - 1]
        ve.ui_text_scaled(ui, 24 * k, 52 * k, fmt.tprintf("Ambush near %s  ·  day %d  ·  danger %d  ·  round %d  ·  %s", node_name(c, last.node), last.day, last.danger, b.turn.round, b.turn.team == 0 ? "the company moves" : "the raiders move"), ink, 1.5 * k, shadow_c)
        y := 92 * k
        for u in b.units {
            if u.team != 0 { continue }
            panel(ui, 24 * k, y, 220 * k, 40 * k)
            ve.ui_text_scaled(ui, 32 * k, y + 4 * k, u.name, u.alive ? ink : ve.Ui_Color{140, 140, 140, 220}, 1.3 * k, shadow_c)
            ve.ui_rect(ui, {32 * k, y + 27 * k, 200 * k, 7 * k}, {40, 20, 20, 220})
            ve.ui_rect(ui, {32 * k, y + 27 * k, 200 * k * f32(max(u.hp, 0)) / f32(u.hp_max), 7 * k}, {170, 40, 36, 240})
            y += 46 * k
        }
        ev := b.events[:]
        lines := 0
        for i := len(ev) - 1; i >= 0 && lines < 5; i -= 1 {
            e := ev[i]
            text := ""
            #partial switch e.kind {
            case .Shot, .Reaction: text = fmt.tprintf("%s fires at %s (%d%%)%s", b.units[e.unit].name, b.units[e.target].name, e.chance, e.hit ? fmt.tprintf(": hit for %d%s", e.damage, e.crit ? " (crit)" : "") : ": miss")
            case .Kill: text = fmt.tprintf("%s is down", b.units[e.target].name)
            case .Blast: text = fmt.tprintf("%s throws a firepot", b.units[e.unit].name)
            case .Cover_Broken: text = "cover blown apart"
            }
            if len(text) == 0 { continue }
            ve.ui_text_scaled(ui, 24 * k, sh - (70 + f32(lines) * 22) * k, text, {222, 222, 228, 235}, 1.2 * k, shadow_c)
            lines += 1
        }
        keyname :: proc(g: ^Game, a: string) -> string { return ve.input_action_key_text(&g.controls, a) } // follows rebinding
        hint := fmt.tprintf("%s / %s: back to the map  ·  %s/%s turn view", keyname(g, "battle_view"), keyname(g, "next_day"), keyname(g, "turn_left"), keyname(g, "turn_right"))
        hs := ve.ui_text_size(ui, hint, 1.15 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 10 * k, hint, {200, 204, 212, 220}, 1.15 * k, shadow_c)
        menu_draw(g, ui, {sw, sh}, 2.25 * k)
        g.r.ui_cmds = ve.ui_end(ui)
        return
    }
    pay_in := c.pay_every - c.day % c.pay_every
    ve.ui_text_scaled(ui, 24 * k, 52 * k, fmt.tprintf("Day %d  ·  %d gold  ·  food %d (%d a day)  ·  hides %d  ·  wages %d due in %d days", c.day, c.gold, c.cargo[.Food], len(c.roster), c.cargo[.Hides], ve.campaign_wages(c), pay_in), ink, 1.5 * k, shadow_c)
    where_ := ""
    if ve.campaign_travelling(c) {
        dest := c.route[len(c.route) - 1]
        _, days, _ := ve.overworld_route(&c.world, c.at, dest, context.temp_allocator)
        where_ = fmt.tprintf("On the road from %s to %s  ·  %d days", node_name(c, c.at), node_name(c, dest), max(days - (c.world.roads[ve.overworld_road(&c.world, c.at, c.route[0])].days - c.road_left), 1))
    } else {
        where_ = fmt.tprintf("At %s (%v, danger %d)", node_name(c, c.at), c.world.nodes[c.at].kind, c.world.nodes[c.at].danger)
    }
    ve.ui_text_scaled(ui, 24 * k, 78 * k, where_, {255, 214, 150, 255}, 1.4 * k, shadow_c)
    // the roster
    y := 112 * k
    for m in c.roster {
        panel(ui, 24 * k, y, 250 * k, 44 * k)
        ve.ui_text_scaled(ui, 32 * k, y + 4 * k, fmt.tprintf("%s  %s  L%d", member_name(m), CLASSES[member_class(m)], m.level), ink, 1.3 * k, shadow_c)
        ve.ui_text_scaled(ui, 196 * k, y + 4 * k, fmt.tprintf("%dg/wk", m.wage), {210, 200, 160, 230}, 1.05 * k, shadow_c)
        ve.ui_rect(ui, {32 * k, y + 27 * k, 110 * k, 7 * k}, {40, 20, 20, 220})
        ve.ui_rect(ui, {32 * k, y + 27 * k, 110 * k * f32(m.hp) / f32(m.hp_max), 7 * k}, {170, 40, 36, 240})
        ve.ui_rect(ui, {152 * k, y + 27 * k, 110 * k, 7 * k}, {20, 26, 40, 220})
        ve.ui_rect(ui, {152 * k, y + 27 * k, 110 * k * f32(m.morale) / 100, 7 * k}, {70, 130, 210, 240})
        y += 50 * k
    }
    // the town: market and recruits
    if !ve.campaign_travelling(c) && c.world.nodes[c.at].kind == .Town {
        x := sw - 330 * k
        mk := &c.markets[c.at]
        panel(ui, x, 96 * k, 306 * k, 150 * k)
        ve.ui_text_scaled(ui, x + 10 * k, 102 * k, fmt.tprintf("Market of %s", node_name(c, c.at)), {255, 214, 150, 255}, 1.35 * k, shadow_c)
        gy := 130 * k
        for gd in ve.Good {
            ve.ui_text_scaled(ui, x + 10 * k, gy, fmt.tprintf("%v", gd), ink, 1.2 * k, shadow_c)
            ve.ui_text_scaled(ui, x + 100 * k, gy, fmt.tprintf("buy %d  sell %d  (%d in stock)", ve.market_price(mk, gd), ve.market_price(mk, gd, true), mk.stock[gd]), ink, 1.1 * k, shadow_c)
            gy += 26 * k
        }
        offer := ve.campaign_recruits(c, c.at)
        panel(ui, x, 256 * k, 306 * k, 130 * k)
        ve.ui_text_scaled(ui, x + 10 * k, 262 * k, "At the tavern", {255, 214, 150, 255}, 1.35 * k, shadow_c)
        ry := 290 * k
        for m, i in offer {
            text := m.hp_max > 0 ? fmt.tprintf("%d. %s, %s  hp %d  aim %d  %dg/wk", i + 1, member_name(m), CLASSES[member_class(m)], m.hp_max, m.stats[0], m.wage) : fmt.tprintf("%d. (hired)", i + 1)
            ve.ui_text_scaled(ui, x + 10 * k, ry, text, m.hp_max > 0 ? ink : ve.Ui_Color{140, 140, 140, 220}, 1.1 * k, shadow_c)
            ry += 28 * k
        }
    }
    // the chronicle
    ev := c.events[:]
    lines := 0
    for i := len(ev) - 1; i >= 0 && lines < 6; i -= 1 {
        ve.ui_text_scaled(ui, sw - 520 * k, sh - (60 + f32(lines) * 22) * k, event_text(s, ev[i]), {222, 222, 228, 235}, 1.15 * k, shadow_c)
        lines += 1
    }
    keyname :: proc(g: ^Game, a: string) -> string { return ve.input_action_key_text(&g.controls, a) } // follows rebinding
    hint := fmt.tprintf("%s a place: march  ·  %s next day  ·  %s food  ·  %s sell hides  ·  %s-%s hire  ·  %s autopilot  ·  %s last ambush  ·  %s/%s turn",
        keyname(g, "select"), keyname(g, "next_day"), keyname(g, "buy_food"), keyname(g, "sell_hides"), keyname(g, "choice_1"), keyname(g, "choice_3"), keyname(g, "autopilot"), keyname(g, "battle_view"), keyname(g, "turn_left"), keyname(g, "turn_right"))
    hs := ve.ui_text_size(ui, hint, 1.1 * k)
    ve.ui_text_scaled(ui, 24 * k, sh - hs.y - 10 * k, hint, {200, 204, 212, 220}, 1.1 * k, shadow_c)
    menu_draw(g, ui, {sw, sh}, 2.25 * k)
    g.r.ui_cmds = ve.ui_end(ui)
}

play_input :: proc(g: ^Game, dt: f32) {
    in_ := &g.e.input
    s := &g.sim
    pressed :: proc(g: ^Game, action: string) -> bool {
        return ve.input_action_pressed(&g.controls, &g.e.input, action)
    }
    pan := ve.input_axis_vector(&g.controls, in_, "camera_x", "camera_y")
    ve.r3d_squad_cam_pan(&g.view, pan, dt)
    if pressed(g, "turn_left") { ve.r3d_squad_cam_rotate(&g.view, -1) }
    if pressed(g, "turn_right") { ve.r3d_squad_cam_rotate(&g.view, 1) }
    if zoom := ve.input_axis_value(&g.controls, in_, "camera_zoom"); zoom != 0 { ve.r3d_squad_cam_zoom(&g.view, zoom) }
    if g.battle != nil {
        g.t += dt
        if g.t > PHASE_TIME && ve.squad_winner(g.battle) < 0 { g.t = 0; ve.squad_ai_phase(g.battle); g.battle_phase += 1 }
        if pressed(g, "battle_view") || pressed(g, "next_day") {
            ve.squad_battle_destroy(g.battle); free(g.battle); g.battle = nil
        }
        return
    }
    sw, sh := f32(g.r.width), f32(g.r.height)
    g.hover = -1
    if hit, ok := ve.r3d_pick_ground(&g.cam, f32(in_.mouse_x), f32(in_.mouse_y), sw, sh, nil, 0, 0); ok {
        best := f32(14)
        for nd, i in s.c.world.nodes {
            if d := linalg.length(world_pos(nd.pos) - hit); d < best { best, g.hover = d, i }
        }
    }
    if pressed(g, "select") && g.hover >= 0 && !ve.campaign_travelling(&s.c) { apply(s, {kind = .Travel, a = g.hover}) }
    if pressed(g, "buy_food") { apply(s, {kind = .Buy, a = int(ve.Good.Food), b = 5}) }
    if pressed(g, "sell_hides") && s.c.cargo[.Hides] > 0 { apply(s, {kind = .Sell, a = int(ve.Good.Hides), b = s.c.cargo[.Hides]}) }
    for i in 0 ..< 3 {
        if pressed(g, fmt.tprintf("choice_%d", i + 1)) { apply(s, {kind = .Hire, a = i}) }
    }
    if pressed(g, "autopilot") { g.auto = !g.auto }
    if pressed(g, "battle_view") && len(s.battles) > 0 { watch_battle(g, 0) }
    if len(s.c.roster) == 0 || s.c.day >= DAYS { return }
    if pressed(g, "next_day") { apply(s, {kind = .Day}) }
    if g.auto {
        g.t += dt
        if g.t > DAY_TIME { g.t = 0; autopilot_day(s) }
    }
    if len(s.battles) > g.battles_seen { // a new ambush: watch it
        g.battles_seen = len(s.battles)
        g.auto = false
        watch_battle(g, 0)
    }
}

// Probe GI and the live probe for what is on screen: the overworld, or the
// battlefield being watched (rebuilt with each battle). The governor carries over.
gfx_setup :: proc(g: ^Game) {
    want := g.battle != nil ? g.field_gen : 0
    if want == g.gfx_gen { return }
    q, had := g.gfx.quality, g.gfx_gen >= 0
    ve.scene_gfx_destroy(&g.gfx)
    shot := len(g.shot) > 0
    if g.battle != nil {
        ve.scene_gfx_init(&g.gfx, g.rs, &g.env, {-50, -0.5, -40}, {50, 8, 40}, shot, 2, {0, 1.6, 0})
        ve.scene_gfx_add_model(&g.gfx, &g.field, linalg.MATRIX4F32_IDENTITY)
    } else {
        ve.scene_gfx_init(&g.gfx, g.rs, &g.env, {-MAP_HALF - 6, -0.5, -MAP_HALF - 6}, {MAP_HALF + 6, 10, MAP_HALF + 6}, shot, 4, {0, 2, 0})
        ve.scene_gfx_add_model(&g.gfx, &g.world, linalg.MATRIX4F32_IDENTITY)
        ve.scene_level_add_gi(&studio_level, &g.gfx)
    }
    ve.scene_gfx_build(&g.gfx)
    if had { g.gfx.quality = q }
    g.gfx_gen = want
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    dt := f32(e.delta_time)
    if len(g.shot) == 0 { sound_step(g, dt) } // audio.odin
    menu_handled := len(g.shot) == 0 && menu_update(g)
    if len(g.shot) == 0 && !menu_handled { play_input(g, dt) }
    ve.r3d_squad_cam_focus(&g.view, focus_point(g))
    ve.r3d_squad_cam_update(&g.view, len(g.shot) > 0 ? 1 : dt, 0)
    ve.r3d_squad_cam_apply(&g.view, &g.cam)
    g.cam.near_z, g.cam.far_z = 0.3, 900
    r := g.r
    ve.gl3d_env_lights_clear(&g.env)
    gfx_setup(g)
    ve.scene_gfx_look(&g.gfx, r, &g.env, g.look)
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, len(g.shot) > 0 ? 1.0 / 60 : dt)
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        if g.battle == nil { ve.scene_level_draw(&studio_level, g.r, &g.pbr, shadow = true) }
        draw_scene(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    ve.scene_gfx_capture(&g.gfx, r, &g.env, g.cam.position, proc(user: rawptr) {
        g := cast(^Game)user
        draw_scene(g, false)
        if g.battle == nil { ve.scene_level_draw(&studio_level, g.r, &g.pbr) }
    }, g)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    if g.battle == nil { ve.scene_level_draw(&studio_level, g.r, &g.pbr) }
    draw_scene(g, false)
    draw_overlays(g)
    draw_hud(g)
    ve.gl3d_end_frame(r)
    g.frames += 1
    if len(g.shot) > 0 && g.frames >= 90 {
        save_ppm(r, g.shot)
        fmt.println(ve.scene_gfx_readout(&g.gfx))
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("campaign3d: cannot write", path) }
    fmt.printfln("CAMPAIGN3D shot=%s", path)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.ui_destroy(&g.ui)
    ve.input_action_map_destroy(&g.controls)
    ve.gl3d_model_destroy(&g.world_gl); ve.r3d_model_destroy(&g.world)
    ve.gl3d_model_destroy(&g.banner_gl); ve.r3d_model_destroy(&g.banner)
    if g.field_ok { ve.gl3d_model_destroy(&g.field_gl); ve.r3d_model_destroy(&g.field) }
    if g.battle != nil { ve.squad_battle_destroy(g.battle); free(g.battle) }
    for k in Fig { ve.gl3d_model_destroy(&g.figs_gl[k]); ve.r3d_model_destroy(&g.figs[k]) }
    ve.scene_gfx_destroy(&g.gfx)
    ve.scene_level_destroy(&studio_level)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
    sim_destroy(&g.sim)
}

game_handle_event :: proc(e: ^ve.Engine, event: ^SDL.Event) -> bool {
    g := cast(^Game)e.user_data
    if event.type == .WINDOWEVENT && event.window.event == .RESIZED && g.r != nil {
        w, h := event.window.data1, event.window.data2
        if w > 0 && h > 0 { ve.gl3d_resize(g.r, w, h) }
    }
    return true
}
