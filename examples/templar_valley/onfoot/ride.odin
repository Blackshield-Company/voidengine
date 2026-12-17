package onfoot

import "core:fmt"
import "core:math"
import "core:math/linalg"
import ve "../../../src/core"

Horse_Asset_Metadata :: struct {
    triangles, bones: int,
}

Horse_Row :: struct {
    t: f32,
    seg: string,
    present, ridden: bool,
    mount_state: string,
    gait: int,
    speed_mps, actual_speed_mps: f32,
    pos: [3]f32,
    yaw: f32,
    on_floor: bool,
    air_s, floor_deg: f32,
    stop_reason: string,
    edge_stops, gait_changes: int,
    stashes, restores: int,
    cell_loaded: bool,
    fade_alpha: f32,
    fade_state: ve.R3D_Horse_Fade_State,
    anim_rate, anim_idle, anim_walk, anim_gallop, anim_fade: f32,
    anim_weights: [4]f32,
    pen_m: f32,
}

Ride_Stats :: struct {
    metadata: Horse_Asset_Metadata,
    gait_s: [5]f32,
    max_speed_mps, max_air_s, distance_m, penetration_max_m: f32,
    low_pitch_s: f32,
    stop_reasons: [6]int,
    last_reason: ve.R3D_Horse_Stop_Reason,
    last_pos: [3]f32,
    have_last, last_present: bool,
    turn_ratio_min: f32,
    have_turn_ratio: bool,
    penetration_seg: string,
    evicted_while_stashed, falls: int,
}

Ride_Extra :: struct {
    enabled: bool,
    world: ^ve.R3D_Collision_World,
    hf: ^ve.R3D_Heightfield,
    occ: ^ve.R3D_Occlusion,
    horse: ve.R3D_Horse,
    ride: ve.R3D_Ride,
    keeper: ve.R3D_Horse_Keeper,
    rows: [dynamic]Horse_Row,
    stats: Ride_Stats,
    fixture_volumes: [1]ve.R3D_Horse_Volume,
    tap_s, down_s: f32,
    horse_cell_loaded: bool,
    // a horse that lost its rider (ride_loose) runs on along loose_dir for
    // loose_s, dropping a gait every RIDE_LOOSE_GAIT_S, then halts as usual
    loose_s, loose_t: f32,
    loose_dir: [3]f32,
}

RIDE_LOOSE_GAIT_S :: f32(0.7)

// The rider is gone without a dismount (thrown, knocked off): the horse runs
// on for `secs` and slows down instead of braking at once.
ride_loose :: proc(r: ^Run, secs: f32) {
    e := &r.extra.ride
    h := e.keeper.horse
    ride_reset(r)
    if h == nil || secs <= 0 { return }
    e.loose_s, e.loose_t = secs, 0
    e.loose_dir = ve.r3d_horse_forward(h.yaw)
}

Ride_Route_Config :: struct {
    fixture: ^Fixture,
    world: ^ve.R3D_Collision_World,
    heightfield: ^ve.R3D_Heightfield,
    occlusion: ^ve.R3D_Occlusion,
    trek: [][2]f32,
    rider_model: ^ve.R3D_Model,
    horse_model: ^ve.R3D_Model,
    horse_metadata: Horse_Asset_Metadata,
    no_horse_volumes: []ve.R3D_Horse_Volume,
    blocked_at: ve.R3D_Horse_Blocked_Proc,
    blocked_user: rawptr,
    snap_every_s, zoom_every_s: f32,
}

horse_asset_metadata :: proc(model: ^ve.R3D_Model) -> (m: Horse_Asset_Metadata) {
    if model == nil { return }
    for p in model.prims { m.triangles += len(p.indices) / 3 }
    for skin in model.skins { m.bones = max(m.bones, len(skin.joints)) }
    if m.bones == 0 { m.bones = len(model.skeleton.rest) }
    return
}

route_collision_world :: proc(r: ^Run) -> ^ve.R3D_Collision_World {
    if r.extra.ride.enabled { return r.extra.ride.world }
    if r.fx == nil { return nil }
    return &r.fx.world
}

route_heightfield :: proc(r: ^Run) -> ^ve.R3D_Heightfield {
    if r.extra.ride.enabled { return r.extra.ride.hf }
    if r.fx == nil { return nil }
    return &r.fx.hf
}

route_occlusion_state :: proc(r: ^Run) -> ^ve.R3D_Occlusion {
    if r.extra.ride.enabled { return r.extra.ride.occ }
    if r.fx == nil { return nil }
    return &r.fx.occ
}

