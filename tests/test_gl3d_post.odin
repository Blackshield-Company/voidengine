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
