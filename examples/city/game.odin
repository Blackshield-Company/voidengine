package city

// The simulation: a town on a river valley, 40 x 32 tiles of 4 m. Lay roads
// from the highway on the west edge, zone houses, workshops and markets, set
// parks. Zoned lots by a road that reaches the highway grow (three levels)
// while their demand holds: homes want jobs, workshops want workers, markets
// want shoppers. Parks raise the land value homes need for the third level;
// workshops lower it. Taxes and trade come in each month, road and park
// upkeep go out. Citizens walk from home to work along the roads (a path over
// the road grid each). Fixed step, seeded: deterministic for a seed.

import "core:math"
import ve "voidengine:core"

W :: 40
H :: 32
TILE :: f32(4)
STEP :: f32(0.1)
MONTH_STEPS :: 60 // a month is six seconds
GOAL_POP :: 2500
LAST_MONTH :: 72  // six years
START_MONEY :: 2500
BANKRUPT :: -1000
MAX_WALKERS :: 1600
ENTRANCE :: [2]int{0, H / 2}

Tile :: enum u8 { Grass, Water, Forest, Road, House, Work, Market, Park }
Tool :: enum u8 { Road, House, Work, Market, Park, Clear }

TOOL_NAMES := [Tool]string{.Road = "Road", .House = "Homes", .Work = "Workshops", .Market = "Market", .Park = "Park", .Clear = "Clear"}
TOOL_COST := [Tool]int{.Road = 20, .House = 5, .Work = 5, .Market = 5, .Park = 40, .Clear = 5}
BRIDGE_COST :: 50
FOREST_COST :: 10

HOUSE_CAP := [4]int{0, 8, 20, 36}
WORK_JOBS := [4]int{0, 10, 24, 40}
MARKET_JOBS := [4]int{0, 6, 14, 24}

Cell :: struct {
    tile:   Tile,
    level:  u8,  // 0 zoned, 1..3 built
    bridge: bool, // a road over water
    growth: f32,
    people: i32,  // residents (homes) or workers (workshops, markets)
    value:  f32,  // land value (homes), from parks and workshops nearby
}

Walker :: struct {
    path:  [96][2]u8,
    n, i:  int,
    t:     f32, // along the current tile step
    side:  f32, // which side of the street
    phase: f32,
    speed: f32,
}

Sim_Event :: enum u8 { Build, Grow, Month, Denied, Clear, Win, Lose }

Sim_Input :: struct {
    move:  [2]int, // cursor tiles
    tool:  int,    // 1..6 picks a tool, 0 keeps it
    next:  bool,   // the next tool
    place: bool,   // the tool on the cursor's tile
}

Sim :: struct {
    seed:     u64,
    rng:      ve.Rng,
    cells:    [W * H]Cell,
    linked:   [W * H]bool, // road tiles that reach the highway
    roads_dirty: bool,
    money:    int,
    month:    int,
    steps:    int,
    time:     f32,
    cursor:   [2]int,
    tool:     Tool,
    pop, work_jobs, market_jobs, workers: int,
    demand:   [3]f32, // homes, markets, workshops (-1..1)
    income, expense: int, // last month
    walkers:  [dynamic]Walker,
    walk_acc: f32,
    peak_walkers: int,
    built:    int,
    events:   bit_set[Sim_Event],
    outcome:  ve.Game_Outcome,
    why:      string,
    // scratch for the path search
    prev:     [W * H]i16,
    queue:    [W * H]i16,
}

idx :: #force_inline proc "contextless" (x, y: int) -> int { return y * W + x }
inside :: #force_inline proc "contextless" (x, y: int) -> bool { return x >= 0 && y >= 0 && x < W && y < H }
cell :: proc(s: ^Sim, x, y: int) -> ^Cell { return &s.cells[idx(x, y)] }
is_zone :: proc "contextless" (t: Tile) -> bool { return t == .House || t == .Work || t == .Market }

NB4 := [4][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}}

