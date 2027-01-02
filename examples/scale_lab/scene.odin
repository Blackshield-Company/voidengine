package scale_lab

// The GL side: one offscreen window, the scale scene drawn with the
// instancing path (gl3d_inst.odin) under cascaded shadows and a sky, and the
// debug views. Bench mode measures draw stats and frame times at several
// unit counts and runs the auto quality governor on a heavy scene.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import gl "vendor:OpenGL"
import SDL "vendor:sdl2"
import ve "voidengine:core"

LOOK :: "neutral_day"
SW, SH :: 1280, 720
FIXED_DT :: f32(1.0 / 60)

Lab_Mode :: enum { Shot, Bench }

Lab :: struct {
    mode:    Lab_Mode,
    shot:    string,
    view:    string,
    seed:    u64,
    units:   int,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    look:    ve.R3D_Look,
    ui:      ve.Ui,
    js:      ve.Job_System,
    man:     ve.R3D_Model,
    man_gl:  ve.GL3D_Model,
    bake:    ve.R3D_Anim_Bake,
    pal:     ve.GL3D_Anim_Palette,
    ground:  ve.R3D_Model,
    ground_gl: ve.GL3D_Model,
    inst:    ve.Inst_Set,
    kind:    int,
    army:    Army,
    forms:   [ve.Formation_Shape]Formation_Group,
    quality: ve.R3D_Quality_Auto,
    q_trace: [dynamic]Q_Sample, // the governor's tier over a trace (quality view)
    cam:     ve.R3D_Camera,
    frames:  int,
    ok:      bool,
    // bench
    b_counts: []int,
    b_at:     int,
    b_frame:  int,
    b_cpu, b_full: [dynamic]f64,
    b_quality: bool,
}

Formation_Group :: struct {
    f:      ve.Formation,
    first:  int, // agents first ..< first + count in army.crowd
    count:  int,
    assign: [dynamic]int,
}

Q_Sample :: struct { t, ms: f32, tier: ve.R3D_Quality_Tier }

BENCH_COUNTS := []int{1000, 4000, 10000, 20000, 40000}

run_window :: proc(mode: Lab_Mode, shot, view: string, seed: u64, units: int) -> bool {
    g := new(Lab)
    defer free(g)
    g.mode, g.shot, g.view, g.seed, g.units, g.ok = mode, shot, view, seed, units, true
    e := ve.engine_init(ve.EngineConfig{title = "scale_lab", width = SW, height = SH, target_fps = 1000, use_opengl = true, gl_prefer_46 = true, gl_vsync = 0, app_id = "scale_lab"})
    defer ve.engine_shutdown(e)
    e.user_data = g
    e.game_api = ve.GameAPI{init = lab_init, update = proc(e: ^ve.Engine, dt: f64) {}, render = lab_render, shutdown = lab_shutdown, handle_event = proc(e: ^ve.Engine, ev: ^SDL.Event) -> bool { return true }}
    ve.engine_run(e)
    return g.ok
}

lab_init :: proc(e: ^ve.Engine) {
    g := cast(^Lab)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("scale_lab: renderer init failed"); os.exit(1) }
    ok: bool
    if g.pbr, ok = ve.gl3d_pbr_init(); !ok { os.exit(1) }
    if !ve.gl3d_env_init(&g.env, 2048) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.look, _ = ve.r3d_look_by_name(LOOK)
    ve.gl3d_look_apply(g.r, &g.env, g.look, .Medium)
    ve.ui_init(&g.ui)
    ve.jobs_init(&g.js)
    ve.r3d_mannequin_build(&g.man)
    ve.r3d_anim_bake(&g.bake, &g.man, 30)
    g.man_gl = ve.gl3d_model_upload(&g.man)
    ve.gl3d_model_enable_instancing_ext(&g.pbr, &g.man_gl)
    g.pal = ve.gl3d_anim_palette_upload(&g.bake)
    gmat := ve.r3d_default_material()
    gmat.base_color = {0.36, 0.44, 0.27, 1}
    gmat.roughness = 0.95
    append(&g.ground.materials, gmat)
    mat := len(g.ground.materials) - 1
    plane := ve.r3d_mesh_plane(400, 8)
    ve.r3d_model_add_mesh(&g.ground, "ground", &plane, mat)
    ve.r3d_mesh_data_destroy(&plane)
    g.ground_gl = ve.gl3d_model_upload(&g.ground)
    ve.inst_set_init(&g.inst)
    g.kind = ve.inst_kind_from_model(&g.inst, "mannequin", &g.man, &g.bake)
    ve.r3d_quality_auto_init(&g.quality, .Ultra, 60)
    if g.mode == .Bench {
        g.b_counts = BENCH_COUNTS
        fmt.printfln("SCALE gl renderer=%s version=%s offscreen=%s", gl.GetString(gl.RENDERER), gl.GetString(gl.VERSION), os.get_env("SDL_VIDEODRIVER", context.temp_allocator))
        bench_setup(g)
        return
    }
    shot_setup(g)
}

