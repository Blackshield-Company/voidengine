package voidengine

import "core:math"
import "core:math/linalg"

R3D_RIDE_MOUNT_REACH_M :: f32(2.5)
R3D_RIDE_MOUNT_DY_M :: f32(1.5)
R3D_RIDE_MOUNT_MAX_SPEED_MPS :: f32(1.9)
R3D_RIDE_MOUNT_SIGHT_HEIGHT_M :: f32(1)
R3D_RIDE_MOUNT_DURATION_S :: f32(0.9)
R3D_RIDE_DISMOUNT_DURATION_S :: f32(0.8)
R3D_RIDE_SADDLE_LOCAL :: [3]f32{0, 1.6, 0.05}
R3D_RIDE_SEAT_DROP_M :: f32(1.48)
R3D_RIDE_DISMOUNT_GROUND_DY_M :: f32(1.5)
// The probe starts GROUND_DY above the horse's feet, so it can land on a low
// eave, beam or fence rail. A surface more than a stair step above the
// horse's ground with anything underneath it (inside the window) is such an
// overhang, not ground to step down onto.
R3D_RIDE_DISMOUNT_STEP_UP_M :: f32(0.45)
R3D_RIDE_DISMOUNT_CLEARANCE_LIFT_M :: f32(0.15)
R3D_RIDE_DISMOUNT_RADIUS_MARGIN_M :: f32(0.1)
R3D_RIDE_DISMOUNT_LOCALS :: [3][3]f32{{-1.4, 0, 0}, {1.4, 0, 0}, {0, 0, 2.4}}
R3D_HORSE_FADE_DURATION_S :: f32(0.5)
R3D_HORSE_KEEPER_STASH_M :: f32(200)
R3D_HORSE_KEEPER_RESTORE_M :: f32(180)
R3D_HORSE_KEEPER_RECORD_EVERY_S :: f32(1)

R3D_Horse_Fade_State :: enum u8 {
    Opaque,
    In,
    Out,
    Gone,
}

R3D_Horse_Fade :: struct {
    state: R3D_Horse_Fade_State,
    alpha: f32,
    duration_s: f32,
}

r3d_horse_fade_default :: proc() -> R3D_Horse_Fade {
    return {state = .Opaque, alpha = 1, duration_s = R3D_HORSE_FADE_DURATION_S}
}

r3d_horse_fade_begin_in_from_hidden :: proc "contextless" (f: ^R3D_Horse_Fade) {
    f.alpha = 0
    f.state = .In
}

r3d_horse_fade_in :: proc "contextless" (f: ^R3D_Horse_Fade) {
    if f.state == .Out || f.state == .Gone { f.state = .In }
}

r3d_horse_fade_out :: proc "contextless" (f: ^R3D_Horse_Fade) {
    if f.state == .Opaque || f.state == .In { f.state = .Out }
}

r3d_horse_fade_finish :: proc "contextless" (f: ^R3D_Horse_Fade) {
    f.alpha = 1
    f.state = .Opaque
}

r3d_horse_fade_active :: proc "contextless" (f: ^R3D_Horse_Fade) -> bool {
    return f.state == .In || f.state == .Out
}

r3d_horse_fade_gone :: proc "contextless" (f: ^R3D_Horse_Fade) -> bool {
    return f.state == .Gone
}

r3d_horse_fade_step :: proc "contextless" (f: ^R3D_Horse_Fade, dt: f32) {
    rate := max(dt, 0) / max(f.duration_s, 0.0001)
    switch f.state {
    case .Opaque, .Gone:
    case .In:
        f.alpha = min(1, f.alpha + rate)
        if f.alpha >= 1 { f.state = .Opaque }
    case .Out:
        f.alpha = max(0, f.alpha - rate)
        if f.alpha <= 0 { f.state = .Gone }
    }
}

R3D_Ride_State :: enum u8 {
    On_Foot,
    Mounting,
    Mounted,
    Dismounting,
}

