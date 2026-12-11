package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
Guard :: struct {
    sees_enemy, low_health: bool,
    chase_ticks, flee_ticks, patrol_ticks, attack_ticks: int,
    attack_left: int, // ticks an attack takes
    log: [dynamic]string,
}

@(private="file") g_of :: proc(u: rawptr) -> ^Guard { return (^Guard)(u) }
@(private="file") cond_enemy :: proc(u: rawptr, dt: f32) -> engine.Bt_Status { return g_of(u).sees_enemy ? .Success : .Failure }
@(private="file") cond_low :: proc(u: rawptr, dt: f32) -> engine.Bt_Status { return g_of(u).low_health ? .Success : .Failure }
@(private="file") act_flee :: proc(u: rawptr, dt: f32) -> engine.Bt_Status { g_of(u).flee_ticks += 1; return .Running }
@(private="file") act_patrol :: proc(u: rawptr, dt: f32) -> engine.Bt_Status { g_of(u).patrol_ticks += 1; return .Running }
@(private="file") act_chase :: proc(u: rawptr, dt: f32) -> engine.Bt_Status { g_of(u).chase_ticks += 1; return .Success }
@(private="file")
act_attack :: proc(u: rawptr, dt: f32) -> engine.Bt_Status {
    g := g_of(u)
    if g.attack_left == 0 { g.attack_left = 3 } // wind-up, strike, recover
    g.attack_left -= 1
    g.attack_ticks += 1
    if g.attack_left == 0 { append(&g.log, "attack done"); return .Success }
    return .Running
}

@(private="file")
build_guard :: proc(t: ^engine.Bt_Tree) {
    // selector (highest priority first):
    //   flee when hurt | chase then attack (attack on a 1 s cooldown) | patrol
    flee := engine.bt_sequence(t, engine.bt_condition(t, "low_health?", cond_low), engine.bt_leaf(t, "flee", act_flee))
    fight := engine.bt_sequence(t, engine.bt_condition(t, "enemy?", cond_enemy), engine.bt_leaf(t, "chase", act_chase),
        engine.bt_cooldown(t, engine.bt_leaf(t, "attack", act_attack), 1.0))
    patrol := engine.bt_leaf(t, "patrol", act_patrol)
    engine.bt_selector(t, flee, fight, patrol)
}

@(test)
test_behavior_tree_guard :: proc(t: ^testing.T) {
    tree: engine.Bt_Tree
    defer engine.bt_destroy(&tree)
    build_guard(&tree)
    g: Guard
    defer delete(g.log)
    inst: engine.Bt_Instance
    engine.bt_instance_init(&inst, &tree)
    defer engine.bt_instance_destroy(&inst)
    DT :: f32(0.25)
    // nothing around: patrol (running)
    testing.expect_value(t, engine.bt_tick(&tree, &inst, &g, DT), engine.Bt_Status.Running)
    testing.expect_value(t, g.patrol_ticks, 1)
    // enemy seen: the reactive selector leaves patrol for chase + attack;
    // the attack runs 3 ticks and the sequence resumes it without re-chasing
    g.sees_enemy = true
    for _ in 0 ..< 3 { engine.bt_tick(&tree, &inst, &g, DT) }
    testing.expect_value(t, g.attack_ticks, 3)
    testing.expectf(t, g.chase_ticks == 1, "chase re-run while attack was running: %d", g.chase_ticks)
    testing.expect_value(t, len(g.log), 1)
    // cooldown: for the next second the fight branch fails after chasing, so the guard patrols
    patrol0 := g.patrol_ticks
    engine.bt_tick(&tree, &inst, &g, DT)
    testing.expect(t, g.patrol_ticks == patrol0 + 1 && g.attack_ticks == 3)
    for _ in 0 ..< 4 { engine.bt_tick(&tree, &inst, &g, DT) }
    testing.expect(t, g.attack_ticks > 3) // cooled down: attacking again
    // hurt mid-attack: flee takes over and the running attack is aborted
    g.low_health = true
    engine.bt_tick(&tree, &inst, &g, DT)
    testing.expect_value(t, g.flee_ticks, 1)
    leaf_names := make([dynamic]string, context.temp_allocator)
    for n in inst.trace { append(&leaf_names, tree.nodes[n].name) }
    testing.expectf(t, len(leaf_names) == 2 && leaf_names[1] == "flee", "trace %v", leaf_names[:])
    // healed: the fight sequence starts from the top again (chase first), not mid-attack
    g.low_health = false
    g.attack_left = 0
    chase0 := g.chase_ticks
    engine.bt_tick(&tree, &inst, &g, 2.0) // past any cooldown
    testing.expect_value(t, g.chase_ticks, chase0 + 1)
    // the enemy vanishes mid-attack: resuming the sequence re-checks "enemy?",
    // aborts the attack and falls through to patrol in the same tick
    testing.expect(t, inst.running[tree.root])
    g.sees_enemy = false
    patrol1, attack1 := g.patrol_ticks, g.attack_ticks
    engine.bt_tick(&tree, &inst, &g, DT)
    testing.expect(t, g.patrol_ticks == patrol1 + 1 && g.attack_ticks == attack1)

    // the same tree drives a second agent independently
    g2: Guard
    defer delete(g2.log)
    inst2: engine.Bt_Instance
    engine.bt_instance_init(&inst2, &tree)
    defer engine.bt_instance_destroy(&inst2)
    engine.bt_tick(&tree, &inst2, &g2, DT)
    testing.expect(t, g2.patrol_ticks == 1 && g2.chase_ticks == 0)
}

