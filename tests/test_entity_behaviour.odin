package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
BEH_SCENE :: `{"format":"void.scene","version":1,"nodes":[` +
    `{"id":1,"parent":0,"name":"A","transform":{"pos":[0,1,0],"rot_deg":[0,10,0],"scale":[1,1,1]},"props":[{"key":"behaviour","type":"string","value":"counter, spin ghost"},{"key":"counter.step","type":"int","value":2},{"key":"spin.deg_per_s","type":"float","value":90}]},` +
    `{"id":2,"parent":0,"name":"B","transform":{"pos":[0,0,0],"rot_deg":[0,0,0],"scale":[1,1,1]},"props":[{"key":"behaviour","type":"string","value":"counter bob"},{"key":"step","type":"int","value":5},{"key":"height","type":"float","value":0.5},{"key":"hz","type":"float","value":0.25}]},` +
    `{"id":3,"parent":0,"name":"C","transform":{"pos":[0,0,0],"rot_deg":[0,0,0],"scale":[1,1,1]},"props":[]}` +
    `],"assets":[]}`

@(private="file") Beh_Counter :: struct { n: int }

@(private="file")
Beh_Game :: struct {
    trace:   [dynamic]string,
    stopped: int,
}

@(private="file")
counter_start :: proc(ctx: ^engine.Ent_Behaviour_Ctx) {
    engine.ecs_add(&ctx.w.ecs, ctx.e, Beh_Counter{})
    g := (^Beh_Game)(ctx.user)
    append(&g.trace, "start")
}

@(private="file")
counter_update :: proc(ctx: ^engine.Ent_Behaviour_Ctx) {
    c := engine.ecs_get(&ctx.w.ecs, ctx.e, Beh_Counter)
    c.n += engine.ent_behaviour_int(ctx, "step", 1)
    append(&(^Beh_Game)(ctx.user).trace, engine.ent_name(ctx.w, ctx.e))
}

// "new code" after a reload: same name, different proc, same state
@(private="file")
counter_update_v2 :: proc(ctx: ^engine.Ent_Behaviour_Ctx) {
    c := engine.ecs_get(&ctx.w.ecs, ctx.e, Beh_Counter)
    c.n += 100
}

@(private="file")
counter_stop :: proc(ctx: ^engine.Ent_Behaviour_Ctx) { (^Beh_Game)(ctx.user).stopped += 1 }

@(private="file")
beh_setup :: proc(t: ^testing.T, w: ^engine.Ent_World, reg: ^engine.Ent_Behaviour_Registry) {
    engine.ent_world_init(w)
    doc, err := engine.scene_doc_parse(BEH_SCENE)
    testing.expect_value(t, err, "")
    engine.ent_spawn_scene(w, &doc)
    engine.scene_doc_destroy(&doc)
    engine.ent_behaviour_registry_init(reg)
    engine.ent_behaviours_register_builtin(reg)
    engine.ent_behaviour_register(reg, "counter", {start = counter_start, update = counter_update, stop = counter_stop})
}

