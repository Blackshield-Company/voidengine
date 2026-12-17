package voidengine

// ============================================================================
// physics2d: a 2D rigid-body world (prefix p2d_). Same conventions as
// collision2d.odin: units are pixels, y grows DOWN, angles in radians
// (positive turns +x toward +y, clockwise on screen).
//
//   w: ve.P2D_World
//   ve.p2d_world_init(&w)                          // gravity {0, 980} px/s^2
//   ground := ve.p2d_add_box(&w, {400, 580}, {400, 20}, mass = 0)  // mass 0 = static
//   crate := ve.p2d_add_box(&w, {400, 200}, {20, 20})
//   ball := ve.p2d_add_circle(&w, {300, 100}, 12, mass = 0.5)
//   hull := ve.p2d_add_polygon(&w, {500, 100}, points[:])   // convex, up to 8 points
//   ve.p2d_add_grid(&w, &collision_grid)           // static boxes / slopes / one-way from tiles
//   ve.p2d_joint_revolute(&w, a, b, world_anchor)  // + limits and a motor
//   for _ in 0 ..< n { ve.p2d_step(&w, 1.0 / 60) }
//   w.bodies[crate].pos, w.bodies[crate].angle
//
// Shapes: circles, boxes and convex polygons (boxes are 4-point polygons),
// static segments (two-sided, or one-way platforms you land on from above).
// Contacts: circle / circle, circle / polygon, polygon / polygon (separating
// axis, reference face chosen with a small bias for coherence, the incident
// face clipped: up to two points with feature ids). Contacts begin a little
// before touching (speculative), so fast bodies at puzzle speeds do not pass
// through thin pieces.
// Solver: sequential impulses with warm starting (impulses kept per feature
// id from the last step), Coulomb friction, restitution above a speed,
// Baumgarte position correction with a slop; joints (revolute with limit and
// motor, distance with spring / rope, weld, prismatic with limit and motor)
// in the same passes. Sleeping by islands (contacts and joints); a touch,
// an impulse or a joint wakes the whole island. Sensors (triggers) report
// enter / stay / exit sorted by (sensor, body). Ray casts against every shape.
// Deterministic: fixed order everywhere, no maps iterated.
// ============================================================================

import "core:math"
import "core:slice"

P2D_MAX_POLY :: 8

P2D_Shape :: enum u8 { Circle, Polygon, Segment }
P2D_Kind :: enum u8 { Static, Dynamic, Kinematic }

P2D_Poly :: struct {
    verts:   [P2D_MAX_POLY][2]f32, // local, centred on the centre of mass, wound so normals point out
    normals: [P2D_MAX_POLY][2]f32,
    count:   int,
}

P2D_Body :: struct {
    kind:        P2D_Kind,
    shape:       P2D_Shape,
    pos:         [2]f32, // centre of mass, px
    angle:       f32,
    vel:         [2]f32, // px/s
    ang_vel:     f32,    // rad/s
    force:       [2]f32, // cleared each step
    torque:      f32,
    radius:      f32,    // circle radius; for polygons the bounding radius
    poly:        P2D_Poly,
    mass, inv_mass:       f32,
    inertia, inv_inertia: f32,
    friction:    f32,
    restitution: f32,
    gravity_scale: f32,
    lin_damping, ang_damping: f32,
    layer:       u32, // bit(s) this body is on
    mask:        u32, // layers it collides with (both ways must agree)
    sensor:      bool, // no response: overlaps make trigger events
    one_way:     bool, // segments: only stops bodies coming from the normal side (poly.normals[0])
    fixed_rotation: bool,
    disabled:    bool,
    asleep:      bool,
    sleep_t:     f32,
    island:      i32,
    user:        int,
}

P2D_Joint_Kind :: enum u8 { Revolute, Distance, Weld, Prismatic }

P2D_Joint :: struct {
    kind:        P2D_Joint_Kind,
    a, b:        i32, // body indices; b may be -1 (the world)
    local_a, local_b: [2]f32, // anchors in each body's frame (for b = -1: a world point)
    ref_angle:   f32, // angle of b minus angle of a at creation
    axis:        [2]f32, // prismatic: in a's frame
    length:      f32,  // distance: rest length
    min_len, max_len: f32, // distance: limits (rope: min 0)
    stiffness, damping: f32, // distance: a spring in Hz and a damping ratio (0 = rigid)
    lower, upper: f32, // revolute angle / prismatic offset limits (lower > upper = none)
    motor:       bool,
    motor_speed, motor_max: f32, // rad/s or px/s; max torque or force
    disabled:    bool,
    // solver state
    imp:         [3]f32,
    imp_limit, imp_motor: f32,
}

P2D_Contact_Point :: struct {
    point:   [2]f32, // world
    sep:     f32,    // separation (negative = overlap)
    id:      u32,    // feature id for warm starting
    pn, pt:  f32,    // accumulated impulses
    ra, rb:  [2]f32,
    mn, mt:  f32,
    target:  f32,
}

P2D_Manifold :: struct {
    a, b:     i32,
    normal:   [2]f32, // from a to b
    points:   [2]P2D_Contact_Point,
    count:    int,
    friction, restitution: f32,
    touching: bool,
}

P2D_Event_Kind :: enum u8 { Enter, Stay, Exit }

P2D_Trigger_Event :: struct {
    kind:   P2D_Event_Kind,
    sensor, body: i32,
}

// A contact that started this step (sounds, scores), with its approach speed.
P2D_Hit :: struct {
    a, b:  i32,
    point: [2]f32,
    normal: [2]f32,
    speed: f32,
}

P2D_World :: struct {
    bodies:     [dynamic]P2D_Body,
    joints:     [dynamic]P2D_Joint,
    gravity:    [2]f32,
    iterations: int,
    substeps:   int,
    slop:       f32, // px of overlap allowed (no correction below)
    baumgarte:  f32,
    margin:     f32, // contacts start this far apart (speculative)
    rest_speed: f32, // bounces only above this approach speed, px/s
    sleep_lin, sleep_ang, sleep_time: f32,
    contacts:   [dynamic]P2D_Manifold,
    old:        [dynamic]P2D_Manifold, // last step's, for warm starting
    sensor_pairs, old_sensor_pairs: [dynamic][2]i32,
    events:     [dynamic]P2D_Trigger_Event,
    hits:       [dynamic]P2D_Hit,
    order:      [dynamic]i32, // broadphase scratch
    steps:      int,
}

p2d_world_init :: proc(w: ^P2D_World, gravity: [2]f32 = {0, 980}) {
    w.gravity = gravity
    w.iterations = 10
    w.substeps = 2
    w.slop = 0.5
    w.baumgarte = 0.2
    w.margin = 4
    w.rest_speed = 40
    w.sleep_lin, w.sleep_ang, w.sleep_time = 6, 0.08, 0.5
}

p2d_world_destroy :: proc(w: ^P2D_World) {
    delete(w.bodies); delete(w.joints); delete(w.contacts); delete(w.old)
    delete(w.sensor_pairs); delete(w.old_sensor_pairs); delete(w.events); delete(w.hits); delete(w.order)
    w^ = {}
}

// A deep copy (plans, rewinds, the determinism check).
p2d_world_clone :: proc(src: ^P2D_World) -> (w: P2D_World) {
    w = src^
    w.bodies = slice.clone_to_dynamic(src.bodies[:])
    w.joints = slice.clone_to_dynamic(src.joints[:])
    w.contacts = slice.clone_to_dynamic(src.contacts[:])
    w.old = slice.clone_to_dynamic(src.old[:])
    w.sensor_pairs = slice.clone_to_dynamic(src.sensor_pairs[:])
    w.old_sensor_pairs = slice.clone_to_dynamic(src.old_sensor_pairs[:])
    w.events = slice.clone_to_dynamic(src.events[:])
    w.hits = slice.clone_to_dynamic(src.hits[:])
    w.order = slice.clone_to_dynamic(src.order[:])
    return
}

