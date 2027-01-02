package voidengine

// Squad tactics with cover (turn-based cover shooters on a grid, any setting):
//
//   Squad_Map        a Tactics_Map (costs, opaque, occupants) plus elevation
//                    per tile and the cover object standing on a tile (half
//                    or full height, with hit points)
//   squad_cover      the cover a tile gives against a shooter: the best
//                    object on the sides that face the shooter; flanked when
//                    the tile has cover but none of it faces the shooter
//   squad_line_of_fire  line from the shooter (or a peek tile beside it, so a
//                    unit can lean out of full cover) to the target across
//                    no opaque tile, within sight
//   squad_hit_chance aim - defence - cover + elevation + range (close bonus,
//                    long-range falloff), crit chance up when flanked; every
//                    term is kept for the HUD
//   action points    two per turn: a move within `mobility` costs one, a dash
//                    up to twice that costs both; shooting needs one and ends
//                    the unit's turn; overwatch spends what is left
//   overwatch        armed units take one reaction shot (aim penalty, no
//                    cover for a moving target) at the first enemy that steps
//                    into their line of fire; the mover stops if it dies
//   destructible cover  cover objects have hit points: misses at a unit in
//                    cover chip the object in front of it, shots the geometry
//                    stops land in it, blasts (grenades, charges) hit every
//                    unit in their radius whatever its cover and blow the
//                    cover there away; a broken object leaves an open tile
//   Squad_Battle     units, team phases (Tactics_Turn), seeded rolls, event
//                    log, an AI that weighs cover, flanks, elevation and hit
//                    chances, hash and save / load
//
// fire_check: an optional hook to confirm a grid line of fire against real
// geometry (r3d_hitscan against the level, as the 3D sample does): units only
// see and target along lines it leaves open; should a hit still meet
// geometry, the shot strikes the cover in between.
// Deterministic: ties break on unit and tile index order.

import "core:math"
import "core:slice"

Squad_Cover :: enum u8 { None, Half, Full }

Squad_Map :: struct {
    grid:     Tactics_Map,
    height:   []i8,          // elevation level per tile (0 = ground)
    obstacle: []Squad_Cover, // cover object on the tile (impassable while it stands)
    obstacle_hp: []i32,      // its hit points (0 = indestructible)
    floor_cost: []u8,        // move cost of the tile when no object stands on it
}

squad_map_make :: proc(w, h: int, allocator := context.allocator) -> Squad_Map {
    m := Squad_Map{grid = tactics_map_make(w, h, allocator), height = make([]i8, w * h, allocator), obstacle = make([]Squad_Cover, w * h, allocator), obstacle_hp = make([]i32, w * h, allocator), floor_cost = make([]u8, w * h, allocator)}
    slice.fill(m.floor_cost, 1)
    return m
}

squad_map_destroy :: proc(m: ^Squad_Map) {
    tactics_map_destroy(&m.grid)
    delete(m.height); delete(m.obstacle); delete(m.obstacle_hp); delete(m.floor_cost)
    m^ = {}
}

// Elevation and move cost of a tile's floor (a terrace that takes climbing:
// height 1, cost 2); kept when cover on it breaks.
squad_map_set_floor :: proc(m: ^Squad_Map, p: [2]int, height: i8, cost: u8) {
    i := tactics_index(&m.grid, p)
    m.height[i] = height
    m.floor_cost[i] = cost
    if m.obstacle[i] == .None { m.grid.cost[i] = cost }
}

// Put a cover object on a tile: impassable; a full one also blocks sight.
squad_map_set_obstacle :: proc(m: ^Squad_Map, p: [2]int, c: Squad_Cover, hp: i32 = 0) {
    i := tactics_index(&m.grid, p)
    m.obstacle[i] = c
    m.obstacle_hp[i] = c == .None ? 0 : hp
    m.grid.cost[i] = c == .None ? m.floor_cost[i] : 0
    m.grid.opaque[i] = c == .Full
}

squad_obstacle_at :: proc "contextless" (m: ^Squad_Map, p: [2]int) -> Squad_Cover {
    if !tactics_in_map(&m.grid, p) { return .None }
    return m.obstacle[tactics_index(&m.grid, p)]
}

