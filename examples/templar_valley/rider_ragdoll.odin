package templar_valley

// ============================================================================
// The rider knocked off the horse: the realistic knight (knight_k2.glb) gets
// the engine's character ragdoll (src/core/ragdoll3d_character.odin) in its
// own body world against the on-foot collision world (terrain, houses,
// trunks). A knock-off hands the seated pose over with its real velocities
// (the horse's speed included), the horse runs on riderless, the body falls
// and settles, then the knight gets up with the get-up clip that matches how
// it lies (GetUp_Back / GetUp_Front) and the controller takes over again.
//
//   K (on foot play)  knock the rider off (riding only)
//   --showcase knock  the scripted version (showcase.odin)
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import ve "../../src/core"
import onfoot "onfoot"

RR_DEBUG :: #config(RR_DEBUG, false)
Rider_Phase :: enum u8 { None, Down, Getting_Up }

Rider_Rag :: struct {
    tried, ready: bool,
    bodies:       ve.R3D_Body_World,
    c:            ve.R3D_Char_Ragdoll,
    anim:         [dynamic]ve.R3D_Trs,
    phase:        Rider_Phase,
    down_t:       f32, // seconds on the ground
    clip, clip_back, clip_front: int,
    clip_t:       f32,
    hips, head, chest: int,
    blade, scabbard: int,
    rest:         [dynamic]linalg.Matrix4f32, // bind globals (model space)
    auto_get_up:  bool, // get up once settled (play and the showcase)
    // measurements
    knocks:       int,
    knock_t:      f32,
    settle_s:     f32,
    worst_socket: f32,
    lowest:       f32, // lowest body bottom against the terrain under it
    got_up:       bool,
    // the horse as kinematic capsules in the rider's body world (horse_proxies_update)
    hp:           [HP_COUNT]Horse_Proxy,
    hp_ready:     bool,
    hp_contacts:  int, // frames a rider body touched a horse capsule
    hp_armed_max: int, // most horse capsules armed at once
    swerves:      int, // frames the loose horse steered around the rider
}

// Horse collision proxies: capsules between two points given in horse joint
// space (joint name + offset), so they follow the animated horse (barrel,
// chest, neck, head, the four legs). Kinematic (inv_mass 0), velocity from
// the last frame so a moving horse pushes.
HP_COUNT :: 9
Horse_Proxy :: struct {
    body:  int,
    armed: bool, // off until no rider body overlaps it (the rider starts in the saddle)
    prev:  [3]f32,
}
HP_DEFS := [HP_COUNT]struct{ a, b: string, oa, ob: [3]f32, r: f32 }{
    {"Back", "DEF-pelvis", {0, -0.22, 0.55}, {0, -0.2, -0.32}, 0.34},       // barrel (under the saddle)
    {"DEF-spine_03", "DEF-spine_03", {0, -0.15, 0.25}, {0, -0.25, 0.65}, 0.30}, // chest
    {"DEF-neck_01", "DEF-neck_04", {0, 0.05, 0}, {0, 0, 0}, 0.18},          // neck
    {"DEF-head", "DEF-muzzle", {0, 0, 0}, {0, 0, 0}, 0.13},                 // head
    {"DEF-radius.L", "DEF-fore_pastern.L", {}, {}, 0.07},
    {"DEF-radius.R", "DEF-fore_pastern.R", {}, {}, 0.07},
    {"DEF-tibia.L", "DEF-hind_pastern.L", {}, {}, 0.08},
    {"DEF-tibia.R", "DEF-hind_pastern.R", {}, {}, 0.08},
    {"DEF-pelvis", "DEF-tail_03", {0, -0.05, 0}, {0, -0.1, 0}, 0.25},       // rump
}

