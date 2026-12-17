package voidengine_test

import "core:testing"
import engine "../src/core"

@(test)
test_health_damage_invuln_death :: proc(t: ^testing.T) {
    h := engine.health_make(10)
    a, k := engine.health_damage(&h, 4)
    testing.expect_value(t, a, 4)
    testing.expect(t, !k)
    a, _ = engine.health_damage(&h, 4) // invulnerable for 0.4 s
    testing.expect_value(t, a, 0)
    engine.health_tick(&h, 0.5)
    engine.health_heal(&h, 100)
    testing.expect_value(t, h.hp, 10)
    a, k = engine.health_damage(&h, 25)
    testing.expect_value(t, a, 10)
    testing.expect(t, k && h.dead)
    engine.health_heal(&h, 5)
    testing.expect_value(t, h.hp, 0) // the dead stay dead
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.health_write(&w, &h)
    h2: engine.Health
    r := engine.ser_reader(w.buf[:])
    engine.health_read(&r, &h2)
    testing.expect(t, h2 == h)
}

@(test)
test_attack_timeline :: proc(t: ^testing.T) {
    def := engine.Attack_Def{windup = 0.2, active = 0.1, recovery = 0.3, damage = 3}
    a: engine.Attack_State
    testing.expect(t, engine.attack_start(&a, def))
    testing.expect(t, !engine.attack_start(&a, def)) // busy
    dt := f32(1.0 / 60)
    active_steps := 0
    steps := 0
    for engine.attack_busy(&a) && steps < 200 {
        _, hitting := engine.attack_step(&a, dt)
        if hitting { active_steps += 1 }
        steps += 1
    }
    testing.expect(t, active_steps >= 5 && active_steps <= 7) // 0.1 s at 60 Hz
    testing.expect(t, steps >= 35 && steps <= 37)              // 0.6 s total
    testing.expect_value(t, a.count, 1)
}

@(test)
test_melee_arc_hits :: proc(t: ^testing.T) {
    def := engine.Attack_Def{reach = 2, arc_deg = 90, height = 2}
    targets := []engine.R3D_Hit_Target{
        {center = {0, 1, 1.5}, radius = 0.4},   // in front: hit
        {center = {0, 1, -1.5}, radius = 0.4},  // behind: miss
        {center = {1.6, 1, 0.3}, radius = 0.4}, // side, arc widened by radius: miss (80 deg off)
        {center = {0, 1, 2.3}, radius = 0.4},   // reach + radius: hit
        {center = {0, 4, 1.0}, radius = 0.4},   // above the band: miss
        {center = {1.0, 1, 1.0}, radius = 0.4}, // 45 deg: edge of the arc: hit
    }
    mask: u64
    hits := engine.melee_arc_hits({0, 0, 0}, {0, 0, 1}, def, targets, &mask)
    testing.expect_value(t, len(hits), 3)
    testing.expect_value(t, hits[0], 0)
    testing.expect_value(t, hits[1], 3)
    testing.expect_value(t, hits[2], 5)
    again := engine.melee_arc_hits({0, 0, 0}, {0, 0, 1}, def, targets, &mask)
    testing.expect_value(t, len(again), 0) // one swing hits each target once
}

@(test)
test_triggers_enter_exit_once :: proc(t: ^testing.T) {
    trs := []engine.Trigger{
        engine.trigger_box("door", {0, 1, 5}, {1, 1, 0.5}),
        engine.trigger_sphere("relic", {3, 1, 0}, 0.5, once = true),
    }
    ev := engine.triggers_update(trs, {0, 1, 0}, 0.4)
    testing.expect_value(t, len(ev), 0)
    ev = engine.triggers_update(trs, {0, 1, 4.2}, 0.4)
    testing.expect_value(t, len(ev), 1)
    testing.expect(t, ev[0] == engine.Trigger_Event{0, .Enter})
    ev = engine.triggers_update(trs, {0, 1, 4.3}, 0.4)
    testing.expect_value(t, len(ev), 0) // still inside: no repeat
    ev = engine.triggers_update(trs, {2.4, 1, 0}, 0.4)
    testing.expect_value(t, len(ev), 2) // left the door, picked the relic
    testing.expect(t, ev[0] == engine.Trigger_Event{0, .Exit} && ev[1] == engine.Trigger_Event{1, .Enter})
    testing.expect(t, !trs[1].enabled)
    ev = engine.triggers_update(trs, {0, 1, 0}, 0.4)
    ev = engine.triggers_update(trs, {2.4, 1, 0}, 0.4)
    testing.expect_value(t, len(ev), 0) // once: gone
    testing.expect_value(t, engine.trigger_find(trs, "relic"), 1)

    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.trigger_state_write(&w, trs)
    fresh := []engine.Trigger{engine.trigger_box("door", {0, 1, 5}, {1, 1, 0.5}), engine.trigger_sphere("relic", {3, 1, 0}, 0.5, once = true)}
    r := engine.ser_reader(w.buf[:])
    testing.expect(t, engine.trigger_state_read(&r, fresh))
    testing.expect(t, !fresh[1].enabled)

    t2 := []engine.Trigger2D{engine.trigger2d_make("coin", {10, 10, 8, 8}, once = true)}
    ev = engine.triggers2d_update(t2, {0, 0, 8, 8})
    testing.expect_value(t, len(ev), 0)
    ev = engine.triggers2d_update(t2, {5, 5, 8, 8})
    testing.expect_value(t, len(ev), 1)
    testing.expect(t, !t2[0].enabled)
}

