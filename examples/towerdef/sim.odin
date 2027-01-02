package towerdef

// The game: a seeded valley with one road from the west edge to the keep in
// the east, fifteen waves of raiders walking it, and towers on the grass
// beside it. Fixed step (DT), deterministic for a seed: no clock, no map
// iteration order, one Rng. Towers find their targets through the engine's
// uniform grid (spatial_grid.odin), rebuilt over the living raiders every
// step, so a tower looks only at the cells its range covers.

import "core:math"
import "core:strings"
import ve "voidengine:core"

DT :: f32(1.0 / 60)
MAP_W :: 32
MAP_H :: 16
LIVES :: 20
START_GOLD :: 160
WAVES :: 15
WAVE_GAP :: f32(9) // seconds between a cleared wave and the next
EARLY_BONUS :: 3   // gold per second left when a wave is called early

Tile :: enum u8 { Grass, Road, Rock, Keep }

Tower_Kind :: enum u8 { Bolt, Cannon, Frost, Spire }

Tower_Info :: struct {
    name:   string,
    cost:   int,
    range:  f32, // tiles
    damage: f32,
    reload: f32, // seconds
    splash: f32, // tiles (cannon)
    slow:   f32, // speed factor while chilled (frost)
    color:  [3]u8,
    blurb:  string,
}

TOWERS := [Tower_Kind]Tower_Info{
    .Bolt   = {"Bolt", 50, 3.2, 9, 0.45, 0, 1, {236, 210, 120}, "fast single shots at the leader"},
    .Cannon = {"Cannon", 90, 2.6, 22, 1.4, 1.1, 1, {200, 120, 90}, "slow shells that hit a crowd"},
    .Frost  = {"Frost", 70, 2.4, 3, 0.9, 0, 0.5, {130, 200, 250}, "chills: half speed for 1.6 s"},
    .Spire  = {"Spire", 140, 5.5, 64, 2.2, 0, 1, {210, 150, 240}, "long range, picks the toughest"},
}

MAX_LEVEL :: 3

Raider_Kind :: enum u8 { Grunt, Runner, Brute, Warlord }

Raider_Info :: struct {
    name:   string,
    hp:     f32,
    speed:  f32, // tiles per second
    armor:  f32, // flat damage taken off each hit
    bounty: int,
    harm:   int, // lives lost when it reaches the keep
    radius: f32, // tiles (drawing)
    color:  [3]u8,
}

RAIDERS := [Raider_Kind]Raider_Info{
    .Grunt   = {"Grunt", 32, 1.5, 0, 5, 1, 0.22, {190, 70, 60}},
    .Runner  = {"Runner", 18, 2.8, 0, 4, 1, 0.17, {240, 170, 60}},
    .Brute   = {"Brute", 130, 0.95, 4, 14, 2, 0.30, {130, 60, 140}},
    .Warlord = {"Warlord", 950, 0.75, 6, 120, 6, 0.40, {40, 30, 40}},
}

Tower :: struct {
    pos:    [2]int,
    kind:   Tower_Kind,
    level:  int,
    cool:   f32,
    aim:    f32, // radians, for drawing
    spent:  int, // gold paid in (selling returns 60 %)
    kills:  int,
}

Raider :: struct {
    kind:  Raider_Kind,
    hp:    f32,
    maxhp: f32,
    d:     f32, // distance along the road (tiles)
    chill: f32, // seconds of frost left
    id:    u32,
}

Fx_Kind :: enum u8 { Bolt, Shell, Frost, Spire, Leak, Pop }

Fx :: struct {
    kind:     Fx_Kind,
    from, to: [2]f32, // tiles
    t:        f32,    // seconds left
}

Event :: enum u8 { Build, Upgrade, Sell, Deny, Bolt, Shell, Frost, Spire, Kill, Leak, Wave, Won, Lost }

