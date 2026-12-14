package colony

// The game: a seeded valley from the engine's biome map (pcg_biome.odin:
// water, forest, hills, grass), a camp of five settlers, and a year of the
// environment kit's clock and weather (env_time.odin, env_weather.odin): an
// hour every three seconds, seasons of four days, snow in winter. The player
// designates work (chop, mine, farm plots, beds, heaters); the settlers
// choose what to do from their needs (food, rest, warmth) and the open jobs,
// walk there over the grid and carry what they make to the camp. Fixed step
// (DT), deterministic for a seed: one Rng, no clock, no map order.

import "core:math"
import "core:strings"
import ve "voidengine:core"

DT :: f32(1.0 / 60)
MAP_W :: 44
MAP_H :: 26
HOUR_SECONDS :: f32(3)
DAYS_PER_SEASON :: 4
WIN_DAY :: 16      // the first morning of the second spring
MIN_ALIVE :: 3     // fewer settlers than this and the colony is lost
START_HOUR :: f32(7)
SETTLERS :: 5
SPEED :: f32(2.6) // tiles per second
BED_WOOD :: 8
HEATER_STONE :: 6
HEATER_RANGE :: f32(3.5)
HEAT_BURN_H :: f32(2) // hours of heat from one wood
MEAL :: f32(55)

Tile :: enum u8 { Ground, Water, Tree, Rock, Bush, Plot, Bed, Heater, Camp }

Order :: enum u8 { None, Chop, Mine, Plot, Bed, Heater }
ORDER_NAMES := [Order]string{.None = "Clear", .Chop = "Chop", .Mine = "Mine", .Plot = "Farm plot", .Bed = "Bed", .Heater = "Heater"}

Job :: enum u8 { Idle, Eat, Sleep, Warm, Chop, Mine, Gather, Sow, Harvest, Build, Haul }
JOB_NAMES := [Job]string{.Idle = "idle", .Eat = "eating", .Sleep = "sleeping", .Warm = "warming up", .Chop = "chopping", .Mine = "mining", .Gather = "picking berries", .Sow = "sowing", .Harvest = "harvesting", .Build = "building", .Haul = "hauling"}

Goods :: enum u8 { None, Wood, Stone, Food }

Settler :: struct {
    name:    string,
    pos:     [2]f32, // tile units, centre of a tile at +0.5
    at:      [2]int, // the tile walked to last
    path:    [dynamic][2]int,
    job:     Job,
    target:  [2]int, // the tile worked
    work:    f32,    // seconds of work left
    carry:   Goods,
    amount:  int,
    food, rest, warmth, health: f32, // 0..100
    alive:   bool,
    asleep:  bool,
    cause:   string,
}

Event :: enum u8 { Chop, Mine, Gather, Harvest, Sow, Build, Eat, Order, Deny, Death, Dawn, Won, Lost, Thunder }

World :: struct {
    seed:      u64,
    rng:       ve.Rng,
    env:       ve.Env_State,
    biome:     [MAP_W * MAP_H]ve.Biome,
    tiles:     [MAP_W * MAP_H]Tile,
    orders:    [MAP_W * MAP_H]Order,
    claim:     [MAP_W * MAP_H]i8,  // settler index + 1 working a tile
    grow:      [MAP_W * MAP_H]f32, // plot: hours grown (-1 unsown); bush: hours to berries (0 = ripe)
    fuel:      [MAP_W * MAP_H]f32, // heater: hours of heat left
    camp:      [2]int,
    settlers:  [dynamic]Settler,
    wood, stone, food: int,
    day:       int,
    cursor:    [2]int,
    tool:      Order,
    frame:     int,
    made:      [Goods]int,
    meals:     int,
    built_beds, built_heaters: int,
    over, won: bool,
    events:    bit_set[Event],
    log:       [dynamic]string,
}

NAMES := [?]string{"Ada", "Bram", "Cora", "Dov", "Esme", "Finn", "Gale", "Hollis"}

