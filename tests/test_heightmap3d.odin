package voidengine_test

import "core:bytes"
import "core:hash"
import "core:os"
import "core:testing"
import engine "../src/core"
import "testutil"

// A PNG with stored (uncompressed) deflate blocks: enough to test the reader
// with exact 16-bit samples and no image files in the repository.
// colour: 0 grey, 2 RGB, 6 RGBA. `raw` holds the rows without filter bytes.
@(private="file")
png_make :: proc(w, h, depth, colour: int, raw: []u8) -> []u8 {
    out: bytes.Buffer
    bytes.buffer_init_allocator(&out, 0, 0, context.temp_allocator)
    be32 :: proc(v: u32) -> [4]u8 { return {u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)} }
    chunk :: proc(out: ^bytes.Buffer, kind: string, data: []u8) {
        n := be32(u32(len(data)))
        bytes.buffer_write(out, n[:])
        body := make([]u8, 4 + len(data), context.temp_allocator)
        copy(body, kind)
        copy(body[4:], data)
        bytes.buffer_write(out, body)
        c := be32(hash.crc32(body))
        bytes.buffer_write(out, c[:])
    }
    sig := [8]u8{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}
    bytes.buffer_write(&out, sig[:])
    ihdr: [13]u8
    ww, hh := be32(u32(w)), be32(u32(h))
    copy(ihdr[0:], ww[:]); copy(ihdr[4:], hh[:])
    ihdr[8], ihdr[9] = u8(depth), u8(colour)
    chunk(&out, "IHDR", ihdr[:])
    stride := len(raw) / h
    rows := make([dynamic]u8, context.temp_allocator)
    for y in 0 ..< h { append(&rows, 0); append(&rows, ..raw[y * stride:][:stride]) }
    z := make([dynamic]u8, context.temp_allocator)
    append(&z, 0x78, 0x01)
    for at := 0; at < len(rows); at += 65535 {
        n := min(65535, len(rows) - at)
        append(&z, at + n == len(rows) ? 1 : 0, u8(n), u8(n >> 8), ~u8(n), ~u8(n >> 8))
        append(&z, ..rows[at:][:n])
    }
    ad := be32(hash.adler32(rows[:]))
    append(&z, ..ad[:])
    chunk(&out, "IDAT", z[:])
    chunk(&out, "IEND", nil)
    return bytes.buffer_to_bytes(&out)
}

@(private="file")
grey16 :: proc(w, h: int, f: proc(x, y: int) -> u16) -> []u8 {
    raw := make([]u8, w * h * 2, context.temp_allocator)
    for y in 0 ..< h { for x in 0 ..< w { v := f(x, y); raw[(y * w + x) * 2] = u8(v >> 8); raw[(y * w + x) * 2 + 1] = u8(v) } }
    return png_make(w, h, 16, 0, raw)
}

// All 16 bits arrive: neighbouring values that share a high byte stay apart.
@(test)
test_heightmap_16_bit :: proc(t: ^testing.T) {
    png := grey16(5, 3, proc(x, y: int) -> u16 { return u16(0x1234 + x + y * 0x1000) })
    hm, err := engine.r3d_heightmap_decode(png)
    defer engine.r3d_heightmap_destroy(&hm)
    if !testing.expectf(t, err == "", "decode: %s", err) { return }
    testing.expect(t, hm.w == 5 && hm.h == 3 && hm.bits == 16)
    for y in 0 ..< 3 { for x in 0 ..< 5 { testing.expect_value(t, hm.samples[y * 5 + x], u16(0x1234 + x + y * 0x1000)) } }
    // 500 m of relief: a step of one is under a centimetre, not two metres
    a := engine.r3d_heightmap_sample(&hm, 0, 0) * 500
    b := engine.r3d_heightmap_sample(&hm, 0.25, 0) * 500
    testing.expectf(t, b > a && b - a < 0.01, "step %v m", b - a)
}

