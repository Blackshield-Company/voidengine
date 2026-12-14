package roguelike

// The run: five floors, each generated from its own sub-seed of the run seed
// by a different layout of the engine's procedural kit (src/core/pcg_*.odin):
// rooms and corridors, a BSP keep, cellular-automata caves, drunkard-walk
// tunnels and a BSP crypt with the amulet's shrine (a prefab stamp). Monsters
// come from a spawn table with depth windows, bought with a budget that grows
// with depth (a difficulty curve); items come from a weighted loot table at
// Poisson-disk spots; the stairs down are the floor cell farthest from the
// way in; every floor is checked connected. The hero's stats carry over
// between floors; meta unlocks (meta.odin) carry over between runs.
// Win: take the amulet on the last floor. Lose: the hero dies.

import "core:fmt"
import "core:strings"
import ve "voidengine:core"

W, H :: 64, 40
SIGHT :: 8
FLOORS :: 5
REGEN_TURNS :: 4 // one hit point back every this many hero turns with no foe in sight

Kind :: enum u8 { Hero, Rat, Goblin, Zombie, Wraith, Ogre, Warden }

Stat :: struct { hp, atk, speed: int, name, glyph: string, color: [3]u8 }

STATS := [Kind]Stat{
    .Hero   = {40, 4, 100, "you", "@", {250, 240, 210}},
    .Rat    = {4, 1, 150, "rat", "r", {190, 140, 90}},
    .Goblin = {8, 2, 100, "goblin", "g", {110, 210, 90}},
    .Zombie = {14, 3, 60, "zombie", "z", {170, 110, 210}},
    .Wraith = {10, 4, 140, "wraith", "W", {140, 200, 255}},
    .Ogre   = {26, 6, 70, "ogre", "O", {230, 150, 70}},
    .Warden = {44, 7, 90, "warden", "Ω", {255, 80, 110}},
}

// Spawn table (engine Loot_Table): id = Kind, depth window, budget cost.
SPAWNS := [?]ve.Loot_Entry{
    {id = int(Kind.Rat), weight = 5, min_depth = 1, max_depth = 3, cost = 1},
    {id = int(Kind.Goblin), weight = 4, min_depth = 1, cost = 2},
    {id = int(Kind.Zombie), weight = 3, min_depth = 2, cost = 3},
    {id = int(Kind.Wraith), weight = 2, min_depth = 3, cost = 4},
    {id = int(Kind.Ogre), weight = 2, min_depth = 4, cost = 6},
}

// Monster budget per floor.
DIFFICULTY :: ve.Difficulty_Curve{base = 6, per_depth = 4, growth = 1.06, cap = 60}

Item_Kind :: enum u8 { Potion, Blade, Mail, Gold, Amulet }

ITEM_GLYPH := [Item_Kind]string{.Potion = "!", .Blade = "/", .Mail = "[", .Gold = "$", .Amulet = "\""}
ITEM_COLORS := [Item_Kind][3]u8{.Potion = {240, 70, 110}, .Blade = {130, 210, 250}, .Mail = {200, 200, 220}, .Gold = {255, 210, 70}, .Amulet = {255, 120, 255}}
ITEM_NAMES := [Item_Kind]string{.Potion = "a potion", .Blade = "a blade (+2 attack)", .Mail = "mail (+6 max hp)", .Gold = "gold", .Amulet = "the Amulet of the Deep"}

LOOT := [?]ve.Loot_Entry{
    {id = int(Item_Kind.Potion), weight = 6},
    {id = int(Item_Kind.Gold), weight = 5},
    {id = int(Item_Kind.Blade), weight = 1.2, min_depth = 2},
    {id = int(Item_Kind.Mail), weight = 1.2, min_depth = 1},
}

POTION_HEAL :: 14
SHRINE_STRIP :: 12 // columns of rock the crypt leaves for the shrine

Floor_Style :: enum u8 { Rooms, Keep, Caves, Tunnels, Crypt }

