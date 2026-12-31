package rts_skirmish

// Window and drawing (gl3d: PBR surfaces generated in code, cascaded shadows,
// sky and grade from a look). The map is drawn a cell at a time, instanced:
// what the blue team sees now in full colour, explored ground dimmed, the
// unexplored dark; red units only where blue sees them. Overlays: selection
// rings, the last order, unit health; the HUD, minimap, menus and result.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

LOOK :: "neutral_day"
QUALITY :: ve.R3D_Quality.Medium

Tile :: enum u8 { Ground, Water, Bridge, Rock }

TEAM_TINT := [2][3]f32{{0.16, 0.36, 0.85}, {0.80, 0.18, 0.12}}
TEAM_UI := [2]ve.Ui_Color{{120, 170, 255, 255}, {255, 120, 100, 255}}

Game :: struct {
    e:      ^ve.Engine,
    r:      ^ve.GL3D_Renderer,
    pbr:    ve.GL3D_Pbr,
    env:    ve.GL3D_Env,
    look:   ve.R3D_Look,
    ui:     ve.Ui,
    s:      Session,
    seed:   u64,
    tiles:  [Tile][4]ve.R3D_Model, // lit, dim, lit (second shade), dim (second shade)
    tiles_gl: [Tile][4]ve.GL3D_Model,
    dark:   ve.R3D_Model, // unexplored ground
    dark_gl: ve.GL3D_Model,
    units:  [2][Kind]ve.R3D_Model,
    units_gl: [2][Kind]ve.GL3D_Model,
    hq:     [2]ve.R3D_Model,
    hq_gl:  [2]ve.GL3D_Model,
    inst:   [dynamic]linalg.Matrix4f32,
    shot:   string,
    shot_menu: int,
    shot_result: ve.Game_Outcome,
    frames: int,
    time:   f32,
    rs:     ve.Render_Settings, // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
    gfx:    ve.Scene_Gfx,       // probe GI over the map, the live reflection probe, auto quality
    gfx_round: int,             // the round (map) gfx was built for (-1: none)
    look_tier: ve.R3D_Quality_Tier, // the tier the look was last applied at
}

shot_formations: bool // --formations: the gameplay shot shows a group move into formation

run_window :: proc(width, height: i32, seed: u64, shot: string, shot_menu: int, shot_result: ve.Game_Outcome) -> bool {
    g := new(Game)
    defer free(g)
    g.seed, g.shot, g.shot_menu, g.shot_result = seed, shot, shot_menu, shot_result
    g.rs = ve.render_settings_load_args(os.args)
    g.gfx_round = -1
    e := ve.engine_init(ve.EngineConfig{title = TITLE, width = width, height = height, target_fps = 120, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "rts_skirmish"})
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, update = proc(e: ^ve.Engine, dt: f64) {}, render = game_render, shutdown = game_shutdown, handle_event = game_handle_event}
    ve.engine_run(e)
    return true
}

material :: proc(m: ^ve.R3D_Model, color: [3]f32, rough: f32, metal: f32 = 0) -> int {
    mt := ve.r3d_default_material()
    mt.base_color = {color.r, color.g, color.b, 1}
    mt.roughness, mt.metallic = rough, metal
    append(&m.materials, mt)
    return len(m.materials) - 1
}

