package voidengine

// ============================================================================
// rigid3d_shapes — boxes and capsules for rigid3d (crates, pillars, planks,
// logs, barrels on their side). They collide with each other, with spheres and
// with the static collision world (any triangle mesh or heightfield in an
// R3D_Collision_World: level geometry is a static mesh collider).
//
//   crate := ve.r3d_body_add_box(&bw, {0, 2, 0}, {0.5, 0.5, 0.5}, mass = 20)
//   log   := ve.r3d_body_add_capsule(&bw, {2, 1, 0}, radius = 0.2, half_height = 0.8, mass = 30)
//   ve.r3d_bodies_step(&bw, &world, 1.0 / 60)
//   m := ve.r3d_body_matrix(&bw.bodies[crate])   // draw with this
//
// Contacts: box-box by separating axes with the incident face clipped against
// the reference face (up to four points), edge-edge as one point; capsules as
// their segment (end caps plus the closest point); against world triangles the
// box corners over a triangle and triangle corners inside the box. Contacts
// are speculative (found a little before touching, so fast bodies do not pass
// through) and solved with sequential impulses: accumulated and clamped normal
// and friction impulses, warm started from the last step by contact position,
// a small Baumgarte push for penetration. That and shape_iterations passes
// keep stacks standing; bodies at rest sleep and wake when touched.
// Deterministic for the same inputs (fixed body and contact order).
// ============================================================================

import "core:math"
import "core:math/linalg"

R3D_Body_Shape :: enum u8 { Sphere, Box, Capsule, Hull, Compound } // Hull, Compound: rigid3d_hull.odin

SHAPE_SLOP :: f32(0.004)     // penetration left alone (no jitter at rest)
SHAPE_BAUMGARTE :: f32(0.2)  // share of the remaining penetration pushed out per step
SHAPE_MARGIN :: f32(0.02)    // contacts are kept this far before touching (plus travel)
SHAPE_MAX_PUSH :: f32(3)     // m/s cap on the penetration push

// A box: half extents, mass in kg (0 = static), rotation.
r3d_body_add_box :: proc(bw: ^R3D_Body_World, pos: [3]f32, half: [3]f32, mass: f32 = 1, rot := R3D_QUAT_IDENTITY, vel: [3]f32 = {}) -> int {
    b := R3D_Body{pos = pos, vel = vel, shape = .Box, half = half, rot = rot,
                  radius = linalg.length(half), restitution = 0.1, friction = 0.6}
    if mass > 0 {
        b.inv_mass = 1 / mass
        x, y, z := half.x * half.x, half.y * half.y, half.z * half.z
        b.inv_inertia = {3 / (mass * (y + z)), 3 / (mass * (x + z)), 3 / (mass * (x + y))}
    }
    append(&bw.bodies, b)
    return len(bw.bodies) - 1
}

// A capsule along its local y: a segment of 2 * half_height with hemispherical
// caps of radius (total length 2 * (half_height + radius)).
r3d_body_add_capsule :: proc(bw: ^R3D_Body_World, pos: [3]f32, radius, half_height: f32, mass: f32 = 1, rot := R3D_QUAT_IDENTITY, vel: [3]f32 = {}) -> int {
    b := R3D_Body{pos = pos, vel = vel, shape = .Capsule, half = {radius, half_height, radius}, rot = rot,
                  radius = radius, restitution = 0.1, friction = 0.6}
    if mass > 0 {
        b.inv_mass = 1 / mass
        r, h := radius, half_height
        // a cylinder plus two half spheres, by volume
        vc := math.PI * r * r * 2 * h
        vs := 4.0 / 3.0 * math.PI * r * r * r
        mc := mass * vc / (vc + vs)
        ms := mass - mc
        iy := mc * r * r / 2 + ms * 0.4 * r * r
        ix := mc * (r * r / 4 + h * h / 3) + ms * (0.4 * r * r + h * h + 0.75 * h * r)
        b.inv_inertia = {1 / ix, 1 / iy, 1 / ix}
    }
    append(&bw.bodies, b)
    return len(bw.bodies) - 1
}

// World matrix of a body (position and rotation; spheres too).
r3d_body_matrix :: proc(b: ^R3D_Body) -> linalg.Matrix4f32 {
    return r3d_trs_matrix(R3D_Trs{t = b.pos, r = body_rot(b), s = {1, 1, 1}})
}

// A capsule's segment end points (world).
r3d_body_capsule_ends :: proc(b: ^R3D_Body) -> (p0, p1: [3]f32) {
    ax := r3d_quat_rotate(body_rot(b), {0, b.half.y, 0})
    return b.pos - ax, b.pos + ax
}

// Do two bodies collide? Not in one nonzero collision group (a ragdoll), and
// each one's layer is in the other's mask (layer 0 = layer 1, mask 0 = all).
r3d_bodies_collide :: proc "contextless" (A, B: ^R3D_Body) -> bool {
    if A.collision_group != 0 && A.collision_group == B.collision_group { return false }
    la, lb := A.layer == 0 ? 1 : A.layer, B.layer == 0 ? 1 : B.layer
    ma, mb := A.layer_mask == 0 ? max(u32) : A.layer_mask, B.layer_mask == 0 ? max(u32) : B.layer_mask
    return la & mb != 0 && lb & ma != 0
}

@(private="file")
body_rot :: proc(b: ^R3D_Body) -> R3D_Quat {
    return b.rot == {} ? R3D_QUAT_IDENTITY : b.rot
}

