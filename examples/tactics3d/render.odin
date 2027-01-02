package tactics3d

// Window, input and drawing (gl3d: PBR, cascaded shadows, sky, fog, grade).
// Reads the battle (game.odin) and changes it only through the squad
// actions. The player commands the Wardens; the Reavers are the AI.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

QUALITY :: ve.R3D_Quality.High
AI_DELAY :: f32(0.55) // seconds between AI actions in play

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
    level, crate, wall, rubble, scorch: ve.R3D_Model,
    level_gl, crate_gl, wall_gl, rubble_gl, scorch_gl: ve.GL3D_Model,
    blast_t:   f32,    // flash of the last blast (play)
    blast_at:  [3]f32,
    squad:   [TEAMS]ve.R3D_Model,
    squad_gl: [TEAMS]ve.GL3D_Model,
    orig:    []ve.Squad_Cover, // cover as built (rubble where it broke)
    view:    ve.R3D_Squad_Cam, // squad camera on the RTS rig: glides, quarter turns, action view
    cam:     ve.R3D_Camera,
    sel:     int,  // selected unit (-1 none)
    hover:   [2]int,
    target:  int,  // unit under the mouse / shown in the shot panel
    ai_t:    f32,
    shot:    string,
    shot_view: string, // --view: overview | action
    shot_menu: int,    // a Page to show in --shot, or -1
    frames:  int,
    log:     [dynamic]string,
    seen_events: int,
    aim_blast:   bool, // G: the next click throws a grenade
    intro:   Intro,                // the opening cinematic (intro.odin)
    shot_intro: f32,               // --intro T: shoot the intro at T seconds (-1: no)
    quality: ve.R3D_Quality_Auto,  // auto quality governor (intro.odin)
    show_quality: bool,            // F3 / --quality-readout: the governor's readout
    out_w, out_h: i32,             // window (output) size; the frame may be smaller
    bench:   int,                  // --bench N: frames to time before the shot (0: the usual 90); uncapped, no vsync
    look_q:  ve.R3D_Quality,       // the look tier (QUALITY, or --tier for shots)
    gi:      Gi,                   // probe GI and the live reflection probe (gi.odin)
    rs:      ve.Render_Settings,   // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
}

run_window :: proc(width, height: i32, seed: u64, shot: string, phase: int, look: string, view := "overview", shot_menu := -1, shot_intro: f32 = -1, show_quality := false, gi := true, refl := true, tier := QUALITY, bench := 0, tier_cycle := 0) -> bool {
    g := new(Game)
    g.bench = bench
    g.gi.cycle = tier_cycle
    g.look_q = tier
    g.rs = ve.render_settings_load_args(os.args)
    g.gi.on, g.gi.refl = gi, refl // gi_init reads them
    g.shot, g.look_name, g.shot_view, g.shot_menu = shot, look, view, shot_menu
    g.shot_intro, g.show_quality = shot_intro, show_quality
    sim_init(&g.sim, seed)
    if len(shot) > 0 { // the moment to show: `phase` AI phases in
        for g.sim.phases < phase && ve.squad_winner(&g.sim.b) < 0 { sim_phase(&g.sim) }
    }
    e := ve.engine_init(ve.EngineConfig{title = TITLE, width = width, height = height, target_fps = bench > 0 ? 100000 : 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = bench > 0 ? 0 : 1, app_id = "tactics3d"})
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, update = proc(e: ^ve.Engine, dt: f64) {}, render = game_render, shutdown = game_shutdown, handle_event = game_handle_event}
    ve.engine_run(e)
    return len(g.sim.bad) == 0
}

surface :: proc(m: ^ve.R3D_Model, kind: ve.R3D_Surface_Kind, seed: u32, tint: [3]f32, metallic: f32 = 0) -> int {
    return ve.r3d_model_add_surface(m, kind, 256, seed, tint, metallic)
}

