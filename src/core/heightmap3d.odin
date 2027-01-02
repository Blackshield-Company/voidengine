package voidengine

// ============================================================================
// heightmap3d: painted terrain from image files, at real-world scale.
//
// A height map is a greyscale PNG whose value 0 is `low` metres and whose
// full value is `high` metres. Save it with 16 bits: over 500 m of relief a
// 16-bit step is 8 mm, an 8-bit step is 2 m and shows as terraces (8-bit
// files load, and `bits` says so). r3d_decode_rgba8 is no use here: it keeps
// the high byte only. A splat map is an RGBA image with one ground layer's
// weight per channel; a file without alpha has no fourth layer.
//
// Pixels are samples, not tiles: the first and last pixel of a row lie on
// the map's edges, so `size` metres across w pixels is size / (w - 1) metres
// a pixel. The top row is the smallest z (north, the engine's -z).
//
//   hm, err := r3d_heightmap_load("assets/valley.png")
//   hf := r3d_heightfield_from_map(&hm, 513, 2, {-512, -512}, 40, 310)   // one R3D_Terrain
//
// The streamed world takes the same files by name (World_Desc.heightmap in
// world_stream.odin). Everything here is CPU only.
// ============================================================================

import "base:intrinsics"
import "base:runtime"
import "core:image"
import "core:math"

R3D_Heightmap :: struct {
    w, h:    int,
    bits:    int,   // of the source image: 16, or 8 (terraces)
    samples: []u16, // w * h, top row first, 0 ..= 65535
}

R3D_Splatmap :: struct {
    w, h:   int,
    pixels: []u8, // RGBA8, top row first
}

// Largest side of an imported map (16385^2 u16 is 512 MiB).
R3D_HEIGHTMAP_MAX :: 16385

@(private="file")
map_decode :: proc(bytes: []u8, opts: image.Options, allocator: runtime.Allocator) -> (img: ^image.Image, src: []u8, err: string) {
    // the size first: a hostile or mistaken file must not be decoded to find out
    if len(bytes) < 24 || string(bytes[1:4]) != "PNG" { return nil, nil, "not a PNG file" }
    be :: proc(b: []u8) -> int { return int(b[0]) << 24 | int(b[1]) << 16 | int(b[2]) << 8 | int(b[3]) }
    w, h := be(bytes[16:20]), be(bytes[20:24])
    if w < 2 || h < 2 { return nil, nil, "the image must be at least 2 x 2 pixels" }
    if w > R3D_HEIGHTMAP_MAX || h > R3D_HEIGHTMAP_MAX { return nil, nil, "the image is larger than 16385 pixels a side" }
    context.allocator = allocator
    e: image.Error
    img, e = image.load_from_bytes(bytes, opts, allocator)
    if e != nil || img == nil { return nil, nil, "the image cannot be decoded" }
    // core:image pixels: bytes.Buffer through Odin dev-2026-10, [dynamic]u8 from dev-2026-12.
    when intrinsics.type_has_field(intrinsics.type_field_type(image.Image, "pixels"), "buf") {
        src = img.pixels.buf[:]
    } else {
        src = img.pixels[:]
    }
    if img.channels < 1 || (img.depth != 8 && img.depth != 16) || len(src) < img.width * img.height * img.channels * (img.depth / 8) {
        image.destroy(img, allocator)
        return nil, nil, "the image has an unexpected pixel format"
    }
    return
}

// err == "" on success. The first channel is the height (a colour image is
// taken by its red).
r3d_heightmap_decode :: proc(bytes: []u8, allocator := context.allocator) -> (hm: R3D_Heightmap, err: string) {
    img, src, e := map_decode(bytes, {.do_not_expand_grayscale}, allocator)
    if e != "" { return {}, e }
    defer image.destroy(img, allocator)
    hm = {w = img.width, h = img.height, bits = img.depth}
    hm.samples = make([]u16, hm.w * hm.h, allocator)
    if len(hm.samples) != hm.w * hm.h { return {}, "out of memory" }
    ch := img.channels
    for i in 0 ..< hm.w * hm.h {
        if img.depth == 16 {
            k := i * ch * 2 // core:image gives 16-bit samples in the machine's order
            hm.samples[i] = intrinsics.unaligned_load((^u16)(&src[k]))
        } else {
            hm.samples[i] = u16(src[i * ch]) * 257
        }
    }
    return
}

r3d_heightmap_load :: proc(path: string, allocator := context.allocator) -> (hm: R3D_Heightmap, err: string) {
    data, ok := asset_read(path, allocator)
    if !ok { return {}, "cannot read the file" }
    defer delete(data, allocator)
    return r3d_heightmap_decode(data, allocator)
}

