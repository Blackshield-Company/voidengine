package voidengine

// ============================================================================
// ragdoll3d_drive: handing a character from animation to physics and back.
//
//   rest limits     r3d_ragdoll_init(..., limits_from_init = true) measures
//                   every cone, twist and hinge range from the init pose (the
//                   skeleton's bind pose), not from the pose at death, so a
//                   knee bends one way whatever pose the character died in.
//                   A pose past a limit at activation is not snapped: that
//                   joint starts with the slack it needs, and the range
//                   ratchets back as the joint moves inside on its own
//                   (r3d_ragdoll_update); nothing forces it back.
//   handover        r3d_ragdoll_activate_pose: every bone starts with its own
//                   velocity from the last two animated poses (no pop), and
//                   r3d_ragdoll_update returns a 0 -> 1 weight over blend_s.
//   hit reaction    r3d_ragdoll_hit: the struck bone and the bones below it go
//                   physical (motors pull them toward the animation), the rest
//                   stay kinematic on the animation; after hold + fade the
//                   chain's weight is back at 0 and the ragdoll switches off.
//   powered         r3d_ragdoll_set_motors: joint motors drive each joint
//                   toward the animated relative rotation (internal torques,
//                   capped); balance drives the root bone toward the animated
//                   root so a stumbling body can stay up while balance holds.
//   get-up          r3d_ragdoll_lying reports where the pelvis lies and
//                   whether the chest faces up; the game captures the
//                   ragdoll's pose (r3d_ragdoll_apply weight 1) and blends from
//                   it into a get-up clip.
//
// Every per-frame call takes world-space globals of the animated pose (the
// model matrix times the skeleton globals). r3d_ragdoll_drive runs before
// r3d_bodies_step; r3d_ragdoll_update after it.
// ============================================================================

import "core:math"
import "core:math/linalg"

// ---------------------------------------------------------------------------
// Rest limits
// ---------------------------------------------------------------------------

@(private)
rag_record_rest_limits :: proc(r: ^R3D_Ragdoll, global: []linalg.Matrix4f32) {
    r.rest_limits = true
    clear(&r.rest_axis_a); clear(&r.rest_axis_b); clear(&r.rest_rel)
    for di in r.joint_def {
        d := r.defs[di]
        _, qb, node := rag_bone_frame(d, global)
        _, qa, _ := rag_bone_frame(r.defs[d.parent], global)
        ax_a, ax_b: [3]f32
        if d.joint == .Hinge {
            // the flex axis: from the bind pose when the joint is bent there
            // (parent segment x child segment, so flexing further is
            // positive), else segment x bend hint, else the node's local +X
            world_axis := r3d_quat_rotate(node.r, {1, 0, 0})
            seg := r3d_quat_rotate(qb, {0, 1, 0})
            if geom := linalg.cross(r3d_quat_rotate(qa, {0, 1, 0}), seg); linalg.length(geom) > 0.14 {
                world_axis = linalg.normalize(geom)
            } else if d.bend != {} {
                if ax := linalg.cross(seg, linalg.normalize0(d.bend)); linalg.length(ax) > 0.05 { world_axis = linalg.normalize(ax) }
            }
            ax_a = linalg.normalize0(r3d_quat_rotate(r3d_quat_conj(qa), world_axis))
            ax_b = linalg.normalize0(r3d_quat_rotate(r3d_quat_conj(qb), world_axis))
        } else {
            ax_a = linalg.normalize0(r3d_quat_rotate(r3d_quat_conj(qa), r3d_quat_rotate(qb, {0, 1, 0})))
            ax_b = {0, 1, 0}
        }
        append(&r.rest_axis_a, ax_a)
        append(&r.rest_axis_b, ax_b)
        append(&r.rest_rel, r3d_quat_normalize(r3d_quat_mul(r3d_quat_conj(qa), qb)))
    }
}

// The limit angles a joint is in right now (cone angle, signed twist / hinge angle).
@(private)
rag_joint_angles :: proc(j: ^R3D_Angular_Joint, qa, qb: R3D_Quat) -> (cone, twist: f32) {
    wa := linalg.normalize0(r3d_quat_rotate(qa, j.axis_a))
    wb := linalg.normalize0(r3d_quat_rotate(qb, j.axis_b))
    cone = math.acos(clamp(linalg.dot(wa, wb), -1, 1))
    rel := r3d_quat_mul(r3d_quat_mul(r3d_quat_conj(qa), qb), r3d_quat_conj(j.rest))
    ax := linalg.normalize0(j.axis_a)
    twist = rag_wrap_angle(2 * math.atan2(rel.x * ax.x + rel.y * ax.y + rel.z * ax.z, rel.w))
    return
}

