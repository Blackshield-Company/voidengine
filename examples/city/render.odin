package city

// Window, camera, drawing and HUD (gl3d: PBR, cascaded shadows, sky). The
// town goes through the instancing path (gl3d_inst.odin): one Inst_Set with
// rigid kinds (block, roof, tree) tinted per instance and the commuters as
// animated mannequins (baked pose palettes). Reads the game (game.odin,
// menus.odin) and changes it only through play_frame with the frame's input.
// The auto quality governor (quality_auto.odin) runs on the frame times in
// Auto unless the Settings page locks it; its tier sets the instance knobs
// and the shadow cascades redrawn (quality_scale.odin). The render settings
// (scenes/main.vscene.json, --gi / --refl / --quality; engine
// render_settings.odin) start it; its tier drives Scene_Gfx: probe GI over
// the town (rebuilt as it grows) and a live reflection probe over its middle.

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

Kind :: enum { Man, Block, Roof, Tree }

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
    rs:      ve.Render_Settings,
    gfx:     ve.Scene_Gfx, // held at the governor's tier (quality above)
    gfx_items: int,        // block and roof instances in the probes' mesh (-1: not built)
    cam:     ve.R3D_Camera,
    focus:   [2]f32,
    play:    ^Play,
    seed:    u64,
    shot:    Shot,
    frames:  int,
    time:    f32,
    b_ms:    [dynamic]f64,
    b_last:  ctime.Tick,
}

