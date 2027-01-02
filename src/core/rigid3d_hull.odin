package voidengine

// ============================================================================
// rigid3d_hull: convex hulls and compound bodies for rigid3d.
//
//   h, ok := ve.r3d_hull_add(&bw, points)              // build once, share by index
//   rock  := ve.r3d_body_add_hull(&bw, h, {0, 2, 0}, mass = 40)
//   parts := []ve.R3D_Compound_Part{{shape = .Box, half = {0.6, 0.1, 0.1}, mass = 4},
//                                   {shape = .Sphere, pos = {0.6, 0, 0}, radius = 0.25, mass = 8}}
//   hammer := ve.r3d_body_add_compound(&bw, parts, {0, 3, 0})
//
// A hull is built from a point cloud: every plane through three points with
// all points on one side is a face plane; coplanar points of a plane become one
// convex polygon (the face), shared polygon sides become edges. Points that sit
// on an edge or inside a face are dropped. Small clouds (<= 64 points after a
// reduction to the extreme points along 98 fixed directions) keep the build
// exact and simple; builds are a load-time cost, not a per-step one.
//
// Mass properties: the hull is split into tetrahedra from an interior point;
// their volumes and covariance give the volume, the centre of mass and the
// inertia tensor, which is diagonalised (Jacobi). The stored hull is centred
// on its centre of mass and rotated onto its principal axes, so a body's
// inv_inertia stays a diagonal like every other shape's. `com` and `frame`
// map the input points' frame to that one (input = com + frame * local).
//
// Contacts (all in the same Shape_Contact list as boxes and capsules):
//   hull / box vs hull / box: separating axes over the face normals of both
//     and the edge pairs that form a face of the Minkowski difference (the
//     arcs of the two Gauss maps cross); a face axis clips the most opposed
//     face of the other shape against the reference face's side planes (up to
//     four points kept), an edge axis gives one point between the two edges.
//   sphere / capsule vs hull: the closest point on the hull (or the nearest
//     face from inside), capsules as their two caps and the nearest point.
//   hull vs world triangles: hull corners over a triangle and triangle
//     corners inside the hull, like boxes.
// Compound bodies hold several parts (sphere, box, capsule, hull) at local
// poses; their mass, centre and inertia are summed (parallel axis theorem)
// and diagonalised the same way, and every part meets everything else as if
// it were a body of its own that moves with the compound.
// ============================================================================

import "core:math"
import "core:math/linalg"

R3D_Hull_Face :: struct {
    first, count: i32,  // into R3D_Hull.face_verts, counter-clockwise seen from outside
    n:            [3]f32, // outward unit normal (local)
    d:            f32,    // plane: dot(n, x) = d
}

R3D_Hull_Edge :: struct {
    v0, v1: i32, // vertex indices
    f0, f1: i32, // the two faces that share it
}

R3D_Hull :: struct {
    verts:      [dynamic][3]f32, // local: centred on the centre of mass, principal axes
    face_verts: [dynamic]i32,
    faces:      [dynamic]R3D_Hull_Face,
    edges:      [dynamic]R3D_Hull_Edge,
    volume:     f32,
    inertia:    [3]f32,  // principal moments per kg (kg m^2 / kg)
    com:        [3]f32,  // centre of mass in the input points' frame
    frame:      R3D_Quat, // principal axes in the input frame
    radius:     f32,     // farthest vertex from the centre
    inner:      f32,     // nearest face plane from the centre
}

R3D_HULL_MAX_POINTS :: 64

r3d_hull_destroy :: proc(h: ^R3D_Hull) {
    delete(h.verts); delete(h.face_verts); delete(h.faces); delete(h.edges)
    h^ = {}
}

// 98 fixed directions (a Fibonacci sphere) for the extreme-point reduction.
@(private = "file")
hull_dirs :: proc() -> (d: [98][3]f32) {
    golden := math.PI * (3 - math.sqrt(f32(5)))
    for i in 0 ..< 98 {
        y := 1 - (f32(i) + 0.5) / 49
        r := math.sqrt(max(1 - y * y, 0))
        a := golden * f32(i)
        d[i] = {math.cos(a) * r, y, math.sin(a) * r}
    }
    return
}