@(test)
test_heightmap_8_bit_and_bad_files :: proc(t: ^testing.T) {
    raw := [4]u8{0, 128, 255, 64}
    hm, err := engine.r3d_heightmap_decode(png_make(2, 2, 8, 0, raw[:]))
    defer engine.r3d_heightmap_destroy(&hm)
    testing.expect(t, err == "" && hm.bits == 8)
    testing.expect(t, engine.r3d_heightmap_sample(&hm, 0, 1) == 1 && engine.r3d_heightmap_sample(&hm, 0, 0) == 0)
    junk := [40]u8{}
    _, e1 := engine.r3d_heightmap_decode(junk[:])
    testing.expect(t, e1 != "")
    one := [1]u8{9}
    _, e2 := engine.r3d_heightmap_decode(png_make(1, 1, 8, 0, one[:]))
    testing.expect(t, e2 != "")
    // a header that claims a huge picture is refused before it is decoded
    big := png_make(2, 2, 8, 0, raw[:])
    big[16], big[17] = 0x00, 0x10
    _, e3 := engine.r3d_heightmap_decode(big)
    testing.expect(t, e3 != "")
    _, e4 := engine.r3d_heightmap_load("no/such/map.png")
    testing.expect(t, e4 != "")
}

// The map lands on the grid at real-world scale: edges on edges, metres in y.
@(test)
test_heightfield_from_map :: proc(t: ^testing.T) {
    hm, err := engine.r3d_heightmap_decode(grey16(3, 3, proc(x, y: int) -> u16 { return u16(x * 32767 + (x == 2 ? 1 : 0)) }))
    defer engine.r3d_heightmap_destroy(&hm)
    testing.expect(t, err == "")
    hf := engine.r3d_heightfield_from_map(&hm, 65, 2, {-64, -64}, 40, 240)
    defer engine.r3d_heightfield_destroy(&hf)
    testing.expect(t, engine.r3d_hf_extent(&hf) == 128)
    testing.expect(t, abs(engine.r3d_hf_height(&hf, -64, 0) - 40) < 1e-3)
    testing.expect(t, abs(engine.r3d_hf_height(&hf, 0, 10) - 140) < 0.01)
    testing.expect(t, abs(engine.r3d_hf_height(&hf, 64, -30) - 240) < 1e-3)
    ter: engine.R3D_Terrain
    testing.expect(t, engine.r3d_terrain_init(&ter, &hf, 32))
    engine.r3d_terrain_destroy(&ter)
}

@(test)
test_splatmap :: proc(t: ^testing.T) {
    // RGB: no alpha means no fourth layer (not a full one)
    rgb := [12]u8{255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0}
    sm, err := engine.r3d_splatmap_decode(png_make(2, 2, 8, 2, rgb[:]))
    defer engine.r3d_splatmap_destroy(&sm)
    testing.expectf(t, err == "", "decode: %s", err)
    testing.expect(t, engine.r3d_splatmap_sample(&sm, 0, 0) == {1, 0, 0, 0})
    testing.expect(t, engine.r3d_splatmap_sample(&sm, 1, 0) == {0, 1, 0, 0})
    testing.expect(t, engine.r3d_splatmap_sample(&sm, 0, 1) == {0, 0, 1, 0})
    testing.expect(t, engine.r3d_splatmap_sample(&sm, 1, 1) == {1, 0, 0, 0}) // black: the first layer
    m := engine.r3d_splatmap_sample(&sm, 0.5, 0)
    testing.expect(t, abs(m[0] - 0.5) < 0.01 && abs(m[1] - 0.5) < 0.01)
    rgba := [16]u8{0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255}
    s4, e4 := engine.r3d_splatmap_decode(png_make(2, 2, 8, 6, rgba[:]))
    defer engine.r3d_splatmap_destroy(&s4)
    testing.expect(t, e4 == "" && engine.r3d_splatmap_sample(&s4, 0.3, 0.3) == {0, 0, 0, 1})
    grey := [4]u8{1, 2, 3, 4}
    _, eg := engine.r3d_splatmap_decode(png_make(2, 2, 8, 0, grey[:]))
    testing.expect(t, eg != "") // a grey image is a height map given in the wrong place
}