add_mesh_box :: proc(m: ^ve.R3D_Model, centre, half: [3]f32, mat: int, yaw: f32 = 0, tiling: f32 = 0.5) {
    mesh := ve.r3d_box_world_uv(centre, half, yaw, tiling)
    ve.r3d_model_add_mesh(m, "box", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

add_capsule :: proc(m: ^ve.R3D_Model, centre: [3]f32, radius, half_h: f32, mat: int, squash: [3]f32 = {1, 1, 1}) {
    mesh := ve.r3d_mesh_capsule(radius, half_h, 20, 6)
    for &v in mesh.vertices {
        v.pos = centre + v.pos * squash
        v.normal = linalg.normalize(v.normal / squash)
    }
    ve.r3d_model_add_mesh(m, "capsule", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

build_level :: proc(g: ^Game) {
    s := &g.sim
    m := &g.level
    ground := surface(m, .Ground, 11, {0.30, 0.25, 0.19})
    flag := surface(m, .Flagstones, 12, {0.36, 0.34, 0.31})
    rock := surface(m, .Rock, 13, {0.33, 0.31, 0.28})
    plaster := surface(m, .Plaster, 14, {0.50, 0.46, 0.40})
    masonry := surface(m, .Flagstones, 15, {0.38, 0.35, 0.31})
    yard := f32(GRID) * TILE
    add_mesh_box(m, {yard / 2, -0.5, yard / 2}, {90, 0.5, 90}, ground, 0, 0.25) // the land around
    add_mesh_box(m, {yard / 2, -0.47, yard / 2}, {yard / 2 + 0.6, 0.5, yard / 2 + 0.6}, flag, 0, 0.17) // the yard
    // a broken enclosure beyond the yard edges, gaps for the squads' approach
    for k in 0 ..< 9 {
        t := f32(k) * 4 + 0.5
        if k == 4 { continue }
        hgt := f32(2.2 + 1.4 * math.sin(f32(k) * 1.7) * math.sin(f32(k) * 0.9))
        add_mesh_box(m, {-1.4, hgt / 2, t + 1.5}, {0.5, hgt / 2, 1.6}, plaster)
        add_mesh_box(m, {yard + 1.4, (4 - hgt / 2) / 2, yard - t - 1.5}, {0.5, (4 - hgt / 2) / 2, 1.6}, plaster)
    }
    boxes := make([dynamic]Box, context.temp_allocator)
    level_boxes(s, &boxes)
    for bx in boxes {
        if bx.cover == .Half { continue } // drawn per object (they can break)
        c, h := (bx.lo + bx.hi) / 2, (bx.hi - bx.lo) / 2
        add_mesh_box(m, c, h, bx.cover == .Full ? masonry : rock, 0, 0.3)
        if bx.cover == .None { add_mesh_box(m, c + {0, h.y + 0.02, 0}, {h.x, 0.04, h.z}, flag, 0, 0.17) } // terrace paving
    }
    add_deck(g, m) // gi.odin: polished steel plates that show the live reflection probe
    g.level_gl = ve.gl3d_model_upload(m)
    // breakable cover: a crate and a low stone wall, one mesh each, placed per tile
    wood := surface(&g.crate, .Planks, 21, {0.34, 0.23, 0.14})
    add_mesh_box(&g.crate, {0, HALF_H / 2, 0}, {0.68, HALF_H / 2, 0.68}, wood, 0, 0.6)
    add_mesh_box(&g.crate, {0.25, HALF_H + 0.22, -0.1}, {0.32, 0.22, 0.32}, wood, 0.4, 0.6)
    g.crate_gl = ve.gl3d_model_upload(&g.crate)
    stone := surface(&g.wall, .Rock, 22, {0.36, 0.34, 0.31})
    add_mesh_box(&g.wall, {0, HALF_H / 2, 0}, {0.85, HALF_H / 2, 0.8}, stone, 0, 0.6)
    g.wall_gl = ve.gl3d_model_upload(&g.wall)
    rub := surface(&g.rubble, .Rock, 23, {0.32, 0.30, 0.28})
    for k in 0 ..< 4 {
        a := f32(k) * 1.6
        add_mesh_box(&g.rubble, {math.cos(a) * 0.45, 0.12, math.sin(a) * 0.45}, {0.3, 0.12 + 0.04 * f32(k % 2), 0.22}, rub, a)
    }
    g.rubble_gl = ve.gl3d_model_upload(&g.rubble)
    // blast scorch: a dark, rough, slightly raised patch of burnt grit
    soot := surface(&g.scorch, .Rock, 24, {0.14, 0.12, 0.10})
    char := surface(&g.scorch, .Rock, 25, {0.07, 0.06, 0.055})
    for k in 0 ..< 6 { // overlapping turned slabs: a rough round patch, darker at the heart
        a := f32(k) * math.PI / 6
        r := f32(k < 3 ? 0.95 : 0.55)
        add_mesh_box(&g.scorch, {math.cos(a * 3) * 0.12, 0.01 + f32(k) * 0.003, math.sin(a * 3) * 0.12}, {r, 0.01, r * 0.72}, k < 3 ? soot : char, a, 1)
    }
    g.scorch_gl = ve.gl3d_model_upload(&g.scorch)
    g.orig = make([]ve.Squad_Cover, len(s.b.m.obstacle))
    copy(g.orig, s.b.m.obstacle)
}

build_squads :: proc(g: ^Game) {
    tints := [TEAMS][3]f32{{0.16, 0.24, 0.42}, {0.45, 0.12, 0.10}}
    for t in 0 ..< TEAMS {
        m := &g.squad[t]
        cloth := surface(m, .Cloth, u32(31 + t), tints[t])
        plate := surface(m, .Rock, u32(41 + t), {0.40, 0.41, 0.43}, 0.85)
        skin := ve.r3d_default_material()
        skin.base_color = {0.62, 0.45, 0.36, 1}
        skin.roughness = 0.6
        append(&m.materials, skin)
        skin_i := len(m.materials) - 1
        dark := ve.r3d_default_material()
        dark.base_color = {0.07, 0.07, 0.08, 1}
        dark.metallic, dark.roughness = 0.8, 0.35
        append(&m.materials, dark)
        dark_i := len(m.materials) - 1
        add_capsule(m, {-0.13, 0.45, 0}, 0.11, 0.33, cloth)       // legs
        add_capsule(m, {0.13, 0.45, 0}, 0.11, 0.33, cloth)
        add_capsule(m, {0, 1.12, 0}, 0.26, 0.22, cloth, {1, 1, 0.75}) // torso
        add_mesh_box(m, {0, 1.18, 0.12}, {0.24, 0.24, 0.06}, plate, 0, 2) // breastplate
        add_capsule(m, {-0.34, 1.1, 0.08}, 0.08, 0.26, cloth)      // arms
        add_capsule(m, {0.34, 1.1, 0.08}, 0.08, 0.26, cloth)
        add_capsule(m, {0, 1.62, 0}, 0.13, 0.04, skin_i)           // head
        add_capsule(m, {0, 1.70, -0.01}, 0.145, 0.03, plate, {1, 0.8, 1}) // helmet
        add_mesh_box(m, {0.18, 1.12, 0.42}, {0.035, 0.05, 0.42}, dark_i) // long gun, held forward
        g.squad_gl[t] = ve.gl3d_model_upload(m)
    }
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("tactics3d: renderer init failed"); os.exit(1) }
    ok: bool
    if g.pbr, ok = ve.gl3d_pbr_init(); !ok { os.exit(1) }
    // a fixed quality in the render settings sets the cascade size; else the look tier (QUALITY or --tier)
    shadow_res := g.rs.quality == .Fixed ? ve.render_settings_shadow_res(g.rs) : ve.r3d_quality_settings(g.look_q).shadow_res
    if !ve.gl3d_env_init(&g.env, shadow_res) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    found: bool
    if g.look, found = ve.r3d_look_by_name(g.look_name); !found { fmt.eprintfln("tactics3d: unknown look %q (have %v)", g.look_name, ve.r3d_look_names()) }
    ve.gl3d_look_apply(g.r, &g.env, g.look, g.look_q)
    ve.ui_init(&g.ui)
    if ok, line := ve.input_action_map_load_text(&g.controls, CONTROLS); !ok {
        fmt.eprintln("tactics3d: bad CONTROLS line", line)
    }
    menu_setup(g, len(g.shot) == 0)
    g.out_w, g.out_h = e.config.width, e.config.height
    intro_ok := true
    if err := intro_load(&g.intro); len(err) > 0 { fmt.eprintln("tactics3d: intro:", err); intro_ok = false }
    if len(g.shot) == 0 {
        if intro_ok { intro_start(g) } else { menu_open(g, .Title) } // the title follows the intro
    } else if g.shot_menu >= 0 {
        menu_open(g, Page(g.shot_menu))
    }
    build_level(g)
    build_squads(g)
    gi_init(g, g.gi.on, g.gi.refl, ve.r3d_probe_settings(g.look_q))
    g.view = ve.r3d_squad_cam_make({f32(GRID) * TILE / 2, 0, f32(GRID) * TILE / 2}, math.to_radians(f32(35)), 21)
    g.cam = ve.R3D_Camera{near_z = 0.2, far_z = 600}
    g.sel, g.target = -1, -1
    pick_showcase(g)
    g.view.rig.focus = g.view.goal_focus // start there
    if len(g.shot) > 0 && g.shot_view == "action" && g.sel >= 0 && g.target >= 0 { action_view(g, g.sel, g.target, 1e9) }
    if len(g.shot) > 0 && g.shot_view == "deck" { deck_view(g) } // gi.odin: low across the steel deck
    if len(g.shot) > 0 && g.shot_intro >= 0 && intro_ok { intro_advance(g, g.shot_intro) }
    if len(g.shot) == 0 || g.show_quality { quality_init(g) } // shots keep the shipped look unless the readout is asked for
    if len(g.shot) == 0 { sound_init(e) } // audio.odin
}

// For shots and the first frame: the current team's unit with the best shot
// selected, that shot's target shown.
pick_showcase :: proc(g: ^Game) {
    b := &g.sim.b
    best := -1
    for u, i in b.units {
        if !u.alive || int(u.team) != b.turn.team { continue }
        if g.sel < 0 { g.sel = i }
        for t, ti in b.units {
            if !t.alive || t.team == u.team || !ve.squad_visible(b, u.tile, t.tile) { continue }
            h := ve.squad_hit_chance(&b.m, b.rules, u.aim, t.defense, u.tile, t.tile)
            if h.chance > best { best, g.sel, g.target = h.chance, i, ti }
        }
    }
    if g.sel >= 0 { focus(g, g.sel) }
}

focus :: proc(g: ^Game, unit: int) {
    p := tile_center(&g.sim, g.sim.b.units[unit].tile)
    if g.target >= 0 { p = linalg.lerp(p, tile_center(&g.sim, g.sim.b.units[g.target].tile), 0.35) }
    ve.r3d_squad_cam_focus(&g.view, p)
}

// Over the shooter's shoulder (from the tile it leans out to) at the target.
action_view :: proc(g: ^Game, shooter, target: int, seconds: f32) {
    b := &g.sim.b
    origin, _ := ve.squad_line_of_fire(&b.m, b.units[shooter].tile, b.units[target].tile, b.rules.sight)
    eye, chest := shot_ray(&g.sim, origin, b.units[target].tile)
    ve.r3d_squad_cam_action(&g.view, eye, chest, seconds)
}

// Floor height under the camera's goal (terraces lift the view).
floor_under :: proc(g: ^Game) -> f32 {
    t := world_to_tile(g.view.goal_focus)
    if !ve.tactics_in_map(&g.sim.b.m.grid, t) { return 0 }
    return f32(g.sim.b.m.height[ve.tactics_index(&g.sim.b.m.grid, t)]) * LEVEL_H
}

unit_matrix :: proc(g: ^Game, i: int) -> linalg.Matrix4f32 {
    b := &g.sim.b
    u := b.units[i]
    p := tile_center(&g.sim, u.tile)
    // face the nearest living enemy
    yaw := f32(u.team == 0 ? 0 : math.PI)
    best := f32(1e9)
    for t in b.units {
        if !t.alive || t.team == u.team { continue }
        d := ve.squad_dist(u.tile, t.tile)
        if d < best {
            best = d
            q := tile_center(&g.sim, t.tile) - p
            yaw = math.atan2(q.x, q.z)
        }
    }
    rot := ve.r3d_quat_axis_angle({0, 1, 0}, yaw)
    if !u.alive { // fallen: on its side
        rot = ve.r3d_quat_mul(rot, ve.r3d_quat_axis_angle({1, 0, 0}, -math.PI / 2))
        p.y += 0.25
    }
    return ve.r3d_trs_matrix(ve.R3D_Trs{t = p, r = rot, s = {1, 1, 1}})
}

draw_scene :: proc(g: ^Game, shadow: bool) {
    r := g.r
    draw :: proc(g: ^Game, m: ^ve.GL3D_Model, mat: linalg.Matrix4f32, shadow: bool) {
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, m, nil, mat) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, m, nil, mat) }
    }
    _ = r
    draw(g, &g.level_gl, linalg.MATRIX4F32_IDENTITY, shadow)
    m := &g.sim.b.m
    for c, i in g.orig {
        if c != .Half { continue }
        p := tile_center(&g.sim, ve.tactics_tile(&m.grid, i))
        tr := linalg.matrix4_translate_f32(p)
        if m.obstacle[i] == .Half {
            crate := (i * 7 + 3) % 3 != 0
            rot := linalg.matrix4_rotate_f32(f32(i % 4) * 0.13, {0, 1, 0})
            draw(g, crate ? &g.crate_gl : &g.wall_gl, tr * rot, shadow)
        } else {
            draw(g, &g.rubble_gl, tr, shadow)
        }
    }
    for u, i in g.sim.b.units { draw(g, &g.squad_gl[u.team], unit_matrix(g, i), shadow) }
    if !shadow {
        for e in g.sim.b.events {
            if e.kind == .Blast { draw(g, &g.scorch_gl, linalg.matrix4_translate_f32(tile_center(&g.sim, e.to)), false) }
        }
    }
}

