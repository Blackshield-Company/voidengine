package voidengine

// The Level tab's pieces and terrain in a running game (docs/LEVEL-TOOLS.md).
//
// Studio saves a blockout as ordinary scene nodes: a unit shape per piece and
// a height grid per terrain. scene_level_load reads them from a scene file and
// builds one Scene_Level: a model to draw and world-space triangles to walk on.
//
//   level := ve.scene_level_load_args(os.args)          // the scene the game was started with
//   ve.scene_level_collide(&level, &world, MASK)        // solid in the game's collision world
//   ve.scene_level_add_gi(&level, &gfx)                 // before scene_gfx_build
//   ve.scene_level_draw(&level, r, &pbr, shadow)        // in the shadow, probe and main passes
//
// Games without a collision world ask scene_level_blocks (grid cells) and
// scene_level_push (circles on a flat floor) instead. A scene without pieces
// gives an empty level, and every call on an empty level does nothing.

import "core:math"
import "core:math/linalg"
import "core:strings"

// The materials of the built model, in this order.
Scene_Level_Part :: enum { Box, Wall, Floor, Ramp, Stairs, Terrain }

@(private="file")
PART_COLORS := [Scene_Level_Part][4]f32{
    .Box     = {0.50, 0.47, 0.43, 1},
    .Wall    = {0.58, 0.57, 0.54, 1},
    .Floor   = {0.40, 0.42, 0.45, 1},
    .Ramp    = {0.55, 0.44, 0.31, 1},
    .Stairs  = {0.47, 0.42, 0.52, 1},
    .Terrain = {0.27, 0.36, 0.19, 1},
}

// How far terrain is drawn above its real height, so untouched terrain at the
// height of a game's own floor does not flicker against it.
SCENE_LEVEL_TERRAIN_LIFT :: f32(0.02)

@(private)
SCENE_LEVEL_ALL :: u32(0xffffffff)

@(private)
Scene_Level_Solid :: struct {
    inverse: linalg.Matrix4f32, // world to unit shape
    shape:   Scene_Level_Part,
    steps:   int,
}

Scene_Level :: struct {
    pieces:   int, // blockout pieces built
    terrains: int,
    lo, hi:   [3]f32, // world bounds ({} when empty)
    model:    R3D_Model, // materials in Scene_Level_Part order
    col:      R3D_Collision_World, // the level alone: one mesh, every mask bit set
    solids:   [dynamic]Scene_Level_Solid,
    fields:   [dynamic]R3D_Heightfield,
    gl:       GL3D_Model, // uploaded by the first draw
    uploaded: bool,
}

scene_level_empty :: proc "contextless" (lv: ^Scene_Level) -> bool { return lv.pieces == 0 && lv.terrains == 0 }

// The level in the scene the game was started with: --scene FILE, or
// RENDER_SETTINGS_SCENE (the rule of render_settings_load_args). `also` names
// further scene files to build with it; the same file twice counts once.
scene_level_load_args :: proc(args: []string, also: ..string) -> Scene_Level {
    path := RENDER_SETTINGS_SCENE
    for i in 0 ..< max(len(args) - 1, 0) { if args[i] == "--scene" { path = args[i + 1] } }
    paths := make([dynamic]string, context.temp_allocator)
    append(&paths, path)
    add: for p in also {
        for q in paths { if q == p { continue add } }
        append(&paths, p)
    }
    return scene_level_load(..paths[:])
}

// The level of one or more scene files. A file that is missing is skipped
// (games run without a scene); one that does not parse is reported and skipped.
scene_level_load :: proc(paths: ..string) -> Scene_Level {
    docs := make([dynamic]Scene_Doc, context.temp_allocator)
    defer for &d in docs { scene_doc_destroy(&d) }
    for p in paths {
        data, found := asset_read(p, context.temp_allocator)
        if !found { continue }
        doc, err := scene_doc_parse(string(data))
        if err != "" { report_eprintln("scene level:", p, err); continue }
        append(&docs, doc)
    }
    return scene_level_make(docs[:])
}

