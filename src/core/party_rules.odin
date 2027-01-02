package voidengine

// Party RPG rules (turn-based party games on a navmesh, any setting):
//
//   dice            "2d6+3" notation, rolls from a seeded Rng
//   d20 checks      modifier vs a difficulty, advantage / disadvantage (roll
//                   two, keep the higher / lower; one of each cancels),
//                   natural 20 / 1 flagged (attacks: always hit / miss)
//   initiative      everyone rolls d20 + bonus when a fight starts; turns go
//                   in that order (ties: higher bonus, then lower id), dead
//                   actors are skipped, latecomers join in order, rounds count
//   movement budget a navmesh path clipped to the metres an actor has left
//                   this turn (nav_path_clip, nav_mesh_path_budget)
//   party           members, selection (click / add / all), leader, and a
//                   walking formation behind the leader
//   pause and turns Encounter_Mode: real-time exploration (with a pause the
//                   player toggles) drops into turns when a hostile notices
//                   the party or the party attacks, and back to real time
//                   when no hostile is left standing and aware
//
// Deterministic from the Rng; no rendering.

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strconv"
import "core:strings"

// ---------------------------------------------------------------------------
// Dice
// ---------------------------------------------------------------------------

Dice :: struct { count, sides, bonus: int }

// "2d6+3", "d20", "1d8-1", "4" (a flat number). ok = false on anything else.
dice_parse :: proc(s: string) -> (d: Dice, ok: bool) {
    t := strings.trim_space(s)
    if len(t) == 0 { return }
    di := strings.index_byte(t, 'd')
    if di < 0 {
        v, vok := strconv.parse_int(t)
        return {bonus = v}, vok
    }
    d.count = 1
    if di > 0 { d.count = strconv.parse_int(t[:di]) or_return }
    rest := t[di + 1:]
    sign := strings.index_any(rest, "+-")
    side_s := sign < 0 ? rest : rest[:sign]
    d.sides = strconv.parse_int(side_s) or_return
    if sign >= 0 {
        b := strconv.parse_int(rest[sign + 1:]) or_return
        d.bonus = rest[sign] == '-' ? -b : b
    }
    ok = d.count >= 0 && d.count <= 100 && d.sides >= 1
    return
}

dice_roll :: proc "contextless" (r: ^Rng, d: Dice) -> int {
    total := d.bonus
    for _ in 0 ..< d.count { total += rng_range_i(r, 1, d.sides) }
    return total
}

dice_min :: proc "contextless" (d: Dice) -> int { return d.count + d.bonus }
dice_max :: proc "contextless" (d: Dice) -> int { return d.count * d.sides + d.bonus }

// ---------------------------------------------------------------------------
// d20 checks
// ---------------------------------------------------------------------------

Roll_Mode :: enum u8 { Normal, Advantage, Disadvantage }

// Any number of reasons for each: one of each cancels to a normal roll.
roll_mode_from :: proc "contextless" (advantages, disadvantages: int) -> Roll_Mode {
    if advantages > 0 && disadvantages == 0 { return .Advantage }
    if disadvantages > 0 && advantages == 0 { return .Disadvantage }
    return .Normal
}

D20_Check :: struct {
    rolls:    [2]int, // second only with advantage / disadvantage
    kept:     int,
    modifier: int,
    total:    int,
    dc:       int,
    mode:     Roll_Mode,
    success:  bool,
    natural_20, natural_1: bool,
}

// A skill check or saving throw: kept d20 + modifier >= dc.
d20_check :: proc "contextless" (r: ^Rng, modifier, dc: int, mode := Roll_Mode.Normal) -> (c: D20_Check) {
    c.rolls[0] = rng_range_i(r, 1, 20)
    c.kept = c.rolls[0]
    if mode != .Normal {
        c.rolls[1] = rng_range_i(r, 1, 20)
        c.kept = mode == .Advantage ? max(c.rolls[0], c.rolls[1]) : min(c.rolls[0], c.rolls[1])
    }
    c.modifier, c.dc, c.mode = modifier, dc, mode
    c.total = c.kept + modifier
    c.natural_20, c.natural_1 = c.kept == 20, c.kept == 1
    c.success = c.total >= dc
    return
}

