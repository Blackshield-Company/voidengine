package templar_valley

// ============================================================================
// 3D-3 on foot: collision, character controller, follow camera, occlusion.
//
//   --fixture ROUTE|all  headless (no window/GL): run the deterministic
//                        on-foot routes (fixture, hill, occlusion, valley)
//                        and print the T-PARITY checks; exit 1 on any FAIL
//   --csv DIR            with --fixture: write per-step telemetry CSVs
//   --fixture-shots DIR  render the 3d3-* shots of the fixture routes (GL)
//   --onfoot             walk the valley: WASD/arrows move, Shift run,
//                        Q/E snap 45 deg, Z/X zoom, Esc quit
//   --bench-onfoot N     walk the valley trek for N frames (collision,
//                        follow camera and occluder fades on), print BENCH
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import gl "vendor:OpenGL"
import SDL "vendor:sdl2"
import ve "../../src/core"
import onfoot "onfoot"

// Godot OnFootRoutes TREK (world x, z): the east-valley walk.
TREK := [?][2]f32{{100, -560}, {200, -560}, {330, -560}, {330, -400}, {240, -400}, {150, -400}}

Faded :: struct { prop: i32, alpha: f32 }

Onfoot :: struct {
    active:   bool,
    fx:       onfoot.Fixture, // valley: hf shares g.hf's heights
    prop_occ: [][2]i32,       // per prop: occluder ids (-1 = none)
    run:      onfoot.Run,
    ops:      [dynamic]onfoot.Op,
    faded:    [dynamic]Faded,
    face:     f32,            // heading of the player model
    acc:      f32,
    pad_snap: int,
    shots:    int,
    shot_failed: bool,
    step_ms:  [dynamic]f64,
    pending_interact, pending_jump: bool,
    pending_gait_up, pending_gait_down: bool,
    gait_cooldown: f32,
    horse_phase, horse_previous_phase, horse_crossfade: f32,
    horse_key, horse_previous_key: ve.R3D_Horse_Anim_Key,
    horse_anim_started: bool,
    horse_scratch_a, horse_scratch_b, horse_scratch_c: [dynamic]ve.R3D_Trs,
    last_ik_error: f32,
    controls: ve.Input_Action_Map, // --controls FILE overrides ONFOOT_CONTROLS
}

// Default on-foot / riding bindings (input_actions.odin text form). Pad X is
// deliberately shared by run, gait_up and mount (mount only from a standstill).
ONFOOT_CONTROLS :: `
move_up: W UP
move_down: S DOWN
move_left: A LEFT
move_right: D RIGHT
run: LSHIFT PAD_X
gait_up: LSHIFT PAD_X
gait_down: LCTRL PAD_B
jump: SPACE PAD_A
interact: E PAD_Y
mount: PAD_X
snap_left: Q PAD_LEFTSHOULDER
snap_right: C PAD_RIGHTSHOULDER
pitch_up: R
pitch_down: V
zoom_in: Z
zoom_out: X
duel_cut: F
duel_backhand: G
duel_overhead: T
duel_thrust: Y
duel_guard: H
`

// Loads the default bindings, then the optional override file on top of them
// (an override line replaces that action's bindings).
onfoot_controls_init :: proc(g: ^Game, path: string) -> bool {
    m := &g.of.controls
    ok, line := ve.input_action_map_load_text(m, ONFOOT_CONTROLS)
    if !ok { fmt.eprintfln("templar_valley: built-in controls line %d is invalid", line); return false }
    if len(path) == 0 { return true }
    data, err := os.read_entire_file_from_path(path, context.temp_allocator)
    if err != nil { fmt.eprintfln("templar_valley: cannot read controls %s", path); return false }
    over: ve.Input_Action_Map
    defer ve.input_action_map_destroy(&over)
    if ok2, bad := ve.input_action_map_load_text(&over, string(data)); !ok2 {
        fmt.eprintfln("templar_valley: %s line %d: unknown action binding", path, bad)
        return false
    }
    for &a in over.actions {
        ve.input_action_clear(m, a.name)
        for i in 0 ..< a.nkeys { ve.input_action_bind_key(m, a.name, a.keys[i]) }
        for i in 0 ..< a.npads { ve.input_action_bind_pad(m, a.name, a.pads[i]) }
    }
    return true
}

// --- valley colliders and occluders -----------------------------------------

@(private="file")
box_corners :: proc(m: linalg.Matrix4f32, bmin, bmax: [3]f32) -> (c: [8][3]f32, lo, hi: [3]f32) {
    lo = {max(f32), max(f32), max(f32)}
    hi = -lo
    for i in 0 ..< 8 {
        q := [3]f32{i & 1 != 0 ? bmax.x : bmin.x, i & 2 != 0 ? bmax.y : bmin.y, i & 4 != 0 ? bmax.z : bmin.z}
        c[i] = ve.r3d_mat4_transform_point(m, q)
        lo = linalg.min(lo, c[i]); hi = linalg.max(hi, c[i])
    }
    return
}

@(private="file")
add_model_tris :: proc(tris: ^[dynamic]ve.R3D_Tri, a: ^Asset, instance: linalg.Matrix4f32, mask: u32) {
    for &prim in a.model.prims {
        if prim.skin >= 0 || prim.lod != 0 { continue }
        local := linalg.MATRIX4F32_IDENTITY
        if prim.node >= 0 { local = a.pose.global[prim.node] }
        m := instance * local
        for i := 0; i + 2 < len(prim.indices); i += 3 {
            a0 := ve.r3d_mat4_transform_point(m, prim.vertices[prim.indices[i]].pos)
            b0 := ve.r3d_mat4_transform_point(m, prim.vertices[prim.indices[i + 1]].pos)
            c0 := ve.r3d_mat4_transform_point(m, prim.vertices[prim.indices[i + 2]].pos)
            if linalg.length2(linalg.cross(b0 - a0, c0 - a0)) < 1e-14 { continue }
            append(tris, ve.r3d_tri_make(a0, b0, c0, mask))
        }
    }
}