rider_rag_init :: proc(g: ^Game) {
    rr := &g.rr
    rr.tried = true
    if !g.real_chars || g.headless { return }
    king := &g.assets[g.king].model
    defs: [dynamic]ve.R3D_Ragdoll_Bone_Def
    defer delete(defs)
    ok, missing := ve.r3d_ragdoll_biped_defs(&king.skeleton, &defs, 1.67 * g.king_scale, {kg = 25, standoff_m = 0.03})
    if !ok { fmt.eprintln("templar_valley: no rider ragdoll, missing joint", missing); return }
    gear := [1]ve.R3D_Ragdoll_Named_Bone{{node = "sword", parent = "Hips", radius = 0.035, mass = 2.5, cone_deg = 70, twist_deg = 40, nub = 0.85 * g.king_scale}}
    ve.r3d_ragdoll_defs_from_names(&king.skeleton, gear[:], &defs)
    ve.r3d_bodies_init(&rr.bodies)
    ve.r3d_char_ragdoll_init(&rr.c, &rr.bodies, king, defs[:], 7, g.king_scale)
    n := len(king.skeleton.parents)
    resize(&rr.anim, n)
    resize(&rr.rest, n)
    ve.r3d_pose_global(&king.skeleton, king.skeleton.rest[:], rr.rest[:])
    rr.hips = ve.r3d_skeleton_find(&king.skeleton, "Hips")
    rr.head = ve.r3d_skeleton_find(&king.skeleton, "Head")
    rr.chest = ve.r3d_char_ragdoll_bone(&rr.c, king, "Chest")
    rr.blade = ve.r3d_skeleton_find(&king.skeleton, "Blade")
    rr.scabbard = ve.r3d_skeleton_find(&king.skeleton, "sword")
    rr.clip_back = ve.r3d_anim_find_clip(king.clips[:], "GetUp_Back")
    rr.clip_front = ve.r3d_anim_find_clip(king.clips[:], "GetUp_Front")
    for &p in rr.hp {
        p.body = ve.r3d_body_add_capsule(&rr.bodies, {0, -100, 0}, 0.1, 0.1, 0)
        rr.bodies.bodies[p.body].disabled = true
        rr.bodies.bodies[p.body].friction = 0.5
    }
    rr.hp_ready = true
    rr.auto_get_up = true
    rr.lowest = 99
    rr.settle_s = -1
    rr.ready = true
}

rider_rag_destroy :: proc(g: ^Game) {
    rr := &g.rr
    if !rr.ready { return }
    ve.r3d_char_ragdoll_destroy(&rr.c)
    ve.r3d_bodies_destroy(&rr.bodies)
    delete(rr.anim)
    delete(rr.rest)
}

rider_down :: proc(g: ^Game) -> bool { return g.rr.ready && g.rr.phase != .None }

// Knock the rider off: `push` (N s, world) on the chest on top of the
// velocities the seated pose already carries.
rider_knock_off :: proc(g: ^Game, push: [3]f32) -> bool {
    if !g.rr.tried { rider_rag_init(g) }
    rr := &g.rr
    e := &g.of.run.extra.ride
    if !rr.ready || !e.enabled || e.ride.state != .Mounted || rr.phase != .None || !rr.c.have_prev { return false }
    // riderless horse; the follow camera keeps its riding framing while the rider is down
    // (the on-foot framing looks almost straight down) and goes back to on foot after the get-up
    cam := g.of.run.cam
    onfoot.ride_loose(&g.of.run, 2.2) // the horse runs on and slows down
    g.of.run.cam = cam
    k := &g.of.run.kcc
    k.pos.y = ve.r3d_hf_height(&g.hf, k.pos.x, k.pos.z)
    k.vel = {}
    // the sheathed blade is keyed under the hand: keep it in the scabbard
    if rr.blade >= 0 && rr.scabbard >= 0 {
        bp := rr.c.world[rr.blade]; sp := rr.c.world[rr.scabbard]
        if linalg.length([3]f32{bp[0, 3] - sp[0, 3], bp[1, 3] - sp[1, 3], bp[2, 3] - sp[2, 3]}) < 0.05 {
            ve.r3d_ragdoll_follow(&rr.c.rag, rr.blade, rr.scabbard)
        }
    }
    ve.r3d_char_ragdoll_kill(&rr.c, push, rr.chest, onfoot.DT, 0)
    rr.phase, rr.down_t, rr.settle_s = .Down, 0, -1
    rr.knocks += 1
    rr.knock_t = g.of.run.t
    return true
}

// The rider's forward and left on the ground (model +Z / +X through rider_matrix).
rider_axes :: proc(g: ^Game) -> (fwd, left: [3]f32) {
    m := rider_matrix(g)
    fwd = linalg.normalize0([3]f32{m[0, 2], 0, m[2, 2]})
    left = linalg.normalize0([3]f32{m[0, 0], 0, m[2, 0]})
    return
}

@(private="file")
place_controller :: proc(g: ^Game, xz: [2]f32, heading: f32) {
    k := &g.of.run.kcc
    k.pos = {xz.x, ve.r3d_hf_height(&g.hf, xz.x, xz.y), xz.y}
    k.vel = {}
    g.pos = xz
    g.feet_y = k.pos.y
    g.heading = heading
    g.of.face = heading
    g.of.run.facing = heading
}