ride_route_config_fixture :: proc(fx: ^Fixture, metadata: Horse_Asset_Metadata) -> (c: Ride_Route_Config) {
    c.fixture = fx
    c.world = &fx.world
    c.heightfield = &fx.hf
    c.occlusion = &fx.occ
    c.horse_metadata = metadata
    return
}

ride_run_init :: proc(r: ^Run, route: string, config: Ride_Route_Config) {
    r.route = route
    r.fx = config.fixture
    r.kcc = ve.r3d_kcc_default()
    r.cam = ve.r3d_follow_default()
    r.sum.cam_clear_min_m = max(f32)
    r.sum.req_zoom_min = max(f32)
    r.sum.req_zoom_max = min(f32)
    r.sum.eff_min_m = max(f32)
    r.snap_start_t = -1
    r.fall_floor_y = route == "ride_fixture" ? ORIGIN.y - 3 : -1e9
    route_extra_init(r)
    e := &r.extra.ride
    e.enabled = true
    e.world = config.world
    e.hf = config.heightfield
    e.occ = config.occlusion
    e.horse_cell_loaded = true
    e.horse = ve.r3d_horse_default()
    e.horse.no_horse_volumes = config.no_horse_volumes
    e.horse.blocked_at = config.blocked_at
    e.horse.blocked_user = config.blocked_user
    if route == "ride_fixture" {
        e.fixture_volumes[0] = {bmin = world({46, -1, -14}), bmax = world({60, 5, 10})}
        e.horse.no_horse_volumes = e.fixture_volumes[:]
    }
    e.ride = ve.r3d_ride_default()
    e.ride.rider = &r.kcc
    e.ride.horse = &e.horse
    e.ride.camera = &r.cam
    e.keeper = ve.r3d_horse_keeper_default(&e.horse, &e.ride.fade)
    e.keeper.ride = &e.ride
    e.stats.metadata = config.horse_metadata
    if config.horse_model != nil { e.stats.metadata = horse_asset_metadata(config.horse_model) }
    if config.rider_model != nil { run_set_animation_model(r, config.rider_model) }
    if route == "ride" {
        r.snap_every_s = config.snap_every_s > 0 ? config.snap_every_s : 6
        r.zoom_every_s = config.zoom_every_s > 0 ? config.zoom_every_s : 15
    } else {
        r.snap_every_s = config.snap_every_s
        r.zoom_every_s = config.zoom_every_s
    }
}

ride_reset :: proc(r: ^Run) {
    e := &r.extra.ride
    if e.ride.camera != nil { ve.r3d_follow_set_riding(e.ride.camera, false) }
    if e.keeper.horse != nil { e.keeper.horse.rider = false }
    e.ride.state = .On_Foot
    e.ride.transition_s = 0
    e.ride.horse = e.keeper.horse
    e.loose_s = 0
    e.tap_s = 0
    e.down_s = 0
    e.stats.have_last = false
    e.stats.last_present = false
    e.stats.last_reason = .None
}

step_with_ride :: proc(r: ^Run, op: ^Op, input: [2]f32, running: bool, cmd: bool, ride_input: ve.R3D_Ride_Input) {
    k := &r.kcc
    w := route_collision_world(r)
    e := &r.extra.ride
    ridden_step := e.enabled && (e.ride.state != .On_Foot || ride_input.interact)
    on_foot_step := !ridden_step
    if ridden_step {
        dismounts := e.ride.dismounts
        ve.r3d_ride_step(&e.ride, w, ride_input, DT)
        on_foot_step = e.ride.state == .On_Foot && e.ride.dismounts == dismounts
    }
    if on_foot_step {
        yaw := ve.r3d_follow_displayed_yaw(&r.cam)
        wish := ve.r3d_kcc_wish(k, input, running, yaw)
        ve.r3d_kcc_step(k, w, wish, DT)
        if e.enabled && e.keeper.horse != nil {
            h := e.keeper.horse
            if e.loose_s > 0 {
                e.loose_s -= DT
                e.loose_t += DT
                slower := e.loose_t >= RIDE_LOOSE_GAIT_S
                if slower { e.loose_t = 0 }
                h.rider = true // steered by its own momentum
                ve.r3d_horse_update(h, w, {steer = e.loose_dir, gait_down = slower}, DT)
                h.rider = false
            } else {
                ve.r3d_horse_update(h, w, {}, DT)
            }
        }
    }
    ve.r3d_follow_step(&r.cam, w, k.pos, DT)
    campos := ve.r3d_follow_camera_position(&r.cam)
    if o := route_occlusion_state(r); o != nil {
        r.cam.interior_mode = ve.r3d_occlusion_step(o, DT, campos, k.pos)
    } else {
        r.cam.interior_mode = false
    }
    if e.enabled { ve.r3d_horse_keeper_step(&e.keeper, k.pos, DT) }
    r.t += DT
    route_animation_update(r)
    route_animation_set_segment(r, op.seg)
    if r.no_telemetry { return }
    telemetry(r, op, cmd)
    if e.enabled { ride_telemetry(r, op) }
}

