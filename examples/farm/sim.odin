package farm

// The farm and its rules. Time, the calendar and the weather are the
// engine's environment kit (env_time.odin, env_weather.odin) in one
// Env_State: an hour passes every six seconds, seasons last 7 days, the
// weather machine runs on the same clock (rain waters every crop; rain
// that falls overnight waters the morning's).
//
// The farmer walks tile by tile. Use acts on the structure faced (house:
// sleep, bin: ship, well / pond: fill the can, stall: buy the selected seed)
// or else on the tile stood on: till grass in the field, plant the selected
// seed in tilled soil, water a dry crop, harvest a ripe one, clear a dead one.
// Each action costs energy; sleep restores it. Staying up past 02:00 makes
// the farmer pass out (a tenth of the gold lost, half energy).
//
// Each night: crops watered that day grow a day (a crop left dry for three
// days dies; a crop out of its season withers), the shipping bin is sold.
// Win: the purse reaches GOAL by a morning. Lose: the first morning of
// winter (day FARM_DAYS) comes first. Deterministic for the seed.

import "core:fmt"
import "core:mem"
import "core:strings"
import ve "voidengine:core"

MAP_W, MAP_H :: 32, 16
DT :: f32(1.0 / 60)
HOUR_SECONDS :: 6 // real seconds per game hour
DAYS_PER_SEASON :: 7
FARM_DAYS :: 21 // the first morning of winter (day 21) is the deadline
GOAL :: 6000
START_GOLD :: 300
ENERGY_MAX :: 150
CAN_MAX :: 20
WAKE_HOUR :: f32(6)
PASS_OUT_HOUR :: f32(2)
MOVE_FRAMES :: 7

FIELD_X0, FIELD_Y0, FIELD_X1, FIELD_Y1 :: 4, 7, 27, 14 // the tillable field (inclusive)
DOOR :: [2]int{4, 5}
HOUSE_X0, HOUSE_Y0, HOUSE_X1, HOUSE_Y1 :: 2, 1, 6, 4
BIN_POS :: [2]int{8, 4}
WELL_POS :: [2]int{11, 3}
SHOP_POS :: [2]int{15, 3}

Tile_Kind :: enum u8 { Grass, Field, Path, Tree, House, Bin, Well, Shop, Water, Rock, Fence }

Crop :: enum u8 { None, Turnip, Potato, Tomato, Melon, Corn, Pumpkin }

Crop_Info :: struct {
    name: string,
    price, days, regrow, sell: int,
    seasons: bit_set[ve.Season],
    color: [3]u8,
}

CROPS := [Crop]Crop_Info{
    .None    = {},
    .Turnip  = {"Turnip", 20, 3, 0, 55, {.Spring, .Autumn}, {235, 225, 240}},
    .Potato  = {"Potato", 45, 5, 0, 150, {.Spring}, {205, 165, 105}},
    .Tomato  = {"Tomato", 40, 4, 2, 70, {.Summer}, {235, 70, 60}},
    .Melon   = {"Melon", 90, 5, 0, 300, {.Summer}, {120, 210, 110}},
    .Corn    = {"Corn", 50, 6, 3, 95, {.Summer, .Autumn}, {250, 215, 80}},
    .Pumpkin = {"Pumpkin", 110, 5, 0, 380, {.Autumn}, {245, 140, 40}},
}

Plot :: struct {
    tilled:  bool,
    crop:    Crop,
    age:     u8, // days grown
    dry:     u8, // days in a row without water
    watered: bool,
    dead:    bool,
}

Event :: enum u8 { Step, Till, Plant, Water, Harvest, Clear, Refill, Buy, Ship, Sleep, Passed_Out, Morning, Deny, Won, Lost, Thunder }

World :: struct {
    seed:      u64,
    env:       ve.Env_State,
    tiles:     [MAP_W * MAP_H]Tile_Kind,
    plots:     [MAP_W * MAP_H]Plot,
    pos, face: [2]int,
    move_cd:   int,
    energy:    int,
    can:       int,
    gold:      int,
    seeds:     [Crop]int,
    carried:   [Crop]int,
    bin:       [Crop]int,
    selected:  Crop,
    day:       int, // farm day (a day runs from waking to sleeping)
    rain_h:    f32, // rain hours today
    shipped, harvested, passed_out, rainy_days: int,
    best:      [Crop]int, // harvested per crop
    over, won: bool,
    end_kind:  string,
    frames:    int,
    events:    bit_set[Event],
    log:       [dynamic]string,
}

