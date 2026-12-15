package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(private="file")
calm_sea :: proc(ww: ^engine.Water_World, level: f32 = 0) {
    append(&ww.bodies, engine.Water_Body{kind = .Ocean, level = level})
}

// The wave height is the sum of the sines, its slope the derivative; the same
// world point has the same height after the floating origin moves.
@(test)
test_water_waves :: proc(t: ^testing.T) {
    ww: engine.Water_World
    defer engine.water_destroy(&ww)
    engine.water_add_ocean(&ww, 2)
    ww.time = 13.25
    b := &ww.bodies[0]
    testing.expect(t, b.n_waves == 3)
    amp := f32(0)
    for i in 0 ..< b.n_waves { amp += b.waves[i].amplitude }
    for i in 0 ..< 200 {
        x, z := f32(i) * 3.7 - 300, f32(i) * -1.9 + 40
        h, ok := engine.water_height(&ww, x, z)
        testing.expect(t, ok && h >= 2 - amp - 1e-4 && h <= 2 + amp + 1e-4)
        // slope against a central difference
        _, sl := engine.water_body_height(&ww, b, x, z)
        e := f32(0.01)
        hx1, _ := engine.water_body_height(&ww, b, x + e, z)
        hx0, _ := engine.water_body_height(&ww, b, x - e, z)
        hz1, _ := engine.water_body_height(&ww, b, x, z + e)
        hz0, _ := engine.water_body_height(&ww, b, x, z - e)
        testing.expectf(t, abs((hx1 - hx0) / (2 * e) - sl.x) < 0.01 && abs((hz1 - hz0) / (2 * e) - sl.y) < 0.01, "slope %v", sl)
    }
    // a world point 30 km out, before and after a rebase
    o := engine.World_Origin{threshold = 1024, snap = 64}
    defer engine.world_origin_destroy(&o)
    engine.world_origin_add_hook(&o, engine.water_origin_hook, &ww)
    lake := engine.water_add_volume(&ww, .Lake, 5, {-10, -10, 10, 10})
    o.offset = {30_000, 0, 30_000}
    ww.offset = {30_000, 30_000}
    before := [3]f32{700, 0, -300}
    h0, _ := engine.water_height(&ww, before.x, before.z)
    shift, moved := engine.world_origin_update(&o, {1500, 0, 0})
    testing.expect(t, moved && shift.x != 0)
    after := before - shift
    h1, _ := engine.water_height(&ww, after.x, after.z)
    testing.expectf(t, abs(h0 - h1) < 1e-3, "height %v -> %v across the rebase", h0, h1)
    // the lake moved with the origin, and wins over the sea inside its rectangle
    s := engine.water_sample(&ww, 0 - shift.x, 0)
    testing.expect(t, s.ok && s.body == lake && abs(s.height - 5) < 0.06)
    s2 := engine.water_sample(&ww, 0, 0)
    testing.expect(t, s2.ok && s2.body == 0)
}

// Floating boxes settle at draft = mass / (rho * area); a body denser than
// water sinks.
@(test)
test_water_buoyancy_draft :: proc(t: ^testing.T) {
    ww: engine.Water_World
    defer engine.water_destroy(&ww)
    calm_sea(&ww)
    col: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&col)
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    half := [3]f32{1, 0.5, 2} // 8 m^2 of bottom, 1 m tall: 8000 kg floats awash
    masses := [3]f32{2000, 5000, 12000}
    ids: [3]int
    buoys: [3]engine.Water_Buoy
    for m, i in masses {
        ids[i] = engine.r3d_body_add_box(&bw, {f32(i) * 10, 1, 0}, half, m)
        buoys[i] = engine.water_buoy_box(half)
    }
    defer for &b in buoys { engine.water_buoy_destroy(&b) }
    dt := f32(1) / 60
    for _ in 0 ..< 60 * 20 {
        for i in 0 ..< 3 { engine.water_buoy_apply(&ww, &bw, ids[i], &buoys[i], dt, 9.8) }
        engine.r3d_bodies_step(&bw, &col, dt)
    }
    for i in 0 ..< 2 {
        b := bw.bodies[ids[i]]
        draft := masses[i] / (engine.WATER_RHO * 8)
        bottom := b.pos.y - half.y
        testing.expectf(t, abs(-bottom - draft) < 0.02, "mass %v: draft %v want %v", masses[i], -bottom, draft)
        testing.expectf(t, linalg.length(b.vel) < 0.05, "mass %v still moving %v", masses[i], b.vel)
        up := engine.r3d_quat_rotate(b.rot, {0, 1, 0})
        testing.expect(t, up.y > 0.99)
    }
    testing.expectf(t, bw.bodies[ids[2]].pos.y < -20, "the dense box did not sink (y %v)", bw.bodies[ids[2]].pos.y)
}

