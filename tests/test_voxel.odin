package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:os"
import "core:testing"
import engine "../src/core"

// Flat test ground: stone below y = 7, grass at y = 7, air above; a stone
// pillar at voxel (5, 8..11, 5).
@(private="file")
test_vox_gen :: proc(user: rawptr, key: [3]i32, out: []u8) {
    for y in 0 ..< engine.VOX_N { for z in 0 ..< engine.VOX_N { for x in 0 ..< engine.VOX_N {
        wx := key.x * engine.VOX_N + i32(x)
        wy := key.y * engine.VOX_N + i32(y)
        wz := key.z * engine.VOX_N + i32(z)
        b := engine.VOX_AIR
        switch {
        case wy < 7: b = 1
        case wy == 7: b = 2
        case wx == 5 && wz == 5 && wy < 12: b = 1
        }
        out[x + z * engine.VOX_N + y * engine.VOX_N * engine.VOX_N] = b
    } } }
}

@(private="file")
test_vox_world :: proc(vw: ^engine.Vox_World, extent: i32 = 2, radius: f32 = 200) {
    d := engine.vox_desc_default()
    d.height_chunks = 2
    d.extent = {extent, extent}
    d.load_radius = radius
    d.unload_radius = radius + 40
    d.workers = 2
    engine.vox_world_init(vw, d, test_vox_gen, nil)
    engine.vox_block_add(vw, {name = "stone", color = {0.5, 0.5, 0.5}, roughness = 0.9, solid = true})
    engine.vox_block_add(vw, {name = "grass", color = {0.3, 0.6, 0.2}, roughness = 0.8, solid = true})
    engine.vox_block_add(vw, {name = "brick", color = {0.6, 0.3, 0.2}, roughness = 0.8, solid = true})
}

@(test)
test_vox_palette :: proc(t: ^testing.T) {
    c: engine.Vox_Chunk
    defer { delete(c.palette); delete(c.words) }
    blocks := make([]u8, engine.VOX_N3)
    defer delete(blocks)
    solid := []bool{false, true, true, true, true, true, true}
    engine.vox_chunk_encode(&c, blocks, solid)
    testing.expect_value(t, c.bits, 0)
    testing.expect_value(t, len(c.words), 0)
    testing.expect(t, engine.vox_chunk_bytes(&c) < 200, "an all-air chunk holds no voxel data")
    // a second kind: 1 bit; a fifth: 4 bits; values survive the repack
    engine.vox_chunk_set(&c, 3, 4, 5, 1)
    testing.expect_value(t, c.bits, 1)
    for k in 2 ..< 6 { engine.vox_chunk_set(&c, k, 0, 0, u8(k)) }
    testing.expect_value(t, c.bits, 4)
    testing.expect_value(t, engine.vox_chunk_get(&c, 3, 4, 5), 1)
    testing.expect_value(t, engine.vox_chunk_get(&c, 5, 0, 0), 5)
    testing.expect_value(t, engine.vox_chunk_get(&c, 15, 15, 15), 0)
    // decode / encode round trip on random data
    for &b in blocks { b = u8(rand.int_max(7)) }
    engine.vox_chunk_encode(&c, blocks, solid)
    testing.expect_value(t, c.bits, 4)
    out := make([]u8, engine.VOX_N3)
    defer delete(out)
    engine.vox_chunk_decode(&c, out)
    same := true
    for i in 0 ..< engine.VOX_N3 { if out[i] != blocks[i] { same = false } }
    testing.expect(t, same, "decode gives back the encoded blocks")
    // serialized and read back
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.vox_chunk_write(&w, &c)
    d: engine.Vox_Chunk
    defer { delete(d.palette); delete(d.words) }
    kinds := make([]engine.Vox_Block, 7)
    defer delete(kinds)
    for &k, i in kinds { k.solid = i > 0 }
    r := engine.Ser_Reader{data = w.buf[:]}
    testing.expect(t, engine.vox_chunk_read(&r, &d, kinds), "chunk reads back")
    engine.vox_chunk_decode(&d, out)
    for i in 0 ..< engine.VOX_N3 { if out[i] != blocks[i] { same = false } }
    testing.expect(t, same, "the read chunk holds the same blocks")
    testing.expect_value(t, d.solid, c.solid)
    before_pal := make([]u8, len(d.palette), context.temp_allocator)
    before_words := make([]u32, len(d.words), context.temp_allocator)
    copy(before_pal, d.palette[:])
    copy(before_words, d.words[:])
    before_bits, before_solid := d.bits, d.solid
    invalid_id := make([]u8, len(w.buf))
    defer delete(invalid_id)
    copy(invalid_id, w.buf[:])
    invalid_id[1] = u8(len(kinds)) // first palette entry is outside the block table
    truncated := w.buf[:len(w.buf) - 1]
    cases := [][]u8{truncated, invalid_id}
    for data in cases {
        damaged := engine.Ser_Reader{data = data}
        testing.expect(t, !engine.vox_chunk_read(&damaged, &d, kinds))
        testing.expect(t, d.bits == before_bits && d.solid == before_solid)
        intact := len(d.palette) == len(before_pal) && len(d.words) == len(before_words)
        if intact {
            for v, i in before_pal { intact &&= d.palette[i] == v }
            for v, i in before_words { intact &&= d.words[i] == v }
        }
        testing.expect(t, intact, "a damaged chunk read leaves the old representation untouched")
    }
}