run_window :: proc(width, height: i32, seed: u64, shot: Shot) {
    g := new(Game)
    defer free(g)
    g.seed, g.shot = seed, shot
    g.rs = ve.render_settings_load_args(os.args)
    g.gfx_items = -1
    e := ve.engine_init(ve.EngineConfig{
        title = TITLE, width = width, height = height,
        target_fps = shot.bench ? 1000 : 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = shot.bench ? 0 : 1, app_id = "city",
    })
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

material :: proc(color: [3]f32, rough: f32, metal: f32 = 0) -> ve.R3D_Material {
    m := ve.r3d_default_material()
    m.base_color = {color.r, color.g, color.b, 1}
    m.roughness = rough
    m.metallic = metal
    return m
}

mesh_model :: proc(m: ^ve.R3D_Model, mesh: ^ve.R3D_Mesh_Data, mat: ve.R3D_Material) {
    append(&m.materials, mat)
    ve.r3d_model_add_mesh(m, "mesh", mesh, len(m.materials) - 1)
    ve.r3d_mesh_data_destroy(mesh)
}

// A four-sided roof: base 1 x 1 on y = 0, apex at y = 1.
pyramid_mesh :: proc() -> (m: ve.R3D_Mesh_Data) {
    corners := [4][3]f32{{-0.5, 0, -0.5}, {0.5, 0, -0.5}, {0.5, 0, 0.5}, {-0.5, 0, 0.5}}
    apex := [3]f32{0, 1, 0}
    for k in 0 ..< 4 {
        a, b := corners[k], corners[(k + 1) % 4]
        n := linalg.normalize(linalg.cross(apex - a, b - a))
        if n.y < 0 { n = -n }
        base := u32(len(m.vertices))
        append(&m.vertices, ve.R3D_Vertex{pos = a, normal = n, uv = {0, 0}}, ve.R3D_Vertex{pos = b, normal = n, uv = {1, 0}}, ve.R3D_Vertex{pos = apex, normal = n, uv = {0.5, 1}})
        append(&m.indices, base, base + 2, base + 1)
    }
    return
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("city: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok || !ve.gl3d_env_init(&g.env, ve.render_settings_shadow_res(g.rs)) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.look, _ = ve.r3d_look_by_name("clear_day")
    g.look.env.fog_density = 0.00035 // the whole valley in view: a light haze only
    g.look.env.fog_start = 220
    g.look.sun_direction = linalg.normalize([3]f32{0.55, -0.5, -0.67}) // mid-afternoon: long shadows down the streets
    g.look.env.atmo_blend = 0.4
    // Fixed: the city's own governor (g.quality) sets the tier each frame
    ve.scene_gfx_init(&g.gfx, g.rs, &g.env, {-4, 0, -4}, {W * TILE + 4, 30, H * TILE + 4}, true, 3, {W * TILE / 2, 10, H * TILE / 2})
    ve.scene_gfx_look(&g.gfx, g.r, &g.env, g.look)
    ve.ui_init(&g.ui)
    ve.r3d_mannequin_build(&g.man)
    ve.r3d_anim_bake(&g.bake, &g.man, 30)
    g.gls[.Man] = ve.gl3d_model_upload(&g.man)
    g.pal = ve.gl3d_anim_palette_upload(&g.bake)
    ve.inst_set_init(&g.inst, ve.Inst_Lod_Settings{dist = {110, 190, 300, 600}, pose_step = {1, 2, 4, 8}}) // a town seen from above: buildings keep their LOD (and shadows) further out
    cube := ve.r3d_mesh_cube()
    mesh_model(&g.models[.Block], &cube, material({1, 1, 1}, 0.82))
    roof := pyramid_mesh()
    mesh_model(&g.models[.Roof], &roof, material({1, 1, 1}, 0.7))
    crown := ve.r3d_mesh_capsule(0.5, 0, 10, 6)
    mesh_model(&g.models[.Tree], &crown, material({1, 1, 1}, 0.9))
    for k in Kind {
        if k != .Man { g.gls[k] = ve.gl3d_model_upload(&g.models[k]) }
        ve.gl3d_model_enable_instancing_ext(&g.pbr, &g.gls[k])
        g.kind_id[k] = k == .Man ? ve.inst_kind_from_model(&g.inst, "mannequin", &g.man, &g.bake) : ve.inst_kind_from_model(&g.inst, fmt.tprint(k), &g.models[k])
    }
    plane := ve.r3d_mesh_plane(400, 8)
    mesh_model(&g.ground, &plane, material({0.33, 0.47, 0.22}, 0.96))
    g.ground_gl = ve.gl3d_model_upload(&g.ground)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(50)), near_z = 1, far_z = 380} // tight: the town falls in the cascades every tier redraws

    shooting := len(g.shot.path) > 0 || g.shot.bench
    g.play = new(Play)
    play_init(g.play, g.seed, shooting ? "" : ve.game_data_dir("voidengine", "city")) // shots never create the player's folder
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
        fmt.printfln("CITY gl renderer=%s version=%s offscreen=%s", gl.GetString(gl.RENDERER), gl.GetString(gl.VERSION), os.get_env("SDL_VIDEODRIVER", context.temp_allocator))
        g.b_last = ctime.tick_now()
        return
    }
    ve.game_menu_load(&g.play.menu, &sfx.mixer, e.window)
    ve.r3d_quality_auto_configure(&g.quality, g.play.menu.settings, 0)
    play_to_month(&g.play.sim, TITLE_PREROLL_MONTHS)
    ve.game_menu_open(&g.play.menu, .Title)
    sound_init(e)
}

// A believable moment for a shot: the title over a town under way, the town
// at --month (the good pilot), or played to a real end for --result (win:
// the good pilot to 2,500 people; lose: the bad pilot's roads and workshops).
shot_setup :: proc(g: ^Game) {
    p := g.play
    if g.shot.menu == int(ve.Game_Menu_Page.Title) {
        play_to_month(&p.sim, TITLE_PREROLL_MONTHS)
        ve.game_menu_open(&p.menu, .Title)
        return
    }
    play_new_round(p)
    if g.shot.result != .None {
        play_to_month(&p.sim, LAST_MONTH + 1, g.shot.result == .Win)
        if p.sim.outcome != .None {
            ve.game_flow_finish(&p.flow, p.sim.outcome)
            result_open(p)
        }
    } else {
        play_to_month(&p.sim, g.shot.month >= 0 ? g.shot.month : 24)
        p.zoom = 0.75
    }
    if g.shot.menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(g.shot.menu)) }
}

