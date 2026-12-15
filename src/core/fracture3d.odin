package voidengine

// ============================================================================
// fracture3d: destruction on the rigid-body world (rigid3d.odin, the hulls of
// rigid3d_hull.odin). A Frac_World holds breakable structures (walls, cover,
// pillars) made of convex pieces:
//
//   - Pre-fracture: a box is cut into Voronoi cells (seeds from the Rng, each
//     cell the box clipped by the bisector planes to every other seed) or by
//     random plane cuts; the same seed gives the same pieces. Each piece is a
//     convex hull (r3d_hull_build), with health from its volume.
//   - Support graph: pieces that share a face are neighbours; pieces on the
//     structure's base are anchored. While a piece is intact it is part of the
//     static world: the Frac_World answers collision queries for the intact
//     pieces as a triangle source (r3d_world_add_source), so controllers,
//     vehicles and bodies meet the wall. After every break, the intact pieces
//     no longer connected to an anchor through intact neighbours fall.
//   - Damage: frac_damage(point, radius, amount) takes health from the pieces
//     in reach; a piece at 0 breaks loose and becomes a rigid hull body pushed
//     away from the hit. A loose piece big enough breaks again at run time:
//     it is cut into Voronoi cells of its own hull (runtime fracture).
//   - Debris: loose pieces live in a pool of body slots with a budget
//     (max_debris): a piece over the budget takes the slot of the oldest
//     debris (evicted), a piece older than lifetime expires; a freed slot's
//     body and hull are reused, so the body world never grows past the budget.
//   - Events (Frac_Event: break, split, expire, evict with a point, normal and
//     size) for the game's effects: chips as particles, decals on the wall
//     (gl3d_decals), sound.
//
// Deterministic: fixed piece order, seeds from the structure's seed, no
// timing. Pieces are drawn from r3d_mesh_hull(&piece.hull) with
// frac_piece_matrix (static or loose alike).
//
//   fw: Frac_World
//   frac_world_init(&fw, frac_desc_default()); frac_attach(&fw, &collision)
//   wall := frac_add_box_voronoi(&fw, half = {3, 1.5, 0.2}, pos, rot, cells = 24, seed = 7)
//   on a hit: frac_damage(&fw, &bodies, point, 1.2, 80, push = 4)
//   each step: r3d_bodies_step(&bodies, &collision, dt); frac_step(&fw, &bodies, dt)
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:time"

FRAC_EPS :: f32(1e-5)

// A convex polyhedron as faces of their own vertex loops (counter-clockwise
// seen from outside). tag: -1 the original surface; else the index of the
// cell (or cut) whose plane made the face.
Frac_Face :: struct { first, count: i32, tag: i32 }

Frac_Poly :: struct {
    pts:   [dynamic][3]f32,
    faces: [dynamic]Frac_Face,
}

frac_poly_destroy :: proc(p: ^Frac_Poly) {
    delete(p.pts); delete(p.faces)
    p^ = {}
}

// The box [-half, half] around centre.
frac_poly_box :: proc(centre, half: [3]f32, allocator := context.allocator) -> (p: Frac_Poly) {
    p.pts = make([dynamic][3]f32, allocator)
    p.faces = make([dynamic]Frac_Face, allocator)
    c := [8][3]f32{}
    for i in 0 ..< 8 {
        c[i] = centre + [3]f32{i & 1 != 0 ? half.x : -half.x, i & 2 != 0 ? half.y : -half.y, i & 4 != 0 ? half.z : -half.z}
    }
    quads := [6][4]int{
        {1, 3, 7, 5}, // +x
        {0, 4, 6, 2}, // -x
        {2, 6, 7, 3}, // +y
        {0, 1, 5, 4}, // -y
        {4, 5, 7, 6}, // +z
        {0, 2, 3, 1}, // -z
    }
    for q in quads {
        f := Frac_Face{first = i32(len(p.pts)), count = 4, tag = -1}
        for k in q { append(&p.pts, c[k]) }
        append(&p.faces, f)
    }
    return
}

// A hull (its local frame) as a polyhedron.
frac_poly_from_hull :: proc(h: ^R3D_Hull, allocator := context.allocator) -> (p: Frac_Poly) {
    p.pts = make([dynamic][3]f32, allocator)
    p.faces = make([dynamic]Frac_Face, allocator)
    for f in h.faces {
        ff := Frac_Face{first = i32(len(p.pts)), count = f.count, tag = -1}
        for k in 0 ..< f.count { append(&p.pts, h.verts[h.face_verts[f.first + k]]) }
        append(&p.faces, ff)
    }
    return
}