// Build a convex hull from points. Fails (ok = false) for fewer than four
// points or a flat / degenerate cloud.
r3d_hull_build :: proc(points: [][3]f32, allocator := context.allocator) -> (h: R3D_Hull, ok: bool) {
    context.allocator = allocator
    if len(points) < 4 { return }
    lo, hi := points[0], points[0]
    for p in points { lo = linalg.min(lo, p); hi = linalg.max(hi, p) }
    extent := max(hi.x - lo.x, hi.y - lo.y, hi.z - lo.z)
    if extent <= 1e-6 { return }
    eps := extent * 1e-4
    // unique points, reduced to extreme points when there are many
    pts := make([dynamic][3]f32, context.temp_allocator)
    add_unique :: proc(pts: ^[dynamic][3]f32, p: [3]f32, eps: f32) {
        for q in pts { if linalg.length2(q - p) <= eps * eps { return } }
        append(pts, p)
    }
    if len(points) > R3D_HULL_MAX_POINTS {
        dirs := hull_dirs()
        for d in dirs {
            best, bi := -max(f32), 0
            for p, i in points { s := linalg.dot(p, d); if s > best { best, bi = s, i } }
            add_unique(&pts, points[bi], eps)
        }
    } else {
        for p in points { add_unique(&pts, p, eps) }
    }
    n := len(pts)
    if n < 4 { return }
    // face planes
    Plane :: struct { n: [3]f32, d: f32 }
    planes := make([dynamic]Plane, context.temp_allocator)
    for i in 0 ..< n {
        for j in i + 1 ..< n {
            for k in j + 1 ..< n {
                c := linalg.cross(pts[j] - pts[i], pts[k] - pts[i])
                cl := linalg.length(c)
                if cl < eps * extent { continue }
                nn := c / cl
                d := linalg.dot(nn, pts[i])
                smin, smax := max(f32), -max(f32)
                for p in pts { s := linalg.dot(nn, p) - d; smin = min(smin, s); smax = max(smax, s) }
                if smax <= eps { /* outward already */ } else if smin >= -eps { nn, d = -nn, -d } else { continue }
                dup := false
                for pl in planes { if linalg.dot(pl.n, nn) > 1 - 1e-5 && abs(pl.d - d) < eps * 2 { dup = true; break } }
                if !dup { append(&planes, Plane{nn, d}) }
            }
        }
    }
    if len(planes) < 4 { return }
    // each plane's points as a convex polygon, counter-clockwise around its normal
    used := make([]i32, n, context.temp_allocator)
    for &u in used { u = -1 }
    poly_faces := make([dynamic][dynamic]int, context.temp_allocator)
    for pl in planes {
        on := make([dynamic]int, context.temp_allocator)
        for p, i in pts { if abs(linalg.dot(pl.n, p) - pl.d) <= eps * 2 { append(&on, i) } }
        if len(on) < 3 { continue }
        u := linalg.normalize(abs(pl.n.x) < 0.6 ? linalg.cross(pl.n, [3]f32{1, 0, 0}) : linalg.cross(pl.n, [3]f32{0, 1, 0}))
        v := linalg.cross(pl.n, u)
        // 2D convex hull (monotone chain), collinear points dropped
        P2 :: struct { x, y: f32, i: int }
        q := make([dynamic]P2, context.temp_allocator)
        for i in on { append(&q, P2{linalg.dot(pts[i], u), linalg.dot(pts[i], v), i}) }
        for a in 1 ..< len(q) { // insertion sort by x then y (small sets)
            for b := a; b > 0 && (q[b].x < q[b - 1].x || (q[b].x == q[b - 1].x && q[b].y < q[b - 1].y)); b -= 1 { q[b], q[b - 1] = q[b - 1], q[b] }
        }
        cross2 :: proc(o, a, b: P2) -> f32 { return (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x) }
        ring := make([dynamic]P2, context.temp_allocator)
        tol := eps * extent
        for pass in 0 ..< 2 {
            start := len(ring)
            for k in 0 ..< len(q) {
                p := pass == 0 ? q[k] : q[len(q) - 1 - k]
                for len(ring) >= start + 2 && cross2(ring[len(ring) - 2], ring[len(ring) - 1], p) <= tol { pop(&ring) }
                append(&ring, p)
            }
            pop(&ring)
        }
        if len(ring) < 3 { continue }
        face := make([dynamic]int, context.temp_allocator)
        for r in ring { append(&face, r.i) }
        append(&poly_faces, face)
    }
    if len(poly_faces) < 4 { return }
    // vertices in use, faces, edges
    for f in poly_faces {
        for i in f { if used[i] < 0 { used[i] = i32(len(h.verts)); append(&h.verts, pts[i]) } }
    }
    for f in poly_faces {
        first := i32(len(h.face_verts))
        for i in f { append(&h.face_verts, used[i]) }
        append(&h.faces, R3D_Hull_Face{first = first, count = i32(len(f))})
    }
    edge_of := make(map[u64]int, allocator = context.temp_allocator)
    for f, fi in h.faces {
        for k in 0 ..< f.count {
            a := h.face_verts[f.first + k]
            b := h.face_verts[f.first + (k + 1) % f.count]
            lo_, hi_ := min(a, b), max(a, b)
            key := u64(lo_) << 32 | u64(hi_)
            if e, found := edge_of[key]; found {
                if h.edges[e].f1 >= 0 { r3d_hull_destroy(&h); return } // three faces on an edge: broken build
                h.edges[e].f1 = i32(fi)
            } else {
                edge_of[key] = len(h.edges)
                append(&h.edges, R3D_Hull_Edge{v0 = a, v1 = b, f0 = i32(fi), f1 = -1})
            }
        }
    }
    for e in h.edges { if e.f1 < 0 { r3d_hull_destroy(&h); return } } // not closed
    // mass properties (density 1) from tetrahedra about the vertex mean
    ref: [3]f32
    for v in h.verts { ref += v }
    ref /= f32(len(h.verts))
    vol: f32
    cen: [3]f32
    cov: matrix[3, 3]f32
    canon := matrix[3, 3]f32{2, 1, 1, 1, 2, 1, 1, 1, 2} * (1.0 / 120)
    for f in h.faces {
        p0 := h.verts[h.face_verts[f.first]] - ref
        for k in 1 ..< f.count - 1 {
            p1 := h.verts[h.face_verts[f.first + k]] - ref
            p2 := h.verts[h.face_verts[f.first + k + 1]] - ref
            A := matrix[3, 3]f32{p0.x, p1.x, p2.x, p0.y, p1.y, p2.y, p0.z, p1.z, p2.z}
            det := linalg.determinant(A)
            vol += det / 6
            cen += det / 6 * (p0 + p1 + p2) / 4
            cov += mscale(A * canon * linalg.transpose(A), det)
        }
    }
    if vol <= 1e-12 { r3d_hull_destroy(&h); return }
    cen /= vol
    // covariance about the centre of mass, then the inertia tensor (per unit volume -> per kg)
    cov -= mscale(linalg.outer_product(cen, cen), vol)
    tr := cov[0, 0] + cov[1, 1] + cov[2, 2]
    I := matrix[3, 3]f32{tr, 0, 0, 0, tr, 0, 0, 0, tr} - cov
    I = mscale(I, 1 / vol)
    moments, R := sym3_eigen(I)
    h.volume = vol
    h.com = ref + cen
    h.inertia = moments
    h.frame = quat_from_mat3(R)
    // local = R^T (p - com)
    Rt := linalg.transpose(R)
    for &v in h.verts { v = Rt * (v - h.com) }
    hull_refresh_planes(&h)
    ok = true
    return
}

