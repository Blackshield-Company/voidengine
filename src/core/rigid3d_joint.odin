package voidengine

// ============================================================================
// rigid3d_joint: general joints between rigid bodies (doors, seesaws,
// pistons, welded parts, chains of balls), in the same R3D_Body_World and the
// same solver passes as the contacts.
//
//   door  := ve.r3d_body_joint_hinge(&bw, panel, -1, hinge_point, {0, 1, 0}, lower = 0, upper = 1.6)
//   ve.r3d_body_joint_motor(&bw, door, speed = 1.2, max_force = 80) // rad/s, N m
//   lift  := ve.r3d_body_joint_slider(&bw, platform, -1, at, {0, 1, 0}, lower = 0, upper = 2)
//   weld  := ve.r3d_body_joint_weld(&bw, a, b, at)
//   swing := ve.r3d_body_joint_ball(&bw, a, b, at, axis, cone = 0.6)
//
// b = -1 joins a body to the world. Rows, each solved as a sequential impulse
// with a Baumgarte bias (0.2 of the error per step) in every solver pass:
//   point (ball, hinge, weld): the two anchors meet (3x3 block)
//   hinge: two angular rows keep the axes aligned; the angle about the axis
//     (measured like the ragdoll hinge: the reference perpendiculars of both
//     bodies, signed about A's axis) has a lower / upper limit with
//     accumulated one-sided impulses, and a motor row (target relative speed,
//     impulse clamped by max_force * dt)
//   slider: two linear rows across the axis, three angular rows that keep the
//     rest orientation, a limit and a motor along the axis
//   weld: the point and three angular rows
//   ball: the point and an optional cone (the angle between the two axes)
// After integration the anchors are pulled together by inverse mass (as the
// ragdoll sockets are), so long chains and heavy doors do not drift apart.
// Jointed bodies sleep together; a running motor keeps them awake.
// Limits: lower > upper means none. Deterministic (joint order).
// ============================================================================

import "core:math"
import "core:math/linalg"

R3D_Joint_Kind :: enum u8 { Ball, Hinge, Slider, Weld }

R3D_Body_Joint :: struct {
    kind:             R3D_Joint_Kind,
    a, b:             int,    // b = -1: the world
    local_a, local_b: [3]f32, // anchor in each body's frame (b = -1: a world point)
    axis_a, axis_b:   [3]f32, // the joint axis in each frame
    ref_a, ref_b:     [3]f32, // a perpendicular in each frame: angle 0 where they line up
    rest:             R3D_Quat, // conj(qa) * qb when made (slider, weld)
    lower, upper:     f32,    // hinge: radians, slider: metres; lower > upper = no limit
    cone:             f32,    // ball: half angle of the cone (0 = free)
    motor:            bool,
    motor_speed:      f32,    // rad/s or m/s (A relative to B, about / along the axis)
    motor_max:        f32,    // N m or N
    disabled:         bool,
    angle, offset:    f32,    // read back: hinge angle / slider offset at the start of the last step
    // solver state (one step)
    j_lower, j_upper, j_motor, j_cone: f32,
}

@(private = "file")
jrot :: proc(b: ^R3D_Body) -> R3D_Quat { return b == nil || b.rot == {} ? R3D_QUAT_IDENTITY : r3d_quat_normalize(b.rot) }

@(private = "file")
jinv_mass :: proc(b: ^R3D_Body) -> f32 { return b == nil || b.sleeping ? 0 : b.inv_mass }

@(private = "file")
jinv_inertia :: proc(b: ^R3D_Body) -> matrix[3, 3]f32 {
    if jinv_mass(b) == 0 { return {} }
    R := quat_to_mat3(jrot(b))
    d := b.inv_inertia
    return R * matrix[3, 3]f32{d.x, 0, 0, 0, d.y, 0, 0, 0, d.z} * linalg.transpose(R)
}

@(private = "file")
any_perp :: proc(n: [3]f32) -> [3]f32 {
    return linalg.normalize(abs(n.x) < 0.6 ? linalg.cross(n, [3]f32{1, 0, 0}) : linalg.cross(n, [3]f32{0, 1, 0}))
}

@(private = "file")
skew :: proc(v: [3]f32) -> matrix[3, 3]f32 { return matrix[3, 3]f32{0, -v.z, v.y, v.z, 0, -v.x, -v.y, v.x, 0} }

