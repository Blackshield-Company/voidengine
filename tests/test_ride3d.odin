package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"
import engine "../src/core"

@(private="file")
RIDE_DT :: f32(1.0 / 60.0)

@(private="file")
ride_add_box :: proc(out: ^[dynamic]engine.R3D_Tri, lo, hi: [3]f32, mask: u32 = 1) {
    c := [8][3]f32{{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z}, {lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z}}
    faces := [6][4]int{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 4, 7, 3}, {1, 2, 6, 5}, {3, 7, 6, 2}, {0, 1, 5, 4}}
    for f in faces {
        append(out, engine.r3d_tri_make(c[f[0]], c[f[1]], c[f[2]], mask), engine.r3d_tri_make(c[f[0]], c[f[2]], c[f[3]], mask))
    }
}

@(private="file")
ride_flat_world :: proc(size: f32 = 800, top: f32 = 0) -> (w: engine.R3D_Collision_World) {
    tris: [dynamic]engine.R3D_Tri
    ride_add_box(&tris, {-size * 0.5, top - 1, -size * 0.5}, {size * 0.5, top, size * 0.5})
    engine.r3d_world_add_mesh(&w, tris)
    return
}

@(private="file")
ride_horse :: proc(w: ^engine.R3D_Collision_World, at: [3]f32 = {}, yaw: f32 = 0) -> (h: engine.R3D_Horse) {
    h = engine.r3d_horse_default()
    engine.r3d_horse_place(&h, w, at + {0, 0.02, 0}, yaw)
    return
}

@(private="file")
ride_rider :: proc(at: [3]f32) -> (k: engine.R3D_Kcc) {
    k = engine.r3d_kcc_default()
    k.pos = at
    k.on_floor = true
    return
}

@(private="file")
ride_pair :: proc(k: ^engine.R3D_Kcc, h: ^engine.R3D_Horse) -> (r: engine.R3D_Ride) {
    r = engine.r3d_ride_default()
    r.rider = k
    r.horse = h
    return
}

@(private="file")
ride_force_mounted :: proc(r: ^engine.R3D_Ride) {
    r.state = .Mounted
    r.horse.rider = true
    r.rider.pos = engine.r3d_ride_seat_position(r.horse)
    r.yaw = r.horse.yaw
}

@(private="file")
ride_angle_error :: proc "contextless" (a, b: f32) -> f32 {
    return abs(engine.r3d_wrap_pi(a - b))
}

@(test)
test_ride3d_saddle_and_horse_local_transforms :: proc(t: ^testing.T) {
    h := engine.r3d_horse_default()
    h.pos = {10, 2, -3}
    h.yaw = 0
    testing.expect(t, engine.r3d_ride_saddle_position(&h) == [3]f32{10, 3.6, -2.95})
    testing.expect(t, engine.r3d_ride_seat_position(&h) == [3]f32{10, 2.12, -2.95})
    h.yaw = math.PI / 2
    saddle := engine.r3d_ride_saddle_position(&h)
    testing.expect(t, linalg.length(saddle - [3]f32{10.05, 3.6, -3}) < 1e-5)
    left := engine.r3d_ride_horse_point(&h, engine.R3D_RIDE_DISMOUNT_LOCALS[0])
    right := engine.r3d_ride_horse_point(&h, engine.R3D_RIDE_DISMOUNT_LOCALS[1])
    behind := engine.r3d_ride_horse_point(&h, engine.R3D_RIDE_DISMOUNT_LOCALS[2])
    testing.expect(t, linalg.length(left - [3]f32{10, 2, -1.6}) < 1e-5)
    testing.expect(t, linalg.length(right - [3]f32{10, 2, -4.4}) < 1e-5)
    testing.expect(t, linalg.length(behind - [3]f32{12.4, 2, -3}) < 1e-5)
}