R3D_Ride_Refusal :: enum u8 {
    None,
    No_Horse,
    Not_Ready,
    Too_Far,
    Too_High,
    Too_Fast,
    Blocked_Sight,
    Cliff,
    Low_Clearance,
}

R3D_Ride_Input :: struct {
    steer: [3]f32,
    gait_up: bool,
    brake: bool,
    interact: bool,
    gait_down: bool, // last: keeps positional literals valid
}

R3D_Ride :: struct {
    rider: ^R3D_Kcc,
    horse: ^R3D_Horse,
    camera: ^R3D_Follow_Camera,
    fade: R3D_Horse_Fade,
    state: R3D_Ride_State,
    yaw: f32,
    turn_rate: f32,
    transition_s: f32,
    // Mount / dismount transition lengths (r3d_ride_default: the R3D_RIDE_*_DURATION_S
    // values). A game that animates the climb into the saddle can lengthen them.
    mount_s, dismount_s: f32,
    transition_from: [3]f32,
    landing: [3]f32,
    landing_n: [3]f32,
    mask: u32,
    last_refusal: R3D_Ride_Refusal,
    failed_interacts: int,
    refused_mounts: int,
    no_horse_refusals: int,
    cliff_refusals: int,
    low_clearance_refusals: int,
    mounts: int,
    dismounts: int,
}

r3d_ride_default :: proc() -> R3D_Ride {
    return {
        fade = r3d_horse_fade_default(),
        state = .On_Foot,
        turn_rate = 12,
        mount_s = R3D_RIDE_MOUNT_DURATION_S,
        dismount_s = R3D_RIDE_DISMOUNT_DURATION_S,
        landing_n = {0, 1, 0},
        mask = R3D_COL_PLAYER,
    }
}

r3d_ride_is_riding :: proc "contextless" (r: ^R3D_Ride) -> bool {
    return r.state != .On_Foot
}

r3d_ride_is_transitioning :: proc "contextless" (r: ^R3D_Ride) -> bool {
    return r.state == .Mounting || r.state == .Dismounting
}

r3d_ride_horse_point :: proc "contextless" (h: ^R3D_Horse, local: [3]f32) -> [3]f32 {
    s, c := math.sin(h.yaw), math.cos(h.yaw)
    return h.pos + {c * local.x + s * local.z, local.y, -s * local.x + c * local.z}
}

// Ride-local offsets (r3d_ride_horse_point: +z is behind the horse) and the drawn
// horse model differ by a 180 deg yaw: horse_matrix turns the model by h.yaw + pi,
// so the model's +z (its head) points along the horse's forward. The model is also
// drawn scaled by horse_scale. Convert a ride-local point to unscaled model space.
r3d_ride_local_to_horse_model :: proc "contextless" (local: [3]f32, horse_scale: f32) -> [3]f32 {
    s := abs(horse_scale) > 1e-5 ? horse_scale : 1
    return {-local.x / s, local.y / s, -local.z / s}
}

// Inverse of r3d_ride_local_to_horse_model.
r3d_horse_model_to_ride_local :: proc "contextless" (model: [3]f32, horse_scale: f32) -> [3]f32 {
    return {-model.x * horse_scale, model.y * horse_scale, -model.z * horse_scale}
}

// Unscaled horse-model-space point where the drawn rider's root (feet) goes while
// mounted, so the knight's hips land on the saddle. saddle_model is
// R3D_RIDE_SADDLE_LOCAL converted with r3d_ride_local_to_horse_model; back_model_y is
// the animated "Back" bone height (model units); king_hips is the King hips bone in
// the King model. examples/templar_valley mounted_rider_feet uses this.
r3d_ride_rider_root_model :: proc "contextless" (saddle_model: [3]f32, back_model_y: f32, king_hips: [3]f32, king_scale, horse_scale: f32) -> [3]f32 {
    ratio := king_scale / (abs(horse_scale) > 1e-5 ? horse_scale : 1)
    return {saddle_model.x - king_hips.x * ratio, back_model_y, saddle_model.z - king_hips.z * ratio}
}

