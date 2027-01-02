package crpg3d

// Window, input and drawing (gl3d: PBR, cascaded shadows, sky, fog, grade, a
// campfire light). The player leads the party: click to walk or use things,
// Space pauses, 1-4 pick who leads; in a fight click to move (within the
// turn's budget) or attack, Enter ends the turn, T lets the AI take it.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

QUALITY :: ve.R3D_Quality.High
AI_DELAY :: f32(0.7)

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
    level:   ve.R3D_Model,
    level_gl: ve.GL3D_Model,
    figs:    [Kind]ve.R3D_Model,
    figs_gl: [Kind]ve.GL3D_Model,
    view:    ve.R3D_Squad_Cam,
    cam:     ve.R3D_Camera,
    hover:   [3]f32,
    hover_ok: bool,
    ai_t:    f32,
    shot:    string,
    at:      string,
    shot_menu: int, // a Page to show in --shot, or -1
    frames:  int,
    fire_t:  f32,
    rs:      ve.Render_Settings, // scenes/main.vscene.json and --gi / --refl / --quality (engine render_settings.odin)
    gfx:     ve.Scene_Gfx,       // probe GI over the village, the live reflection probe, auto quality
}

run_window :: proc(width, height: i32, seed: u64, shot, at, look: string, shot_menu := -1) -> bool {
    g := new(Game)
    g.shot, g.at, g.look_name, g.shot_menu = shot, at, look, shot_menu
    g.rs = ve.render_settings_load_args(os.args)
    // the village is tuned for the High look tier: auto starts at Very high (the High look at native size)
    if g.rs.quality == .Auto && g.rs.tier == .High { g.rs.tier = .Very_High }
    if !sim_init(&g.sim, seed) { return false }
    if len(shot) > 0 {
        shot_moment(&g.sim, at)
        // in a fight shot, show the path the turn's budget allows toward the nearest foe
        if who := ve.initiative_actor(&g.sim.init); g.sim.enc.mode == .Turns && who >= 0 {
            best := f32(1e9)
            for t in g.sim.actors {
                if t.alive && t.hostile != g.sim.actors[who].hostile && flat_dist(t.agent.pos, g.sim.actors[who].agent.pos) < best {
                    best, g.hover, g.hover_ok = flat_dist(t.agent.pos, g.sim.actors[who].agent.pos), t.agent.pos, true
                }
            }
        }
    }
    e := ve.engine_init(ve.EngineConfig{title = TITLE, width = width, height = height, target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "crpg3d"})
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, update = proc(e: ^ve.Engine, dt: f64) {}, render = game_render, shutdown = game_shutdown, handle_event = game_handle_event}
    ve.engine_run(e)
    return len(g.sim.bad) == 0
}

