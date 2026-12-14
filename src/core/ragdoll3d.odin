package voidengine

// ============================================================================
// ragdoll3d: skeleton-driven physical animation on rigid3d.
//
// A bone definition names a skeleton node and an end node. The builder fits a
// capsule (or a box) to that segment, joins it to its parent bone at the node,
// and adds a ball-and-socket cone + twist limit or a hinge to the same
// R3D_Body_World used for every other rigid body. No second physics world or
// integration loop is involved. A ragdoll owns no bodies: the game owns the
// world and can activate the same bones again on a later death.
//
//   r3d_ragdoll_init      add bones and angular joints, initially inactive
//   r3d_ragdoll_activate  copy the animated global pose and carry velocity
//   r3d_bodies_step       step every active ragdoll / prop together
//   r3d_ragdoll_apply     blend physical nodes over an animated local pose
//   r3d_ragdoll_deactivate / destroy
//
// Bodies in one ragdoll share a nonzero collision_group and do not collide
// with their neighbours; separate groups still collide, so piles work. Joint
// islands sleep together. Partial animation blending is available through the
// weight argument; inverse-kinematic get-up and active muscle control are not.
// ============================================================================

import "core:math"
import "core:math/linalg"

R3D_Angular_Joint :: struct {
    a, b: int,
    pivot_a, pivot_b: [3]f32, // the shared socket in each body's local space
    axis_a, axis_b:   [3]f32, // bone axis for a ball joint, hinge axis for a hinge
    rest:             R3D_Quat,
    cone, twist:      f32, // radians; hinge: cone 0, twist pi (free about its axis)
    hinge:            bool,
}

r3d_angular_joint_add :: proc(bw: ^R3D_Body_World, a, b: int, pa, pb, axis_a, axis_b: [3]f32, rest: R3D_Quat, cone, twist: f32, hinge := false) -> int {
    append(&bw.angular_joints, R3D_Angular_Joint{a = a, b = b, pivot_a = pa, pivot_b = pb,
        axis_a = axis_a, axis_b = axis_b, rest = r3d_quat_normalize(rest), cone = cone, twist = twist, hinge = hinge})
    return len(bw.angular_joints) - 1
}

@(private = "file")
rag_body_rot :: proc(b: ^R3D_Body) -> R3D_Quat { return b.rot == {} ? R3D_QUAT_IDENTITY : r3d_quat_normalize(b.rot) }

@(private = "file")
rag_inertia :: proc(b: ^R3D_Body, v: [3]f32) -> [3]f32 {
    if b == nil || b.inv_mass == 0 || b.sleeping { return {} }
    q := rag_body_rot(b)
    return r3d_quat_rotate(q, r3d_quat_rotate(r3d_quat_conj(q), v) * b.inv_inertia)
}

@(private = "file")
rag_point_velocity :: proc(b: ^R3D_Body, r: [3]f32) -> [3]f32 {
    return b == nil || b.sleeping ? {} : b.vel + linalg.cross(b.ang_vel, r)
}

@(private = "file")
rag_effective_mass :: proc(a, b: ^R3D_Body, ra, rb, n: [3]f32) -> f32 {
    k := (a.sleeping ? 0 : a.inv_mass) + (b.sleeping ? 0 : b.inv_mass)
    k += linalg.dot(linalg.cross(rag_inertia(a, linalg.cross(ra, n)), ra), n)
    k += linalg.dot(linalg.cross(rag_inertia(b, linalg.cross(rb, n)), rb), n)
    return k > 1e-8 ? 1 / k : 0
}

@(private = "file")
rag_apply_pair_impulse :: proc(a, b: ^R3D_Body, ra, rb, imp: [3]f32) {
    // imp is applied to b, -imp to a, at their respective sockets.
    if !b.sleeping {
        b.vel += imp * b.inv_mass
        b.ang_vel += rag_inertia(b, linalg.cross(rb, imp))
    }
    if !a.sleeping {
        a.vel -= imp * a.inv_mass
        a.ang_vel -= rag_inertia(a, linalg.cross(ra, imp))
    }
}