// The definition's limits, in radians.
@(private)
rag_def_limits :: proc(d: R3D_Ragdoll_Bone_Def) -> (cone, twist, hmin, hmax: f32, limited: bool) {
    cone = math.to_radians(d.cone_deg > 0 ? d.cone_deg : 55)
    twist = math.to_radians(d.twist_deg > 0 ? d.twist_deg : 25)
    if d.joint == .Hinge {
        cone, twist = d.cone_deg > 0 ? cone : 0, math.PI
        limited = d.hinge_min_deg != 0 || d.hinge_max_deg != 0
        hmin, hmax = math.to_radians(min(d.hinge_min_deg, d.hinge_max_deg)), math.to_radians(max(d.hinge_min_deg, d.hinge_max_deg))
    }
    return
}

@(private)
rag_apply_rest_limits :: proc(r: ^R3D_Ragdoll, k: int, j: ^R3D_Angular_Joint, qa, qb: R3D_Quat) {
    j.axis_a, j.axis_b, j.rest = r.rest_axis_a[k], r.rest_axis_b[k], r.rest_rel[k]
    j.limit_rows = true
    cone, twist, hmin, hmax, limited := rag_def_limits(r.defs[r.joint_def[k]])
    j.cone, j.twist, j.hinge_min, j.hinge_max, j.hinge_limited = cone, twist, hmin, hmax, limited
    // slack: a pose already past a limit is not snapped back in one step
    c, t := rag_joint_angles(j, qa, qb)
    j.cone = max(cone, c) // a hinge's axes are realigned gradually too
    if j.hinge {
        if limited { j.hinge_min, j.hinge_max = min(hmin, t), max(hmax, t) }
    } else {
        j.twist = max(twist, abs(t))
    }
}

// Ratchet activation slack back toward the definition's limits: a joint
// that moves back inside on its own keeps the tighter range (plus a small
// margin), but nothing is forced. Forcing it would let a limit fight the
// ground (a knee straightened into the floor under a body lying on its back).
@(private)
rag_close_slack :: proc(r: ^R3D_Ragdoll) {
    if !r.rest_limits { return }
    MARGIN :: f32(0.02)
    for index, k in r.joints {
        j := &r.world.angular_joints[index]
        cone, twist, hmin, hmax, _ := rag_def_limits(r.defs[r.joint_def[k]])
        c, t := rag_joint_angles(j, rag_body_rot(&r.world.bodies[j.a]), rag_body_rot(&r.world.bodies[j.b]))
        j.cone = max(cone, min(j.cone, c + MARGIN))
        if j.hinge {
            j.hinge_min = min(hmin, max(j.hinge_min, t - MARGIN))
            j.hinge_max = max(hmax, min(j.hinge_max, t + MARGIN))
        } else {
            j.twist = max(twist, min(j.twist, abs(t) + MARGIN))
        }
    }
}

// ---------------------------------------------------------------------------
// Motors
// ---------------------------------------------------------------------------

// Velocity-level motor inside the joint solve: the relative angular velocity
// is pushed toward rate * (rotation still to go), the impulse capped by
// motor_torque over the step. Equal and opposite on both bodies, so motors
// alone never move the centre of mass (a fallen body cannot levitate).
solve_angular_motor :: proc(bw: ^R3D_Body_World, j: R3D_Angular_Joint, dt: f32) {
    a, b := &bw.bodies[j.a], &bw.bodies[j.b]
    qa, qb := rag_body_rot(a), rag_body_rot(b)
    cur := r3d_quat_mul(r3d_quat_conj(qa), qb)
    e := r3d_quat_normalize(r3d_quat_mul(j.motor_target, r3d_quat_conj(cur)))
    if e.w < 0 { e = {-e.x, -e.y, -e.z, -e.w} }
    s := linalg.length(e.xyz)
    err: [3]f32
    if s > 1e-6 { err = r3d_quat_rotate(qa, e.xyz / s * (2 * math.atan2(s, e.w))) }
    want := rag_cap_velocity(err * j.motor_rate, 18)
    dw := want - (b.ang_vel - a.ang_vel)
    l := linalg.length(dw)
    if l < 1e-6 { return }
    n := dw / l
    k := linalg.dot(n, rag_inertia(a, n)) + linalg.dot(n, rag_inertia(b, n))
    if k <= 1e-8 { return }
    imp := l / k
    if j.motor_torque > 0 { imp = min(imp, j.motor_torque * dt / f32(max(bw.iterations, 1))) }
    L := n * imp
    if !b.sleeping && b.inv_mass > 0 { b.ang_vel += rag_inertia(b, L) }
    if !a.sleeping && a.inv_mass > 0 { a.ang_vel -= rag_inertia(a, L) }
}