// ------------------------------------------------------------------ setup

shot_setup :: proc(g: ^Lab) {
    switch g.view {
    case "units", "instancing", "quality":
        n := g.units > 0 ? g.units : (g.view == "quality" ? 12000 : 4000)
        army_make(&g.army, n, g.seed)
        g.army.crowd.jobs = &g.js
        for _ in 0 ..< 520 { army_step(&g.army, 1.0 / 30) } // most of the way to the line
        if g.view == "quality" { quality_trace(g) }
    case "crowd":
        n := g.units > 0 ? g.units : 3000
        army_make(&g.army, n, g.seed)
        g.army.crowd.jobs = &g.js
        for _ in 0 ..< 420 { army_step(&g.army, 1.0 / 30) }
    case "formations":
        formations_setup(g)
        for _ in 0 ..< 1200 { army_step(&g.army, 1.0 / 30) }
        on, worst: int = 0, 0
        far: f32
        for ag in g.army.crowd.agents {
            d := linalg.length(ag.goal - ag.pos)
            if d < 0.3 { on += 1 }
            far = max(far, d)
        }
        fmt.printfln("SCALE formations on_slot=%d/%d farthest=%.2f m", on, len(g.army.crowd.agents), far)
    case "archetypes":
    }
}

// Five groups of 36, scattered, each ordered into one shape facing +z.
formations_setup :: proc(g: ^Lab) {
    ve.crowd_init(&g.army.crowd)
    g.army.crowd.use_grid = true
    g.army.crowd.parked_yield = true
    rng := ve.rng_make(g.seed)
    N :: 36
    for shape, k in ve.Formation_Shape {
        fg := &g.forms[shape]
        cx := (f32(k) - 2) * 16
        fg.first, fg.count = len(g.army.crowd.agents), N
        pos := make([][2]f32, N, context.temp_allocator)
        for i in 0 ..< N { pos[i] = {cx + ve.rng_range_f(&rng, -6, 6), ve.rng_range_f(&rng, -22, -10)} }
        ve.formation_make(&fg.f, shape, N, 1.2)
        ve.formation_place(&fg.f, {cx, 4}, 0)
        ve.formation_assign(&fg.f, pos, &fg.assign)
        for i in 0 ..< N {
            ve.crowd_add(&g.army.crowd, pos[i], fg.f.world[fg.assign[i]], 0.35, 1.6)
            append(&g.army.team, u8(k % 2))
            append(&g.army.phase, ve.rng_range_f(&rng, 0, 3))
            append(&g.army.yaw, 0)
            append(&g.army.front, false)
        }
    }
}

// The governor over a scripted trace of the heavy scene: frame ms from the
// scene's cost at each tier (a model fitted to this lab's bench), noise from
// a hash, 60 s; the shot shows the controller's state at the end.
quality_trace :: proc(g: ^Lab) {
    q := &g.quality
    clock: f32
    for i := 0; clock < 60; i += 1 {
        k := ve.R3D_QUALITY_SCALE[q.tier]
        units := f32(len(g.army.crowd.agents)) / 1000
        draw := units * 1.6 * min(k.inst_lod_scale * k.inst_lod_scale, 1.6) / f32(k.pose_scale) * 0.7 + units * 0.25
        crowd := units * 0.9 / f32(k.crowd_every)
        h := u32(i) * 2654435761
        ms := 6 + draw + crowd + (f32(h >> 16 & 0xffff) / 65535 - 0.5) * 2
        ve.r3d_quality_auto_frame(q, ms, -1, ms / 1000)
        append(&g.q_trace, Q_Sample{clock, ms, q.tier})
        clock += ms / 1000
    }
    ve.r3d_quality_scale_apply_inst(ve.r3d_quality_scale(q), &g.inst)
}

// ------------------------------------------------------------------ frame

