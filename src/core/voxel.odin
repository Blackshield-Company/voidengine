package voidengine

// ============================================================================
// voxel: block worlds. A Vox_World is a grid of VOX_N^3 chunks of block ids
// (0 = air), stored palette-compressed: each chunk keeps the list of the block
// ids it uses and 0, 1, 2, 4 or 8 bits per voxel into that list (a chunk of
// one block, all air or all stone, holds no voxel data at all).
//
//   - Streaming: columns of chunks (x, z) are keys of the engine's Streamer
//     (streamer.odin, the one under world_stream): the game's generator fills
//     chunks on the worker threads, nearest column first, the main thread
//     integrates a few a frame and drops columns past unload_radius. An edited
//     chunk that leaves keeps its blocks (serialized, palette-compressed) and
//     comes back with them; vox_world_save / _load persist every edited chunk.
//   - Meshing: greedy meshing per chunk (faces of the same block and the same
//     corner occlusion merged into rectangles), with per-corner ambient
//     occlusion in the vertex colour. A changed chunk is marked dirty (and its
//     neighbour, when the edit is on the shared face); vox_world_remesh meshes
//     the dirty chunks on the job pool (jobs.odin) from padded copies taken on
//     the main thread, nearest first, at most remesh_per_frame a frame.
//   - Collision: vox_world_attach adds the world to an R3D_Collision_World as
//     a triangle source: queries get the exposed faces of the solid blocks in
//     the box, so the capsule controller (kcc3d), rigid bodies (rigid3d) and
//     ray casts stand on, hit and roll over blocks with no extra code.
//   - Edits: vox_set / vox_get, vox_fill_box, vox_fill_sphere, and the DDA ray
//     cast vox_raycast (which block and which face is under the cursor).
//
// Coordinates: voxel (x, y, z) covers local [x, x+1) * voxel_size from the
// world's origin (Vox_World.origin, in local space); y is up, chunks exist
// for y in [0, height_chunks * VOX_N). Drawing: gl3d_voxel.odin.
//
//   vw: Vox_World
//   vox_world_init(&vw, desc, my_gen, &my_gen_state)
//   vox_world_attach(&vw, &collision)
//   each frame: vox_world_update(&vw, player_pos); vox_world_remesh(&vw, &jobs)
// ============================================================================

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:sync"
import "core:time"

VOX_N     :: 16           // voxels per chunk side
VOX_N3    :: VOX_N * VOX_N * VOX_N
VOX_P     :: VOX_N + 2    // padded side of a meshing copy
VOX_AIR   :: u8(0)
VOX_MAGIC   :: u32(0x57584F56) // "VOXW"
VOX_VERSION :: u32(1)

Vox_Block :: struct {
    name:      string,
    color:     [3]f32, // linear base colour
    roughness: f32,
    metallic:  f32,
    emissive:  [3]f32,
    solid:     bool,  // collides and hides the faces it touches (air is not)
    hardness:  f32,   // seconds of digging (games read it; 0 = instant)
    surface:   int,   // the GL view: 0 = flat colour, else 1 + an R3D_Surface_Kind texture tinted by color
}

// Fills a chunk: out[x + z*VOX_N + y*VOX_N*VOX_N] for the chunk at key
// (chunk coordinates). Runs on the streamer's workers: it must only read
// user (no shared mutable state) and give the same blocks for the same key.
Vox_Gen_Proc :: proc(user: rawptr, key: [3]i32, out: []u8)

Vox_Chunk :: struct {
    key:      [3]i32,
    palette:  [dynamic]u8,  // block ids used by this chunk
    bits:     u8,           // bits per voxel into palette (0 = the whole chunk is palette[0])
    words:    [dynamic]u32, // packed indices (bits * VOX_N3 / 32 words)
    solid:    int,          // solid voxels
    dirty:    bool,         // needs a remesh
    edited:   bool,         // changed since generated (saved with the world)
    mesh:     Vox_Mesh,
    version:  u32,          // bumps when mesh changes (the GL view re-uploads)
}

// One block's faces in a chunk's mesh, in chunk-local metres.
Vox_Mesh_Part :: struct {
    block:    u8,
    vertices: [dynamic]R3D_Vertex,
    colors:   [dynamic][4]f32, // rgb = corner occlusion, a = 1
    indices:  [dynamic]u32,
}

Vox_Mesh :: struct {
    parts: [dynamic]Vox_Mesh_Part,
    tris:  int,
}

Vox_Desc :: struct {
    voxel_size:       f32,    // metres per voxel (1)
    height_chunks:    i32,    // chunks per column (world height = height_chunks * VOX_N voxels)
    extent:           [2]i32, // columns exist for x, z in [-extent, extent) (0 = unbounded)
    load_radius:      f32,    // columns whose rectangle is within this (metres) of the focus load
    unload_radius:    f32,    // ... and unload past this
    workers:          int,    // streamer threads (1)
    integrate_per_frame: int, // columns integrated a frame (2)
    remesh_per_frame: int,    // chunks meshed a frame (0 = all dirty)
    ao:               bool,   // corner occlusion in the vertex colours (on)
}

vox_desc_default :: proc() -> Vox_Desc {
    return {voxel_size = 1, height_chunks = 4, load_radius = 96, unload_radius = 128, workers = 1,
        integrate_per_frame = 2, remesh_per_frame = 0, ao = true}
}

Vox_Stats :: struct {
    columns:        int, // loaded
    chunks:         int,
    bytes:          int, // voxel storage of the loaded chunks (palettes + words + the chunk struct)
    mesh_bytes:     int, // CPU meshes of the loaded chunks
    tris:           int, // triangles in the loaded meshes
    meshed_total:   int,
    remeshed_last:  [dynamic][3]i32, // the chunks the last vox_world_remesh meshed (sorted)
    mesh_us_last:   f64, // the last remesh pass, wall time
    mesh_us_chunk_max: f64, // the slowest chunk mesh seen (one job)
    gen_us_sum:     f64,
    gen_columns:    int,
    loaded_total:   int,
    unloaded_total: int,
    edits:          int, // voxels changed by vox_set
}

Vox_World :: struct {
    desc:      Vox_Desc,
    blocks:    [dynamic]Vox_Block, // index = block id; 0 is air
    origin:    [3]f32,             // local position of voxel (0, 0, 0)'s corner
    gen:       Vox_Gen_Proc,
    gen_user:  rawptr,
    chunks:    map[[3]i32]^Vox_Chunk,
    columns:   map[[2]i32]bool,    // integrated columns
    requested: map[[2]i32]bool,
    saved:     map[[3]i32][]u8,    // edited chunks that are not loaded (vox_chunk_write bytes)
    streamer:  Streamer,
    focus:     [3]f32,
    stats:     Vox_Stats,
    col:       ^R3D_Collision_World,
    gen_ns:    i64, // atomic: generator time on the workers
}

