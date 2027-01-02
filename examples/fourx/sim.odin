package fourx

// The world and its rules. The map is a hex grid (engine grid_hex.odin,
// pointy-top, odd rows shoved) generated from the procedural kit's biome map
// (pcg_biome.odin): height, moisture and temperature give each hex a biome,
// the biome gives its move cost and yields (food, production, gold); bonus
// resources sit at Poisson-disk spots. Three factions start far apart on the
// largest landmass. Each turn the player gives orders, then the rivals (ai.odin)
// do, then every city works its best hexes, grows, builds and heals.
// Win: hold every capital (domination), or the best score when the turn
// limit is reached. Lose: your capital falls, or a rival out-scores you at
// the limit. Deterministic for the seed (rng sub-streams per system).

import "core:fmt"
import "core:strings"
import ve "voidengine:core"

MAP_W, MAP_H :: 32, 22
FACTIONS :: 3
PLAYER :: 0
TURN_LIMIT :: 90
HEX_KIND :: ve.HEX_POINTY_ODD

Unit_Kind :: enum u8 { Settler, Warrior, Archer, Knight }

Unit_Stat :: struct { cost, hp, atk, def, move, range, vision: int, name, glyph: string }

UNIT_STATS := [Unit_Kind]Unit_Stat{
    .Settler = {30, 6, 0, 1, 2, 0, 2, "Settler", "S"},
    .Warrior = {18, 10, 3, 3, 2, 1, 2, "Warrior", "W"},
    .Archer  = {24, 8, 3, 2, 2, 2, 2, "Archer", "A"},
    .Knight  = {36, 14, 5, 3, 3, 1, 2, "Knight", "K"},
}

FACTION_NAMES := [FACTIONS]string{"Azure League", "Crimson Pact", "Amber Throne"}
FACTION_COLORS := [FACTIONS][3]u8{{70, 150, 255}, {235, 70, 80}, {245, 190, 60}}
CITY_NAMES := [FACTIONS][8]string{
    {"Lumen", "Tidewatch", "Cobalt", "Stillwater", "Harrow", "Brightmere", "Saltspire", "Wren"},
    {"Embral", "Ashgate", "Redfen", "Cinder", "Scarlow", "Vey", "Thornmark", "Blaze"},
    {"Aurum", "Sunhold", "Goldreach", "Ochre", "Saffra", "Dune", "Highmarch", "Glint"},
}

Resource :: enum u8 { None, Grain, Ore, Gems }

Tile :: struct {
    biome:    ve.Biome,
    cost:     u8, // move cost, 0 = impassable (water, mountain)
    resource: Resource,
    owner:    i8, // faction whose city works it (-1 none)
}

Unit :: struct {
    id:       u32,
    kind:     Unit_Kind,
    faction:  int,
    pos:      ve.Hex,
    hp:       int,
    moves:    int,
    goal:     ve.Hex, // go-to target kept across turns
    has_goal: bool,
    alive:    bool,
}

City :: struct {
    name:     string,
    faction:  int,
    pos:      ve.Hex,
    pop:      int,
    food:     int,
    prod:     int,
    hp:       int,
    build:    Unit_Kind,
    capital_of: int, // faction whose capital this was (-1 none)
    founded:  int,
    besieged: bool, // struck this round: the walls do not mend
}

Event :: enum u8 { Moved, Attack, Hit, Kill, Lost_Unit, Founded, Captured, Built, Grew, Turn, Won, Lost, Deny }

World :: struct {
    seed:     u64,
    turn:     int,
    tiles:    []Tile,
    grid:     ve.Hex_Grid, // move costs for paths (cost per hex; water and mountains blocked)
    height:   []f32,
    units:    [dynamic]Unit,
    cities:   [dynamic]City,
    next_id:  u32,
    explored: [FACTIONS][]bool,
    visible:  [FACTIONS][]bool,
    alive:    [FACTIONS]bool,
    gold:     [FACTIONS]int,
    kills:    [FACTIONS]int,
    names_used: [FACTIONS]int,
    rng:      ve.Rng, // combat rolls
    over:     bool,
    winner:   int, // -1 none
    win_kind: string,
    log:      [dynamic]string,
    events:   bit_set[Event],
    // the player's interface state
    cursor:   ve.Hex,
    selected: int, // unit index or -1
    sel_city: int, // city index or -1
}