// inverse mass in the solver: sleeping bodies hold still like static ones
@(private="file")
solver_inv_mass :: proc(b: ^R3D_Body) -> f32 { return b == nil || b.sleeping ? 0 : b.inv_mass }

// world inverse inertia times v
@(private="file")
inv_inertia_mul :: proc(b: ^R3D_Body, v: [3]f32) -> [3]f32 {
    if solver_inv_mass(b) == 0 { return {} }
    q := body_rot(b)
    l := r3d_quat_rotate(r3d_quat_conj(q), v)
    return r3d_quat_rotate(q, l * b.inv_inertia)
}

@(private="file")
box_axes :: proc(b: ^R3D_Body) -> (ax: [3][3]f32) {
    q := body_rot(b)
    ax[0] = r3d_quat_rotate(q, {1, 0, 0})
    ax[1] = r3d_quat_rotate(q, {0, 1, 0})
    ax[2] = r3d_quat_rotate(q, {0, 0, 1})
    return
}

body_aabb :: proc(b: ^R3D_Body) -> (lo, hi: [3]f32) {
    e: [3]f32
    switch b.shape {
    case .Sphere, .Hull, .Compound: e = {b.radius, b.radius, b.radius} // hulls / compounds: their bounding sphere
    case .Box:
        ax := box_axes(b)
        for i in 0 ..< 3 { e += linalg.abs(ax[i]) * b.half[i] }
    case .Capsule:
        p0, p1 := r3d_body_capsule_ends(b)
        lo = linalg.min(p0, p1) - b.radius
        hi = linalg.max(p0, p1) + b.radius
        return
    }
    return b.pos - e, b.pos + e
}

// ---------------------------------------------------------------------------
// Contacts
// ---------------------------------------------------------------------------

Shape_Contact :: struct {
    a, b:    int,    // b = -1: the world
    p:       [3]f32, // world point
    n:       [3]f32, // unit, from b toward a (a is pushed along n)
    depth:   f32,    // > 0 penetrating, < 0 a gap (speculative)
    // solver state
    ra, rb:  [3]f32,
    t1, t2:  [3]f32,
    mn, mt1, mt2: f32, // effective masses
    bias:    f32,      // target normal speed: push out, close a gap, bounce
    jn, jt1, jt2: f32, // accumulated impulses
}

// Kept per pair in a fixed order (lower body index first, its local point),
// so a contact whose roles swap between steps still finds its impulses.
Shape_Contact_Cache :: struct {
    lo, hi:       int,
    local:        [3]f32,
    jn, jt1, jt2: f32,
}

@(private="file")
cache_key :: proc(bw: ^R3D_Body_World, c: ^Shape_Contact) -> (lo, hi: int, local: [3]f32, swapped: bool) {
    lo, hi = c.a, c.b
    if c.b >= 0 && c.b < c.a { lo, hi, swapped = c.b, c.a, true }
    L := &bw.bodies[lo]
    local = r3d_quat_rotate(r3d_quat_conj(body_rot(L)), c.p - L.pos)
    return
}

add_contact_ex :: proc(out: ^[dynamic]Shape_Contact, a, b: int, p, n: [3]f32, depth: f32) { add_contact(out, a, b, p, n, depth) }

@(private="file")
add_contact :: proc(out: ^[dynamic]Shape_Contact, a, b: int, p, n: [3]f32, depth: f32) {
    // one contact per spot: merge points of the same pair a few mm apart (meshes repeat corners)
    for &c in out[:] {
        if c.a == a && c.b == b && linalg.length2(c.p - p) < 1e-5 && linalg.dot(c.n, n) > 0.95 {
            if depth > c.depth { c.n, c.depth = n, depth }
            return
        }
    }
    append(out, Shape_Contact{a = a, b = b, p = p, n = n, depth = depth})
}

// closest point on a box (and, from inside, the nearest face)
@(private="file")
box_closest :: proc(b: ^R3D_Body, ax: [3][3]f32, x: [3]f32) -> (q: [3]f32, inside: bool, face_n: [3]f32, face_d: f32) {
    d := x - b.pos
    l: [3]f32
    for i in 0 ..< 3 { l[i] = linalg.dot(d, ax[i]) }
    c := linalg.clamp(l, -b.half, b.half)
    inside = c == l
    q = b.pos
    for i in 0 ..< 3 { q += ax[i] * c[i] }
    if inside {
        face_d = max(f32)
        for i in 0 ..< 3 {
            dd := b.half[i] - abs(l[i])
            if dd < face_d { face_d = dd; face_n = ax[i] * (l[i] < 0 ? -1 : 1) }
        }
    }
    return
}

// a ball of radius r at x (body a) against box b
@(private="file")
ball_box :: proc(out: ^[dynamic]Shape_Contact, a: int, x: [3]f32, r: f32, b: int, B: ^R3D_Body, ax: [3][3]f32, margin: f32, swap := false) {
    q, inside, fn, fd := box_closest(B, ax, x)
    n: [3]f32
    depth: f32
    if inside {
        n, depth = fn, r + fd
        q = x - fn * fd // on the face
    } else {
        d := linalg.length(x - q)
        if d - r > margin || d < 1e-7 { return }
        n, depth = (x - q) / d, r - d
    }
    p := q + n * (depth * 0.5) // between the surfaces
    if swap { add_contact(out, b, a, p, -n, depth) } else { add_contact(out, a, b, p, n, depth) }
}

@(private="file")
closest_on_segment :: proc(p0, p1, x: [3]f32) -> (q: [3]f32, t: f32) {
    d := p1 - p0
    l2 := linalg.dot(d, d)
    t = l2 > 1e-12 ? clamp(linalg.dot(x - p0, d) / l2, 0, 1) : 0
    return p0 + d * t, t
}

