package voidengine

// ============================================================================
// rigid3d_query: physics materials, trigger volumes, continuous collision and
// queries against the bodies of an R3D_Body_World.
//
//   ice := ve.r3d_material_add(&bw, friction = 0.03, restitution = 0.05, friction_combine = .Min)
//   bw.bodies[puck].material = ice
//   goal := ve.r3d_trigger_add_box(&bw, {0, 1, 8}, {2, 1, 0.5})
//   ...step... for e in bw.trigger_events { if e.kind == .Enter && e.trigger == i32(goal) { ... } }
//   bw.bodies[ball].ccd = true                      // swept: never through a thin wall
//   hit := ve.r3d_bodies_raycast(&bw, eye, dir, 50)  // bodies only (world: r3d_raycast)
//   hit  = ve.r3d_bodies_sphere_cast(&bw, from, 0.2, motion)
//
// Materials: friction and restitution with a combine rule each (average,
// geometric mean, min, multiply, max). When two touching bodies disagree the
// rule later in that list wins; a side without a material offers its own
// friction / restitution. Bodies without materials keep the old rules
// (sqrt(f1 f2), max or min restitution), so nothing changes for old scenes.
//
// Triggers: boxes, spheres, capsules or hulls that report overlaps and never
// push. After every r3d_bodies_step, trigger_events holds the changes and the
// standing overlaps as Enter / Stay / Exit, sorted by trigger then body
// index (deterministic, independent of the solver's order). A trigger may
// follow a body. `layers` picks which body layers it sees (0 = all).
//
// Continuous collision (ccd = true): a body that moves more than half its
// radius in a step is swept as a sphere (its radius, or the inner radius of
// a box / hull) against the world triangles and against every other body's
// parts (conservative advancement on the exact signed distance). It stops at
// the first time of impact and bounces with the combined restitution and
// friction (a 1D impulse along the normal, shared with a dynamic body hit).
// The rest of the step's motion is dropped: it costs a few millimetres of
// travel at 300 m/s, never a tunnel.
// ============================================================================

import "core:math"
import "core:math/linalg"

R3D_Combine :: enum u8 { Average, Geometric, Min, Multiply, Max }

R3D_Phys_Material :: struct {
    friction, restitution:                 f32,
    friction_combine, restitution_combine: R3D_Combine,
}

// A material; returns the id to put in R3D_Body.material or world_material.
r3d_material_add :: proc(bw: ^R3D_Body_World, friction: f32, restitution: f32, friction_combine := R3D_Combine.Geometric, restitution_combine := R3D_Combine.Max) -> i32 {
    append(&bw.materials, R3D_Phys_Material{friction, restitution, friction_combine, restitution_combine})
    return i32(len(bw.materials))
}

r3d_combine :: proc "contextless" (a, b: f32, rule: R3D_Combine) -> f32 {
    switch rule {
    case .Average: return (a + b) * 0.5
    case .Geometric: return math.sqrt(max(a * b, 0))
    case .Min: return min(a, b)
    case .Multiply: return a * b
    case .Max: return max(a, b)
    }
    return a
}

@(private = "file")
side_material :: proc(bw: ^R3D_Body_World, B: ^R3D_Body) -> (f, e: f32, fc, ec: R3D_Combine, has: bool) {
    id := B != nil ? B.material : bw.world_material
    if id > 0 && int(id) <= len(bw.materials) {
        m := bw.materials[id - 1]
        return m.friction, m.restitution, m.friction_combine, m.restitution_combine, true
    }
    if B != nil { return B.friction, B.restitution, .Average, .Average, false }
    return -1, -1, .Average, .Average, false // the world without a material
}

