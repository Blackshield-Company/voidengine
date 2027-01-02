package voidengine

// 2D post: bloom and colour grade for the SDL 2D path, opt-in.
//
// The 3D renderers grade in a shader; the SDL renderer has no shaders (and the
// software renderer used for headless shots has no GPU at all), so the 2D post
// runs on the CPU at the game's internal resolution (e.g. 640x360):
//
//   post2d_begin   the frame is drawn into a target texture of the view size
//   post2d_end     read back once, then per pixel:
//                    bloom  bright-pass (smooth step around a threshold) at quarter
//                           resolution, box blurs at two radii (tight halo +
//                           wide glow, ~ gaussians), added back (screen blend)
//                           bilinear-upsampled, scaled by strength
//                    grade  a 64^3 LUT baked from the settings: sRGB -> linear,
//                           saturation, the look's R3D_Grade (r3d_grade_apply,
//                           the same model as the 3D composite), -> sRGB
//                    vignette per-pixel factor table (radial, smooth)
//                  then uploaded to a streaming texture and copied to the
//                  current target (the window, scaled by SDL's logical size)
//
// Draw the HUD after post2d_end so text is not bloomed or graded.
// Parameters come from the same look presets as 3D (post2d_from_look), so a
// game that picks neon_night or templar_dusk for 3D gets the matching 2D grade.
// Cost at 480x270: one read-back plus ~4 ms of CPU in a debug build, ~1 ms
// optimised; the LUT is baked once per grade (~60 ms debug, at the first frame).
// A neutral grade with bloom and vignette off is an exact pass-through.

import "core:math"
import SDL "vendor:sdl2"

Post2D_Settings :: struct {
    enabled:         bool,
    bloom_threshold: f32, // 0..1 display luminance where bloom starts (soft knee below)
    bloom_strength:  f32, // 0 = no bloom; ~0.3 subtle, ~1 strong
    bloom_knee:      f32, // width of the soft knee (0..1)
    saturation:      f32, // 1 = unchanged
    vignette:        f32, // 0 = none; darkening at the corners
    grade:           R3D_Grade,
}

POST2D_OFF :: Post2D_Settings{saturation = 1, grade = {gamma = {1, 1, 1}, gain = {1, 1, 1}, shadow_tint = {1, 1, 1}, highlight_tint = {1, 1, 1}}}

// Map a 3D look to 2D post settings. 2D art is display-referred (no exposure,
// no tonemap), so the HDR bloom threshold becomes a display threshold (1.0
// HDR -> 0.75, 1.6 -> 0.84) and the strength is scaled up to read the same on
// sprites (the 3D bloom also sees emissive HDR values a sprite cannot hold, and
// pixel art lights are thin: 1-2 px lines lose most of their energy at quarter
// resolution).
post2d_from_look :: proc "contextless" (look: R3D_Look) -> Post2D_Settings {
    s := POST2D_OFF
    s.enabled = true
    s.bloom_threshold = math.clamp(1 - 0.25 / max(look.bloom_threshold, 0.5), 0.5, 0.92)
    s.bloom_strength = math.clamp(look.bloom_strength * 6 + look.bloom_mix * 8, 0, 2.5)
    s.bloom_knee = 0.25
    s.saturation = look.saturation > 0 ? look.saturation : 1
    s.vignette = look.vignette
    s.grade = look.grade
    if s.grade.gain == {} { s.grade = r3d_grade_neutral() }
    return s
}

// Look by name through the registry (r3d_look_by_name); false if unknown.
post2d_from_look_name :: proc(name: string) -> (Post2D_Settings, bool) {
    look, ok := r3d_look_by_name(name)
    if !ok { return POST2D_OFF, false }
    return post2d_from_look(look), true
}

POST2D_LUT :: 64

Post2D :: struct {
    settings: Post2D_Settings,
    w, h:     int,
    target:   ^SDL.Texture, // render target (view size)
    out:      ^SDL.Texture, // streaming texture the processed frame is uploaded to
    ren:      ^SDL.Renderer,
    pixels:   []u8,         // ARGB8888 read-back (bytes b, g, r, a)
    // CPU state (also used directly by post2d_process)
    bw, bh:   int,
    bloom:    [][3]f32,     // quarter-resolution bloom
    tmp:      [][3]f32,
    tight:    [][3]f32,
    vig:      []u16,        // vignette factor * 256 per pixel (nil when off)
    vig_for:  f32,
    lut:      []u8,         // POST2D_LUT^3 * 3, nil when the grade is the identity
    lut_sat:  f32,          // what the LUT was baked for
    lut_grade: R3D_Grade,
    saved_target: ^SDL.Texture,
    active:   bool,
}