// Volume and centroid (tetrahedra from the first point).
frac_poly_volume :: proc(p: ^Frac_Poly) -> (vol: f32, centroid: [3]f32) {
    if len(p.pts) == 0 { return }
    o := p.pts[0]
    acc: [3]f64
    v: f64
    for f in p.faces {
        a := p.pts[f.first]
        for k in 1 ..< f.count - 1 {
            b := p.pts[f.first + k]; c := p.pts[f.first + k + 1]
            tv := f64(linalg.dot(a - o, linalg.cross(b - o, c - o))) / 6
            v += tv
            cc := (o + a + b + c) / 4
            acc += [3]f64{f64(cc.x), f64(cc.y), f64(cc.z)} * tv
        }
    }
    vol = f32(v)
    if abs(v) > 1e-12 { centroid = {f32(acc.x / v), f32(acc.y / v), f32(acc.z / v)} }
    return
}

// The area of the faces with this tag.
frac_poly_tag_area :: proc(p: ^Frac_Poly, tag: i32) -> f32 {
    a: f32
    for f in p.faces {
        if f.tag != tag { continue }
        o := p.pts[f.first]
        for k in 1 ..< f.count - 1 { a += linalg.length(linalg.cross(p.pts[f.first + k] - o, p.pts[f.first + k + 1] - o)) / 2 }
    }
    return a
}

// Keeps the part of p with dot(n, x) <= d; the cut face gets tag. The result
// replaces p (empty when nothing is left).
frac_poly_clip :: proc(p: ^Frac_Poly, n: [3]f32, d: f32, tag: i32) {
    out := Frac_Poly{pts = make([dynamic][3]f32, context.temp_allocator), faces = make([dynamic]Frac_Face, context.temp_allocator)}
    cap := make([dynamic][3]f32, context.temp_allocator)
    scale: f32 = 1
    for q in p.pts { scale = max(scale, abs(q.x), abs(q.y), abs(q.z)) }
    eps := FRAC_EPS * scale
    any_out := false
    for q in p.pts { if linalg.dot(n, q) - d > eps { any_out = true; break } }
    if !any_out { return } // nothing to cut
    for f in p.faces {
        first := i32(len(out.pts))
        for k in 0 ..< f.count {
            a := p.pts[f.first + k]
            b := p.pts[f.first + (k + 1) % f.count]
            da := linalg.dot(n, a) - d
            db := linalg.dot(n, b) - d
            if da <= eps {
                append(&out.pts, a)
                if da >= -eps { append(&cap, a) }
            }
            if (da < -eps && db > eps) || (da > eps && db < -eps) {
                x := a + (b - a) * (da / (da - db))
                append(&out.pts, x)
                append(&cap, x)
            }
        }
        cnt := i32(len(out.pts)) - first
        if cnt >= 3 { append(&out.faces, Frac_Face{first, cnt, f.tag}) } else { resize(&out.pts, int(first)) }
    }
    // the cap: the points on the plane, unique, in order round their centre
    uniq := make([dynamic][3]f32, context.temp_allocator)
    for c in cap {
        dup := false
        for u in uniq { if linalg.length2(u - c) < eps * eps * 4 { dup = true; break } }
        if !dup { append(&uniq, c) }
    }
    if len(uniq) >= 3 && len(out.faces) > 0 {
        ctr: [3]f32
        for u in uniq { ctr += u }
        ctr /= f32(len(uniq))
        ax := abs(n.x) < 0.6 ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0}
        u := linalg.normalize(linalg.cross(ax, n))
        v := linalg.cross(n, u) // (u, v, n) right-handed: increasing angle is counter-clockwise round n
        Ang :: struct { a: f32, p: [3]f32 }
        angs := make([]Ang, len(uniq), context.temp_allocator)
        for q, i in uniq { r := q - ctr; angs[i] = {math.atan2(linalg.dot(r, v), linalg.dot(r, u)), q} }
        slice.sort_by(angs, proc(a, b: Ang) -> bool { return a.a < b.a })
        first := i32(len(out.pts))
        for a in angs { append(&out.pts, a.p) }
        append(&out.faces, Frac_Face{first, i32(len(angs)), tag})
    }
    clear(&p.pts); clear(&p.faces)
    if len(out.faces) >= 4 {
        append(&p.pts, ..out.pts[:])
        append(&p.faces, ..out.faces[:])
    }
}

// The unique corner points of p (for the hull build).
frac_poly_points :: proc(p: ^Frac_Poly, allocator := context.temp_allocator) -> [][3]f32 {
    out := make([dynamic][3]f32, allocator)
    scale: f32 = 1
    for q in p.pts { scale = max(scale, abs(q.x), abs(q.y), abs(q.z)) }
    eps := FRAC_EPS * scale * 4
    for q in p.pts {
        dup := false
        for u in out { if linalg.length2(u - q) < eps * eps { dup = true; break } }
        if !dup { append(&out, q) }
    }
    return out[:]
}