// A joint of any kind at a world anchor with a world axis.
r3d_body_joint_add :: proc(bw: ^R3D_Body_World, kind: R3D_Joint_Kind, a, b: int, anchor, axis: [3]f32) -> int {
    A := &bw.bodies[a]
    B: ^R3D_Body = b >= 0 ? &bw.bodies[b] : nil
    qa, qb := jrot(A), jrot(B)
    ax := linalg.normalize0(axis)
    if ax == {} { ax = {0, 1, 0} }
    ref := any_perp(ax)
    j := R3D_Body_Joint{kind = kind, a = a, b = b, lower = 1, upper = -1}
    j.local_a = r3d_quat_rotate(r3d_quat_conj(qa), anchor - A.pos)
    j.axis_a = r3d_quat_rotate(r3d_quat_conj(qa), ax)
    j.ref_a = r3d_quat_rotate(r3d_quat_conj(qa), ref)
    if B != nil {
        j.local_b = r3d_quat_rotate(r3d_quat_conj(qb), anchor - B.pos)
        j.axis_b = r3d_quat_rotate(r3d_quat_conj(qb), ax)
        j.ref_b = r3d_quat_rotate(r3d_quat_conj(qb), ref)
    } else {
        j.local_b, j.axis_b, j.ref_b = anchor, ax, ref
    }
    j.rest = r3d_quat_normalize(r3d_quat_mul(r3d_quat_conj(qa), qb))
    append(&bw.body_joints, j)
    return len(bw.body_joints) - 1
}

// A hinge about axis through anchor; the angle starts at 0 (limits in radians).
r3d_body_joint_hinge :: proc(bw: ^R3D_Body_World, a, b: int, anchor, axis: [3]f32, lower: f32 = 1, upper: f32 = -1) -> int {
    j := r3d_body_joint_add(bw, .Hinge, a, b, anchor, axis)
    bw.body_joints[j].lower, bw.body_joints[j].upper = lower, upper
    return j
}

// A slider (prismatic) along axis; the offset starts at 0 (limits in metres).
r3d_body_joint_slider :: proc(bw: ^R3D_Body_World, a, b: int, anchor, axis: [3]f32, lower: f32 = 1, upper: f32 = -1) -> int {
    j := r3d_body_joint_add(bw, .Slider, a, b, anchor, axis)
    bw.body_joints[j].lower, bw.body_joints[j].upper = lower, upper
    return j
}

// Weld two bodies (or a body to the world) in their current relative pose.
r3d_body_joint_weld :: proc(bw: ^R3D_Body_World, a, b: int, anchor: [3]f32) -> int {
    return r3d_body_joint_add(bw, .Weld, a, b, anchor, {0, 1, 0})
}

// A ball joint; cone > 0 limits the angle between the bodies' copies of axis.
r3d_body_joint_ball :: proc(bw: ^R3D_Body_World, a, b: int, anchor: [3]f32, axis: [3]f32 = {0, 1, 0}, cone: f32 = 0) -> int {
    j := r3d_body_joint_add(bw, .Ball, a, b, anchor, axis)
    bw.body_joints[j].cone = cone
    return j
}

// Drive a hinge (rad/s, max N m) or a slider (m/s, max N); max_force 0 turns it off.
r3d_body_joint_motor :: proc(bw: ^R3D_Body_World, j: int, speed, max_force: f32) {
    J := &bw.body_joints[j]
    J.motor, J.motor_speed, J.motor_max = max_force > 0, speed, max_force
    r3d_body_wake(&bw.bodies[J.a])
    if J.b >= 0 { r3d_body_wake(&bw.bodies[J.b]) }
}

// Live hinge angle (radians) and slider offset (m) of body A relative to B
// (the world when b = -1), about / along the axis; 0 where the joint was made.
r3d_body_joint_angle :: proc(bw: ^R3D_Body_World, j: int) -> f32 {
    J := &bw.body_joints[j]
    A := &bw.bodies[J.a]
    B: ^R3D_Body = J.b >= 0 ? &bw.bodies[J.b] : nil
    qa, qb := jrot(A), jrot(B)
    ax := r3d_quat_rotate(qa, J.axis_a)
    ra, rb := r3d_quat_rotate(qa, J.ref_a), r3d_quat_rotate(qb, J.ref_b)
    return math.atan2(linalg.dot(linalg.cross(rb, ra), ax), linalg.dot(ra, rb))
}

