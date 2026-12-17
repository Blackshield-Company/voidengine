package tactics

// Simulation: a turn-based skirmish on a grid. Blue and red take phases; each
// unit moves within its move points (forest and hills cost more and protect,
// water and walls block, enemies block, allies can be passed) and then may
// attack one enemy in range (bows and spells need line of sight over walls).
// The defender strikes back if the attacker is in its range. Deterministic
// from the seed (which spawn slots each side uses); saveable.

import ve "voidengine:core"

MAP := [?]string{
    "....ff....mm....",
    "..f.ff.........f",
    "......##..~~....",
    ".mm...#...~~..f.",
    "..........b.....",
    "~~~b~~~...~~ff..",
    "......f...~~....",
    "..ff..f.##......",
    "............mm..",
    ".f....mm....f...",
    "........ff......",
}
MAP_W, MAP_H :: 16, 11

Class :: enum u8 { Knight, Archer, Mage, Lancer, Brute, Bandit, Crossbow, Shaman }

Class_Def :: struct {
    name:         string,
    hp, atk, def: int,
    move:         int,
    min_r, max_r: int,
    los:          bool, // ranged: needs a clear line
    magic:        bool, // halves the defender's defence
}

CLASSES := [Class]Class_Def{
    .Knight   = {"Knight", 22, 8, 6, 4, 1, 1, false, false},
    .Archer   = {"Archer", 15, 7, 2, 5, 2, 3, true, false},
    .Mage     = {"Mage", 13, 8, 1, 4, 1, 2, true, true},
    .Lancer   = {"Lancer", 19, 9, 4, 5, 1, 1, false, false},
    .Brute    = {"Brute", 19, 9, 3, 4, 1, 1, false, false},
    .Bandit   = {"Bandit", 14, 7, 2, 6, 1, 1, false, false},
    .Crossbow = {"Crossbow", 13, 7, 2, 4, 2, 3, true, false},
    .Shaman   = {"Shaman", 11, 8, 1, 4, 1, 2, true, true},
}

Unit :: struct {
    class: Class,
    team:  u8, // 0 blue, 1 red
    pos:   [2]int,
    hp:    int,
    alive: bool,
}

Action :: struct {
    unit:   int,
    to:     [2]int,
    target: int, // -1 = wait
}

Sim_Event :: enum u8 { Moved, Attack, Counter, Unit_Down, Phase, Victory }

Sim :: struct {
    tmap:   ve.Tactics_Map,
    units:  [dynamic]Unit,
    team:   [dynamic]u8,   // per unit (tactics_reach wants a slice)
    alive:  [dynamic]bool,
    turn:   ve.Tactics_Turn,
    rng:    ve.Rng,
    events: bit_set[Sim_Event],
    last:   Action,
    last_dmg, last_counter: int,
    winner: int, // -1 none yet
    actions: int,
}

terrain_cost :: proc(c: u8) -> u8 {
    switch c {
    case 'f': return 2
    case 'm': return 3
    case '~', '#': return 0
    }
    return 1
}

terrain_def :: proc(c: u8) -> int {
    switch c {
    case 'f': return 2
    case 'm': return 3
    }
    return 0
}

BLUE_SLOTS := [?][2]int{{1, 9}, {2, 10}, {3, 8}, {0, 7}, {4, 10}, {2, 7}}
RED_SLOTS := [?][2]int{{14, 1}, {13, 0}, {15, 3}, {12, 2}, {14, 4}, {11, 0}, {15, 0}}

sim_init :: proc(s: ^Sim, seed: u64) {
    s.tmap = ve.tactics_map_make(MAP_W, MAP_H)
    for row, y in MAP {
        for x in 0 ..< len(row) {
            i := y * MAP_W + x
            s.tmap.cost[i] = terrain_cost(row[x])
            s.tmap.opaque[i] = row[x] == '#'
        }
    }
    s.rng = ve.rng_make(seed)
    s.winner = -1
    // shuffle the spawn slots with the seed
    blue := BLUE_SLOTS
    red := RED_SLOTS
    for i := len(blue) - 1; i > 0; i -= 1 { j := ve.rng_range_i(&s.rng, 0, i); blue[i], blue[j] = blue[j], blue[i] }
    for i := len(red) - 1; i > 0; i -= 1 { j := ve.rng_range_i(&s.rng, 0, i); red[i], red[j] = red[j], red[i] }
    add :: proc(s: ^Sim, c: Class, team: u8, p: [2]int) {
        append(&s.units, Unit{class = c, team = team, pos = p, hp = CLASSES[c].hp, alive = true})
        append(&s.team, team)
        append(&s.alive, true)
        s.tmap.occupant[p.y * MAP_W + p.x] = len(s.units) - 1
    }
    for c, i in ([]Class{.Knight, .Archer, .Mage, .Lancer}) { add(s, c, 0, blue[i]) }
    for c, i in ([]Class{.Brute, .Brute, .Bandit, .Bandit, .Crossbow, .Shaman}) { add(s, c, 1, red[i]) }
    ve.tactics_turn_begin(&s.turn, 2, len(s.units))
}

