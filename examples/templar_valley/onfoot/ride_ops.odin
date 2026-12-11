package onfoot

import "core:fmt"
import "core:math"
import ve "../../../src/core"

ride_reset_local :: proc(x, z: f32) -> Op {
    return {kind = .Reset, at = world({x, 0, z}), yaw = 0, zoom = 14, seg = "reset"}
}

ride_horse_local :: proc(x, z, yaw: f32) -> Op {
    return {kind = .Horse, at = world({x, 0, z}), angle = yaw, seg = "horse_place"}
}

ride_to_local :: proc(x, z: f32, gait: int, tol: f32, seg: string) -> Op {
    w := world({x, 0, z})
    return {kind = .Ride, to = {w.x, w.z}, gait = gait, tol = tol, seg = seg}
}

ride_hold :: proc(dir: [2]f32, gait: int, secs: f32, blocked: bool, seg: string, pad := false) -> Op {
    return {kind = .RHold, dir = dir, gait = gait, secs = secs, blocked = blocked, seg = seg, pad = pad}
}

ride_mount :: proc(seg: string, pad := false) -> Op { return {kind = .Mount, seg = seg, pad = pad} }
ride_dismount :: proc(seg: string, pad := false) -> Op { return {kind = .Dismount, seg = seg, pad = pad} }
ride_brake :: proc(secs: f32, seg: string) -> Op { return {kind = .Brake, secs = secs, seg = seg} }

route_ride_fixture_ops :: proc(allocator := context.allocator) -> [dynamic]Op {
    ops := make([dynamic]Op, allocator)
    append(&ops,
        ride_reset_local(-55, -2),
        ride_horse_local(-55, 0, -math.PI / 2),
        idle(0.5),
        ride_mount("mount_flat"),
        ride_to_local(-30, -2, 1, 3, "lane_walk"),
        ride_to_local(-10, -2, 2, 3, "lane_trot"),
        ride_to_local(20, -2, 3, 3, "lane_canter"),
        ride_brake(2, "brake"),
        ride_hold({0, 1}, 2, 2.5, false, "turn_trot"),
        ride_hold({-1, 0}, 2, 2.5, false, "turn_trot2"),
        ride_hold({0, -1}, 2, 2.5, false, "turn_trot_back", true),
        ride_hold({1, 0}, 2, 3, false, "turn_trot_back2", true),
        ride_hold({1, 0}, 4, 2.5, true, "no_horse_zone"),
        idle(1, "zone_halt"),
        ride_dismount("dismount_flat", true),
        Op{kind = .Go, to = {world({54, 0, -2}).x, world({54, 0, -2}).z}, run = false, tol = 0.8, seg = "zone_on_foot"},
        ride_reset_local(-55, 18),
        ride_horse_local(-55, 16.2, -math.PI / 2),
        idle(0.5),
        ride_mount("mount_flat2", true),
        ride_to_local(-36, 18, 3, 2, "ramp_canter"),
        ride_to_local(-22, 18, 3, 2, "ramp_down"),
        ride_to_local(-7.5, 18, 1, 1, "ridge_up"),
        ride_brake(1.5, "brake_ridge"),
        ride_dismount("dismount_slope"),
        idle(0.5),
        ride_mount("mount_slope"),
        ride_hold({0, 1}, 2, 5, true, "cliff_edge"),
        ride_hold({0, -1}, 1, 3.5, false, "edge_turn"),
        ride_brake(1, "brake_cliff"),
        ride_to_local(1, 18, 1, 1, "to_bridge"),
        ride_to_local(22, 18, 2, 2, "bridge"),
        Op{kind = .Prop, lo = world({24, 2.5, 10}), hi = world({24.6, 2.8, 26}), seg = "beam"},
        ride_hold({1, 0}, 2, 4, true, "overhang_halt"),
        ride_brake(1, "brake_overhang"),
        ride_dismount("dismount_overhang"),
        ride_reset_local(38, 21),
        ride_horse_local(40, 21, math.PI),
        idle(0.5),
        ride_mount("mount_steep"),
        ride_hold({0, 1}, 2, 5, true, "steep_refused"),
        ride_brake(1, "brake_steep"),
        ride_dismount("dismount_end"),
        idle(1, "end"),
    )
    return ops
}