hex_in :: proc(w: ^World, h: ve.Hex) -> bool { return ve.hex_grid_in(&w.grid, h) }
hex_index :: proc(w: ^World, h: ve.Hex) -> int { return ve.hex_grid_index(&w.grid, h) }
tile_at :: proc(w: ^World, h: ve.Hex) -> ^Tile { return &w.tiles[hex_index(w, h)] }

say :: proc(w: ^World, msg: string) {
    append(&w.log, strings.clone(msg))
}

// Move cost and yields of a biome (food, production, gold).
biome_rules :: proc(b: ve.Biome) -> (cost: u8, food, prod, gold: int) {
    switch b {
    case .Ocean: return 0, 1, 0, 0
    case .Coast: return 0, 1, 0, 1
    case .Beach: return 1, 1, 0, 1
    case .Desert: return 1, 0, 1, 1
    case .Savanna: return 1, 1, 1, 1
    case .Grassland: return 1, 2, 1, 0
    case .Forest: return 2, 1, 2, 0
    case .Rainforest: return 2, 2, 1, 0
    case .Swamp: return 2, 1, 0, 0
    case .Taiga: return 2, 1, 1, 0
    case .Tundra: return 1, 1, 0, 0
    case .Snow: return 2, 0, 0, 0
    case .Hills: return 2, 0, 2, 1
    case .Mountain: return 0, 0, 1, 0
    }
    return 0, 0, 0, 0
}

tile_yield :: proc(t: Tile) -> (food, prod, gold: int) {
    _, food, prod, gold = biome_rules(t.biome)
    switch t.resource {
    case .Grain: food += 2
    case .Ore: prod += 2
    case .Gems: gold += 3
    case .None:
    }
    return
}

world_init :: proc(w: ^World, seed: u64) {
    w.seed = seed
    w.turn = 1
    w.winner = -1
    w.selected, w.sel_city = -1, -1
    n := MAP_W * MAP_H
    w.tiles = make([]Tile, n)
    w.height = make([]f32, n)
    cost := make([]u8, n)
    opaque := make([]bool, n)
    w.grid = ve.Hex_Grid{w = MAP_W, h = MAP_H, kind = HEX_KIND, cost = cost, opaque = opaque}
    for f in 0 ..< FACTIONS {
        w.explored[f] = make([]bool, n)
        w.visible[f] = make([]bool, n)
    }
    // the land: a biome map (one cell per hex in offset coordinates)
    p := ve.BIOME_PARAMS_DEFAULT
    p.frequency = 0.11
    p.moisture_freq = 0.13
    p.island = 0.85
    p.sea_level = 0.40
    p.latitude = 0.5
    bm := ve.biome_map_generate(MAP_W, MAP_H, p, ve.rng_seed_derive(seed, 1))
    defer ve.biome_map_destroy(&bm)
    for i in 0 ..< n {
        b := bm.biome[i]
        c, _, _, _ := biome_rules(b)
        w.tiles[i] = Tile{biome = b, cost = c, owner = -1}
        w.height[i] = bm.height[i]
        cost[i] = c
        opaque[i] = b == .Mountain
    }
    // keep the largest landmass walkable; small islands stay as scenery
    region := land_regions(w)
    sizes := make([]int, n, context.temp_allocator)
    for r in region { if r >= 0 { sizes[r] += 1 } }
    main := 0
    for s, i in sizes { if s > sizes[main] { main = i } }
    // bonus resources at evenly spread spots
    rr := ve.rng_sub(seed, 2)
    for spot in ve.pcg_poisson_disk(MAP_W, MAP_H, 3.2, ve.rng_seed_derive(seed, 3), allocator = context.temp_allocator) {
        i := int(spot.y) * MAP_W + int(spot.x)
        if w.tiles[i].cost == 0 { continue }
        if ve.rng_chance(&rr, 0.45) { continue }
        w.tiles[i].resource = Resource(ve.rng_range_i(&rr, 1, 3))
    }
    // starts: good land on the main landmass, spread apart (greedy farthest point)
    good := make([dynamic]ve.Hex, context.temp_allocator)
    for i in 0 ..< n {
        if region[i] != i32(main) { continue }
        f, pr, _ := tile_yield(w.tiles[i])
        if f + pr >= 3 && edge_dist(i) >= 2 { append(&good, ve.hex_grid_hex(&w.grid, i)) }
    }
    if len(good) < FACTIONS {
        for i in 0 ..< n { if region[i] == i32(main) { append(&good, ve.hex_grid_hex(&w.grid, i)) } }
    }
    sr := ve.rng_sub(seed, 4)
    starts: [FACTIONS]ve.Hex
    starts[0] = good[ve.rng_range_i(&sr, 0, len(good) - 1)]
    for f in 1 ..< FACTIONS {
        best, best_d := 0, -1
        for h, k in good {
            d := 999
            for g in 0 ..< f { d = min(d, ve.hex_distance(h, starts[g])) }
            if d > best_d { best, best_d = k, d }
        }
        starts[f] = good[best]
    }
    // the player is the one at the first start; the rivals the farthest pair
    w.rng = ve.rng_sub(seed, 5)
    for f in 0 ..< FACTIONS {
        w.alive[f] = true
        found_city(w, f, starts[f])
        w.cities[len(w.cities) - 1].capital_of = f
        spawn_near(w, .Warrior, f, starts[f])
        spawn_near(w, .Settler, f, starts[f])
    }
    for f in 0 ..< FACTIONS { update_vision(w, f) }
    w.cursor = starts[PLAYER]
    say(w, fmt.tprintf("Turn 1 · %s founds %s", FACTION_NAMES[PLAYER], w.cities[0].name))
}