// Velocity solve of the shared point. Angular limits are projected after
// integration; at a violated limit its outward angular speed is removed.
solve_angular_joint_vel :: proc(bw: ^R3D_Body_World, j: R3D_Angular_Joint, dt: f32) {
    a, b := &bw.bodies[j.a], &bw.bodies[j.b]
    qa, qb := rag_body_rot(a), rag_body_rot(b)
    ra, rb := r3d_quat_rotate(qa, j.pivot_a), r3d_quat_rotate(qb, j.pivot_b)
    pa, pb := a.pos + ra, b.pos + rb
    err := pb - pa
    for axis in ([3][3]f32{{1, 0, 0}, {0, 1, 0}, {0, 0, 1}}) {
        rel := rag_point_velocity(b, rb) - rag_point_velocity(a, ra)
        target := -clamp(linalg.dot(err, axis) * 0.2 / max(dt, 1e-5), -2, 2)
        impulse := (target - linalg.dot(rel, axis)) * rag_effective_mass(a, b, ra, rb, axis)
        rag_apply_pair_impulse(a, b, ra, rb, axis * impulse)
    }
    // A little relative angular damping is stable and keeps long chains calm.
    relw := b.ang_vel - a.ang_vel
    rag_apply_pair_impulse(a, b, ra, rb, {}) // no linear component; keeps the hot path uniform
    b.ang_vel -= relw * min(b.inv_mass / max(a.inv_mass + b.inv_mass, 1e-6), 1) * 0.015
    a.ang_vel += relw * min(a.inv_mass / max(a.inv_mass + b.inv_mass, 1e-6), 1) * 0.015
}

@(private = "file")
rag_rotation_between :: proc(a, b: [3]f32) -> R3D_Quat {
    an, bn := linalg.normalize0(a), linalg.normalize0(b)
    d := linalg.dot(an, bn)
    if d > 0.99999 { return R3D_QUAT_IDENTITY }
    if d < -0.99999 {
        axis := linalg.cross(abs(an.x) < 0.8 ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0}, an)
        return r3d_quat_axis_angle(axis, math.PI)
    }
    axis := linalg.cross(an, bn)
    q := R3D_Quat{axis.x, axis.y, axis.z, 1 + d}
    return r3d_quat_normalize(q)
}

@(private = "file")
rag_wrap_angle :: proc(a: f32) -> f32 { return math.mod(a + 3 * math.PI, 2 * math.PI) - math.PI }