build_valley_onfoot :: proc(g: ^Game) {
    o := &g.of
    o.fx.hf = g.hf
    o.fx.world.hf = &o.fx.hf
    o.fx.world.hf_mask = ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA
    ve.r3d_occlusion_init(&o.fx.occ)
    o.fx.occ.hf = &o.fx.hf
    o.prop_occ = make([][2]i32, len(g.props))
    mesh_for: map[int]int
    defer delete(mesh_for)
    building_tris, clutter_tris, trunk_tris := 0, 0, 0
    t0 := time.tick_now()
    for &p, i in g.props {
        o.prop_occ[i] = {-1, -1}
        a := g.assets[p.asset]
        _, lo, hi := box_corners(p.mat, a.bmin, a.bmax)
        mesh_idx, found := mesh_for[p.asset]
        if !found {
            local_tris: [dynamic]ve.R3D_Tri
            switch p.kind {
            case 'b', 'h':
                add_model_tris(&local_tris, a, linalg.MATRIX4F32_IDENTITY, ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA)
            case 't':
                profile, fitted := onfoot.add_tree_trunk(&local_tris, &a.model, &a.pose, linalg.MATRIX4F32_IDENTITY, ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA)
                if fitted {
                    fmt.printfln("templar_valley: %s trunk radii %.3f -> %.3f m, height %.3f m", a.name, profile.r0, profile.r1, profile.y1 - profile.y0)
                } else {
                    fmt.printfln("templar_valley: %s has no static trunk geometry; using the 0.3 m fallback box", a.name)
                }
            case 'c':
                add_model_tris(&local_tris, a, linalg.MATRIX4F32_IDENTITY, ve.R3D_COL_PLAYER)
            }
            mesh_idx = ve.r3d_world_add_shared_mesh(&o.fx.world, local_tris)
            mesh_for[p.asset] = mesh_idx
        }
        logical_tris := len(o.fx.world.meshes[mesh_idx].tris)
        ve.r3d_world_add_instance(&o.fx.world, mesh_idx, p.mat)
        switch p.kind {
        case 'b':
            building_tris += logical_tris
            split := lo.y + 0.62 * (hi.y - lo.y)
            o.prop_occ[i][0] = i32(ve.r3d_occlusion_add(&o.fx.occ, lo, {hi.x, split, hi.z}, .Wall, i32(i), i32(i)))
            o.prop_occ[i][1] = i32(ve.r3d_occlusion_add(&o.fx.occ, {lo.x, split, lo.z}, hi, .Roof, i32(i), i32(i)))
        case 't':
            trunk_tris += logical_tris
            mid := (lo + hi) * 0.5
            ext := (hi - lo) * 0.5 * 0.8
            o.prop_occ[i][0] = i32(ve.r3d_occlusion_add(&o.fx.occ, {mid.x - ext.x, lo.y + 0.3 * (hi.y - lo.y), mid.z - ext.z}, {mid.x + ext.x, hi.y, mid.z + ext.z}, .Canopy, -1, i32(i)))
        case 'h':
            building_tris += logical_tris // the chapel: walk-in, so no camera occluder boxes
        case 'c':
            clutter_tris += logical_tris
            o.prop_occ[i][0] = i32(ve.r3d_occlusion_add(&o.fx.occ, lo, hi, .Prop, -1, i32(i)))
        }
    }
    ve.r3d_world_build_instances(&o.fx.world)
    logical_total := building_tris + clutter_tris + trunk_tris
    unique_tris, unique_nodes := 0, 0
    for &m in o.fx.world.meshes { unique_tris += len(m.tris); unique_nodes += len(m.nodes) }
    collision_bytes := unique_tris * size_of(ve.R3D_Tri) + unique_nodes * size_of(ve.R3D_Bvh_Node) +
        len(o.fx.world.instances) * size_of(ve.R3D_Collision_Instance) + len(o.fx.world.instance_nodes) * size_of(ve.R3D_Bvh_Node)
    fmt.printfln("templar_valley: on-foot colliders %d logical tris (buildings %d, clutter %d, trunks %d), %d shared tris, %d instances, %.2f MiB, %d occluders in %.0f ms",
        logical_total, building_tris, clutter_tris, trunk_tris, unique_tris, len(o.fx.world.instances), f64(collision_bytes) / (1024 * 1024), len(o.fx.occ.occluders), time.duration_milliseconds(time.tick_since(t0)))
}

destroy_valley_onfoot :: proc(g: ^Game) {
    o := &g.of
    o.fx.world.hf = nil
    o.fx.hf = {}
    ve.r3d_world_destroy(&o.fx.world)
    ve.r3d_occlusion_destroy(&o.fx.occ)
    delete(o.prop_occ)
    delete(o.ops)
    delete(o.faded)
    delete(o.step_ms)
    delete(o.horse_scratch_a)
    delete(o.horse_scratch_b)
    delete(o.horse_scratch_c)
    onfoot.run_destroy(&o.run)
}

prop_alpha :: proc(g: ^Game, pi: int) -> f32 {
    if !g.of.active || pi >= len(g.of.prop_occ) { return 1 }
    alpha: f32 = 1
    for id in g.of.prop_occ[pi] {
        if id < 0 { continue }
        a, hidden := ve.r3d_occlusion_alpha(&g.of.fx.occ, id)
        alpha = min(alpha, hidden ? 0.15 : a)
    }
    return alpha
}

// --- the valley route ---------------------------------------------------------

@(private="file")
slope_deg_at :: proc(hf: ^ve.R3D_Heightfield, x, z: f32) -> f32 {
    n := ve.r3d_hf_normal(hf, x, z)
    return math.to_degrees(math.acos(clamp(n.y, -1, 1)))
}

// Nearest ~25 deg patch to the trek start with no props within 10 m.
find_slope_spot :: proc(g: ^Game) -> (at: [2]f32, up: [2]f32, ok: bool) {
    best := max(f32)
    for z := f32(-900); z <= 900; z += 4 {
        for x := f32(-900); x <= 900; x += 4 {
            s := slope_deg_at(&g.hf, x, z)
            if s < 24.5 || s > 27 { continue }
            d := linalg.length([2]f32{x, z} - TREK[0])
            if d >= best { continue }
            good := true
            for k in 0 ..< 8 {
                a := f32(k) * math.TAU / 8
                for rr in ([]f32{3, 6}) {
                    ss := slope_deg_at(&g.hf, x + rr * math.cos(a), z + rr * math.sin(a))
                    if ss < 18 || ss > 34 { good = false }
                }
            }
            if !good { continue }
            for &p in g.props {
                // walkable clearance: a realistic tree's crown radius (wide
                // scanned twigs) says little about its trunk; cap it there
                rad := g.realistic && p.kind == 't' ? min(p.radius, 3) : p.radius
                if linalg.length([2]f32{p.center.x - x, p.center.z - z}) < 10 + rad { good = false; break }
            }
            if !good { continue }
            best = d
            at = {x, z}
            n := ve.r3d_hf_normal(&g.hf, x, z)
            up = -linalg.normalize([2]f32{n.x, n.z})
            ok = true
        }
    }
    return
}