// Face planes, radius and inner radius from the (local) vertices.
@(private = "file")
hull_refresh_planes :: proc(h: ^R3D_Hull) {
    h.radius, h.inner = 0, max(f32)
    for v in h.verts { h.radius = max(h.radius, linalg.length(v)) }
    for &f in h.faces {
        nn: [3]f32 // Newell's normal
        c: [3]f32
        for k in 0 ..< f.count {
            a := h.verts[h.face_verts[f.first + k]]
            b := h.verts[h.face_verts[f.first + (k + 1) % f.count]]
            nn += {(a.y - b.y) * (a.z + b.z), (a.z - b.z) * (a.x + b.x), (a.x - b.x) * (a.y + b.y)}
            c += a
        }
        f.n = linalg.normalize(nn)
        f.d = linalg.dot(f.n, c / f32(f.count))
        h.inner = min(h.inner, f.d)
    }
}

// Eigen decomposition of a symmetric 3x3 matrix (cyclic Jacobi): values and
// a right-handed rotation whose columns are the eigenvectors.
sym3_eigen :: proc(m: matrix[3, 3]f32) -> (values: [3]f32, vectors: matrix[3, 3]f32) {
    a := m
    v := matrix[3, 3]f32{1, 0, 0, 0, 1, 0, 0, 0, 1}
    for _ in 0 ..< 32 {
        off := abs(a[0, 1]) + abs(a[0, 2]) + abs(a[1, 2])
        if off < 1e-12 { break }
        for pq in ([3][2]int{{0, 1}, {0, 2}, {1, 2}}) {
            p, q := pq[0], pq[1]
            if abs(a[p, q]) < 1e-15 { continue }
            theta := (a[q, q] - a[p, p]) / (2 * a[p, q])
            t := math.sign(theta) / (abs(theta) + math.sqrt(theta * theta + 1))
            if theta == 0 { t = 1 }
            c := 1 / math.sqrt(t * t + 1)
            s := t * c
            J := matrix[3, 3]f32{1, 0, 0, 0, 1, 0, 0, 0, 1}
            J[p, p], J[q, q], J[p, q], J[q, p] = c, c, s, -s
            a = linalg.transpose(J) * a * J
            v = v * J
        }
    }
    values = {a[0, 0], a[1, 1], a[2, 2]}
    if linalg.determinant(v) < 0 { v[0, 2], v[1, 2], v[2, 2] = -v[0, 2], -v[1, 2], -v[2, 2] }
    vectors = v
    return
}

// Rotation matrix (columns = rotated axes) to a quaternion.
quat_from_mat3 :: proc(m: matrix[3, 3]f32) -> R3D_Quat {
    tr := m[0, 0] + m[1, 1] + m[2, 2]
    q: R3D_Quat
    if tr > 0 {
        s := math.sqrt(tr + 1) * 2
        q = {(m[2, 1] - m[1, 2]) / s, (m[0, 2] - m[2, 0]) / s, (m[1, 0] - m[0, 1]) / s, 0.25 * s}
    } else if m[0, 0] > m[1, 1] && m[0, 0] > m[2, 2] {
        s := math.sqrt(1 + m[0, 0] - m[1, 1] - m[2, 2]) * 2
        q = {0.25 * s, (m[0, 1] + m[1, 0]) / s, (m[0, 2] + m[2, 0]) / s, (m[2, 1] - m[1, 2]) / s}
    } else if m[1, 1] > m[2, 2] {
        s := math.sqrt(1 + m[1, 1] - m[0, 0] - m[2, 2]) * 2
        q = {(m[0, 1] + m[1, 0]) / s, 0.25 * s, (m[1, 2] + m[2, 1]) / s, (m[0, 2] - m[2, 0]) / s}
    } else {
        s := math.sqrt(1 + m[2, 2] - m[0, 0] - m[1, 1]) * 2
        q = {(m[0, 2] + m[2, 0]) / s, (m[1, 2] + m[2, 1]) / s, 0.25 * s, (m[1, 0] - m[0, 1]) / s}
    }
    return r3d_quat_normalize(q)
}

