package voidengine

// ============================================================================
// r3d_hdr: Radiance .hdr (RGBE) images and 9-coefficient spherical-harmonic
// irradiance for image-based lighting (rendering roadmap Phase 1).
//
// Equirectangular convention (shared with the GLSL in gl3d_ibl.odin):
//   u = 0.5 + atan(d.x, -d.z) / 2pi,  v = acos(d.y) / pi  (v = 0 at the zenith,
//   row 0 of the file). A yaw rotation `rot` (radians) turns a world direction
//   into the image's frame: r3d_ibl_rotate(d, rot).
// ============================================================================

import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"

R3D_Hdr_Image :: struct {
    width, height: int,
    pixels:        []f32, // RGB, linear, row 0 = top
}

r3d_hdr_destroy :: proc(img: ^R3D_Hdr_Image) {
    delete(img.pixels)
    img^ = {}
}

r3d_hdr_load :: proc(path: string, allocator := context.allocator) -> (img: R3D_Hdr_Image, ok: bool) {
    data, rerr := os.read_entire_file(path, context.temp_allocator)
    if rerr != nil { return {}, false }
    return r3d_hdr_decode(data, allocator)
}

// Decodes a Radiance RGBE file (flat or new-style run-length scanlines;
// "-Y H +X W" orientation only).
r3d_hdr_decode :: proc(data: []u8, allocator := context.allocator) -> (img: R3D_Hdr_Image, ok: bool) {
    pos := 0
    read_line :: proc(data: []u8, pos: ^int) -> (string, bool) {
        start := pos^
        for pos^ < len(data) && data[pos^] != '\n' { pos^ += 1 }
        if pos^ >= len(data) { return "", false }
        line := string(data[start:pos^])
        pos^ += 1
        return line, true
    }
    first, ok1 := read_line(data, &pos)
    if !ok1 || !(strings.has_prefix(first, "#?RADIANCE") || strings.has_prefix(first, "#?RGBE")) { return {}, false }
    for {
        line, ok2 := read_line(data, &pos)
        if !ok2 { return {}, false }
        if len(line) == 0 { break }
        if strings.has_prefix(line, "FORMAT=") && line != "FORMAT=32-bit_rle_rgbe" { return {}, false }
    }
    res, ok3 := read_line(data, &pos)
    if !ok3 { return {}, false }
    parts := strings.fields(res, context.temp_allocator)
    if len(parts) != 4 || parts[0] != "-Y" || parts[2] != "+X" { return {}, false }
    h, okh := strconv.parse_int(parts[1])
    w, okw := strconv.parse_int(parts[3])
    if !okh || !okw || w <= 0 || h <= 0 || w > 32768 || h > 32768 { return {}, false }
    out := make([]f32, w * h * 3, allocator)
    scan := make([]u8, w * 4, context.temp_allocator)
    for y in 0 ..< h {
        if w >= 8 && w < 0x8000 && pos + 4 <= len(data) && data[pos] == 2 && data[pos + 1] == 2 && data[pos + 2] & 0x80 == 0 {
            if int(data[pos + 2]) << 8 | int(data[pos + 3]) != w { delete(out, allocator); return {}, false }
            pos += 4
            for c in 0 ..< 4 {
                x := 0
                for x < w {
                    if pos >= len(data) { delete(out, allocator); return {}, false }
                    n := int(data[pos]); pos += 1
                    if n > 128 {
                        n -= 128
                        if pos >= len(data) || x + n > w { delete(out, allocator); return {}, false }
                        v := data[pos]; pos += 1
                        for _ in 0 ..< n { scan[x * 4 + c] = v; x += 1 }
                    } else {
                        if n == 0 || pos + n > len(data) || x + n > w { delete(out, allocator); return {}, false }
                        for _ in 0 ..< n { scan[x * 4 + c] = data[pos]; pos += 1; x += 1 }
                    }
                }
            }
        } else {
            if pos + w * 4 > len(data) { delete(out, allocator); return {}, false }
            copy(scan, data[pos:pos + w * 4])
            pos += w * 4
        }
        for x in 0 ..< w {
            e := scan[x * 4 + 3]
            o := (y * w + x) * 3
            if e == 0 { out[o], out[o + 1], out[o + 2] = 0, 0, 0; continue }
            f := math.ldexp(f32(1), int(e) - (128 + 8))
            out[o] = (f32(scan[x * 4]) + 0.5) * f
            out[o + 1] = (f32(scan[x * 4 + 1]) + 0.5) * f
            out[o + 2] = (f32(scan[x * 4 + 2]) + 0.5) * f
        }
    }
    return {width = w, height = h, pixels = out}, true
}

// RGBE encoding of one pixel (tests and tools).
r3d_rgbe_encode :: proc "contextless" (rgb: [3]f32) -> [4]u8 {
    m := max(rgb[0], rgb[1], rgb[2])
    if m < 1e-32 { return {0, 0, 0, 0} }
    frac, exp := math.frexp(m)
    s := frac * 256 / m
    return {u8(rgb[0] * s), u8(rgb[1] * s), u8(rgb[2] * s), u8(exp + 128)}
}

// Yaw a direction into the image frame.
r3d_ibl_rotate :: proc "contextless" (d: [3]f32, rot: f32) -> [3]f32 {
    c, s := math.cos(rot), math.sin(rot)
    return {d.x * c - d.z * s, d.y, d.x * s + d.z * c}
}