// Builds the pieces and terrain of parsed scenes. Free with scene_level_destroy.
scene_level_make :: proc(docs: []Scene_Doc) -> (lv: Scene_Level) {
    meshes: [Scene_Level_Part]R3D_Mesh_Data
    defer for &m in meshes { r3d_mesh_data_destroy(&m) }
    tris := make([dynamic]R3D_Tri)
    for &doc in docs {
        for &n in doc.nodes {
            if scene_doc_bool(&n, "@blockout") { add_piece(&lv, &n, &meshes, &tris) }
            if hf, ok := scene_doc_terrain(&n); ok { add_terrain(&lv, hf, &meshes[.Terrain], &tris) }
        }
    }
    if scene_level_empty(&lv) { delete(tris); return }
    lv.lo, lv.hi = {max(f32), max(f32), max(f32)}, {min(f32), min(f32), min(f32)}
    for &t in tris {
        a, b := r3d_tri_bounds(&t)
        lv.lo, lv.hi = linalg.min(lv.lo, a), linalg.max(lv.hi, b)
    }
    r3d_world_add_mesh(&lv.col, tris)
    for part in Scene_Level_Part {
        mt := r3d_default_material()
        mt.name = strings.clone(part_name(part))
        mt.base_color = PART_COLORS[part]
        mt.roughness = 0.9
        append(&lv.model.materials, mt)
        if len(meshes[part].indices) > 0 { r3d_model_add_mesh(&lv.model, part_name(part), &meshes[part], int(part)) }
    }
    return
}

// Frees the level, its GL buffers too when it was drawn (call it while the GL
// context is alive).
scene_level_destroy :: proc(lv: ^Scene_Level) {
    if lv.uploaded { gl3d_model_destroy(&lv.gl) }
    r3d_model_destroy(&lv.model)
    r3d_world_destroy(&lv.col)
    delete(lv.solids)
    for &f in lv.fields { r3d_heightfield_destroy(&f) }
    delete(lv.fields)
    lv^ = {}
}

// Makes the level solid in a game's collision world, with that game's mask.
// `offset` moves it (a world with a floating origin). Returns the index of the
// mesh in w.meshes, -1 for an empty level.
scene_level_collide :: proc(lv: ^Scene_Level, w: ^R3D_Collision_World, mask: u32, offset := [3]f32{}) -> int {
    if scene_level_empty(lv) { return -1 }
    src := lv.col.meshes[0].tris[:]
    tris := make([dynamic]R3D_Tri, 0, len(src))
    for t in src { append(&tris, R3D_Tri{a = t.a + offset, b = t.b + offset, c = t.c + offset, n = t.n, mask = mask}) }
    return r3d_world_add_mesh(w, tris)
}

// The level as a collider that follows a floating origin: `offset` is read at
// every query, so a rebase only changes that value. Both pointers must stay
// valid until r3d_world_remove_source(w, src) or the world is destroyed.
Scene_Level_Source :: struct {
    level:  ^Scene_Level,
    offset: [3]f32,
}

scene_level_collide_moving :: proc(src: ^Scene_Level_Source, w: ^R3D_Collision_World, mask: u32 = 0) {
    if src.level == nil || scene_level_empty(src.level) { return }
    r3d_world_add_source(w, proc(user: rawptr, bmin, bmax: [3]f32, mask: u32, out: ^[dynamic]R3D_Tri) {
        s := cast(^Scene_Level_Source)user
        first := len(out)
        r3d_tri_mesh_query(&s.level.col.meshes[0], bmin - s.offset, bmax - s.offset, SCENE_LEVEL_ALL, out)
        for &t in out[first:] { t.a += s.offset; t.b += s.offset; t.c += s.offset; t.mask = mask }
    }, src, mask)
}

// The level's triangles for the baked probe light (before scene_gfx_build).
scene_level_add_gi :: proc(lv: ^Scene_Level, sg: ^Scene_Gfx, offset := [3]f32{}) {
    if scene_level_empty(lv) { return }
    scene_gfx_add_model(sg, &lv.model, linalg.matrix4_translate_f32(offset))
}

// Draws the level: shadow = true inside a shadow pass. Uploads it the first
// time, so it needs no set-up call. Keep the Scene_Level where it is while the
// game runs (a global, or in the game's own heap struct).
scene_level_draw :: proc(lv: ^Scene_Level, r: ^GL3D_Renderer, pbr: ^GL3D_Pbr, shadow := false, offset := [3]f32{}) {
    if scene_level_empty(lv) { return }
    if !lv.uploaded { lv.gl, lv.uploaded = gl3d_model_upload(&lv.model), true }
    m := linalg.matrix4_translate_f32(offset)
    if shadow { gl3d_pbr_draw_model_shadow(r, pbr, &lv.gl, nil, m) } else { gl3d_pbr_draw_model(r, pbr, &lv.gl, nil, m) }
}