r3d_ride_saddle_position :: proc "contextless" (h: ^R3D_Horse) -> [3]f32 {
    return r3d_ride_horse_point(h, R3D_RIDE_SADDLE_LOCAL)
}

r3d_ride_seat_position :: proc "contextless" (h: ^R3D_Horse) -> [3]f32 {
    return r3d_ride_saddle_position(h) - {0, R3D_RIDE_SEAT_DROP_M, 0}
}

r3d_ride_mount_refusal :: proc(r: ^R3D_Ride, w: ^R3D_Collision_World) -> R3D_Ride_Refusal {
    if r.horse == nil { return .No_Horse }
    if r.rider == nil || r.state != .On_Foot || r.horse.rider { return .Not_Ready }
    d := r.horse.pos - r.rider.pos
    if linalg.length([2]f32{d.x, d.z}) > R3D_RIDE_MOUNT_REACH_M { return .Too_Far }
    if abs(d.y) > R3D_RIDE_MOUNT_DY_M { return .Too_High }
    if math.is_nan(r.horse.speed) || math.is_inf(r.horse.speed) || r.horse.speed > R3D_RIDE_MOUNT_MAX_SPEED_MPS { return .Too_Fast }
    if w != nil {
        from := r.rider.pos + {0, R3D_RIDE_MOUNT_SIGHT_HEIGHT_M, 0}
        to := r.horse.pos + {0, R3D_RIDE_MOUNT_SIGHT_HEIGHT_M, 0}
        _, _, hit := r3d_raycast(w, from, to - from, 1, r.mask)
        if hit { return .Blocked_Sight }
    }
    return .None
}

r3d_ride_can_mount :: proc(r: ^R3D_Ride, w: ^R3D_Collision_World) -> bool {
    return r3d_ride_mount_refusal(r, w) == .None
}

r3d_ride_mount :: proc(r: ^R3D_Ride, w: ^R3D_Collision_World) -> bool {
    refusal := r3d_ride_mount_refusal(r, w)
    r.last_refusal = refusal
    if refusal != .None { return false }
    r.state = .Mounting
    r.transition_s = 0
    r.transition_from = r.rider.pos
    r.rider.vel = {}
    r.rider.wish = {}
    r.horse.rider = true
    r3d_horse_fade_finish(&r.fade)
    if r.camera != nil { r3d_follow_set_riding(r.camera, true) }
    r.mounts += 1
    return true
}