lab_camera :: proc(g: ^Lab) -> ve.R3D_Camera {
    rig := ve.r3d_rts_rig_default()
    switch g.view {
    case "formations":
        rig.focus, rig.height, rig.pitch, rig.yaw = {0, 0, 2}, 62, math.to_radians(f32(58)), 0
    case:
        rig.focus, rig.height, rig.pitch, rig.yaw = {0, 0, 4}, 44, math.to_radians(f32(30)), math.to_radians(f32(-70))
    }
    cam := ve.R3D_Camera{near_z = 0.5, far_z = 900}
    ve.r3d_rts_rig_apply(&rig, &cam)
    return cam
}

draw_scene :: proc(g: ^Lab, cam: ^ve.R3D_Camera, lod_tint: bool) {
    r := g.r
    army_instances(&g.army, &g.inst, g.kind)
    vp := ve.r3d_camera_view_proj(cam, f32(r.width) / f32(r.height), false)
    fr := ve.r3d_frustum_from_matrix(vp)
    ve.inst_set_build(&g.inst, cam.position, &fr, &g.js)
    if lod_tint {
        LOD_TINT := [ve.INST_LODS][4]f32{{0.35, 1.0, 0.45, 1}, {0.35, 0.65, 1.0, 1}, {1.0, 0.8, 0.25, 1}, {1.0, 0.35, 0.3, 1}}
        for b in g.inst.batches { for i in b.first ..< b.first + b.count { g.inst.ext[i].tint = LOD_TINT[b.lod] } }
    }
    models := []^ve.GL3D_Model{&g.man_gl}
    pals := []^ve.GL3D_Anim_Palette{&g.pal}
    ve.gl3d_env_lights_clear(&g.env)
    ve.gl3d_env_update(r, &g.env, cam)
    cascades := ve.r3d_quality_scale(&g.quality).shadow_cascades
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        if c < cascades { ve.gl3d_inst_draw(r, &g.pbr, &g.inst, models, pals, true) }
    }
    ve.gl3d_env_shadow_end(r)
    ve.gl3d_set_camera(r, cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.ground_gl, nil, linalg.MATRIX4F32_IDENTITY)
    ve.gl3d_inst_draw(r, &g.pbr, &g.inst, models, pals)
}

ring :: proc(r: ^ve.GL3D_Renderer, c: [2]f32, radius: f32, col: [4]f32, y: f32 = 0.06) {
    N :: 16
    for i in 0 ..< N {
        a0 := f32(i) / N * math.TAU
        a1 := f32(i + 1) / N * math.TAU
        ve.gl3d_debug_line(r, {c.x + math.cos(a0) * radius, y, c.y + math.sin(a0) * radius}, {c.x + math.cos(a1) * radius, y, c.y + math.sin(a1) * radius}, col)
    }
}

INK :: ve.Ui_Color{232, 234, 238, 255}
DIM :: ve.Ui_Color{150, 156, 166, 255}
HEAD :: ve.Ui_Color{150, 200, 240, 255}
SHADOWC :: ve.Ui_Color{0, 0, 0, 200}

title :: proc(ui: ^ve.Ui, text, sub: string) {
    w := max(ve.ui_text_size(ui, text, 1.7).x, ve.ui_text_size(ui, sub, 1.1).x)
    ve.ui_rect(ui, {10, 8, w + 22, 66}, {10, 12, 16, 190})
    ve.ui_text_scaled(ui, 20, 16, text, INK, 1.7, SHADOWC)
    ve.ui_text_scaled(ui, 20, 46, sub, DIM, 1.1, SHADOWC)
}

