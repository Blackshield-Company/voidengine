package voidengine_test

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:testing"
import engine "../src/core"

@(private="file")
quad :: proc(tris: ^[dynamic]engine.R3D_Tri, a, b, c, d: [3]f32) {
    // two triangles, normal facing +y for a ground quad given a,b,c,d around it
    t1 := engine.r3d_tri_make(a, b, c, 1)
    if t1.n.y < 0 { t1 = engine.r3d_tri_make(a, c, b, 1) }
    t2 := engine.r3d_tri_make(a, c, d, 1)
    if t2.n.y < 0 { t2 = engine.r3d_tri_make(a, d, c, 1) }
    append(tris, t1, t2)
}

@(private="file")
floor_tris :: proc(tris: ^[dynamic]engine.R3D_Tri, x0, z0, x1, z1, y: f32) {
    quad(tris, {x0, y, z0}, {x0, y, z1}, {x1, y, z1}, {x1, y, z0})
}

// Closed box with outward normals.
@(private="file")
box_tris :: proc(tris: ^[dynamic]engine.R3D_Tri, lo, hi: [3]f32) {
    c := (lo + hi) * 0.5
    v := [8][3]f32{{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, lo.y, hi.z}, {lo.x, lo.y, hi.z}, {lo.x, hi.y, lo.z}, {hi.x, hi.y, lo.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z}}
    faces := [6][4]int{{0, 1, 2, 3}, {4, 5, 6, 7}, {0, 1, 5, 4}, {1, 2, 6, 5}, {2, 3, 7, 6}, {3, 0, 4, 7}}
    for f in faces {
        fc := (v[f[0]] + v[f[1]] + v[f[2]] + v[f[3]]) * 0.25
        for t in ([2][3]int{{f[0], f[1], f[2]}, {f[0], f[2], f[3]}}) {
            tri := engine.r3d_tri_make(v[t[0]], v[t[1]], v[t[2]], 1)
            out := fc - c
            if tri.n.x * out.x + tri.n.y * out.y + tri.n.z * out.z < 0 { tri = engine.r3d_tri_make(v[t[0]], v[t[2]], v[t[1]], 1) }
            append(tris, tri)
        }
    }
}

@(private="file")
BMIN :: [3]f32{-10, -1, -10}
@(private="file")
BMAX :: [3]f32{10, 6, 10}

@(private="file")
box_scene :: proc() -> [dynamic]engine.R3D_Tri {
    tris := make([dynamic]engine.R3D_Tri, context.temp_allocator)
    floor_tris(&tris, -10, -10, 10, 10, 0)
    box_tris(&tris, {-2, -0.5, -2}, {2, 2, 2})
    return tris
}

@(private="file")
on_floor :: proc(m: ^engine.Nav_Mesh, p: [3]f32) -> bool {
    // on the walkable floor connected to the outside (not the box top or its hollow inside)
    poly := engine.nav_mesh_poly_at(m, {p.x, 0, p.z}, 0.5)
    ref := engine.nav_mesh_poly_at(m, {-8, 0, -8}, 0.5)
    return poly >= 0 && ref >= 0 && m.polys[poly].island == m.polys[ref].island
}

@(test)
test_navmesh_open_floor :: proc(t: ^testing.T) {
    tris := make([dynamic]engine.R3D_Tri, context.temp_allocator)
    floor_tris(&tris, -10, -10, 10, 10, 0)
    m, ok := engine.nav_mesh_build_tris(tris[:], BMIN, BMAX)
    testing.expect(t, ok)
    defer engine.nav_mesh_destroy(&m)
    testing.expect(t, len(m.polys) > 0 && len(m.polys) < 20)
    islands := 0
    for p in m.polys { islands = max(islands, int(p.island) + 1) }
    testing.expect_value(t, islands, 1)
    testing.expect(t, on_floor(&m, {0, 0, 0}))
    testing.expect(t, !on_floor(&m, {-9.9, 0, 0})) // eroded by the agent radius at the edge
    path, found := engine.nav_mesh_find_path(&m, {-8, 0, -8}, {8, 0, 8})
    defer delete(path)
    testing.expect(t, found)
    testing.expect_value(t, len(path), 2) // nothing in the way: a straight line
    testing.expectf(t, abs(engine.nav_path_length(path[:]) - 16 * math.SQRT_TWO) < 1e-3, "length %v", engine.nav_path_length(path[:]))
}