// True when anything of the level is inside the box: a surface crossing it, or
// the box deep inside a piece or under terrain. For grid games: ask per cell
// with the height range a unit fills, starting above what it can step over.
scene_level_blocks :: proc(lv: ^Scene_Level, lo, hi: [3]f32) -> bool {
    if scene_level_empty(lv) { return false }
    if hi.x < lv.lo.x || hi.z < lv.lo.z || lo.x > lv.hi.x || lo.z > lv.hi.z || lo.y > lv.hi.y { return false }
    mid, half := (lo + hi) / 2, (hi - lo) / 2
    for &t in r3d_world_gather(&lv.col, lo, hi, SCENE_LEVEL_ALL) { if tri_in_box(&t, mid, half) { return true } }
    return level_inside(lv, mid)
}

// Pushes an upright body on a flat floor out of the level, sideways only: `p`
// is its foot point, `step` the height it walks over. Returns the new foot
// point (p itself when nothing is in the way).
scene_level_push :: proc(lv: ^Scene_Level, p: [3]f32, radius, height: f32, step: f32 = 0.4) -> [3]f32 {
    if scene_level_empty(lv) { return p }
    q := p
    a := [3]f32{0, step + radius, 0}
    b := [3]f32{0, max(height - radius, step + radius), 0}
    for _ in 0 ..< 3 {
        d := r3d_capsule_depenetrate(&lv.col, q + a, q + b, radius, SCENE_LEVEL_ALL)
        if abs(d.x) + abs(d.z) < 1e-5 { break }
        q.x += d.x
        q.z += d.z
    }
    return q
}

// A small thing carried into a piece or under terrain (a ball at the feet of a
// player who walks over low steps): straight up onto the surface above it. p is
// its centre; p itself when it is outside.
scene_level_lift :: proc(lv: ^Scene_Level, p: [3]f32, radius: f32) -> [3]f32 {
    if scene_level_empty(lv) || !level_inside(lv, p) { return p }
    t, _, hit := r3d_raycast(&lv.col, p, {0, 1, 0}, lv.hi.y - lv.lo.y + 1, SCENE_LEVEL_ALL)
    return hit ? p + {0, t + radius, 0} : p
}

// The raycast vehicle only feels the ground under its wheels: this keeps its
// body out of walls. The speed into the wall is lost; returned for damage and
// sound (0 when nothing was hit).
scene_level_push_vehicle :: proc(lv: ^Scene_Level, v: ^R3D_Vehicle, radius: f32) -> (hit: f32) {
    if scene_level_empty(lv) { return }
    foot := v.pos - {0, v.cg_height, 0}
    d := scene_level_push(lv, foot, radius, 2 * radius, 0.5) - foot
    l := linalg.length(d)
    if l < 1e-5 { return }
    v.pos += d
    n := d / l
    fwd, left := r3d_vehicle_forward(v), r3d_vehicle_left(v)
    into := -linalg.dot(fwd * v.vx + left * v.vy, n)
    if into <= 0 { return }
    v.vx += into * linalg.dot(n, fwd)
    v.vy += into * linalg.dot(n, left)
    return into
}

// Height of the level's highest surface at or below `from`; false when there is none.
scene_level_ground :: proc(lv: ^Scene_Level, from: [3]f32) -> (y: f32, ok: bool) {
    if scene_level_empty(lv) { return }
    y = r3d_ground_below(&lv.col, from, SCENE_LEVEL_ALL, max(from.y - lv.lo.y + 1, 1))
    return y, y > math.inf_f32(-1)
}

// ---------------------------------------------------------------------------
// Building
// ---------------------------------------------------------------------------

@(private="file")
part_name :: proc(p: Scene_Level_Part) -> string {
    switch p {
    case .Box:     return "level_box"
    case .Wall:    return "level_wall"
    case .Floor:   return "level_floor"
    case .Ramp:    return "level_ramp"
    case .Stairs:  return "level_stairs"
    case .Terrain: return "level_terrain"
    }
    return ""
}