// ---------------------------------------------------------------------------
// Bodies
// ---------------------------------------------------------------------------

@(private = "file")
p2d_new :: proc(w: ^P2D_World, pos: [2]f32, angle, mass: f32) -> P2D_Body {
    return {
        kind = mass > 0 ? .Dynamic : .Static, pos = pos, angle = angle,
        mass = mass, inv_mass = mass > 0 ? 1 / mass : 0,
        friction = 0.6, restitution = 0, gravity_scale = 1,
        layer = 1, mask = 0xffffffff, island = -1,
    }
}

@(private = "file")
p2d_push :: proc(w: ^P2D_World, b: P2D_Body) -> int {
    append(&w.bodies, b)
    return len(w.bodies) - 1
}

p2d_add_circle :: proc(w: ^P2D_World, pos: [2]f32, radius: f32, mass: f32 = 1, angle: f32 = 0) -> int {
    b := p2d_new(w, pos, angle, mass)
    b.shape, b.radius = .Circle, radius
    if mass > 0 { b.inertia = 0.5 * mass * radius * radius; b.inv_inertia = 1 / b.inertia }
    return p2d_push(w, b)
}

// A convex polygon from points (any order; the hull of them is taken). pos
// is where the points' origin goes; the body's pos becomes the centroid.
p2d_add_polygon :: proc(w: ^P2D_World, pos: [2]f32, points: [][2]f32, mass: f32 = 1, angle: f32 = 0) -> int {
    poly, centroid, area, inertia_unit, ok := p2d_poly_make(points)
    if !ok { return -1 }
    b := p2d_new(w, pos + p2d_rotate(centroid, angle), angle, mass)
    b.shape, b.poly = .Polygon, poly
    for i in 0 ..< poly.count { b.radius = max(b.radius, p2d_len(poly.verts[i])) }
    if mass > 0 { b.inertia = mass * inertia_unit; b.inv_inertia = 1 / b.inertia }
    _ = area
    return p2d_push(w, b)
}

p2d_add_box :: proc(w: ^P2D_World, pos: [2]f32, half: [2]f32, mass: f32 = 1, angle: f32 = 0) -> int {
    pts := [4][2]f32{{-half.x, -half.y}, {half.x, -half.y}, {half.x, half.y}, {-half.x, half.y}}
    return p2d_add_polygon(w, pos, pts[:], mass, angle)
}

// A static segment from a to b. one_way: only bodies coming from the side
// the normal (b - a turned by -90 degrees: "up" for a left-to-right segment)
// points to are stopped.
p2d_add_segment :: proc(w: ^P2D_World, a, b: [2]f32, one_way := false) -> int {
    body := p2d_new(w, (a + b) * 0.5, 0, 0)
    body.shape = .Segment
    c := body.pos
    d := p2d_norm(b - a)
    n := [2]f32{d.y, -d.x}
    body.poly.verts[0], body.poly.verts[1] = a - c, b - c
    body.poly.normals[0], body.poly.normals[1] = n, -n
    body.poly.count = 2
    body.radius = p2d_len(b - a) * 0.5
    body.one_way = one_way
    return p2d_push(w, body)
}

// Static colliders from a tile grid (collision2d): solid tiles merged into as
// few boxes as rows and columns allow, slopes as triangles, one-way tiles as
// one-way segments on their top edge. Returns how many bodies were added.
p2d_add_grid :: proc(w: ^P2D_World, g: ^Collision_Grid, origin: [2]f32 = {}) -> int {
    n0 := len(w.bodies)
    ts := g.tile_size
    used := make([]bool, int(g.width * g.height), context.temp_allocator)
    for ty in 0 ..< g.height {
        for tx in 0 ..< g.width {
            i := int(ty * g.width + tx)
            if used[i] { continue }
            #partial switch g.shapes[i] {
            case .Solid:
                // the longest run along the row, then as many rows below with the same run
                x1 := tx
                for x1 + 1 < g.width && !used[int(ty * g.width + x1 + 1)] && g.shapes[int(ty * g.width + x1 + 1)] == .Solid { x1 += 1 }
                y1 := ty
                grow: for y1 + 1 < g.height {
                    for x in tx ..= x1 {
                        j := int((y1 + 1) * g.width + x)
                        if used[j] || g.shapes[j] != .Solid { break grow }
                    }
                    y1 += 1
                }
                for y in ty ..= y1 { for x in tx ..= x1 { used[int(y * g.width + x)] = true } }
                lo := origin + {f32(tx) * ts, f32(ty) * ts}
                hi := origin + {f32(x1 + 1) * ts, f32(y1 + 1) * ts}
                p2d_add_box(w, (lo + hi) * 0.5, (hi - lo) * 0.5, 0)
            case .One_Way:
                y := origin.y + f32(ty) * ts
                p2d_add_segment(w, {origin.x + f32(tx) * ts, y}, {origin.x + f32(tx + 1) * ts, y}, true)
            case .Slope_Up_Right, .Slope_Up_Left:
                x0, y0 := origin.x + f32(tx) * ts, origin.y + f32(ty) * ts
                pts: [3][2]f32
                if g.shapes[i] == .Slope_Up_Right { pts = {{x0, y0 + ts}, {x0 + ts, y0 + ts}, {x0 + ts, y0}} } else { pts = {{x0, y0}, {x0, y0 + ts}, {x0 + ts, y0 + ts}} }
                p2d_add_polygon(w, {}, pts[:], 0)
            }
        }
    }
    return len(w.bodies) - n0
}

// Static segments along points (a chain; loop closes it).
p2d_add_chain :: proc(w: ^P2D_World, points: [][2]f32, loop := false) -> int {
    n0 := len(w.bodies)
    for i in 0 ..< len(points) - 1 { p2d_add_segment(w, points[i], points[i + 1]) }
    if loop && len(points) > 2 { p2d_add_segment(w, points[len(points) - 1], points[0]) }
    return len(w.bodies) - n0
}

p2d_body_wake :: proc(w: ^P2D_World, i: int) {
    b := &w.bodies[i]
    if b.kind != .Dynamic { return }
    if !b.asleep { b.sleep_t = 0; return }
    isl := b.island
    for &o in w.bodies {
        if o.asleep && (o.island == isl && isl >= 0) { o.asleep = false; o.sleep_t = 0 }
    }
    b.asleep, b.sleep_t = false, 0
}

p2d_apply_impulse :: proc(w: ^P2D_World, i: int, impulse: [2]f32, point: [2]f32) {
    b := &w.bodies[i]
    if b.kind != .Dynamic { return }
    p2d_body_wake(w, i)
    b.vel += impulse * b.inv_mass
    b.ang_vel += p2d_cross(point - b.pos, impulse) * b.inv_inertia
}

p2d_apply_force :: proc(w: ^P2D_World, i: int, force: [2]f32, point: [2]f32) {
    b := &w.bodies[i]
    if b.kind != .Dynamic { return }
    p2d_body_wake(w, i)
    b.force += force
    b.torque += p2d_cross(point - b.pos, force)
}

// Move a body (teleport), waking it and what touches it.
p2d_body_set :: proc(w: ^P2D_World, i: int, pos: [2]f32, angle: f32, vel: [2]f32 = {}, ang_vel: f32 = 0) {
    b := &w.bodies[i]
    p2d_body_wake(w, i)
    b.pos, b.angle, b.vel, b.ang_vel = pos, angle, vel, ang_vel
}