@(test)
test_entity_behaviours_from_props :: proc(t: ^testing.T) {
    w: engine.Ent_World
    reg: engine.Ent_Behaviour_Registry
    beh_setup(t, &w, &reg)
    defer engine.ent_world_destroy(&w)
    defer engine.ent_behaviour_registry_destroy(&reg)
    g: Beh_Game
    defer delete(g.trace)

    testing.expect_value(t, engine.ent_behaviours_attach_from_props(&w), 5) // counter spin ghost + counter bob
    a, b, c := engine.ent_find(&w, "A"), engine.ent_find(&w, "B"), engine.ent_find(&w, "C")
    testing.expect(t, engine.ent_behaviour_has(&w, a, "spin"))
    testing.expect(t, !engine.ent_behaviour_has(&w, c, "counter"))
    testing.expect(t, !engine.ent_behaviour_attach(&w, a, "spin")) // once each

    engine.ent_behaviours_update(&w, &reg, 0.5, 0.5, &g)
    engine.ent_behaviours_update(&w, &reg, 0.5, 1.0, &g)
    // start once per entity, then updates in spawn order every step
    testing.expect_value(t, len(g.trace), 6)
    if len(g.trace) == 6 {
        want := [6]string{"start", "A", "start", "B", "A", "B"}
        for s, i in want { testing.expect_value(t, g.trace[i], s) }
    }
    // data: "counter.step" on A, plain "step" on B
    testing.expect_value(t, engine.ecs_get(&w.ecs, a, Beh_Counter).n, 4)
    testing.expect_value(t, engine.ecs_get(&w.ecs, b, Beh_Counter).n, 10)
    // unknown behaviours are skipped and reported once
    testing.expect_value(t, len(reg.missing), 1)
    if len(reg.missing) == 1 { testing.expect_value(t, reg.missing[0], "ghost") }
    // built-ins are functions of time: spin 90 deg/s from its rest yaw 10, bob 0.5 m at 0.25 Hz
    testing.expect(t, abs(engine.ent_transform(&w, a).local.rot_deg.y - 100) < 1e-3)
    testing.expect(t, abs(engine.ent_pos(&w, b).y - 0.5) < 1e-4) // sin(2 pi 0.25 * 1) = 1
    testing.expect(t, abs(engine.ent_pos(&w, a).y - 1) < 1e-5)   // spin leaves position alone
}

@(test)
test_entity_behaviours_reload_and_lifecycle :: proc(t: ^testing.T) {
    w: engine.Ent_World
    reg: engine.Ent_Behaviour_Registry
    beh_setup(t, &w, &reg)
    defer engine.ent_world_destroy(&w)
    defer engine.ent_behaviour_registry_destroy(&reg)
    g: Beh_Game
    defer delete(g.trace)
    engine.ent_behaviours_attach_from_props(&w)
    a, b := engine.ent_find(&w, "A"), engine.ent_find(&w, "B")
    engine.ent_behaviours_update(&w, &reg, 1, 1, &g)
    testing.expect_value(t, engine.ecs_get(&w.ecs, a, Beh_Counter).n, 2)

    // a code reload: the registry is rebuilt with new procs; entities and their state stay
    engine.ent_behaviour_registry_clear(&reg)
    engine.ent_behaviours_update(&w, &reg, 1, 2, &g) // nothing registered: nothing runs
    testing.expect_value(t, engine.ecs_get(&w.ecs, a, Beh_Counter).n, 2)
    engine.ent_behaviours_register_builtin(&reg)
    engine.ent_behaviour_register(&reg, "counter", {start = counter_start, update = counter_update_v2, stop = counter_stop})
    engine.ent_behaviours_update(&w, &reg, 1, 3, &g)
    testing.expect_value(t, engine.ecs_get(&w.ecs, a, Beh_Counter).n, 102) // not restarted: state kept
    testing.expect_value(t, engine.ecs_get(&w.ecs, b, Beh_Counter).n, 105)

    // pause, resume, detach (stop runs), restart (start runs again)
    engine.ent_behaviour_enable(&w, a, "counter", false)
    engine.ent_behaviours_update(&w, &reg, 1, 4, &g)
    testing.expect_value(t, engine.ecs_get(&w.ecs, a, Beh_Counter).n, 102)
    engine.ent_behaviour_enable(&w, a, "counter", true)
    testing.expect(t, engine.ent_behaviour_detach(&w, &reg, b, "counter", &g))
    testing.expect_value(t, g.stopped, 1)
    testing.expect(t, !engine.ent_behaviour_has(&w, b, "counter"))
    testing.expect(t, engine.ent_behaviour_has(&w, b, "bob"))
    starts := 0
    for s in g.trace { if s == "start" { starts += 1 } }
    testing.expect_value(t, starts, 2)
    engine.ent_behaviours_restart(&w)
    engine.ent_behaviours_update(&w, &reg, 1, 5, &g)
    starts = 0
    for s in g.trace { if s == "start" { starts += 1 } }
    testing.expect_value(t, starts, 3) // A restarted (B no longer has counter)
    // destroying an entity drops its behaviours
    engine.ent_destroy(&w, a)
    engine.ent_behaviours_update(&w, &reg, 1, 6, &g)
    testing.expect_value(t, engine.ecs_count(&w.ecs, engine.Ent_Behaviours), 1)
}