@(test)
test_ride3d_mount_eligibility_limits_sight_and_transition :: proc(t: ^testing.T) {
    h := engine.r3d_horse_default()
    h.pos = {2.5, 1.5, 0}
    h.speed = 1.9
    k := ride_rider({})
    r := ride_pair(&k, &h)
    testing.expect(t, engine.r3d_ride_can_mount(&r, nil))
    h.pos.x = 2.5001
    testing.expect(t, engine.r3d_ride_mount_refusal(&r, nil) == .Too_Far)
    h.pos = {0, 1.5001, 0}
    testing.expect(t, engine.r3d_ride_mount_refusal(&r, nil) == .Too_High)
    h.pos.y = 1.5
    h.speed = 1.9001
    testing.expect(t, engine.r3d_ride_mount_refusal(&r, nil) == .Too_Fast)
    h.speed = 1.9
    r.state = .Mounting
    testing.expect(t, engine.r3d_ride_mount_refusal(&r, nil) == .Not_Ready)
    r.state = .On_Foot
    h.rider = true
    testing.expect(t, engine.r3d_ride_mount_refusal(&r, nil) == .Not_Ready)
    h.rider = false
    r.horse = nil
    testing.expect(t, engine.r3d_ride_mount_refusal(&r, nil) == .No_Horse)

    w := ride_flat_world()
    defer engine.r3d_world_destroy(&w)
    tris: [dynamic]engine.R3D_Tri
    ride_add_box(&tris, {-1.05, 0, -3}, {-0.75, 3, 3})
    engine.r3d_world_add_mesh(&w, tris)
    h2 := ride_horse(&w)
    k2 := ride_rider({-1.8, h2.pos.y, 0})
    r2 := ride_pair(&k2, &h2)
    testing.expect(t, engine.r3d_ride_mount_refusal(&r2, &w) == .Blocked_Sight)
    testing.expect(t, !engine.r3d_ride_interact(&r2, &w))
    testing.expect(t, r2.failed_interacts == 1 && r2.refused_mounts == 1)
    testing.expect(t, r2.state == .On_Foot && !h2.rider)
}

@(test)
test_ride3d_mount_smoothstep_duration_attachment_and_fade_finish :: proc(t: ^testing.T) {
    w := ride_flat_world()
    defer engine.r3d_world_destroy(&w)
    h := ride_horse(&w)
    k := ride_rider({-1.5, h.pos.y, 0})
    c := engine.r3d_follow_default()
    c.probe_enabled = false
    r := ride_pair(&k, &h)
    r.camera = &c
    r.yaw = -math.PI / 2
    engine.r3d_horse_fade_begin_in_from_hidden(&r.fade)
    engine.r3d_horse_fade_step(&r.fade, 0.1)
    testing.expect(t, engine.r3d_ride_mount(&r, &w))
    testing.expect(t, h.rider && r.state == .Mounting && r.mounts == 1)
    testing.expect(t, r.fade.state == .Opaque && r.fade.alpha == 1)
    testing.expect(t, c.riding && c.requested_zoom == 18)
    start := k.pos
    for i in 0 ..< 54 {
        engine.r3d_ride_step(&r, &w, {}, RIDE_DT)
        if i == 0 {
            testing.expect(t, ride_angle_error(r.yaw, -math.PI / 2 + 0.2) < 1e-5)
        }
        if i == 26 {
            seat := engine.r3d_ride_seat_position(&h)
            expected := start + (seat - start) * 0.5
            testing.expectf(t, linalg.length(k.pos - expected) < 2e-5, "mount midpoint error %v", linalg.length(k.pos - expected))
        }
        if i < 53 { testing.expect(t, r.state == .Mounting) }
    }
    testing.expect(t, r.state == .Mounted && r.transition_s >= 0.9)
    testing.expect(t, linalg.length(k.pos - engine.r3d_ride_seat_position(&h)) < 1e-6)
    testing.expect(t, ride_angle_error(r.yaw, h.yaw) == 0)
    testing.expect(t, k.vel == h.vel && h.rider)
}

@(test)
test_ride3d_mounted_travel_is_deterministic_and_drives_lookahead :: proc(t: ^testing.T) {
    w := ride_flat_world()
    defer engine.r3d_world_destroy(&w)
    h1 := ride_horse(&w)
    h2 := ride_horse(&w)
    k1 := ride_rider({-1.5, h1.pos.y, 0})
    k2 := ride_rider({-1.5, h2.pos.y, 0})
    c1 := engine.r3d_follow_default()
    c2 := engine.r3d_follow_default()
    r1 := ride_pair(&k1, &h1)
    r2 := ride_pair(&k2, &h2)
    r1.camera = &c1
    r2.camera = &c2
    testing.expect(t, engine.r3d_ride_mount(&r1, &w) && engine.r3d_ride_mount(&r2, &w))
    for i in 0 ..< 180 {
        input := engine.R3D_Ride_Input{steer = {0, 0, -1}, gait_up = i == 80}
        engine.r3d_ride_step(&r1, &w, input, RIDE_DT)
        engine.r3d_ride_step(&r2, &w, input, RIDE_DT)
        testing.expect(t, k1.pos == k2.pos && r1.yaw == r2.yaw && h1.pos == h2.pos && h1.yaw == h2.yaw)
        if r1.state == .Mounted {
            testing.expect(t, linalg.length(k1.pos - engine.r3d_ride_seat_position(&h1)) < 1e-5)
            testing.expect(t, ride_angle_error(r1.yaw, h1.yaw) == 0)
            testing.expect(t, k1.vel == h1.vel)
        }
    }
    testing.expect(t, h1.speed > 3.9)
    expected := [3]f32{h1.vel.x, 0, h1.vel.z} / 12 * 3
    testing.expect(t, linalg.length(c1.look_ahead - expected) < 1e-5)
}