tile_square :: proc(g: ^Game, p: [2]int, color: [4]f32, inset: f32 = 0.12) {
    c := tile_center(&g.sim, p) + {0, 0.06, 0}
    h := TILE / 2 - inset
    a, b2, c2, d := c + {-h, 0, -h}, c + {h, 0, -h}, c + {h, 0, h}, c + {-h, 0, h}
    ve.gl3d_debug_line(g.r, a, b2, color); ve.gl3d_debug_line(g.r, b2, c2, color)
    ve.gl3d_debug_line(g.r, c2, d, color); ve.gl3d_debug_line(g.r, d, a, color)
}

// Move range of the selected unit (blue: one AP, amber: dash), its cover
// against the target (shield bars on the tile edges), and the line of fire.
draw_overlays :: proc(g: ^Game) {
    b := &g.sim.b
    if g.sel < 0 || !b.units[g.sel].alive { return }
    u := b.units[g.sel]
    if u.ap > 0 && int(u.team) == b.turn.team {
        reach := ve.squad_reach(b, g.sel, context.temp_allocator)
        for c, i in reach.cost {
            if c <= 0 || !reach.can_stop[i] { continue }
            ap := ve.squad_move_ap(int(c), u.mobility)
            tile_square(g, ve.tactics_tile(&b.m.grid, i), ap == 1 ? [4]f32{0.35, 0.8, 1.6, 1} : [4]f32{1.6, 1.0, 0.25, 1})
        }
    }
    tile_square(g, u.tile, {0.95, 0.95, 0.95, 1}, 0.05)
    // cover around the selected unit: bars on sides with an object
    c := tile_center(&g.sim, u.tile)
    for d in ve.TACTICS_DIRS {
        cv := ve.squad_obstacle_at(&b.m, u.tile + d)
        if cv == .None { continue }
        h := f32(cv == .Full ? 1.8 : 0.9)
        e := c + {f32(d.x), 0, f32(d.y)} * (TILE / 2 - 0.1)
        side := [3]f32{f32(d.y), 0, f32(d.x)} * 0.7
        col := [4]f32{0.3, 0.8, 1.0, 1}
        ve.gl3d_debug_line(g.r, e - side + {0, h, 0}, e + side + {0, h, 0}, col)
        ve.gl3d_debug_line(g.r, e - side + {0, 0.1, 0}, e - side + {0, h, 0}, col)
        ve.gl3d_debug_line(g.r, e + side + {0, 0.1, 0}, e + side + {0, h, 0}, col)
    }
    if g.target >= 0 && b.units[g.target].alive {
        origin, ok := ve.squad_line_of_fire(&b.m, u.tile, b.units[g.target].tile, b.rules.sight)
        if ok {
            a, z := shot_ray(&g.sim, origin, b.units[g.target].tile)
            ve.gl3d_debug_line(g.r, a, z, {1.0, 0.3, 0.2, 1})
        }
        tile_square(g, b.units[g.target].tile, {1.0, 0.3, 0.2, 1}, 0.05)
    }
}