r3d_ride_find_landing :: proc(r: ^R3D_Ride, w: ^R3D_Collision_World) -> (pos, normal: [3]f32, refusal: R3D_Ride_Refusal, ok: bool) {
    normal = {0, 1, 0}
    if r.horse == nil { refusal = .No_Horse; return }
    if r.rider == nil { refusal = .Not_Ready; return }
    saw_low_clearance := false
    saw_blocked_sight := false
    for local in R3D_RIDE_DISMOUNT_LOCALS {
        candidate := r3d_ride_horse_point(r.horse, local)
        ground := r.horse.pos.y
        ground_n := [3]f32{0, 1, 0}
        if w != nil {
            origin := [3]f32{candidate.x, r.horse.pos.y + R3D_RIDE_DISMOUNT_GROUND_DY_M + 0.01, candidate.z}
            t, n, hit := r3d_raycast(w, origin, {0, -1, 0}, 50, r.mask)
            if !hit { continue }
            ground = origin.y - t
            ground_n = n
        }
        if abs(ground - r.horse.pos.y) > R3D_RIDE_DISMOUNT_GROUND_DY_M { continue }
        if w != nil && ground - r.horse.pos.y > R3D_RIDE_DISMOUNT_STEP_UP_M {
            below := [3]f32{candidate.x, ground - 0.02, candidate.z}
            depth := below.y - (r.horse.pos.y - R3D_RIDE_DISMOUNT_GROUND_DY_M)
            if _, _, under := r3d_raycast(w, below, {0, -1, 0}, depth, r.mask); under {
                saw_blocked_sight = true // a roof edge, beam or rail above the real ground
                continue
            }
        }
        feet := [3]f32{candidate.x, ground + 0.02, candidate.z}
        if w != nil {
            radius := r.rider.radius + R3D_RIDE_DISMOUNT_RADIUS_MARGIN_M
            base := feet + {0, R3D_RIDE_DISMOUNT_CLEARANCE_LIFT_M, 0}
            p := base + {0, radius, 0}
            q := base + {0, r.rider.height - radius, 0}
            distance, _ := r3d_capsule_distance(w, p, q, radius, r.mask, 0.01)
            if distance < 0 {
                saw_low_clearance = true
                continue
            }
            seat := r3d_ride_seat_position(r.horse)
            t, sight_n, blocked := r3d_raycast(w, seat, feet - seat, 1, r.mask)
            sight_hit := seat + (feet - seat) * t
            ground_contact := abs(sight_hit.y - ground) <= 0.03 && abs(sight_n.y) > 0.9
            if blocked && !ground_contact {
                saw_blocked_sight = true
                continue
            }
        }
        return feet, ground_n, .None, true
    }
    refusal = saw_low_clearance ? .Low_Clearance : (saw_blocked_sight ? .Blocked_Sight : .Cliff)
    return
}

r3d_ride_dismount :: proc(r: ^R3D_Ride, w: ^R3D_Collision_World) -> bool {
    if r.state != .Mounted {
        r.last_refusal = .Not_Ready
        return false
    }
    if r.horse != nil && (math.is_nan(r.horse.speed) || math.is_inf(r.horse.speed) || r.horse.speed > R3D_RIDE_MOUNT_MAX_SPEED_MPS) {
        r.last_refusal = .Too_Fast
        return false
    }
    landing, normal, refusal, ok := r3d_ride_find_landing(r, w)
    r.last_refusal = refusal
    if !ok { return false }
    r.landing = landing
    r.landing_n = normal
    r.transition_from = r.rider.pos
    r.transition_s = 0
    r.state = .Dismounting
    return true
}

r3d_ride_interact :: proc(r: ^R3D_Ride, w: ^R3D_Collision_World) -> bool {
    ok := false
    switch r.state {
    case .On_Foot:
        ok = r3d_ride_mount(r, w)
    case .Mounted:
        ok = r3d_ride_dismount(r, w)
    case .Mounting, .Dismounting:
        r.last_refusal = .Not_Ready
    }
    if !ok {
        r.failed_interacts += 1
        if r.state == .On_Foot { r.refused_mounts += 1 }
        switch r.last_refusal {
        case .No_Horse:
            r.no_horse_refusals += 1
        case .Cliff:
            r.cliff_refusals += 1
        case .Low_Clearance:
            r.low_clearance_refusals += 1
        case .None, .Not_Ready, .Too_Far, .Too_High, .Too_Fast, .Blocked_Sight:
        }
    }
    return ok
}

@(private="file")
ride_smoothstep :: proc "contextless" (x: f32) -> f32 {
    u := math.clamp(x, 0, 1)
    return u * u * (3 - 2 * u)
}

@(private="file")
ride_rotate_toward :: proc "contextless" (from, to, amount: f32) -> f32 {
    d := r3d_wrap_pi(to - from)
    if abs(d) <= amount { return to }
    return from + (d < 0 ? -amount : amount)
}

