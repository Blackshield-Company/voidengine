package voidengine

// ============================================================================
// tex_compress: block compression for model textures (rendering roadmap
// Phase 9, content pipeline). Colour and data maps become BC7, normal maps
// BC5, each with a full mip chain built on the CPU (sRGB-correct for colour);
// the result is baked to disk keyed by a hash of the source pixels, so the
// cost is paid once per texture.
//
//   ct := r3d_tex_compress(pixels, w, h, .BC7, srgb = true)
//   tex := gl3d_upload_texture_compressed(&ct, srgb = true, repeat = true)
//
// The BC7 encoder uses mode 6 only (one subset, RGBA endpoints with p-bits,
// 4-bit indices): principal-axis endpoints, every p-bit pair, then one
// least-squares refinement. It is simple and deterministic, good on smooth
// and two-tone blocks; blocks with several distinct colours lose more than
// a multi-mode encoder would. BC5 is two BC4 channels (8-value mode, exact
// best index per texel); shaders rebuild z = sqrt(1 - x^2 - y^2).
// ============================================================================

import "core:hash"
import "core:math"
import "core:os"
import "core:slice"

R3D_Tex_Format :: enum u8 { BC7, BC5 }

R3D_Tex_Level :: struct {
    w, h: i32,
    data: [dynamic]u8, // 16 bytes per 4 x 4 block
}

R3D_Compressed_Tex :: struct {
    format: R3D_Tex_Format,
    levels: [dynamic]R3D_Tex_Level,
}

r3d_compressed_tex_destroy :: proc(ct: ^R3D_Compressed_Tex) {
    for &l in ct.levels { delete(l.data) }
    delete(ct.levels)
    ct^ = {}
}

// ---------------------------------------------------------------------------
// bit writer / reader over a 128-bit block (LSB first)

@(private="file")
bc_put :: proc "contextless" (b: ^[16]u8, pos: ^u32, v: u32, n: u32) {
    for i in 0 ..< n {
        if v & (1 << i) != 0 { b[(pos^ + i) >> 3] |= u8(1 << ((pos^ + i) & 7)) }
    }
    pos^ += n
}

@(private="file")
bc_get :: proc "contextless" (b: [16]u8, pos: ^u32, n: u32) -> u32 {
    v: u32
    for i in 0 ..< n {
        if b[(pos^ + i) >> 3] & u8(1 << ((pos^ + i) & 7)) != 0 { v |= 1 << i }
    }
    pos^ += n
    return v
}

// ---------------------------------------------------------------------------
// BC7 mode 6

@(private="file")
BC7_W4 := [16]i32{0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64}

@(private="file")
bc7_lerp :: proc "contextless" (a, b: i32, w: i32) -> i32 { return ((64 - w) * a + w * b + 32) >> 6 }

// Indices and squared error of 16 texels against two 8-bit endpoints.
@(private="file")
bc7_fit :: proc "contextless" (px: ^[16][4]u8, e0, e1: [4]i32) -> (idx: [16]u8, err: i64) {
    pal: [16][4]i32
    for k in 0 ..< 16 { for c in 0 ..< 4 { pal[k][c] = bc7_lerp(e0[c], e1[c], BC7_W4[k]) } }
    for p in 0 ..< 16 {
        best, best_e := 0, i64(max(i64))
        for k in 0 ..< 16 {
            e: i64
            for c in 0 ..< 4 { d := i64(i32(px[p][c]) - pal[k][c]); e += d * d }
            if e < best_e { best, best_e = k, e }
        }
        idx[p] = u8(best)
        err += best_e
    }
    return
}

// 8-bit endpoint -> 7 bits with a given p-bit (nearest representable).
@(private="file")
bc7_quant :: proc "contextless" (v: f32, p: i32) -> i32 {
    q := i32(math.round((v - f32(p)) / 2))
    return max(0, min(127, q))
}

