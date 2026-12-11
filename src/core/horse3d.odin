package voidengine

import "core:math"
import "core:math/linalg"

R3D_HORSE_ACCELERATION :: f32(4)
R3D_HORSE_BRAKING :: f32(9)
R3D_HORSE_EDGE_BRAKING :: f32(18)
R3D_HORSE_STEP_DOWN_S :: f32(0.6)
R3D_HORSE_HALT_YAW_RATE :: f32(1.2)
R3D_HORSE_CLIMB_MAX_DEG :: f32(30)
R3D_HORSE_FAST_SLOPE_DEG :: f32(15)
R3D_HORSE_WALL_MIN_DEG :: f32(80)
R3D_HORSE_BODY_LENGTH :: f32(2.4)
R3D_HORSE_RADIUS :: f32(0.4)
R3D_HORSE_HEIGHT :: f32(1.7)
R3D_HORSE_STEP_HEIGHT :: f32(0.35)
R3D_HORSE_SNAP_LENGTH :: f32(0.6)
R3D_HORSE_HALT_CLIP_S :: f32(0.45)
R3D_HORSE_RIDER_CLEARANCE :: f32(2.71)
R3D_HORSE_HOLD_RELEASE_RAD :: f32(math.PI / 9)
R3D_HORSE_PIVOT_MIN_RAD :: f32(math.PI / 2)
R3D_HORSE_ANIM_FADE_S :: f32(0.15)
R3D_HORSE_ANIM_TIME_WRAP_S :: f32(1024)
R3D_HORSE_GAIT_SPEEDS :: [5]f32{0, 1.8, 4, 7, 12}
R3D_HORSE_TURN_RADII :: [5]f32{0, 1.5, 4, 8, 16}
R3D_HORSE_PROXY_Z :: [2]f32{-0.7, 0.7}
// Head and neck proxy (capsule index 2): a horizontal capsule ahead of the
// body at head height, matching the horse mesh (nose ~1.70 m ahead of the
// root, head 1.6-2.1 m up at the 1.55 m back height). It blocks walls,
// rails and props but never counts as floor and is left out of the vertical
// ground sweeps, so hanging the head over a low wall keeps the hooves down.
R3D_HORSE_HEAD_REACH :: f32(1.70)  // nose, metres ahead of the root
R3D_HORSE_HEAD_START :: f32(1.0)   // neck end of the head capsule
R3D_HORSE_HEAD_Y :: f32(1.85)
R3D_HORSE_HEAD_RADIUS :: f32(0.28)
R3D_HORSE_PROXY_COUNT :: 3

R3D_Horse_Gait :: enum u8 {
    Halt,
    Walk,
    Trot,
    Canter,
    Gallop,
}

R3D_Horse_Stop_Reason :: enum u8 {
    None,
    Cliff,
    Drop,
    No_Horse,
    Interior,
    Low_Clearance,
}

R3D_Horse_Input :: struct {
    steer:     [3]f32,
    gait_up:   bool,
    brake:     bool,
    gait_down: bool, // one gait slower, applied before the step (Walk -> Halt re-walks if still steered); last: keeps positional literals valid
}

R3D_Horse_Volume :: struct {
    bmin, bmax: [3]f32,
}

R3D_Horse_Blocked_Proc :: #type proc "contextless" (point: [3]f32, user: rawptr) -> bool

R3D_Horse_Anim_Key :: struct {
    gait: R3D_Horse_Gait,
    idle: bool,
    halt: bool,
}

R3D_Horse_Animation :: struct {
    gait, previous_gait: R3D_Horse_Gait,
    gait_weights:       [4]f32,
    idle_weight:        f32,
    walk_weight:        f32,
    gallop_weight:      f32,
    rate:               f32,
    previous_rate:      f32,
    time_s:             f32,
    previous_time_s:    f32,
    fade_weight:        f32,
    halt:               bool,
    synthetic:          bool,
}