quat_to_mat3 :: proc(q: R3D_Quat) -> matrix[3, 3]f32 {
    x := r3d_quat_rotate(q, {1, 0, 0})
    y := r3d_quat_rotate(q, {0, 1, 0})
    z := r3d_quat_rotate(q, {0, 0, 1})
    return matrix[3, 3]f32{x.x, y.x, z.x, x.y, y.y, z.y, x.z, y.z, z.z}
}

// Build a hull and keep it in the body world (bodies refer to it by index).
r3d_hull_add :: proc(bw: ^R3D_Body_World, points: [][3]f32) -> (index: int, ok: bool) {
    h: R3D_Hull
    h, ok = r3d_hull_build(points)
    if !ok { return -1, false }
    append(&bw.hulls, h)
    return len(bw.hulls) - 1, true
}

// A hull body. pos / rot place the frame the hull's points were given in; the
// body itself sits at the centre of mass on the principal axes.
r3d_body_add_hull :: proc(bw: ^R3D_Body_World, hull: int, pos: [3]f32, mass: f32 = 1, rot := R3D_QUAT_IDENTITY, vel: [3]f32 = {}) -> int {
    h := &bw.hulls[hull]
    q := rot == {} ? R3D_QUAT_IDENTITY : rot
    b := R3D_Body{pos = pos + r3d_quat_rotate(q, h.com), vel = vel, shape = .Hull, hull = i32(hull),
                  rot = r3d_quat_normalize(r3d_quat_mul(q, h.frame)), radius = h.radius, half = {h.inner, h.inner, h.inner},
                  restitution = 0.1, friction = 0.6}
    if mass > 0 {
        b.inv_mass = 1 / mass
        for k in 0 ..< 3 { b.inv_inertia[k] = 1 / max(mass * h.inertia[k], 1e-9) }
    }
    append(&bw.bodies, b)
    return len(bw.bodies) - 1
}

// ---------------------------------------------------------------------------
// Compound bodies
// ---------------------------------------------------------------------------

// One part of a compound, in the compound's build frame. Hull parts are
// placed by their hull's local (centred, principal) frame.
R3D_Compound_Part :: struct {
    shape:  R3D_Body_Shape, // Sphere, Box, Capsule or Hull
    pos:    [3]f32,
    rot:    R3D_Quat,       // zero = identity
    half:   [3]f32,         // box half extents; capsule: half.y = half the segment
    radius: f32,            // sphere / capsule radius
    hull:   int,            // index into R3D_Body_World.hulls
    mass:   f32,
}

R3D_Compound :: struct {
    parts: [dynamic]R3D_Compound_Part, // relative to the body (centre of mass, principal axes)
    com:   [3]f32,                     // centre of mass in the build frame
    frame: R3D_Quat,
}

@(private = "file")
part_inertia :: proc(bw: ^R3D_Body_World, p: R3D_Compound_Part) -> [3]f32 {
    m := p.mass
    switch p.shape {
    case .Sphere: i := 0.4 * m * p.radius * p.radius; return {i, i, i}
    case .Box:
        x, y, z := p.half.x * p.half.x, p.half.y * p.half.y, p.half.z * p.half.z
        return {m * (y + z) / 3, m * (x + z) / 3, m * (x + y) / 3}
    case .Capsule:
        r, h := p.radius, p.half.y
        vc := math.PI * r * r * 2 * h
        vs := 4.0 / 3.0 * math.PI * r * r * r
        mc := m * vc / (vc + vs)
        ms := m - mc
        iy := mc * r * r / 2 + ms * 0.4 * r * r
        ix := mc * (r * r / 4 + h * h / 3) + ms * (0.4 * r * r + h * h + 0.75 * h * r)
        return {ix, iy, ix}
    case .Hull: return bw.hulls[p.hull].inertia * m
    case .Compound: return {}
    }
    return {}
}

@(private = "file")
part_reach :: proc(bw: ^R3D_Body_World, p: R3D_Compound_Part) -> f32 {
    #partial switch p.shape {
    case .Sphere: return p.radius
    case .Box: return linalg.length(p.half)
    case .Capsule: return p.radius + p.half.y
    case .Hull: return bw.hulls[p.hull].radius
    }
    return 0
}

