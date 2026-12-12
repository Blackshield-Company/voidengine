package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

// Rendering roadmap Phase 1: physical camera, auto exposure, AgX, grade LUT
// (CPU side; the shaders mirror these procs).

@(test)
test_post_ev100_physical_camera :: proc(t: ^testing.T) {
    // f/16, 1/100 s, ISO 100: the "sunny 16" rule, EV100 about 14.6
    ev := engine.r3d_ev100_from_camera(16, 1.0 / 100, 100)
    testing.expectf(t, abs(ev - 14.64) < 0.05, "sunny 16 EV100 %v", ev)
    // doubling ISO lowers EV100 by one stop
    ev2 := engine.r3d_ev100_from_camera(16, 1.0 / 100, 200)
    testing.expect(t, abs(ev - ev2 - 1) < 1e-3)
    // one more stop of EV halves the exposure
    e1 := engine.r3d_exposure_from_ev100(10)
    e2 := engine.r3d_exposure_from_ev100(11)
    testing.expect(t, abs(e1 / e2 - 2) < 1e-3)
    // metering a luminance and exposing for it puts it at 1/9.6
    lum: f32 = 0.05
    k := lum * engine.r3d_exposure_from_ev100(engine.r3d_ev100_from_luminance(lum))
    testing.expectf(t, abs(k - 1.0 / 9.6) < 1e-4, "metered value maps to %v", k)
}

@(test)
test_post_auto_exposure_meter_and_adapt :: proc(t: ^testing.T) {
    a := engine.r3d_auto_exposure_resolved({enabled = true})
    testing.expect(t, a.key == 0.18 && a.speed_up > 0 && a.high_percent > a.low_percent)
    W :: engine.GL3D_AE_W
    H :: engine.GL3D_AE_H
    s: [W * H]f32
    // uniform scene at log2 lum -3: metered -3 (within a histogram bin)
    for &v in s { v = -3 }
    m := engine.r3d_ae_meter(s[:], W, H, a)
    testing.expectf(t, abs(m + 3) < 0.1, "uniform meter %v", m)
    // a bright sky in the top 30 % does not drag the meter: the low percentile
    // cut and the middle of the histogram stay with the ground
    for y in 0 ..< H { for x in 0 ..< W { s[y * W + x] = y >= H * 7 / 10 ? 4 : -3 } }
    m2 := engine.r3d_ae_meter(s[:], W, H, a)
    testing.expectf(t, m2 < 2.5 && m2 > -3.1, "sky meter %v", m2)
    // exposure: a darker scene gets more exposure, clamped by ev_min
    e_dark := engine.r3d_ae_exposure(-6, a)
    e_bright := engine.r3d_ae_exposure(-1, a)
    testing.expect(t, e_dark > e_bright)
    e_floor := engine.r3d_ae_exposure(-40, a)
    testing.expect(t, abs(e_floor - engine.r3d_ae_exposure(-60, a)) < 1e-6)
    // shade-to-sun pan: a 4-stop step adapts within 0.2 stop in about a second
    cur: f32 = -6
    for _ in 0 ..< 60 { cur = engine.r3d_ae_adapt(cur, -2, 1.0 / 60, a) }
    testing.expectf(t, abs(cur + 2) < 0.2, "after 1 s %v", cur)
    // ... and it is not instant
    one := engine.r3d_ae_adapt(-6, -2, 1.0 / 60, a)
    testing.expect(t, one < -5.5)
}