FLOOR_NAMES := [FLOORS]string{"The Cellars", "The Old Keep", "The Weeping Caves", "The Wormways", "The Crypt of the Deep"}
FLOOR_STYLE := [FLOORS]Floor_Style{.Rooms, .Keep, .Caves, .Tunnels, .Crypt}
// wall and floor colours per floor (lit)
FLOOR_TINT := [FLOORS][2][3]u8{
    {{122, 108, 92}, {86, 80, 72}},
    {{108, 112, 128}, {74, 78, 90}},
    {{86, 110, 104}, {62, 80, 76}},
    {{124, 96, 80}, {88, 66, 60}},
    {{112, 88, 124}, {74, 58, 86}},
}

// Shrine of the last floor: the amulet (A) on its altar, the warden (W) at the door.
SHRINE := ve.Pcg_Prefab{rows = []string{
    "#########",
    "#.......#",
    "#..#.#..#",
    "#...A...#",
    "#..#.#..#",
    "#...W...#",
    "####.####",
}}

// A side vault on floors 2-4: gold and a potion.
VAULT := ve.Pcg_Prefab{rows = []string{
    "#######",
    "#$...!#",
    "#.....#",
    "###.###",
}}

Actor :: struct {
    id:        u32,
    kind:      Kind,
    pos:       [2]int,
    hp, max_hp, atk: int,
    alive:     bool,
    last_seen: [2]int, // monsters: where the hero was last seen
    hunting:   bool,
}

Item :: struct { kind: Item_Kind, pos: [2]int, taken: bool, amount: int }

Event :: enum u8 { Step, Bump, Hit, Hurt, Kill, Pickup, Gear, Drink, Descend, Alert, Died, Won, Wait }

Game :: struct {
    // the run
    seed:        u64, // run seed
    depth:       int, // 1..FLOORS
    turns:       int, // hero turns over the run
    kills:       int,
    gold:        int,
    potions:     int,
    quaffs:      int,
    won:         bool,
    meta_bonus:  Meta_Unlocks, // unlocks this run started with
    floor_turns: int,
    hero_turns:  int,
    // the floor
    d:      ve.Dungeon,
    nav:    ve.Nav_Grid,
    fog:    ve.Fog_Map,
    vis:    []bool,
    actors: [dynamic]Actor,
    items:  [dynamic]Item,
    sched:  ve.Turn_Scheduler,
    rng:    ve.Rng, // combat and wandering (per floor)
    stairs: [2]int, // stairs down ({-1,-1} on the last floor)
    entry:  [2]int,
    // log and events
    log:    [dynamic]string,
    events: bit_set[Event],
    killer: Kind,
}

say :: proc(g: ^Game, msg: string) { append(&g.log, strings.clone(msg)) }

actor_at :: proc(g: ^Game, p: [2]int) -> int {
    for a, i in g.actors { if a.alive && a.pos == p { return i } }
    return -1
}

item_at :: proc(g: ^Game, p: [2]int) -> int {
    for it, i in g.items { if !it.taken && it.pos == p { return i } }
    return -1
}

chebyshev :: proc(a, b: [2]int) -> int { return max(abs(a.x - b.x), abs(a.y - b.y)) }

hero :: proc(g: ^Game) -> ^Actor { return &g.actors[0] }

// Same rule as the A* in pathfind.odin: no squeezing diagonally past corners.
step_ok :: proc(g: ^ve.Nav_Grid, c, d: [2]int) -> bool {
    if ve.nav_cost(g, c + d) == ve.NAV_BLOCKED { return false }
    if d.x != 0 && d.y != 0 && (ve.nav_cost(g, {c.x + d.x, c.y}) == ve.NAV_BLOCKED || ve.nav_cost(g, {c.x, c.y + d.y}) == ve.NAV_BLOCKED) { return false }
    return true
}

