package voidengine_test

import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(private="file")
make_cloak :: proc(c: ^engine.R3D_Cloth) {
    engine.r3d_cloth_init(c, 5, 8, {-0.2, 1.5, 0}, {1, 0, 0}, {0, -1, 0}, 0.1)
}

@(test)
test_cloth_hangs_and_keeps_pins :: proc(t: ^testing.T) {
    c: engine.R3D_Cloth
    defer engine.r3d_cloth_destroy(&c)
    make_cloak(&c)
    pins := [5][3]f32{}
    for x in 0 ..< 5 { pins[x] = {-0.2 + 0.1 * f32(x), 1.5, 0} }
    for _ in 0 ..< 240 {
        engine.r3d_cloth_set_pins(&c, pins[:])
        engine.r3d_cloth_step(&c, 1.0 / 60, {})
    }
    for x in 0 ..< 5 { testing.expect(t, c.pos[x] == pins[x]) }
    // hangs straight down, links roughly at rest length (no blow-up)
    bottom := c.pos[7 * 5 + 2]
    testing.expect(t, abs(bottom.x) < 0.02 && abs(bottom.z) < 0.02)
    testing.expect(t, bottom.y < 1.5 - 0.6 && bottom.y > 1.5 - 0.8)
}

@(test)
test_cloth_stays_out_of_body_capsule :: proc(t: ^testing.T) {
    c: engine.R3D_Cloth
    defer engine.r3d_cloth_destroy(&c)
    make_cloak(&c)
    // a torso right under the pins, slightly in front: the cloak must drape over its back
    body := []engine.R3D_Cloth_Capsule{{a = {0, 1.45, 0.12}, b = {0, 0.9, 0.12}, radius = 0.16}}
    pins := [5][3]f32{}
    for x in 0 ..< 5 { pins[x] = {-0.2 + 0.1 * f32(x), 1.5, 0} }
    for _ in 0 ..< 300 {
        engine.r3d_cloth_set_pins(&c, pins[:])
        engine.r3d_cloth_step(&c, 1.0 / 60, body)
    }
    for p, i in c.pos {
        if c.pinned[i] { continue }
        ab := body[0].b - body[0].a
        tt := clamp(linalg.dot(p - body[0].a, ab) / linalg.dot(ab, ab), 0, 1)
        d := linalg.length(p - (body[0].a + ab * tt))
        testing.expect(t, d >= body[0].radius - 0.01)
    }
}

@(test)
test_cloth_deterministic_and_snaps_on_teleport :: proc(t: ^testing.T) {
    a, b: engine.R3D_Cloth
    defer { engine.r3d_cloth_destroy(&a); engine.r3d_cloth_destroy(&b) }
    make_cloak(&a); make_cloak(&b)
    pins := [5][3]f32{}
    for step in 0 ..< 200 {
        for x in 0 ..< 5 { pins[x] = {-0.2 + 0.1 * f32(x) + f32(step) * 0.02, 1.5, 0} } // walking along +X
        engine.r3d_cloth_set_pins(&a, pins[:]); engine.r3d_cloth_step(&a, 1.0 / 60, {}, {0, 0, 1})
        engine.r3d_cloth_set_pins(&b, pins[:]); engine.r3d_cloth_step(&b, 1.0 / 60, {}, {0, 0, 1})
    }
    for i in 0 ..< len(a.pos) { testing.expect(t, a.pos[i] == b.pos[i]) }
    // teleport 100 m: the whole cloak follows instead of stretching
    for x in 0 ..< 5 { pins[x] += {100, 0, 0} }
    engine.r3d_cloth_set_pins(&a, pins[:]); engine.r3d_cloth_step(&a, 1.0 / 60, {})
    for p in a.pos { testing.expect(t, p.x > 90) }
}
