package voidengine_test

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"
import engine "../src/core"
import onfoot "../examples/templar_valley/onfoot"

@(private="file")
RIDE_TEST_TREK := [6][2]f32{{100, -560}, {200, -560}, {330, -560}, {330, -400}, {240, -400}, {150, -400}}

@(private="file")
RIDE_TEST_METADATA :: onfoot.Horse_Asset_Metadata{triangles = 2182, bones = 50}

@(private="file")
Flat_Ride_World :: struct {
    hf: engine.R3D_Heightfield,
    world: engine.R3D_Collision_World,
}

@(private="file")
flat_ride_world_init :: proc(f: ^Flat_Ride_World) {
    f.hf = engine.r3d_heightfield_make(257, 8, {-1024, -1024})
    for &h in f.hf.heights { h = 0 }
    f.world.hf = &f.hf
    f.world.hf_mask = engine.R3D_COL_PLAYER | engine.R3D_COL_CAMERA
}

@(private="file")
flat_ride_world_destroy :: proc(f: ^Flat_Ride_World) {
    f.world.hf = nil
    engine.r3d_world_destroy(&f.world)
    engine.r3d_heightfield_destroy(&f.hf)
    f^ = {}
}

@(private="file")
flat_ride_config :: proc(f: ^Flat_Ride_World) -> onfoot.Ride_Route_Config {
    return {
        world = &f.world,
        heightfield = &f.hf,
        trek = RIDE_TEST_TREK[:],
        horse_metadata = RIDE_TEST_METADATA,
    }
}

@(private="file")
expect_ride_route :: proc(t: ^testing.T, r: ^onfoot.Run, route: string, config: onfoot.Ride_Route_Config) {
    testing.expect(t, onfoot.run_ride_route(r, route, config))
    testing.expect(t, len(r.checks) > 20)
    failed := 0
    for c in r.checks {
        if !c.ok { failed += 1 }
        testing.expectf(t, c.ok, "%s %s: %s (want %s)", route, c.name, c.value, c.threshold)
    }
    if failed > 0 { onfoot.print_checks(r) }
    s := r.extra.ride.stats
    end_pitch := len(r.rows) > 0 ? r.rows[len(r.rows) - 1].pitch_deg : 0
    fmt.printfln("RIDE_ROUTE %s checks=%d failed=%d duration=%.2f distance=%.2f max_speed=%.3f gallop_s=%.2f low_pitch_s=%.2f mounts=%d dismounts=%d stashes=%d restores=%d end_pitch=%.2f",
        route, len(r.checks), failed, r.sum.duration_s, s.distance_m, s.max_speed_mps, s.gait_s[4], s.low_pitch_s,
        r.extra.ride.ride.mounts, r.extra.ride.ride.dismounts, r.extra.ride.keeper.stashes, r.extra.ride.keeper.restores, end_pitch)
}

@(test)
test_onfoot_ride_fixture_route :: proc(t: ^testing.T) {
    fx: onfoot.Fixture
    onfoot.fixture_init(&fx)
    defer onfoot.fixture_destroy(&fx)
    r: onfoot.Run
    defer onfoot.run_destroy(&r)
    expect_ride_route(t, &r, "ride_fixture", onfoot.ride_route_config_fixture(&fx, RIDE_TEST_METADATA))
}

@(test)
test_onfoot_ride_valley_capable_route :: proc(t: ^testing.T) {
    world: Flat_Ride_World
    flat_ride_world_init(&world)
    defer flat_ride_world_destroy(&world)
    r: onfoot.Run
    defer onfoot.run_destroy(&r)
    expect_ride_route(t, &r, "ride", flat_ride_config(&world))
}

@(test)
test_onfoot_leave_stash_fade_restore_route :: proc(t: ^testing.T) {
    world: Flat_Ride_World
    flat_ride_world_init(&world)
    defer flat_ride_world_destroy(&world)
    r: onfoot.Run
    defer onfoot.run_destroy(&r)
    expect_ride_route(t, &r, "leave", flat_ride_config(&world))
    tmp := test_tmpdir(t, "onfoot_leave")
    csv, anim, horse := test_tmpfile(tmp, "leave.csv"), test_tmpfile(tmp, "leave.anim.csv"), test_tmpfile(tmp, "leave.horse.csv")
    testing.expect(t, onfoot.write_csv(&r, csv))
    testing.expect(t, onfoot.write_anim_csv(&r, anim))
    testing.expect(t, onfoot.write_horse_csv(&r, horse))
    for path in ([]string{csv, anim, horse}) {
        data, err := os.read_entire_file_from_path(path, context.allocator)
        testing.expect(t, err == nil)
        testing.expect(t, strings.has_prefix(string(data), "t_s,seg,"))
        testing.expect(t, len(data) > 1024)
        delete(data)
    }
}