// Run the autopilot to the moment a shot shows.
shot_moment :: proc(s: ^Sim, at: string) {
    for s.steps < MAX_STEPS && !sim_done(s) {
        switch at {
        case "talk": if s.talking && ve.dialogue_state(&s.talk) == .Choice { return }
        case "explore": if s.stage == 1 && s.time > 6 { return }
        case: if s.enc.mode == .Turns && s.turns >= 6 && !s.actors[ve.initiative_actor(&s.init)].hostile { return }
        }
        sim_step(s)
    }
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
    m := &g.level
    ground := surface(m, .Ground, 51, {0.27, 0.23, 0.17})
    flag := surface(m, .Flagstones, 52, {0.36, 0.34, 0.31})
    plaster := surface(m, .Plaster, 53, {0.62, 0.57, 0.48})
    roof := surface(m, .Planks, 54, {0.25, 0.16, 0.10})
    stone := surface(m, .Rock, 55, {0.34, 0.32, 0.29})
    wood := surface(m, .Planks, 56, {0.33, 0.22, 0.13})
    add_mesh_box(m, {0, -0.5, 0}, {120, 0.5, 120}, ground, 0, 0.22)
    add_mesh_box(m, {-1, -0.47, 0}, {7.5, 0.5, 7.5}, flag, 0, 0.17)            // the square
    add_mesh_box(m, {10, -0.48, -12}, {12, 0.5, 1.6}, flag, 0.25, 0.17)        // mill road
    for b in g.sim.boxes {
        c, h := (b.lo + b.hi) / 2, (b.hi - b.lo) / 2
        mat := b.kind == 0 ? plaster : b.kind == 1 ? roof : b.kind == 2 ? stone : wood
        add_mesh_box(m, c, h, mat, 0, b.kind == 1 ? 0.6 : 0.4)
        if b.kind == 0 { // timber frame on the corners
            for sx in ([2]f32{-1, 1}) { for sz in ([2]f32{-1, 1}) {
                add_mesh_box(m, {c.x + sx * (h.x - 0.1), c.y, c.z + sz * (h.z - 0.1)}, {0.14, h.y, 0.14}, wood, 0, 0.8)
            } }
        }
    }
    // the shrine chest, Ilse's lantern post, the camp's fire ring and logs
    add_mesh_box(m, {-4, 0.4, -12.9}, {0.6, 0.4, 0.4}, wood, 0, 1)
    add_mesh_box(m, {-4, 0.82, -12.9}, {0.62, 0.04, 0.42}, stone, 0, 1)
    add_mesh_box(m, {-2.2, 1.3, 2.2}, {0.06, 1.3, 0.06}, wood, 0, 1)
    for k in 0 ..< 8 {
        a := f32(k) * math.PI / 4
        add_mesh_box(m, CAMP + {math.cos(a) * 0.75, 0.12, math.sin(a) * 0.75}, {0.18, 0.12, 0.14}, stone, a, 1)
    }
    add_mesh_box(m, CAMP + {0, 0.08, 0}, {0.5, 0.06, 0.12}, wood, 0.6, 1)
    add_mesh_box(m, CAMP + {0, 0.1, 0}, {0.5, 0.06, 0.12}, wood, -0.7, 1)
    add_mesh_box(m, {20, 2.2, -16.6}, {1.9, 0.1, 0.08}, wood, 0, 1) // gate bars
    add_mesh_box(m, {20, 1.2, -16.6}, {1.9, 0.1, 0.08}, wood, 0, 1)
    g.level_gl = ve.gl3d_model_upload(m)
}