// Project socket positions and angular limits. Cone keeps the two joint axes
// within their angle; a hinge aligns those axes and permits a full turn about
// them. Twist is measured from the activation pose, not an absolute world pose.
project_angular_joint :: proc(bw: ^R3D_Body_World, j: R3D_Angular_Joint) {
    a, b := &bw.bodies[j.a], &bw.bodies[j.b]
    qa, qb := rag_body_rot(a), rag_body_rot(b)
    pa := a.pos + r3d_quat_rotate(qa, j.pivot_a)
    pb := b.pos + r3d_quat_rotate(qb, j.pivot_b)
    err := pb - pa
    inv := (a.sleeping ? 0 : a.inv_mass) + (b.sleeping ? 0 : b.inv_mass)
    if inv > 0 {
        if !a.sleeping { a.pos += err * (a.inv_mass / inv) }
        if !b.sleeping { b.pos -= err * (b.inv_mass / inv) }
    }
    qa = rag_body_rot(a)
    qb = rag_body_rot(b)
    wa := linalg.normalize0(r3d_quat_rotate(qa, j.axis_a))
    wb := linalg.normalize0(r3d_quat_rotate(qb, j.axis_b))
    dot := clamp(linalg.dot(wa, wb), -1, 1)
    angle := math.acos(dot)
    if angle > j.cone + 1e-5 && angle > 1e-5 {
        axis := linalg.normalize0(linalg.cross(wb, wa))
        excess := angle - j.cone
        if !b.sleeping && b.inv_mass > 0 {
            b.rot = r3d_quat_normalize(r3d_quat_mul(r3d_quat_axis_angle(axis, excess), qb))
            outward := linalg.dot(b.ang_vel - a.ang_vel, axis)
            if outward < 0 { b.ang_vel -= axis * outward }
        }
    }
    if j.hinge { return } // a full turn about the aligned hinge axis is allowed
    rel := r3d_quat_mul(r3d_quat_mul(r3d_quat_conj(qa), rag_body_rot(b)), r3d_quat_conj(j.rest))
    ax := linalg.normalize0(j.axis_a)
    along := rel.x * ax.x + rel.y * ax.y + rel.z * ax.z
    twist := rag_wrap_angle(2 * math.atan2(along, rel.w))
    if abs(twist) > j.twist + 1e-5 {
        excess := twist - math.sign(twist) * j.twist
        world_axis := linalg.normalize0(r3d_quat_rotate(qa, ax))
        if !b.sleeping && b.inv_mass > 0 {
            b.rot = r3d_quat_normalize(r3d_quat_mul(r3d_quat_axis_angle(world_axis, -excess), rag_body_rot(b)))
            outward := linalg.dot(b.ang_vel - a.ang_vel, world_axis)
            if math.sign(outward) == math.sign(twist) { b.ang_vel -= world_axis * outward }
        }
    }
}

@(private = "file")
rag_finite :: proc(v: [3]f32) -> bool {
    for x in v { if math.is_nan(x) || math.is_inf(x) { return false } }
    return true
}

@(private = "file")
rag_cap_velocity :: proc(v: [3]f32, limit: f32) -> [3]f32 {
    l := linalg.length(v)
    return l > limit ? v * (limit / l) : v
}

// Sequential contacts and a long joint chain can otherwise combine into a
// large one-step kick. Ragdolls are deliberately bounded before their next
// broadphase query; invalid floating-point state is recovered at the origin
// instead of poisoning the collision world's traversal.
angular_joints_stabilize :: proc(bw: ^R3D_Body_World) {
    for j in bw.angular_joints {
        for i in ([2]int{j.a, j.b}) {
            b := &bw.bodies[i]
            if b.inv_mass == 0 { continue }
            if !rag_finite(b.pos) { b.pos = {0, 2, 0}; b.vel = {} }
            if !rag_finite(b.rot.xyz) || math.is_nan(b.rot.w) || math.is_inf(b.rot.w) { b.rot = R3D_QUAT_IDENTITY }
            if !rag_finite(b.vel) { b.vel = {} }
            if !rag_finite(b.ang_vel) { b.ang_vel = {} }
            b.vel = rag_cap_velocity(b.vel, 15)
            b.ang_vel = rag_cap_velocity(b.ang_vel, 25)
        }
    }
}

// Connected bodies sleep as one island. Unlike shape_sleep_islands this also
// covers limbs that have no contact with each other (self collision is off).
angular_sleep_islands :: proc(bw: ^R3D_Body_World) {
    n := len(bw.bodies)
    if n == 0 || len(bw.angular_joints) == 0 { return }
    parent := make([]int, n, context.temp_allocator)
    for i in 0 ..< n { parent[i] = i }
    find :: proc(p: []int, x: int) -> int {
        r := x
        for p[r] != r { r = p[r] }
        at := x
        for p[at] != at { next := p[at]; p[at] = r; at = next }
        return r
    }
    for j in bw.angular_joints {
        a, b := find(parent, j.a), find(parent, j.b)
        if a != b { parent[b] = a }
    }
    ready := make([]bool, n, context.temp_allocator)
    for i in 0 ..< n { ready[i] = true }
    for j in bw.angular_joints {
        a, b := j.a, j.b
        r := find(parent, a)
        for i in ([2]int{a, b}) {
            body := &bw.bodies[i]
            if body.inv_mass > 0 && !body.sleeping && body.rest_s < bw.sleep_after { ready[r] = false }
        }
    }
    for i in 0 ..< n {
        r := find(parent, i)
        if ready[r] {
            b := &bw.bodies[i]
            if b.inv_mass > 0 { b.sleeping = true; b.vel, b.ang_vel = {}, {} }
        }
    }
}