lab_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Lab)e.user_data
    if g.mode == .Bench { bench_frame(g, e); return }
    r := g.r
    ui := &g.ui
    switch g.view {
    case "units", "instancing", "quality", "formations":
        army_step(&g.army, FIXED_DT) // keeps moving through the settle frames (fixed step: deterministic)
        cam := lab_camera(g)
        g.cam = cam
        draw_scene(g, &cam, g.view == "instancing")
        if g.view == "formations" {
            for &fg in g.forms {
                for w in fg.f.world { ring(r, w, 0.3, {0.5, 1.3, 1.8, 1}) }
            }
        }
        ve.ui_hud_begin(ui)
        st := g.inst.stats
        switch g.view {
        case "units":
            title(ui, fmt.tprintf("%d animated units, instanced", st.submitted), "two armies of the engine mannequin march to a battle line: baked pose palettes, one draw per LOD")
            ve.inst_stats_overlay_draw(ui, st, SW - 320, 16, 1)
        case "instancing":
            title(ui, "Instancing stats", "units tinted by LOD: green full, blue reduced, yellow reduced at a quarter pose rate, red rigid box")
            ve.inst_stats_overlay_draw(ui, st, 20, 90, 1.35, "Instancing (this frame)")
            y := f32(90 + 260)
            for b in g.inst.batches {
                k := &g.inst.kinds[b.kind]
                ve.ui_text_scaled(ui, 30, y, fmt.tprintf("batch %s LOD %d: %d instances, %d draw, %d triangles each%s", k.name, b.lod, b.count, k.prims[b.lod], k.tris[b.lod], k.skinned[b.lod] ? ", skinned" : ", rigid"), INK, 1.1, SHADOWC)
                y += 20
            }
        case "quality":
            title(ui, "Auto quality on a heavy scene", fmt.tprintf("%d units: the governor's tier also sets LOD distances, pose rate, shadows, crowd rate, particles", st.submitted))
            quality_panel(g, ui)
        case "formations":
            title(ui, "Formations", "line, column, wedge, box and blob: slots ringed, paths assigned without crossings")
            names := [ve.Formation_Shape]string{.Line = "line", .Column = "column", .Wedge = "wedge", .Box = "box", .Blob = "blob"}
            for &fg, shape in g.forms {
                if s, ok := ve.r3d_project_to_screen(&cam, {fg.f.centre.x, 0, fg.f.centre.y + 9}, SW, SH); ok {
                    sz := ve.ui_text_size(ui, names[shape], 1.5)
                    ve.ui_text_scaled(ui, s.x - sz.x / 2, s.y, names[shape], INK, 1.5, SHADOWC)
                }
            }
        }
        r.ui_cmds = ve.ui_end(ui)
        ve.gl3d_end_frame(r)
    case "crowd":
        army_step(&g.army, FIXED_DT)
        ve.gl3d_begin_frame(r)
        ve.ui_hud_begin(ui)
        crowd_view(g, ui)
        r.ui_cmds = ve.ui_end(ui)
        ve.gl3d_end_frame(r)
    case "archetypes":
        ve.gl3d_begin_frame(r)
        ve.ui_hud_begin(ui)
        archetype_view(g, ui)
        r.ui_cmds = ve.ui_end(ui)
        ve.gl3d_end_frame(r)
    }
    g.frames += 1
    if g.frames >= 60 {
        g.ok = save_ppm(r, g.shot)
        e.running = false
    }
}

quality_panel :: proc(g: ^Lab, ui: ^ve.Ui) {
    q := &g.quality
    x, y := f32(20), f32(90)
    w, h := f32(560), f32(290)
    ve.ui_rect(ui, {x, y, w, h}, {10, 12, 16, 215})
    tx := x + 12
    ty := y + 10
    ve.ui_text_scaled(ui, tx, ty, ve.r3d_quality_readout(q), INK, 1.05)
    ty += 20
    ve.ui_text_scaled(ui, tx, ty, ve.r3d_quality_reason(q), HEAD, 1.0)
    ty += 24
    k := ve.r3d_quality_scale(q)
    rows := [?][2]string{
        {"instance LOD distances", fmt.tprintf("x%.2f", k.inst_lod_scale)},
        {"pose rate", fmt.tprintf("1/%d", k.pose_scale)},
        {"shadow-casting LODs", fmt.tprintf("%d of 4", k.shadow_lods)},
        {"crowd steered", fmt.tprintf("every %d frame%s", k.crowd_every, k.crowd_every > 1 ? "s" : "")},
        {"crowd neighbours", fmt.tprintf("%d", k.crowd_neighbors)},
        {"particles per emitter", fmt.tprintf("%d", k.particle_budget)},
        {"heavy shadow cascades", fmt.tprintf("%d", k.shadow_cascades)},
    }
    for row in rows {
        ve.ui_text_scaled(ui, tx, ty, row[0], DIM, 1.0)
        ve.ui_text_scaled(ui, tx + 220, ty, row[1], INK, 1.0)
        ty += 18
    }
    // timeline: frame ms (bars) and tier (line) over the trace
    gy := ty + 10
    gh := f32(70)
    gw := w - 24
    ve.ui_rect(ui, {tx, gy, gw, gh}, {24, 27, 34, 230})
    if len(g.q_trace) > 0 {
        last := g.q_trace[len(g.q_trace) - 1].t
        budget := ve.r3d_quality_budget_ms(q)
        for s in g.q_trace {
            px := tx + s.t / max(last, 1) * (gw - 2)
            bh := min(s.ms / 40, 1) * gh
            c := s.ms <= budget ? ve.Ui_Color{90, 190, 120, 160} : ve.Ui_Color{220, 110, 80, 160}
            ve.ui_rect(ui, {px, gy + gh - bh, 1, bh}, c)
            ty2 := gy + gh - (f32(int(s.tier)) + 0.5) / 6 * gh
            ve.ui_rect(ui, {px, ty2, 1.5, 2}, {240, 220, 120, 255})
        }
        ve.ui_rect(ui, {tx, gy + gh - budget / 40 * gh, gw, 1}, {200, 200, 210, 120})
        ve.ui_text_scaled(ui, tx, gy + gh + 4, fmt.tprintf("scripted 60 s trace: frame ms (bars, budget line %.1f ms) and tier (yellow); %d steps", budget, q.steps), DIM, 0.95)
    }
}