ride_mount_state :: proc(r: ^Run) -> string {
    switch r.extra.ride.ride.state {
    case .On_Foot: return "on_foot"
    case .Mounting: return "mounting"
    case .Mounted: return "mounted"
    case .Dismounting: return "dismounting"
    }
    return "on_foot"
}

ride_telemetry :: proc(r: ^Run, op: ^Op) {
    e := &r.extra.ride
    s := &e.stats
    h := e.keeper.horse
    present := h != nil
    if present && !s.last_present { e.horse_cell_loaded = true }
    row := Horse_Row{
        t = r.t, seg = op.seg, present = present, ridden = present && h.rider,
        mount_state = ride_mount_state(r), stashes = e.keeper.stashes, restores = e.keeper.restores,
        cell_loaded = present && e.horse_cell_loaded, fade_alpha = e.ride.fade.alpha, fade_state = e.ride.fade.state,
    }
    if present {
        row.gait = int(h.gait)
        row.speed_mps = h.speed
        row.actual_speed_mps = h.actual_speed
        row.pos = h.pos
        row.yaw = h.yaw
        row.on_floor = h.on_floor
        row.air_s = h.air_s
        row.floor_deg = ve.r3d_horse_floor_angle(h)
        row.stop_reason = ve.r3d_horse_stop_reason_name(h.stop_reason)
        row.edge_stops = h.edge_stops
        row.gait_changes = h.gait_changes
        row.anim_rate = h.anim.rate
        row.anim_idle = h.anim.idle_weight
        row.anim_walk = h.anim.walk_weight
        row.anim_gallop = h.anim.gallop_weight
        row.anim_fade = h.anim.fade_weight
        row.anim_weights = h.anim.gait_weights
        s.gait_s[clamp(int(h.gait), 0, 4)] += DT
        s.max_speed_mps = max(s.max_speed_mps, h.speed)
        s.max_air_s = max(s.max_air_s, h.air_s)
        if s.have_last && s.last_present { s.distance_m += linalg.length([2]f32{h.pos.x - s.last_pos.x, h.pos.z - s.last_pos.z}) }
        s.last_pos = h.pos
        s.have_last = true
        if h.stop_reason != .None && h.stop_reason != s.last_reason { s.stop_reasons[int(h.stop_reason)] += 1 }
        s.last_reason = h.stop_reason
        w := route_collision_world(r)
        ground := ve.r3d_ground_below(w, h.pos + {0, 1, 0}, ve.R3D_COL_PLAYER, 4)
        terrain_y := min(f32)
        if hf := route_heightfield(r); hf != nil {
            terrain_y = ve.r3d_hf_height(hf, h.pos.x, h.pos.z)
            if h.pos.y < terrain_y - 1.5 { s.falls += 1 }
        }
        pen := max(0, ground - h.pos.y, terrain_y - h.pos.y)
        row.pen_m = pen
        if pen > s.penetration_max_m {
            s.penetration_max_m = pen
            s.penetration_seg = op.seg
        }
        if len(e.rows) > 0 {
            previous := e.rows[len(e.rows) - 1]
            if previous.present && row.ridden && row.speed_mps >= 1 {
                dyaw := abs(ve.r3d_wrap_pi(row.yaw - previous.yaw))
                if dyaw > 1e-5 {
                    limit := max(ve.r3d_horse_turn_radius(row.speed_mps), row.speed_mps / ve.R3D_HORSE_HALT_YAW_RATE)
                    ratio := (row.speed_mps / (dyaw / DT)) / limit
                    if !s.have_turn_ratio || ratio < s.turn_ratio_min { s.turn_ratio_min = ratio }
                    s.have_turn_ratio = true
                }
            }
        }
    } else {
        s.have_last = false
        s.last_reason = .None
    }
    s.last_present = present
    append(&e.rows, row)
}

run_note_horse_cell_evicted :: proc(r: ^Run) {
    e := &r.extra.ride
    if e.enabled && e.keeper.horse == nil {
        e.horse_cell_loaded = false
        e.stats.evicted_while_stashed += 1
    }
}