// The floor of this depth: layout, stairs, monsters, items. Deterministic for
// (run seed, depth); the hero keeps its stats.
floor_generate :: proc(g: ^Game, depth: int, hero_state: Actor) {
    floor_free(g)
    g.depth = depth
    g.floor_turns = 0
    fseed := ve.rng_seed_derive(g.seed, u64(depth))
    layout_seed := ve.rng_seed_derive(fseed, 1)
    lr := ve.rng_sub(fseed, 2) // prefabs, placement
    switch FLOOR_STYLE[depth - 1] {
    case .Rooms: g.d = ve.dungeon_generate(W, H, layout_seed, max_rooms = 12)
    case .Keep: g.d = ve.dungeon_generate_bsp(W, H, layout_seed)
    case .Caves: g.d = ve.dungeon_generate_caves(W, H, layout_seed)
    case .Tunnels:
        p := ve.DRUNKARD_DEFAULT
        p.coverage = 0.36
        g.d = ve.dungeon_generate_drunkard(W, H, layout_seed, p)
    case .Crypt:
        p := ve.BSP_DEFAULT
        p.room_fill = 0.75
        // the crypt leaves a strip of rock on the east side for the shrine
        inner := ve.dungeon_generate_bsp(W - SHRINE_STRIP, H, layout_seed, p)
        g.d.w, g.d.h = W, H
        g.d.wall = make([]bool, W * H)
        for y in 0 ..< H { for x in 0 ..< W { g.d.wall[y * W + x] = x >= W - SHRINE_STRIP || inner.wall[y * inner.w + x] } }
        for r in inner.rooms { append(&g.d.rooms, r) }
        ve.dungeon_destroy(&inner)
    }
    // prefabs: the shrine on the last floor, a vault on the middle floors
    markers := make([dynamic]ve.Pcg_Marker, context.temp_allocator)
    if depth == FLOORS {
        sz := ve.pcg_prefab_size(SHRINE)
        ve.dungeon_stamp(&g.d, SHRINE, W - SHRINE_STRIP + 1, ve.rng_range_i(&lr, 2, H - 2 - sz.y), &markers)
    } else if depth >= 2 {
        if pos, ok := ve.dungeon_find_prefab_spot(&g.d, VAULT, &lr, 300); ok { ve.dungeon_stamp(&g.d, VAULT, pos.x, pos.y, &markers) }
    }
    ve.dungeon_connect_regions(&g.d, &lr)
    // the way in: a room centre (or any floor), the stairs: the farthest floor
    if len(g.d.rooms) > 0 {
        g.entry = ve.dungeon_room_center(g.d.rooms[0])
        if ve.dungeon_is_wall(&g.d, g.entry.x, g.entry.y) { g.entry, _ = ve.dungeon_random_floor(&g.d, &lr) }
    } else {
        g.entry, _ = ve.dungeon_random_floor(&g.d, &lr)
    }
    shrine_amulet := [2]int{-1, -1}
    shrine_warden := [2]int{-1, -1}
    for m in markers {
        if m.ch == 'A' { shrine_amulet = m.pos }
        if m.ch == 'W' { shrine_warden = m.pos }
    }
    if depth == FLOORS && shrine_amulet.x >= 0 {
        // way in as far from the shrine as the map allows
        g.entry, _ = ve.dungeon_farthest(&g.d, shrine_amulet)
    }
    g.stairs = {-1, -1}
    if depth < FLOORS { g.stairs, _ = ve.dungeon_farthest(&g.d, g.entry) }

    g.nav = ve.nav_grid_make(W, H)
    for wv, i in g.d.wall { g.nav.cost[i] = wv ? ve.NAV_BLOCKED : 1 }
    ve.fog_init(&g.fog, W, H)
    g.vis = make([]bool, W * H)
    g.rng = ve.rng_sub(fseed, 3)
    h := hero_state
    h.pos = g.entry
    h.id = 1
    h.alive = true
    append(&g.actors, h)
    ve.turn_add(&g.sched, 1, STATS[.Hero].speed)
    if depth == FLOORS && shrine_warden.x >= 0 { spawn(g, .Warden, shrine_warden) } // first: the budget's monsters go elsewhere

    // monsters bought with the depth's budget, at spots away from the way in
    dist := ve.dungeon_distances(&g.d, g.entry, context.temp_allocator)
    mr := ve.rng_sub(fseed, 4)
    picks := make([dynamic]int, context.temp_allocator)
    ve.spawn_fill_budget(ve.Loot_Table{SPAWNS[:]}, &mr, depth, ve.difficulty_at(DIFFICULTY, depth), &picks)
    spots := ve.dungeon_scatter(&g.d, 4, ve.rng_seed_derive(fseed, 5), context.temp_allocator)
    ve.rng_shuffle(&mr, spots[:])
    si := 0
    for k in picks {
        for si < len(spots) {
            p := spots[si]
            si += 1
            if dist[p.y * W + p.x] < 10 || actor_at(g, p) >= 0 || p == g.stairs { continue }
            spawn(g, Kind(SPAWNS[k].id), p)
            break
        }
    }
    // loot at Poisson-disk spots, from the loot table; prefab markers first
    for m in markers {
        switch m.ch {
        case '$': append(&g.items, Item{kind = .Gold, pos = m.pos, amount = 20 * depth})
        case '!': append(&g.items, Item{kind = .Potion, pos = m.pos})
        case 'A': append(&g.items, Item{kind = .Amulet, pos = m.pos})
        }
    }
    ir := ve.rng_sub(fseed, 6)
    want := 5 + depth
    for p in ve.dungeon_scatter(&g.d, 7, ve.rng_seed_derive(fseed, 7), context.temp_allocator) {
        if want == 0 { break }
        if actor_at(g, p) >= 0 || item_at(g, p) >= 0 || p == g.stairs || p == g.entry { continue }
        k := ve.loot_pick(ve.Loot_Table{LOOT[:]}, &ir, depth)
        if k < 0 { continue }
        it := Item{kind = Item_Kind(LOOT[k].id), pos = p}
        if it.kind == .Gold { it.amount = ve.rng_range_i(&ir, 4, 10) * depth }
        append(&g.items, it)
        want -= 1
    }
    update_sight(g)
    say(g, fmt.tprintf("Floor %d: %s", depth, FLOOR_NAMES[depth - 1]))
}