@(test)
test_ride3d_dismount_smoothstep_duration_release_and_camera_restore :: proc(t: ^testing.T) {
    w := ride_flat_world()
    defer engine.r3d_world_destroy(&w)
    h := ride_horse(&w)
    k := ride_rider({-1.5, h.pos.y, 0})
    c := engine.r3d_follow_default()
    c.probe_enabled = false
    r := ride_pair(&k, &h)
    r.camera = &c
    engine.r3d_follow_set_zoom(&c, 11)
    testing.expect(t, engine.r3d_ride_mount(&r, &w))
    for _ in 0 ..< 54 { engine.r3d_ride_step(&r, &w, {}, RIDE_DT) }
    testing.expect(t, engine.r3d_ride_interact(&r, &w))
    testing.expect(t, r.state == .Dismounting && h.rider)
    seat := engine.r3d_ride_seat_position(&h)
    for i in 0 ..< 48 {
        engine.r3d_ride_step(&r, &w, {}, RIDE_DT)
        if i == 23 {
            expected := seat + (r.landing - seat) * 0.5
            testing.expectf(t, linalg.length(k.pos - expected) < 2e-5, "dismount midpoint error %v", linalg.length(k.pos - expected))
        }
        if i < 47 { testing.expect(t, r.state == .Dismounting && h.rider) }
    }
    testing.expect(t, r.state == .On_Foot && !h.rider && r.dismounts == 1)
    testing.expect(t, k.pos == r.landing && k.vel == [3]f32{} && k.on_floor)
    testing.expect(t, linalg.length(k.pos - [3]f32{-1.4, 0.02, 0}) < 1e-5)
    testing.expect(t, ride_angle_error(r.yaw, h.yaw) == 0)
    testing.expect(t, !c.riding && c.requested_zoom == 11 && c.look_ahead == [3]f32{})
}

@(test)
test_ride3d_dismount_refused_above_mount_speed_limit :: proc(t: ^testing.T) {
    w := ride_flat_world()
    defer engine.r3d_world_destroy(&w)
    h := ride_horse(&w)
    k := ride_rider({})
    r := ride_pair(&k, &h)
    ride_force_mounted(&r)
    h.speed = 12
    testing.expect(t, !engine.r3d_ride_interact(&r, &w))
    testing.expect(t, r.last_refusal == .Too_Fast)
    testing.expect(t, r.state == .Mounted && h.rider && r.dismounts == 0)
    h.speed = engine.R3D_RIDE_MOUNT_MAX_SPEED_MPS
    testing.expect(t, engine.r3d_ride_interact(&r, &w))
    testing.expect(t, r.last_refusal == .None && r.state == .Dismounting && h.rider)
}

@(test)
test_ride3d_dismount_left_right_behind_order :: proc(t: ^testing.T) {
    locals := engine.R3D_RIDE_DISMOUNT_LOCALS
    for blocked in 0 ..< 3 {
        w := ride_flat_world()
        tris: [dynamic]engine.R3D_Tri
        for i in 0 ..< blocked {
            local := locals[i]
            ride_add_box(&tris, {local.x + 0.45, 0, local.z - 1}, {local.x + 0.65, 3, local.z + 1})
        }
        engine.r3d_world_add_mesh(&w, tris)
        h := ride_horse(&w)
        k := ride_rider({-1.5, h.pos.y, 0})
        r := ride_pair(&k, &h)
        ride_force_mounted(&r)
        landing, _, refusal, ok := engine.r3d_ride_find_landing(&r, &w)
        testing.expect(t, ok && refusal == .None)
        expected_local := locals[blocked]
        testing.expectf(t, abs(landing.x - expected_local.x) < 1e-5 && abs(landing.z - expected_local.z) < 1e-5, "blocked %v landing %v", blocked, landing)
        testing.expect(t, abs(landing.y - 0.02) < 1e-5)
        engine.r3d_world_destroy(&w)
    }
}