r3d_ride_step :: proc(r: ^R3D_Ride, w: ^R3D_Collision_World, input: R3D_Ride_Input, dt: f32) {
    if input.interact { r3d_ride_interact(r, w) }
    if r.state == .On_Foot { return }
    if r.rider == nil || r.horse == nil {
        if r.horse != nil { r.horse.rider = false }
        if r.rider != nil { r.rider.vel = {}; r.rider.wish = {} }
        r.state = .On_Foot
        if r.camera != nil { r3d_follow_set_riding(r.camera, false) }
        return
    }
    step := max(dt, 0)
    mount_s := r.mount_s > 0 ? r.mount_s : R3D_RIDE_MOUNT_DURATION_S
    dismount_s := r.dismount_s > 0 ? r.dismount_s : R3D_RIDE_DISMOUNT_DURATION_S
    if r.state == .Mounted {
        r3d_horse_step(r.horse, w, {steer = input.steer, gait_up = input.gait_up, gait_down = input.gait_down, brake = input.brake}, step)
    } else {
        r3d_horse_step(r.horse, w, {brake = true}, step)
    }
    seat := r3d_ride_seat_position(r.horse)
    finished_dismount := false
    switch r.state {
    case .Mounting:
        r.transition_s += step
        u := math.clamp(r.transition_s / mount_s, 0, 1)
        r.rider.pos = r.transition_from + (seat - r.transition_from) * ride_smoothstep(u)
        r.yaw = ride_rotate_toward(r.yaw, r.horse.yaw, r.turn_rate * step)
        if r.transition_s + 1e-6 >= mount_s {
            r.transition_s = mount_s
            r.state = .Mounted
            r.rider.pos = seat
            r.yaw = r.horse.yaw
        }
    case .Mounted:
        r.rider.pos = seat
        r.yaw = r.horse.yaw
    case .Dismounting:
        r.transition_s += step
        u := math.clamp(r.transition_s / dismount_s, 0, 1)
        r.rider.pos = seat + (r.landing - seat) * ride_smoothstep(u)
        r.yaw = r.horse.yaw
        if r.transition_s + 1e-6 >= dismount_s {
            r.transition_s = dismount_s
            r.state = .On_Foot
            r.rider.pos = r.landing
            r.yaw = r.horse.yaw
            r.horse.rider = false
            r.rider.vel = {}
            r.rider.wish = {}
            r.rider.on_floor = r3d_kcc_walkable(r.rider, r.landing_n)
            r.rider.floor_n = r.landing_n
            r.rider.air_s = 0
            r.rider.coyote_s = 0
            r.rider.jump_buffer_s = 0
            r.rider.jump_in_flight = false
            if r.camera != nil { r3d_follow_set_riding(r.camera, false) }
            r.dismounts += 1
            finished_dismount = true
        }
    case .On_Foot:
    }
    if !finished_dismount {
        r.rider.vel = r.horse.vel
        r.rider.wish = {}
        if r.camera != nil { r3d_follow_set_riding_velocity(r.camera, r.horse.vel) }
    }
}

R3D_Horse_Record :: struct {
    pos: [3]f32,
    yaw: f32,
    readiness: f32,
    physics: R3D_Horse,
}

R3D_Horse_Keeper :: struct {
    horse: ^R3D_Horse,
    storage: ^R3D_Horse,
    fade: ^R3D_Horse_Fade,
    ride: ^R3D_Ride,
    record: R3D_Horse_Record,
    has_record: bool,
    readiness: f32,
    stash_distance_m: f32,
    restore_distance_m: f32,
    record_every_s: f32,
    record_s: f32,
    was_parked: bool,
    stashes: int,
    restores: int,
}

r3d_horse_keeper_default :: proc(horse: ^R3D_Horse, fade: ^R3D_Horse_Fade) -> R3D_Horse_Keeper {
    return {
        horse = horse,
        storage = horse,
        fade = fade,
        readiness = 70,
        stash_distance_m = R3D_HORSE_KEEPER_STASH_M,
        restore_distance_m = R3D_HORSE_KEEPER_RESTORE_M,
        record_every_s = R3D_HORSE_KEEPER_RECORD_EVERY_S,
    }
}

@(private="file")
ride_horizontal_distance :: proc "contextless" (a, b: [3]f32) -> f32 {
    return linalg.length([2]f32{a.x - b.x, a.z - b.z})
}