// Voronoi cells of seeds inside p: cell i is p clipped by the bisector
// planes to every other seed (faces tagged with that seed's index). Empty
// cells (a seed outside p) come back empty.
frac_voronoi :: proc(p: ^Frac_Poly, seeds: [][3]f32, allocator := context.allocator) -> []Frac_Poly {
    cells := make([]Frac_Poly, len(seeds), allocator)
    for si, i in seeds {
        c := &cells[i]
        c.pts = make([dynamic][3]f32, allocator)
        c.faces = make([dynamic]Frac_Face, allocator)
        append(&c.pts, ..p.pts[:])
        append(&c.faces, ..p.faces[:])
        for sj, j in seeds {
            if i == j || len(c.faces) == 0 { continue }
            dv := sj - si
            l := linalg.length(dv)
            if l < 1e-6 { continue }
            nn := dv / l
            frac_poly_clip(c, nn, linalg.dot(nn, (si + sj) / 2), i32(j))
        }
    }
    return cells
}

// ---------------------------------------------------------------------------
// The world of breakable structures

Frac_State :: enum u8 { Static, Loose, Gone }

Frac_Piece :: struct {
    hull:       R3D_Hull, // local: centred, principal axes; hull.com / hull.frame in the input frame
    frame_pos:  [3]f32,   // the input frame (the structure, or the parent body for a runtime split)
    frame_rot:  R3D_Quat,
    structure:  int,
    volume:     f32,
    health:     f32,
    max_health: f32,
    state:      Frac_State,
    anchored:   bool,
    neighbours: [dynamic]i32,
    slot:       int,      // pool slot while loose (-1)
    id:         u32,      // unique, stable (GL caches key on it)
    gen:        int,      // 0 pre-fractured, 1.. runtime splits
    world:      [dynamic][3]f32, // hull vertices in world space (static pieces: collision)
    lo, hi:     [3]f32,   // world bounds of `world`
}

Frac_Structure :: struct {
    pos:    [3]f32,
    rot:    R3D_Quat,
    half:   [3]f32,
    first:  int, // pieces [first, first + count) were made with it (runtime splits come later)
    count:  int,
    broken: int,
    seed:   u64,
}

Frac_Slot :: struct {
    body:  int,
    hull:  int,
    piece: int,  // -1: free (the body is disabled)
    age:   f32,
    order: u64,  // when it was taken (the oldest is evicted first)
}

Frac_Event_Kind :: enum u8 { Break, Split, Fall, Expire, Evict, Crumble }

Frac_Event :: struct {
    kind:   Frac_Event_Kind,
    piece:  int,
    pos:    [3]f32,
    normal: [3]f32, // from the hit towards the piece (Break), up otherwise
    size:   f32,    // the piece's radius
}

Frac_Desc :: struct {
    max_debris:       int,  // loose pieces at once (the pool's budget)
    lifetime:         f32,  // seconds a loose piece lives (0 = until evicted)
    health_per_m3:    f32,  // a piece's health per cubic metre (min 1)
    density:          f32,  // kg / m^3
    min_split_volume: f32,  // loose pieces at least this big break again when destroyed (0 = never)
    split_pieces:     int,  // cells of a runtime split
    max_gen:          int,  // splits of splits allowed
    anchor_eps:       f32,  // pieces within this of the base are anchored
    min_thickness:    f32,  // a piece thinner than this (its hull's inner radius, m) crumbles when it comes loose
                            // instead of becoming a body: slivers are too thin for the contact solver (0 = never)
}

frac_desc_default :: proc() -> Frac_Desc {
    return {max_debris = 48, lifetime = 12, health_per_m3 = 400, density = 600, min_split_volume = 0.08, split_pieces = 3, max_gen = 1, anchor_eps = 0.02, min_thickness = 0.05}
}

Frac_Stats :: struct {
    pieces:     int,
    static_:    int,
    live:       int, // loose now
    peak_live:  int,
    breaks:     int,
    falls:      int, // broken loose by the support check
    splits:     int,
    evicted:    int,
    expired:    int,
    crumbled:   int, // slivers that came loose as dust, not bodies (min_thickness)
    fracture_us_max: f64, // the slowest pre-fracture or runtime split
    damage_us_last:  f64,
    step_us_last:    f64,
}

Frac_World :: struct {
    desc:       Frac_Desc,
    pieces:     [dynamic]Frac_Piece,
    structures: [dynamic]Frac_Structure,
    slots:      [dynamic]Frac_Slot,
    events:     [dynamic]Frac_Event, // since the last frac_events_clear
    stats:      Frac_Stats,
    next_id:    u32,
    order:      u64,
    col:        ^R3D_Collision_World,
}