look_at :: proc(cam: ^ve.R3D_Camera, from, at: [3]f32) {
    d := linalg.normalize(at - from)
    cam.position = from
    cam.yaw = math.atan2(d.x, -d.z)
    cam.pitch = math.asin(clamp(d.y, -1, 1))
}

tile_center :: proc(x, y: int) -> [2]f32 { return ([2]f32{f32(x), f32(y)} + 0.5) * TILE }

// The built-up middle of the town (where the camera looks in shots and on the title).
town_center :: proc(s: ^Sim) -> [2]f32 {
    sum: [2]f32
    n: f32
    for &c, i in s.cells {
        if c.tile == .Road || is_zone(c.tile) { sum += tile_center(i % W, i / W); n += 1 }
    }
    return n > 0 ? sum / n : tile_center(W / 2, H / 2)
}

place_camera :: proc(g: ^Game, dt: f32) {
    p := g.play
    s := &p.sim
    shooting := len(g.shot.path) > 0
    target := tile_center(s.cursor.x, s.cursor.y)
    if p.flow.state == .Title || shooting || g.shot.bench { target = town_center(s) }
    if g.frames == 0 { g.focus = target }
    g.focus += (target - g.focus) * min(dt * 4, 1)
    f := [3]f32{g.focus.x, 0, g.focus.y}
    if p.flow.state == .Title {
        a := g.time * 0.04 + 0.5
        look_at(&g.cam, f + [3]f32{math.sin(a) * 95, 62, math.cos(a) * 95}, f + {0, 2, 0})
        return
    }
    dist := 40 + p.zoom * 120
    yaw := f32(math.to_radians(f32(32)))
    pitch := f32(math.to_radians(f32(50)))
    off := [3]f32{-math.sin(yaw) * math.cos(pitch), math.sin(pitch), math.cos(yaw) * math.cos(pitch)} * dist
    look_at(&g.cam, f + off, f)
}

// A stable per-tile hash for colours and offsets.
hash01 :: proc(x, y, k: int) -> f32 {
    h := u32(x * 73856093 ~ y * 19349663 ~ k * 83492791)
    h ~= h >> 13; h *= 0x5bd1e995; h ~= h >> 15
    return f32(h & 0xffff) / 65535
}

HOUSE_WALLS := [5][4]f32{{0.93, 0.88, 0.76, 1}, {0.86, 0.6, 0.45, 1}, {0.92, 0.8, 0.52, 1}, {0.7, 0.78, 0.86, 1}, {0.96, 0.95, 0.92, 1}}
ROOFS := [3][4]f32{{0.55, 0.2, 0.15, 1}, {0.32, 0.3, 0.33, 1}, {0.45, 0.3, 0.2, 1}}
HOUSE_H := [4]f32{0, 2.6, 4.8, 8.5}
WORK_H := [4]f32{0, 3.2, 4.6, 6.4}
MARKET_H := [4]f32{0, 2.4, 3.6, 5.6}
SHIRTS := [6][4]f32{{0.8, 0.25, 0.2, 1}, {0.25, 0.4, 0.8, 1}, {0.9, 0.75, 0.3, 1}, {0.3, 0.6, 0.35, 1}, {0.85, 0.85, 0.85, 1}, {0.5, 0.3, 0.6, 1}}

box_at :: proc(c: [2]f32, y0, w, h, d: f32, yaw: f32 = 0) -> linalg.Matrix4f32 {
    return linalg.matrix4_translate_f32({c.x, y0 + h / 2, c.y}) * linalg.matrix4_rotate_f32(yaw, {0, 1, 0}) * linalg.matrix4_scale_f32({w, h, d})
}