// A body made of several parts (total mass = the parts' masses). pos / rot
// place the build frame the parts are given in.
r3d_body_add_compound :: proc(bw: ^R3D_Body_World, parts: []R3D_Compound_Part, pos: [3]f32, rot := R3D_QUAT_IDENTITY, vel: [3]f32 = {}) -> int {
    c: R3D_Compound
    mass: f32
    com: [3]f32
    for p in parts { mass += p.mass; com += p.pos * p.mass }
    com = mass > 0 ? com / mass : {}
    I: matrix[3, 3]f32
    for p in parts {
        q := p.rot == {} ? R3D_QUAT_IDENTITY : p.rot
        R := quat_to_mat3(q)
        d := part_inertia(bw, p)
        Il := R * matrix[3, 3]f32{d.x, 0, 0, 0, d.y, 0, 0, 0, d.z} * linalg.transpose(R)
        r := p.pos - com
        r2 := linalg.dot(r, r)
        I += Il + p.mass * (matrix[3, 3]f32{r2, 0, 0, 0, r2, 0, 0, 0, r2} - linalg.outer_product(r, r))
    }
    moments, F := sym3_eigen(I)
    c.com, c.frame = com, quat_from_mat3(F)
    Ft := linalg.transpose(F)
    fq := r3d_quat_conj(c.frame)
    reach: f32
    for p in parts {
        lp := p
        lp.pos = Ft * (p.pos - com)
        lp.rot = r3d_quat_normalize(r3d_quat_mul(fq, p.rot == {} ? R3D_QUAT_IDENTITY : p.rot))
        reach = max(reach, linalg.length(lp.pos) + part_reach(bw, lp))
        append(&c.parts, lp)
    }
    append(&bw.compounds, c)
    q := rot == {} ? R3D_QUAT_IDENTITY : rot
    b := R3D_Body{pos = pos + r3d_quat_rotate(q, com), vel = vel, shape = .Compound, compound = i32(len(bw.compounds) - 1),
                  rot = r3d_quat_normalize(r3d_quat_mul(q, c.frame)), radius = reach, restitution = 0.1, friction = 0.6}
    if mass > 0 {
        b.inv_mass = 1 / mass
        for k in 0 ..< 3 { b.inv_inertia[k] = 1 / max(moments[k], 1e-9) }
    }
    append(&bw.bodies, b)
    return len(bw.bodies) - 1
}

// World pose of a compound's part i as a stand-in body (for drawing: use
// r3d_body_matrix on it, and its half / radius / hull).
r3d_body_part :: proc(bw: ^R3D_Body_World, body: int, i: int) -> R3D_Body {
    B := &bw.bodies[body]
    return compound_proxy(bw, B, i)
}

r3d_body_part_count :: proc(bw: ^R3D_Body_World, body: int) -> int {
    B := &bw.bodies[body]
    if B.shape != .Compound { return 1 }
    return len(bw.compounds[B.compound].parts)
}

compound_proxy :: proc(bw: ^R3D_Body_World, B: ^R3D_Body, i: int) -> (p: R3D_Body) {
    if B.shape != .Compound { return B^ }
    part := bw.compounds[B.compound].parts[i]
    q := B.rot == {} ? R3D_QUAT_IDENTITY : B.rot
    p = B^
    p.pos = B.pos + r3d_quat_rotate(q, part.pos)
    p.rot = r3d_quat_normalize(r3d_quat_mul(q, part.rot))
    p.shape = part.shape
    switch part.shape {
    case .Sphere: p.radius = part.radius
    case .Box: p.half = part.half; p.radius = linalg.length(part.half)
    case .Capsule: p.half = {part.radius, part.half.y, part.radius}; p.radius = part.radius
    case .Hull:
        h := &bw.hulls[part.hull]
        p.hull = i32(part.hull); p.radius = h.radius; p.half = {h.inner, h.inner, h.inner}
    case .Compound:
    }
    return
}

// ---------------------------------------------------------------------------
// Hull geometry in world space
// ---------------------------------------------------------------------------

// A convex polytope in world space: a hull body or a box as one.
Convex_View :: struct {
    verts:      [][3]f32, // world
    normals:    [][3]f32, // world face normals
    faces:      []R3D_Hull_Face,
    face_verts: []i32,
    edges:      []R3D_Hull_Edge,
    center:     [3]f32,
}

// Box corners: bit k of the index set = +half along axis k. Faces -x, +x,
// -y, +y, -z, +z, counter-clockwise seen from outside.
@(private = "file")
BOX_FACES :: [6]R3D_Hull_Face{{first = 0, count = 4}, {first = 4, count = 4}, {first = 8, count = 4}, {first = 12, count = 4}, {first = 16, count = 4}, {first = 20, count = 4}}
@(private = "file")
BOX_FV :: [24]i32{0, 4, 6, 2,  1, 3, 7, 5,  0, 1, 5, 4,  2, 6, 7, 3,  0, 2, 3, 1,  4, 5, 7, 6}
@(private = "file")
BOX_EDGES :: [12]R3D_Hull_Edge{
    {0, 1, 2, 4}, {2, 3, 3, 4}, {4, 5, 2, 5}, {6, 7, 3, 5}, // along x
    {0, 2, 0, 4}, {1, 3, 1, 4}, {4, 6, 0, 5}, {5, 7, 1, 5}, // along y
    {0, 4, 0, 2}, {1, 5, 1, 2}, {2, 6, 0, 3}, {3, 7, 1, 3}, // along z
}