r3d_heightmap_destroy :: proc(hm: ^R3D_Heightmap, allocator := context.allocator) {
    delete(hm.samples, allocator)
    hm^ = {}
}

// Height 0..1 at (u, v) in 0..1 across the map, bilinear, clamped at the edges.
r3d_heightmap_sample :: proc "contextless" (hm: ^R3D_Heightmap, u, v: f64) -> f32 {
    if len(hm.samples) == 0 { return 0 }
    x := math.clamp(u, 0, 1) * f64(hm.w - 1)
    y := math.clamp(v, 0, 1) * f64(hm.h - 1)
    i := min(int(x), hm.w - 2)
    j := min(int(y), hm.h - 2)
    fx, fy := x - f64(i), y - f64(j)
    k := j * hm.w + i
    a := math.lerp(f64(hm.samples[k]), f64(hm.samples[k + 1]), fx)
    b := math.lerp(f64(hm.samples[k + hm.w]), f64(hm.samples[k + hm.w + 1]), fx)
    return f32(math.lerp(a, b, fy) / 65535)
}

// A heightfield of `size` vertices a side, `spacing` metres apart from
// `origin`, with the whole map laid over it: 0 is `low`, full is `high`.
r3d_heightfield_from_map :: proc(hm: ^R3D_Heightmap, size: int, spacing: f32, origin: [2]f32, low, high: f32, allocator := context.allocator) -> R3D_Heightfield {
    hf := r3d_heightfield_make(size, spacing, origin, allocator)
    n := f64(max(size - 1, 1))
    for j in 0 ..< size {
        for i in 0 ..< size {
            hf.heights[j * size + i] = low + (high - low) * r3d_heightmap_sample(hm, f64(i) / n, f64(j) / n)
        }
    }
    return hf
}

r3d_splatmap_decode :: proc(bytes: []u8, allocator := context.allocator) -> (sm: R3D_Splatmap, err: string) {
    img, src, e := map_decode(bytes, {.do_not_expand_grayscale}, allocator)
    if e != "" { return {}, e }
    defer image.destroy(img, allocator)
    if img.channels < 3 { return {}, "a splat map needs colour channels, a ground layer in each" }
    sm = {w = img.width, h = img.height}
    sm.pixels = make([]u8, sm.w * sm.h * 4, allocator)
    if len(sm.pixels) != sm.w * sm.h * 4 { return {}, "out of memory" }
    ch, step := img.channels, img.depth / 8
    for i in 0 ..< sm.w * sm.h {
        for c in 0 ..< min(ch, 4) {
            // 16-bit samples: the high byte (little-endian machines)
            sm.pixels[i * 4 + c] = src[(i * ch + c) * step + step - 1]
        }
    }
    return
}

r3d_splatmap_load :: proc(path: string, allocator := context.allocator) -> (sm: R3D_Splatmap, err: string) {
    data, ok := asset_read(path, allocator)
    if !ok { return {}, "cannot read the file" }
    defer delete(data, allocator)
    return r3d_splatmap_decode(data, allocator)
}

r3d_splatmap_destroy :: proc(sm: ^R3D_Splatmap, allocator := context.allocator) {
    delete(sm.pixels, allocator)
    sm^ = {}
}

// Layer weights at (u, v) in 0..1, bilinear, summing to 1. Unpainted (black)
// ground is the first layer, as the terrain shader takes it.
r3d_splatmap_sample :: proc "contextless" (sm: ^R3D_Splatmap, u, v: f64) -> (w: [4]f32) {
    if len(sm.pixels) == 0 { return {1, 0, 0, 0} }
    x := math.clamp(u, 0, 1) * f64(sm.w - 1)
    y := math.clamp(v, 0, 1) * f64(sm.h - 1)
    i := min(int(x), sm.w - 2)
    j := min(int(y), sm.h - 2)
    fx, fy := f32(x - f64(i)), f32(y - f64(j))
    k := (j * sm.w + i) * 4
    for c in 0 ..< 4 {
        a := math.lerp(f32(sm.pixels[k + c]), f32(sm.pixels[k + 4 + c]), fx)
        b := math.lerp(f32(sm.pixels[k + sm.w * 4 + c]), f32(sm.pixels[k + sm.w * 4 + 4 + c]), fx)
        w[c] = math.lerp(a, b, fy)
    }
    s := w[0] + w[1] + w[2] + w[3]
    if s < 1 { return {1, 0, 0, 0} }
    return w / s
}
