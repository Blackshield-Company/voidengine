package templar_valley

// ============================================================================
// --showcase NAME DIR: play a scripted piece of the on-foot / riding game
// (the same controller, horse, follow camera and ops the fixture routes use,
// fed scripted input instead of the keyboard) and save every 60 Hz step as
// DIR/f_NNNNN.ppm. Scripts:
//   ride   mount, then walk, trot, canter and gallop east along the spur road
//   foot   ride a little, brake, dismount, walk, run, turn
//   knock  canter, the rider is knocked off (ragdoll), lies, gets up, walks
// Exit 1 when an op fails (deadline) or the knock-off check fails.
// ============================================================================

import "core:fmt"
import "core:os"
import ve "../../src/core"
import onfoot "onfoot"

// On the horse the follow camera starts far back (R3D_FOLLOW_RIDING_ZOOM_DEFAULT):
// the player zooms in and lowers it (Z, V), as in live play.
@(private="file")
riding_camera :: proc() -> [3]onfoot.Op {
    return {onfoot.face(SC_BEHIND, "sc_ride_face"), onfoot.zoom(7, "sc_ride_zoom"), {kind = .Pitch, pitch = 20, seg = "sc_ride_pitch"}}
}

// follow camera snap index (45 degree steps, Q/C) behind and to the side of a rider heading east
SC_BEHIND :: 7
SC_DIRECTLY_BEHIND :: 6

@(private="file")
sc_frame: int

@(private="file")
showcase_hook :: proc(r: ^onfoot.Run, op: ^onfoot.Op) -> bool {
    g := cast(^Game)r.user
    if op.kind == .Shot { return true }
    if op.seg == "sc_knock" && g.rr.knocks == 0 {
        fwd, left := rider_axes(g)
        // a blow high on the chest from ahead and to the left: thrown back and off the right side
        if !rider_knock_off(g, -fwd * 520 - left * 160 + {0, 140, 0}) { fmt.eprintln("templar_valley: knock-off refused"); return false }
    }
    onfoot_pose(g, onfoot.DT)
    draw_world(g)
    save_ppm(g, fmt.tprintf("%s/f_%05d.ppm", g.showcase_dir, sc_frame), quiet = true)
    sc_frame += 1
    g.frame += 1
    return true
}

showcase_run :: proc(g: ^Game) -> bool {
    os.make_directory(g.showcase_dir)
    r := &g.of.run
    r.user = g
    r.on_step = showcase_hook
    ve.r3d_follow_set_zoom_range(&r.cam, ve.R3D_FOLLOW_PLAY_ZOOM_MIN, ve.R3D_FOLLOW_ZOOM_MAX) // live play's range
    start := TREK[0]
    east := [2]f32{1, 0}
    ops := make([dynamic]onfoot.Op, context.temp_allocator)
    append(&ops, onfoot.ride_valley_reset(&g.hf, start))
    append(&ops, onfoot.ride_valley_horse(&g.hf, start + {0, -2}))
    append(&ops, onfoot.zoom(6, "sc_zoom")) // the player zooms in (Z), as in live play
    switch g.showcase {
    case "ride":
        append(&ops, onfoot.idle(0.8, "sc_stand"))
        append(&ops, onfoot.ride_mount("sc_mount"))
        rc := riding_camera(); append(&ops, ..rc[:])
        append(&ops, onfoot.ride_hold(east, 1, 4.5, false, "sc_walk"))
        append(&ops, onfoot.ride_hold(east, 2, 4.5, false, "sc_trot"))
        append(&ops, onfoot.face(SC_DIRECTLY_BEHIND, "sc_ride_face2")) // the player snaps the camera in behind (roadside trees)
        append(&ops, onfoot.ride_hold(east, 3, 4.5, false, "sc_canter"))
        append(&ops, onfoot.ride_hold(east, 4, 5.0, false, "sc_gallop"))
    case "foot":
        append(&ops, onfoot.idle(0.3, "sc_stand"))
        append(&ops, onfoot.ride_mount("sc_mount"))
        rc := riding_camera(); append(&ops, ..rc[:])
        append(&ops, onfoot.ride_hold(east, 1, 2.5, false, "sc_walk"))
        append(&ops, onfoot.ride_brake(1.5, "sc_brake"))
        append(&ops, onfoot.ride_dismount("sc_dismount"))
        // on foot: the closest play zoom, the camera in behind, then along the road (stick input toward each point)
        append(&ops, onfoot.zoom(ve.R3D_FOLLOW_PLAY_ZOOM_MIN, "sc_foot_zoom"))
        append(&ops, onfoot.face(SC_DIRECTLY_BEHIND, "sc_foot_face"))
        x := start.x
        append(&ops, onfoot.Op{kind = .Go, to = {x + 14, -561}, pad = true, tol = 0.6, avoid = true, seg = "sc_walk_foot"})
        append(&ops, onfoot.Op{kind = .Go, to = {x + 42, -560}, run = true, pad = true, tol = 0.8, avoid = true, seg = "sc_run"})
        append(&ops, onfoot.Op{kind = .Go, to = {x + 50, -556}, run = true, pad = true, tol = 0.8, avoid = true, seg = "sc_run_turn"})
        append(&ops, onfoot.idle(1.2, "sc_stop"))
    case "knock":
        append(&ops, onfoot.idle(0.3, "sc_stand"))
        append(&ops, onfoot.ride_mount("sc_mount"))
        rc := riding_camera(); append(&ops, ..rc[:])
        append(&ops, onfoot.ride_hold(east, 2, 2.5, false, "sc_trot"))
        append(&ops, onfoot.ride_hold(east, 3, 3.0, false, "sc_canter"))
        append(&ops, onfoot.idle(5.0, "sc_knock"))   // knocked off at the first step; lies and settles
        append(&ops, onfoot.idle(4.5, "sc_getup"))   // the get-up clip plays once settled
        append(&ops, onfoot.Op{kind = .Hold, move = {0, 1}, pad = true, secs = 2.5, seg = "sc_walk_off"})
    case:
        fmt.eprintln("templar_valley: --showcase ride | foot | knock")
        return false
    }
    ok := onfoot.run_ops(r, ops[:])
    r.on_step = nil
    fmt.printfln("templar_valley: showcase %s: %d frames -> %s", g.showcase, sc_frame, g.showcase_dir)
    if g.showcase == "knock" { ok = rider_rag_report(g) && g.rr.knocks == 1 && ok }
    return ok && r.sum.go_timeouts == 0
}