idx :: #force_inline proc "contextless" (p: [2]int) -> int { return p.y * MAP_W + p.x }
in_map :: #force_inline proc "contextless" (p: [2]int) -> bool { return p.x >= 0 && p.y >= 0 && p.x < MAP_W && p.y < MAP_H }
tile :: proc "contextless" (w: ^World, p: [2]int) -> Tile { return in_map(p) ? w.tiles[idx(p)] : .Water }

walkable :: proc "contextless" (t: Tile) -> bool {
    #partial switch t {
    case .Water, .Tree, .Rock, .Bush, .Heater: return false
    }
    return true
}

season_of :: proc(w: ^World) -> ve.Season { return ve.env_date(w.env.clock).season }
alive_count :: proc(w: ^World) -> (n: int) { for s in w.settlers { if s.alive { n += 1 } }; return }

say :: proc(w: ^World, s: string) { append(&w.log, strings.clone(s)) }

world_init :: proc(w: ^World, seed: u64) {
    w^ = {}
    w.seed = seed
    w.rng = ve.rng_make(seed)
    w.env = ve.env_state_make(ve.rng_seed_derive(seed, 1), hour = START_HOUR, scale = 1.0 / HOUR_SECONDS, days_per_season = DAYS_PER_SEASON)
    w.env.params.latitude = 46
    w.wood, w.stone, w.food = 10, 0, 10
    w.tool = .Chop
    make_valley(w)
    w.cursor = w.camp
    for i in 0 ..< SETTLERS {
        s := Settler{name = NAMES[i], food = 80, rest = 90, warmth = 100, health = 100, alive = true}
        p := w.camp + [2]int{i % 3 - 1, i / 3 + 1}
        if !walkable(tile(w, p)) { p = w.camp }
        s.at = p
        s.pos = {f32(p.x) + 0.5, f32(p.y) + 0.5}
        append(&w.settlers, s)
    }
}

world_destroy :: proc(w: ^World) {
    for &s in w.settlers { delete(s.path) }
    delete(w.settlers)
    for s in w.log { delete(s) }
    delete(w.log)
    w^ = {}
}

// The valley: the biome map classified into tiles; the camp on open ground
// nearest the middle with trees, rock and berries within reach.
make_valley :: proc(w: ^World) {
    p := ve.BIOME_PARAMS_DEFAULT
    p.island = 0
    p.sea_level = 0.33
    p.frequency = 0.07
    p.hill_level = 0.66
    m := ve.biome_map_generate(MAP_W, MAP_H, p, ve.rng_seed_derive(w.seed, 2))
    defer ve.biome_map_destroy(&m)
    r := &w.rng
    for y in 0 ..< MAP_H {
        for x in 0 ..< MAP_W {
            b := ve.biome_at(&m, x, y)
            i := idx({x, y})
            w.biome[i] = b
            t := Tile.Ground
            #partial switch b {
            case .Ocean, .Coast: t = .Water
            case .Forest, .Rainforest, .Taiga: t = ve.rng_chance(r, 0.62) ? .Tree : .Ground
            case .Swamp: t = ve.rng_chance(r, 0.25) ? .Tree : .Ground
            case .Hills: t = ve.rng_chance(r, 0.28) ? .Rock : .Ground
            case .Mountain, .Snow: t = ve.rng_chance(r, 0.55) ? .Rock : .Ground
            case .Grassland, .Savanna: t = ve.rng_chance(r, 0.05) ? .Bush : (ve.rng_chance(r, 0.04) ? .Tree : .Ground)
            }
            w.tiles[i] = t
        }
    }
    // the camp: the ground tile nearest the middle with a clear 5x5 around
    best, bd := [2]int{MAP_W / 2, MAP_H / 2}, 1 << 30
    for y in 3 ..< MAP_H - 3 {
        for x in 3 ..< MAP_W - 3 {
            ok := true
            for dy in -2 ..= 2 { for dx in -2 ..= 2 { if w.tiles[idx({x + dx, y + dy})] == .Water { ok = false } } }
            if !ok { continue }
            d := (x - MAP_W / 2) * (x - MAP_W / 2) + (y - MAP_H / 2) * (y - MAP_H / 2) * 3
            if d < bd { best, bd = {x, y}, d }
        }
    }
    w.camp = best
    for dy in -2 ..= 2 { for dx in -2 ..= 2 { w.tiles[idx(best + {dx, dy})] = .Ground } }
    w.tiles[idx(best)] = .Camp
    // make sure of the means to live: trees, rock and berries within reach
    // of the camp (a seed whose land lacks one gets a grove or an outcrop)
    reach := bfs(w, {best})
    need := [3]Tile{.Tree, .Rock, .Bush}
    want := [3]int{44, 8, 10}
    for t, k in need {
        n := 0
        for i in 0 ..< MAP_W * MAP_H { if w.tiles[i] == t && near_reached(w, &reach, i) { n += 1 } }
        for tries := 0; n < want[k] && tries < 4000; tries += 1 {
            q := best + {ve.rng_range_i(r, -12, 12), ve.rng_range_i(r, -9, 9)}
            if !in_map(q) || abs(q.x - best.x) + abs(q.y - best.y) < 4 { continue }
            if w.tiles[idx(q)] != .Ground || reach[idx(q)] < 0 { continue }
            before := reached(&reach)
            w.tiles[idx(q)] = t
            after := bfs(w, {best})
            if reached(&after) != before - 1 { w.tiles[idx(q)] = .Ground; continue } // it would cut ground off
            reach = after
            n += 1
        }
    }
    for i in 0 ..< MAP_W * MAP_H {
        w.grow[i] = w.tiles[i] == .Bush ? 0 : -1
    }
}