R3D_Horse :: struct {
    pos:                [3]f32,
    vel:                [3]f32,
    yaw:                f32,
    speed:              f32,
    actual_speed:       f32,
    target_speed:       f32,
    gait:               R3D_Horse_Gait,
    rider:              bool,
    gravity:            f32,
    max_fall:           f32,
    max_step_dt:        f32,
    skin:               f32,
    mask:               u32,
    no_horse_volumes:   []R3D_Horse_Volume,
    blocked_at:         R3D_Horse_Blocked_Proc,
    blocked_user:       rawptr,
    on_floor:           bool,
    floor_n:            [3]f32,
    floor_deg:          f32,
    air_s:              f32,
    parked:             bool,
    pivoting:           bool,
    blocked:            bool,
    hold:               bool,
    hold_dir:           [2]f32,
    stop_reason:        R3D_Horse_Stop_Reason,
    last_gait_from:     R3D_Horse_Gait,
    last_gait_to:       R3D_Horse_Gait,
    edge_stops:         int,
    gait_changes:       int,
    physics_steps:      int,
    parked_steps:       int,
    wall_hits:          int,
    probes:             int,
    head_blocks:        int, // wall slides stopped for the rider's head (eave/beam along a wall)
    sweeps:             int,
    depen_m:            f32,
    last_reach:         f32,
    last_probe:         [3]f32,
    release_s:          f32,
    had_input:          bool,
    halt_s:             f32,
    anim:               R3D_Horse_Animation,
    anim_key:           R3D_Horse_Anim_Key,
    anim_previous_key:  R3D_Horse_Anim_Key,
    anim_time_s:        f32,
    anim_previous_time_s: f32,
    anim_fade_s:        f32,
    anim_started:       bool,
}

r3d_horse_default :: proc() -> R3D_Horse {
    h := R3D_Horse{
        gravity = 9.8,
        max_fall = 50,
        max_step_dt = 1.0 / 60.0,
        skin = 0.01,
        mask = R3D_COL_PLAYER,
        floor_n = {0, 1, 0},
    }
    r3d_horse_animate(&h, 0)
    return h
}

r3d_horse_target_speed :: proc "contextless" (gait: R3D_Horse_Gait) -> f32 {
    speeds := R3D_HORSE_GAIT_SPEEDS
    return speeds[math.clamp(int(gait), 0, len(speeds) - 1)]
}

r3d_horse_turn_radius :: proc "contextless" (speed: f32) -> f32 {
    speeds := R3D_HORSE_GAIT_SPEEDS
    radii := R3D_HORSE_TURN_RADII
    for i in 1 ..< len(speeds) {
        if speed <= speeds[i] {
            f := (speed - speeds[i - 1]) / (speeds[i] - speeds[i - 1])
            return radii[i - 1] + (radii[i] - radii[i - 1]) * f
        }
    }
    return radii[len(radii) - 1] * speed / speeds[len(speeds) - 1]
}

r3d_horse_yaw_rate :: proc "contextless" (speed: f32) -> f32 {
    if speed < 0.5 { return R3D_HORSE_HALT_YAW_RATE }
    return min(R3D_HORSE_HALT_YAW_RATE, speed / r3d_horse_turn_radius(speed))
}

r3d_horse_reach :: proc "contextless" (speed: f32, gait: R3D_Horse_Gait) -> f32 {
    return R3D_HORSE_BODY_LENGTH * 0.5 + 0.8 + max(speed, r3d_horse_target_speed(gait)) * 0.35
}

r3d_horse_rider_clearance :: proc "contextless" () -> f32 {
    return R3D_HORSE_RIDER_CLEARANCE
}

r3d_horse_forward :: proc "contextless" (yaw: f32) -> [3]f32 {
    return {-math.sin(yaw), 0, -math.cos(yaw)}
}

r3d_horse_stop_reason_name :: proc "contextless" (reason: R3D_Horse_Stop_Reason) -> string {
    switch reason {
    case .None: return ""
    case .Cliff: return "cliff"
    case .Drop: return "drop"
    case .No_Horse: return "no_horse"
    case .Interior: return "interior"
    case .Low_Clearance: return "low_clearance"
    }
    return ""
}