sim_destroy :: proc(s: ^Sim) {
    ve.tactics_map_destroy(&s.tmap)
    ve.tactics_turn_destroy(&s.turn)
    delete(s.units); delete(s.team); delete(s.alive)
    s^ = {}
}

tile_char :: proc(p: [2]int) -> u8 { return MAP[p.y][p.x] }

// Damage `a` deals to `d` standing on its tile.
damage :: proc(a, d: ^Unit) -> int {
    ad, dd := CLASSES[a.class], CLASSES[d.class]
    def := dd.def + terrain_def(tile_char(d.pos))
    if ad.magic { def /= 2 }
    return max(1, ad.atk - def)
}

can_hit :: proc(s: ^Sim, a: ^Unit, from, to: [2]int) -> bool {
    c := CLASSES[a.class]
    return ve.tactics_in_range(&s.tmap, from, to, c.min_r, c.max_r, c.los)
}

// Apply one unit's action: move, then attack (with a counter). Returns false
// when the action is illegal (the checks the headless run relies on).
sim_act :: proc(s: ^Sim, act: Action) -> bool {
    s.events = {}
    if act.unit < 0 || act.unit >= len(s.units) || act.target >= len(s.units) { return false }
    u := &s.units[act.unit]
    if !u.alive || int(u.team) != s.turn.team || s.turn.acted[act.unit] { return false }
    r := ve.tactics_reach(&s.tmap, u.pos, CLASSES[u.class].move, s.team[:], context.temp_allocator)
    if !ve.tactics_in_map(&s.tmap, act.to) || !r.can_stop[ve.tactics_index(&s.tmap, act.to)] { return false }
    if act.target >= 0 {
        t := &s.units[act.target]
        if !t.alive || t.team == u.team || !can_hit(s, u, act.to, t.pos) { return false }
    }
    if act.to != u.pos { ve.tactics_move(&s.tmap, u.pos, act.to); u.pos = act.to; s.events += {.Moved} }
    s.last, s.last_dmg, s.last_counter = act, 0, 0
    if act.target >= 0 {
        t := &s.units[act.target]
        dmg := damage(u, t)
        t.hp -= dmg
        s.last_dmg = dmg
        s.events += {.Attack}
        if t.hp <= 0 {
            kill(s, act.target)
        } else if can_hit(s, t, t.pos, u.pos) { // strike back
            c := damage(t, u)
            u.hp -= c
            s.last_counter = c
            s.events += {.Counter}
            if u.hp <= 0 { kill(s, act.unit) }
        }
    }
    s.turn.acted[act.unit] = true
    s.actions += 1
    // phase over?
    if ve.tactics_turn_next_unit(&s.turn, s.team[:], s.alive[:]) < 0 {
        ve.tactics_turn_end_phase(&s.turn, s.team[:], s.alive[:])
        s.events += {.Phase}
    }
    for team in 0 ..< 2 {
        left := 0
        for &o in s.units { if o.alive && int(o.team) == team { left += 1 } }
        if left == 0 { s.winner = 1 - team; s.events += {.Victory} }
    }
    return true
}

kill :: proc(s: ^Sim, i: int) {
    u := &s.units[i]
    u.alive = false
    u.hp = 0
    s.alive[i] = false
    s.tmap.occupant[ve.tactics_index(&s.tmap, u.pos)] = ve.TACTICS_NONE
    s.events += {.Unit_Down}
}

// ---------------------------------------------------------------------------
// AI (both sides headless; red in the window): for every tile the unit can
// stop on and every enemy it could hit from there, score damage, kills,
// the counter it would take and the cover of the tile; with no attack in
// reach, advance to the tile closest (by walking) to the nearest enemy,
// preferring cover. Ranged units prefer shots out of the target's reach.
// ---------------------------------------------------------------------------