// The crowd grid from above: occupancy per cell, agents, one probe agent's
// neighbour search.
crowd_view :: proc(g: ^Lab, ui: ^ve.Ui) {
    c := &g.army.crowd
    grid := &c.grid
    ve.ui_rect(ui, {0, 0, SW, SH}, {14, 16, 20, 255})
    to_s :: proc(p: [2]f32, sc: f32, org: [2]f32) -> [2]f32 { return org + p * sc }
    pts := make([][2]f32, len(c.agents), context.temp_allocator)
    for a, i in c.agents { pts[i] = a.pos }
    ve.spatial_grid_build(grid, pts, max(c.neighbor_dist * 0.5, 1))
    // world -> screen: the whole grid between the title and the footer
    size := [2]f32{f32(grid.w), f32(grid.h)} * grid.cell
    sc := min((SW - 80) / size.x, (SH - 150) / size.y)
    org := [2]f32{SW / 2, SH / 2 + 18} - (grid.origin + size * 0.5) * sc
    most := 1
    for ci in 0 ..< grid.w * grid.h { most = max(most, len(ve.spatial_grid_cell_items(grid, ci))) }
    occupied := 0
    for y in 0 ..< grid.h {
        for x in 0 ..< grid.w {
            n := len(ve.spatial_grid_cell_items(grid, y * grid.w + x))
            p := to_s(grid.origin + {f32(x), f32(y)} * grid.cell, sc, org)
            cs := grid.cell * sc
            heat := f32(n) / f32(most)
            if n > 0 { occupied += 1 }
            col := ve.Ui_Color{u8(30 + heat * 120), u8(34 + heat * 60), u8(44 + heat * 20), 255}
            ve.ui_rect(ui, {p.x, p.y, cs - 1, cs - 1}, col)
        }
    }
    for a, i in c.agents {
        p := to_s(a.pos, sc, org)
        col := g.army.team[i] == 0 ? ve.Ui_Color{90, 140, 255, 255} : ve.Ui_Color{255, 110, 90, 255}
        if a.arrived { col.a = 160 }
        ve.ui_rect(ui, {p.x - 1.5, p.y - 1.5, 3, 3}, col)
    }
    // probe: the agent nearest the middle; its query circle and nearest neighbours
    probe := ve.spatial_grid_nearest(grid, pts, {0, 0}, 1000)
    if probe >= 0 {
        pp := c.agents[probe].pos
        near: [dynamic]i32
        defer delete(near)
        ve.spatial_grid_query(grid, pts, pp, c.neighbor_dist, &near, probe)
        // the k nearest the crowd step avoids
        Nb :: struct { d: f32, i: i32 }
        list := make([]Nb, len(near), context.temp_allocator)
        for j, k in near { list[k] = {linalg.length(pts[j] - pp), j} }
        slice.sort_by(list, proc(a, b: Nb) -> bool { return a.d < b.d || (a.d == b.d && a.i < b.i) })
        x0, y0, x1, y1 := ve.spatial_grid_span(grid, pp, c.neighbor_dist)
        a := to_s(grid.origin + {f32(x0), f32(y0)} * grid.cell, sc, org)
        b := to_s(grid.origin + {f32(x1 + 1), f32(y1 + 1)} * grid.cell, sc, org)
        frame :: proc(ui: ^ve.Ui, a, b: [2]f32, col: ve.Ui_Color) {
            ve.ui_rect(ui, {a.x, a.y, b.x - a.x, 2}, col); ve.ui_rect(ui, {a.x, b.y - 2, b.x - a.x, 2}, col)
            ve.ui_rect(ui, {a.x, a.y, 2, b.y - a.y}, col); ve.ui_rect(ui, {b.x - 2, a.y, 2, b.y - a.y}, col)
        }
        frame(ui, a, b, {240, 220, 120, 255})
        for k in 0 ..< 64 { // the query circle
            ang := f32(k) / 64 * math.TAU
            q := to_s(pp + [2]f32{math.cos(ang), math.sin(ang)} * c.neighbor_dist, sc, org)
            ve.ui_rect(ui, {q.x - 1, q.y - 1, 2, 2}, {240, 220, 120, 255})
        }
        for nb, k in list {
            if k >= c.max_neighbors { break }
            q := to_s(pts[nb.i], sc, org)
            s := to_s(pp, sc, org)
            steps := int(linalg.length(q - s) / 3) + 1
            for t in 0 ..= steps {
                m := s + (q - s) * (f32(t) / f32(steps))
                ve.ui_rect(ui, {m.x - 1, m.y - 1, 2, 2}, {255, 255, 255, 230})
            }
        }
        s := to_s(pp, sc, org)
        ve.ui_rect(ui, {s.x - 4, s.y - 4, 8, 8}, {255, 255, 255, 255})
        title(ui, "Crowd grid", fmt.tprintf("%d agents in %d x %d cells of %.0f m (%d occupied, up to %d per cell); the probe tests %d agents in the yellow cells, keeps %d within %.0f m, avoids its nearest %d",
            len(c.agents), grid.w, grid.h, grid.cell, occupied, most, len(near) + 1, len(near), c.neighbor_dist, min(c.max_neighbors, len(list))))
    }
    foot := fmt.tprintf("last step: %d neighbour distance tests (brute force: %d)", c.pair_checks, len(c.agents) * len(c.agents))
    ve.ui_rect(ui, {10, SH - 40, ve.ui_text_size(ui, foot, 1.1).x + 22, 30}, {10, 12, 16, 220})
    ve.ui_text_scaled(ui, 20, SH - 34, foot, INK, 1.1)
}

