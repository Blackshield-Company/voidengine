package templar_valley

// ============================================================================
// --showcase NAME DIR: play a scripted piece of the on-foot / riding game
// (the same controller, horse, follow camera and ops the fixture routes use,
// fed scripted input instead of the keyboard) and save every 60 Hz step as
// DIR/f_NNNNN.ppm. Scripts:
//   ride   mount, then walk, trot, canter and gallop east along the spur road
//   foot   ride a little, brake, dismount, walk, run, turn
//   knock  canter, the rider is knocked off (ragdoll), lies, gets up, walks
//   horse  close tracking shots of the horse: walk, trot, canter, a curve at
//          the canter (lean), gallop, a hard stop, turn in place, a front
//          three-quarter close-up of the mounted knight
// Segments listed in SC_CAMS get a scripted close tracking camera (side or
// front three-quarter) instead of the follow camera.
// Exit 1 when an op fails (deadline) or the knock-off check fails.
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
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

// Scripted tracking camera: 'side' is the angle from the subject's facing
// (0 = straight ahead, +PI/2 = its left), dist / height in metres, look = the
// height looked at above the subject's feet, rider = frame the rider.
// sun = true: 'side' is measured from the direction toward the sun instead of the
// subject's facing (front-lit shots: the subject faces the sun, the camera sits
// between them). ev = exposure compensation for this shot (showcase only; the
// shipped look and its auto exposure are unchanged, 0 = 1).
Sc_Cam :: struct { seg: string, side, dist, height, look: f32, rider, sun: bool, ev: f32 }

// --showcase duel: the player's fencer (the engine's duel brain), seed picked for a bout in which
// the sparring knight parries and ripostes too
SD_SKILL, SD_PARRY, SD_AGGRESSION :: f32(0.85), f32(0.35), f32(0.9)
SD_SEED :: u64(1)
SD_MAX_S :: 60
SD_AFTER_S :: f32(3) // seconds kept after a knight goes down