route_valley :: proc(g: ^Game, ops: ^[dynamic]onfoot.Op) {
    gy :: proc(g: ^Game, xz: [2]f32) -> [3]f32 { return {xz.x, ve.r3d_hf_height(&g.hf, xz.x, xz.y), xz.y} }
    append(ops, onfoot.Op{kind = .Reset, at = gy(g, TREK[0]), yaw = 0, zoom = 14, seg = "reset"})
    append(ops, onfoot.idle(1.0, "settle"))
    for k in 1 ..< len(TREK) {
        append(ops, onfoot.Op{kind = .Go, to = TREK[k], run = k % 2 == 0, pad = k % 3 != 0, tol = 1.0, avoid = true, seg = "trek"})
    }
    at, up, ok := find_slope_spot(g)
    if ok {
        fmt.printfln("templar_valley: 25 deg valley slope at (%.0f, %.0f), %.1f deg", at.x, at.y, slope_deg_at(&g.hf, at.x, at.y))
        append(ops, onfoot.Op{kind = .Reset, at = gy(g, at), yaw = 0, zoom = 14, seg = "slope_reset"})
        append(ops, onfoot.idle(0.5, "slope_settle"))
        for z in ([]f32{14, 20}) {
            append(ops, onfoot.zoom(z, "slope_zoom"))
            for y in 0 ..< 8 { append(ops, onfoot.face(y, "slope_face"), onfoot.idle(0.4, "slope_hold")) }
        }
        side := [2]f32{-up.y, up.x}
        append(ops, onfoot.Op{kind = .Go, to = at + up * 6, run = false, pad = true, tol = 0.8, seg = "slope_up"})
        append(ops, onfoot.Op{kind = .Go, to = at + up * 6 + side * 8, run = false, pad = true, tol = 0.8, seg = "slope_across"})
        append(ops, onfoot.Op{kind = .Go, to = at + side * 8, run = true, pad = false, tol = 0.8, seg = "slope_down"})
    }
}

judge_valley :: proc(r: ^onfoot.Run) {
    onfoot.judge_common(r)
    onfoot.judge_readable(r)
    s := &r.sum
    onfoot.add_check(r, "trek_distance_m", s.dist_m >= 200, fmt.tprintf("%.1f", s.dist_m), fmt.tprint(">= 200"))
    slope_max: f32 = 0
    clear_min: f32 = max(f32)
    for x in r.rows {
        if len(x.seg) > 6 && x.seg[:6] == "slope_" && x.on_floor {
            slope_max = max(slope_max, x.slope_deg)
            if x.slope_deg > 20 { clear_min = min(clear_min, x.cam_clear) }
        }
    }
    onfoot.add_check(r, "valley_slope_reached_deg", slope_max >= 24, fmt.tprintf("%.2f", slope_max), fmt.tprint(">= 24"))
    onfoot.add_check(r, "valley_slope_clearance_m", clear_min >= 0.5, fmt.tprintf("%.3f", clear_min), fmt.tprint(">= 0.5 on > 20 deg ground (F2)"))
}

// Headless valley state: terrain + props, no GL.
valley_headless_init :: proc(g: ^Game) {
    g.headless = true
    valley_init(&g.valley)
    g.hf = build_heightfield(&g.valley)
    for n in ([]string{"pine_1", "pine_2"}) { append(&g.a_pine, load_asset(g, n, fmt.tprintf("%s/%s.glb", FETCHED, n))) }
    for n in ([]string{"common_tree_1", "common_tree_2"}) { append(&g.a_common, load_asset(g, n, fmt.tprintf("%s/%s.glb", FETCHED, n))) }
    for n in ([]string{"house_1", "house_2", "house_3"}) { append(&g.a_house, load_asset(g, n, fmt.tprintf("%s/%s.glb", FETCHED, n))) }
    for n in ([]string{"crate", "barrel", "hay", "rock_medium_1"}) { append(&g.a_clutter, load_asset(g, n, fmt.tprintf("%s/%s.glb", FETCHED, n))) }
    load_props(g)
}

// What a missing asset needs, run from the engine root (README.md, Building).
FETCH_COMMANDS :: "  python3 examples/templar_valley/tools/fetch_assets.py\n  python3 examples/templar_valley/tools/pack_ground.py   (needs Pillow)"

// --fixture: returns the process exit code. A route whose assets are missing
// is skipped: that is no failure, but the summary never reads PASS then.
run_fixture_headless :: proc(g: ^Game, which: string, csv_dir: string) -> int {
    if len(csv_dir) > 0 { os.make_directory(csv_dir) }
    king_model, horse_model: ve.R3D_Model
    have_king, have_horse: bool
    if os.exists(FETCHED + "/king.glb") { king_model, have_king = ve.r3d_model_load(FETCHED + "/king.glb") }
    if os.exists(FETCHED + "/horse.glb") { horse_model, have_horse = ve.r3d_model_load(FETCHED + "/horse.glb") }
    defer {
        if have_king { ve.r3d_model_destroy(&king_model) }
        if have_horse { ve.r3d_model_destroy(&horse_model) }
    }
    names := which == "all" ? []string{"fixture", "hill", "jump", "occlusion", "valley", "ride_fixture", "ride", "leave"} : []string{which}
    failed := 0
    skipped: [dynamic]string
    defer delete(skipped)
    valley_ready := false
    for name in names {
        r: onfoot.Run
        t0 := time.tick_now()
        ok: bool
        is_ride := name == "ride_fixture" || name == "ride" || name == "leave"
        if name == "valley" || name == "ride" || name == "leave" {
            if !os.exists(FETCHED) { fmt.printfln("ROUTE %s: SKIP (assets not fetched)", name); append(&skipped, name); continue }
            if !valley_ready {
                valley_headless_init(g)
                build_valley_onfoot(g)
                valley_ready = true
                fmt.printfln("  valley setup (terrain, props, colliders) %.0f ms", time.duration_milliseconds(time.tick_since(t0)))
                t0 = time.tick_now()
            }
            if name == "valley" {
                onfoot.run_init(&r, &g.of.fx, "valley")
                if have_king { onfoot.run_set_animation_model(&r, &king_model) }
                r.snap_every_s = 3
                r.zoom_every_s = 9
                route_valley(g, &g.of.ops)
                ok = onfoot.run_ops(&r, g.of.ops[:])
                if ok { judge_valley(&r) }
            } else {
                config := onfoot.Ride_Route_Config{
                    world = &g.of.fx.world,
                    heightfield = &g.of.fx.hf,
                    occlusion = &g.of.fx.occ,
                    trek = TREK[:],
                    rider_model = have_king ? &king_model : nil,
                    horse_model = have_horse ? &horse_model : nil,
                }
                ok = onfoot.run_ride_route(&r, name, config)
            }
        } else if name == "ride_fixture" {
            if !have_horse { fmt.printfln("ROUTE %s: SKIP (horse asset not fetched)", name); append(&skipped, name); continue }
            fx: onfoot.Fixture
            onfoot.fixture_init(&fx)
            config := onfoot.ride_route_config_fixture(&fx, onfoot.horse_asset_metadata(&horse_model))
            config.rider_model = have_king ? &king_model : nil
            config.horse_model = have_horse ? &horse_model : nil
            ok = onfoot.run_ride_route(&r, name, config)
            onfoot.fixture_destroy(&fx)
        } else {
            fx: onfoot.Fixture
            onfoot.fixture_init(&fx)
            if have_king {
                ok = onfoot.run_route_with_animation(&r, &fx, name, &king_model)
            } else {
                ok = onfoot.run_route(&r, &fx, name)
            }
            onfoot.fixture_destroy(&fx)
        }
        ms := time.duration_milliseconds(time.tick_since(t0))
        if !ok {
            fmt.eprintln("templar_valley: route failed to run", name)
            onfoot.run_destroy(&r)
            failed += 1
            continue
        }
        onfoot.print_checks(&r)
        fmt.printfln("  sim cost %.1f ms wall for %d steps (%.4f ms/step)", ms, len(r.rows), ms / f64(max(len(r.rows), 1)))
        if !onfoot.all_ok(&r) { failed += 1 }
        if len(csv_dir) > 0 {
            onfoot.write_csv(&r, fmt.tprintf("%s/onfoot-%s.csv", csv_dir, name))
            onfoot.write_anim_csv(&r, fmt.tprintf("%s/onfoot-%s.anim.csv", csv_dir, name))
            if is_ride { onfoot.write_horse_csv(&r, fmt.tprintf("%s/onfoot-%s.horse.csv", csv_dir, name)) }
        }
        onfoot.run_destroy(&r)
        free_all(context.temp_allocator)
    }
    ran := len(names) - len(skipped)
    switch {
    case failed > 0:
        fmt.printfln("FIXTURE FAIL (%d of %d routes failed, %d skipped)", failed, len(names), len(skipped))
    case len(skipped) > 0:
        fmt.printfln("FIXTURE INCOMPLETE (%d of %d routes ran and passed, %d skipped)", ran, len(names), len(skipped))
    case:
        fmt.printfln("FIXTURE PASS (%d of %d routes)", ran, len(names))
    }
    if len(skipped) > 0 {
        fmt.printfln("skipped, assets not fetched: %s", strings.join(skipped[:], ", ", context.temp_allocator))
        fmt.println("fetch them from the engine root, then run this again:")
        fmt.println(FETCH_COMMANDS)
    }
    return failed == 0 ? 0 : 1
}