@(test)
test_ride3d_refusal_counters_no_horse_cliff_and_low_clearance :: proc(t: ^testing.T) {
    h := engine.r3d_horse_default()
    k := ride_rider({})
    r := ride_pair(&k, &h)
    r.horse = nil
    testing.expect(t, !engine.r3d_ride_interact(&r, nil))
    testing.expect(t, r.failed_interacts == 1 && r.no_horse_refusals == 1)
    testing.expect(t, r.cliff_refusals == 0 && r.low_clearance_refusals == 0)

    empty: engine.R3D_Collision_World
    h2 := engine.r3d_horse_default()
    h2.pos = {0, 0.01, 0}
    h2.on_floor = true
    k2 := ride_rider({})
    r2 := ride_pair(&k2, &h2)
    ride_force_mounted(&r2)
    testing.expect(t, !engine.r3d_ride_interact(&r2, &empty))
    testing.expect(t, r2.last_refusal == .Cliff && r2.cliff_refusals == 1)
    testing.expect(t, r2.failed_interacts == 1 && r2.state == .Mounted && h2.rider)
    engine.r3d_world_destroy(&empty)

    w := ride_flat_world()
    tris: [dynamic]engine.R3D_Tri
    for local in engine.R3D_RIDE_DISMOUNT_LOCALS {
        ride_add_box(&tris, {local.x + 0.45, 0, local.z - 1}, {local.x + 0.65, 3, local.z + 1})
    }
    engine.r3d_world_add_mesh(&w, tris)
    h3 := ride_horse(&w)
    k3 := ride_rider({})
    r3 := ride_pair(&k3, &h3)
    ride_force_mounted(&r3)
    testing.expect(t, !engine.r3d_ride_interact(&r3, &w))
    testing.expect(t, r3.last_refusal == .Low_Clearance && r3.low_clearance_refusals == 1)
    testing.expect(t, r3.failed_interacts == 1 && r3.cliff_refusals == 0 && r3.state == .Mounted && h3.rider)
    engine.r3d_world_destroy(&w)
}

@(test)
test_ride3d_dismount_under_low_roof :: proc(t: ^testing.T) {
    w := ride_flat_world()
    defer engine.r3d_world_destroy(&w)
    tris: [dynamic]engine.R3D_Tri
    ride_add_box(&tris, {-4, 2.5, -4}, {4, 2.7, 4})
    engine.r3d_world_add_mesh(&w, tris)
    h := ride_horse(&w)
    k := ride_rider({})
    r := ride_pair(&k, &h)
    ride_force_mounted(&r)
    testing.expect(t, engine.r3d_ride_interact(&r, &w))
    testing.expect(t, r.last_refusal == .None && r.state == .Dismounting)
    testing.expect(t, abs(r.landing.y - 0.02) < 1e-5)
}

@(test)
test_ride3d_dismount_through_thin_walls_is_refused :: proc(t: ^testing.T) {
    w := ride_flat_world()
    defer engine.r3d_world_destroy(&w)
    tris: [dynamic]engine.R3D_Tri
    ride_add_box(&tris, {-0.8, 0, -0.3}, {-0.7, 2.5, 0.3})
    ride_add_box(&tris, {0.7, 0, -0.3}, {0.8, 2.5, 0.3})
    ride_add_box(&tris, {-0.3, 0, 1.1}, {0.3, 2.5, 1.2})
    engine.r3d_world_add_mesh(&w, tris)
    h := ride_horse(&w)
    k := ride_rider({})
    r := ride_pair(&k, &h)
    ride_force_mounted(&r)
    testing.expect(t, !engine.r3d_ride_interact(&r, &w))
    testing.expect(t, r.last_refusal == .Blocked_Sight)
    testing.expect(t, r.state == .Mounted && h.rider && r.dismounts == 0)
}

@(test)
test_ride3d_dismount_ground_window :: proc(t: ^testing.T) {
    for top in ([]f32{1.5, 1.5001, -1.5, -1.5001}) {
        w: engine.R3D_Collision_World
        tris: [dynamic]engine.R3D_Tri
        append(&tris,
            engine.r3d_tri_make({-400, top, -400}, {-400, top, 400}, {400, top, 400}, 1),
            engine.r3d_tri_make({-400, top, -400}, {400, top, 400}, {400, top, -400}, 1))
        engine.r3d_world_add_mesh(&w, tris)
        h := engine.r3d_horse_default()
        h.pos = {0, 0, 0}
        h.on_floor = true
        k := ride_rider({})
        r := ride_pair(&k, &h)
        ride_force_mounted(&r)
        _, _, refusal, ok := engine.r3d_ride_find_landing(&r, &w)
        if abs(top) <= 1.5 {
            testing.expectf(t, ok && refusal == .None, "ground top %v refusal %v", top, refusal)
        } else {
            testing.expectf(t, !ok && refusal == .Cliff, "ground top %v refusal %v", top, refusal)
        }
        engine.r3d_world_destroy(&w)
    }
}

