package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

@(private = "file")
dungeon_hash :: proc(d: ^engine.Dungeon) -> u64 {
    h := u64(0xCBF29CE484222325)
    for c in d.wall { h = (h ~ u64(c)) * 0x100000001B3 }
    for r in d.rooms { h = (h ~ u64(r.x * 7919 + r.y * 31 + r.w * 3 + r.h)) * 0x100000001B3 }
    return h
}

@(test)
test_pcg_sub_seeds :: proc(t: ^testing.T) {
    // pure: same (seed, id) -> same child; ids and seeds give different children
    testing.expect_value(t, engine.rng_seed_derive(42, 3), engine.rng_seed_derive(42, 3))
    seen := make(map[u64]bool, context.temp_allocator)
    for s in u64(0) ..< 16 {
        for id in u64(0) ..< 64 {
            k := engine.rng_seed_derive(s, id)
            testing.expectf(t, !seen[k], "collision seed %d id %d", s, id)
            seen[k] = true
        }
    }
    // chunks: neighbours and negative coordinates differ, and stay stable
    testing.expect(t, engine.rng_seed_chunk(9, -1, 0) != engine.rng_seed_chunk(9, 0, -1))
    testing.expect(t, engine.rng_seed_chunk(9, 3, 4) == engine.rng_seed_chunk(9, 3, 4))
    // a sub-stream does not depend on how much its parent was used
    a := engine.rng_sub(7, 2)
    parent := engine.rng_make(7)
    for _ in 0 ..< 100 { engine.rng_next(&parent) }
    b := engine.rng_sub(7, 2)
    testing.expect_value(t, engine.rng_next(&a), engine.rng_next(&b))
    // split: deterministic and independent of the parent's later draws
    p1 := engine.rng_make(5)
    p2 := engine.rng_make(5)
    c1 := engine.rng_split(&p1)
    c2 := engine.rng_split(&p2)
    testing.expect_value(t, engine.rng_next(&c1), engine.rng_next(&c2))
    testing.expect(t, engine.rng_next(&c1) != engine.rng_next(&p1))
    // shuffle is a permutation
    xs := [8]int{0, 1, 2, 3, 4, 5, 6, 7}
    r := engine.rng_make(3)
    engine.rng_shuffle(&r, xs[:])
    sum := 0
    for x in xs { sum += x }
    testing.expect_value(t, sum, 28)
}

@(test)
test_pcg_layouts_connected_and_deterministic :: proc(t: ^testing.T) {
    Gen :: enum { Rooms, Bsp, Caves, Drunkard }
    for g in Gen {
        for seed in u64(1) ..= 120 {
            fs := engine.rng_seed_derive(seed, u64(g))
            make_one :: proc(g: Gen, s: u64) -> engine.Dungeon {
                switch g {
                case .Rooms: return engine.dungeon_generate(64, 40, s)
                case .Bsp: return engine.dungeon_generate_bsp(64, 40, s)
                case .Caves: return engine.dungeon_generate_caves(64, 40, s)
                case .Drunkard: return engine.dungeon_generate_drunkard(64, 40, s)
                }
                return {}
            }
            d := make_one(g, fs)
            e := make_one(g, fs)
            floor := 0
            for w in d.wall { if !w { floor += 1 } }
            testing.expectf(t, floor > 200, "%v seed %d: only %d floor", g, seed, floor)
            testing.expectf(t, engine.dungeon_connected(&d), "%v seed %d: not connected", g, seed)
            testing.expectf(t, dungeon_hash(&d) == dungeon_hash(&e), "%v seed %d: not deterministic", g, seed)
            // solid border
            for x in 0 ..< d.w { testing.expect(t, d.wall[x] && d.wall[(d.h - 1) * d.w + x]) }
            engine.dungeon_destroy(&d)
            engine.dungeon_destroy(&e)
            free_all(context.temp_allocator)
        }
    }
    // BSP rooms do not overlap
    d := engine.dungeon_generate_bsp(80, 50, 11)
    defer engine.dungeon_destroy(&d)
    testing.expect(t, len(d.rooms) >= 6)
    for a, i in d.rooms {
        for b in d.rooms[i + 1:] {
            testing.expect(t, a.x + a.w <= b.x || b.x + b.w <= a.x || a.y + a.h <= b.y || b.y + b.h <= a.y)
        }
    }
}

