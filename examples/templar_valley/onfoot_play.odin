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
        if prim.skin >= 0 { continue }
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

Tree_Trunk :: struct {
    center: [2]f32,
    y0, y1, r0, r1: f32,
}

@(private="file")
radial_percentile :: proc(values: ^[dynamic]f32, q: f32) -> f32 {
    if len(values) == 0 { return 0 }
    slice.sort(values[:])
    return values[clamp(int(q * f32(len(values) - 1)), 0, len(values) - 1)]
}

@(private="file")
tree_trunk_profile :: proc(a: ^Asset) -> (profile: Tree_Trunk) {
    prim := &a.model.prims[0]
    local := linalg.MATRIX4F32_IDENTITY
    if prim.node >= 0 { local = a.pose.global[prim.node] }
    _, lo, hi := box_corners(local, prim.bounds_min, prim.bounds_max)
    profile.y0, profile.y1 = lo.y, hi.y
    h := max(hi.y - lo.y, 0.001)
    base_lo, base_hi := lo.y + 0.10 * h, lo.y + 0.25 * h
    center: [3]f32
    count := 0
    for v in prim.vertices {
        p := ve.r3d_mat4_transform_point(local, v.pos)
        if p.y >= base_lo && p.y <= base_hi { center += p; count += 1 }
    }
    if count > 0 { center /= f32(count) } else { center = (lo + hi) * 0.5 }
    profile.center = {center.x, center.z}
    bottom, top: [dynamic]f32
    defer delete(bottom)
    defer delete(top)
    for v in prim.vertices {
        p := ve.r3d_mat4_transform_point(local, v.pos)
        d := linalg.length([2]f32{p.x - center.x, p.z - center.z})
        if p.y >= base_lo && p.y <= base_hi { append(&bottom, d) }
        if p.y >= lo.y + 0.30 * h && p.y <= lo.y + 0.45 * h { append(&top, d) }
    }
    profile.r0 = max(radial_percentile(&bottom, 0.75), 0.01)
    kept := 0
    for d in top {
        if d <= profile.r0 { top[kept] = d; kept += 1 }
    }
    resize(&top, kept)
    profile.r1 = radial_percentile(&top, 0.5)
    if profile.r1 <= 0.001 { profile.r1 = 0.65 * profile.r0 }
    profile.r1 = clamp(profile.r1, 0.01, profile.r0)
    return
}