// Powered ragdoll: every joint drives toward the animated pose given to
// r3d_ragdoll_drive. rate 1/s (about 8-20 for a body that tries to hold a
// pose), torque N m per kg of the child bone (0 = uncapped); balance 0..1
// drives the root bone toward the animated root.
r3d_ragdoll_set_motors :: proc(r: ^R3D_Ragdoll, rate, torque_per_kg: f32, balance: f32 = 0) {
    r.motor_rate, r.motor_torque, r.balance = rate, torque_per_kg, balance
    for index, k in r.joints {
        j := &r.world.angular_joints[index]
        j.motor_rate = rate
        j.motor_torque = torque_per_kg * max(r.defs[r.joint_def[k]].mass, 0.1)
        if j.motor_target == {} { j.motor_target = j.rest }
    }
}

// ---------------------------------------------------------------------------
// Handover with matching velocities
// ---------------------------------------------------------------------------

@(private)
rag_frame_velocity :: proc(p0: [3]f32, q0: R3D_Quat, p1: [3]f32, q1: R3D_Quat, dt: f32) -> (v, w: [3]f32) {
    if dt <= 1e-6 { return }
    v = (p1 - p0) / dt
    dq := r3d_quat_normalize(r3d_quat_mul(q1, r3d_quat_conj(q0)))
    if dq.w < 0 { dq = {-dq.x, -dq.y, -dq.z, -dq.w} }
    s := linalg.length(dq.xyz)
    if s > 1e-7 { w = dq.xyz / s * (2 * math.atan2(s, dq.w) / dt) }
    return
}

// Switch from animation to physics with each bone's own animated velocity:
// prev_global is the animated pose dt seconds earlier (world space, like
// global). blend_s > 0 makes r3d_ragdoll_update return a weight that eases
// from the animation to the bodies over that window.
r3d_ragdoll_activate_pose :: proc(r: ^R3D_Ragdoll, global, prev_global: []linalg.Matrix4f32, dt: f32, blend_s: f32 = 0, impulse: [3]f32 = {}, hit_bone := -1) {
    r3d_ragdoll_activate(r, global, {}, impulse, hit_bone)
    for &rb, i in r.bones {
        if rb.body < 0 { continue }
        p0, q0, _ := rag_bone_frame(r.defs[i], prev_global)
        p1, q1, _ := rag_bone_frame(r.defs[i], global)
        v, w := rag_frame_velocity(p0, q0, p1, q1, dt)
        b := &r.world.bodies[rb.body]
        b.vel += v
        b.ang_vel = rag_cap_velocity(w, 20)
    }
    r.blend_s = blend_s
}

// ---------------------------------------------------------------------------
// Partial ragdoll (hit reactions)
// ---------------------------------------------------------------------------

// Is definition i the bone `root` or below it?
r3d_ragdoll_in_chain :: proc(r: ^R3D_Ragdoll, i, root: int) -> bool {
    at := i
    for guard := 0; at >= 0 && guard < len(r.defs); guard += 1 {
        if at == root { return true }
        at = r.defs[at].parent
    }
    return false
}

