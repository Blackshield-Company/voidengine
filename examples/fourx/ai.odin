package fourx

// The rivals' brain, also the player's autopilot (check.odin drives it
// through the bindings). Per city: settlers while there is room to expand,
// a garrison, then an army mix. Per unit: settlers walk to the best free
// site (yields around it, near home) and found; soldiers hold their city,
// attack what they see within reach, explore early, and march on the
// nearest rival city once the army is big enough. Deterministic: units and
// cities go in index order, ties break on hex order.

import ve "voidengine:core"

Intent_Kind :: enum u8 { None, Move, Found, Build, Skip }

Intent :: struct {
    kind:   Intent_Kind,
    unit:   int,
    city:   int,
    target: ve.Hex,
    build:  Unit_Kind,
}

// How keen a faction is: the player's autopilot musters earlier.
Ai_Style :: struct { army_to_march: int, march_turn: int, max_cities: int }

AI_STYLE := [FACTIONS]Ai_Style{
    {army_to_march = 4, march_turn = 18, max_cities = 6},
    {army_to_march = 5, march_turn = 28, max_cities = 4},
    {army_to_march = 5, march_turn = 32, max_cities = 4},
}

count_units :: proc(w: ^World, f: int, kind: Unit_Kind) -> int {
    n := 0
    for u in w.units { if u.alive && u.faction == f && u.kind == kind { n += 1 } }
    return n
}

count_cities :: proc(w: ^World, f: int) -> int {
    n := 0
    for c in w.cities { if c.faction == f { n += 1 } }
    return n
}

army :: proc(w: ^World, f: int) -> int {
    n := 0
    for u in w.units { if u.alive && u.faction == f && u.kind != .Settler { n += 1 } }
    return n
}

ai_city_build :: proc(w: ^World, f: int, ci: int) -> Unit_Kind {
    c := w.cities[ci]
    st := AI_STYLE[f]
    garrison := unit_at(w, c.pos)
    if garrison < 0 || w.units[garrison].faction != f { return .Warrior }
    if count_cities(w, f) + count_units(w, f, .Settler) < st.max_cities && count_units(w, f, .Settler) == 0 && c.pop >= 2 && w.turn < 50 { return .Settler }
    switch (w.turn + ci) % 3 {
    case 0: return .Knight
    case 1: return .Archer
    }
    return .Knight
}

// The best place to found a city for a settler of f: free, on reachable
// land, scored by the yields around it, a little less the farther it is.
ai_city_site :: proc(w: ^World, f: int, ui: int) -> (best: ve.Hex, ok: bool) {
    u := w.units[ui]
    g := unit_grid(w, ui, u.pos)
    dist := ve.hex_reach(&g, u.pos, 24, context.temp_allocator)
    best_s := -1 << 30
    for i in 0 ..< MAP_W * MAP_H {
        if dist[i] < 0 { continue }
        h := ve.hex_grid_hex(&w.grid, i)
        if !can_found(w, h) { continue }
        s := 0
        for nb in ve.hex_range(h, CITY_RADIUS, context.temp_allocator) {
            if !hex_in(w, nb) { continue }
            fo, pr, go := tile_yield(tile_at(w, nb)^)
            s += fo * 3 + pr * 2 + go
        }
        s -= int(dist[i]) * 3
        if s > best_s { best_s, best, ok = s, h, true }
    }
    return
}

// The nearest hex (by moves) that the faction has not explored, for scouting.
ai_frontier :: proc(w: ^World, f: int, ui: int) -> (h: ve.Hex, ok: bool) {
    u := w.units[ui]
    g := unit_grid(w, ui, u.pos)
    dist := ve.hex_reach(&g, u.pos, 30, context.temp_allocator)
    best := i32(1 << 30)
    for d, i in dist {
        if d <= 0 || w.explored[f][i] { continue }
        if d < best { best, h, ok = d, ve.hex_grid_hex(&w.grid, i), true }
    }
    // unexplored hexes are not walkable-known: aim at an explored hex next to one
    if !ok {
        for d, i in dist {
            if d <= 0 { continue }
            hh := ve.hex_grid_hex(&w.grid, i)
            for k in 0 ..< 6 {
                nb := ve.hex_neighbor(hh, k)
                if hex_in(w, nb) && !w.explored[f][hex_index(w, nb)] && d < best { best, h, ok = d, hh, true }
            }
        }
    }
    return
}