post2d_destroy :: proc(p: ^Post2D) {
    if p.target != nil { SDL.DestroyTexture(p.target) }
    if p.out != nil { SDL.DestroyTexture(p.out) }
    delete(p.pixels); delete(p.bloom); delete(p.tmp); delete(p.tight); delete(p.vig); delete(p.lut)
    p^ = {settings = p.settings}
}

post2d_grade_is_identity :: proc "contextless" (s: Post2D_Settings) -> bool {
    n := r3d_grade_neutral()
    return s.saturation == 1 && s.grade.lift == n.lift && s.grade.gamma == n.gamma && s.grade.gain == n.gain &&
        s.grade.shadow_tint == n.shadow_tint && s.grade.highlight_tint == n.highlight_tint
}

srgb_to_lin :: proc "contextless" (v: f32) -> f32 { return v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4) }
lin_to_srgb :: proc "contextless" (v: f32) -> f32 {
    c := math.clamp(v, 0, 1)
    return c <= 0.0031308 ? c * 12.92 : 1.055 * math.pow(c, 1 / 2.4) - 0.055
}

// The grade of one display colour (0..1 sRGB in and out): what the LUT holds.
post2d_grade_color :: proc "contextless" (s: Post2D_Settings, srgb: [3]f32) -> [3]f32 {
    c := [3]f32{srgb_to_lin(srgb.r), srgb_to_lin(srgb.g), srgb_to_lin(srgb.b)}
    lum := c.r * 0.2126 + c.g * 0.7152 + c.b * 0.0722
    c = lum + (c - lum) * s.saturation
    c = r3d_grade_apply(s.grade, {max(c.r, 0), max(c.g, 0), max(c.b, 0)})
    return {lin_to_srgb(c.r), lin_to_srgb(c.g), lin_to_srgb(c.b)}
}

post2d_prepare :: proc(p: ^Post2D, w, h: int) {
    s := p.settings
    if p.w != w || p.h != h || p.bloom == nil {
        delete(p.bloom); delete(p.tmp); delete(p.tight); delete(p.vig)
        p.w, p.h = w, h
        p.bw, p.bh = max((w + 3) / 4, 1), max((h + 3) / 4, 1)
        p.bloom = make([][3]f32, p.bw * p.bh)
        p.tmp = make([][3]f32, p.bw * p.bh)
        p.tight = make([][3]f32, p.bw * p.bh)
        p.vig = nil
    }
    if s.vignette > 0 && (p.vig == nil || p.vig_for != s.vignette) {
        if p.vig == nil { p.vig = make([]u16, w * h) }
        p.vig_for = s.vignette
        for y in 0 ..< h {
            for x in 0 ..< w {
                dx := (f32(x) + 0.5) / f32(w) * 2 - 1
                dy := (f32(y) + 0.5) / f32(h) * 2 - 1
                d := math.sqrt(dx * dx * 0.8 + dy * dy * 0.8) // 0 centre, ~1.26 corners
                t := math.clamp((d - 0.35) / 0.9, 0, 1)
                t = t * t * (3 - 2 * t)
                p.vig[y * w + x] = u16((1 - s.vignette * t) * 256)
            }
        }
    }
    if s.vignette <= 0 && p.vig != nil { delete(p.vig); p.vig = nil }
    identity := post2d_grade_is_identity(s)
    if identity {
        if p.lut != nil { delete(p.lut); p.lut = nil }
    } else if p.lut == nil || p.lut_sat != s.saturation || p.lut_grade != s.grade {
        N :: POST2D_LUT
        if p.lut == nil { p.lut = make([]u8, N * N * N * 3) }
        for b in 0 ..< N {
            for g in 0 ..< N {
                for r in 0 ..< N {
                    c := post2d_grade_color(s, {f32(r) / (N - 1), f32(g) / (N - 1), f32(b) / (N - 1)})
                    i := ((b * N + g) * N + r) * 3
                    p.lut[i + 0] = u8(math.clamp(c.r * 255 + 0.5, 0, 255))
                    p.lut[i + 1] = u8(math.clamp(c.g * 255 + 0.5, 0, 255))
                    p.lut[i + 2] = u8(math.clamp(c.b * 255 + 0.5, 0, 255))
                }
            }
        }
    }
    p.lut_sat, p.lut_grade = s.saturation, s.grade
}

