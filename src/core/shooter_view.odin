package voidengine

import "core:math"
import "core:math/linalg"

// ============================================================================
// shooter_view: first-person arms and weapon motion (CSH). A Viewmodel holds
// the procedural motion of the weapon in view, in camera space (x right,
// y up, -z ahead): sway that lags the look, a walk bob that follows the
// speed, the recoil kick of each shot (back and up, with a spring back), the
// aimed pose (the sights on the screen centre), and the reload and switch
// motions (lowered and tilted, from the rig's phase).
//
//   vm: ve.Viewmodel = ve.viewmodel_default()
//   ve.viewmodel_update(&vm, &rig, &db, look_delta_rad, speed_frac, on_floor, dt)
//   m := ve.viewmodel_matrix(&vm, &cam)  // world matrix of the weapon model
//   ve.gl3d_viewmodel_begin(r, &cam, vm.fov_y)   // own FOV, depth cleared:
//   ... draw the arms and the weapon at m ...    // never clips into walls
//   ve.gl3d_viewmodel_end(r)
//
// The motion is pure CPU; the separate pass is gl3d_viewmodel.odin.
// ============================================================================

Viewmodel :: struct {
    hip:        [3]f32, // the weapon's rest position from the eye (camera space)
    aimed:      [3]f32, // the aimed position: sights on the view axis
    fov_y:      f32,    // the viewmodel pass's own vertical FOV (radians)
    sway_amount, bob_amount, kick_back, kick_up: f32,
    // state
    sway:       [2]f32, // spring-lagged look (radians, x right y up)
    sway_vel:   [2]f32,
    bob_phase:  f32,
    bob:        f32, // 0..1 how much bob now (eases with speed and landing)
    kick:       f32, // spring of the recoil kick
    kick_vel:   f32,
    ads:        f32,
    phase:      Weapon_Phase,
    phase_t:    f32, // 0..1 through the reload or switch
    rounds_seen: int, // the round count of the rig at the last update (a new round kicks)
    // output (viewmodel_update)
    offset:     [3]f32, // camera space
    rot:        R3D_Quat, // camera space
}

viewmodel_default :: proc() -> Viewmodel {
    return {
        hip = {0.16, -0.15, -0.34}, aimed = {0, -0.068, -0.25}, fov_y = math.to_radians(f32(58)),
        sway_amount = 0.6, bob_amount = 1, kick_back = 0.05, kick_up = 0.08, rot = R3D_QUAT_IDENTITY,
    }
}

// look_delta: how far the view turned this step (radians, x right y down);
// speed: fraction of the run speed.
viewmodel_update :: proc(vm: ^Viewmodel, rig: ^Weapon_Rig, db: ^Weapon_Db, look_delta: [2]f32, speed: f32, on_floor: bool, dt: f32) {
    if dt <= 0 { return }
    vm.ads = rig.ads
    vm.phase = rig.phase
    vm.phase_t = weapon_rig_phase_progress(rig)
    // sway: a damped spring pulled by the look, so the weapon trails the turn
    target := [2]f32{-look_delta.x, look_delta.y} / dt * 0.012 * vm.sway_amount * (1 - 0.8 * vm.ads)
    target = linalg.clamp(target, [2]f32{-0.06, -0.05}, [2]f32{0.06, 0.05})
    K, D :: f32(120), f32(18)
    vm.sway_vel += ((target - vm.sway) * K - vm.sway_vel * D) * dt
    vm.sway += vm.sway_vel * dt
    // bob
    want := on_floor ? clamp(speed, 0, 1) : 0
    vm.bob += (want - vm.bob) * min(dt * 8, 1)
    vm.bob_phase = math.mod(vm.bob_phase + dt * (6 + 5 * clamp(speed, 0, 1)), 2 * math.PI * 2)
    // kick: each shot (rig.kick == 1 right after one) pushes the spring
    if rig.rounds != vm.rounds_seen { vm.kick_vel += 14 * f32(min(rig.rounds - vm.rounds_seen, 2)); vm.rounds_seen = rig.rounds }
    KK, KD :: f32(260), f32(24)
    vm.kick_vel += (-vm.kick * KK - vm.kick_vel * KD) * dt
    vm.kick += vm.kick_vel * dt

    // compose
    e := r3d_ease(.Smoothstep, vm.ads)
    pos := linalg.lerp(vm.hip, vm.aimed, e)
    bob := vm.bob * vm.bob_amount * (1 - 0.85 * e)
    pos += {math.sin(vm.bob_phase * 0.5) * 0.012 * bob, -abs(math.sin(vm.bob_phase * 0.5)) * 0.014 * bob, 0}
    pos += {vm.sway.x, vm.sway.y, 0} * 0.6
    kick := max(vm.kick, -0.3)
    pos.z += kick * vm.kick_back * (1 - 0.5 * e)
    pitch := kick * vm.kick_up * (1 - 0.4 * e) + vm.sway.y * 1.5
    yaw := vm.sway.x * 1.5
    roll := vm.sway.x * 2 + math.sin(vm.bob_phase * 0.5) * 0.02 * bob
    // reload: down and rolled over, back up at the end; switch: down out of
    // view for the first half, up with the new weapon for the second
    switch vm.phase {
    case .Reloading:
        s := math.sin(vm.phase_t * math.PI)
        pos.y -= 0.09 * s
        pos.x -= 0.03 * s
        roll += 0.7 * s
        pitch += 0.25 * s
    case .Switching:
        s := vm.phase_t < 0.5 ? vm.phase_t * 2 : 2 - vm.phase_t * 2
        pos.y -= 0.32 * r3d_ease(.Quad_In_Out, s)
        pitch -= 0.6 * s
    case .Ready:
    }
    vm.offset = pos
    q := r3d_quat_mul(r3d_quat_axis_angle({0, 1, 0}, -yaw), r3d_quat_axis_angle({1, 0, 0}, pitch))
    vm.rot = r3d_quat_mul(q, r3d_quat_axis_angle({0, 0, 1}, -roll))
}

// The weapon's world matrix in front of the camera (model space: x right,
// y up, -z along the barrel).
viewmodel_matrix :: proc(vm: ^Viewmodel, cam: ^R3D_Camera) -> linalg.Matrix4f32 {
    right, up, fwd := r3d_camera_basis(cam)
    cam_m := linalg.Matrix4f32{
        right.x, up.x, -fwd.x, cam.position.x,
        right.y, up.y, -fwd.y, cam.position.y,
        right.z, up.z, -fwd.z, cam.position.z,
        0, 0, 0, 1,
    }
    local := r3d_trs_matrix(R3D_Trs{t = vm.offset, r = vm.rot, s = {1, 1, 1}})
    return cam_m * local
}
