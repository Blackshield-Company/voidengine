package voidengine

// ============================================================================
// rigid3d — a small rigid-body solver: spheres here, boxes and capsules in
// rigid3d_shapes.odin (crates, pillars, logs, ragdoll-ish limbs). Spheres
// collide with the static collision world (triangles, heightfield, instances)
// and with each other; contacts are solved with sequential impulses
// (restitution + Coulomb friction that spins the ball, so it rolls), Baumgarte
// -free position correction, and bodies sleep when they come to rest.
// Distance joints (rods and ropes, body-body or to a world anchor) for chains,
// pendulums and tethers.
// Fixed step, deterministic for the same inputs (fixed body order).
// ============================================================================

import "core:math"
import "core:math/linalg"

R3D_Body :: struct {
    pos, vel:    [3]f32,
    ang_vel:     [3]f32, // rad/s (rolling spin)
    radius:      f32,
    inv_mass:    f32,    // 0 = static / kinematic
    restitution: f32,
    friction:    f32,
    rest_s:      f32,    // seconds spent slow (for sleeping)
    sleeping:    bool,
    // shape (rigid3d_shapes.odin): spheres use radius; boxes half (extents);
    // capsules radius + half.y (half the segment along local y)
    shape:       R3D_Body_Shape,
    half:        [3]f32,
    rot:         R3D_Quat,  // orientation (spheres too, for drawing them rolling)
    inv_inertia: [3]f32,    // local principal axes, 1 / (kg m^2)
    collision_group: u32,   // nonzero: bodies in the same group do not collide (one ragdoll)
    disabled:    bool,      // takes no part in the step at all (an inactive ragdoll's bones)
    // Phase 4 (rigid3d_hull.odin, rigid3d_joint.odin, rigid3d_query.odin)
    hull:        i32,       // shape .Hull: index into R3D_Body_World.hulls
    compound:    i32,       // shape .Compound: index into R3D_Body_World.compounds
    layer:       u32,       // collision layer bits (0 = layer 1)
    layer_mask:  u32,       // layers this body collides with (0 = all); both sides must agree
    material:    i32,       // 0 = the body's own friction / restitution; else r3d_material_add's index
    ccd:         bool,      // swept motion: stops at the first hit instead of passing a thin wall
}

R3D_Body_World :: struct {
    bodies:      [dynamic]R3D_Body,
    gravity:     [3]f32,
    iterations:  int,
    mask:        u32,
    sleep_speed: f32,
    sleep_after: f32,
    contacts:    int, // stats: contacts solved in the last step
    joints:      [dynamic]R3D_Joint,
    shape_iterations: int, // solver passes for box / capsule contacts (>= iterations)
    shape_cache: [dynamic]Shape_Contact_Cache, // last step's impulses (warm start)
    angular_joints: [dynamic]R3D_Angular_Joint, // ragdoll ball sockets, cone/twist limits and hinges
    // Phase 4
    hulls:       [dynamic]R3D_Hull,      // shared convex hulls (rigid3d_hull.odin)
    compounds:   [dynamic]R3D_Compound,  // parts of compound bodies
    body_joints: [dynamic]R3D_Body_Joint, // hinges, sliders, welds, ball + cone (rigid3d_joint.odin)
    triggers:    [dynamic]R3D_Trigger,   // sensor volumes (rigid3d_query.odin)
    trigger_pairs:  [dynamic][2]i32,     // overlaps after the last step, sorted (trigger, body)
    trigger_events: [dynamic]R3D_Trigger_Event, // enter / stay / exit of the last step, in that order
    materials:   [dynamic]R3D_Phys_Material, // r3d_material_add
    world_material: i32,                 // the static world's material (0 = none)
    ccd_hits:    int,                    // stats: swept hits in the last step
}

// Distance joint between two bodies, or a body and a fixed world anchor
// (b = -1): a rigid rod keeps the distance both ways, a rope only pulls (it
// goes slack when shorter). Solved with the contacts (velocity) and projected
// after integration (position), so chains and pendulums keep their length.
R3D_Joint :: struct {
    a, b:   int,
    anchor: [3]f32, // world point when b = -1
    rest:   f32,
    rope:   bool,
}