// World position of a local point on a body, and back.
p2d_world_point :: proc(b: ^P2D_Body, local: [2]f32) -> [2]f32 { return b.pos + p2d_rotate(local, b.angle) }
p2d_local_point :: proc(b: ^P2D_Body, p: [2]f32) -> [2]f32 { return p2d_rotate(p - b.pos, -b.angle) }

// A body's polygon in world space (segments: 2 points).
p2d_body_verts :: proc(b: ^P2D_Body) -> (out: [P2D_MAX_POLY][2]f32, n: int) {
    for i in 0 ..< b.poly.count { out[i] = p2d_world_point(b, b.poly.verts[i]) }
    return out, b.poly.count
}

p2d_body_aabb :: proc(b: ^P2D_Body) -> (lo, hi: [2]f32) {
    if b.shape == .Circle { return b.pos - b.radius, b.pos + b.radius }
    lo, hi = {1e30, 1e30}, {-1e30, -1e30}
    for i in 0 ..< b.poly.count {
        p := p2d_world_point(b, b.poly.verts[i])
        lo = {min(lo.x, p.x), min(lo.y, p.y)}
        hi = {max(hi.x, p.x), max(hi.y, p.y)}
    }
    return
}

// ---------------------------------------------------------------------------
// Math
// ---------------------------------------------------------------------------

p2d_rotate :: #force_inline proc(v: [2]f32, a: f32) -> [2]f32 {
    c, s := math.cos(a), math.sin(a)
    return {c * v.x - s * v.y, s * v.x + c * v.y}
}
p2d_cross :: #force_inline proc(a, b: [2]f32) -> f32 { return a.x * b.y - a.y * b.x }
p2d_cross_sv :: #force_inline proc(s: f32, v: [2]f32) -> [2]f32 { return {-s * v.y, s * v.x} } // s x v
p2d_dot :: #force_inline proc(a, b: [2]f32) -> f32 { return a.x * b.x + a.y * b.y }
p2d_len :: #force_inline proc(a: [2]f32) -> f32 { return math.sqrt(a.x * a.x + a.y * a.y) }
p2d_norm :: #force_inline proc(a: [2]f32) -> [2]f32 {
    l := p2d_len(a)
    return l > 1e-9 ? a / l : {1, 0}
}

// Hull of points (gift wrap), centred on its centroid; inertia per unit mass.
p2d_poly_make :: proc(points: [][2]f32) -> (poly: P2D_Poly, centroid: [2]f32, area, inertia_unit: f32, ok: bool) {
    n := len(points)
    if n < 3 { return }
    // gift wrapping from the lowest x (then y)
    start := 0
    for p, i in points { if p.x < points[start].x || p.x == points[start].x && p.y < points[start].y { start = i } }
    hull: [P2D_MAX_POLY][2]f32
    hn := 0
    cur := start
    for {
        if hn == P2D_MAX_POLY { return }
        hull[hn] = points[cur]
        hn += 1
        next := (cur + 1) % n
        for j in 0 ..< n {
            if j == cur { continue }
            c := p2d_cross(points[next] - points[cur], points[j] - points[cur])
            // the most clockwise turn in y-down screen terms: keeps every point on one side
            if c < 0 || c == 0 && p2d_len(points[j] - points[cur]) > p2d_len(points[next] - points[cur]) { next = j }
        }
        cur = next
        if cur == start { break }
        if hn > n { return }
    }
    if hn < 3 { return }
    // area, centroid, inertia (triangle fan from the first point)
    a2: f32
    c: [2]f32
    for i in 1 ..< hn - 1 {
        e1, e2 := hull[i] - hull[0], hull[i + 1] - hull[0]
        t := p2d_cross(e1, e2) * 0.5
        a2 += t
        c += t * (hull[0] + hull[i] + hull[i + 1]) / 3
    }
    if abs(a2) < 1e-6 { return }
    centroid = c / a2
    area = abs(a2)
    sign: f32 = a2 > 0 ? 1 : -1
    inertia: f32
    for i in 0 ..< hn {
        p, q := hull[i] - centroid, hull[(i + 1) % hn] - centroid
        cr := p2d_cross(p, q) * sign
        inertia += cr * (p2d_dot(p, p) + p2d_dot(p, q) + p2d_dot(q, q)) / 12
    }
    inertia_unit = inertia / area
    poly.count = hn
    for i in 0 ..< hn {
        // keep one winding: with a2 > 0 (counter-clockwise in math axes) the outward normal is (e.y, -e.x)
        k := sign > 0 ? i : hn - 1 - i
        poly.verts[i] = hull[k] - centroid
    }
    for i in 0 ..< hn {
        e := poly.verts[(i + 1) % hn] - poly.verts[i]
        poly.normals[i] = p2d_norm({e.y, -e.x})
    }
    ok = true
    return
}

// ---------------------------------------------------------------------------
// Narrow phase
// ---------------------------------------------------------------------------

@(private = "file")
p2d_world_poly :: proc(b: ^P2D_Body) -> (v, n: [P2D_MAX_POLY][2]f32, count: int) {
    count = b.poly.count
    for i in 0 ..< count {
        v[i] = p2d_world_point(b, b.poly.verts[i])
        n[i] = p2d_rotate(b.poly.normals[i], b.angle)
    }
    return
}

@(private = "file")
p2d_add_point :: proc(m: ^P2D_Manifold, p: [2]f32, sep: f32, id: u32) {
    if m.count >= 2 { return }
    m.points[m.count] = {point = p, sep = sep, id = id}
    m.count += 1
}

@(private = "file")
p2d_circle_circle :: proc(m: ^P2D_Manifold, a, b: ^P2D_Body, margin: f32) {
    d := b.pos - a.pos
    l := p2d_len(d)
    sep := l - a.radius - b.radius
    if sep > margin { return }
    n := l > 1e-6 ? d / l : [2]f32{0, -1}
    m.normal = n
    p2d_add_point(m, a.pos + n * (a.radius + sep * 0.5), sep, 0)
}

// Polygon (or segment) a against circle b; the normal points from a to b.
@(private = "file")
p2d_poly_circle :: proc(m: ^P2D_Manifold, a, b: ^P2D_Body, margin: f32) {
    v, n, count := p2d_world_poly(a)
    c := b.pos
    best, bi := f32(-1e30), 0
    for i in 0 ..< count {
        s := p2d_dot(n[i], c - v[i])
        if s > best { best, bi = s, i }
    }
    if best - b.radius > margin { return }
    if count == 2 { // segments: the closest point on the segment
        e := v[1] - v[0]
        t := clamp(p2d_dot(c - v[0], e) / max(p2d_dot(e, e), 1e-9), 0, 1)
        q := v[0] + e * t
        d := c - q
        l := p2d_len(d)
        sep := l - b.radius
        if sep > margin { return }
        nn := l > 1e-6 ? d / l : n[0]
        m.normal = nn
        p2d_add_point(m, q + nn * (sep * 0.5), sep, u32(t <= 0 ? 1 : t >= 1 ? 2 : 0))
        return
    }
    v1, v2 := v[bi], v[(bi + 1) % count]
    if best < 1e-6 { // centre inside: push out along the face
        m.normal = n[bi]
        p2d_add_point(m, c - n[bi] * (b.radius + (best - b.radius) * 0.5), best - b.radius, u32(bi))
        return
    }
    // vertex regions
    u1 := p2d_dot(c - v1, v2 - v1)
    u2 := p2d_dot(c - v2, v1 - v2)
    q: [2]f32
    nn: [2]f32
    id := u32(bi)
    switch {
    case u1 <= 0: q = v1; nn = p2d_norm(c - v1); id = u32(bi) + 16
    case u2 <= 0: q = v2; nn = p2d_norm(c - v2); id = u32((bi + 1) % count) + 16
    case: nn = n[bi]; q = c - nn * best
    }
    sep := p2d_dot(c - q, nn) - b.radius
    if sep > margin { return }
    m.normal = nn
    p2d_add_point(m, q + nn * (sep * 0.5), sep, id)
}