sim_init :: proc(s: ^Sim, seed: u64) {
    s^ = {}
    s.seed = seed
    s.rng = ve.rng_make(seed ~ 0x4349_5459)
    s.money = START_MONEY
    // the river: two tiles wide, wandering north to south east of the middle
    x := ve.rng_range_i(&s.rng, 17, 24)
    for y in 0 ..< H {
        for k in 0 ..< 2 { s.cells[idx(x + k, y)].tile = .Water }
        if y % 2 == 1 { x = clamp(x + ve.rng_range_i(&s.rng, -1, 1), 14, 26) }
    }
    // woods
    for _ in 0 ..< 7 {
        cx, cy := ve.rng_range_i(&s.rng, 4, W - 3), ve.rng_range_i(&s.rng, 2, H - 3)
        r := ve.rng_range_i(&s.rng, 2, 3)
        for yy in cy - r ..= cy + r {
            for xx in cx - r ..= cx + r {
                if !inside(xx, yy) || (xx - cx) * (xx - cx) + (yy - cy) * (yy - cy) > r * r { continue }
                c := cell(s, xx, yy)
                if c.tile == .Grass && ve.rng_chance(&s.rng, 0.8) { c.tile = .Forest }
            }
        }
    }
    // the highway comes in on the west edge
    for xx in 0 ..< 3 { c := cell(s, xx, ENTRANCE.y); c.tile = .Road; c.level = 1 }
    s.cursor = {3, ENTRANCE.y}
    s.roads_dirty = true
    roads_link(s)
}

sim_destroy :: proc(s: ^Sim) { delete(s.walkers); s.walkers = nil }

// Which road tiles reach the highway (a flood fill from the entrance).
roads_link :: proc(s: ^Sim) {
    if !s.roads_dirty { return }
    s.roads_dirty = false
    s.linked = {}
    head, tail := 0, 0
    e := idx(ENTRANCE.x, ENTRANCE.y)
    if s.cells[e].tile != .Road { return }
    s.linked[e] = true
    s.queue[tail] = i16(e); tail += 1
    for head < tail {
        c := int(s.queue[head]); head += 1
        cx, cy := c % W, c / W
        for d in NB4 {
            nx, ny := cx + d.x, cy + d.y
            if !inside(nx, ny) { continue }
            n := idx(nx, ny)
            if s.linked[n] || s.cells[n].tile != .Road { continue }
            s.linked[n] = true
            s.queue[tail] = i16(n); tail += 1
        }
    }
}

// A linked road next to (x, y), or -1.
road_by :: proc(s: ^Sim, x, y: int) -> int {
    for d in NB4 {
        nx, ny := x + d.x, y + d.y
        if inside(nx, ny) && s.linked[idx(nx, ny)] { return idx(nx, ny) }
    }
    return -1
}

tool_cost :: proc(s: ^Sim, x, y: int, t: Tool) -> (cost: int, ok: bool) {
    if !inside(x, y) { return 0, false }
    c := cell(s, x, y)
    // a tile under a Level tab piece is taken
    if t != .Clear && ve.scene_level_blocks(&studio_level, {f32(x) * TILE + 0.1, 0.4, f32(y) * TILE + 0.1}, {f32(x + 1) * TILE - 0.1, 3, f32(y + 1) * TILE - 0.1}) { return 0, false }
    switch t {
    case .Road:
        #partial switch c.tile {
        case .Grass: return TOOL_COST[.Road], true
        case .Forest: return TOOL_COST[.Road] + FOREST_COST, true
        case .Water: return TOOL_COST[.Road] + BRIDGE_COST, true
        }
    case .House, .Work, .Market, .Park:
        #partial switch c.tile {
        case .Grass: return TOOL_COST[t], true
        case .Forest: return TOOL_COST[t] + FOREST_COST, true
        }
    case .Clear:
        #partial switch c.tile {
        case .Road, .House, .Work, .Market, .Park, .Forest:
            if c.tile == .Road && x < 3 && y == ENTRANCE.y { return 0, false } // the highway stays
            return TOOL_COST[.Clear], true
        }
    }
    return 0, false
}