add_box :: proc(m: ^ve.R3D_Model, centre, half: [3]f32, mat: int, yaw: f32 = 0) {
    mesh := ve.r3d_box_world_uv(centre, half, yaw, 1)
    ve.r3d_model_add_mesh(m, "box", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

add_capsule :: proc(m: ^ve.R3D_Model, centre: [3]f32, radius, half_h: f32, mat: int) {
    mesh := ve.r3d_mesh_capsule(radius, half_h, 16, 6)
    for &v in mesh.vertices { v.pos += centre }
    ve.r3d_model_add_mesh(m, "capsule", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

// One map cell of a kind, lit or dimmed (fog: explored, not seen now).
build_tile :: proc(m: ^ve.R3D_Model, t: Tile, dim, alt: bool) {
    k := f32(dim ? 0.38 : 1)
    switch t {
    case .Ground:
        grass := alt ? [3]f32{0.25, 0.36, 0.15} : [3]f32{0.28, 0.40, 0.17} // two shades, picked per cell
        mat := material(m, grass * k, 0.92)
        add_box(m, {0, -0.05, 0}, {0.5, 0.05, 0.5}, mat)
    case .Water:
        mat := material(m, [3]f32{0.10, 0.24, 0.42} * k, 0.08)
        add_box(m, {0, -0.32, 0}, {0.5, 0.05, 0.5}, mat)
        bank := ve.r3d_model_add_surface(m, .Rock, 256, 5, [3]f32{0.45, 0.42, 0.38} * k)
        add_box(m, {0, -0.45, 0}, {0.5, 0.08, 0.5}, bank)
    case .Bridge:
        mat := ve.r3d_model_add_surface(m, .Planks, 256, 7, [3]f32{0.75, 0.58, 0.40} * k)
        add_box(m, {0, 0.04, 0}, {0.5, 0.06, 0.5}, mat)
        water := material(m, [3]f32{0.10, 0.24, 0.42} * k, 0.08)
        add_box(m, {0, -0.32, 0}, {0.5, 0.05, 0.5}, water)
    case .Rock:
        mat := ve.r3d_model_add_surface(m, .Rock, 256, 3, [3]f32{0.72, 0.68, 0.62} * k)
        add_box(m, {0, 0.6, 0}, {0.5, 0.65, 0.5}, mat)
    }
}

build_unit :: proc(m: ^ve.R3D_Model, team: int, kind: Kind) {
    body := material(m, TEAM_TINT[team], 0.55)
    skin := material(m, {0.75, 0.6, 0.48}, 0.7)
    dark := material(m, {0.12, 0.1, 0.09}, 0.6)
    switch kind {
    case .Soldier:
        add_capsule(m, {0, 0.55, 0}, 0.28, 0.25, body)
        add_capsule(m, {0, 1.12, 0}, 0.15, 0, skin)
        add_box(m, {0.32, 0.65, 0.08}, {0.05, 0.3, 0.05}, dark) // blade
        add_box(m, {-0.3, 0.6, 0}, {0.04, 0.24, 0.2}, body)     // shield
    case .Archer:
        add_capsule(m, {0, 0.55, 0}, 0.22, 0.28, body)
        add_capsule(m, {0, 1.12, 0}, 0.14, 0, skin)
        add_box(m, {0.28, 0.7, 0}, {0.03, 0.42, 0.03}, dark) // bow
    }
}

build_hq :: proc(m: ^ve.R3D_Model, team: int) {
    stone := ve.r3d_model_add_surface(m, .Flagstones, 256, u32(17 + team), {0.70, 0.67, 0.62})
    roof := material(m, TEAM_TINT[team], 0.5)
    wood := ve.r3d_model_add_surface(m, .Planks, 256, 9, {0.6, 0.45, 0.3})
    add_box(m, {0, 0.9, 0}, {1.4, 0.9, 1.4}, stone)
    add_box(m, {0, 1.95, 0}, {1.55, 0.15, 1.55}, roof)
    add_box(m, {0, 2.8, 0}, {0.55, 0.8, 0.55}, stone)
    add_box(m, {0, 3.7, 0}, {0.7, 0.12, 0.7}, roof)
    add_box(m, {0, 4.4, 0}, {0.04, 0.6, 0.04}, wood)
    add_box(m, {0.3, 4.75, 0}, {0.28, 0.16, 0.02}, roof) // banner
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("rts_skirmish", "renderer init failed"); os.exit(1) }
    ok: bool
    if g.pbr, ok = ve.gl3d_pbr_init(); !ok { os.exit(1) }
    if !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.look, _ = ve.r3d_look_by_name(LOOK)
    ve.ui_init(&g.ui)
    for t in Tile {
        for d in 0 ..< 4 {
            build_tile(&g.tiles[t][d], t, d % 2 == 1, d >= 2)
            g.tiles_gl[t][d] = ve.gl3d_model_upload(&g.tiles[t][d])
            ve.gl3d_model_enable_instancing(&g.pbr, &g.tiles_gl[t][d]) // drawn a cell at a time, instanced
        }
    }
    material(&g.dark, {0.025, 0.028, 0.035}, 0.95)
    add_box(&g.dark, {0, -0.05, 0}, {0.5, 0.05, 0.5}, 0)
    g.dark_gl = ve.gl3d_model_upload(&g.dark)
    ve.gl3d_model_enable_instancing(&g.pbr, &g.dark_gl)
    for team in 0 ..< 2 {
        for k in Kind {
            build_unit(&g.units[team][k], team, k)
            g.units_gl[team][k] = ve.gl3d_model_upload(&g.units[team][k])
        }
        build_hq(&g.hq[team], team)
        g.hq_gl[team] = ve.gl3d_model_upload(&g.hq[team])
    }
    s := &g.s
    shooting := len(g.shot) > 0
    if !shooting { s.window = e.window }
    data_dir := shooting ? "" : ve.game_data_dir("voidengine", "rts_skirmish") // shots never create the player's folder
    session_init(s, g.seed, {f32(e.config.width), f32(e.config.height)}, data_dir, !shooting)
    if !shooting {
        sound_init(g) // audio.odin
        return
    }
    shot_prepare(g)
}

// Shots: the scripted good player some way into a round (and to its end for
// --result), then the requested page.
shot_prepare :: proc(g: ^Game) {
    s := &g.s
    if g.shot_menu == int(ve.Game_Menu_Page.Title) { return } // the title over the map, as a player first sees it
    ve.game_menu_close(&s.menu)
    session_start(s)
    input: ve.InputState
    ps: Pilot_State
    pilot := g.shot_result == .Lose ? Pilot.Bad : Pilot.Good
    frames := g.shot_result != .None ? 60 * 60 * 12 : 60 * 95
    for _ in 0 ..< frames {
        ve.input_script_frame(&input)
        pilot_frame(s, &input, pilot, &ps)
        session_frame(s, &input, 1.0 / 60)
        if s.result.open { break }
    }
    if g.shot_result != .None && !s.result.open { // the round ran long: show the asked outcome
        s.world.winner = g.shot_result == .Win ? 0 : g.shot_result == .Lose ? 1 : 2
        ve.game_flow_finish(&s.flow, g.shot_result)
        result_open(s)
    }
    if g.shot_result == .None {
        // a calm, readable gameplay view: the army selected, camera over the front
        clear(&s.view.selected)
        for u in s.world.units { if u.team == 0 { append(&s.view.selected, u.id) } }
        sum: [2]f32
        n := 0
        for u, i in s.world.units { if u.team == 0 { sum += s.world.crowd.agents[i].pos; n += 1 } }
        if n > 0 { s.view.rig.focus = {sum.x / f32(n) + 4, 0, sum.y / f32(n)} }
        s.view.rig.yaw = math.to_radians(f32(-12))
        view_camera(&s.view)
        s.view.marker, s.view.marker_t, s.view.marker_attack = center(s.world.teams[1].base), 0.9, true
        if shot_formations && n > 1 { // a group move: the army forms up at a point ahead, slots ringed
            mid := sum / f32(n)
            // the most open ground among a few points ahead and to the sides
            point, best := mid + [2]f32{9, 0}, -1
            for off in ([][2]f32{{9, 0}, {7, 6}, {7, -6}, {0, 8}, {0, -8}, {-7, 0}}) {
                q := mid + off
                open := 0
                for dy in -3 ..= 3 {
                    for dx in -3 ..= 3 {
                        c := [2]int{int(q.x) + dx, int(q.y) + dy}
                        if c.x >= 0 && c.y >= 0 && c.x < W && c.y < H && ve.nav_cost(&s.world.nav, c) != ve.NAV_BLOCKED { open += 1 }
                    }
                }
                if open > best { point, best = q, open }
            }
            give_order(&s.world, s.view.selected[:], Cmd{kind = .Move, point = point})
            for _ in 0 ..< 60 * 4 {
                ve.input_script_frame(&input)
                session_frame(s, &input, 1.0 / 60)
            }
            s.view.rig.focus = {point.x - 2, 0, point.y}
            view_camera(&s.view)
            s.view.marker, s.view.marker_t, s.view.marker_attack = point, 1.0, false
        }
    }
    if g.shot_menu >= 0 {
        if s.result.open { ve.game_result_close(&s.result) }
        ve.game_menu_open(&s.menu, ve.Game_Menu_Page(g.shot_menu))
    }
}

// Probe GI over the map's tiles (the lit shades: GI ignores the fog) and the
// two HQs, the live reflection probe over the river's bridge; rebuilt for
// each round's map. The look at the start tier.
gfx_build :: proc(g: ^Game) {
    s := &g.s
    w := &s.world
    ve.scene_gfx_destroy(&g.gfx)
    ve.scene_gfx_init(&g.gfx, g.rs, &g.env, {0, -0.25, 0}, {W, 4, H}, len(g.shot) > 0, 2, {W / 2, 1.5, H / 2})
    for y in 0 ..< H {
        for x in 0 ..< W {
            t := tile_of(w, x, y)
            d := t == .Ground && cell_hash(x + 7, y * 3) > 0.5 ? 2 : 0
            ve.scene_gfx_add_model(&g.gfx, &g.tiles[t][d], cell_matrix(x, y, t == .Rock ? 0.7 + 0.6 * cell_hash(x, y) : 1))
        }
    }
    for t, ti in w.teams {
        c := center(t.base)
        ve.scene_gfx_add_model(&g.gfx, &g.hq[ti], linalg.matrix4_translate_f32({c.x, 0, c.y}))
    }
    ve.scene_level_add_gi(&studio_level, &g.gfx)
    ve.scene_gfx_build(&g.gfx)
    g.gfx_round = s.flow.rounds
    g.look_tier = ve.scene_gfx_tier(&g.gfx)
    ve.scene_gfx_look(&g.gfx, g.r, &g.env, g.look)
}

// The live reflection probe's face: the map and the units from the probe.
draw_probe :: proc(user: rawptr) {
    g := cast(^Game)user
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
    draw_map(g, false)
    draw_things(g, false)
}

cell_matrix :: proc(x, y: int, sy: f32 = 1) -> linalg.Matrix4f32 {
    return linalg.matrix4_translate_f32({f32(x) + 0.5, 0, f32(y) + 0.5}) * linalg.matrix4_scale_f32({1, sy, 1})
}

tile_of :: proc(w: ^World, x, y: int) -> Tile {
    if w.opaque[y * W + x] && !w.built[y * W + x] { return .Rock }
    if is_river(x, y) { return is_bridge_row(y) ? .Bridge : .Water }
    return .Ground
}

cell_hash :: proc(x, y: int) -> f32 {
    h := u32(x) * 73856093 ~ u32(y) * 19349663
    h = (h ~ (h >> 13)) * 1274126177
    return f32(h & 0xffff) / 65535
}

draw_map :: proc(g: ^Game, shadow: bool) {
    w := &g.s.world
    fog := &w.teams[0].fog
    draw_list :: proc(g: ^Game, m: ^ve.GL3D_Model, shadow: bool) {
        if shadow { ve.gl3d_pbr_draw_model_shadow_instanced(&g.pbr, m, nil, g.inst[:]) } else { ve.gl3d_pbr_draw_model_instanced(g.r, &g.pbr, m, nil, g.inst[:]) }
    }
    for t in Tile {
        for d in 0 ..< 4 {
            if shadow && (t != .Rock || d % 2 == 1) { continue } // only standing rock casts
            if d >= 2 && t != .Ground { continue }               // one shade off the grass
            clear(&g.inst)
            for y in 0 ..< H {
                for x in 0 ..< W {
                    st := fog_state(g, x, y)
                    if st == .Unexplored || tile_of(w, x, y) != t { continue }
                    if (st == .Explored) != (d % 2 == 1) { continue }
                    if t == .Ground && (cell_hash(x + 7, y * 3) > 0.5) != (d >= 2) { continue }
                    append(&g.inst, cell_matrix(x, y, t == .Rock ? 0.7 + 0.6 * cell_hash(x, y) : 1))
                }
            }
            draw_list(g, &g.tiles_gl[t][d], shadow)
        }
    }
    if shadow { return }
    clear(&g.inst)
    for y in 0 ..< H { for x in 0 ..< W { if fog_state(g, x, y) == .Unexplored { append(&g.inst, cell_matrix(x, y)) } } }
    draw_list(g, &g.dark_gl, false)
}

// The blue team's fog; behind the title the whole map is shown.
fog_state :: proc(g: ^Game, x, y: int) -> ve.Fog_State {
    if g.s.flow.state == .Title { return .Visible }
    return ve.fog_at(&g.s.world.teams[0].fog, x, y)
}

// Red units are drawn only where blue sees them (all of them behind the title).
shown :: proc(g: ^Game, team: u8, p: [2]f32) -> bool { return team == 0 || g.s.flow.state == .Title || team_sees(&g.s.world, 0, p) }

hq_known :: proc(w: ^World, team: int) -> bool {
    return team == 0 || ve.fog_at(&w.teams[0].fog, w.teams[team].base.x, w.teams[team].base.y) != .Unexplored
}

draw_things :: proc(g: ^Game, shadow: bool) {
    s := &g.s
    w := &s.world
    draw :: proc(g: ^Game, m: ^ve.GL3D_Model, mat: linalg.Matrix4f32, shadow: bool) {
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, m, nil, mat) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, m, nil, mat) }
    }
    for t, ti in w.teams {
        if (!hq_known(w, ti) && s.flow.state != .Title) || t.base_hp <= 0 { continue }
        c := center(t.base)
        tilt := t.base_hp < BASE_HP / 3 ? f32(0.08) : 0 // a battered HQ leans
        draw(g, &g.hq_gl[ti], linalg.matrix4_translate_f32({c.x, 0, c.y}) * linalg.matrix4_rotate_f32(tilt, {1, 0, 0}), shadow)
    }
    for u, i in w.units {
        p := unit_pos(s, i)
        if !shown(g, u.team, p) { continue }
        a := w.crowd.agents[i]
        face := a.vel
        if u.target >= 0 && int(u.target) < len(w.units) { face = w.crowd.agents[u.target].pos - a.pos }
        if face == {} { face = {u.team == 0 ? 1 : -1, 0} }
        yaw := math.atan2(face.x, face.y)
        bob := linalg.length(a.vel) > 0.2 ? math.abs(math.sin(g.time * 9 + f32(u.id))) * 0.06 : 0
        mat := linalg.matrix4_translate_f32({p.x, bob, p.y}) * linalg.matrix4_rotate_f32(yaw - math.PI / 2, {0, 1, 0})
        draw(g, &g.units_gl[u.team][u.kind], mat, shadow)
    }
}