@(private="file")
add_piece :: proc(lv: ^Scene_Level, n: ^Scene_Doc_Node, meshes: ^[Scene_Level_Part]R3D_Mesh_Data, tris: ^[dynamic]R3D_Tri) {
    m := n.world
    det := linalg.determinant(linalg.Matrix3f32(m))
    if !(abs(det) > 1e-9) { return } // squashed flat (or not a number): nothing to stand on
    shape := Scene_Level_Part.Box
    switch scene_doc_string(n, "blockout.shape", "box") {
    case "wall":   shape = .Wall
    case "floor":  shape = .Floor
    case "ramp":   shape = .Ramp
    case "stairs": shape = .Stairs
    }
    steps := scene_doc_int(n, "blockout.steps", 8)
    steps = math.clamp(steps if steps != 0 else 8, 2, 64) // as Studio draws it (pieces.ts)
    b := Piece_Build{mesh = &meshes[shape], tris = tris, m = m, flip = det < 0}
    A, B :: f32(-0.5), f32(0.5)
    // corners counter-clockwise from outside; the low edge of ramps and stairs is at +z
    quad(&b, {A, A, A}, {B, A, A}, {B, A, B}, {A, A, B}) // bottom
    quad(&b, {B, A, A}, {A, A, A}, {A, B, A}, {B, B, A}) // -z
    #partial switch shape {
    case .Ramp:
        quad(&b, {A, A, B}, {B, A, B}, {B, B, A}, {A, B, A})
        tri(&b, {B, A, B}, {B, A, A}, {B, B, A})
        tri(&b, {A, A, A}, {A, A, B}, {A, B, A})
    case .Stairs:
        for i in 0 ..< steps {
            y0, y1 := A + f32(i) / f32(steps), A + f32(i + 1) / f32(steps)
            z0, z1 := B - f32(i) / f32(steps), B - f32(i + 1) / f32(steps)
            quad(&b, {A, y0, z0}, {B, y0, z0}, {B, y1, z0}, {A, y1, z0}) // riser
            quad(&b, {A, y1, z0}, {B, y1, z0}, {B, y1, z1}, {A, y1, z1}) // tread
            quad(&b, {B, A, z0}, {B, A, z1}, {B, y1, z1}, {B, y1, z0}) // the sides, a column per step
            quad(&b, {A, A, z1}, {A, A, z0}, {A, y1, z0}, {A, y1, z1})
        }
    case:
        quad(&b, {A, B, B}, {B, B, B}, {B, B, A}, {A, B, A})
        quad(&b, {A, A, B}, {B, A, B}, {B, B, B}, {A, B, B})
        quad(&b, {B, A, B}, {B, A, A}, {B, B, A}, {B, B, B})
        quad(&b, {A, A, A}, {A, A, B}, {A, B, B}, {A, B, A})
    }
    append(&lv.solids, Scene_Level_Solid{inverse = linalg.inverse(m), shape = shape, steps = steps})
    lv.pieces += 1
}

@(private="file")
Piece_Build :: struct {
    mesh: ^R3D_Mesh_Data,
    tris: ^[dynamic]R3D_Tri,
    m:    linalg.Matrix4f32,
    flip: bool, // a mirrored node turns its faces inside out
}

@(private="file")
quad :: proc(b: ^Piece_Build, p0, p1, p2, p3: [3]f32) {
    tri(b, p0, p1, p2)
    tri(b, p0, p2, p3)
}

@(private="file")
tri :: proc(b: ^Piece_Build, p0, p1, p2: [3]f32) {
    v := [3][3]f32{(b.m * [4]f32{p0.x, p0.y, p0.z, 1}).xyz, (b.m * [4]f32{p1.x, p1.y, p1.z, 1}).xyz, (b.m * [4]f32{p2.x, p2.y, p2.z, 1}).xyz}
    if b.flip { v[1], v[2] = v[2], v[1] }
    t := r3d_tri_make(v[0], v[1], v[2], SCENE_LEVEL_ALL)
    append(b.tris, t)
    base := u32(len(b.mesh.vertices))
    for p in v { append(&b.mesh.vertices, R3D_Vertex{pos = p, normal = t.n, uv = metre_uv(p, t.n)}) }
    append(&b.mesh.indices, base, base + 1, base + 2)
}