@(private = "file")
p2d_max_sep :: proc(v1, n1: ^[P2D_MAX_POLY][2]f32, c1: int, v2: ^[P2D_MAX_POLY][2]f32, c2: int) -> (best: f32, face: int) {
    best = -1e30
    for i in 0 ..< c1 {
        s := f32(1e30)
        for j in 0 ..< c2 { s = min(s, p2d_dot(n1[i], v2[j] - v1[i])) }
        if s > best { best, face = s, i }
    }
    return
}

@(private = "file")
p2d_poly_poly :: proc(m: ^P2D_Manifold, a, b: ^P2D_Body, margin: f32) {
    va, na, ca := p2d_world_poly(a)
    vb, nb, cb := p2d_world_poly(b)
    sa, fa := p2d_max_sep(&va, &na, ca, &vb, cb)
    if sa > margin { return }
    sb, fb := p2d_max_sep(&vb, &nb, cb, &va, ca)
    if sb > margin { return }
    // reference face: a's unless b's is clearly better (a bias keeps the choice steady)
    flip := sb > sa + 0.1
    rv, rn, rc, rf := &va, &na, ca, fa
    iv, in_, ic := &vb, &nb, cb
    if flip { rv, rn, rc, rf = &vb, &nb, cb, fb; iv, in_, ic = &va, &na, ca }
    nref := rn[rf]
    // incident face: the most anti-parallel normal
    fi, low := 0, f32(1e30)
    for i in 0 ..< ic {
        d := p2d_dot(in_[i], nref)
        if d < low { low, fi = d, i }
    }
    p1, p2 := iv[fi], iv[(fi + 1) % ic]
    r1, r2 := rv[rf], rv[(rf + 1) % rc]
    tang := p2d_norm(r2 - r1)
    // clip the incident edge to the reference face's side planes
    clip :: proc(p1, p2: [2]f32, id1, id2: u32, n: [2]f32, off: f32) -> (o1, o2: [2]f32, i1, i2: u32, k: int) {
        d1, d2 := p2d_dot(n, p1) - off, p2d_dot(n, p2) - off
        pts: [2][2]f32
        ids: [2]u32
        if d1 <= 0 { pts[k], ids[k] = p1, id1; k += 1 }
        if d2 <= 0 { pts[k], ids[k] = p2, id2; k += 1 }
        if d1 * d2 < 0 && k < 2 {
            t := d1 / (d1 - d2)
            pts[k] = p1 + (p2 - p1) * t
            ids[k] = d1 > 0 ? id1 : id2
            k += 1
        }
        return pts[0], pts[1], ids[0], ids[1], k
    }
    base := u32(rf) << 8 | u32(fi) << 4 | (flip ? 0x1000 : 0)
    q1, q2, i1, i2, k := clip(p1, p2, base | 1, base | 2, -tang, -p2d_dot(tang, r1))
    if k < 2 { return }
    q1, q2, i1, i2, k = clip(q1, q2, i1, i2, tang, p2d_dot(tang, r2))
    if k < 2 { return }
    m.normal = flip ? -nref : nref
    for pair in ([2]struct{p: [2]f32, id: u32}{{q1, i1}, {q2, i2}}) {
        sep := p2d_dot(pair.p - r1, nref)
        if sep <= margin {
            // the point half way between the two surfaces
            p2d_add_point(m, pair.p - nref * (sep * 0.5), sep, pair.id)
        }
    }
}

// The contact between bodies a and b (a's index lower), normal from a to b.
@(private = "file")
p2d_collide :: proc(m: ^P2D_Manifold, a, b: ^P2D_Body, margin: f32) {
    m.count = 0
    switch {
    case a.shape == .Circle && b.shape == .Circle: p2d_circle_circle(m, a, b, margin)
    case a.shape != .Circle && b.shape == .Circle: p2d_poly_circle(m, a, b, margin)
    case a.shape == .Circle && b.shape != .Circle:
        p2d_poly_circle(m, b, a, margin)
        m.normal = -m.normal
    case: p2d_poly_poly(m, a, b, margin)
    }
}

@(private = "file")
p2d_pair_ok :: proc(a, b: ^P2D_Body) -> bool {
    if a.disabled || b.disabled { return false }
    if a.kind != .Dynamic && b.kind != .Dynamic && !a.sensor && !b.sensor { return false }
    if a.layer & b.mask == 0 || b.layer & a.mask == 0 { return false }
    if a.sensor && b.sensor { return false }
    if a.shape == .Segment && b.shape == .Segment { return false }
    return true
}

// ---------------------------------------------------------------------------
// The step
// ---------------------------------------------------------------------------

p2d_step :: proc(w: ^P2D_World, dt: f32) {
    if dt <= 0 { return }
    w.steps += 1
    clear(&w.events)
    clear(&w.hits)
    // pairs that may touch (sweep along x), contacts and sensors
    p2d_find_contacts(w)
    n := max(w.substeps, 1)
    h := dt / f32(n)
    for sub in 0 ..< n {
        // integrate forces
        for &b in w.bodies {
            if b.kind != .Dynamic || b.asleep || b.disabled { continue }
            b.vel += (w.gravity * b.gravity_scale + b.force * b.inv_mass) * h
            b.ang_vel += b.torque * b.inv_inertia * h
            b.vel *= 1 / (1 + h * b.lin_damping)
            b.ang_vel *= 1 / (1 + h * b.ang_damping)
            if b.fixed_rotation { b.ang_vel = 0 }
        }
        if sub > 0 { p2d_refresh_contacts(w) }
        p2d_prepare(w, h)
        p2d_joints_prepare(w, h)
        for _ in 0 ..< w.iterations {
            p2d_joints_solve(w, h)
            p2d_solve_contacts(w)
        }
        for &b in w.bodies {
            if b.kind == .Static || b.asleep || b.disabled { continue }
            b.pos += b.vel * h
            b.angle += b.ang_vel * h
        }
    }
    for &b in w.bodies { b.force, b.torque = {}, 0 }
    p2d_sleep(w, dt)
    p2d_sensor_events(w)
}