// ---------------------------------------------------------------------------
// Skeleton <-> bodies
// ---------------------------------------------------------------------------

R3D_Ragdoll_Joint_Kind :: enum u8 { Ball, Hinge }

R3D_Ragdoll_Bone_Def :: struct {
    node, end: int, // segment in the skeleton; end < 0 makes a short head / nub
    parent:    int, // index into the bone definitions, -1 for the root
    radius:    f32,
    mass:      f32,
    shape:     R3D_Body_Shape, // Capsule or Box (Sphere is useful for a head)
    joint:     R3D_Ragdoll_Joint_Kind,
    cone_deg:  f32, // Ball default 55; Hinge always aligns its axis
    twist_deg: f32, // Ball default 25
}

R3D_Ragdoll_Bone :: struct {
    node, body: int,
    inv_mass:   f32,
    inv_inertia: [3]f32,
    // node transform in the body's local space, refreshed on activation
    node_t: [3]f32,
    node_r: R3D_Quat,
    node_s: [3]f32,
}

R3D_Ragdoll :: struct {
    world:  ^R3D_Body_World, // non-owning
    defs:   [dynamic]R3D_Ragdoll_Bone_Def,
    bones:  [dynamic]R3D_Ragdoll_Bone,
    joints: [dynamic]int, // indices into world.angular_joints (parent >= 0)
    group:  u32,
    active: bool,
    age:    f32,
}

// Add bodies and joints for the skeleton in its current global pose. Bodies
// start as inactive (immovable and hidden by the game until activation).
r3d_ragdoll_init :: proc(r: ^R3D_Ragdoll, bw: ^R3D_Body_World, global: []linalg.Matrix4f32, defs: []R3D_Ragdoll_Bone_Def, group: u32) {
    r.world, r.group = bw, group == 0 ? u32(1) : group
    append(&r.defs, ..defs)
    for d in defs {
        if d.node < 0 || d.node >= len(global) { append(&r.bones, R3D_Ragdoll_Bone{node = d.node, body = -1}); continue }
        p := rag_matrix_position(global[d.node])
        e := p + {0, 0.2, 0}
        if d.end >= 0 && d.end < len(global) { e = rag_matrix_position(global[d.end]) }
        radius := max(d.radius, 0.04)
        half := max(linalg.length(e - p) * 0.5 - radius, 0.015)
        mass := max(d.mass, 0.1)
        at := (p + e) * 0.5
        index := -1
        #partial switch d.shape {
        case .Box: index = r3d_body_add_box(bw, at, {radius, half, radius}, mass)
        case .Sphere: index = r3d_body_add(bw, at, radius, mass)
        case: index = r3d_body_add_capsule(bw, at, radius, half, mass) // Capsule (hulls / compounds are not bone shapes)
        }
        b := &bw.bodies[index]
        b.collision_group = r.group
        b.restitution, b.friction = 0.02, 0.8
        append(&r.bones, R3D_Ragdoll_Bone{node = d.node, body = index, inv_mass = b.inv_mass, inv_inertia = b.inv_inertia})
    }
    for d, i in defs {
        if d.parent < 0 || d.parent >= len(defs) { continue }
        child, parent := &r.bones[i], &r.bones[d.parent]
        if child.body < 0 || parent.body < 0 { continue }
        cone := math.to_radians(d.cone_deg > 0 ? d.cone_deg : 55)
        twist := math.to_radians(d.twist_deg > 0 ? d.twist_deg : 25)
        if d.joint == .Hinge { cone, twist = 0, math.PI }
        ji := r3d_angular_joint_add(bw, parent.body, child.body, {}, {}, {0, 1, 0}, {0, 1, 0}, R3D_QUAT_IDENTITY, cone, twist, d.joint == .Hinge)
        append(&r.joints, ji)
    }
    r3d_ragdoll_deactivate(r)
}