// Encode one 4 x 4 RGBA8 block (row-major texels) as BC7 mode 6.
r3d_bc7_encode_block :: proc "contextless" (px: [16][4]u8) -> (out: [16]u8) {
    px := px
    // mean and principal axis (power iteration on the 4 x 4 covariance)
    mean: [4]f32
    for p in px { for c in 0 ..< 4 { mean[c] += f32(p[c]) } }
    mean /= 16
    cov: [4][4]f32
    for p in px {
        d: [4]f32
        for c in 0 ..< 4 { d[c] = f32(p[c]) - mean[c] }
        for i in 0 ..< 4 { for j in 0 ..< 4 { cov[i][j] += d[i] * d[j] } }
    }
    axis := [4]f32{1, 1, 1, 0.5}
    for _ in 0 ..< 8 {
        n: [4]f32
        for i in 0 ..< 4 { for j in 0 ..< 4 { n[i] += cov[i][j] * axis[j] } }
        l := math.sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2] + n[3] * n[3])
        if l < 1e-6 { break }
        axis = n / l
    }
    tmin, tmax := f32(max(f32)), -f32(max(f32))
    for p in px {
        t: f32
        for c in 0 ..< 4 { t += (f32(p[c]) - mean[c]) * axis[c] }
        tmin = min(tmin, t)
        tmax = max(tmax, t)
    }
    lo, hi: [4]f32
    for c in 0 ..< 4 {
        lo[c] = max(0, min(255, mean[c] + tmin * axis[c]))
        hi[c] = max(0, min(255, mean[c] + tmax * axis[c]))
    }
    best_err := i64(max(i64))
    best_q0, best_q1: [4]i32
    best_p0, best_p1: i32
    best_idx: [16]u8
    try :: proc "contextless" (px: ^[16][4]u8, lo, hi: [4]f32, best_err: ^i64, bq0, bq1: ^[4]i32, bp0, bp1: ^i32, bidx: ^[16]u8) {
        for p0 in i32(0) ..= 1 {
            for p1 in i32(0) ..= 1 {
                q0, q1, e0, e1: [4]i32
                for c in 0 ..< 4 {
                    q0[c] = bc7_quant(lo[c], p0)
                    q1[c] = bc7_quant(hi[c], p1)
                    e0[c] = q0[c] << 1 | p0
                    e1[c] = q1[c] << 1 | p1
                }
                idx, err := bc7_fit(px, e0, e1)
                if err < best_err^ { best_err^, bq0^, bq1^, bp0^, bp1^, bidx^ = err, q0, q1, p0, p1, idx }
            }
        }
    }
    try(&px, lo, hi, &best_err, &best_q0, &best_q1, &best_p0, &best_p1, &best_idx)
    // one least-squares refinement of the endpoints for the chosen indices
    if best_err > 0 {
        a00, a01, a11: f32
        b0, b1: [4]f32
        for p in 0 ..< 16 {
            w := f32(BC7_W4[best_idx[p]]) / 64
            a00 += (1 - w) * (1 - w)
            a01 += (1 - w) * w
            a11 += w * w
            for c in 0 ..< 4 { b0[c] += (1 - w) * f32(px[p][c]); b1[c] += w * f32(px[p][c]) }
        }
        det := a00 * a11 - a01 * a01
        if abs(det) > 1e-6 {
            nlo, nhi: [4]f32
            for c in 0 ..< 4 {
                nlo[c] = max(0, min(255, (a11 * b0[c] - a01 * b1[c]) / det))
                nhi[c] = max(0, min(255, (a00 * b1[c] - a01 * b0[c]) / det))
            }
            try(&px, nlo, nhi, &best_err, &best_q0, &best_q1, &best_p0, &best_p1, &best_idx)
        }
    }
    // the anchor (texel 0) index must have its top bit clear: swap if not
    if best_idx[0] >= 8 {
        best_q0, best_q1 = best_q1, best_q0
        best_p0, best_p1 = best_p1, best_p0
        for &i in best_idx { i = 15 - i }
    }
    pos: u32
    bc_put(&out, &pos, 1 << 6, 7) // mode 6
    for c in 0 ..< 4 {
        bc_put(&out, &pos, u32(best_q0[c]), 7)
        bc_put(&out, &pos, u32(best_q1[c]), 7)
    }
    bc_put(&out, &pos, u32(best_p0), 1)
    bc_put(&out, &pos, u32(best_p1), 1)
    for p in 0 ..< 16 { bc_put(&out, &pos, u32(best_idx[p]), p == 0 ? 3 : 4) }
    return
}

// Decode a BC7 mode 6 block (other modes return ok = false; for tests and tools).
r3d_bc7_decode_block :: proc "contextless" (b: [16]u8) -> (px: [16][4]u8, ok: bool) {
    pos: u32
    if bc_get(b, &pos, 7) != 1 << 6 { return }
    q: [2][4]i32
    for c in 0 ..< 4 {
        q[0][c] = i32(bc_get(b, &pos, 7))
        q[1][c] = i32(bc_get(b, &pos, 7))
    }
    p0, p1 := i32(bc_get(b, &pos, 1)), i32(bc_get(b, &pos, 1))
    e0, e1: [4]i32
    for c in 0 ..< 4 { e0[c] = q[0][c] << 1 | p0; e1[c] = q[1][c] << 1 | p1 }
    for p in 0 ..< 16 {
        i := i32(bc_get(b, &pos, p == 0 ? 3 : 4))
        for c in 0 ..< 4 { px[p][c] = u8(bc7_lerp(e0[c], e1[c], BC7_W4[i])) }
    }
    return px, true
}