// closest points between segments p0p1 and q0q1
@(private="file")
segment_segment :: proc(p0, p1, q0, q1: [3]f32) -> (a, b: [3]f32) {
    d1, d2, r := p1 - p0, q1 - q0, p0 - q0
    aa, ee, f := linalg.dot(d1, d1), linalg.dot(d2, d2), linalg.dot(d2, r)
    s, t: f32
    if aa <= 1e-12 && ee <= 1e-12 { return p0, q0 }
    if aa <= 1e-12 {
        t = clamp(f / ee, 0, 1)
    } else {
        c := linalg.dot(d1, r)
        if ee <= 1e-12 {
            s = clamp(-c / aa, 0, 1)
        } else {
            bb := linalg.dot(d1, d2)
            den := aa * ee - bb * bb
            s = den > 1e-12 ? clamp((bb * f - c * ee) / den, 0, 1) : 0
            t = (bb * s + f) / ee
            if t < 0 { t = 0; s = clamp(-c / aa, 0, 1) } else if t > 1 { t = 1; s = clamp((bb - c) / aa, 0, 1) }
        }
    }
    return p0 + d1 * s, q0 + d2 * t
}

// two balls (a at x, b at y)
@(private="file")
ball_ball :: proc(out: ^[dynamic]Shape_Contact, a: int, x: [3]f32, ra: f32, b: int, y: [3]f32, rb: f32, margin: f32) {
    dv := x - y
    d := linalg.length(dv)
    if d - ra - rb > margin || d < 1e-7 { return }
    n := dv / d
    depth := ra + rb - d
    add_contact(out, a, b, y + n * (rb - depth * 0.5), n, depth)
}

// The point of segment p0p1 nearest a convex set, by ternary search on the
// (convex) distance; dist returns the distance from a point.
@(private="file")
segment_nearest :: proc(p0, p1: [3]f32, data: rawptr, dist: proc(data: rawptr, x: [3]f32) -> f32) -> f32 {
    lo, hi: f32 = 0, 1
    for _ in 0 ..< 24 {
        m1 := lo + (hi - lo) / 3
        m2 := hi - (hi - lo) / 3
        if dist(data, linalg.lerp(p0, p1, m1)) <= dist(data, linalg.lerp(p0, p1, m2)) { hi = m2 } else { lo = m1 }
    }
    return (lo + hi) / 2
}

@(private="file")
Box_Ref :: struct { b: ^R3D_Body, ax: [3][3]f32 }

@(private="file")
capsule_box :: proc(out: ^[dynamic]Shape_Contact, a: int, A: ^R3D_Body, b: int, B: ^R3D_Body, margin: f32) {
    p0, p1 := r3d_body_capsule_ends(A)
    ref := Box_Ref{B, box_axes(B)}
    ball_box(out, a, p0, A.radius, b, B, ref.ax, margin)
    ball_box(out, a, p1, A.radius, b, B, ref.ax, margin)
    t := segment_nearest(p0, p1, &ref, proc(data: rawptr, x: [3]f32) -> f32 {
        r := cast(^Box_Ref)data
        q, inside, _, fd := box_closest(r.b, r.ax, x)
        return inside ? -fd : linalg.length(x - q)
    })
    if t > 0.05 && t < 0.95 { ball_box(out, a, linalg.lerp(p0, p1, t), A.radius, b, B, ref.ax, margin) }
}

@(private="file")
capsule_capsule :: proc(out: ^[dynamic]Shape_Contact, a: int, A: ^R3D_Body, b: int, B: ^R3D_Body, margin: f32) {
    a0, a1 := r3d_body_capsule_ends(A)
    b0, b1 := r3d_body_capsule_ends(B)
    x, y := segment_segment(a0, a1, b0, b1)
    ball_ball(out, a, x, A.radius, b, y, B.radius, margin)
    // side by side: the end caps too, so parallel capsules rest on two points
    for e in ([2][3]f32{a0, a1}) { q, _ := closest_on_segment(b0, b1, e); ball_ball(out, a, e, A.radius, b, q, B.radius, margin) }
    for e in ([2][3]f32{b0, b1}) { q, _ := closest_on_segment(a0, a1, e); ball_ball(out, a, q, A.radius, b, e, B.radius, margin) }
}