// Best cover around a tile on any side (what the tile offers at all).
squad_tile_cover :: proc "contextless" (m: ^Squad_Map, p: [2]int) -> Squad_Cover {
    best := Squad_Cover.None
    for d in TACTICS_DIRS { best = max(best, squad_obstacle_at(m, p + d)) }
    return best
}

// Cover of a unit at `at` against a shooter at `from`: the best object on the
// sides facing the shooter (a side faces it when the shooter lies beyond that
// side's line). flanked: the tile has cover, none of it facing the shooter.
squad_cover :: proc "contextless" (m: ^Squad_Map, at, from: [2]int) -> (c: Squad_Cover, flanked: bool) {
    dx, dy := from.x - at.x, from.y - at.y
    for d in TACTICS_DIRS {
        facing := (d.x != 0 && dx * d.x > 0) || (d.y != 0 && dy * d.y > 0)
        if facing { c = max(c, squad_obstacle_at(m, at + d)) }
    }
    flanked = c == .None && squad_tile_cover(m, at) != .None
    return
}

squad_dist :: proc "contextless" (a, b: [2]int) -> f32 {
    dx, dy := f32(a.x - b.x), f32(a.y - b.y)
    return math.sqrt(dx * dx + dy * dy)
}

// Line of fire within `sight` tiles: straight, or from a free tile beside the
// shooter (leaning out of cover). Returns the tile the shot leaves from.
squad_line_of_fire :: proc "contextless" (m: ^Squad_Map, from, to: [2]int, sight: f32) -> (origin: [2]int, ok: bool) {
    if squad_dist(from, to) > sight { return from, false }
    if tactics_line_clear(&m.grid, from, to) { return from, true }
    for d in TACTICS_DIRS {
        q := from + d
        if !tactics_in_map(&m.grid, q) { continue }
        qi := tactics_index(&m.grid, q)
        if m.grid.cost[qi] == 0 || m.obstacle[qi] != .None { continue }
        if squad_dist(q, to) <= sight && tactics_line_clear(&m.grid, q, to) { return q, true }
    }
    return from, false
}

Squad_Hit_Rules :: struct {
    half_cover, full_cover: int, // aim lost to the target's cover
    height_bonus:  int,          // shooter above the target (below: half of it lost)
    close_range:   int,          // tiles: + close_bonus per tile closer than this
    close_bonus:   int,
    long_range:    int,          // tiles: - far_penalty per tile beyond this
    far_penalty:   int,
    flank_crit:    int,          // crit chance added against a flanked (or open) target
    base_crit:     int,
    reaction_penalty: int,       // overwatch shots
    sight:         f32,          // tiles
    blast_radius:  f32,          // tiles (Euclidean) a blast reaches
    blast_range:   f32,          // tiles it can be thrown
    blast_damage:  [2]int,       // to units, ignoring cover
    blast_cover:   int,          // to each cover object in the radius
    min_chance, max_chance: int,
}

SQUAD_HIT_DEFAULTS :: Squad_Hit_Rules{
    half_cover = 20, full_cover = 40, height_bonus = 20, close_range = 4, close_bonus = 5,
    long_range = 10, far_penalty = 4, flank_crit = 40, base_crit = 5, reaction_penalty = 15,
    sight = 14, min_chance = 1, max_chance = 100,
    blast_radius = 1.5, blast_range = 9, blast_damage = {3, 4}, blast_cover = 40,
}

Squad_Hit :: struct {
    chance, crit:  int,
    aim, defense:  int, // the terms, for the HUD
    cover_mod, height_mod, range_mod, reaction_mod: int,
    cover:         Squad_Cover,
    flanked:       bool,
    distance:      f32,
}

// Hit and crit chance (percent) of a shot from `from` at `to`. moving: a
// reaction shot at a unit on the move (no cover counts, reaction penalty).
squad_hit_chance :: proc "contextless" (m: ^Squad_Map, rules: Squad_Hit_Rules, aim, defense: int, from, to: [2]int, moving := false) -> (h: Squad_Hit) {
    h.aim, h.defense = aim, defense
    h.distance = squad_dist(from, to)
    if !moving {
        h.cover, h.flanked = squad_cover(m, to, from)
        h.cover_mod = h.cover == .Full ? -rules.full_cover : h.cover == .Half ? -rules.half_cover : 0
    } else {
        h.reaction_mod = -rules.reaction_penalty
    }
    hf := m.height[tactics_index(&m.grid, from)]
    ht := m.height[tactics_index(&m.grid, to)]
    if hf > ht { h.height_mod = rules.height_bonus } else if hf < ht { h.height_mod = -rules.height_bonus / 2 }
    d := int(h.distance + 0.5)
    if d < rules.close_range { h.range_mod = (rules.close_range - d) * rules.close_bonus }
    if d > rules.long_range { h.range_mod = -(d - rules.long_range) * rules.far_penalty }
    c := aim - defense + h.cover_mod + h.height_mod + h.range_mod + h.reaction_mod
    h.chance = max(rules.min_chance, min(rules.max_chance, c))
    h.crit = rules.base_crit
    if !moving && h.cover == .None { h.crit += rules.flank_crit }
    h.crit = max(0, min(100, h.crit))
    return
}