// A hit on a living character: bone `bone` and the bones below it go
// physical (pushed by impulse at the bone, then motors at `rate` pull them
// toward the animation), the rest follow the animation kinematically. After
// hold_s the chain blends back to the animation over fade_s and the ragdoll
// switches off. A second hit while reacting adds its chain and restarts the
// clock; a hit on a full ragdoll only adds the push.
r3d_ragdoll_hit :: proc(r: ^R3D_Ragdoll, global, prev_global: []linalg.Matrix4f32, dt: f32, bone: int, impulse: [3]f32,
                        hold_s: f32 = 0.18, fade_s: f32 = 0.5, rate: f32 = 6, torque_per_kg: f32 = 60) {
    if bone < 0 || bone >= len(r.bones) || r.bones[bone].body < 0 { return }
    if r.active && !r.partial {
        b := &r.world.bodies[r.bones[bone].body]
        b.vel += impulse * b.inv_mass
        return
    }
    if !r.active {
        r3d_ragdoll_activate_pose(r, global, prev_global, dt)
        r.partial = true
        for &rb in r.bones { if rb.body >= 0 { rag_make_kinematic(r, &rb) } }
    }
    for &rb, i in r.bones {
        if rb.body < 0 || !rb.kinematic || !r3d_ragdoll_in_chain(r, i, bone) { continue }
        b := &r.world.bodies[rb.body]
        b.inv_mass, b.inv_inertia = rb.inv_mass, rb.inv_inertia
        b.sleeping, b.rest_s = false, 0
        rb.kinematic = false
    }
    for index, k in r.joints {
        j := &r.world.angular_joints[index]
        if r.bones[r.joint_def[k]].kinematic { j.motor_rate = 0; continue }
        j.motor_rate = rate
        j.motor_torque = torque_per_kg * max(r.defs[r.joint_def[k]].mass, 0.1)
    }
    b := &r.world.bodies[r.bones[bone].body]
    b.vel += impulse * b.inv_mass
    r.react_t, r.react_hold, r.react_fade = 0, max(hold_s, 0), max(fade_s, 0.01)
    r.motor_rate = rate
    for &rb in r.bones { rb.weight = rb.kinematic ? 0 : 1 }
}

@(private)
rag_make_kinematic :: proc(r: ^R3D_Ragdoll, rb: ^R3D_Ragdoll_Bone) {
    b := &r.world.bodies[rb.body]
    b.inv_mass, b.inv_inertia = 0, {}
    rb.kinematic, rb.weight = true, 0
}

// ---------------------------------------------------------------------------
// Per frame
// ---------------------------------------------------------------------------

// Before r3d_bodies_step: kinematic bones take the animated pose (with its
// velocity, so physical neighbours and other bodies feel the motion), motor
// targets become the animated relative rotations, and the balance drive pulls
// the root toward the animated root.
r3d_ragdoll_drive :: proc(r: ^R3D_Ragdoll, global: []linalg.Matrix4f32, dt: f32) {
    if !r.active { return }
    anim_q := make([]R3D_Quat, len(r.bones), context.temp_allocator)
    for &rb, i in r.bones {
        if rb.body < 0 || r.defs[i].node < 0 || r.defs[i].node >= len(global) { continue }
        node := rag_matrix_trs(global[r.defs[i].node])
        q := r3d_quat_normalize(r3d_quat_mul(node.r, r3d_quat_conj(rb.node_r)))
        pos := node.t - r3d_quat_rotate(q, rb.node_t)
        anim_q[i] = q
        b := &r.world.bodies[rb.body]
        v, w: [3]f32
        if rb.have_anim { v, w = rag_frame_velocity(rb.anim_pos, rb.anim_rot, pos, q, dt) }
        if rb.kinematic {
            b.pos, b.rot, b.vel, b.ang_vel = pos, q, v, w
            b.sleeping, b.disabled, b.rest_s = false, false, 0
        } else if r.partial {
            b.sleeping, b.rest_s = false, 0 // the reacting limb follows its moving parent
        }
        if !rb.kinematic && i == 0 && r.balance > 0 && !r.partial {
            // balance: a PD force on the root sized to the whole body (it
            // carries the weight of everything hanging on it) toward the
            // animated root, and its rotation toward the animated one
            k := clamp(r.balance, 0, 1)
            total, spin: f32 // whole-body mass, and its inertia about the root (point masses)
            for &o in r.bones {
                if o.body < 0 || o.inv_mass <= 0 { continue }
                ob := &r.world.bodies[o.body]
                total += 1 / o.inv_mass
                spin += linalg.length2(ob.pos - b.pos) / o.inv_mass
            }
            acc := -r.world.gravity + (pos - b.pos) * 80 + (v - b.vel) * 18
            b.vel += acc * (k * dt * total * b.inv_mass)
            dq := r3d_quat_normalize(r3d_quat_mul(q, r3d_quat_conj(rag_body_rot(b))))
            if dq.w < 0 { dq = {-dq.x, -dq.y, -dq.z, -dq.w} }
            sn := linalg.length(dq.xyz)
            err: [3]f32
            if sn > 1e-6 { err = dq.xyz / sn * (2 * math.atan2(sn, dq.w)) }
            own := 3 / max(b.inv_inertia.x + b.inv_inertia.y + b.inv_inertia.z, 1e-6) // the root's own inertia, averaged
            alpha := err * 80 + (w - b.ang_vel) * 18
            b.ang_vel += alpha * (k * dt * (spin + own) / own)
            b.sleeping, b.rest_s = false, 0
        }
        rb.anim_pos, rb.anim_rot, rb.have_anim = pos, q, true
    }
    if r.motor_rate > 0 {
        for index, k in r.joints {
            j := &r.world.angular_joints[index]
            if j.motor_rate <= 0 { continue }
            ci := r.joint_def[k]
            pi := r.defs[ci].parent
            if anim_q[ci] == {} || anim_q[pi] == {} { continue }
            j.motor_target = r3d_quat_normalize(r3d_quat_mul(r3d_quat_conj(anim_q[pi]), anim_q[ci]))
            if !r.partial { // a powered body stays awake while it is trying
                r.world.bodies[j.b].sleeping, r.world.bodies[j.b].rest_s = false, 0
            }
        }
    }
}