// Box against box: separating axes, then face clipping or an edge pair.
@(private="file")
box_box :: proc(out: ^[dynamic]Shape_Contact, a: int, A: ^R3D_Body, b: int, B: ^R3D_Body, margin: f32) {
    axA, axB := box_axes(A), box_axes(B)
    d := B.pos - A.pos
    proj :: proc(ax: [3][3]f32, h: [3]f32, l: [3]f32) -> f32 {
        return abs(linalg.dot(ax[0], l)) * h[0] + abs(linalg.dot(ax[1], l)) * h[1] + abs(linalg.dot(ax[2], l)) * h[2]
    }
    best_face, best_edge := max(f32), max(f32)
    face_axis, edge_i, edge_j := -1, -1, -1
    face_l, edge_l: [3]f32
    for k in 0 ..< 6 {
        l := k < 3 ? axA[k] : axB[k - 3]
        o := proj(axA, A.half, l) + proj(axB, B.half, l) - abs(linalg.dot(d, l))
        if o < -margin { return }
        // B's faces only when clearly better: the reference box must not flip between steps
        if o < best_face - (k >= 3 ? 0.002 : 0) { best_face, face_axis, face_l = o, k, l }
    }
    for i in 0 ..< 3 {
        for j in 0 ..< 3 {
            l := linalg.cross(axA[i], axB[j])
            ll := linalg.length(l)
            if ll < 1e-4 { continue }
            l /= ll
            o := proj(axA, A.half, l) + proj(axB, B.half, l) - abs(linalg.dot(d, l))
            if o < -margin { return }
            if o < best_edge { best_edge, edge_i, edge_j, edge_l = o, i, j, l }
        }
    }
    if edge_i >= 0 && best_edge < 0.95 * best_face - 0.01 {
        // edge against edge: one point between the two closest edges
        n := edge_l
        if linalg.dot(n, d) < 0 { n = -n } // from A toward B
        pa, pb := A.pos, B.pos
        for k in 0 ..< 3 {
            if k != edge_i { pa += axA[k] * A.half[k] * (linalg.dot(axA[k], n) > 0 ? 1 : -1) }
            if k != edge_j { pb += axB[k] * B.half[k] * (linalg.dot(axB[k], n) > 0 ? -1 : 1) }
        }
        ea, eb := axA[edge_i] * A.half[edge_i], axB[edge_j] * B.half[edge_j]
        x, y := segment_segment(pa - ea, pa + ea, pb - eb, pb + eb)
        add_contact(out, b, a, (x + y) * 0.5, n, best_edge)
        return
    }
    // face: reference box owns the axis, the other box's most opposed face is clipped to it
    ref, inc := A, B
    ri, ii := a, b
    rax, iax := axA, axB
    fi := face_axis
    if face_axis >= 3 { ref, inc, ri, ii, rax, iax, fi = B, A, b, a, axB, axA, face_axis - 3 }
    n := face_l
    if linalg.dot(n, inc.pos - ref.pos) < 0 { n = -n } // from the reference toward the incident box
    // incident face: the face of inc whose normal is most against n
    best: f32 = max(f32)
    ij := 0
    isign: f32 = 1
    for k in 0 ..< 3 {
        dd := linalg.dot(iax[k], n)
        if -abs(dd) < best { best = -abs(dd); ij = k; isign = dd > 0 ? -1 : 1 }
    }
    u, v := (ij + 1) % 3, (ij + 2) % 3
    fc := inc.pos + iax[ij] * inc.half[ij] * isign
    poly: [16][3]f32
    np := 4
    poly[0] = fc + iax[u] * inc.half[u] + iax[v] * inc.half[v]
    poly[1] = fc - iax[u] * inc.half[u] + iax[v] * inc.half[v]
    poly[2] = fc - iax[u] * inc.half[u] - iax[v] * inc.half[v]
    poly[3] = fc + iax[u] * inc.half[u] - iax[v] * inc.half[v]
    // clip against the reference face's four side planes
    for k in 0 ..< 3 {
        if k == fi { continue }
        for sgn in ([2]f32{1, -1}) {
            pn := rax[k] * sgn
            off := linalg.dot(pn, ref.pos) + ref.half[k]
            tmp: [16][3]f32
            nt := 0
            for i in 0 ..< np {
                p, q := poly[i], poly[(i + 1) % np]
                dp, dq := linalg.dot(pn, p) - off, linalg.dot(pn, q) - off
                if dp <= 0 && nt < 16 { tmp[nt] = p; nt += 1 }
                if (dp <= 0) != (dq <= 0) && nt < 16 { tmp[nt] = p + (q - p) * (dp / (dp - dq)); nt += 1 }
            }
            poly, np = tmp, nt
            if np == 0 { return }
        }
    }
    face := ref.pos + n * ref.half[fi]
    // keep at most four points, spread out, the deepest first
    pts: [16][3]f32
    dep: [16]f32
    m := 0
    for i in 0 ..< np {
        s := linalg.dot(poly[i] - face, n)
        if s > margin { continue }
        pts[m], dep[m] = poly[i], -s
        m += 1
    }
    if m == 0 { return }
    keep: [4]int = {-1, -1, -1, -1}
    nk := 0
    if m <= 4 {
        for i in 0 ..< m { keep[i] = i }
        nk = m
    } else {
        k0 := 0
        for i in 1 ..< m { if dep[i] > dep[k0] { k0 = i } }
        keep[0] = k0
        nk = 1
        for nk < 4 {
            far, fd := -1, f32(-1)
            for i in 0 ..< m {
                used := false
                for j in 0 ..< nk { if keep[j] == i { used = true } }
                if used { continue }
                md := max(f32)
                for j in 0 ..< nk { md = min(md, linalg.length2(pts[i] - pts[keep[j]])) }
                if md > fd { far, fd = i, md }
            }
            if far < 0 { break }
            keep[nk] = far
            nk += 1
        }
    }
    for i in 0 ..< nk {
        k := keep[i]
        add_contact(out, ii, ri, pts[k] + n * (dep[k] * 0.5), n, dep[k])
    }
}

@(private="file")
Tri_Ref :: struct { a, b, c: [3]f32 }