@(test)
test_pcg_regions_and_farthest :: proc(t: ^testing.T) {
    // two pockets joined by connect_regions
    d: engine.Dungeon
    d.w, d.h = 20, 10
    d.wall = make([]bool, 200)
    defer delete(d.wall)
    for &c in d.wall { c = true }
    for y in 2 ..< 5 { for x in 2 ..< 5 { d.wall[y * 20 + x] = false } }
    for y in 5 ..< 8 { for x in 13 ..< 17 { d.wall[y * 20 + x] = false } }
    _, n := engine.dungeon_regions(&d, context.temp_allocator)
    testing.expect_value(t, n, 2)
    rng := engine.rng_make(1)
    testing.expect_value(t, engine.dungeon_connect_regions(&d, &rng), 1)
    testing.expect(t, engine.dungeon_connected(&d))
    far, steps := engine.dungeon_farthest(&d, {2, 2})
    testing.expect(t, far.x >= 13 && steps > 10)
    dist := engine.dungeon_distances(&d, {2, 2}, context.temp_allocator)
    testing.expect_value(t, dist[2 * 20 + 2], i32(0))
    testing.expect_value(t, dist[0], i32(-1))
}

@(test)
test_pcg_lock_order :: proc(t: ^testing.T) {
    // a corridor: start (1,1) .. door A at (5,1) .. door B at (10,1) .. goal (14,1)
    d: engine.Dungeon
    d.w, d.h = 16, 3
    d.wall = make([]bool, 48)
    defer delete(d.wall)
    for &c in d.wall { c = true }
    for x in 1 ..< 15 { d.wall[16 + x] = false }
    locks := [2]engine.Pcg_Lock{{door = {5, 1}, key = {3, 1}}, {door = {10, 1}, key = {7, 1}}}
    order, ok := engine.pcg_lock_solve(&d, {1, 1}, {14, 1}, locks[:], context.temp_allocator)
    testing.expect(t, ok)
    testing.expect_value(t, len(order), 2)
    if len(order) == 2 { testing.expect(t, order[0] == 0 && order[1] == 1) }
    // key B behind door B: unsolvable
    bad := [2]engine.Pcg_Lock{{door = {5, 1}, key = {3, 1}}, {door = {10, 1}, key = {12, 1}}}
    _, ok2 := engine.pcg_lock_solve(&d, {1, 1}, {14, 1}, bad[:], context.temp_allocator)
    testing.expect(t, !ok2)
}

@(test)
test_pcg_prefab_stamp :: proc(t: ^testing.T) {
    d := engine.dungeon_generate(40, 30, 3, max_rooms = 3)
    defer engine.dungeon_destroy(&d)
    vault := engine.Pcg_Prefab{rows = []string{"#####", "#.$.#", "#.>.#", "#####"}}
    rng := engine.rng_make(9)
    pos, ok := engine.dungeon_find_prefab_spot(&d, vault, &rng)
    testing.expect(t, ok)
    markers := make([dynamic]engine.Pcg_Marker, context.temp_allocator)
    testing.expect(t, engine.dungeon_stamp(&d, vault, pos.x, pos.y, &markers))
    testing.expect_value(t, len(markers), 2)
    testing.expect(t, !engine.dungeon_is_wall(&d, pos.x + 2, pos.y + 2))
    testing.expect(t, engine.dungeon_is_wall(&d, pos.x, pos.y))
    // out of the border: refused
    testing.expect(t, !engine.dungeon_stamp(&d, vault, 0, 0))
}

@(test)
test_pcg_poisson_min_distance :: proc(t: ^testing.T) {
    for seed in u64(1) ..= 5 {
        pts := engine.pcg_poisson_disk(200, 120, 9, seed, allocator = context.temp_allocator)
        // dense: a Poisson-disk set of radius r covers about w*h / (r^2 * 1.9) points or more
        testing.expectf(t, len(pts) > 130, "seed %d: %d points", seed, len(pts))
        worst := f32(1e9)
        for a, i in pts {
            testing.expect(t, a.x >= 0 && a.y >= 0 && a.x < 200 && a.y < 120)
            for b in pts[i + 1:] {
                dv := a - b
                worst = min(worst, math.sqrt(dv.x * dv.x + dv.y * dv.y))
            }
        }
        testing.expectf(t, worst >= 9 - 1e-3, "seed %d: points %.3f apart", seed, worst)
        again := engine.pcg_poisson_disk(200, 120, 9, seed, allocator = context.temp_allocator)
        testing.expect_value(t, len(again), len(pts))
    }
    d := engine.dungeon_generate_caves(64, 40, 4)
    defer engine.dungeon_destroy(&d)
    cells := engine.dungeon_scatter(&d, 4, 7, context.temp_allocator)
    testing.expect(t, len(cells) > 10)
    for c in cells { testing.expect(t, !engine.dungeon_is_wall(&d, c.x, c.y)) }
}