SC_CAMS := []Sc_Cam{
    // foot combat: the approach from in front (walking toward the sun), then fd_showcase_camera
    {seg = "sd_stand", side = 0.0, dist = 4.2, height = 1.35, look = 1.1, rider = true, sun = true},
    {seg = "sd_walk", side = 0.0, dist = 4.2, height = 1.35, look = 1.1, rider = true, sun = true},
    // horse showcase
    {seg = "sh_mount", side = -2.3, dist = 5.5, height = 1.6, look = 1.2},
    {seg = "sh_walk", side = -1.75, dist = 5.2, height = 1.3, look = 1.0},
    {seg = "sh_walk2", side = -0.75, dist = 5.0, height = 1.5, look = 1.1},
    {seg = "sh_trot", side = -1.6, dist = 5.8, height = 1.3, look = 1.0},
    {seg = "sh_canter", side = -1.45, dist = 6.5, height = 1.9, look = 1.0},
    {seg = "sh_curve", side = -2.6, dist = 7.5, height = 1.8, look = 1.0},
    {seg = "sh_curve2", side = -2.6, dist = 7.5, height = 1.8, look = 1.0},
    {seg = "sh_gallop", side = -1.35, dist = 8.0, height = 2.2, look = 1.0},
    {seg = "sh_stop", side = -1.2, dist = 6.0, height = 1.4, look = 1.1},
    {seg = "sh_pivot", side = -1.0, dist = 6.5, height = 2.0, look = 1.0},
    {seg = "sh_front", side = -0.55, dist = 3.6, height = 1.85, look = 1.75, rider = true},
    // the on-foot piece (02): mount and dismount front-lit, a close chase on foot, a front 3/4 at the stop
    {seg = "sc_stand", side = 0.55, dist = 4.4, height = 1.4, look = 1.3, sun = true},
    {seg = "sc_mount", side = 0.55, dist = 4.4, height = 1.4, look = 1.3, sun = true},
    {seg = "sc_ride_face", side = -2.55, dist = 5.0, height = 2.0, look = 1.6},
    {seg = "sc_ride_zoom", side = -2.55, dist = 5.0, height = 2.0, look = 1.6},
    {seg = "sc_ride_pitch", side = -2.55, dist = 5.0, height = 2.0, look = 1.6},
    {seg = "sc_walk", side = -2.55, dist = 5.0, height = 2.0, look = 1.6},
    // the ride piece (01) and the knock-off (04): the horse's sun-lit right side
    {seg = "sc_trot", side = -1.55, dist = 5.6, height = 1.4, look = 1.2},
    {seg = "sc_ride_face2", side = -2.5, dist = 6.5, height = 2.0, look = 1.5},
    {seg = "sc_canter", side = -1.1, dist = 6.5, height = 2.0, look = 1.3},
    {seg = "sc_gallop", side = -1.6, dist = 8.0, height = 2.4, look = 1.2},
    {seg = "sc_knock", side = 0.8, dist = 5.2, height = 1.9, look = 0.5, rider = true, sun = true},
    {seg = "sc_getup", side = 0.8, dist = 4.6, height = 1.7, look = 0.8, rider = true, sun = true},
    {seg = "sc_walk_off", side = -2.6, dist = 3.6, height = 1.5, look = 1.15, rider = true},
    {seg = "sc_walk_back", side = 1.2, dist = 6.0, height = 1.9, look = 1.5, sun = true},
    {seg = "sc_brake", side = 0.7, dist = 5.0, height = 1.5, look = 1.4, sun = true},
    {seg = "sc_dismount", side = 0.55, dist = 4.4, height = 1.4, look = 1.3, sun = true},
    {seg = "sc_foot_zoom", side = 0.55, dist = 3.6, height = 1.4, look = 1.2, rider = true, sun = true},
    {seg = "sc_foot_face", side = 0.55, dist = 3.6, height = 1.4, look = 1.2, rider = true, sun = true},
    {seg = "sc_walk_foot", side = -2.55, dist = 3.4, height = 1.5, look = 1.15, rider = true},
    {seg = "sc_run", side = -2.45, dist = 4.0, height = 1.6, look = 1.1, rider = true},
    {seg = "sc_run_turn", side = -1.9, dist = 4.0, height = 1.5, look = 1.1, rider = true},
    {seg = "sc_stop", side = 0.45, dist = 3.0, height = 1.45, look = 1.25, rider = true, sun = true},
    // gait piece (walking west, toward the sun): front close-ups lit from the camera side, side
    // close-ups from the sun-side three-quarter
    {seg = "sg_turn", side = 0.0, dist = 3.6, height = 1.3, look = 1.0, rider = true, sun = true},
    {seg = "sg_stand", side = 0.0, dist = 3.6, height = 1.3, look = 1.0, rider = true, sun = true},
    // front-lit: between his heading (west) and the sun, whose horizontal direction under
    // templar_dusk is 60 deg off a westward heading (toward +z): side -0.8 keeps the camera
    // 14 deg off his heading, on the sun side (the light 46 deg to his left front)
    {seg = "sg_walk_front", side = -0.8, dist = 3.6, height = 1.3, look = 1.0, rider = true, sun = true},
    {seg = "sg_walk_side", side = 1.3, dist = 3.4, height = 1.1, look = 0.9, rider = true},
    {seg = "sg_run_front", side = -0.8, dist = 4.6, height = 1.3, look = 1.0, rider = true, sun = true},
    {seg = "sg_run_side", side = 1.3, dist = 4.2, height = 1.1, look = 0.9, rider = true},
    {seg = "sg_stop", side = 0.4, dist = 3.2, height = 1.4, look = 1.2, rider = true},
    // mount / dismount check (the near side faces the sun)
    {seg = "sm_stand", side = 0.6, dist = 4.6, height = 1.3, look = 1.3, sun = true},
    {seg = "sm_mount", side = 0.6, dist = 4.6, height = 1.3, look = 1.3, sun = true},
    {seg = "sm_sit", side = 0.6, dist = 4.6, height = 1.3, look = 1.3, sun = true},
    {seg = "sm_dismount", side = 0.6, dist = 4.6, height = 1.3, look = 1.3, sun = true},
    {seg = "sm_after", side = 0.6, dist = 4.6, height = 1.3, look = 1.3, sun = true},
    {seg = "sm_stand2", side = -1.0, dist = 4.6, height = 1.4, look = 1.3},
    {seg = "sm_mount_off", side = -1.0, dist = 4.6, height = 1.4, look = 1.3},
    {seg = "sm_end", side = -1.0, dist = 4.6, height = 1.4, look = 1.3},
    // seat close-ups (the horse is the subject; +side = the horse's left)
    {seg = "ss_stand", side = 1.2, dist = 3.6, height = 1.5, look = 1.3},
    {seg = "ss_mount", side = 1.2, dist = 3.6, height = 1.5, look = 1.3},
    {seg = "ss_side", side = 1.57, dist = 2.0, height = 1.5, look = 1.35},
    {seg = "ss_front", side = 0.6, dist = 2.2, height = 1.7, look = 1.45},
    {seg = "ss_back", side = 2.4, dist = 2.2, height = 1.8, look = 1.45},
    {seg = "ss_off", side = -1.57, dist = 2.0, height = 1.5, look = 1.35},
    {seg = "ss_walk", side = 1.35, dist = 3.4, height = 1.6, look = 1.4},
    {seg = "ss_trot", side = 1.35, dist = 3.8, height = 1.6, look = 1.4},
    {seg = "ss_canter", side = 1.35, dist = 4.2, height = 1.7, look = 1.4},
    {seg = "ss_brake", side = 1.0, dist = 3.6, height = 1.6, look = 1.4},
    {seg = "ss_dismount", side = 1.2, dist = 3.6, height = 1.5, look = 1.3},
    {seg = "ss_after", side = 1.2, dist = 3.6, height = 1.5, look = 1.3},
}