r3d_horse_set_gait :: proc(h: ^R3D_Horse, gait: R3D_Horse_Gait) {
    g := R3D_Horse_Gait(math.clamp(int(gait), int(R3D_Horse_Gait.Halt), int(R3D_Horse_Gait.Gallop)))
    if g == h.gait { return }
    h.last_gait_from = h.gait
    h.gait = g
    h.last_gait_to = g
    h.gait_changes += 1
}

r3d_horse_floor_angle :: proc "contextless" (h: ^R3D_Horse) -> f32 {
    if !h.on_floor { return 0 }
    return math.to_degrees(math.acos(math.clamp(linalg.length(h.floor_n) > 1e-8 ? linalg.normalize(h.floor_n).y : 1, -1, 1)))
}

r3d_horse_walkable :: #force_inline proc "contextless" (n: [3]f32) -> bool {
    return n.y >= math.cos(math.to_radians(R3D_HORSE_CLIMB_MAX_DEG)) - 1e-4
}

r3d_horse_capsule :: proc "contextless" (h: ^R3D_Horse, at: [3]f32, index: int) -> (p, q: [3]f32) {
    if index == 2 {
        f := r3d_horse_forward(h.yaw)
        base := at + {0, R3D_HORSE_HEAD_Y, 0}
        return base + f * R3D_HORSE_HEAD_START, base + f * (R3D_HORSE_HEAD_REACH - R3D_HORSE_HEAD_RADIUS)
    }
    proxy_z := R3D_HORSE_PROXY_Z
    z := proxy_z[math.clamp(index, 0, 1)]
    s, c := math.sin(h.yaw), math.cos(h.yaw)
    center := at + [3]f32{s * z, R3D_HORSE_HEIGHT * 0.5, c * z}
    return center - {0, R3D_HORSE_HEIGHT * 0.5 - R3D_HORSE_RADIUS, 0}, center + {0, R3D_HORSE_HEIGHT * 0.5 - R3D_HORSE_RADIUS, 0}
}

r3d_horse_capsule_radius :: proc "contextless" (index: int) -> f32 {
    return index == 2 ? R3D_HORSE_HEAD_RADIUS : R3D_HORSE_RADIUS
}

// Sweep the proxies; with_head adds the head capsule (horizontal motion and
// depenetration), the ground sweeps use the two body capsules only.
@(private="file")
horse_sweep :: proc(h: ^R3D_Horse, w: ^R3D_Collision_World, at, motion: [3]f32, with_head := false) -> (res: R3D_Sweep_Hit, index: int) {
    res.t = 1
    index = -1
    if w == nil { return }
    for i in 0 ..< (with_head ? R3D_HORSE_PROXY_COUNT : 2) {
        p, q := r3d_horse_capsule(h, at, i)
        hit := r3d_sweep_capsule(w, p, q, r3d_horse_capsule_radius(i), motion, h.mask, h.skin)
        h.sweeps += 1
        if !hit.hit { continue }
        if !res.hit || hit.t < res.t - 1e-5 || (hit.t <= res.t + 1e-5 && hit.normal.y > res.normal.y && i < 2) {
            res = hit
            index = i
        }
    }
    if !res.hit { res.t = 1 }
    return
}

@(private="file")
horse_ray :: proc(h: ^R3D_Horse, w: ^R3D_Collision_World, origin, end: [3]f32, front_only: bool) -> (t: f32, n: [3]f32, hit: bool) {
    h.probes += 1
    if w == nil { return }
    dir := end - origin
    max_t := f32(1)
    tris := r3d_world_gather(w, linalg.min(origin, end) - 0.001, linalg.max(origin, end) + 0.001, h.mask)
    t = max_t
    for &tri in tris {
        if front_only && linalg.dot(tri.n, dir) >= 0 { continue }
        tt, ok := r3d_ray_tri(origin, dir, &tri)
        if ok && tt <= t {
            t, n, hit = tt, tri.n, true
        }
    }
    if hit && linalg.dot(n, dir) > 0 { n = -n }
    return
}