// a body against one world triangle (one-sided: the body's centre must be in front)
@(private="file")
body_tri :: proc(bw: ^R3D_Body_World, out: ^[dynamic]Shape_Contact, i: int, B: ^R3D_Body, tri: ^R3D_Tri, margin: f32) {
    // Centres of jointed capsules can cross a thin floor while an endpoint
    // still needs contact. Reject only bodies wholly beyond their own reach.
    centre_side := linalg.dot(B.pos - tri.a, tri.n)
    if B.collision_group == 0 && centre_side <= 0 { return } // legacy one-sided prop contact
    reach := B.radius + (B.shape == .Capsule ? B.half.y : linalg.length(B.half))
    if B.shape == .Hull { reach = B.radius }
    if centre_side < -reach { return }
    switch B.shape {
    case .Compound: // its parts meet the world one by one (shape_contacts_gather)
    case .Hull:
        V := convex_view(bw, B)
        hull_tri(out, i, &V, B.half.x, tri, margin)
    case .Sphere: // spheres meet the world in rigid3d.odin (compound parts: sphere_tri)
    case .Capsule:
        p0, p1 := r3d_body_capsule_ends(B)
        ref := Tri_Ref{tri.a, tri.b, tri.c}
        ends := [3][3]f32{p0, p1, {}}
        n_ends := 2
        t := segment_nearest(p0, p1, &ref, proc(data: rawptr, x: [3]f32) -> f32 {
            r := cast(^Tri_Ref)data
            return linalg.length(x - r3d_closest_point_tri(x, r.a, r.b, r.c))
        })
        if t > 0.05 && t < 0.95 { ends[2] = linalg.lerp(p0, p1, t); n_ends = 3 }
        for e in ends[:n_ends] {
            q := r3d_closest_point_tri(e, tri.a, tri.b, tri.c)
            dv := e - q
            d := linalg.length(dv)
            signed := linalg.dot(dv, tri.n)
            n := d > 1e-6 ? dv / d : tri.n
            depth := B.radius - d
            if signed < 0 && B.collision_group != 0 {
                if signed < -B.radius - 0.5 { continue }
                n, depth = tri.n, B.radius - signed
            } else if d - B.radius > margin { continue }
            add_contact(out, i, -1, q + n * (depth * 0.5), n, depth)
        }
    case .Box:
        ax := box_axes(B)
        lim := min(B.half.x, B.half.y, B.half.z) // deeper than this is the other side of a thin wall
        // box corners over the triangle
        for c in 0 ..< 8 {
            v := B.pos
            for k in 0 ..< 3 { v += ax[k] * B.half[k] * ((c >> uint(k)) & 1 == 1 ? 1 : -1) }
            s := linalg.dot(v - tri.a, tri.n)
            if s > margin || s < -lim { continue }
            q := v - tri.n * s
            if linalg.length2(r3d_closest_point_tri(q, tri.a, tri.b, tri.c) - q) > 1e-8 { continue }
            add_contact(out, i, -1, v - tri.n * (s * 0.5), tri.n, -s)
        }
        // triangle corners inside the box (a box on a ridge or a peak)
        for v in ([3][3]f32{tri.a, tri.b, tri.c}) {
            _, inside, fn, fd := box_closest(B, ax, v)
            if !inside { continue }
            add_contact(out, i, -1, v, -fn, fd)
        }
    }
}

// A moving body that reaches a sleeping one wakes it, and through it the
// sleeping bodies it rests on or carries (a hit stack wakes as a whole).
@(private="file")
shape_wake_touched :: proc(bw: ^R3D_Body_World, dt: f32) {
    n := len(bw.bodies)
    for changed := true; changed; {
        changed = false
        for i in 0 ..< n {
            A := &bw.bodies[i]
            if A.inv_mass == 0 || A.sleeping { continue }
            alo, ahi := body_aabb(A)
            m := 0.01 + linalg.length(A.vel) * dt
            for j in 0 ..< n {
                B := &bw.bodies[j]
                if !B.sleeping || (A.shape == .Sphere && B.shape == .Sphere) { continue }
                blo, bhi := body_aabb(B)
                if alo.x > bhi.x + m || blo.x > ahi.x + m || alo.y > bhi.y + m || blo.y > ahi.y + m ||
                   alo.z > bhi.z + m || blo.z > ahi.z + m { continue }
                r3d_body_wake(B)
                changed = true
            }
        }
    }
}

// Contacts between two parts (bodies, or parts of compounds standing in for
// their body): every pair of Sphere, Box, Capsule and Hull.
shape_pair_contacts :: proc(bw: ^R3D_Body_World, out: ^[dynamic]Shape_Contact, i: int, A: ^R3D_Body, j: int, B: ^R3D_Body, margin: f32) {
    sa, sb := A.shape, B.shape
    switch {
    case sa == .Box && sb == .Box: box_box(out, i, A, j, B, margin)
    case sa == .Sphere && sb == .Sphere: ball_ball(out, i, A.pos, A.radius, j, B.pos, B.radius, margin)
    case sa == .Sphere && sb == .Box: ball_box(out, i, A.pos, A.radius, j, B, box_axes(B), margin)
    case sa == .Box && sb == .Sphere: ball_box(out, j, B.pos, B.radius, i, A, box_axes(A), margin)
    case sa == .Capsule && sb == .Box: capsule_box(out, i, A, j, B, margin)
    case sa == .Box && sb == .Capsule: capsule_box(out, j, B, i, A, margin)
    case sa == .Capsule && sb == .Capsule: capsule_capsule(out, i, A, j, B, margin)
    case sa == .Capsule && sb == .Sphere:
        p0, p1 := r3d_body_capsule_ends(A)
        q, _ := closest_on_segment(p0, p1, B.pos)
        ball_ball(out, j, B.pos, B.radius, i, q, A.radius, margin)
    case sa == .Sphere && sb == .Capsule:
        p0, p1 := r3d_body_capsule_ends(B)
        q, _ := closest_on_segment(p0, p1, A.pos)
        ball_ball(out, i, A.pos, A.radius, j, q, B.radius, margin)
    case (sa == .Hull || sa == .Box) && (sb == .Hull || sb == .Box):
        VA, VB := convex_view(bw, A), convex_view(bw, B)
        convex_convex(out, i, &VA, j, &VB, margin)
    case sa == .Sphere && sb == .Hull: V := convex_view(bw, B); ball_convex(out, i, A.pos, A.radius, j, &V, margin)
    case sa == .Hull && sb == .Sphere: V := convex_view(bw, A); ball_convex(out, j, B.pos, B.radius, i, &V, margin)
    case sa == .Capsule && sb == .Hull: V := convex_view(bw, B); capsule_convex(out, i, A, j, &V, margin)
    case sa == .Hull && sb == .Capsule: V := convex_view(bw, A); capsule_convex(out, j, B, i, &V, margin)
    }
}