@(test)
test_inventory :: proc(t: ^testing.T) {
    inv: engine.Inventory
    defer engine.inventory_destroy(&inv)
    engine.inventory_add(&inv, "relic")
    engine.inventory_add(&inv, "coin", 5)
    engine.inventory_add(&inv, "coin", 2)
    testing.expect_value(t, engine.inventory_count(&inv, "coin"), 7)
    testing.expect(t, engine.inventory_remove(&inv, "coin", -3))
    testing.expect(t, engine.inventory_remove(&inv, "coin", 0))
    testing.expect_value(t, engine.inventory_count(&inv, "coin"), 7)
    testing.expect(t, !engine.inventory_remove(&inv, "coin", 8))
    testing.expect(t, engine.inventory_remove(&inv, "relic"))
    testing.expect_value(t, engine.inventory_count(&inv, "relic"), 0)
    testing.expect_value(t, len(inv.stacks), 1)
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.inventory_write(&w, &inv)
    inv2: engine.Inventory
    defer engine.inventory_destroy(&inv2)
    engine.inventory_add(&inv2, "junk")
    r := engine.ser_reader(w.buf[:])
    testing.expect(t, engine.inventory_read(&r, &inv2))
    testing.expect_value(t, engine.inventory_count(&inv2, "coin"), 7)
    testing.expect_value(t, engine.inventory_count(&inv2, "junk"), 0)
    truncated := engine.ser_reader(w.buf[:len(w.buf) - 1])
    testing.expect(t, !engine.inventory_read(&truncated, &inv2))
    testing.expect_value(t, engine.inventory_count(&inv2, "coin"), 7)
    testing.expect_value(t, len(inv2.stacks), 1)
}

@(test)
test_foe_brain :: proc(t: ^testing.T) {
    b := engine.foe_brain_make({0, 0, 0})
    dt := f32(1.0 / 60)
    move, atk := engine.foe_brain_step(&b, {0, 0, 0}, {0, 0, 20}, true, false, false, dt)
    testing.expect_value(t, b.state, engine.Foe_State.Idle) // too far to notice
    move, atk = engine.foe_brain_step(&b, {0, 0, 0}, {0, 0, 5}, true, false, false, dt)
    move, atk = engine.foe_brain_step(&b, {0, 0, 0}, {0, 0, 5}, true, false, false, dt)
    testing.expect_value(t, b.state, engine.Foe_State.Chase)
    testing.expect(t, move.z > 0.99)
    move, atk = engine.foe_brain_step(&b, {0, 0, 4}, {0, 0, 5}, true, false, false, dt)
    testing.expect(t, atk && b.state == .Attack)
    move, atk = engine.foe_brain_step(&b, {0, 0, 4}, {0, 0, 5}, true, false, false, dt)
    testing.expect(t, !atk) // cooldown
    // past the leash: go home
    move, atk = engine.foe_brain_step(&b, {0, 0, 17}, {0, 0, 30}, true, false, false, dt)
    testing.expect_value(t, b.state, engine.Foe_State.Return)
    testing.expect(t, move.z < -0.99)
    move, atk = engine.foe_brain_step(&b, {0, 0, 0.1}, {0, 0, 30}, false, false, false, dt)
    testing.expect_value(t, b.state, engine.Foe_State.Idle)
    move, atk = engine.foe_brain_step(&b, {0, 0, 0}, {0, 0, 1}, true, false, true, dt)
    testing.expect_value(t, b.state, engine.Foe_State.Dead)
}