ink :: ve.UI_HUD_INK
shadow_c :: ve.UI_HUD_SHADOW

draw_hud :: proc(g: ^Game) {
    ui := &g.ui
    b := &g.sim.b
    sw, sh := f32(g.r.width), f32(g.r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    if g.intro.on { // the cinematic owns the screen: letterbox, fade, title
        intro_draw(g, ui, sw, sh, k)
        if g.show_quality { ve.r3d_quality_draw_readout(ui, &g.quality, 24 * k, 18 * k, 1.2 * k) }
        menu_draw(g, ui, {sw, sh}, 2.25 * k)
        g.r.ui_cmds = ve.ui_end(ui)
        return
    }
    hud := make([dynamic][4]f32, context.temp_allocator) // what the readout must keep clear of
    text_at :: proc(ui: ^ve.Ui, hud: ^[dynamic][4]f32, x, y: f32, s: string, col: ve.Ui_Color, scale: f32) {
        ve.ui_text_scaled(ui, x, y, s, col, scale, shadow_c)
        sz := ve.ui_text_size(ui, s, scale)
        append(hud, [4]f32{x, y, sz.x, sz.y})
    }
    text_at(ui, &hud, 24 * k, 18 * k, TITLE, ink, 2.6 * k)
    w := ve.squad_winner(b)
    status := w >= 0 ? fmt.tprintf("%s hold the yard", TEAM_NAMES[w]) : fmt.tprintf("Round %d  ·  %s' turn", b.turn.round, TEAM_NAMES[b.turn.team])
    text_at(ui, &hud, 24 * k, 54 * k, status, ink, 1.7 * k)
    // squads
    for t in 0 ..< TEAMS {
        x := t == 0 ? 24 * k : sw - 250 * k
        y := 92 * k
        text_at(ui, &hud, x, y, TEAM_NAMES[t], t == 0 ? ve.Ui_Color{150, 190, 255, 255} : ve.Ui_Color{255, 150, 130, 255}, 1.6 * k)
        for u, i in b.units {
            if int(u.team) != t { continue }
            y += 24 * k
            col := u.alive ? ink : ve.Ui_Color{140, 140, 140, 200}
            mark := i == g.sel ? ">" : " "
            line := u.alive ? fmt.tprintf("%s %-5s %2d/%d hp  %s%s%s", mark, u.name, u.hp, u.hp_max, strings.repeat("*", u.ap, context.temp_allocator), u.blasts > 0 ? "  G" : "", u.overwatch ? "  overwatch" : "") : fmt.tprintf("  %-5s down", u.name)
            text_at(ui, &hud, x, y, line, col, 1.35 * k)
        }
    }
    // the shot panel: every term of the hit chance
    if g.sel >= 0 && g.target >= 0 && b.units[g.sel].alive && b.units[g.target].alive {
        u, t := b.units[g.sel], b.units[g.target]
        origin, ok := ve.squad_line_of_fire(&b.m, u.tile, t.tile, b.rules.sight)
        px, py := sw - 360 * k, sh - 250 * k
        ve.ui_rect(ui, {px - 14 * k, py - 12 * k, 340 * k, 200 * k}, {12, 14, 18, 170})
        append(&hud, [4]f32{px - 14 * k, py - 12 * k, 340 * k, 200 * k})
        if ok {
            h := ve.squad_hit_chance(&b.m, b.rules, u.aim, t.defense, origin, t.tile)
            ve.ui_text_scaled(ui, px, py, fmt.tprintf("%s -> %s   %d%%", u.name, t.name, h.chance), ink, 2.0 * k, shadow_c)
            rows := [?]string{
                fmt.tprintf("aim            %+d", h.aim),
                fmt.tprintf("cover (%s)%s %+d", h.cover == .Full ? "full" : h.cover == .Half ? "half" : "none", h.cover == .None ? "   " : "", h.cover_mod),
                fmt.tprintf("height         %+d", h.height_mod),
                fmt.tprintf("range %.0f tiles  %+d", h.distance, h.range_mod),
                fmt.tprintf("crit %d%%%s", h.crit, h.flanked ? "  FLANKED" : ""),
            }
            for row, i in rows { ve.ui_text_scaled(ui, px, py + (36 + f32(i) * 24) * k, row, ink, 1.4 * k, shadow_c) }
        } else {
            ve.ui_text_scaled(ui, px, py, fmt.tprintf("%s: no line to %s", u.name, t.name), ink, 1.6 * k, shadow_c)
        }
    }
    // the last few events
    for line, i in g.log[max(0, len(g.log) - 5):] {
        text_at(ui, &hud, 24 * k, sh - (150 - f32(i) * 22) * k, line, {220, 222, 228, 235}, 1.3 * k)
    }
    keyname :: proc(g: ^Game, a: string) -> string { return ve.input_action_key_text(&g.controls, a) } // follows rebinding
    hint := fmt.tprintf("%s: select / move / shoot  ·  %s + %s grenade  ·  %s overwatch  ·  %s next  ·  %s end turn  ·  %s%s%s%s pan  ·  %s/%s turn 90°  ·  wheel zoom",
        keyname(g, "select"), keyname(g, "grenade"), keyname(g, "select"), keyname(g, "overwatch"), keyname(g, "next_unit"), keyname(g, "end_phase"),
        keyname(g, "pan_up"), keyname(g, "pan_left"), keyname(g, "pan_down"), keyname(g, "pan_right"), keyname(g, "turn_left"), keyname(g, "turn_right"))
    hs := ve.ui_text_size(ui, hint, 1.2 * k)
    text_at(ui, &hud, (sw - hs.x) / 2, sh - hs.y - 12 * k, hint, {200, 204, 212, 220}, 1.2 * k)
    if g.show_quality {
        x, y := readout_spot(g, ui, hud[:], sw, sh, k)
        ve.r3d_quality_draw_readout(ui, &g.quality, x, y, 1.2 * k)
    }
    intro_draw(g, ui, sw, sh, k) // the fade back in after the intro
    menu_draw(g, ui, {sw, sh}, 2.25 * k)
    g.r.ui_cmds = ve.ui_end(ui)
}

// Where the quality readout goes: the first of a few spots (under the Wardens'
// list, bottom right above the help line, top centre, under the Reavers' list)
// where its box stays on screen and clear of every HUD box. All in frame
// pixels, so it follows the window size and the render scale.
readout_spot :: proc(g: ^Game, ui: ^ve.Ui, hud: [][4]f32, sw, sh, k: f32) -> (f32, f32) {
    box := ve.r3d_quality_readout_rect(ui, &g.quality, 0, 0, 1.2 * k) // the box's offset from the text origin, and its size
    pad := 10 * k
    left_end, right_end, hint_top := f32(0), f32(0), sh
    for r in hud {
        if r.y < sh / 2 && r.x < sw / 2 { left_end = max(left_end, r.y + r.w) }
        if r.y < sh / 2 && r.x >= sw / 2 { right_end = max(right_end, r.y + r.w) }
        if r.y > sh - 40 * k { hint_top = min(hint_top, r.y) }
    }
    spots := [?][2]f32{
        {24 * k, left_end + pad - box.y},
        {sw - 24 * k - box.z - box.x, hint_top - pad - box.w - box.y},
        {(sw - box.z) / 2 - box.x, 18 * k - box.y},
        {sw - 24 * k - box.z - box.x, right_end + pad - box.y},
    }
    overlaps :: proc(a, b: [4]f32) -> bool { return a.x < b.x + b.z && b.x < a.x + a.z && a.y < b.y + b.w && b.y < a.y + a.w }
    for p in spots {
        r := [4]f32{p.x + box.x, p.y + box.y, box.z, box.w}
        if r.x < 0 || r.y < 0 || r.x + r.z > sw || r.y + r.w > sh { continue }
        clear := true
        for h in hud { if overlaps(r, {h.x - 4 * k, h.y - 4 * k, h.z + 8 * k, h.w + 8 * k}) { clear = false; break } }
        if clear { return p.x, p.y }
    }
    return spots[0].x, spots[0].y
}

// New battle events as log lines.
pull_log :: proc(g: ^Game) {
    b := &g.sim.b
    for ; g.seen_events < len(b.events); g.seen_events += 1 {
        e := b.events[g.seen_events]
        name :: proc(b: ^ve.Squad_Battle, i: int) -> string { return i >= 0 && i < len(b.units) ? b.units[i].name : "?" }
        line := ""
        #partial switch e.kind {
        case .Shot, .Reaction:
            line = fmt.aprintf("%s%s fires at %s (%d%%): %s", e.kind == .Reaction ? "Overwatch! " : "", name(b, e.unit), name(b, e.target), e.chance, e.hit ? (e.crit ? fmt.tprintf("CRIT %d", e.damage) : fmt.tprintf("hit %d", e.damage)) : "miss")
        case .Blast:
            line = fmt.aprintf("%s throws a grenade (%d damage)", name(b, e.unit), e.damage)
            g.blast_t, g.blast_at = 0.6, tile_center(&g.sim, e.to) + {0, 1, 0}
        case .Cover_Broken: line = fmt.aprintf("Cover at %v breaks", e.tile)
        case .Kill: line = fmt.aprintf("%s is down", name(b, e.target))
        case .Overwatch: line = fmt.aprintf("%s on overwatch", name(b, e.unit))
        }
        if len(line) > 0 { append(&g.log, line) }
    }
}