@(test)
test_onfoot_ride_route_is_deterministic :: proc(t: ^testing.T) {
    fx_a, fx_b: onfoot.Fixture
    onfoot.fixture_init(&fx_a)
    onfoot.fixture_init(&fx_b)
    defer { onfoot.fixture_destroy(&fx_a); onfoot.fixture_destroy(&fx_b) }
    a, b: onfoot.Run
    defer { onfoot.run_destroy(&a); onfoot.run_destroy(&b) }
    initial_mesh_count := len(fx_a.world.meshes)
    testing.expect(t, onfoot.run_ride_fixture_route(&a, &fx_a, RIDE_TEST_METADATA))
    testing.expect_value(t, len(fx_b.world.meshes), initial_mesh_count)
    testing.expect(t, onfoot.run_ride_fixture_route(&b, &fx_b, RIDE_TEST_METADATA))
    testing.expect_value(t, len(fx_b.world.meshes), len(fx_a.world.meshes))
    testing.expect_value(t, len(a.rows), len(b.rows))
    testing.expect_value(t, len(a.extra.ride.rows), len(b.extra.ride.rows))
    testing.expect_value(t, len(a.extra.anim.rows), len(b.extra.anim.rows))
    same := true
    for i in 0 ..< min(len(a.rows), len(b.rows)) {
        if a.rows[i].pos != b.rows[i].pos || a.rows[i].cam != b.rows[i].cam || a.rows[i].pitch_deg != b.rows[i].pitch_deg {
            same = false
            break
        }
    }
    for i in 0 ..< min(len(a.extra.ride.rows), len(b.extra.ride.rows)) {
        x, y := a.extra.ride.rows[i], b.extra.ride.rows[i]
        if x.present != y.present || x.ridden != y.ridden || x.pos != y.pos || x.yaw != y.yaw || x.speed_mps != y.speed_mps || x.gait != y.gait || x.fade_alpha != y.fade_alpha || x.anim_weights != y.anim_weights {
            same = false
            break
        }
    }
    for i in 0 ..< min(len(a.extra.anim.rows), len(b.extra.anim.rows)) {
        x, y := a.extra.anim.rows[i], b.extra.anim.rows[i]
        if x.state_name != y.state_name || x.speed_mps != y.speed_mps || x.phase != y.phase {
            same = false
            break
        }
    }
    testing.expect(t, same)
}

@(test)
test_onfoot_animation_ignores_camera_snap_and_tracks_body_turn :: proc(t: ^testing.T) {
    camera_snap: onfoot.Run
    defer onfoot.run_destroy(&camera_snap)
    camera_snap.kcc = engine.r3d_kcc_default()
    camera_snap.kcc.on_floor = true
    camera_snap.cam = engine.r3d_follow_default()
    onfoot.route_extra_init(&camera_snap)
    onfoot.animation_reset(&camera_snap)
    engine.r3d_follow_set_yaw_index(&camera_snap.cam, 1)
    onfoot.route_animation_update(&camera_snap)
    testing.expect(t, len(camera_snap.extra.anim.rows) == 1)
    if len(camera_snap.extra.anim.rows) == 1 {
        testing.expect_value(t, camera_snap.extra.anim.rows[0].state_name, "idle")
    }

    body_turn: onfoot.Run
    defer onfoot.run_destroy(&body_turn)
    body_turn.kcc = engine.r3d_kcc_default()
    body_turn.kcc.on_floor = true
    body_turn.cam = engine.r3d_follow_default()
    onfoot.route_extra_init(&body_turn)
    onfoot.animation_reset(&body_turn)
    body_turn.facing = math.PI / 4
    onfoot.route_animation_update(&body_turn)
    testing.expect(t, len(body_turn.extra.anim.rows) == 1)
    if len(body_turn.extra.anim.rows) == 1 {
        testing.expect_value(t, body_turn.extra.anim.rows[0].state_name, "turn")
    }
}