idx :: proc "contextless" (p: [2]int) -> int { return p.y * MAP_W + p.x }
in_map :: proc "contextless" (p: [2]int) -> bool { return p.x >= 0 && p.y >= 0 && p.x < MAP_W && p.y < MAP_H }
tile :: proc "contextless" (w: ^World, p: [2]int) -> Tile_Kind { return in_map(p) ? w.tiles[idx(p)] : .Tree }

walkable :: proc "contextless" (k: Tile_Kind) -> bool { return k == .Grass || k == .Field || k == .Path }

say :: proc(w: ^World, msg: string) { append(&w.log, strings.clone(msg)) }

season_of :: proc(w: ^World) -> ve.Season { return ve.env_date(w.env.clock).season }

// The last farm day of the current season.
season_last_day :: proc(day: int) -> int { return (day / DAYS_PER_SEASON + 1) * DAYS_PER_SEASON - 1 }

crop_ripe :: proc "contextless" (p: Plot) -> bool { return p.crop != .None && !p.dead && int(p.age) >= CROPS[p.crop].days }

in_season :: proc(c: Crop, s: ve.Season) -> bool { return c != .None && s in CROPS[c].seasons }

world_init :: proc(w: ^World, seed: u64) {
    w^ = {}
    w.seed = seed
    w.env = ve.env_state_make(ve.rng_seed_derive(seed, 1), hour = WAKE_HOUR, scale = 1.0 / HOUR_SECONDS, days_per_season = DAYS_PER_SEASON)
    w.env.params.latitude = 38
    for y in 0 ..< MAP_H {
        for x in 0 ..< MAP_W {
            k := Tile_Kind.Grass
            switch {
            case x == 0 || y == 0 || x == MAP_W - 1 || y == MAP_H - 1: k = .Tree
            case x >= HOUSE_X0 && x <= HOUSE_X1 && y >= HOUSE_Y0 && y <= HOUSE_Y1: k = .House
            case x >= 24 && x <= 29 && y >= 2 && y <= 5: k = .Water
            case x >= FIELD_X0 && x <= FIELD_X1 && y >= FIELD_Y0 && y <= FIELD_Y1: k = .Field
            case y == 5 && x >= 3 && x <= 22: k = .Path
            case y == 6 && (x == 3 || x == 28) : k = .Fence
            }
            w.tiles[idx({x, y})] = k
        }
    }
    w.tiles[idx(BIN_POS)] = .Bin
    w.tiles[idx(WELL_POS)] = .Well
    w.tiles[idx(SHOP_POS)] = .Shop
    w.tiles[idx({16, 3})] = .Shop
    // rocks in the field: seeded, on odd-even cells so they never wall a tile in
    r := ve.rng_sub(seed, 0x0C5)
    for _ in 0 ..< 14 {
        x := FIELD_X0 + 1 + 2 * ve.rng_range_i(&r, 0, (FIELD_X1 - FIELD_X0) / 2)
        y := FIELD_Y0 + 1 + 2 * ve.rng_range_i(&r, 0, (FIELD_Y1 - FIELD_Y0) / 2)
        if x <= FIELD_X1 && y <= FIELD_Y1 { w.tiles[idx({x, y})] = .Rock }
    }
    w.pos, w.face = DOOR, {0, 1}
    w.energy, w.gold, w.can = ENERGY_MAX, START_GOLD, CAN_MAX
    w.selected = .Turnip
    say(w, "Spring 1. The old farm is yours.")
}

world_destroy :: proc(w: ^World) {
    for s in w.log { delete(s) }
    delete(w.log)
    w.log = nil
}

spend :: proc(w: ^World, e: int) -> bool {
    if w.energy < e { w.events += {.Deny}; return false }
    w.energy -= e
    return true
}