ride_gait_input :: proc(r: ^Run, want: int, steer: [3]f32) -> ve.R3D_Ride_Input {
    e := &r.extra.ride
    input := ve.R3D_Ride_Input{steer = steer}
    h := e.keeper.horse
    if h == nil || e.ride.state != .Mounted { return input }
    e.tap_s += DT
    e.down_s += DT
    if h.gait != .Halt && int(h.gait) < want && e.tap_s >= 0.35 {
        e.tap_s = 0
        input.gait_up = true
    } else if int(h.gait) > want && e.down_s >= 0.8 && h.stop_reason == .None {
        e.down_s = 0
        input.steer = {}
    }
    return input
}

ride_avoid_dir :: proc(r: ^Run, dir: [2]f32) -> [2]f32 {
    e := &r.extra.ride
    h := e.keeper.horse
    if h == nil { return dir }
    w := route_collision_world(r)
    saved := w.hf
    w.hf = nil
    defer w.hf = saved
    if r.avoid_side == 0 { r.avoid_side = 1 }
    reach := 3 + h.speed * 0.8
    radius := f32(0.9)
    p := h.pos + {0, 0.4 + radius, 0}
    q := h.pos + {0, ve.r3d_horse_rider_clearance() - radius, 0}
    for k in ([]int{0, 1, -1, 2, -2, 3, -3, 4, -4}) {
        a := math.to_radians(f32(30 * k)) * (k != 0 ? r.avoid_side : 1)
        c, s := math.cos(a), math.sin(a)
        d := [2]f32{c * dir.x - s * dir.y, s * dir.x + c * dir.y}
        hit := ve.r3d_sweep_capsule(w, p, q, radius, {d.x * reach, 0, d.y * reach}, ve.R3D_COL_PLAYER, 0)
        if !hit.hit {
            if k != 0 { r.avoid_side = math.sign(a) }
            return d
        }
    }
    return dir
}

ride_deadline :: proc(r: ^Run, op: ^Op) {
    r.sum.go_timeouts += 1
    fmt.eprintfln("onfoot: ride deadline in %s at %v", op.seg, r.kcc.pos)
}

ride_add_box :: proc(w: ^ve.R3D_Collision_World, lo, hi: [3]f32) {
    c := [8][3]f32{{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z}, {lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z}}
    center := (lo + hi) * 0.5
    faces := [6][4]int{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 4, 7, 3}, {1, 2, 6, 5}, {3, 7, 6, 2}, {0, 1, 5, 4}}
    tris: [dynamic]ve.R3D_Tri
    for f in faces {
        for ids in ([2][3]int{{0, 1, 2}, {0, 2, 3}}) {
            a, b, d := c[f[ids[0]]], c[f[ids[1]]], c[f[ids[2]]]
            tri := ve.r3d_tri_make(a, b, d, ALL)
            if linalg.dot(tri.n, (a + b + d) / 3 - center) < 0 { tri = ve.r3d_tri_make(a, d, b, ALL) }
            append(&tris, tri)
        }
    }
    ve.r3d_world_add_mesh(w, tris)
}

