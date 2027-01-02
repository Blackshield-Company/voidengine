package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"
import engine "../src/core"
import "testutil"

// A small world for the tests: 64 m cells of 16 quads, a short load radius,
// two prop kinds.
@(private="file")
test_props := [?]engine.World_Prop_Desc{
    {name = "tree", per_cell = 10, max_slope = 35, scale_min = 0.8, scale_max = 1.3, spacing = 4, radius = 0.5},
    {name = "rock", per_cell = 4, scale_min = 0.5, scale_max = 1.5, spacing = 3, radius = 1},
}

@(private="file")
test_desc :: proc() -> engine.World_Desc {
    d := engine.world_desc_default()
    d.name = "test"
    d.seed = 42
    d.cell_size = 64
    d.cell_quads = 16
    d.chunk_quads = 8
    d.load_radius = 130
    d.unload_radius = 170
    d.budget_mb = 64
    d.workers = 2
    d.origin_threshold = 512
    d.origin_snap = 64
    d.props = test_props[:]
    return d
}

@(test)
test_world_desc_parse :: proc(t: ^testing.T) {
    text := `{
        name: "isle", seed: 7, cell_size: 96, cell_quads: 32, chunk_quads: 16,
        load_radius: 300, unload_radius: 380, budget_mb: 48, water_level: 2, has_water: true,
        height: {base: 6, amplitude: 20, frequency: 0.004, octaves: 4, island_radius: 600, island_falloff: 300, island_drop: 30},
        props: [{name: "pine", per_cell: 12, max_slope: 30, scale_min: 0.8, scale_max: 1.2, spacing: 5, radius: 0.4}],
        pois: [{name: "camp", kind: "camp", pos: [100, 9, -40], radius: 30, flatten: true}],
    }`
    d, err := engine.world_desc_parse(text)
    defer engine.world_desc_destroy(&d)
    testing.expectf(t, err == "", "parse: %s", err)
    testing.expect(t, d.name == "isle" && d.seed == 7 && d.cell_size == 96 && d.cell_quads == 32 && d.budget_mb == 48)
    testing.expect(t, d.has_water && d.water_level == 2 && d.height.island_radius == 600)
    testing.expect(t, len(d.props) == 1 && d.props[0].name == "pine" && d.props[0].per_cell == 12)
    testing.expect(t, len(d.pois) == 1 && d.pois[0].name == "camp" && d.pois[0].pos == {100, 9, -40} && d.pois[0].flatten)
    // defaults where a field is missing
    testing.expect(t, d.workers == engine.world_desc_default().workers && d.origin_snap == 64)
    // the flattened point of interest is at its height
    n := engine.world_noise_make(&d)
    testing.expect(t, abs(engine.world_height_at(&d, &n, 100, -40) - 9) < 1e-3)
    // bad descriptions are refused
    _, e1 := engine.world_desc_parse(`{cell_quads: 24}`)
    testing.expect(t, e1 != "")
    _, e2 := engine.world_desc_parse(`{load_radius: 300, unload_radius: 100}`)
    testing.expect(t, e2 != "")
    _, e3 := engine.world_desc_parse(`{not json`)
    testing.expect(t, e3 != "")
    // from a file
    dir := testutil.test_tmpdir(t, "world_desc")
    path := testutil.test_tmpfile(dir, "isle.vworld.json")
    testing.expect(t, os.write_entire_file(path, transmute([]u8)text) == nil)
    d2, err2 := engine.world_desc_load(path)
    defer engine.world_desc_destroy(&d2)
    testing.expect(t, err2 == "" && d2.seed == 7 && len(d2.pois) == 1)
}

@(private="file")
Rebase_Log :: struct { calls: int, total: [3]f32 }