N :: MAP_W * MAP_H
DIRS := [4][2]int{{0, -1}, {1, 0}, {0, 1}, {-1, 0}}

// Steps from the start set over walkable tiles (-1: unreachable).
bfs :: proc(w: ^World, starts: [][2]int) -> (dist: [N]i16) {
    for &d in dist { d = -1 }
    queue: [N]i32
    head, tail := 0, 0
    for s in starts {
        if in_map(s) && dist[idx(s)] < 0 { dist[idx(s)] = 0; queue[tail] = i32(idx(s)); tail += 1 }
    }
    for head < tail {
        i := int(queue[head]); head += 1
        p := [2]int{i % MAP_W, i / MAP_W}
        for d in DIRS {
            q := p + d
            if !in_map(q) || !walkable(tile(w, q)) || dist[idx(q)] >= 0 { continue }
            dist[idx(q)] = dist[i] + 1
            queue[tail] = i32(idx(q)); tail += 1
        }
    }
    return
}

reached :: proc(d: ^[N]i16) -> (n: int) { for v in d { if v >= 0 { n += 1 } }; return }

// A blocked tile next to a reached one (trees, rock, bushes are worked from beside).
near_reached :: proc(w: ^World, reach: ^[N]i16, i: int) -> bool {
    p := [2]int{i % MAP_W, i / MAP_W}
    for d in DIRS { q := p + d; if in_map(q) && reach[idx(q)] >= 0 { return true } }
    return false
}

// --------------------------------------------------------------- the player

// Put the selected order on the cursor tile (or clear it). True when it
// changed something.
designate :: proc(w: ^World) -> bool {
    c := w.cursor
    i := idx(c)
    t := w.tiles[i]
    want := w.tool
    ok := false
    switch want {
    case .None: ok = w.orders[i] != .None
    case .Chop: ok = t == .Tree
    case .Mine: ok = t == .Rock
    case .Plot, .Bed, .Heater: ok = t == .Ground && c != w.camp
    }
    if !ok || w.orders[i] == want { w.events += {.Deny}; return false }
    w.orders[i] = want
    w.events += {.Order}
    return true
}

// ------------------------------------------------------------- the settlers

hours :: #force_inline proc "contextless" () -> f32 { return DT / HOUR_SECONDS }

night :: proc(w: ^World) -> bool { h := w.env.clock.hour; return h >= 21.5 || h < 6 }

cold :: proc(w: ^World) -> f32 {
    // warmth lost per hour away from a heater
    s := season_of(w)
    c: f32 = 0
    switch s {
    case .Winter: c = 7
    case .Autumn: c = night(w) ? 2.5 : 0
    case .Spring: c = night(w) ? 1 : 0
    case .Summer:
    }
    return c + 5 * w.env.weather.mix.snow + 1.5 * w.env.weather.mix.rain
}

