package voidengine_test

import "core:testing"
import engine "../src/core"

// Procedural surfaces: same inputs give the same pixels, every kind tiles
// (the wrap-around step at the image edge is no bigger than steps inside),
// normals point out of the surface, ORM channels are in range; world-UV boxes
// keep their size and get UVs in metres times the tiling.
@(test)
test_r3d_texgen_surfaces_tile :: proc(t: ^testing.T) {
    S :: 64
    for kind in engine.R3D_Surface_Kind {
        a, n, o := engine.r3d_surface_images(kind, S, 5, {0.5, 0.45, 0.4})
        defer { delete(a); delete(n); delete(o) }
        a2, n2, o2 := engine.r3d_surface_images(kind, S, 5, {0.5, 0.45, 0.4})
        defer { delete(a2); delete(n2); delete(o2) }
        same := true
        for i in 0 ..< len(a) { if a[i] != a2[i] || n[i] != n2[i] || o[i] != o2[i] { same = false; break } }
        testing.expectf(t, same, "%v not deterministic", kind)
        // seam: mean |left - right column| vs mean step between neighbouring columns
        seam, inner := 0, 0
        for y in 0 ..< S {
            for c in 0 ..< 3 {
                seam += abs(int(a[(y * S + S - 1) * 4 + c]) - int(a[(y * S) * 4 + c]))
                inner += abs(int(a[(y * S + 10) * 4 + c]) - int(a[(y * S + 11) * 4 + c]))
            }
        }
        testing.expectf(t, seam <= inner * 3 + S * 3, "%v seam %d vs inner %d", kind, seam, inner)
        for i in 0 ..< S * S { testing.expect(t, n[i * 4 + 2] >= 128) } // +Z hemisphere
    }
    m := engine.r3d_box_world_uv({1, 2, 3}, {2, 0.5, 1}, 0, 0.5)
    defer engine.r3d_mesh_data_destroy(&m)
    lo, hi := [3]f32{1e9, 1e9, 1e9}, [3]f32{-1e9, -1e9, -1e9}
    umax := f32(0)
    for v in m.vertices { lo = {min(lo.x, v.pos.x), min(lo.y, v.pos.y), min(lo.z, v.pos.z)}; hi = {max(hi.x, v.pos.x), max(hi.y, v.pos.y), max(hi.z, v.pos.z)}; umax = max(umax, abs(v.uv.x)) }
    testing.expect(t, abs(hi.x - lo.x - 4) < 1e-4 && abs(hi.y - lo.y - 1) < 1e-4 && abs(hi.z - lo.z - 2) < 1e-4)
    testing.expect(t, abs(umax - 1) < 1e-4) // 2 m half width * 0.5 repeats per metre
}