// The tool on a tile: false when it does not apply or the money is short.
apply_tool :: proc(s: ^Sim, x, y: int, t: Tool) -> bool {
    cost, ok := tool_cost(s, x, y, t)
    if !ok || s.money < cost { s.events += {.Denied}; return false }
    s.money -= cost
    c := cell(s, x, y)
    switch t {
    case .Road:
        c.bridge = c.tile == .Water
        c.tile, c.level, c.people, c.growth = .Road, 1, 0, 0
        s.roads_dirty = true
    case .House, .Work, .Market, .Park:
        c.tile = t == .House ? .House : (t == .Work ? .Work : (t == .Market ? .Market : .Park))
        c.level, c.people, c.growth = t == .Park ? 1 : 0, 0, 0
    case .Clear:
        if c.tile == .Road { s.roads_dirty = true }
        water := c.bridge
        c^ = {}
        if water { c.tile = .Water }
        s.events += {.Clear}
        return true
    }
    s.built += 1
    s.events += {.Build}
    return true
}

// Land value for homes: parks within 3 tiles raise it, workshops within 2 lower it.
land_value :: proc(s: ^Sim, x, y: int) -> f32 {
    v: f32 = 0.3
    for yy in y - 3 ..= y + 3 {
        for xx in x - 3 ..= x + 3 {
            if !inside(xx, yy) { continue }
            t := s.cells[idx(xx, yy)].tile
            d := abs(xx - x) + abs(yy - y)
            if t == .Park && d <= 4 { v += 0.45 }
            if t == .Forest && d <= 2 { v += 0.05 }
            if t == .Work && d <= 2 && s.cells[idx(xx, yy)].level > 0 { v -= 0.3 }
        }
    }
    return clamp(v, 0, 1.5)
}

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    if s.outcome != .None { return }
    // the player's hand
    s.cursor = {clamp(s.cursor.x + in_.move.x, 0, W - 1), clamp(s.cursor.y + in_.move.y, 0, H - 1)}
    if in_.tool >= 1 && in_.tool <= len(Tool) { s.tool = Tool(in_.tool - 1) }
    if in_.next { s.tool = Tool((int(s.tool) + 1) % len(Tool)) }
    if in_.place { apply_tool(s, s.cursor.x, s.cursor.y, s.tool) }
    roads_link(s)
    s.steps += 1
    s.time += STEP
    // tallies and demand
    s.pop, s.work_jobs, s.market_jobs, s.workers = 0, 0, 0, 0
    for &c in s.cells {
        #partial switch c.tile {
        case .House: s.pop += int(c.people)
        case .Work: s.work_jobs += WORK_JOBS[c.level]; s.workers += int(c.people)
        case .Market: s.market_jobs += MARKET_JOBS[c.level]; s.workers += int(c.people)
        }
    }
    jobs := s.work_jobs + s.market_jobs
    s.demand[0] = clamp((f32(jobs) * 1.25 + 40 - f32(s.pop)) / 60, -1, 1)
    s.demand[1] = clamp((f32(s.pop) * 0.35 - f32(s.market_jobs) + 6) / 30, -1, 1)
    s.demand[2] = clamp((f32(s.pop) * 0.55 - f32(s.work_jobs) + 12) / 40, -1, 1)
    // growth: zoned lots by a linked road
    staff := f32(s.pop) * 0.8 // workers on offer
    for y in 0 ..< H {
        for x in 0 ..< W {
            c := &s.cells[idx(x, y)]
            if !is_zone(c.tile) { continue }
            if road_by(s, x, y) < 0 { continue }
            dem: f32
            top := u8(3)
            #partial switch c.tile {
            case .House:
                dem = s.demand[0]
                if s.steps % 10 == (x + y) % 10 { c.value = land_value(s, x, y) }
                if c.value < 0.7 { top = 2 }
                if c.value < 0.15 { top = 1 }
            case .Market: dem = s.demand[1]
            case .Work: dem = s.demand[2]
            }
            if dem > 0 && c.level < top {
                rate: f32 = c.tile == .House ? (0.55 + 0.45 * min(c.value, 1)) : 1
                c.growth += STEP * 0.07 * (0.25 + dem) * rate
                if c.growth >= 1 { c.growth = 0; c.level += 1; s.events += {.Grow} }
            } else if dem < -0.6 && c.level > 1 && c.growth <= 0 {
                c.growth -= STEP * 0.02 // a long slump: the lot loses a level
                if c.growth < -1 { c.growth = 0; c.level -= 1 }
            }
            // people move in (and out)
            #partial switch c.tile {
            case .House:
                cap := i32(HOUSE_CAP[c.level])
                if c.people < cap && s.demand[0] > -0.2 && s.steps % 3 == (x * 7 + y) % 3 { c.people += 1 }
                if c.people > cap { c.people = cap }
                if s.demand[0] < -0.5 && c.people > 0 && s.steps % 20 == (x + y * 3) % 20 { c.people -= 1 }
            case .Work, .Market:
                want := i32(c.tile == .Work ? WORK_JOBS[c.level] : MARKET_JOBS[c.level])
                if c.people < want && f32(s.workers) < staff { c.people += 1; s.workers += 1 }
                if c.people > want { c.people = want }
            }
        }
    }
    walkers_step(s)
    // the month's books
    if s.steps % MONTH_STEPS == 0 {
        s.month += 1
        s.events += {.Month}
        roads, bridges, parks := 0, 0, 0
        inc := 0
        for &c in s.cells {
            #partial switch c.tile {
            case .Road: if c.bridge { bridges += 1 } else { roads += 1 }
            case .Park: parks += 1
            case .House: inc += int(c.people) / 2
            case .Work: inc += int(c.people)
            case .Market: inc += int(c.people) * 2
            }
        }
        exp := roads * 2 + bridges * 6 + parks * 4
        s.income, s.expense = inc, exp
        s.money += inc - exp
    }
    // the end
    if s.pop >= GOAL_POP {
        s.outcome, s.why = .Win, "the town reached 2,500"
        s.events += {.Win}
    } else if s.money < BANKRUPT {
        s.outcome, s.why = .Lose, "the treasury ran dry"
        s.events += {.Lose}
    } else if s.month >= LAST_MONTH {
        s.outcome, s.why = .Lose, "six years and still a village"
        s.events += {.Lose}
    }
}