// ---------------------------------------------------------------------------
// Action points
// ---------------------------------------------------------------------------

SQUAD_AP :: 2

// AP a move of `cost` (tactics_reach cost) takes: 0 for staying, 1 within
// mobility, 2 within twice that (a dash), -1 beyond.
squad_move_ap :: proc "contextless" (cost, mobility: int) -> int {
    if cost <= 0 { return 0 }
    if cost <= mobility { return 1 }
    if cost <= 2 * mobility { return 2 }
    return -1
}

// ---------------------------------------------------------------------------
// Battle
// ---------------------------------------------------------------------------

Squad_Unit :: struct {
    name:       string,
    team:       u8,
    tile:       [2]int,
    hp, hp_max: int,
    aim, defense: int,
    mobility:   int, // move cost per AP
    damage:     [2]int, // min, max
    ap:         int,
    blasts:     int, // grenades / charges left
    overwatch:  bool,
    alive:      bool,
}

Squad_Event_Kind :: enum u8 { Turn, Move, Shot, Reaction, Overwatch, Cover_Hit, Cover_Broken, Kill, End_Turn, Blast }

Squad_Event :: struct {
    kind:     Squad_Event_Kind,
    unit:     int,
    target:   int,      // unit (shots), -1 otherwise
    tile, to: [2]int,   // move from / to, shot origin / target tile, cover tile
    chance, roll, damage: int,
    hit, crit: bool,
}

Squad_Fire_Check :: proc(user: rawptr, b: ^Squad_Battle, origin, to: [2]int) -> (blocked_at: [2]int, clear: bool)

Squad_Battle :: struct {
    m:      Squad_Map,
    units:  [dynamic]Squad_Unit,
    turn:   Tactics_Turn,
    rng:    Rng,
    rules:  Squad_Hit_Rules,
    events: [dynamic]Squad_Event,
    fire_check: Squad_Fire_Check, // optional geometry confirmation of a line of fire
    fire_user:  rawptr,
    shots, hits, crits, reactions, cover_hits, blasts: int,
    // AP each unit of the side that opens the battle gets in its first phase,
    // so the first volley cannot decide an AI-vs-AI battle (0: SQUAD_AP, as
    // before). The opening is the first phase in which a unit spends AP; a
    // phase ended untouched (a skipped opener) does not use it up.
    opening_ap: int,
    opened:     bool, // the opening phase is over (saved only when opening_ap > 0)
    phase_ap:   int,  // AP given at the start of the current phase
}

squad_battle_init :: proc(b: ^Squad_Battle, w, h: int, seed: u64) {
    b.m = squad_map_make(w, h)
    b.rng = rng_make(seed)
    b.rules = SQUAD_HIT_DEFAULTS
}

squad_battle_destroy :: proc(b: ^Squad_Battle) {
    squad_map_destroy(&b.m)
    delete(b.units); delete(b.events)
    tactics_turn_destroy(&b.turn)
    b^ = {}
}

squad_add_unit :: proc(b: ^Squad_Battle, u: Squad_Unit) -> int {
    v := u
    v.alive = true
    if v.hp_max == 0 { v.hp_max = v.hp }
    append(&b.units, v)
    i := len(b.units) - 1
    b.m.grid.occupant[tactics_index(&b.m.grid, v.tile)] = i
    return i
}

squad_teams :: proc(b: ^Squad_Battle, allocator := context.temp_allocator) -> (team: []u8, alive: []bool) {
    team = make([]u8, len(b.units), allocator)
    alive = make([]bool, len(b.units), allocator)
    for u, i in b.units { team[i], alive[i] = u.team, u.alive }
    return
}