// Use: the structure faced, else the tile stood on.
use :: proc(w: ^World) -> bool {
    f := w.pos + w.face
    switch tile(w, f) {
    case .House:
        sleep(w, false)
        return true
    case .Bin:
        n := 0
        for c in Crop { w.bin[c] += w.carried[c]; n += w.carried[c]; w.carried[c] = 0 }
        if n == 0 { w.events += {.Deny}; return false }
        w.events += {.Ship}
        return true
    case .Well, .Water:
        if w.can == CAN_MAX { w.events += {.Deny}; return false }
        w.can = CAN_MAX
        w.events += {.Refill}
        return true
    case .Shop:
        c := w.selected
        if !in_season(c, season_of(w)) || w.gold < CROPS[c].price { w.events += {.Deny}; return false }
        w.gold -= CROPS[c].price
        w.seeds[c] += 1
        w.events += {.Buy}
        return true
    case .Grass, .Field, .Path, .Tree, .Rock, .Fence:
    }
    if tile(w, w.pos) != .Field { w.events += {.Deny}; return false }
    p := &w.plots[idx(w.pos)]
    switch {
    case p.dead:
        if !spend(w, 1) { return false }
        p^ = {tilled = true}
        w.events += {.Clear}
    case crop_ripe(p^):
        if !spend(w, 1) { return false }
        c := p.crop
        w.carried[c] += 1
        w.harvested += 1
        w.best[c] += 1
        if CROPS[c].regrow > 0 {
            p.age = u8(CROPS[c].days - CROPS[c].regrow)
        } else {
            p^ = {tilled = true}
        }
        w.events += {.Harvest}
    case p.crop != .None && !p.watered:
        if w.can <= 0 { w.events += {.Deny}; return false }
        if !spend(w, 1) { return false }
        w.can -= 1
        p.watered = true
        w.events += {.Water}
    case p.crop == .None && p.tilled:
        c := w.selected
        if w.seeds[c] <= 0 || !in_season(c, season_of(w)) { w.events += {.Deny}; return false }
        if !spend(w, 1) { return false }
        w.seeds[c] -= 1
        p.crop, p.age, p.dry, p.watered = c, 0, 0, w.rain_h >= 0.5
        w.events += {.Plant}
    case !p.tilled:
        if !spend(w, 2) { return false }
        p.tilled = true
        w.events += {.Till}
    case:
        w.events += {.Deny}
        return false
    }
    return true
}

// Rain waters the field.
rain_waters :: proc(w: ^World) {
    for &p in w.plots { if p.crop != .None && !p.dead { p.watered = true } }
}

// Go to bed (or pass out): the night runs to the morning, then the day turns.
sleep :: proc(w: ^World, passed_out: bool) {
    hours := WAKE_HOUR - w.env.clock.hour
    if hours <= 0 { hours += 24 }
    w.rain_h += ve.env_weather_take_rain(&w.env.weather) // rain before bed counts for today
    if w.rain_h >= 0.5 { rain_waters(w); w.rainy_days += 1 }
    ve.env_state_advance(&w.env, hours)
    night_rain := ve.env_weather_take_rain(&w.env.weather)
    new_day(w)
    w.rain_h = night_rain
    if night_rain >= 0.5 { rain_waters(w) }
    w.events += {passed_out ? .Passed_Out : .Sleep}
    if passed_out {
        lost := w.gold / 10
        w.gold -= lost
        w.passed_out += 1
        w.energy = ENERGY_MAX / 2
        say(w, fmt.tprintf("Passed out in the field. Lost %d gold.", lost))
    }
}

// The turn of a day: crops grow or dry, out-of-season crops wither, the
// bin is sold; then the win and deadline checks.
new_day :: proc(w: ^World) {
    w.day += 1
    season := season_of(w)
    for &p in w.plots {
        if p.crop == .None || p.dead { continue }
        if p.watered {
            p.age = u8(min(int(p.age) + 1, CROPS[p.crop].days))
            p.dry = 0
        } else {
            p.dry += 1
            if p.dry >= 3 { p.dead = true }
        }
        if !in_season(p.crop, season) { p.dead = true }
        p.watered = false
    }
    sold := 0
    for c in Crop { sold += w.bin[c] * CROPS[c].sell; w.shipped += w.bin[c]; w.bin[c] = 0 }
    w.gold += sold
    w.energy = ENERGY_MAX
    w.pos, w.face, w.move_cd = DOOR, {0, 1}, 0
    w.events += {.Morning}
    d := ve.env_date(w.env.clock)
    if sold > 0 { say(w, fmt.tprintf("%s %d: the bin sold for %d gold.", ve.SEASON_NAMES[d.season], d.day_of_season + 1, sold)) } else { say(w, fmt.tprintf("%s %d.", ve.SEASON_NAMES[d.season], d.day_of_season + 1)) }
    if w.gold >= GOAL {
        w.over, w.won, w.end_kind = true, true, "goal reached"
        w.events += {.Won}
    } else if w.day >= FARM_DAYS {
        w.over, w.won, w.end_kind = true, false, "winter came"
        w.events += {.Lost}
    }
}

