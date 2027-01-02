package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

// Brute-force reference: the first parameter where the ray reaches the depth
// buffer (full resolution), stepping a tenth of a texel.
@(private="file")
brute_trace :: proc(depth: []f32, w, h: i32, s0, s1: [3]f32, t0, tmax: f32) -> (f32, bool) {
    d := s1 - s0
    px := math.sqrt((d.x * f32(w)) * (d.x * f32(w)) + (d.y * f32(h)) * (d.y * f32(h)))
    dt := 0.1 / px
    for t := t0; t <= tmax; t += dt {
        q := s0 + d * t
        x := min(max(i32(q.x * f32(w)), 0), w - 1)
        y := min(max(i32(q.y * f32(h)), 0), h - 1)
        if q.z >= depth[y * w + x] { return t, true }
    }
    return tmax, false
}

// A floor receding up the screen with a box standing on it.
@(private="file")
scene_depth :: proc(w, h: i32) -> []f32 {
    depth := make([]f32, int(w * h))
    for y in 0 ..< h {
        for x in 0 ..< w {
            z := 0.6 + 0.35 * f32(y) / f32(h) // floor
            if x >= 60 && x < 80 && y >= 20 && y < 50 { z = 0.55 } // box face
            depth[y * w + x] = z
        }
    }
    return depth
}

// The hierarchical march finds the same hit as a fine linear march (within
// a few full-resolution texels), for rays
// along the floor, into the box and off into the sky.
@(test)
test_hiz_trace_matches_linear :: proc(t: ^testing.T) {
    W, H :: i32(128), i32(96)
    depth := scene_depth(W, H)
    defer delete(depth)
    p := engine.r3d_hiz_min_build(depth, W, H)
    defer engine.r3d_hiz_min_destroy(&p)
    testing.expect(t, p.size == [2]i32{64, 48} && p.levels == 7)
    rays := [?][2][3]f32{
        {{0.1, 0.1, 0.55}, {0.9, 0.3, 0.62}},  // grazing the floor toward the box
        {{0.2, 0.3, 0.5}, {0.7, 0.35, 0.56}},  // into the box face
        {{0.3, 0.05, 0.5}, {0.35, 0.95, 0.9}}, // up the screen over the floor
        {{0.1, 0.5, 0.2}, {0.9, 0.6, 0.25}},   // well in front of everything: no hit
    }
    for ray in rays {
        s0, s1 := ray[0], ray[1]
        d := s1 - s0
        px := math.sqrt((d.x * f32(W)) * (d.x * f32(W)) + (d.y * f32(H)) * (d.y * f32(H)))
        th, hh, iters := engine.r3d_hiz_trace(&p, s0, s1, 0, 1)
        tb, hb := brute_trace(depth, W, H, s0, s1, 0, 1)
        testing.expectf(t, hh == hb, "hit %v vs linear %v (ray %v)", hh, hb, ray)
        if hh && hb {
            // within the one-texel refinement step of the fine march
            testing.expectf(t, abs(tb - th) * px < 3.0, "t %f vs linear %f (ray %v)", th, tb, ray)
        }
        testing.expect(t, iters < engine.R3D_HIZ_TRACE_ITERS)
    }
}

// An empty screen (all sky) is crossed in a handful of steps: the march
// climbs the pyramid instead of visiting every texel.
@(test)
test_hiz_trace_skips_empty :: proc(t: ^testing.T) {
    W, H :: i32(256), i32(256)
    depth := make([]f32, int(W * H))
    defer delete(depth)
    for &z in depth { z = 1 }
    p := engine.r3d_hiz_min_build(depth, W, H)
    defer engine.r3d_hiz_min_destroy(&p)
    _, hit, iters := engine.r3d_hiz_trace(&p, {0.01, 0.02, 0.3}, {0.99, 0.97, 0.9}, 0, 1)
    testing.expect(t, !hit)
    testing.expectf(t, iters <= 20, "iterations %d", iters)
}