// Start the battle: team 0 moves first.
squad_battle_start :: proc(b: ^Squad_Battle, teams: int) {
    tactics_turn_begin(&b.turn, teams, len(b.units))
    squad_begin_phase(b)
}

// A team's phase begins: its units get their AP back and stand down from overwatch.
squad_begin_phase :: proc(b: ^Squad_Battle) {
    b.phase_ap = SQUAD_AP
    if b.opening_ap > 0 && !b.opened { b.phase_ap = min(b.opening_ap, SQUAD_AP) }
    for &u in b.units {
        if int(u.team) == b.turn.team && u.alive { u.ap = b.phase_ap; u.overwatch = false }
    }
    append(&b.events, Squad_Event{kind = .Turn, unit = b.turn.team, target = b.turn.round})
}

squad_end_phase :: proc(b: ^Squad_Battle) {
    team, alive := squad_teams(b)
    if !b.opened {
        for u in b.units { if int(u.team) == b.turn.team && u.alive && u.ap < b.phase_ap { b.opened = true } }
    }
    for &u in b.units { if int(u.team) == b.turn.team { u.ap = 0 } }
    tactics_turn_end_phase(&b.turn, team, alive)
    squad_begin_phase(b)
}

// The winning team, or -1 while two or more teams stand.
squad_winner :: proc(b: ^Squad_Battle) -> int {
    w := -1
    for u in b.units {
        if !u.alive { continue }
        if w == -1 { w = int(u.team) } else if w != int(u.team) { return -1 }
    }
    return w
}

// Tiles the unit can reach with its AP left (cost <= mobility * ap).
squad_reach :: proc(b: ^Squad_Battle, unit: int, allocator := context.allocator) -> Tactics_Reach {
    u := &b.units[unit]
    team, _ := squad_teams(b)
    return tactics_reach(&b.m.grid, u.tile, u.mobility * u.ap, team, allocator)
}

// A line of fire on the grid that the geometry also leaves open (fire_check,
// when set): what units can see and target, overwatch included.
squad_visible :: proc(b: ^Squad_Battle, from: [2]int, to: [2]int) -> bool {
    origin, ok := squad_line_of_fire(&b.m, from, to, b.rules.sight)
    if ok && b.fire_check != nil {
        _, clear := b.fire_check(b.fire_user, b, origin, to)
        return clear
    }
    return ok
}

// Damage a cover object; true when it breaks (the tile opens up).
squad_cover_damage :: proc(b: ^Squad_Battle, p: [2]int, dmg: int) -> bool {
    if !tactics_in_map(&b.m.grid, p) { return false }
    i := tactics_index(&b.m.grid, p)
    if b.m.obstacle[i] == .None || b.m.obstacle_hp[i] <= 0 { return false }
    b.m.obstacle_hp[i] -= i32(dmg)
    if b.m.obstacle_hp[i] > 0 { return false }
    squad_map_set_obstacle(&b.m, p, .None)
    append(&b.events, Squad_Event{kind = .Cover_Broken, unit = -1, target = -1, tile = p})
    return true
}

// The object between a target and a shooter that takes a stray shot: the
// best facing cover beside the target.
squad_cover_tile_toward :: proc "contextless" (m: ^Squad_Map, at, from: [2]int) -> (p: [2]int, ok: bool) {
    dx, dy := from.x - at.x, from.y - at.y
    best := Squad_Cover.None
    for d in TACTICS_DIRS {
        facing := (d.x != 0 && dx * d.x > 0) || (d.y != 0 && dy * d.y > 0)
        c := squad_obstacle_at(m, at + d)
        if facing && c > best { best, p, ok = c, at + d, true }
    }
    return
}