// --- on foot in the valley (interactive and bench) ---------------------------

onfoot_axis :: proc(pad: ^SDL.GameController, axis: SDL.GameControllerAxis) -> f32 {
    if pad == nil { return 0 }
    v := SDL.GameControllerGetAxis(pad, axis)
    return v >= 0 ? f32(v) / 32767 : f32(v) / 32768
}

onfoot_controller_event :: proc(g: ^Game, event: ^SDL.Event) {
    input := &g.e.input
    #partial switch event.type {
    case .CONTROLLERDEVICEADDED:
        if input.pad == nil && SDL.IsGameController(event.cdevice.which) {
            input.pad = SDL.GameControllerOpen(event.cdevice.which)
            if input.pad != nil {
                input.pad_buttons = {}
                input.pad_prev = {}
                g.of.pad_snap = 0
                fmt.println("Gamepad connected:", SDL.GameControllerName(input.pad))
            }
        }
    case .CONTROLLERDEVICEREMOVED:
        if input.pad != nil {
            id := SDL.JoystickInstanceID(SDL.GameControllerGetJoystick(input.pad))
            if id == SDL.JoystickID(event.cdevice.which) {
                SDL.GameControllerClose(input.pad)
                input.pad = nil
                input.pad_buttons = {}
                input.pad_prev = {}
                input.pad_lx = 0
                input.pad_ly = 0
                g.of.pad_snap = 0
                fmt.println("Gamepad disconnected")
                for i in 0 ..< SDL.NumJoysticks() {
                    if !SDL.IsGameController(i) { continue }
                    input.pad = SDL.GameControllerOpen(i)
                    if input.pad == nil { continue }
                    input.pad_buttons = {}
                    input.pad_prev = {}
                    g.of.pad_snap = 0
                    fmt.println("Gamepad connected:", SDL.GameControllerName(input.pad))
                    break
                }
                if input.pad == nil { fmt.println("Keyboard controls remain active") }
            }
        }
    }
}

onfoot_input_shutdown :: proc(g: ^Game) {
    if g.e.input.pad != nil {
        SDL.GameControllerClose(g.e.input.pad)
        g.e.input.pad = nil
    }
}

onfoot_start :: proc(g: ^Game) {
    build_valley_onfoot(g)
    g.of.active = true
    sound_init(g)
    if g.bench_onfoot > 0 {
        onfoot.run_init(&g.of.run, &g.of.fx, "valley")
    } else {
        config := onfoot.Ride_Route_Config{
            fixture = &g.of.fx,
            world = &g.of.fx.world,
            heightfield = &g.of.fx.hf,
            occlusion = &g.of.fx.occ,
            rider_model = &g.assets[g.king].model,
            horse_model = &g.assets[g.horse].model,
        }
        onfoot.ride_run_init(&g.of.run, "onfoot", config)
        // the realistic knight's mocap Walk / Run: stride speeds from the median stance speed
        // (the mean read the walk 23 % slow: it played too fast, the feet slid)
        if g.real_chars && g.of.run.extra.anim.ready {
            ve.r3d_king3d_use_median_strides(&g.of.run.extra.anim.controller, &g.assets[g.king].model)
        }
    }
    if g.bench_onfoot > 0 {
        // Background camera snaps/zoom cycling exercise the follow camera on the
        // bench trek only; interactive play and the shot modes keep the camera
        // under player (or script) control.
        g.of.run.snap_every_s = 3
        g.of.run.zoom_every_s = 9
        route_valley(g, &g.of.ops)
    } else {
        start := TREK[0]
        at := [3]f32{start.x, ve.r3d_hf_height(&g.hf, start.x, start.y), start.y}
        // live play: readable knight (see R3D_FOLLOW_PLAY_ZOOM_*), full zoom-out kept
        ve.r3d_follow_set_zoom_range(&g.of.run.cam, ve.R3D_FOLLOW_PLAY_ZOOM_MIN, ve.R3D_FOLLOW_ZOOM_MAX)
        append(&g.of.ops, onfoot.Op{kind = .Reset, at = at, yaw = 0, zoom = ve.R3D_FOLLOW_PLAY_ZOOM_DEFAULT})
        append(&g.of.ops, onfoot.ride_interactive_horse(&g.hf, start))
        onfoot.run_ops(&g.of.run, g.of.ops[:])
    }
    g.mounted = false
    g.follow = true
    g.use_feet = true
    if !onfoot_controls_init(g, g.controls_path) { os.exit(2) }
    // live play has no telemetry consumer: skip the per-step rows (--play-telemetry keeps them)
    g.of.run.no_telemetry = g.onfoot_mode && g.bench_onfoot == 0 && !g.play_telemetry
    // --duel: a sparring knight of the order waits on the spur road, east of the start (foot_duel.odin)
    if g.duel_flag && g.bench_onfoot == 0 { fd_init(g, TREK[0] + FD_SPOT, math.PI) }
    if g.onfoot_mode {
        fmt.println("Controls: WASD/arrows move, Shift run/gait up, Ctrl/B gait down, Space/A jump, E/Y interact")
        if g.fd.on { fmt.println("Foot combat: F cut, G backhand, T overhead, Y thrust, H guard (+W high, A left, D right)") }
        fmt.println("X mounts nearby when standing still, otherwise run/gait up; Q/C or LB/RB snap, Z/X zoom, R/V or right-stick Y pitch")
    }
}