// Travel 12 km east and 3 km north in 4 m steps: the origin rebases many
// times; the player's world position stays exact (whole metres in f64), a
// physics body and a placed prop keep their exact offsets to the player, the
// ground under the player is the height function's, the wanted cells around
// the player are loaded and nothing past the unload radius is.
@(test)
test_world_stream_travel_rebase :: proc(t: ^testing.T) {
    col: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&col)
    ws: engine.World_Stream
    d := test_desc()
    testing.expect(t, engine.world_stream_init(&ws, d, &col))
    defer engine.world_stream_destroy(&ws)
    bodies: engine.R3D_Body_World
    engine.r3d_bodies_init(&bodies)
    defer engine.r3d_bodies_destroy(&bodies)
    engine.world_origin_add_hook(&ws.origin, engine.r3d_bodies_origin_hook, &bodies)
    log: Rebase_Log
    engine.world_origin_add_hook(&ws.origin, proc(shift: [3]f32, user: rawptr) {
        l := (^Rebase_Log)(user)
        l.calls += 1
        l.total += shift
    }, &log)
    player := [3]f32{0, 20, 0}
    testing.expect(t, engine.world_stream_prime(&ws, player))
    // a body that rides along 3 m east of the player (kinematic in the test:
    // we keep its offset, the rebase hook must not change it)
    bi := engine.r3d_body_add(&bodies, player + {3, 0, 0}, 0.5, 0)
    // a prop placed next to the start
    pk, pid := engine.world_stream_place(&ws, 0, {5, engine.world_stream_height(&ws, 5, 5), 5})
    world_px := f64(0)
    world_pz := f64(0)
    for step in 0 ..< 3750 {
        dx := f32(4)
        dz := step % 4 == 0 ? f32(4) : 0
        player.x += dx
        player.z += dz
        bodies.bodies[bi].pos.x += dx
        bodies.bodies[bi].pos.z += dz
        world_px += f64(dx)
        world_pz += f64(dz)
        engine.world_stream_update(&ws, player)
        player -= ws.shift
        w := engine.world_stream_world_pos(&ws, player)
        if w.x != world_px || w.z != world_pz {
            testing.expectf(t, false, "step %d: world %v, want %v, %v", step, w, world_px, world_pz)
            break
        }
        if bodies.bodies[bi].pos - player != {3, 0, 0} {
            testing.expectf(t, false, "step %d: the body drifted %v", step, bodies.bodies[bi].pos - player)
            break
        }
        testing.expect(t, abs(player.x) <= d.origin_threshold + 8 && abs(player.z) <= d.origin_threshold + 8)
    }
    testing.expectf(t, ws.stats.rebases >= 20 && log.calls == ws.stats.rebases, "rebases %d hooks %d", ws.stats.rebases, log.calls)
    testing.expect(t, f64(log.total.x) == ws.origin.offset.x && f64(log.total.z) == ws.origin.offset.z && log.total.y == 0)
    testing.expect(t, engine.world_stream_prime(&ws, player))
    // the ground under the player: the loaded heightfield matches the height function
    w := engine.world_stream_world_pos(&ws, player)
    n := ws.noise
    want := engine.world_height_at(&ws.desc, &n, w.x, w.z)
    got := engine.world_stream_height(&ws, player.x, player.z)
    testing.expectf(t, abs(got - want) < 0.6, "ground %v vs %v", got, want) // the heightfield interpolates between samples
    k := engine.world_stream_key_at(&ws, w.x, w.z)
    testing.expect(t, engine.world_stream_cell(&ws, k) != nil)
    // every loaded cell is within the unload radius; the 3x3 around the player are all loaded
    for key, c in ws.cells {
        testing.expectf(t, c.dist <= d.unload_radius, "cell %v at %v m", key, c.dist)
    }
    for dz in i32(-1) ..= 1 { for dx in i32(-1) ..= 1 { testing.expect(t, engine.world_stream_cell(&ws, {k.x + dx, k.y + dz}) != nil) } }
    // the placed prop, 12 km back: its cell is unloaded, its edit is kept and its world position is exact
    testing.expect(t, engine.world_stream_cell(&ws, pk) == nil)
    we := ws.edits[pk]
    found := false
    for e in we.edits { if e.id == pid { found = true; testing.expect(t, e.pos.x == 5 && e.pos.z == 5) } }
    testing.expect(t, found)
    testing.expect(t, ws.stats.loaded_total > 100 && ws.stats.unloaded_total > 80)
    // the collision world holds exactly the loaded cells' heightfields
    testing.expectf(t, len(col.tiles) == len(ws.cells), "tiles %d cells %d", len(col.tiles), len(ws.cells))
}