frac_world_init :: proc(fw: ^Frac_World, desc: Frac_Desc) {
    fw.desc = desc
    if fw.desc.max_debris <= 0 { fw.desc.max_debris = 1 }
    if fw.desc.split_pieces < 2 { fw.desc.split_pieces = 2 }
    if fw.desc.health_per_m3 <= 0 { fw.desc.health_per_m3 = 400 }
    if fw.desc.density <= 0 { fw.desc.density = 600 }
}

frac_world_destroy :: proc(fw: ^Frac_World) {
    if fw.col != nil { r3d_world_remove_source(fw.col, fw) }
    for &p in fw.pieces { r3d_hull_destroy(&p.hull); delete(p.neighbours); delete(p.world) }
    delete(fw.pieces); delete(fw.structures); delete(fw.slots); delete(fw.events)
    fw^ = {}
}

frac_events_clear :: proc(fw: ^Frac_World) { clear(&fw.events) }

@(private="file")
quat_or_id :: proc(q: R3D_Quat) -> R3D_Quat { return q == {} ? R3D_QUAT_IDENTITY : q }

// The piece's frame (body or structure) as a matrix: draw r3d_mesh_hull(&p.hull) with it.
frac_piece_matrix :: proc(fw: ^Frac_World, bw: ^R3D_Body_World, i: int) -> linalg.Matrix4f32 {
    p := &fw.pieces[i]
    if p.state == .Loose && p.slot >= 0 {
        return r3d_body_matrix(&bw.bodies[fw.slots[p.slot].body])
    }
    q := quat_or_id(p.frame_rot)
    pos := p.frame_pos + r3d_quat_rotate(q, p.hull.com)
    rot := r3d_quat_normalize(r3d_quat_mul(q, p.hull.frame))
    return r3d_trs_matrix(R3D_Trs{t = pos, r = rot, s = {1, 1, 1}})
}

// The piece's centre of mass in the world.
frac_piece_centre :: proc(fw: ^Frac_World, bw: ^R3D_Body_World, i: int) -> [3]f32 {
    p := &fw.pieces[i]
    if p.state == .Loose && p.slot >= 0 { return bw.bodies[fw.slots[p.slot].body].pos }
    return p.frame_pos + r3d_quat_rotate(quat_or_id(p.frame_rot), p.hull.com)
}

frac_piece_mesh :: proc(p: ^Frac_Piece) -> R3D_Mesh_Data { return r3d_mesh_hull(&p.hull) }

@(private="file")
piece_world_refresh :: proc(p: ^Frac_Piece) {
    clear(&p.world)
    q := quat_or_id(p.frame_rot)
    rot := r3d_quat_normalize(r3d_quat_mul(q, p.hull.frame))
    base := p.frame_pos + r3d_quat_rotate(q, p.hull.com)
    p.lo = {max(f32), max(f32), max(f32)}
    p.hi = {min(f32), min(f32), min(f32)}
    for v in p.hull.verts {
        w := base + r3d_quat_rotate(rot, v)
        append(&p.world, w)
        p.lo = linalg.min(p.lo, w)
        p.hi = linalg.max(p.hi, w)
    }
}

// A piece from a cell (in the input frame). Returns its index or -1 when the
// cell is too small for a hull.
@(private="file")
piece_add :: proc(fw: ^Frac_World, cell: ^Frac_Poly, frame_pos: [3]f32, frame_rot: R3D_Quat, structure, gen: int) -> int {
    vol, _ := frac_poly_volume(cell)
    if vol < 1e-6 { return -1 }
    pts := frac_poly_points(cell)
    if len(pts) < 4 { return -1 }
    h, ok := r3d_hull_build(pts)
    if !ok { return -1 }
    p := Frac_Piece{hull = h, frame_pos = frame_pos, frame_rot = quat_or_id(frame_rot), structure = structure,
        volume = vol, slot = -1, id = fw.next_id, gen = gen}
    fw.next_id += 1
    p.max_health = max(fw.desc.health_per_m3 * vol, 1)
    p.health = p.max_health
    piece_world_refresh(&p)
    append(&fw.pieces, p)
    fw.stats.pieces = len(fw.pieces)
    return len(fw.pieces) - 1
}

@(private="file")
structure_from_cells :: proc(fw: ^Frac_World, cells: []Frac_Poly, half, pos: [3]f32, rot: R3D_Quat, seed: u64) -> int {
    si := len(fw.structures)
    st := Frac_Structure{pos = pos, rot = quat_or_id(rot), half = half, first = len(fw.pieces), seed = seed}
    // cell index -> piece index
    idx := make([]int, len(cells), context.temp_allocator)
    for &c, i in cells {
        idx[i] = len(c.faces) > 0 ? piece_add(fw, &c, pos, rot, si, 0) : -1
    }
    st.count = len(fw.pieces) - st.first
    // neighbours: a face tagged with another cell, big enough to carry load
    min_area := 0.002 * max(half.x * half.y, half.y * half.z, half.x * half.z)
    for &c, i in cells {
        if idx[i] < 0 { continue }
        for j in 0 ..< len(cells) {
            if j == i || idx[j] < 0 { continue }
            if frac_poly_tag_area(&c, i32(j)) > min_area { append(&fw.pieces[idx[i]].neighbours, i32(idx[j])) }
        }
        // anchored: on the base (the box's -y face, in the structure frame)
        lo: f32 = max(f32)
        for q in c.pts { lo = min(lo, q.y) }
        fw.pieces[idx[i]].anchored = lo <= -half.y + fw.desc.anchor_eps
    }
    append(&fw.structures, st)
    fw.stats.static_ += st.count
    return si
}