ring :: proc(r: ^ve.GL3D_Renderer, c: [2]f32, radius: f32, col: [4]f32, y: f32 = 0.06) {
    N :: 20
    for i in 0 ..< N {
        a0 := f32(i) / N * math.TAU
        a1 := f32(i + 1) / N * math.TAU
        ve.gl3d_debug_line(r, {c.x + math.cos(a0) * radius, y, c.y + math.sin(a0) * radius}, {c.x + math.cos(a1) * radius, y, c.y + math.sin(a1) * radius}, col)
    }
}

draw_overlays :: proc(g: ^Game) {
    s := &g.s
    w := &s.world
    for id in s.view.selected {
        i := unit_index(w, id)
        if i < 0 { continue }
        ring(g.r, unit_pos(s, i), 0.55, {0.4, 1.6, 0.5, 1})
        if c := w.units[i].cmd; c.kind == .Move && c.in_formation { // the unit's formation slot
            ring(g.r, c.slot, 0.22, {0.5, 1.3, 1.8, 1}, 0.05)
        }
    }
    v := &s.view
    if v.marker_t > 0 {
        k := v.marker_t / 1.2
        col := v.marker_attack ? [4]f32{1.8, 0.4, 0.3, 1} : [4]f32{0.5, 1.6, 0.6, 1}
        ring(g.r, v.marker, 0.3 + (1 - k) * 0.9, col, 0.08)
        if v.marker_attack { ring(g.r, v.marker, 2.6, col, 0.1) }
    }
}

