package voidengine_test

import "core:testing"
import engine "../src/core"

// Non-positive removal cannot create items, huge counts do not wrap through
// the slots' i32 storage, and every public slot destination is bounds checked.
@(test)
test_inventory_nonpositive_and_huge_counts :: proc(t: ^testing.T) {
    inv: engine.Inventory
    defer engine.inventory_destroy(&inv)
    engine.inventory_add(&inv, "coin", 5)
    testing.expect(t, !engine.inventory_remove(&inv, "coin", -3))
    testing.expect_value(t, engine.inventory_count(&inv, "coin"), 5)
    testing.expect(t, engine.inventory_remove(&inv, "coin", 0))
    testing.expect_value(t, engine.inventory_count(&inv, "coin"), 5)
    testing.expect(t, !engine.inventory_remove(&inv, "missing", -1))

    db: engine.Item_Db
    defer engine.item_db_destroy(&db)
    item := engine.item_db_add(&db, {id = "coin", max_stack = 5})
    engine.item_db_add(&db, {id = "key", max_stack = 0})
    testing.expect_value(t, engine.item_db_find(&db, "key"), 1)
    testing.expect_value(t, db.items[1].max_stack, 1)
    testing.expect_value(t, engine.item_db_find(&db, "missing"), -1)

    huge_stack := engine.item_db_add(&db, {id = "many", max_stack = int(max(i32)) + 1})
    testing.expect_value(t, db.items[huge_stack].max_stack, int(max(i32)))
    wide := engine.inv_grid_make(1, 1)
    defer engine.inv_grid_destroy(&wide)
    huge_count := int(max(i32)) + 10
    testing.expect_value(t, engine.inv_grid_add(&wide, &db, i32(huge_stack), huge_count), 10)
    testing.expect_value(t, wide.slots[0].count, max(i32))

    g := engine.inv_grid_make(2, 1)
    defer engine.inv_grid_destroy(&g)
    huge := int(max(i32)) + 10
    testing.expect_value(t, engine.inv_grid_add(&g, &db, i32(item), huge), huge - 10)
    testing.expect_value(t, g.slots[0], engine.Inv_Slot{item = 0, count = 5})
    testing.expect_value(t, g.slots[1], engine.Inv_Slot{item = 0, count = 5})
    testing.expect_value(t, engine.inv_grid_count(&g, 0), 10)
    testing.expect(t, !engine.inv_grid_remove(&g, 0, -2))
    testing.expect(t, engine.inv_grid_remove(&g, 0, 0))
    testing.expect_value(t, engine.inv_grid_count(&g, 0), 10)

    empty := engine.inv_grid_make(2, 1)
    defer engine.inv_grid_destroy(&empty)
    engine.inv_grid_add(&empty, &db, 0, 5)
    move, moved := engine.inv_grid_move(&empty, &db, 0, 1, huge)
    testing.expect_value(t, move, engine.Inv_Move.Moved)
    testing.expect_value(t, moved, 5)
    testing.expect_value(t, empty.slots[0], engine.INV_EMPTY)
    testing.expect_value(t, empty.slots[1].count, 5)

    split := engine.inv_grid_make(2, 1)
    defer engine.inv_grid_destroy(&split)
    engine.inv_grid_add(&split, &db, 0, 5)
    testing.expect_value(t, engine.inv_grid_split(&split, &db, 0, len(split.slots)), -1)
    testing.expect_value(t, engine.inv_grid_split(&split, &db, 0, -100), 1)
    testing.expect(t, split.slots[0].count == 3 && split.slots[1].count == 2)
    testing.expect_value(t, engine.inv_grid_split(&split, &db, -1), -1)
    testing.expect(t, !engine.inv_grid_accepts(&split, &db, -1, 0))
    testing.expect(t, !engine.inv_grid_accepts(&split, &db, len(split.slots), 0))
}