@(test)
test_onfoot_animation_judge_rejects_mismatched_clip :: proc(t: ^testing.T) {
    r: onfoot.Run
    defer onfoot.run_destroy(&r)
    onfoot.route_extra_init(&r)
    append(&r.rows, onfoot.Row{speed_h = 1.6})
    append(&r.extra.anim.rows, onfoot.Anim_Row{state_name = "walk", clip = "walk"})
    onfoot.judge_animation(&r)
    testing.expect_value(t, r.extra.anim.mismatches, 0)
    r.extra.anim.rows[0].clip = "idle"
    onfoot.judge_animation(&r)
    testing.expect_value(t, r.extra.anim.mismatches, 1)
    testing.expect(t, !r.checks[len(r.checks) - 1].ok)
}

@(test)
test_onfoot_animation_judge_rejects_mismatched_graph_blend :: proc(t: ^testing.T) {
    r: onfoot.Run
    defer onfoot.run_destroy(&r)
    onfoot.route_extra_init(&r)
    model: engine.R3D_Model
    a := &r.extra.anim
    a.model = &model
    a.ready = true
    a.graph_ready = true
    engine.r3d_anim3d_init(&a.controller.graph)
    a.controller.graph_idle = engine.r3d_anim3d_add_clip_state(&a.controller.graph, "idle", 0)
    a.controller.graph_move = engine.r3d_anim3d_add_blend_state(&a.controller.graph, "move")
    engine.r3d_anim3d_add_blend_point(&a.controller.graph, a.controller.graph_move, {clip = 0, speed = 0, stride = 1})
    engine.r3d_anim3d_add_blend_point(&a.controller.graph, a.controller.graph_move, {clip = 1, speed = 1.6, stride = 1})
    engine.r3d_anim3d_add_blend_point(&a.controller.graph, a.controller.graph_move, {clip = 2, speed = 4.5, stride = 1})
    wanted := engine.r3d_anim3d_blend1d(&a.controller.graph.states[a.controller.graph_move], model.clips[:], 4)
    append(&r.rows, onfoot.Row{speed_h = 4})
    append(&a.rows, onfoot.Anim_Row{
        state_name = "run", clip = "move", graph_state = a.controller.graph_move,
        blend_lo = wanted.lo, blend_hi = wanted.hi, blend_weight = wanted.weight,
    })
    onfoot.judge_animation(&r)
    testing.expect_value(t, a.mismatches, 0)
    a.rows[0].blend_lo = 0
    onfoot.judge_animation(&r)
    testing.expect_value(t, a.mismatches, 1)
    testing.expect(t, !r.checks[len(r.checks) - 1].ok)
    a.rows[0].blend_lo = wanted.lo
    a.rows[0].graph_state = a.controller.graph_idle
    a.rows[0].clip = "idle"
    onfoot.judge_animation(&r)
    testing.expect_value(t, a.mismatches, 1)
    testing.expect(t, !r.checks[len(r.checks) - 1].ok)
}

@(test)
test_onfoot_airborne_horse_telemetry_reports_not_on_floor :: proc(t: ^testing.T) {
    world: Flat_Ride_World
    flat_ride_world_init(&world)
    defer flat_ride_world_destroy(&world)
    r: onfoot.Run
    defer onfoot.run_destroy(&r)
    onfoot.ride_run_init(&r, "ride", flat_ride_config(&world))
    place := onfoot.Op{kind = .Horse, at = {0, 3, 0}}
    testing.expect(t, onfoot.run_ride_op(&r, &place))
    idle := onfoot.idle(onfoot.DT, "airborne")
    onfoot.step_with_ride(&r, &idle, {}, false, false, {})
    rows := r.extra.ride.rows
    testing.expect(t, len(rows) == 1)
    if len(rows) == 1 {
        testing.expect(t, !rows[0].on_floor)
        testing.expect(t, rows[0].pos.y < place.at.y + 0.05)
    }
}