world_destroy :: proc(w: ^World) {
    delete(w.tiles); delete(w.height); delete(w.grid.cost); delete(w.grid.opaque)
    for f in 0 ..< FACTIONS { delete(w.explored[f]); delete(w.visible[f]) }
    delete(w.units); delete(w.cities)
    for l in w.log { delete(l) }
    delete(w.log)
    w^ = {}
}

@(private = "file")
edge_dist :: proc(i: int) -> int {
    x, y := i % MAP_W, i / MAP_W
    return min(x, y, MAP_W - 1 - x, MAP_H - 1 - y)
}

// Walkable regions (6-neighbour flood over passable hexes): label per hex, -1 on water / mountains.
land_regions :: proc(w: ^World) -> []i32 {
    n := MAP_W * MAP_H
    lab := make([]i32, n, context.temp_allocator)
    for &l in lab { l = -1 }
    count := i32(0)
    stack := make([dynamic]int, context.temp_allocator)
    for i in 0 ..< n {
        if w.tiles[i].cost == 0 || lab[i] >= 0 { continue }
        lab[i] = count
        append(&stack, i)
        for len(stack) > 0 {
            c := pop(&stack)
            h := ve.hex_grid_hex(&w.grid, c)
            for d in 0 ..< 6 {
                nb := ve.hex_neighbor(h, d)
                if !hex_in(w, nb) { continue }
                ni := hex_index(w, nb)
                if w.tiles[ni].cost == 0 || lab[ni] >= 0 { continue }
                lab[ni] = count
                append(&stack, ni)
            }
        }
        count += 1
    }
    return lab
}

unit_at :: proc(w: ^World, h: ve.Hex) -> int {
    for u, i in w.units { if u.alive && u.pos == h { return i } }
    return -1
}

city_at :: proc(w: ^World, h: ve.Hex) -> int {
    for c, i in w.cities { if c.pos == h { return i } }
    return -1
}

spawn_unit :: proc(w: ^World, kind: Unit_Kind, f: int, at: ve.Hex) -> int {
    w.next_id += 1
    s := UNIT_STATS[kind]
    append(&w.units, Unit{id = w.next_id, kind = kind, faction = f, pos = at, hp = s.hp, moves = s.move, alive = true})
    return len(w.units) - 1
}

// On the hex if free, else the nearest free passable hex around it.
spawn_near :: proc(w: ^World, kind: Unit_Kind, f: int, at: ve.Hex) -> int {
    for r in 0 ..= 3 {
        for h in ve.hex_ring(at, r, context.temp_allocator) {
            if !hex_in(w, h) || tile_at(w, h).cost == 0 || unit_at(w, h) >= 0 { continue }
            if c := city_at(w, h); c >= 0 && w.cities[c].faction != f { continue }
            return spawn_unit(w, kind, f, h)
        }
    }
    return -1
}