r3d_joint_add :: proc(bw: ^R3D_Body_World, a, b: int, rest: f32 = -1, rope := false, anchor: [3]f32 = {}) -> int {
    pb := b >= 0 ? bw.bodies[b].pos : anchor
    r := rest >= 0 ? rest : linalg.length(bw.bodies[a].pos - pb)
    append(&bw.joints, R3D_Joint{a = a, b = b, anchor = anchor, rest = r, rope = rope})
    return len(bw.joints) - 1
}

@(private="file")
joint_ends :: proc(bw: ^R3D_Body_World, j: R3D_Joint) -> (A: ^R3D_Body, pb, vb: [3]f32, inv_b: f32) {
    A = &bw.bodies[j.a]
    if j.b >= 0 { B := &bw.bodies[j.b]; return A, B.pos, B.vel, B.inv_mass }
    return A, j.anchor, {}, 0
}

@(private="file")
solve_joint_vel :: proc(bw: ^R3D_Body_World, j: R3D_Joint, dt: f32) {
    A, pb, vb, inv_b := joint_ends(bw, j)
    d := (A.pos + A.vel * dt) - (pb + vb * dt) // predicted, like the contacts
    l := linalg.length(d)
    inv := A.inv_mass + inv_b
    if l < 1e-6 || inv <= 0 { return }
    if j.rope && l < j.rest { return } // slack
    n := d / l
    vn := linalg.dot(A.vel - vb, n)
    imp := -vn / inv
    if j.rope { imp = min(imp, 0) } // a rope only pulls
    A.vel += n * imp * A.inv_mass
    if j.b >= 0 { bw.bodies[j.b].vel -= n * imp * inv_b }
}

@(private="file")
project_joint :: proc(bw: ^R3D_Body_World, j: R3D_Joint) {
    A, pb, _, inv_b := joint_ends(bw, j)
    d := A.pos - pb
    l := linalg.length(d)
    inv := A.inv_mass + inv_b
    if l < 1e-6 || inv <= 0 { return }
    c := l - j.rest
    if j.rope && c < 0 { return }
    corr := d / l * c / inv
    A.pos -= corr * A.inv_mass
    if j.b >= 0 { bw.bodies[j.b].pos += corr * inv_b }
}

r3d_bodies_init :: proc(bw: ^R3D_Body_World) {
    bw.gravity = {0, -9.8, 0}
    bw.iterations = 6
    bw.mask = 0xffffffff
    bw.sleep_speed = 0.05
    bw.sleep_after = 0.5
    bw.shape_iterations = 16
}

r3d_bodies_destroy :: proc(bw: ^R3D_Body_World) {
    delete(bw.bodies); delete(bw.joints); delete(bw.shape_cache); delete(bw.angular_joints)
    for &h in bw.hulls { r3d_hull_destroy(&h) }
    for &c in bw.compounds { delete(c.parts) }
    delete(bw.hulls); delete(bw.compounds); delete(bw.body_joints); delete(bw.triggers)
    delete(bw.trigger_pairs); delete(bw.trigger_events); delete(bw.materials)
    bw^ = {}
}

r3d_body_add :: proc(bw: ^R3D_Body_World, pos: [3]f32, radius: f32, mass: f32 = 1, vel: [3]f32 = {}) -> int {
    b := R3D_Body{pos = pos, vel = vel, radius = radius, inv_mass = mass > 0 ? 1 / mass : 0,
                  restitution = 0.4, friction = 0.5, rot = R3D_QUAT_IDENTITY}
    if mass > 0 && radius > 0 { i := 1 / (0.4 * mass * radius * radius); b.inv_inertia = {i, i, i} }
    append(&bw.bodies, b)
    return len(bw.bodies) - 1
}