@(private="file")
start_get_up :: proc(g: ^Game) {
    rr := &g.rr
    king := &g.assets[g.king].model
    _, face_up, _ := ve.r3d_char_ragdoll_lying(&rr.c)
    clip := face_up ? rr.clip_back : rr.clip_front
    if clip < 0 { clip = rr.clip_back >= 0 ? rr.clip_back : rr.clip_front }
    if clip < 0 { rr.auto_get_up = false; return } // no get-up clip: stays down
    pos, yaw := ve.r3d_char_ragdoll_get_up_place(&rr.c, king, &king.clips[clip], g.king_scale, 0, rr.hips, rr.head)
    // rider_matrix turns the model by PI/2 - heading
    place_controller(g, {pos.x, pos.z}, math.PI / 2 - yaw)
    ve.r3d_char_ragdoll_get_up(&rr.c, king, rider_matrix(g), 0.45)
    rr.phase, rr.clip, rr.clip_t = .Getting_Up, clip, 0
}

// The get-up clip travelled and turned: stand the controller under the hips,
// facing their way, and blend from the drawn pose into the controller's.
@(private="file")
end_get_up :: proc(g: ^Game) {
    rr := &g.rr
    king := &g.assets[g.king].model
    ang :: proc(m: linalg.Matrix4f32) -> f32 { return math.atan2(m[0, 0], m[2, 0]) }
    turn := ang(g.king_pose.global[rr.hips]) - ang(rr.rest[rr.hips])
    h := rr.c.drawn[rr.hips]
    place_controller(g, {h[0, 3], h[2, 3]}, g.heading - turn)
    ve.r3d_char_ragdoll_get_up(&rr.c, king, rider_matrix(g), 0.5)
    ve.r3d_follow_set_riding(&g.of.run.cam, false)
    rr.phase = .None
    rr.got_up = true
}

// After the rider's animated pose is evaluated (onfoot_pose): the ragdoll
// steps and writes the pose that is drawn.
rider_rag_frame :: proc(g: ^Game, dt: f32) {
    if !g.rr.tried { rider_rag_init(g) }
    rr := &g.rr
    if !rr.ready || dt <= 0 { return }
    king := &g.assets[g.king].model
    if rr.phase == .Getting_Up {
        rr.clip_t += dt
        clip := &king.clips[rr.clip]
        ve.r3d_anim_clip_sample(&king.skeleton, clip, min(rr.clip_t, clip.duration), false, g.king_pose.local[:])
        ve.r3d_model_pose_finish(&g.king_pose, king)
    }
    m := rider_matrix(g)
    copy(rr.anim[:], g.king_pose.local[:])
    ve.r3d_char_ragdoll_pre(&rr.c, king, rr.anim[:], m, dt)
    horse_proxies_update(g, dt)
    if rr.c.rag.active { ve.r3d_bodies_step(&rr.bodies, &g.of.fx.world, dt) }
    ve.r3d_char_ragdoll_post(&rr.c, king, rr.anim[:], m, dt, g.king_pose.local[:])
    ve.r3d_model_pose_finish(&g.king_pose, king)

    switch rr.phase {
    case .None:
    case .Down:
        rr.down_t += dt
        // measurements while the bodies are free
        if rr.c.rag.active && rr.c.state == .Ragdoll {
            s, _ := ve.r3d_ragdoll_joint_error(&rr.c.rag)
            rr.worst_socket = max(rr.worst_socket, s)
            for rb in rr.c.rag.bones {
                if rb.body < 0 { continue }
                b := &rr.bodies.bodies[rb.body]
                rr.lowest = min(rr.lowest, b.pos.y - b.radius - ve.r3d_hf_height(&g.hf, b.pos.x, b.pos.z))
            }
            if rr.settle_s < 0 && ve.r3d_ragdoll_settled(&rr.c.rag) { rr.settle_s = rr.down_t }
            when RR_DEBUG {
                if int(rr.down_t * 60) % 30 == 0 {
                    awake, vmax := 0, f32(0)
                    for rb in rr.c.rag.bones {
                        if rb.body < 0 { continue }
                        b := &rr.bodies.bodies[rb.body]
                        if !b.sleeping { awake += 1; vmax = max(vmax, linalg.length(b.vel)) }
                    }
                    hs := g.of.run.extra.ride.keeper.horse != nil ? g.of.run.extra.ride.keeper.horse.speed : -1
                    fmt.printfln("rr t=%.2f awake=%d vmax=%.3f calm=%.2f horse_speed=%.3f", rr.down_t, awake, vmax, rr.c.rag.calm_s, hs)
                }
            }
        }
        // the controller (and the follow camera) stays with the body
        pelvis, _, _ := ve.r3d_char_ragdoll_lying(&rr.c)
        // a riderless horse does not step on the fallen rider: it swerves away
        e := &g.of.run.extra.ride
        if h := e.keeper.horse; h != nil && e.loose_s > 0 {
            fwd := ve.r3d_horse_forward(h.yaw)
            side := [3]f32{-fwd.z, 0, fwd.x}
            d := pelvis - h.pos
            ahead, lateral := linalg.dot(d, fwd), linalg.dot(d, side)
            if ahead > -0.5 && ahead < 3.5 && abs(lateral) < 1.4 {
                away := lateral > 0 ? -side : side
                e.loose_dir = linalg.normalize(fwd * 0.4 + away)
                rr.swerves += 1
            }
        }
        k := &g.of.run.kcc
        k.pos = {pelvis.x, ve.r3d_hf_height(&g.hf, pelvis.x, pelvis.z), pelvis.z}
        k.vel = {}
        if rr.auto_get_up && rr.settle_s >= 0 && rr.down_t >= rr.settle_s + 0.6 { start_get_up(g) }
    case .Getting_Up:
        if rr.clip_t >= king.clips[rr.clip].duration { end_get_up(g) }
    }
}