build_figures :: proc(g: ^Game) {
    tints := [Kind][3]f32{.Fighter = {0.20, 0.26, 0.40}, .Rogue = {0.12, 0.14, 0.12}, .Cleric = {0.62, 0.58, 0.48}, .Ranger = {0.20, 0.30, 0.14}, .Captain = {0.40, 0.10, 0.08}, .Cutthroat = {0.30, 0.20, 0.14}, .Archer = {0.28, 0.24, 0.16}, .Villager = {0.42, 0.26, 0.30}}
    for k in Kind {
        m := &g.figs[k]
        cloth := surface(m, .Cloth, u32(60 + int(k)), tints[k])
        plate := surface(m, .Rock, u32(70 + int(k)), {0.42, 0.42, 0.44}, 0.85)
        skin := ve.r3d_default_material()
        skin.base_color = {0.62, 0.45, 0.36, 1}
        skin.roughness = 0.6
        append(&m.materials, skin)
        skin_i := len(m.materials) - 1
        steel := ve.r3d_default_material()
        steel.base_color = {0.55, 0.55, 0.57, 1}
        steel.metallic, steel.roughness = 0.9, 0.3
        append(&m.materials, steel)
        steel_i := len(m.materials) - 1
        add_capsule(m, {-0.13, 0.45, 0}, 0.11, 0.33, cloth)
        add_capsule(m, {0.13, 0.45, 0}, 0.11, 0.33, cloth)
        add_capsule(m, {0, 1.12, 0}, 0.26, 0.22, cloth, {1, 1, 0.75})
        if k == .Fighter || k == .Captain || k == .Cleric { add_mesh_box(m, {0, 1.18, 0.12}, {0.24, 0.24, 0.06}, plate, 0, 2) }
        add_capsule(m, {-0.34, 1.1, 0.04}, 0.08, 0.26, cloth)
        add_capsule(m, {0.34, 1.1, 0.04}, 0.08, 0.26, cloth)
        add_capsule(m, {0, 1.62, 0}, 0.13, 0.04, skin_i)
        if k == .Rogue || k == .Ranger || k == .Archer { add_capsule(m, {0, 1.68, -0.03}, 0.16, 0.05, cloth, {1, 0.9, 1}) } // hood
        switch k {
        case .Fighter, .Captain: add_mesh_box(m, {0.38, 1.0, 0.4}, {0.03, 0.03, 0.55}, steel_i)        // blade / axe haft
        case .Rogue, .Cutthroat: add_mesh_box(m, {0.38, 0.95, 0.28}, {0.02, 0.02, 0.25}, steel_i)
        case .Cleric: add_mesh_box(m, {0.38, 1.0, 0.3}, {0.05, 0.05, 0.32}, steel_i)
        case .Ranger, .Archer: add_mesh_box(m, {-0.38, 1.15, 0.2}, {0.02, 0.6, 0.03}, steel_i)          // bow
        case .Villager: add_capsule(m, {0, 0.55, 0}, 0.3, 0.3, cloth, {1, 1, 0.9})                      // long skirt
        }
        g.figs_gl[k] = ve.gl3d_model_upload(m)
    }
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("crpg3d: renderer init failed"); os.exit(1) }
    ok: bool
    if g.pbr, ok = ve.gl3d_pbr_init(); !ok { os.exit(1) }
    if !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    found: bool
    if g.look, found = ve.r3d_look_by_name(g.look_name); !found { fmt.eprintfln("crpg3d: unknown look %q (have %v)", g.look_name, ve.r3d_look_names()) }
    ve.gl3d_look_apply(g.r, &g.env, g.look, QUALITY)
    ve.ui_init(&g.ui)
    if ok, line := ve.input_action_map_load_text(&g.controls, CONTROLS); !ok {
        fmt.eprintln("crpg3d: bad CONTROLS line", line)
    }
    menu_setup(g, len(g.shot) == 0)
    if len(g.shot) == 0 {
        menu_open(g, .Title)
    } else if g.shot_menu >= 0 {
        menu_open(g, Page(g.shot_menu))
    }
    build_level(g)
    build_figures(g)
    // probe GI over the village and the road to the mill; the live probe over the square
    ve.scene_gfx_init(&g.gfx, g.rs, &g.env, {-30, -0.5, -30}, {30, 9, 30}, len(g.shot) > 0, 2, {-1, 1.6, 0})
    ve.scene_gfx_add_model(&g.gfx, &g.level, linalg.MATRIX4F32_IDENTITY)
    ve.scene_level_add_gi(&studio_level, &g.gfx)
    ve.scene_gfx_build(&g.gfx)
    g.view = ve.r3d_squad_cam_make(focus_point(g), math.to_radians(f32(200)), 14)
    g.view.rig.pitch = math.to_radians(f32(46))
    g.cam = ve.R3D_Camera{near_z = 0.2, far_z = 600}
    if len(g.shot) == 0 { sound_init(e) } // audio.odin
}

// Where the camera looks: the actor whose turn it is, else the leader (and
// whoever they talk to).
focus_point :: proc(g: ^Game) -> [3]f32 {
    s := &g.sim
    if s.enc.mode == .Turns {
        who := ve.initiative_actor(&s.init)
        if who >= 0 { return linalg.lerp(s.actors[who].agent.pos, centroid(s), 0.4) }
    }
    p := leader(s).agent.pos
    if s.talking {
        for t in s.things { if t.used && flat_dist(t.pos, p) < 4 { return linalg.lerp(p, t.pos, 0.5) } }
    }
    return p
}

centroid :: proc(s: ^Sim) -> [3]f32 {
    c, n := [3]f32{}, f32(0)
    for a in s.actors { if a.alive { c += a.agent.pos; n += 1 } }
    return n > 0 ? c / n : c
}

draw_scene :: proc(g: ^Game, shadow: bool) {
    draw :: proc(g: ^Game, m: ^ve.GL3D_Model, mat: linalg.Matrix4f32, shadow: bool) {
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, m, nil, mat) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, m, nil, mat) }
    }
    draw(g, &g.level_gl, linalg.MATRIX4F32_IDENTITY, shadow)
    for a in g.sim.actors {
        rot := ve.r3d_quat_axis_angle({0, 1, 0}, a.facing)
        p := a.agent.pos
        if !a.alive {
            rot = ve.r3d_quat_mul(rot, ve.r3d_quat_axis_angle({1, 0, 0}, -math.PI / 2))
            p.y += 0.25
        }
        draw(g, &g.figs_gl[a.kind], ve.r3d_trs_matrix(ve.R3D_Trs{t = p, r = rot, s = {1, 1, 1}}), shadow)
    }
    // Ilse, at her lantern, turned toward the party
    il := g.sim.things[0].pos
    to := leader(&g.sim).agent.pos - il
    draw(g, &g.figs_gl[.Villager], ve.r3d_trs_matrix(ve.R3D_Trs{t = il, r = ve.r3d_quat_axis_angle({0, 1, 0}, math.atan2(to.x, to.z)), s = {1, 1, 1}}), shadow)
}