// ---------------------------------------------------------------------------
// Chunk storage

@(private="file")
vox_index :: #force_inline proc "contextless" (x, y, z: int) -> int { return x + z * VOX_N + y * VOX_N * VOX_N }

vox_chunk_get :: proc "contextless" (c: ^Vox_Chunk, x, y, z: int) -> u8 {
    if c.bits == 0 { return len(c.palette) > 0 ? c.palette[0] : VOX_AIR }
    i := vox_index(x, y, z)
    b := int(c.bits)
    w := c.words[i * b / 32]
    v := (w >> uint(i * b % 32)) & ((1 << uint(b)) - 1)
    return c.palette[v]
}

// Decodes the chunk into out (VOX_N3 block ids).
vox_chunk_decode :: proc(c: ^Vox_Chunk, out: []u8) {
    if c.bits == 0 {
        slice.fill(out, len(c.palette) > 0 ? c.palette[0] : VOX_AIR)
        return
    }
    b := uint(c.bits)
    per := 32 / int(b)
    m := u32((1 << b) - 1)
    for wi in 0 ..< len(c.words) {
        w := c.words[wi]
        base := wi * per
        for k in 0 ..< per {
            out[base + k] = c.palette[(w >> (uint(k) * b)) & m]
        }
    }
}

@(private="file")
bits_for :: proc "contextless" (n: int) -> u8 {
    switch {
    case n <= 1: return 0
    case n <= 2: return 1
    case n <= 4: return 2
    case n <= 16: return 4
    }
    return 8
}

// Encodes VOX_N3 block ids into the chunk (palette in first-use order, the
// fewest bits that hold it).
vox_chunk_encode :: proc(c: ^Vox_Chunk, blocks: []u8, solid: []bool) {
    clear(&c.palette)
    lut: [256]i16
    slice.fill(lut[:], -1)
    c.solid = 0
    for v in blocks {
        if lut[v] < 0 { lut[v] = i16(len(c.palette)); append(&c.palette, v) }
        if int(v) < len(solid) && solid[v] { c.solid += 1 }
    }
    c.bits = bits_for(len(c.palette))
    clear(&c.words)
    if c.bits == 0 { shrink(&c.words); return }
    b := uint(c.bits)
    per := 32 / int(b)
    resize(&c.words, VOX_N3 / per)
    for wi in 0 ..< len(c.words) {
        w: u32
        for k in 0 ..< per { w |= u32(lut[blocks[wi * per + k]]) << (uint(k) * b) }
        c.words[wi] = w
    }
    shrink(&c.words)
}

// Sets one voxel; grows the palette (and the bits) when the block is new to
// the chunk. Returns the block that was there.
vox_chunk_set :: proc(c: ^Vox_Chunk, x, y, z: int, v: u8) -> u8 {
    old := vox_chunk_get(c, x, y, z)
    if old == v { return old }
    pi := -1
    for p, i in c.palette { if p == v { pi = i; break } }
    if pi < 0 {
        append(&c.palette, v)
        pi = len(c.palette) - 1
        if nb := bits_for(len(c.palette)); nb != c.bits {
            // repack at the wider size
            tmp := make([]u8, VOX_N3, context.temp_allocator)
            if c.bits == 0 { slice.fill(tmp, c.palette[0]) } else {
                b := uint(c.bits); per := 32 / int(b); m := u32((1 << b) - 1)
                for wi in 0 ..< len(c.words) { for k in 0 ..< per { tmp[wi * per + k] = u8((c.words[wi] >> (uint(k) * b)) & m) } }
            }
            c.bits = nb
            b := uint(nb); per := 32 / int(b)
            resize(&c.words, VOX_N3 / per)
            for wi in 0 ..< len(c.words) {
                w: u32
                for k in 0 ..< per { w |= u32(tmp[wi * per + k]) << (uint(k) * b) }
                c.words[wi] = w
            }
        }
    }
    i := vox_index(x, y, z)
    b := int(c.bits)
    wi, sh := i * b / 32, uint(i * b % 32)
    m := u32((1 << uint(b)) - 1)
    c.words[wi] = (c.words[wi] & ~(m << sh)) | (u32(pi) << sh)
    return old
}

// Bytes of voxel storage (the palette, the packed words and the chunk itself).
vox_chunk_bytes :: proc "contextless" (c: ^Vox_Chunk) -> int {
    return size_of(Vox_Chunk) + len(c.palette) + len(c.words) * 4
}

vox_mesh_bytes :: proc "contextless" (m: ^Vox_Mesh) -> int {
    n := 0
    for &p in m.parts { n += len(p.vertices) * size_of(R3D_Vertex) + len(p.colors) * 16 + len(p.indices) * 4 }
    return n
}

vox_mesh_destroy :: proc(m: ^Vox_Mesh) {
    for &p in m.parts { delete(p.vertices); delete(p.colors); delete(p.indices) }
    delete(m.parts)
    m^ = {}
}

vox_chunk_free :: proc(c: ^Vox_Chunk) {
    heap := runtime.heap_allocator()
    delete(c.palette); delete(c.words)
    vox_mesh_destroy(&c.mesh)
    free(c, heap)
}

// The chunk's blocks as bytes (save files, edited chunks that stream out):
// the palette, the bits and the words, compressed as stored.
vox_chunk_write :: proc(w: ^Ser_Writer, c: ^Vox_Chunk) {
    // compact first: drop palette entries no voxel uses any more
    tmp := make([]u8, VOX_N3, context.temp_allocator)
    vox_chunk_decode(c, tmp)
    used: [256]bool
    for v in tmp { used[v] = true }
    n := 0
    for p in c.palette { if used[p] { n += 1 } }
    if n != len(c.palette) {
        s := c.solid // encode without the solid table; the count stays
        vox_chunk_encode(c, tmp, nil)
        c.solid = s
    }
    ser_write_bytes(w, c.palette[:])
    ser_write_u8(w, c.bits)
    ser_write_uvar(w, u64(len(c.words)))
    for x in c.words { ser_write_u32(w, x) }
}