floor_free :: proc(g: ^Game) {
    ve.dungeon_destroy(&g.d)
    ve.nav_grid_destroy(&g.nav)
    ve.fog_destroy(&g.fog)
    delete(g.vis)
    g.vis = nil
    ve.turn_destroy(&g.sched)
    g.sched = {}
    clear(&g.actors)
    clear(&g.items)
}

spawn :: proc(g: ^Game, kind: Kind, pos: [2]int) {
    s := STATS[kind]
    id := u32(len(g.actors) + 1)
    // deeper monsters are a little tougher than their table stats
    hp := s.hp + (g.depth - 1) * s.hp / 8
    append(&g.actors, Actor{id = id, kind = kind, pos = pos, hp = hp, max_hp = hp, atk = s.atk, alive = true})
    ve.turn_add(&g.sched, id, s.speed)
}

// A new run on this run seed with the meta unlocks applied.
game_init :: proc(g: ^Game, seed: u64, unlocks: Meta_Unlocks = {}) {
    g.seed = seed
    g.meta_bonus = unlocks
    s := STATS[.Hero]
    h := Actor{kind = .Hero, hp = s.hp, max_hp = s.hp, atk = s.atk, alive = true}
    if .Vigor in unlocks { h.max_hp += 8; h.hp = h.max_hp }
    if .Whetstone in unlocks { h.atk += 1 }
    if .Satchel in unlocks { g.potions = 1 }
    floor_generate(g, 1, h)
}

game_destroy :: proc(g: ^Game) {
    floor_free(g)
    delete(g.actors)
    delete(g.items)
    for l in g.log { delete(l) }
    delete(g.log)
}

game_over :: proc(g: ^Game) -> bool { return g.won || !g.actors[0].alive }

update_sight :: proc(g: ^Game) {
    h := g.actors[0]
    ve.fog_begin(&g.fog)
    ve.fog_reveal(&g.fog, g.d.wall, h.pos.x, h.pos.y, SIGHT)
    ve.grid_fov_compute(g.d.wall, W, H, h.pos.x, h.pos.y, SIGHT, g.vis)
}

seen :: proc(g: ^Game, p: [2]int) -> bool { return g.vis[p.y * W + p.x] }