can_found :: proc(w: ^World, h: ve.Hex) -> bool {
    if !hex_in(w, h) || tile_at(w, h).cost == 0 { return false }
    for c in w.cities { if ve.hex_distance(c.pos, h) < 3 { return false } }
    return true
}

found_city :: proc(w: ^World, f: int, h: ve.Hex) -> int {
    k := w.names_used[f]
    w.names_used[f] += 1
    name := CITY_NAMES[f][k % 8]
    if k >= 8 { name = fmt.aprintf("%s %d", name, k / 8 + 1) }
    append(&w.cities, City{name = name, faction = f, pos = h, pop = 1, hp = CITY_HP, build = .Warrior, capital_of = -1, founded = w.turn})
    claim_tiles(w)
    w.events += {.Founded}
    return len(w.cities) - 1
}

CITY_HP :: 20
CITY_RADIUS :: 2

city_def :: proc(c: City) -> int { return 3 + c.pop / 2 }

// Each hex within CITY_RADIUS of a city belongs to the nearest city (ties: the older).
claim_tiles :: proc(w: ^World) {
    for &t in w.tiles { t.owner = -1 }
    for i in 0 ..< MAP_W * MAP_H {
        h := ve.hex_grid_hex(&w.grid, i)
        best, best_d := -1, CITY_RADIUS + 1
        for c, ci in w.cities {
            if d := ve.hex_distance(c.pos, h); d < best_d { best, best_d = ci, d }
        }
        if best >= 0 { w.tiles[i].owner = i8(w.cities[best].faction) }
    }
}

// The hexes a city works this turn: its own hex plus its pop best hexes it owns.
city_yield :: proc(w: ^World, ci: int) -> (food, prod, gold: int) {
    c := w.cities[ci]
    food, prod, gold = tile_yield(tile_at(w, c.pos)^)
    food += 1 // the city centre always feeds a little
    cand := make([dynamic][3]int, context.temp_allocator) // score, food, prod+gold
    for h in ve.hex_range(c.pos, CITY_RADIUS, context.temp_allocator) {
        if h == c.pos || !hex_in(w, h) { continue }
        t := tile_at(w, h)
        if int(t.owner) != c.faction || ve.hex_distance(h, c.pos) > CITY_RADIUS { continue }
        if nearest_city(w, h) != ci { continue }
        f, p, g := tile_yield(t^)
        append(&cand, [3]int{f * 3 + p * 2 + g, f, p * 100 + g})
    }
    // best first (stable: score, then food)
    for i in 1 ..< len(cand) {
        for j := i; j > 0 && (cand[j][0] > cand[j - 1][0] || (cand[j][0] == cand[j - 1][0] && cand[j][1] > cand[j - 1][1])); j -= 1 {
            cand[j], cand[j - 1] = cand[j - 1], cand[j]
        }
    }
    for k in 0 ..< min(c.pop, len(cand)) {
        food += cand[k][1]
        prod += cand[k][2] / 100
        gold += cand[k][2] % 100
    }
    return
}

nearest_city :: proc(w: ^World, h: ve.Hex) -> int {
    best, best_d := -1, 999
    for c, ci in w.cities { if d := ve.hex_distance(c.pos, h); d < best_d { best, best_d = ci, d } }
    return best
}

growth_need :: proc(pop: int) -> int { return 8 + pop * 5 }

update_vision :: proc(w: ^World, f: int) {
    vis := w.visible[f]
    for &v in vis { v = false }
    tmp := make([]bool, MAP_W * MAP_H, context.temp_allocator)
    add :: proc(w: ^World, f: int, at: ve.Hex, r: int, tmp: []bool) {
        ve.hex_fov(&w.grid, at, r, tmp)
        for v, i in tmp { if v { w.visible[f][i] = true; w.explored[f][i] = true } }
    }
    for u in w.units { if u.alive && u.faction == f { add(w, f, u.pos, UNIT_STATS[u.kind].vision, tmp) } }
    for c in w.cities { if c.faction == f { add(w, f, c.pos, 3, tmp) } }
}