// The parts of a body: itself, or a compound's parts as stand-in bodies.
body_parts :: proc(bw: ^R3D_Body_World, B: ^R3D_Body) -> []R3D_Body {
    if B.shape != .Compound {
        one := make([]R3D_Body, 1, context.temp_allocator)
        one[0] = B^
        return one
    }
    n := len(bw.compounds[B.compound].parts)
    parts := make([]R3D_Body, n, context.temp_allocator)
    for k in 0 ..< n { parts[k] = compound_proxy(bw, B, k) }
    return parts
}

// All contacts that involve a box, capsule, hull or compound (sphere-only pairs stay in rigid3d.odin).
shape_contacts_gather :: proc(bw: ^R3D_Body_World, w: ^R3D_Collision_World, dt: f32) -> []Shape_Contact {
    out := make([dynamic]Shape_Contact, context.temp_allocator)
    shape_wake_touched(bw, dt)
    n := len(bw.bodies)
    for i in 0 ..< n {
        A := &bw.bodies[i]
        if A.shape == .Sphere || A.inv_mass == 0 || A.sleeping || w == nil { continue }
        margin := SHAPE_MARGIN + linalg.length(A.vel) * dt
        lo, hi := body_aabb(A)
        tris := r3d_world_gather(w, lo - margin, hi + margin, bw.mask)
        if A.shape == .Compound {
            parts := body_parts(bw, A)
            for &tri in tris {
                for &P in parts {
                    if P.shape == .Sphere { sphere_tri(&out, i, P.pos, P.radius, &tri, margin) } else { body_tri(bw, &out, i, &P, &tri, margin) }
                }
            }
            continue
        }
        for &tri in tris { body_tri(bw, &out, i, A, &tri, margin) }
    }
    for i in 0 ..< n {
        A := &bw.bodies[i]
        alo, ahi := body_aabb(A)
        for j in i + 1 ..< n {
            B := &bw.bodies[j]
            if A.disabled || B.disabled || !r3d_bodies_collide(A, B) { continue }
            if A.shape == .Sphere && B.shape == .Sphere { continue }
            awake_a := A.inv_mass > 0 && !A.sleeping
            awake_b := B.inv_mass > 0 && !B.sleeping
            if !awake_a && !awake_b { continue }
            margin := SHAPE_MARGIN + (linalg.length(A.vel) + linalg.length(B.vel)) * dt
            blo, bhi := body_aabb(B)
            if alo.x > bhi.x + margin || blo.x > ahi.x + margin || alo.y > bhi.y + margin || blo.y > ahi.y + margin ||
               alo.z > bhi.z + margin || blo.z > ahi.z + margin { continue }
            before := len(out)
            if A.shape == .Compound || B.shape == .Compound {
                pa, pb := body_parts(bw, A), body_parts(bw, B)
                for &P in pa { for &Q in pb { shape_pair_contacts(bw, &out, i, &P, j, &Q, margin) } }
            } else {
                shape_pair_contacts(bw, &out, i, A, j, B, margin)
            }
            // touching for real wakes a sleeping partner
            if len(out) > before {
                touching := false
                for c in out[before:] { if c.depth > -SHAPE_SLOP { touching = true } }
                if touching {
                    if A.sleeping && awake_b { r3d_body_wake(A) }
                    if B.sleeping && awake_a { r3d_body_wake(B) }
                }
            }
        }
    }
    return out[:]
}

@(private="file")
contact_bodies :: proc(bw: ^R3D_Body_World, c: ^Shape_Contact) -> (A, B: ^R3D_Body) {
    A = &bw.bodies[c.a]
    if c.b >= 0 { B = &bw.bodies[c.b] }
    return
}

@(private="file")
point_vel :: proc(b: ^R3D_Body, r: [3]f32) -> [3]f32 {
    if b == nil { return {} }
    return b.vel + linalg.cross(b.ang_vel, r)
}

@(private="file")
eff_mass :: proc(A, B: ^R3D_Body, ra, rb, d: [3]f32) -> f32 {
    k := solver_inv_mass(A) + linalg.dot(linalg.cross(inv_inertia_mul(A, linalg.cross(ra, d)), ra), d)
    if B != nil { k += solver_inv_mass(B) + linalg.dot(linalg.cross(inv_inertia_mul(B, linalg.cross(rb, d)), rb), d) }
    return k > 1e-9 ? 1 / k : 0
}

@(private="file")
apply_impulse :: proc(A, B: ^R3D_Body, ra, rb, imp: [3]f32) {
    A.vel += imp * solver_inv_mass(A)
    A.ang_vel += inv_inertia_mul(A, linalg.cross(ra, imp))
    if B != nil {
        B.vel -= imp * solver_inv_mass(B)
        B.ang_vel -= inv_inertia_mul(B, linalg.cross(rb, imp))
    }
}