heat_at :: proc(w: ^World, p: [2]f32) -> bool {
    r := 4 // ceil(HEATER_RANGE)
    c := [2]int{int(p.x), int(p.y)}
    for dy in -r ..= r {
        for dx in -r ..= r {
            q := c + {dx, dy}
            if !in_map(q) || w.tiles[idx(q)] != .Heater || (w.fuel[idx(q)] <= 0 && w.wood <= 0) { continue }
            d := p - [2]f32{f32(q.x) + 0.5, f32(q.y) + 0.5}
            if d.x * d.x + d.y * d.y <= HEATER_RANGE * HEATER_RANGE { return true }
        }
    }
    return false
}

someone_near :: proc(w: ^World, i: int) -> bool {
    c := [2]f32{f32(i % MAP_W) + 0.5, f32(i / MAP_W) + 0.5}
    for s in w.settlers {
        if !s.alive { continue }
        d := s.pos - c
        if d.x * d.x + d.y * d.y <= HEATER_RANGE * HEATER_RANGE { return true }
    }
    return false
}

// The work spot for a job on tile t: blocked tiles are worked from a side.
works_from_side :: proc(w: ^World, i: int) -> bool {
    t := w.tiles[i]
    return t == .Tree || t == .Rock || t == .Bush || t == .Heater || (t == .Ground && w.orders[i] == .Heater)
}

// What a tile offers settler k now.
job_at :: proc(w: ^World, i: int, k: int) -> Job {
    if w.claim[i] != 0 && int(w.claim[i]) != k + 1 { return .Idle }
    t := w.tiles[i]
    o := w.orders[i]
    #partial switch t {
    case .Tree: if o == .Chop { return .Chop }
    case .Rock: if o == .Mine { return .Mine }
    case .Bush: if w.grow[i] == 0 && season_of(w) != .Winter { return .Gather }
    case .Plot:
        if w.grow[i] < 0 && season_of(w) != .Winter && season_of(w) != .Autumn { return .Sow }
        if w.grow[i] >= plot_hours() { return .Harvest }
    case .Ground:
        switch o {
        case .Plot: return .Build
        case .Bed: if w.wood >= BED_WOOD { return .Build }
        case .Heater: if w.stone >= HEATER_STONE { return .Build }
        case .None, .Chop, .Mine:
        }
    }
    return .Idle
}

plot_hours :: #force_inline proc "contextless" () -> f32 { return 40 }

JOB_SECONDS := [Job]f32{.Idle = 0, .Eat = 1.2, .Sleep = 0, .Warm = 0, .Chop = 3, .Mine = 4, .Gather = 1.4, .Sow = 1.4, .Harvest = 1.6, .Build = 4, .Haul = 0.4}

// The nearest open job by walking distance, with the tile to stand on.
find_job :: proc(w: ^World, k: int) -> (job: Job, target, stand: [2]int, ok: bool) {
    s := &w.settlers[k]
    from := bfs(w, {s.at})
    best := i16(32000)
    for i in 0 ..< N {
        j := job_at(w, i, k)
        if j == .Idle { continue }
        p := [2]int{i % MAP_W, i / MAP_W}
        if works_from_side(w, i) {
            for d in DIRS {
                q := p + d
                if in_map(q) && from[idx(q)] >= 0 && from[idx(q)] < best { best, job, target, stand, ok = from[idx(q)], j, p, q, true }
            }
        } else if from[i] >= 0 && from[i] < best {
            best, job, target, stand, ok = from[i], j, p, p, true
        }
    }
    return
}

// A path of tiles from the settler's tile to the goal (empty when there).
path_to :: proc(w: ^World, s: ^Settler, goal: [2]int) -> bool {
    clear(&s.path)
    if s.at == goal { return true }
    to := bfs(w, {goal})
    here := to[idx(s.at)]
    if here < 0 { return false }
    p := s.at
    for here > 0 {
        moved := false
        for d in DIRS {
            q := p + d
            if in_map(q) && walkable(tile(w, q)) && to[idx(q)] == here - 1 { p = q; here -= 1; append(&s.path, p); moved = true; break }
        }
        if !moved { return false }
    }
    return true
}