foes_in_sight :: proc(g: ^Game) -> int {
    n := 0
    for a, i in g.actors { if i > 0 && a.alive && seen(g, a.pos) { n += 1 } }
    return n
}

attack :: proc(g: ^Game, a, t: int) {
    att, tgt := &g.actors[a], &g.actors[t]
    tgt.hp -= att.atk
    if a == 0 { g.events += {.Hit} } else { g.events += {.Hurt} }
    if tgt.hp <= 0 {
        tgt.alive = false
        ve.turn_remove(&g.sched, tgt.id)
        if tgt.kind == .Hero {
            g.killer = att.kind
            g.events += {.Died}
            say(g, fmt.tprintf("the %s kills you", STATS[att.kind].name))
        } else {
            g.kills += 1
            g.events += {.Kill}
            say(g, fmt.tprintf("you kill the %s", STATS[tgt.kind].name))
        }
    } else if a == 0 {
        say(g, fmt.tprintf("you hit the %s", STATS[tgt.kind].name))
    } else {
        say(g, fmt.tprintf("the %s hits you (%d hp)", STATS[att.kind].name, tgt.hp))
    }
}

// One step toward goal along an A* path; false if blocked or no path.
step_toward :: proc(g: ^Game, i: int, goal: [2]int) -> bool {
    a := &g.actors[i]
    path, ok := ve.nav_find_path(&g.nav, a.pos, goal, 6000, context.temp_allocator)
    if !ok || len(path) < 2 { return false }
    next := path[1]
    if actor_at(g, next) >= 0 { return false }
    a.pos = next
    return true
}

pick_up :: proc(g: ^Game) {
    h := hero(g)
    i := item_at(g, h.pos)
    if i < 0 { return }
    it := &g.items[i]
    it.taken = true
    switch it.kind {
    case .Potion: g.potions += 1; g.events += {.Pickup}
    case .Gold: g.gold += it.amount; g.events += {.Pickup}
    case .Blade: h.atk += 2; g.events += {.Gear}
    case .Mail: h.max_hp += 6; h.hp = min(h.hp + 6, h.max_hp); g.events += {.Gear}
    case .Amulet:
        g.won = true
        g.events += {.Won}
    }
    say(g, it.kind == .Gold ? fmt.tprintf("you pick up %d gold", it.amount) : fmt.tprintf("you take %s", ITEM_NAMES[it.kind]))
}

quaff :: proc(g: ^Game) -> bool {
    if g.potions == 0 { return false }
    h := hero(g)
    g.potions -= 1
    g.quaffs += 1
    h.hp = min(h.hp + POTION_HEAL, h.max_hp)
    g.events += {.Drink}
    say(g, fmt.tprintf("you drink a potion (%d hp)", h.hp))
    return true
}

// A hero command: move / attack in a direction, wait, drink, take the stairs.
Cmd :: struct { dir: [2]int, wait, quaff, descend: bool }

hero_cmd :: proc(g: ^Game, c: Cmd) -> bool {
    h := hero(g)
    if c.quaff { return quaff(g) }
    if c.descend {
        if h.pos != g.stairs || g.depth >= FLOORS { g.events += {.Bump}; return false }
        st := h^
        floor_generate(g, g.depth + 1, st)
        g.events += {.Descend}
        return true
    }
    if c.wait { g.events += {.Wait}; return true }
    q := h.pos + c.dir
    if t := actor_at(g, q); t > 0 && step_ok(&g.nav, h.pos, c.dir) { attack(g, 0, t); return true }
    if !step_ok(&g.nav, h.pos, c.dir) { g.events += {.Bump}; return false }
    h.pos = q
    g.events += {.Step}
    pick_up(g)
    return true
}