// After r3d_bodies_step: advances age, closes activation slack and fades a hit
// reaction (switching the ragdoll off when it is over). Returns the weight to
// pass to r3d_ragdoll_apply: the blend-in for a full ragdoll, 1 while a
// reaction plays (its bones carry their own fade), 0 when inactive.
r3d_ragdoll_update :: proc(r: ^R3D_Ragdoll, dt: f32) -> f32 {
    if !r.active { return 0 }
    r.age += dt
    rag_close_slack(r)
    if r.partial {
        r.react_t += dt
        f := clamp((r.react_t - r.react_hold) / r.react_fade, 0, 1)
        w := 1 - f * f * (3 - 2 * f)
        for &rb in r.bones { if !rb.kinematic { rb.weight = w } }
        // the motors tighten as the limb comes back under control
        for index, k in r.joints {
            j := &r.world.angular_joints[index]
            if !r.bones[r.joint_def[k]].kinematic { j.motor_rate = r.motor_rate + 24 * f }
        }
        if r.react_t >= r.react_hold + r.react_fade { r3d_ragdoll_deactivate(r); return 0 }
        return 1
    }
    rag_settle_assist(r, dt)
    if r.blend_s > 0 {
        f := clamp(r.age / r.blend_s, 0, 1)
        return f * f * (3 - 2 * f)
    }
    return 1
}

// Angles of joint k (index into r.joints) in the current body poses: the cone
// angle and the signed twist (ball) or bend (hinge) in radians, measured in
// the same frames as the limits.
r3d_ragdoll_joint_angles :: proc(r: ^R3D_Ragdoll, k: int) -> (cone, twist: f32) {
    if k < 0 || k >= len(r.joints) { return }
    j := &r.world.angular_joints[r.joints[k]]
    return rag_joint_angles(j, rag_body_rot(&r.world.bodies[j.a]), rag_body_rot(&r.world.bodies[j.b]))
}

// A limp body whose limbs rest at their limits on the ground keeps a few
// bodies trembling at millimetres (limit rows, contacts and the push-out
// trading small corrections), never quite under the sleep speed. Once every
// body has stayed nearly still for R3D_RAGDOLL_CALM_S the island is put to
// sleep; a touch wakes it as usual. Powered bodies are left alone.
R3D_RAGDOLL_CALM_S :: f32(0.8)

@(private)
rag_settle_assist :: proc(r: ^R3D_Ragdoll, dt: f32) {
    if r.partial || r.motor_rate > 0 || r.balance > 0 { r.calm_s = 0; return }
    calm, asleep := true, true
    for rb in r.bones {
        if rb.body < 0 { continue }
        b := &r.world.bodies[rb.body]
        if b.sleeping { continue }
        asleep = false
        if linalg.length(b.vel) > 0.35 || linalg.length(b.ang_vel) > 2.0 { calm = false; break }
    }
    if asleep { r.calm_s = 0; return }
    r.calm_s = calm ? r.calm_s + dt : 0
    if r.calm_s < R3D_RAGDOLL_CALM_S { return }
    for rb in r.bones {
        if rb.body < 0 { continue }
        b := &r.world.bodies[rb.body]
        b.sleeping, b.vel, b.ang_vel = true, {}, {}
    }
    r.calm_s = 0
}

