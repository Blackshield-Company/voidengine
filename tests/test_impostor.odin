package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

// Crossed impostor quads: one quad per view, spanning the model's height and
// widest horizontal extent, each mapped to its own atlas tile, normals unit
// length and leaning outward/upward from the axis.
@(test)
test_impostor_quads :: proc(t: ^testing.T) {
    bmin := [3]f32{-1, 0, -2}
    bmax := [3]f32{3, 8, 2}
    verts, idx := engine.r3d_impostor_quads(bmin, bmax, 3, context.temp_allocator)
    testing.expect_value(t, len(verts), 12)
    testing.expect_value(t, len(idx), 18)
    for i in idx { testing.expect(t, int(i) < len(verts)) }
    c := (bmin + bmax) * 0.5
    for v in verts {
        testing.expect(t, v.pos.y >= bmin.y - 1e-4 && v.pos.y <= bmax.y + 1e-4)
        // every corner sits half the widest extent (2 m) from the axis
        r := linalg.length([2]f32{v.pos.x - c.x, v.pos.z - c.z})
        testing.expect(t, math.abs(r - 2) < 1e-4)
        testing.expect(t, math.abs(linalg.length(v.normal) - 1) < 1e-4)
        testing.expect(t, v.uv.x >= 0 && v.uv.x <= 1 && v.uv.y >= 0 && v.uv.y <= 1)
    }
    // quad k uses tile k: u in [k/3, (k+1)/3]
    for k in 0 ..< 3 {
        for j in 0 ..< 4 {
            u := verts[k * 4 + j].uv.x
            testing.expect(t, u >= f32(k) / 3 - 1e-5 && u <= f32(k + 1) / 3 + 1e-5)
        }
    }
    // the planes are spread evenly over 180 degrees (view 0 vs view 1: 60 deg)
    d0 := linalg.normalize(verts[1].pos - verts[0].pos)
    d1 := linalg.normalize(verts[5].pos - verts[4].pos)
    testing.expect(t, math.abs(linalg.dot(d0, d1) - math.cos(f32(math.PI) / 3)) < 1e-4)
    // top corners carry v = 0 (the atlas' top row), bottom corners v = 1
    testing.expect(t, verts[2].uv.y == 0 && verts[0].uv.y == 1)
}

// Dilation spreads colour into transparent texels without touching alpha or
// the opaque texels.
@(test)
test_impostor_dilate :: proc(t: ^testing.T) {
    W, H :: 5, 1
    px := make([]u8, W * H * 4, context.temp_allocator)
    px[2 * 4 + 0], px[2 * 4 + 1], px[2 * 4 + 2], px[2 * 4 + 3] = 200, 100, 50, 255
    engine.r3d_impostor_dilate(px, W, H, 2)
    for x in 0 ..< W {
        o := x * 4
        testing.expect_value(t, px[o], 200)
        testing.expect_value(t, px[o + 1], 100)
        testing.expect_value(t, px[o + 3], x == 2 ? 255 : 0)
    }
}

// Phase 8c: hemi-octahedral mapping round-trips upper-hemisphere directions;
// the atlas corners are horizon views and its centre looks straight down.
@(test)
test_hemioct :: proc(t: ^testing.T) {
    for d0 in ([][3]f32{{0, 1, 0}, {1, 0, 0}, {0, 0, -1}, {0.3, 0.8, -0.5}, {-0.7, 0.1, 0.7}}) {
        d := linalg.normalize(d0)
        e := engine.r3d_hemioct_encode(d)
        testing.expect(t, abs(e.x) <= 1 + 1e-5 && abs(e.y) <= 1 + 1e-5)
        back := engine.r3d_hemioct_decode(e)
        testing.expectf(t, linalg.length(back - d) < 1e-4, "%v -> %v -> %v", d, e, back)
    }
    for c in ([][2]int{{0, 0}, {7, 0}, {0, 7}, {7, 7}}) {
        testing.expect(t, abs(engine.r3d_octimp_frame_dir(c.x, c.y, 8).y) < 1e-4)
    }
    mid := engine.r3d_hemioct_decode({0, 0})
    testing.expect(t, mid.y > 0.9999)
    // the billboard / bake basis is orthonormal, also looking straight down
    for d in ([][3]f32{{0, 1, 0}, {1, 0, 0}, linalg.normalize([3]f32{0.2, 0.7, 0.4})}) {
        r, u := engine.r3d_octimp_basis(d)
        testing.expect(t, abs(linalg.dot(r, u)) < 1e-4 && abs(linalg.dot(r, d)) < 1e-4 && abs(linalg.length(r) - 1) < 1e-4)
    }
}

// Phase 8d: at an exact frame the virtual-plane projection reproduces the
// billboard uv. Centre depth is neutral, near depth follows the frame ray,
// and every corrected coordinate remains inside its atlas tile.
@(test)
test_octimp_parallax :: proc(t: ^testing.T) {
    pivot := [3]f32{0, 0, 20}
    dir := [3]f32{0, 0, 1}
    right, up := engine.r3d_octimp_basis(dir)
    radius := f32(5)
    for corner in ([][2]f32{{0, 0}, {1, 0}, {0, 1}, {1, 1}}) {
        q := corner * 2 - 1
        projected := (right * q.x + up * q.y) * radius
        uv, ray := engine.r3d_octimp_frame_projection(pivot, pivot - projected, dir, radius)
        testing.expectf(t, linalg.length(uv - corner) < 1e-4, "corner %v projected to %v", corner, uv)
        clamped_uv := [2]f32{min(max(uv.x, 0.002), 0.998), min(max(uv.y, 0.002), 0.998)}
        neutral := engine.r3d_octimp_parallax_uv(uv, ray, 0.5, 1)
        testing.expect(t, linalg.length(neutral - clamped_uv) < 1e-5)
        shifted := engine.r3d_octimp_parallax_uv(uv, ray, 0.25, 1)
        raw := uv + ray * 0.25
        expected := [2]f32{min(max(raw.x, 0.002), 0.998), min(max(raw.y, 0.002), 0.998)}
        testing.expect(t, linalg.length(shifted - expected) < 1e-5)
        unchanged := engine.r3d_octimp_parallax_uv(uv, ray, 0.25, 0)
        testing.expect(t, linalg.length(unchanged - clamped_uv) < 1e-5)
    }
    clamped := engine.r3d_octimp_parallax_uv({0.999, 0.001}, {1, -1}, 0, 1)
    testing.expect(t, clamped.x == 0.998 && clamped.y == 0.002)
    tiled := engine.r3d_octimp_parallax_uv_tile({0, 1}, {0, 0}, 0.5, 1, 160)
    testing.expect(t, abs(tiled.x - 0.003125) < 1e-6 && abs(tiled.y - 0.996875) < 1e-6)
}

// Depth dilation stops at a frame boundary instead of borrowing the adjacent
// view's surface into this view's cutout edge.
@(test)
test_octimp_depth_tile_isolation :: proc(t: ^testing.T) {
    px := make([]u8, 4 * 4 * 4, context.temp_allocator)
    at :: proc(x, y: int) -> int { return (y * 4 + x) * 4 }
    px[at(1, 0)], px[at(1, 0) + 1], px[at(1, 0) + 2], px[at(1, 0) + 3] = 200, 100, 50, 255
    engine.r3d_octimp_dilate_tiles(px, 4, 2, 1)
    testing.expect_value(t, px[at(0, 0)], 200)
    testing.expect_value(t, px[at(2, 0)], 0)
    testing.expect_value(t, px[at(2, 0) + 3], 0)
}