// Floating origin (floating_origin.odin): every body, world joint anchor and
// trigger moves by -shift; velocities and contacts are unchanged, so a
// rebase in mid-flight changes nothing physical. Register it with
// world_origin_add_hook(&origin, r3d_bodies_origin_hook, &bodies).
r3d_bodies_shift :: proc(bw: ^R3D_Body_World, shift: [3]f32) {
    for &b in bw.bodies { b.pos -= shift }
    for &j in bw.joints { if j.b < 0 { j.anchor -= shift } }
    for &t in bw.triggers { if t.attach == 0 { t.pos -= shift } }
    for &j in bw.body_joints { if j.b < 0 { j.local_b -= shift } }
}

r3d_bodies_origin_hook :: proc(shift: [3]f32, user: rawptr) { r3d_bodies_shift((^R3D_Body_World)(user), shift) }

r3d_body_wake :: proc(b: ^R3D_Body) { b.sleeping = false; b.rest_s = 0 }

@(private="file")
Body_Contact :: struct {
    a, b:  int,    // b = -1: the world
    n:     [3]f32, // from b (or the world) toward a
    depth: f32,
}

// Impulse along n and friction at one contact; solid sphere I = 2/5 m r^2.
@(private="file")
solve_contact :: proc(bw: ^R3D_Body_World, c: Body_Contact) {
    A := &bw.bodies[c.a]
    B: ^R3D_Body = c.b >= 0 ? &bw.bodies[c.b] : nil
    inv_b: f32 = B != nil ? B.inv_mass : 0
    inv_sum := A.inv_mass + inv_b
    if inv_sum <= 0 { return }
    ra := -c.n * A.radius
    va := A.vel + linalg.cross(A.ang_vel, ra)
    vb: [3]f32
    rb: [3]f32
    if B != nil { rb = c.n * B.radius; vb = B.vel + linalg.cross(B.ang_vel, rb) }
    rel := va - vb
    vn := linalg.dot(rel, c.n)
    if vn >= 0 { return } // separating
    e := B != nil ? min(A.restitution, B.restitution) : A.restitution
    mu := B != nil ? math.sqrt(A.friction * B.friction) : A.friction
    if A.material != 0 || (B != nil && B.material != 0) || (B == nil && bw.world_material != 0) {
        mu, e = r3d_material_combine(bw, A, B)
    }
    if -vn < 0.5 { e = 0 } // no micro-bounces at rest
    jn := -(1 + e) * vn / inv_sum
    A.vel += c.n * jn * A.inv_mass
    if B != nil { B.vel -= c.n * jn * B.inv_mass }
    // friction on the contact point's tangential velocity (spins the spheres)
    va = A.vel + linalg.cross(A.ang_vel, ra)
    if B != nil { vb = B.vel + linalg.cross(B.ang_vel, rb) }
    rel = va - vb
    vt := rel - linalg.dot(rel, c.n) * c.n
    st := linalg.length(vt)
    if st < 1e-6 { return }
    tdir := vt / st
    // effective mass of a sphere's contact point along t: 1/m + r^2/I = 3.5/m
    k := A.inv_mass * 3.5 + (B != nil ? B.inv_mass * 3.5 : 0)
    jt := min(st / k, mu * jn)
    imp := -tdir * jt
    A.vel += imp * A.inv_mass
    if A.inv_mass > 0 { A.ang_vel += linalg.cross(ra, imp) * (A.inv_mass * 2.5 / (A.radius * A.radius)) }
    if B != nil {
        B.vel -= imp * B.inv_mass
        if B.inv_mass > 0 { B.ang_vel += linalg.cross(rb, -imp) * (B.inv_mass * 2.5 / (B.radius * B.radius)) }
    }
}