onfoot_horse_key_duration :: proc(g: ^Game, key: ve.R3D_Horse_Anim_Key) -> f32 {
    model := &g.assets[g.horse].model
    idle := model.clips[g.clip_horse_idle].duration
    if key.idle || key.halt || key.gait == .Halt { return max(idle, 0.001) }
    walk := model.clips[g.clip_horse_walk].duration
    gallop := model.clips[g.clip_horse_gallop].duration
    amount: f32
    switch key.gait {
    case .Halt, .Walk:
    case .Trot: amount = 1.0 / 3.0
    case .Canter: amount = 2.0 / 3.0
    case .Gallop: amount = 1
    }
    return max(math.lerp(walk, gallop, amount), 0.001)
}

onfoot_horse_sample_key :: proc(g: ^Game, key: ve.R3D_Horse_Anim_Key, phase: f32, scratch: []ve.R3D_Trs, out: []ve.R3D_Trs) {
    model := &g.assets[g.horse].model
    if key.idle || key.halt || key.gait == .Halt {
        clip := &model.clips[g.clip_horse_idle]
        ve.r3d_anim_clip_sample(&model.skeleton, clip, phase * clip.duration, true, out)
        return
    }
    walk := &model.clips[g.clip_horse_walk]
    gallop := &model.clips[g.clip_horse_gallop]
    amount: f32
    switch key.gait {
    case .Halt, .Walk:
    case .Trot: amount = 1.0 / 3.0
    case .Canter: amount = 2.0 / 3.0
    case .Gallop: amount = 1
    }
    ve.r3d_anim_clip_sample(&model.skeleton, walk, phase * walk.duration, true, out)
    if amount > 0 {
        ve.r3d_anim_clip_sample(&model.skeleton, gallop, phase * gallop.duration, true, scratch)
        ve.r3d_pose_blend(out, scratch, amount, out)
    }
}

onfoot_horse_pose :: proc(g: ^Game, dt: f32) {
    o := &g.of
    e := &g.of.run.extra.ride
    h := e.keeper.horse
    if !e.enabled || h == nil { return }
    model := &g.assets[g.horse].model
    if g.hmo.ready {
        // realistic horse: stride-matched gaits, planted hooves, lean (horse_motion.odin)
        hm_update(g, h.pos, h.yaw, h.speed, h.gait, dt)
        sound_hooves(g, g.hmo.phase, h.anim_key)
        return
    }
    n := len(model.skeleton.rest)
    if len(o.horse_scratch_a) != n { resize(&o.horse_scratch_a, n) }
    if len(o.horse_scratch_b) != n { resize(&o.horse_scratch_b, n) }
    if len(o.horse_scratch_c) != n { resize(&o.horse_scratch_c, n) }
    key := h.anim_key
    if !o.horse_anim_started {
        o.horse_key = key
        o.horse_previous_key = key
        o.horse_crossfade = 1
        o.horse_anim_started = true
    }
    if key != o.horse_key {
        o.horse_previous_key = o.horse_key
        o.horse_previous_phase = o.horse_phase
        o.horse_key = key
        o.horse_crossfade = 0
    }
    step := max(dt, 0)
    o.horse_phase += step * h.anim.rate / onfoot_horse_key_duration(g, key)
    o.horse_phase -= math.floor(o.horse_phase)
    if o.horse_crossfade < 1 {
        o.horse_previous_phase += step * h.anim.previous_rate / onfoot_horse_key_duration(g, o.horse_previous_key)
        o.horse_previous_phase -= math.floor(o.horse_previous_phase)
        o.horse_crossfade = min(1, o.horse_crossfade + step / ve.R3D_HORSE_ANIM_FADE_S)
    }
    onfoot_horse_sample_key(g, key, o.horse_phase, o.horse_scratch_a[:], g.horse_pose.local[:])
    if o.horse_crossfade < 1 {
        onfoot_horse_sample_key(g, o.horse_previous_key, o.horse_previous_phase, o.horse_scratch_b[:], o.horse_scratch_c[:])
        u := o.horse_crossfade
        ve.r3d_pose_blend(o.horse_scratch_c[:], g.horse_pose.local[:], u * u * (3 - 2 * u), g.horse_pose.local[:])
    }
    ve.r3d_model_pose_finish(&g.horse_pose, model)
    sound_hooves(g, o.horse_phase, key)
}

// Sync the rider model and the render camera to the controller.
onfoot_pose :: proc(g: ^Game, dt: f32) {
    k := &g.of.run.kcc
    g.pos = {k.pos.x, k.pos.z}
    g.feet_y = k.pos.y
    e := &g.of.run.extra.ride
    riding := e.enabled && e.ride.state != .On_Foot
    g.mounted = riding
    v := [2]f32{k.vel.x, k.vel.z}
    sp := linalg.length(v)
    if riding {
        g.heading = -e.ride.yaw - math.PI / 2
        g.of.face = g.heading
        if e.keeper.horse != nil { g.gait = int(e.keeper.horse.gait) }
    } else {
        if sp <= 0.2 && linalg.length([2]f32{k.wish.x, k.wish.z}) > 0.2 { v = {k.wish.x, k.wish.z} }
        if fd_squared(g) {
            // fencing: square to the sparring knight, whichever way the feet step (foot_duel.odin)
            g.of.face += clamp(ve.r3d_wrap_pi(fd_face_foe(g) - g.of.face), -10 * dt, 10 * dt)
        } else if linalg.length(v) > 0.2 {
            want := math.atan2(v.y, v.x)
            d := ve.r3d_wrap_pi(want - g.of.face)
            g.of.face += clamp(d, -12 * dt, 12 * dt)
        }
        g.heading = g.of.face
        state := ve.r3d_king3d_classify(sp, 0)
        g.gait = state == .Run ? 2 : (state == .Walk ? 1 : 0)
    }
    g.of.run.facing = g.of.face
    if g.bench_onfoot > 0 || !g.of.run.extra.anim.ready {
        step_sim(g, dt)
    } else {
        onfoot_horse_pose(g, dt)
        model := &g.assets[g.king].model
        king := &g.of.run.extra.anim.controller
        ve.r3d_king3d_evaluate(king, &g.king_pose, model)
        sb_begin(g) // the realistic knight: is the sword sheathed in this clip pose
        g.of.last_ik_error = 0
        if !riding && k.on_floor {
            if g.mmo.ready { kl_apply(g, dt) } // the realistic knight's weight: before the feet are grounded
            options := ve.r3d_king3d_ground_options(rider_matrix(g))
            grounded := ve.r3d_king3d_ground_ik(king, &g.king_pose, model, &g.of.fx.world, options)
            if grounded.solve.ok { g.of.last_ik_error = grounded.solve.max_error }
            kp_apply(g, dt) // the realistic knight: heel / toe pivot planting
            ka_apply(g) // ... arms clear of the armour
            fd_player_arms(g, dt) // ... fencing a sparring knight: the sword and shield arms (foot_duel.odin)
        } else {
            kp_reset(g)
        }
        rs_apply(g, dt) // the realistic knight seated: stirrups, reins
        mm_plan(g)
        mm_update(g, dt) // the realistic knight's mount / dismount
        mg_apply(g, dt) // ... the shield slung on the back and the surcoat panels lifted while climbing
        sb_apply(g, dt) // the scabbard hangs from the belt (on foot, climbing, seated)
        sk_apply(g, dt) // the surcoat back panels follow the thighs, or lift over the croup
        rider_rag_frame(g, dt) // knocked off: the ragdoll, then the get-up
        fd_pose(g, dt) // the sparring knight (foot_duel.odin)
    }
    ve.r3d_follow_apply(&g.of.run.cam, &g.cam)
}