r3d_ragdoll_destroy :: proc(r: ^R3D_Ragdoll) {
    delete(r.defs); delete(r.bones); delete(r.joints)
    r^ = {}
}

r3d_ragdoll_deactivate :: proc(r: ^R3D_Ragdoll) {
    for rb in r.bones {
        if rb.body < 0 { continue }
        b := &r.world.bodies[rb.body]
        b.inv_mass = 0
        b.vel, b.ang_vel = {}, {}
        b.sleeping = true
        b.disabled = true // not an invisible obstacle where the character stood
    }
    r.active, r.age = false, 0
}

@(private = "file")
rag_matrix_position :: proc(m: linalg.Matrix4f32) -> [3]f32 { return {m[0, 3], m[1, 3], m[2, 3]} }

// Extract TRS from a matrix with orthogonal basis (the usual model / bone
// matrices). Non-uniform scale is supported; shear is outside the pose model.
@(private = "file")
rag_matrix_trs :: proc(m: linalg.Matrix4f32) -> (x: R3D_Trs) {
    x.t = rag_matrix_position(m)
    x.s = {linalg.length([3]f32{m[0, 0], m[1, 0], m[2, 0]}), linalg.length([3]f32{m[0, 1], m[1, 1], m[2, 1]}), linalg.length([3]f32{m[0, 2], m[1, 2], m[2, 2]})}
    r00 := m[0, 0] / max(x.s.x, 1e-8); r10 := m[1, 0] / max(x.s.x, 1e-8); r20 := m[2, 0] / max(x.s.x, 1e-8)
    r01 := m[0, 1] / max(x.s.y, 1e-8); r11 := m[1, 1] / max(x.s.y, 1e-8); r21 := m[2, 1] / max(x.s.y, 1e-8)
    r02 := m[0, 2] / max(x.s.z, 1e-8); r12 := m[1, 2] / max(x.s.z, 1e-8); r22 := m[2, 2] / max(x.s.z, 1e-8)
    tr := r00 + r11 + r22
    if tr > 0 {
        s := 2 * math.sqrt(tr + 1)
        x.r = {(r21 - r12) / s, (r02 - r20) / s, (r10 - r01) / s, 0.25 * s}
    } else if r00 > r11 && r00 > r22 {
        s := 2 * math.sqrt(max(1 + r00 - r11 - r22, 1e-8))
        x.r = {0.25 * s, (r01 + r10) / s, (r02 + r20) / s, (r21 - r12) / s}
    } else if r11 > r22 {
        s := 2 * math.sqrt(max(1 + r11 - r00 - r22, 1e-8))
        x.r = {(r01 + r10) / s, 0.25 * s, (r12 + r21) / s, (r02 - r20) / s}
    } else {
        s := 2 * math.sqrt(max(1 + r22 - r00 - r11, 1e-8))
        x.r = {(r02 + r20) / s, (r12 + r21) / s, 0.25 * s, (r10 - r01) / s}
    }
    x.r = r3d_quat_normalize(x.r)
    return
}