// Move the horse capsules to the animated horse (kinematic, with velocity).
// A capsule only collides once no rider body overlaps it, so the rider is not
// blasted out of the saddle at the knock; then the rider cannot pass through
// the horse.
horse_proxies_update :: proc(g: ^Game, dt: f32) {
    rr := &g.rr
    if !rr.hp_ready { return }
    h := g.of.run.extra.ride.keeper.horse
    present := h != nil && horse_visible(g) && rr.c.rag.active
    model := &g.assets[g.horse].model
    hm := horse_matrix(g)
    touching := false
    for &p, i in rr.hp {
        b := &rr.bodies.bodies[p.body]
        if !present { b.disabled = true; p.armed = false; continue }
        d := HP_DEFS[i]
        ja := ve.r3d_skeleton_find(&model.skeleton, d.a)
        jb := ve.r3d_skeleton_find(&model.skeleton, d.b)
        if ja < 0 || jb < 0 { b.disabled = true; continue }
        // offsets are in horse model axes (not the joint's), from the joint position
        pa := ve.r3d_mat4_transform_point(hm, g.horse_pose.global[ja][3].xyz + d.oa)
        pb := ve.r3d_mat4_transform_point(hm, g.horse_pose.global[jb][3].xyz + d.ob)
        mid := (pa + pb) * 0.5
        axis := pb - pa
        l := linalg.length(axis)
        rot := ve.R3D_QUAT_IDENTITY
        if l > 1e-4 {
            u := axis / l
            c := linalg.cross([3]f32{0, 1, 0}, u)
            dd := linalg.dot([3]f32{0, 1, 0}, u)
            rot = dd < -0.9999 ? ve.R3D_Quat{1, 0, 0, 0} : ve.r3d_quat_normalize({c.x, c.y, c.z, 1 + dd})
        }
        if p.armed && h.speed < 0.05 {
            // a standing horse: its capsules hold still (the idle sway would keep
            // nudging a body that lies against it and it would never settle)
            b.vel = {}
            b.sleeping = true // a contact with an awake body would wake the lying rider
            continue
        }
        b.vel = b.disabled ? {} : (mid - p.prev) / max(dt, 1e-4)
        b.pos, b.rot = mid, rot
        b.radius = d.r
        b.half = {d.r, max(l * 0.5, 0.01), d.r}
        b.inv_mass = 0
        b.sleeping = false
        p.prev = mid
        if !p.armed {
            b.disabled = true
            clear_of_rider := true
            for rb in rr.c.rag.bones {
                if rb.body < 0 { continue }
                if ve.r3d_body_overlaps(&rr.bodies, b, &rr.bodies.bodies[rb.body]) { clear_of_rider = false; break }
            }
            p.armed = clear_of_rider
        }
        b.disabled = !p.armed
        if p.armed && !touching {
            for rb in rr.c.rag.bones {
                if rb.body >= 0 && ve.r3d_body_overlaps(&rr.bodies, b, &rr.bodies.bodies[rb.body]) { touching = true; break }
            }
        }
    }
    if touching { rr.hp_contacts += 1 }
    armed := 0
    for p in rr.hp { if p.armed { armed += 1 } }
    rr.hp_armed_max = max(rr.hp_armed_max, armed)
}

// One line for the --showcase knock run (and the log): OK when the body
// fell, settled, stayed out of the ground and got up.
rider_rag_report :: proc(g: ^Game) -> bool {
    rr := &g.rr
    if !rr.ready || rr.knocks == 0 { return true }
    ok := rr.worst_socket < 0.06 && rr.lowest > -0.08 && rr.settle_s > 0 && rr.settle_s < 8 && rr.got_up
    fmt.printfln("RAGDOLL rider knocks=%d settle=%.2fs worst_socket=%.3fm lowest=%.3fm got_up=%v horse_capsules_armed_max=%d horse_touch_frames=%d swerve_frames=%d %s",
        rr.knocks, rr.settle_s, rr.worst_socket, rr.lowest, rr.got_up, rr.hp_armed_max, rr.hp_contacts, rr.swerves, ok ? "OK" : "FAIL")
    return ok
}