// The nearest free bed, else the camp.
bed_for :: proc(w: ^World, k: int) -> [2]int {
    from := bfs(w, {w.settlers[k].at})
    best, at := i16(32000), w.camp
    for i in 0 ..< N {
        if w.tiles[i] != .Bed || from[i] < 0 || from[i] >= best { continue }
        if w.claim[i] != 0 && int(w.claim[i]) != k + 1 { continue }
        best, at = from[i], [2]int{i % MAP_W, i / MAP_W}
    }
    return at
}

// The nearest walkable tile warmed by a lit heater.
warm_spot :: proc(w: ^World, k: int) -> (at: [2]int, ok: bool) {
    from := bfs(w, {w.settlers[k].at})
    best := i16(32000)
    for i in 0 ..< N {
        if from[i] < 0 || from[i] >= best { continue }
        p := [2]int{i % MAP_W, i / MAP_W}
        if heat_at(w, {f32(p.x) + 0.5, f32(p.y) + 0.5}) { best, at, ok = from[i], p, true }
    }
    return
}

release :: proc(w: ^World, k: int) {
    for &c in w.claim { if int(c) == k + 1 { c = 0 } }
}

// Choose what settler k does next.
decide :: proc(w: ^World, k: int) {
    s := &w.settlers[k]
    release(w, k)
    s.asleep = false
    s.work = 0
    // carrying something: to the camp
    if s.carry != .None {
        s.job = .Haul
        s.target = w.camp
        path_to(w, s, w.camp)
        return
    }
    if s.food < 35 && w.food > 0 {
        s.job, s.target = .Eat, w.camp
        path_to(w, s, w.camp)
        return
    }
    if s.warmth < 45 && cold(w) > 0 {
        if at, ok := warm_spot(w, k); ok {
            s.job, s.target = .Warm, at
            path_to(w, s, at)
            return
        }
    }
    if night(w) || s.rest < 18 {
        b := bed_for(w, k)
        if w.tiles[idx(b)] == .Bed { w.claim[idx(b)] = i8(k + 1) }
        s.job, s.target = .Sleep, b
        path_to(w, s, b)
        return
    }
    if j, target, stand, ok := find_job(w, k); ok {
        s.job, s.target = j, target
        w.claim[idx(target)] = i8(k + 1)
        path_to(w, s, stand)
        return
    }
    // nothing to do: stand by the camp (warm there if a heater is lit)
    s.job = .Idle
    s.target = w.camp
    spot := w.camp + DIRS[k % 4]
    if !walkable(tile(w, spot)) { spot = w.camp }
    path_to(w, s, spot)
}

// Anyone standing on a tile that just became solid steps to a free side.
step_aside :: proc(w: ^World, p: [2]int) {
    for &o in w.settlers {
        if !o.alive || o.at != p { continue }
        for d in DIRS {
            q := p + d
            if in_map(q) && walkable(tile(w, q)) { o.at = q; o.pos = {f32(q.x) + 0.5, f32(q.y) + 0.5}; clear(&o.path); break }
        }
    }
}