// Path costs for one unit: other units block (an enemy on the goal hex is
// allowed: the move ends in an attack), foreign cities block unless they are the goal.
unit_grid :: proc(w: ^World, ui: int, goal: ve.Hex) -> ve.Hex_Grid {
    u := w.units[ui]
    cost := make([]u8, MAP_W * MAP_H, context.temp_allocator)
    copy(cost, w.grid.cost)
    for o, i in w.units {
        if i == ui || !o.alive || o.pos == goal { continue }
        cost[hex_index(w, o.pos)] = 0
    }
    for c in w.cities { if c.faction != u.faction && c.pos != goal { cost[hex_index(w, c.pos)] = 0 } }
    return ve.Hex_Grid{w = MAP_W, h = MAP_H, kind = HEX_KIND, cost = cost}
}

// Move a unit toward goal as far as its moves allow, attacking what stands on
// the goal when it gets next to it. Keeps the goal for later turns. Returns
// whether anything happened.
unit_go :: proc(w: ^World, ui: int, goal: ve.Hex) -> bool {
    u := &w.units[ui]
    if !u.alive || u.moves <= 0 || goal == u.pos { return false }
    u.goal, u.has_goal = goal, true
    acted := false
    for u.moves > 0 && u.pos != goal {
        s := UNIT_STATS[u.kind]
        // in range of an enemy on the goal: attack
        if enemy_on(w, goal, u.faction) && s.atk > 0 && ve.hex_distance(u.pos, goal) <= s.range {
            if s.range > 1 && !ve.hex_line_clear(&w.grid, u.pos, goal) { break }
            attack(w, ui, goal)
            return true
        }
        g := unit_grid(w, ui, goal)
        path, _, ok := ve.hex_path(&g, u.pos, goal, 4000, context.temp_allocator)
        if !ok || len(path) < 2 { break }
        next := path[1]
        c := int(tile_at(w, next).cost)
        if c > u.moves && u.moves < s.move { break } // not enough left (a full unit may always take one step)
        if enemy_on(w, next, u.faction) || unit_at(w, next) >= 0 { break }
        u.pos = next
        u.moves = max(u.moves - c, 0)
        acted = true
        w.events += {.Moved}
        // walking into an empty enemy city captures it
        if ci := city_at(w, next); ci >= 0 && w.cities[ci].faction != u.faction && s.atk > 0 { capture(w, ci, u.faction); u.moves = 0 }
        update_vision(w, u.faction)
    }
    if u.pos == goal { u.has_goal = false }
    return acted
}

enemy_on :: proc(w: ^World, h: ve.Hex, f: int) -> bool {
    if i := unit_at(w, h); i >= 0 && w.units[i].faction != f { return true }
    if ci := city_at(w, h); ci >= 0 && w.cities[ci].faction != f { return true }
    return false
}

roll :: proc(w: ^World, hi: int) -> int { return ve.rng_range_i(&w.rng, 0, hi) }

attack :: proc(w: ^World, ui: int, target: ve.Hex) {
    a := &w.units[ui]
    s := UNIT_STATS[a.kind]
    a.moves = 0
    a.has_goal = false
    w.events += {.Attack}
    if ci := city_at(w, target); ci >= 0 && w.cities[ci].faction != a.faction {
        siege(w, ui, ci)
        return
    }
    if di := unit_at(w, target); di >= 0 {
        d := &w.units[di]
        ds := UNIT_STATS[d.kind]
        bonus := city_at(w, target) >= 0 ? 2 : (tile_at(w, target).cost >= 2 ? 1 : 0)
        dmg := s.range > 1 ? max(1, s.atk * 2 - (ds.def + bonus) + roll(w, 1)) : max(1, s.atk * 3 - (ds.def + bonus) + roll(w, 2)) // shots hit softer than blades
        d.hp -= dmg
        w.events += {.Hit}
        if d.hp <= 0 {
            d.alive = false
            w.kills[a.faction] += 1
            w.events += {.Kill}
            if d.faction == PLAYER { w.events += {.Lost_Unit} }
            say(w, fmt.tprintf("%s %s defeats a %s %s", faction_adj(a.faction), s.name, faction_adj(d.faction), ds.name))
            // melee winners advance into an empty hex
            if s.range == 1 && city_at(w, target) < 0 && tile_at(w, target).cost > 0 { a.pos = target }
        } else if s.range == 1 && ds.atk > 0 {
            back := max(0, ds.def * 2 - s.def + roll(w, 1))
            a.hp -= back
            if a.hp <= 0 {
                a.alive = false
                w.kills[d.faction] += 1
                if a.faction == PLAYER { w.events += {.Lost_Unit} }
                say(w, fmt.tprintf("a %s %s falls attacking", faction_adj(a.faction), s.name))
            }
        }
    }
    update_vision(w, a.faction)
}