// A streamed world on a painted map: metres, edge blend, shapes on top,
// seamless cells, painted ground, and a missing file refused.
@(test)
test_world_heightmap :: proc(t: ^testing.T) {
    dir := testutil.test_tmpdir(t, "heightmap")
    hpath := testutil.test_tmpfile(dir, "h.png")
    spath := testutil.test_tmpfile(dir, "s.png")
    ramp := grey16(65, 65, proc(x, y: int) -> u16 { return u16(min(x * 1024, 65535)) })
    testing.expect(t, os.write_entire_file(hpath, ramp) == nil)
    rgb := make([]u8, 65 * 65 * 3, context.temp_allocator)
    for y in 0 ..< 65 { for x in 0 ..< 65 { rgb[(y * 65 + x) * 3 + (x < 32 ? 1 : 2)] = 255 } } // rock west, sand east
    testing.expect(t, os.write_entire_file(spath, png_make(65, 65, 8, 2, rgb)) == nil)

    d := engine.world_desc_default()
    d.cell_size, d.cell_quads, d.chunk_quads = 64, 32, 16
    d.load_radius, d.unload_radius = 130, 170
    d.heightmap = {file = hpath, splat = spath, corner = {-256, -256}, size = {512, 0}, low = 100, high = 356, edge = 64}
    d.splat_res = 64
    shapes := [1]engine.World_Shape_Desc{{kind = "mound", points = {{100, 0, 100}}, width = 10, falloff = 20, depth = 5}}
    d.shapes = shapes[:]
    n := engine.world_noise_make(&d)
    defer engine.world_noise_destroy(&n)
    testing.expectf(t, n.map_error == "", "map: %s", n.map_error)
    testing.expect(t, n.map_size == {512, 512}) // z from the image's shape
    // inside: 0.5 m a metre east, from 100 m
    testing.expect(t, abs(engine.world_height_at(&d, &n, 0, 0) - 228) < 0.05)
    testing.expect(t, abs(engine.world_height_at(&d, &n, -100, 50) - 178) < 0.05)
    // the mound sits on the map
    testing.expect(t, abs(engine.world_height_at(&d, &n, 100, 100) - 283) < 0.05)
    // outside, and on the border itself: the noise
    bare := d
    bare.heightmap, bare.shapes = {}, nil
    nb := engine.world_noise_make(&bare)
    testing.expect(t, engine.world_height_at(&d, &n, 400, 0) == engine.world_height_at(&bare, &nb, 400, 0))
    testing.expect(t, abs(engine.world_height_at(&d, &n, -256, 0) - engine.world_height_at(&bare, &nb, -256, 0)) < 1e-2)
    // no step anywhere across the blend
    prev := engine.world_height_at(&d, &n, -260, 0)
    for i in 1 ..= 160 {
        y := engine.world_height_at(&d, &n, -260 + f64(i) * 0.5, 0)
        testing.expectf(t, abs(y - prev) < 3.5, "step %v at %v", y - prev, i)
        prev = y
    }

    ws: engine.World_Stream
    if !testing.expect(t, engine.world_stream_init(&ws, d)) { return }
    defer engine.world_stream_destroy(&ws)
    testing.expect(t, engine.world_stream_prime(&ws, {0, 0, 0}))
    testing.expect(t, abs(engine.world_stream_height(&ws, 20, 20) - 238) < 0.05)
    a, b := engine.world_stream_cell(&ws, {0, 0}), engine.world_stream_cell(&ws, {-1, 0})
    if testing.expect(t, a != nil && b != nil) {
        testing.expect_value(t, len(a.splat), 64 * 64 * 4)
        for j in 0 ..= 32 { testing.expect(t, a.hf.heights[j * 33] == b.hf.heights[j * 33 + 32]) }
        testing.expect(t, a.splat[(30 * 64 + 40) * 4 + 2] > 250) // sand in the east
        testing.expect(t, b.splat[(30 * 64 + 20) * 4 + 1] > 250) // rock in the west
    }

    missing := d
    missing.heightmap.file = "no/such/map.png"
    w2: engine.World_Stream
    testing.expect(t, !engine.world_stream_init(&w2, missing))
    engine.world_stream_destroy(&w2) // a refused world is safe to destroy
}

@(test)
test_world_heightmap_parse :: proc(t: ^testing.T) {
    d, err := engine.world_desc_parse(`{name: "m", splat_res: 128, heightmap: {file: "a.png", splat: "b.png", corner: [-512, -256], size: [1024, 512], low: 20, high: 340, edge: 40}}`)
    defer engine.world_desc_destroy(&d)
    testing.expectf(t, err == "", "parse: %s", err)
    testing.expect(t, d.heightmap.file == "a.png" && d.heightmap.corner == {-512, -256} && d.heightmap.size == {1024, 512} && d.heightmap.high == 340 && d.splat_res == 128)
    bad := [?]string{
        `{heightmap: {file: "a.png", size: [0, 0], low: 0, high: 1}}`,
        `{heightmap: {file: "a.png", size: [10, 10], low: 5, high: 5}}`,
        `{heightmap: {splat: "b.png"}}`,
        `{splat_res: 48}`,
    }
    for text in bad { _, e := engine.world_desc_parse(text); testing.expectf(t, e != "", "accepted %s", text) }
}