// Combined friction and restitution of a contact between A and B (nil: the world).
r3d_material_combine :: proc(bw: ^R3D_Body_World, A, B: ^R3D_Body) -> (mu, e: f32) {
    fa, ea, fca, eca, ha := side_material(bw, A)
    fb, eb, fcb, ecb, hb := side_material(bw, B)
    if fb < 0 { return fa, ea } // the world has no material: the body's own values
    fc := ha && hb ? max(fca, fcb) : (ha ? fca : fcb)
    ec := ha && hb ? max(eca, ecb) : (ha ? eca : ecb)
    return r3d_combine(fa, fb, fc), r3d_combine(ea, eb, ec)
}

// ---------------------------------------------------------------------------
// Triggers
// ---------------------------------------------------------------------------

R3D_Trigger :: struct {
    shape:    R3D_Body_Shape, // Sphere, Box, Capsule or Hull
    pos:      [3]f32,         // world, or in the followed body's frame
    rot:      R3D_Quat,
    half:     [3]f32,         // box half extents; capsule: half.y
    radius:   f32,
    hull:     i32,
    layers:   u32,            // body layers it reports (0 = all)
    attach:   i32,            // body index + 1 it moves with (0 = fixed in the world)
    disabled: bool,
    count:    int,            // bodies inside after the last step
}

R3D_Trigger_Event_Kind :: enum u8 { Enter, Stay, Exit }

R3D_Trigger_Event :: struct {
    kind:    R3D_Trigger_Event_Kind,
    trigger: i32,
    body:    i32,
}

r3d_trigger_add :: proc(bw: ^R3D_Body_World, t: R3D_Trigger) -> int {
    tt := t
    if tt.rot == {} { tt.rot = R3D_QUAT_IDENTITY }
    append(&bw.triggers, tt)
    return len(bw.triggers) - 1
}

r3d_trigger_add_box :: proc(bw: ^R3D_Body_World, pos, half: [3]f32, rot := R3D_QUAT_IDENTITY, layers: u32 = 0) -> int {
    return r3d_trigger_add(bw, R3D_Trigger{shape = .Box, pos = pos, half = half, rot = rot, radius = linalg.length(half), layers = layers})
}

r3d_trigger_add_sphere :: proc(bw: ^R3D_Body_World, pos: [3]f32, radius: f32, layers: u32 = 0) -> int {
    return r3d_trigger_add(bw, R3D_Trigger{shape = .Sphere, pos = pos, radius = radius, layers = layers})
}

// Make a trigger move with a body (its pos / rot become offsets in the body's frame).
r3d_trigger_attach :: proc(bw: ^R3D_Body_World, t: int, body: int) { bw.triggers[t].attach = i32(body + 1) }

// The trigger as a stand-in body at its current world pose.
r3d_trigger_body :: proc(bw: ^R3D_Body_World, t: ^R3D_Trigger) -> (p: R3D_Body) {
    p = R3D_Body{pos = t.pos, rot = t.rot == {} ? R3D_QUAT_IDENTITY : t.rot, shape = t.shape, half = t.half, radius = t.radius, hull = t.hull}
    if t.shape == .Capsule { p.half = {t.radius, t.half.y, t.radius} }
    if t.shape == .Box { p.radius = linalg.length(t.half) }
    if t.shape == .Hull && int(t.hull) < len(bw.hulls) { h := &bw.hulls[t.hull]; p.radius = h.radius; p.half = {h.inner, h.inner, h.inner} }
    if t.attach > 0 && int(t.attach) <= len(bw.bodies) {
        B := &bw.bodies[t.attach - 1]
        q := B.rot == {} ? R3D_QUAT_IDENTITY : B.rot
        p.pos = B.pos + r3d_quat_rotate(q, t.pos)
        p.rot = r3d_quat_normalize(r3d_quat_mul(q, p.rot))
    }
    return
}

