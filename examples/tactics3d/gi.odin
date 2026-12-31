package tactics3d

// Probe GI and a live reflection probe (engine r3d_probegrid.odin,
// gl3d_probegrid.odin, gl3d_refprobe.odin; docs/PROBE-GI.md).
//
// The yard's static triangles (the level, the standing crates and walls, the
// rubble of broken cover) feed a probe grid over the yard: a full bake on the
// first frame, then each frame a budget of probes is retraced and blended in,
// so a cover that breaks relights its corner over a few frames. The steel
// deck in the middle of the yard reflects a live probe, captured one cube
// face per frame (or slower on lower tiers) from just above it.
//
// --gi on|off and --refl on|off switch them; --tier low|medium|high picks the
// look tier and its probe settings for shots; in play the auto quality tier
// sets them (r3d_probe_settings_for_tier).

import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import ve "voidengine:core"

GI_SPACING :: f32(2) // base probe spacing (m); tiers scale it
DECK :: 4 // the steel deck: DECK x DECK tiles on the most open flat patch with cover around it (pick_deck)

Gi :: struct {
    on, refl: bool,
    baked:    bool,
    settings: ve.R3D_Probe_Settings,
    jobs:     ve.Job_System,
    mesh:     ve.R3D_Tri_Mesh,
    albedo:   [dynamic][3]f32,
    bake:     ve.R3D_Bake_Env,
    grid:     ve.R3D_Probe_Grid,
    live:     ve.GL3D_Refprobe_Live,
    seen:     []ve.Squad_Cover, // cover as the mesh was built
    deck:     [2]int,           // the deck's first tile (pick_deck)
    bake_ms:  f64,              // the load-time bake
    // --bench: per-frame averages after a warm-up
    bench_n:      int,
    bench_frame:  f64, // CPU frame (profiler)
    bench_gpu:    f64, // GPU frame (profiler; 0 when the timer queries are missing)
    bench_gpu_n:  int,
    bench_update: f64, // gi_frame: probe update and upload
    bench_cap:    f64, // gi_capture: the live face (CPU side)
    t_update, t_cap: f64,
    // --tier-cycle N: probe settings rotated low -> medium -> high every N
    // bench frames (a runtime tier change: worst frame and switch, memory)
    cycle:        int,
    cycles:       int,
    worst_frame:  f64,
    worst_update: f64,
    worst_switch: f64,
    rss_first:    int, // KiB at the first switch
}

// The deck: the DECK x DECK patch with the most flat open tiles, then the
// most cover in the ring around it (something for the floor to reflect),
// then the nearest the yard's centre. The map depends on the seed.
pick_deck :: proc(g: ^Game) -> [2]int {
    m := &g.sim.b.m
    best, best_score := [2]int{GRID / 2 - DECK / 2, GRID / 2 - DECK / 2}, -1
    for y0 in 1 ..= GRID - DECK - 1 {
        for x0 in 1 ..= GRID - DECK - 1 {
            open, ring := 0, 0
            for y in y0 - 1 ..= y0 + DECK {
                for x in x0 - 1 ..= x0 + DECK {
                    i := ve.tactics_index(&m.grid, {x, y})
                    inner := x >= x0 && x < x0 + DECK && y >= y0 && y < y0 + DECK
                    if inner && m.height[i] == 0 && m.obstacle[i] == .None { open += 1 }
                    if !inner && (m.obstacle[i] != .None || m.height[i] > 0) { ring += 1 }
                }
            }
            c := f32(x0) + f32(DECK) / 2 - f32(GRID) / 2
            d := f32(y0) + f32(DECK) / 2 - f32(GRID) / 2
            score := open * 1000 + ring * 10 - int(c * c + d * d)
            if score > best_score { best, best_score = {x0, y0}, score }
        }
    }
    return best
}

deck_bounds :: proc(g: ^Game) -> (lo, hi: [3]f32) {
    d := g.gi.deck
    lo = {f32(d.x) * TILE, 0, f32(d.y) * TILE}
    hi = {f32(d.x + DECK) * TILE, 0, f32(d.y + DECK) * TILE}
    return
}