@(private="file")
horse_volume_contains :: proc "contextless" (v: R3D_Horse_Volume, p: [3]f32) -> bool {
    return p.x >= v.bmin.x && p.x <= v.bmax.x && p.y >= v.bmin.y && p.y <= v.bmax.y && p.z >= v.bmin.z && p.z <= v.bmax.z
}

@(private="file")
horse_ray_up_hits :: proc(h: ^R3D_Horse, w: ^R3D_Collision_World, from: [3]f32) -> bool {
    _, _, hit := horse_ray(h, w, from + {0, 0.3, 0}, from + {0, r3d_horse_rider_clearance(), 0}, true)
    return hit
}

@(private="file")
horse_low_clearance :: proc(h: ^R3D_Horse, w: ^R3D_Collision_World, surface, probe: [3]f32, reach: f32) -> bool {
    if horse_ray_up_hits(h, w, surface) { return true }
    if surface.y - h.pos.y <= R3D_HORSE_STEP_HEIGHT { return false }
    mid := (h.pos + probe) * 0.5
    mid_origin := [3]f32{mid.x, surface.y + 0.5, mid.z}
    mid_end := [3]f32{mid.x, mid.y - 8, mid.z}
    mt, _, mid_hit := horse_ray(h, w, mid_origin, mid_end, false)
    mid_ground := mid_origin + (mid_end - mid_origin) * mt
    if mid_hit && surface.y - mid_ground.y <= R3D_HORSE_STEP_HEIGHT + reach * 0.5 * math.tan(math.to_radians(R3D_HORSE_CLIMB_MAX_DEG)) {
        return false
    }
    dt, _, below_hit := horse_ray(h, w, surface - {0, 0.02, 0}, {probe.x, probe.y - 8, probe.z}, true)
    if !below_hit { return false }
    down_origin := surface - {0, 0.02, 0}
    below := down_origin + ([3]f32{probe.x, probe.y - 8, probe.z} - down_origin) * dt
    if abs(h.pos.y - below.y) > R3D_HORSE_STEP_HEIGHT + reach * math.tan(math.to_radians(R3D_HORSE_CLIMB_MAX_DEG)) { return false }
    return horse_ray_up_hits(h, w, below)
}

r3d_horse_edge_ahead :: proc(h: ^R3D_Horse, w: ^R3D_Collision_World) -> R3D_Horse_Stop_Reason {
    if w == nil { return .None }
    reach := r3d_horse_reach(h.speed, h.gait)
    forward := r3d_horse_forward(h.yaw)
    probe := h.pos + forward * reach
    h.last_reach = reach
    h.last_probe = probe
    zone_point := probe + {0, 0.5, 0}
    for v in h.no_horse_volumes {
        if horse_volume_contains(v, zone_point) { return .No_Horse }
    }
    if h.blocked_at != nil && h.blocked_at(zone_point, h.blocked_user) { return .Interior }
    lift := [3]f32{0, R3D_HORSE_STEP_HEIGHT + 0.05, 0}
    face_end := [3]f32{probe.x, h.pos.y, probe.z} + lift
    face_t, face_n, face_hit := horse_ray(h, w, h.pos + lift, face_end, true)
    face_pos := h.pos + lift + (face_end - (h.pos + lift)) * face_t
    if face_hit && linalg.dot(face_n, forward) >= 0 { face_hit = false }
    if face_hit {
        face_deg := math.to_degrees(math.acos(math.clamp(linalg.normalize(face_n).y, -1, 1)))
        if face_deg > R3D_HORSE_CLIMB_MAX_DEG && face_deg < R3D_HORSE_WALL_MIN_DEG { return .None }
    }
    down_origin := probe + {0, 3, 0}
    down_end := probe - {0, 8, 0}
    down_t, _, down_hit := horse_ray(h, w, down_origin, down_end, false)
    ground := down_origin + (down_end - down_origin) * down_t
    if face_hit {
        face_deg := math.to_degrees(math.acos(math.clamp(linalg.normalize(face_n).y, -1, 1)))
        if face_deg <= R3D_HORSE_CLIMB_MAX_DEG && (!down_hit || ground.y < face_pos.y - R3D_HORSE_STEP_HEIGHT) {
            if h.rider && horse_ray_up_hits(h, w, face_pos) { return .Low_Clearance }
            return .None
        }
    }
    if !down_hit { return .Cliff }
    drop := h.pos.y - ground.y
    if drop > R3D_HORSE_STEP_HEIGHT + reach * math.tan(math.to_radians(R3D_HORSE_CLIMB_MAX_DEG)) { return .Drop }
    if h.rider && horse_low_clearance(h, w, ground, probe, reach) { return .Low_Clearance }
    return .None
}