vox_chunk_read :: proc(r: ^Ser_Reader, c: ^Vox_Chunk, blocks: []Vox_Block) -> bool {
    pal := ser_read_bytes(r)
    bits := ser_read_u8(r)
    nw := int(ser_read_uvar(r))
    if r.err || len(pal) == 0 || len(pal) > 256 || bits_for(len(pal)) > bits && bits != 8 { return false }
    if bits != 0 && bits != 1 && bits != 2 && bits != 4 && bits != 8 { return false }
    if bits == 0 && nw != 0 || bits != 0 && nw != VOX_N3 / (32 / int(bits)) { return false }
    words := make([]u32, nw, context.temp_allocator)
    for &w in words { w = ser_read_u32(r) }
    if r.err { return false }
    // Validate the complete new representation before replacing the old one.
    if bits != 0 {
        b := uint(bits); per := 32 / int(b); m := u32((1 << b) - 1)
        for w in words { for k in 0 ..< per { if int((w >> (uint(k) * b)) & m) >= len(pal) { return false } } }
    }
    for p in pal { if int(p) >= len(blocks) { return false } }
    clear(&c.palette); clear(&c.words)
    append(&c.palette, ..pal)
    append(&c.words, ..words)
    c.bits = bits
    c.solid = 0
    tmp := make([]u8, VOX_N3, context.temp_allocator)
    vox_chunk_decode(c, tmp)
    for v in tmp { if blocks[v].solid { c.solid += 1 } }
    return true
}

// ---------------------------------------------------------------------------
// World

@(private="file")
vox_new_chunk :: proc(key: [3]i32) -> ^Vox_Chunk {
    heap := runtime.heap_allocator()
    c := new(Vox_Chunk, heap)
    c.key = key
    c.palette = make([dynamic]u8, heap)
    c.words = make([dynamic]u32, heap)
    return c
}

@(private="file")
Vox_Column :: struct {
    chunks: [dynamic]^Vox_Chunk,
}

@(private="file")
vox_load_proc :: proc(user: rawptr, key: Stream_Key) -> (data: rawptr, ok: bool) {
    vw := (^Vox_World)(user)
    heap := runtime.heap_allocator()
    t0 := time.tick_now()
    col := new(Vox_Column, heap)
    col.chunks = make([dynamic]^Vox_Chunk, heap)
    buf := make([]u8, VOX_N3, heap)
    defer delete(buf, heap)
    solid: [256]bool
    for b, i in vw.blocks { solid[i] = b.solid } // blocks are fixed after init
    for cy in 0 ..< vw.desc.height_chunks {
        k := [3]i32{key.x, cy, key.y}
        slice.zero(buf)
        if vw.gen != nil { vw.gen(vw.gen_user, k, buf) }
        c := vox_new_chunk(k)
        context.allocator = heap
        vox_chunk_encode(c, buf, solid[:])
        append(&col.chunks, c)
    }
    sync.atomic_add(&vw.gen_ns, i64(time.tick_since(t0)))
    return col, true
}

@(private="file")
vox_free_proc :: proc(user: rawptr, key: Stream_Key, data: rawptr) {
    heap := runtime.heap_allocator()
    col := (^Vox_Column)(data)
    for c in col.chunks { vox_chunk_free(c) }
    delete(col.chunks)
    free(col, heap)
}

// Adds a block kind; returns its id (air is id 0, added by vox_world_init).
vox_block_add :: proc(vw: ^Vox_World, b: Vox_Block) -> u8 {
    assert(len(vw.blocks) < 256, "vox: at most 255 block kinds")
    append(&vw.blocks, b)
    return u8(len(vw.blocks) - 1)
}

vox_block_find :: proc(vw: ^Vox_World, name: string) -> (id: u8, ok: bool) {
    for b, i in vw.blocks { if b.name == name { return u8(i), true } }
    return 0, false
}

// Sets up the world. Add the block kinds (vox_block_add) before the first
// vox_world_update: the streamer starts paused and the first update resumes it.
vox_world_init :: proc(vw: ^Vox_World, desc: Vox_Desc, gen: Vox_Gen_Proc, gen_user: rawptr) {
    vw.desc = desc
    if vw.desc.voxel_size <= 0 { vw.desc.voxel_size = 1 }
    if vw.desc.height_chunks <= 0 { vw.desc.height_chunks = 4 }
    if vw.desc.unload_radius < vw.desc.load_radius { vw.desc.unload_radius = vw.desc.load_radius + 2 * f32(VOX_N) * vw.desc.voxel_size }
    if vw.desc.integrate_per_frame <= 0 { vw.desc.integrate_per_frame = 2 }
    vw.gen, vw.gen_user = gen, gen_user
    append(&vw.blocks, Vox_Block{name = "air"})
    stream_init(&vw.streamer, vox_load_proc, vox_free_proc, vw, max(desc.workers, 1), paused = true)
}

vox_world_destroy :: proc(vw: ^Vox_World) {
    stream_destroy(&vw.streamer)
    if vw.col != nil { r3d_world_remove_source(vw.col, vw) }
    for _, c in vw.chunks { vox_chunk_free(c) }
    delete(vw.chunks)
    delete(vw.columns)
    delete(vw.requested)
    for _, b in vw.saved { delete(b, runtime.heap_allocator()) }
    delete(vw.saved)
    delete(vw.blocks)
    delete(vw.stats.remeshed_last)
    vw^ = {}
}

vox_chunk_at :: proc(vw: ^Vox_World, key: [3]i32) -> ^Vox_Chunk {
    c, _ := vw.chunks[key]
    return c
}

@(private="file")
floor_div :: #force_inline proc "contextless" (a, b: i32) -> i32 {
    q := a / b
    if (a % b != 0) && ((a < 0) != (b < 0)) { q -= 1 }
    return q
}

vox_chunk_key_of :: proc "contextless" (v: [3]i32) -> [3]i32 {
    return {floor_div(v.x, VOX_N), floor_div(v.y, VOX_N), floor_div(v.z, VOX_N)}
}

// The voxel holding local point p.
vox_voxel_at :: proc "contextless" (vw: ^Vox_World, p: [3]f32) -> [3]i32 {
    q := (p - vw.origin) / vw.desc.voxel_size
    return {i32(math.floor(q.x)), i32(math.floor(q.y)), i32(math.floor(q.z))}
}

// The local position of a voxel's minimum corner.
vox_voxel_pos :: proc "contextless" (vw: ^Vox_World, v: [3]i32) -> [3]f32 {
    return vw.origin + [3]f32{f32(v.x), f32(v.y), f32(v.z)} * vw.desc.voxel_size
}

// The block at voxel v (air outside the loaded chunks; ok = false then).
vox_get :: proc(vw: ^Vox_World, v: [3]i32) -> (block: u8, ok: bool) {
    k := vox_chunk_key_of(v)
    c := vw.chunks[k] or_return
    return vox_chunk_get(c, int(v.x - k.x * VOX_N), int(v.y - k.y * VOX_N), int(v.z - k.z * VOX_N)), true
}