@(test)
test_pcg_loot_distribution :: proc(t: ^testing.T) {
    entries := [?]engine.Loot_Entry{
        {id = 0, weight = 60},
        {id = 1, weight = 30},
        {id = 2, weight = 10},
        {id = 3, weight = 50, min_depth = 3},           // deep only
        {id = 4, weight = 20, min_depth = 0, max_depth = 1}, // shallow only
    }
    tab := engine.Loot_Table{entries = entries[:]}
    rng := engine.rng_make(77)
    N :: 100_000
    for depth in ([2]int{0, 4}) {
        counts: [len(entries)]int
        for _ in 0 ..< N { counts[engine.loot_pick(tab, &rng, depth)] += 1 }
        odds := engine.loot_odds(tab, depth, context.temp_allocator)
        for c, i in counts {
            got := f32(c) / N
            testing.expectf(t, abs(got - odds[i]) < 0.01, "depth %d entry %d: %.4f vs %.4f", depth, i, got, odds[i])
        }
        if depth == 0 { testing.expect_value(t, counts[3], 0) } else { testing.expect_value(t, counts[4], 0) }
    }
    // spawn budget: never over budget, uses it well
    spawns := [?]engine.Loot_Entry{{id = 0, weight = 1, cost = 1}, {id = 1, weight = 1, cost = 3}, {id = 2, weight = 1, cost = 5, min_depth = 2}}
    st := engine.Loot_Table{entries = spawns[:]}
    for depth in 0 ..< 5 {
        out := make([dynamic]int, context.temp_allocator)
        used := engine.spawn_fill_budget(st, &rng, depth, 12, &out)
        testing.expect(t, used <= 12 && used >= 11)
        for k in out { testing.expect(t, depth >= 2 || k != 2) }
    }
    c := engine.Difficulty_Curve{base = 4, per_depth = 2, growth = 1.1, cap = 40}
    testing.expect(t, engine.difficulty_at(c, 0) == 4)
    testing.expect(t, engine.difficulty_at(c, 3) > engine.difficulty_at(c, 2))
    testing.expect_value(t, engine.difficulty_at(c, 50), f32(40))
}

// Five terrain tiles in a chain: water - sand - grass - forest - rock.
@(private = "file")
terrain_rules :: proc() -> (r: engine.Wfc_Rules) {
    for w in ([5]f32{3, 1, 4, 3, 1}) { engine.wfc_rules_add_tile(&r, w) }
    for i in 0 ..< 5 {
        engine.wfc_rules_allow_all(&r, i, i)
        if i + 1 < 5 { engine.wfc_rules_allow_all(&r, i, i + 1) }
    }
    return
}

@(private = "file")
wfc_valid :: proc(s: ^engine.Wfc, r: ^engine.Wfc_Rules) -> bool {
    for y in 0 ..< s.h {
        for x in 0 ..< s.w {
            a := engine.wfc_tile(s, x, y)
            if a < 0 { return false }
            if x + 1 < s.w {
                b := engine.wfc_tile(s, x + 1, y)
                if r.allow[a][.Right] & (u64(1) << u64(b)) == 0 { return false }
            }
            if y + 1 < s.h {
                b := engine.wfc_tile(s, x, y + 1)
                if r.allow[a][.Down] & (u64(1) << u64(b)) == 0 { return false }
            }
        }
    }
    return true
}

@(test)
test_pcg_wfc_solves :: proc(t: ^testing.T) {
    r := terrain_rules()
    for seed in u64(1) ..= 4 {
        s := engine.wfc_make(48, 48, &r, seed)
        defer engine.wfc_destroy(&s)
        engine.wfc_restrict_border(&s, 1 << 0) // water all round
        engine.wfc_fix(&s, 24, 24, 4)          // a rock in the middle
        res := engine.wfc_solve(&s)
        testing.expectf(t, res.ok, "seed %d: %s", seed, res.why)
        testing.expect(t, wfc_valid(&s, &r))
        testing.expect_value(t, engine.wfc_tile(&s, 0, 0), 0)
        testing.expect_value(t, engine.wfc_tile(&s, 24, 24), 4)
        // same seed, same map
        s2 := engine.wfc_make(48, 48, &r, seed)
        defer engine.wfc_destroy(&s2)
        engine.wfc_restrict_border(&s2, 1 << 0)
        engine.wfc_fix(&s2, 24, 24, 4)
        engine.wfc_solve(&s2)
        testing.expect_value(t, engine.wfc_hash(&s2), engine.wfc_hash(&s))
    }
    // edge-labelled pipes: 0 = none, 1 = pipe; tiles: empty, straight h/v, four corners, cross
    pipes := [?]engine.Wfc_Tile{
        {edges = {0, 0, 0, 0}, weight = 4},
        {edges = {1, 0, 1, 0}, weight = 2}, {edges = {0, 1, 0, 1}, weight = 2},
        {edges = {1, 1, 0, 0}, weight = 1}, {edges = {0, 1, 1, 0}, weight = 1},
        {edges = {0, 0, 1, 1}, weight = 1}, {edges = {1, 0, 0, 1}, weight = 1},
        {edges = {1, 1, 1, 1}, weight = 0.5},
    }
    pr: engine.Wfc_Rules
    engine.wfc_rules_from_edges(&pr, pipes[:])
    s := engine.wfc_make(32, 32, &pr, 5)
    defer engine.wfc_destroy(&s)
    engine.wfc_restrict_border(&s, 1 << 0) // pipes never leave the map
    engine.wfc_fix(&s, 10, 10, 7)
    res := engine.wfc_solve(&s)
    testing.expect(t, res.ok)
    testing.expect(t, wfc_valid(&s, &pr))
}

