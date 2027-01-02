package tactics3d

// The battle: a seeded ruined yard on the engine's squad tactics layer
// (squad_tactics.odin: cover, flanks, hit chance, AP, overwatch, AI), with
// every hit confirmed against the yard's real geometry (r3d_hitscan, as the
// arena shooter does). No drawing here (render.odin).

import "core:fmt"
import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

GRID :: 16           // tiles per side
TILE :: f32(2)       // metres per tile
LEVEL_H :: f32(1.2)  // metres per elevation level
HALF_H :: f32(1.0)   // half cover height
FULL_H :: f32(2.6)   // full cover height
EYE :: f32(1.45)     // shot origin above the shooter's floor
CHEST :: f32(1.1)    // aim point above the target's floor
COVER_MASK :: u32(1 << 6)
TEAMS :: 2
TEAM_NAMES := [TEAMS]string{"Wardens", "Reavers"}

Sim :: struct {
    seed:    u64,
    b:       ve.Squad_Battle,
    world:   ve.R3D_Collision_World, // cover and platforms, rebuilt when cover breaks
    world_key: int,
    phases:  int,
    broken:  int,
    bad:     [dynamic]string, // broken invariants
    checked_events: int,
}

tile_center :: proc(s: ^Sim, p: [2]int) -> [3]f32 {
    h := f32(s.b.m.height[ve.tactics_index(&s.b.m.grid, p)]) * LEVEL_H
    return {(f32(p.x) + 0.5) * TILE, h, (f32(p.y) + 0.5) * TILE}
}

world_to_tile :: proc(p: [3]f32) -> [2]int { return {int(math.floor(p.x / TILE)), int(math.floor(p.z / TILE))} }

// The yard: two raised terraces, broken walls (full cover), low walls and
// crates (half cover, breakable), mirrored through the centre so neither
// side starts better. Seeded scatter of extra crates.
sim_init :: proc(s: ^Sim, seed: u64) {
    s^ = {}
    s.seed = seed
    b := &s.b
    ve.squad_battle_init(b, GRID, GRID, seed)
    b.fire_check = fire_check
    b.fire_user = s
    put :: proc(b: ^ve.Squad_Battle, p: [2]int, c: ve.Squad_Cover, hp: i32) {
        q := [2]int{GRID - 1 - p.x, GRID - 1 - p.y} // the mirror tile
        for t in ([2][2]int{p, q}) {
            if ve.tactics_in_map(&b.m.grid, t) && b.m.obstacle[ve.tactics_index(&b.m.grid, t)] == .None {
                ve.squad_map_set_obstacle(&b.m, t, c, hp)
            }
        }
    }
    // terraces (height 1, climbing costs 2)
    for y in 3 ..= 5 {
        for x in 5 ..= 7 {
            for t in ([2][2]int{{x, y}, {GRID - 1 - x, GRID - 1 - y}}) {
                ve.squad_map_set_floor(&b.m, t, 1, 2)
            }
        }
    }
    // broken walls and pillars (full, indestructible stone)
    for p in ([][2]int{{3, 7}, {3, 8}, {7, 7}, {8, 9}, {11, 2}, {12, 2}, {1, 12}}) { put(b, p, .Full, 0) }
    // low walls and crates (half, breakable)
    for p in ([][2]int{{2, 5}, {3, 5}, {5, 2}, {6, 2}, {9, 5}, {10, 6}, {5, 9}, {6, 10}, {13, 7}, {1, 9}, {8, 3}}) { put(b, p, .Half, 14) }
    rng := ve.rng_make(seed * 977 + 13)
    for _ in 0 ..< 5 {
        p := [2]int{ve.rng_range_i(&rng, 1, GRID - 2), ve.rng_range_i(&rng, 4, GRID - 5)}
        i := ve.tactics_index(&b.m.grid, p)
        if b.m.height[i] == 0 { put(b, p, .Half, 10) }
    }
    // Level tab pieces: a tile they fill cannot be entered, nor seen through at
    // eye height (rows 0 and 15 stay open for the squads)
    for y in 1 ..< GRID - 1 {
        for x in 0 ..< GRID {
            i := ve.tactics_index(&b.m.grid, {x, y})
            lo := [3]f32{f32(x) * TILE + 0.2, f32(b.m.height[i]) * LEVEL_H + 0.4, f32(y) * TILE + 0.2}
            hi := lo + {TILE - 0.4, 1.4, TILE - 0.4}
            if b.m.obstacle[i] != .None || !ve.scene_level_blocks(&studio_level, lo, hi) { continue }
            ve.squad_map_set_floor(&b.m, {x, y}, b.m.height[i], 0)
            b.m.grid.opaque[i] = ve.scene_level_blocks(&studio_level, lo + {0, EYE - 0.5, 0}, hi)
        }
    }
    // squads: four each, along their own edge (rows 0 and 15 stay clear)
    names := [TEAMS][4]string{{"Ines", "Bram", "Oda", "Kel"}, {"Vosk", "Hale", "Rusk", "Teo"}}
    for team in 0 ..< TEAMS {
        for k in 0 ..< 4 {
            x := 3 + k * 3
            p := team == 0 ? [2]int{x, 0} : [2]int{GRID - 1 - x, GRID - 1}
            aim := 66 + ve.rng_range_i(&rng, 0, 8)
            ve.squad_add_unit(b, {name = names[team][k], team = u8(team), tile = p, hp = 8 + ve.rng_range_i(&rng, 0, 2), aim = aim, defense = 0, mobility = 6, damage = {3, 5}, blasts = 1})
        }
    }
    world_rebuild(s)
    b.opening_ap = 1 // the opener moves or shoots, not both: no first-volley wins
    ve.squad_battle_start(b, TEAMS)
    if seed % 2 == 0 { ve.squad_end_phase(b) } // the Reavers open on even seeds
}