// ---------------------------------------------------------------------------
// BC4 (one channel) and BC5 (two)

@(private="file")
bc4_palette :: proc "contextless" (e0, e1: i32) -> (pal: [8]i32) {
    pal[0], pal[1] = e0, e1
    if e0 > e1 {
        for i in i32(1) ..= 6 { pal[i + 1] = ((7 - i) * e0 + i * e1 + 3) / 7 }
    } else {
        for i in i32(1) ..= 4 { pal[i + 1] = ((5 - i) * e0 + i * e1 + 2) / 5 }
        pal[6], pal[7] = 0, 255
    }
    return
}

// Encode 16 values (row-major) as a BC4 block: endpoints max / min (8-value
// mode), each texel the nearest palette entry.
r3d_bc4_encode_block :: proc "contextless" (v: [16]u8) -> (out: [8]u8) {
    lo, hi := i32(255), i32(0)
    for x in v { lo = min(lo, i32(x)); hi = max(hi, i32(x)) }
    e0, e1 := hi, lo
    if e0 == e1 { // flat: any index is exact
        out[0], out[1] = u8(e0), u8(e1)
        return
    }
    pal := bc4_palette(e0, e1)
    out[0], out[1] = u8(e0), u8(e1)
    bits: u64
    for p in 0 ..< 16 {
        best, best_d := 0, i32(max(i32))
        for k in 0 ..< 8 {
            d := abs(i32(v[p]) - pal[k])
            if d < best_d { best, best_d = k, d }
        }
        bits |= u64(best) << u64(3 * p)
    }
    for i in 0 ..< 6 { out[2 + i] = u8(bits >> u64(8 * i)) }
    return
}

r3d_bc4_decode_block :: proc "contextless" (b: [8]u8) -> (v: [16]u8) {
    pal := bc4_palette(i32(b[0]), i32(b[1]))
    bits: u64
    for i in 0 ..< 6 { bits |= u64(b[2 + i]) << u64(8 * i) }
    for p in 0 ..< 16 { v[p] = u8(pal[(bits >> u64(3 * p)) & 7]) }
    return
}

// BC5: red then green as two BC4 blocks.
r3d_bc5_encode_block :: proc "contextless" (r, g: [16]u8) -> (out: [16]u8) {
    a := r3d_bc4_encode_block(r)
    b := r3d_bc4_encode_block(g)
    for i in 0 ..< 8 { out[i] = a[i]; out[8 + i] = b[i] }
    return
}

// ---------------------------------------------------------------------------
// mips and whole textures

@(private="file")
srgb_to_lin :: proc "contextless" (v: u8) -> f32 {
    c := f32(v) / 255
    return c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4)
}

@(private="file")
lin_to_srgb :: proc "contextless" (c: f32) -> u8 {
    c := max(0, min(1, c))
    s := c <= 0.0031308 ? c * 12.92 : 1.055 * math.pow(c, 1 / 2.4) - 0.055
    return u8(math.round(s * 255))
}

// Half-size RGBA8 image by 2 x 2 box filter (odd edges clamp); colour
// channels averaged in linear light when srgb.
r3d_tex_downsample :: proc(src: []u8, w, h: i32, srgb: bool, allocator := context.allocator) -> (dst: []u8, dw, dh: i32) {
    dw, dh = max(w / 2, 1), max(h / 2, 1)
    dst = make([]u8, int(dw * dh * 4), allocator)
    for y in 0 ..< dh {
        for x in 0 ..< dw {
            for c in 0 ..< 4 {
                sum: f32
                for oy in i32(0) ..< 2 {
                    for ox in i32(0) ..< 2 {
                        sx, sy := min(x * 2 + ox, w - 1), min(y * 2 + oy, h - 1)
                        v := src[(sy * w + sx) * 4 + i32(c)]
                        sum += srgb && c < 3 ? srgb_to_lin(v) : f32(v) / 255
                    }
                }
                sum *= 0.25
                dst[(y * dw + x) * 4 + i32(c)] = srgb && c < 3 ? lin_to_srgb(sum) : u8(math.round(sum * 255))
            }
        }
    }
    return
}