fill_instances :: proc(g: ^Game) {
    s := &g.play.sim
    is := &g.inst
    ve.inst_set_clear(is)
    blk, roof, tree := g.kind_id[.Block], g.kind_id[.Roof], g.kind_id[.Tree]
    add_tree :: proc(is: ^ve.Inst_Set, blk, tree: int, p: [2]f32, h: f32) {
        ve.inst_set_add(is, blk, box_at(p, 0, 0.25, h * 0.45, 0.25), {0.36, 0.25, 0.16, 1})
        ve.inst_set_add(is, tree, linalg.matrix4_translate_f32({p.x, h * 0.62, p.y}) * linalg.matrix4_scale_f32({h * 0.55, h * 0.7, h * 0.55}), {0.2, 0.42, 0.16, 1})
    }
    for y in 0 ..< H {
        for x in 0 ..< W {
            c := &s.cells[idx(x, y)]
            ctr := tile_center(x, y)
            r0 := hash01(x, y, 0)
            switch c.tile {
            case .Grass:
            case .Water:
                ve.inst_set_add(is, blk, box_at(ctr, -0.3, TILE, 0.32, TILE), {0.16, 0.36, 0.55, 1})
            case .Forest:
                for k in 0 ..< 3 {
                    o := [2]f32{hash01(x, y, k + 1) - 0.5, hash01(x, y, k + 7) - 0.5} * TILE * 0.75
                    add_tree(is, blk, tree, ctr + o, 3 + hash01(x, y, k + 3) * 2.5)
                }
            case .Road:
                if c.bridge {
                    ve.inst_set_add(is, blk, box_at(ctr, -0.3, TILE, 0.32, TILE), {0.16, 0.36, 0.55, 1})
                    ve.inst_set_add(is, blk, box_at(ctr, 0.3, TILE, 0.25, TILE), {0.55, 0.52, 0.48, 1})
                } else {
                    ve.inst_set_add(is, blk, box_at(ctr, 0, TILE, 0.08, TILE), {0.27, 0.27, 0.29, 1})
                }
            case .Park:
                ve.inst_set_add(is, blk, box_at(ctr, 0, TILE * 0.96, 0.06, TILE * 0.96), {0.3, 0.6, 0.25, 1})
                for k in 0 ..< 2 {
                    o := [2]f32{hash01(x, y, k + 1) - 0.5, hash01(x, y, k + 7) - 0.5} * TILE * 0.6
                    add_tree(is, blk, tree, ctr + o, 2.6 + hash01(x, y, k + 3))
                }
            case .House, .Work, .Market:
                zone := c.tile == .House ? [4]f32{0.45, 0.75, 0.4, 1} : (c.tile == .Work ? [4]f32{0.8, 0.7, 0.3, 1} : [4]f32{0.35, 0.55, 0.85, 1})
                if c.level == 0 {
                    ve.inst_set_add(is, blk, box_at(ctr, 0, TILE * 0.9, 0.05, TILE * 0.9), zone)
                    // a frame going up, by growth
                    if c.growth > 0.2 { ve.inst_set_add(is, blk, box_at(ctr, 0, TILE * 0.5, c.growth * 2, TILE * 0.5), {0.7, 0.62, 0.48, 1}) }
                    continue
                }
                ve.inst_set_add(is, blk, box_at(ctr, 0, TILE * 0.96, 0.05, TILE * 0.96), {0.55, 0.55, 0.52, 1}) // the plot
                lv := f32(c.level)
                switch c.tile {
                case .House:
                    h := HOUSE_H[c.level] + r0 * 0.6
                    w := TILE * (0.62 + 0.08 * lv)
                    wall := HOUSE_WALLS[int(r0 * 4.99)]
                    ve.inst_set_add(is, blk, box_at(ctr, 0, w, h, w), wall)
                    rf := ROOFS[int(hash01(x, y, 5) * 2.99)]
                    ve.inst_set_add(is, roof, linalg.matrix4_translate_f32({ctr.x, h, ctr.y}) * linalg.matrix4_scale_f32({w * 1.08, 1.2 + lv * 0.3, w * 1.08}), rf)
                case .Work:
                    h := WORK_H[c.level]
                    ve.inst_set_add(is, blk, box_at(ctr, 0, TILE * 0.88, h, TILE * 0.72), {0.58, 0.52, 0.47, 1})
                    ve.inst_set_add(is, blk, box_at(ctr + {TILE * 0.28, -TILE * 0.2}, 0, 0.5, h + 2.5 + lv, 0.5), {0.45, 0.25, 0.2, 1}) // the chimney
                case .Market:
                    h := MARKET_H[c.level]
                    ve.inst_set_add(is, blk, box_at(ctr, 0, TILE * 0.8, h, TILE * 0.8), {0.88, 0.86, 0.8, 1})
                    for k in 0 ..< 4 { // a striped awning
                        col := k % 2 == 0 ? [4]f32{0.2, 0.5, 0.8, 1} : [4]f32{0.95, 0.95, 0.95, 1}
                        ve.inst_set_add(is, blk, box_at(ctr + {(f32(k) - 1.5) * TILE * 0.2, TILE * 0.47}, 2.0, TILE * 0.2, 0.12, TILE * 0.3), col)
                    }
                case .Grass, .Water, .Forest, .Road, .Park:
                }
            }
        }
    }
    man := g.kind_id[.Man]
    for &w, i in s.walkers {
        p, yaw := walker_pos(&w)
        tint := SHIRTS[i % len(SHIRTS)]
        ve.inst_set_add(is, man, linalg.matrix4_translate_f32({p.x, 0.04, p.y}) * linalg.matrix4_rotate_f32(yaw, {0, 1, 0}) * linalg.matrix4_scale_f32({0.9, 0.9, 0.9}),
            tint, int(ve.R3D_Mannequin_Clip.Walk), s.time * w.speed / 1.5 + w.phase)
    }
}