@(test)
test_post_agx_curve :: proc(t: ^testing.T) {
    black := engine.r3d_agx({0, 0, 0})
    testing.expect(t, max(black.r, black.g, black.b) < 0.01)
    // monotonic in exposure, and it never clips: a sun 1000x brighter than
    // middle grey stays below 1 and keeps the brighter ordering
    prev: f32 = -1
    for e in ([]f32{0.01, 0.05, 0.18, 0.5, 1, 4, 16, 100}) {
        v := engine.r3d_agx({e, e, e})
        testing.expectf(t, v.g > prev, "AgX not monotonic at %v", e)
        testing.expect(t, v.g <= 1.0)
        prev = v.g
    }
    // middle grey lands in the display mid-tones
    mid := engine.r3d_agx({0.18, 0.18, 0.18})
    testing.expectf(t, mid.g > 0.1 && mid.g < 0.35, "AgX grey %v", mid)
    // saturated highlights desaturate toward white (the AgX "notorious six" fix)
    hot := engine.r3d_agx({40, 4, 0.4})
    testing.expectf(t, hot.b / hot.r > 0.5 && hot.r < 1.05, "hot %v", hot) // input ratio 0.01
    // the punchy look adds contrast: darker darks than the base curve
    d0 := engine.r3d_agx({0.03, 0.03, 0.03})
    d1 := engine.r3d_agx({0.03, 0.03, 0.03}, true)
    testing.expect(t, d1.g < d0.g)
}

@(test)
test_post_grade_lut_matches_oracle :: proc(t: ^testing.T) {
    N :: engine.GL3D_LUT_SIZE
    for g in ([]engine.R3D_Grade{engine.r3d_grade_neutral(), engine.r3d_look_templar_dusk().grade}) {
        sat: f32 = 0.94
        lut := engine.r3d_grade_lut_build(g, sat, N, context.temp_allocator)
        testing.expect(t, len(lut) == N * N * N * 3)
        worst: f32 = 0
        // grid points exact; between them within a few 8-bit steps
        for c in ([][3]f32{{0, 0, 0}, {1, 1, 1}, {0.18, 0.18, 0.18}, {0.9, 0.2, 0.05}, {0.02, 0.05, 0.4}, {0.5, 0.45, 0.3}, {0.003, 0.002, 0.001}}) {
            want := engine.r3d_grade_full(g, sat, c)
            got := engine.r3d_grade_lut_sample(lut, N, c)
            for k in 0 ..< 3 {
                // compare in display encoding (what reaches the screen)
                e := abs(math.pow(max(got[k], 0), 1 / 2.2) - math.pow(max(want[k], 0), 1 / 2.2))
                worst = max(worst, e)
            }
        }
        testing.expectf(t, worst < 3.0 / 255, "LUT error %v (> 3/255)", worst)
    }
}

@(private="file")
hdr_file :: proc(w, h: int, px: proc(x, y: int) -> [3]f32, rle: bool) -> []u8 {
    out := make([dynamic]u8, context.temp_allocator)
    hdr := "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n"
    append(&out, ..transmute([]u8)hdr)
    res := "-Y "
    append(&out, ..transmute([]u8)res)
    itoa :: proc(out: ^[dynamic]u8, v: int) {
        buf: [16]u8; n := 0; x := v
        for { buf[n] = u8('0' + x % 10); n += 1; x /= 10; if x == 0 { break } }
        for i := n - 1; i >= 0; i -= 1 { append(out, buf[i]) }
    }
    itoa(&out, h); append(&out, ' ', '+', 'X', ' '); itoa(&out, w); append(&out, '\n')
    for y in 0 ..< h {
        if rle {
            append(&out, 2, 2, u8(w >> 8), u8(w & 0xff))
            for c in 0 ..< 4 {
                // one literal run of the whole channel (w <= 128)
                append(&out, u8(w))
                for x in 0 ..< w { append(&out, engine.r3d_rgbe_encode(px(x, y))[c]) }
            }
        } else {
            for x in 0 ..< w { e := engine.r3d_rgbe_encode(px(x, y)); append(&out, e[0], e[1], e[2], e[3]) }
        }
    }
    return out[:]
}

