package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
RECIPES := [?]engine.Craft_Recipe{
    {id = "axe", name = "Stone axe", inputs = {{"wood", 3}, {"stone", 2}, {}, {}}, output = {"axe", 1}},
    {id = "stew", name = "Berry stew", inputs = {{"berries", 2}, {}, {}, {}}, output = {"stew", 1}, station = "campfire"},
    {id = "rope", name = "Rope", inputs = {{"fibre", 3}, {}, {}, {}}, output = {"rope", 2}},
}

@(test)
test_craft_recipes :: proc(t: ^testing.T) {
    inv: engine.Inventory
    defer engine.inventory_destroy(&inv)
    engine.inventory_add(&inv, "wood", 2)
    engine.inventory_add(&inv, "stone", 5)
    // missing wood: nothing changes
    testing.expect_value(t, engine.craft_check(&inv, RECIPES[0]), engine.Craft_Check.Missing)
    testing.expect(t, !engine.craft_make(&inv, RECIPES[0]))
    testing.expect_value(t, engine.inventory_count(&inv, "wood"), 2)
    testing.expect_value(t, engine.inventory_count(&inv, "stone"), 5)
    m := engine.craft_missing(&inv, RECIPES[0])
    testing.expect(t, m[0].id == "wood" && m[0].count == 1 && m[1].count == 0)
    // enough: all inputs taken, the output added
    engine.inventory_add(&inv, "wood", 1)
    testing.expect(t, engine.craft_make(&inv, RECIPES[0]))
    testing.expect_value(t, engine.inventory_count(&inv, "wood"), 0)
    testing.expect_value(t, engine.inventory_count(&inv, "stone"), 3)
    testing.expect_value(t, engine.inventory_count(&inv, "axe"), 1)
    // a station recipe: only with the station in reach
    engine.inventory_add(&inv, "berries", 4)
    testing.expect_value(t, engine.craft_check(&inv, RECIPES[1]), engine.Craft_Check.No_Station)
    testing.expect(t, !engine.craft_make(&inv, RECIPES[1], {"bench"}))
    testing.expect(t, engine.craft_make(&inv, RECIPES[1], {"bench", "campfire"}))
    testing.expect_value(t, engine.inventory_count(&inv, "berries"), 2)
    // an output count above one
    engine.inventory_add(&inv, "fibre", 3)
    testing.expect(t, engine.craft_make(&inv, RECIPES[2]))
    testing.expect_value(t, engine.inventory_count(&inv, "rope"), 2)
    // what can be made now
    avail := make([dynamic]int)
    defer delete(avail)
    engine.craft_available(&inv, RECIPES[:], {"campfire"}, &avail)
    testing.expect(t, len(avail) == 1 && avail[0] == 1) // only the stew (2 berries left)
    // Repeated ingredients are required in aggregate, not accepted one line at a time.
    repeated := engine.Craft_Recipe{id = "bundle", inputs = {{"fibre", 2}, {"fibre", 3}, {}, {}}, output = {"bundle", 1}}
    dup: engine.Inventory
    defer engine.inventory_destroy(&dup)
    engine.inventory_add(&dup, "fibre", 4)
    testing.expect_value(t, engine.craft_check(&dup, repeated), engine.Craft_Check.Missing)
    testing.expect(t, !engine.craft_make(&dup, repeated))
    testing.expect_value(t, engine.inventory_count(&dup, "fibre"), 4)
    testing.expect_value(t, engine.inventory_count(&dup, "bundle"), 0)
    engine.inventory_add(&dup, "fibre")
    testing.expect(t, engine.craft_make(&dup, repeated))
    testing.expect_value(t, engine.inventory_count(&dup, "fibre"), 0)
    testing.expect_value(t, engine.inventory_count(&dup, "bundle"), 1)
    testing.expect_value(t, engine.craft_find(RECIPES[:], "rope"), 2)
    testing.expect_value(t, engine.craft_find(RECIPES[:], "boat"), -1)
}