// One frame of time: the clock and the weather, rain on the field, passing out.
world_tick :: proc(w: ^World) {
    w.frames += 1
    if w.move_cd > 0 { w.move_cd -= 1 }
    flash := w.env.weather.flash
    ve.env_state_step(&w.env, DT)
    if w.env.weather.flash > flash + 0.5 { w.events += {.Thunder} }
    w.rain_h += ve.env_weather_take_rain(&w.env.weather)
    if w.env.weather.mix.rain > 0.3 && w.rain_h >= 0.5 { rain_waters(w) }
    h := w.env.clock.hour
    if w.env.clock.day > w.day && h >= PASS_OUT_HOUR && h < WAKE_HOUR { sleep(w, true) }
}

try_move :: proc(w: ^World, d: [2]int) -> bool {
    if d == {} { return false }
    w.face = d
    if w.move_cd > 0 { return false }
    n := w.pos + d
    if !in_map(n) || !walkable(tile(w, n)) { return false }
    w.pos = n
    w.move_cd = MOVE_FRAMES
    w.events += {.Step}
    return true
}

world_hash :: proc(w: ^World) -> u64 {
    h := ve.ser_hash(mem.slice_to_bytes(w.plots[:]))
    h = ve.ser_hash(mem.slice_to_bytes(w.tiles[:]), h)
    vals := [?]int{w.pos.x, w.pos.y, w.energy, w.can, w.gold, w.day, w.shipped, w.harvested, w.frames, int(w.over), int(w.won), w.env.clock.day}
    h = ve.ser_hash(mem.slice_to_bytes(vals[:]), h)
    h = ve.ser_hash(mem.ptr_to_bytes(&w.seeds), h)
    h = ve.ser_hash(mem.ptr_to_bytes(&w.carried), h)
    hour := w.env.clock.hour
    h = ve.ser_hash(mem.ptr_to_bytes(&hour), h)
    wm := w.env.weather.mix
    return ve.ser_hash(mem.ptr_to_bytes(&wm), h)
}

// Every invariant of the world; "" when they all hold.
world_check :: proc(w: ^World) -> string {
    if !in_map(w.pos) || !walkable(tile(w, w.pos)) { return "the farmer stands in a wall" }
    if w.energy < 0 || w.energy > ENERGY_MAX { return "energy out of range" }
    if w.can < 0 || w.can > CAN_MAX { return "can out of range" }
    if w.gold < 0 { return "negative gold" }
    for c in Crop { if w.seeds[c] < 0 || w.carried[c] < 0 || w.bin[c] < 0 { return "negative stock" } }
    if w.day > FARM_DAYS { return "past the deadline" }
    h := w.env.clock.hour
    if h < 0 || h >= 24 { return "hour out of range" }
    if !w.over && w.env.clock.day > w.day && h >= PASS_OUT_HOUR && h < WAKE_HOUR { return "awake past passing out" }
    for p, i in w.plots {
        if p.tilled && w.tiles[i] != .Field { return "tilled ground off the field" }
        if p.crop != .None {
            if !p.tilled { return "a crop in untilled ground" }
            if int(p.age) > CROPS[p.crop].days { return "a crop older than ripe" }
        }
    }
    m := w.env.weather.mix
    for v in ([?]f32{m.cloud, m.rain, m.snow, m.fog, m.wind}) { if v < 0 || v > 1 { return "weather mix out of range" } }
    return ""
}

// ---------------------------------------------------------------- save / load

SAVE_MAGIC :: u32(0x4D524146) // "FARM"
SAVE_VERSION :: u32(1)
SAVE_SLOT :: "farm"

save_summary :: proc(w: ^World) -> string {
    d := ve.env_date(w.env.clock)
    return fmt.tprintf("%s %d · %d gold", ve.SEASON_NAMES[d.season], d.day_of_season + 1, w.gold)
}