// Work finished on settler k's target.
finish :: proc(w: ^World, k: int) {
    s := &w.settlers[k]
    i := idx(s.target)
    #partial switch s.job {
    case .Chop:
        if w.tiles[i] == .Tree { w.tiles[i] = .Ground; w.orders[i] = .None; s.carry, s.amount = .Wood, 5; w.events += {.Chop} }
    case .Mine:
        if w.tiles[i] == .Rock { w.tiles[i] = .Ground; w.orders[i] = .None; s.carry, s.amount = .Stone, 3; w.events += {.Mine} }
    case .Gather:
        if w.tiles[i] == .Bush && w.grow[i] == 0 { w.grow[i] = 30; s.carry, s.amount = .Food, 2; w.events += {.Gather} }
    case .Sow:
        if w.tiles[i] == .Plot && w.grow[i] < 0 { w.grow[i] = 0; w.events += {.Sow} }
    case .Harvest:
        if w.tiles[i] == .Plot && w.grow[i] >= plot_hours() { w.grow[i] = -1; s.carry, s.amount = .Food, 4; w.events += {.Harvest} }
    case .Build:
        if w.tiles[i] == .Ground {
            switch w.orders[i] {
            case .Plot: w.tiles[i] = .Plot; w.grow[i] = -1
            case .Bed:
                if w.wood >= BED_WOOD { w.wood -= BED_WOOD; w.tiles[i] = .Bed; w.built_beds += 1 }
            case .Heater:
                if w.stone >= HEATER_STONE {
                    w.stone -= HEATER_STONE
                    w.tiles[i] = .Heater
                    w.built_heaters += 1
                    step_aside(w, s.target)
                }
            case .None, .Chop, .Mine:
            }
            if w.tiles[i] != .Ground { w.orders[i] = .None; w.events += {.Build} }
        }
    case .Eat:
        if w.food > 0 { w.food -= 1; s.food = min(s.food + MEAL, 100); w.meals += 1; w.events += {.Eat} }
    case .Haul:
        switch s.carry {
        case .Wood: w.wood += s.amount
        case .Stone: w.stone += s.amount
        case .Food: w.food += s.amount
        case .None:
        }
        w.made[s.carry] += s.amount
        s.carry, s.amount = .None, 0
    }
    w.claim[i] = 0
}

step_settler :: proc(w: ^World, k: int) {
    s := &w.settlers[k]
    if !s.alive { return }
    h := hours()
    // needs
    s.food = max(s.food - (s.asleep ? 2 : 4) * h, 0)
    if s.asleep {
        s.rest = min(s.rest + (w.tiles[idx(s.at)] == .Bed ? 12 : 7) * h, 100)
    } else {
        s.rest = max(s.rest - 4 * h, 0)
    }
    if heat_at(w, s.pos) {
        s.warmth = min(s.warmth + 16 * h, 100)
    } else {
        c := cold(w)
        if c > 0 { s.warmth = max(s.warmth - c * h * (s.asleep && w.tiles[idx(s.at)] == .Bed ? 0.6 : 1), 0) } else { s.warmth = min(s.warmth + 6 * h, 100) }
    }
    harm: f32 = 0
    if s.food <= 0 { harm += 6; s.cause = "hunger" }
    if s.warmth <= 0 { harm += 9; s.cause = "cold" }
    if s.rest <= 0 { harm += 3; s.cause = "exhaustion" }
    if harm > 0 { s.health = max(s.health - harm * h, 0) } else { s.health = min(s.health + 3 * h, 100) }
    if s.health <= 0 {
        s.alive = false
        release(w, k)
        clear(&s.path)
        w.events += {.Death}
        say(w, strings.concatenate({s.name, " died of ", s.cause}, context.temp_allocator))
        return
    }
    // walking
    if len(s.path) > 0 {
        next := s.path[0]
        if !walkable(tile(w, next)) { decide(w, k); return } // the way changed (a heater went up)
        goal := [2]f32{f32(next.x) + 0.5, f32(next.y) + 0.5}
        d := goal - s.pos
        l := math.sqrt(d.x * d.x + d.y * d.y)
        st := SPEED * DT
        if l <= st {
            s.pos = goal
            s.at = next
            ordered_remove(&s.path, 0)
        } else {
            s.pos += d / l * st
        }
        return
    }
    // there: work, sleep, warm, or decide again
    switch s.job {
    case .Sleep:
        s.asleep = true
        if !night(w) && s.rest >= 85 { decide(w, k) }
        if s.food < 20 && w.food > 0 { decide(w, k) }
        if s.warmth < 30 && cold(w) > 0 { if _, ok := warm_spot(w, k); ok { decide(w, k) } }
    case .Warm:
        if s.warmth >= 92 || cold(w) <= 0 || !heat_at(w, s.pos) { decide(w, k) }
    case .Idle:
        // look again every half hour of game time
        if (w.frame + k * 17) % 90 == 0 { decide(w, k) }
    case .Eat, .Chop, .Mine, .Gather, .Sow, .Harvest, .Build, .Haul:
        if s.work <= 0 { s.work = JOB_SECONDS[s.job] }
        s.work -= DT
        if s.work <= 0 {
            finish(w, k)
            decide(w, k)
        }
    }
}