vox_solid :: proc(vw: ^Vox_World, v: [3]i32) -> bool {
    b, ok := vox_get(vw, v)
    return ok && vw.blocks[b].solid
}

@(private="file")
mark_dirty :: proc(vw: ^Vox_World, k: [3]i32) {
    if c, ok := vw.chunks[k]; ok { c.dirty = true }
}

// Changes one voxel of a loaded chunk; marks the chunk (and the neighbour
// across a shared face) for a remesh. False when the chunk is not loaded.
vox_set :: proc(vw: ^Vox_World, v: [3]i32, block: u8) -> bool {
    k := vox_chunk_key_of(v)
    c, ok := vw.chunks[k]
    if !ok || int(block) >= len(vw.blocks) { return false }
    lx, ly, lz := int(v.x - k.x * VOX_N), int(v.y - k.y * VOX_N), int(v.z - k.z * VOX_N)
    heap := runtime.heap_allocator()
    old: u8
    {
        context.allocator = heap
        old = vox_chunk_set(c, lx, ly, lz, block)
    }
    if old == block { return true }
    if vw.blocks[old].solid { c.solid -= 1 }
    if vw.blocks[block].solid { c.solid += 1 }
    c.dirty, c.edited = true, true
    vw.stats.edits += 1
    // a neighbour's faces (and their corner occlusion) depend only on
    // whether this voxel is solid
    if vw.blocks[old].solid != vw.blocks[block].solid {
        if lx == 0 { mark_dirty(vw, k + {-1, 0, 0}) }
        if lx == VOX_N - 1 { mark_dirty(vw, k + {1, 0, 0}) }
        if ly == 0 { mark_dirty(vw, k + {0, -1, 0}) }
        if ly == VOX_N - 1 { mark_dirty(vw, k + {0, 1, 0}) }
        if lz == 0 { mark_dirty(vw, k + {0, 0, -1}) }
        if lz == VOX_N - 1 { mark_dirty(vw, k + {0, 0, 1}) }
    }
    return true
}

// Sets every voxel in [lo, hi] (inclusive) that is loaded; returns how many changed.
vox_fill_box :: proc(vw: ^Vox_World, lo, hi: [3]i32, block: u8) -> int {
    n := 0
    for y in lo.y ..= hi.y { for z in lo.z ..= hi.z { for x in lo.x ..= hi.x {
        if b, ok := vox_get(vw, {x, y, z}); ok && b != block { if vox_set(vw, {x, y, z}, block) { n += 1 } }
    } } }
    return n
}

// Sets the voxels whose centres lie within radius (voxels) of centre (a
// voxel-space point); only_solid: change only solid voxels (digging).
vox_fill_sphere :: proc(vw: ^Vox_World, center: [3]f32, radius: f32, block: u8, only_solid := false) -> int {
    n := 0
    r := i32(math.ceil(radius))
    c := [3]i32{i32(math.floor(center.x)), i32(math.floor(center.y)), i32(math.floor(center.z))}
    for dy in -r ..= r { for dz in -r ..= r { for dx in -r ..= r {
        v := c + {dx, dy, dz}
        d := [3]f32{f32(v.x) + 0.5, f32(v.y) + 0.5, f32(v.z) + 0.5} - center
        if linalg.dot(d, d) > radius * radius { continue }
        b, ok := vox_get(vw, v)
        if !ok || b == block || (only_solid && !vw.blocks[b].solid) { continue }
        if vox_set(vw, v, block) { n += 1 }
    } } }
    return n
}

// ---------------------------------------------------------------------------
// Ray cast (voxel traversal): the first solid voxel along o + dir * t,
// t in [0, max_dist] (local metres), and the face it was entered through.
Vox_Hit :: struct {
    hit:    bool,
    voxel:  [3]i32,
    normal: [3]i32, // the face's outward normal (the empty voxel in front is voxel + normal)
    t:      f32,
    block:  u8,
}

vox_raycast :: proc(vw: ^Vox_World, o, dir: [3]f32, max_dist: f32) -> (h: Vox_Hit) {
    l := linalg.length(dir)
    if l < 1e-9 || max_dist < 0 || math.is_nan(max_dist) || math.is_inf(max_dist) { return }
    s := f64(vw.desc.voxel_size)
    d := [3]f64{f64(dir.x / l), f64(dir.y / l), f64(dir.z / l)}
    p := [3]f64{f64(o.x - vw.origin.x) / s, f64(o.y - vw.origin.y) / s, f64(o.z - vw.origin.z) / s}
    for a in 0 ..< 3 {
        if math.is_nan(p[a]) || math.is_inf(p[a]) || math.is_nan(d[a]) || math.is_inf(d[a]) { return }
    }
    v := [3]i32{i32(math.floor(p.x)), i32(math.floor(p.y)), i32(math.floor(p.z))}
    step: [3]i32
    tmax, tdelta: [3]f64
    for a in 0 ..< 3 {
        if d[a] > 0 {
            step[a] = 1; tdelta[a] = 1 / d[a]; tmax[a] = (f64(v[a]) + 1 - p[a]) / d[a]
        } else if d[a] < 0 {
            step[a] = -1; tdelta[a] = -1 / d[a]; tmax[a] = (p[a] - f64(v[a])) / -d[a]
        } else {
            tmax[a] = math.F64_MAX; tdelta[a] = math.F64_MAX
        }
    }
    limit := f64(max_dist) / s
    n: [3]i32
    t: f64
    for {
        if b, ok := vox_get(vw, v); ok && vw.blocks[b].solid {
            return {hit = true, voxel = v, normal = n, t = f32(t * s), block = b}
        }
        a := 0
        if tmax.y < tmax[a] { a = 1 }
        if tmax.z < tmax[a] { a = 2 }
        t = tmax[a]
        if t > limit { return }
        v[a] += step[a]
        tmax[a] += tdelta[a]
        n = {}
        n[a] = -step[a]
    }
    return
}

// ---------------------------------------------------------------------------
// Meshing

// The padded copy of a chunk and its face neighbours (VOX_P^3, index
// x + z*P + y*P*P with x, y, z in [-1, VOX_N] stored at +1) as solid flags
// and block ids; voxels outside the loaded world count as solid (no faces
// against unloaded columns or below the floor) unless they are above the
// world or outside the extent.
Vox_Pad :: struct {
    key:    [3]i32,
    blocks: [VOX_P * VOX_P * VOX_P]u8,
}

@(private="file")
pad_index :: #force_inline proc "contextless" (x, y, z: int) -> int { return (x + 1) + (z + 1) * VOX_P + (y + 1) * VOX_P * VOX_P }