// An ECS world with several kinds of thing: its archetypes, rows, chunks and
// a command-buffer flush.
archetype_view :: proc(g: ^Lab, ui: ^ve.Ui) {
    @(static) built: bool
    @(static) w: ve.Ecs_World
    @(static) flushed, moves_before: int
    @(static) chunks: int
    Building :: struct { level: u8 }
    Projectile :: struct { ttl: f32 }
    if !built {
        built = true
        ve.ecs_init_tables(&w)
        rng := ve.rng_make(g.seed)
        for i in 0 ..< 60_000 {
            e := ve.ecs_create(&w)
            ve.ecs_add(&w, e, Pos{f32(i % 300), 0, f32(i / 300)})
            switch {
            case i % 20 == 0: ve.ecs_add(&w, e, Building{1}); ve.ecs_add(&w, e, Health{500, 500}); ve.ecs_add(&w, e, Team{u8(i % 2)})
            case i % 7 == 0: ve.ecs_add(&w, e, Vel{1, 0, 0}); ve.ecs_add(&w, e, Projectile{2})
            case:
                ve.ecs_add(&w, e, Vel{0, 0, 1}); ve.ecs_add(&w, e, Health{100, 100}); ve.ecs_add(&w, e, Team{u8(i % 2)})
                if ve.rng_chance(&rng, 0.1) { ve.ecs_add(&w, e, Selected{}) }
            }
        }
        // a frame's structural changes through a command buffer: projectiles expire, a squad is selected
        moves_before = w.tables.moves
        cmd: ve.Ecs_Commands
        q: [dynamic]ve.Ecs_Entity
        ve.ecs_query(&w, &q, {Projectile})
        for e, i in q { if i % 3 == 0 { ve.ecs_defer_destroy(&cmd, e) } }
        ve.ecs_query(&w, &q, {Health, Vel}, {Selected})
        for e, i in q { if i < 500 { ve.ecs_defer_add(&cmd, e, Selected{}) } }
        for _ in 0 ..< 200 {
            n := ve.ecs_defer_create(&cmd)
            ve.ecs_defer_add(&cmd, n, Pos{}); ve.ecs_defer_add(&cmd, n, Vel{0, 1, 0}); ve.ecs_defer_add(&cmd, n, Projectile{1})
        }
        flushed = ve.ecs_flush(&w, &cmd)
        ve.ecs_commands_destroy(&cmd)
        delete(q)
        chunks = ve.ecs_parallel_chunks(&w, &g.js, {Pos, Vel}, nil, 1024, nil, integrate_chunk)
    }
    ve.ui_rect(ui, {0, 0, SW, SH}, {14, 16, 20, 255})
    title(ui, "ECS archetypes", fmt.tprintf("%d entities in tables, %d live archetypes; a command buffer applied %d changes (%d archetype moves); Pos+Vel runs as %d chunks of up to 1024 rows on the job system",
        ve.ecs_table_entities(&w), ve.ecs_arch_live(&w), flushed, w.tables.moves - moves_before, chunks))
    names := [?]struct { t: typeid, n: string }{{Pos, "Pos"}, {Vel, "Vel"}, {Health, "Health"}, {Team, "Team"}, {Selected, "Selected"}, {Building, "Building"}, {Projectile, "Projectile"}}
    y := f32(100)
    ve.ui_text_scaled(ui, 30, y, "archetype", DIM, 1.15)
    ve.ui_text_scaled(ui, 470, y, "rows", DIM, 1.15)
    ve.ui_text_scaled(ui, 560, y, "chunks", DIM, 1.15)
    ve.ui_text_scaled(ui, 650, y, "bytes / row", DIM, 1.15)
    ve.ui_text_scaled(ui, 1130, y, "edges +/-", DIM, 1.15)
    y += 26
    most := 1
    for a in w.tables.archs { most = max(most, len(a.entities)) }
    for a, ai in w.tables.archs {
        if len(a.entities) == 0 { continue }
        sb := strings.builder_make(context.temp_allocator)
        bytes := 0
        for nm in names {
            id, ok := w.tables.type_id[nm.t]
            if ok && id in a.sig {
                if strings.builder_len(sb) > 0 { strings.write_string(&sb, " + ") }
                strings.write_string(&sb, nm.n)
                bytes += w.tables.types[id].size
            }
        }
        ve.ui_text_scaled(ui, 30, y, fmt.tprintf("#%d  %s", ai, strings.to_string(sb)), INK, 1.1)
        ve.ui_text_scaled(ui, 470, y, fmt.tprintf("%d", len(a.entities)), INK, 1.1)
        ve.ui_text_scaled(ui, 560, y, fmt.tprintf("%d", (len(a.entities) + 1023) / 1024), INK, 1.1)
        ve.ui_text_scaled(ui, 650, y, fmt.tprintf("%d", bytes), INK, 1.1)
        ve.ui_text_scaled(ui, 1130, y, fmt.tprintf("%d / %d", len(a.add_edge), len(a.del_edge)), INK, 1.1)
        bw := f32(len(a.entities)) / f32(most) * 320
        ve.ui_rect(ui, {780, y + 3, bw, 12}, {90, 160, 230, 255})
        y += 24
    }
    ve.ui_text_scaled(ui, 30, SH - 60, "Each archetype keeps one contiguous column per component (64-byte aligned) plus the entity of every row;", DIM, 1.05)
    ve.ui_text_scaled(ui, 30, SH - 38, "adding or removing a component moves the row along a cached edge; the old ecs procs route here for table types.", DIM, 1.05)
}