// Is a hit reaction (partial ragdoll) playing?
r3d_ragdoll_reacting :: proc(r: ^R3D_Ragdoll) -> bool { return r.active && r.partial }

// Gear on `node` rides on `carrier` (skeleton node indices) while physical.
r3d_ragdoll_follow :: proc(r: ^R3D_Ragdoll, node, carrier: int) {
    for &f in r.follow { if f.node == node { f.carrier = carrier; return } }
    append(&r.follow, R3D_Ragdoll_Follow{node, carrier})
}

// Where a full ragdoll lies: the root bone's position, whether the front of
// the body faces up (front_local is the character's forward in the root
// node's frame, e.g. +Z for a glTF character) and the heading (radians about
// +Y, atan2(x, z)) of the feet-to-head direction on the ground.
r3d_ragdoll_lying :: proc(r: ^R3D_Ragdoll, front_local: [3]f32 = {0, 0, 1}, up_local: [3]f32 = {0, 1, 0}) -> (pelvis: [3]f32, face_up: bool, heading: f32) {
    if len(r.bones) == 0 || r.bones[0].body < 0 { return }
    m := r3d_ragdoll_node_matrix(r, 0)
    x := rag_matrix_trs(m)
    pelvis = x.t
    face_up = r3d_quat_rotate(x.r, front_local).y > 0
    up := r3d_quat_rotate(x.r, up_local)
    heading = math.atan2(up.x, up.z)
    return
}

// ---------------------------------------------------------------------------
// Bone definitions by joint name
// ---------------------------------------------------------------------------

R3D_Ragdoll_Named_Bone :: struct {
    node, end, parent: string, // end "" = a nub; parent "" = the root bone
    radius, mass:      f32,
    shape:             R3D_Body_Shape,
    joint:             R3D_Ragdoll_Joint_Kind,
    cone_deg, twist_deg: f32,
    hinge_min_deg, hinge_max_deg: f32,
    bend:              [3]f32,
    nub:               f32,
}

// Resolve named bones against a skeleton. radius_scale and mass_scale size a
// whole table (a larger character, armour). Returns the first missing name.
r3d_ragdoll_defs_from_names :: proc(s: ^R3D_Skeleton, named: []R3D_Ragdoll_Named_Bone, out: ^[dynamic]R3D_Ragdoll_Bone_Def,
                                    radius_scale: f32 = 1, mass_scale: f32 = 1) -> (ok: bool, missing: string) {
    for nb in named {
        node := r3d_skeleton_find(s, nb.node)
        if node < 0 { return false, nb.node }
        end := -1
        if nb.end != "" {
            end = r3d_skeleton_find(s, nb.end)
            if end < 0 { return false, nb.end }
        }
        parent := -1
        if nb.parent != "" {
            for d, i in out { if d.node == r3d_skeleton_find(s, nb.parent) { parent = i } }
            if parent < 0 { return false, nb.parent }
        }
        append(out, R3D_Ragdoll_Bone_Def{node = node, end = end, parent = parent, radius = nb.radius * radius_scale,
            mass = nb.mass * mass_scale, shape = nb.shape, joint = nb.joint, cone_deg = nb.cone_deg, twist_deg = nb.twist_deg,
            hinge_min_deg = nb.hinge_min_deg, hinge_max_deg = nb.hinge_max_deg, bend = nb.bend, nub = nb.nub})
    }
    return true, ""
}