// Effective masses, push-out bias, restitution, and the warm start from last step.
shape_contacts_prepare :: proc(bw: ^R3D_Body_World, cs: []Shape_Contact, dt: f32) {
    for &c in cs {
        A, B := contact_bodies(bw, &c)
        c.ra = c.p - A.pos
        if B != nil { c.rb = c.p - B.pos }
        // tangent basis
        t := abs(c.n.x) < 0.57 ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0}
        c.t1 = linalg.normalize(linalg.cross(c.n, t))
        c.t2 = linalg.cross(c.n, c.t1)
        c.mn = eff_mass(A, B, c.ra, c.rb, c.n)
        c.mt1 = eff_mass(A, B, c.ra, c.rb, c.t1)
        c.mt2 = eff_mass(A, B, c.ra, c.rb, c.t2)
        vn := linalg.dot(point_vel(A, c.ra) - point_vel(B, c.rb), c.n)
        if c.depth < 0 {
            c.bias = c.depth / dt // a gap: may close it this step, no more
        } else {
            c.bias = min(SHAPE_BAUMGARTE * max(c.depth - SHAPE_SLOP, 0) / dt, SHAPE_MAX_PUSH)
        }
        e := B != nil ? max(A.restitution, B.restitution) : A.restitution
        if A.material != 0 || (B != nil && B.material != 0) || (B == nil && bw.world_material != 0) { _, e = r3d_material_combine(bw, A, B) }
        if vn < -1 { c.bias = max(c.bias, -e * vn) }
    }
    // warm start (after every approach speed was measured): the impulses of
    // the same contact last step (t2 flips with the normal)
    for &c in cs {
        A, B := contact_bodies(bw, &c)
        lo, hi, local, swapped := cache_key(bw, &c)
        for &k in bw.shape_cache {
            if k.lo != lo || k.hi != hi || linalg.length2(k.local - local) > 0.02 * 0.02 { continue }
            c.jn, c.jt1, c.jt2 = k.jn, k.jt1, swapped ? -k.jt2 : k.jt2
            apply_impulse(A, B, c.ra, c.rb, c.n * c.jn + c.t1 * c.jt1 + c.t2 * c.jt2)
            break
        }
    }
}

// One pass over the contacts: friction (limited by the normal impulse), then
// the normal impulse. Passes alternate direction (backward on odd passes) so
// the order contacts were found in does not lean a stack one way.
shape_contacts_solve :: proc(bw: ^R3D_Body_World, cs: []Shape_Contact, backward := false) {
    for k in 0 ..< len(cs) {
        c := &cs[backward ? len(cs) - 1 - k : k]
        A, B := contact_bodies(bw, c)
        if solver_inv_mass(A) == 0 && solver_inv_mass(B) == 0 { continue }
        mu := B != nil ? math.sqrt(A.friction * B.friction) : A.friction
        if A.material != 0 || (B != nil && B.material != 0) || (B == nil && bw.world_material != 0) { mu, _ = r3d_material_combine(bw, A, B) }
        rel := point_vel(A, c.ra) - point_vel(B, c.rb)
        lim := mu * c.jn
        j1 := -linalg.dot(rel, c.t1) * c.mt1
        n1 := clamp(c.jt1 + j1, -lim, lim)
        j1, c.jt1 = n1 - c.jt1, n1
        j2 := -linalg.dot(rel, c.t2) * c.mt2
        n2 := clamp(c.jt2 + j2, -lim, lim)
        j2, c.jt2 = n2 - c.jt2, n2
        apply_impulse(A, B, c.ra, c.rb, c.t1 * j1 + c.t2 * j2)
        rel = point_vel(A, c.ra) - point_vel(B, c.rb)
        jn := (c.bias - linalg.dot(rel, c.n)) * c.mn
        nn := max(c.jn + jn, 0)
        jn, c.jn = nn - c.jn, nn
        apply_impulse(A, B, c.ra, c.rb, c.n * jn)
    }
}

// Keep this step's impulses for the next step's warm start.
shape_contacts_store :: proc(bw: ^R3D_Body_World, cs: []Shape_Contact) {
    clear(&bw.shape_cache)
    for &c in cs {
        if c.jn <= 0 { continue }
        lo, hi, local, swapped := cache_key(bw, &c)
        append(&bw.shape_cache, Shape_Contact_Cache{lo = lo, hi = hi, local = local, jn = c.jn, jt1 = c.jt1, jt2 = swapped ? -c.jt2 : c.jt2})
    }
}

shape_integrate_rotation :: proc(b: ^R3D_Body, dt: f32) {
    w := b.ang_vel
    if w == {} { return }
    q := body_rot(b)
    dq := r3d_quat_mul(R3D_Quat{w.x, w.y, w.z, 0}, q)
    b.rot = r3d_quat_normalize(q + dq * (0.5 * dt))
}

