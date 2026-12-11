package templar_valley

// ============================================================================
// 3D-5 leg diagnostics.
//
//   --leg-shots DIR  render close-up stills of the knight's legs (side-on,
//                    3/4 front and, mounted, rear) while standing, walking,
//                    running, mid-jump, landing, standing on a ~25 deg slope
//                    and mounted (idle, walk, gallop) as PNG into DIR, and
//                    print per-shot leg metrics: knee_fwd (m, knee offset
//                    from the hip-ankle line along the facing; < 0 = knee
//                    bent backwards) and sole (m, lowest sole point above the
//                    ground; < 0 = sunk). Use --size 1280x720.
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import ve "../../src/core"
import onfoot "onfoot"

Leg_View :: struct { name: string, angle_deg, dist, height: f32 }

@(private="file")
LEG_ONFOOT_VIEWS := [?]Leg_View{{"side", 90, 3.0, 0.15}, {"34", 40, 3.2, 0.35}}
@(private="file")
LEG_MOUNTED_VIEWS := [?]Leg_View{{"side", 90, 4.0, 0.2}, {"rear", 180, 4.0, 0.6}, {"34", 40, 4.5, 0.6}}

@(private="file")
leg_state: struct { pending_land: bool, shots: int, failed: bool }

// Camera at angle_deg around the character (0 = in front, 90 = its right side,
// 180 = behind), aimed at the legs.
@(private="file")
leg_camera :: proc(g: ^Game, v: Leg_View, mounted: bool) {
    m := rider_matrix(g)
    root := [3]f32{m[0, 3], m[1, 3], m[2, 3]}
    fwd := linalg.normalize0([3]f32{m[0, 2], 0, m[2, 2]})
    right := [3]f32{-fwd.z, 0, fwd.x}
    a := math.to_radians(v.angle_deg)
    dir := fwd * math.cos(a) + right * math.sin(a)
    target := root + {0, mounted ? 0.45 : 0.6, 0}
    eye := target + dir * v.dist + {0, v.height, 0}
    d := linalg.normalize(target - eye)
    g.cam.position = eye
    g.cam.yaw = math.atan2(d.x, -d.z)
    g.cam.pitch = math.asin(clamp(d.y, -1, 1))
}

@(private="file")
leg_take :: proc(g: ^Game, name: string) {
    r := &g.of.run
    onfoot_pose(g, 0)
    mounted := g.mounted
    k := &r.extra.anim.controller
    model_matrix := rider_matrix(g)
    lm := ve.r3d_king3d_leg_metrics(k, &g.king_pose, model_matrix, &g.of.fx.world)
    fmt.printfln("LEG %-14s state=%v jump=%v speed=%.2f knee_fwd=[%.3f %.3f] sole=[%.3f %.3f] ankle_y=[%.3f %.3f] root_y=%.3f ik_err=%.4f",
        name, k.state, k.jump, k.speed, lm.knee_forward[0], lm.knee_forward[1], lm.sole_height[0], lm.sole_height[1],
        lm.ankle[0].y, lm.ankle[1].y, model_matrix[1, 3], g.of.last_ik_error)
    views := mounted ? LEG_MOUNTED_VIEWS[:] : LEG_ONFOOT_VIEWS[:]
    for v in views {
        leg_camera(g, v, mounted)
        draw_world_settled(g)
        path := fmt.tprintf("%s/%s-%s.png", g.leg_shots, name, v.name)
        if !save_png(g, path) { leg_state.failed = true }
        leg_state.shots += 1
    }
}

@(private="file")
leg_hook :: proc(r: ^onfoot.Run, op: ^onfoot.Op) -> bool {
    g := cast(^Game)r.user
    if op.kind != .Shot {
        onfoot_pose(g, onfoot.DT)
        k := &r.extra.anim.controller
        if leg_state.pending_land && k.jump == .Land && k.jump_age >= 0.05 {
            leg_state.pending_land = false
            leg_take(g, "land")
        }
        return true
    }
    if linalg.length(op.dir) > 0.01 { g.of.face = math.atan2(op.dir.y, op.dir.x) }
    if op.name == "jump" { leg_state.pending_land = true }
    leg_take(g, op.name)
    return !leg_state.failed
}

leg_shots_run :: proc(g: ^Game) -> bool {
    r := &g.of.run
    r.user = g
    r.on_step = leg_hook
    leg_state = {}
    start := TREK[0]
    fwd := [2]f32{1, 0}
    ops := make([dynamic]onfoot.Op, context.temp_allocator)
    append(&ops, onfoot.Op{kind = .Reset, at = {start.x, ve.r3d_hf_height(&g.hf, start.x, start.y), start.y}, yaw = 2, zoom = 14, seg = "legs_reset"})
    append(&ops, onfoot.idle(0.6, "legs_stand"))
    append(&ops, onfoot.Op{kind = .Shot, name = "stand", dir = fwd})
    append(&ops, onfoot.Op{kind = .Hold, move = {0, 1}, pad = true, secs = 1.2, seg = "legs_walk"})
    append(&ops, onfoot.Op{kind = .Shot, name = "walk", dir = fwd})
    append(&ops, onfoot.Op{kind = .Hold, move = {0, 1}, pad = true, run = true, secs = 1.4, seg = "legs_run"})
    append(&ops, onfoot.Op{kind = .Shot, name = "run", dir = fwd})
    append(&ops, onfoot.idle(0.8, "legs_settle"))
    append(&ops, onfoot.jump_move(fwd, 0.3, false, "legs_jump"))
    append(&ops, onfoot.Op{kind = .Shot, name = "jump", dir = fwd})
    append(&ops, onfoot.idle(1.0, "legs_landing"))
    at, up, slope_ok := find_slope_spot(g)
    if slope_ok {
        slope_yaw := int(math.round(math.atan2(-up.x, -up.y) / (math.PI / 4)))
        append(&ops, onfoot.Op{kind = .Reset, at = {at.x, ve.r3d_hf_height(&g.hf, at.x, at.y), at.y}, yaw = slope_yaw, zoom = 14, seg = "legs_slope_reset"})
        append(&ops, onfoot.idle(0.6, "legs_slope_settle"))
        // face across the slope so the side view shows uphill/downhill feet
        append(&ops, onfoot.Op{kind = .Shot, name = "slope-across", dir = {-up.y, up.x}})
        append(&ops, onfoot.Op{kind = .Shot, name = "slope-up", dir = up})
    } else {
        fmt.eprintln("templar_valley: no slope for leg shots")
        leg_state.failed = true
    }
    append(&ops, onfoot.ride_valley_reset(&g.hf, start))
    append(&ops, onfoot.ride_valley_horse(&g.hf, start + {0, -2}))
    append(&ops, onfoot.idle(0.3, "legs_mount_settle"))
    append(&ops, onfoot.ride_mount("legs_mount"))
    append(&ops, onfoot.idle(1.0, "legs_mounted_idle"))
    append(&ops, onfoot.Op{kind = .Shot, name = "mount-idle", dir = fwd})
    append(&ops, onfoot.ride_valley_to(start + {20, 0}, 1, 2, "legs_mount_walk", true))
    append(&ops, onfoot.Op{kind = .Shot, name = "mount-walk", dir = fwd})
    append(&ops, onfoot.ride_valley_to(start + {90, 0}, 4, 2, "legs_mount_gallop", true))
    append(&ops, onfoot.Op{kind = .Shot, name = "mount-gallop", dir = fwd})
    ok := onfoot.run_ops(r, ops[:])
    r.on_step = nil
    fmt.printfln("templar_valley: %d leg shots", leg_state.shots)
    return ok && !leg_state.failed
}