// Box blur of the quarter-resolution bloom, horizontal then vertical.
post2d_blur :: proc(p: ^Post2D, R := 2) #no_bounds_check {
    inv := f32(1) / f32(2 * R + 1)
    w, h := p.bw, p.bh
    for y in 0 ..< h {
        for x in 0 ..< w {
            acc: [3]f32
            for k in -R ..= R { acc += p.bloom[y * w + math.clamp(x + k, 0, w - 1)] }
            p.tmp[y * w + x] = acc * inv
        }
    }
    for y in 0 ..< h {
        for x in 0 ..< w {
            acc: [3]f32
            for k in -R ..= R { acc += p.tmp[math.clamp(y + k, 0, h - 1) * w + x] }
            p.bloom[y * w + x] = acc * inv
        }
    }
}

// The whole CPU pass on an ARGB8888 buffer (bytes b, g, r, a per pixel),
// in place. Usable without a renderer (tests, offline images).
post2d_process :: proc(p: ^Post2D, px: []u8, w, h, pitch: int) #no_bounds_check {
    s := p.settings
    post2d_prepare(p, w, h)
    do_bloom := s.bloom_strength > 0
    if do_bloom {
        // bright weight by the brightest channel: smooth step from t - knee
        // to t + knee, so bright pixels bloom with their full colour
        t := s.bloom_threshold
        knee := max(s.bloom_knee, 1e-3)
        wt: [256]f32
        for v in 0 ..< 256 {
            k := math.clamp((f32(v) / 255 - t + knee) / (2 * knee), 0, 1)
            wt[v] = k * k * (3 - 2 * k) / (255 * 16)
        }
        for by in 0 ..< p.bh {
            for bx in 0 ..< p.bw {
                ar, ag, ab: f32
                n := 0
                for yy in by * 4 ..< min(by * 4 + 4, h) {
                    o := yy * pitch + bx * 4 * 4
                    for _ in bx * 4 ..< min(bx * 4 + 4, w) {
                        b, g, r := px[o], px[o + 1], px[o + 2]
                        k := wt[max(r, g, b)]
                        if k > 0 { ar += f32(r) * k; ag += f32(g) * k; ab += f32(b) * k }
                        n += 1
                        o += 4
                    }
                }
                sc := n == 16 ? 1 : 16 / f32(max(n, 1))
                p.bloom[by * p.bw + bx] = {ar * sc, ag * sc, ab * sc}
            }
        }
        // two radii: a tight halo (3x3 box) and a wide glow (three 5x5 boxes), averaged
        post2d_blur(p, 1)
        copy(p.tight, p.bloom)
        for _ in 0 ..< 3 { post2d_blur(p, 2) }
        for &b, i in p.bloom { b = (b + p.tight[i]) * 0.5 }
    }
    post2d_composite(p, px, w, h, pitch, do_bloom)
}