@(private="file")
horse_wrap_angle :: proc "contextless" (angle: f32) -> f32 {
    x := math.mod(angle + math.PI, 2 * math.PI)
    if x < 0 { x += 2 * math.PI }
    return x - math.PI
}

@(private="file")
horse_rotate_toward :: proc "contextless" (from, to, amount: f32) -> f32 {
    d := horse_wrap_angle(to - from)
    if abs(d) <= amount { return to }
    return from + (d < 0 ? -amount : amount)
}

@(private="file")
horse_move_toward :: proc "contextless" (from, to, amount: f32) -> f32 {
    if from < to { return min(from + amount, to) }
    return max(from - amount, to)
}

@(private="file")
horse_along_floor :: proc "contextless" (motion, n: [3]f32) -> [3]f32 {
    if n.y < 1e-3 { return motion }
    return {motion.x, -(n.x * motion.x + n.z * motion.z) / n.y, motion.z}
}

@(private="file")
horse_depenetrate :: proc(h: ^R3D_Horse, w: ^R3D_Collision_World) {
    if w == nil { return }
    total: [3]f32
    for _ in 0 ..< 4 {
        pass: [3]f32
        for i in 0 ..< R3D_HORSE_PROXY_COUNT {
            p, q := r3d_horse_capsule(h, h.pos + total + pass, i)
            push := r3d_capsule_depenetrate(w, p, q, r3d_horse_capsule_radius(i), h.mask, h.skin)
            // the head only ever pushes the horse back horizontally
            if i == 2 { push.y = 0 }
            pass += push
        }
        total += pass
        if linalg.length2(pass) < 1e-12 { break }
    }
    h.pos += total
    h.depen_m += linalg.length(total)
}

r3d_horse_place :: proc(h: ^R3D_Horse, w: ^R3D_Collision_World, at: [3]f32, yaw: f32) {
    h.pos = at + {0, 0.05, 0}
    h.yaw = yaw
    h.vel = {}
    h.speed = 0
    h.actual_speed = 0
    h.target_speed = 0
    h.air_s = 0
    h.release_s = 0
    h.had_input = false
    h.hold = false
    h.blocked = false
    h.pivoting = false
    h.parked = false
    h.stop_reason = .None
    h.on_floor = false
    h.floor_n = {0, 1, 0}
    r3d_horse_set_gait(h, .Halt)
    hit, _ := horse_sweep(h, w, h.pos, {0, -1, 0})
    if hit.hit {
        h.pos.y -= hit.t
        h.on_floor = r3d_horse_walkable(hit.normal)
        h.floor_n = hit.normal
    }
    h.floor_deg = r3d_horse_floor_angle(h)
}

@(private="file")
horse_anim_rate :: proc "contextless" (h: ^R3D_Horse, key: R3D_Horse_Anim_Key) -> f32 {
    if key.idle || key.halt { return 1 }
    nominal := r3d_horse_target_speed(key.gait)
    if nominal <= 0 { return 1 }
    return math.clamp(h.speed / nominal, 0.5, 1.4)
}

@(private="file")
horse_anim_key_weights :: proc "contextless" (key: R3D_Horse_Anim_Key) -> (logical: [4]f32, idle, walk, gallop: f32) {
    if key.idle || key.halt || key.gait == .Halt { idle = 1; return }
    switch key.gait {
    case .Halt:
        idle = 1
    case .Walk:
        logical[0] = 1
        walk = 1
    case .Trot:
        logical[1] = 1
        walk = 2.0 / 3.0
        gallop = 1.0 / 3.0
    case .Canter:
        logical[2] = 1
        walk = 1.0 / 3.0
        gallop = 2.0 / 3.0
    case .Gallop:
        logical[3] = 1
        gallop = 1
    }
    return
}