convex_view :: proc(bw: ^R3D_Body_World, B: ^R3D_Body) -> (v: Convex_View) {
    q := B.rot == {} ? R3D_QUAT_IDENTITY : B.rot
    v.center = B.pos
    if B.shape == .Box {
        verts := make([][3]f32, 8, context.temp_allocator)
        for c in 0 ..< 8 {
            l := [3]f32{(c & 1) != 0 ? B.half.x : -B.half.x, (c & 2) != 0 ? B.half.y : -B.half.y, (c & 4) != 0 ? B.half.z : -B.half.z}
            verts[c] = B.pos + r3d_quat_rotate(q, l)
        }
        normals := make([][3]f32, 6, context.temp_allocator)
        local_n := [6][3]f32{{-1, 0, 0}, {1, 0, 0}, {0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}}
        for i in 0 ..< 6 { normals[i] = r3d_quat_rotate(q, local_n[i]) }
        v.verts, v.normals = verts, normals
        faces := new_clone(BOX_FACES, context.temp_allocator)
        fv := new_clone(BOX_FV, context.temp_allocator)
        edges := new_clone(BOX_EDGES, context.temp_allocator)
        v.faces, v.face_verts, v.edges = faces[:], fv[:], edges[:]
        return
    }
    h := &bw.hulls[B.hull]
    verts := make([][3]f32, len(h.verts), context.temp_allocator)
    for p, i in h.verts { verts[i] = B.pos + r3d_quat_rotate(q, p) }
    normals := make([][3]f32, len(h.faces), context.temp_allocator)
    for f, i in h.faces { normals[i] = r3d_quat_rotate(q, f.n) }
    v.verts, v.normals = verts, normals
    v.faces, v.face_verts, v.edges = h.faces[:], h.face_verts[:], h.edges[:]
    return
}

@(private = "file")
view_face_point :: proc(v: ^Convex_View, f: int) -> [3]f32 { return v.verts[v.face_verts[v.faces[f].first]] }

// Closest point on a convex view to x; from inside the nearest face instead.
convex_closest :: proc(v: ^Convex_View, x: [3]f32) -> (q: [3]f32, inside: bool, face_n: [3]f32, face_d: f32) {
    smax := -max(f32)
    fmax := 0
    for f in 0 ..< len(v.faces) {
        s := linalg.dot(v.normals[f], x - view_face_point(v, f))
        if s > smax { smax, fmax = s, f }
    }
    if smax <= 0 {
        return x, true, v.normals[fmax], -smax
    }
    best := max(f32)
    for f in 0 ..< len(v.faces) {
        n := v.normals[f]
        s := linalg.dot(n, x - view_face_point(v, f))
        if s <= 0 { continue }
        face := v.faces[f]
        p := x - n * s
        // inside the polygon?
        inside_poly := true
        for k in 0 ..< face.count {
            a := v.verts[v.face_verts[face.first + k]]
            b := v.verts[v.face_verts[face.first + (k + 1) % face.count]]
            if linalg.dot(linalg.cross(b - a, p - a), n) < 0 { inside_poly = false; break }
        }
        if inside_poly {
            if s < best { best, q = s, p }
            continue
        }
        for k in 0 ..< face.count {
            a := v.verts[v.face_verts[face.first + k]]
            b := v.verts[v.face_verts[face.first + (k + 1) % face.count]]
            ab := b - a
            t := clamp(linalg.dot(x - a, ab) / max(linalg.dot(ab, ab), 1e-12), 0, 1)
            c := a + ab * t
            d := linalg.length(x - c)
            if d < best { best, q = d, c }
        }
    }
    return
}

// Signed distance from x to a convex view (negative inside).
convex_signed_distance :: proc(v: ^Convex_View, x: [3]f32) -> f32 {
    q, inside, _, fd := convex_closest(v, x)
    return inside ? -fd : linalg.length(x - q)
}

// ---------------------------------------------------------------------------
// Contacts
// ---------------------------------------------------------------------------