// Bloom add (screen blend), LUT and vignette per pixel. The bloom is
// upsampled bilinear: rows are blended once per output row, columns through
// per-frame tables, so the inner loop is a few multiply-adds per channel.
@(private="file")
post2d_composite :: proc(p: ^Post2D, px: []u8, w, h, pitch: int, do_bloom: bool) #no_bounds_check {
    N :: POST2D_LUT
    q: [256]int // 8-bit value -> LUT cell
    for v in 0 ..< 256 { q[v] = (v * (N - 1) + 127) / 255 }
    strength := p.settings.bloom_strength * 255
    row_b := make([][3]f32, p.bw, context.temp_allocator)
    xi := make([]i32, w, context.temp_allocator)
    xt := make([]f32, w, context.temp_allocator)
    if do_bloom {
        for x in 0 ..< w {
            fx := math.clamp((f32(x) + 0.5) / 4 - 0.5, 0, f32(p.bw - 1))
            xi[x] = i32(fx)
            xt[x] = fx - f32(int(fx))
        }
    }
    lut := p.lut
    vig := p.vig
    for y in 0 ..< h {
        row := y * pitch
        if do_bloom {
            fy := math.clamp((f32(y) + 0.5) / 4 - 0.5, 0, f32(p.bh - 1))
            y0 := int(fy); y1 := min(y0 + 1, p.bh - 1); ty := fy - f32(y0)
            for bx in 0 ..< p.bw {
                a, c := p.bloom[y0 * p.bw + bx], p.bloom[y1 * p.bw + bx]
                row_b[bx] = {(a.r + (c.r - a.r) * ty) * strength, (a.g + (c.g - a.g) * ty) * strength, (a.b + (c.b - a.b) * ty) * strength}
            }
        }
        for x in 0 ..< w {
            o := row + x * 4
            ir, ig, ib := px[o + 2], px[o + 1], px[o]
            if do_bloom {
                x0 := int(xi[x]); x1 := min(x0 + 1, p.bw - 1); tx := xt[x]
                a, c := row_b[x0], row_b[x1]
                r, g, b := f32(ir), f32(ig), f32(ib)
                // screen blend keeps whites from clipping hard
                r += (a.r + (c.r - a.r) * tx) * (1 - r * (1.0 / 255))
                g += (a.g + (c.g - a.g) * tx) * (1 - g * (1.0 / 255))
                b += (a.b + (c.b - a.b) * tx) * (1 - b * (1.0 / 255))
                ir = u8(min(r + 0.5, 255)); ig = u8(min(g + 0.5, 255)); ib = u8(min(b + 0.5, 255))
            }
            if lut != nil {
                li := ((q[ib] * N + q[ig]) * N + q[ir]) * 3
                ir, ig, ib = lut[li], lut[li + 1], lut[li + 2]
            }
            if vig != nil {
                v := u32(vig[y * w + x])
                ir = u8(u32(ir) * v >> 8); ig = u8(u32(ig) * v >> 8); ib = u8(u32(ib) * v >> 8)
            }
            px[o + 2], px[o + 1], px[o] = ir, ig, ib
        }
    }
}

// Start drawing the frame into the post target (w x h: the game's view size).
// Does nothing when the settings are not enabled; draw as usual either way.
post2d_begin :: proc(p: ^Post2D, ren: ^SDL.Renderer, w, h: int) {
    p.active = false
    if !p.settings.enabled || ren == nil { return }
    if p.ren != ren || p.target == nil || p.w != w || p.h != h {
        if p.target != nil { SDL.DestroyTexture(p.target); p.target = nil }
        if p.out != nil { SDL.DestroyTexture(p.out); p.out = nil }
        p.ren = ren
        p.target = SDL.CreateTexture(ren, .ARGB8888, .TARGET, i32(w), i32(h))
        p.out = SDL.CreateTexture(ren, .ARGB8888, .STREAMING, i32(w), i32(h))
        if p.target == nil || p.out == nil { return }
        delete(p.pixels)
        p.pixels = make([]u8, w * h * 4)
        p.w, p.h = 0, 0 // re-prepare CPU buffers
    }
    p.saved_target = SDL.GetRenderTarget(ren)
    if SDL.SetRenderTarget(ren, p.target) != 0 { return }
    p.active = true
}

// Process the frame drawn since post2d_begin and copy it to the previous
// target (the window). Returns false when post was off or failed (the frame
// was then drawn straight to the window).
post2d_end :: proc(p: ^Post2D, ren: ^SDL.Renderer) -> bool {
    if !p.active { return false }
    p.active = false
    w, h: i32
    SDL.QueryTexture(p.target, nil, nil, &w, &h)
    ok := SDL.RenderReadPixels(ren, nil, u32(SDL.PixelFormatEnum.ARGB8888), raw_data(p.pixels), w * 4) == 0
    SDL.SetRenderTarget(ren, p.saved_target)
    if !ok {
        SDL.RenderCopy(ren, p.target, nil, nil)
        return false
    }
    post2d_process(p, p.pixels, int(w), int(h), int(w) * 4)
    SDL.UpdateTexture(p.out, nil, raw_data(p.pixels), w * 4)
    SDL.SetTextureBlendMode(p.out, .NONE)
    SDL.RenderCopy(ren, p.out, nil, nil)
    return true
}
