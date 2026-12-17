package templar_valley

// ============================================================================
// Shield and surcoat through the mount and the dismount (realistic knight).
//
// While he climbs on or off, the heater shield (joint "Shield", on the left
// forearm) and the surcoat's back panels (Skirt.L / Skirt.R) went through the
// saddle and the croup: the hands go to the withers and the cantle, which
// takes the shield arm across the horse, and the panels followed the thighs
// until the seat had eased in (clip meter: horse/shield and horse/surcoat
// about 39 cm while climbing, 34 cm in the first frames seated).
//
// Shield: slung on the back by its strap (the guige) while he walks up to the
// stirrup, carried there through the climb, and swung back onto the forearm
// once seated. Getting down it goes onto the back before the leg swings over
// and comes back to the arm after the steps back. The swing follows an arc
// round his left side (angle and radius about the chest's vertical axis
// interpolated, never under MG_ARC_MIN_R), so the shield never cuts through
// the torso on the way.
//
// Surcoat: the back panels are lifted over the croup as the climb lifts him
// (the same lift the seated pose uses, rider_seat.odin sk_apply), and lowered
// again while he steps down.
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:strings"
import ve "../../src/core"

MG_STOW_IN_S :: f32(0.55) // the shield onto the back (while walking up / before the leg swing)
MG_STOW_OUT_DELAY_S :: f32(0.25) // seated / landed this long before the shield comes back to the arm
MG_STOW_OUT_S :: f32(0.8)
MG_ARC_MIN_R :: f32(0.42) // model metres from the chest's vertical axis during the swing
MG_SLING_TILT :: f32(0.42) // radians: the point toward the hip away from the stepping leg
MG_SLING_DROP :: f32(0.04) // the shield's centre this far under the Chest joint
MG_SLING_GAP :: f32(0.035) // between the surcoat's back and the shield's back face

Mount_Gear :: struct {
    ready:   bool,
    shield:  int, // knight joint "Shield", -1 = none
    chest:   int,
    sling:   [2]linalg.Matrix4f32, // the slung shield in the torso frame (mg_torso): mounting from the near side, the off side
    hips, neck, arm_l, arm_r: int,
    stow:    f32, // 0 on the arm .. 1 on the back
    lift:    f32, // 0 .. 1 the surcoat back panels lifted over the croup (with rs.swing)
    climb:   f32, // 0 .. 1 climbing (the front of the skirt hangs from the waist, rider_seat sk_apply)
    after_s: f32, // time since the last transition ended (seated or on foot)
    state:   ve.R3D_Ride_State,
}

@(private="file")
mpos :: proc(m: linalg.Matrix4f32) -> [3]f32 { return {m[0, 3], m[1, 3], m[2, 3]} }

@(private="file")
smooth :: proc(x: f32) -> f32 {
    u := clamp(x, 0, 1)
    return u * u * (3 - 2 * u)
}

@(private="file")
ramp :: proc(x, a, b: f32) -> f32 { return smooth((x - a) / max(b - a, 1e-5)) }

@(private="file")
mg_bind_global :: proc(model: ^ve.R3D_Model, joint: int) -> (m: linalg.Matrix4f32, ok: bool) {
    if len(model.skins) == 0 { return }
    sk := &model.skins[0]
    for j, k in sk.joints { if j == joint { return linalg.inverse(sk.inverse_bind[k]), true } }
    return
}