@(test)
test_hdr_decode_flat_and_rle :: proc(t: ^testing.T) {
    px :: proc(x, y: int) -> [3]f32 { return {f32(x) * 0.5 + 0.01, f32(y) * 3, 100 * f32(x + y)} }
    for rle in ([]bool{false, true}) {
        data := hdr_file(16, 4, px, rle)
        img, ok := engine.r3d_hdr_decode(data)
        testing.expect(t, ok)
        defer engine.r3d_hdr_destroy(&img)
        testing.expect(t, img.width == 16 && img.height == 4)
        worst: f32 = 0
        for y in 0 ..< 4 {
            for x in 0 ..< 16 {
                want := px(x, y)
                i := (y * 16 + x) * 3
                m := max(want[0], want[1], want[2])
                for k in 0 ..< 3 { worst = max(worst, abs(img.pixels[i + k] - want[k]) / max(m, 1e-3)) }
            }
        }
        testing.expectf(t, worst < 0.01, "RGBE round trip error %v (rle %v)", worst, rle)
    }
    _, bad := engine.r3d_hdr_decode(transmute([]u8)string("P6\n1 1\n255\n"))
    testing.expect(t, !bad)
}

@(test)
test_sh9_irradiance :: proc(t: ^testing.T) {
    W :: 64
    H :: 32
    img := engine.R3D_Hdr_Image{width = W, height = H, pixels = make([]f32, W * H * 3, context.temp_allocator)}
    // constant white sky: E / pi = 1 for every normal
    for &p in img.pixels { p = 1 }
    sh := engine.r3d_sh9_from_equirect(&img, 0, 1)
    for n in ([][3]f32{{0, 1, 0}, {0, -1, 0}, {1, 0, 0}, {0, 0, -1}}) {
        e := engine.r3d_sh9_eval(sh, n)
        testing.expectf(t, abs(e.g - 1) < 0.02, "constant env %v at %v", e, n)
    }
    // upper hemisphere bright, lower dark: up sees ~1, down ~0, horizon ~0.5
    for y in 0 ..< H {
        for x in 0 ..< W {
            v: f32 = y < H / 2 ? 1 : 0
            i := (y * W + x) * 3
            img.pixels[i], img.pixels[i + 1], img.pixels[i + 2] = v, v, v
        }
    }
    sh = engine.r3d_sh9_from_equirect(&img, 0, 1)
    up := engine.r3d_sh9_eval(sh, {0, 1, 0}).g
    dn := engine.r3d_sh9_eval(sh, {0, -1, 0}).g
    hz := engine.r3d_sh9_eval(sh, {1, 0, 0}).g
    testing.expectf(t, up > 0.9 && dn < 0.1 && abs(hz - 0.5) < 0.05, "hemisphere up %v down %v horizon %v", up, dn, hz)
    // equirect mapping round trip and the yaw used to align the HDRI sun
    for d in ([][3]f32{{0, 1, 0}, {0.6, 0.0, -0.8}, {-0.3, 0.5, 0.81}}) {
        dn := d / math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z)
        uv := engine.r3d_equirect_uv(dn)
        back := engine.r3d_equirect_dir(uv.x, uv.y)
        testing.expect(t, abs(back.x - dn.x) + abs(back.y - dn.y) + abs(back.z - dn.z) < 1e-3)
    }
    a := engine.r3d_ibl_rotate({1, 0, 0}, math.PI / 2)
    testing.expect(t, abs(a.z - 1) < 1e-5 && abs(a.x) < 1e-5)
}

