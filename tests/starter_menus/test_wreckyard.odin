package voidengine_test

// The arena starter (examples/wreckyard): a hard hit on cover breaks pieces
// loose into the debris pool and hurts the car, a ram hurts the car hit
// side-on more than the nose that hit it, the barrier holds the cars in; the
// pilots win and lose and reruns are identical; a wall's base knocked out
// breaks the same way twice and the support graph lets go of the rest; whole
// rounds play through the game's own bindings.

import "core:math"
import "core:testing"
import wy "../../examples/wreckyard"
import ve "voidengine:core"

@(test)
test_wreckyard_cover_rams_and_barrier :: proc(t: ^testing.T) {
    s := new(wy.Sim)
    defer free(s)
    wy.sim_init(s, 2)
    defer wy.sim_destroy(s)
    // car 1 drives fast into the first wall, square on
    st := s.fw.structures[0]
    side := ve.r3d_quat_rotate(st.rot, [3]f32{0, 0, 1})
    c := &s.cars[1]
    c.v.pos = st.pos + side * 4 + {0, 0.75 - st.pos.y, 0}
    // face the wall: forward = (sin yaw, 0, cos yaw) = -side
    c.v.yaw = math.atan2(-side.x, -side.z)
    c.v.vx = 16
    for &o, i in s.cars { if i != 1 { o.v.pos = {f32(i) * 8 - 20, 0.75, -30} } } // the others out of the way
    hp := c.hp
    broke_at := -1
    for k in 0 ..< 60 {
        c.v.throttle = 1
        wy.sim_step(s, {})
        if s.fw.stats.breaks > 0 && broke_at < 0 { broke_at = k }
    }
    testing.expect(t, s.fw.stats.breaks > 0, "the hit broke pieces loose")
    testing.expect(t, s.cars[1].hp < hp, "smashing through hurts the car")
    testing.expect(t, s.fw.stats.live > 0 && s.fw.stats.live <= s.fw.desc.max_debris, "loose pieces are bodies in the debris pool")
    // a ram: car 2's nose into car 3's side
    a, b := &s.cars[2], &s.cars[3]
    b.v.pos = {10, 0.75, 20}
    b.v.yaw = 0                       // b faces +z
    a.v.pos = {10 - 3.2, 0.75, 20}
    a.v.yaw = f32(math.PI / 2)     // a faces +x, at b's side
    a.v.vx, b.v.vx = 14, 0
    ha, hb := a.hp, b.hp
    for _ in 0 ..< 20 { wy.sim_step(s, {}); if b.hp < hb { break } }
    testing.expect(t, hb - b.hp > 0, "the car hit side-on loses health")
    testing.expect(t, (ha - a.hp) < (hb - b.hp) * 0.5, "the nose that hit loses much less")
    // the barrier holds
    me := &s.cars[0]
    me.v.pos = {wy.YARD - 3, 0.75, 0}
    me.v.yaw = f32(math.PI / 2)
    me.v.vx = 20
    for _ in 0 ..< 60 { wy.sim_step(s, {throttle = 1}) }
    ok, why := wy.sim_check(s)
    testing.expect(t, ok, why)
    testing.expect(t, me.v.pos.x <= wy.YARD, "the barrier holds the car in")
}

@(test)
test_wreckyard_pilots_and_break :: proc(t: ^testing.T) {
    a := wy.play_run(1, true)
    b := wy.play_run(1, true)
    testing.expectf(t, a.outcome == .Win, "the good pilot won (%v %s at %v s)", a.outcome, a.why, a.time)
    testing.expect_value(t, a.hash, b.hash)
    bad := wy.play_run(1, false)
    testing.expect(t, bad.outcome == .Lose && bad.why == "wrecked", "the bad pilot was wrecked")
    c := wy.break_check(2)
    testing.expect(t, c.ok, c.why)
}

@(test)
test_wreckyard_input_check :: proc(t: ^testing.T) {
    c := wy.input_check(4)
    testing.expect(t, c.ok, c.why)
}