// What one unit should do now.
ai_unit_intent :: proc(w: ^World, f: int, ui: int) -> Intent {
    u := w.units[ui]
    s := UNIT_STATS[u.kind]
    st := AI_STYLE[f]
    if u.kind == .Settler {
        if can_found(w, u.pos) {
            // good enough where it stands?
            site, ok := ai_city_site(w, f, ui)
            if !ok || site == u.pos || ve.hex_distance(site, u.pos) > 4 && w.turn > 30 { return {kind = .Found, unit = ui} }
            return {kind = .Move, unit = ui, target = site}
        }
        if site, ok := ai_city_site(w, f, ui); ok { return {kind = .Move, unit = ui, target = site} }
        return {kind = .Skip, unit = ui}
    }
    // the first soldier in each city holds it
    if ci := city_at(w, u.pos); ci >= 0 {
        first := true
        for o, j in w.units { if j < ui && o.alive && o.pos == u.pos { first = false } }
        if first && count_cities(w, f) > 0 {
            // stay unless an enemy is next door
            for e in w.units {
                if e.alive && e.faction != f && ve.hex_distance(e.pos, u.pos) <= s.range && (s.range == 1 || ve.hex_line_clear(&w.grid, u.pos, e.pos)) {
                    return {kind = .Move, unit = ui, target = e.pos}
                }
            }
            return {kind = .Skip, unit = ui} // garrisons hold
        }
    }
    // the nearest visible enemy within reach
    best, best_d := -1, 7
    for e, j in w.units {
        if !e.alive || e.faction == f || !w.visible[f][hex_index(w, e.pos)] { continue }
        if d := ve.hex_distance(e.pos, u.pos); d < best_d { best, best_d = j, d }
    }
    if best >= 0 { return {kind = .Move, unit = ui, target = w.units[best].pos} }
    // march on the nearest rival city once the army is big enough
    if w.turn >= st.march_turn && field_army(w, f) >= st.army_to_march {
        cb, cd := -1, 1 << 30
        for c, ci in w.cities {
            if c.faction == f { continue }
            d := ve.hex_distance(c.pos, u.pos) - (c.capital_of == c.faction ? 6 : 0) // capitals end wars
            if d < cd { cb, cd = ci, d }
        }
        if cb >= 0 { return {kind = .Move, unit = ui, target = w.cities[cb].pos} }
    }
    // a garrison for a city that has none
    for c in w.cities {
        if c.faction != f { continue }
        if o := unit_at(w, c.pos); o < 0 { return {kind = .Move, unit = ui, target = c.pos} }
    }
    if u.has_goal && u.goal != u.pos { return {kind = .Move, unit = ui, target = u.goal} }
    if h, ok := ai_frontier(w, f, ui); ok { return {kind = .Move, unit = ui, target = h} }
    return {kind = .Skip, unit = ui}
}

// Carry out an intent directly (the rivals; the headless autopilot).
ai_apply :: proc(w: ^World, it: Intent) -> bool {
    switch it.kind {
    case .Move: return unit_go(w, it.unit, it.target)
    case .Found: return found_with(w, it.unit)
    case .Build:
        w.cities[it.city].build = it.build
        return true
    case .Skip, .None:
    }
    return false
}

ai_take_turn :: proc(w: ^World, f: int) {
    for ci in 0 ..< len(w.cities) {
        if w.cities[ci].faction != f { continue }
        w.cities[ci].build = ai_city_build(w, f, ci)
    }
    for ui := 0; ui < len(w.units); ui += 1 {
        if w.over { return }
        if !w.units[ui].alive || w.units[ui].faction != f { continue }
        // a unit may act twice (move, then attack or found where it arrived)
        for _ in 0 ..< 2 {
            if !w.units[ui].alive || w.units[ui].moves <= 0 { break }
            it := ai_unit_intent(w, f, ui)
            if !ai_apply(w, it) { break }
        }
    }
}

// Soldiers not standing in a city (the garrisons stay home).
field_army :: proc(w: ^World, f: int) -> int {
    n := 0
    for u in w.units { if u.alive && u.faction == f && u.kind != .Settler && city_at(w, u.pos) < 0 { n += 1 } }
    return n
}
