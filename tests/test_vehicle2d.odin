package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

// 2D driving: the car tops out at max speed and coasts down; gentle turns
// grip, full lock at speed slides, the handbrake slides sooner; bumps push
// apart. A circular track has the right length, projection offsets and
// corner speeds; laps count only going forward; the AI driver laps it
// without leaving the road.
@(test)
test_vehicle2d_grip_track_laps_ai :: proc(t: ^testing.T) {
    p := engine.VEHICLE2D_DEFAULT
    DT :: f32(1) / 120
    v := engine.Vehicle2D{}
    for _ in 0 ..< 120 * 8 { engine.vehicle2d_step(&v, &p, {throttle = 1}, engine.SURFACE_TARMAC, DT) }
    top := engine.vehicle2d_speed(&v)
    testing.expect(t, top > p.max_speed * 0.7 && top <= p.max_speed)
    testing.expect(t, abs(v.pos.y) < 0.01) // straight
    for _ in 0 ..< 120 * 2 { engine.vehicle2d_step(&v, &p, {}, engine.SURFACE_TARMAC, DT) }
    testing.expect(t, engine.vehicle2d_speed(&v) < top * 0.8)

    // slow and gentle: grips. fast and full lock: slides.
    slow := engine.Vehicle2D{vel = {60, 0}}
    for _ in 0 ..< 60 { engine.vehicle2d_step(&slow, &p, {throttle = 0.3, steer = 0.4}, engine.SURFACE_TARMAC, DT) }
    testing.expect(t, !slow.sliding)
    testing.expect(t, slow.heading > 0.1) // turned clockwise on screen (+y)
    fast := engine.Vehicle2D{vel = {220, 0}}
    slid := false
    for _ in 0 ..< 60 { engine.vehicle2d_step(&fast, &p, {throttle = 1, steer = 1}, engine.SURFACE_TARMAC, DT); slid ||= fast.sliding }
    testing.expect(t, slid)
    hb := engine.Vehicle2D{vel = {110, 0}}
    nohb := engine.Vehicle2D{vel = {110, 0}}
    hb_slid, nohb_slid := false, false
    for _ in 0 ..< 40 {
        engine.vehicle2d_step(&hb, &p, {steer = 1, handbrake = true}, engine.SURFACE_TARMAC, DT); hb_slid ||= hb.sliding
        engine.vehicle2d_step(&nohb, &p, {steer = 1}, engine.SURFACE_TARMAC, DT); nohb_slid ||= nohb.sliding
    }
    testing.expect(t, hb_slid && !nohb_slid)

    a := engine.Vehicle2D{pos = {0, 0}, vel = {50, 0}}
    b := engine.Vehicle2D{pos = {10, 0}}
    testing.expect(t, engine.vehicle2d_bump(&a, &b, 8))
    testing.expect(t, b.pos.x - a.pos.x >= 16 - 1e-3)
    testing.expect(t, b.vel.x > 0 && a.vel.x < 50)

    // a circle of radius 200, clockwise on screen
    ctrl: [24][2]f32
    for i in 0 ..< 24 { an := f32(i) / 24 * 2 * math.PI; ctrl[i] = {500 + 200 * math.cos(an), 500 + 200 * math.sin(an)} }
    tr := engine.track2d_make(ctrl[:], 30)
    defer engine.track2d_destroy(&tr)
    testing.expect(t, abs(tr.length - 2 * math.PI * 200) < 2 * math.PI * 200 * 0.01)
    pp := engine.track2d_project(&tr, {500 + 215, 500})
    testing.expect(t, abs(abs(pp.offset) - 15) < 1)
    testing.expect(t, pp.offset < 0) // outside of a clockwise circle is to the left of travel
    engine.track2d_speed_limits(&tr, 500, 1000, 300)
    want := math.sqrt(f32(500 * 200))
    testing.expect(t, abs(tr.max_v[10] - want) < want * 0.05)

    // laps: forward counts, reverse undoes, jumping across does nothing
    lap: engine.Race2D_Lap
    start, _ := engine.track2d_sample(&tr, tr.length - 5)
    engine.race2d_lap_start(&tr, &lap, start)
    testing.expect(t, lap.progress < 0)
    for s := f32(-5); s <= tr.length + 10; s += 4 {
        q, _ := engine.track2d_sample(&tr, s)
        engine.race2d_update(&tr, &lap, q, s / 100, 2)
    }
    testing.expect_value(t, lap.lap, 1)
    testing.expect(t, lap.last_lap > 0)
    for s := tr.length + 10; s > tr.length - 40; s -= 4 { q, _ := engine.track2d_sample(&tr, s); engine.race2d_update(&tr, &lap, q, 0, 2) }
    testing.expect(t, lap.progress < tr.length) // backed over the line: progress drops
    testing.expect_value(t, lap.lap, 1)         // but completed laps are not taken back

    // the AI laps the circle twice and stays on the road
    car := engine.Vehicle2D{pos = {700, 500}, heading = math.PI / 2}
    l2: engine.Race2D_Lap
    engine.race2d_lap_start(&tr, &l2, car.pos)
    worst := f32(0)
    hint := l2.hint
    time := f32(0)
    for i := 0; i < 120 * 60 && !l2.finished; i += 1 {
        ctl := engine.race2d_drive(&tr, &car, &p, {skill = 0.95, look = 24}, hint)
        engine.vehicle2d_step(&car, &p, ctl, engine.SURFACE_TARMAC, DT)
        time += DT
        engine.race2d_update(&tr, &l2, car.pos, time, 2)
        hint = l2.hint
        worst = max(worst, abs(engine.track2d_project(&tr, car.pos, hint).offset))
    }
    testing.expect(t, l2.finished)
    testing.expect(t, worst < 30)
    order: [2]int
    laps := []engine.Race2D_Lap{lap, l2}
    engine.race2d_order(laps, order[:])
    testing.expect_value(t, order[0], 1) // the finisher first
}