monster_act :: proc(g: ^Game, i: int) {
    m := &g.actors[i]
    h := g.actors[0]
    // symmetric FOV: the monster sees the hero exactly when the hero sees it
    sees := h.alive && seen(g, m.pos) && chebyshev(m.pos, h.pos) <= SIGHT
    if sees && !m.hunting { g.events += {.Alert} }
    if sees { m.last_seen = h.pos; m.hunting = true }
    if sees && chebyshev(m.pos, h.pos) == 1 && step_ok(&g.nav, m.pos, h.pos - m.pos) { attack(g, i, 0); return }
    if m.hunting {
        if m.pos == m.last_seen || !step_toward(g, i, m.last_seen) { m.hunting = sees }
        return
    }
    if m.kind == .Warden { return } // guards the shrine
    o := [2]int{ve.rng_range_i(&g.rng, -1, 1), ve.rng_range_i(&g.rng, -1, 1)}
    q := m.pos + o
    if o != {} && step_ok(&g.nav, m.pos, o) && actor_at(g, q) < 0 && q != g.stairs { m.pos = q }
}

// Run the scheduler: monsters act until it is the hero's turn, then the
// hero's command. False when the command was refused (no turn passes) or
// the run is over.
advance :: proc(g: ^Game, cmd: Cmd) -> bool {
    if game_over(g) { return false }
    for g.actors[0].alive {
        id, ok := ve.turn_next(&g.sched)
        if !ok { return false }
        i := int(id) - 1
        if i == 0 {
            depth := g.depth
            if !hero_cmd(g, cmd) { return false }
            g.turns += 1
            g.hero_turns += 1
            g.floor_turns += 1
            if g.depth != depth { return true } // a new floor: its scheduler starts fresh
            if g.hero_turns % REGEN_TURNS == 0 && foes_in_sight(g) == 0 {
                h := hero(g)
                h.hp = min(h.hp + 1, h.max_hp)
            }
            update_sight(g)
            ve.turn_spend(&g.sched, id)
            return true
        }
        if g.actors[i].alive { monster_act(g, i) }
        ve.turn_spend(&g.sched, id)
    }
    return false
}

explored_pct :: proc(g: ^Game) -> int {
    explored, floor := 0, 0
    for wv, i in g.d.wall { if !wv { floor += 1; if g.fog.state[i] != .Unexplored { explored += 1 } } }
    return explored * 100 / max(floor, 1)
}

// Invariants of a floor in play; returns the first broken one ("" if none).
game_check :: proc(g: ^Game) -> string {
    for a, i in g.actors {
        if !a.alive { continue }
        if ve.dungeon_is_wall(&g.d, a.pos.x, a.pos.y) { return fmt.tprintf("actor %d inside a wall", i) }
        for b, j in g.actors { if j > i && b.alive && b.pos == a.pos { return fmt.tprintf("actors %d and %d stacked", i, j) } }
        if a.hp > a.max_hp { return "hp over max" }
    }
    for v, k in g.vis { if v && g.fog.state[k] != .Visible { return "fog disagrees with sight" } }
    for it in g.items { if ve.dungeon_is_wall(&g.d, it.pos.x, it.pos.y) { return "an item inside a wall" } }
    if g.potions < 0 { return "negative potions" }
    return ""
}

// Floor checks for a run seed: every floor connected, stairs reachable from
// the way in, the amulet reachable on the last floor.
floor_report :: proc(seed: u64) -> (why: string, floor_cells: [FLOORS]int, monsters: [FLOORS]int) {
    g := new(Game)
    defer { game_destroy(g); free(g) }
    g.seed = seed
    h := Actor{kind = .Hero, hp = 40, max_hp = 40, atk = 4, alive = true}
    for depth in 1 ..= FLOORS {
        floor_generate(g, depth, h)
        for wv in g.d.wall { if !wv { floor_cells[depth - 1] += 1 } }
        monsters[depth - 1] = len(g.actors) - 1
        if !ve.dungeon_connected(&g.d) && why == "" { why = fmt.tprintf("floor %d not connected", depth) }
        dist := ve.dungeon_distances(&g.d, g.entry, context.temp_allocator)
        if depth < FLOORS && dist[g.stairs.y * W + g.stairs.x] < 0 && why == "" { why = fmt.tprintf("floor %d stairs unreachable", depth) }
        if depth == FLOORS {
            found := false
            for it in g.items { if it.kind == .Amulet { found = dist[it.pos.y * W + it.pos.x] > 0 } }
            if !found && why == "" { why = "no reachable amulet on the last floor" }
        }
        if w := game_check(g); w != "" && why == "" { why = fmt.tprintf("floor %d: %s", depth, w) }
    }
    return
}