@(private = "file")
squad_fire :: proc(b: ^Squad_Battle, unit, target: int, reaction: bool) {
    u := &b.units[unit]
    t := &b.units[target]
    origin, _ := squad_line_of_fire(&b.m, u.tile, t.tile, b.rules.sight)
    h := squad_hit_chance(&b.m, b.rules, u.aim, t.defense, origin, t.tile, reaction)
    ev := Squad_Event{kind = reaction ? .Reaction : .Shot, unit = unit, target = target, tile = origin, to = t.tile, chance = h.chance}
    ev.roll = rng_range_i(&b.rng, 0, 99)
    ev.hit = ev.roll < h.chance
    dmg := rng_range_i(&b.rng, u.damage[0], u.damage[1])
    crit_roll := rng_range_i(&b.rng, 0, 99)
    b.shots += 1
    if reaction { b.reactions += 1 }
    if ev.hit && b.fire_check != nil {
        if at, clear := b.fire_check(b.fire_user, b, origin, t.tile); !clear {
            ev.hit = false // the geometry stops it: the shot lands in the cover
            append(&b.events, ev)
            b.cover_hits += 1
            append(&b.events, Squad_Event{kind = .Cover_Hit, unit = unit, target = -1, tile = at, damage = dmg})
            squad_cover_damage(b, at, dmg)
            return
        }
    }
    if ev.hit {
        ev.crit = crit_roll < h.crit
        ev.damage = ev.crit ? dmg + (dmg + 1) / 2 : dmg
        b.hits += 1
        if ev.crit { b.crits += 1 }
        append(&b.events, ev)
        squad_damage_unit(b, unit, target, ev.damage)
        return
    }
    append(&b.events, ev)
    // a miss at a target in cover chips that cover
    if h.cover != .None {
        if at, ok := squad_cover_tile_toward(&b.m, t.tile, origin); ok {
            b.cover_hits += 1
            append(&b.events, Squad_Event{kind = .Cover_Hit, unit = unit, target = -1, tile = at, damage = dmg})
            squad_cover_damage(b, at, dmg)
        }
    }
}

// Take hp off a unit; at 0 it is down and leaves its tile.
squad_damage_unit :: proc(b: ^Squad_Battle, by, target, dmg: int) {
    t := &b.units[target]
    if !t.alive { return }
    t.hp -= dmg
    if t.hp <= 0 {
        t.hp, t.alive, t.overwatch, t.ap = 0, false, false, 0
        b.m.grid.occupant[tactics_index(&b.m.grid, t.tile)] = TACTICS_NONE
        append(&b.events, Squad_Event{kind = .Kill, unit = by, target = target, tile = t.tile})
    }
}

// Can `unit` throw a blast at tile `at`: one left, AP, its phase, within
// range and a line (over half cover) to the tile.
squad_can_blast :: proc(b: ^Squad_Battle, unit: int, at: [2]int) -> bool {
    u := b.units[unit]
    if !u.alive || u.blasts <= 0 || u.ap <= 0 || int(u.team) != b.turn.team || !tactics_in_map(&b.m.grid, at) { return false }
    _, ok := squad_line_of_fire(&b.m, u.tile, at, b.rules.blast_range)
    return ok
}

// Throw a blast (needs one AP, ends the unit's turn): every unit within the
// radius takes blast damage whatever its cover, every cover object within it
// takes blast_cover damage (most break). Returns false when not allowed.
squad_action_blast :: proc(b: ^Squad_Battle, unit: int, at: [2]int) -> bool {
    if !squad_can_blast(b, unit, at) { return false }
    u := &b.units[unit]
    u.blasts -= 1
    u.ap = 0
    b.blasts += 1
    dmg := rng_range_i(&b.rng, b.rules.blast_damage[0], b.rules.blast_damage[1])
    append(&b.events, Squad_Event{kind = .Blast, unit = unit, target = -1, tile = u.tile, to = at, damage = dmg})
    r := int(math.ceil(b.rules.blast_radius))
    for dy in -r ..= r {
        for dx in -r ..= r {
            p := at + {dx, dy}
            if !tactics_in_map(&b.m.grid, p) || squad_dist(p, at) > b.rules.blast_radius { continue }
            squad_cover_damage(b, p, b.rules.blast_cover)
        }
    }
    for t, ti in b.units {
        if t.alive && squad_dist(t.tile, at) <= b.rules.blast_radius { squad_damage_unit(b, unit, ti, dmg) }
    }
    return true
}

// What a blast at `at` is worth to `unit`'s side: expected damage to enemies
// (kills count extra), cover it strips from them, minus harm to friends.
squad_ai_blast_value :: proc(b: ^Squad_Battle, unit: int, at: [2]int) -> int {
    u := b.units[unit]
    avg := (b.rules.blast_damage[0] + b.rules.blast_damage[1]) / 2
    v := 0
    for t in b.units {
        if !t.alive || squad_dist(t.tile, at) > b.rules.blast_radius { continue }
        if t.team == u.team { v -= 30; continue }
        v += avg * 3 + (t.hp <= b.rules.blast_damage[0] ? 12 : 0)
        if squad_tile_cover(&b.m, t.tile) != .None { v += 4 }
    }
    return v
}