r3d_equirect_dir :: proc "contextless" (u, v: f32) -> [3]f32 {
    phi := (u - 0.5) * 2 * math.PI
    th := v * math.PI
    return {math.sin(th) * math.sin(phi), math.cos(th), -math.sin(th) * math.cos(phi)}
}

r3d_equirect_uv :: proc "contextless" (d: [3]f32) -> [2]f32 {
    return {0.5 + math.atan2(d.x, -d.z) / (2 * math.PI), math.acos(math.clamp(d.y, -1, 1)) / math.PI}
}

// Direction of the brightest region (the sun in an outdoor HDRI): the
// luminance-weighted centroid of the top 0.05 % of pixels, image frame.
r3d_hdr_sun_dir :: proc(img: ^R3D_Hdr_Image) -> [3]f32 {
    best: f32 = 0
    for i in 0 ..< img.width * img.height {
        l := 0.2126 * img.pixels[i * 3] + 0.7152 * img.pixels[i * 3 + 1] + 0.0722 * img.pixels[i * 3 + 2]
        best = max(best, l)
    }
    acc: [3]f32
    for y in 0 ..< img.height {
        for x in 0 ..< img.width {
            i := (y * img.width + x) * 3
            l := 0.2126 * img.pixels[i] + 0.7152 * img.pixels[i + 1] + 0.0722 * img.pixels[i + 2]
            if l >= best * 0.5 {
                acc += r3d_equirect_dir((f32(x) + 0.5) / f32(img.width), (f32(y) + 0.5) / f32(img.height)) * l
            }
        }
    }
    n := math.sqrt(acc.x * acc.x + acc.y * acc.y + acc.z * acc.z)
    return n > 0 ? acc / n : {0, 1, 0}
}

// Clamps pixel luminance to k x the image median (removes the sun disc,
// which the analytic sun already lights). Returns the clamp level.
r3d_hdr_clamp_hotspots :: proc(img: ^R3D_Hdr_Image, k: f32) -> f32 {
    n := img.width * img.height
    if n == 0 { return 0 }
    // median via a log histogram
    hist: [256]int
    for i in 0 ..< n {
        l := 0.2126 * img.pixels[i * 3] + 0.7152 * img.pixels[i * 3 + 1] + 0.0722 * img.pixels[i * 3 + 2]
        b := int(math.clamp((math.log2(max(l, 1e-8)) + 20) * 6, 0, 255))
        hist[b] += 1
    }
    acc := 0
    med: f32 = 1
    for c, b in hist {
        acc += c
        if acc * 2 >= n { med = math.pow(2, f32(b) / 6 + 1.0 / 12 - 20); break }
    }
    lim := med * k
    for i in 0 ..< n {
        l := 0.2126 * img.pixels[i * 3] + 0.7152 * img.pixels[i * 3 + 1] + 0.0722 * img.pixels[i * 3 + 2]
        if l > lim {
            s := lim / l
            img.pixels[i * 3] *= s
            img.pixels[i * 3 + 1] *= s
            img.pixels[i * 3 + 2] *= s
        }
    }
    return lim
}

R3D_SH9 :: [9][3]f32

@(private)
r3d_sh9_basis :: proc "contextless" (d: [3]f32) -> [9]f32 {
    x, y, z := d.x, d.y, d.z
    return {
        0.282095,
        0.488603 * y, 0.488603 * z, 0.488603 * x,
        1.092548 * x * y, 1.092548 * y * z, 0.315392 * (3 * z * z - 1), 1.092548 * x * z, 0.546274 * (x * x - y * y),
    }
}

// Irradiance SH of an equirect image in world space: coefficients already
// convolved with the cosine lobe and divided by pi, so r3d_sh9_eval(sh, n)
// is the diffuse "ambient radiance" (E / pi) for normal n. step subsamples
// the image (1 = every pixel).
r3d_sh9_from_equirect :: proc(img: ^R3D_Hdr_Image, rot: f32, step := 4) -> R3D_SH9 {
    sh: R3D_SH9
    st := max(step, 1)
    total: f32 = 0
    for y := 0; y < img.height; y += st {
        v := (f32(y) + 0.5 * f32(st)) / f32(img.height)
        dw := math.sin(v * math.PI) // solid angle weight per pixel row
        for x := 0; x < img.width; x += st {
            u := (f32(x) + 0.5 * f32(st)) / f32(img.width)
            d_img := r3d_equirect_dir(u, v)
            d := r3d_ibl_rotate(d_img, -rot)
            i := (y * img.width + x) * 3
            c := [3]f32{img.pixels[i], img.pixels[i + 1], img.pixels[i + 2]}
            b := r3d_sh9_basis(d)
            for k in 0 ..< 9 { sh[k] += c * b[k] * dw }
            total += dw
        }
    }
    // the weights sum to 4 pi over the sphere
    norm := 4 * math.PI / max(total, 1e-6)
    band := [9]f32{1, 2.0 / 3, 2.0 / 3, 2.0 / 3, 0.25, 0.25, 0.25, 0.25, 0.25} // A_l / pi
    for k in 0 ..< 9 { sh[k] *= norm * band[k] }
    return sh
}

r3d_sh9_eval :: proc "contextless" (sh: R3D_SH9, n: [3]f32) -> [3]f32 {
    b := r3d_sh9_basis(n)
    o: [3]f32
    for k in 0 ..< 9 { o += sh[k] * b[k] }
    return o
}