@(test)
test_ride3d_fade_linear_reversal_and_exact_half_second :: proc(t: ^testing.T) {
    f := engine.r3d_horse_fade_default()
    testing.expect(t, f.state == .Opaque && f.alpha == 1 && !engine.r3d_horse_fade_active(&f))
    engine.r3d_horse_fade_in(&f)
    testing.expect(t, f.state == .Opaque)
    engine.r3d_horse_fade_begin_in_from_hidden(&f)
    testing.expect(t, f.state == .In && f.alpha == 0 && engine.r3d_horse_fade_active(&f))
    engine.r3d_horse_fade_step(&f, 0.125)
    testing.expect(t, abs(f.alpha - 0.25) < 1e-6)
    engine.r3d_horse_fade_step(&f, 0.125)
    testing.expect(t, abs(f.alpha - 0.5) < 1e-6)
    engine.r3d_horse_fade_out(&f)
    testing.expect(t, f.state == .Out && f.alpha == 0.5)
    engine.r3d_horse_fade_step(&f, 0.1)
    testing.expect(t, abs(f.alpha - 0.3) < 1e-6)
    engine.r3d_horse_fade_in(&f)
    testing.expect(t, f.state == .In && abs(f.alpha - 0.3) < 1e-6)
    engine.r3d_horse_fade_step(&f, 0.1)
    testing.expect(t, abs(f.alpha - 0.5) < 1e-6)
    engine.r3d_horse_fade_finish(&f)
    testing.expect(t, f.state == .Opaque && f.alpha == 1)

    engine.r3d_horse_fade_begin_in_from_hidden(&f)
    steps := 0
    previous := f.alpha
    for f.state == .In && steps < 100 {
        engine.r3d_horse_fade_step(&f, RIDE_DT)
        steps += 1
        testing.expect(t, f.alpha > previous)
        previous = f.alpha
    }
    testing.expect(t, steps == 30 && f.state == .Opaque && f.alpha == 1)
    engine.r3d_horse_fade_out(&f)
    steps = 0
    for f.state == .Out && steps < 100 {
        engine.r3d_horse_fade_step(&f, RIDE_DT)
        steps += 1
        testing.expect(t, f.alpha < previous)
        previous = f.alpha
    }
    testing.expect(t, steps == 30 && engine.r3d_horse_fade_gone(&f) && f.alpha == 0)
    engine.r3d_horse_fade_out(&f)
    testing.expect(t, f.state == .Gone)
}

@(test)
test_ride3d_keeper_stash_restore_record_and_physics :: proc(t: ^testing.T) {
    w := ride_flat_world()
    defer engine.r3d_world_destroy(&w)
    h := ride_horse(&w, {3, 0, 4}, 0.75)
    fade := engine.r3d_horse_fade_default()
    keeper := engine.r3d_horse_keeper_default(&h, &fade)
    keeper.readiness = 42
    rider := ride_rider({})
    ride := ride_pair(&rider, &h)
    keeper.ride = &ride
    engine.r3d_horse_keeper_record_now(&keeper)
    original_pos := h.pos
    original_yaw := h.yaw
    original_vel := h.vel
    original_floor := h.floor_n
    original_mask := h.mask
    original_steps := h.physics_steps
    original_record := keeper.record

    for _ in 0 ..< 12 { engine.r3d_horse_keeper_step(&keeper, {250, 0, 0}, RIDE_DT) }
    testing.expect(t, keeper.horse == &h && keeper.stashes == 0 && fade.state == .Out)
    testing.expect(t, abs(fade.alpha - 0.6) < 1e-5)
    testing.expect(t, h.pos == original_pos && h.yaw == original_yaw && h.vel == original_vel && h.floor_n == original_floor)
    mid := fade.alpha
    engine.r3d_horse_keeper_step(&keeper, {30, 0, 0}, RIDE_DT)
    testing.expect(t, fade.state == .In && fade.alpha > mid && abs(fade.alpha - (mid + RIDE_DT / 0.5)) < 1e-5)
    for _ in 0 ..< 30 { engine.r3d_horse_keeper_step(&keeper, {30, 0, 0}, RIDE_DT) }
    testing.expect(t, fade.state == .Opaque && keeper.stashes == 0)

    for _ in 0 ..< 30 { engine.r3d_horse_keeper_step(&keeper, {250, 0, 0}, RIDE_DT) }
    testing.expect(t, keeper.horse == nil && ride.horse == nil && keeper.stashes == 1 && fade.state == .Gone)
    testing.expect(t, keeper.record.pos == original_pos && keeper.record.yaw == original_yaw && keeper.record.readiness == 42)
    h.pos = {999, 999, 999}
    h.yaw = 3
    h.vel = {8, 9, 10}
    for _ in 0 ..< 120 { engine.r3d_horse_keeper_step(&keeper, {250, 0, 0}, RIDE_DT) }
    engine.r3d_horse_keeper_record_now(&keeper)
    testing.expect(t, keeper.record.pos == original_record.pos && keeper.record.yaw == original_record.yaw && keeper.record.readiness == original_record.readiness)
    testing.expect(t, keeper.record.physics.vel == original_record.physics.vel)

    engine.r3d_horse_keeper_step(&keeper, {20, 0, 0}, RIDE_DT)
    testing.expect(t, keeper.horse == &h && ride.horse == &h && keeper.restores == 1)
    testing.expect(t, fade.state == .In && fade.alpha == 0)
    testing.expectf(t, linalg.length(h.pos - original_pos) <= 0.05, "restore position error %v", linalg.length(h.pos - original_pos))
    testing.expectf(t, math.to_degrees(ride_angle_error(h.yaw, original_yaw)) <= 1, "restore yaw error %v", math.to_degrees(ride_angle_error(h.yaw, original_yaw)))
    testing.expect(t, h.pos == original_pos && h.yaw == original_yaw && keeper.readiness == 42)
    testing.expect(t, h.vel == original_vel && h.floor_n == original_floor && h.mask == original_mask && h.physics_steps == original_steps)
    last := fade.alpha
    for i in 0 ..< 30 {
        engine.r3d_horse_keeper_step(&keeper, {20, 0, 0}, RIDE_DT)
        testing.expect(t, fade.alpha >= last)
        last = fade.alpha
        if i < 29 { testing.expect(t, fade.state == .In) }
    }
    testing.expect(t, fade.state == .Opaque && fade.alpha == 1)
    testing.expect(t, h.pos == original_pos && h.yaw == original_yaw && h.vel == original_vel)
}