// Does a stand-in body overlap body B (any part)?
r3d_body_overlaps :: proc(bw: ^R3D_Body_World, P: ^R3D_Body, B: ^R3D_Body) -> bool {
    plo, phi := body_aabb(P)
    blo, bhi := body_aabb(B)
    if plo.x > bhi.x || blo.x > phi.x || plo.y > bhi.y || blo.y > phi.y || plo.z > bhi.z || blo.z > phi.z { return false }
    tmp := make([dynamic]Shape_Contact, context.temp_allocator)
    parts := body_parts(bw, B)
    for &Q in parts {
        clear(&tmp)
        shape_pair_contacts(bw, &tmp, 0, P, 1, &Q, 0)
        for c in tmp { if c.depth > 0 { return true } }
    }
    return false
}

// Overlaps after the step; events in (trigger, body) order.
body_triggers_update :: proc(bw: ^R3D_Body_World) {
    clear(&bw.trigger_events)
    if len(bw.triggers) == 0 && len(bw.trigger_pairs) == 0 { return }
    now := make([dynamic][2]i32, context.temp_allocator)
    for &t, ti in bw.triggers {
        t.count = 0
        if t.disabled { continue }
        P := r3d_trigger_body(bw, &t)
        for &B, bi in bw.bodies {
            if B.disabled || (t.attach > 0 && int(t.attach - 1) == bi) { continue }
            layer := B.layer == 0 ? 1 : B.layer
            if t.layers != 0 && layer & t.layers == 0 { continue }
            if r3d_body_overlaps(bw, &P, &B) { append(&now, [2]i32{i32(ti), i32(bi)}); t.count += 1 }
        }
    }
    less :: proc(a, b: [2]i32) -> bool { return a[0] < b[0] || (a[0] == b[0] && a[1] < b[1]) }
    i, k := 0, 0
    old := bw.trigger_pairs[:]
    for i < len(old) || k < len(now) {
        switch {
        case k >= len(now) || (i < len(old) && less(old[i], now[k])):
            append(&bw.trigger_events, R3D_Trigger_Event{.Exit, old[i][0], old[i][1]}); i += 1
        case i >= len(old) || less(now[k], old[i]):
            append(&bw.trigger_events, R3D_Trigger_Event{.Enter, now[k][0], now[k][1]}); k += 1
        case:
            append(&bw.trigger_events, R3D_Trigger_Event{.Stay, now[k][0], now[k][1]}); i += 1; k += 1
        }
    }
    clear(&bw.trigger_pairs)
    append(&bw.trigger_pairs, ..now[:])
}

// ---------------------------------------------------------------------------
// Casts against bodies
// ---------------------------------------------------------------------------

R3D_Body_Hit :: struct {
    hit:    bool,
    body:   int,
    t:      f32,    // ray: distance; sphere cast: fraction of the motion
    point:  [3]f32, // on the body's surface
    normal: [3]f32, // the surface normal there
}

// Signed distance from x to a part, and the closest surface point.
@(private = "file")
part_distance :: proc(bw: ^R3D_Body_World, P: ^R3D_Body, x: [3]f32) -> (d: f32, q, n: [3]f32) {
    #partial switch P.shape {
    case .Sphere:
        v := x - P.pos
        l := linalg.length(v)
        n = l > 1e-9 ? v / l : {0, 1, 0}
        return l - P.radius, P.pos + n * P.radius, n
    case .Capsule:
        p0, p1 := r3d_body_capsule_ends(P)
        ab := p1 - p0
        t := clamp(linalg.dot(x - p0, ab) / max(linalg.dot(ab, ab), 1e-12), 0, 1)
        c := p0 + ab * t
        v := x - c
        l := linalg.length(v)
        n = l > 1e-9 ? v / l : {0, 1, 0}
        return l - P.radius, c + n * P.radius, n
    case .Box, .Hull:
        V := convex_view(bw, P)
        cq, inside, fn, fd := convex_closest(&V, x)
        if inside { return -fd, x - fn * fd, fn }
        v := x - cq
        l := linalg.length(v)
        return l, cq, l > 1e-9 ? v / l : {0, 1, 0}
    }
    return max(f32), {}, {}
}