// --- HUD --------------------------------------------------------------------

ink :: ve.UI_HUD_INK
shadow_c :: ve.UI_HUD_SHADOW

// The minimap: the engine minimap widget over the tile grid (c px a tile,
// north-up), terrain in the colours of team 0's fog, known HQs, the units
// team 0 sees and the camera focus.
draw_minimap :: proc(g: ^Game, ui: ^ve.Ui, x0, y0, c: f32) {
    w := &g.s.world
    m := ve.minimap_make({x0, y0, W * c, H * c})
    m.zoom, m.center = c, {W / 2.0, H / 2.0}
    m.background, m.border, m.border_px = {}, {10, 12, 16, 220}, 3
    ve.minimap_begin(ui, &m)
    tile_colour :: proc(user: rawptr, x, y: int) -> ve.Ui_Color {
        w := (^World)(user)
        col: ve.Ui_Color
        st := ve.fog_at(&w.teams[0].fog, x, y)
        switch {
        case st == .Unexplored: return {14, 16, 20, 255}
        case w.opaque[y * W + x]: col = {118, 112, 104, 255}
        case is_river(x, y) && !is_bridge_row(y): col = {40, 80, 140, 255}
        case is_river(x, y): col = {130, 100, 70, 255}
        case: col = {70, 100, 54, 255}
        }
        if st == .Explored { col = {col.r / 2, col.g / 2, col.b / 2, 255} }
        return col
    }
    ve.minimap_grid(ui, &m, W, H, 1, {0, 0}, tile_colour, w)
    for t, ti in w.teams {
        if !hq_known(w, ti) || t.base_hp <= 0 { continue }
        ve.minimap_marker(ui, &m, {f32(t.base.x) + 0.5, f32(t.base.y) + 0.5}, .Square, TEAM_UI[ti], 3 * c)
    }
    for u, i in w.units {
        p := w.crowd.agents[i].pos
        if u.team == 1 && !team_sees(w, 0, p) { continue }
        ve.minimap_marker(ui, &m, p, .Square, TEAM_UI[u.team], 3)
    }
    f := g.s.view.rig.focus
    ve.minimap_marker(ui, &m, {f.x, f.z}, .Cross, {255, 255, 255, 220}, 12)
    ve.minimap_end(ui, &m)
}