onfoot_interactive :: proc(g: ^Game, dt: f32) {
    in_ := &g.e.input
    held :: proc(g: ^Game, name: string) -> bool { return ve.input_action_held(&g.of.controls, &g.e.input, name) }
    pressed :: proc(g: ^Game, name: string) -> bool { return ve.input_action_pressed(&g.of.controls, &g.e.input, name) }
    mv: [2]f32
    if held(g, "move_up") { mv.y += 1 }
    if held(g, "move_down") { mv.y -= 1 }
    if held(g, "move_right") { mv.x += 1 }
    if held(g, "move_left") { mv.x -= 1 }
    // keyboard and stick are not summed (they could cancel or add up past a
    // full push): the stronger of the two (after the deadzone) drives
    if in_.pad != nil {
        stick := [2]f32{onfoot_axis(in_.pad, .LEFTX), -onfoot_axis(in_.pad, .LEFTY)}
        if linalg.length(ve.r3d_radial_deadzone(stick, 0.2)) > linalg.length(ve.r3d_radial_deadzone(mv, 0.2)) { mv = stick }
    }
    c := &g.of.run.cam
    e := &g.of.run.extra.ride
    riding := e.enabled && e.ride.state != .On_Foot
    if riding && ve.input_is_key_pressed(in_, .K) {
        fwd, left := rider_axes(g)
        rider_knock_off(g, -fwd * 520 - left * 160 + {0, 140, 0})
        riding = false
    }
    if rider_down(g) { mv = {} } // on the ground or getting up: no control
    if pressed(g, "snap_left") { ve.r3d_follow_request_snap(c, -1) }
    if pressed(g, "snap_right") { ve.r3d_follow_request_snap(c, 1) }
    if in_.pad != nil {
        rx := onfoot_axis(in_.pad, .RIGHTX)
        if g.of.pad_snap == 0 && abs(rx) >= 0.65 {
            g.of.pad_snap = rx > 0 ? 1 : -1
            ve.r3d_follow_request_snap(c, g.of.pad_snap)
        } else if g.of.pad_snap != 0 && abs(rx) <= 0.35 {
            g.of.pad_snap = 0
        }
        ry := onfoot_axis(in_.pad, .RIGHTY)
        if riding && abs(ry) > 0.2 { ve.r3d_follow_add_riding_pitch(c, ry * 30 * dt) }
    } else {
        g.of.pad_snap = 0
    }
    if riding && held(g, "pitch_up") { ve.r3d_follow_add_riding_pitch(c, -30 * dt) }
    if riding && held(g, "pitch_down") { ve.r3d_follow_add_riding_pitch(c, 30 * dt) }
    if held(g, "zoom_in") { ve.r3d_follow_add_zoom(c, -10 * dt) }
    if held(g, "zoom_out") { ve.r3d_follow_add_zoom(c, 10 * dt) }
    near_horse := e.enabled && ve.r3d_ride_can_mount(&e.ride, &g.of.fx.world)
    // Pad X is also run: it only mounts from a standstill, so running past the
    // horse with X held never mounts by accident (Y / E always interact).
    standing := linalg.length(ve.r3d_radial_deadzone(mv, 0.2)) < 0.01
    g.of.pending_interact |= pressed(g, "interact") || (!riding && near_horse && standing && pressed(g, "mount"))
    g.of.pending_jump |= !riding && pressed(g, "jump")
    g.of.pending_gait_up |= riding && pressed(g, "gait_up")
    g.of.pending_gait_down |= riding && pressed(g, "gait_down")
    run := held(g, "run")
    filtered := ve.r3d_radial_deadzone(mv, 0.2)
    magnitude := linalg.length(filtered)
    if riding && e.keeper.horse != nil && g.of.gait_cooldown <= 0 {
        gait := int(e.keeper.horse.gait)
        if magnitude > 0.85 && gait < int(ve.R3D_Horse_Gait.Gallop) {
            g.of.pending_gait_up = true
            g.of.gait_cooldown = 0.35
        } else if magnitude > 0.1 && magnitude < 0.35 && gait > int(ve.R3D_Horse_Gait.Walk) {
            g.of.pending_gait_down = true
            g.of.gait_cooldown = 0.35
        }
    }
    // foot combat (foot_duel.odin): blows on F / G / T / Y, guard held on H (+W high, A left, D right)
    if g.fd.on && !riding {
        fp := &g.fd.pending
        for k in ([4]struct{ name: string, dir: ve.Duel_Dir }{{"duel_cut", .Right}, {"duel_backhand", .Left}, {"duel_overhead", .Over}, {"duel_thrust", .Thrust}}) {
            if pressed(g, k.name) { fp.attack, fp.dir = true, k.dir }
        }
        fp.guard = held(g, "duel_guard")
        fp.side = .Left
        switch {
        case mv.y > 0.5: fp.side = .High
        case mv.x < -0.5: fp.side = .Left
        case mv.x > 0.5: fp.side = .Right
        }
        if fp.guard || fd_squared(g) { mv *= 0.5 } // fencing steps: short and deliberate
    }
    op := onfoot.Op{kind = .Hold, seg = "play"}
    g.of.acc += dt
    for g.of.acc >= onfoot.DT {
        g.of.acc -= onfoot.DT
        g.of.gait_cooldown = max(0, g.of.gait_cooldown - onfoot.DT)
        if g.of.pending_jump && !riding {
            ve.r3d_kcc_request_jump(&g.of.run.kcc)
            g.of.pending_jump = false
        }
        ride_input := ve.R3D_Ride_Input{}
        if riding {
            steer := ve.r3d_move_direction(filtered, ve.r3d_follow_displayed_yaw(c))
            brake := false
            if e.keeper.horse != nil && linalg.length(steer) > 0.1 && e.keeper.horse.speed > 0.05 {
                if linalg.dot(linalg.normalize(steer), ve.r3d_horse_forward(e.keeper.horse.yaw)) < -0.5 {
                    steer = {}
                    brake = true
                }
            }
            ride_input = {steer = steer, gait_up = g.of.pending_gait_up, gait_down = g.of.pending_gait_down, brake = brake, interact = g.of.pending_interact}
        } else {
            ride_input.interact = g.of.pending_interact
        }
        g.of.pending_interact = false
        g.of.pending_gait_up = false
        g.of.pending_gait_down = false
        onfoot.step_with_ride(&g.of.run, &op, filtered, run, magnitude > 0.01, ride_input)
        fd_step(g, g.fd.pending)
        g.fd.pending.attack = false
        sound_after_step(g)
        riding = e.enabled && e.ride.state != .On_Foot
        if len(g.of.run.rows) > 4096 {
            clear(&g.of.run.rows)
            clear(&g.of.run.extra.anim.rows)
            clear(&g.of.run.extra.ride.rows)
        }
    }
    onfoot_pose(g, dt)
}