@(private = "file")
p2d_find_contacts :: proc(w: ^P2D_World) {
    // keep last step's manifolds for warm starting (matched by pair and feature id)
    clear(&w.old)
    append(&w.old, ..w.contacts[:])
    clear(&w.contacts)
    w.old_sensor_pairs, w.sensor_pairs = w.sensor_pairs, w.old_sensor_pairs
    clear(&w.sensor_pairs)
    nb := len(w.bodies)
    lo := make([][2]f32, nb, context.temp_allocator)
    hi := make([][2]f32, nb, context.temp_allocator)
    clear(&w.order)
    for &b, i in w.bodies {
        if b.disabled { continue }
        lo[i], hi[i] = p2d_body_aabb(&b)
        lo[i] -= w.margin
        hi[i] += w.margin
        append(&w.order, i32(i))
    }
    // insertion sort by min x (stable, deterministic; nearly sorted step to step)
    ord := w.order[:]
    for i in 1 ..< len(ord) {
        j := i
        for j > 0 && lo[ord[j]].x < lo[ord[j - 1]].x { ord[j], ord[j - 1] = ord[j - 1], ord[j]; j -= 1 }
    }
    // the old contacts in a lookup by pair (sorted list, binary search)
    old := w.old[:]
    for i in 0 ..< len(ord) {
        ia := ord[i]
        for j in i + 1 ..< len(ord) {
            ib := ord[j]
            if lo[ib].x > hi[ia].x { break }
            if lo[ib].y > hi[ia].y || lo[ia].y > hi[ib].y { continue }
            a, b := min(ia, ib), max(ia, ib)
            A, B := &w.bodies[a], &w.bodies[b]
            if !p2d_pair_ok(A, B) { continue }
            if (A.asleep || A.kind != .Dynamic) && (B.asleep || B.kind != .Dynamic) && !A.sensor && !B.sensor { continue }
            if A.sensor || B.sensor {
                m: P2D_Manifold
                p2d_collide(&m, A, B, 0)
                if m.count > 0 && (m.points[0].sep < 0 || m.count > 1 && m.points[1].sep < 0) {
                    s, o := a, b
                    if B.sensor { s, o = b, a }
                    append(&w.sensor_pairs, [2]i32{s, o})
                }
                continue
            }
            if p2d_joined_no_collide(w, a, b) { continue }
            m := P2D_Manifold{a = a, b = b}
            p2d_collide(&m, A, B, w.margin)
            if m.count == 0 { continue }
            if !p2d_one_way_ok(A, B, &m) { continue }
            m.friction = math.sqrt(A.friction * B.friction)
            m.restitution = max(A.restitution, B.restitution)
            // warm start from last step's matching points
            prev := p2d_find_old(old, a, b)
            touching := false
            for k in 0 ..< m.count {
                if m.points[k].sep < w.slop { touching = true }
                if prev == nil { continue }
                for q in 0 ..< prev.count {
                    if prev.points[q].id == m.points[k].id { m.points[k].pn, m.points[k].pt = prev.points[q].pn, prev.points[q].pt }
                }
            }
            m.touching = touching
            // a sleeping body touched by a moving one wakes (with its island)
            if touching {
                if A.asleep && !B.asleep && B.kind == .Dynamic { p2d_body_wake(w, int(a)) }
                if B.asleep && !A.asleep && A.kind == .Dynamic { p2d_body_wake(w, int(b)) }
            }
            if touching && (prev == nil || !prev.touching) {
                rv := p2d_point_vel(B, m.points[0].point) - p2d_point_vel(A, m.points[0].point)
                append(&w.hits, P2D_Hit{a = a, b = b, point = m.points[0].point, normal = m.normal, speed = max(-p2d_dot(rv, m.normal), 0)})
            }
            append(&w.contacts, m)
        }
    }
    // contacts sorted by pair for the next step's lookup
    slice.sort_by(w.contacts[:], proc(x, y: P2D_Manifold) -> bool { return x.a < y.a || x.a == y.a && x.b < y.b })
}

@(private = "file")
p2d_find_old :: proc(old: []P2D_Manifold, a, b: i32) -> ^P2D_Manifold {
    lo, hi := 0, len(old)
    for lo < hi {
        mid := (lo + hi) / 2
        m := &old[mid]
        if m.a < a || m.a == a && m.b < b { lo = mid + 1 } else { hi = mid }
    }
    if lo < len(old) && old[lo].a == a && old[lo].b == b { return &old[lo] }
    return nil
}

// One-way segments: only bodies on the normal side, moving into it, collide.
@(private = "file")
p2d_one_way_ok :: proc(A, B: ^P2D_Body, m: ^P2D_Manifold) -> bool {
    seg, other := A, B
    sgn: f32 = 1 // the manifold normal points from seg to other when seg is A
    if B.shape == .Segment && B.one_way { seg, other, sgn = B, A, -1 } else if !(A.shape == .Segment && A.one_way) { return true }
    up := p2d_rotate(seg.poly.normals[0], seg.angle)
    if p2d_dot(m.normal * sgn, up) < 0.5 { return false }
    // the body must be (nearly) above it: deeper than a few px means it came from below
    deepest := f32(1e30)
    for k in 0 ..< m.count { deepest = min(deepest, m.points[k].sep) }
    return deepest > -4
}

@(private = "file")
p2d_joined_no_collide :: proc(w: ^P2D_World, a, b: i32) -> bool {
    for &j in w.joints {
        if j.disabled { continue }
        if j.a == a && j.b == b || j.a == b && j.b == a { return true } // jointed bodies do not collide
    }
    return false
}

p2d_point_vel :: #force_inline proc(b: ^P2D_Body, p: [2]f32) -> [2]f32 {
    return b.vel + p2d_cross_sv(b.ang_vel, p - b.pos)
}

// Between substeps: update the separations of the existing points from the
// bodies' motion (the points move with the bodies; features kept).
@(private = "file")
p2d_refresh_contacts :: proc(w: ^P2D_World) {
    for &m in w.contacts {
        A, B := &w.bodies[m.a], &w.bodies[m.b]
        fresh := P2D_Manifold{a = m.a, b = m.b}
        p2d_collide(&fresh, A, B, w.margin)
        if fresh.count == 0 { m.count = 0; continue }
        // keep the impulses of matching features
        for k in 0 ..< fresh.count {
            for q in 0 ..< m.count {
                if m.points[q].id == fresh.points[k].id { fresh.points[k].pn, fresh.points[k].pt = m.points[q].pn, m.points[q].pt }
            }
        }
        if !p2d_one_way_ok(A, B, &fresh) { m.count = 0; continue }
        m.normal, m.points, m.count = fresh.normal, fresh.points, fresh.count
    }
}

@(private = "file")
p2d_prepare :: proc(w: ^P2D_World, h: f32) {
    inv_h := 1 / h
    for &m in w.contacts {
        A, B := &w.bodies[m.a], &w.bodies[m.b]
        n := m.normal
        t := [2]f32{-n.y, n.x}
        for k in 0 ..< m.count {
            c := &m.points[k]
            c.ra, c.rb = c.point - A.pos, c.point - B.pos
            rna, rnb := p2d_cross(c.ra, n), p2d_cross(c.rb, n)
            kn := A.inv_mass + B.inv_mass + A.inv_inertia * rna * rna + B.inv_inertia * rnb * rnb
            c.mn = kn > 0 ? 1 / kn : 0
            rta, rtb := p2d_cross(c.ra, t), p2d_cross(c.rb, t)
            kt := A.inv_mass + B.inv_mass + A.inv_inertia * rta * rta + B.inv_inertia * rtb * rtb
            c.mt = kt > 0 ? 1 / kt : 0
            vn := p2d_dot(p2d_point_vel(B, c.point) - p2d_point_vel(A, c.point), n)
            // the normal speed the solver must reach: speculative (may close the gap, no more),
            // or push out of overlap beyond the slop; a bounce when hitting fast
            if c.sep > 0 { c.target = -c.sep * inv_h } else { c.target = w.baumgarte * inv_h * max(-c.sep - w.slop, 0) }
            if vn < -w.rest_speed && m.restitution > 0 && (c.sep <= w.slop || -vn * h > c.sep) {
                c.target = max(c.target, -m.restitution * vn)
            }
            // warm start (every substep: the impulses carry over by feature id)
            p := n * c.pn + t * c.pt
            A.vel -= p * A.inv_mass; A.ang_vel -= p2d_cross(c.ra, p) * A.inv_inertia
            B.vel += p * B.inv_mass; B.ang_vel += p2d_cross(c.rb, p) * B.inv_inertia
        }
    }
}