@(private="file")
sc_cam_pos: [3]f32
@(private="file")
sc_cam_on: bool
@(private="file")
sc_pull: f32 = 1
@(private="file")
sc_cam_y: f32
@(private="file")
sc_base_exposure: f32

// After the follow camera: a scripted shot for this segment, if any.
@(private="file")
sc_camera :: proc(g: ^Game, seg: string) {
    c: ^Sc_Cam
    for &x in SC_CAMS { if x.seg == seg { c = &x } }
    if sc_base_exposure == 0 { sc_base_exposure = g.preset.exposure }
    if c == nil {
        sc_cam_on = false
        g.preset.exposure = sc_base_exposure
        return
    }
    g.preset.exposure = sc_base_exposure * (c.ev > 0 ? c.ev : 1)
    h := g.of.run.extra.ride.keeper.horse
    subject: [3]f32
    yaw: f32
    if h != nil && (g.mounted || !c.rider) {
        subject, yaw = h.pos, h.yaw
    } else {
        subject = {g.pos.x, g.feet_y, g.pos.y}
        yaw = -g.heading - math.PI / 2
    }
    fwd := ve.r3d_horse_forward(yaw + c.side)
    if c.sun {
        to_sun := -g.preset.sun_direction
        sun_yaw := math.atan2(-to_sun.x, -to_sun.z) // r3d_horse_forward(y) = (-sin y, 0, -cos y)
        fwd = ve.r3d_horse_forward(sun_yaw + c.side)
    }
    // the offset from the subject is smoothed (not the position): no lag at speed
    want := fwd * c.dist + {0, c.height, 0}
    if !sc_cam_on || linalg.length(want - sc_cam_pos) > 3 { sc_cam_pos = want; sc_cam_y = subject.y; sc_cam_on = true } // a cut
    sc_cam_pos += (want - sc_cam_pos) * (1 - math.exp(-onfoot.DT * 2.5))
    sc_cam_y += (subject.y - sc_cam_y) * (1 - math.exp(-onfoot.DT * 4))
    base := [3]f32{subject.x, sc_cam_y, subject.z}
    look := base + {0, c.look, 0}
    eye := base + sc_cam_pos
    // keep out of rocks, walls and trunks (pull in along the line of sight) and off the ground
    // (smoothed: quick to pull in, slow to let out; never closer than 45 %, lifted instead)
    want_pull := f32(1)
    if t, _, hit := ve.r3d_raycast(&g.of.fx.world, look, eye - look, 1, ve.R3D_COL_CAMERA); hit {
        want_pull = max(t - 0.25 / max(linalg.length(eye - look), 0.01), 0.45)
    }
    rate := want_pull < sc_pull ? f32(10) : f32(1.5)
    sc_pull += (want_pull - sc_pull) * (1 - math.exp(-onfoot.DT * rate))
    eye = look + (eye - look) * sc_pull + {0, (1 - sc_pull) * 1.5, 0}
    eye.y = max(eye.y, ve.r3d_hf_height(&g.hf, eye.x, eye.z) + 0.6)
    g.cam.position = eye
    d := linalg.normalize(look - g.cam.position)
    g.cam.yaw = math.atan2(d.x, -d.z)
    g.cam.pitch = math.asin(clamp(d.y, -1, 1))
}