r3d_body_joint_offset :: proc(bw: ^R3D_Body_World, j: int) -> f32 {
    J := &bw.body_joints[j]
    pa, pb, _, _ := joint_anchors(bw, J)
    return linalg.dot(pa - pb, r3d_quat_rotate(jrot(&bw.bodies[J.a]), J.axis_a))
}

// The anchors in world space and their arms from each body's centre.
@(private = "file")
joint_anchors :: proc(bw: ^R3D_Body_World, j: ^R3D_Body_Joint) -> (pa, pb, ra, rb: [3]f32) {
    A := &bw.bodies[j.a]
    ra = r3d_quat_rotate(jrot(A), j.local_a)
    pa = A.pos + ra
    if j.b >= 0 {
        B := &bw.bodies[j.b]
        rb = r3d_quat_rotate(jrot(B), j.local_b)
        pb = B.pos + rb
    } else {
        pb = j.local_b
    }
    return
}

body_joints_wake :: proc(bw: ^R3D_Body_World) {
    for &j in bw.body_joints {
        if j.disabled { continue }
        A := &bw.bodies[j.a]
        if j.motor && j.motor_speed != 0 { r3d_body_wake(A); if j.b >= 0 { r3d_body_wake(&bw.bodies[j.b]) } }
        if j.b < 0 { continue }
        B := &bw.bodies[j.b]
        if A.sleeping != B.sleeping && A.inv_mass > 0 && B.inv_mass > 0 { r3d_body_wake(A); r3d_body_wake(B) }
    }
}

// Is b in a joint whose motor is running?
body_joint_motor_on :: proc(bw: ^R3D_Body_World, b: ^R3D_Body) -> bool {
    for &j in bw.body_joints {
        if j.disabled || !j.motor || j.motor_speed == 0 { continue }
        if &bw.bodies[j.a] == b || (j.b >= 0 && &bw.bodies[j.b] == b) { return true }
    }
    return false
}

body_joints_prepare :: proc(bw: ^R3D_Body_World, dt: f32) {
    for &j, i in bw.body_joints {
        j.j_lower, j.j_upper, j.j_motor, j.j_cone = 0, 0, 0, 0
        if j.kind == .Hinge { j.angle = r3d_body_joint_angle(bw, i) }
        if j.kind == .Slider { j.offset = r3d_body_joint_offset(bw, i) }
    }
}

JOINT_BETA :: f32(0.2)

// impulse along n at the arms (B gets +n * lambda)
@(private = "file")
lin_apply :: proc(A, B: ^R3D_Body, Ia, Ib: matrix[3, 3]f32, ra, rb, P: [3]f32) {
    if jinv_mass(A) > 0 { A.vel -= P * A.inv_mass; A.ang_vel -= Ia * linalg.cross(ra, P) }
    if B != nil && jinv_mass(B) > 0 { B.vel += P * B.inv_mass; B.ang_vel += Ib * linalg.cross(rb, P) }
}

@(private = "file")
ang_apply :: proc(A, B: ^R3D_Body, Ia, Ib: matrix[3, 3]f32, L: [3]f32) {
    if jinv_mass(A) > 0 { A.ang_vel -= Ia * L }
    if B != nil && jinv_mass(B) > 0 { B.ang_vel += Ib * L }
}

@(private = "file")
rel_vel :: proc(A, B: ^R3D_Body, ra, rb: [3]f32) -> [3]f32 {
    va := A.vel + linalg.cross(A.ang_vel, ra)
    vb: [3]f32
    if B != nil { vb = B.vel + linalg.cross(B.ang_vel, rb) }
    return vb - va
}

@(private = "file")
rel_w :: proc(A, B: ^R3D_Body) -> [3]f32 { return (B != nil ? B.ang_vel : {}) - A.ang_vel }

@(private = "file")
lin_k :: proc(A, B: ^R3D_Body, Ia, Ib: matrix[3, 3]f32, ra, rb, n: [3]f32) -> f32 {
    k := jinv_mass(A) + jinv_mass(B)
    k += linalg.dot(linalg.cross(Ia * linalg.cross(ra, n), ra), n)
    k += linalg.dot(linalg.cross(Ib * linalg.cross(rb, n), rb), n)
    return k
}

@(private = "file")
inv3 :: proc(m: matrix[3, 3]f32) -> (r: matrix[3, 3]f32, ok: bool) {
    d := linalg.determinant(m)
    if abs(d) < 1e-12 { return {}, false }
    return linalg.inverse(m), true
}