World :: struct {
    seed:      u64,
    rng:       ve.Rng,
    tiles:     [MAP_W * MAP_H]Tile,
    road:      [dynamic][2]f32, // tile centres, west to east
    road_cum:  [dynamic]f32,    // distance to each road point
    road_len:  f32,
    towers:    [dynamic]Tower,
    raiders:   [dynamic]Raider,
    fx:        [dynamic]Fx,
    grid:      ve.Spatial_Grid,
    grid_pts:  [dynamic][2]f32,
    near:      [dynamic]i32,
    gold:      int,
    lives:     int,
    wave:      int, // waves started
    queue:     [dynamic]Raider_Kind, // still to come this wave
    spawn_t:   f32,
    gap_t:     f32, // countdown to the next wave (between waves)
    next_id:   u32,
    cursor:    [2]int,
    selected:  Tower_Kind,
    frame:     int,
    spawned, killed, leaked: int,
    earned, spent_total: int,
    over, won: bool,
    events:    bit_set[Event],
    log:       [dynamic]string,
}

idx :: #force_inline proc "contextless" (p: [2]int) -> int { return p.y * MAP_W + p.x }
in_map :: #force_inline proc "contextless" (p: [2]int) -> bool { return p.x >= 0 && p.y >= 0 && p.x < MAP_W && p.y < MAP_H }
tile :: proc "contextless" (w: ^World, p: [2]int) -> Tile { return in_map(p) ? w.tiles[idx(p)] : .Rock }

buildable :: proc(w: ^World, p: [2]int) -> bool {
    return tile(w, p) == .Grass && tower_at(w, p) < 0
}

tower_at :: proc(w: ^World, p: [2]int) -> int {
    for t, i in w.towers { if t.pos == p { return i } }
    return -1
}

world_init :: proc(w: ^World, seed: u64) {
    w^ = {}
    w.seed = seed
    w.rng = ve.rng_make(seed)
    w.gold, w.lives = START_GOLD, LIVES
    w.gap_t = WAVE_GAP + 3
    w.cursor = {MAP_W / 2, MAP_H / 2}
    make_valley(w)
}

world_destroy :: proc(w: ^World) {
    delete(w.road); delete(w.road_cum)
    delete(w.towers); delete(w.raiders); delete(w.fx)
    ve.spatial_grid_destroy(&w.grid)
    delete(w.grid_pts); delete(w.near); delete(w.queue)
    for s in w.log { delete(s) }
    delete(w.log)
    w^ = {}
}

// The road: east from a seeded row on the west edge, turning north or south
// every few columns, to the keep on the east edge. Rocks scattered on the
// grass (never next to the road's first tile, never on it).
make_valley :: proc(w: ^World) {
    r := &w.rng
    y := ve.rng_range_i(r, 3, MAP_H - 4)
    x := 0
    cells: [dynamic][2]int
    defer delete(cells)
    append(&cells, [2]int{x, y})
    for x < MAP_W - 2 {
        run := ve.rng_range_i(r, 2, 4)
        for _ in 0 ..< run { if x < MAP_W - 2 { x += 1; append(&cells, [2]int{x, y}) } }
        if x >= MAP_W - 2 { break }
        // a turn: to a row at least 3 away, inside the margins
        ny := y
        for tries := 0; tries < 16 && abs(ny - y) < 3; tries += 1 { ny = ve.rng_range_i(r, 1, MAP_H - 2) }
        if abs(ny - y) < 3 { ny = y < MAP_H / 2 ? y + 4 : y - 4 }
        step := ny > y ? 1 : -1
        for y != ny { y += step; append(&cells, [2]int{x, y}) }
    }
    for c in cells { w.tiles[idx(c)] = .Road }
    keep := [2]int{MAP_W - 1, y}
    w.tiles[idx(keep)] = .Keep
    append(&cells, keep)
    total: f32
    for c, i in cells {
        p := [2]f32{f32(c.x) + 0.5, f32(c.y) + 0.5}
        if i > 0 { total += 1 }
        append(&w.road, p)
        append(&w.road_cum, total)
    }
    w.road[0].x = -0.6 // they walk in from off the map
    w.road_cum[1] = 1.1
    for i in 2 ..< len(w.road_cum) { w.road_cum[i] = w.road_cum[i - 1] + 1 }
    w.road_len = w.road_cum[len(w.road_cum) - 1]
    // rocks
    for _ in 0 ..< 26 {
        p := [2]int{ve.rng_range_i(r, 1, MAP_W - 3), ve.rng_range_i(r, 0, MAP_H - 1)}
        if w.tiles[idx(p)] == .Grass { w.tiles[idx(p)] = .Rock }
    }
}