// ---------------------------------------------------------------- walkers

// Breadth-first over linked roads from tile a to tile b; the path into w.
road_path :: proc(s: ^Sim, a, b: int, w: ^Walker) -> bool {
    for &p in s.prev { p = -1 }
    head, tail := 0, 0
    s.prev[a] = i16(a)
    s.queue[tail] = i16(a); tail += 1
    for head < tail {
        c := int(s.queue[head]); head += 1
        if c == b { break }
        cx, cy := c % W, c / W
        for d in NB4 {
            nx, ny := cx + d.x, cy + d.y
            if !inside(nx, ny) { continue }
            n := idx(nx, ny)
            if s.prev[n] >= 0 || !s.linked[n] { continue }
            s.prev[n] = i16(c)
            s.queue[tail] = i16(n); tail += 1
        }
    }
    if s.prev[b] < 0 { return false }
    // walk back, then reverse
    n := 0
    for c := b; ; c = int(s.prev[c]) {
        if n >= len(w.path) { return false }
        w.path[n] = {u8(c % W), u8(c / W)}
        n += 1
        if c == a { break }
    }
    for i in 0 ..< n / 2 { w.path[i], w.path[n - 1 - i] = w.path[n - 1 - i], w.path[i] }
    w.n, w.i, w.t = n, 0, 0
    return n >= 2
}

// Commuters: a share of the town walks from a home to a workshop or market.
walkers_step :: proc(s: ^Sim) {
    for i := 0; i < len(s.walkers); {
        w := &s.walkers[i]
        w.t += STEP * w.speed / TILE
        for w.t >= 1 && w.i < w.n - 1 { w.t -= 1; w.i += 1 }
        if w.i >= w.n - 1 { unordered_remove(&s.walkers, i); continue }
        i += 1
    }
    if s.pop == 0 || s.workers == 0 { return }
    s.walk_acc += STEP * f32(s.pop) / 30
    for s.walk_acc >= 1 && len(s.walkers) < MAX_WALKERS {
        s.walk_acc -= 1
        home := pick_cell(s, .House)
        work := pick_cell(s, ve.rng_chance(&s.rng, 0.6) ? Tile.Work : Tile.Market)
        if home < 0 || work < 0 { continue }
        a := road_by(s, home % W, home / W)
        b := road_by(s, work % W, work / W)
        if a < 0 || b < 0 || a == b { continue }
        w: Walker
        if !road_path(s, a, b, &w) { continue }
        w.side = ve.rng_chance(&s.rng, 0.5) ? 1 : -1
        w.phase = ve.rng_range_f(&s.rng, 0, 3)
        w.speed = ve.rng_range_f(&s.rng, 1.2, 1.7) * 2.5 // brisk: a town in a hurry
        if ve.rng_chance(&s.rng, 0.5) { // half of them head home
            for k in 0 ..< w.n / 2 { w.path[k], w.path[w.n - 1 - k] = w.path[w.n - 1 - k], w.path[k] }
        }
        append(&s.walkers, w)
    }
    s.walk_acc = min(s.walk_acc, 4)
    s.peak_walkers = max(s.peak_walkers, len(s.walkers))
}