// Hull / box against hull / box (a pushed along +n, n from b toward a).
convex_convex :: proc(out: ^[dynamic]Shape_Contact, a: int, A: ^Convex_View, b: int, B: ^Convex_View, margin: f32) {
    // face axes of A: B's deepest vertex below each face
    face_query :: proc(P, Q: ^Convex_View) -> (best: f32, face: int) {
        best = -max(f32)
        for f in 0 ..< len(P.faces) {
            n := P.normals[f]
            o := view_face_point(P, f)
            s := max(f32)
            for v in Q.verts { s = min(s, linalg.dot(n, v - o)) }
            if s > best { best, face = s, f }
        }
        return
    }
    sa, fa := face_query(A, B)
    if sa > margin { return }
    sb, fb := face_query(B, A)
    if sb > margin { return }
    // edge pairs on the Minkowski difference
    se := -max(f32)
    ea, eb := -1, -1
    eaxis: [3]f32
    for e1, i in A.edges {
        a0, a1 := A.verts[e1.v0], A.verts[e1.v1]
        na0, na1 := A.normals[e1.f0], A.normals[e1.f1]
        da := a1 - a0
        for e2, j in B.edges {
            b0, b1 := B.verts[e2.v0], B.verts[e2.v1]
            nb0, nb1 := -B.normals[e2.f0], -B.normals[e2.f1]
            // do the arcs na0-na1 and nb0-nb1 cross on the unit sphere?
            bxa := linalg.cross(na1, na0)
            dxc := linalg.cross(nb1, nb0)
            cba := linalg.dot(nb0, bxa)
            dba := linalg.dot(nb1, bxa)
            adc := linalg.dot(na0, dxc)
            bdc := linalg.dot(na1, dxc)
            if !(cba * dba < 0 && adc * bdc < 0 && cba * bdc > 0) { continue }
            db := b1 - b0
            ax := linalg.cross(da, db)
            al := linalg.length(ax)
            if al < 1e-5 * linalg.length(da) * linalg.length(db) { continue } // parallel edges: the faces cover it
            ax /= al
            if linalg.dot(ax, a0 - A.center) < 0 { ax = -ax }
            s := linalg.dot(ax, b0 - a0)
            if s > margin { return }
            if s > se { se, ea, eb, eaxis = s, i, j, ax }
        }
    }
    best_face := max(sa, sb)
    if ea >= 0 && se > best_face + 0.005 {
        e1, e2 := A.edges[ea], B.edges[eb]
        x, y := segment_closest(A.verts[e1.v0], A.verts[e1.v1], B.verts[e2.v0], B.verts[e2.v1])
        add_contact_ex(out, b, a, (x + y) * 0.5, eaxis, -se)
        return
    }
    // reference face: A's unless B's is clearly better (no flip between steps)
    ref, inc := A, B
    ri, ii := a, b
    rf := fa
    if sb > sa + 0.002 { ref, inc, ri, ii, rf = B, A, b, a, fb }
    n := ref.normals[rf]
    // incident face: the most opposed face of inc
    ifc, best := 0, max(f32)
    for f in 0 ..< len(inc.faces) {
        d := linalg.dot(inc.normals[f], n)
        if d < best { best, ifc = d, f }
    }
    poly: [64][3]f32
    np := 0
    face := inc.faces[ifc]
    for k in 0 ..< min(int(face.count), 64) { poly[np] = inc.verts[inc.face_verts[face.first + i32(k)]]; np += 1 }
    rface := ref.faces[rf]
    for k in 0 ..< rface.count {
        v0 := ref.verts[ref.face_verts[rface.first + k]]
        v1 := ref.verts[ref.face_verts[rface.first + (k + 1) % rface.count]]
        sn := linalg.cross(v1 - v0, n)
        sl := linalg.length(sn)
        if sl < 1e-9 { continue }
        sn /= sl
        off := linalg.dot(sn, v0)
        tmp: [64][3]f32
        nt := 0
        for i in 0 ..< np {
            p, q := poly[i], poly[(i + 1) % np]
            dp, dq := linalg.dot(sn, p) - off, linalg.dot(sn, q) - off
            if dp <= 0 && nt < 64 { tmp[nt] = p; nt += 1 }
            if (dp <= 0) != (dq <= 0) && nt < 64 { tmp[nt] = p + (q - p) * (dp / (dp - dq)); nt += 1 }
        }
        poly, np = tmp, nt
        if np == 0 { return }
    }
    o := view_face_point(ref, rf)
    pts: [64][3]f32
    dep: [64]f32
    m := 0
    for i in 0 ..< np {
        s := linalg.dot(poly[i] - o, n)
        if s > margin { continue }
        pts[m], dep[m] = poly[i], -s
        m += 1
    }
    keep := reduce_manifold(pts[:m], dep[:m])
    for k in keep {
        if k < 0 { break }
        add_contact_ex(out, ii, ri, pts[k] + n * (dep[k] * 0.5), n, dep[k])
    }
}

