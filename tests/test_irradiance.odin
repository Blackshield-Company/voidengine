package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
quad :: proc(out: ^[dynamic]engine.R3D_Tri, y, half: f32, up: bool, mask: u32) {
    a, b, c, d := [3]f32{-half, y, -half}, [3]f32{half, y, -half}, [3]f32{half, y, half}, [3]f32{-half, y, half}
    if up {
        append(out, engine.r3d_tri_make(a, d, c, mask), engine.r3d_tri_make(a, c, b, mask))
    } else {
        append(out, engine.r3d_tri_make(a, b, c, mask), engine.r3d_tri_make(a, c, d, mask))
    }
}

// Phase 9f: a sunlit floor (albedo 0.5, sun straight down, colour 1) seen
// from 1 m above returns its radiance (0.5 x the form factor, about 0.99)
// to a surface facing down and nothing to one facing up; a roof between the
// sun and the floor puts it in shadow. Threaded and serial bakes agree.
@(test)
test_irradiance_floor :: proc(t: ^testing.T) {
    alb := [][3]f32{{0.5, 0.5, 0.5}, {0.5, 0.5, 0.5}}
    env := engine.R3D_Bake_Env{sun_dir = {0, -1, 0}, sun_color = {1, 1, 1}, albedo = alb}
    {
        tris: [dynamic]engine.R3D_Tri
        quad(&tris, 0, 40, true, 0)
        m := engine.r3d_tri_mesh_build(tris)
        defer engine.r3d_tri_mesh_destroy(&m)
        v := engine.r3d_irradiance_bake(nil, &m, {-1, 0.5, -1}, {1, 1.5, 1}, 0.5, &env, 256, 1)
        defer engine.r3d_irradiance_destroy(&v)
        down := engine.r3d_irradiance_eval(&v, {0, 1, 0}, {0, -1, 0})
        up := engine.r3d_irradiance_eval(&v, {0, 1, 0}, {0, 1, 0})
        testing.expectf(t, abs(down.x - 0.5) < 0.03, "facing the floor: %v", down)
        testing.expectf(t, up.x < 0.03, "facing up: %v", up)
        js: engine.Job_System
        engine.jobs_init(&js, 3)
        defer engine.jobs_destroy(&js)
        w := engine.r3d_irradiance_bake(&js, &m, {-1, 0.5, -1}, {1, 1.5, 1}, 0.5, &env, 256, 1)
        defer engine.r3d_irradiance_destroy(&w)
        same := true
        for c in 0 ..< 3 { for i in 0 ..< len(v.data[c]) { if v.data[c][i] != w.data[c][i] { same = false } } }
        testing.expect(t, same)
    }
    {
        tris: [dynamic]engine.R3D_Tri
        quad(&tris, 0, 40, true, 0)
        quad(&tris, 3, 40, true, 1) // roof: top faces the sun
        quad(&tris, 2.99, 40, false, 1) // its underside
        m := engine.r3d_tri_mesh_build(tris)
        defer engine.r3d_tri_mesh_destroy(&m)
        v := engine.r3d_irradiance_bake(nil, &m, {-1, 0.5, -1}, {1, 1.5, 1}, 0.5, &env, 256, 2)
        defer engine.r3d_irradiance_destroy(&v)
        down := engine.r3d_irradiance_eval(&v, {0, 1, 0}, {0, -1, 0})
        testing.expectf(t, down.x < 0.01, "shadowed floor: %v", down)
    }
}

// The Env block's Odin layout must match std140 (contiguous 16-byte members,
// matrices included) or the shaders read shifted values.
@(test)
test_env_block_layout :: proc(t: ^testing.T) {
    U :: engine.GL3D_Env_Uniforms
    testing.expect_value(t, offset_of(U, skyvis), offset_of(U, gi) + 16)
    testing.expect_value(t, offset_of(U, skyvis_p), offset_of(U, skyvis) + 64)
    testing.expect_value(t, offset_of(U, skyvis_rot), offset_of(U, skyvis_size) + 16)
    testing.expect_value(t, offset_of(U, irr), offset_of(U, skyvis_rot) + 64)
    testing.expect_value(t, offset_of(U, irr_p), offset_of(U, irr) + 64)
    testing.expect_value(t, offset_of(U, irr_rot), offset_of(U, irr_size) + 16)
    // local reflection probes (gl3d_refprobe.odin): mat4[4], vec4[4] x 3, vec4
    testing.expect_value(t, offset_of(U, refp), offset_of(U, irr_rot) + 64)
    testing.expect_value(t, offset_of(U, refp_min), offset_of(U, refp) + 256)
    testing.expect_value(t, offset_of(U, refp_max), offset_of(U, refp_min) + 64)
    testing.expect_value(t, offset_of(U, refp_c), offset_of(U, refp_max) + 64)
    testing.expect_value(t, offset_of(U, refp_p), offset_of(U, refp_c) + 64)
    testing.expect_value(t, offset_of(U, hiz_vp), offset_of(U, refp_p) + 16)
    testing.expect_value(t, offset_of(U, hiz_p), offset_of(U, hiz_vp) + 64)
    // the probe grid (gl3d_probegrid.odin): three vec4
    testing.expect_value(t, offset_of(U, pg_origin), offset_of(U, hiz_p) + 16)
    testing.expect_value(t, offset_of(U, pg_res), offset_of(U, pg_origin) + 16)
    testing.expect_value(t, offset_of(U, pg_p), offset_of(U, pg_res) + 16)
    // Surface wetness is appended so every offset above remains unchanged.
    testing.expect_value(t, offset_of(U, wet_pavement), offset_of(U, pg_p) + 16)
    testing.expect_value(t, offset_of(U, wet_dirt), offset_of(U, wet_pavement) + 16)
    testing.expect_value(t, uintptr(size_of(U)), offset_of(U, wet_dirt) + 16)
}