@(private="file")
add_trunk_cylinder :: proc(tris: ^[dynamic]ve.R3D_Tri, instance: linalg.Matrix4f32, profile: Tree_Trunk, mask: u32) {
    N :: 8
    bottom, top: [N][3]f32
    for j in 0 ..< N {
        a := math.TAU * f32(j) / N
        c, s := math.cos(a), math.sin(a)
        bottom[j] = ve.r3d_mat4_transform_point(instance, {profile.center.x + c * profile.r0, profile.y0, profile.center.y + s * profile.r0})
        top[j] = ve.r3d_mat4_transform_point(instance, {profile.center.x + c * profile.r1, profile.y1, profile.center.y + s * profile.r1})
    }
    bc := ve.r3d_mat4_transform_point(instance, {profile.center.x, profile.y0, profile.center.y})
    tc := ve.r3d_mat4_transform_point(instance, {profile.center.x, profile.y1, profile.center.y})
    for j in 0 ..< N {
        n := (j + 1) % N
        append(tris, ve.r3d_tri_make(bottom[j], top[j], top[n], mask), ve.r3d_tri_make(bottom[j], top[n], bottom[n], mask))
    }
    for j in 1 ..< N - 1 {
        append(tris, ve.r3d_tri_make(tc, top[j + 1], top[j], mask), ve.r3d_tri_make(bc, bottom[j], bottom[j + 1], mask))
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
            case 'b':
                add_model_tris(&local_tris, a, linalg.MATRIX4F32_IDENTITY, ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA)
            case 't':
                profile := tree_trunk_profile(a)
                add_trunk_cylinder(&local_tris, linalg.MATRIX4F32_IDENTITY, profile, ve.R3D_COL_PLAYER | ve.R3D_COL_CAMERA)
                fmt.printfln("templar_valley: %s trunk radii %.3f -> %.3f m, height %.3f m", a.name, profile.r0, profile.r1, profile.y1 - profile.y0)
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
    ve.r3d_world_destroy(&o.fx.world)
    ve.r3d_occlusion_destroy(&o.fx.occ)
    delete(o.prop_occ)
    delete(o.ops)
    delete(o.faded)
    delete(o.step_ms)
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
                if linalg.length([2]f32{p.center.x - x, p.center.z - z}) < 10 + p.radius { good = false; break }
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

// --fixture: returns the process exit code.
run_fixture_headless :: proc(g: ^Game, which: string, csv_dir: string) -> int {
    if len(csv_dir) > 0 { os.make_directory(csv_dir) }
    names := which == "all" ? []string{"fixture", "hill", "jump", "occlusion", "valley"} : []string{which}
    failed := 0
    for name in names {
        r: onfoot.Run
        t0 := time.tick_now()
        ok: bool
        if name == "valley" {
            if !os.exists(FETCHED) { fmt.println("ROUTE valley: SKIP (assets not fetched)"); continue }
            valley_headless_init(g)
            build_valley_onfoot(g)
            onfoot.run_init(&r, &g.of.fx, "valley")
            r.snap_every_s = 3
            r.zoom_every_s = 9
            route_valley(g, &g.of.ops)
            fmt.printfln("  valley setup (terrain, props, colliders, slope search) %.0f ms", time.duration_milliseconds(time.tick_since(t0)))
            t0 = time.tick_now()
            ok = onfoot.run_ops(&r, g.of.ops[:])
            if ok { judge_valley(&r) }
        } else {
            fx: onfoot.Fixture
            onfoot.fixture_init(&fx)
            ok = onfoot.run_route(&r, &fx, name)
            defer onfoot.fixture_destroy(&fx)
        }
        ms := time.duration_milliseconds(time.tick_since(t0))
        if !ok { fmt.eprintln("templar_valley: unknown route", name); failed += 1; continue }
        onfoot.print_checks(&r)
        fmt.printfln("  sim cost %.1f ms wall for %d steps (%.4f ms/step)", ms, len(r.rows), ms / f64(max(len(r.rows), 1)))
        if !onfoot.all_ok(&r) { failed += 1 }
        if len(csv_dir) > 0 { onfoot.write_csv(&r, fmt.tprintf("%s/onfoot-%s.csv", csv_dir, name)) }
        onfoot.run_destroy(&r)
        free_all(context.temp_allocator)
    }
    fmt.printfln("FIXTURE %s", failed == 0 ? "PASS" : "FAIL")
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
                fmt.println("Gamepad disconnected; keyboard controls remain active")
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
    onfoot.run_init(&g.of.run, &g.of.fx, "valley")
    g.of.run.snap_every_s = 3
    g.of.run.zoom_every_s = 9
    if g.bench_onfoot > 0 {
        route_valley(g, &g.of.ops)
    } else {
        start := TREK[0]
        append(&g.of.ops, onfoot.Op{kind = .Reset, at = {start.x, ve.r3d_hf_height(&g.hf, start.x, start.y), start.y}, yaw = 0, zoom = 14})
        onfoot.run_ops(&g.of.run, g.of.ops[:])
    }
    g.mounted = false
    g.follow = true
    g.use_feet = true
    if g.onfoot_mode {
        fmt.println("On-foot controls: WASD/arrows move, Shift run, Space jump, Q/E snap, Z/X zoom, Esc quit")
        fmt.println("Gamepad controls: left stick move, X run, A jump, right stick or LB/RB snap")
    }
}

// Sync the rider model and the render camera to the controller.
onfoot_pose :: proc(g: ^Game, dt: f32) {
    k := &g.of.run.kcc
    g.pos = {k.pos.x, k.pos.z}
    g.feet_y = k.pos.y
    v := [2]f32{k.vel.x, k.vel.z}
    sp := linalg.length(v)
    if sp > 0.2 {
        want := math.atan2(v.y, v.x)
        d := ve.r3d_wrap_pi(want - g.of.face)
        g.of.face += clamp(d, -12 * dt, 12 * dt)
    }
    g.heading = g.of.face
    g.gait = sp > 0.3 ? 1 : 0
    step_sim(g, dt)
    ve.r3d_follow_apply(&g.of.run.cam, &g.cam)
}

onfoot_interactive :: proc(g: ^Game, dt: f32) {
    in_ := &g.e.input
    mv: [2]f32
    if ve.input_is_key_held(in_, .W) || ve.input_is_key_held(in_, .UP) { mv.y += 1 }
    if ve.input_is_key_held(in_, .S) || ve.input_is_key_held(in_, .DOWN) { mv.y -= 1 }
    if ve.input_is_key_held(in_, .D) || ve.input_is_key_held(in_, .RIGHT) { mv.x += 1 }
    if ve.input_is_key_held(in_, .A) || ve.input_is_key_held(in_, .LEFT) { mv.x -= 1 }
    if in_.pad != nil {
        mv += {onfoot_axis(in_.pad, .LEFTX), -onfoot_axis(in_.pad, .LEFTY)}
    }
    c := &g.of.run.cam
    if ve.input_is_key_pressed(in_, .Q) || ve.input_pad_pressed(in_, .LEFTSHOULDER) { ve.r3d_follow_request_snap(c, -1) }
    if ve.input_is_key_pressed(in_, .E) || ve.input_pad_pressed(in_, .RIGHTSHOULDER) { ve.r3d_follow_request_snap(c, 1) }
    if in_.pad != nil {
        rx := onfoot_axis(in_.pad, .RIGHTX)
        if g.of.pad_snap == 0 && abs(rx) >= 0.65 {
            g.of.pad_snap = rx > 0 ? 1 : -1
            ve.r3d_follow_request_snap(c, g.of.pad_snap)
        } else if g.of.pad_snap != 0 && abs(rx) <= 0.35 {
            g.of.pad_snap = 0
        }
    } else {
        g.of.pad_snap = 0
    }
    if ve.input_is_key_held(in_, .Z) { ve.r3d_follow_add_zoom(c, -10 * dt) }
    if ve.input_is_key_held(in_, .X) { ve.r3d_follow_add_zoom(c, 10 * dt) }
    run := ve.input_is_key_held(in_, .LSHIFT) || ve.input_pad_held(in_, .X)
    if ve.input_is_key_pressed(in_, .SPACE) || ve.input_pad_pressed(in_, .A) { ve.r3d_kcc_request_jump(&g.of.run.kcc) }
    op := onfoot.Op{kind = .Hold, seg = "play"}
    g.of.acc += dt
    for g.of.acc >= onfoot.DT {
        g.of.acc -= onfoot.DT
        onfoot.step(&g.of.run, &op, ve.r3d_radial_deadzone(mv, 0.2), run, mv != {})
        if len(g.of.run.rows) > 4096 { clear(&g.of.run.rows) }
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
    if op.name == "3d3b-mid-jump" && (r.kcc.on_floor || r.kcc.air_s < 0.2) { g.of.shot_failed = true }
    if op.name == "3d3b-slope" {
        slope := math.to_degrees(math.acos(clamp(r.kcc.floor_n.y, -1, 1)))
        if !r.kcc.on_floor || slope < 20 { g.of.shot_failed = true }
    }
    draw_world(g)
    path := fmt.tprintf("%s/%s.png", g.onfoot_shots, op.name)
    if !save_png(g, path) { g.of.shot_failed = true }
    g.of.shots += 1
    fmt.printfln("templar_valley: %s pos=%v on_floor=%v air=%.3f s", op.name, r.kcc.pos, r.kcc.on_floor, r.kcc.air_s)
    return !g.of.shot_failed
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
    append(&ops, onfoot.jump_move(forward, 0.42, false, "shots_jump"))
    append(&ops, onfoot.Op{kind = .Shot, name = "3d3b-mid-jump", dir = forward})
    append(&ops, onfoot.Op{kind = .Hold, move = {0, 1}, pad = true, secs = 0.8, seg = "shots_landing"})
    at, up, slope_ok := find_slope_spot(g)
    if !slope_ok { fmt.eprintln("templar_valley: no slope for on-foot shots"); return false }
    slope_yaw := int(math.round(math.atan2(-up.x, -up.y) / (math.PI / 4)))
    append(&ops, onfoot.Op{kind = .Reset, at = {at.x, ve.r3d_hf_height(&g.hf, at.x, at.y), at.y}, yaw = slope_yaw, zoom = 14, seg = "shots_slope_reset"})
    append(&ops, onfoot.idle(0.5, "shots_slope_settle"))
    append(&ops, onfoot.Op{kind = .Hold, move = {0, 1}, pad = true, secs = 0.8, seg = "shots_slope"})
    append(&ops, onfoot.Op{kind = .Shot, name = "3d3b-slope", dir = up})
    ok := onfoot.run_ops(r, ops[:])
    r.on_step = nil
    fmt.printfln("templar_valley: %d on-foot valley shots", g.of.shots)
    return ok && !g.of.shot_failed && g.of.shots == 4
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
    ms := g.frame_ms[min(10, len(g.frame_ms)):]
    sorted := slice.clone(ms, context.temp_allocator)
    slice.sort(sorted)
    sum, csum, ssum: f64
    for v in ms { sum += v }
    for v in g.cpu_ms[min(10, len(g.cpu_ms)):] { csum += v }
    for v in g.of.step_ms { ssum += v }
    n := f64(max(len(ms), 1))
    pct :: proc(s: []f64, p: f64) -> f64 { return s[min(int(p * f64(len(s))), len(s) - 1)] }
    fmt.printfln("BENCH templar_valley_onfoot %dx%d frames=%d avg_ms=%.2f cpu_submit_ms=%.2f sim_step_ms=%.3f p50=%.2f p95=%.2f p99=%.2f max=%.2f fps_avg=%.1f dist_m=%.1f trees=%d buildings=%d",
        g.r.width, g.r.height, len(ms), sum / n, csum / n, ssum / f64(max(len(g.of.step_ms), 1)), pct(sorted, 0.5), pct(sorted, 0.95), pct(sorted, 0.99), sorted[len(sorted) - 1],
        1000.0 * n / sum, r.sum.dist_m, g.stats.trees, g.stats.buildings)
}

// Draw faded props (after the opaque instanced pass), alpha-blended.
draw_faded_props :: proc(g: ^Game) {
    for f in g.of.faded {
        p := &g.props[f.prop]
        a := g.assets[p.asset]
        draw_model_alpha(g.r, &g.pbr, &a.gl, &a.pose, p.mat, f.alpha)
    }
}

draw_model_alpha :: proc(r: ^ve.GL3D_Renderer, pbr: ^ve.GL3D_Pbr, gm: ^ve.GL3D_Model, pose: ^ve.R3D_Model_Pose, m: linalg.Matrix4f32, alpha: f32) {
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