// A breakable box (half extents; pos and rot place its centre) cut into
// `cells` Voronoi pieces from seed. Pieces on its base are anchored.
frac_add_box_voronoi :: proc(fw: ^Frac_World, half, pos: [3]f32, rot: R3D_Quat, cells: int, seed: u64) -> int {
    t0 := time.tick_now()
    box := frac_poly_box({}, half, context.temp_allocator)
    rng := rng_make(seed)
    seeds := make([][3]f32, max(cells, 1), context.temp_allocator)
    for &s in seeds {
        s = {rng_range_f(&rng, -half.x, half.x), rng_range_f(&rng, -half.y, half.y), rng_range_f(&rng, -half.z, half.z)} * 0.98
    }
    cs := frac_voronoi(&box, seeds, context.temp_allocator)
    si := structure_from_cells(fw, cs, half, pos, rot, seed)
    fw.stats.fracture_us_max = max(fw.stats.fracture_us_max, time.duration_microseconds(time.tick_since(t0)))
    return si
}

// A breakable box cut by `cuts` random planes (each cut splits every piece it
// crosses), for slabs, planks and masonry with straight breaks.
frac_add_box_cuts :: proc(fw: ^Frac_World, half, pos: [3]f32, rot: R3D_Quat, cuts: int, seed: u64) -> int {
    t0 := time.tick_now()
    rng := rng_make(seed)
    cells := make([dynamic]Frac_Poly, context.temp_allocator)
    append(&cells, frac_poly_box({}, half, context.temp_allocator))
    for c in 0 ..< cuts {
        // a plane through a point inside, the normal mostly across the long axes
        pt := [3]f32{rng_range_f(&rng, -half.x, half.x), rng_range_f(&rng, -half.y, half.y), rng_range_f(&rng, -half.z, half.z)} * 0.7
        a := rng_range_f(&rng, 0, math.TAU)
        tilt := rng_range_f(&rng, -0.5, 0.5)
        n := linalg.normalize([3]f32{math.cos(a), math.sin(a), tilt})
        if half.z > half.x { n = linalg.normalize([3]f32{tilt, math.sin(a), math.cos(a)}) }
        d := linalg.dot(n, pt)
        next := make([dynamic]Frac_Poly, context.temp_allocator)
        for &cell in cells {
            a_ := Frac_Poly{pts = make([dynamic][3]f32, context.temp_allocator), faces = make([dynamic]Frac_Face, context.temp_allocator)}
            b_ := Frac_Poly{pts = make([dynamic][3]f32, context.temp_allocator), faces = make([dynamic]Frac_Face, context.temp_allocator)}
            append(&a_.pts, ..cell.pts[:]); append(&a_.faces, ..cell.faces[:])
            append(&b_.pts, ..cell.pts[:]); append(&b_.faces, ..cell.faces[:])
            frac_poly_clip(&a_, n, d, i32(1000 + c))
            frac_poly_clip(&b_, -n, -d, i32(1000 + c))
            va, _ := frac_poly_volume(&a_)
            vb, _ := frac_poly_volume(&b_)
            if len(a_.faces) > 0 && len(b_.faces) > 0 && va > 1e-5 && vb > 1e-5 {
                append(&next, a_, b_)
            } else {
                append(&next, cell)
            }
        }
        cells = next
    }
    // neighbours from shared cut planes: two cells touch when their cut faces
    // on the same plane overlap; approximate with the distance of their hulls
    si := len(fw.structures)
    st := Frac_Structure{pos = pos, rot = quat_or_id(rot), half = half, first = len(fw.pieces), seed = seed}
    idx := make([]int, len(cells), context.temp_allocator)
    for &c, i in cells { idx[i] = piece_add(fw, &c, pos, rot, si, 0) }
    st.count = len(fw.pieces) - st.first
    for &c, i in cells {
        if idx[i] < 0 { continue }
        lo: f32 = max(f32)
        for q in c.pts { lo = min(lo, q.y) }
        fw.pieces[idx[i]].anchored = lo <= -half.y + fw.desc.anchor_eps
        for &e, j in cells {
            if j == i || idx[j] < 0 { continue }
            if polys_touch(&c, &e) { append(&fw.pieces[idx[i]].neighbours, i32(idx[j])) }
        }
    }
    append(&fw.structures, st)
    fw.stats.static_ += st.count
    fw.stats.fracture_us_max = max(fw.stats.fracture_us_max, time.duration_microseconds(time.tick_since(t0)))
    return si
}