// One sequential-impulse pass over every joint.
body_joints_solve :: proc(bw: ^R3D_Body_World, dt: f32) {
    idt := 1 / max(dt, 1e-6)
    for &j in bw.body_joints {
        if j.disabled { continue }
        A := &bw.bodies[j.a]
        B: ^R3D_Body = j.b >= 0 ? &bw.bodies[j.b] : nil
        if A.disabled || (B != nil && B.disabled) { continue }
        if jinv_mass(A) == 0 && jinv_mass(B) == 0 { continue }
        Ia, Ib := jinv_inertia(A), jinv_inertia(B)
        qa, qb := jrot(A), jrot(B)
        pa, pb, ra, rb := joint_anchors(bw, &j)
        axis := r3d_quat_rotate(qa, j.axis_a)
        has_limit := j.lower <= j.upper
        // ---- linear
        if j.kind == .Slider {
            ra2 := pb - A.pos // the point of A under B's anchor
            err := pb - pa
            p1 := any_perp(axis)
            p2 := linalg.cross(axis, p1)
            for n in ([2][3]f32{p1, p2}) {
                k := lin_k(A, B, Ia, Ib, ra2, rb, n)
                if k <= 1e-9 { continue }
                lam := -(linalg.dot(rel_vel(A, B, ra2, rb), n) + JOINT_BETA * linalg.dot(err, n) * idt) / k
                lin_apply(A, B, Ia, Ib, ra2, rb, n * lam)
            }
            ua := -axis // rows on A relative to B
            off := linalg.dot(err, ua)
            k := lin_k(A, B, Ia, Ib, ra2, rb, ua)
            if k > 1e-9 {
                if j.motor {
                    lam := (j.motor_speed - linalg.dot(rel_vel(A, B, ra2, rb), ua)) / k
                    lim := j.motor_max * dt
                    nj := clamp(j.j_motor + lam, -lim, lim)
                    lam, j.j_motor = nj - j.j_motor, nj
                    lin_apply(A, B, Ia, Ib, ra2, rb, ua * lam)
                }
                if has_limit {
                    limit_rows(&j, off, 0, k, idt, proc(A, B: ^R3D_Body, Ia, Ib: matrix[3, 3]f32, ra, rb, axis: [3]f32, lam: f32) {
                        lin_apply(A, B, Ia, Ib, ra, rb, axis * lam)
                    }, A, B, Ia, Ib, ra2, rb, ua, proc(A, B: ^R3D_Body, ra, rb, axis: [3]f32) -> f32 { return linalg.dot(rel_vel(A, B, ra, rb), axis) })
                }
            }
        } else {
            err := pb - pa
            K := (jinv_mass(A) + jinv_mass(B)) * matrix[3, 3]f32{1, 0, 0, 0, 1, 0, 0, 0, 1}
            sa, sb := skew(ra), skew(rb)
            K -= sa * Ia * sa
            K -= sb * Ib * sb
            if Kinv, ok := inv3(K); ok {
                P := Kinv * (-(rel_vel(A, B, ra, rb)) - err * (JOINT_BETA * idt))
                lin_apply(A, B, Ia, Ib, ra, rb, P)
            }
        }
        // ---- angular
        Iw := Ia + Ib
        switch j.kind {
        case .Ball:
            if j.cone > 0 {
                wa := axis
                wb := r3d_quat_rotate(qb, j.axis_b)
                ang := math.acos(clamp(linalg.dot(wa, wb), -1, 1))
                c := ang - j.cone
                if c > -0.05 {
                    n := linalg.normalize0(linalg.cross(wa, wb))
                    k := linalg.dot(n, Iw * n)
                    if n != {} && k > 1e-9 {
                        bias := c > 0 ? JOINT_BETA * c * idt : c * idt
                        lam := -(linalg.dot(rel_w(A, B), n) + bias) / k
                        nj := min(j.j_cone + lam, 0)
                        lam, j.j_cone = nj - j.j_cone, nj
                        ang_apply(A, B, Ia, Ib, n * lam)
                    }
                }
            }
        case .Hinge:
            wb := r3d_quat_rotate(qb, j.axis_b)
            e := linalg.cross(axis, wb)
            p1 := any_perp(axis)
            p2 := linalg.cross(axis, p1)
            for n in ([2][3]f32{p1, p2}) {
                k := linalg.dot(n, Iw * n)
                if k <= 1e-9 { continue }
                lam := -(linalg.dot(rel_w(A, B), n) + JOINT_BETA * linalg.dot(e, n) * idt) / k
                ang_apply(A, B, Ia, Ib, n * lam)
            }
            k := linalg.dot(axis, Iw * axis)
            ua := -axis // rows on A relative to B
            if k > 1e-9 {
                if j.motor {
                    lam := (j.motor_speed - linalg.dot(rel_w(A, B), ua)) / k
                    lim := j.motor_max * dt
                    nj := clamp(j.j_motor + lam, -lim, lim)
                    lam, j.j_motor = nj - j.j_motor, nj
                    ang_apply(A, B, Ia, Ib, ua * lam)
                }
                if has_limit {
                    ra_ := r3d_quat_rotate(qa, j.ref_a)
                    rb_ := r3d_quat_rotate(qb, j.ref_b)
                    ang := math.atan2(linalg.dot(linalg.cross(rb_, ra_), axis), linalg.dot(ra_, rb_))
                    limit_rows(&j, ang, 0, k, idt, proc(A, B: ^R3D_Body, Ia, Ib: matrix[3, 3]f32, ra, rb, axis: [3]f32, lam: f32) {
                        ang_apply(A, B, Ia, Ib, axis * lam)
                    }, A, B, Ia, Ib, ra, rb, ua, proc(A, B: ^R3D_Body, ra, rb, axis: [3]f32) -> f32 { return linalg.dot(rel_w(A, B), axis) })
                }
            }
        case .Slider, .Weld:
            rel := r3d_quat_mul(r3d_quat_conj(qa), qb)
            eq := r3d_quat_mul(rel, r3d_quat_conj(j.rest))
            s: f32 = eq.w < 0 ? -1 : 1
            e := r3d_quat_rotate(qa, [3]f32{eq.x, eq.y, eq.z} * (2 * s))
            if Kinv, ok := inv3(Iw); ok {
                L := Kinv * (-rel_w(A, B) - e * (JOINT_BETA * idt))
                ang_apply(A, B, Ia, Ib, L)
            }
        }
    }
}

