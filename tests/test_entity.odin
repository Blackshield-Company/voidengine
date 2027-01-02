package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
ENT_SCENE :: `{"format":"void.scene","version":1,"nodes":[` +
    `{"id":1,"parent":0,"name":"Cart","transform":{"pos":[10,0,0],"rot_deg":[0,90,0],"scale":[1,1,1]},"props":[{"key":"kind","type":"string","value":"vehicle"},{"key":"speed","type":"float","value":2.5}]},` +
    `{"id":2,"parent":1,"name":"Lamp","transform":{"pos":[0,2,1],"rot_deg":[0,0,0],"scale":[1,1,1]},"props":[{"key":"kind","type":"string","value":"light"},{"key":"color","type":"vec3","value":[1,0.5,0.25]},{"key":"on","type":"bool","value":true}]},` +
    `{"id":3,"parent":0,"name":"Crate","transform":{"pos":[-3,0,4],"rot_deg":[0,0,0],"scale":[1,1,1]},"props":[{"key":"kind","type":"string","value":"prop"},{"key":"count","type":"int","value":3}]}` +
    `],"assets":[]}`

@(private="file") Ent_Test_Light :: struct { color: [3]f32 }

@(private="file")
near3 :: proc(a, b: [3]f32) -> bool {
    d := a - b
    return abs(d.x) < 1e-4 && abs(d.y) < 1e-4 && abs(d.z) < 1e-4
}

@(test)
test_entity_spawn_scene :: proc(t: ^testing.T) {
    w: engine.Ent_World
    engine.ent_world_init(&w)
    defer engine.ent_world_destroy(&w)
    doc, err := engine.scene_doc_parse(ENT_SCENE)
    testing.expect_value(t, err, "")
    testing.expect_value(t, engine.ent_spawn_scene(&w, &doc), 3)
    // the document goes away; the entities keep names and props
    lamp_world := engine.scene_doc_pos(engine.scene_doc_find(&doc, "Lamp"))
    engine.scene_doc_destroy(&doc)

    cart, lamp, crate := engine.ent_find(&w, "Cart"), engine.ent_find(&w, "Lamp"), engine.ent_find(&w, "Crate")
    testing.expect(t, engine.ent_alive(&w, cart) && engine.ent_alive(&w, lamp) && engine.ent_alive(&w, crate))
    testing.expect_value(t, engine.ent_from_node(&w, 2), lamp)
    testing.expect_value(t, engine.ent_parent(&w, lamp), cart)
    testing.expect_value(t, engine.ent_info(&w, lamp).depth, 1)
    testing.expect_value(t, engine.ent_name(&w, crate), "Crate")
    testing.expect_value(t, engine.ent_prop_f32(&w, cart, "speed"), 2.5)
    testing.expect_value(t, engine.ent_prop_int(&w, crate, "count"), 3)
    testing.expect_value(t, engine.ent_prop_bool(&w, lamp, "on"), true)
    testing.expect_value(t, engine.ent_prop_string(&w, lamp, "kind"), "light")
    testing.expect_value(t, engine.ent_prop_f32(&w, lamp, "missing", 7), 7)
    testing.expect(t, near3(engine.ent_prop_vec3(&w, lamp, "color"), {1, 0.5, 0.25}))
    // the child composes its parent: yaw 90 turns its +Z offset into +X
    testing.expect(t, near3(engine.ent_pos(&w, lamp), lamp_world))
    testing.expect(t, near3(engine.ent_pos(&w, lamp), {11, 2, 0}))

    // game components join on kind
    for e in engine.ent_with_kind(&w, "light", context.temp_allocator) {
        engine.ecs_add(&w.ecs, e, Ent_Test_Light{engine.ent_prop_vec3(&w, e, "color")})
    }
    testing.expect_value(t, engine.ecs_count(&w.ecs, Ent_Test_Light), 1)
    testing.expect(t, engine.ecs_has(&w.ecs, lamp, Ent_Test_Light))
    all := engine.ent_all(&w, context.temp_allocator)
    testing.expect_value(t, len(all), 3)
    testing.expect_value(t, all[0], cart)
}

@(test)
test_entity_transforms_and_lifetime :: proc(t: ^testing.T) {
    w: engine.Ent_World
    engine.ent_world_init(&w)
    defer engine.ent_world_destroy(&w)
    root := engine.ent_spawn(&w, "Root", {pos = {1, 0, 0}, scale = {1, 1, 1}})
    kid := engine.ent_spawn(&w, "Kid", {pos = {0, 0, 2}, scale = {1, 1, 1}}, root)
    testing.expect(t, near3(engine.ent_pos(&w, kid), {1, 0, 2}))
    // moving the parent moves the child
    engine.ent_set_pos(&w, root, {5, 1, 0})
    testing.expect(t, near3(engine.ent_pos(&w, kid), {5, 1, 2}))
    // editing a local directly, then recomposing everything
    engine.ent_transform(&w, kid).local.pos = {0, 0, -1}
    engine.ent_update_transforms(&w)
    testing.expect(t, near3(engine.ent_pos(&w, kid), {5, 1, -1}))
    // props set by code
    testing.expect(t, engine.ent_set_prop(&w, kid, "hp", f64(12)))
    testing.expect(t, engine.ent_set_prop(&w, kid, "tag", "scout"))
    testing.expect_value(t, engine.ent_prop_f32(&w, kid, "hp"), 12)
    testing.expect_value(t, engine.ent_prop_string(&w, kid, "tag"), "scout")

    // 2D: pos.xy and rot_deg.z
    sprite := engine.ent_spawn(&w, "Sprite", {pos = {3, 4, 0}, rot_deg = {0, 0, 90}, scale = {1, 1, 1}})
    testing.expect_value(t, engine.ent_pos2d(&w, sprite), [2]f32{3, 4})
    testing.expect(t, abs(engine.ent_angle2d(&w, sprite) - 1.5707964) < 1e-4)
    engine.ent_set_pos2d(&w, sprite, {-2, 8})
    testing.expect_value(t, engine.ent_pos2d(&w, sprite), [2]f32{-2, 8})

    // destroying a parent destroys the subtree; names free up; ids go stale
    testing.expect(t, engine.ent_destroy(&w, root))
    testing.expect(t, !engine.ent_alive(&w, kid))
    testing.expect_value(t, engine.ent_find(&w, "Kid"), engine.Ecs_Entity{})
    testing.expect(t, !engine.ent_destroy(&w, kid))
    again := engine.ent_spawn(&w, "Kid")
    testing.expect_value(t, engine.ent_find(&w, "Kid"), again)
    testing.expect(t, again != kid)
    testing.expect_value(t, w.ecs.alive, 2)
}