// Two cells share a face: a face of a with a vertex set lying on a face plane
// of b, opposite normals, and overlapping (a vertex of one strictly inside the
// other's face, or their centres close).
@(private="file")
polys_touch :: proc(a, b: ^Frac_Poly) -> bool {
    for fa in a.faces {
        if fa.tag < 0 { continue }
        na := face_normal(a, fa)
        ca := face_centre(a, fa)
        for fb in b.faces {
            if fb.tag != fa.tag { continue }
            nb := face_normal(b, fb)
            if linalg.dot(na, nb) > -0.99 { continue }
            if abs(linalg.dot(na, face_centre(b, fb) - ca)) > 1e-3 { continue }
            // overlap: the centre of one inside the other's polygon
            if point_in_face(b, fb, ca) || point_in_face(a, fa, face_centre(b, fb)) { return true }
        }
    }
    return false
}

@(private="file")
face_normal :: proc(p: ^Frac_Poly, f: Frac_Face) -> [3]f32 {
    o := p.pts[f.first]
    n: [3]f32
    for k in 1 ..< f.count - 1 { n += linalg.cross(p.pts[f.first + k] - o, p.pts[f.first + k + 1] - o) }
    l := linalg.length(n)
    return l > 1e-12 ? n / l : {0, 1, 0}
}

@(private="file")
face_centre :: proc(p: ^Frac_Poly, f: Frac_Face) -> [3]f32 {
    c: [3]f32
    for k in 0 ..< f.count { c += p.pts[f.first + k] }
    return c / f32(f.count)
}

@(private="file")
point_in_face :: proc(p: ^Frac_Poly, f: Frac_Face, x: [3]f32) -> bool {
    n := face_normal(p, f)
    for k in 0 ..< f.count {
        a := p.pts[f.first + k]
        b := p.pts[f.first + (k + 1) % f.count]
        if linalg.dot(linalg.cross(b - a, x - a), n) < -1e-6 { return false }
    }
    return true
}

// ---------------------------------------------------------------------------
// The debris pool

@(private="file")
hull_clone :: proc(h: ^R3D_Hull) -> (o: R3D_Hull) {
    o = h^
    o.verts = make([dynamic][3]f32); append(&o.verts, ..h.verts[:])
    o.face_verts = make([dynamic]i32); append(&o.face_verts, ..h.face_verts[:])
    o.faces = make([dynamic]R3D_Hull_Face); append(&o.faces, ..h.faces[:])
    o.edges = make([dynamic]R3D_Hull_Edge); append(&o.edges, ..h.edges[:])
    return
}

@(private="file")
slot_free :: proc(fw: ^Frac_World, bw: ^R3D_Body_World, si: int, kind: Frac_Event_Kind) {
    s := &fw.slots[si]
    if s.piece < 0 { return }
    p := &fw.pieces[s.piece]
    b := &bw.bodies[s.body]
    append(&fw.events, Frac_Event{kind = kind, piece = s.piece, pos = b.pos, normal = {0, 1, 0}, size = p.hull.radius})
    p.state = .Gone
    p.slot = -1
    b.disabled = true
    b.vel, b.ang_vel = {}, {}
    s.piece = -1
}

// A body for piece i (taking a free slot, a new one under the budget, or the
// oldest debris's).
@(private="file")
piece_release :: proc(fw: ^Frac_World, bw: ^R3D_Body_World, i: int, vel, ang_vel: [3]f32) {
    p := &fw.pieces[i]
    if fw.desc.min_thickness > 0 && p.hull.inner < fw.desc.min_thickness {
        // a sliver: dust (an event for the effects), never a body
        append(&fw.events, Frac_Event{kind = .Crumble, piece = i, pos = frac_piece_centre(fw, bw, i), normal = {0, 1, 0}, size = p.hull.radius})
        p.state = .Gone
        p.slot = -1
        fw.stats.crumbled += 1
        return
    }
    si := -1
    for s, k in fw.slots { if s.piece < 0 { si = k; break } }
    if si < 0 && len(fw.slots) < fw.desc.max_debris {
        append(&fw.slots, Frac_Slot{body = -1, hull = -1, piece = -1})
        si = len(fw.slots) - 1
    }
    if si < 0 {
        oldest := 0
        for s, k in fw.slots { if s.order < fw.slots[oldest].order { oldest = k } }
        slot_free(fw, bw, oldest, .Evict)
        fw.stats.evicted += 1
        si = oldest
    }
    s := &fw.slots[si]
    // the hull: a fresh copy in the slot's place
    if s.hull < 0 {
        append(&bw.hulls, hull_clone(&p.hull))
        s.hull = len(bw.hulls) - 1
    } else {
        r3d_hull_destroy(&bw.hulls[s.hull])
        bw.hulls[s.hull] = hull_clone(&p.hull)
    }
    mass := max(fw.desc.density * p.volume, 0.5)
    nb := r3d_body_add_hull(bw, s.hull, p.frame_pos, mass, p.frame_rot, vel)
    bw.bodies[nb].ang_vel = ang_vel
    bw.bodies[nb].friction = 0.7
    bw.bodies[nb].restitution = 0.05
    if s.body < 0 {
        s.body = nb
    } else {
        bw.bodies[s.body] = bw.bodies[nb]
        pop(&bw.bodies)
        clear(&bw.shape_cache) // the slot's old contacts must not warm-start the new piece
    }
    s.piece = i
    s.age = 0
    fw.order += 1
    s.order = fw.order
    p.state = .Loose
    p.slot = si
}