// Sweep a sphere (radius r, may be 0: a ray) along motion against one part by
// conservative advancement. t is the fraction of the motion.
@(private = "file")
part_sweep :: proc(bw: ^R3D_Body_World, P: ^R3D_Body, from: [3]f32, r: f32, motion: [3]f32) -> (t: f32, point, n: [3]f32, ok: bool) {
    ml := linalg.length(motion)
    if ml < 1e-9 { return }
    for it in 0 ..< 64 {
        x := from + motion * t
        d, q, nn := part_distance(bw, P, x)
        d -= r
        if d <= 1e-4 {
            if it == 0 && linalg.dot(nn, motion) >= 0 { return } // starts inside, moving out
            return t, q, nn, true
        }
        closing := ml // advance by the full distance along the motion (conservative)
        t += d / closing
        if t > 1 { return }
    }
    return
}

// Ray against a convex view (exact: clip against the face planes).
@(private = "file")
ray_convex :: proc(V: ^Convex_View, o, dir: [3]f32, max_t: f32) -> (t: f32, n: [3]f32, ok: bool) {
    tmin, tmax := f32(0), max_t
    enter := -1
    for f in 0 ..< len(V.faces) {
        nf := V.normals[f]
        p0 := V.verts[V.face_verts[V.faces[f].first]]
        denom := linalg.dot(nf, dir)
        dist := linalg.dot(nf, o - p0)
        if abs(denom) < 1e-12 {
            if dist > 0 { return }
            continue
        }
        tt := -dist / denom
        if denom < 0 { if tt > tmin { tmin, enter = tt, f } } else { tmax = min(tmax, tt) }
        if tmin > tmax { return }
    }
    if enter < 0 { return } // starts inside
    return tmin, V.normals[enter], true
}

@(private = "file")
query_skip :: proc(B: ^R3D_Body, bi, skip: int, layers: u32) -> bool {
    if B.disabled || bi == skip { return true }
    layer := B.layer == 0 ? 1 : B.layer
    return layers != 0 && layer & layers == 0
}

// First body hit by a ray (dir need not be unit; t is in units of |dir|... of
// distance when dir is unit). layers: body layers to test (0 = all).
r3d_bodies_raycast :: proc(bw: ^R3D_Body_World, origin, dir: [3]f32, max_dist: f32, layers: u32 = 0, skip: int = -1) -> (res: R3D_Body_Hit) {
    d := linalg.normalize0(dir)
    if d == {} { return }
    res.t = max_dist
    for &B, bi in bw.bodies {
        if query_skip(&B, bi, skip, layers) { continue }
        // bounding sphere first
        oc := origin - B.pos
        bdist := linalg.dot(oc, d)
        if linalg.dot(oc, oc) - bdist * bdist > B.radius * B.radius * 1.0001 + 1e-6 && B.shape != .Capsule { continue }
        parts := body_parts(bw, &B)
        for &P in parts {
            t: f32
            n: [3]f32
            ok: bool
            #partial switch P.shape {
            case .Sphere:
                t, ok = ray3d_sphere(Ray3D{origin = origin, dir = d}, P.pos, P.radius)
                if ok { n = linalg.normalize0(origin + d * t - P.pos) }
            case .Box, .Hull:
                V := convex_view(bw, &P)
                t, n, ok = ray_convex(&V, origin, d, res.t)
            case .Capsule:
                f: f32
                f, _, n, ok = part_sweep(bw, &P, origin, 0, d * res.t)
                t = f * res.t
            }
            if ok && t >= 0 && (t < res.t || !res.hit && t == res.t) {
                res = R3D_Body_Hit{hit = true, body = bi, t = t, point = origin + d * t, normal = n}
            }
        }
    }
    if !res.hit { res.t = max_dist }
    return
}