onfoot_shot_hook :: proc(r: ^onfoot.Run, op: ^onfoot.Op) -> bool {
    g := cast(^Game)r.user
    if op.kind != .Shot {
        onfoot_pose(g, onfoot.DT)
        return true
    }
    if linalg.length(op.dir) > 0.01 { g.of.face = math.atan2(op.dir.y, op.dir.x) }
    onfoot_pose(g, 0)
    if (op.name == "3d3b-mid-jump" || op.name == "3d4-mid-jump") && (r.kcc.on_floor || r.kcc.air_s < 0.2) { g.of.shot_failed = true }
    if op.name == "3d4-mid-jump" && r.extra.anim.controller.jump == .None { g.of.shot_failed = true }
    if op.name == "3d4-walking" && r.extra.anim.controller.state != .Walk { g.of.shot_failed = true }
    if op.name == "3d4-gallop" {
        h := r.extra.ride.keeper.horse
        if h == nil || r.extra.ride.ride.state != .Mounted || h.gait != .Gallop || h.speed < 11.8 { g.of.shot_failed = true }
    }
    if op.name == "3d4-dismount" && (r.extra.ride.ride.state != .On_Foot || r.extra.ride.ride.dismounts < 1 || r.extra.ride.keeper.horse == nil) { g.of.shot_failed = true }
    if op.name == "3d3b-slope" {
        slope := math.to_degrees(math.acos(clamp(r.kcc.floor_n.y, -1, 1)))
        if !r.kcc.on_floor || slope < 20 { g.of.shot_failed = true }
    }
    draw_world_settled(g)
    path := fmt.tprintf("%s/%s.png", g.onfoot_shots, op.name)
    if !save_png(g, path) { g.of.shot_failed = true }
    g.of.shots += 1
    // the same moment from a close third-person camera (marketing framing)
    saved_cam := g.cam
    close_camera(g, g.mounted)
    draw_world_settled(g)
    if !save_png(g, fmt.tprintf("%s/%s-close.png", g.onfoot_shots, op.name)) { g.of.shot_failed = true }
    g.of.shots += 1
    g.cam = saved_cam
    gait, speed := -1, f32(0)
    if r.extra.ride.keeper.horse != nil { gait, speed = int(r.extra.ride.keeper.horse.gait), r.extra.ride.keeper.horse.speed }
    fmt.printfln("templar_valley: %s pos=%v on_floor=%v air=%.3f s ride=%s gait=%d speed=%.3f", op.name, r.kcc.pos, r.kcc.on_floor, r.kcc.air_s, onfoot.ride_mount_state(r), gait, speed)
    return !g.of.shot_failed
}

// Over-the-shoulder camera: behind the character and a little to its right,
// framing it from the knees up against the valley (mounted: further back).
close_camera :: proc(g: ^Game, mounted: bool) {
    m := rider_matrix(g)
    root := [3]f32{m[0, 3], m[1, 3], m[2, 3]}
    fwd := linalg.normalize0([3]f32{m[0, 2], 0, m[2, 2]})
    right := [3]f32{-fwd.z, 0, fwd.x}
    a := math.to_radians(f32(155))
    dir := fwd * math.cos(a) + right * math.sin(a)
    target := root + {0, mounted ? 2.0 : 1.35, 0} + fwd * (mounted ? 2.5 : 1.5)
    eye := root + dir * (mounted ? 6.0 : 3.4) + {0, mounted ? 2.9 : 1.9, 0}
    // keep the eye above the ground on slopes
    eye.y = max(eye.y, ve.r3d_hf_height(&g.hf, eye.x, eye.z) + 0.6)
    d := linalg.normalize(target - eye)
    g.cam.position = eye
    g.cam.yaw = math.atan2(d.x, -d.z)
    g.cam.pitch = math.asin(clamp(d.y, -1, 1))
}

onfoot_shots_run :: proc(g: ^Game) -> bool {
    r := &g.of.run
    r.user = g
    r.on_step = onfoot_shot_hook
    g.of.shots = 0
    g.of.shot_failed = false
    best := max(f32)
    house := -1
    for &p, i in g.props {
        if p.kind != 'b' { continue }
        d := linalg.length([2]f32{p.center.x, p.center.z} - TREK[0])
        if d < best { best = d; house = i }
    }
    if house < 0 { fmt.eprintln("templar_valley: no house for on-foot shots"); return false }
    p := &g.props[house]
    a := g.assets[p.asset]
    _, lo, hi := box_corners(p.mat, a.bmin, a.bmax)
    center := [2]f32{(lo.x + hi.x) * 0.5, (lo.z + hi.z) * 0.5}
    away := TREK[0] - center
    if linalg.length(away) < 0.01 { away = {1, 0} }
    away = linalg.normalize(away)
    offset := max(hi.x - lo.x, hi.z - lo.z) * 0.5 + 6
    spawn := center + away * offset
    spawn_y := ve.r3d_hf_height(&g.hf, spawn.x, spawn.y)
    yaw := int(math.round(math.atan2(away.x, away.y) / (math.PI / 4)))
    forward := -away
    ops := make([dynamic]onfoot.Op, context.temp_allocator)
    append(&ops, onfoot.Op{kind = .Reset, at = {spawn.x, spawn_y, spawn.y}, yaw = yaw, zoom = 14, seg = "shots_reset"})
    append(&ops, onfoot.idle(0.6, "shots_standing"))
    append(&ops, onfoot.Op{kind = .Shot, name = "3d3b-standing", dir = forward})
    append(&ops, onfoot.Op{kind = .Hold, move = {0, 1}, pad = true, secs = 0.9, seg = "shots_walking"})
    append(&ops, onfoot.Op{kind = .Shot, name = "3d3b-walking-house", dir = forward})
    append(&ops, onfoot.Op{kind = .Shot, name = "3d4-walking", dir = forward})
    append(&ops, onfoot.jump_move(forward, 0.42, false, "shots_jump"))
    append(&ops, onfoot.Op{kind = .Shot, name = "3d3b-mid-jump", dir = forward})
    append(&ops, onfoot.Op{kind = .Shot, name = "3d4-mid-jump", dir = forward})
    append(&ops, onfoot.Op{kind = .Hold, move = {0, 1}, pad = true, secs = 0.8, seg = "shots_landing"})
    at, up, slope_ok := find_slope_spot(g)
    if !slope_ok { fmt.eprintln("templar_valley: no slope for on-foot shots"); return false }
    slope_yaw := int(math.round(math.atan2(-up.x, -up.y) / (math.PI / 4)))
    append(&ops, onfoot.Op{kind = .Reset, at = {at.x, ve.r3d_hf_height(&g.hf, at.x, at.y), at.y}, yaw = slope_yaw, zoom = 14, seg = "shots_slope_reset"})
    append(&ops, onfoot.idle(0.5, "shots_slope_settle"))
    append(&ops, onfoot.Op{kind = .Hold, move = {0, 1}, pad = true, secs = 0.8, seg = "shots_slope"})
    append(&ops, onfoot.Op{kind = .Shot, name = "3d3b-slope", dir = up})
    ride_start := TREK[0]
    append(&ops, onfoot.ride_valley_reset(&g.hf, ride_start))
    append(&ops, onfoot.ride_valley_horse(&g.hf, ride_start + {0, -2}))
    append(&ops, onfoot.idle(0.3, "shots_mount_settle"))
    append(&ops, onfoot.ride_mount("shots_mount"))
    append(&ops, onfoot.ride_valley_to(ride_start + {75, 0}, 4, 2, "shots_gallop", true))
    append(&ops, onfoot.Op{kind = .Shot, name = "3d4-gallop", dir = {1, 0}})
    append(&ops, onfoot.ride_brake(2, "shots_brake"))
    append(&ops, onfoot.ride_dismount("shots_dismount"))
    append(&ops, onfoot.Op{kind = .Shot, name = "3d4-dismount", dir = {1, 0}})
    ok := onfoot.run_ops(r, ops[:])
    r.on_step = nil
    fmt.printfln("templar_valley: %d on-foot valley shots", g.of.shots)
    return ok && !g.of.shot_failed && g.of.shots == 8
}