@(private="file")
count_live :: proc(fw: ^Frac_World) {
    n := 0
    for s in fw.slots { if s.piece >= 0 { n += 1 } }
    fw.stats.live = n
    fw.stats.peak_live = max(fw.stats.peak_live, n)
    st := 0
    for p in fw.pieces { if p.state == .Static { st += 1 } }
    fw.stats.static_ = st
}

// Intact pieces not connected to an anchor through intact neighbours fall.
@(private="file")
support_check :: proc(fw: ^Frac_World, bw: ^R3D_Body_World) {
    n := len(fw.pieces)
    held := make([]bool, n, context.temp_allocator)
    queue := make([dynamic]int, context.temp_allocator)
    for p, i in fw.pieces { if p.state == .Static && p.anchored && p.gen == 0 { held[i] = true; append(&queue, i) } }
    for h := 0; h < len(queue); h += 1 {
        for j in fw.pieces[queue[h]].neighbours {
            if !held[j] && fw.pieces[j].state == .Static { held[j] = true; append(&queue, int(j)) }
        }
    }
    for i in 0 ..< n {
        p := &fw.pieces[i]
        if p.state != .Static || held[i] { continue }
        c := frac_piece_centre(fw, bw, i)
        append(&fw.events, Frac_Event{kind = .Fall, piece = i, pos = c, normal = {0, 1, 0}, size = p.hull.radius})
        piece_release(fw, bw, i, {}, {})
        fw.structures[p.structure].broken += 1
        fw.stats.falls += 1
    }
}

// Runtime fracture: a loose piece becomes split_pieces Voronoi cells of its
// own hull (seeds from its id), moving as it did plus a burst from the hit.
@(private="file")
piece_split :: proc(fw: ^Frac_World, bw: ^R3D_Body_World, i: int, from: [3]f32, push: f32) -> bool {
    t0 := time.tick_now()
    p := &fw.pieces[i]
    if p.slot < 0 { return false }
    b := bw.bodies[fw.slots[p.slot].body]
    poly := frac_poly_from_hull(&p.hull, context.temp_allocator)
    rng := rng_make(rng_seed_derive(u64(p.id) * 2654435761 + 17, u64(p.gen)))
    seeds := make([][3]f32, fw.desc.split_pieces, context.temp_allocator)
    r := p.hull.inner
    for &s in seeds { s = {rng_range_f(&rng, -r, r), rng_range_f(&rng, -r, r), rng_range_f(&rng, -r, r)} }
    cells := frac_voronoi(&poly, seeds, context.temp_allocator)
    st, gen := p.structure, p.gen + 1
    slot_free(fw, bw, p.slot, .Split)
    first := len(fw.pieces)
    for &c in cells {
        if len(c.faces) == 0 { continue }
        piece_add(fw, &c, b.pos, b.rot, st, gen)
    }
    fw.stats.splits += 1
    for k in first ..< len(fw.pieces) {
        cpos := frac_piece_centre(fw, bw, k)
        away := cpos - from
        l := linalg.length(away)
        dir := l > 1e-4 ? away / l : [3]f32{0, 1, 0}
        // the parent's velocity at the child's centre, plus the burst
        v := b.vel + linalg.cross(b.ang_vel, cpos - b.pos) + dir * push
        piece_release(fw, bw, k, v, b.ang_vel)
    }
    fw.stats.fracture_us_max = max(fw.stats.fracture_us_max, time.duration_microseconds(time.tick_since(t0)))
    return true
}