@(test)
test_ride3d_keeper_thresholds_and_ridden_stash_refusal :: proc(t: ^testing.T) {
    h := engine.r3d_horse_default()
    h.pos = {0, 0.01, 0}
    h.on_floor = true
    fade := engine.r3d_horse_fade_default()
    keeper := engine.r3d_horse_keeper_default(&h, &fade)
    engine.r3d_horse_keeper_record_now(&keeper)
    engine.r3d_horse_keeper_step(&keeper, {200, 0, 0}, 2)
    testing.expect(t, keeper.horse == &h && keeper.stashes == 0 && fade.state == .Opaque)
    engine.r3d_horse_keeper_step(&keeper, {200.001, 0, 0}, 0.5)
    testing.expect(t, keeper.horse == nil && keeper.stashes == 1)
    engine.r3d_horse_keeper_step(&keeper, {180, 0, 0}, 1)
    testing.expect(t, keeper.horse == nil && keeper.restores == 0)
    engine.r3d_horse_keeper_step(&keeper, {179.999, 0, 0}, RIDE_DT)
    testing.expect(t, keeper.horse == &h && keeper.restores == 1 && fade.state == .In)
    h.rider = true
    testing.expect(t, !engine.r3d_horse_keeper_stash(&keeper))
    engine.r3d_horse_keeper_step(&keeper, {250, 0, 0}, 2)
    testing.expect(t, keeper.horse == &h && keeper.stashes == 1)
}

@(test)
test_ride3d_keeper_setup_load_is_opaque_and_records_fallback :: proc(t: ^testing.T) {
    w := ride_flat_world()
    defer engine.r3d_world_destroy(&w)
    h := engine.r3d_horse_default()
    fade := engine.r3d_horse_fade_default()
    keeper := engine.r3d_horse_keeper_default(&h, &fade)
    result := engine.r3d_horse_keeper_setup(&keeper, &w, {3, 0, 4}, 0.75, {})
    testing.expect(t, result == &h && keeper.has_record && keeper.restores == 1)
    testing.expect(t, fade.state == .Opaque && fade.alpha == 1 && keeper.readiness == 70)
    testing.expect(t, abs(h.yaw - 0.75) < 1e-6 && abs(h.pos.x - 3) < 1e-6 && abs(h.pos.z - 4) < 1e-6)
    testing.expect(t, keeper.record.pos == h.pos && keeper.record.yaw == h.yaw)

    far_horse := engine.r3d_horse_default()
    far_fade := engine.r3d_horse_fade_default()
    far := engine.r3d_horse_keeper_default(&far_horse, &far_fade)
    testing.expect(t, engine.r3d_horse_keeper_setup(&far, &w, {3, 0, 4}, 0, {250, 0, 0}) == nil)
    testing.expect(t, far.horse == nil && far.has_record && far.restores == 0)
    engine.r3d_horse_keeper_step(&far, {20, 0, 0}, RIDE_DT)
    testing.expect(t, far.horse == &far_horse && far.restores == 1 && far_fade.state == .In && far_fade.alpha == 0)
}