@(private="file")
VOX_UNLOADED :: u8(255) // in a pad: a voxel of a column not loaded (solid, no material)

vox_pad_build :: proc(vw: ^Vox_World, c: ^Vox_Chunk, pad: ^Vox_Pad) {
    pad.key = c.key
    tmp: [VOX_N3]u8
    nb: [3][3][3]^Vox_Chunk
    for dy in -1 ..= 1 { for dz in -1 ..= 1 { for dx in -1 ..= 1 {
        k := c.key + {i32(dx), i32(dy), i32(dz)}
        nb[dx + 1][dy + 1][dz + 1] = vw.chunks[k] or_else nil
    } } }
    vox_chunk_decode(c, tmp[:])
    for y in 0 ..< VOX_N { for z in 0 ..< VOX_N {
        copy(pad.blocks[pad_index(0, y, z):][:VOX_N], tmp[vox_index(0, y, z):][:VOX_N])
    } }
    top := vw.desc.height_chunks
    ext := vw.desc.extent
    for y in -1 ..= VOX_N { for z in -1 ..= VOX_N { for x in -1 ..= VOX_N {
        inside := x >= 0 && x < VOX_N && y >= 0 && y < VOX_N && z >= 0 && z < VOX_N
        if inside { continue }
        cx := x < 0 ? 0 : (x >= VOX_N ? 2 : 1)
        cy := y < 0 ? 0 : (y >= VOX_N ? 2 : 1)
        cz := z < 0 ? 0 : (z >= VOX_N ? 2 : 1)
        n := nb[cx][cy][cz]
        v: u8
        if n != nil {
            v = vox_chunk_get(n, (x + VOX_N) % VOX_N, (y + VOX_N) % VOX_N, (z + VOX_N) % VOX_N)
        } else {
            ky := c.key.y + i32(cy - 1)
            kx := c.key.x + i32(cx - 1)
            kz := c.key.z + i32(cz - 1)
            switch {
            case ky >= top: v = VOX_AIR // open sky
            case ky < 0: v = VOX_UNLOADED // bedrock
            case ext.x > 0 && (kx < -ext.x || kx >= ext.x): v = VOX_AIR
            case ext.y > 0 && (kz < -ext.y || kz >= ext.y): v = VOX_AIR
            case: v = VOX_UNLOADED
            }
        }
        pad.blocks[pad_index(x, y, z)] = v
    } } }
}

// Greedy mesh of a padded chunk: for each of the six face directions and
// each slice, the visible faces (a solid voxel against a non-solid one) are
// keyed by (block, the four corner occlusion levels) and merged into the
// largest rectangles of equal keys, first along u then along v. Vertices are
// in chunk-local metres; uv is in voxels (textures tile per block). solid[b]
// tells which block ids are solid (VOX_UNLOADED counts as solid).
vox_mesh_pad :: proc(pad: ^Vox_Pad, solid: []bool, size: f32, ao: bool, out: ^Vox_Mesh, allocator := context.allocator) {
    context.allocator = allocator
    is_solid :: #force_inline proc "contextless" (pad: ^Vox_Pad, solid: []bool, x, y, z: int) -> bool {
        b := pad.blocks[pad_index(x, y, z)]
        return b == VOX_UNLOADED || (int(b) < len(solid) && solid[b])
    }
    part_of :: proc(out: ^Vox_Mesh, block: u8) -> ^Vox_Mesh_Part {
        for &p in out.parts { if p.block == block { return &p } }
        append(&out.parts, Vox_Mesh_Part{block = block})
        return &out.parts[len(out.parts) - 1]
    }
    AO_LEVEL := [4]f32{0.42, 0.62, 0.82, 1.0}
    mask: [VOX_N * VOX_N]u32 // 0 = no face; else block | ao << 8 | 1 << 31
    for axis in 0 ..< 3 {
        u := (axis + 1) % 3
        v := (axis + 2) % 3
        for dir in ([2]int{-1, 1}) {
            for d in 0 ..< VOX_N {
                // the mask of this slice
                for j in 0 ..< VOX_N { for i in 0 ..< VOX_N {
                    p: [3]int
                    p[axis] = d; p[u] = i; p[v] = j
                    m: u32
                    b := pad.blocks[pad_index(p.x, p.y, p.z)]
                    if b != VOX_UNLOADED && int(b) < len(solid) && solid[b] {
                        q := p; q[axis] += dir
                        if !is_solid(pad, solid, q.x, q.y, q.z) {
                            aov: u32
                            if ao {
                                // corners in (u, v) order: (0,0) (1,0) (1,1) (0,1)
                                cs := [4][2]int{{-1, -1}, {1, -1}, {1, 1}, {-1, 1}}
                                for cn, ci in cs {
                                    s1p := q; s1p[u] += cn[0]
                                    s2p := q; s2p[v] += cn[1]
                                    cp := q; cp[u] += cn[0]; cp[v] += cn[1]
                                    s1 := is_solid(pad, solid, s1p.x, s1p.y, s1p.z)
                                    s2 := is_solid(pad, solid, s2p.x, s2p.y, s2p.z)
                                    cc := is_solid(pad, solid, cp.x, cp.y, cp.z)
                                    lvl := (s1 && s2) ? 0 : 3 - (int(s1) + int(s2) + int(cc))
                                    aov |= u32(lvl) << uint(ci * 2)
                                }
                            } else {
                                aov = 0xff
                            }
                            m = u32(b) | aov << 8 | 1 << 31
                        }
                    }
                    mask[i + j * VOX_N] = m
                } }
                // greedy rectangles
                for j in 0 ..< VOX_N {
                    i := 0
                    for i < VOX_N {
                        m := mask[i + j * VOX_N]
                        if m == 0 { i += 1; continue }
                        w := 1
                        for i + w < VOX_N && mask[i + w + j * VOX_N] == m { w += 1 }
                        h := 1
                        grow: for j + h < VOX_N {
                            for k in 0 ..< w { if mask[i + k + (j + h) * VOX_N] != m { break grow } }
                            h += 1
                        }
                        for jj in 0 ..< h { for k in 0 ..< w { mask[i + k + (j + jj) * VOX_N] = 0 } }
                        // the quad
                        part := part_of(out, u8(m & 0xff))
                        aov := (m >> 8) & 0xff
                        plane := f32(d + (dir > 0 ? 1 : 0))
                        corner :: proc(axis, u, v: int, plane: f32, a, b: f32) -> [3]f32 {
                            r: [3]f32
                            r[axis] = plane; r[u] = a; r[v] = b
                            return r
                        }
                        i0, i1 := f32(i), f32(i + w)
                        j0, j1 := f32(j), f32(j + h)
                        ps := [4][3]f32{corner(axis, u, v, plane, i0, j0), corner(axis, u, v, plane, i1, j0), corner(axis, u, v, plane, i1, j1), corner(axis, u, v, plane, i0, j1)}
                        uvs := [4][2]f32{{i0, j0}, {i1, j0}, {i1, j1}, {i0, j1}}
                        nrm: [3]f32
                        nrm[axis] = f32(dir)
                        base := u32(len(part.vertices))
                        lv: [4]f32
                        for ci in 0 ..< 4 {
                            lv[ci] = AO_LEVEL[(aov >> uint(ci * 2)) & 3]
                            append(&part.vertices, R3D_Vertex{pos = ps[ci] * size, normal = nrm, uv = uvs[ci]})
                            append(&part.colors, [4]f32{lv[ci], lv[ci], lv[ci], 1})
                        }
                        // u x v points along +axis: counter-clockwise from outside
                        // for dir > 0 is 0 1 2; flip for dir < 0. Split along the
                        // brighter diagonal so occlusion does not streak.
                        flip := lv[0] + lv[2] < lv[1] + lv[3]
                        idx: [6]u32
                        if !flip { idx = {0, 1, 2, 0, 2, 3} } else { idx = {1, 2, 3, 1, 3, 0} }
                        if dir < 0 { idx = {idx[0], idx[2], idx[1], idx[3], idx[5], idx[4]} }
                        for x in idx { append(&part.indices, base + x) }
                        out.tris += 2
                        i += w
                    }
                }
            }
        }
    }
    slice.sort_by(out.parts[:], proc(a, b: Vox_Mesh_Part) -> bool { return a.block < b.block })
}

