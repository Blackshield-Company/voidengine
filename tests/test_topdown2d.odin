package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

// Top-down mover: diagonals are as fast as axes, friction stops it, a dash
// is faster and waits for its cooldown, knockback decays and walls stop it;
// facing maps to 4/8 directions; the melee box sits in front; seek walks
// around a wall to a target out of sight.
@(test)
test_topdown2d_mover_melee_seek :: proc(t: ^testing.T) {
    rows := []string{
        "##########",
        "#........#",
        "#........#",
        "#...#....#",
        "#...#....#",
        "#...#....#",
        "#........#",
        "##########",
    }
    g := engine.collision_grid_from_strings(rows, 16)
    defer engine.collision_grid_destroy(&g)
    p := engine.TOPDOWN_DEFAULT
    dt := f32(1.0 / 60)

    // diagonal speed == axis speed
    a := engine.Rect2{20, 20, 10, 10}
    b := engine.Rect2{20, 20, 10, 10}
    ma, mb: engine.Topdown_Mover
    for _ in 0 ..< 20 {
        engine.topdown_step(&ma, &a, &g, {1, 0}, false, p, dt)
        engine.topdown_step(&mb, &b, &g, {1, 1}, false, p, dt)
    }
    da := a.x - 20
    db := math.sqrt((b.x - 20) * (b.x - 20) + (b.y - 20) * (b.y - 20))
    testing.expectf(t, abs(da - db) < 0.5, "axis %.2f vs diagonal %.2f", da, db)
    testing.expect(t, abs(ma.vel.x - p.max_speed) < 0.01)
    // friction stops it
    for _ in 0 ..< 20 { engine.topdown_step(&ma, &a, &g, {}, false, p, dt) }
    testing.expect(t, ma.vel == {})
    testing.expect_value(t, engine.topdown_dir4(ma.facing), 0)

    // dash: faster than walking, then a cooldown
    d := engine.Rect2{20, 40, 10, 10}
    md: engine.Topdown_Mover
    md.facing = {1, 0}
    engine.topdown_step(&md, &d, &g, {}, true, p, dt)
    testing.expect_value(t, md.dashes, 1)
    testing.expectf(t, d.x - 20 > p.max_speed * dt * 2, "dash moved only %.2f", d.x - 20)
    engine.topdown_step(&md, &d, &g, {}, true, p, dt)
    testing.expect_value(t, md.dashes, 1) // still dashing / cooling down

    // knockback decays; a wall stops it
    k := engine.Rect2{60, 20, 10, 10}
    mk: engine.Topdown_Mover
    engine.topdown_knockback(&mk, {40, 25}, {65, 25}, 200)
    testing.expect(t, mk.knock.x > 199)
    x0 := k.x
    for _ in 0 ..< 60 { engine.topdown_step(&mk, &k, &g, {}, false, p, dt) }
    testing.expect(t, k.x > x0 && mk.knock == {})
    w := engine.Rect2{40, 40, 10, 10} // the wall column is x 64..80
    mw: engine.Topdown_Mover
    engine.topdown_knockback(&mw, {0, 45}, {45, 45}, 400)
    for _ in 0 ..< 30 { engine.topdown_step(&mw, &w, &g, {}, false, p, dt) }
    testing.expectf(t, w.x + w.w <= 64.01, "knocked into the wall: %v", w)
    testing.expect(t, !engine.collision_box_blocked(&g, w))

    // facing
    testing.expect_value(t, engine.topdown_dir4({0, 1}), 1)
    testing.expect_value(t, engine.topdown_dir4({-1, 0.2}), 2)
    testing.expect_value(t, engine.topdown_dir4({0.1, -1}), 3)
    testing.expect_value(t, engine.topdown_dir8({1, 1}), 1)
    testing.expect_value(t, engine.topdown_dir8({0, -1}), 6)
    testing.expect_value(t, engine.topdown_dir8({1, -1}), 7)
    // melee box in front
    body := engine.Rect2{100, 100, 10, 10}
    up := engine.topdown_melee_rect(body, {0, -1}, 12, 14)
    testing.expect(t, up == engine.Rect2{98, 88, 14, 12})
    left := engine.topdown_melee_rect(body, {-1, 0}, 12, 0)
    testing.expect(t, left == engine.Rect2{88, 100, 12, 10})

    // seek around the wall column (x 64..80, y 48..96) from its left to its right
    nav := engine.topdown_nav_from_grid(&g)
    defer engine.nav_grid_destroy(&nav)
    s := engine.Rect2{36, 60, 10, 10}
    ms: engine.Topdown_Mover
    goal := [2]f32{104, 70}
    reached := false
    for _ in 0 ..< 600 {
        dir := engine.topdown_seek(&nav, engine.topdown_centre(s), goal, 3)
        if dir == {} { reached = true; break }
        engine.topdown_step(&ms, &s, &g, dir, false, p, dt)
        testing.expect(t, !engine.collision_box_blocked(&g, s))
    }
    testing.expectf(t, reached, "seek did not arrive: %v", s)
}