// Damage in a sphere (world): every intact or loose piece within radius of
// point loses amount, scaled by how close it is; a piece at 0 health breaks
// loose (pushed away at push m/s) or, when loose and big enough, splits.
// Then the support check. Returns the pieces that broke or split.
frac_damage :: proc(fw: ^Frac_World, bw: ^R3D_Body_World, point: [3]f32, radius, amount: f32, push: f32 = 3) -> int {
    t0 := time.tick_now()
    broke := 0
    n := len(fw.pieces) // splits append: they are not hit again this call
    for i in 0 ..< n {
        p := &fw.pieces[i]
        if p.state == .Gone { continue }
        c := frac_piece_centre(fw, bw, i)
        d := max(linalg.length(c - point) - p.hull.radius * 0.6, 0)
        if d > radius { continue }
        p.health -= amount * (1 - d / max(radius, 1e-3) * 0.7)
        if p.health > 0 { continue }
        away := c - point
        l := linalg.length(away)
        dir := l > 1e-4 ? away / l : [3]f32{0, 1, 0}
        switch p.state {
        case .Static:
            append(&fw.events, Frac_Event{kind = .Break, piece = i, pos = c, normal = dir, size = p.hull.radius})
            spin := linalg.cross(dir, [3]f32{0, 1, 0}) * push * 0.6
            piece_release(fw, bw, i, dir * push, spin)
            fw.structures[p.structure].broken += 1
            fw.stats.breaks += 1
            broke += 1
        case .Loose:
            if fw.desc.min_split_volume > 0 && p.volume >= fw.desc.min_split_volume && p.gen < fw.desc.max_gen {
                if piece_split(fw, bw, i, point, push * 0.5) { broke += 1 }
            } else {
                p.health = 0
            }
        case .Gone:
        }
    }
    if broke > 0 { support_check(fw, bw) }
    count_live(fw)
    fw.stats.damage_us_last = time.duration_microseconds(time.tick_since(t0))
    return broke
}

// Ages the debris: pieces past lifetime expire (their slots free up).
frac_step :: proc(fw: ^Frac_World, bw: ^R3D_Body_World, dt: f32) {
    t0 := time.tick_now()
    for &s, k in fw.slots {
        if s.piece < 0 { continue }
        s.age += dt
        b := &bw.bodies[s.body]
        // fell out of the world, or lived its time
        if (fw.desc.lifetime > 0 && s.age > fw.desc.lifetime) || b.pos.y < -200 {
            slot_free(fw, bw, k, .Expire)
            fw.stats.expired += 1
        }
    }
    count_live(fw)
    fw.stats.step_us_last = time.duration_microseconds(time.tick_since(t0))
}

// A hash of the pieces' states and the loose bodies' poses (determinism checks).
frac_hash :: proc(fw: ^Frac_World, bw: ^R3D_Body_World) -> u64 {
    h := u64(0xcbf29ce484222325)
    for p, i in fw.pieces {
        st := [2]i32{i32(p.state), i32(p.slot)}
        h = ser_hash(([^]u8)(&st)[:size_of(st)], h)
        if p.state == .Loose && p.slot >= 0 {
            b := bw.bodies[fw.slots[p.slot].body]
            q := [7]i32{i32(b.pos.x * 1000), i32(b.pos.y * 1000), i32(b.pos.z * 1000), i32(b.rot.x * 1000), i32(b.rot.y * 1000), i32(b.rot.z * 1000), i32(b.rot.w * 1000)}
            h = ser_hash(([^]u8)(&q)[:size_of(q)], h)
        }
        _ = i
    }
    return h
}

// ---------------------------------------------------------------------------
// Collision: the intact pieces as triangles.

@(private="file")
frac_collide_query :: proc(user: rawptr, bmin, bmax: [3]f32, mask: u32, out: ^[dynamic]R3D_Tri) {
    fw := (^Frac_World)(user)
    for &p in fw.pieces {
        if p.state != .Static { continue }
        if bmax.x < p.lo.x || bmin.x > p.hi.x || bmax.y < p.lo.y || bmin.y > p.hi.y || bmax.z < p.lo.z || bmin.z > p.hi.z { continue }
        for f in p.hull.faces {
            a := p.world[p.hull.face_verts[f.first]]
            for k in 1 ..< f.count - 1 {
                append(out, r3d_tri_make(a, p.world[p.hull.face_verts[f.first + k]], p.world[p.hull.face_verts[f.first + k + 1]], mask))
            }
        }
    }
}

// Adds the intact pieces to a collision world (removed by frac_world_destroy).
frac_attach :: proc(fw: ^Frac_World, col: ^R3D_Collision_World, mask: u32 = 0) {
    fw.col = col
    r3d_world_add_source(col, frac_collide_query, fw, mask)
}

// The structure's intact share (1 = whole).
frac_structure_intact :: proc(fw: ^Frac_World, s: int) -> f32 {
    st := &fw.structures[s]
    if st.count == 0 { return 0 }
    n := 0
    for i in st.first ..< st.first + st.count { if fw.pieces[i].state == .Static { n += 1 } }
    return f32(n) / f32(st.count)
}