// Move along the cheapest path; armed enemies take reaction shots at the
// first step into their line of fire. Returns false when the move is not
// legal (out of reach, not the unit's phase). The mover may die on the way.
squad_action_move :: proc(b: ^Squad_Battle, unit: int, goal: [2]int) -> bool {
    u := &b.units[unit]
    if !u.alive || int(u.team) != b.turn.team || u.ap <= 0 || goal == u.tile { return false }
    r := squad_reach(b, unit, context.temp_allocator)
    gi := tactics_index(&b.m.grid, goal)
    if !tactics_in_map(&b.m.grid, goal) || !r.can_stop[gi] { return false }
    ap := squad_move_ap(int(r.cost[gi]), u.mobility)
    if ap < 0 || ap > u.ap { return false }
    path := tactics_path(&b.m.grid, &r, goal, context.temp_allocator)
    start := u.tile
    u.ap -= ap
    b.m.grid.occupant[tactics_index(&b.m.grid, start)] = TACTICS_NONE
    // walk; allies may be passed but a unit only ever stands on a free tile
    stop := len(path) - 1
    for k in 1 ..< len(path) {
        u.tile = path[k]
        free := b.m.grid.occupant[tactics_index(&b.m.grid, u.tile)] == TACTICS_NONE
        for &w, wi in b.units {
            if !w.alive || !w.overwatch || w.team == u.team || !free { continue }
            if !squad_visible(b, w.tile, u.tile) { continue }
            w.overwatch = false
            squad_fire(b, wi, unit, true)
            if !u.alive { break }
        }
        if !u.alive || (free && k < len(path) - 1 && squad_stopped(b, unit)) { stop = k; break }
    }
    if u.alive {
        u.tile = path[stop]
        b.m.grid.occupant[tactics_index(&b.m.grid, u.tile)] = unit
    }
    append(&b.events, Squad_Event{kind = .Move, unit = unit, target = -1, tile = start, to = path[stop]})
    return true
}

// A move ends early when its unit can no longer go on (kept for rules a game
// adds: suppression, traps); the base rules never stop a living mover.
squad_stopped :: proc(b: ^Squad_Battle, unit: int) -> bool { return false }

squad_can_shoot :: proc(b: ^Squad_Battle, unit, target: int) -> bool {
    u, t := b.units[unit], b.units[target]
    if !u.alive || !t.alive || u.team == t.team || u.ap <= 0 || int(u.team) != b.turn.team { return false }
    return squad_visible(b, u.tile, t.tile)
}

// Shoot (needs one AP, ends the unit's turn).
squad_action_shoot :: proc(b: ^Squad_Battle, unit, target: int) -> bool {
    if !squad_can_shoot(b, unit, target) { return false }
    squad_fire(b, unit, target, false)
    b.units[unit].ap = 0
    return true
}

// Overwatch: spend the AP left on one reaction shot during the enemy phase.
squad_action_overwatch :: proc(b: ^Squad_Battle, unit: int) -> bool {
    u := &b.units[unit]
    if !u.alive || u.ap <= 0 || int(u.team) != b.turn.team { return false }
    u.ap = 0
    u.overwatch = true
    append(&b.events, Squad_Event{kind = .Overwatch, unit = unit, target = -1, tile = u.tile})
    return true
}

// ---------------------------------------------------------------------------
// AI
// ---------------------------------------------------------------------------

// How good a tile is for `unit` against the living enemies: cover facing each
// one it can see, not being flanked, flanking them, high ground, and the best
// shot it would have from there.
squad_ai_tile_score :: proc(b: ^Squad_Battle, unit: int, p: [2]int) -> (score: int, best_target: int, best_chance: int) {
    u := b.units[unit]
    best_target = -1
    nearest := f32(1e9)
    for e, ei in b.units {
        if !e.alive || e.team == u.team { continue }
        nearest = min(nearest, squad_dist(p, e.tile))
        if !squad_visible(b, e.tile, p) { continue }
        c, flanked := squad_cover(&b.m, p, e.tile)
        switch c {
        case .Full: score += 40
        case .Half: score += 20
        case .None: score -= flanked ? 45 : 30
        }
        h := squad_hit_chance(&b.m, b.rules, u.aim, e.defense, p, e.tile)
        value := h.chance + (h.cover == .None ? 20 : 0) + (e.hp <= u.damage[0] ? 25 : 0)
        if value > best_chance { best_chance, best_target = value, ei }
    }
    score += best_chance / 2
    score += int(b.m.height[tactics_index(&b.m.grid, p)]) * 10
    // keep closing in while nobody is in sight
    if best_target < 0 { score -= int(nearest * 4) }
    return
}