// The world as bytes (the log and interface state are not kept).
world_encode :: proc(w: ^World, allocator := context.allocator) -> []u8 {
    s: ve.Ser_Writer
    defer ve.ser_writer_destroy(&s)
    ve.ser_write_u64(&s, w.seed)
    env := w.env
    ve.ser_write_bytes(&s, mem.ptr_to_bytes(&env))
    ve.ser_write_bytes(&s, mem.slice_to_bytes(w.tiles[:]))
    ve.ser_write_bytes(&s, mem.slice_to_bytes(w.plots[:]))
    for v in ([?]int{w.pos.x, w.pos.y, w.face.x, w.face.y, w.move_cd, w.energy, w.can, w.gold, int(w.selected), w.day, w.shipped, w.harvested, w.passed_out, w.rainy_days, w.frames, int(w.over), int(w.won)}) {
        ve.ser_write_i32(&s, i32(v))
    }
    ve.ser_write_f32(&s, w.rain_h)
    for c in Crop {
        for v in ([?]int{w.seeds[c], w.carried[c], w.bin[c], w.best[c]}) { ve.ser_write_i32(&s, i32(v)) }
    }
    return ve.save_encode(SAVE_MAGIC, SAVE_VERSION, save_summary(w), s.buf[:], allocator)
}

world_decode :: proc(w: ^World, blob: []u8) -> bool {
    version, _, payload, ok := ve.save_decode(blob, SAVE_MAGIC)
    if !ok || version != SAVE_VERSION { return false }
    return world_decode_payload(w, payload)
}

world_decode_payload :: proc(w: ^World, payload: []u8) -> bool {
    r := ve.ser_reader(payload)
    n: World
    n.seed = ve.ser_read_u64(&r)
    env := ve.ser_read_bytes(&r)
    tiles := ve.ser_read_bytes(&r)
    plots := ve.ser_read_bytes(&r)
    if len(env) != size_of(ve.Env_State) || len(tiles) != size_of(n.tiles) || len(plots) != size_of(n.plots) { return false }
    mem.copy(&n.env, raw_data(env), len(env))
    mem.copy(&n.tiles, raw_data(tiles), len(tiles))
    mem.copy(&n.plots, raw_data(plots), len(plots))
    v: [17]int
    for &x in v { x = int(ve.ser_read_i32(&r)) }
    n.pos, n.face, n.move_cd, n.energy, n.can, n.gold = {v[0], v[1]}, {v[2], v[3]}, v[4], v[5], v[6], v[7]
    n.selected, n.day, n.shipped, n.harvested, n.passed_out, n.rainy_days, n.frames = Crop(v[8]), v[9], v[10], v[11], v[12], v[13], v[14]
    n.over, n.won = v[15] != 0, v[16] != 0
    n.rain_h = ve.ser_read_f32(&r)
    for c in Crop {
        n.seeds[c], n.carried[c], n.bin[c], n.best[c] = int(ve.ser_read_i32(&r)), int(ve.ser_read_i32(&r)), int(ve.ser_read_i32(&r)), int(ve.ser_read_i32(&r))
    }
    if r.err || r.pos != len(payload) || int(n.selected) >= len(Crop) { return false }
    world_destroy(w)
    w^ = n
    say(w, fmt.tprintf("Welcome back: %s.", save_summary(w)))
    return true
}

save_game :: proc(dir: string, w: ^World) -> bool {
    if len(dir) == 0 { return false }
    blob := world_encode(w, context.temp_allocator)
    _, _, payload, _ := ve.save_decode(blob, SAVE_MAGIC)
    return ve.save_write(dir, SAVE_SLOT, SAVE_MAGIC, SAVE_VERSION, save_summary(w), payload) == .None
}

load_game :: proc(dir: string, w: ^World) -> bool {
    if len(dir) == 0 || !ve.save_exists(dir, SAVE_SLOT) { return false }
    slot, err := ve.save_read(dir, SAVE_SLOT, SAVE_MAGIC)
    if err != .None { return false }
    defer ve.save_slot_destroy(&slot)
    if slot.version != SAVE_VERSION { return false }
    tmp: World
    if !world_decode_payload(&tmp, slot.payload) { return false }
    if tmp.over { world_destroy(&tmp); return false } // a finished farm: start a new one
    world_destroy(w)
    w^ = tmp
    return true
}