r3d_horse_animate :: proc(h: ^R3D_Horse, dt: f32) {
    step := max(dt, 0)
    h.halt_s = max(h.halt_s - step, 0)
    key := R3D_Horse_Anim_Key{gait = h.gait, halt = h.halt_s > 0}
    if key.gait == .Halt || (h.speed < 0.2 && !key.halt) { key.idle = true }
    if !h.anim_started {
        h.anim_key = key
        h.anim_previous_key = key
        h.anim_started = true
        h.anim_fade_s = 0
    } else if key != h.anim_key {
        h.anim_previous_key = h.anim_key
        h.anim_previous_time_s = h.anim_time_s
        h.anim_key = key
        h.anim_time_s = 0
        h.anim_fade_s = R3D_HORSE_ANIM_FADE_S
    }
    h.anim.rate = horse_anim_rate(h, h.anim_key)
    h.anim.previous_rate = horse_anim_rate(h, h.anim_previous_key)
    h.anim_time_s = math.mod(h.anim_time_s + step * h.anim.rate, R3D_HORSE_ANIM_TIME_WRAP_S)
    if h.anim_fade_s > 0 {
        h.anim_previous_time_s = math.mod(h.anim_previous_time_s + step * h.anim.previous_rate, R3D_HORSE_ANIM_TIME_WRAP_S)
    }
    h.anim_fade_s = max(h.anim_fade_s - step, 0)
    weight := 1 - h.anim_fade_s / R3D_HORSE_ANIM_FADE_S
    current_logical, current_idle, current_walk, current_gallop := horse_anim_key_weights(h.anim_key)
    previous_logical, previous_idle, previous_walk, previous_gallop := horse_anim_key_weights(h.anim_previous_key)
    if h.anim_fade_s <= 0 {
        previous_logical = {}
        previous_idle = 0
        previous_walk = 0
        previous_gallop = 0
        weight = 1
    }
    h.anim.gait = h.anim_key.gait
    h.anim.previous_gait = h.anim_previous_key.gait
    h.anim.gait_weights = previous_logical * (1 - weight) + current_logical * weight
    h.anim.idle_weight = previous_idle * (1 - weight) + current_idle * weight
    h.anim.walk_weight = previous_walk * (1 - weight) + current_walk * weight
    h.anim.gallop_weight = previous_gallop * (1 - weight) + current_gallop * weight
    h.anim.time_s = h.anim_time_s
    h.anim.previous_time_s = h.anim_previous_time_s
    h.anim.fade_weight = weight
    h.anim.halt = h.anim_key.halt
    h.anim.synthetic = h.anim_key.gait == .Trot || h.anim_key.gait == .Canter || (h.anim_fade_s > 0 && (h.anim_previous_key.gait == .Trot || h.anim_previous_key.gait == .Canter))
}

