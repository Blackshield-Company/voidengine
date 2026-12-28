package voidengine_test

import "core:testing"
import engine "../src/core"

// Rectangle boundaries, grid bounds and slope endpoints are the small rules
// platformer movement relies on before any integration is involved.
@(test)
test_collision2d_rect_grid_edges :: proc(t: ^testing.T) {
    r := engine.Rect2{x = 10, y = 20, w = 30, h = 40}
    testing.expect(t, engine.rect2_overlaps(r, {39, 59, 2, 2}))
    testing.expect(t, !engine.rect2_overlaps(r, {40, 20, 2, 2}), "touching edges do not overlap")
    testing.expect(t, !engine.rect2_overlaps(r, {10, 60, 2, 2}))
    testing.expect(t, !engine.rect2_overlaps(r, {0, 0, 0, 0}))
    testing.expect(t, engine.rect2_contains(r, {10, 20}))
    testing.expect(t, engine.rect2_contains(r, {39.999, 59.999}))
    testing.expect(t, !engine.rect2_contains(r, {40, 60}))
    testing.expect(t, !engine.rect2_contains({0, 0, 0, 10}, {0, 0}))

    g := engine.collision_grid_create(3, 2, 16)
    defer engine.collision_grid_destroy(&g)
    testing.expect_value(t, len(g.shapes), 6)
    testing.expect_value(t, engine.collision_grid_get(&g, 2, 1), engine.Tile_Shape.Empty)
    engine.collision_grid_set(&g, 2, 1, .Solid)
    engine.collision_grid_set(&g, -1, 0, .Solid)
    engine.collision_grid_set(&g, 3, 0, .Solid)
    engine.collision_grid_set(&g, 0, 2, .Solid)
    testing.expect_value(t, engine.collision_grid_get(&g, 2, 1), engine.Tile_Shape.Solid)
    testing.expect_value(t, engine.collision_grid_get(&g, -1, 0), engine.Tile_Shape.Empty)
    testing.expect_value(t, engine.collision_grid_get(&g, 0, 2), engine.Tile_Shape.Empty)
    g.edge_solid = true
    testing.expect_value(t, engine.collision_grid_get(&g, -1, 0), engine.Tile_Shape.Solid)
    testing.expect_value(t, engine.collision_grid_get(&g, 3, 0), engine.Tile_Shape.Solid)

    empty := engine.collision_grid_from_strings({}, 16)
    defer engine.collision_grid_destroy(&empty)
    testing.expect(t, empty.width == 0 && empty.height == 0 && len(empty.shapes) == 0)
    ragged := engine.collision_grid_from_strings({"#/", "=", "?\\"}, 16)
    defer engine.collision_grid_destroy(&ragged)
    testing.expect(t, ragged.width == 2 && ragged.height == 3)
    testing.expect_value(t, engine.collision_grid_get(&ragged, 1, 0), engine.Tile_Shape.Slope_Up_Right)
    testing.expect_value(t, engine.collision_grid_get(&ragged, 1, 1), engine.Tile_Shape.Empty)
    testing.expect_value(t, engine.collision_grid_get(&ragged, 0, 2), engine.Tile_Shape.Empty)
    testing.expect_value(t, engine.collision_grid_get(&ragged, 1, 2), engine.Tile_Shape.Slope_Up_Left)

    testing.expect_value(t, engine.slope_surface_y(.Slope_Up_Right, 2, 3, 16, 32), 64)
    testing.expect_value(t, engine.slope_surface_y(.Slope_Up_Right, 2, 3, 16, 48), 48)
    testing.expect_value(t, engine.slope_surface_y(.Slope_Up_Left, 2, 3, 16, 32), 48)
    testing.expect_value(t, engine.slope_surface_y(.Slope_Up_Left, 2, 3, 16, 48), 64)
    testing.expect_value(t, engine.slope_surface_y(.Slope_Up_Right, 2, 3, 16, -1000), 64)
    testing.expect_value(t, engine.slope_surface_y(.Slope_Up_Left, 2, 3, 16, 1000), 64)
    testing.expect_value(t, engine.slope_surface_y(.Solid, 2, 3, 16, 40), 48)
}