@(private="file")
showcase_hook :: proc(r: ^onfoot.Run, op: ^onfoot.Op) -> bool {
    g := cast(^Game)r.user
    if op.kind == .Shot { return true }
    if op.seg == "sc_knock_fwd" && g.rr.knocks == 0 {
        fwd, left := rider_axes(g)
        // thrown forward over the horse's neck (the horse capsules must stop him)
        if !rider_knock_off(g, fwd * 180 - left * 40 + {0, 260, 0}) { fmt.eprintln("templar_valley: knock-off refused"); return false }
    }
    if op.seg == "sc_knock" && g.rr.knocks == 0 {
        fwd, left := rider_axes(g)
        // a blow high on the chest from ahead and to the left: thrown back and off the right side
        if !rider_knock_off(g, -fwd * 520 - left * 160 + {0, 140, 0}) { fmt.eprintln("templar_valley: knock-off refused"); return false }
    }
    if g.fd.on { fd_step(g, g.fd.pending); g.fd.pending = {} } // foot combat (foot_duel.odin)
    onfoot_pose(g, onfoot.DT)
    kf_update(g)
    cm_update(g, op.seg)
    sc_camera(g, op.seg)
    if op.seg == "sd_duel" || op.seg == "sd_after" { fd_showcase_camera(g) }
    if g.showcase_meter { sc_frame += 1; g.frame += 1; return true } // the numbers only
    draw_world(g)
    if g.showcase_every <= 1 || sc_frame % g.showcase_every == 0 {
        save_ppm(g, fmt.tprintf("%s/f_%05d.ppm", g.showcase_dir, sc_frame), quiet = true)
    }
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
        // turn back west at a walk: the near (left) side, where he gets down, faces the sun and the camera
        append(&ops, onfoot.ride_hold({-1, 0}, 1, 3.0, false, "sc_walk_back"))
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
    case "knockfwd": // check: a forward throw lands on / beside the horse, not through it
        append(&ops, onfoot.idle(0.3, "sc_stand"))
        append(&ops, onfoot.ride_mount("sc_mount"))
        rc := riding_camera(); append(&ops, ..rc[:])
        append(&ops, onfoot.ride_hold(east, 1, 2.0, false, "sc_walk"))
        append(&ops, onfoot.idle(5.0, "sc_knock_fwd"))
        append(&ops, onfoot.idle(4.5, "sc_getup"))
    case "mount": // check: near-side mount and dismount (sun-lit), then an off-side mount
        hz := start + {0, -2}
        append(&ops, onfoot.Op{kind = .Horse, at = onfoot.ride_ground_xz(&g.hf, hz), angle = math.PI / 2, seg = "horse_place"})
        append(&ops, onfoot.idle(0.4, "sm_stand"))
        append(&ops, onfoot.ride_mount("sm_mount"))
        append(&ops, onfoot.idle(0.6, "sm_sit"))
        append(&ops, onfoot.ride_dismount("sm_dismount"))
        append(&ops, onfoot.idle(0.8, "sm_after"))
        reset := onfoot.ride_valley_reset(&g.hf, hz + {0.4, -2.1})
        reset.seg = "sm_stand2"
        append(&ops, reset)
        append(&ops, onfoot.idle(0.4, "sm_stand2"))
        append(&ops, onfoot.ride_mount("sm_mount_off"))
        append(&ops, onfoot.idle(1.0, "sm_end"))
    case "gait": // on foot only: walk then run west toward the sun, front and side close-ups (limp check: KNIGHT_GAIT)
        x := start.x
        reset := onfoot.ride_valley_reset(&g.hf, {x + 66, -560})
        reset.seg = "sg_reset"
        append(&ops, reset)
        append(&ops, onfoot.zoom(ve.R3D_FOLLOW_PLAY_ZOOM_MIN, "sg_zoom"))
        append(&ops, onfoot.Op{kind = .Go, to = {x + 64, -560}, pad = true, tol = 0.6, avoid = true, seg = "sg_turn"})
        append(&ops, onfoot.idle(0.6, "sg_stand"))
        append(&ops, onfoot.Op{kind = .Go, to = {x + 52, -560}, pad = true, tol = 0.6, avoid = true, seg = "sg_walk_front"})
        append(&ops, onfoot.Op{kind = .Go, to = {x + 40, -560.5}, pad = true, tol = 0.6, avoid = true, seg = "sg_walk_side"})
        append(&ops, onfoot.Op{kind = .Go, to = {x + 20, -561}, run = true, pad = true, tol = 0.8, avoid = true, seg = "sg_run_front"})
        append(&ops, onfoot.Op{kind = .Go, to = {x + 2, -561}, run = true, pad = true, tol = 0.8, avoid = true, seg = "sg_run_side"})
        append(&ops, onfoot.idle(1.0, "sg_stop"))
    case "seat": // close-ups of the seated rider: still from four sides, the gaits, mount and dismount (clipping check)
        hz := start + {0, -2}
        append(&ops, onfoot.Op{kind = .Horse, at = onfoot.ride_ground_xz(&g.hf, hz), angle = math.PI / 2, seg = "horse_place"})
        append(&ops, onfoot.idle(0.3, "ss_stand"))
        append(&ops, onfoot.ride_mount("ss_mount"))
        append(&ops, onfoot.idle(1.2, "ss_side"))
        append(&ops, onfoot.idle(1.2, "ss_front"))
        append(&ops, onfoot.idle(1.2, "ss_back"))
        append(&ops, onfoot.idle(1.2, "ss_off"))
        append(&ops, onfoot.ride_hold(east, 1, 3.0, false, "ss_walk"))
        append(&ops, onfoot.ride_hold(east, 2, 3.0, false, "ss_trot"))
        append(&ops, onfoot.ride_hold(east, 3, 3.0, false, "ss_canter"))
        append(&ops, onfoot.ride_brake(1.5, "ss_brake"))
        append(&ops, onfoot.ride_dismount("ss_dismount"))
        append(&ops, onfoot.idle(0.6, "ss_after"))
    case "horse":
        append(&ops, onfoot.idle(0.3, "sc_stand"))
        append(&ops, onfoot.ride_mount("sh_mount"))
        rc := riding_camera(); append(&ops, ..rc[:])
        append(&ops, onfoot.ride_hold(east, 1, 4.0, false, "sh_walk"))
        append(&ops, onfoot.ride_hold(east, 1, 3.0, false, "sh_walk2"))
        append(&ops, onfoot.ride_hold(east, 2, 4.0, false, "sh_trot"))
        append(&ops, onfoot.ride_hold(east, 3, 4.0, false, "sh_canter"))
        append(&ops, onfoot.ride_hold({1, 0.55}, 3, 2.0, false, "sh_curve"))
        append(&ops, onfoot.ride_hold(east, 3, 2.0, false, "sh_curve2"))
        append(&ops, onfoot.ride_hold(east, 4, 4.0, false, "sh_gallop"))
        append(&ops, onfoot.ride_brake(2.5, "sh_stop"))
        append(&ops, onfoot.ride_hold({-1, 0}, 1, 4.0, false, "sh_pivot"))
        append(&ops, onfoot.ride_brake(1.0, "sh_stop2"))
        append(&ops, onfoot.idle(3.0, "sh_front"))
    case "duel": // foot combat: walk west (toward the sun) up to the sparring knight, fence until one goes down
        x := start.x
        reset := onfoot.ride_valley_reset(&g.hf, {x + FD_SPOT.x + 11, -560 + FD_SPOT.y})
        reset.seg = "sd_reset"
        append(&ops, reset)
        append(&ops, onfoot.zoom(ve.R3D_FOLLOW_PLAY_ZOOM_MIN, "sd_zoom"))
        fd_init(g, {x + FD_SPOT.x, -560 + FD_SPOT.y}, 0) // facing east, up the road
        if !onfoot.run_ops(r, ops[:]) { return false }
        clear(&ops)
        append(&ops, onfoot.idle(0.8, "sd_stand"))
        append(&ops, onfoot.Op{kind = .Go, to = {x + FD_SPOT.x + 3.4, -560 + FD_SPOT.y}, pad = true, tol = 0.5, avoid = true, seg = "sd_walk"})
        if !onfoot.run_ops(r, ops[:]) { return false }
        clear(&ops)
        // the bout: a fencing brain plays the player's side (blows, guards, steps) through the same steps
        op := onfoot.Op{kind = .Hold, seg = "sd_duel"}
        for n := 0; n < 60 * SD_MAX_S; n += 1 {
            it, move := fd_bot_input(g, SD_SKILL, SD_PARRY, SD_AGGRESSION, g.duel_seed != 0 ? g.duel_seed : SD_SEED)
            v := onfoot.to_input(move, ve.r3d_follow_displayed_yaw(&r.cam))
            onfoot.step(r, &op, ve.r3d_radial_deadzone(v, 0.2), false, linalg.length(v) > 0.2)
            g.fd.pending = it
            if !showcase_hook(r, &op) { return false }
            if g.fd.down[1] >= SD_AFTER_S || g.fd.down[0] >= SD_AFTER_S { break }
        }
        append(&ops, onfoot.idle(0.5, "sd_after"))
    case:
        fmt.eprintln("templar_valley: --showcase ride | foot | gait | seat | knock | knockfwd | mount | horse | duel")
        return false
    }
    ok := onfoot.run_ops(r, ops[:])
    r.on_step = nil
    fmt.printfln("templar_valley: showcase %s: %d frames -> %s", g.showcase, sc_frame, g.showcase_dir)
    hm_report(g)
    mm_report(g)
    kf_report(g)
    cm_report(g)
    if g.showcase == "knock" || g.showcase == "knockfwd" { ok = rider_rag_report(g) && g.rr.knocks == 1 && ok }
    if g.showcase == "duel" {
        fd_report(g)
        ok = ok && g.fd.wins == 1 && g.fd.duel[1].parries >= 1 && g.fd.duel[1].ripostes >= 1
    }
    return ok && r.sum.go_timeouts == 0
}

