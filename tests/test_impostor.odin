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
