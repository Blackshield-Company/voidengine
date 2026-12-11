package voidengine_test

// The interactive --onfoot step path (onfoot_interactive -> step_with_ride)
// driven headless on the fixture course: holding one direction must never
// turn the follow camera on its own, and the parked horse must stay put.

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"
import onfoot "../examples/templar_valley/onfoot"

@(test)
test_onfoot_interactive_hold_left_keeps_camera_and_horse :: proc(t: ^testing.T) {
    fx: onfoot.Fixture
    onfoot.fixture_init(&fx)
    defer onfoot.fixture_destroy(&fx)
    r: onfoot.Run
    defer onfoot.run_destroy(&r)
    config := onfoot.Ride_Route_Config{fixture = &fx, world = &fx.world, heightfield = &fx.hf, occlusion = &fx.occ}
    onfoot.ride_run_init(&r, "onfoot", config)
    ops := [?]onfoot.Op{onfoot.ride_reset_local(-55, -2), onfoot.ride_horse_local(-55, 0, -math.PI / 2), onfoot.idle(0.5)}
    testing.expect(t, onfoot.run_ops(&r, ops[:]))
    e := &r.extra.ride
    testing.expect(t, e.keeper.horse != nil)
    if e.keeper.horse == nil { return }
    yaw0 := engine.r3d_follow_displayed_yaw(&r.cam)
    horse0 := e.keeper.horse.pos
    op := onfoot.Op{kind = .Hold, seg = "play"}
    // 10 s of keyboard A (camera-relative left), run held for half of it
    for i in 0 ..< 600 {
        mv := engine.r3d_radial_deadzone({-1, 0}, 0.2)
        onfoot.step_with_ride(&r, &op, mv, i >= 300, true, {})
        testing.expect(t, e.keeper.horse != nil)
        if e.keeper.horse == nil { return }
        testing.expectf(t, abs(engine.r3d_follow_displayed_yaw(&r.cam) - yaw0) < 1e-5, "camera yaw drifted at step %d", i)
        testing.expectf(t, e.ride.state == .On_Foot, "rider left the on-foot state at step %d", i)
        if abs(engine.r3d_follow_displayed_yaw(&r.cam) - yaw0) >= 1e-5 { return }
    }
    h := e.keeper.horse
    testing.expectf(t, linalg.length(h.pos.xz - horse0.xz) < 0.05, "parked horse moved %v -> %v", horse0, h.pos)
    testing.expectf(t, h.speed < 0.01 && h.gait != .Gallop, "parked horse gait=%v speed=%.3f", h.gait, h.speed)
    testing.expectf(t, h.anim.gallop_weight < 0.01 && h.anim_key.gait != .Gallop, "parked horse animates key=%v gallop_w=%.3f rate=%.3f", h.anim_key, h.anim.gallop_weight, h.anim.rate)
    // the knight actually walked left in camera space
    testing.expect(t, linalg.length(r.kcc.pos.xz - engine.r3d_follow_camera_position(&r.cam).xz) > 0)
}

@(test)
test_onfoot_interact_away_from_horse_keeps_moving :: proc(t: ^testing.T) {
    fx: onfoot.Fixture
    onfoot.fixture_init(&fx)
    defer onfoot.fixture_destroy(&fx)
    r: onfoot.Run
    defer onfoot.run_destroy(&r)
    config := onfoot.Ride_Route_Config{fixture = &fx, world = &fx.world, heightfield = &fx.hf, occlusion = &fx.occ}
    onfoot.ride_run_init(&r, "onfoot", config)
    // horse 20 m away: E cannot mount
    ops := [?]onfoot.Op{onfoot.ride_reset_local(-55, -2), onfoot.ride_horse_local(-35, 0, -math.PI / 2), onfoot.idle(0.5)}
    testing.expect(t, onfoot.run_ops(&r, ops[:]))
    op := onfoot.Op{kind = .Hold, seg = "play"}
    for _ in 0 ..< 30 { onfoot.step_with_ride(&r, &op, {0, 1}, false, true, {}) }
    before := r.kcc.pos
    onfoot.step_with_ride(&r, &op, {0, 1}, false, true, {interact = true})
    testing.expectf(t, linalg.length(r.kcc.pos.xz - before.xz) > 0.01, "knight froze on an interact press away from the horse")
    testing.expect(t, r.extra.ride.ride.state == .On_Foot)
}