@(private = "file")
seat_model_bounds :: proc(m: ^engine.R3D_Model) -> (bmin, bmax: [3]f32) {
    pose: engine.R3D_Model_Pose
    engine.r3d_model_pose_init(&pose, m)
    defer engine.r3d_model_pose_destroy(&pose)
    bmin = {max(f32), max(f32), max(f32)}
    bmax = {min(f32), min(f32), min(f32)}
    for &p in m.prims {
        mm := linalg.MATRIX4F32_IDENTITY
        if p.skin < 0 && p.node >= 0 { mm = pose.global[p.node] }
        for c in 0 ..< 8 {
            q := [3]f32{c & 1 != 0 ? p.bounds_max.x : p.bounds_min.x, c & 2 != 0 ? p.bounds_max.y : p.bounds_min.y, c & 4 != 0 ? p.bounds_max.z : p.bounds_min.z}
            w := engine.r3d_mat4_transform_point(mm, q)
            bmin = linalg.min(bmin, w)
            bmax = linalg.max(bmax, w)
        }
    }
    return
}

// The drawn rider (examples/templar_valley mounted_rider_feet, via
// r3d_ride_rider_root_model) must put the knight's hips on the ride controller's
// saddle R3D_RIDE_SADDLE_LOCAL, laterally and fore-aft, at every horse gait.
@(test)
test_ride3d_rendered_seat_matches_saddle :: proc(t: ^testing.T) {
    horse_path := "examples/templar_valley/assets/fetched/horse.glb"
    king_path := "examples/templar_valley/assets/fetched/king.glb"
    if !os.exists(horse_path) || !os.exists(king_path) { return }
    horse, hok := engine.r3d_model_load(horse_path)
    defer engine.r3d_model_destroy(&horse)
    king, kok := engine.r3d_model_load(king_path)
    defer engine.r3d_model_destroy(&king)
    testing.expect(t, hok && kok)
    if !hok || !kok { return }

    kmin, kmax := seat_model_bounds(&king)
    king_scale := f32(1.85) / max(kmax.y - kmin.y, 0.01)
    kpose: engine.R3D_Model_Pose
    engine.r3d_model_pose_init(&kpose, &king)
    defer engine.r3d_model_pose_destroy(&kpose)
    king_hips: [3]f32
    if hi := engine.r3d_skeleton_find(&king.skeleton, "Hips"); hi >= 0 {
        king_hips = engine.r3d_mat4_transform_point(kpose.global[hi], {0, 0, 0})
    }

    hpose: engine.R3D_Model_Pose
    engine.r3d_model_pose_init(&hpose, &horse)
    defer engine.r3d_model_pose_destroy(&hpose)
    back_node := engine.r3d_skeleton_find(&horse.skeleton, "Back")
    testing.expect(t, back_node >= 0)
    if back_node < 0 { return }
    horse_scale := f32(1.55) / max(engine.r3d_mat4_transform_point(hpose.global[back_node], {0, 0, 0}).y, 0.01)
    saddle_model := engine.r3d_ride_local_to_horse_model(engine.R3D_RIDE_SADDLE_LOCAL, horse_scale)

    idle := engine.r3d_anim_find_clip(horse.clips[:], "Idle")
    walk := engine.r3d_anim_find_clip(horse.clips[:], "Walk")
    gallop := engine.r3d_anim_find_clip(horse.clips[:], "Gallop")
    testing.expect(t, idle >= 0 && walk >= 0 && gallop >= 0)

    // gait: 0 idle, 1 walk, 2 trot (2/3 walk + 1/3 gallop), 3 canter (1/3 + 2/3), 4 gallop
    names := [5]string{"idle", "walk", "trot", "canter", "gallop"}
    worst_xz: f32
    for gait in 0 ..< 5 {
        for k in 0 ..< 12 {
            phase := f32(k) / 12
            switch gait {
            case 0:
                engine.r3d_anim_clip_sample(&horse.skeleton, &horse.clips[idle], phase * horse.clips[idle].duration, true, hpose.local[:])
            case 1:
                engine.r3d_anim_clip_sample(&horse.skeleton, &horse.clips[walk], phase * horse.clips[walk].duration, true, hpose.local[:])
            case 4:
                engine.r3d_anim_clip_sample(&horse.skeleton, &horse.clips[gallop], phase * horse.clips[gallop].duration, true, hpose.local[:])
            case 2, 3:
                scratch := make([]engine.R3D_Trs, len(hpose.local))
                defer delete(scratch)
                w: f32 = gait == 2 ? 1.0 / 3.0 : 2.0 / 3.0
                engine.r3d_anim_sample_blend2(&horse.skeleton, &horse.clips[walk], &horse.clips[gallop], phase, w, scratch, hpose.local[:])
            }
            engine.r3d_model_pose_finish(&hpose, &horse)
            back := engine.r3d_mat4_transform_point(hpose.global[back_node], {0, 0, 0})
            root := engine.r3d_ride_rider_root_model(saddle_model, back.y, king_hips, king_scale, horse_scale)
            // hips = root + hips offset (both models face +z, drawn with the same yaw)
            // mounted_rider_feet lowers the root by (hips height - 0.12 m), so the hips sit 0.12 m above the back point
            root.y -= (king_hips.y * king_scale - 0.12) / horse_scale
            hips_model := root + king_hips * (king_scale / horse_scale)
            hips_local := engine.r3d_horse_model_to_ride_local(hips_model, horse_scale)
            dxz := linalg.length([2]f32{hips_local.x - engine.R3D_RIDE_SADDLE_LOCAL.x, hips_local.z - engine.R3D_RIDE_SADDLE_LOCAL.z})
            worst_xz = max(worst_xz, dxz)
            if dxz > 0.03 {
                testing.expectf(t, false, "%s phase %.2f: hips off saddle by %.3f m (ride-local %v)", names[gait], phase, dxz, hips_local)
            }
        }
    }
    testing.expectf(t, worst_xz < 0.03, "rendered hips vs saddle, horizontal worst %.4f m", worst_xz)
}