// The models and pose palettes by instance kind (gl3d_inst_draw).
inst_tables :: proc(g: ^Game) -> (models: []^ve.GL3D_Model, pals: []^ve.GL3D_Anim_Palette) {
    models = make([]^ve.GL3D_Model, len(Kind), context.temp_allocator)
    pals = make([]^ve.GL3D_Anim_Palette, len(Kind), context.temp_allocator)
    for kk in Kind { models[g.kind_id[kk]] = &g.gls[kk] }
    pals[g.kind_id[.Man]] = &g.pal
    return
}

// The probes' mesh: the ground, then every block and roof instance with its
// tint as its bake albedo. Rebuilt when the town changes; the probes relight
// over the next frames (the incremental budget), not in one bake.
gfx_static :: proc(g: ^Game) {
    if !g.rs.gi { return }
    blk, roof := i32(g.kind_id[.Block]), i32(g.kind_id[.Roof])
    n := 0
    for &it in g.inst.items { if it.kind == blk || it.kind == roof { n += 1 } }
    if n == g.gfx_items { return }
    first := g.gfx_items < 0
    g.gfx_items = n
    ve.scene_gfx_clear_static(&g.gfx)
    ve.scene_gfx_add_model(&g.gfx, &g.ground, linalg.matrix4_translate_f32({W * TILE / 2, -0.01, H * TILE / 2}))
    for &it in g.inst.items {
        if it.kind != blk && it.kind != roof { continue }
        at := len(g.gfx.albedo)
        ve.scene_gfx_add_model(&g.gfx, &g.models[it.kind == blk ? Kind.Block : Kind.Roof], it.xform)
        for i in at ..< len(g.gfx.albedo) { g.gfx.albedo[i] *= it.tint.rgb }
    }
    ve.scene_level_add_gi(&studio_level, &g.gfx)
    ve.scene_gfx_build(&g.gfx, rebake = first) // later rebuilds keep the light; the marked probes relight
    if first { return }
    ve.scene_gfx_mark_dirty(&g.gfx, {W * TILE / 2, 0, H * TILE / 2}, W * TILE)
}