// Mesh a shape given by `inside` (voxel coordinates in [0, 16)) in a padded
// chunk whose border is air, then check the surface is closed: the sum of
// area * normal over the triangles is zero, the enclosed (signed) volume is
// the number of solid voxels, the area is the number of exposed faces, and
// every triangle winds the way its normal points.
@(private="file")
mesh_check :: proc(t: ^testing.T, name: string, inside: proc(x, y, z: int) -> bool) {
    pad := new(engine.Vox_Pad)
    defer free(pad)
    P :: engine.VOX_P
    count, faces := 0, 0
    is :: proc(inside: proc(x, y, z: int) -> bool, x, y, z: int) -> bool {
        if x < 0 || y < 0 || z < 0 || x >= engine.VOX_N || y >= engine.VOX_N || z >= engine.VOX_N { return false }
        return inside(x, y, z)
    }
    for y in 0 ..< engine.VOX_N { for z in 0 ..< engine.VOX_N { for x in 0 ..< engine.VOX_N {
        if !is(inside, x, y, z) { continue }
        pad.blocks[(x + 1) + (z + 1) * P + (y + 1) * P * P] = u8(1 + (x + y) % 2) // two kinds
        count += 1
        for d in ([6][3]int{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}) {
            if !is(inside, x + d.x, y + d.y, z + d.z) { faces += 1 }
        }
    } } }
    solid := []bool{false, true, true}
    m: engine.Vox_Mesh
    defer engine.vox_mesh_destroy(&m)
    engine.vox_mesh_pad(pad, solid, 1, true, &m)
    vol: f64
    area: f64
    flux: [3]f64
    wound := true
    tris := 0
    for &p in m.parts {
        testing.expect_value(t, len(p.colors), len(p.vertices))
        for i := 0; i < len(p.indices); i += 3 {
            a := p.vertices[p.indices[i]]; b := p.vertices[p.indices[i + 1]]; c := p.vertices[p.indices[i + 2]]
            cr := linalg.cross(b.pos - a.pos, c.pos - a.pos)
            ar := f64(linalg.length(cr)) / 2
            area += ar
            n := a.normal
            if linalg.dot(cr, n) <= 0 { wound = false }
            flux += [3]f64{f64(n.x), f64(n.y), f64(n.z)} * ar
            vol += f64(linalg.dot(a.pos, linalg.cross(b.pos, c.pos))) / 6
            tris += 1
        }
    }
    testing.expectf(t, wound, "%s: every triangle winds with its normal", name)
    testing.expectf(t, abs(vol - f64(count)) < 1e-3, "%s: volume %.3f, voxels %d", name, vol, count)
    testing.expectf(t, abs(area - f64(faces)) < 1e-3, "%s: area %.3f, exposed faces %d", name, area, faces)
    testing.expectf(t, linalg.length(flux) < 1e-3, "%s: open surface (flux %v)", name, flux)
    testing.expect_value(t, m.tris, tris)
    testing.expectf(t, tris < faces * 2 || faces <= 6, "%s: greedy merging saved triangles (%d for %d faces)", name, tris, faces)
}