@(test)
test_onfoot_refused_interact_preserves_on_foot_step :: proc(t: ^testing.T) {
    world: Flat_Ride_World
    flat_ride_world_init(&world)
    defer flat_ride_world_destroy(&world)
    control, refused: onfoot.Run
    defer { onfoot.run_destroy(&control); onfoot.run_destroy(&refused) }
    for r in ([]^onfoot.Run{&control, &refused}) {
        onfoot.ride_run_init(r, "ride", flat_ride_config(&world))
        r.kcc.pos = {0, 0.02, 0}
        r.kcc.on_floor = true
        r.extra.ride.horse.pos = {20, 0.02, 0}
        r.extra.ride.horse.on_floor = true
    }
    op := onfoot.idle(onfoot.DT, "refused_interact")
    onfoot.step_with_ride(&control, &op, {1, 0}, false, false, {})
    onfoot.step_with_ride(&refused, &op, {1, 0}, false, false, {interact = true})
    testing.expect(t, refused.extra.ride.ride.state == .On_Foot)
    testing.expect(t, refused.extra.ride.ride.last_refusal == .Too_Far)
    testing.expect(t, control.kcc.pos != [3]f32{0, 0.02, 0})
    testing.expect(t, control.kcc.pos == refused.kcc.pos && control.kcc.vel == refused.kcc.vel)
    testing.expect(t, control.extra.ride.horse.physics_steps == refused.extra.ride.horse.physics_steps)
    testing.expect(t, len(control.rows) == 1 && len(refused.rows) == 1)
    if len(refused.rows) == 1 { testing.expect(t, refused.rows[0].pos == refused.kcc.pos) }
}

@(test)
test_onfoot_interactive_horse_placement_uses_destination_terrain_height :: proc(t: ^testing.T) {
    hf := engine.r3d_heightfield_make(5, 1, {-2, -2})
    defer engine.r3d_heightfield_destroy(&hf)
    for z in 0 ..< hf.size {
        for x in 0 ..< hf.size {
            hf.heights[z * hf.size + x] = -(hf.origin.y + f32(z) * hf.spacing)
        }
    }
    op := onfoot.ride_interactive_horse(&hf, {})
    want := onfoot.ride_valley_horse(&hf, {0, -2})
    testing.expect(t, op.kind == .Horse)
    testing.expect(t, op.at == want.at)
    testing.expect(t, op.at.y == 2)
}

@(test)
test_onfoot_horse_asset_metadata :: proc(t: ^testing.T) {
    model: engine.R3D_Model
    defer engine.r3d_model_destroy(&model)
    prim: engine.R3D_Model_Prim
    prim.indices = make([dynamic]u32, 2182 * 3)
    append(&model.prims, prim)
    model.skeleton.rest = make([dynamic]engine.R3D_Trs, 50)
    metadata := onfoot.horse_asset_metadata(&model)
    testing.expect_value(t, metadata.triangles, 2182)
    testing.expect_value(t, metadata.bones, 50)
}

@(test)
test_onfoot_leave_repeat_restores_identical_pose :: proc(t: ^testing.T) {
    world: Flat_Ride_World
    flat_ride_world_init(&world)
    defer flat_ride_world_destroy(&world)
    a, b: onfoot.Run
    defer { onfoot.run_destroy(&a); onfoot.run_destroy(&b) }
    testing.expect(t, onfoot.run_ride_route(&a, "leave", flat_ride_config(&world)))
    testing.expect(t, onfoot.run_ride_route(&b, "leave", flat_ride_config(&world)))
    testing.expect_value(t, len(a.extra.ride.rows), len(b.extra.ride.rows))
    same := true
    for i in 0 ..< min(len(a.extra.ride.rows), len(b.extra.ride.rows)) {
        x, y := a.extra.ride.rows[i], b.extra.ride.rows[i]
        if x.present != y.present || x.pos != y.pos || x.yaw != y.yaw || x.fade_alpha != y.fade_alpha || x.stashes != y.stashes || x.restores != y.restores {
            same = false
            break
        }
    }
    testing.expect(t, same)
    if len(a.extra.ride.rows) > 0 && len(b.extra.ride.rows) > 0 {
        x, y := a.extra.ride.rows[len(a.extra.ride.rows) - 1], b.extra.ride.rows[len(b.extra.ride.rows) - 1]
        testing.expect(t, linalg.length(x.pos - y.pos) == 0)
    }
}