// An attack roll against armour: a natural 20 always hits (a critical), a
// natural 1 always misses.
d20_attack :: proc "contextless" (r: ^Rng, bonus, armor: int, mode := Roll_Mode.Normal) -> D20_Check {
    c := d20_check(r, bonus, armor, mode)
    if c.natural_20 { c.success = true }
    if c.natural_1 { c.success = false }
    return c
}

// Chance (0..1) that d20 + modifier >= dc with this mode (for the HUD).
d20_chance :: proc "contextless" (modifier, dc: int, mode := Roll_Mode.Normal) -> f32 {
    need := dc - modifier // the d20 must show at least this
    p := f32(21 - min(max(need, 1), 21)) / 20
    switch mode {
    case .Normal:
    case .Advantage: p = 1 - (1 - p) * (1 - p)
    case .Disadvantage: p = p * p
    }
    return p
}

// The usual ability score modifier: (score - 10) / 2, rounded down.
ability_modifier :: proc "contextless" (score: int) -> int { return int(math.floor(f32(score - 10) / 2)) }

// ---------------------------------------------------------------------------
// Initiative
// ---------------------------------------------------------------------------

Initiative_Entry :: struct { actor, roll, bonus: int }

Initiative :: struct {
    order:   [dynamic]Initiative_Entry, // best first
    current: int, // index into order
    round:   int,
}

initiative_destroy :: proc(it: ^Initiative) { delete(it.order); it^ = {} }

@(private = "file")
initiative_less :: proc(a, b: Initiative_Entry) -> bool {
    if a.roll != b.roll { return a.roll > b.roll }
    if a.bonus != b.bonus { return a.bonus > b.bonus }
    return a.actor < b.actor
}

// Everyone in `actors` rolls d20 + bonus[i]; round 1 starts with the best.
initiative_roll :: proc(it: ^Initiative, r: ^Rng, actors: []int, bonus: []int) {
    clear(&it.order)
    for a, i in actors { append(&it.order, Initiative_Entry{actor = a, bonus = bonus[i], roll = rng_range_i(r, 1, 20) + bonus[i]}) }
    slice.sort_by(it.order[:], initiative_less)
    it.current, it.round = 0, 1
}

initiative_actor :: proc "contextless" (it: ^Initiative) -> int {
    if len(it.order) == 0 { return -1 }
    return it.order[it.current].actor
}

// Pass the turn to the next living actor (alive[actor]); wrapping starts a
// new round. Returns the actor whose turn it is, -1 when nobody is left.
initiative_next :: proc(it: ^Initiative, alive: []bool) -> int {
    n := len(it.order)
    for _ in 0 ..< n {
        it.current += 1
        if it.current >= n { it.current = 0; it.round += 1 }
        a := it.order[it.current].actor
        if a >= 0 && a < len(alive) && alive[a] { return a }
    }
    return -1
}

// An actor joins a running fight with a given total; it acts when the order
// reaches it (the current actor keeps its turn).
initiative_join :: proc(it: ^Initiative, actor, roll, bonus: int) {
    e := Initiative_Entry{actor = actor, roll = roll, bonus = bonus}
    at := len(it.order)
    for o, i in it.order { if initiative_less(e, o) { at = i; break } }
    inject_at(&it.order, at, e)
    if at <= it.current && len(it.order) > 1 { it.current += 1 }
}

// ---------------------------------------------------------------------------
// Movement budget
// ---------------------------------------------------------------------------

// The first `budget` metres of a path (end point interpolated on the last
// segment); used = metres of the clipped path.
nav_path_clip :: proc(path: [][3]f32, budget: f32, allocator := context.allocator) -> (out: [dynamic][3]f32, used: f32) {
    out = make([dynamic][3]f32, allocator)
    if len(path) == 0 { return }
    append(&out, path[0])
    left := max(budget, 0)
    for i in 1 ..< len(path) {
        seg := linalg.length(path[i] - path[i - 1])
        if seg <= left {
            append(&out, path[i])
            left -= seg
            used += seg
            continue
        }
        if left > 1e-4 {
            append(&out, path[i - 1] + (path[i] - path[i - 1]) * (left / seg))
            used += left
        }
        break
    }
    return
}