// Dismount next to a low eave / fence top: the ground probe starts above the
// horse's feet, so a ledge lower than that used to count as ground and the
// rider was set down on top of it (on a roof slope or a fence rail). The
// landing must be ground the rider can actually step onto: within a step of
// the horse's ground going up, walkable, and reached without anything in
// between; here the open right side wins.
@(test)
test_ride3d_dismount_not_onto_eave_or_fence :: proc(t: ^testing.T) {
    for slope in ([2]bool{false, true}) {
        w := ride_flat_world()
        tris: [dynamic]engine.R3D_Tri
        left := engine.R3D_RIDE_DISMOUNT_LOCALS[0]
        if slope {
            // a roof edge sloping down toward the horse, 1.0-1.4 m up
            a := [3]f32{left.x - 1.2, 1.4, -1.5}
            b := [3]f32{left.x + 0.5, 1.0, -1.5}
            c := [3]f32{left.x + 0.5, 1.0, 1.5}
            d := [3]f32{left.x - 1.2, 1.4, 1.5}
            append(&tris, engine.r3d_tri_make(a, c, b, 1), engine.r3d_tri_make(a, d, c, 1))
        } else {
            ride_add_box(&tris, {left.x - 0.6, 0.9, -1.5}, {left.x + 0.5, 1.25, 1.5}) // fence rail / low beam
        }
        engine.r3d_world_add_mesh(&w, tris)
        h := ride_horse(&w)
        k := ride_rider({})
        r := ride_pair(&k, &h)
        ride_force_mounted(&r)
        pos, _, refusal, ok := engine.r3d_ride_find_landing(&r, &w)
        testing.expectf(t, ok && refusal == .None, "slope=%v refusal %v", slope, refusal)
        testing.expectf(t, abs(pos.y - h.pos.y) < 0.1, "slope=%v landed at y %.2f (horse ground %.2f)", slope, pos.y, h.pos.y)
        testing.expectf(t, pos.x > 0.5, "slope=%v landed on the blocked left side %v", slope, pos)
        engine.r3d_world_destroy(&w)
    }
}

// A game that animates the climb lengthens the transitions: the state flips
// after ride.mount_s / dismount_s, and the defaults stay the constants.
@(test)
test_ride3d_custom_transition_lengths :: proc(t: ^testing.T) {
    w := ride_flat_world()
    defer engine.r3d_world_destroy(&w)
    h := ride_horse(&w)
    k := ride_rider({-1.5, h.pos.y, 0})
    r := ride_pair(&k, &h)
    testing.expect(t, r.mount_s == engine.R3D_RIDE_MOUNT_DURATION_S && r.dismount_s == engine.R3D_RIDE_DISMOUNT_DURATION_S)
    r.mount_s = 2.5
    r.dismount_s = 2.0
    dt := f32(1.0 / 60.0)
    engine.r3d_ride_step(&r, &w, {interact = true}, dt)
    testing.expect(t, r.state == .Mounting)
    steps := 1
    for r.state == .Mounting && steps < 600 {
        engine.r3d_ride_step(&r, &w, {}, dt)
        steps += 1
    }
    testing.expect(t, r.state == .Mounted)
    testing.expectf(t, abs(f32(steps) * dt - 2.5) < 2.5 * dt, "mount took %v s", f32(steps) * dt)
    engine.r3d_ride_step(&r, &w, {interact = true}, dt)
    testing.expect(t, r.state == .Dismounting)
    steps = 1
    for r.state == .Dismounting && steps < 600 {
        engine.r3d_ride_step(&r, &w, {}, dt)
        steps += 1
    }
    testing.expect(t, r.state == .On_Foot)
    testing.expectf(t, abs(f32(steps) * dt - 2.0) < 2.5 * dt, "dismount took %v s", f32(steps) * dt)
}