@(test)
test_cluster_slices_and_index :: proc(t: ^testing.T) {
    near, far: f32 = 0.2, 300
    prev: f32 = near
    for k in 0 ..< engine.GL3D_CLUSTER_Z {
        z0, z1 := engine.r3d_cluster_slice(k, near, far)
        testing.expect(t, abs(z0 - prev) < 1e-3 * prev && z1 > z0)
        // a depth inside slice k maps back to slice k
        idx, ok := engine.r3d_cluster_index((z0 + z1) * 0.5, 10, 10, 1920, 1080, near, far)
        testing.expect(t, ok && idx / (engine.GL3D_CLUSTER_X * engine.GL3D_CLUSTER_Y) == k)
        prev = z1
    }
    testing.expect(t, abs(prev - far) < 0.01)
    // screen corners land in the corner tiles
    i0, _ := engine.r3d_cluster_index(10, 0, 0, 1920, 1080, near, far)
    i1, _ := engine.r3d_cluster_index(10, 1919, 1079, 1920, 1080, near, far)
    testing.expect(t, i0 % engine.GL3D_CLUSTER_X == 0 && i1 % engine.GL3D_CLUSTER_X == engine.GL3D_CLUSTER_X - 1)
    _, out := engine.r3d_cluster_index(400, 0, 0, 1920, 1080, near, far)
    testing.expect(t, !out)
    // the night look exists and is darker than dusk
    n, okn := engine.r3d_look_by_name("templar_night")
    testing.expect(t, okn && n.sun_color.r < engine.r3d_look_templar_dusk().sun_color.r * 0.1)
}

@(test)
test_point_shadow_face_depth_matches_shader :: proc(t: ^testing.T) {
    // the lighting shader rebuilds the cube face depth from the major axis:
    // d = ((f+n)/(f-n) - 2fn/((f-n) z)) * 0.5 + 0.5; it must equal what the
    // face projection wrote for the same point
    pos := [3]f32{10, 2, -5}
    radius: f32 = 16
    n := engine.GL3D_POINT_SHADOW_NEAR
    f := radius
    pts := [][3]f32{{3, 0.5, -1}, {-2, 0.3, 0.4}, {0.2, 4, 1}, {0.1, -1.5, 0.3}, {1, 0.5, 6}, {-0.4, 1, -9}}
    for v, face in pts {
        a := [3]f32{abs(v.x), abs(v.y), abs(v.z)}
        z := max(a.x, a.y, a.z)
        want := ((f + n) / (f - n) - (2 * f * n) / ((f - n) * z)) * 0.5 + 0.5
        vp := engine.r3d_point_shadow_face_vp(pos, radius, face)
        c := vp * [4]f32{pos.x + v.x, pos.y + v.y, pos.z + v.z, 1}
        got := (c.z / c.w) * 0.5 + 0.5
        testing.expectf(t, abs(got - want) < 1e-4, "face %d depth %v want %v", face, got, want)
        // and the point is inside that face's frustum
        testing.expect(t, abs(c.x / c.w) <= 1 && abs(c.y / c.w) <= 1)
    }
}

// Phase 3a: froxel depth slices are exponential from 0.5 m to 150 m and the
// two mirrors invert each other.
@(test)
test_froxel_slices_roundtrip :: proc(t: ^testing.T) {
    testing.expectf(t, abs(engine.r3d_froxel_slice_depth(0) - engine.GL3D_FROXEL_NEAR) < 1e-4, "slice 0 %v", engine.r3d_froxel_slice_depth(0))
    testing.expectf(t, abs(engine.r3d_froxel_slice_depth(f32(engine.GL3D_FROXEL_Z)) - engine.GL3D_FROXEL_FAR) < 1e-2, "last slice %v", engine.r3d_froxel_slice_depth(f32(engine.GL3D_FROXEL_Z)))
    prev := f32(0)
    for s in 0 ..= engine.GL3D_FROXEL_Z {
        z := engine.r3d_froxel_slice_depth(f32(s))
        testing.expect(t, z > prev)
        prev = z
        back := engine.r3d_froxel_depth_slice(z)
        testing.expectf(t, abs(back - f32(s)) < 1e-3, "slice %d -> %v -> %v", s, z, back)
    }
}