// A tight budget: the loaded bytes never go over it, the farthest wanted
// cells are the ones left out, nothing leaks.
@(test)
test_world_stream_budget :: proc(t: ^testing.T) {
    ws: engine.World_Stream
    d := test_desc()
    d.load_radius = 400 // would want ~80 cells
    d.unload_radius = 450
    est := engine.world_stream_cell_estimate(&d)
    d.budget_mb = f32(f64(est * 12 + est / 2) / (1024 * 1024)) // room for 12
    testing.expect(t, engine.world_stream_init(&ws, d))
    testing.expect(t, ws.stats.max_cells == 12)
    player := [3]f32{10, 0, 10}
    testing.expect(t, engine.world_stream_prime(&ws, player))
    testing.expectf(t, len(ws.cells) == 12, "cells %d", len(ws.cells))
    testing.expect(t, ws.stats.bytes <= ws.stats.budget_bytes)
    // the kept ones are the nearest
    far := f32(0)
    for _, c in ws.cells { far = max(far, c.dist) }
    testing.expectf(t, far < 100, "farthest kept cell %v m", far)
    over := 0
    for step in 0 ..< 600 {
        player.x += 6
        player.z -= 2
        engine.world_stream_update(&ws, player)
        player -= ws.shift
        if ws.stats.bytes > ws.stats.budget_bytes || len(ws.cells) > ws.stats.max_cells { over += 1 }
        _ = step
    }
    testing.expectf(t, over == 0, "over the budget %d frames", over)
    testing.expect(t, ws.stats.peak_bytes <= ws.stats.budget_bytes && ws.stats.unloaded_total > 10)
    engine.world_stream_destroy(&ws)
    testing.expectf(t, ws.stats.live_cells == 0, "leaked cells %d", ws.stats.live_cells)
}

// Edits survive their cells streaming out and back in, and a save / load
// into a fresh stream; brushes across a cell edge keep the edge shared.
@(test)
test_world_stream_edits_persist :: proc(t: ^testing.T) {
    ws: engine.World_Stream
    d := test_desc()
    testing.expect(t, engine.world_stream_init(&ws, d))
    defer engine.world_stream_destroy(&ws)
    testing.expect(t, engine.world_stream_prime(&ws, {32, 0, 32}))
    k0 := engine.Stream_Key{0, 0}
    k1 := engine.Stream_Key{1, 0}
    pristine := engine.world_stream_cell_hash(&ws, k0)
    // a hut placed, a generated prop removed, a mound across the edge x = 64
    hy := engine.world_stream_height(&ws, 20, 20)
    _, hut := engine.world_stream_place(&ws, 1, {20, hy, 20}, 0.7, 1.2)
    c0 := engine.world_stream_cell(&ws, k0)
    testing.expect(t, c0 != nil && len(c0.props) > 2)
    gen := c0.props[0].id
    engine.world_stream_remove(&ws, k0, gen)
    h_before := engine.world_stream_height(&ws, 64, 32)
    engine.world_stream_edit_height(&ws, 64, 32, 12, 4)
    h_after := engine.world_stream_height(&ws, 64, 32)
    testing.expectf(t, abs(h_after - h_before - 4) < 0.05, "mound %v -> %v", h_before, h_after)
    edge_ok :: proc(ws: ^engine.World_Stream, a, b: engine.Stream_Key) -> bool {
        ca, cb := engine.world_stream_cell(ws, a), engine.world_stream_cell(ws, b)
        if ca == nil || cb == nil { return false }
        n := ca.hf.size
        for j in 0 ..< n { if engine.r3d_hf_at(&ca.hf, n - 1, j) != engine.r3d_hf_at(&cb.hf, 0, j) { return false } }
        return true
    }
    testing.expect(t, edge_ok(&ws, k0, k1))
    h0 := engine.world_stream_cell_hash(&ws, k0)
    h1 := engine.world_stream_cell_hash(&ws, k1)
    testing.expect(t, h0 != pristine)
    // go far away (the cells unload), come back (prime may rebase: positions by world)
    testing.expect(t, engine.world_stream_prime(&ws, engine.world_stream_local_pos(&ws, {2032, 0, 32})))
    testing.expect(t, engine.world_stream_cell(&ws, k0) == nil && engine.world_stream_cell(&ws, k1) == nil)
    testing.expect(t, engine.world_stream_prime(&ws, engine.world_stream_local_pos(&ws, {32, 0, 32})))
    testing.expect(t, engine.world_stream_cell_hash(&ws, k0) == h0 && engine.world_stream_cell_hash(&ws, k1) == h1)
    testing.expect(t, edge_ok(&ws, k0, k1))
    // the hut is back where it was, the removed prop stays hidden
    c0 = engine.world_stream_cell(&ws, k0)
    saw_hut, saw_gen := false, false
    for p in c0.props {
        if p.id == hut && !p.hidden { saw_hut = true; testing.expect(t, p.pos.x == 20 && p.pos.z == 20 && p.yaw == 0.7) }
        if p.id == gen && !p.hidden { saw_gen = true }
    }
    testing.expect(t, saw_hut && !saw_gen)
    // save, load into a fresh stream of the same world
    blob := engine.world_stream_save(&ws)
    defer delete(blob)
    ws2: engine.World_Stream
    testing.expect(t, engine.world_stream_init(&ws2, d))
    defer engine.world_stream_destroy(&ws2)
    testing.expect(t, engine.world_stream_load(&ws2, blob))
    testing.expect(t, engine.world_stream_prime(&ws2, {32, 0, 32}))
    testing.expect(t, engine.world_stream_cell_hash(&ws2, k0) == h0 && engine.world_stream_cell_hash(&ws2, k1) == h1)
    // a damaged or foreign save is refused and changes nothing
    bad := make([]u8, len(blob))
    defer delete(bad)
    copy(bad, blob)
    bad[len(bad) / 2] ~= 0x5a
    testing.expect(t, !engine.world_stream_load(&ws2, bad))
    other := d
    other.seed = 43
    ws3: engine.World_Stream
    testing.expect(t, engine.world_stream_init(&ws3, other))
    defer engine.world_stream_destroy(&ws3)
    testing.expect(t, !engine.world_stream_load(&ws3, blob))
    testing.expect(t, engine.world_stream_cell_hash(&ws2, k0) == h0)
}