@(private = "file")
p2d_solve_contacts :: proc(w: ^P2D_World) {
    for &m in w.contacts {
        A, B := &w.bodies[m.a], &w.bodies[m.b]
        n := m.normal
        t := [2]f32{-n.y, n.x}
        for k in 0 ..< m.count {
            c := &m.points[k]
            // friction first, bounded by the normal impulse so far
            dv := B.vel + p2d_cross_sv(B.ang_vel, c.rb) - A.vel - p2d_cross_sv(A.ang_vel, c.ra)
            lim := m.friction * c.pn
            old_t := c.pt
            c.pt = clamp(old_t - c.mt * p2d_dot(dv, t), -lim, lim)
            pt := t * (c.pt - old_t)
            A.vel -= pt * A.inv_mass; A.ang_vel -= p2d_cross(c.ra, pt) * A.inv_inertia
            B.vel += pt * B.inv_mass; B.ang_vel += p2d_cross(c.rb, pt) * B.inv_inertia
            // normal: reach the target speed, never pull
            dv = B.vel + p2d_cross_sv(B.ang_vel, c.rb) - A.vel - p2d_cross_sv(A.ang_vel, c.ra)
            old_n := c.pn
            c.pn = max(old_n + c.mn * (c.target - p2d_dot(dv, n)), 0)
            pn := n * (c.pn - old_n)
            A.vel -= pn * A.inv_mass; A.ang_vel -= p2d_cross(c.ra, pn) * A.inv_inertia
            B.vel += pn * B.inv_mass; B.ang_vel += p2d_cross(c.rb, pn) * B.inv_inertia
        }
    }
}

// Islands over touching contacts and joints among dynamic bodies; an island
// whose bodies have all been slow for sleep_time sleeps.
@(private = "file")
p2d_sleep :: proc(w: ^P2D_World, dt: f32) {
    nb := len(w.bodies)
    parent := make([]i32, nb, context.temp_allocator)
    for i in 0 ..< nb { parent[i] = i32(i) }
    find :: proc(parent: []i32, i: i32) -> i32 {
        r := i
        for parent[r] != r { r = parent[r] }
        x := i
        for parent[x] != r { nx := parent[x]; parent[x] = r; x = nx }
        return r
    }
    unite :: proc(parent: []i32, a, b: i32) {
        ra, rb := find(parent, a), find(parent, b)
        if ra != rb { if ra < rb { parent[rb] = ra } else { parent[ra] = rb } }
    }
    for &m in w.contacts {
        if !m.touching { continue }
        if w.bodies[m.a].kind == .Dynamic && w.bodies[m.b].kind == .Dynamic { unite(parent, m.a, m.b) }
    }
    for &j in w.joints {
        if j.disabled || j.b < 0 { continue }
        if w.bodies[j.a].kind == .Dynamic && w.bodies[j.b].kind == .Dynamic { unite(parent, j.a, j.b) }
    }
    // motors and kinematic contact keep islands awake
    keep := make([]bool, nb, context.temp_allocator)
    for &j in w.joints { if !j.disabled && j.motor && j.motor_speed != 0 { keep[find(parent, j.a)] = true } }
    for &m in w.contacts {
        if !m.touching { continue }
        A, B := &w.bodies[m.a], &w.bodies[m.b]
        if A.kind == .Kinematic && (A.vel != {} || A.ang_vel != 0) { keep[find(parent, m.b)] = true }
        if B.kind == .Kinematic && (B.vel != {} || B.ang_vel != 0) { keep[find(parent, m.a)] = true }
    }
    slowest := make([]f32, nb, context.temp_allocator)
    for i in 0 ..< nb { slowest[i] = 1e30 }
    for &b, i in w.bodies {
        if b.kind != .Dynamic || b.asleep || b.disabled { continue }
        if p2d_len(b.vel) > w.sleep_lin || abs(b.ang_vel) > w.sleep_ang { b.sleep_t = 0 } else { b.sleep_t += dt }
        r := find(parent, i32(i))
        slowest[r] = min(slowest[r], b.sleep_t)
    }
    for &b, i in w.bodies {
        if b.kind != .Dynamic || b.asleep || b.disabled { continue }
        r := find(parent, i32(i))
        if keep[r] { b.sleep_t = 0; continue }
        if slowest[r] >= w.sleep_time {
            b.asleep, b.vel, b.ang_vel, b.island = true, {}, 0, r
        }
    }
}

@(private = "file")
p2d_sensor_events :: proc(w: ^P2D_World) {
    less :: proc(x, y: [2]i32) -> bool { return x[0] < y[0] || x[0] == y[0] && x[1] < y[1] }
    slice.sort_by(w.sensor_pairs[:], less)
    cur, old := w.sensor_pairs[:], w.old_sensor_pairs[:]
    i, j := 0, 0
    for i < len(cur) || j < len(old) {
        switch {
        case j >= len(old) || i < len(cur) && less(cur[i], old[j]):
            append(&w.events, P2D_Trigger_Event{.Enter, cur[i][0], cur[i][1]}); i += 1
        case i >= len(cur) || less(old[j], cur[i]):
            append(&w.events, P2D_Trigger_Event{.Exit, old[j][0], old[j][1]}); j += 1
        case:
            append(&w.events, P2D_Trigger_Event{.Stay, cur[i][0], cur[i][1]}); i += 1; j += 1
        }
    }
}

// ---------------------------------------------------------------------------
// Joints
// ---------------------------------------------------------------------------

@(private = "file")
p2d_joint_new :: proc(w: ^P2D_World, kind: P2D_Joint_Kind, a, b: int, anchor_a, anchor_b: [2]f32) -> int {
    A := &w.bodies[a]
    j := P2D_Joint{kind = kind, a = i32(a), b = i32(b), lower = 1, upper = -1}
    j.local_a = p2d_local_point(A, anchor_a)
    bang: f32
    if b >= 0 {
        B := &w.bodies[b]
        j.local_b = p2d_local_point(B, anchor_b)
        bang = B.angle
    } else {
        j.local_b = anchor_b
    }
    j.ref_angle = A.angle - bang
    append(&w.joints, j)
    p2d_body_wake(w, a)
    if b >= 0 { p2d_body_wake(w, b) }
    return len(w.joints) - 1
}

// A pin at a world point: a and b turn about it freely (b = -1: pinned to the world).
p2d_joint_revolute :: proc(w: ^P2D_World, a, b: int, anchor: [2]f32) -> int {
    return p2d_joint_new(w, .Revolute, a, b, anchor, anchor)
}

// Keeps two anchors (world points) at their distance. rope: only a maximum.
// Set stiffness (Hz) and damping (ratio) on the joint for a spring.
p2d_joint_distance :: proc(w: ^P2D_World, a, b: int, anchor_a, anchor_b: [2]f32, rope := false) -> int {
    i := p2d_joint_new(w, .Distance, a, b, anchor_a, anchor_b)
    j := &w.joints[i]
    j.length = p2d_len(anchor_b - anchor_a)
    j.min_len, j.max_len = rope ? 0 : j.length, j.length
    return i
}

// Glues a to b as they are now.
p2d_joint_weld :: proc(w: ^P2D_World, a, b: int, anchor: [2]f32) -> int {
    return p2d_joint_new(w, .Weld, a, b, anchor, anchor)
}

// a slides along a world axis through anchor (fixed in b's frame, or the
// world's for b = -1); no turning.
p2d_joint_prismatic :: proc(w: ^P2D_World, a, b: int, anchor: [2]f32, axis: [2]f32) -> int {
    i := p2d_joint_new(w, .Prismatic, a, b, anchor, anchor)
    j := &w.joints[i]
    j.axis = p2d_norm(axis)
    if b >= 0 { j.axis = p2d_rotate(j.axis, -w.bodies[b].angle) }
    return i
}