// The sling: the shield's face (its joint's +z, knight_k2.glb templar_gear.py) to the back
// (knight model -z), its top (+y) up, turned about the back so the point goes toward the
// right hip; its centre just behind the surcoat's back at the shoulder blades.
@(private="file")
mg_init :: proc(g: ^Game) {
    mg := &g.mgear
    mg.ready = true
    mg.after_s = 1e3
    mg.state = g.of.run.extra.ride.ride.state
    model := &g.assets[g.king].model
    s := &model.skeleton
    mg.shield = ve.r3d_skeleton_find(s, "Shield")
    mg.chest = ve.r3d_skeleton_find(s, "Chest")
    mg.hips, mg.neck = ve.r3d_skeleton_find(s, "Hips"), ve.r3d_skeleton_find(s, "Neck")
    mg.arm_l, mg.arm_r = ve.r3d_skeleton_find(s, "UpperArm.L"), ve.r3d_skeleton_find(s, "UpperArm.R")
    if mg.shield < 0 || mg.chest < 0 || mg.hips < 0 || mg.neck < 0 || mg.arm_l < 0 || mg.arm_r < 0 { mg.shield = -1; return }
    bind := make([]linalg.Matrix4f32, len(s.rest), context.temp_allocator)
    for j in 0 ..< len(s.rest) {
        m, ok := mg_bind_global(model, j)
        if !ok && (j == mg.chest || j == mg.hips || j == mg.neck || j == mg.arm_l || j == mg.arm_r) { mg.shield = -1; return }
        bind[j] = m
    }
    C := mg_torso(mg, bind)
    cp := mpos(C)
    y := cp.y - MG_SLING_DROP
    back := f32(1e9)
    for &p in model.prims {
        if p.lod != 0 || !strings.contains(p.name, "Surcoat") { continue }
        for v in p.vertices {
            if abs(v.pos.y - y) < 0.12 && abs(v.pos.x - cp.x) < 0.14 { back = min(back, v.pos.z) }
        }
    }
    if back > 1e8 { mg.shield = -1; return }
    // the shield's back face is SH_T / 2 + its curve (5 cm at the edges) behind its centre
    centre := [3]f32{cp.x, y, back - MG_SLING_GAP - 0.05}
    // the point away from the stepping leg: toward the right hip from the near side (left foot in
    // the stirrup), the left hip from the off side
    for i in 0 ..< 2 {
        tilt := i == 0 ? -MG_SLING_TILT : MG_SLING_TILT
        r := ve.r3d_quat_mul(ve.r3d_quat_axis_angle({0, 0, 1}, tilt), ve.r3d_quat_axis_angle({0, 1, 0}, math.PI))
        want := ve.r3d_trs_matrix(ve.R3D_Trs{t = centre, r = r, s = {1, 1, 1}})
        mg.sling[i] = linalg.inverse(C) * want
    }
}

// The torso frame from joint positions (at the chest; up from the hips to the neck, across the
// shoulders): unlike a joint's own axes it stays right when the climb is played mirrored for the off
// side (mount_motion mirrors local rotations, which keeps positions but not every joint's frame).
@(private="file")
mg_torso :: proc(mg: ^Mount_Gear, gl: []linalg.Matrix4f32) -> linalg.Matrix4f32 {
    c := mpos(gl[mg.chest])
    up := linalg.normalize0(mpos(gl[mg.neck]) - mpos(gl[mg.hips]))
    lat := mpos(gl[mg.arm_l]) - mpos(gl[mg.arm_r])
    lat = linalg.normalize0(lat - up * linalg.dot(lat, up))
    fwd := linalg.cross(lat, up)
    return linalg.Matrix4f32{
        lat.x, up.x, fwd.x, c.x,
        lat.y, up.y, fwd.y, c.y,
        lat.z, up.z, fwd.z, c.z,
        0, 0, 0, 1,
    }
}