// The live reflection probe's face: the ground and the town culled for the
// probe's camera (r.camera); draw_world builds the set again for its own.
draw_probe :: proc(user: rawptr) {
    g := cast(^Game)user
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
    r := g.r
    fr := ve.r3d_frustum_from_matrix(ve.r3d_camera_view_proj(&r.camera, 1, false))
    ve.inst_set_build(&g.inst, r.camera.position, &fr)
    models, pals := inst_tables(g)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.ground_gl, nil, linalg.matrix4_translate_f32({W * TILE / 2, -0.01, H * TILE / 2}))
    ve.gl3d_inst_draw(r, &g.pbr, &g.inst, models, pals)
}

draw_world :: proc(g: ^Game) {
    r := g.r
    s := &g.play.sim
    k := ve.r3d_quality_scale(&g.quality)
    ve.r3d_quality_scale_apply_inst(k, &g.inst)
    fill_instances(g)
    vp := ve.r3d_camera_view_proj(&g.cam, f32(r.width) / f32(r.height), false)
    fr := ve.r3d_frustum_from_matrix(vp)
    ve.inst_set_build(&g.inst, g.cam.position, &fr)
    models, pals := inst_tables(g)
    gfx_static(g)
    g.gfx.quality.tier = g.quality.tier // the city's governor drives the probes and the look tier
    ve.scene_gfx_look(&g.gfx, r, &g.env, g.look)
    ve.gl3d_env_lights_clear(&g.env)
    ve.gl3d_env_update(r, &g.env, &g.cam)
    ve.scene_gfx_frame(&g.gfx, r, &g.env, g.cam.position, f32(g.e.delta_time))
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        ve.scene_level_draw(&studio_level, g.r, &g.pbr, shadow = true)
        if c < k.shadow_cascades { ve.gl3d_inst_draw(r, &g.pbr, &g.inst, models, pals, true) }
    }
    ve.gl3d_env_shadow_end(r)
    faces := g.gfx.live.faces
    ve.scene_gfx_capture(&g.gfx, r, &g.env, g.cam.position, draw_probe, g)
    if g.gfx.live.faces != faces { ve.inst_set_build(&g.inst, g.cam.position, &fr) } // back to the main camera's set
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.scene_level_draw(&studio_level, g.r, &g.pbr)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.ground_gl, nil, linalg.matrix4_translate_f32({W * TILE / 2, -0.01, H * TILE / 2}))
    ve.gl3d_inst_draw(r, &g.pbr, &g.inst, models, pals)
    // the cursor: the tile's outline in the tool's colour (red when it cannot go there)
    if g.play.flow.state == .Play {
        x, y := s.cursor.x, s.cursor.y
        _, ok := tool_cost(s, x, y, s.tool)
        col := ok ? TOOL_COLOR[s.tool] : [4]f32{2.5, 0.3, 0.2, 1}
        a := [2]f32{f32(x), f32(y)} * TILE
        b := a + TILE
        for yy in ([2]f32{0.15, 0.6}) {
            ve.gl3d_debug_line(r, {a.x, yy, a.y}, {b.x, yy, a.y}, col)
            ve.gl3d_debug_line(r, {b.x, yy, a.y}, {b.x, yy, b.y}, col)
            ve.gl3d_debug_line(r, {b.x, yy, b.y}, {a.x, yy, b.y}, col)
            ve.gl3d_debug_line(r, {a.x, yy, b.y}, {a.x, yy, a.y}, col)
        }
    }
}

TOOL_COLOR := [Tool][4]f32{.Road = {1.6, 1.6, 1.7, 1}, .House = {0.6, 2, 0.5, 1}, .Work = {2.2, 1.8, 0.4, 1}, .Market = {0.5, 1.2, 2.4, 1}, .Park = {0.4, 2.2, 0.8, 1}, .Clear = {2.4, 0.8, 0.6, 1}}

INK :: ve.Ui_Color{240, 240, 236, 255}
DIM :: ve.Ui_Color{180, 184, 190, 255}
SHADE :: ve.Ui_Color{0, 0, 0, 200}