r3d_horse_step_fixed :: proc(h: ^R3D_Horse, w: ^R3D_Collision_World, input: R3D_Horse_Input, dt: f32) {
    if dt <= 0 { return }
    h.parked = false
    h.physics_steps += 1
    if input.gait_down { r3d_horse_set_gait(h, R3D_Horse_Gait(max(int(h.gait) - 1, 0))) }
    h.floor_deg = r3d_horse_floor_angle(h)
    flat_steer := [2]f32{input.steer.x, input.steer.z}
    has_input := linalg.length(flat_steer) > 0.1
    want := has_input ? math.atan2(-input.steer.x, -input.steer.z) : h.yaw
    if h.hold {
        direction := linalg.length(flat_steer) > 1e-8 ? linalg.normalize(flat_steer) : [2]f32{}
        released := !has_input || abs(horse_wrap_angle(math.atan2(direction.y, direction.x) - math.atan2(h.hold_dir.y, h.hold_dir.x))) > R3D_HORSE_HOLD_RELEASE_RAD
        if released { h.hold = false }
    }
    h.pivoting = has_input && !input.brake && h.speed < 0.05 && h.gait == .Halt && abs(horse_wrap_angle(want - h.yaw)) > R3D_HORSE_PIVOT_MIN_RAD
    if input.brake {
        r3d_horse_set_gait(h, .Halt)
        h.release_s = 0
    } else if h.hold || h.pivoting {
        h.release_s = 0
        r3d_horse_set_gait(h, .Halt)
    } else if has_input {
        h.release_s = 0
        if h.gait == .Halt { r3d_horse_set_gait(h, .Walk) }
        if input.gait_up { r3d_horse_set_gait(h, R3D_Horse_Gait(int(h.gait) + 1)) }
    } else if h.gait != .Halt {
        if h.had_input {
            r3d_horse_set_gait(h, R3D_Horse_Gait(int(h.gait) - 1))
            h.release_s = 0
        } else {
            h.release_s += dt
            if h.release_s >= R3D_HORSE_STEP_DOWN_S {
                h.release_s = 0
                r3d_horse_set_gait(h, R3D_Horse_Gait(int(h.gait) - 1))
            }
        }
    }
    h.had_input = has_input
    if h.on_floor && r3d_horse_floor_angle(h) > R3D_HORSE_FAST_SLOPE_DEG && h.gait > .Trot {
        r3d_horse_set_gait(h, .Trot)
    }
    if has_input && !h.hold {
        h.yaw = horse_rotate_toward(h.yaw, want, r3d_horse_yaw_rate(h.speed) * dt)
    }
    target := r3d_horse_target_speed(h.gait)
    h.blocked = false
    if h.hold {
        h.blocked = true
        target = 0
    } else if target > 0 || h.speed > 0.01 {
        reason := r3d_horse_edge_ahead(h, w)
        if reason != .None {
            h.blocked = true
            target = 0
            if h.stop_reason == .None {
                h.edge_stops += 1
                h.halt_s = R3D_HORSE_HALT_CLIP_S
            }
            h.stop_reason = reason
            r3d_horse_set_gait(h, .Halt)
            if has_input {
                h.hold = true
                h.hold_dir = linalg.normalize(flat_steer)
            }
        }
    }
    if !h.blocked { h.stop_reason = .None }
    h.target_speed = target
    rate := target < h.speed || input.brake || h.blocked ? R3D_HORSE_BRAKING : R3D_HORSE_ACCELERATION
    if h.blocked { rate = R3D_HORSE_EDGE_BRAKING }
    h.speed = horse_move_toward(h.speed, target, rate * dt)
    forward := r3d_horse_forward(h.yaw)
    h.vel.x = forward.x * h.speed
    h.vel.z = forward.z * h.speed
    was_on_floor := h.on_floor
    if was_on_floor { h.vel.y = 0 } else { h.vel.y = max(h.vel.y - h.gravity * dt, -h.max_fall) }
    horse_depenetrate(h, w)
    move_start := h.pos
    motion := h.vel * dt
    if was_on_floor && r3d_horse_walkable(h.floor_n) { motion = horse_along_floor(motion, h.floor_n) }
    grounded := was_on_floor
    h.on_floor = false
    walls_before := h.wall_hits
    for _ in 0 ..< 5 {
        if linalg.length2(motion) < 1e-12 { break }
        hit, hit_index := horse_sweep(h, w, h.pos, motion, true)
        h.pos += motion * hit.t
        if !hit.hit { break }
        rem := motion * (1 - hit.t)
        n := hit.normal
        if hit_index == 2 {
            // head contact is always a wall: slide horizontally, never climb on it
            hn := [3]f32{n.x, 0, n.z}
            n = linalg.length2(hn) > 1e-8 ? linalg.normalize(hn) : -r3d_horse_forward(h.yaw)
        }
        if hit_index != 2 && r3d_horse_walkable(n) {
            h.on_floor = true
            h.floor_n = n
            grounded = true
            if h.vel.y < 0 { h.vel.y = 0 }
            motion = horse_along_floor({rem.x, 0, rem.z}, n)
            continue
        }
        h.wall_hits += 1
        nn := n
        if grounded && n.y > 0 {
            hn := [3]f32{n.x, 0, n.z}
            if linalg.length2(hn) > 1e-8 { nn = linalg.normalize(hn) }
        }
        if d := linalg.dot(rem, nn); d < 0 { rem -= nn * d }
        if d := linalg.dot(h.vel, nn); d < 0 { h.vel -= nn * d }
        if n.y < -0.1 && h.vel.y > 0 { h.vel.y = 0 }
        motion = rem
    }
    // Rider head clearance after a wall slide: the edge probe looks along the
    // facing (into the wall), so an eave or beam along the wall is only seen
    // here. Undo the horizontal move that took the rider's head under it.
    if h.rider && h.wall_hits > walls_before && horse_ray_up_hits(h, w, h.pos) && !horse_ray_up_hits(h, w, move_start) {
        h.pos.x, h.pos.z = move_start.x, move_start.z
        h.vel.x, h.vel.z = 0, 0
        h.speed = 0
        h.head_blocks += 1
    }
    reach := was_on_floor && h.vel.y <= 0 ? R3D_HORSE_SNAP_LENGTH : 2 * h.skin + 0.01
    floor_hit, _ := horse_sweep(h, w, h.pos, {0, -reach, 0})
    if floor_hit.hit && r3d_horse_walkable(floor_hit.normal) && h.vel.y <= 0.001 {
        h.pos.y -= reach * floor_hit.t
        h.on_floor = true
        h.floor_n = floor_hit.normal
        h.vel.y = 0
    } else if floor_hit.hit && was_on_floor && h.vel.y <= 0.001 {
        best_y := math.inf_f32(-1)
        best_n := [3]f32{0, 1, 0}
        found := false
        for i in 0 ..< 2 {
            p, _ := r3d_horse_capsule(h, h.pos, i)
            origin := [3]f32{p.x, h.pos.y + 0.05, p.z}
            rt, rn, rhit := horse_ray(h, w, origin, origin - {0, reach + 0.05, 0}, false)
            if rhit && r3d_horse_walkable(rn) {
                y := origin.y - (reach + 0.05) * rt
                if y > best_y { best_y, best_n, found = y, rn, true }
            }
        }
        if found {
            h.pos.y -= reach * floor_hit.t
            h.on_floor = true
            h.floor_n = best_n
            h.vel.y = 0
        }
    }
    if !h.on_floor { h.floor_n = {0, 1, 0} }
    h.floor_deg = r3d_horse_floor_angle(h)
    if h.on_floor { h.air_s = 0 } else { h.air_s += dt }
    h.actual_speed = linalg.length([2]f32{h.pos.x - move_start.x, h.pos.z - move_start.z}) / dt
    if h.actual_speed < h.speed - 0.5 { h.speed = max(h.actual_speed, 0) }
    r3d_horse_animate(h, dt)
}