// A body dropped on streamed ground far from zero (after rebases) comes to
// rest on the cell's heightfield.
@(test)
test_world_stream_physics_on_cells :: proc(t: ^testing.T) {
    col: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&col)
    ws: engine.World_Stream
    d := test_desc()
    // a flattened clearing out there (a point of interest), so the ball stays put
    pois := [1]engine.World_Poi_Desc{{name = "pad", kind = "pad", pos = {50_000, 5, -20_000}, radius = 40, flatten = true}}
    d.pois = pois[:]
    testing.expect(t, engine.world_stream_init(&ws, d, &col))
    defer engine.world_stream_destroy(&ws)
    bodies: engine.R3D_Body_World
    engine.r3d_bodies_init(&bodies)
    defer engine.r3d_bodies_destroy(&bodies)
    engine.world_origin_add_hook(&ws.origin, engine.r3d_bodies_origin_hook, &bodies)
    // jump 50 km out: the first update rebases
    p := [3]f32{50_000, 0, -20_000}
    testing.expect(t, engine.world_stream_prime(&ws, p))
    p = ws.focus
    testing.expect(t, ws.stats.rebases >= 1 && abs(p.x) < 600 && abs(p.z) < 600)
    g := engine.world_stream_height(&ws, p.x, p.z)
    bi := engine.r3d_body_add(&bodies, {p.x, g + 6, p.z}, 0.5, 1)
    for _ in 0 ..< 240 { engine.r3d_bodies_step(&bodies, &col, 1.0 / 60) }
    b := bodies.bodies[bi]
    ground := engine.world_stream_height(&ws, b.pos.x, b.pos.z)
    testing.expectf(t, abs(b.pos.y - 0.5 - ground) < 0.15 && abs(ground - 5) < 0.01 && linalg.length(b.vel) < 0.2, "body %v ground %v vel %v", b.pos, ground, b.vel)
    // the cell under it is a long way from zero in world space
    w := engine.world_stream_world_pos(&ws, b.pos)
    testing.expect(t, math.abs(w.x - 50_000) < 600)
}

