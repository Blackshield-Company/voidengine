package voidengine_test

import "core:testing"
import engine "../src/core"

@(test)
test_tilemap_world_lookup_floors_negative_coords :: proc(t: ^testing.T) {
    tm := engine.tilemap_create(4, 3, 16)
    defer engine.tilemap_destroy(tm)
    engine.tilemap_set(tm, 0, 0, 1)
    engine.tilemap_set_solid(tm, 1)
    testing.expect(t, engine.tilemap_is_solid_at_world(tm, 0, 0))
    testing.expect(t, engine.tilemap_is_solid_at_world(tm, 15.9, 15.9))
    // just left of / above the map: outside, not tile 0
    testing.expect(t, !engine.tilemap_is_solid_at_world(tm, -0.5, 4))
    testing.expect(t, !engine.tilemap_is_solid_at_world(tm, 4, -3))
    testing.expect_value(t, engine.tilemap_world_to_tile(tm, -0.5), i32(-1))
    testing.expect_value(t, engine.tilemap_world_to_tile(tm, 16), i32(1))
}

@(test)
test_tilemap_get_set_bounds_and_solid_ids :: proc(t: ^testing.T) {
    tm := engine.tilemap_create(3, 2, 8)
    defer engine.tilemap_destroy(tm)
    engine.tilemap_set(tm, 2, 1, 7)
    engine.tilemap_set(tm, 9, 9, 7) // ignored
    testing.expect_value(t, engine.tilemap_get(tm, 2, 1), i32(7))
    testing.expect_value(t, engine.tilemap_get(tm, -1, 0), i32(0))
    testing.expect(t, !engine.tilemap_is_solid(tm, 2, 1))
    engine.tilemap_set_solid(tm, 7)
    testing.expect(t, engine.tilemap_is_solid(tm, 2, 1))
    engine.tilemap_set_solid(tm, 7, false)
    testing.expect(t, !engine.tilemap_is_solid(tm, 2, 1))
    engine.tilemap_set_solid(tm, 0) // id 0 is never solid
    testing.expect(t, !engine.tilemap_is_solid(tm, 0, 0))
}

@(test)
test_tilemap_collide_box_left_of_map :: proc(t: ^testing.T) {
    tm := engine.tilemap_create(4, 4, 16)
    defer engine.tilemap_destroy(tm)
    for y in 0 ..< i32(4) { engine.tilemap_set(tm, 0, y, 1) }
    engine.tilemap_set_solid(tm, 1)
    s := engine.Scene{}
    e := engine.entity_create(&s)
    defer engine.scene_cleanup(&s)
    tr := new(engine.Transform)
    co := new(engine.Collider)
    co.width, co.height = 8, 8
    engine.entity_add_component(e, engine.Transform, tr)
    engine.entity_add_component(e, engine.Collider, co)
    // box spans x = -14..-6: entirely left of the map
    tr.position = {-10, 20}
    testing.expect(t, !engine.tilemap_collide(e, tm))
    // overlapping the solid first column
    tr.position = {4, 20}
    testing.expect(t, engine.tilemap_collide(e, tm))
}