r3d_horse_step :: proc(h: ^R3D_Horse, w: ^R3D_Collision_World, input: R3D_Horse_Input, dt: f32) {
    if dt <= 0 { return }
    span := min(dt, 0.5)
    max_step_dt := max(h.max_step_dt, 1e-4)
    if span <= max_step_dt {
        r3d_horse_step_fixed(h, w, input, span)
        return
    }
    n := int(math.ceil(span / max_step_dt))
    sub_dt := span / f32(n)
    for i in 0 ..< n {
        sub := input
        if i > 0 { sub.gait_up = false; sub.gait_down = false }
        r3d_horse_step_fixed(h, w, sub, sub_dt)
    }
}

r3d_horse_update :: proc(h: ^R3D_Horse, w: ^R3D_Collision_World, input: R3D_Horse_Input, dt: f32) {
    if dt <= 0 { return }
    if h.rider {
        r3d_horse_step(h, w, input, dt)
        return
    }
    if !h.on_floor || h.speed > 0.01 || h.gait != .Halt {
        r3d_horse_step(h, w, {brake = true}, dt)
        return
    }
    h.parked = true
    h.parked_steps += 1
    h.actual_speed = 0
    h.target_speed = 0
    h.vel = {}
    r3d_horse_animate(h, dt)
}