// Up to eight spread-out points, the deepest first (a hexagon on a hexagon
// keeps all six: dropping two of them changes from step to step and rocks it).
@(private = "file")
reduce_manifold :: proc(pts: [][3]f32, dep: []f32) -> (keep: [8]int) {
    keep = {-1, -1, -1, -1, -1, -1, -1, -1}
    m := len(pts)
    if m == 0 { return }
    if m <= 8 { for i in 0 ..< m { keep[i] = i }; return }
    k0 := 0
    for i in 1 ..< m { if dep[i] > dep[k0] { k0 = i } }
    keep[0] = k0
    nk := 1
    for nk < 8 {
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
    return
}

@(private = "file")
segment_closest :: proc(p0, p1, q0, q1: [3]f32) -> (a, b: [3]f32) { return r3d_closest_seg_seg(p0, p1, q0, q1) }

// A ball of radius r at x (body a) against a convex view of body b.
ball_convex :: proc(out: ^[dynamic]Shape_Contact, a: int, x: [3]f32, r: f32, b: int, V: ^Convex_View, margin: f32, swap := false) {
    q, inside, fn, fd := convex_closest(V, x)
    n: [3]f32
    depth: f32
    if inside {
        n, depth = fn, r + fd
        q = x - fn * fd
    } else {
        d := linalg.length(x - q)
        if d - r > margin || d < 1e-7 { return }
        n, depth = (x - q) / d, r - d
    }
    p := q + n * (depth * 0.5)
    if swap { add_contact_ex(out, b, a, p, -n, depth) } else { add_contact_ex(out, a, b, p, n, depth) }
}

// A capsule (body a) against a convex view of body b: both caps and the nearest point.
capsule_convex :: proc(out: ^[dynamic]Shape_Contact, a: int, A: ^R3D_Body, b: int, V: ^Convex_View, margin: f32) {
    p0, p1 := r3d_body_capsule_ends(A)
    ball_convex(out, a, p0, A.radius, b, V, margin)
    ball_convex(out, a, p1, A.radius, b, V, margin)
    lo, hi: f32 = 0, 1
    for _ in 0 ..< 24 {
        m1 := lo + (hi - lo) / 3
        m2 := hi - (hi - lo) / 3
        if convex_signed_distance(V, linalg.lerp(p0, p1, m1)) <= convex_signed_distance(V, linalg.lerp(p0, p1, m2)) { hi = m2 } else { lo = m1 }
    }
    t := (lo + hi) / 2
    if t > 0.05 && t < 0.95 { ball_convex(out, a, linalg.lerp(p0, p1, t), A.radius, b, V, margin) }
}

// A hull (body i) against one world triangle: hull corners over it, its corners inside the hull.
hull_tri :: proc(out: ^[dynamic]Shape_Contact, i: int, V: ^Convex_View, inner: f32, tri: ^R3D_Tri, margin: f32) {
    lim := max(inner, 0.01) // deeper than this is the other side of a thin wall ...
    if linalg.dot(V.center - tri.a, tri.n) > 0 { lim = max(f32) } // ... unless the hull's centre is still in front: every corner under it is a contact (thin pieces falling fast)
    for v in V.verts {
        s := linalg.dot(v - tri.a, tri.n)
        if s > margin || s < -lim { continue }
        q := v - tri.n * s
        if linalg.length2(r3d_closest_point_tri(q, tri.a, tri.b, tri.c) - q) > 1e-8 { continue }
        add_contact_ex(out, i, -1, v - tri.n * (s * 0.5), tri.n, -s)
    }
    for v in ([3][3]f32{tri.a, tri.b, tri.c}) {
        _, inside, fn, fd := convex_closest(V, v)
        if !inside { continue }
        add_contact_ex(out, i, -1, v, -fn, fd)
    }
}

// A sphere part of a compound against one world triangle (one-sided).
sphere_tri :: proc(out: ^[dynamic]Shape_Contact, i: int, x: [3]f32, r: f32, tri: ^R3D_Tri, margin: f32) {
    cp := r3d_closest_point_tri(x, tri.a, tri.b, tri.c)
    dv := x - cp
    d := linalg.length(dv)
    if d < 1e-7 || linalg.dot(dv, tri.n) < 0 || d - r > margin { return }
    n := dv / d
    depth := r - d
    add_contact_ex(out, i, -1, cp + n * (depth * 0.5), n, depth)
}

@(private = "file")
mscale :: proc(m: matrix[3, 3]f32, s: f32) -> (r: matrix[3, 3]f32) {
    for i in 0 ..< 3 { for k in 0 ..< 3 { r[i, k] = m[i, k] * s } }
    return
}

// A drawable mesh of a hull (flat-shaded faces, fan triangles, local frame).
r3d_mesh_hull :: proc(h: ^R3D_Hull) -> (m: R3D_Mesh_Data) {
    for f in h.faces {
        base := u32(len(m.vertices))
        u := linalg.normalize(abs(f.n.x) < 0.6 ? linalg.cross(f.n, [3]f32{1, 0, 0}) : linalg.cross(f.n, [3]f32{0, 1, 0}))
        v := linalg.cross(f.n, u)
        for k in 0 ..< f.count {
            p := h.verts[h.face_verts[f.first + k]]
            append(&m.vertices, R3D_Vertex{pos = p, normal = f.n, uv = {linalg.dot(p, u), linalg.dot(p, v)}})
        }
        for k in 1 ..< u32(f.count) - 1 { append(&m.indices, base, base + k, base + k + 1) }
    }
    return
}

// A deep copy of a body world (bodies, joints, hulls, compounds, triggers,
// materials, the warm-start cache): try a move on the copy, keep the original.
r3d_bodies_clone :: proc(src: ^R3D_Body_World, allocator := context.allocator) -> (dst: R3D_Body_World) {
    context.allocator = allocator
    dup :: proc(a: [dynamic]$T) -> (b: [dynamic]T) {
        b = make([dynamic]T, len(a))
        copy(b[:], a[:])
        return
    }
    dst = src^
    dst.bodies = dup(src.bodies)
    dst.joints = dup(src.joints)
    dst.shape_cache = dup(src.shape_cache)
    dst.angular_joints = dup(src.angular_joints)
    dst.body_joints = dup(src.body_joints)
    dst.triggers = dup(src.triggers)
    dst.trigger_pairs = dup(src.trigger_pairs)
    dst.trigger_events = dup(src.trigger_events)
    dst.materials = dup(src.materials)
    dst.hulls = make([dynamic]R3D_Hull, len(src.hulls))
    for h, i in src.hulls {
        c := h
        c.verts, c.face_verts, c.faces, c.edges = dup(h.verts), dup(h.face_verts), dup(h.faces), dup(h.edges)
        dst.hulls[i] = c
    }
    dst.compounds = make([dynamic]R3D_Compound, len(src.compounds))
    for c, i in src.compounds {
        d := c
        d.parts = dup(c.parts)
        dst.compounds[i] = d
    }
    return
}
