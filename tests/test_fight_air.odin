package voidengine_test

import "core:testing"
import engine "../src/core"

AIR_MOVES := []engine.Fight_Move{
    // 0: a launcher, 1: a quick poke with a long reach
    {startup = 2, active = 2, recovery = 4, hitbox = {{0, 0}, {1.2, 2.5}}, damage = 6, hitstun = 20, launch = {0.01, 0.12}, juggle = 1},
    {startup = 1, active = 2, recovery = 2, hitbox = {{0, 0}, {1.2, 3.0}}, damage = 3, hitstun = 12},
}

// Air fighting: a jump arcs and lands; a launcher lifts a grounded defender;
// pokes keep it in the air (no mid-air recovery, no air block) until the
// juggle limit, after which hits pass through; landing is a knockdown.
@(test)
test_fight_air_launch_juggle_knockdown :: proc(t: ^testing.T) {
    air := engine.FIGHT_AIR_DEFAULT
    j := engine.Fighter{facing = 1, move = -1, hurtbox = {{-0.3, 0}, {0.3, 1.8}}, health = 100}
    testing.expect(t, engine.fight_jump(&j, 1, air))
    testing.expect(t, !engine.fight_jump(&j, 1, air)) // not twice
    peak := f32(0)
    frames := 0
    for !engine.fight_air_step(&j, air) { peak = max(peak, j.pos.y); frames += 1; if frames > 200 { break } }
    testing.expect(t, peak > 1.4 && peak < 1.8)
    testing.expect(t, j.pos.x > 1 && j.pos.y == 0 && !j.airborne)

    a := engine.Fighter{pos = {0, 0}, facing = 1, move = -1, hurtbox = {{-0.3, 0}, {0.3, 1.8}}, health = 100}
    b := engine.Fighter{pos = {0.8, 0}, facing = -1, move = -1, hurtbox = {{-0.3, 0}, {0.3, 1.8}}, health = 100, blocking = false}
    engine.fight_start(&a, 0)
    launched := false
    for _ in 0 ..< 8 {
        ev := engine.fight_step(&a, &b, AIR_MOVES)
        engine.fight_air_step(&a, air); engine.fight_air_step(&b, air)
        if ev.a_hit { launched = true }
    }
    testing.expect(t, launched && b.airborne && b.state == .Hitstun)
    // poke it while it is up: each hit spends a juggle point, the 4th point is the last
    hits := 0
    for k := 0; k < 120 && b.airborne; k += 1 {
        if engine.fight_actionable(&a) { engine.fight_start(&a, 1) }
        ev := engine.fight_step(&a, &b, AIR_MOVES)
        if ev.a_hit { hits += 1; testing.expect(t, !ev.a_blocked) }
        b.blocking = true // holding back does nothing in the air
        engine.fight_air_step(&a, air)
        landed := engine.fight_air_step(&b, air)
        if b.airborne { testing.expect(t, b.state == .Hitstun) } // never recovers in the air
        if landed { testing.expect(t, b.stun >= air.knockdown - 1) }
        a.pos.x = b.pos.x - 0.8
    }
    testing.expect_value(t, hits, engine.FIGHT_JUGGLE_LIMIT - 1) // the launcher spent the first point
    testing.expect(t, !b.airborne)
    testing.expect_value(t, b.juggle, 0)
}