@(private="file")
ride_keeper_assign :: proc "contextless" (k: ^R3D_Horse_Keeper, horse: ^R3D_Horse) {
    k.horse = horse
    if k.ride != nil { k.ride.horse = horse }
}

r3d_horse_keeper_record_now :: proc(k: ^R3D_Horse_Keeper) {
    if k.horse == nil { return }
    k.record.pos = k.horse.pos
    k.record.yaw = k.horse.yaw
    k.record.readiness = k.readiness
    k.record.physics = k.horse^
    k.has_record = true
}

r3d_horse_keeper_recorded_position :: proc "contextless" (k: ^R3D_Horse_Keeper) -> [3]f32 {
    return k.record.pos
}

r3d_horse_keeper_setup :: proc(k: ^R3D_Horse_Keeper, w: ^R3D_Collision_World, fallback: [3]f32, fallback_yaw: f32, player_pos: [3]f32) -> ^R3D_Horse {
    if k.storage == nil { return nil }
    if !k.has_record {
        ride_keeper_assign(k, k.storage)
        r3d_horse_place(k.storage, w, fallback, fallback_yaw)
        k.storage.rider = false
        r3d_horse_keeper_record_now(k)
    }
    if ride_horizontal_distance(player_pos, k.record.pos) > k.restore_distance_m {
        ride_keeper_assign(k, nil)
        return nil
    }
    if k.horse == nil { k.storage^ = k.record.physics }
    ride_keeper_assign(k, k.storage)
    k.readiness = k.record.readiness
    k.horse.rider = false
    if k.fade != nil { r3d_horse_fade_finish(k.fade) }
    k.was_parked = true
    k.restores += 1
    return k.horse
}

r3d_horse_keeper_stash :: proc(k: ^R3D_Horse_Keeper) -> bool {
    if k.horse == nil || k.horse.rider { return false }
    r3d_horse_keeper_record_now(k)
    ride_keeper_assign(k, nil)
    k.was_parked = false
    k.record_s = 0
    k.stashes += 1
    return true
}

r3d_horse_keeper_restore :: proc(k: ^R3D_Horse_Keeper) -> ^R3D_Horse {
    if k.horse != nil || k.storage == nil || !k.has_record { return nil }
    k.storage^ = k.record.physics
    k.storage.pos = k.record.pos
    k.storage.yaw = k.record.yaw
    k.storage.rider = false
    k.readiness = k.record.readiness
    ride_keeper_assign(k, k.storage)
    if k.fade != nil { r3d_horse_fade_begin_in_from_hidden(k.fade) }
    k.was_parked = true
    k.record_s = 0
    k.restores += 1
    return k.horse
}

r3d_horse_keeper_step :: proc(k: ^R3D_Horse_Keeper, player_pos: [3]f32, dt: f32) {
    step := max(dt, 0)
    if k.horse == nil {
        if k.has_record && ride_horizontal_distance(player_pos, k.record.pos) < k.restore_distance_m {
            r3d_horse_keeper_restore(k)
        }
        return
    }
    parked := !k.horse.rider && k.horse.speed < 0.01
    k.record_s += step
    if (parked && !k.was_parked) || (!parked && k.record_s >= k.record_every_s) {
        r3d_horse_keeper_record_now(k)
        k.record_s = 0
    }
    k.was_parked = parked
    far := parked && ride_horizontal_distance(player_pos, k.horse.pos) > k.stash_distance_m
    if k.fade != nil {
        if far {
            r3d_horse_fade_out(k.fade)
        } else if k.fade.state == .Out || k.fade.state == .Gone {
            r3d_horse_fade_in(k.fade)
        }
        r3d_horse_fade_step(k.fade, step)
    }
    if far && (k.fade == nil || r3d_horse_fade_gone(k.fade)) {
        r3d_horse_keeper_stash(k)
    }
}