// --showcase duel: both knights in profile from the sunlit side, a little behind
// the player, close enough to read the blows (smoothed: it drifts with the fight).
@(private="file")
sd_eye, sd_look: [3]f32
@(private="file")
sd_on: bool

fd_showcase_camera :: proc(g: ^Game) {
    p := fd_player_pos(g)
    f := g.fd.pos
    axis := f - p
    axis.y = 0
    dist := linalg.length(axis)
    axis = dist > 1e-3 ? axis / dist : {1, 0, 0}
    n := [3]f32{axis.z, 0, -axis.x}
    to_sun := -g.preset.sun_direction
    if linalg.dot(n, [3]f32{to_sun.x, 0, to_sun.z}) < 0 { n = -n }
    // a quarter turn toward the sun's side of the player: the fronts lit, both in frame
    side := linalg.normalize(n * 0.85 - axis * 0.45)
    mid := (p + f) * 0.5
    span := clamp(dist, 1.5, 6)
    eye := mid + side * (2.6 + span * 0.45) + {0, 1.35, 0}
    look := mid + {0, 1.15, 0}
    k := 1 - math.exp(-onfoot.DT * 3)
    if !sd_on { sd_eye, sd_look, sd_on = eye, look, true }
    sd_eye += (eye - sd_eye) * k
    sd_look += (look - sd_look) * k
    e := sd_eye
    e.y = max(e.y, ve.r3d_hf_height(&g.hf, e.x, e.z) + 0.6)
    g.cam.position = e
    d := linalg.normalize(sd_look - e)
    g.cam.yaw = math.atan2(d.x, -d.z)
    g.cam.pitch = math.asin(clamp(d.y, -1, 1))
}