// First body a sphere of radius r meets moving from `from` along motion (t = fraction).
r3d_bodies_sphere_cast :: proc(bw: ^R3D_Body_World, from: [3]f32, r: f32, motion: [3]f32, layers: u32 = 0, skip: int = -1) -> (res: R3D_Body_Hit) {
    res.t = 1
    lo := linalg.min(from, from + motion) - r
    hi := linalg.max(from, from + motion) + r
    for &B, bi in bw.bodies {
        if query_skip(&B, bi, skip, layers) { continue }
        blo, bhi := body_aabb(&B)
        if lo.x > bhi.x || blo.x > hi.x || lo.y > bhi.y || blo.y > hi.y || lo.z > bhi.z || blo.z > hi.z { continue }
        parts := body_parts(bw, &B)
        for &P in parts {
            t, q, n, ok := part_sweep(bw, &P, from, r, motion)
            if ok && (t < res.t || !res.hit && t == res.t) { res = R3D_Body_Hit{hit = true, body = bi, t = t, point = q, normal = n} }
        }
    }
    if !res.hit { res.t = 1 }
    return
}

// ---------------------------------------------------------------------------
// Continuous collision
// ---------------------------------------------------------------------------

// The radius a body is swept with.
r3d_body_ccd_radius :: proc(b: ^R3D_Body) -> f32 {
    switch b.shape {
    case .Sphere, .Capsule: return b.radius
    case .Box: return min(b.half.x, b.half.y, b.half.z)
    case .Hull: return b.half.x
    case .Compound: return b.radius * 0.25
    }
    return b.radius
}

// Move body i by its velocity, swept: stops at the first hit and bounces.
// false = slow enough for the speculative contacts (the caller integrates).
body_ccd_move :: proc(bw: ^R3D_Body_World, w: ^R3D_Collision_World, i: int, dt: f32) -> bool {
    b := &bw.bodies[i]
    motion := b.vel * dt
    r := r3d_body_ccd_radius(b)
    ml := linalg.length(motion)
    if ml < r * 0.5 || r <= 0 { return false }
    best := f32(1)
    n: [3]f32
    hit_body := -1
    if w != nil {
        h := r3d_sweep_sphere(w, b.pos, r, motion, bw.mask)
        if h.hit && h.t < best { best, n = h.t, h.normal }
    }
    lo := linalg.min(b.pos, b.pos + motion) - r
    hi := linalg.max(b.pos, b.pos + motion) + r
    for &O, j in bw.bodies {
        if j == i || O.disabled || !r3d_bodies_collide(b, &O) { continue }
        blo, bhi := body_aabb(&O)
        if lo.x > bhi.x || blo.x > hi.x || lo.y > bhi.y || blo.y > hi.y || lo.z > bhi.z || blo.z > hi.z { continue }
        parts := body_parts(bw, &O)
        for &P in parts {
            t, _, nn, ok := part_sweep(bw, &P, b.pos, r, motion)
            if ok && t < best { best, n, hit_body = t, nn, j }
        }
    }
    if best >= 1 { return false }
    b.pos += motion * best + n * 0.001
    O: ^R3D_Body = hit_body >= 0 ? &bw.bodies[hit_body] : nil
    if O != nil && O.sleeping && O.inv_mass > 0 { r3d_body_wake(O) }
    inv_o: f32 = O != nil ? O.inv_mass : 0
    vrel := b.vel - (O != nil ? O.vel : [3]f32{})
    vn := linalg.dot(vrel, n)
    if vn < 0 {
        mu, e := r3d_material_combine(bw, b, O)
        if O != nil && b.material == 0 && O.material == 0 { mu, e = math.sqrt(b.friction * O.friction), max(b.restitution, O.restitution) }
        jn := -(1 + e) * vn / (b.inv_mass + inv_o)
        b.vel += n * jn * b.inv_mass
        if O != nil { O.vel -= n * jn * inv_o }
        vt := vrel - n * vn
        st := linalg.length(vt)
        if st > 1e-6 {
            jt := min(st / (b.inv_mass + inv_o), mu * jn)
            b.vel -= vt / st * jt * b.inv_mass
            if O != nil { O.vel += vt / st * jt * inv_o }
        }
    }
    bw.ccd_hits += 1
    return true
}