// Place one body under its animated node and refresh the node-in-body bind.
@(private = "file")
rag_place_bone :: proc(r: ^R3D_Ragdoll, rb: ^R3D_Ragdoll_Bone, d: R3D_Ragdoll_Bone_Def, global: []linalg.Matrix4f32, velocity: [3]f32) {
    b := &r.world.bodies[rb.body]
    node := rag_matrix_trs(global[d.node])
    p := node.t
    e := p + r3d_quat_rotate(node.r, {0, 0.2, 0})
    if d.end >= 0 && d.end < len(global) { e = rag_matrix_position(global[d.end]) }
    dir := linalg.normalize0(e - p)
    if linalg.length2(dir) < 0.5 { dir = {0, 1, 0} }
    align := rag_rotation_between(r3d_quat_rotate(r3d_quat_conj(node.r), dir), {0, 1, 0})
    q := r3d_quat_normalize(r3d_quat_mul(node.r, align))
    b.pos = (p + e) * 0.5
    b.rot = q
    b.vel = velocity
    b.ang_vel = {}
    b.inv_mass, b.inv_inertia = rb.inv_mass, rb.inv_inertia
    b.rest_s, b.sleeping, b.disabled = 0, false, false
    rb.node_t = r3d_quat_rotate(r3d_quat_conj(q), p - b.pos)
    rb.node_r = r3d_quat_normalize(r3d_quat_mul(r3d_quat_conj(q), node.r))
    rb.node_s = node.s
}

// Switch from animation to physics. Every body gets `velocity` (the animated
// character's root velocity); impulse is a world-space impulse on `hit_bone`
// (or the root for -1). Reusing a ragdoll does not grow the body world.
r3d_ragdoll_activate :: proc(r: ^R3D_Ragdoll, global: []linalg.Matrix4f32, velocity: [3]f32 = {}, impulse: [3]f32 = {}, hit_bone := -1) {
    for &rb, i in r.bones {
        if rb.body >= 0 { rag_place_bone(r, &rb, r.defs[i], global, velocity) }
    }
    ji := 0
    for d, i in r.defs {
        if d.parent < 0 { continue }
        child, parent := &r.bones[i], &r.bones[d.parent]
        if child.body < 0 || parent.body < 0 { continue }
        j := &r.world.angular_joints[r.joints[ji]]
        ji += 1
        a, b := &r.world.bodies[parent.body], &r.world.bodies[child.body]
        qa, qb := rag_body_rot(a), rag_body_rot(b)
        socket := rag_matrix_position(global[d.node])
        j.pivot_a = r3d_quat_rotate(r3d_quat_conj(qa), socket - a.pos)
        j.pivot_b = r3d_quat_rotate(r3d_quat_conj(qb), socket - b.pos)
        if d.joint == .Hinge {
            node := rag_matrix_trs(global[d.node])
            world_axis := r3d_quat_rotate(node.r, {1, 0, 0})
            j.axis_a = linalg.normalize0(r3d_quat_rotate(r3d_quat_conj(qa), world_axis))
            j.axis_b = linalg.normalize0(r3d_quat_rotate(r3d_quat_conj(qb), world_axis))
        } else {
            // A bone may point down or sideways at rest. Measure its cone
            // from that pose by expressing the child's rest axis in the
            // parent's local frame, rather than comparing absolute +Y axes.
            world_axis := r3d_quat_rotate(qb, {0, 1, 0})
            j.axis_a = linalg.normalize0(r3d_quat_rotate(r3d_quat_conj(qa), world_axis))
            j.axis_b = {0, 1, 0}
        }
        j.rest = r3d_quat_normalize(r3d_quat_mul(r3d_quat_conj(qa), qb))
    }
    if impulse != {} {
        at := hit_bone >= 0 && hit_bone < len(r.bones) ? hit_bone : 0
        if at < len(r.bones) && r.bones[at].body >= 0 {
            b := &r.world.bodies[r.bones[at].body]
            b.vel += impulse * b.inv_mass
        }
    }
    r.active, r.age = true, 0
}

// World transform of a mapped skeleton node (before partial-pose blending).
r3d_ragdoll_node_matrix :: proc(r: ^R3D_Ragdoll, bone: int) -> linalg.Matrix4f32 {
    if bone < 0 || bone >= len(r.bones) || r.bones[bone].body < 0 { return linalg.MATRIX4F32_IDENTITY }
    rb := &r.bones[bone]
    b := &r.world.bodies[rb.body]
    x := R3D_Trs{t = b.pos + r3d_quat_rotate(rag_body_rot(b), rb.node_t), r = r3d_quat_mul(rag_body_rot(b), rb.node_r), s = rb.node_s}
    return r3d_trs_matrix(x)
}

