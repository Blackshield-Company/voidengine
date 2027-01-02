package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

// 2D projectiles: a fast bullet does not tunnel through a one-tile wall, a
// bullet skips its own team, hits once per target and stops unless it
// pierces; a fan spreads evenly; lead aiming meets a moving target; aim2d
// prefers the stick, then the mouse, then the last aim; waves spawn on their
// interval and the next waits for a clear field.
@(test)
test_projectile2d_bullets_aim_waves :: proc(t: ^testing.T) {
    rows := []string{"..........", ".....#....", ".........."}
    g := engine.collision_grid_from_strings(rows, 16)
    defer engine.collision_grid_destroy(&g)
    p: engine.Projectile2D_Pool
    defer engine.projectile2d_destroy(&p)
    // 2000 px/s = 33 px per 60 Hz step: twice the wall's thickness
    engine.projectile2d_fire(&p, {8, 24}, {1, 0}, 2000, 2)
    impacts := 0
    for _ in 0 ..< 10 { impacts += len(engine.projectile2d_step(&p, &g, 1.0 / 60)) }
    testing.expect_value(t, impacts, 1)
    testing.expect_value(t, len(p.items), 0)
    testing.expect_value(t, p.wall_hits, 1)

    // teams, once per target, pierce
    targets := []engine.Circle2{{pos = {50, 8}, radius = 6, team = 0}, {pos = {70, 8}, radius = 6, team = 1}, {pos = {90, 8}, radius = 6, team = 1}}
    engine.projectile2d_fire(&p, {30, 8}, {1, 0}, 600, 2, team = 0)             // stops at the first enemy
    engine.projectile2d_fire(&p, {30, 8}, {1, 0}, 600, 2, team = 0, pierce = 1) // passes one
    hits: [dynamic]int
    defer delete(hits)
    for _ in 0 ..< 20 {
        engine.projectile2d_step(&p, nil, 1.0 / 120)
        for h in engine.projectile2d_collide(&p, targets) { append(&hits, h.target) }
    }
    testing.expectf(t, len(hits) == 3, "hits %v", hits[:])
    n1, n2 := 0, 0
    for h in hits { testing.expect(t, h != 0, "hit its own team"); if h == 1 { n1 += 1 }; if h == 2 { n2 += 1 } }
    testing.expect(t, n1 == 2 && n2 == 1)

    // fan
    clear(&p.items)
    engine.projectile2d_fire_spread(&p, {0, 0}, {0, 1}, 5, 1.0, 100)
    testing.expect_value(t, len(p.items), 5)
    a0 := math.atan2(p.items[0].vel.y, p.items[0].vel.x)
    a4 := math.atan2(p.items[4].vel.y, p.items[4].vel.x)
    testing.expect(t, abs(abs(a4 - a0) - 1.0) < 1e-4)

    // lead: a bullet fired along aim2d_lead meets the moving target
    from, pos, vel := [2]f32{0, 0}, [2]f32{200, 0}, [2]f32{0, 80}
    dir := engine.aim2d_lead(from, pos, vel, 300)
    bp := from
    closest := f32(1e9)
    for _ in 0 ..< 240 {
        bp += dir * 300 / 240
        pos += vel / 240
        d := pos - bp
        closest = min(closest, math.sqrt(d.x * d.x + d.y * d.y))
    }
    testing.expectf(t, closest < 1.5, "lead missed by %.2f", closest)

    // aim2d: stick > mouse > last
    testing.expect(t, engine.aim2d({0, 0.9}, {100, 0}, true, {0, 0}, {1, 0}) == [2]f32{0, 1})
    testing.expect(t, engine.aim2d({0.1, 0}, {0, -50}, true, {0, 0}, {1, 0}) == [2]f32{0, -1})
    testing.expect(t, engine.aim2d({0.1, 0}, {0, -50}, false, {0, 0}, {-1, 0}) == [2]f32{-1, 0})

    // waves: 3 spawns at 0.5 s, then the next wave only once the field is clear
    waves := []engine.Wave_Def{{count = 3, interval = 0.5, kind = 4}, {count = 2, interval = 0.1, kind = 5}}
    w := engine.wave_spawner_make(waves, 1)
    spawned, alive := 0, 0
    for _ in 0 ..< 60 * 4 {
        n, k, _ := engine.wave_spawner_step(&w, 1.0 / 60, alive)
        if n > 0 { testing.expect_value(t, k, u8(4)) }
        spawned += n; alive += n
    }
    testing.expect_value(t, spawned, 3)
    testing.expect_value(t, w.wave, 0) // waits: 3 alive
    alive = 0
    for _ in 0 ..< 60 * 2 {
        n, k, _ := engine.wave_spawner_step(&w, 1.0 / 60, alive)
        if n > 0 { testing.expect_value(t, k, u8(5)) }
        spawned += n
    }
    testing.expect_value(t, spawned, 5)
    testing.expect(t, engine.wave_spawner_done(&w))
}