// --bench-onfoot: one frame per 60 Hz sim step along the valley trek.
@(private="file")
bench_hook :: proc(r: ^onfoot.Run, op: ^onfoot.Op) -> bool {
    g := cast(^Game)r.user
    append(&g.of.step_ms, time.duration_milliseconds(time.tick_since(time.Tick{_nsec = g.of_t0})))
    onfoot_pose(g, onfoot.DT)
    t0 := time.tick_now()
    draw_world(g)
    append(&g.cpu_ms, time.duration_milliseconds(time.tick_since(t0)))
    gl.Finish()
    append(&g.frame_ms, time.duration_milliseconds(time.tick_since(t0)))
    g.frame += 1
    g.of_t0 = time.tick_now()._nsec
    return g.frame < g.bench_onfoot
}

onfoot_bench :: proc(g: ^Game) {
    r := &g.of.run
    r.user = g
    r.on_step = bench_hook
    g.of_t0 = time.tick_now()._nsec
    onfoot.run_ops(r, g.of.ops[:])
    ms := g.frame_ms[bench_warmup(len(g.frame_ms)):]
    if len(ms) == 0 { fmt.println("BENCH templar_valley_onfoot frames=0"); return }
    sorted := slice.clone(ms, context.temp_allocator)
    slice.sort(sorted)
    sum, csum, ssum: f64
    for v in ms { sum += v }
    for v in g.cpu_ms[bench_warmup(len(g.cpu_ms)):] { csum += v }
    for v in g.of.step_ms { ssum += v }
    n := f64(max(len(ms), 1))
    pct :: proc(s: []f64, p: f64) -> f64 { return s[min(int(p * f64(len(s))), len(s) - 1)] }
    fmt.printfln("BENCH templar_valley_onfoot %dx%d frames=%d avg_ms=%.2f cpu_submit_ms=%.2f sim_step_ms=%.3f p50=%.2f p95=%.2f p99=%.2f max=%.2f fps_avg=%.1f dist_m=%.1f trees=%d buildings=%d",
        g.r.width, g.r.height, len(ms), sum / n, csum / n, ssum / f64(max(len(g.of.step_ms), 1)), pct(sorted, 0.5), pct(sorted, 0.95), pct(sorted, 0.99), sorted[len(sorted) - 1],
        1000.0 * n / sum, r.sum.dist_m, g.stats.trees, g.stats.buildings)
    prof_print(&g.prof, "onfoot")
}

// Draw faded props (after the opaque instanced pass), alpha-blended.
// Fade_Mode switches how faded occluders draw (the leg-shot fade check
// renders all three and compares): .Normal = screen-door fade, .Solid = as
// if not faded, .Hidden = not drawn, .Blend = the old alpha-blend path
// (--fade-blend; kept to show what the check catches).
Fade_Mode :: enum { Normal, Solid, Hidden, Blend }
fade_mode: Fade_Mode
fade_force: f32 // > 0: every faded occluder at this alpha (the fade check)

draw_faded_props :: proc(g: ^Game) {
    if fade_mode == .Hidden { return }
    for f in g.of.faded {
        p := &g.props[f.prop]
        a := g.assets[p.asset]
        alpha := fade_mode == .Solid ? 1 : (fade_force > 0 ? fade_force : f.alpha)
        if fade_mode == .Blend { draw_model_blend(g.r, &g.pbr, &a.gl, &a.pose, p.mat, alpha); continue }
        draw_model_alpha(g.r, &g.pbr, &a.gl, &a.pose, p.mat, alpha)
    }
}

@(private="file")
draw_model_blend :: proc(r: ^ve.GL3D_Renderer, pbr: ^ve.GL3D_Pbr, gm: ^ve.GL3D_Model, pose: ^ve.R3D_Model_Pose, m: linalg.Matrix4f32, alpha: f32) {
    if alpha <= 0.01 { return }
    mats := gm.src.materials[:]
    Saved :: struct { mode: ve.R3D_Alpha_Mode, a: f32 }
    saved := make([]Saved, len(mats), context.temp_allocator)
    for &mt, i in mats {
        saved[i] = {mt.alpha_mode, mt.base_color.w}
        if alpha < 0.999 { mt.alpha_mode = .Blend; mt.base_color.w *= alpha }
    }
    ve.gl3d_pbr_draw_model(r, pbr, gm, pose, m)
    for &mt, i in mats { mt.alpha_mode = saved[i].mode; mt.base_color.w = saved[i].a }
}

// Faded occluders (and the horse while the camera sits inside it) use a
// screen-door dither instead of alpha blending: the surviving pixels are the
// solid material (albedo, normal and detail maps, shadows received, depth for
// SSAO/fog/TAA), so a faded tree reads as a thinned tree, not a grey ghost.
// Shadow casting is unchanged (the caster lists ignore the fade).
draw_model_alpha :: proc(r: ^ve.GL3D_Renderer, pbr: ^ve.GL3D_Pbr, gm: ^ve.GL3D_Model, pose: ^ve.R3D_Model_Pose, m: linalg.Matrix4f32, alpha: f32) {
    if alpha <= 0.01 { return }
    pbr.fade = alpha < 0.999 ? alpha : 1
    ve.gl3d_pbr_draw_model(r, pbr, gm, pose, m)
    pbr.fade = 1
}