// The previous-frame joint block of the motion pass must not share the Env
// block's binding: the volumetric passes read Env after the motion pass.
@(test)
test_motion_prev_binding_distinct_from_env :: proc(t: ^testing.T) {
    testing.expect(t, engine.GL3D_MOTION_PREV_BINDING != engine.GL3D_ENV_BINDING)
    testing.expect(t, engine.GL3D_MOTION_PREV_BINDING != 0 && engine.GL3D_MOTION_PREV_BINDING != 1)
}

// Phase 3b: Hillaire atmosphere. The transmittance LUT parametrisation must
// invert, and the zenith transmittance at sea level must match the closed-form
// optical depth of the exponential layers (Rayleigh 8 km, Mie 1.2 km, ozone tent).
@(test)
test_atmo_transmittance_lut_and_zenith :: proc(t: ^testing.T) {
    for v in ([]f32{0.05, 0.3, 0.7, 0.95}) {
        for u in ([]f32{0.02, 0.25, 0.5, 0.9}) {
            r, mu := engine.r3d_atmo_trans_params({u, v})
            uv := engine.r3d_atmo_trans_uv(r, mu)
            testing.expectf(t, abs(uv.x - u) < 2e-3 && abs(uv.y - v) < 2e-3, "uv %v,%v -> r %v mu %v -> %v", u, v, r, mu, uv)
        }
    }
    tr := engine.r3d_atmo_transmittance(0, 1)
    ray := engine.R3D_ATMO_RAYLEIGH
    oz := engine.R3D_ATMO_OZONE
    for k in 0 ..< 3 {
        // integral of exp(-h/H) over 0..100 km is about H; the tent integrates to 15 km
        od := ray[k] * 8 + engine.R3D_ATMO_MIE_EXT * 1.2 + oz[k] * 15
        want := math.exp(-od)
        testing.expectf(t, abs(tr[k] - want) < 0.01, "zenith channel %d: %v want %v", k, tr[k], want)
    }
    // blue is extinguished most, and a grazing ray far more than the zenith
    testing.expect(t, tr[2] < tr[1] && tr[1] < tr[0])
    graze := engine.r3d_atmo_transmittance(0, 0.02)
    testing.expect(t, graze[2] < tr[2] * 0.5)
}

// Phase 3c: the cloud noise and weather map tile seamlessly (the GPU samples
// them with REPEAT) and stay in 0..1.
@(test)
test_cloud_noise_tiles :: proc(t: ^testing.T) {
    N :: 32
    for k in 0 ..< 6 {
        a, b := k * 5 % N, k * 11 % N
        p0 := engine.r3d_cloud_noise_texel(0, a, b, N)
        p1 := engine.r3d_cloud_noise_texel(N, a, b, N)
        testing.expectf(t, abs(p0.x - p1.x) < 1e-4 && abs(p0.y - p1.y) < 1e-4, "x wrap %v %v", p0, p1)
        q0 := engine.r3d_cloud_noise_texel(a, b, 0, N)
        q1 := engine.r3d_cloud_noise_texel(a, b, N, N)
        testing.expectf(t, abs(q0.x - q1.x) < 1e-4 && abs(q0.y - q1.y) < 1e-4, "z wrap %v %v", q0, q1)
        testing.expect(t, p0.x >= 0 && p0.x <= 1 && p0.y >= 0 && p0.y <= 1)
        w0 := engine.r3d_cloud_weather_texel(a, 0, 64)
        w1 := engine.r3d_cloud_weather_texel(a, 64, 64)
        testing.expectf(t, abs(w0 - w1) < 1e-4, "weather wrap %v %v", w0, w1)
    }
}

// Phase 4a: of the medieval and reference looks only rain has screen-space
// reflections and wet surfaces (the trace is paid only where it shows;
// neon_night is wet too).
@(test)
test_rain_look_wet_and_reflective :: proc(t: ^testing.T) {
    rain, ok := engine.r3d_look_by_name("templar_rain")
    testing.expect(t, ok)
    testing.expect(t, rain.env.ssr > 0 && rain.env.wetness > 0 && rain.env.cloud_coverage > 0.7)
    for name in ([]string{"templar_dusk", "clear_day", "templar_night"}) {
        l, _ := engine.r3d_look_by_name(name)
        testing.expectf(t, l.env.ssr == 0 && l.env.wetness == 0, "%s ssr %v wet %v", name, l.env.ssr, l.env.wetness)
    }
}