// Limits on p2d_joint_value: revolute radians, prismatic px.
p2d_joint_limits :: proc(w: ^P2D_World, j: int, lower, upper: f32) { w.joints[j].lower, w.joints[j].upper = lower, upper }

// A motor driving p2d_joint_value's rate toward speed (rad/s or px/s) with at
// most max_force (N px torque or force); 0 turns it off.
p2d_joint_motor :: proc(w: ^P2D_World, j: int, speed, max_force: f32) {
    jt := &w.joints[j]
    jt.motor, jt.motor_speed, jt.motor_max = max_force > 0, speed, max_force
    p2d_body_wake(w, int(jt.a))
    if jt.b >= 0 { p2d_body_wake(w, int(jt.b)) }
}

// a relative to b (the world for b = -1): revolute / weld the turn since
// creation, prismatic the offset along the axis, distance the length.
p2d_joint_value :: proc(w: ^P2D_World, j: int) -> f32 {
    jt := &w.joints[j]
    A := &w.bodies[jt.a]
    bang := jt.b >= 0 ? w.bodies[jt.b].angle : 0
    pa, pb := p2d_joint_anchors(w, jt)
    switch jt.kind {
    case .Revolute, .Weld: return A.angle - bang - jt.ref_angle
    case .Prismatic: return p2d_dot(pa - pb, p2d_rotate(jt.axis, bang))
    case .Distance: return p2d_len(pa - pb)
    }
    return 0
}

@(private = "file")
p2d_joint_anchors :: proc(w: ^P2D_World, j: ^P2D_Joint) -> (pa, pb: [2]f32) {
    pa = p2d_world_point(&w.bodies[j.a], j.local_a)
    pb = j.b >= 0 ? p2d_world_point(&w.bodies[j.b], j.local_b) : j.local_b
    return
}

@(private = "file")
p2d_joints_prepare :: proc(w: ^P2D_World, h: f32) {
    for &j in w.joints { j.imp, j.imp_limit, j.imp_motor = {}, 0, 0 }
}

// A joint's two ends this iteration. B is a static stand-in for the world.
@(private = "file")
P2D_Ends :: struct {
    A, B:   ^P2D_Body,
    ma, mb, ia, ib: f32,
    pa, pb: [2]f32,
    ra:     [2]f32, // anchor a from A's centre
    rb:     [2]f32, // anchor a from B's centre (B turns the constraint frame: its lever reaches a's anchor)
}

// An impulse p (and an angular one) on A, its opposite on B.
@(private = "file")
p2d_push_ab :: proc(e: ^P2D_Ends, p: [2]f32, la, lb, ang: f32, imp: f32) {
    e.A.vel += p * e.ma; e.A.ang_vel += (la * imp + ang) * e.ia
    e.B.vel -= p * e.mb; e.B.ang_vel -= (lb * imp + ang) * e.ib
}

@(private = "file")
p2d_joints_solve :: proc(w: ^P2D_World, h: f32) {
    ground := P2D_Body{kind = .Static}
    inv_h := 1 / h
    beta := w.baumgarte
    for &j in w.joints {
        if j.disabled { continue }
        if w.bodies[j.a].asleep && (j.b < 0 || w.bodies[j.b].asleep) { continue }
        e: P2D_Ends
        e.A = &w.bodies[j.a]
        e.B = j.b >= 0 ? &w.bodies[j.b] : &ground
        A, B := e.A, e.B
        e.ma, e.ia, e.mb, e.ib = A.inv_mass, A.inv_inertia, B.inv_mass, B.inv_inertia
        kang := e.ia + e.ib
        rel := A.angle - B.angle - j.ref_angle
        // angular rows (wrel grows by kang per unit of angular impulse)
        switch j.kind {
        case .Revolute:
            if j.motor && kang > 0 {
                wrel := A.ang_vel - B.ang_vel
                old := j.imp_motor
                j.imp_motor = clamp(old + (j.motor_speed - wrel) / kang, -j.motor_max * h, j.motor_max * h)
                p2d_push_ab(&e, {}, 0, 0, j.imp_motor - old, 0)
            }
            if j.lower <= j.upper && kang > 0 {
                wrel := A.ang_vel - B.ang_vel
                if rel <= j.lower {
                    p2d_push_ab(&e, {}, 0, 0, max((-beta * inv_h * (rel - j.lower) - wrel) / kang, 0), 0)
                } else if rel >= j.upper {
                    p2d_push_ab(&e, {}, 0, 0, min((-beta * inv_h * (rel - j.upper) - wrel) / kang, 0), 0)
                }
            }
        case .Weld, .Prismatic:
            if kang > 0 {
                wrel := A.ang_vel - B.ang_vel
                p2d_push_ab(&e, {}, 0, 0, (-beta * inv_h * rel - wrel) / kang, 0)
            }
        case .Distance:
        }
        // linear rows
        e.pa, e.pb = p2d_joint_anchors(w, &j)
        e.ra = e.pa - A.pos
        e.rb = j.b >= 0 ? e.pb - B.pos : {}
        d := e.pa - e.pb
        switch j.kind {
        case .Revolute, .Weld:
            // the point block: A's anchor on B's, K P = -(Cdot + beta / h C)
            dv := A.vel + p2d_cross_sv(A.ang_vel, e.ra) - B.vel - p2d_cross_sv(B.ang_vel, e.rb)
            k11 := e.ma + e.mb + e.ia * e.ra.y * e.ra.y + e.ib * e.rb.y * e.rb.y
            k12 := -e.ia * e.ra.x * e.ra.y - e.ib * e.rb.x * e.rb.y
            k22 := e.ma + e.mb + e.ia * e.ra.x * e.ra.x + e.ib * e.rb.x * e.rb.x
            det := k11 * k22 - k12 * k12
            if abs(det) < 1e-12 { continue }
            rhs := -dv - d * (beta * inv_h)
            p := [2]f32{(k22 * rhs.x - k12 * rhs.y) / det, (k11 * rhs.y - k12 * rhs.x) / det}
            e.A.vel += p * e.ma; e.A.ang_vel += p2d_cross(e.ra, p) * e.ia
            e.B.vel -= p * e.mb; e.B.ang_vel -= p2d_cross(e.rb, p) * e.ib
        case .Distance:
            l := p2d_len(d)
            if l < 1e-6 { continue }
            u := d / l
            la, lb := p2d_cross(e.ra, u), p2d_cross(e.rb, u)
            k := e.ma + e.mb + e.ia * la * la + e.ib * lb * lb
            if k <= 0 { continue }
            vn := p2d_dot(A.vel, u) + A.ang_vel * la - p2d_dot(B.vel, u) - B.ang_vel * lb
            if j.stiffness > 0 && j.min_len == j.max_len {
                // a spring: a soft row from the frequency and damping ratio
                m := 1 / k
                om := 2 * math.PI * j.stiffness
                ks, kd := m * om * om, 2 * m * j.damping * om
                gamma := 1 / (h * (kd + h * ks))
                bias := (l - j.length) * h * ks * gamma
                imp := -(vn + bias + gamma * j.imp[0]) / (k + gamma)
                j.imp[0] += imp
                p2d_push_ab(&e, u * imp, la, lb, 0, imp)
                continue
            }
            c: f32
            switch {
            case l > j.max_len: c = l - j.max_len
            case l < j.min_len: c = l - j.min_len
            case: continue // a slack rope
            }
            imp := (-beta * inv_h * c - vn) / k
            if j.min_len != j.max_len { // one-sided
                if c > 0 { imp = min(imp, 0) } else { imp = max(imp, 0) }
            }
            p2d_push_ab(&e, u * imp, la, lb, 0, imp)
        case .Prismatic:
            axis := p2d_rotate(j.axis, B.angle)
            perp := [2]f32{-axis.y, axis.x}
            rb_full := e.pa - B.pos // B's lever reaches a's anchor (the axis turns with B)
            if j.b < 0 { rb_full = {} }
            row :: proc(e: ^P2D_Ends, dir: [2]f32, rb_full: [2]f32) -> (la, lb, k, v: f32) {
                la, lb = p2d_cross(e.ra, dir), p2d_cross(rb_full, dir)
                k = e.ma + e.mb + e.ia * la * la + e.ib * lb * lb
                v = p2d_dot(e.A.vel, dir) + e.A.ang_vel * la - p2d_dot(e.B.vel, dir) - e.B.ang_vel * lb
                return
            }
            // stay on the line
            if la, lb, k, v := row(&e, perp, rb_full); k > 0 {
                imp := (-beta * inv_h * p2d_dot(d, perp) - v) / k
                p2d_push_ab(&e, perp * imp, la, lb, 0, imp)
            }
            // along it: the motor, then the limits
            off := p2d_dot(d, axis)
            if j.motor {
                if la, lb, k, v := row(&e, axis, rb_full); k > 0 {
                    old := j.imp_motor
                    j.imp_motor = clamp(old + (j.motor_speed - v) / k, -j.motor_max * h, j.motor_max * h)
                    imp := j.imp_motor - old
                    p2d_push_ab(&e, axis * imp, la, lb, 0, imp)
                }
            }
            if j.lower <= j.upper {
                if la, lb, k, v := row(&e, axis, rb_full); k > 0 {
                    imp: f32
                    if off <= j.lower { imp = max((-beta * inv_h * (off - j.lower) - v) / k, 0) } else if off >= j.upper { imp = min((-beta * inv_h * (off - j.upper) - v) / k, 0) }
                    if imp != 0 { p2d_push_ab(&e, axis * imp, la, lb, 0, imp) }
                }
            }
        }
    }
}