// The deck's plates (render.odin build_level adds them to the level).
add_deck :: proc(g: ^Game, m: ^ve.R3D_Model) {
    g.gi.deck = pick_deck(g)
    steel := ve.r3d_default_material()
    steel.base_color = {0.62, 0.63, 0.66, 1}
    steel.metallic, steel.roughness = 1, 0.14
    append(&m.materials, steel)
    mat := len(m.materials) - 1
    grid := &g.sim.b.m.grid
    for y in g.gi.deck.y ..< g.gi.deck.y + DECK {
        for x in g.gi.deck.x ..< g.gi.deck.x + DECK {
            if g.sim.b.m.height[ve.tactics_index(grid, {x, y})] != 0 { continue }
            c := [3]f32{(f32(x) + 0.5) * TILE, 0.042, (f32(y) + 0.5) * TILE}
            add_mesh_box(m, c, {TILE / 2 - 0.05, 0.012, TILE / 2 - 0.05}, mat, 0, 0.5)
        }
    }
}

gi_init :: proc(g: ^Game, gi_on, refl_on: bool, s: ve.R3D_Probe_Settings) {
    gi := &g.gi
    gi.on, gi.refl, gi.settings = gi_on, refl_on, s
    if !gi.on && !gi.refl { return }
    yard := f32(GRID) * TILE
    if gi.on {
        ve.jobs_init(&gi.jobs)
        ve.r3d_probegrid_init(&gi.grid, {-2.5, 0.4, -2.5}, {yard + 2.5, 4.4, yard + 2.5}, GI_SPACING * s.grid_scale, s.rays)
        gi.grid.budget, gi.grid.hysteresis, gi.grid.no_visibility = s.budget, s.hysteresis, !s.visibility
        gi_build_mesh(g)
    }
    if gi.refl {
        // the box: the deck and the ring of cover around it (the parallax proxy)
        lo, hi := deck_bounds(g)
        c := (lo + hi) * 0.5 + {0, 1.0, 0}
        ve.gl3d_refprobe_live_add(&gi.live, 0, c, lo - {TILE, 0, TILE}, hi + {TILE, 3.5, TILE}, 1.0)
        ve.gl3d_refprobe_live_set_quality(&gi.live, s.refl_size, s.refl_interval, &g.env)
    }
}

gi_destroy :: proc(g: ^Game) {
    gi := &g.gi
    ve.gl3d_refprobe_live_destroy(&gi.live)
    ve.r3d_probegrid_destroy(&gi.grid)
    ve.r3d_tri_mesh_destroy(&gi.mesh)
    delete(gi.albedo)
    delete(gi.seen)
    ve.jobs_destroy(&gi.jobs)
}

// A tier's probe settings onto the grid and the live probe (no rebake: the
// grid is resampled and converges through the incremental updates).
gi_apply_settings :: proc(g: ^Game, s: ve.R3D_Probe_Settings) {
    gi := &g.gi
    gi.settings = s
    if gi.on && len(gi.grid.probes) > 0 { ve.r3d_probegrid_apply_settings(&gi.grid, s, GI_SPACING) }
    if gi.refl { ve.gl3d_refprobe_live_set_quality(&gi.live, s.refl_size, s.refl_interval, &g.env) }
}