// Phase 4b: the epic tier is high plus screen-space GI; high stays GI-free
// (the 5 % rule on the high bench).
@(test)
test_epic_tier_adds_ssgi :: proc(t: ^testing.T) {
    q, ok := engine.r3d_quality_from_name("epic")
    testing.expect(t, ok && q == .Epic)
    hi := engine.r3d_quality_settings(.High)
    ep := engine.r3d_quality_settings(.Epic)
    testing.expect(t, ep.ssgi && !hi.ssgi)
    testing.expect(t, ep.taa && ep.shadow_res == hi.shadow_res && ep.ssao_samples == hi.ssao_samples)
}

// Phase 5a: thin-lens circle of confusion and the fov -> focal length mapping.
@(test)
test_cine_thin_lens :: proc(t: ^testing.T) {
    // in focus: no blur
    testing.expect(t, engine.r3d_coc_mm(5, 5, 50, 2) < 1e-5)
    // 50 mm f/2 focused at 5 m, object at infinity: A f / (s - f) = 25 * 50 / 4950 mm
    far := engine.r3d_coc_mm(1e6, 5, 50, 2)
    testing.expectf(t, abs(far - 25.0 * 50 / 4950) < 1e-3, "far coc %v", far)
    // two stops down (f/4) halves the aperture diameter and the blur
    testing.expect(t, abs(engine.r3d_coc_mm(1e6, 5, 50, 4) - far * 0.5) < 1e-4)
    // a 24 mm sensor height behind a 50 mm lens sees 2 atan(12 / 50)
    fov := 2 * math.atan(f32(12.0 / 50.0))
    testing.expectf(t, abs(engine.r3d_focal_from_fov(fov) - 50) < 1e-3, "focal %v", engine.r3d_focal_from_fov(fov))
}

// Phase 5b: the upscaling modes are the FSR 1 render scales, best first.
@(test)
test_upscale_modes :: proc(t: ^testing.T) {
    testing.expect(t, abs(engine.R3D_UPSCALE_QUALITY - 1.0 / 1.5) < 1e-6)
    testing.expect(t, abs(engine.R3D_UPSCALE_BALANCED - 1.0 / 1.7) < 1e-6)
    testing.expect(t, engine.R3D_UPSCALE_PERFORMANCE == 0.5)
    testing.expect(t, engine.R3D_UPSCALE_QUALITY > engine.R3D_UPSCALE_BALANCED && engine.R3D_UPSCALE_BALANCED > engine.R3D_UPSCALE_PERFORMANCE)
}

// Phase 7a: the Charlie sheen distribution is normalised (its projected
// integral over the hemisphere of half vectors is 1) at any roughness.
@(test)
test_charlie_sheen_normalised :: proc(t: ^testing.T) {
    for r in ([]f32{0.3, 0.5, 0.8, 1.0}) {
        sum := f64(0)
        N :: 2000
        for i in 0 ..< N {
            th := (f64(i) + 0.5) / N * math.PI * 0.5
            nh := f32(math.cos(th))
            // dw = 2 pi sin(th) dth
            sum += f64(engine.r3d_charlie_d(r, nh)) * f64(nh) * 2 * math.PI * math.sin(th) * (math.PI * 0.5 / N)
        }
        testing.expectf(t, abs(sum - 1) < 0.02, "roughness %v: integral %v", r, sum)
    }
}