// Boxes and capsules: a little angular damping, and how long they have been still.
shape_rest :: proc(bw: ^R3D_Body_World, b: ^R3D_Body, dt: f32) {
    // Jointed limbs have many small contact torques that never reach the old
    // crate threshold. Damp those oscillations and let a physical character
    // settle as one island; ordinary props keep their original behaviour.
    ragdoll := b.collision_group != 0
    if ragdoll { b.vel *= math.pow(f32(0.1), dt) }
    b.ang_vel *= math.pow(ragdoll ? f32(0.03) : f32(0.9), dt)
    sleep_speed := ragdoll ? max(bw.sleep_speed, 0.2) : bw.sleep_speed
    reach := max(b.half.x, b.half.y, b.half.z) + (b.shape == .Capsule ? b.radius : 0)
    if b.shape == .Hull || b.shape == .Compound { reach = b.radius }
    if body_joint_motor_on(bw, b) { b.rest_s = 0; return } // a running motor keeps its bodies awake
    if linalg.length(b.vel) < sleep_speed && linalg.length(b.ang_vel) * reach < sleep_speed {
        b.rest_s += dt
    } else {
        b.rest_s = 0
    }
}

// Boxes and capsules sleep by islands: a body goes to sleep only when every
// moving body it touches is ready too (a stack sleeps as one; a crate under a
// settling one stays awake, so it never turns to stone mid-settle).
shape_sleep_islands :: proc(bw: ^R3D_Body_World, cs: []Shape_Contact) {
    n := len(bw.bodies)
    ready := make([]bool, n, context.temp_allocator)
    for &b, i in bw.bodies {
        ready[i] = b.shape != .Sphere ? b.inv_mass > 0 && !b.sleeping && b.rest_s >= bw.sleep_after : b.sleeping || b.inv_mass == 0
    }
    for changed := true; changed; {
        changed = false
        for c in cs {
            if c.b < 0 || c.depth < -SHAPE_SLOP { continue }
            A, B := &bw.bodies[c.a], &bw.bodies[c.b]
            if A.inv_mass == 0 || B.inv_mass == 0 { continue }
            // Sleeping bodies start ready above. Read only the monotone ready
            // flags here: OR-ing the unchanged sleeping flag back in makes a
            // sleeping / awake pair loop forever when a joint wakes an island.
            sa, sb := ready[c.a], ready[c.b]
            if sa != sb { ready[c.a], ready[c.b], changed = false, false, true }
        }
        for j in bw.body_joints { // jointed bodies sleep together
            if j.b < 0 || j.disabled { continue }
            if bw.bodies[j.a].inv_mass == 0 || bw.bodies[j.b].inv_mass == 0 { continue }
            if ready[j.a] != ready[j.b] { ready[j.a], ready[j.b], changed = false, false, true }
        }
    }
    jointed := make([]bool, n, context.temp_allocator)
    for j in bw.angular_joints { jointed[j.a], jointed[j.b] = true, true }
    for &b, i in bw.bodies {
        if b.shape == .Sphere || !ready[i] || jointed[i] { continue } // angular_sleep_islands owns jointed bodies
        b.sleeping = true
        b.vel, b.ang_vel = {}, {}
    }
}

// After the ragdoll socket / limit projection (r3d_bodies_step), for ragdolls
// with rest limits (r3d_ragdoll_init limits_from_init): a limb the
// limits rotated into the static world is moved back out (position, and the
// speed into the surface). A leg lying at its knee and ankle limits would
// otherwise be turned through the floor every step; the sockets may part by
// the push-out, which the next step's joint solve closes.
ragdoll_world_pushout :: proc(bw: ^R3D_Body_World, w: ^R3D_Collision_World) {
    SLOP :: f32(0.012)   // shallower is the contacts' business; this is only for limbs the limits drove in
    LEAVE :: f32(0.006)  // pushed back to the contacts' own depth, not clear of them (no fight, no jitter)
    STEP_MAX :: f32(0.02) // at most this far per step: a body that starts sunk (a standing foot going limp) rises over a few steps instead of tearing its socket open
    // only ragdolls built with rest limits (limit rows); older ragdolls keep their exact behaviour
    rows := make([]bool, len(bw.bodies), context.temp_allocator)
    any := false
    for j in bw.angular_joints { if j.limit_rows { rows[j.a], rows[j.b], any = true, true, true } }
    if !any { return }
    tmp := make([dynamic]Shape_Contact, context.temp_allocator)
    for &B, i in bw.bodies {
        if !rows[i] || B.collision_group == 0 || B.inv_mass == 0 || B.sleeping || B.disabled { continue }
        if B.shape != .Capsule && B.shape != .Box && B.shape != .Sphere { continue }
        for _ in 0 ..< 2 {
            lo, hi := body_aabb(&B)
            if B.shape == .Sphere { lo, hi = B.pos - B.radius, B.pos + B.radius }
            tris := r3d_world_gather(w, lo, hi, bw.mask)
            clear(&tmp)
            for &tri in tris {
                if B.shape == .Sphere {
                    q := r3d_closest_point_tri(B.pos, tri.a, tri.b, tri.c)
                    dv := B.pos - q
                    d := linalg.length(dv)
                    signed := linalg.dot(dv, tri.n)
                    if signed < 0 {
                        if signed < -B.radius - 0.5 { continue }
                        append(&tmp, Shape_Contact{a = i, b = -1, p = q, n = tri.n, depth = B.radius - signed})
                    } else if d < B.radius && d > 1e-6 {
                        append(&tmp, Shape_Contact{a = i, b = -1, p = q, n = dv / d, depth = B.radius - d})
                    }
                } else {
                    body_tri(bw, &tmp, i, &B, &tri, 0)
                }
            }
            best := -1
            for c, k in tmp { if c.depth > SLOP && (best < 0 || c.depth > tmp[best].depth) { best = k } }
            if best < 0 { break }
            c := tmp[best]
            B.pos += c.n * min(c.depth - LEAVE, STEP_MAX)
            if vn := linalg.dot(B.vel, c.n); vn < 0 { B.vel -= c.n * vn }
        }
    }
}