ring :: proc(g: ^Game, c: [3]f32, r: f32, color: [4]f32) {
    N :: 40
    for i in 0 ..< N {
        a0, a1 := f32(i) / N * math.TAU, f32(i + 1) / N * math.TAU
        ve.gl3d_debug_line(g.r, c + {math.cos(a0) * r, 0.05, math.sin(a0) * r}, c + {math.cos(a1) * r, 0.05, math.sin(a1) * r}, color)
    }
}

// Selection rings, the turn's movement budget and last move, the hovered path.
draw_overlays :: proc(g: ^Game) {
    s := &g.sim
    for a, i in s.actors {
        if !a.alive { continue }
        col := a.hostile ? [4]f32{1.2, 0.25, 0.2, 1} : [4]f32{0.3, 0.9, 1.4, 1}
        sel := !a.hostile && s.party.selected[i]
        if a.hostile || sel { ring(g, a.agent.pos, 0.55, col) }
    }
    if s.enc.mode != .Turns { return }
    who := ve.initiative_actor(&s.init)
    if who < 0 { return }
    a := s.actors[who]
    ring(g, a.agent.pos, 0.7, {1.6, 1.3, 0.4, 1})
    for i in 1 ..< len(a.last_path) { ve.gl3d_debug_line(g.r, a.last_path[i - 1] + {0, 0.08, 0}, a.last_path[i] + {0, 0.08, 0}, {1.4, 1.1, 0.3, 1}) }
    if a.hostile { return }
    // where the budget could take it: the path to the hovered point, clipped
    goal := g.hover_ok ? g.hover : a.agent.pos
    if path, found := ve.nav_mesh_find_path(&s.nav, a.agent.pos, goal, context.temp_allocator); found && len(path) > 1 {
        clip, _ := ve.nav_path_clip(path[:], s.budget, context.temp_allocator)
        for i in 1 ..< len(path) { ve.gl3d_debug_line(g.r, path[i - 1] + {0, 0.1, 0}, path[i] + {0, 0.1, 0}, {0.5, 0.5, 0.5, 0.6}) }
        for i in 1 ..< len(clip) { ve.gl3d_debug_line(g.r, clip[i - 1] + {0, 0.12, 0}, clip[i] + {0, 0.12, 0}, {0.3, 1.2, 0.5, 1}) }
        if len(clip) > 0 { ring(g, clip[len(clip) - 1], 0.35, {0.3, 1.2, 0.5, 1}) }
    }
}

ink :: ve.UI_HUD_INK
shadow_c :: ve.UI_HUD_SHADOW