run_ride_op :: proc(r: ^Run, op: ^Op) -> bool {
    e := &r.extra.ride
    if !e.enabled { return false }
    w := route_collision_world(r)
    switch op.kind {
    case .Horse:
        if e.keeper.horse == nil { ve.r3d_horse_keeper_restore(&e.keeper) }
        if e.keeper.horse == nil { return false }
        ve.r3d_horse_place(e.keeper.horse, w, op.at, op.angle)
        e.ride.horse = e.keeper.horse
        e.keeper.horse.rider = false
        ve.r3d_horse_fade_finish(&e.ride.fade)
        ve.r3d_horse_keeper_record_now(&e.keeper)
        e.horse_cell_loaded = true
        e.stats.have_last = false
        e.stats.last_present = false
        e.stats.last_reason = .None
    case .Mount, .Dismount:
        want := op.kind == .Mount
        settled := false
        for i in 0 ..< 420 { // up to 7 s: the realistic knight's animated climb
            step_with_ride(r, op, {}, false, false, {interact = i == 0})
            if !hook(r, op) { return false }
            if i > 12 && ((want && e.ride.state == .Mounted) || (!want && e.ride.state == .On_Foot)) {
                settled = true
                break
            }
        }
        if !settled { ride_deadline(r, op) }
    case .Ride:
        distance := linalg.length(op.to - [2]f32{r.kcc.pos.x, r.kcc.pos.z})
        target := ve.r3d_horse_target_speed(ve.R3D_Horse_Gait(clamp(op.gait, 0, 4)))
        limit := int((distance / max(target, 1.8) * 2.5 + 15) / DT)
        reached := false
        for _ in 0 ..< limit {
            h := e.keeper.horse
            if h == nil { break }
            d := op.to - [2]f32{h.pos.x, h.pos.z}
            if linalg.length(d) <= op.tol { reached = true; break }
            dir := linalg.normalize(d)
            if op.avoid { dir = ride_avoid_dir(r, dir) }
            background(r)
            input := ride_gait_input(r, op.gait, {dir.x, 0, dir.y})
            step_with_ride(r, op, {}, false, true, input)
            if !hook(r, op) { return false }
        }
        if !reached { ride_deadline(r, op) }
    case .RHold:
        dir := linalg.length(op.dir) > 1e-8 ? linalg.normalize(op.dir) : [2]f32{}
        n := int(math.round(op.secs / DT))
        for _ in 0 ..< n {
            input := ride_gait_input(r, op.gait, {dir.x, 0, dir.y})
            step_with_ride(r, op, {}, false, true, input)
            if !hook(r, op) { return false }
        }
    case .Brake:
        n := int(math.round(op.secs / DT))
        for _ in 0 ..< n {
            step_with_ride(r, op, {}, false, false, {brake = true})
            if !hook(r, op) { return false }
        }
    case .Wait_Stash:
        n := int(math.round(op.secs / DT))
        settled := e.keeper.horse == nil
        for _ in 0 ..< n {
            if e.keeper.horse == nil { settled = true; break }
            step_with_ride(r, op, {}, false, false, {})
            if !hook(r, op) { return false }
        }
        if e.keeper.horse == nil { settled = true }
        if !settled { ride_deadline(r, op) }
    case .Approach:
        limit := int(math.round(30 / DT))
        reached := false
        for _ in 0 ..< limit {
            h := e.keeper.horse
            if h == nil {
                step_with_ride(r, op, {}, false, false, {})
                if !hook(r, op) { return false }
                continue
            }
            d := [2]f32{h.pos.x, h.pos.z} - [2]f32{r.kcc.pos.x, r.kcc.pos.z}
            if linalg.length(d) <= 1.8 { reached = true; break }
            dir := linalg.normalize(d)
            if op.avoid { dir = avoid_dir(r, dir) }
            v := to_input(dir, ve.r3d_follow_displayed_yaw(&r.cam))
            move := op.pad ? ve.r3d_radial_deadzone(v, 0.2) : ve.r3d_radial_deadzone(quantize_kb(v), 0.2)
            step_with_ride(r, op, move, op.run, true, {})
            if !hook(r, op) { return false }
        }
        if !reached { ride_deadline(r, op) }
    case .Pitch:
        goal := ve.r3d_follow_clamp_riding_pitch(op.pitch)
        settled := false
        for i in 0 ..< 480 {
            diff := goal - r.cam.riding_pitch_requested
            if abs(diff) > 0.75 { ve.r3d_follow_set_riding_pitch(&r.cam, r.cam.riding_pitch_requested + clamp(diff, -5, 5)) }
            step_with_ride(r, op, {}, false, false, {})
            if !hook(r, op) { return false }
            if abs(goal - r.cam.riding_pitch_requested) <= 0.75 && abs(r.cam.riding_pitch_current - goal) < 0.1 {
                settled = true
                break
            }
        }
        if !settled { ride_deadline(r, op) }
    case .Prop:
        ride_add_box(w, op.lo, op.hi)
    case .Evict:
        run_note_horse_cell_evicted(r)
    case .Reset, .Idle, .Hold, .Push, .Jump, .Go, .Snaps, .Zoom, .Face, .Shot:
    }
    return true
}

run_ride_route :: proc(r: ^Run, route: string, config: Ride_Route_Config) -> bool {
    if config.world == nil { return false }
    if route == "ride_fixture" && config.fixture == nil { return false }
    if (route == "ride" || route == "leave") && len(config.trek) < 6 { return false }
    if route != "ride_fixture" && route != "ride" && route != "leave" { return false }
    ride_run_init(r, route, config)
    ops: [dynamic]Op
    switch route {
    case "ride_fixture": ops = route_ride_fixture_ops(context.temp_allocator)
    case "ride": ops = route_ride_ops(config.trek, config.heightfield, context.temp_allocator)
    case "leave": ops = route_leave_ops(config.trek[0], config.heightfield, context.temp_allocator)
    }
    if len(ops) == 0 { return false }
    if !run_ops(r, ops[:]) { return false }
    judge_common(r)
    judge_horse_route(r)
    return true
}

run_ride_fixture_route :: proc(r: ^Run, fx: ^Fixture, metadata: Horse_Asset_Metadata) -> bool {
    return run_ride_route(r, "ride_fixture", ride_route_config_fixture(fx, metadata))
}