@(test)
test_vox_mesh_watertight :: proc(t: ^testing.T) {
    mesh_check(t, "one voxel", proc(x, y, z: int) -> bool { return x == 7 && y == 7 && z == 7 })
    mesh_check(t, "sphere", proc(x, y, z: int) -> bool {
        d := [3]f32{f32(x) - 7.5, f32(y) - 7.5, f32(z) - 7.5}
        return linalg.length(d) < 6.2
    })
    mesh_check(t, "hollow box with a tunnel", proc(x, y, z: int) -> bool {
        if x < 2 || x > 13 || y < 2 || y > 13 || z < 2 || z > 13 { return false }
        if x > 4 && x < 11 && y > 4 && y < 11 && z > 4 && z < 11 { return false } // the cavity
        if y >= 7 && y <= 8 && z >= 7 && z <= 8 { return false } // a tunnel through along x
        return true
    })
    mesh_check(t, "noise", proc(x, y, z: int) -> bool {
        h := u32(x * 73856093) ~ u32(y * 19349663) ~ u32(z * 83492791)
        h = (h ~ (h >> 13)) * 0x5bd1e995
        return (h >> 7) % 3 == 0
    })
    mesh_check(t, "full chunk", proc(x, y, z: int) -> bool { return true })
}

@(test)
test_vox_edit_remesh :: proc(t: ^testing.T) {
    vw: engine.Vox_World
    test_vox_world(&vw)
    defer engine.vox_world_destroy(&vw)
    testing.expect(t, engine.vox_world_prime(&vw, {0, 8, 0}), "primed")
    testing.expect_value(t, vw.stats.columns, 16)
    testing.expect_value(t, vw.stats.chunks, 32)
    n := engine.vox_world_remesh(&vw)
    testing.expect_value(t, n, 32)
    testing.expect_value(t, engine.vox_world_remesh(&vw), 0) // nothing dirty
    // an interior voxel: one chunk
    testing.expect(t, engine.vox_set(&vw, {3, 7, 3}, 0), "dig")
    testing.expect_value(t, engine.vox_world_remesh(&vw), 1)
    testing.expect_value(t, vw.stats.remeshed_last[0], [3]i32{0, 0, 0})
    // on the x = 15 face: that chunk and its +x neighbour
    testing.expect(t, engine.vox_set(&vw, {15, 7, 3}, 0), "dig")
    testing.expect_value(t, engine.vox_world_remesh(&vw), 2)
    testing.expect_value(t, vw.stats.remeshed_last[0], [3]i32{0, 0, 0})
    testing.expect_value(t, vw.stats.remeshed_last[1], [3]i32{1, 0, 0})
    // solid to another solid kind on the face: the neighbour's faces stay
    testing.expect(t, engine.vox_set(&vw, {15, 6, 3}, 3), "rebrick")
    testing.expect_value(t, engine.vox_world_remesh(&vw), 1)
    // on top of the ground (y = 8: the second chunk row starts at 16, so
    // this is chunk y 0) and at the column corner (-1, 7, -1): chunk (-1, 0, -1) and two neighbours
    testing.expect(t, engine.vox_set(&vw, {-1, 7, -16}, 0), "dig a corner")
    testing.expect_value(t, engine.vox_world_remesh(&vw), 3)
    b, ok := engine.vox_get(&vw, {15, 6, 3})
    testing.expect(t, ok && b == 3, "the brick is there")
    testing.expect(t, vw.stats.edits == 4, "four edits counted")
    // a chunk of one block holds no voxel words; memory is counted
    testing.expect(t, vw.stats.bytes > 0 && vw.stats.tris > 0, "stats")
    up := engine.vox_chunk_at(&vw, {0, 1, 0}) // y 16..31: all air but nothing: no words
    testing.expect(t, up != nil && len(up.words) == 0, "an empty chunk stores nothing")
    // a sphere dig: the chunks it touches and no others
    engine.vox_world_remesh(&vw)
    engine.vox_fill_sphere(&vw, {8, 6, 8}, 2.5, 0, only_solid = true)
    testing.expect_value(t, engine.vox_world_remesh(&vw), 1)
}