// The point on the road at distance d (tiles).
road_point :: proc(w: ^World, d: f32) -> [2]f32 {
    if d <= 0 { return w.road[0] }
    n := len(w.road)
    if d >= w.road_len { return w.road[n - 1] }
    // the cumulative distances are 0, 1.1, 2.1, ...: index directly
    i := d < w.road_cum[1] ? 0 : min(int(d - w.road_cum[1]) + 1, n - 2)
    seg := w.road_cum[i + 1] - w.road_cum[i]
    t := (d - w.road_cum[i]) / seg
    return w.road[i] + (w.road[i + 1] - w.road[i]) * t
}

// Wave n (1-based): its raiders in the order they come out.
wave_list :: proc(w: ^World, n: int, out: ^[dynamic]Raider_Kind) {
    clear(out)
    grunts := 6 + n * 2
    runners := n >= 2 ? 2 + n : 0
    brutes := n >= 4 ? (n - 2) / 2 : 0
    for i in 0 ..< grunts + runners + brutes {
        k := Raider_Kind.Grunt
        if i % 4 == 1 && runners > 0 { k = .Runner; runners -= 1 } else if i % 5 == 3 && brutes > 0 { k = .Brute; brutes -= 1 }
        append(out, k)
    }
    for runners > 0 { append(out, Raider_Kind.Runner); runners -= 1 }
    for brutes > 0 { append(out, Raider_Kind.Brute); brutes -= 1 }
    if n % 5 == 0 { append(out, Raider_Kind.Warlord) }
}

raider_hp :: proc(k: Raider_Kind, wave: int) -> f32 {
    return RAIDERS[k].hp * (1 + 0.14 * f32(wave - 1))
}

wave_running :: proc(w: ^World) -> bool { return len(w.queue) > 0 || len(w.raiders) > 0 }

start_wave :: proc(w: ^World) {
    if w.wave >= WAVES { return }
    w.wave += 1
    wave_list(w, w.wave, &w.queue)
    w.spawn_t = 0
    w.events += {.Wave}
    say(w, w.wave == WAVES ? "The last wave: hold the keep" : (w.wave % 5 == 0 ? "A warlord marches with this wave" : ""))
}

say :: proc(w: ^World, s: string) {
    if s == "" { return }
    append(&w.log, strings.clone(s))
}

tower_range :: proc(t: Tower) -> f32 { return TOWERS[t.kind].range + 0.4 * f32(t.level - 1) }
tower_damage :: proc(t: Tower) -> f32 { return TOWERS[t.kind].damage * math.pow(f32(1.6), f32(t.level - 1)) }
upgrade_cost :: proc(t: Tower) -> int { return TOWERS[t.kind].cost * (t.level + 1) * 4 / 5 }
sell_value :: proc(t: Tower) -> int { return t.spent * 3 / 5 }

// The player's tile actions: build the selected tower on grass, upgrade the
// tower under the cursor, sell it.
build :: proc(w: ^World) -> bool {
    c := w.cursor
    if ti := tower_at(w, c); ti >= 0 {
        t := &w.towers[ti]
        cost := upgrade_cost(t^)
        if t.level >= MAX_LEVEL || w.gold < cost { w.events += {.Deny}; return false }
        w.gold -= cost
        w.spent_total += cost
        t.spent += cost
        t.level += 1
        w.events += {.Upgrade}
        return true
    }
    info := TOWERS[w.selected]
    if !buildable(w, c) || w.gold < info.cost { w.events += {.Deny}; return false }
    w.gold -= info.cost
    w.spent_total += info.cost
    append(&w.towers, Tower{pos = c, kind = w.selected, level = 1, spent = info.cost, aim = math.PI})
    w.events += {.Build}
    return true
}