// A boat: in calm water with the rudder centred it runs straight; on the
// default sea a helm (water_boat_steer_to) holds the course against the
// waves; steering left turns it left.
@(test)
test_water_boat :: proc(t: ^testing.T) {
    step :: proc(ww: ^engine.Water_World, bw: ^engine.R3D_Body_World, col: ^engine.R3D_Collision_World, boat: ^engine.Water_Boat, dt: f32) {
        engine.water_step(ww, dt)
        engine.water_boat_step(ww, bw, boat, dt)
        engine.r3d_bodies_step(bw, col, dt)
    }
    for waves in ([2]bool{false, true}) {
        ww: engine.Water_World
        defer engine.water_destroy(&ww)
        if waves { engine.water_add_ocean(&ww, 0) } else { calm_sea(&ww) }
        col: engine.R3D_Collision_World
        defer engine.r3d_world_destroy(&col)
        bw: engine.R3D_Body_World
        engine.r3d_bodies_init(&bw)
        defer engine.r3d_bodies_destroy(&bw)
        boat := engine.water_boat_make(&bw, {0, 0.3, 0}, 0.4)
        defer engine.water_boat_destroy(&boat)
        dt := f32(1) / 60
        for _ in 0 ..< 120 { step(&ww, &bw, &col, &boat, dt) } // settle
        h0 := f32(0.4)
        p0 := bw.bodies[boat.body].pos
        boat.throttle = 1
        max_dev := f32(0)
        for _ in 0 ..< 60 * 40 {
            if waves { boat.steer = engine.water_boat_steer_to(&boat, h0) }
            step(&ww, &bw, &col, &boat, dt)
            max_dev = max(max_dev, abs(boat.heading - h0))
        }
        p1 := bw.bodies[boat.body].pos
        travel := linalg.length((p1 - p0).xz)
        dir := linalg.normalize((p1 - p0).xz)
        limit := waves ? f32(4) : f32(1)
        testing.expectf(t, max_dev < math.to_radians(limit), "waves %v: course wandered %v deg", waves, math.to_degrees(max_dev))
        testing.expectf(t, boat.speed > 5 && travel > 200, "waves %v: speed %v travel %v", waves, boat.speed, travel)
        testing.expectf(t, abs(math.atan2(dir.x, dir.y) - h0) < math.to_radians(f32(4)), "waves %v: track %v vs heading %v", waves, math.atan2(dir.x, dir.y), h0)
        b := bw.bodies[boat.body]
        testing.expectf(t, abs(b.pos.y) < 1.2, "not floating (y %v)", b.pos.y)
        // steer left 10 s
        boat.steer = 1
        for _ in 0 ..< 60 * 10 { step(&ww, &bw, &col, &boat, dt) }
        turned := boat.heading - h0
        for turned < -math.PI { turned += math.TAU }
        testing.expectf(t, turned > math.to_radians(f32(90)), "waves %v: turned %v deg", waves, math.to_degrees(turned))
        up := engine.r3d_quat_rotate(bw.bodies[boat.body].rot, {0, 1, 0})
        testing.expect(t, up.y > 0.9)
    }
}

// Walk down a beach into the sea: chest deep the character swims (feet held
// under the surface, head out), back up the beach it walks again.
@(test)
test_water_swim :: proc(t: ^testing.T) {
    ww: engine.Water_World
    defer engine.water_destroy(&ww)
    calm_sea(&ww)
    hf := engine.r3d_heightfield_make(65, 2, {0, -64})
    defer engine.r3d_heightfield_destroy(&hf)
    for j in 0 ..< 65 { for i in 0 ..< 65 { hf.heights[j * 65 + i] = 2 - f32(i) * 2 * 0.06 } } // 2 m at x = 0, -5.7 m at x = 128
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    w.hf = &hf
    w.hf_mask = 0xffffffff
    k := engine.r3d_kcc_default()
    engine.r3d_kcc_place(&k, &w, {4, 3, 0})
    dt := f32(1) / 60
    swam := false
    float_err := f32(0)
    for i in 0 ..< 60 * 30 {
        wish := engine.r3d_kcc_wish(&k, {0, 1}, true, -math.PI / 2) // toward +x (deeper)
        if engine.r3d_kcc_swim_step(&k, &w, &ww, wish, 0, dt) {
            swam = true
            if k.pos.x > 70 { float_err = max(float_err, abs(k.pos.y - -engine.KCC_SWIM_FLOAT)) }
        }
        _ = i
    }
    testing.expectf(t, swam && k.swimming && k.pos.x > 80, "swimming %v at %v", k.swimming, k.pos)
    testing.expectf(t, float_err < 0.1, "float height off by %v", float_err)
    testing.expect(t, k.swim_entries == 1)
    // back to the beach
    for _ in 0 ..< 60 * 60 {
        wish := engine.r3d_kcc_wish(&k, {0, 1}, true, math.PI / 2)
        engine.r3d_kcc_swim_step(&k, &w, &ww, wish, 0, dt)
        if k.pos.x < 6 { break }
    }
    testing.expectf(t, !k.swimming && k.on_floor && k.pos.x < 20, "on the beach: swimming %v floor %v at %v", k.swimming, k.on_floor, k.pos)
    ground := engine.r3d_hf_height(&hf, k.pos.x, k.pos.z)
    testing.expect(t, abs(k.pos.y - ground) < 0.1)
}