ride_ground_xz :: proc(hf: ^ve.R3D_Heightfield, xz: [2]f32) -> [3]f32 {
    y := f32(0)
    if hf != nil { y = ve.r3d_hf_height(hf, xz.x, xz.y) }
    return {xz.x, y, xz.y}
}

ride_valley_reset :: proc(hf: ^ve.R3D_Heightfield, xz: [2]f32) -> Op {
    return {kind = .Reset, at = ride_ground_xz(hf, xz), yaw = 1, zoom = 14, seg = "reset"}
}

ride_valley_horse :: proc(hf: ^ve.R3D_Heightfield, xz: [2]f32) -> Op {
    return {kind = .Horse, at = ride_ground_xz(hf, xz), angle = -math.PI / 2, seg = "horse_place"}
}

ride_interactive_horse :: proc(hf: ^ve.R3D_Heightfield, start: [2]f32) -> Op {
    return ride_valley_horse(hf, start + {0, -2})
}

ride_valley_to :: proc(xz: [2]f32, gait: int, tol: f32, seg: string, pad: bool, avoid := true) -> Op {
    return {kind = .Ride, to = xz, gait = gait, tol = tol, seg = seg, pad = pad, avoid = avoid}
}

route_ride_ops :: proc(trek: [][2]f32, hf: ^ve.R3D_Heightfield, allocator := context.allocator) -> [dynamic]Op {
    ops := make([dynamic]Op, allocator)
    if len(trek) < 6 { return ops }
    start := trek[0] + {0, 4}
    append(&ops, ride_valley_reset(hf, start), ride_valley_horse(hf, start + {0, -2}), idle(0.5), ride_mount("mount"))
    append(&ops, ride_valley_to(start + {12, 0}, 1, 2, "ride_walk", false, false))
    gaits := [6]int{2, 4, 3, 4, 4, 4}
    for lap in 0 ..< 7 {
        if lap == 1 { append(&ops, Op{kind = .Pitch, pitch = 25, seg = "pitch_low"}) }
        if lap == 2 { append(&ops, Op{kind = .Pitch, pitch = 55, seg = "pitch_restore"}) }
        for i in 0 ..< 6 {
            append(&ops, ride_valley_to(trek[(i + 1) % 6], gaits[i], 6, fmt.tprintf("ride_lap%d_leg%d", lap, i), i % 2 == 0))
        }
    }
    return ops
}

route_leave_ops :: proc(base: [2]f32, hf: ^ve.R3D_Heightfield, allocator := context.allocator) -> [dynamic]Op {
    ops := make([dynamic]Op, allocator)
    start := base + {0, 4}
    go :: proc(to: [2]f32, seg: string, pad := false) -> Op {
        return {kind = .Go, to = to, run = true, tol = 0.8, seg = seg, pad = pad, avoid = true}
    }
    append(&ops,
        ride_valley_reset(hf, start), ride_valley_horse(hf, start + {0, -2}), idle(0.5), ride_mount("mount"),
        ride_valley_to(base + {50, 0}, 3, 3, "ride_out", false),
        ride_brake(2, "brake"), ride_dismount("dismount_left"), idle(1.5, "parked"),
        go(base + {140, 0}, "leave_leg1"), go(base + {230, 0}, "leave_leg2", true), go(base + {275, 0}, "leave_leg3"),
        Op{kind = .Wait_Stash, secs = 10, seg = "stash"}, Op{kind = .Evict, seg = "evict"}, idle(25, "away"),
        go(base + {140, 0}, "return_leg1"), go(base + {65, 4}, "return_leg2"),
        Op{kind = .Approach, run = false, tol = 1.8, seg = "approach", avoid = true}, idle(1, "returned"),
        ride_mount("remount"), ride_valley_to(base + {20, 0}, 2, 3, "ride_home", false),
        ride_brake(2, "brake_home"), ride_dismount("dismount_home"), idle(1, "end"),
    )
    return ops
}