sell :: proc(w: ^World) -> bool {
    ti := tower_at(w, w.cursor)
    if ti < 0 { w.events += {.Deny}; return false }
    w.gold += sell_value(w.towers[ti])
    ordered_remove(&w.towers, ti)
    w.events += {.Sell}
    return true
}

call_wave :: proc(w: ^World) -> bool {
    if wave_running(w) || w.wave >= WAVES { w.events += {.Deny}; return false }
    bonus := int(w.gap_t) * EARLY_BONUS
    w.gold += bonus
    w.earned += bonus
    start_wave(w)
    return true
}

// One fixed step of the valley.
world_tick :: proc(w: ^World) {
    if w.over { return }
    w.frame += 1
    // waves
    if !wave_running(w) {
        if w.wave >= WAVES {
            w.over, w.won = true, true
            w.events += {.Won}
            return
        }
        w.gap_t -= DT
        if w.gap_t <= 0 { start_wave(w) }
    }
    if len(w.queue) > 0 {
        w.spawn_t -= DT
        if w.spawn_t <= 0 {
            k := w.queue[0]
            ordered_remove(&w.queue, 0)
            hp := raider_hp(k, w.wave)
            w.next_id += 1
            append(&w.raiders, Raider{kind = k, hp = hp, maxhp = hp, d = 0, id = w.next_id})
            w.spawned += 1
            w.spawn_t = k == .Runner ? 0.35 : (k == .Brute ? 0.9 : 0.6)
            if len(w.queue) == 0 { w.gap_t = WAVE_GAP }
        }
    }
    // raiders walk; those at the keep cost lives
    for i := 0; i < len(w.raiders); {
        r := &w.raiders[i]
        sp := RAIDERS[r.kind].speed
        if r.chill > 0 { sp *= TOWERS[.Frost].slow; r.chill -= DT }
        r.d += sp * DT
        if r.d >= w.road_len - 0.4 {
            w.lives = max(w.lives - RAIDERS[r.kind].harm, 0)
            w.leaked += 1
            append(&w.fx, Fx{.Leak, road_point(w, r.d), road_point(w, r.d), 0.5})
            w.events += {.Leak}
            ordered_remove(&w.raiders, i)
            continue
        }
        i += 1
    }
    if w.lives <= 0 {
        w.over = true
        w.events += {.Lost}
        return
    }
    // targeting through the grid
    clear(&w.grid_pts)
    for r in w.raiders { append(&w.grid_pts, road_point(w, r.d)) }
    ve.spatial_grid_build_bounds(&w.grid, w.grid_pts[:], 2, {-1, -1}, {MAP_W + 1, MAP_H + 1})
    for &t in w.towers {
        t.cool -= DT
        if t.cool > 0 { continue }
        c := [2]f32{f32(t.pos.x) + 0.5, f32(t.pos.y) + 0.5}
        ve.spatial_grid_query(&w.grid, w.grid_pts[:], c, tower_range(t), &w.near)
        if len(w.near) == 0 { continue }
        info := TOWERS[t.kind]
        // Spire: the most hit points; the others: the one furthest along
        best := -1
        for k in w.near {
            if w.raiders[k].hp <= 0 { continue }
            if best < 0 { best = int(k); continue }
            a, b := w.raiders[k], w.raiders[best]
            better := t.kind == .Spire ? (a.hp > b.hp || (a.hp == b.hp && a.d > b.d)) : (t.kind == .Frost ? (a.chill < b.chill - 0.3 || (abs(a.chill - b.chill) <= 0.3 && a.d > b.d)) : a.d > b.d)
            if better { best = int(k) }
        }
        if best < 0 { continue }
        tp := w.grid_pts[best]
        t.aim = math.atan2(tp.y - c.y, tp.x - c.x)
        t.cool = info.reload
        dmg := tower_damage(t)
        switch t.kind {
        case .Bolt:
            hit(w, best, dmg, &t)
            append(&w.fx, Fx{.Bolt, c, tp, 0.08})
            w.events += {.Bolt}
        case .Spire:
            hit(w, best, dmg, &t)
            append(&w.fx, Fx{.Spire, c, tp, 0.18})
            w.events += {.Spire}
        case .Frost:
            hit(w, best, dmg, &t)
            w.raiders[best].chill = 1.6
            append(&w.fx, Fx{.Frost, c, tp, 0.2})
            w.events += {.Frost}
        case .Cannon:
            ve.spatial_grid_query(&w.grid, w.grid_pts[:], tp, info.splash, &w.near)
            for k in w.near { hit(w, int(k), dmg, &t) }
            append(&w.fx, Fx{.Shell, c, tp, 0.25})
            w.events += {.Shell}
        }
    }
    // the fallen
    for i := 0; i < len(w.raiders); {
        r := w.raiders[i]
        if r.hp <= 0 {
            w.gold += RAIDERS[r.kind].bounty
            w.earned += RAIDERS[r.kind].bounty
            w.killed += 1
            append(&w.fx, Fx{.Pop, road_point(w, r.d), road_point(w, r.d), 0.3})
            w.events += {.Kill}
            ordered_remove(&w.raiders, i)
            continue
        }
        i += 1
    }
    for i := 0; i < len(w.fx); {
        w.fx[i].t -= DT
        if w.fx[i].t <= 0 { unordered_remove(&w.fx, i); continue }
        i += 1
    }
}