draw_hud :: proc(g: ^Game) {
    s := &g.s
    w := &s.world
    ui := &g.ui
    sw, sh := f32(g.r.width), f32(g.r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    playing := s.flow.state != .Title
    if playing {
        // HQs
        names := [2]string{"Blue HQ (you)", "Red HQ"}
        for ti in 0 ..< 2 {
            bw := 260 * k
            x := ti == 0 ? 24 * k : sw - bw - 24 * k
            ve.ui_text_scaled(ui, x, 16 * k, names[ti], TEAM_UI[ti], 1.4 * k, shadow_c)
            st := ve.UI_BAR_HEALTH
            if ti == 0 { st.fill = {60, 130, 240, 255} }
            if hq_known(w, ti) {
                ve.ui_bar(ui, {x, 38 * k, bw, 14 * k}, f32(max(w.teams[ti].base_hp, 0)) / BASE_HP, 0, st)
            } else {
                ve.ui_text_scaled(ui, x, 38 * k, "not scouted yet", {190, 190, 196, 220}, 1.1 * k, shadow_c)
            }
            units := fmt.tprintf("units %d   kills %d", team_units(w, ti), w.teams[ti].kills)
            if ti == 1 {
                seen := 0
                for u, i in w.units { if u.team == 1 && team_sees(w, 0, w.crowd.agents[i].pos) { seen += 1 } }
                units = fmt.tprintf("seen %d   kills %d", seen, w.teams[ti].kills)
            }
            ve.ui_text_scaled(ui, x, 58 * k, units, ink, 1.2 * k, shadow_c)
        }
        left := max(TIME_CAP - w.t, 0)
        clock := fmt.tprintf("%d:%02d", int(left) / 60, int(left) % 60)
        cs := ve.ui_text_size(ui, clock, 2 * k)
        ve.ui_text_scaled(ui, (sw - cs.x) / 2, 14 * k, clock, ink, 2 * k, shadow_c)
        sub := "destroy the red HQ"
        ss := ve.ui_text_size(ui, sub, 1.1 * k)
        ve.ui_text_scaled(ui, (sw - ss.x) / 2, 14 * k + cs.y + 2 * k, sub, {210, 214, 222, 230}, 1.1 * k, shadow_c)
        // selection
        nk: [Kind]int
        for id in s.view.selected { if i := unit_index(w, id); i >= 0 { nk[w.units[i].kind] += 1 } }
        sel := len(s.view.selected) == 0 ? "nothing selected" : fmt.tprintf("selected %d: %d soldiers, %d archers", len(s.view.selected), nk[.Soldier], nk[.Archer])
        ve.ui_text_scaled(ui, 24 * k, sh - 76 * k, sel, ink, 1.4 * k, shadow_c)
        // unit health over damaged or selected units
        for u, i in w.units {
            p := unit_pos(s, i)
            if u.team == 1 && !team_sees(w, 0, p) { continue }
            if u.hp >= KIND[u.kind].hp || (u.hit_t > 2.5 && !is_selected(&s.view, u.id)) { continue } // damaged units only
            sc, ok := screen_of(&s.view, p, 1.6)
            if !ok { continue }
            bw := 28 * k
            st := ve.UI_BAR_HEALTH
            st.border_px = 1
            if u.team == 0 { st.fill = {80, 220, 110, 255} }
            ve.ui_bar(ui, {sc.x - bw / 2, sc.y - 6 * k, bw, 5 * k}, f32(u.hp) / f32(KIND[u.kind].hp), 0, st)
        }
        // the box being dragged, the pad cursor
        v := &s.view
        if v.dragging && linalg.length(v.pointer - v.drag_from) >= CLICK_PX {
            a, b := v.drag_from, v.pointer
            lo, hi := [2]f32{min(a.x, b.x), min(a.y, b.y)}, [2]f32{max(a.x, b.x), max(a.y, b.y)}
            col := ve.Ui_Color{120, 255, 140, 230}
            ve.ui_rect(ui, {lo.x, lo.y, hi.x - lo.x, hi.y - lo.y}, {120, 255, 140, 40})
            ve.ui_rect(ui, {lo.x, lo.y, hi.x - lo.x, 2}, col); ve.ui_rect(ui, {lo.x, hi.y - 2, hi.x - lo.x, 2}, col)
            ve.ui_rect(ui, {lo.x, lo.y, 2, hi.y - lo.y}, col); ve.ui_rect(ui, {hi.x - 2, lo.y, 2, hi.y - lo.y}, col)
        }
        if v.pad_cursor {
            p := v.pointer
            ve.ui_rect(ui, {p.x - 10 * k, p.y - 1, 20 * k, 2}, {255, 255, 255, 230})
            ve.ui_rect(ui, {p.x - 1, p.y - 10 * k, 2, 20 * k}, {255, 255, 255, 230})
        }
        draw_minimap(g, ui, sw - (W * 3.2 + 24) * k, sh - (H * 3.2 + 52) * k, 3.2 * k)
        key :: proc(g: ^Game, a: string) -> string { return ve.input_action_key_text(&g.s.controls, a) } // follows rebinding
        hint := fmt.tprintf("%s select / drag a box  ·  %s move / attack  ·  %s all  ·  %s%s%s%s pan  ·  %s/%s turn  ·  wheel zoom  ·  %s home  ·  %s pause",
            key(g, "select"), key(g, "order"), key(g, "select_all"), key(g, "pan_up"), key(g, "pan_left"), key(g, "pan_down"), key(g, "pan_right"),
            key(g, "turn_left"), key(g, "turn_right"), key(g, "home"), key(g, "pause"))
        hs := ve.ui_text_size(ui, hint, 1.1 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 12 * k, hint, {200, 204, 212, 220}, 1.1 * k, shadow_c)
    }
    if s.flow.state == .Title && s.online != nil && ve.game_menu_page(&s.menu) == .Title {
        line := "Online in lockstep on 127.0.0.1: your orders and a bot peer's (red) travel as 100 ms turns"
        ls := ve.ui_text_size(ui, line, 1.3 * k)
        ve.ui_text_scaled(ui, (sw - ls.x) / 2, sh * 0.2, line, {225, 230, 238, 255}, 1.3 * k, shadow_c)
    }
    // the lockstep panel (online: --net-stats or F3): turn, delay, latency, stalls, the desync report
    if playing && s.online != nil && net_stats_on { ve.lockstep_overlay_draw(ui, rts_online_overlay(s.online), 24 * k, 70 * k, k, "Lockstep (peer 0, host)") }
    ve.game_result_draw(&s.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&s.menu, ui, {sw, sh}, 2.25 * k)
    g.r.ui_cmds = ve.ui_end(ui)
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    dt := min(f32(e.delta_time), 0.1)
    s := &g.s
    shooting := len(g.shot) > 0
    if !shooting {
        events := session_frame(s, &e.input, dt)
        sound_step(g, events, dt) // audio.odin
        if s.quit { e.running = false }
    }
    g.time += dt
    g.s.view.size = {f32(g.r.width), f32(g.r.height)}
    cam := s.view.cam
    if s.flow.state == .Title { // behind the title: the whole map, turning slowly
        rig := ve.r3d_rts_rig_default()
        rig.focus = {W / 2, 0, H / 2 + 3}
        rig.height, rig.pitch = 62, math.to_radians(f32(52))
        rig.yaw = math.to_radians(f32(-8)) + g.time * 0.02
        cam = ve.R3D_Camera{near_z = 0.5, far_z = 600}
        ve.r3d_rts_rig_apply(&rig, &cam)
    }
    r := g.r
    if g.gfx_round != s.flow.rounds { gfx_build(g) } // a new round makes a new map
    ve.gl3d_env_lights_clear(&g.env)
    ve.gl3d_env_update(r, &g.env, &cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, cam.position, shooting ? 1.0 / 60 : dt)
    if t := ve.scene_gfx_tier(&g.gfx); t != g.look_tier { g.look_tier = t; ve.scene_gfx_look(&g.gfx, r, &g.env, g.look) } // a tier change
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        ve.scene_level_draw(&studio_level, g.r, &g.pbr, shadow = true)
        draw_map(g, true)
        draw_things(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    ve.scene_gfx_capture(&g.gfx, r, &g.env, cam.position, draw_probe, g)
    ve.gl3d_set_camera(r, &cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
    draw_map(g, false)
    draw_things(g, false)
    if s.flow.state != .Title { draw_overlays(g) }
    draw_hud(g)
    ve.gl3d_end_frame(r)
    g.frames += 1
    if shooting && g.frames >= 60 { // let auto exposure settle
        save_ppm(r, g.shot)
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("rts_skirmish", "cannot write", path) }
    fmt.printfln("RTS shot=%s", path)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    session_destroy(&g.s)
    ve.scene_gfx_destroy(&g.gfx)
    delete(g.inst)
    ve.ui_destroy(&g.ui)
    for t in Tile { for d in 0 ..< 4 { ve.gl3d_model_destroy(&g.tiles_gl[t][d]); ve.r3d_model_destroy(&g.tiles[t][d]) } }
    ve.gl3d_model_destroy(&g.dark_gl); ve.r3d_model_destroy(&g.dark)
    for team in 0 ..< 2 {
        for k in Kind { ve.gl3d_model_destroy(&g.units_gl[team][k]); ve.r3d_model_destroy(&g.units[team][k]) }
        ve.gl3d_model_destroy(&g.hq_gl[team]); ve.r3d_model_destroy(&g.hq[team])
    }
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