sim_destroy :: proc(s: ^Sim) {
    ve.squad_battle_destroy(&s.b)
    ve.r3d_world_destroy(&s.world)
    delete(s.bad)
}

Box :: struct { lo, hi: [3]f32, cover: ve.Squad_Cover, tile: [2]int }

// Every solid box of the yard: terrace blocks and standing cover.
level_boxes :: proc(s: ^Sim, out: ^[dynamic]Box) {
    m := &s.b.m
    for y in 0 ..< GRID {
        for x in 0 ..< GRID {
            i := ve.tactics_index(&m.grid, {x, y})
            base := f32(m.height[i]) * LEVEL_H
            lo := [3]f32{f32(x) * TILE, 0, f32(y) * TILE}
            hi := lo + {TILE, base, TILE}
            if m.height[i] > 0 { append(out, Box{lo = lo, hi = hi, cover = .None, tile = {x, y}}) }
            switch m.obstacle[i] {
            case .None:
            case .Half:
                append(out, Box{lo = lo + {0.15, base, 0.15}, hi = hi + {-0.15, HALF_H, -0.15} - {0, 0, 0}, cover = .Half, tile = {x, y}})
            case .Full:
                append(out, Box{lo = lo + {0.1, base, 0.1}, hi = {hi.x - 0.1, base + FULL_H, hi.z - 0.1}, cover = .Full, tile = {x, y}})
            }
        }
    }
}

world_rebuild :: proc(s: ^Sim) {
    ve.r3d_world_destroy(&s.world)
    s.world = {}
    boxes := make([dynamic]Box, context.temp_allocator)
    level_boxes(s, &boxes)
    tris := make([dynamic]ve.R3D_Tri)
    for bx in boxes { box_tris(&tris, bx.lo, bx.hi) }
    ve.r3d_world_add_mesh(&s.world, tris)
    ve.scene_level_collide(&studio_level, &s.world, COVER_MASK)
    s.world_key = obstacle_key(s)
}

obstacle_key :: proc(s: ^Sim) -> int {
    n := 0
    for c in s.b.m.obstacle { if c != .None { n += 1 } }
    return n
}