@(test)
test_vox_stream_and_save :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "vox_save")
    vw: engine.Vox_World
    test_vox_world(&vw, extent = 8, radius = 40)
    defer engine.vox_world_destroy(&vw)
    testing.expect(t, engine.vox_world_prime(&vw, {8, 8, 8}), "primed home")
    h0 := engine.vox_world_hash(&vw)
    engine.vox_fill_box(&vw, {2, 8, 2}, {4, 10, 4}, 3) // a brick block
    engine.vox_fill_sphere(&vw, {10, 6, 10}, 2, 0, only_solid = true)
    h1 := engine.vox_world_hash(&vw)
    testing.expect(t, h1 != h0, "edits change the blocks")
    // walk away: the home columns stream out, the edits wait in `saved`
    testing.expect(t, engine.vox_world_prime(&vw, {120, 8, 120}), "primed far")
    testing.expect(t, vw.stats.unloaded_total > 0, "columns unloaded")
    testing.expect(t, engine.vox_chunk_at(&vw, {0, 0, 0}) == nil, "home is out")
    testing.expect(t, len(vw.saved) > 0, "edited chunks kept")
    blob := engine.vox_world_save(&vw)
    defer delete(blob)
    path := test_tmpfile(dir, "world.vox")
    testing.expect(t, os.write_entire_file(path, blob) == nil, "write")
    // back home: the edits are there again
    testing.expect(t, engine.vox_world_prime(&vw, {8, 8, 8}), "primed home again")
    b, _ := engine.vox_get(&vw, {3, 9, 3})
    testing.expect_value(t, b, 3)
    testing.expect_value(t, engine.vox_world_hash(&vw), h1)
    // a fresh world from the file
    data, rerr := os.read_entire_file(path, context.allocator)
    testing.expect(t, rerr == nil, "read")
    defer delete(data)
    v2: engine.Vox_World
    test_vox_world(&v2, extent = 8, radius = 40)
    defer engine.vox_world_destroy(&v2)
    testing.expect(t, engine.vox_world_prime(&v2, {8, 8, 8}), "primed")
    testing.expect_value(t, engine.vox_world_hash(&v2), h0)
    testing.expect(t, engine.vox_world_load(&v2, data), "load")
    testing.expect_value(t, engine.vox_world_hash(&v2), h1)
    // loading the save before priming: the chunks wait for their columns
    v3: engine.Vox_World
    test_vox_world(&v3, extent = 8, radius = 40)
    defer engine.vox_world_destroy(&v3)
    testing.expect(t, engine.vox_world_load(&v3, data), "load first")
    testing.expect(t, engine.vox_world_prime(&v3, {8, 8, 8}), "primed")
    testing.expect_value(t, engine.vox_world_hash(&v3), h1)
    // damaged: refused, nothing changed
    bad := make([]u8, len(data))
    defer delete(bad)
    copy(bad, data)
    bad[len(bad) / 2] ~= 0x5a
    testing.expect(t, !engine.vox_world_load(&v3, bad), "a damaged save is refused")
    testing.expect_value(t, engine.vox_world_hash(&v3), h1)
}

@(test)
test_vox_collision :: proc(t: ^testing.T) {
    vw: engine.Vox_World
    test_vox_world(&vw)
    defer engine.vox_world_destroy(&vw)
    col: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&col)
    engine.vox_world_attach(&vw, &col)
    testing.expect(t, engine.vox_world_prime(&vw, {0, 8, 0}), "primed")
    // the controller lands on the grass (top at y = 8)
    k := engine.r3d_kcc_default()
    engine.r3d_kcc_place(&k, &col, {10.5, 12, 10.5})
    for _ in 0 ..< 120 { engine.r3d_kcc_step(&k, &col, {}, 1.0 / 60) }
    testing.expectf(t, k.on_floor && abs(k.pos.y - 8) < 0.05, "stands on the blocks: %v", k.pos)
    // walk into the pillar at (5, 8..11, 5): blocked
    engine.r3d_kcc_place(&k, &col, {9.5, 8.1, 5.5})
    for _ in 0 ..< 120 { engine.r3d_kcc_step(&k, &col, engine.r3d_kcc_wish(&k, {0, 1}, false, -math.PI / 2), 1.0 / 60) }
    testing.expectf(t, k.pos.x > 6 + k.radius - 0.05, "the pillar stops it: %v", k.pos)
    // dig a pit under it: it falls in
    engine.r3d_kcc_place(&k, &col, {10.5, 8.05, 10.5})
    for _ in 0 ..< 10 { engine.r3d_kcc_step(&k, &col, {}, 1.0 / 60) }
    engine.vox_fill_box(&vw, {9, 4, 9}, {11, 7, 11}, 0)
    for _ in 0 ..< 120 { engine.r3d_kcc_step(&k, &col, {}, 1.0 / 60) }
    testing.expectf(t, k.on_floor && abs(k.pos.y - 4) < 0.05, "falls to the pit floor: %v", k.pos)
    // a ball and a box come to rest on the blocks
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    ball := engine.r3d_body_add(&bw, {-6.5, 11, -6.5}, 0.4, 1)
    box := engine.r3d_body_add_box(&bw, {-3.5, 11, -9.5}, {0.4, 0.4, 0.4}, 1)
    for _ in 0 ..< 300 { engine.r3d_bodies_step(&bw, &col, 1.0 / 60) }
    testing.expectf(t, abs(bw.bodies[ball].pos.y - 8.4) < 0.05, "the ball rests on the grass: %v", bw.bodies[ball].pos)
    testing.expectf(t, abs(bw.bodies[box].pos.y - 8.4) < 0.06, "the box rests on the grass: %v", bw.bodies[box].pos)
    // the ray cast finds the block and its face
    h := engine.vox_raycast(&vw, {5.5, 20, 5.5}, {0, -1, 0}, 30)
    testing.expect(t, h.hit && h.voxel == {5, 11, 5} && h.normal == {0, 1, 0}, "ray down hits the pillar top")
    h = engine.vox_raycast(&vw, {0.5, 9.5, 5.5}, {1, 0, 0}, 30)
    testing.expect(t, h.hit && h.voxel == {5, 9, 5} && h.normal == {-1, 0, 0} && abs(h.t - 4.5) < 1e-4, "ray along x hits the pillar side")
    h = engine.vox_raycast(&vw, {0.5, 20, 0.5}, {0, 1, 0}, 30)
    testing.expect(t, !h.hit, "ray up into the sky misses")
}