// Everything that changes after the floor is generated (the floor comes back
// from the run seed and depth).
game_save :: proc(g: ^Game, w: ^ve.Ser_Writer) {
    ve.ser_write_u64(w, g.seed)
    ve.ser_write_u8(w, transmute(u8)g.meta_bonus)
    for v in ([?]int{g.depth, g.turns, g.hero_turns, g.floor_turns, g.kills, g.gold, g.potions, g.quaffs, len(g.actors), len(g.items), len(g.sched.actors)}) { ve.ser_write_i32(w, i32(v)) }
    for a in g.actors {
        ve.ser_write_u32(w, a.id); ve.ser_write_u8(w, u8(a.kind))
        for v in ([?]int{a.pos.x, a.pos.y, a.hp, a.max_hp, a.atk, a.last_seen.x, a.last_seen.y}) { ve.ser_write_i32(w, i32(v)) }
        ve.ser_write_bool(w, a.alive); ve.ser_write_bool(w, a.hunting)
    }
    for it in g.items { ve.ser_write_bool(w, it.taken) }
    for t in g.sched.actors { ve.ser_write_u32(w, t.id); ve.ser_write_i32(w, i32(t.speed)); ve.ser_write_i32(w, i32(t.energy)) }
    ve.ser_write_u64(w, g.sched.ticks)
    for v in g.rng.s { ve.ser_write_u64(w, v) }
    for f in g.fog.state { ve.ser_write_u8(w, u8(f)) }
    ve.ser_write_bool(w, g.won)
}

// Load into a fresh Game: rebuilds the saved floor from the seed, then the state.
game_load :: proc(g: ^Game, data: []u8) -> bool {
    r := ve.ser_reader(data)
    seed := ve.ser_read_u64(&r)
    bonus := transmute(Meta_Unlocks)ve.ser_read_u8(&r)
    n: [11]int
    for &v in n { v = int(ve.ser_read_i32(&r)) }
    if r.err || n[0] < 1 || n[0] > FLOORS { return false }
    g.seed = seed
    g.meta_bonus = bonus
    floor_generate(g, n[0], Actor{kind = .Hero, alive = true})
    if n[8] != len(g.actors) || n[9] != len(g.items) || n[10] > len(g.actors) { return false }
    g.turns, g.hero_turns, g.floor_turns, g.kills, g.gold, g.potions, g.quaffs = n[1], n[2], n[3], n[4], n[5], n[6], n[7]
    for &a in g.actors {
        a.id = ve.ser_read_u32(&r); a.kind = Kind(ve.ser_read_u8(&r))
        v: [7]int
        for &x in v { x = int(ve.ser_read_i32(&r)) }
        a.pos, a.hp, a.max_hp, a.atk, a.last_seen = {v[0], v[1]}, v[2], v[3], v[4], {v[5], v[6]}
        a.alive = ve.ser_read_bool(&r); a.hunting = ve.ser_read_bool(&r)
    }
    for &it in g.items { it.taken = ve.ser_read_bool(&r) }
    clear(&g.sched.actors)
    for _ in 0 ..< n[10] {
        id := ve.ser_read_u32(&r)
        sp := int(ve.ser_read_i32(&r))
        en := int(ve.ser_read_i32(&r))
        ve.turn_add(&g.sched, id, sp, en)
    }
    g.sched.ticks = ve.ser_read_u64(&r)
    for &v in g.rng.s { v = ve.ser_read_u64(&r) }
    for &f in g.fog.state { f = ve.Fog_State(ve.ser_read_u8(&r)) }
    g.won = ve.ser_read_bool(&r)
    if r.err || r.pos != len(r.data) { return false }
    ve.grid_fov_compute(g.d.wall, W, H, g.actors[0].pos.x, g.actors[0].pos.y, SIGHT, g.vis)
    say(g, "loaded")
    return true
}

game_hash :: proc(g: ^Game) -> u64 {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    game_save(g, &w)
    return ve.ser_hash(w.buf[:])
}