// Lower / upper limit rows (speculative: a gap may close within the step, no
// further; a violation is pushed back by the Baumgarte share).
@(private = "file")
limit_rows :: proc(j: ^R3D_Body_Joint, value, rate, k, idt: f32,
                   apply: proc(A, B: ^R3D_Body, Ia, Ib: matrix[3, 3]f32, ra, rb, axis: [3]f32, lam: f32),
                   A, B: ^R3D_Body, Ia, Ib: matrix[3, 3]f32, ra, rb, axis: [3]f32,
                   measure: proc(A, B: ^R3D_Body, ra, rb, axis: [3]f32) -> f32) {
    c := value - j.lower // >= 0 allowed
    if c < 0.1 {
        bias := c < 0 ? JOINT_BETA * c * idt : c * idt
        lam := -(measure(A, B, ra, rb, axis) + bias) / k
        nj := max(j.j_lower + lam, 0)
        lam, j.j_lower = nj - j.j_lower, nj
        apply(A, B, Ia, Ib, ra, rb, axis, lam)
    }
    c = j.upper - value // >= 0 allowed
    if c < 0.1 {
        bias := c < 0 ? JOINT_BETA * c * idt : c * idt
        lam := (bias - measure(A, B, ra, rb, axis)) / k // rate <= bias: only a negative impulse
        nj := min(j.j_upper + lam, 0)
        lam, j.j_upper = nj - j.j_upper, nj
        apply(A, B, Ia, Ib, ra, rb, axis, lam)
    }
    _ = rate
}

// After integration: pull the anchors together by inverse mass.
body_joints_project :: proc(bw: ^R3D_Body_World) {
    for &j in bw.body_joints {
        if j.disabled || j.kind == .Slider { continue }
        A := &bw.bodies[j.a]
        B: ^R3D_Body = j.b >= 0 ? &bw.bodies[j.b] : nil
        ma, mb := jinv_mass(A), jinv_mass(B)
        if ma + mb <= 0 { continue }
        pa, pb, _, _ := joint_anchors(bw, &j)
        err := pb - pa
        A.pos += err * (ma / (ma + mb)) * 0.8
        if B != nil { B.pos -= err * (mb / (ma + mb)) * 0.8 }
    }
}