// Reference: the same walkable cells as a grid, A* + line-of-sight smoothing.
@(private="file")
grid_reference_length :: proc(m: ^engine.Nav_Mesh, a, b: [3]f32) -> f32 {
    g := engine.nav_grid_make(m.w, m.h, m.params.cell_size, {m.origin.x, m.origin.z})
    defer engine.nav_grid_destroy(&g)
    for z in 0 ..< m.h {
        for x in 0 ..< m.w {
            lo, hi := engine.nav_mesh_column(m, x, z)
            open := false
            for ci in lo ..< hi { if abs(m.cells[ci].y) < 0.5 { open = true } }
            engine.nav_set(&g, {x, z}, open ? 1 : engine.NAV_BLOCKED)
        }
    }
    cells, ok := engine.nav_find_path(&g, engine.nav_cell_of(&g, {a.x, a.z}), engine.nav_cell_of(&g, {b.x, b.z}))
    defer delete(cells)
    if !ok { return -1 }
    pts := engine.nav_smooth_path(&g, cells[:])
    defer delete(pts)
    total: f32
    prev := [2]f32{a.x, a.z}
    for i in 1 ..< len(pts) - 1 {
        total += math.sqrt((pts[i].x - prev.x) * (pts[i].x - prev.x) + (pts[i].y - prev.y) * (pts[i].y - prev.y))
        prev = pts[i]
    }
    total += math.sqrt((b.x - prev.x) * (b.x - prev.x) + (b.z - prev.y) * (b.z - prev.y))
    return total
}

@(test)
test_navmesh_obstacle_carved_path_optimal :: proc(t: ^testing.T) {
    tris := box_scene()
    m, ok := engine.nav_mesh_build_tris(tris[:], BMIN, BMAX)
    testing.expect(t, ok)
    defer engine.nav_mesh_destroy(&m)
    // the box footprint plus the agent radius is carved out of the floor (the
    // floor surface inside the hollow box is a separate, unreachable island)
    outside := engine.nav_mesh_poly_at(&m, {5, 0, 5}, 0.3)
    inside := engine.nav_mesh_poly_at(&m, {0, 0, 0}, 0.3)
    testing.expect(t, inside < 0 || m.polys[inside].island != m.polys[outside].island)
    testing.expect(t, !on_floor(&m, {2.2, 0, 0}))
    testing.expect(t, on_floor(&m, {3.2, 0, 0}))
    // the box top is its own island (2 m up, not climbable)
    top := engine.nav_mesh_poly_at(&m, {0, 2, 0}, 0.3)
    floor := engine.nav_mesh_poly_at(&m, {5, 0, 5}, 0.3)
    testing.expect(t, top >= 0 && floor >= 0)
    if top >= 0 && floor >= 0 { testing.expect(t, m.polys[top].island != m.polys[floor].island) }

    a, b := [3]f32{-8, 0, 0.5}, [3]f32{8, 0, 0.5}
    path, found := engine.nav_mesh_find_path(&m, a, b)
    defer delete(path)
    testing.expect(t, found)
    length := engine.nav_path_length(path[:])
    // every point along the path stays on the walkable floor
    for i in 1 ..< len(path) {
        for k in 0 ..= 20 {
            p := path[i - 1] + (path[i] - path[i - 1]) * (f32(k) / 20)
            if !on_floor(&m, p) {
                testing.expectf(t, false, "segment %d leaves the mesh at %v", i, p)
                break
            }
        }
    }
    // shorter than or equal to the grid reference, and not below the true
    // optimum around the bare box (corners at +-2)
    ref := grid_reference_length(&m, a, b)
    lower := 2 * math.sqrt(f32(6 * 6 + 1.5 * 1.5)) + 4
    testing.expectf(t, length <= ref + 0.05, "navmesh %v vs grid reference %v", length, ref)
    testing.expectf(t, length >= lower, "navmesh %v below the geometric bound %v", length, lower)
    testing.expectf(t, len(path) == 4, "want start, two corners, goal: %v", path)
}

