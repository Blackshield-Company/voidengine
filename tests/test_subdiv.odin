package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

// Flat-shaded octahedron (each face its own 3 vertices, as low-poly exports
// ship), vertex k skinned to joint k % 2.
@(private="file")
octa_flat :: proc() -> (p: engine.R3D_Model_Prim) {
    P := [6][3]f32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
    F := [8][3]int{{0, 2, 4}, {2, 1, 4}, {1, 3, 4}, {3, 0, 4}, {2, 0, 5}, {1, 2, 5}, {3, 1, 5}, {0, 3, 5}}
    p.skin = 0
    for f in F {
        n := linalg.normalize(linalg.cross(P[f[1]] - P[f[0]], P[f[2]] - P[f[0]]))
        for k in 0 ..< 3 {
            append(&p.indices, u32(len(p.vertices)))
            append(&p.vertices, engine.R3D_Skin_Vertex{pos = P[f[k]], normal = n, joints = {u16(f[k] % 2), 0, 0, 0}, weights = {1, 0, 0, 0}})
        }
    }
    return
}

@(test)
test_subdiv_weld :: proc(t: ^testing.T) {
    p := octa_flat()
    defer { delete(p.vertices); delete(p.indices) }
    testing.expect_value(t, len(p.vertices), 24)
    // octahedron faces meet at ~109.5 deg dihedral (normals ~70.5 deg apart):
    // a 60 deg crease keeps them split, a 120 deg crease welds to 6
    q := octa_flat()
    defer { delete(q.vertices); delete(q.indices) }
    engine.r3d_prim_weld_smooth(&q, 60)
    testing.expect_value(t, len(q.vertices), 24)
    engine.r3d_prim_weld_smooth(&p, 120)
    testing.expect_value(t, len(p.vertices), 6)
    testing.expect_value(t, len(p.indices), 24)
    for v in p.vertices {
        // smooth normal of a vertex of a centred octahedron = its direction
        testing.expect(t, linalg.dot(v.normal, linalg.normalize(v.pos)) > 0.999)
    }
}

@(test)
test_subdiv_phong :: proc(t: ^testing.T) {
    p := octa_flat()
    defer { delete(p.vertices); delete(p.indices) }
    engine.r3d_prim_weld_smooth(&p, 120)
    engine.r3d_prim_subdivide_phong(&p, 0.75)
    testing.expect_value(t, len(p.indices), 24 * 4)
    // 6 corners + 12 shared edge midpoints: stays watertight
    testing.expect_value(t, len(p.vertices), 18)
    for i in p.indices { testing.expect(t, int(i) < len(p.vertices)) }
    // midpoints are pushed out past the flat edge midpoint (radius 0.707)
    for v in p.vertices[6:] {
        r := linalg.length(v.pos)
        testing.expect(t, r > 0.75 && r < 1.0)
        ws := v.weights[0] + v.weights[1] + v.weights[2] + v.weights[3]
        testing.expect(t, math.abs(ws - 1) < 1e-5)
    }
    // an edge between a joint-0 and a joint-1 corner splits the weight
    found := false
    for v in p.vertices[6:] {
        if v.weights[0] > 0.49 && v.weights[0] < 0.51 && v.weights[1] > 0.49 { found = true }
    }
    testing.expect(t, found)
    testing.expect(t, p.bounds_max.x > 0.99 && p.bounds_min.y < -0.99)
}