// A random built cell of a kind with people (a few tries from a random start).
pick_cell :: proc(s: ^Sim, t: Tile) -> int {
    start := ve.rng_range_i(&s.rng, 0, W * H - 1)
    for k in 0 ..< W * H {
        i := (start + k * 37) % (W * H)
        c := &s.cells[i]
        if c.tile == t && c.level > 0 && c.people > 0 { return i }
    }
    return -1
}

// A walker's place on the street (metres) and heading.
walker_pos :: proc(w: ^Walker) -> (p: [2]f32, yaw: f32) {
    a := w.path[w.i]
    b := w.path[min(w.i + 1, w.n - 1)]
    pa := ([2]f32{f32(a.x), f32(a.y)} + 0.5) * TILE
    pb := ([2]f32{f32(b.x), f32(b.y)} + 0.5) * TILE
    d := pb - pa
    l := math.sqrt(d.x * d.x + d.y * d.y)
    dir := l > 0 ? d / l : [2]f32{1, 0}
    side := [2]f32{-dir.y, dir.x} * w.side * 1.35
    return pa + d * w.t + side, math.atan2(dir.x, dir.y)
}

sim_check :: proc(s: ^Sim) -> (ok: bool, why: string) {
    for &c, i in s.cells {
        if c.level > 3 { return false, "a lot above level 3" }
        if c.tile == .House && int(c.people) > HOUSE_CAP[c.level] { return false, "a home over its capacity" }
        if c.people < 0 { return false, "negative people" }
        if c.bridge && c.tile != .Road { return false, "a bridge without a road" }
        if s.linked[i] && c.tile != .Road { return false, "a linked tile that is not a road" }
    }
    if len(s.walkers) > MAX_WALKERS { return false, "too many walkers" }
    for &w in s.walkers {
        if w.n < 2 || w.i >= w.n { return false, "a walker off its path" }
        a := w.path[w.i]
        if s.cells[idx(int(a.x), int(a.y))].tile != .Road { return false, "a walker off the road" }
    }
    if s.cursor.x < 0 || s.cursor.y < 0 || s.cursor.x >= W || s.cursor.y >= H { return false, "the cursor left the map" }
    return true, ""
}

sim_hash :: proc(s: ^Sim) -> u64 {
    h := u64(14695981039346656037)
    mix :: proc(h: ^u64, v: u64) { h^ = (h^ ~ v) * 1099511628211 }
    for &c in s.cells { mix(&h, u64(c.tile) | u64(c.level) << 8 | u64(c.people) << 16) }
    mix(&h, u64(s.money + 1 << 40)); mix(&h, u64(s.month)); mix(&h, u64(s.pop)); mix(&h, u64(len(s.walkers))); mix(&h, u64(s.steps))
    return h
}

// ---------------------------------------------------------------- pilots

// The good pilot builds a planned town: streets every third row and every
// sixth column out from the highway, homes on most lots, a workshop block
// in every five, a market row along the main street, a park among homes;
// it zones what the demand asks for, the lots nearest the highway first,
// and lays the next street when no lot is free. The bad pilot lays road
// after road and zones only workshops: nobody moves in, the upkeep sinks it.
Pilot :: struct {
    good: bool,
    wait: int,
}

planned_road :: proc(x, y: int) -> bool {
    if y == ENTRANCE.y { return true }
    return (y - ENTRANCE.y) %% 3 == 0 && x >= 3 || x %% 6 == 3
}