@(test)
test_pcg_wfc_reports_contradictions :: proc(t: ^testing.T) {
    r := terrain_rules()
    // water next to rock is never allowed: fixed cells that contradict
    s := engine.wfc_make(8, 8, &r, 1)
    defer engine.wfc_destroy(&s)
    engine.wfc_fix(&s, 3, 3, 0)
    engine.wfc_fix(&s, 4, 3, 4)
    res := engine.wfc_solve(&s)
    testing.expect(t, !res.ok)
    testing.expect(t, len(res.why) > 0)
    testing.expect_value(t, res.restarts, 0)
    // a rule set with no possible tiling: tile 0 allows nothing to its right
    bad: engine.Wfc_Rules
    engine.wfc_rules_add_tile(&bad)
    engine.wfc_rules_allow(&bad, 0, .Down, 0)
    s2 := engine.wfc_make(4, 4, &bad, 1)
    defer engine.wfc_destroy(&s2)
    res2 := engine.wfc_solve(&s2)
    testing.expect(t, !res2.ok)
    // water and rock four cells apart need the whole chain in between: solvable
    s3 := engine.wfc_make(8, 1, &r, 2)
    defer engine.wfc_destroy(&s3)
    engine.wfc_fix(&s3, 0, 0, 0)
    engine.wfc_fix(&s3, 4, 0, 4)
    testing.expect(t, engine.wfc_solve(&s3).ok)
    // three cells apart: impossible, found by propagation alone
    s4 := engine.wfc_make(8, 1, &r, 2)
    defer engine.wfc_destroy(&s4)
    engine.wfc_fix(&s4, 0, 0, 0)
    engine.wfc_fix(&s4, 3, 0, 4)
    res4 := engine.wfc_solve(&s4)
    testing.expect(t, !res4.ok)
}

@(test)
test_pcg_biomes :: proc(t: ^testing.T) {
    p := engine.BIOME_PARAMS_DEFAULT
    m := engine.biome_map_generate(96, 64, p, 12)
    defer engine.biome_map_destroy(&m)
    m2 := engine.biome_map_generate(96, 64, p, 12)
    defer engine.biome_map_destroy(&m2)
    same := true
    for b, i in m.biome { if b != m2.biome[i] { same = false } }
    testing.expect(t, same)
    hist := engine.biome_histogram(&m)
    water := hist[.Ocean] + hist[.Coast]
    land := 96 * 64 - water
    testing.expectf(t, water > 300 && land > 1500, "water %d land %d", water, land)
    kinds := 0
    for c in hist { if c > 0 { kinds += 1 } }
    testing.expectf(t, kinds >= 6, "only %d biomes", kinds)
    // island: the corners are water
    testing.expect(t, engine.biome_is_water(engine.biome_at(&m, 0, 0)))
    // classification table spot checks
    testing.expect_value(t, engine.biome_classify(p, 0.1, 0.5, 0.5), engine.Biome.Ocean)
    testing.expect_value(t, engine.biome_classify(p, 0.9, 0.5, 0.2), engine.Biome.Snow)
    testing.expect_value(t, engine.biome_classify(p, 0.55, 0.1, 0.8), engine.Biome.Desert)
    testing.expect_value(t, engine.biome_classify(p, 0.55, 0.9, 0.8), engine.Biome.Rainforest)
    // into a terrain heightfield: water flat at the sea, land above
    hf := engine.r3d_heightfield_make(65, 2, {})
    defer engine.r3d_heightfield_destroy(&hf)
    engine.biome_map_to_heightfield(&m, &hf, p, 80)
    lo, hi := f32(1e9), f32(-1e9)
    for v in hf.heights { lo = min(lo, v); hi = max(hi, v) }
    testing.expect(t, lo >= -0.02 * 80 - 1e-3 && hi > 5)
    // a different seed gives a different map
    m3 := engine.biome_map_generate(96, 64, p, 13)
    defer engine.biome_map_destroy(&m3)
    diff := 0
    for b, i in m.biome { if b != m3.biome[i] { diff += 1 } }
    testing.expect(t, diff > 500)
}