// Phase 7c: a decal box maps its centre to the origin, its local axes (after
// the yaw) to the unit cube faces, and every kind darkens (multiplies by < 1).
@(test)
test_decal_box :: proc(t: ^testing.T) {
    d := engine.R3D_Decal{center = {10, 2, -5}, half = {2, 1, 3}, yaw = 0.7}
    m := engine.r3d_decal_to_local(d)
    c, s := math.cos(f32(0.7)), math.sin(f32(0.7))
    near :: proc(a: [4]f32, b: [3]f32) -> bool { return abs(a.x - b.x) < 1e-4 && abs(a.y - b.y) < 1e-4 && abs(a.z - b.z) < 1e-4 }
    testing.expect(t, near(m * [4]f32{10, 2, -5, 1}, {0, 0, 0}))
    testing.expect(t, near(m * [4]f32{10 + 2 * c, 2, -5 - 2 * s, 1}, {1, 0, 0}))
    testing.expect(t, near(m * [4]f32{10, 3, -5, 1}, {0, 1, 0}))
    testing.expect(t, near(m * [4]f32{10 + 3 * s, 2, -5 + 3 * c, 1}, {0, 0, 1}))
    for k in engine.R3D_Decal_Kind {
        tint := engine.r3d_decal_tint(k)
        testing.expectf(t, tint.x < 1 && tint.y < 1 && tint.z < 1 && tint.x > 0, "kind %v tint %v", k, tint)
    }
}

// Phase 7d: anisotropic GGX matches the isotropic lobe at equal alphas and
// stays normalised (projected integral over the hemisphere of half vectors 1)
// when stretched.
@(test)
test_ggx_aniso :: proc(t: ^testing.T) {
    a := f32(0.3)
    for nh in ([]f32{1, 0.95, 0.8}) {
        s := math.sqrt(1 - nh * nh)
        a2 := a * a
        dd := nh * nh * (a2 - 1) + 1
        iso := a2 / (math.PI * dd * dd)
        an := engine.r3d_ggx_aniso_d(s, 0, nh, a, a)
        testing.expectf(t, abs(an - iso) / iso < 1e-3, "nh %v: %v vs %v", nh, an, iso)
    }
    for pair in ([][2]f32{{0.2, 0.05}, {0.4, 0.1}}) {
        sum := f64(0)
        NT :: 400
        NP :: 200
        for i in 0 ..< NT {
            th := (f64(i) + 0.5) / NT * math.PI * 0.5
            for j in 0 ..< NP {
                ph := (f64(j) + 0.5) / NP * math.PI * 2
                h := [3]f64{math.sin(th) * math.cos(ph), math.sin(th) * math.sin(ph), math.cos(th)}
                dw := math.sin(th) * (math.PI * 0.5 / NT) * (math.PI * 2 / NP)
                sum += f64(engine.r3d_ggx_aniso_d(f32(h.x), f32(h.y), f32(h.z), pair.x, pair.y)) * h.z * dw
            }
        }
        testing.expectf(t, abs(sum - 1) < 0.03, "alphas %v: integral %v", pair, sum)
    }
}

// Phase 5d: the temporal-upscaling jitter takes more Halton phases; with 8 it
// is the TAA sequence, and the phases stay within half a pixel and distinct.
@(test)
test_taa_jitter_phases :: proc(t: ^testing.T) {
    for i in 0 ..< 16 { testing.expect_value(t, engine.r3d_taa_jitter_phases(i, 1280, 720, 8), engine.r3d_taa_jitter(i, 1280, 720)) }
    seen: [dynamic][2]f32
    defer delete(seen)
    for i in 0 ..< 18 {
        j := engine.r3d_taa_jitter_phases(i, 100, 100, 18)
        testing.expect(t, abs(j.x) <= 0.01 && abs(j.y) <= 0.01) // half a pixel = 0.5 * 2 / 100 in NDC
        for s in seen { testing.expect(t, s != j) }
        append(&seen, j)
    }
    testing.expect_value(t, engine.r3d_taa_jitter_phases(18, 100, 100, 18), engine.r3d_taa_jitter_phases(0, 100, 100, 18))
}