@(test)
test_navmesh_slope_and_headroom :: proc(t: ^testing.T) {
    ramp :: proc(deg: f32) -> int {
        tris := make([dynamic]engine.R3D_Tri, context.temp_allocator)
        rise := math.tan(math.to_radians(deg)) * 6
        quad(&tris, {-3, 0, -3}, {-3, 0, 3}, {3, rise, 3}, {3, rise, -3})
        m, _ := engine.nav_mesh_build_tris(tris[:], {-4, -1, -4}, {4, rise + 3, 4})
        defer engine.nav_mesh_destroy(&m)
        return len(m.cells)
    }
    testing.expect(t, ramp(30) > 0)  // walkable
    testing.expect_value(t, ramp(60), 0) // steeper than max_slope_deg (45)

    // a platform at 3 m: both the floor under it and its top are walkable (two layers);
    // a slab at 1.2 m leaves no headroom for a 1.8 m agent
    tris := make([dynamic]engine.R3D_Tri, context.temp_allocator)
    floor_tris(&tris, -10, -10, 10, 10, 0)
    box_tris(&tris, {-8, 2.8, -8}, {-1, 3, 8})  // platform (thin box)
    box_tris(&tris, {3, 1.2, -8}, {9, 1.4, 8})  // low slab
    m, ok := engine.nav_mesh_build_tris(tris[:], BMIN, BMAX)
    testing.expect(t, ok)
    defer engine.nav_mesh_destroy(&m)
    testing.expect(t, engine.nav_mesh_poly_at(&m, {-4, 0, 0}, 0.3) >= 0) // under the platform
    testing.expect(t, engine.nav_mesh_poly_at(&m, {-4, 3, 0}, 0.3) >= 0) // on it
    testing.expect(t, engine.nav_mesh_poly_at(&m, {6, 0, 0}, 0.3) < 0)   // under the low slab
    x := int((-4 - m.origin.x) / m.params.cell_size)
    z := int((0 - m.origin.z) / m.params.cell_size)
    lo, hi := engine.nav_mesh_column(&m, x, z)
    testing.expect_value(t, hi - lo, 2)
}

@(test)
test_navmesh_deterministic_save_load_cache :: proc(t: ^testing.T) {
    tris := box_scene()
    m1, _ := engine.nav_mesh_build_tris(tris[:], BMIN, BMAX)
    defer engine.nav_mesh_destroy(&m1)
    m2, _ := engine.nav_mesh_build_tris(tris[:], BMIN, BMAX)
    defer engine.nav_mesh_destroy(&m2)
    b1 := engine.nav_mesh_save(&m1, context.temp_allocator)
    b2 := engine.nav_mesh_save(&m2, context.temp_allocator)
    testing.expect(t, slice.equal(b1, b2))
    m3, lok := engine.nav_mesh_load(b1)
    testing.expect(t, lok)
    defer engine.nav_mesh_destroy(&m3)
    testing.expect(t, slice.equal(engine.nav_mesh_save(&m3, context.temp_allocator), b1))
    p1, _ := engine.nav_mesh_find_path(&m1, {-8, 0, 0.5}, {8, 0, 0.5})
    defer delete(p1)
    p3, _ := engine.nav_mesh_find_path(&m3, {-8, 0, 0.5}, {8, 0, 0.5})
    defer delete(p3)
    testing.expect(t, slice.equal(p1[:], p3[:]))
    // a truncated or damaged file is refused, never trusted
    _, tok := engine.nav_mesh_load(b1[:len(b1) / 2])
    testing.expect(t, !tok)
    bad := slice.clone(b1, context.temp_allocator)
    bad[0] = 'X'
    _, bok := engine.nav_mesh_load(bad)
    testing.expect(t, !bok)

    // cache: built and written, then loaded while the geometry is the same
    dir, _ := os.make_directory_temp("", "navcache-*", context.temp_allocator)
    defer os.remove_all(dir)
    cache := fmt.tprintf("%s/level.vnav", dir)
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    mesh_tris := make([dynamic]engine.R3D_Tri)
    for tr in tris { append(&mesh_tris, tr) }
    engine.r3d_world_add_mesh(&w, mesh_tris)
    c1, from1, ok1 := engine.nav_mesh_build_cached(&w, BMIN, BMAX, 1, engine.NAV_MESH_DEFAULTS, cache)
    defer engine.nav_mesh_destroy(&c1)
    testing.expect(t, ok1 && !from1)
    c2, from2, ok2 := engine.nav_mesh_build_cached(&w, BMIN, BMAX, 1, engine.NAV_MESH_DEFAULTS, cache)
    defer engine.nav_mesh_destroy(&c2)
    testing.expect(t, ok2 && from2)
    testing.expect(t, slice.equal(engine.nav_mesh_save(&c2, context.temp_allocator), engine.nav_mesh_save(&c1, context.temp_allocator)))
    // other parameters: a different hash, so a rebuild
    p := engine.NAV_MESH_DEFAULTS
    p.agent_radius = 0.6
    c3, from3, _ := engine.nav_mesh_build_cached(&w, BMIN, BMAX, 1, p, cache)
    defer engine.nav_mesh_destroy(&c3)
    testing.expect(t, !from3)
    testing.expect(t, c3.hash != c1.hash)
}