// An attack on a city strikes its walls; the garrison adds its defence.
// Walls at zero fall to a blade: the garrison dies and the city changes hands.
siege :: proc(w: ^World, ui: int, ci: int) {
    a := &w.units[ui]
    s := UNIT_STATS[a.kind]
    c := &w.cities[ci]
    def := city_def(c^)
    if g := unit_at(w, c.pos); g >= 0 && w.units[g].faction == c.faction { def += UNIT_STATS[w.units[g].kind].def }
    dmg := max(1, s.atk * 2 - def / 2 + roll(w, 2))
    c.hp = max(c.hp - dmg, 0)
    c.besieged = true
    w.events += {.Hit}
    if s.range == 1 {
        back := max(0, def - s.def - 1 + roll(w, 1))
        a.hp -= back
        if a.hp <= 0 {
            a.alive = false
            w.kills[c.faction] += 1
            if a.faction == PLAYER { w.events += {.Lost_Unit} }
            say(w, fmt.tprintf("a %s %s falls at the walls of %s", faction_adj(a.faction), s.name, c.name))
            update_vision(w, a.faction)
            return
        }
    }
    if c.hp <= 0 && s.range == 1 {
        for &o in w.units {
            if o.alive && o.pos == c.pos && o.faction != a.faction {
                o.alive = false
                w.kills[a.faction] += 1
                if o.faction == PLAYER { w.events += {.Lost_Unit} }
            }
        }
        a.pos = c.pos
        capture(w, ci, a.faction)
    }
    update_vision(w, a.faction)
}

FACTION_ADJ := [FACTIONS]string{"Azure", "Crimson", "Amber"}
faction_adj :: proc(f: int) -> string { return FACTION_ADJ[f] }

// A city changes hands; a capital that falls takes its faction with it.
capture :: proc(w: ^World, ci: int, by: int) {
    c := &w.cities[ci]
    old := c.faction
    c.faction = by
    c.hp = CITY_HP / 2
    c.pop = max(1, c.pop / 2)
    c.food, c.prod = 0, 0
    w.events += {.Captured}
    say(w, fmt.tprintf("%s takes %s", FACTION_NAMES[by], c.name))
    if c.capital_of == old {
        // the old faction is gone: its cities and units go too
        w.alive[old] = false
        for &o in w.cities { if o.faction == old { o.faction = by; o.hp = CITY_HP / 2 } }
        for &u in w.units { if u.alive && u.faction == old { u.alive = false } }
        say(w, fmt.tprintf("%s has fallen", FACTION_NAMES[old]))
        if old == PLAYER { w.events += {.Lost} }
    }
    claim_tiles(w)
    check_end(w)
}

score :: proc(w: ^World, f: int) -> int {
    if !w.alive[f] { return 0 }
    s := w.gold[f] / 10 + w.kills[f] * 3
    for c in w.cities { if c.faction == f { s += 20 + c.pop * 6 } }
    for t in w.tiles { if int(t.owner) == f { s += 1 } }
    return s
}

check_end :: proc(w: ^World) {
    if w.over { return }
    if !w.alive[PLAYER] {
        w.over, w.winner, w.win_kind = true, -1, "capital fallen"
        w.events += {.Lost}
        return
    }
    rivals := 0
    for f in 1 ..< FACTIONS { if w.alive[f] { rivals += 1 } }
    if rivals == 0 {
        w.over, w.winner, w.win_kind = true, PLAYER, "domination"
        w.events += {.Won}
        return
    }
    if w.turn > TURN_LIMIT {
        best := PLAYER
        for f in 1 ..< FACTIONS { if score(w, f) > score(w, best) { best = f } }
        w.over, w.winner, w.win_kind = true, best == PLAYER ? PLAYER : best, "score"
        w.events += best == PLAYER ? {.Won} : {.Lost}
    }
}