SQUAD_AI_PATIENCE :: 10 // rounds before the AI starts taking poorer shots

// One AI action for `unit`; false when it has nothing left to do.
squad_ai_act :: proc(b: ^Squad_Battle, unit: int) -> bool {
    u := b.units[unit]
    if !u.alive || u.ap <= 0 { return false }
    // best shot from here
    shoot_t, shoot_v := -1, -1
    for e, ei in b.units {
        if !squad_can_shoot(b, unit, ei) { continue }
        h := squad_hit_chance(&b.m, b.rules, u.aim, e.defense, u.tile, e.tile)
        v := h.chance + (e.hp <= u.damage[1] ? 15 : 0)
        if v > shoot_v { shoot_v, shoot_t = v, ei }
    }
    if u.ap >= 2 || (shoot_t < 0) {
        // reposition: one AP (keeping one to shoot) or a dash when nothing is in sight
        r := squad_reach(b, unit, context.temp_allocator)
        here, _, _ := squad_ai_tile_score(b, unit, u.tile)
        best, best_tile := here + 5, u.tile // a small bias to stay put
        for c, i in r.cost {
            if c <= 0 || !r.can_stop[i] { continue }
            ap := squad_move_ap(int(c), u.mobility)
            if ap < 0 || ap > u.ap { continue }
            p := tactics_tile(&b.m.grid, i)
            s, t, _ := squad_ai_tile_score(b, unit, p)
            if ap == 2 && t >= 0 { s -= 25 } // a dash leaves no shot
            if s > best { best, best_tile = s, p }
        }
        if best_tile != u.tile && squad_action_move(b, unit, best_tile) { return true }
    }
    // a blast when it beats the shot: two enemies close together, or a kill
    if u.blasts > 0 {
        bt, bv := [2]int{}, 0
        for e in b.units {
            if !e.alive || e.team == u.team { continue }
            for dy in -1 ..= 1 {
                for dx in -1 ..= 1 {
                    p := e.tile + {dx, dy}
                    if !squad_can_blast(b, unit, p) { continue }
                    if v := squad_ai_blast_value(b, unit, p); v > bv { bv, bt = v, p }
                }
            }
        }
        if bv >= 20 && bv > shoot_v / 3 { return squad_action_blast(b, unit, bt) }
    }
    // a long standoff (both sides in cover, nobody shooting) lowers the bar
    // round by round after SQUAD_AI_PATIENCE, so a battle always ends
    bar := 35 - min(max((b.turn.round - SQUAD_AI_PATIENCE) * 3, 0), 25)
    if shoot_t >= 0 && shoot_v >= bar { return squad_action_shoot(b, unit, shoot_t) }
    return squad_action_overwatch(b, unit)
}

// Play the current team's phase with the AI and end it. Returns the number
// of actions taken.
squad_ai_phase :: proc(b: ^Squad_Battle) -> int {
    n := 0
    for i in 0 ..< len(b.units) {
        if int(b.units[i].team) != b.turn.team { continue }
        for guard := 0; guard < 4 && squad_winner(b) < 0 && squad_ai_act(b, i); guard += 1 { n += 1 }
    }
    if squad_winner(b) < 0 { squad_end_phase(b) }
    return n
}

// ---------------------------------------------------------------------------
// Hash, save, load
// ---------------------------------------------------------------------------

