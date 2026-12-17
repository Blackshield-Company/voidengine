package voidengine_test

import "core:os"
import "core:testing"
import engine "../src/core"

@(private="file")
max_err :: proc(a, b: [16][4]u8) -> int {
    m := 0
    for p in 0 ..< 16 { for c in 0 ..< 4 { m = max(m, abs(int(a[p][c]) - int(b[p][c]))) } }
    return m
}

// Phase 9: BC7 mode 6 round trips: a solid block within 1, a smooth
// gradient and a two-tone block within a few levels; the encoding is
// deterministic and always decodes as mode 6.
@(test)
test_bc7_mode6 :: proc(t: ^testing.T) {
    solid: [16][4]u8
    for &p in solid { p = {37, 200, 91, 255} }
    d, ok := engine.r3d_bc7_decode_block(engine.r3d_bc7_encode_block(solid))
    testing.expect(t, ok)
    testing.expectf(t, max_err(solid, d) <= 1, "solid error %d", max_err(solid, d))

    grad: [16][4]u8
    // one colour direction (mode 6 is one line through colour space; blocks
    // that vary in two directions need the multi-subset modes)
    for p in 0 ..< 16 { grad[p] = {u8(40 + 12 * p), u8(200 - 9 * p), u8(60 + 5 * p), u8(255 - 3 * p)} }
    enc := engine.r3d_bc7_encode_block(grad)
    d, ok = engine.r3d_bc7_decode_block(enc)
    testing.expect(t, ok)
    testing.expectf(t, max_err(grad, d) <= 6, "gradient error %d", max_err(grad, d))
    testing.expect(t, enc == engine.r3d_bc7_encode_block(grad))

    two: [16][4]u8
    for p in 0 ..< 16 { two[p] = (p * 7) % 3 == 0 ? [4]u8{10, 20, 30, 0} : [4]u8{240, 220, 200, 255} }
    d, ok = engine.r3d_bc7_decode_block(engine.r3d_bc7_encode_block(two))
    testing.expect(t, ok)
    testing.expectf(t, max_err(two, d) <= 2, "two-tone error %d", max_err(two, d))
}

// BC4 is exact on blocks with at most 8 distinct evenly spaced values and
// within half a palette step otherwise; BC5 keeps the two channels apart.
@(test)
test_bc4_bc5 :: proc(t: ^testing.T) {
    v: [16]u8
    for p in 0 ..< 16 { v[p] = u8(14 + 7 * (p % 8)) } // 14 .. 63 in steps of 7: exactly the palette
    testing.expect(t, engine.r3d_bc4_decode_block(engine.r3d_bc4_encode_block(v)) == v)
    w: [16]u8
    for p in 0 ..< 16 { w[p] = u8(3 + p * 13) }
    dw := engine.r3d_bc4_decode_block(engine.r3d_bc4_encode_block(w))
    for p in 0 ..< 16 { testing.expect(t, abs(int(dw[p]) - int(w[p])) <= (195 + 13) / 14 + 1) }
    flat: [16]u8
    for &x in flat { x = 128 }
    testing.expect(t, engine.r3d_bc4_decode_block(engine.r3d_bc4_encode_block(flat)) == flat)
    b := engine.r3d_bc5_encode_block(v, flat)
    lo, hi: [8]u8
    copy(lo[:], b[:8]); copy(hi[:], b[8:])
    testing.expect(t, engine.r3d_bc4_decode_block(lo) == v && engine.r3d_bc4_decode_block(hi) == flat)
}

// Mips halve to 1 x 1 (odd sizes round down) and average colour in linear
// light: black and white make sRGB 188, not 128.
@(test)
test_tex_mips :: proc(t: ^testing.T) {
    px := []u8{0, 0, 0, 255, 255, 255, 255, 255, 0, 0, 0, 255, 255, 255, 255, 255}
    d, w, h := engine.r3d_tex_downsample(px, 2, 2, true, context.temp_allocator)
    testing.expect(t, w == 1 && h == 1)
    testing.expect_value(t, d[0], 188)
    testing.expect_value(t, d[3], 255)
    dl, _, _ := engine.r3d_tex_downsample(px, 2, 2, false, context.temp_allocator)
    testing.expect_value(t, dl[0], 128)
    img := make([]u8, 10 * 6 * 4, context.temp_allocator)
    ct := engine.r3d_tex_compress(img, 10, 6, .BC7)
    defer engine.r3d_compressed_tex_destroy(&ct)
    testing.expect_value(t, len(ct.levels), 4) // 10x6, 5x3, 2x1, 1x1
    testing.expect_value(t, len(ct.levels[0].data), 3 * 2 * 16)
    testing.expect(t, ct.levels[3].w == 1 && ct.levels[3].h == 1)
}

// The bake round-trips and refuses another source.
@(test)
test_tex_bake :: proc(t: ^testing.T) {
    img := make([]u8, 8 * 8 * 4, context.temp_allocator)
    for &x, i in img { x = u8(i * 7) }
    ct := engine.r3d_tex_compress(img, 8, 8, .BC5)
    defer engine.r3d_compressed_tex_destroy(&ct)
    src := engine.r3d_tex_source_hash(img, 8, 8, .BC5, false)
    path := test_tmpfile(test_tmpdir(t, "tex"), "tex.vetx")
    testing.expect(t, engine.r3d_tex_save(&ct, src, path))
    got, ok := engine.r3d_tex_load(path, src)
    defer engine.r3d_compressed_tex_destroy(&got)
    testing.expect(t, ok)
    testing.expect_value(t, got.format, engine.R3D_Tex_Format.BC5)
    testing.expect_value(t, len(got.levels), len(ct.levels))
    same := true
    for l, i in ct.levels { if l.w != got.levels[i].w || string(l.data[:]) != string(got.levels[i].data[:]) { same = false } }
    testing.expect(t, same)
    _, bad := engine.r3d_tex_load(path, src + 1)
    testing.expect(t, !bad)
    testing.expect(t, engine.r3d_tex_source_hash(img, 8, 8, .BC7, false) != src)
    bytes, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
    testing.expect(t, rerr == nil)
    bytes[24] = 0 // zero width is never a valid compressed level
    testing.expect(t, os.write_entire_file(path, bytes) == nil)
    _, zero_ok := engine.r3d_tex_load(path, src)
    testing.expect(t, !zero_ok)
    for i in 24 ..< 32 { bytes[i] = 0 }
    bytes[24], bytes[28] = 1, 1 // 1x1 expects 16 bytes, not the original 8x8 payload
    testing.expect(t, os.write_entire_file(path, bytes) == nil)
    _, size_ok := engine.r3d_tex_load(path, src)
    testing.expect(t, !size_ok)
}