// A 15-bone biped for skeletons with the common humanoid joint names (Hips,
// Abdomen, Chest, Head, UpperArm/LowerArm/Wrist, UpperLeg/LowerLeg/Foot with
// .L / .R, Middle1 and Toe as segment ends): pelvis, belly, chest, head,
// upper arms, forearms, hands, thighs, shins and feet; 75 kg, radii for a
// 1.75 m figure. Knees and elbows are hinges that bend one way; limits are
// meant to be measured from the bind pose (limits_from_init) with the
// character facing +Z (glTF): shins flex backward, forearms forward.
R3D_RAGDOLL_BIPED_NAMED := [15]R3D_Ragdoll_Named_Bone{
    {node = "Hips", end = "Abdomen", radius = 0.13, mass = 11, shape = .Capsule},
    {node = "Abdomen", end = "Chest", parent = "Hips", radius = 0.12, mass = 10, cone_deg = 40, twist_deg = 25},
    {node = "Chest", end = "Neck", parent = "Abdomen", radius = 0.145, mass = 14, cone_deg = 30, twist_deg = 25},
    {node = "Head", end = "", parent = "Chest", radius = 0.11, mass = 5, shape = .Sphere, cone_deg = 50, twist_deg = 60},
    {node = "UpperArm.L", end = "LowerArm.L", parent = "Chest", radius = 0.05, mass = 2.2, cone_deg = 110, twist_deg = 80},
    {node = "LowerArm.L", end = "Wrist.L", parent = "UpperArm.L", radius = 0.042, mass = 1.4, joint = .Hinge, cone_deg = 30, hinge_min_deg = -2, hinge_max_deg = 150, bend = {0, 0, 1}},
    {node = "Wrist.L", end = "Middle1.L", parent = "LowerArm.L", radius = 0.035, mass = 0.5, cone_deg = 70, twist_deg = 40},
    {node = "UpperArm.R", end = "LowerArm.R", parent = "Chest", radius = 0.05, mass = 2.2, cone_deg = 110, twist_deg = 80},
    {node = "LowerArm.R", end = "Wrist.R", parent = "UpperArm.R", radius = 0.042, mass = 1.4, joint = .Hinge, cone_deg = 30, hinge_min_deg = -2, hinge_max_deg = 150, bend = {0, 0, 1}},
    {node = "Wrist.R", end = "Middle1.R", parent = "LowerArm.R", radius = 0.035, mass = 0.5, cone_deg = 70, twist_deg = 40},
    {node = "UpperLeg.L", end = "LowerLeg.L", parent = "Hips", radius = 0.075, mass = 8, cone_deg = 85, twist_deg = 40},
    {node = "LowerLeg.L", end = "Foot.L", parent = "UpperLeg.L", radius = 0.055, mass = 3.6, joint = .Hinge, cone_deg = 12, hinge_min_deg = -6, hinge_max_deg = 145, bend = {0, 0, -1}},
    {node = "UpperLeg.R", end = "LowerLeg.R", parent = "Hips", radius = 0.075, mass = 8, cone_deg = 85, twist_deg = 40},
    {node = "LowerLeg.R", end = "Foot.R", parent = "UpperLeg.R", radius = 0.055, mass = 3.6, joint = .Hinge, cone_deg = 12, hinge_min_deg = -6, hinge_max_deg = 145, bend = {0, 0, -1}},
    // feet last so the table stays valid when a skeleton has no Toe (drop them)
    {node = "Foot.L", end = "Toe.L", parent = "LowerLeg.L", radius = 0.045, mass = 1.1, cone_deg = 50, twist_deg = 30},
}

R3D_RAGDOLL_BIPED_FOOT_R := R3D_Ragdoll_Named_Bone{node = "Foot.R", end = "Toe.R", parent = "LowerLeg.R", radius = 0.045, mass = 1.1, cone_deg = 50, twist_deg = 30}

// Plate armour on the biped: each body part's share of a harness (cuirass,
// helm, pauldrons, cuisses, greaves, sabatons). armour_kg is the whole harness
// (about 25 kg for full plate); radii grow by the plate's stand-off.
R3D_Ragdoll_Armour :: struct { kg, standoff_m: f32 }

@(private)
RAG_ARMOUR_SHARE := [16]f32{0.10, 0.10, 0.20, 0.11, 0.05, 0.035, 0.015, 0.05, 0.035, 0.015, 0.08, 0.045, 0.08, 0.045, 0.02, 0.02}

// The biped (with both feet) resolved against s, scaled from 1.75 m to
// height_m, with optional armour. Returns the first missing joint name.
r3d_ragdoll_biped_defs :: proc(s: ^R3D_Skeleton, out: ^[dynamic]R3D_Ragdoll_Bone_Def, height_m: f32 = 1.75, armour: R3D_Ragdoll_Armour = {}) -> (ok: bool, missing: string) {
    named: [16]R3D_Ragdoll_Named_Bone
    copy(named[:15], R3D_RAGDOLL_BIPED_NAMED[:])
    named[15] = R3D_RAGDOLL_BIPED_FOOT_R
    k := height_m / 1.75
    for &nb, i in named {
        nb.radius = nb.radius * k + armour.standoff_m * (nb.shape == .Sphere ? 1.2 : 1)
        nb.mass = nb.mass * k * k * k + armour.kg * RAG_ARMOUR_SHARE[i]
    }
    return r3d_ragdoll_defs_from_names(s, named[:], out)
}