@(private="file")
Remesh_Job :: struct {
    pads:   []Vox_Pad,
    meshes: []Vox_Mesh,
    us:     []f64,
    solid:  []bool,
    size:   f32,
    ao:     bool,
}

@(private="file")
remesh_body :: proc(user: rawptr, start, end: int) {
    j := (^Remesh_Job)(user)
    for i in start ..< end {
        t0 := time.tick_now()
        vox_mesh_pad(&j.pads[i], j.solid, j.size, j.ao, &j.meshes[i], runtime.heap_allocator())
        j.us[i] = time.duration_microseconds(time.tick_since(t0))
    }
}

// Meshes the dirty chunks (nearest the focus first; at most
// remesh_per_frame of them when that is set) on the job pool (js may be nil:
// on this thread). The padded copies are taken here on the calling thread,
// so the workers never read the live chunks. Returns how many were meshed.
vox_world_remesh :: proc(vw: ^Vox_World, js: ^Job_System = nil) -> int {
    t0 := time.tick_now()
    clear(&vw.stats.remeshed_last)
    dirty := make([dynamic]^Vox_Chunk, context.temp_allocator)
    for _, c in vw.chunks { if c.dirty { append(&dirty, c) } }
    if len(dirty) == 0 { return 0 }
    fc := vox_chunk_key_of(vox_voxel_at(vw, vw.focus))
    sort_ctx := fc
    context.user_ptr = &sort_ctx
    slice.sort_by(dirty[:], proc(a, b: ^Vox_Chunk) -> bool {
        f := (^[3]i32)(context.user_ptr)^
        da, db := a.key - f, b.key - f
        la, lb := da.x * da.x + da.y * da.y + da.z * da.z, db.x * db.x + db.y * db.y + db.z * db.z
        if la != lb { return la < lb }
        if a.key.y != b.key.y { return a.key.y < b.key.y }
        if a.key.z != b.key.z { return a.key.z < b.key.z }
        return a.key.x < b.key.x
    })
    n := len(dirty)
    if vw.desc.remesh_per_frame > 0 { n = min(n, vw.desc.remesh_per_frame) }
    heap := runtime.heap_allocator()
    pads := make([]Vox_Pad, n, heap)
    defer delete(pads, heap)
    meshes := make([]Vox_Mesh, n, context.temp_allocator)
    us := make([]f64, n, context.temp_allocator)
    solid := make([]bool, 256, context.temp_allocator)
    for b, i in vw.blocks { solid[i] = b.solid }
    for i in 0 ..< n { vox_pad_build(vw, dirty[i], &pads[i]) }
    job := Remesh_Job{pads = pads, meshes = meshes, us = us, solid = solid, size = vw.desc.voxel_size, ao = vw.desc.ao}
    jobs_parallel_for(js, n, 2, &job, remesh_body)
    for i in 0 ..< n {
        c := dirty[i]
        vox_mesh_destroy(&c.mesh)
        c.mesh = meshes[i]
        c.dirty = false
        c.version += 1
        vw.stats.mesh_us_chunk_max = max(vw.stats.mesh_us_chunk_max, us[i])
        append(&vw.stats.remeshed_last, c.key)
    }
    slice.sort_by(vw.stats.remeshed_last[:], proc(a, b: [3]i32) -> bool {
        if a.y != b.y { return a.y < b.y }
        if a.z != b.z { return a.z < b.z }
        return a.x < b.x
    })
    vw.stats.meshed_total += n
    vw.stats.mesh_us_last = time.duration_microseconds(time.tick_since(t0))
    vox_world_count(vw)
    return n
}

// ---------------------------------------------------------------------------
// Streaming

@(private="file")
column_dist :: proc(vw: ^Vox_World, k: [2]i32, f: [3]f32) -> f32 {
    side := f32(VOX_N) * vw.desc.voxel_size
    lo := vw.origin.xz + [2]f32{f32(k.x), f32(k.y)} * side
    hi := lo + side
    dx := max(lo.x - f.x, 0, f.x - hi.x)
    dz := max(lo.y - f.z, 0, f.z - hi.y)
    return math.sqrt(dx * dx + dz * dz)
}

@(private="file")
column_in_extent :: proc(vw: ^Vox_World, k: [2]i32) -> bool {
    e := vw.desc.extent
    if e.x > 0 && (k.x < -e.x || k.x >= e.x) { return false }
    if e.y > 0 && (k.y < -e.y || k.y >= e.y) { return false }
    return true
}