// Authored ground: a road that follows the land, a river bed cut below its
// line, a mound, their paint and the props they keep away.
@(test)
test_world_shapes :: proc(t: ^testing.T) {
    text := `{
        name: "vale", seed: 11, cell_size: 64, cell_quads: 32, chunk_quads: 16,
        load_radius: 130, unload_radius: 170,
        height: {base: 20, amplitude: 14, frequency: 0.004, octaves: 4},
        props: [{name: "pine", per_cell: 60, scale_min: 1, scale_max: 1, radius: 0.4}],
        shapes: [
            {name: "road", kind: "path", points: [[-200, 0, 0], [0, 0, 0], [200, 0, 40]], follow: true, width: 5, falloff: 6, paint: 3, clear: 1},
            {name: "river", kind: "path", points: [[0, 12, -300], [0, 12, -100]], width: 10, falloff: 8, depth: 2, paint: 2},
            {name: "knoll", kind: "mound", points: [[300, 0, 300]], width: 20, falloff: 60, depth: 15},
        ],
    }`
    d, err := engine.world_desc_parse(text)
    defer engine.world_desc_destroy(&d)
    testing.expectf(t, err == "", "parse: %s", err)
    testing.expect(t, len(d.shapes) == 3 && d.shapes[0].follow && d.shapes[1].depth == 2)
    n := engine.world_noise_make(&d)
    defer engine.world_noise_destroy(&n)
    bare := d
    bare.shapes = nil
    nb := engine.world_noise_make(&bare)

    // the road's bed is level across its width, and on the land at its points
    for x in ([?]f64{-150, -60, 0, 90, 180}) {
        z0 := x > 0 ? x * 0.2 : 0
        mid := engine.world_height_at(&d, &n, x, z0)
        testing.expect(t, abs(engine.world_height_at(&d, &n, x, z0 + 2) - mid) < 0.02)
        testing.expect(t, abs(engine.world_height_at(&d, &n, x, z0 - 2) - mid) < 0.02)
    }
    testing.expect(t, abs(engine.world_height_at(&d, &n, -200, 0) - engine.world_height_at(&bare, &nb, -200, 0)) < 1e-3)
    // far from every shape the ground is the noise
    testing.expect(t, engine.world_height_at(&d, &n, -300, 300) == engine.world_height_at(&bare, &nb, -300, 300))
    // the river's bed lies `depth` under its line
    testing.expect(t, abs(engine.world_height_at(&d, &n, 0, -200) - 10) < 1e-3)
    testing.expect(t, abs(engine.world_height_at(&d, &n, 4, -180) - 10) < 1e-3)
    // the mound adds its height at the middle and nothing past its reach
    testing.expect(t, abs(engine.world_height_at(&d, &n, 300, 300) - engine.world_height_at(&bare, &nb, 300, 300) - 15) < 1e-3)
    testing.expect(t, engine.world_height_at(&d, &n, 300, 380) == engine.world_height_at(&bare, &nb, 300, 380))
    // paint
    layer, w := engine.world_paint_at(&n, -100, 0)
    testing.expect(t, layer == 3 && w == 1)
    layer, w = engine.world_paint_at(&n, 0, -200)
    testing.expect(t, layer == 2 && w == 1)
    layer, _ = engine.world_paint_at(&n, -100, 60)
    testing.expect(t, layer == 0)
    // bad shapes are refused
    _, e1 := engine.world_desc_parse(`{shapes: [{kind: "path", points: [[0, 0, 0]], width: 4}]}`)
    testing.expect(t, e1 != "")
    _, e2 := engine.world_desc_parse(`{shapes: [{kind: "wall", points: [[0, 0, 0], [1, 0, 1]], width: 4}]}`)
    testing.expect(t, e2 != "")

    // streamed: no prop stands on the road, and the cells carry the bed
    ws: engine.World_Stream
    testing.expect(t, engine.world_stream_init(&ws, d))
    defer engine.world_stream_destroy(&ws)
    testing.expect(t, engine.world_stream_prime(&ws, {0, 0, 0}))
    hits: [dynamic]engine.World_Prop_Hit
    defer delete(hits)
    engine.world_stream_props_near(&ws, {0, 0, 0}, 120, &hits)
    testing.expect(t, len(hits) > 50)
    on_road := 0
    for h in hits { if h.pos.x < 0 && abs(h.pos.z) < 3.4 { on_road += 1 } }
    testing.expect_value(t, on_road, 0)
    testing.expect(t, abs(engine.world_stream_height(&ws, -60, 1.5) - engine.world_stream_height(&ws, -60, -1.5)) < 0.05)
}