// Stow and lift targets from the ride state and the transition clock (mount_motion's phases).
@(private="file")
mg_targets :: proc(g: ^Game, dt: f32) -> (stow, lift, climb: f32) {
    mg := &g.mgear
    m := &g.mmo
    e := &g.of.run.extra.ride
    if !e.enabled || !m.ready { return 0, 0, 0 }
    ride := &e.ride
    st := ride.state
    if st != mg.state {
        // only the end of a climb restarts the clock (not the game starting on foot or mounted)
        if mg.state == .Mounting || mg.state == .Dismounting { mg.after_s = 0 }
        mg.state = st
    }
    clip_len := g.assets[g.king].model.clips[m.clip_mount].duration
    t := ride.transition_s
    switch st {
    case .Mounting:
        if !m.near_side { return 0, 0, 0 }
        tc := m.approach_s + clip_len
        stow = ramp(t, 0, MG_STOW_IN_S)
        climb = ramp(t, m.approach_s - 0.3, m.approach_s + 0.2)
        // the back panels rise over the croup with the leg swing (mount_push gives way before that)
        lift = ramp(t, tc - 0.15, tc + MM_SWING_S * 0.8)
    case .Dismounting:
        if !m.near_side { return 0, 0, 0 }
        tc := MM_PREP_S + MM_SWING_S
        td := tc + clip_len
        stow = ramp(t, 0, MM_PREP_S)
        climb = 1 - ramp(t, td, td + MM_BACK_S * 0.6)
        lift = 1 - ramp(t, MM_PREP_S + MM_SWING_S * 0.2, tc + 0.15)
    case .Mounted:
        mg.after_s += dt
        stow = 1 - ramp(mg.after_s, MG_STOW_OUT_DELAY_S, MG_STOW_OUT_DELAY_S + MG_STOW_OUT_S)
        lift = 1
        climb = 1 - ramp(mg.after_s, 0, 0.6)
    case .On_Foot:
        mg.after_s += dt
        stow = 1 - ramp(mg.after_s, MG_STOW_OUT_DELAY_S, MG_STOW_OUT_DELAY_S + MG_STOW_OUT_S)
        lift = 0
    }
    return
}

// After mount_motion (the arms are final), before the scabbard and the skirt.
mg_apply :: proc(g: ^Game, dt: f32) {
    mg := &g.mgear
    if !g.real_chars || !g.mmo.ready { return }
    if rider_down(g) { mg.stow = 0; mg.lift = 0; mg.climb = 0; return }
    if !mg.ready { mg_init(g) }
    stow, lift, climb := mg_targets(g, dt)
    k := 1 - math.exp(-dt * 14) // follows the timeline, smooths a state change
    mg.stow += (stow - mg.stow) * k
    mg.lift += (lift - mg.lift) * k
    mg.climb += (climb - mg.climb) * k
    if mg.shield < 0 || mg.stow < 0.001 { return }
    model := &g.assets[g.king].model
    pose := &g.king_pose
    s := &model.skeleton
    ve.r3d_pose_global(s, pose.local[:], pose.global[:])
    A := pose.global[mg.shield]
    B := mg_torso(mg, pose.global[:]) * mg.sling[g.mmo.side < 0 ? 1 : 0]
    ta, tb := ve.r3d_trs_from_matrix(A), ve.r3d_trs_from_matrix(B)
    w := smooth(mg.stow)
    // round the chest's vertical axis: angle and radius interpolated (the left side, the
    // shorter way from the forearm to the back), the height straight
    c := mpos(pose.global[mg.chest])
    pa, pb := ta.t - c, tb.t - c
    aa, ab := math.atan2(pa.x, pa.z), math.atan2(pb.x, pb.z)
    ra, rb := linalg.length(pa.xz), linalg.length(pb.xz)
    ang := aa + ve.r3d_wrap_pi(ab - aa) * w
    rad := ra + (rb - ra) * w
    if w > 0.02 && w < 0.98 { rad = max(rad, MG_ARC_MIN_R) }
    p := c + [3]f32{math.sin(ang) * rad, pa.y + (pb.y - pa.y) * w, math.cos(ang) * rad}
    want := ve.r3d_trs_matrix(ve.R3D_Trs{t = p, r = ve.r3d_quat_slerp(ta.r, tb.r, w), s = ta.s})
    par := s.parents[mg.shield]
    pose.local[mg.shield] = ve.r3d_trs_from_matrix(linalg.inverse(pose.global[par]) * want)
    ve.r3d_model_pose_finish(pose, model)
    // slung, it swings clear of the saddle and the croup on its strap (mount_push.odin)
    mp_give(g, MP_SHIELD, MP_SHIELD + 1, (g.mounted || g.mmo.use_m) ? mg.stow : 0, dt)
}