@(private="file")
column_unload :: proc(vw: ^Vox_World, k: [2]i32) {
    heap := runtime.heap_allocator()
    for cy in 0 ..< vw.desc.height_chunks {
        key := [3]i32{k.x, cy, k.y}
        c, ok := vw.chunks[key]
        if !ok { continue }
        if c.edited {
            w := Ser_Writer{buf = make([dynamic]u8, heap)}
            vox_chunk_write(&w, c)
            if old, had := vw.saved[key]; had { delete(old, heap) }
            vw.saved[key] = w.buf[:]
        }
        delete_key(&vw.chunks, key)
        vox_chunk_free(c)
        // the neighbours now face an unloaded column: their faces there go
        for d in ([4][3]i32{{1, 0, 0}, {-1, 0, 0}, {0, 0, 1}, {0, 0, -1}}) { mark_dirty(vw, key + d) }
    }
    delete_key(&vw.columns, k)
    stream_forget(&vw.streamer, k)
    vw.stats.unloaded_total += 1
}

@(private="file")
column_integrate :: proc(vw: ^Vox_World, k: [2]i32, col: ^Vox_Column) {
    heap := runtime.heap_allocator()
    for c in col.chunks {
        if blob, had := vw.saved[c.key]; had {
            r := Ser_Reader{data = blob}
            context.allocator = heap
            if vox_chunk_read(&r, c, vw.blocks[:]) { c.edited = true }
            delete(blob, heap)
            delete_key(&vw.saved, c.key)
        }
        c.dirty = true
        vw.chunks[c.key] = c
        for d in ([4][3]i32{{1, 0, 0}, {-1, 0, 0}, {0, 0, 1}, {0, 0, -1}}) { mark_dirty(vw, c.key + d) }
    }
    delete(col.chunks)
    free(col, heap)
    vw.columns[k] = true
    vw.stats.loaded_total += 1
}

@(private="file")
Col_Want :: struct { key: [2]i32, d: f32 }

// One frame: request the columns within load_radius of focus (local), drop
// those past unload_radius, integrate at most integrate_per_frame finished
// columns. Meshing is separate (vox_world_remesh).
vox_world_update :: proc(vw: ^Vox_World, focus: [3]f32) {
    if vw.streamer.paused { stream_resume(&vw.streamer) }
    vw.focus = focus
    side := f32(VOX_N) * vw.desc.voxel_size
    fv := (focus - vw.origin) / side
    fk := [2]i32{i32(math.floor(fv.x)), i32(math.floor(fv.z))}
    reach := i32(math.ceil(vw.desc.unload_radius / side)) + 1
    wants := make([dynamic]Col_Want, context.temp_allocator)
    want_set := make(map[[2]i32]bool, 64, context.temp_allocator)
    for dz in -reach ..= reach { for dx in -reach ..= reach {
        k := fk + {dx, dz}
        if !column_in_extent(vw, k) { continue }
        d := column_dist(vw, k, focus)
        if d <= vw.desc.load_radius { append(&wants, Col_Want{k, d}); want_set[k] = true }
    } }
    slice.sort_by(wants[:], proc(a, b: Col_Want) -> bool {
        if a.d != b.d { return a.d < b.d }
        if a.key.y != b.key.y { return a.key.y < b.key.y }
        return a.key.x < b.key.x
    })
    drop := make([dynamic][2]i32, context.temp_allocator)
    for k in vw.columns { if column_dist(vw, k, focus) > vw.desc.unload_radius { append(&drop, k) } }
    slice.sort_by(drop[:], proc(a, b: [2]i32) -> bool { return a.y != b.y ? a.y < b.y : a.x < b.x })
    for k in drop { column_unload(vw, k) }
    for w in wants {
        if w.key in vw.columns { continue }
        stream_request(&vw.streamer, w.key, w.d)
        vw.requested[w.key] = true
    }
    gone := make([dynamic][2]i32, context.temp_allocator)
    for k in vw.requested {
        if k in want_set { continue }
        stream_cancel(&vw.streamer, k)
        if !stream_is_active(&vw.streamer, k) { append(&gone, k) }
    }
    for k in gone { delete_key(&vw.requested, k) }
    got := stream_poll(&vw.streamer, vw.desc.integrate_per_frame)
    for r in got {
        delete_key(&vw.requested, r.key)
        if !r.ok { stream_forget(&vw.streamer, r.key); continue }
        col := (^Vox_Column)(r.data)
        if !(r.key in want_set) || r.key in vw.columns {
            vox_free_proc(vw, r.key, col)
            stream_forget(&vw.streamer, r.key)
            continue
        }
        column_integrate(vw, r.key, col)
    }
    vw.stats.gen_us_sum = f64(sync.atomic_load(&vw.gen_ns)) / 1000
    vw.stats.gen_columns = vw.streamer.loaded
    vox_world_count(vw)
}

// Blocks until every column within load_radius of focus is loaded (a level
// start, a teleport, the simulation's own look-ahead); false after timeout_ms.
vox_world_prime :: proc(vw: ^Vox_World, focus: [3]f32, timeout_ms := 20000) -> bool {
    t0 := time.tick_now()
    keep := vw.desc.integrate_per_frame
    vw.desc.integrate_per_frame = 64
    defer vw.desc.integrate_per_frame = keep
    for {
        vox_world_update(vw, focus)
        if len(vw.requested) == 0 && stream_idle(&vw.streamer) { return true }
        if time.duration_milliseconds(time.tick_since(t0)) > f64(timeout_ms) { return false }
        time.sleep(200 * time.Microsecond)
    }
}

vox_world_count :: proc(vw: ^Vox_World) {
    s := &vw.stats
    s.columns = len(vw.columns)
    s.chunks = len(vw.chunks)
    s.bytes, s.mesh_bytes, s.tris = 0, 0, 0
    for _, c in vw.chunks {
        s.bytes += vox_chunk_bytes(c)
        s.mesh_bytes += vox_mesh_bytes(&c.mesh)
        s.tris += c.mesh.tris
    }
}

// ---------------------------------------------------------------------------
// Save / load: every edited chunk (loaded ones and those streamed out).

vox_world_save :: proc(vw: ^Vox_World, allocator := context.allocator) -> []u8 {
    keys := make([dynamic][3]i32, context.temp_allocator)
    for k, c in vw.chunks { if c.edited { append(&keys, k) } }
    for k in vw.saved { append(&keys, k) }
    slice.sort_by(keys[:], proc(a, b: [3]i32) -> bool {
        if a.y != b.y { return a.y < b.y }
        if a.z != b.z { return a.z < b.z }
        return a.x < b.x
    })
    w := Ser_Writer{buf = make([dynamic]u8, context.temp_allocator)}
    ser_write_u32(&w, u32(len(vw.blocks)))
    ser_write_uvar(&w, u64(len(keys)))
    for k in keys {
        ser_write_i32(&w, k.x); ser_write_i32(&w, k.y); ser_write_i32(&w, k.z)
        if c, ok := vw.chunks[k]; ok && c.edited {
            vox_chunk_write(&w, c)
        } else {
            b := vw.saved[k]
            for x in b { ser_write_u8(&w, x) } // already in chunk form
        }
    }
    return ser_container_pack(VOX_MAGIC, VOX_VERSION, w.buf[:], allocator)
}