draw_hud :: proc(g: ^Game) {
    ui := &g.ui
    s := &g.sim
    sw, sh := f32(g.r.width), f32(g.r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    ve.ui_text_scaled(ui, 24 * k, 18 * k, TITLE, ink, 2.4 * k, shadow_c)
    mode := ""
    switch s.enc.mode {
    case .Explore: mode = s.talking ? "Talking" : fmt.tprintf("Exploring  (%s: pause)", ve.input_action_key_text(&g.controls, "toggle_pause"))
    case .Paused: mode = "Paused"
    case .Turns:
        who := ve.initiative_actor(&s.init)
        mode = fmt.tprintf("Turn-based  ·  round %d  ·  %s  ·  %.1f m left%s", s.init.round, who >= 0 ? s.actors[who].name : "?", s.budget, s.acted ? "  ·  action spent" : "")
    }
    ve.ui_text_scaled(ui, 24 * k, 52 * k, mode, ink, 1.6 * k, shadow_c)
    // party cards
    y := 96 * k
    for m, i in s.party.members {
        a := s.actors[m]
        ve.ui_rect(ui, {24 * k, y, 230 * k, 46 * k}, {10, 12, 16, 150})
        name_c := s.party.selected[i] ? ve.Ui_Color{150, 210, 255, 255} : ink
        ve.ui_text_scaled(ui, 32 * k, y + 5 * k, fmt.tprintf("%d %s", i + 1, a.name), a.alive ? name_c : ve.Ui_Color{140, 140, 140, 220}, 1.35 * k, shadow_c)
        frac := f32(a.hp) / f32(a.hp_max)
        ve.ui_rect(ui, {32 * k, y + 30 * k, 210 * k, 8 * k}, {40, 20, 20, 220})
        ve.ui_rect(ui, {32 * k, y + 30 * k, 210 * k * frac, 8 * k}, {170, 40, 36, 240})
        ve.ui_text_scaled(ui, 190 * k, y + 5 * k, fmt.tprintf("%d/%d", a.hp, a.hp_max), ink, 1.1 * k, shadow_c)
        y += 52 * k
    }
    // initiative strip
    if s.enc.mode == .Turns {
        x := max(sw * 0.5 - f32(len(s.init.order)) * 62 * k, 280 * k)
        for e, i in s.init.order {
            a := s.actors[e.actor]
            cur := i == s.init.current
            col := a.hostile ? ve.Ui_Color{120, 30, 26, 200} : ve.Ui_Color{24, 50, 90, 200}
            if cur { col = {200, 160, 60, 230} }
            ve.ui_rect(ui, {x, 18 * k, 118 * k, 40 * k}, col)
            short := a.name
            if len(short) > 9 { short = short[:9] }
            ve.ui_text_scaled(ui, x + 6 * k, 22 * k, short, a.alive ? ink : ve.Ui_Color{130, 130, 130, 200}, 1.15 * k, shadow_c)
            ve.ui_text_scaled(ui, x + 6 * k, 40 * k, fmt.tprintf("init %d", e.roll), ink, 0.95 * k, shadow_c)
            x += 124 * k
        }
    }
    // dice log
    for line, i in s.log[max(0, len(s.log) - 6):] {
        ve.ui_text_scaled(ui, 24 * k, sh - (178 - f32(i) * 22) * k, line, {222, 222, 228, 235}, 1.2 * k, shadow_c)
    }
    // dialogue box
    if s.talking {
        bx, by, bw, bh := sw * 0.30, sh - 230 * k, sw * 0.66, 190 * k
        ve.ui_rect(ui, {bx, by, bw, bh}, {10, 10, 14, 200})
        switch ve.dialogue_state(&s.talk) {
        case .Line:
            if len(s.talk.speaker) > 0 { ve.ui_text_scaled(ui, bx + 18 * k, by + 14 * k, s.talk.speaker, {255, 210, 140, 255}, 1.6 * k, shadow_c) }
            ve.ui_text_scaled(ui, bx + 18 * k, by + 48 * k, ve.dialogue_format(&s.talk, s.talk.text, context.temp_allocator), ink, 1.4 * k, shadow_c)
        case .Choice:
            for c, i in ve.dialogue_choices(&s.talk) {
                ve.ui_text_scaled(ui, bx + 18 * k, by + (18 + f32(i) * 34) * k, fmt.tprintf("%d. %s", i + 1, c), {235, 225, 200, 255}, 1.45 * k, shadow_c)
            }
        case .End:
        }
    }
    keyname :: proc(g: ^Game, a: string) -> string { return ve.input_action_key_text(&g.controls, a) } // follows rebinding
    hint := fmt.tprintf("%s: walk / use / attack  ·  %s-%s lead  ·  %s pause, %s next line  ·  %s end turn  ·  %s auto turn  ·  %s/%s turn view",
        keyname(g, "select"), keyname(g, "choice_1"), keyname(g, "choice_4"), keyname(g, "toggle_pause"), keyname(g, "advance"), keyname(g, "end_turn"), keyname(g, "auto_turn"), keyname(g, "turn_left"), keyname(g, "turn_right"))
    hs := ve.ui_text_size(ui, hint, 1.15 * k)
    ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 10 * k, hint, {200, 204, 212, 220}, 1.15 * k, shadow_c)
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
    sw, sh := f32(g.r.width), f32(g.r.height)
    g.hover, g.hover_ok = ve.r3d_pick_ground(&g.cam, f32(in_.mouse_x), f32(in_.mouse_y), sw, sh, nil, 0, 0)
    click := pressed(g, "select")
    if s.talking {
        choices := ve.dialogue_choices(&s.talk)
        for k in 0 ..< min(4, len(choices)) {
            if pressed(g, fmt.tprintf("choice_%d", k + 1)) && ve.dialogue_state(&s.talk) == .Choice { talk_step(s, k) }
        }
        if (pressed(g, "advance") || click) && ve.dialogue_state(&s.talk) == .Line { talk_step(s) }
        return
    }
    for k in 0 ..< 4 {
        if pressed(g, fmt.tprintf("choice_%d", k + 1)) { ve.party_select(&s.party, k) }
    }
    switch s.enc.mode {
    case .Explore, .Paused:
        if pressed(g, "toggle_pause") { ve.encounter_toggle_pause(&s.enc) }
        if click && g.hover_ok {
            used := false
            for &t in s.things {
                if flat_dist(t.pos, g.hover) < 1.5 { party_goto(s, t.stand); used = true }
            }
            if !used { party_goto(s, g.hover) }
        }
        if s.enc.mode == .Explore {
            l := leader(s)
            for &t in s.things {
                if !t.used && flat_dist(l.agent.pos, t.stand) < 1.2 && l.agent.has_target && flat_dist(l.agent.target, t.stand) < 0.5 {
                    t.used = true
                    if t.label == "gate" { s.stage = 4 }
                    start_talk(s, t.label)
                }
            }
            explore_step(s)
        }
    case .Turns:
        who := ve.initiative_actor(&s.init)
        if who < 0 { return }
        if s.actors[who].hostile || pressed(g, "auto_turn") {
            g.ai_t -= dt
            if g.ai_t > 0 && s.actors[who].hostile { return }
            g.ai_t = AI_DELAY
            ai_turn(s, who)
            end_turn(s)
            return
        }
        if pressed(g, "end_turn") { end_turn(s); return }
        if click && g.hover_ok {
            for t, ti in s.actors {
                if t.alive && t.hostile && flat_dist(t.agent.pos, g.hover) < 0.8 {
                    if !s.acted && can_attack(s, who, ti) { turn_attack(s, who, ti) }
                    return
                }
            }
            turn_move(s, who, g.hover)
        }
    }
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
    g.cam.near_z, g.cam.far_z = 0.2, 600
    r := g.r
    // the campfire flickers; Ilse's lantern
    g.fire_t += dt
    ve.gl3d_env_lights_clear(&g.env)
    flick := 1 + 0.12 * math.sin(g.fire_t * 13) + 0.08 * math.sin(g.fire_t * 29)
    ve.gl3d_env_light_add(&g.env, {position = CAMP + {0, 0.6, 0}, color = [3]f32{9, 4.2, 1.4} * flick, radius = 14})
    ve.gl3d_env_light_add(&g.env, {position = {-2.2, 2.7, 2.2}, color = {3.2, 2.2, 1.0}, radius = 9})
    ve.scene_gfx_look(&g.gfx, r, &g.env, g.look)
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, len(g.shot) > 0 ? 1.0 / 60 : dt)
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        ve.scene_level_draw(&studio_level, g.r, &g.pbr, shadow = true)
        draw_scene(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    ve.scene_gfx_capture(&g.gfx, r, &g.env, g.cam.position, proc(user: rawptr) {
        g := cast(^Game)user
        draw_scene(g, false)
        ve.scene_level_draw(&studio_level, g.r, &g.pbr)
    }, g)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("crpg3d: cannot write", path) }
    fmt.printfln("CRPG3D shot=%s", path)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.ui_destroy(&g.ui)
    ve.input_action_map_destroy(&g.controls)
    ve.gl3d_model_destroy(&g.level_gl)
    ve.r3d_model_destroy(&g.level)
    for k in Kind { ve.gl3d_model_destroy(&g.figs_gl[k]); ve.r3d_model_destroy(&g.figs[k]) }
    ve.scene_gfx_destroy(&g.gfx)
    ve.scene_level_destroy(&studio_level)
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