// Blend the physical nodes over an animated local pose. weight = 0 leaves the
// animation unchanged, 1 is full ragdoll. Children of a physical bone follow
// it even when they have no rigid body of their own.
r3d_ragdoll_apply :: proc(r: ^R3D_Ragdoll, skeleton: ^R3D_Skeleton, animated: []R3D_Trs, weight: f32, out: []R3D_Trs) {
    n := min(len(skeleton.parents), min(len(animated), len(out)))
    if weight <= 0 || !r.active { copy(out[:n], animated[:n]); return }
    ag := make([]linalg.Matrix4f32, n, context.temp_allocator)
    dg := make([]linalg.Matrix4f32, n, context.temp_allocator)
    r3d_pose_global(skeleton, animated[:n], ag)
    for i in 0 ..< n {
        mapped := -1
        if r.active {
            for rb, j in r.bones { if rb.node == i && rb.body >= 0 { mapped = j; break } }
        }
        if mapped >= 0 {
            anim := rag_matrix_trs(ag[i])
            phys := rag_matrix_trs(r3d_ragdoll_node_matrix(r, mapped))
            dg[i] = r3d_trs_matrix(r3d_trs_lerp(anim, phys, clamp(weight, 0, 1)))
        } else {
            p := skeleton.parents[i]
            dg[i] = p >= 0 ? dg[p] * r3d_trs_matrix(animated[i]) : ag[i]
        }
    }
    for i in 0 ..< n {
        x := rag_matrix_trs(dg[i])
        p := skeleton.parents[i]
        if p < 0 { out[i] = x; continue }
        parent := rag_matrix_trs(dg[p])
        out[i].t = r3d_quat_rotate(r3d_quat_conj(parent.r), x.t - parent.t) / parent.s
        out[i].r = r3d_quat_normalize(r3d_quat_mul(r3d_quat_conj(parent.r), x.r))
        out[i].s = x.s / parent.s
    }
}

r3d_ragdoll_settled :: proc(r: ^R3D_Ragdoll) -> bool {
    if !r.active { return false }
    for rb in r.bones {
        if rb.body < 0 { continue }
        if !r.world.bodies[rb.body].sleeping { return false }
    }
    return true
}

// Maximum socket separation plus angular-limit excess (radians reported in
// the second value), for tests, diagnostics and capture measurements.
r3d_ragdoll_joint_error :: proc(r: ^R3D_Ragdoll) -> (socket_m, angular_rad: f32) {
    for index in r.joints {
        j := &r.world.angular_joints[index]
        a, b := &r.world.bodies[j.a], &r.world.bodies[j.b]
        qa, qb := rag_body_rot(a), rag_body_rot(b)
        pa := a.pos + r3d_quat_rotate(qa, j.pivot_a)
        pb := b.pos + r3d_quat_rotate(qb, j.pivot_b)
        socket_m = max(socket_m, linalg.length(pb - pa))
        wa := linalg.normalize0(r3d_quat_rotate(qa, j.axis_a))
        wb := linalg.normalize0(r3d_quat_rotate(qb, j.axis_b))
        angle := math.acos(clamp(linalg.dot(wa, wb), -1, 1))
        angular_rad = max(angular_rad, angle - j.cone)
        if !j.hinge {
            rel := r3d_quat_mul(r3d_quat_mul(r3d_quat_conj(qa), qb), r3d_quat_conj(j.rest))
            ax := linalg.normalize0(j.axis_a)
            along := rel.x * ax.x + rel.y * ax.y + rel.z * ax.z
            twist := abs(rag_wrap_angle(2 * math.atan2(along, rel.w)))
            angular_rad = max(angular_rad, twist - j.twist)
        }
    }
    angular_rad = max(angular_rad, 0)
    return
}

