package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

@(private="file")
grid_from :: proc(rows: []string) -> engine.Nav_Grid {
    g := engine.nav_grid_make(len(rows[0]), len(rows))
    for row, y in rows {
        for ch, x in row {
            switch ch {
            case '#': engine.nav_set(&g, {x, y}, engine.NAV_BLOCKED)
            case '~': engine.nav_set(&g, {x, y}, 8) // mud
            }
        }
    }
    return g
}

@(private="file")
path_cost :: proc(g: ^engine.Nav_Grid, p: [][2]int) -> f32 {
    c: f32
    for i in 1 ..< len(p) {
        d := p[i] - p[i - 1]
        c += (d.x != 0 && d.y != 0 ? math.SQRT_TWO : 1) * f32(engine.nav_cost(g, p[i]))
    }
    return c
}

@(test)
test_nav_astar_maze_corners_and_weights :: proc(t: ^testing.T) {
    g := grid_from({
        "..........",
        ".########.",
        ".#......#.",
        ".#.####.#.",
        ".#.#..#.#.",
        "......#...",
        "####..####",
        "..~~~~~~..",
        "..........",
    })
    defer engine.nav_grid_destroy(&g)
    // into the walled pocket at (4, 4): from the top the only way in is (2, 5) -> (3, 5)
    p, ok := engine.nav_find_path(&g, {0, 0}, {4, 4})
    defer delete(p)
    testing.expect(t, ok && p[0] == {0, 0} && p[len(p) - 1] == {4, 4})
    for i in 1 ..< len(p) {
        d := p[i] - p[i - 1]
        testing.expect(t, abs(d.x) <= 1 && abs(d.y) <= 1 && engine.nav_cost(&g, p[i]) != engine.NAV_BLOCKED)
        if d.x != 0 && d.y != 0 { // never through a wall corner
            testing.expect(t, engine.nav_cost(&g, {p[i - 1].x + d.x, p[i - 1].y}) != 0 && engine.nav_cost(&g, {p[i - 1].x, p[i - 1].y + d.y}) != 0)
        }
    }
    // mud row: going around (row 8) beats wading through row 7
    q, ok2 := engine.nav_find_path(&g, {0, 7}, {9, 7})
    defer delete(q)
    testing.expect(t, ok2)
    mud := 0
    for c in q { if engine.nav_cost(&g, c) == 8 { mud += 1 } }
    testing.expectf(t, mud == 0, "path waded through %d mud cells", mud)
    // the A* cost equals the flow field's distance (both optimal)
    f := engine.nav_flow_build(&g, {9, 7})
    defer engine.nav_flow_destroy(&f)
    testing.expectf(t, abs(path_cost(&g, q[:]) - f.dist[7 * g.w + 0]) < 1e-3, "astar %v flow %v", path_cost(&g, q[:]), f.dist[7 * g.w])
    // unreachable and blocked goals
    engine.nav_set(&g, {2, 5}, engine.NAV_BLOCKED)
    r, ok3 := engine.nav_find_path(&g, {0, 0}, {4, 4})
    defer delete(r)
    testing.expect(t, !ok3 && len(r) == 0)
    s, ok4 := engine.nav_find_path(&g, {0, 0}, {1, 1})
    defer delete(s)
    testing.expect(t, !ok4)
}