draw_hud :: proc(g: ^Game) {
    ui := &g.ui
    p := g.play
    s := &p.sim
    sw, sh := f32(g.r.width), f32(g.r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    defer g.r.ui_cmds = ve.ui_end(ui)
    key :: proc(p: ^Play, a: string) -> string { return ve.input_action_key_text(&p.controls, a) } // follows rebinding
    if p.flow.state != .Title {
        ve.ui_rect(ui, {12 * k, 10 * k, 360 * k, 196 * k}, {12, 16, 20, 170})
        x := 24 * k
        ve.ui_text_scaled(ui, x, 18 * k, TITLE, INK, 2 * k, SHADE)
        ve.ui_text_scaled(ui, x, 52 * k, fmt.tprintf("Year %d, month %d of %d%s", s.month / 12 + 1, s.month % 12 + 1, LAST_MONTH, p.fast ? "   (fast)" : ""), DIM, 1.2 * k, SHADE)
        ve.ui_text_scaled(ui, x, 76 * k, fmt.tprintf("People %d / %d", s.pop, GOAL_POP), INK, 1.4 * k, SHADE)
        ve.ui_bar(ui, {x, 100 * k, 330 * k, 8 * k}, clamp(f32(s.pop) / GOAL_POP, 0, 1), 0, ve.Ui_Bar_Style{fill = {120, 220, 130, 255}, back = {30, 36, 30, 220}, border = {90, 110, 90, 220}, border_px = 1})
        mc := s.money < 0 ? ve.Ui_Color{255, 120, 100, 255} : INK
        ve.ui_text_scaled(ui, x, 116 * k, fmt.tprintf("Treasury %d   (+%d / -%d a month)", s.money, s.income, s.expense), mc, 1.2 * k, SHADE)
        names := [3]string{"Homes", "Markets", "Workshops"}
        cols := [3]ve.Ui_Color{{120, 210, 110, 255}, {100, 160, 240, 255}, {230, 200, 90, 255}}
        for j in 0 ..< 3 {
            yy := (144 + f32(j) * 18) * k
            ve.ui_text_scaled(ui, x, yy - 2 * k, names[j], DIM, 1.05 * k)
            d := s.demand[j]
            mid := x + 190 * k
            ve.ui_rect(ui, {x + 110 * k, yy + 4 * k, 160 * k, 1 * k}, {120, 120, 120, 200})
            if d >= 0 { ve.ui_rect(ui, {mid, yy, d * 80 * k, 9 * k}, cols[j]) } else { ve.ui_rect(ui, {mid + d * 80 * k, yy, -d * 80 * k, 9 * k}, {200, 90, 80, 255}) }
        }
        // tools along the bottom
        tw := 150 * k
        tx := (sw - tw * f32(len(Tool))) / 2
        ty := sh - 74 * k
        for t, i in Tool {
            sel := s.tool == t
            ve.ui_rect(ui, {tx + f32(i) * tw + 3 * k, ty, tw - 6 * k, 40 * k}, sel ? ve.Ui_Color{40, 60, 80, 235} : ve.Ui_Color{14, 18, 22, 200})
            if sel { ve.ui_rect(ui, {tx + f32(i) * tw + 3 * k, ty, tw - 6 * k, 3 * k}, {150, 210, 255, 255}) }
            ve.ui_text_scaled(ui, tx + f32(i) * tw + 12 * k, ty + 10 * k, fmt.tprintf("[%s] %s %d", key(p, fmt.tprintf("tool_%d", i + 1)), TOOL_NAMES[t], TOOL_COST[t]), sel ? INK : DIM, 1.1 * k)
        }
        // the cursor's tile
        c := cell(s, s.cursor.x, s.cursor.y)
        cost, ok := tool_cost(s, s.cursor.x, s.cursor.y, s.tool)
        info := fmt.tprintf("%v%s  ·  %s %s", c.tile, is_zone(c.tile) ? fmt.tprintf(" level %d, %d people", c.level, c.people) : "", TOOL_NAMES[s.tool], ok ? fmt.tprintf("costs %d", cost) : "cannot go here")
        is := ve.ui_text_size(ui, info, 1.15 * k)
        ve.ui_text_scaled(ui, (sw - is.x) / 2, ty - 26 * k, info, ok ? INK : ve.Ui_Color{255, 150, 130, 255}, 1.15 * k, SHADE)
        hint := fmt.tprintf("%s%s%s%s cursor  ·  %s place (hold to paint)  ·  %s next tool  ·  %s fast  ·  %s / %s zoom  ·  %s pause",
            key(p, "up"), key(p, "left"), key(p, "down"), key(p, "right"), key(p, "place"), key(p, "tool_next"), key(p, "fast"), key(p, "zoom_in"), key(p, "zoom_out"), key(p, "pause"))
        hs := ve.ui_text_size(ui, hint, 1.05 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 10 * k, hint, {220, 222, 228, 230}, 1.05 * k, SHADE)
        // quality and instancing, top right
        st := g.inst.stats
        lines := [?]string{
            fmt.tprintf("Quality %s  ·  %v", g.quality.mode == .Auto ? "Auto" : (g.quality.mode == .Fixed ? "Fixed" : "Off"), g.quality.tier),
            fmt.tprintf("%d instances  ·  %d visible  ·  %d draws", st.submitted, st.visible, st.draw_calls),
            fmt.tprintf("%d citizens out walking", len(s.walkers)),
        }
        yy := 16 * k
        for l in lines {
            ts := ve.ui_text_size(ui, l, 1.1 * k)
            ve.ui_text_scaled(ui, sw - ts.x - 24 * k, yy, l, INK, 1.1 * k, SHADE)
            yy += 20 * k
        }
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
    if p.menu.open && ve.game_menu_page(&p.menu) == .Title {
        t := "Lay roads from the highway, zone homes, workshops and markets: 2,500 people in six years"
        ts := ve.ui_text_size(ui, t, 1.3 * k)
        ve.ui_text_scaled(ui, (sw - ts.x) / 2, sh - 70 * k, t, {255, 230, 160, 255}, 1.3 * k, SHADE)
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
        fmt.printfln("CITY shot month=%d pop=%d walkers=%d tier=%v %s", p.sim.month, p.sim.pop, len(p.sim.walkers), g.quality.tier, ve.inst_stats_line(g.inst.stats))
        e.running = false
    }
}

// The bench: one simulation step a frame with the good pilot, the governor in
// Auto on the measured frame time (glFinish), from the High tier.
bench_frame :: proc(g: ^Game, e: ^ve.Engine) {
    p := g.play
    s := &p.sim
    @(static) pl: Pilot
    pl.good = true
    sim_step(s, pilot_input(&pl, s))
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
            fmt.printfln("CITY quality step month=%d instances=%d %v -> %v reason=\"%s\"", s.month, g.inst.stats.submitted, before, g.quality.tier, ve.r3d_quality_reason(&g.quality))
        }
        append(&g.b_ms, ms)
    }
    until := g.shot.month >= 0 ? g.shot.month : LAST_MONTH
    if s.month >= until || s.outcome != .None {
        v := slice.clone(g.b_ms[:], context.temp_allocator)
        slice.sort(v)
        pct :: proc(v: []f64, q: f64) -> f64 { return len(v) == 0 ? 0 : v[min(len(v) - 1, int(f64(len(v)) * q))] }
        fmt.printfln("CITY bench seed=%d month=%d pop=%d frames=%d walkers=%d end_tier=%v steps=%d frame_p50_ms=%.2f frame_p95_ms=%.2f %s",
            g.seed, s.month, s.pop, g.frames, len(s.walkers), g.quality.tier, g.quality.steps, pct(v, 0.5), pct(v, 0.95), ve.inst_stats_line(g.inst.stats))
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("city: cannot write", path) }
    fmt.printfln("CITY shot=%s", path)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.scene_gfx_destroy(&g.gfx)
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
    ve.scene_level_destroy(&studio_level)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}