// A small generic humanoid rig for procedural figures and games without a
// downloaded skinned asset. It is an ordinary R3D_Skeleton; importers and
// custom games can supply their own globals and definitions instead.
R3D_RAGDOLL_HUMANOID_NODES :: 11
R3D_RAGDOLL_HUMANOID_DEFS := [7]R3D_Ragdoll_Bone_Def{
    {node = 0, end = 1, parent = -1, radius = 0.18, mass = 10, shape = .Capsule},
    {node = 1, end = 2, parent = 0, radius = 0.16, mass = 8, shape = .Capsule, cone_deg = 55, twist_deg = 25},
    {node = 2, end = -1, parent = 1, radius = 0.13, mass = 2, shape = .Sphere, cone_deg = 35, twist_deg = 30},
    {node = 3, end = 4, parent = 1, radius = 0.075, mass = 2, shape = .Capsule, cone_deg = 80, twist_deg = 40}, // shoulders: ball sockets
    {node = 5, end = 6, parent = 1, radius = 0.075, mass = 2, shape = .Capsule, cone_deg = 80, twist_deg = 40},
    {node = 7, end = 8, parent = 0, radius = 0.11, mass = 5, shape = .Capsule, cone_deg = 60, twist_deg = 20},
    {node = 9, end = 10, parent = 0, radius = 0.11, mass = 5, shape = .Capsule, cone_deg = 60, twist_deg = 20},
}

r3d_ragdoll_humanoid_skeleton :: proc(s: ^R3D_Skeleton) {
    append(&s.names, "pelvis", "spine", "head", "upper_arm_l", "hand_l", "upper_arm_r", "hand_r", "upper_leg_l", "foot_l", "upper_leg_r", "foot_r")
    append(&s.parents, -1, 0, 1, 1, 3, 1, 5, 0, 7, 0, 9)
    for _ in 0 ..< R3D_RAGDOLL_HUMANOID_NODES { append(&s.rest, R3D_TRS_IDENTITY) }
    locals := [11]R3D_Trs{
        {t = {0, 0.9, 0}, r = R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        {t = {0, 0.45, 0}, r = R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        {t = {0, 0.4, 0}, r = R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        {t = {0, 0, 0.28}, r = R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        {t = {0, -0.38, 0.03}, r = R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        {t = {0, 0, -0.28}, r = R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        {t = {0, -0.38, 0.03}, r = R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        {t = {0, 0, 0.12}, r = R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        {t = {0, -0.75, 0}, r = R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        {t = {0, 0, -0.12}, r = R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        {t = {0, -0.75, 0}, r = R3D_QUAT_IDENTITY, s = {1, 1, 1}},
    }
    copy(s.rest[:], locals[:])
}

r3d_ragdoll_humanoid_skeleton_destroy :: proc(s: ^R3D_Skeleton) {
    delete(s.names); delete(s.parents); delete(s.rest)
    s^ = {}
}

// Pose the generic humanoid at feet / yaw (game convention: facing +X at 0).
r3d_ragdoll_humanoid_pose :: proc(s: ^R3D_Skeleton, feet: [3]f32, yaw: f32, local: []R3D_Trs, global: []linalg.Matrix4f32) {
    copy(local, s.rest[:])
    local[0].t = feet + {0, 0.9, 0}
    local[0].r = r3d_quat_axis_angle({0, 1, 0}, -yaw)
    r3d_pose_global(s, local, global)
}

r3d_ragdoll_kinetic_energy :: proc(r: ^R3D_Ragdoll) -> f32 {
    e: f32
    if !r.active { return 0 }
    for rb in r.bones {
        if rb.body < 0 { continue }
        b := &r.world.bodies[rb.body]
        if b.inv_mass <= 0 || b.sleeping { continue }
        e += linalg.length2(b.vel) / (2 * b.inv_mass)
        // rotational part, world principal axes projected back to local
        w := r3d_quat_rotate(r3d_quat_conj(rag_body_rot(b)), b.ang_vel)
        e += 0.5 * linalg.dot(w * w, 1 / b.inv_inertia)
    }
    return e
}