save_ppm :: proc(r: ^ve.GL3D_Renderer, path: string) -> bool {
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("scale_lab: cannot write", path); return false }
    fmt.printfln("SCALE shot=%s", path)
    return true
}

// ------------------------------------------------------------------ bench (GL)

bench_setup :: proc(g: ^Lab) {
    army_destroy(&g.army)
    n := g.b_counts[g.b_at]
    army_make(&g.army, n, g.seed, true, true) // standing at the line: the near ranks at LOD 0
    for _ in 0 ..< 10 { army_step(&g.army, 1.0 / 30) }
    clear(&g.b_cpu); clear(&g.b_full)
    g.b_frame = 0
}

percentile :: proc(v: []f64, p: f64) -> f64 {
    if len(v) == 0 { return 0 }
    s := slice.clone(v, context.temp_allocator)
    slice.sort(s)
    return s[min(len(s) - 1, int(f64(len(s)) * p))]
}

bench_frame :: proc(g: ^Lab, e: ^ve.Engine) {
    t0 := time.tick_now()
    g.army.t += FIXED_DT // animate; positions stay (rendering cost only)
    cam := lab_camera(g)
    k := ve.r3d_quality_scale(&g.quality)
    if g.b_quality { ve.r3d_quality_scale_apply_inst(k, &g.inst) }
    draw_scene(g, &cam, false)
    ve.ui_hud_begin(&g.ui)
    ve.inst_stats_overlay_draw(&g.ui, g.inst.stats, SW - 320, 16, 1)
    g.r.ui_cmds = ve.ui_end(&g.ui)
    ve.gl3d_end_frame(g.r)
    cpu := time.duration_milliseconds(time.tick_since(t0))
    gl.Finish()
    full := time.duration_milliseconds(time.tick_since(t0))
    g.b_frame += 1
    if g.b_quality {
        before := g.quality.tier
        if ve.r3d_quality_auto_frame(&g.quality, f32(full), -1, f32(full) / 1000) {
            fmt.printfln("SCALE quality step frame=%d t=%.1fs %v -> %v reason=\"%s\"", g.b_frame, g.quality.clock, before, g.quality.tier, ve.r3d_quality_reason(&g.quality))
        }
        append(&g.b_full, full)
        if g.b_frame == 120 { fmt.printfln("SCALE quality units=%d start tier=%v frame_p50_ms=%.2f frame_p95_ms=%.2f", len(g.army.crowd.agents), g.quality.tier, percentile(g.b_full[:], 0.5), percentile(g.b_full[:], 0.95)); clear(&g.b_full) }
        if g.quality.clock > 50 || g.b_frame > 4000 {
            fmt.printfln("SCALE quality units=%d end tier=%v steps=%d frame_p50_ms=%.2f frame_p95_ms=%.2f (last %d frames) %s", len(g.army.crowd.agents), g.quality.tier, g.quality.steps,
                percentile(g.b_full[:], 0.5), percentile(g.b_full[:], 0.95), len(g.b_full), ve.inst_stats_line(g.inst.stats))
            e.running = false
        }
        if g.b_frame % 300 == 0 && len(g.b_full) > 600 { remove_range(&g.b_full, 0, len(g.b_full) - 300) }
        return
    }
    if g.b_frame > 30 { append(&g.b_cpu, cpu); append(&g.b_full, full) }
    if g.b_frame == 150 {
        st := g.inst.stats
        fmt.printfln("SCALE draw units=%d visible=%d draws=%d inst_draw_calls=%d triangles=%d lod=%d/%d/%d/%d cpu_ms=%.2f frame_ms=%.2f frame_p95_ms=%.2f inst_build_ms=%.2f (frame ms: CPU submit + GPU, glFinish; shadows: %d cascades)",
            st.submitted, st.visible, st.draw_calls, g.pbr.inst_draws / g.b_frame, st.triangles, st.by_lod[0], st.by_lod[1], st.by_lod[2], st.by_lod[3],
            percentile(g.b_cpu[:], 0.5), percentile(g.b_full[:], 0.5), percentile(g.b_full[:], 0.95), st.build_ms, k.shadow_cascades)
        g.pbr.inst_draws = 0
        g.b_at += 1
        if g.b_at < len(g.b_counts) { bench_setup(g); return }
        // the governor on the heaviest scene, from Ultra, on measured frames
        g.b_quality = true
        ve.r3d_quality_auto_init(&g.quality, .Ultra, 60)
        g.b_frame = 0
        clear(&g.b_full)
    }
}

lab_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Lab)e.user_data
    army_destroy(&g.army)
    for &fg in g.forms { ve.formation_destroy(&fg.f); delete(fg.assign) }
    delete(g.q_trace); delete(g.b_cpu); delete(g.b_full)
    ve.inst_set_destroy(&g.inst)
    ve.gl3d_anim_palette_destroy(&g.pal)
    ve.gl3d_model_destroy(&g.man_gl); ve.r3d_model_destroy(&g.man)
    ve.gl3d_model_destroy(&g.ground_gl); ve.r3d_model_destroy(&g.ground)
    ve.r3d_anim_bake_destroy(&g.bake)
    ve.jobs_destroy(&g.js)
    ve.ui_destroy(&g.ui)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}