// One fixed step of the valley.
world_tick :: proc(w: ^World) {
    if w.over { return }
    w.frame += 1
    flash := w.env.weather.flash
    rolled := ve.env_state_step(&w.env, DT)
    if w.env.weather.flash > flash + 0.5 { w.events += {.Thunder} }
    if rolled > 0 {
        w.day = w.env.clock.day
        w.events += {.Dawn}
        d := ve.env_date(w.env.clock)
        if d.day_of_season == 0 { say(w, strings.concatenate({ve.SEASON_NAMES[d.season], " comes"}, context.temp_allocator)) }
    }
    if w.day >= WIN_DAY && w.env.clock.hour >= START_HOUR {
        w.over, w.won = true, true
        w.events += {.Won}
        return
    }
    h := hours()
    win := season_of(w) == .Winter
    cool := cold(w) > 0
    for i in 0 ..< N {
        #partial switch w.tiles[i] {
        case .Plot:
            if w.grow[i] >= 0 && !win { w.grow[i] = min(w.grow[i] + h * (1 + 0.5 * w.env.weather.mix.rain), plot_hours()) }
        case .Bush:
            if w.grow[i] > 0 && !win { w.grow[i] = max(w.grow[i] - h, 0) }
        case .Heater:
            // a heater burns while it is cold and someone is by it: a wood
            // from the camp each HEAT_BURN_H hours
            if cool && someone_near(w, i) {
                if w.fuel[i] <= 0 && w.wood > 0 { w.wood -= 1; w.fuel[i] += HEAT_BURN_H }
                w.fuel[i] = max(w.fuel[i] - h, 0)
            }
        }
    }
    for k in 0 ..< len(w.settlers) {
        s := &w.settlers[k]
        if s.alive && s.job == .Idle && len(s.path) == 0 && s.work <= 0 && w.frame == 1 { decide(w, k) }
        step_settler(w, k)
    }
    if alive_count(w) < MIN_ALIVE {
        w.over = true
        w.events += {.Lost}
    }
}

// Everything that must hold every frame; "" when it does.
world_check :: proc(w: ^World) -> string {
    if w.wood < 0 || w.stone < 0 || w.food < 0 { return "negative stock" }
    for s, k in w.settlers {
        if !s.alive { continue }
        if !in_map(s.at) || !walkable(tile(w, s.at)) { return "a settler stands in a wall" }
        for v in ([4]f32{s.food, s.rest, s.warmth, s.health}) { if v < 0 || v > 100 { return "a need out of range" } }
        if s.pos.x < 0 || s.pos.y < 0 || s.pos.x > MAP_W || s.pos.y > MAP_H { return "a settler off the map" }
        if s.carry == .None && s.amount != 0 { return "carrying nothing, but some of it" }
        _ = k
    }
    for c, i in w.claim {
        if c == 0 { continue }
        if int(c) > len(w.settlers) || !w.settlers[int(c) - 1].alive { return "a job claimed by nobody" }
        _ = i
    }
    if w.tiles[idx(w.camp)] != .Camp { return "the camp is gone" }
    if !in_map(w.cursor) { return "cursor off the map" }
    if w.over && w.won && alive_count(w) < MIN_ALIVE { return "won with too few settlers" }
    return ""
}

world_hash :: proc(w: ^World) -> u64 {
    s: ve.Ser_Writer
    defer ve.ser_writer_destroy(&s)
    for v in ([]int{w.wood, w.stone, w.food, w.day, w.frame, w.meals, w.built_beds, w.built_heaters, int(w.over), int(w.won)}) { ve.ser_write_i32(&s, i32(v)) }
    for t in w.tiles { ve.ser_write_u8(&s, u8(t)) }
    for o in w.orders { ve.ser_write_u8(&s, u8(o)) }
    for st in w.settlers {
        ve.ser_write_f32(&s, st.pos.x); ve.ser_write_f32(&s, st.pos.y)
        ve.ser_write_f32(&s, st.food); ve.ser_write_f32(&s, st.health)
        ve.ser_write_u8(&s, u8(st.job))
        ve.ser_write_bool(&s, st.alive)
    }
    return ve.ser_hash(s.buf[:])
}
