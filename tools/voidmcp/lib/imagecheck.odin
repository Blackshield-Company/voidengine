package voidmcp

// Screenshot checks for agents (self-check tools): luminance statistics and
// blank-frame detection, an image diff against a reference, and a fade check
// over a sequence of frames. Pure functions over RGB(A) pixels so tests can
// feed synthetic images; png_load reads files through core:image/png.

import "core:fmt"
import "core:image"
import "core:image/png"
import "core:math"
import "base:intrinsics"

Img :: struct {
    w, h:   int,
    rgb:    []u8, // w*h*3
}

png_load :: proc(path: string, allocator := context.allocator) -> (Img, string) {
    im, err := png.load_from_file(path, {.alpha_drop_if_present}, context.temp_allocator)
    if err != nil { return {}, fmt.tprintf("cannot read %s (%v)", path, err) }
    defer image.destroy(im, context.temp_allocator)
    if im.depth != 8 || im.channels < 3 { return {}, fmt.tprintf("%s: need 8-bit RGB (got %d ch, %d bit)", path, im.channels, im.depth) }
    out := Img{w = im.width, h = im.height, rgb = make([]u8, im.width * im.height * 3, allocator)}
    // core:image pixels: a bytes.Buffer through Odin dev-2026-10, [dynamic]u8 from dev-2026-12
    px: []u8
    when intrinsics.type_has_field(intrinsics.type_field_type(image.Image, "pixels"), "buf") {
        px = im.pixels.buf[:]
    } else {
        px = im.pixels[:]
    }
    for i in 0 ..< im.width * im.height {
        for c in 0 ..< 3 { out.rgb[i * 3 + c] = px[i * im.channels + c] }
    }
    return out, ""
}

Lum_Stats :: struct {
    mean, stddev: f64, // Rec. 709 luma, 0..255
    min, max:     f64,
    dark_frac:    f64, // pixels with luma < 8
    bright_frac:  f64, // pixels with luma > 247
    blank:        bool, // nearly uniform (stddev < 2): a black, white or unrendered frame
}

luma :: #force_inline proc(r, g, b: u8) -> f64 { return 0.2126 * f64(r) + 0.7152 * f64(g) + 0.0722 * f64(b) }

lum_stats :: proc(im: Img) -> Lum_Stats {
    n := im.w * im.h
    if n == 0 { return {blank = true} }
    s: Lum_Stats
    s.min, s.max = 255, 0
    sum, sum2: f64
    dark, bright: int
    for i in 0 ..< n {
        l := luma(im.rgb[i * 3], im.rgb[i * 3 + 1], im.rgb[i * 3 + 2])
        sum += l
        sum2 += l * l
        s.min = min(s.min, l)
        s.max = max(s.max, l)
        if l < 8 { dark += 1 }
        if l > 247 { bright += 1 }
    }
    s.mean = sum / f64(n)
    s.stddev = math.sqrt(max(sum2 / f64(n) - s.mean * s.mean, 0))
    s.dark_frac = f64(dark) / f64(n)
    s.bright_frac = f64(bright) / f64(n)
    s.blank = s.stddev < 2
    return s
}

Diff_Stats :: struct {
    same_size:     bool,
    mean_abs:      f64, // mean |a - b| over channels, 0..255
    changed_frac:  f64, // pixels whose max channel delta > threshold
    max_delta:     int,
}

image_diff :: proc(a, b: Img, threshold := 8) -> Diff_Stats {
    d: Diff_Stats
    if a.w != b.w || a.h != b.h { return d }
    d.same_size = true
    n := a.w * a.h
    if n == 0 { return d }
    sum: int
    changed: int
    for i in 0 ..< n {
        m := 0
        for c in 0 ..< 3 {
            x := abs(int(a.rgb[i * 3 + c]) - int(b.rgb[i * 3 + c]))
            sum += x
            m = max(m, x)
        }
        if m > threshold { changed += 1 }
        d.max_delta = max(d.max_delta, m)
    }
    d.mean_abs = f64(sum) / f64(n * 3)
    d.changed_frac = f64(changed) / f64(n)
    return d
}

Fade_Kind :: enum { In, Out }

// A fade in (out) passes when the mean luminance never drops (rises) by more
// than `slack` between frames and the total change is at least `min_span`.
fade_check :: proc(means: []f64, kind: Fade_Kind, slack := 1.0, min_span := 10.0) -> (ok: bool, why: string) {
    if len(means) < 2 { return false, "need at least two frames" }
    for i in 1 ..< len(means) {
        step := means[i] - means[i - 1]
        if kind == .In && step < -slack { return false, fmt.tprintf("frame %d gets darker by %.2f", i, -step) }
        if kind == .Out && step > slack { return false, fmt.tprintf("frame %d gets brighter by %.2f", i, step) }
    }
    span := means[len(means) - 1] - means[0]
    if kind == .Out { span = -span }
    if span < min_span { return false, fmt.tprintf("total change %.2f < %.2f", span, min_span) }
    return true, ""
}