// The static triangles: the level, then each standing half cover (or its
// rubble) where draw_scene puts it. Figures move and are left out.
gi_build_mesh :: proc(g: ^Game) {
    gi := &g.gi
    ve.r3d_tri_mesh_destroy(&gi.mesh)
    clear(&gi.albedo)
    tris := make([dynamic]ve.R3D_Tri)
    ve.r3d_bake_add_model(&tris, &gi.albedo, &g.level, linalg.MATRIX4F32_IDENTITY)
    if !ve.scene_level_empty(&studio_level) { ve.r3d_bake_add_model(&tris, &gi.albedo, &studio_level.model, linalg.MATRIX4F32_IDENTITY) }
    m := &g.sim.b.m
    for c, i in g.orig {
        if c != .Half { continue }
        tr := linalg.matrix4_translate_f32(tile_center(&g.sim, ve.tactics_tile(&m.grid, i)))
        if m.obstacle[i] == .Half {
            crate := (i * 7 + 3) % 3 != 0
            rot := linalg.matrix4_rotate_f32(f32(i % 4) * 0.13, {0, 1, 0})
            ve.r3d_bake_add_model(&tris, &gi.albedo, crate ? &g.crate : &g.wall, tr * rot)
        } else {
            ve.r3d_bake_add_model(&tris, &gi.albedo, &g.rubble, tr)
        }
    }
    gi.mesh = ve.r3d_tri_mesh_build(tris)
    gi.bake.albedo = gi.albedo[:]
    delete(gi.seen)
    gi.seen = make([]ve.Squad_Cover, len(m.obstacle))
    copy(gi.seen, m.obstacle)
}

// Each frame after gl3d_env_update: the bake lighting from the live sun and
// sky, the load-time bake once, then the budgeted update; the grid onto the
// env lighting.
gi_frame :: proc(g: ^Game) {
    gi := &g.gi
    gi.t_update = 0
    if !gi.on { return }
    t0 := time.tick_now()
    defer gi.t_update = time.duration_milliseconds(time.tick_since(t0))
    r := g.r
    gi.bake.sun_dir, gi.bake.sun_color = r.sun.direction, r.sun.color
    gi.bake.amb_up = ve.gl3d_env_ambient(r, &g.env, {0, 1, 0})
    gi.bake.amb_down = ve.gl3d_env_ambient(r, &g.env, {0, -1, 0})
    if !gi.baked {
        tb := time.tick_now()
        ve.r3d_probegrid_bake(&gi.jobs, &gi.grid, &gi.mesh, &gi.bake, 2)
        gi.bake_ms = time.duration_milliseconds(time.tick_since(tb))
        gi.baked = true
    } else {
        m := &g.sim.b.m
        changed := false
        for c, i in m.obstacle {
            if c == gi.seen[i] { continue }
            changed = true
            ve.r3d_probegrid_mark_dirty(&gi.grid, tile_center(&g.sim, ve.tactics_tile(&m.grid, i)), TILE * 1.5)
        }
        if changed { gi_build_mesh(g) }
        ve.r3d_probegrid_update(&gi.jobs, &gi.grid, &gi.mesh, &gi.bake, g.cam.position)
    }
    ve.gl3d_env_set_probe_grid(&g.env, &gi.grid)
    ve.gl3d_env_upload_uniforms(&g.env)
}

// Between the shadow passes and the main pass: the live probe's face of the
// frame, if one is due.
gi_capture :: proc(g: ^Game) {
    g.gi.t_cap = 0
    if !g.gi.refl { return }
    t0 := time.tick_now()
    defer g.gi.t_cap = time.duration_milliseconds(time.tick_since(t0))
    if ve.gl3d_refprobe_live_begin(g.r, &g.env, &g.gi.live) {
        draw_scene(g, false)
        ve.scene_level_draw(&studio_level, g.r, &g.pbr)
        ve.gl3d_refprobe_live_end(g.r, &g.env, &g.gi.live)
    }
}

// Shots (--view deck): a low camera across the steel deck, where the floor
// reflects the yard at a grazing angle.
deck_view :: proc(g: ^Game) {
    lo, hi := deck_bounds(g)
    // look toward the side of the ring with the most cover, from the other side
    m := &g.sim.b.m
    d := g.gi.deck
    dirs := [4][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}}
    best, best_n := 0, -1
    for dv, k in dirs {
        n := 0
        for s in -1 ..= DECK {
            for depth in 1 ..= 2 {
                t := dv.x != 0 ? [2]int{dv.x > 0 ? d.x + DECK - 1 + depth : d.x - depth, d.y + s} : [2]int{d.x + s, dv.y > 0 ? d.y + DECK - 1 + depth : d.y - depth}
                if !ve.tactics_in_map(&m.grid, t) { continue }
                i := ve.tactics_index(&m.grid, t)
                if m.obstacle[i] != .None || m.height[i] > 0 { n += 1 }
            }
        }
        if n > best_n { best, best_n = k, n }
    }
    c := (lo + hi) * 0.5
    dir := [3]f32{f32(dirs[best].x), 0, f32(dirs[best].y)}
    half := f32(DECK) * TILE * 0.5
    ve.r3d_squad_cam_action(&g.view, c - dir * (half + 1.5) + {0, 1.5, 0}, c + dir * (half + 1.0) + {0, 0.7, 0}, 1e9)
}