// A kinematic body: moved by its velocity, pushes dynamic bodies, never pushed.
p2d_body_set_kinematic :: proc(w: ^P2D_World, i: int) {
    b := &w.bodies[i]
    b.kind, b.inv_mass, b.inv_inertia = .Kinematic, 0, 0
    b.asleep = false
}

// ---------------------------------------------------------------------------
// Queries
// ---------------------------------------------------------------------------

P2D_Ray_Hit :: struct {
    hit:    bool,
    body:   int,
    t:      f32, // distance along the (normalised) direction
    point:  [2]f32,
    normal: [2]f32,
}

// The nearest body along a ray (sensors skipped; layers: bodies on any of these, 0 = all).
p2d_raycast :: proc(w: ^P2D_World, origin, dir: [2]f32, max_dist: f32, layers: u32 = 0, skip := -1) -> (best: P2D_Ray_Hit) {
    d := p2d_norm(dir)
    best.t = max_dist
    for &b, i in w.bodies {
        if b.disabled || b.sensor || i == skip { continue }
        if layers != 0 && b.layer & layers == 0 { continue }
        t, n, ok := p2d_ray_body(&b, origin, d, best.t)
        if ok && (t < best.t || !best.hit && t == best.t) { best = {true, i, t, origin + d * t, n} }
    }
    if !best.hit { best.t = 0 }
    return
}

p2d_ray_body :: proc(b: ^P2D_Body, o, d: [2]f32, max_t: f32) -> (t: f32, n: [2]f32, ok: bool) {
    if b.shape == .Circle {
        m := o - b.pos
        bb := p2d_dot(m, d)
        c := p2d_dot(m, m) - b.radius * b.radius
        if c > 0 && bb > 0 { return }
        disc := bb * bb - c
        if disc < 0 { return }
        t = max(-bb - math.sqrt(disc), 0)
        if t > max_t { return }
        return t, p2d_norm(o + d * t - b.pos), true
    }
    v, nn, count := p2d_world_poly(b)
    if count == 2 { // a segment
        e := v[1] - v[0]
        den := p2d_cross(d, e)
        if abs(den) < 1e-9 { return }
        tt := p2d_cross(v[0] - o, e) / den
        s := p2d_cross(v[0] - o, d) / den
        if tt < 0 || tt > max_t || s < 0 || s > 1 { return }
        nrm := nn[0]
        if p2d_dot(nrm, d) > 0 { nrm = -nrm }
        return tt, nrm, true
    }
    lo, hi := f32(0), max_t
    enter := -1
    for i in 0 ..< count {
        num := p2d_dot(nn[i], v[i] - o)
        den := p2d_dot(nn[i], d)
        if den == 0 { if num < 0 { return }; continue }
        s := num / den
        if den < 0 { if s > lo { lo, enter = s, i } } else { hi = min(hi, s) }
        if hi < lo { return }
    }
    if enter < 0 { return 0, -d, true } // starts inside
    return lo, nn[enter], true
}

// Bodies whose shape contains the point (sensors included), into out; returns the count.
p2d_query_point :: proc(w: ^P2D_World, p: [2]f32, out: []int) -> int {
    k := 0
    for &b, i in w.bodies {
        if b.disabled || k >= len(out) { continue }
        inside := false
        if b.shape == .Circle { inside = p2d_len(p - b.pos) <= b.radius } else if b.shape == .Polygon {
            inside = true
            v, n, count := p2d_world_poly(&b)
            for f in 0 ..< count { if p2d_dot(n[f], p - v[f]) > 0 { inside = false; break } }
        }
        if inside { out[k] = i; k += 1 }
    }
    return k
}

// Would a shape placed here overlap a non-sensor body? (placing pieces)
p2d_overlaps :: proc(w: ^P2D_World, test: ^P2D_Body, skip := -1) -> bool {
    lo, hi := p2d_body_aabb(test)
    for &b, i in w.bodies {
        if b.disabled || b.sensor || i == skip { continue }
        blo, bhi := p2d_body_aabb(&b)
        if blo.x > hi.x || blo.y > hi.y || lo.x > bhi.x || lo.y > bhi.y { continue }
        m: P2D_Manifold
        if i < 0 { continue }
        if test.shape == .Circle && b.shape != .Circle {
            p2d_collide(&m, &b, test, 0)
        } else {
            p2d_collide(&m, test, &b, 0)
        }
        for k in 0 ..< m.count { if m.points[k].sep < -0.5 { return true } }
    }
    return false
}

// Kinetic energy (tests, settling checks).
p2d_energy :: proc(w: ^P2D_World) -> f32 {
    e: f32
    for &b in w.bodies {
        if b.kind != .Dynamic { continue }
        e += 0.5 * b.mass * p2d_dot(b.vel, b.vel) + 0.5 * b.inertia * b.ang_vel * b.ang_vel
    }
    return e
}

// A hash of every body's position, angle and speed (determinism checks).
p2d_hash :: proc(w: ^P2D_World) -> u64 {
    h: u64 = 1469598103934665603
    mix :: proc(h: ^u64, x: f32) {
        bits := transmute(u32)x
        for k in 0 ..< 4 { h^ = (h^ ~ u64((bits >> uint(k * 8)) & 0xff)) * 1099511628211 }
    }
    for &b in w.bodies { mix(&h, b.pos.x); mix(&h, b.pos.y); mix(&h, b.angle); mix(&h, b.vel.x); mix(&h, b.vel.y); mix(&h, b.ang_vel) }
    return h
}