@(test)
test_navmesh_agents_cross :: proc(t: ^testing.T) {
    tris := box_scene()
    m, _ := engine.nav_mesh_build_tris(tris[:], BMIN, BMAX)
    defer engine.nav_mesh_destroy(&m)
    run :: proc(m: ^engine.Nav_Mesh) -> (a, b: [3]f32, steps: int, off: int) {
        x := engine.Nav_Agent{pos = {-8, 0, 0.5}, speed = 3, radius = 0.4}
        y := engine.Nav_Agent{pos = {8, 0, 0.5}, speed = 3, radius = 0.4}
        defer engine.nav_agent_destroy(&x)
        defer engine.nav_agent_destroy(&y)
        engine.nav_agent_set_target(m, &x, {8, 0, 0.5})
        engine.nav_agent_set_target(m, &y, {-8, 0, 0.5})
        all := []^engine.Nav_Agent{&x, &y}
        for steps = 0; steps < 1200 && !(x.arrived && y.arrived); steps += 1 {
            engine.nav_agent_step(m, &x, 1.0 / 60, all)
            engine.nav_agent_step(m, &y, 1.0 / 60, all)
            if !on_floor(m, x.pos) { off += 1 }
            if !on_floor(m, y.pos) { off += 1 }
        }
        return x.pos, y.pos, steps, off
    }
    a1, b1, s1, off := run(&m)
    a2, b2, s2, _ := run(&m)
    testing.expectf(t, s1 < 1200, "agents did not arrive (%d steps)", s1)
    testing.expect_value(t, off, 0)
    testing.expect(t, abs(a1.x - 8) < 0.2 && abs(b1.x + 8) < 0.2)
    testing.expect(t, a1 == a2 && b1 == b2 && s1 == s2) // deterministic
}

// 2D: a grid with a wall and one gap; the mesh path goes through the gap.
@(test)
test_navmesh_from_grid :: proc(t: ^testing.T) {
    g := engine.nav_grid_make(20, 20, 1)
    defer engine.nav_grid_destroy(&g)
    for y in 0 ..< 20 { if y != 15 { engine.nav_set(&g, {10, y}, engine.NAV_BLOCKED) } }
    m := engine.nav_mesh_from_grid(&g)
    defer engine.nav_mesh_destroy(&m)
    path, ok := engine.nav_mesh_find_path(&m, {2.5, 0, 2.5}, {17.5, 0, 2.5})
    defer delete(path)
    testing.expect(t, ok)
    through_gap := false
    for p in path { if p.z >= 15 && p.z <= 16 && p.x >= 10 && p.x <= 11 { through_gap = true } }
    testing.expectf(t, through_gap, "path %v", path)
    testing.expect(t, engine.nav_path_length(path[:]) > 25) // up to the gap and back down (straight: 15)
    // no path into a sealed room
    engine.nav_set(&g, {10, 15}, engine.NAV_BLOCKED)
    sealed := engine.nav_mesh_from_grid(&g)
    defer engine.nav_mesh_destroy(&sealed)
    p2, ok2 := engine.nav_mesh_find_path(&sealed, {2.5, 0, 2.5}, {17.5, 0, 2.5})
    defer delete(p2)
    testing.expect(t, !ok2)
}