// One texture repeat per metre, projected along the face's main axis.
@(private="file")
metre_uv :: proc "contextless" (p, n: [3]f32) -> [2]f32 {
    a := linalg.abs(n)
    if a.y >= a.x && a.y >= a.z { return {p.x, p.z} }
    if a.x >= a.z { return {p.z, -p.y} }
    return {p.x, -p.y}
}

@(private="file")
add_terrain :: proc(lv: ^Scene_Level, field: R3D_Heightfield, mesh: ^R3D_Mesh_Data, tris: ^[dynamic]R3D_Tri) {
    hf := field
    base := u32(len(mesh.vertices))
    for j in 0 ..< hf.size {
        for i in 0 ..< hf.size {
            x, z := hf.origin.x + f32(i) * hf.spacing, hf.origin.y + f32(j) * hf.spacing
            append(&mesh.vertices, R3D_Vertex{pos = {x, r3d_hf_at(&hf, i, j) + SCENE_LEVEL_TERRAIN_LIFT, z}, normal = r3d_hf_normal(&hf, x, z), uv = {x, z}})
        }
    }
    // the split r3d_hf_query collides with: a-c-b, b-c-d
    for j in 0 ..< hf.size - 1 {
        for i in 0 ..< hf.size - 1 {
            a := base + u32(j * hf.size + i)
            c := a + u32(hf.size)
            append(&mesh.indices, a, c, a + 1, a + 1, c, c + 1)
        }
    }
    e := r3d_hf_extent(&hf)
    r3d_hf_query(&hf, {hf.origin.x, min(f32), hf.origin.y}, {hf.origin.x + e, max(f32), hf.origin.y + e}, SCENE_LEVEL_ALL, tris)
    append(&lv.fields, hf)
    lv.terrains += 1
}

// ---------------------------------------------------------------------------
// Queries
// ---------------------------------------------------------------------------

// Inside a piece, or under terrain.
@(private="file")
level_inside :: proc(lv: ^Scene_Level, p: [3]f32) -> bool {
    for &s in lv.solids { if solid_contains(&s, p) { return true } }
    for &f in lv.fields {
        e := r3d_hf_extent(&f)
        if p.x < f.origin.x || p.z < f.origin.y || p.x > f.origin.x + e || p.z > f.origin.y + e { continue }
        if r3d_hf_height_tri(&f, p.x, p.z) > p.y { return true }
    }
    return false
}

@(private="file")
solid_contains :: proc(s: ^Scene_Level_Solid, p: [3]f32) -> bool {
    q := (s.inverse * [4]f32{p.x, p.y, p.z, 1}).xyz + 0.5 // 0..1 in the unit shape
    for v in q { if !(v >= 0 && v <= 1) { return false } }
    #partial switch s.shape {
    case .Ramp:   return q.y <= 1 - q.z
    case .Stairs: return q.y <= math.floor((1 - q.z) * f32(s.steps) + 1) / f32(s.steps)
    }
    return true
}

// Separating axes of a triangle and an axis-aligned box; touching does not count.
@(private="file")
tri_in_box :: proc "contextless" (t: ^R3D_Tri, mid, half: [3]f32) -> bool {
    v := [3][3]f32{t.a - mid, t.b - mid, t.c - mid}
    apart :: proc "contextless" (v: [3][3]f32, half, axis: [3]f32) -> bool {
        a, b, c := linalg.dot(v[0], axis), linalg.dot(v[1], axis), linalg.dot(v[2], axis)
        r := linalg.dot(half, linalg.abs(axis))
        if r < 1e-9 { return false } // parallel edges: no axis
        return min(a, b, c) >= r - 1e-5 || max(a, b, c) <= -r + 1e-5
    }
    units := [3][3]f32{{1, 0, 0}, {0, 1, 0}, {0, 0, 1}}
    for u in units { if apart(v, half, u) { return false } }
    if apart(v, half, t.n) { return false }
    edges := [3][3]f32{v[1] - v[0], v[2] - v[1], v[0] - v[2]}
    for e in edges { for u in units { if apart(v, half, linalg.cross(e, u)) { return false } } }
    return true
}