r3d_bodies_step :: proc(bw: ^R3D_Body_World, w: ^R3D_Collision_World, dt: f32) {
    // joined bodies sleep and wake together
    for j in bw.joints {
        if j.b < 0 { continue }
        A, B := &bw.bodies[j.a], &bw.bodies[j.b]
        if A.sleeping != B.sleeping { r3d_body_wake(A); r3d_body_wake(B) }
    }
    for j in bw.angular_joints {
        A, B := &bw.bodies[j.a], &bw.bodies[j.b]
        if A.sleeping != B.sleeping { A.sleeping, B.sleeping = false, false } // keep rest_s: an island may settle next step
    }
    body_joints_wake(bw)
    // integrate velocities
    for &b in bw.bodies {
        if b.inv_mass == 0 || b.sleeping { continue }
        b.vel += bw.gravity * dt
    }
    // gather contacts at the predicted positions
    contacts := make([dynamic]Body_Contact, context.temp_allocator)
    for &b, i in bw.bodies {
        if b.inv_mass == 0 || b.sleeping || b.shape != .Sphere { continue }
        p := b.pos + b.vel * dt
        // a fast swept body meets the world in body_ccd_move instead (a predicted
        // position beyond a thin wall would push it out the far side)
        if w != nil && !(b.ccd && linalg.length(b.vel) * dt > b.radius * 0.5) {
            m := [3]f32{b.radius, b.radius, b.radius} * 1.05
            tris := r3d_world_gather(w, linalg.min(b.pos, p) - m, linalg.max(b.pos, p) + m, bw.mask)
            for &tri in tris {
                cp := r3d_closest_point_tri(p, tri.a, tri.b, tri.c)
                dv := p - cp
                d := linalg.length(dv)
                signed := linalg.dot(dv, tri.n)
                if d < 1e-7 { continue }
                n, depth := dv / d, b.radius - d
                if signed < 0 && b.collision_group != 0 {
                    // A fast / jointed sphere can cross a thin floor. Recover
                    // toward its front, not further through the back face.
                    if signed < -b.radius - 0.5 { continue }
                    n, depth = tri.n, b.radius - signed
                } else if d >= b.radius { continue }
                // one contact per plane: merge triangles that share a normal
                dup := false
                for &c in contacts[:] {
                    if c.a == i && c.b == -1 && linalg.dot(c.n, n) > 0.999 { c.depth = max(c.depth, depth); dup = true; break }
                }
                if !dup { append(&contacts, Body_Contact{a = i, b = -1, n = n, depth = depth}) }
            }
        }
        for j in i + 1 ..< len(bw.bodies) {
            o := &bw.bodies[j]
            if o.shape != .Sphere || o.disabled || !r3d_bodies_collide(&b, o) { continue }
            q := o.pos + o.vel * dt
            dv := p - q
            d := linalg.length(dv)
            r := b.radius + o.radius
            if d < r && d > 1e-7 {
                append(&contacts, Body_Contact{a = i, b = j, n = dv / d, depth = r - d})
                if o.sleeping { r3d_body_wake(o) }
            }
        }
    }
    // bodies awake that hit a sleeping one were handled above; a sleeping body
    // touched by an awake one later in the order is found from the other side
    for &b, i in bw.bodies {
        if !b.sleeping || b.shape != .Sphere { continue }
        for &o, j in bw.bodies {
            if j == i || o.sleeping || o.inv_mass == 0 || o.shape != .Sphere || o.disabled || b.disabled || !r3d_bodies_collide(&b, &o) { continue }
            q := o.pos + o.vel * dt
            dv := q - b.pos
            d := linalg.length(dv)
            if d < b.radius + o.radius && d > 1e-7 {
                r3d_body_wake(&b)
                append(&contacts, Body_Contact{a = j, b = i, n = dv / d, depth = b.radius + o.radius - d})
            }
        }
    }
    // boxes and capsules (and spheres touching them): rigid3d_shapes.odin
    shape := shape_contacts_gather(bw, w, dt)
    shape_contacts_prepare(bw, shape, dt)
    body_joints_prepare(bw, dt)
    bw.contacts = len(contacts) + len(shape)
    for it in 0 ..< bw.iterations {
        for c in contacts { solve_contact(bw, c) }
        for j in bw.joints { if !bw.bodies[j.a].sleeping { solve_joint_vel(bw, j, dt) } }
        for j in bw.angular_joints { if !bw.bodies[j.a].sleeping { solve_angular_joint_vel(bw, j, dt) } }
        shape_contacts_solve(bw, shape, it % 2 == 1)
        body_joints_solve(bw, dt)
    }
    for it in bw.iterations ..< bw.shape_iterations { shape_contacts_solve(bw, shape, it % 2 == 1); body_joints_solve(bw, dt) }
    shape_contacts_store(bw, shape)
    angular_joints_stabilize(bw) // bounded, finite ragdoll state before broadphase / integration
    // integrate positions (swept for ccd bodies), then push out of any remaining overlap
    bw.ccd_hits = 0
    for &b, i in bw.bodies {
        if b.inv_mass == 0 || b.sleeping { continue }
        if !(b.ccd && body_ccd_move(bw, w, i, dt)) { b.pos += b.vel * dt }
        shape_integrate_rotation(&b, dt)
    }
    for c in contacts {
        A := &bw.bodies[c.a]
        if c.b < 0 { continue } // world overlap is re-measured below
        B := &bw.bodies[c.b]
        dv := A.pos - B.pos
        d := linalg.length(dv)
        pen := A.radius + B.radius - d
        if pen <= 0 || d < 1e-7 { continue }
        inv_sum := A.inv_mass + B.inv_mass
        if inv_sum <= 0 { continue }
        corr := dv / d * pen * 0.8 / inv_sum
        A.pos += corr * A.inv_mass
        B.pos -= corr * B.inv_mass
    }
    for _ in 0 ..< 2 { for j in bw.joints { if !bw.bodies[j.a].sleeping { project_joint(bw, j) } } }
    body_joints_project(bw)
    // push out of the world where still inside (re-measured at the new position)
    if w != nil {
        for &b in bw.bodies {
            if b.inv_mass == 0 || b.sleeping || b.shape != .Sphere { continue }
            for _ in 0 ..< 3 {
                m := [3]f32{b.radius, b.radius, b.radius}
                tris := r3d_world_gather(w, b.pos - m, b.pos + m, bw.mask)
                moved := false
                for &tri in tris {
                    cp := r3d_closest_point_tri(b.pos, tri.a, tri.b, tri.c)
                    dv := b.pos - cp
                    d := linalg.length(dv)
                    if d < 1e-7 { continue }
                    signed := linalg.dot(dv, tri.n)
                    if signed < 0 && b.collision_group != 0 {
                        if signed < -b.radius - 0.5 { continue }
                        b.pos += tri.n * (b.radius - signed)
                        moved = true
                    } else {
                        if d >= b.radius - 1e-4 { continue }
                        b.pos += dv / d * (b.radius - d)
                        moved = true
                    }
                }
                if !moved { break }
            }
        }
    }
    // ragdoll sockets and limits last: a world push-out above must not pull a joint apart
    for _ in 0 ..< 3 { for j in bw.angular_joints { if !bw.bodies[j.a].sleeping { project_angular_joint(bw, j) } } }
    if w != nil && len(bw.angular_joints) > 0 { ragdoll_world_pushout(bw, w) } // limits never turn a limb into the world
    // rolling resistance and sleep
    for &b in bw.bodies {
        if b.inv_mass == 0 || b.sleeping { continue }
        if b.shape != .Sphere {
            shape_rest(bw, &b, dt)
            continue
        }
        ragdoll := b.collision_group != 0
        if ragdoll { b.vel *= math.pow(f32(0.1), dt) }
        b.ang_vel *= math.pow(ragdoll ? f32(0.03) : f32(0.6), dt)
        sleep_speed := ragdoll ? max(bw.sleep_speed, 0.2) : bw.sleep_speed
        if linalg.length(b.vel) < sleep_speed && linalg.length(b.ang_vel) * b.radius < sleep_speed * 2 {
            b.rest_s += dt
            if b.rest_s >= bw.sleep_after { b.sleeping = true; b.vel = {}; b.ang_vel = {} }
        } else {
            b.rest_s = 0
        }
    }
    shape_sleep_islands(bw, shape)
    angular_sleep_islands(bw)
    body_triggers_update(bw)
}