@(test)
test_nav_smooth_and_flow :: proc(t: ^testing.T) {
    g := engine.nav_grid_make(30, 20, 0.5, {-5, 10})
    defer engine.nav_grid_destroy(&g)
    for y in 0 ..< 15 { engine.nav_set(&g, {15, y}, engine.NAV_BLOCKED) } // a wall with a gap at the bottom
    p, ok := engine.nav_find_path(&g, {2, 2}, {28, 2})
    defer delete(p)
    testing.expect(t, ok)
    sm := engine.nav_smooth_path(&g, p[:])
    defer delete(sm)
    testing.expectf(t, len(sm) >= 3 && len(sm) <= 5 && len(sm) < len(p), "smoothed %d of %d", len(sm), len(p))
    testing.expect(t, sm[0] == engine.nav_cell_center(&g, {2, 2}) && sm[len(sm) - 1] == engine.nav_cell_center(&g, {28, 2}))
    for i in 1 ..< len(sm) {
        testing.expect(t, engine.nav_line_clear(&g, engine.nav_cell_of(&g, sm[i - 1]), engine.nav_cell_of(&g, sm[i])))
    }
    // every reachable cell's flow leads to the goal
    f := engine.nav_flow_build(&g, {28, 2})
    defer engine.nav_flow_destroy(&f)
    for y in 0 ..< g.h {
        for x in 0 ..< g.w {
            if engine.nav_cost(&g, {x, y}) == engine.NAV_BLOCKED { continue }
            c := [2]int{x, y}
            for _ in 0 ..< 200 {
                if c == f.goal { break }
                d := f.dir[c.y * g.w + c.x]
                testing.expect(t, d != {0, 0})
                c += {int(d.x), int(d.y)}
            }
            testing.expectf(t, c == f.goal, "cell %v never reached the goal", [2]int{x, y})
        }
    }
    v := engine.nav_flow_sample(&g, &f, engine.nav_cell_center(&g, {2, 2}))
    testing.expect(t, abs(math.sqrt(v.x * v.x + v.y * v.y) - 1) < 1e-4)
}

// Bake from a collision world: flat ground with a crate (blocked) and a steep
// ramp (blocked by slope) - the path goes around both.
@(test)
test_nav_bake_from_collision :: proc(t: ^testing.T) {
    tris: [dynamic]engine.R3D_Tri
    box :: proc(out: ^[dynamic]engine.R3D_Tri, lo, hi: [3]f32) {
        c := [8][3]f32{{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z}, {lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z}}
        faces := [6][4]int{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 4, 7, 3}, {1, 2, 6, 5}, {3, 7, 6, 2}, {0, 1, 5, 4}}
        for f in faces {
            append(out, engine.r3d_tri_make(c[f[0]], c[f[1]], c[f[2]], 1), engine.r3d_tri_make(c[f[0]], c[f[2]], c[f[3]], 1))
        }
    }
    box(&tris, {-20, -1, -20}, {20, 0, 20})
    box(&tris, {-1, 0, -6}, {1, 2, 6}) // a 2 m high wall across x = 0, z -6..6
    w: engine.R3D_Collision_World
    engine.r3d_world_add_mesh(&w, tris)
    defer engine.r3d_world_destroy(&w)
    g := engine.nav_grid_make(40, 40, 1, {-20, -20})
    defer engine.nav_grid_destroy(&g)
    engine.nav_grid_bake(&g, &w, 1, top = 50)
    testing.expect(t, engine.nav_cost(&g, engine.nav_cell_of(&g, {0, 0})) == engine.NAV_BLOCKED) // on the wall top: slope edge
    testing.expect(t, engine.nav_cost(&g, engine.nav_cell_of(&g, {-8, 0})) != engine.NAV_BLOCKED)
    testing.expect(t, abs(g.height[engine.nav_cell_of(&g, {-8, 0}).y * g.w + engine.nav_cell_of(&g, {-8, 0}).x]) < 1e-3)
    p, ok := engine.nav_find_path(&g, engine.nav_cell_of(&g, {-8, 0}), engine.nav_cell_of(&g, {8, 0}))
    defer delete(p)
    testing.expect(t, ok)
    detour := false
    for c in p {
        wp := engine.nav_cell_center(&g, c)
        testing.expect(t, !(abs(wp.x) < 1.5 && abs(wp.y) < 6.5)) // never over the wall
        if abs(wp.y) > 6 { detour = true }
    }
    testing.expect(t, detour)
}