play_input :: proc(g: ^Game, dt: f32) {
    in_ := &g.e.input
    b := &g.sim.b
    pressed :: proc(g: ^Game, action: string) -> bool {
        return ve.input_action_pressed(&g.controls, &g.e.input, action)
    }
    pan := ve.input_axis_vector(&g.controls, in_, "camera_x", "camera_y")
    ve.r3d_squad_cam_pan(&g.view, pan, dt)
    if pressed(g, "turn_left") { ve.r3d_squad_cam_rotate(&g.view, -1) }
    if pressed(g, "turn_right") { ve.r3d_squad_cam_rotate(&g.view, 1) }
    if zoom := ve.input_axis_value(&g.controls, in_, "camera_zoom"); zoom != 0 { ve.r3d_squad_cam_zoom(&g.view, zoom) }
    sw, sh := f32(g.r.width), f32(g.r.height)
    wf := window_to_frame(g) // the mouse is in window pixels, the camera's frame may be smaller
    if p, ok := ve.r3d_pick_ground(&g.cam, f32(in_.mouse_x) * wf, f32(in_.mouse_y) * wf, sw, sh, &g.sim.world, COVER_MASK); ok {
        g.hover = world_to_tile(p)
    }
    if ve.squad_winner(b) >= 0 { return }
    if b.turn.team != 0 { // the Reavers' phase: one AI action every AI_DELAY seconds
        g.ai_t -= dt
        if g.ai_t > 0 { return }
        g.ai_t = AI_DELAY
        if g.view.action_t > 0 { return } // let the shot play out
        for i in 0 ..< len(b.units) {
            if int(b.units[i].team) != b.turn.team { continue }
            n := len(b.events)
            if ve.squad_ai_act(b, i) {
                g.sel = i
                focus(g, i)
                for e in b.events[n:] { if e.kind == .Shot { action_view(g, i, e.target, 1.4) } }
                return
            }
        }
        ve.squad_end_phase(b)
        g.sim.phases += 1
        check(&g.sim)
        return
    }
    // hovering an enemy shows the shot
    g.target = -1
    if ve.tactics_in_map(&b.m.grid, g.hover) {
        if o := b.m.grid.occupant[ve.tactics_index(&b.m.grid, g.hover)]; o >= 0 && b.units[o].team != 0 { g.target = o }
    }
    if pressed(g, "next_unit") {
        for k in 1 ..= len(b.units) {
            j := (max(g.sel, 0) + k) % len(b.units)
            if b.units[j].alive && b.units[j].team == 0 { g.sel, g.target = j, -1; focus(g, j); break }
        }
    }
    if g.sel >= 0 && pressed(g, "overwatch") { ve.squad_action_overwatch(b, g.sel) }
    if pressed(g, "grenade") { g.aim_blast = !g.aim_blast }
    if pressed(g, "end_phase") {
        ve.squad_end_phase(b)
        g.sim.phases += 1
        check(&g.sim)
        g.ai_t = AI_DELAY
        return
    }
    if g.aim_blast && g.sel >= 0 && pressed(g, "select") {
        ve.squad_action_blast(b, g.sel, g.hover)
        g.aim_blast = false
        check(&g.sim)
        return
    }
    if pressed(g, "select") && ve.tactics_in_map(&b.m.grid, g.hover) {
        o := b.m.grid.occupant[ve.tactics_index(&b.m.grid, g.hover)]
        switch {
        case o >= 0 && b.units[o].team == 0: g.sel = o
        case o >= 0 && g.sel >= 0:
            if ve.squad_can_shoot(b, g.sel, o) { action_view(g, g.sel, o, 1.4) }
            ve.squad_action_shoot(b, g.sel, o)
        case g.sel >= 0: ve.squad_action_move(b, g.sel, g.hover)
        }
        check(&g.sim)
    }
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    dt := f32(e.delta_time)
    menu_handled := len(g.shot) == 0 && !g.intro.on && menu_update(g)
    if len(g.shot) == 0 && !menu_handled && !g.intro.on { play_input(g, dt) }
    intro_step(g, dt)
    if len(g.shot) == 0 && ve.input_action_pressed(&g.controls, &e.input, "quality_readout") { g.show_quality = !g.show_quality }
    if len(g.shot) == 0 || g.show_quality { quality_step(g, dt) }
    pull_log(g)
    if len(g.shot) == 0 { sound_step(g, dt) } // audio.odin
    ve.r3d_squad_cam_update(&g.view, len(g.shot) > 0 ? 1 : dt, floor_under(g))
    ve.r3d_squad_cam_apply(&g.view, &g.cam)
    intro_camera(g) // while the intro plays it has the camera
    g.cam.near_z, g.cam.far_z = 0.2, 600
    r := g.r
    ve.gl3d_env_lights_clear(&g.env)
    if g.blast_t > 0 && len(g.shot) == 0 { // the flash of a blast
        ve.gl3d_env_light_add(&g.env, {position = g.blast_at, color = [3]f32{9, 5, 2} * g.blast_t, radius = 9})
        g.blast_t -= dt
    }
    ve.gl3d_env_update(r, &g.env, &g.cam)
    gi_frame(g) // gi.odin: the probe grid's update and upload
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        ve.scene_level_draw(&studio_level, g.r, &g.pbr, shadow = true)
        draw_scene(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    gi_capture(g) // gi.odin: a face of the live reflection probe
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
    draw_scene(g, false)
    if !g.intro.on { draw_overlays(g) }
    draw_hud(g)
    ve.gl3d_end_frame(r)
    g.frames += 1
    if len(g.shot) > 0 && g.bench > 0 && g.frames >= 60 { gi_bench_sample(g); gi_tier_cycle(g) } // after a warm-up
    if len(g.shot) > 0 && g.frames >= (g.bench > 0 ? 60 + g.bench : g.show_quality ? 200 : 90) { // let auto exposure settle (and the readout's window fill)
        save_ppm(g, g.shot)
        e.running = false
    }
}

save_ppm :: proc(g: ^Game, path: string) {
    r := g.r
    ow, oh := ve.gl3d_output_size(r) // the upscaled frame under a render scale
    w, h := int(ow), int(oh)
    pixels := make([]u8, w * h * 4, context.temp_allocator)
    if r.upscale.on { ve.gl3d_read_output(r, pixels) } else { ve.gl3d_read_screen(r, pixels) }
    sb := strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&sb, "P6\n%d %d\n255\n", w, h)
    for y in 0 ..< h {
        row := (h - 1 - y) * w
        for x in 0 ..< w {
            i := (row + x) * 4
            strings.write_byte(&sb, pixels[i]); strings.write_byte(&sb, pixels[i + 1]); strings.write_byte(&sb, pixels[i + 2])
        }
    }
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("tactics3d: cannot write", path) }
    fmt.printfln("TACTICS3D shot=%s", path)
    gi_report(g)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.ui_destroy(&g.ui)
    ve.input_action_map_destroy(&g.controls)
    for &m in ([]^ve.GL3D_Model{&g.level_gl, &g.crate_gl, &g.wall_gl, &g.rubble_gl, &g.scorch_gl, &g.squad_gl[0], &g.squad_gl[1]}) { ve.gl3d_model_destroy(m) }
    for &m in ([]^ve.R3D_Model{&g.level, &g.crate, &g.wall, &g.rubble, &g.scorch, &g.squad[0], &g.squad[1]}) { ve.r3d_model_destroy(m) }
    gi_destroy(g)
    ve.scene_level_destroy(&studio_level)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
    ve.r3d_seq_destroy(&g.intro.seq)
}

game_handle_event :: proc(e: ^ve.Engine, event: ^SDL.Event) -> bool {
    g := cast(^Game)e.user_data
    if event.type == .WINDOWEVENT && event.window.event == .RESIZED && g.r != nil {
        w, h := event.window.data1, event.window.data2
        if w > 0 && h > 0 {
            g.out_w, g.out_h = w, h
            if len(g.shot) == 0 { quality_apply(g) } else { ve.gl3d_resize(g.r, w, h) } // the tier's render scale of the new size
        }
    }
    if event.type == .WINDOWEVENT { // minimised or hidden: frame times mean nothing to the governor
        #partial switch event.window.event {
        case .MINIMIZED, .HIDDEN: ve.r3d_quality_auto_set_hidden(&g.quality, true)
        case .RESTORED, .SHOWN, .MAXIMIZED: ve.r3d_quality_auto_set_hidden(&g.quality, false)
        }
    }
    return true
}