squad_battle_write :: proc(b: ^Squad_Battle, w: ^Ser_Writer) {
    for v in b.rng.s { ser_write_u64(w, v) }
    ser_write_uvar(w, u64(b.turn.team)); ser_write_uvar(w, u64(b.turn.round))
    for a in b.turn.acted { ser_write_bool(w, a) }
    ser_write_uvar(w, u64(len(b.units)))
    for u in b.units {
        ser_write_u8(w, u.team)
        ser_write_i32(w, i32(u.tile.x)); ser_write_i32(w, i32(u.tile.y))
        ser_write_i32(w, i32(u.hp)); ser_write_i32(w, i32(u.ap)); ser_write_i32(w, i32(u.blasts))
        ser_write_bool(w, u.overwatch); ser_write_bool(w, u.alive)
    }
    for c, i in b.m.obstacle { ser_write_u8(w, u8(c)); ser_write_i32(w, b.m.obstacle_hp[i]) }
    ser_write_uvar(w, u64(b.shots)); ser_write_uvar(w, u64(b.hits)); ser_write_uvar(w, u64(b.crits))
    ser_write_uvar(w, u64(b.reactions)); ser_write_uvar(w, u64(b.cover_hits)); ser_write_uvar(w, u64(b.blasts))
    if b.opening_ap > 0 { ser_write_bool(w, b.opened); ser_write_uvar(w, u64(b.phase_ap)) }
}

squad_battle_hash :: proc(b: ^Squad_Battle) -> u64 {
    w: Ser_Writer
    defer ser_writer_destroy(&w)
    squad_battle_write(b, &w)
    return ser_hash(w.buf[:])
}

// Load into a battle set up the same way (same map and roster); false on a
// mismatch or a damaged save, with b as it was. Events are not saved.
squad_battle_load :: proc(b: ^Squad_Battle, data: []u8) -> bool {
    r := ser_reader(data)
    count :: proc(r: ^Ser_Reader) -> int { return int(ser_read_uvar(r) & u64(max(int))) }
    // read and check everything first, then change the battle
    rng: Rng
    for &v in rng.s { v = ser_read_u64(&r) }
    team, round := count(&r), count(&r)
    acted := make([]bool, len(b.turn.acted), context.temp_allocator)
    for &a in acted { a = ser_read_bool(&r) }
    if count(&r) != len(b.units) || team >= max(b.turn.teams, 1) { return false }
    units := make([]Squad_Unit, len(b.units), context.temp_allocator)
    occupant := make([]int, len(b.m.grid.occupant), context.temp_allocator)
    slice.fill(occupant, TACTICS_NONE)
    for &u, i in units {
        u = b.units[i]
        u.team = ser_read_u8(&r)
        u.tile = {int(ser_read_i32(&r)), int(ser_read_i32(&r))}
        u.hp = int(ser_read_i32(&r)); u.ap = int(ser_read_i32(&r)); u.blasts = int(ser_read_i32(&r))
        u.overwatch = ser_read_bool(&r); u.alive = ser_read_bool(&r)
        if r.err { return false }
        if u.alive {
            if !tactics_in_map(&b.m.grid, u.tile) { return false }
            at := tactics_index(&b.m.grid, u.tile)
            if occupant[at] != TACTICS_NONE { return false } // two units on one tile
            occupant[at] = i
        }
    }
    obstacle := make([]Squad_Cover, len(b.m.obstacle), context.temp_allocator)
    obstacle_hp := make([]i32, len(b.m.obstacle), context.temp_allocator)
    for &o, i in obstacle {
        c := ser_read_u8(&r)
        if c > u8(max(Squad_Cover)) { return false }
        o = Squad_Cover(c)
        obstacle_hp[i] = ser_read_i32(&r)
    }
    stats: [6]int
    for &v in stats { v = count(&r) }
    opened, phase_ap := b.opened, b.phase_ap
    if b.opening_ap > 0 { opened = ser_read_bool(&r); phase_ap = count(&r) }
    if r.err { return false }

    b.rng = rng
    b.turn.team, b.turn.round = team, round
    copy(b.turn.acted[:], acted)
    copy(b.units[:], units)
    copy(b.m.grid.occupant[:], occupant)
    for c, i in obstacle {
        if c != b.m.obstacle[i] { squad_map_set_obstacle(&b.m, tactics_tile(&b.m.grid, i), c, obstacle_hp[i]) }
        b.m.obstacle_hp[i] = obstacle_hp[i]
    }
    b.shots, b.hits, b.crits, b.reactions, b.cover_hits, b.blasts = stats[0], stats[1], stats[2], stats[3], stats[4], stats[5]
    b.opened, b.phase_ap = opened, phase_ap
    return true
}