// End of a round: every faction's cities grow, build and heal; units heal and
// get their moves back; then the next turn begins.
end_round :: proc(w: ^World) {
    for &c, ci in w.cities {
        f := c.faction
        food, prod, gold := city_yield(w, ci)
        w.gold[f] += gold
        c.food += food - c.pop * 2
        if c.food >= growth_need(c.pop) { c.food = 0; c.pop += 1; if f == PLAYER { w.events += {.Grew} } }
        if c.food < 0 { c.food = 0; if c.pop > 1 { c.pop -= 1 } }
        c.prod += prod
        cost := UNIT_STATS[c.build].cost
        if c.prod >= cost && (c.build != .Settler || c.pop >= 2) {
            if spawn_near(w, c.build, f, c.pos) >= 0 {
                c.prod -= cost
                if c.build == .Settler { c.pop -= 1 }
                if f == PLAYER { w.events += {.Built}; say(w, fmt.tprintf("%s builds a %s", c.name, UNIT_STATS[c.build].name)) }
            }
        }
        if !c.besieged { c.hp = min(c.hp + 2, CITY_HP) }
        c.besieged = false
    }
    for &u in w.units {
        if !u.alive { continue }
        s := UNIT_STATS[u.kind]
        if u.moves == s.move { u.hp = min(u.hp + 2, s.hp) } // rested
        u.moves = s.move
    }
    // drop the dead (indices of units change: clear the selection)
    k := 0
    for u in w.units { if u.alive { w.units[k] = u; k += 1 } }
    resize(&w.units, k)
    w.selected = -1
    w.turn += 1
    for f in 0 ..< FACTIONS { update_vision(w, f) }
    w.events += {.Turn}
    check_end(w)
}

// The player ends the turn: the rivals move, then the round ends.
end_turn :: proc(w: ^World) {
    for f in 1 ..< FACTIONS {
        if w.over { return }
        if w.alive[f] { ai_take_turn(w, f) }
    }
    if !w.over { end_round(w) }
}

found_with :: proc(w: ^World, ui: int) -> bool {
    u := &w.units[ui]
    if u.kind != .Settler || !u.alive || u.moves <= 0 || !can_found(w, u.pos) { return false }
    f := u.faction
    u.alive = false
    ci := found_city(w, f, u.pos)
    if f == PLAYER { say(w, fmt.tprintf("%s founded", w.cities[ci].name)) }
    update_vision(w, f)
    return true
}

world_hash :: proc(w: ^World) -> u64 {
    sw: ve.Ser_Writer
    defer ve.ser_writer_destroy(&sw)
    ve.ser_write_i32(&sw, i32(w.turn))
    for u in w.units {
        if !u.alive { continue }
        for v in ([?]int{int(u.id), int(u.kind), u.faction, u.pos.x, u.pos.y, u.hp, u.moves}) { ve.ser_write_i32(&sw, i32(v)) }
    }
    for c in w.cities { for v in ([?]int{c.faction, c.pos.x, c.pos.y, c.pop, c.food, c.prod, c.hp, int(c.build)}) { ve.ser_write_i32(&sw, i32(v)) } }
    for f in 0 ..< FACTIONS { ve.ser_write_i32(&sw, i32(w.gold[f])); ve.ser_write_bool(&sw, w.alive[f]) }
    for v in w.rng.s { ve.ser_write_u64(&sw, v) }
    return ve.ser_hash(sw.buf[:])
}

// Invariants; "" when all hold.
world_check :: proc(w: ^World) -> string {
    for u, i in w.units {
        if !u.alive { continue }
        if !hex_in(w, u.pos) || tile_at(w, u.pos).cost == 0 { return fmt.tprintf("unit %d off the land", i) }
        for o, j in w.units { if j > i && o.alive && o.pos == u.pos { return "two units on one hex" } }
        if ci := city_at(w, u.pos); ci >= 0 && w.cities[ci].faction != u.faction { return "a unit inside a foreign city" }
        if u.hp <= 0 || u.hp > UNIT_STATS[u.kind].hp { return "unit hp out of range" }
    }
    for c, i in w.cities {
        for o, j in w.cities { if j > i && ve.hex_distance(o.pos, c.pos) < 3 && o.founded > 0 && c.founded > 0 { return "cities too close" } }
        if c.pop < 1 || c.hp > CITY_HP { return "city out of range" }
    }
    return ""
}