ai_action :: proc(s: ^Sim, ui: int) -> Action {
    u := &s.units[ui]
    c := CLASSES[u.class]
    r := ve.tactics_reach(&s.tmap, u.pos, c.move, s.team[:], context.temp_allocator)
    best := Action{unit = ui, to = u.pos, target = -1}
    best_score := f32(-1e9)
    n := MAP_W * MAP_H
    saved := u.pos
    for i in 0 ..< n {
        if !r.can_stop[i] { continue }
        p := ve.tactics_tile(&s.tmap, i)
        u.pos = p // evaluate as if standing there (terrain defence for counters)
        for &t, ti in s.units {
            if !t.alive || t.team == u.team || !can_hit(s, u, p, t.pos) { continue }
            dmg := damage(u, &t)
            score := f32(dmg) * 3
            counter := 0
            if dmg >= t.hp { score += 30 } else if can_hit(s, &t, t.pos, p) { counter = damage(&t, u); score -= f32(counter) * 2 }
            if counter >= u.hp { score -= 40 }
            score += f32(terrain_def(tile_char(p))) * 0.5 - f32(r.cost[i]) * 0.05
            if score > best_score { best_score, best = score, Action{unit = ui, to = p, target = ti} }
        }
    }
    u.pos = saved
    if best.target >= 0 { return best }
    // advance: walking distance from each enemy (nobody blocks), nearest one
    dist := make([]i32, n, context.temp_allocator)
    for &d in dist { d = 1 << 30 }
    for &t in s.units {
        if !t.alive || t.team == u.team { continue }
        f := ve.tactics_distance_field(&s.tmap, t.pos, nil, context.temp_allocator)
        for i in 0 ..< n { if f.cost[i] >= 0 && f.cost[i] < dist[i] { dist[i] = f.cost[i] } }
    }
    best_score = 1e9
    for i in 0 ..< n {
        if !r.can_stop[i] { continue }
        p := ve.tactics_tile(&s.tmap, i)
        // stop a ranged unit at its range, melee units close in
        want := f32(c.max_r)
        score := abs(f32(dist[i]) - want) * 2 - f32(terrain_def(tile_char(p))) * 0.3
        if score < best_score { best_score, best.to = score, p }
    }
    return best
}

// ---------------------------------------------------------------------------
// Save / load and checks
// ---------------------------------------------------------------------------

SAVE_MAGIC :: u32(0x43415454) // "TTAC"
SAVE_VERSION :: u32(1)

sim_save :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    ve.ser_write_u32(w, u32(len(s.units)))
    for &u in s.units {
        ve.ser_write_u8(w, u8(u.class)); ve.ser_write_u8(w, u.team)
        ve.ser_write_i32(w, i32(u.pos.x)); ve.ser_write_i32(w, i32(u.pos.y))
        ve.ser_write_i32(w, i32(u.hp)); ve.ser_write_bool(w, u.alive)
    }
    ve.ser_write_i32(w, i32(s.turn.team)); ve.ser_write_i32(w, i32(s.turn.round))
    for a in s.turn.acted { ve.ser_write_bool(w, a) }
    ve.ser_write_i32(w, i32(s.winner)); ve.ser_write_i32(w, i32(s.actions))
}

sim_load :: proc(s: ^Sim, data: []u8) -> bool {
    r := ve.ser_reader(data)
    if int(ve.ser_read_u32(&r)) != len(s.units) { return false }
    for &o in s.tmap.occupant { o = ve.TACTICS_NONE }
    for &u, i in s.units {
        u.class = Class(ve.ser_read_u8(&r)); u.team = ve.ser_read_u8(&r)
        u.pos.x = int(ve.ser_read_i32(&r)); u.pos.y = int(ve.ser_read_i32(&r))
        u.hp = int(ve.ser_read_i32(&r)); u.alive = ve.ser_read_bool(&r)
        s.team[i], s.alive[i] = u.team, u.alive
        if u.alive { s.tmap.occupant[u.pos.y * MAP_W + u.pos.x] = i }
    }
    s.turn.team = int(ve.ser_read_i32(&r)); s.turn.round = int(ve.ser_read_i32(&r))
    for &a in s.turn.acted { a = ve.ser_read_bool(&r) }
    s.winner = int(ve.ser_read_i32(&r)); s.actions = int(ve.ser_read_i32(&r))
    return !r.err
}

sim_hash :: proc(s: ^Sim) -> u64 {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_save(s, &w)
    return ve.ser_hash(w.buf[:])
}

sim_check :: proc(s: ^Sim) -> (bool, string) {
    seen := make([]bool, MAP_W * MAP_H, context.temp_allocator)
    for &u, i in s.units {
        if !u.alive { continue }
        ti := u.pos.y * MAP_W + u.pos.x
        if s.tmap.cost[ti] == 0 { return false, "unit on impassable ground" }
        if seen[ti] { return false, "two units on one tile" }
        seen[ti] = true
        if s.tmap.occupant[ti] != i { return false, "occupancy out of sync" }
    }
    for o, ti in s.tmap.occupant { if o != ve.TACTICS_NONE && !seen[ti] { return false, "stale occupant" } }
    return true, ""
}

// One AI action for whoever's turn it is (headless and the red phase).
sim_ai_step :: proc(s: ^Sim) -> bool {
    ui := ve.tactics_turn_next_unit(&s.turn, s.team[:], s.alive[:])
    if ui < 0 { ve.tactics_turn_end_phase(&s.turn, s.team[:], s.alive[:]); return true }
    return sim_act(s, ai_action(s, ui))
}