// --bench: sample this frame (after the warm-up).
gi_bench_sample :: proc(g: ^Game) {
    gi := &g.gi
    cpu, gpu := ve.r3d_quality_profiler_sample()
    gi.bench_n += 1
    gi.bench_frame += f64(cpu)
    gi.worst_frame = max(gi.worst_frame, f64(cpu))
    gi.worst_update = max(gi.worst_update, gi.t_update)
    if gpu > 0 { gi.bench_gpu += f64(gpu); gi.bench_gpu_n += 1 }
    gi.bench_update += gi.t_update
    gi.bench_cap += gi.t_cap
}

// --tier-cycle: the next tier's probe settings, as a quality change would.
gi_tier_cycle :: proc(g: ^Game) {
    gi := &g.gi
    if gi.cycle <= 0 || gi.bench_n == 0 || gi.bench_n % gi.cycle != 0 { return }
    @(static, rodata) order := [3]ve.R3D_Quality_Tier{.Low, .Medium, .Ultra}
    t0 := time.tick_now()
    gi_apply_settings(g, ve.r3d_probe_settings_for_tier(order[gi.cycles % 3]))
    gi.worst_switch = max(gi.worst_switch, time.duration_milliseconds(time.tick_since(t0)))
    gi.cycles += 1
    if gi.cycles == 1 { gi.rss_first = rss_kib() }
}

// Resident memory in KiB (Linux; 0 elsewhere).
rss_kib :: proc() -> int {
    data, err := os.read_entire_file_from_path("/proc/self/statm", context.temp_allocator)
    if err != nil { return 0 }
    fields := strings.fields(string(data), context.temp_allocator)
    if len(fields) < 2 { return 0 }
    pages, _ := strconv.parse_int(fields[1])
    return pages * 4
}

// One line for shots and benches: the grid, the load-time bake, the live probe.
gi_report :: proc(g: ^Game) {
    gi := &g.gi
    s := gi.settings
    fmt.printfln("TACTICS3D gi=%v refl=%v probes=%d spacing=%.2f rays=%d budget=%d bake_ms=%.1f updated=%d refl_size=%d interval=%d faces=%d cubes=%d",
        gi.on, gi.refl, ve.r3d_probegrid_count(&gi.grid), gi.grid.spacing, gi.grid.rays, gi.grid.budget, gi.bake_ms, gi.grid.updated,
        s.refl_size, s.refl_interval, gi.live.faces, gi.live.cubes)
    if gi.bench_n > 0 {
        n := f64(gi.bench_n)
        fmt.printfln("TACTICS3D bench frames=%d frame_ms=%.2f gpu_ms=%.2f gi_update_ms=%.3f refl_capture_ms=%.3f worst_frame_ms=%.2f worst_update_ms=%.2f", gi.bench_n,
            gi.bench_frame / n, gi.bench_gpu_n > 0 ? gi.bench_gpu / f64(gi.bench_gpu_n) : -1, gi.bench_update / n, gi.bench_cap / n, gi.worst_frame, gi.worst_update)
    }
    if gi.cycles > 0 {
        fmt.printfln("TACTICS3D tier_cycle switches=%d worst_frame_ms=%.2f worst_switch_ms=%.3f rss_first_kib=%d rss_last_kib=%d",
            gi.cycles, gi.worst_frame, gi.worst_switch, gi.rss_first, rss_kib())
    }
}