// One level: blocks of 4 x 4 texels (edges clamp) in row order.
@(private="file")
tex_compress_level :: proc(px: []u8, w, h: i32, format: R3D_Tex_Format) -> [dynamic]u8 {
    bw, bh := (w + 3) / 4, (h + 3) / 4
    out := make([dynamic]u8, int(bw * bh * 16))
    for by in 0 ..< bh {
        for bx in 0 ..< bw {
            blk: [16][4]u8
            for p in i32(0) ..< 16 {
                sx, sy := min(bx * 4 + p % 4, w - 1), min(by * 4 + p / 4, h - 1)
                o := (sy * w + sx) * 4
                blk[p] = {px[o], px[o + 1], px[o + 2], px[o + 3]}
            }
            enc: [16]u8
            switch format {
            case .BC7:
                enc = r3d_bc7_encode_block(blk)
            case .BC5:
                r, g: [16]u8
                for p in 0 ..< 16 { r[p], g[p] = blk[p][0], blk[p][1] }
                enc = r3d_bc5_encode_block(r, g)
            }
            copy(out[(by * bw + bx) * 16:][:16], enc[:])
        }
    }
    return out
}

// Compress an RGBA8 image with its full mip chain (to 1 x 1).
r3d_tex_compress :: proc(pixels: []u8, w, h: i32, format: R3D_Tex_Format, srgb := false) -> (ct: R3D_Compressed_Tex) {
    ct.format = format
    cur, cw, ch := pixels, w, h
    for {
        append(&ct.levels, R3D_Tex_Level{w = cw, h = ch, data = tex_compress_level(cur, cw, ch, format)})
        if cw == 1 && ch == 1 { break }
        nxt, nw, nh := r3d_tex_downsample(cur, cw, ch, srgb && format == .BC7, context.temp_allocator)
        cur, cw, ch = nxt, nw, nh
    }
    return
}

// ---------------------------------------------------------------------------
// bake

R3D_TEX_BAKE_MAGIC :: u32(0x58544556) // "VETX"
R3D_TEX_BAKE_VERSION :: u32(1)

// Hash of what the compressed texture depends on.
r3d_tex_source_hash :: proc(pixels: []u8, w, h: i32, format: R3D_Tex_Format, srgb: bool) -> u64 {
    params := [?]u32{R3D_TEX_BAKE_VERSION, u32(w), u32(h), u32(format), u32(srgb)}
    return hash.fnv64a(pixels, hash.fnv64a(slice.to_bytes(params[:])))
}

r3d_tex_save :: proc(ct: ^R3D_Compressed_Tex, source: u64, path: string) -> bool {
    buf := make([dynamic]u8, context.temp_allocator)
    hd := [4]u32{R3D_TEX_BAKE_MAGIC, R3D_TEX_BAKE_VERSION, u32(ct.format), u32(len(ct.levels))}
    src := source
    append(&buf, ..slice.to_bytes(hd[:]))
    append(&buf, ..slice.bytes_from_ptr(&src, 8))
    for &l in ct.levels {
        dims := [3]u32{u32(l.w), u32(l.h), u32(len(l.data))}
        append(&buf, ..slice.to_bytes(dims[:]))
        append(&buf, ..l.data[:])
    }
    return os.write_entire_file(path, buf[:]) == nil
}

r3d_tex_load :: proc(path: string, source: u64) -> (ct: R3D_Compressed_Tex, ok: bool) {
    data, err := os.read_entire_file_from_path(path, context.temp_allocator)
    if err != nil || len(data) < 24 { return }
    hd := (^[4]u32)(raw_data(data))^
    src := (^u64)(raw_data(data[16:]))^
    if hd[0] != R3D_TEX_BAKE_MAGIC || hd[1] != R3D_TEX_BAKE_VERSION || src != source || hd[2] > u32(max(R3D_Tex_Format)) { return }
    ct.format = R3D_Tex_Format(hd[2])
    at := 24
    for _ in 0 ..< hd[3] {
        if at + 12 > len(data) { r3d_compressed_tex_destroy(&ct); return }
        dims := (^[3]u32)(raw_data(data[at:]))^
        at += 12
        n := int(dims[2])
        if at + n > len(data) { r3d_compressed_tex_destroy(&ct); return }
        w, h := u64(dims[0]), u64(dims[1])
        if w == 0 || h == 0 || w > 32768 || h > 32768 { r3d_compressed_tex_destroy(&ct); return }
        expected := ((w + 3) / 4) * ((h + 3) / 4) * 16
        if expected != u64(n) { r3d_compressed_tex_destroy(&ct); return }
        l := R3D_Tex_Level{w = i32(dims[0]), h = i32(dims[1]), data = make([dynamic]u8, n)}
        copy(l.data[:], data[at:][:n])
        at += n
        append(&ct.levels, l)
    }
    if at != len(data) || len(ct.levels) == 0 { r3d_compressed_tex_destroy(&ct); return }
    return ct, true
}
