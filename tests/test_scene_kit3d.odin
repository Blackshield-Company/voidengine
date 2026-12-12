package voidengine_test

import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(test)
test_model_static_tris :: proc(t: ^testing.T) {
    m: engine.R3D_Model
    defer engine.r3d_model_destroy(&m)
    p: engine.R3D_Model_Prim
    p.node, p.skin, p.material = -1, -1, 0
    for v in ([3][3]f32{{0, 0, 0}, {1, 0, 0}, {0, 0, -1}}) {
        append(&p.indices, u32(len(p.vertices)))
        append(&p.vertices, engine.R3D_Skin_Vertex{pos = v})
    }
    append(&m.prims, p)
    skinned := p
    skinned.vertices = {}
    skinned.indices = {}
    skinned.skin = 0 // skipped
    append(&skinned.vertices, engine.R3D_Skin_Vertex{pos = {5, 5, 5}}, engine.R3D_Skin_Vertex{pos = {6, 5, 5}}, engine.R3D_Skin_Vertex{pos = {5, 6, 5}})
    append(&skinned.indices, 0, 1, 2)
    append(&m.prims, skinned)

    tris: [dynamic]engine.R3D_Tri
    defer delete(tris)
    n := engine.r3d_model_static_tris(&m, nil, linalg.matrix4_translate_f32({10, 2, 0}), 7, &tris)
    testing.expect_value(t, n, 1)
    testing.expect_value(t, len(tris), 1)
    testing.expect_value(t, tris[0].a, [3]f32{10, 2, 0})
    testing.expect_value(t, tris[0].b, [3]f32{11, 2, 0})
    testing.expect_value(t, tris[0].mask, u32(7))
    testing.expect(t, tris[0].n.y > 0.99, "counter-clockwise from above faces up")
}

@(test)
test_ground_layer_pack :: proc(t: ^testing.T) {
    solid :: proc(w, h: int, c: [4]u8) -> []u8 {
        px := make([]u8, w * h * 4, context.temp_allocator)
        for i in 0 ..< w * h { px[i * 4], px[i * 4 + 1], px[i * 4 + 2], px[i * 4 + 3] = c.r, c.g, c.b, c.a }
        return px
    }
    diff := solid(2, 2, {200, 150, 100, 255})
    nor := solid(2, 2, {128, 128, 255, 255})
    rough := solid(4, 4, {90, 90, 90, 255})
    disp := solid(8, 8, {60, 60, 60, 255})
    // a pit in the height map: AO there drops, flat areas stay at 255
    disp[(4 * 8 + 4) * 4] = 0
    a, n, o := engine.r3d_ground_layer_pack(diff, 2, 2, nor, 2, 2, rough, 4, 4, disp, 8, 8, 8, context.temp_allocator)
    testing.expect_value(t, len(a), 8 * 8 * 4)
    testing.expect_value(t, [4]u8{a[0], a[1], a[2], a[3]}, [4]u8{200, 150, 100, 60})
    testing.expect_value(t, [4]u8{n[0], n[1], n[2], n[3]}, [4]u8{128, 128, 255, 255})
    testing.expect_value(t, o[1], u8(90))
    testing.expect_value(t, o[0], u8(255))
    testing.expect(t, o[(4 * 8 + 4) * 4] < 255, "cavity darkens the pit")
}