// Replaces the edits with the saved ones: loaded chunks named in the blob
// take its blocks now (and remesh), the rest wait for their column; loaded
// edited chunks the blob does not name are regenerated.
vox_world_load :: proc(vw: ^Vox_World, blob: []u8) -> bool {
    payload, version, err := ser_container_open(blob, VOX_MAGIC)
    if err != .None || version != VOX_VERSION { return false }
    r := Ser_Reader{data = payload}
    nblocks := int(ser_read_u32(&r))
    if nblocks != len(vw.blocks) { return false }
    n := int(ser_read_uvar(&r))
    if r.err || n < 0 || n > 1 << 24 { return false }
    heap := runtime.heap_allocator()
    // parse everything first: a damaged blob changes nothing
    Entry :: struct { key: [3]i32, c: ^Vox_Chunk }
    entries := make([dynamic]Entry, context.temp_allocator)
    ok := true
    for _ in 0 ..< n {
        k := [3]i32{ser_read_i32(&r), ser_read_i32(&r), ser_read_i32(&r)}
        c := vox_new_chunk(k)
        context.allocator = heap
        if !vox_chunk_read(&r, c, vw.blocks[:]) { vox_chunk_free(c); ok = false; break }
        append(&entries, Entry{k, c})
    }
    if !ok || r.err {
        for e in entries { vox_chunk_free(e.c) }
        return false
    }
    for _, b in vw.saved { delete(b, heap) }
    clear(&vw.saved)
    // loaded edited chunks go back to the generator's blocks
    solid: [256]bool
    for b, i in vw.blocks { solid[i] = b.solid }
    buf := make([]u8, VOX_N3, context.temp_allocator)
    for k, c in vw.chunks {
        if !c.edited { continue }
        slice.zero(buf)
        if vw.gen != nil { vw.gen(vw.gen_user, k, buf) }
        context.allocator = heap
        vox_chunk_encode(c, buf, solid[:])
        c.edited = false
        c.dirty = true
        for d in ([6][3]i32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}) { mark_dirty(vw, k + d) }
    }
    for e in entries {
        if c, loaded := vw.chunks[e.key]; loaded {
            clear(&c.palette); clear(&c.words)
            context.allocator = heap
            append(&c.palette, ..e.c.palette[:])
            append(&c.words, ..e.c.words[:])
            c.bits, c.solid = e.c.bits, e.c.solid
            c.edited, c.dirty = true, true
            for d in ([6][3]i32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}) { mark_dirty(vw, e.key + d) }
        } else {
            w := Ser_Writer{buf = make([dynamic]u8, heap)}
            vox_chunk_write(&w, e.c)
            vw.saved[e.key] = w.buf[:]
        }
        vox_chunk_free(e.c)
    }
    return true
}

// A hash of the loaded blocks (key order), for determinism checks.
vox_world_hash :: proc(vw: ^Vox_World) -> u64 {
    keys := make([dynamic][3]i32, context.temp_allocator)
    for k in vw.chunks { append(&keys, k) }
    slice.sort_by(keys[:], proc(a, b: [3]i32) -> bool {
        if a.y != b.y { return a.y < b.y }
        if a.z != b.z { return a.z < b.z }
        return a.x < b.x
    })
    h := u64(0xcbf29ce484222325)
    buf := make([]u8, VOX_N3, context.temp_allocator)
    for k in keys {
        kk := k
        h = ser_hash(([^]u8)(&kk)[:size_of(kk)], h)
        vox_chunk_decode(vw.chunks[k], buf)
        h = ser_hash(buf, h)
    }
    return h
}

// ---------------------------------------------------------------------------
// Collision: the exposed faces of the solid voxels in a box, as triangles.

@(private="file")
vox_collide_query :: proc(user: rawptr, bmin, bmax: [3]f32, mask: u32, out: ^[dynamic]R3D_Tri) {
    vw := (^Vox_World)(user)
    s := vw.desc.voxel_size
    lo := vox_voxel_at(vw, bmin)
    hi := vox_voxel_at(vw, bmax)
    lo.y = max(lo.y, 0)
    hi.y = min(hi.y, vw.desc.height_chunks * VOX_N - 1)
    if lo.y > hi.y { return }
    if (hi.x - lo.x + 1) * (hi.y - lo.y + 1) * (hi.z - lo.z + 1) > 1 << 18 { return } // a query that large is a mistake
    solid_or_unloaded :: proc(vw: ^Vox_World, v: [3]i32) -> bool {
        if v.y < 0 { return true }
        k := vox_chunk_key_of(v)
        if !column_in_extent(vw, {k.x, k.z}) { return false } // outside the bounded world is air
        b, ok := vox_get(vw, v)
        if !ok { return v.y < vw.desc.height_chunks * VOX_N } // unloaded: no faces against it
        return vw.blocks[b].solid
    }
    DIRS := [6][3]i32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
    for y in lo.y ..= hi.y { for z in lo.z ..= hi.z { for x in lo.x ..= hi.x {
        v := [3]i32{x, y, z}
        b, ok := vox_get(vw, v)
        if !ok || !vw.blocks[b].solid { continue }
        p0 := vox_voxel_pos(vw, v)
        for d in DIRS {
            if solid_or_unloaded(vw, v + d) { continue }
            // the face's four corners, counter-clockwise seen from outside
            a := 0
            if d.y != 0 { a = 1 } else if d.z != 0 { a = 2 }
            u := (a + 1) % 3
            w := (a + 2) % 3
            pos := d[a] > 0
            c: [4][3]f32
            for ci in 0 ..< 4 {
                q := p0
                if pos { q[a] += s }
                cu := ci == 1 || ci == 2
                cw := ci >= 2
                if cu { q[u] += s }
                if cw { q[w] += s }
                c[ci] = q
            }
            if pos {
                append(out, r3d_tri_make(c[0], c[1], c[2], mask))
                append(out, r3d_tri_make(c[0], c[2], c[3], mask))
            } else {
                append(out, r3d_tri_make(c[0], c[2], c[1], mask))
                append(out, r3d_tri_make(c[0], c[3], c[2], mask))
            }
        }
    } } }
}

// Adds the voxel world to a collision world as a triangle source (removed
// again by vox_world_destroy).
vox_world_attach :: proc(vw: ^Vox_World, col: ^R3D_Collision_World, mask: u32 = 0) {
    vw.col = col
    r3d_world_add_source(col, vox_collide_query, vw, mask)
}