hit :: proc(w: ^World, k: int, dmg: f32, t: ^Tower) {
    r := &w.raiders[k]
    if r.hp <= 0 { return }
    r.hp -= max(dmg - RAIDERS[r.kind].armor, 1)
    if r.hp <= 0 { t.kills += 1 }
}

// Everything that must hold every frame; "" when it does.
world_check :: proc(w: ^World) -> string {
    if w.lives < 0 || w.lives > LIVES { return "lives out of range" }
    if w.gold < 0 { return "negative gold" }
    if w.spawned != w.killed + w.leaked + len(w.raiders) { return "raiders lost count" }
    for t in w.towers {
        if !in_map(t.pos) || tile(w, t.pos) != .Grass { return "a tower off the grass" }
        if t.level < 1 || t.level > MAX_LEVEL { return "tower level out of range" }
    }
    for t, i in w.towers { for u in w.towers[i + 1:] { if t.pos == u.pos { return "two towers on one tile" } } }
    for r in w.raiders {
        if r.hp <= 0 { return "a dead raider still walks" }
        if r.d < 0 || r.d > w.road_len { return "a raider off the road" }
    }
    if !in_map(w.cursor) { return "cursor off the map" }
    if w.wave < 0 || w.wave > WAVES { return "wave out of range" }
    if w.over && w.won && w.lives <= 0 { return "won with no lives" }
    return ""
}

world_hash :: proc(w: ^World) -> u64 {
    s: ve.Ser_Writer
    defer ve.ser_writer_destroy(&s)
    for v in ([]int{w.gold, w.lives, w.wave, w.spawned, w.killed, w.leaked, w.frame, len(w.towers), w.earned}) { ve.ser_write_i32(&s, i32(v)) }
    for t in w.towers {
        ve.ser_write_i32(&s, i32(idx(t.pos)))
        ve.ser_write_u8(&s, u8(t.kind))
        ve.ser_write_u8(&s, u8(t.level))
        ve.ser_write_i32(&s, i32(t.kills))
    }
    for r in w.raiders {
        ve.ser_write_u32(&s, r.id)
        ve.ser_write_f32(&s, r.hp)
        ve.ser_write_f32(&s, r.d)
    }
    return ve.ser_hash(s.buf[:])
}
