package voidengine_test

// Templar on-foot acceptance (roadmap 3D-3 / T-PARITY on-foot part) as
// deterministic sim-time routes on the Godot OnFootFixture course rebuilt in
// examples/templar_valley/onfoot: the fixture route (speeds, stops, kb vs
// pad, half stick, non-walkable slope, wall/overhang boom), the 25 deg
// hillside camera clearance (F2) with a 50 deg bank, and occlusion/interior.

import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:testing"
import engine "../src/core"
import onfoot "../examples/templar_valley/onfoot"

@(private="file")
run_and_expect :: proc(t: ^testing.T, route: string) {
    fx: onfoot.Fixture
    onfoot.fixture_init(&fx)
    defer onfoot.fixture_destroy(&fx)
    r: onfoot.Run
    defer onfoot.run_destroy(&r)
    testing.expect(t, onfoot.run_route(&r, &fx, route))
    testing.expect(t, len(r.checks) > 8)
    for c in r.checks {
        testing.expectf(t, c.ok, "%s %s: %s (want %s)", route, c.name, c.value, c.threshold)
    }
    fmt.printfln("ONFOOT_ROUTE %s checks=%d duration=%.2f distance=%.2f anim_steps=%d anim_mismatches=%d", route, len(r.checks), r.sum.duration_s, r.sum.dist_m, len(r.extra.anim.rows), r.extra.anim.mismatches)
}

@(test) test_onfoot_fixture_route :: proc(t: ^testing.T) { run_and_expect(t, "fixture") }
@(test) test_onfoot_hill_route :: proc(t: ^testing.T) { run_and_expect(t, "hill") }
@(test) test_onfoot_jump_route :: proc(t: ^testing.T) { run_and_expect(t, "jump") }
@(test) test_onfoot_occlusion_route :: proc(t: ^testing.T) { run_and_expect(t, "occlusion") }

@(test)
test_onfoot_route_is_deterministic :: proc(t: ^testing.T) {
    fx: onfoot.Fixture
    onfoot.fixture_init(&fx)
    defer onfoot.fixture_destroy(&fx)
    a, b: onfoot.Run
    defer { onfoot.run_destroy(&a); onfoot.run_destroy(&b) }
    onfoot.run_route(&a, &fx, "fixture")
    onfoot.run_route(&b, &fx, "fixture")
    testing.expect_value(t, len(a.rows), len(b.rows))
    same := true
    for i in 0 ..< min(len(a.rows), len(b.rows)) {
        if a.rows[i].pos != b.rows[i].pos || a.rows[i].cam != b.rows[i].cam { same = false; break }
    }
    testing.expect(t, same)
}

@(test)
test_onfoot_real_king_animation_route :: proc(t: ^testing.T) {
    path := "examples/templar3d/assets/quaternius_king.glb"
    testing.expect(t, os.exists(path))
    if !os.exists(path) { return }
    model, ok := engine.r3d_model_load(path)
    defer engine.r3d_model_destroy(&model)
    testing.expect(t, ok)
    if !ok { return }
    fx: onfoot.Fixture
    onfoot.fixture_init(&fx)
    defer onfoot.fixture_destroy(&fx)
    r: onfoot.Run
    defer onfoot.run_destroy(&r)
    testing.expect(t, onfoot.run_route_with_animation(&r, &fx, "fixture", &model))
    testing.expect(t, r.extra.anim.ready)
    testing.expect(t, r.extra.anim.transitions > 0)
    testing.expect(t, r.extra.anim.rows[len(r.extra.anim.rows) - 1].footsteps > 0)
    for c in r.checks {
        testing.expectf(t, c.ok, "real king %s: %s (want %s)", c.name, c.value, c.threshold)
    }
}

@(test)
test_onfoot_empty_or_skinned_tree_uses_box :: proc(t: ^testing.T) {
    for skinned in ([]bool{false, true}) {
        model: engine.R3D_Model
        if skinned { append(&model.prims, engine.R3D_Model_Prim{skin = 0}) }
        pose: engine.R3D_Model_Pose
        tris: [dynamic]engine.R3D_Tri
        _, fitted := onfoot.add_tree_trunk(&tris, &model, &pose, linalg.MATRIX4F32_IDENTITY, engine.R3D_COL_PLAYER | engine.R3D_COL_CAMERA)
        testing.expect(t, !fitted)
        testing.expect_value(t, len(tris), 12)
        mesh := engine.r3d_tri_mesh_build(tris)
        testing.expect(t, linalg.length(mesh.bmin - {-0.3, -0.5, -0.3}) < 1e-6)
        testing.expect(t, linalg.length(mesh.bmax - {0.3, 4, 0.3}) < 1e-6)
        engine.r3d_tri_mesh_destroy(&mesh)
        delete(model.prims)
    }
}