// Path on the navmesh toward `goal`, clipped to `budget` metres; reached =
// the whole way fits.
nav_mesh_path_budget :: proc(m: ^Nav_Mesh, start, goal: [3]f32, budget: f32, allocator := context.allocator) -> (path: [dynamic][3]f32, used: f32, reached, ok: bool) {
    full, found := nav_mesh_find_path(m, start, goal, context.temp_allocator)
    if !found { return nil, 0, false, false }
    total := nav_path_length(full[:])
    path, used = nav_path_clip(full[:], budget, allocator)
    return path, used, total <= budget + 1e-3, true
}

// ---------------------------------------------------------------------------
// Party
// ---------------------------------------------------------------------------

PARTY_MAX :: 8

Party :: struct {
    members:  [dynamic]int, // the game's actor ids
    selected: [PARTY_MAX]bool,
    leader:   int,          // index into members
}

party_destroy :: proc(p: ^Party) { delete(p.members); p^ = {} }

// Click a portrait: select only that member; additive (shift) toggles it.
party_select :: proc(p: ^Party, index: int, additive := false) {
    if index < 0 || index >= len(p.members) { return }
    if !additive {
        p.selected = {}
        p.selected[index] = true
        p.leader = index
        return
    }
    p.selected[index] = !p.selected[index]
    if p.selected[index] { p.leader = index }
}

party_select_all :: proc(p: ^Party) {
    for i in 0 ..< len(p.members) { p.selected[i] = true }
}

party_selected_count :: proc(p: ^Party) -> int {
    n := 0
    for i in 0 ..< len(p.members) { if p.selected[i] { n += 1 } }
    return n
}

// Walking slots for `n` followers behind a leader at `pos` facing `yaw`
// (radians, 0 = +Z): pairs side by side, `spacing` metres apart.
party_formation :: proc(pos: [3]f32, yaw: f32, n: int, spacing: f32 = 1.4, allocator := context.temp_allocator) -> [][3]f32 {
    out := make([][3]f32, n, allocator)
    fwd := [3]f32{math.sin(yaw), 0, math.cos(yaw)}
    right := [3]f32{fwd.z, 0, -fwd.x}
    for i in 0 ..< n {
        row := f32(i / 2 + 1)
        side := f32(i % 2 == 0 ? -0.5 : 0.5)
        out[i] = pos - fwd * row * spacing + right * side * spacing
    }
    return out
}

// ---------------------------------------------------------------------------
// Pause and turns
// ---------------------------------------------------------------------------

Encounter_Mode :: enum u8 { Explore, Paused, Turns }

Encounter :: struct {
    mode:    Encounter_Mode,
    fights:  int, // times turns started
    changed: bool, // the mode changed on the last update
}

// Player's pause key: only while exploring (turns are already paused).
encounter_toggle_pause :: proc "contextless" (e: ^Encounter) {
    switch e.mode {
    case .Explore: e.mode = .Paused
    case .Paused: e.mode = .Explore
    case .Turns:
    }
}

// Each frame (or after each turn): hostile_aware = a living hostile has
// noticed the party (perception) or the party attacked one; hostiles_left =
// living hostiles that are aware. Turns start at once on contact and end
// when the fight is over (checked at a turn boundary by the game).
encounter_update :: proc "contextless" (e: ^Encounter, hostile_aware: bool, hostiles_left: int) {
    old := e.mode
    switch e.mode {
    case .Explore, .Paused:
        if hostile_aware && hostiles_left > 0 { e.mode = .Turns; e.fights += 1 }
    case .Turns:
        if hostiles_left == 0 { e.mode = .Explore }
    }
    e.changed = e.mode != old
}

// Real time runs (movement, perception) only while exploring unpaused.
encounter_realtime :: proc "contextless" (e: ^Encounter) -> bool { return e.mode == .Explore }