@(test)
test_vox_collision_world_boundary_is_exposed :: proc(t: ^testing.T) {
    vw: engine.Vox_World
    test_vox_world(&vw, extent = 1)
    defer engine.vox_world_destroy(&vw)
    col: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&col)
    engine.vox_world_attach(&vw, &col)
    testing.expect(t, engine.vox_world_prime(&vw, {0, 8, 0}), "primed")
    distance, normal, hit := engine.r3d_raycast(&col, {20, 7.5, 0.5}, {-1, 0, 0}, 10, 1)
    testing.expectf(t, hit && abs(distance - 4) < 1e-4 && normal == {1, 0, 0}, "outer wall: hit %v t %v normal %v", hit, distance, normal)
}

@(test)
test_vox_raycast_beyond_4096_cells :: proc(t: ^testing.T) {
    vw: engine.Vox_World
    test_vox_world(&vw, extent = 0, radius = 40)
    defer engine.vox_world_destroy(&vw)
    testing.expect(t, engine.vox_world_prime(&vw, {5000, 8, 0}), "primed distant column")
    testing.expect(t, engine.vox_set(&vw, {5000, 8, 0}, 1), "placed distant target")
    h := engine.vox_raycast(&vw, {0.5, 8.5, 0.5}, {1, 0, 0}, 5000)
    testing.expectf(t, h.hit && h.voxel == {5000, 8, 0} && h.normal == {-1, 0, 0}, "distant hit: %v", h)
    testing.expectf(t, abs(h.t - (5000 - 0.5) * vw.desc.voxel_size) < 1e-3, "distant t %v want %v", h.t, (5000 - 0.5) * vw.desc.voxel_size)
}

@(test)
test_vox_raycast_diagonal_precision :: proc(t: ^testing.T) {
    vw: engine.Vox_World
    test_vox_world(&vw, extent = 0, radius = 40)
    defer engine.vox_world_destroy(&vw)
    testing.expect(t, engine.vox_world_prime(&vw, {5000, 8, 1850}), "primed distant diagonal column")
    testing.expect(t, engine.vox_set(&vw, {5000, 8, 1850}, 1), "placed distant diagonal target")
    dir := [3]f32{1, 0, 0.37}
    h := engine.vox_raycast(&vw, {0.5, 8.5, 0.5}, dir, 6000)
    want := f64(4999.5) / f64(dir.x / linalg.length(dir))
    testing.expectf(t, h.hit && h.voxel == {5000, 8, 1850} && h.normal == {-1, 0, 0}, "distant diagonal hit: %v", h)
    testing.expectf(t, abs(f64(h.t) - want) < 1e-3, "distant diagonal t %v want %v", h.t, want)
}