planned_zone :: proc(x, y: int) -> Tool {
    if abs(y - ENTRANCE.y) == 1 && x %% 6 != 3 { return .Market }
    bx, by := x / 6, (y - ENTRANCE.y + 30) / 3
    if (bx * 2 + by * 3) %% 5 == 0 { return .Work }
    if (x * 7 + y * 5) %% 17 == 0 { return .Park }
    return .House
}

// The pilot's next move: a tile and a tool, or ok = false to wait.
pilot_plan :: proc(pl: ^Pilot, s: ^Sim) -> (x, y: int, t: Tool, ok: bool) {
    if !pl.good {
        // a road next to the network, then a workshop beside it
        best := -1
        for i in 0 ..< W * H {
            if s.cells[i].tile != .Grass && s.cells[i].tile != .Forest { continue }
            if road_by(s, i % W, i / W) >= 0 { best = i; break }
        }
        if best < 0 { return 0, 0, .Road, false }
        bx, by := best % W, best / W
        if (bx + by) % 4 == 0 { return bx, by, .Work, true }
        return bx, by, .Road, true
    }
    if s.money < 30 { return 0, 0, .Road, false }
    // open lots per kind (zoned, not yet at level 1)
    open: [Tool]int
    homes, parks := 0, 0
    for &c in s.cells {
        #partial switch c.tile {
        case .House: homes += 1; if c.level == 0 { open[.House] += 1 }
        case .Work: if c.level == 0 { open[.Work] += 1 }
        case .Market: if c.level == 0 { open[.Market] += 1 }
        case .Park: parks += 1
        }
    }
    want := Tool.Road
    found := false
    kinds := [3]Tool{.House, .Market, .Work}
    best_d: f32 = 0.05
    for k, j in kinds {
        d := s.demand[j]
        if d > best_d && open[k] < 3 + s.month / 2 { best_d, want, found = d, k, true }
    }
    if !found && homes > 12 * (parks + 1) { want, found = .Park, true }
    if found {
        bx, by, bd := -1, -1, 1 << 30
        for y in 0 ..< H {
            for x in 0 ..< W {
                if planned_road(x, y) || planned_zone(x, y) != want { continue }
                c := &s.cells[idx(x, y)]
                if c.tile != .Grass && c.tile != .Forest { continue }
                if road_by(s, x, y) < 0 { continue }
                d := x + abs(y - ENTRANCE.y) * 2 + (c.tile == .Forest ? 6 : 0)
                if d < bd { bx, by, bd = x, y, d }
            }
        }
        if bx >= 0 {
            cost, _ := tool_cost(s, bx, by, want)
            if s.money < cost { return 0, 0, .Road, false }
            return bx, by, want, true
        }
    }
    // the next street: a planned road tile beside the network, nearest the highway
    if !found && open[.House] + open[.Work] + open[.Market] > 6 + s.month { return 0, 0, .Road, false }
    bx, by, bd := -1, -1, 1 << 30
    for y in 0 ..< H {
        for x in 0 ..< W {
            if !planned_road(x, y) { continue }
            c := &s.cells[idx(x, y)]
            if c.tile == .Road || c.tile == .House || c.tile == .Work || c.tile == .Market || c.tile == .Park { continue }
            if road_by(s, x, y) < 0 { continue }
            d := x + abs(y - ENTRANCE.y) * 2 + (c.tile == .Water ? 30 : 0)
            if d < bd { bx, by, bd = x, y, d }
        }
    }
    if bx < 0 { return 0, 0, .Road, false }
    cost, _ := tool_cost(s, bx, by, .Road)
    if s.money < cost + 40 { return 0, 0, .Road, false }
    return bx, by, .Road, true
}

// Headless: the pilot's move straight onto the sim (one every 3 steps).
pilot_input :: proc(pl: ^Pilot, s: ^Sim) -> (in_: Sim_Input) {
    pl.wait -= 1
    if pl.wait > 0 { return }
    pl.wait = 3
    x, y, t, ok := pilot_plan(pl, s)
    if !ok { return }
    in_.move = {x - s.cursor.x, y - s.cursor.y}
    in_.tool = int(t) + 1
    in_.place = true
    return
}