@(private="file") ok_leaf :: proc(u: rawptr, dt: f32) -> engine.Bt_Status { (^int)(u)^ += 1; return .Success }
@(private="file") fail_leaf :: proc(u: rawptr, dt: f32) -> engine.Bt_Status { return .Failure }

@(test)
test_behavior_decorators_and_utility :: proc(t: ^testing.T) {
    tree: engine.Bt_Tree
    defer engine.bt_destroy(&tree)
    count := 0
    rep := engine.bt_repeat(&tree, engine.bt_leaf(&tree, "ok", ok_leaf), 3)
    inst: engine.Bt_Instance
    engine.bt_instance_init(&inst, &tree)
    defer engine.bt_instance_destroy(&inst)
    testing.expect_value(t, engine.bt_tick(&tree, &inst, &count, 0.1), engine.Bt_Status.Running)
    testing.expect_value(t, engine.bt_tick(&tree, &inst, &count, 0.1), engine.Bt_Status.Running)
    testing.expect_value(t, engine.bt_tick(&tree, &inst, &count, 0.1), engine.Bt_Status.Success)
    testing.expect_value(t, count, 3)
    _ = rep
    inv: engine.Bt_Tree
    defer engine.bt_destroy(&inv)
    engine.bt_succeeder(&inv, engine.bt_inverter(&inv, engine.bt_leaf(&inv, "ok", ok_leaf)))
    i2: engine.Bt_Instance
    engine.bt_instance_init(&i2, &inv)
    defer engine.bt_instance_destroy(&i2)
    testing.expect_value(t, engine.bt_tick(&inv, &i2, &count, 0.1), engine.Bt_Status.Success)
    f: engine.Bt_Tree
    defer engine.bt_destroy(&f)
    engine.bt_inverter(&f, engine.bt_leaf(&f, "no", fail_leaf))
    i3: engine.Bt_Instance
    engine.bt_instance_init(&i3, &f)
    defer engine.bt_instance_destroy(&i3)
    testing.expect_value(t, engine.bt_tick(&f, &i3, nil, 0.1), engine.Bt_Status.Success)

    // utility curves and hysteresis
    testing.expect(t, engine.utility_curve(.Linear, 0.25) == 0.25)
    testing.expect(t, engine.utility_curve(.Quadratic, 0.5) == 0.25)
    testing.expect(t, engine.utility_curve(.Inverse_Quadratic, 0.5) == 0.75)
    testing.expect(t, abs(engine.utility_curve(.Logistic, 0.5) - 0.5) < 1e-6)
    testing.expect(t, engine.utility_curve(.Step, 0.6, 0.5) == 1 && engine.utility_curve(.Step, 0.4, 0.5) == 0)
    testing.expect(t, engine.utility_curve(.Linear, 3) == 1)
    scores := []f32{0.50, 0.55, 0.20}
    testing.expect_value(t, engine.utility_pick(scores), 1)
    testing.expect_value(t, engine.utility_pick(scores, current = 0), 0)      // 0.05 better is not enough
    testing.expect_value(t, engine.utility_pick(scores, current = 2), 1)      // 0.35 better is
    testing.expect_value(t, engine.utility_pick([]f32{0.3, 0.3}), 0)          // ties: lowest index
}