box_tris :: proc(tris: ^[dynamic]ve.R3D_Tri, l, h: [3]f32) {
    v := [8][3]f32{{l.x, l.y, l.z}, {h.x, l.y, l.z}, {h.x, l.y, h.z}, {l.x, l.y, h.z}, {l.x, h.y, l.z}, {h.x, h.y, l.z}, {h.x, h.y, h.z}, {l.x, h.y, h.z}}
    faces := [5][4]int{{4, 7, 6, 5}, {0, 1, 5, 4}, {1, 2, 6, 5}, {2, 3, 7, 6}, {3, 0, 4, 7}}
    for f in faces {
        append(tris, ve.r3d_tri_make(v[f[0]], v[f[1]], v[f[2]], COVER_MASK), ve.r3d_tri_make(v[f[0]], v[f[2]], v[f[3]], COVER_MASK))
    }
}

// The shot's real path: eye of the shooter (or the tile it leans out to) to
// the target's chest, against the yard's geometry.
shot_ray :: proc(s: ^Sim, origin, to: [2]int) -> (a, b: [3]f32) {
    return tile_center(s, origin) + {0, EYE, 0}, tile_center(s, to) + {0, CHEST, 0}
}

line_blocked :: proc(s: ^Sim, origin, to: [2]int) -> (at: [2]int, blocked: bool) {
    if s.world_key != obstacle_key(s) { world_rebuild(s) }
    a, b := shot_ray(s, origin, to)
    d := b - a
    dist := linalg.length(d)
    res := ve.r3d_hitscan(&s.world, a, d, dist - 0.4, COVER_MASK, nil)
    if !res.hit { return to, false }
    return world_to_tile(res.point - res.normal * 0.05), true
}

fire_check :: proc(user: rawptr, b: ^ve.Squad_Battle, origin, to: [2]int) -> ([2]int, bool) {
    s := cast(^Sim)user
    at, blocked := line_blocked(s, origin, to)
    return at, !blocked
}

// One AI phase for whichever team is up; then the invariants.
sim_phase :: proc(s: ^Sim) {
    ve.squad_ai_phase(&s.b)
    s.phases += 1
    check(s)
}

check :: proc(s: ^Sim) {
    b := &s.b
    bad :: proc(s: ^Sim, msg: string) { if len(s.bad) < 8 { append(&s.bad, msg) } }
    seen: [GRID * GRID]bool
    for u, i in b.units {
        if u.ap < 0 || u.ap > ve.SQUAD_AP { bad(s, fmt.aprintf("%s ap %d", u.name, u.ap)) }
        if u.hp > u.hp_max || u.hp < 0 { bad(s, fmt.aprintf("%s hp %d", u.name, u.hp)) }
        if !u.alive { continue }
        ti := ve.tactics_index(&b.m.grid, u.tile)
        if seen[ti] { bad(s, fmt.aprintf("two units on %v", u.tile)) }
        seen[ti] = true
        if b.m.obstacle[ti] != .None { bad(s, fmt.aprintf("%s stands in cover at %v", u.name, u.tile)) }
        if b.m.grid.occupant[ti] != i { bad(s, fmt.aprintf("occupant map lost %s", u.name)) }
    }
    // every hit since the last check went along a line the geometry leaves open
    for ; s.checked_events < len(b.events); s.checked_events += 1 {
        e := b.events[s.checked_events]
        if (e.kind == .Shot || e.kind == .Reaction) {
            if e.chance < 1 || e.chance > 100 { bad(s, fmt.aprintf("chance %d", e.chance)) }
            if e.hit {
                if _, blocked := line_blocked(s, e.tile, e.to); blocked { bad(s, fmt.aprintf("hit through cover %v -> %v", e.tile, e.to)) }
            }
        }
        if e.kind == .Cover_Broken { s.broken += 1 }
    }
}

// Play to the end (or `phases`); returns the winner (-1 = undecided).
sim_play :: proc(s: ^Sim, phases := 400) -> int {
    for s.phases < phases && ve.squad_winner(&s.b) < 0 { sim_phase(s) }
    return ve.squad_winner(&s.b)
}

sim_save :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    ve.ser_write_uvar(w, u64(s.phases))
    ve.squad_battle_write(&s.b, w)
}

// Load into a sim set up from the same seed.
sim_load :: proc(s: ^Sim, data: []u8) -> bool {
    r := ve.ser_reader(data)
    s.phases = int(ve.ser_read_uvar(&r))
    if r.err || !ve.squad_battle_load(&s.b, data[r.pos:]) { return false }
    s.checked_events = len(s.b.events)
    world_rebuild(s)
    return true
}
