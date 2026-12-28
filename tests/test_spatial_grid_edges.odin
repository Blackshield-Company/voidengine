package voidengine_test

import "core:testing"
import engine "../src/core"

// Fixed bounds clamp outside points, query spans include exact boundaries and
// oversized worlds widen cells instead of allocating an unbounded grid.
@(test)
test_spatial_grid_fixed_bounds_and_huge_world :: proc(t: ^testing.T) {
    pts := [][2]f32{{-100, 50}, {0, 0}, {1, 0}, {4, 4}, {50, -100}}
    g: engine.Spatial_Grid
    defer engine.spatial_grid_destroy(&g)
    engine.spatial_grid_build_bounds(&g, pts, 1, {0, 0}, {4, 4})
    testing.expect_value(t, g.cell, f32(1))
    x0, y0, x1, y1 := engine.spatial_grid_span(&g, {2.5, 2.5}, 1)
    testing.expect(t, x0 == 1 && y0 == 1 && x1 == 3 && y1 == 3)

    queries := []struct{p: [2]f32, r: f32, skip: int}{{{0, 0}, 0, -1}, {{0.5, 0}, 0.5, -1}, {{2, 2}, 100, 2}, {{-100, 50}, 0, -1}}
    actual, expected: [dynamic]i32
    defer { delete(actual); delete(expected) }
    for q in queries {
        engine.spatial_grid_query(&g, pts, q.p, q.r, &actual, q.skip)
        engine.spatial_query_brute(pts, q.p, q.r, &expected, q.skip)
        testing.expect_value(t, len(actual), len(expected))
        for i in 0 ..< min(len(actual), len(expected)) { testing.expect_value(t, actual[i], expected[i]) }
    }

    huge_pts := [][2]f32{{-1e9, -1e9}, {1e9, 1e9}, {0, 0}}
    huge: engine.Spatial_Grid
    defer engine.spatial_grid_destroy(&huge)
    engine.spatial_grid_build(&huge, huge_pts, 0)
    testing.expect(t, huge.cell >= 0.001 && huge.w > 0 && huge.h > 0)
    testing.expect(t, huge.w * huge.h <= engine.SPATIAL_GRID_MAX_CELLS)
    engine.spatial_grid_query(&huge, huge_pts, {0, 0}, 1, &actual)
    testing.expect_value(t, len(actual), 1)
    testing.expect(t, len(actual) == 1 && actual[0] == 2)

    empty: engine.Spatial_Grid
    defer engine.spatial_grid_destroy(&empty)
    engine.spatial_grid_build(&empty, nil, 0)
    engine.spatial_grid_query(&empty, nil, {0, 0}, 10, &actual)
    testing.expect_value(t, len(actual), 0)
    testing.expect_value(t, engine.spatial_grid_nearest(&empty, nil, {0, 0}, 10), -1)
}
