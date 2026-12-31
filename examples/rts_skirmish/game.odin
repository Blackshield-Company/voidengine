package rts_skirmish

// Simulation: two teams fight over a seeded map with rock fields and a river
// crossed by two bridges. Each HQ trains soldiers (melee) and archers
// (ranged). AI units move along a per-team flow field (pathfind.odin: one
// field serves the whole team) toward a carrot a few metres ahead, local
// avoidance keeps them from overlapping (crowd.odin), and each team has its
// own fog of war (grid_fov.odin): units only engage enemies their team can
// see at the moment of the hit. An AI commander per team chooses Attack /
// Defend / Regroup with utility scores and hysteresis (behavior.odin).
// In play, team 0 (blue) is the player's: no commander, each unit follows
// its own order (move, attack a unit, attack the enemy HQ; idle units hold
// and defend where they stand). Fixed 10 Hz step, deterministic from the seed.
// Online (online.odin, lockstep): team 1 takes orders too (player1), from the
// second peer; every peer runs this same step on the same orders.
//
// Rule: destroy the enemy HQ to win; lose yours and you lose. At the time cap
// (TIME_CAP) the side with more HQ hit points plus 10 per unit wins (equal:
// a draw).

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import ve "voidengine:core"

W, H :: 64, 40
DT :: f32(0.1)
SIGHT :: 7
MAX_UNITS :: 24
BASE_HP :: 300
TIME_CAP :: f32(600) // seconds of play
FLOW_CACHE :: 8

Kind :: enum u8 { Soldier, Archer }
Order :: enum u8 { Attack, Defend, Regroup }

KIND := [Kind]struct { hp, dmg: int, range, cooldown, speed: f32 }{
    .Soldier = {24, 5, 0.95, 1.0, 1.6},
    .Archer  = {14, 3, 5.0, 1.6, 1.4},
}

// A player's order to one unit.
Cmd_Kind :: enum u8 { None, Move, Attack_Unit, Attack_Base }
Cmd :: struct {
    kind:   Cmd_Kind,
    point:  [2]f32, // Move: where; Attack_Unit: last place the target was seen
    target: u32,    // Attack_Unit: unit id
    slot:   [2]f32, // Move of a group: this unit's formation slot (formation.odin)
    in_formation: bool,
}

Unit :: struct {
    id:     u32,
    team:   u8,
    kind:   Kind,
    hp:     int,
    cool:   f32,
    target: i32, // unit index this tick (-1 none)
    cmd:    Cmd, // player team only
    hold:   [2]f32, // idle player units hold here
    prev:   [2]f32, // position before the last step (drawing interpolates)
    hit_t:  f32,    // seconds since it last took damage (drawing)
}

Team :: struct {
    base:     [2]int,
    base_hp:  int,
    order:    Order,
    spawn_t:  f32,
    trained:  int,
    kills:    int,
    flow:     ve.Nav_Flow,
    flow_goal: [2]int,
    fog:      ve.Fog_Map,
}

Flow_Slot :: struct {
    goal: [2]int,
    flow: ve.Nav_Flow,
    used: int, // tick of last use (least recently used is rebuilt)
    ok:   bool,
}

Sim_Event :: enum u8 { Trained, Hit, Base_Hit, Unit_Down, Enemy_Down, Order }

World :: struct {
    nav:     ve.Nav_Grid,
    opaque:  []bool,
    built:   []bool, // closed by a Level tab piece (drawn as ground: the piece itself is drawn there)
    crowd:   ve.Crowd,
    units:   [dynamic]Unit, // parallel to crowd.agents
    teams:   [2]Team,
    t:       f32,
    tick:    int,
    winner:  int, // -1 none, 0 / 1 a team, 2 a draw (time cap)
    order_changes: int,
    lost_sight: int, // hits withheld because the target left the team's sight this tick
    player:  bool,   // team 0 takes orders (play) instead of its commander
    player1: bool,   // team 1 too (online: the other peer's)
    next_id: u32,
    flows:   [FLOW_CACHE]Flow_Slot,
    events:  bit_set[Sim_Event],
    orders:  int,    // player orders given
}

world_make :: proc(seed: u64, player := false) -> (w: World) {
    w.nav = ve.nav_grid_make(W, H)
    w.opaque = make([]bool, W * H)
    w.built = make([]bool, W * H)
    w.player = player
    rng := ve.rng_make(seed)
    for &c in w.nav.cost { c = 1 }
    // river down the middle with two bridges
    for y in 0 ..< H {
        if is_bridge_row(y) { continue }
        for x in 31 ..= 32 { w.nav.cost[y * W + x] = ve.NAV_BLOCKED }
    }
    // rock clusters (opaque), mirrored so neither side is favoured
    for _ in 0 ..< 9 {
        cx, cy := ve.rng_range_i(&rng, 8, 27), ve.rng_range_i(&rng, 2, H - 3)
        r := ve.rng_range_i(&rng, 1, 2)
        for y in cy - r ..= cy + r {
            for x in cx - r ..= cx + r {
                if x < 0 || y < 0 || x >= W || y >= H { continue }
                for mx in ([2]int{x, W - 1 - x}) {
                    w.nav.cost[y * W + mx] = ve.NAV_BLOCKED
                    w.opaque[y * W + mx] = true
                }
            }
        }
    }
    // Level tab pieces: units go round them and cannot see through them
    for y in 0 ..< H {
        for x in 0 ..< W {
            if !ve.scene_level_blocks(&studio_level, {f32(x) + 0.05, 0.4, f32(y) + 0.05}, {f32(x) + 0.95, 1.8, f32(y) + 0.95}) { continue }
            w.built[y * W + x] = !w.opaque[y * W + x]
            w.nav.cost[y * W + x] = ve.NAV_BLOCKED
            w.opaque[y * W + x] = true
        }
    }
    w.teams[0].base = {4, H / 2}
    w.teams[1].base = {W - 5, H / 2}
    for &t in w.teams {
        for y in t.base.y - 3 ..= t.base.y + 3 { for x in t.base.x - 3 ..= t.base.x + 3 { w.nav.cost[y * W + x] = 1; w.opaque[y * W + x] = false } }
        t.base_hp = BASE_HP
        t.flow_goal = {-1, -1}
        ve.fog_init(&t.fog, W, H)
    }
    ve.crowd_init(&w.crowd)
    w.crowd.neighbor_dist = 4
    w.winner = -1
    reveal(&w)
    return
}

world_destroy :: proc(w: ^World) {
    for &t in w.teams { ve.nav_flow_destroy(&t.flow); ve.fog_destroy(&t.fog) }
    for &f in w.flows { if f.ok { ve.nav_flow_destroy(&f.flow) } }
    ve.crowd_destroy(&w.crowd)
    delete(w.units)
    delete(w.opaque)
    delete(w.built)
    ve.nav_grid_destroy(&w.nav)
    w^ = {}
}

is_bridge_row :: proc(y: int) -> bool { return abs(y - 10) <= 1 || abs(y - 29) <= 1 }
is_river :: proc(x, y: int) -> bool { return x >= 31 && x <= 32 }
cell_of :: proc(p: [2]f32) -> [2]int { return {int(p.x), int(p.y)} }
center :: proc(c: [2]int) -> [2]f32 { return {f32(c.x) + 0.5, f32(c.y) + 0.5} }
blocked :: proc(w: ^World, p: [2]f32) -> bool { return ve.nav_cost(&w.nav, cell_of(p)) == ve.NAV_BLOCKED }
team_sees :: proc(w: ^World, team: int, p: [2]f32) -> bool { c := cell_of(p); return ve.fog_at(&w.teams[team].fog, c.x, c.y) == .Visible }

unit_index :: proc(w: ^World, id: u32) -> int {
    for u, i in w.units { if u.id == id { return i } }
    return -1
}

team_units :: proc(w: ^World, team: int) -> int {
    n := 0
    for u in w.units { if int(u.team) == team { n += 1 } }
    return n
}

kill_unit :: proc(w: ^World, i: int) {
    unordered_remove(&w.units, i)
    unordered_remove(&w.crowd.agents, i)
}

// A flow field toward goal from the small cache (player orders share goals).
flow_to :: proc(w: ^World, goal: [2]int) -> ^ve.Nav_Flow {
    for &f in w.flows {
        if f.ok && f.goal == goal { f.used = w.tick; return &f.flow }
    }
    slot := -1
    for f, i in w.flows { if !f.ok { slot = i; break } }
    if slot < 0 {
        slot = 0
        for f, i in w.flows { if f.used < w.flows[slot].used { slot = i } }
    }
    s := &w.flows[slot]
    if s.ok { ve.nav_flow_destroy(&s.flow) }
    s^ = {goal = goal, flow = ve.nav_flow_build(&w.nav, goal), used = w.tick, ok = true}
    return &s.flow
}

// The nearest open cell to p (orders on rock or water go next to it).
open_cell :: proc(w: ^World, p: [2]f32) -> [2]int {
    c := [2]int{clamp(int(p.x), 0, W - 1), clamp(int(p.y), 0, H - 1)}
    if ve.nav_cost(&w.nav, c) != ve.NAV_BLOCKED { return c }
    for r in 1 ..< 8 {
        best, best_d := [2]int{-1, -1}, f32(1e9)
        for y in c.y - r ..= c.y + r {
            for x in c.x - r ..= c.x + r {
                q := [2]int{x, y}
                if x < 0 || y < 0 || x >= W || y >= H || ve.nav_cost(&w.nav, q) == ve.NAV_BLOCKED { continue }
                d := linalg.length(center(q) - p)
                if d < best_d { best, best_d = q, d }
            }
        }
        if best.x >= 0 { return best }
    }
    return c
}

// The player's order to the units with these ids (of `team`). A group
// move puts the units in a formation at the point, facing the way they go:
// a line up to eight, else a block of ranks; each unit gets the slot whose
// path crosses no other (formation_assign) and the slots bend round rock and
// water.
give_order :: proc(w: ^World, ids: []u32, cmd: Cmd, team := 0) {
    if len(ids) == 0 { return }
    w.orders += 1
    w.events += {.Order}
    group := make([dynamic]int, 0, len(ids), context.temp_allocator)
    for id in ids {
        i := unit_index(w, id)
        if i < 0 || int(w.units[i].team) != team { continue }
        c := cmd
        if c.kind == .Move { c.point = center(open_cell(w, c.point)) }
        w.units[i].cmd = c
        append(&group, i)
    }
    if cmd.kind != .Move || len(group) < 2 { return }
    pos := make([][2]f32, len(group), context.temp_allocator)
    mid: [2]f32
    for i, k in group { pos[k] = w.crowd.agents[i].pos; mid += pos[k] }
    mid /= f32(len(group))
    point := w.units[group[0]].cmd.point
    n := len(group)
    f: ve.Formation
    defer ve.formation_destroy(&f)
    if n <= 8 { ve.formation_make(&f, .Line, n, FORMATION_SPACING, n) } else { ve.formation_make(&f, .Box, n, FORMATION_SPACING, max(int(math.ceil(math.sqrt(f32(n) * 2))), 4)) }
    blocked :: proc(user: rawptr, p: [2]f32) -> bool {
        w := (^World)(user)
        c := [2]int{int(math.floor(p.x)), int(math.floor(p.y))}
        if c.x < 0 || c.y < 0 || c.x >= W || c.y >= H { return true }
        return ve.nav_cost(&w.nav, c) == ve.NAV_BLOCKED
    }
    ve.formation_place(&f, point, ve.formation_facing(mid, point), w, blocked)
    assign: [dynamic]int
    defer delete(assign)
    ve.formation_assign(&f, pos, &assign)
    for i, k in group {
        w.units[i].cmd.slot = f.world[assign[k]]
        w.units[i].cmd.in_formation = true
    }
}

FORMATION_SPACING :: f32(1.1)

// Is the straight walk from a to b clear of rock and water (cell samples)?
clear_line :: proc(w: ^World, a, b: [2]f32) -> bool {
    d := b - a
    steps := int(linalg.length(d) / 0.4) + 1
    for k in 0 ..= steps {
        p := a + d * (f32(k) / f32(steps))
        c := [2]int{int(math.floor(p.x)), int(math.floor(p.y))}
        if c.x < 0 || c.y < 0 || c.x >= W || c.y >= H || ve.nav_cost(&w.nav, c) == ve.NAV_BLOCKED { return false }
    }
    return true
}

// Utility scores for the commander, evaluated every 2 s on what the team sees.
command :: proc(w: ^World, ti: int) {
    t := &w.teams[ti]
    pick := commander_choice(w, ti, t.order)
    if pick != t.order { t.order = pick; w.order_changes += 1 }
    goal: [2]int
    enemy := w.teams[1 - ti].base
    switch t.order {
    case .Attack:  goal = enemy
    case .Defend:  goal = t.base + {ti == 0 ? 5 : -5, 0}
    case .Regroup: goal = t.base + {ti == 0 ? 10 : -10, 0}
    }
    if goal != t.flow_goal {
        ve.nav_flow_destroy(&t.flow)
        t.flow = ve.nav_flow_build(&w.nav, goal)
        t.flow_goal = goal
    }
}

// The commander's choice for team ti from what it sees (hysteresis on the
// current order); reads the world only (a lockstep peer's bot uses it too).
commander_choice :: proc(w: ^World, ti: int, current: Order) -> Order {
    t := &w.teams[ti]
    own, near_base, seen := 0, 0, 0
    for u, i in w.units {
        p := w.crowd.agents[i].pos
        if int(u.team) == ti { own += 1; continue }
        if !team_sees(w, ti, p) { continue }
        seen += 1
        if linalg.length(p - center(t.base)) < 12 { near_base += 1 }
    }
    strength := f32(own) / f32(MAX_UNITS)
    scores := [Order]f32{
        .Attack  = ve.utility_curve(.Logistic, strength * 1.4 - f32(seen) * 0.03),
        .Defend  = ve.utility_curve(.Inverse_Quadratic, f32(near_base) / 4),
        .Regroup = ve.utility_curve(.Linear, 1 - strength * 2.5) * 0.6,
    }
    return Order(ve.utility_pick(slice.enumerated_array(&scores), int(current), 0.12))
}

// fog: every unit and the HQ reveal for their team
reveal :: proc(w: ^World) {
    for &t, ti in w.teams {
        ve.fog_begin(&t.fog)
        ve.fog_reveal(&t.fog, w.opaque, t.base.x, t.base.y, SIGHT + 2)
        for u, i in w.units {
            if int(u.team) != ti { continue }
            c := cell_of(w.crowd.agents[i].pos)
            ve.fog_reveal(&t.fog, w.opaque, c.x, c.y, SIGHT)
        }
    }
}

// The nearest enemy the unit's team sees within reach (-1 none).
nearest_seen_enemy :: proc(w: ^World, i: int, reach: f32) -> i32 {
    u := w.units[i]
    a := w.crowd.agents[i]
    best, target := reach, i32(-1)
    for v, j in w.units {
        if v.team == u.team { continue }
        q := w.crowd.agents[j].pos
        d := linalg.length(q - a.pos)
        if d < best && team_sees(w, int(u.team), q) { best = d; target = i32(j) }
    }
    return target
}

// Steer toward a cell along a flow field (a carrot two metres ahead).
flow_goal :: proc(w: ^World, a: ^ve.Crowd_Agent, f: ^ve.Nav_Flow, goal: [2]int) {
    dir := ve.nav_flow_sample(&w.nav, f, a.pos)
    a.goal = dir == {} ? center(goal) : a.pos + dir * 2
}

chase :: proc(w: ^World, i: int) {
    u := &w.units[i]
    a := &w.crowd.agents[i]
    q := w.crowd.agents[u.target].pos
    a.goal = linalg.length(q - a.pos) <= KIND[u.kind].range * 0.9 ? a.pos : q
}

// One player unit's choice this tick from its order.
player_unit :: proc(w: ^World, i: int) {
    u := &w.units[i]
    a := &w.crowd.agents[i]
    k := KIND[u.kind]
    enemy := &w.teams[1 - u.team]
    switch u.cmd.kind {
    case .None: // hold: defend where it stands, back to the spot after a fight
        u.target = nearest_seen_enemy(w, i, SIGHT)
        if u.target >= 0 && linalg.length(a.pos - u.hold) < 10 { chase(w, i); return }
        u.target = nearest_seen_enemy(w, i, k.range + 0.7) // shoot back from the spot
        a.goal = linalg.length(u.hold - a.pos) > 0.6 ? u.hold : a.pos
    case .Move: // walk there, shoot what comes in range on the way
        u.target = nearest_seen_enemy(w, i, k.range + 0.7)
        goal := cell_of(u.cmd.point)
        if u.cmd.in_formation { // a group move: the flow field to the point, then straight to the slot
            slot := u.cmd.slot
            ds := linalg.length(slot - a.pos)
            if ds < 0.45 || (ds < 3 && linalg.length(a.vel) < 0.2 && w.tick % 5 == 0) {
                u.cmd = {}
                u.hold = ds < 0.45 ? slot : a.pos
                a.goal = u.hold
                return
            }
            if ds < 7 && clear_line(w, a.pos, slot) { a.goal = slot; return }
            flow_goal(w, a, flow_to(w, goal), goal)
            return
        }
        d := linalg.length(u.cmd.point - a.pos)
        if d < 2.2 || (d < 5 && linalg.length(a.vel) < 0.3 && w.tick % 5 == 0) { // a group cannot all stand on the point
            u.cmd = {}
            u.hold = a.pos
            a.goal = a.pos
            return
        }
        flow_goal(w, a, flow_to(w, goal), goal)
    case .Attack_Unit:
        j := unit_index(w, u.cmd.target)
        if j < 0 { // the target is down: hold here
            u.cmd = {}
            u.hold = a.pos
            u.target = nearest_seen_enemy(w, i, SIGHT)
            if u.target >= 0 { chase(w, i) } else { a.goal = a.pos }
            return
        }
        q := w.crowd.agents[j].pos
        if team_sees(w, int(u.team), q) {
            u.cmd.point = q
            u.target = i32(j)
            chase(w, i)
            return
        }
        u.target = nearest_seen_enemy(w, i, SIGHT) // on the way: whatever shows up
        if u.target >= 0 { chase(w, i); return }
        if linalg.length(u.cmd.point - a.pos) < 1.5 { u.cmd = {}; u.hold = a.pos; a.goal = a.pos; return } // lost it
        goal := open_cell(w, u.cmd.point)
        flow_goal(w, a, flow_to(w, goal), goal)
    case .Attack_Base: // attack-move to the HQ, then siege it
        u.target = nearest_seen_enemy(w, i, SIGHT)
        if u.target >= 0 { chase(w, i); return }
        if enemy.base_hp <= 0 { u.cmd = {}; u.hold = a.pos; a.goal = a.pos; return }
        if linalg.length(center(enemy.base) - a.pos) < k.range + 1.5 { a.goal = a.pos; return }
        flow_goal(w, a, flow_to(w, enemy.base), enemy.base)
    }
}

step :: proc(w: ^World) {
    w.events = {}
    if w.winner >= 0 { return }
    w.tick += 1
    w.t += DT
    for &u in w.units { u.hit_t += DT }
    // training
    for &t, ti in w.teams {
        t.spawn_t -= DT
        count := team_units(w, ti)
        if t.spawn_t <= 0 && count < MAX_UNITS && t.base_hp > 0 {
            t.spawn_t = 3
            kind: Kind = t.trained % 3 == 2 ? .Archer : .Soldier
            p := center(t.base) + {ti == 0 ? 2.2 : -2.2, f32(t.trained % 5) - 2}
            w.next_id += 1
            append(&w.units, Unit{id = w.next_id, team = u8(ti), kind = kind, hp = KIND[kind].hp, target = -1, hold = p, prev = p, hit_t = 99})
            ve.crowd_add(&w.crowd, p, p, 0.35, KIND[kind].speed)
            t.trained += 1
            if ti == 0 { w.events += {.Trained} }
        }
    }
    if w.tick % 3 == 1 { reveal(w) }
    if w.tick % 20 == 1 {
        if !w.player { command(w, 0) }
        if !w.player1 { command(w, 1) }
    }
    // targeting + goals
    for &u, i in w.units {
        if (w.player && u.team == 0) || (w.player1 && u.team == 1) { player_unit(w, i); continue }
        a := &w.crowd.agents[i]
        u.target = nearest_seen_enemy(w, i, SIGHT)
        enemy_base := center(w.teams[1 - u.team].base)
        k := KIND[u.kind]
        if u.target >= 0 {
            chase(w, i)
        } else if w.teams[u.team].order == .Attack && linalg.length(enemy_base - a.pos) < k.range + 1.5 {
            a.goal = a.pos // siege the base
        } else {
            t := &w.teams[u.team]
            dir := ve.nav_flow_sample(&w.nav, &t.flow, a.pos)
            a.goal = dir == {} ? center(t.flow_goal) : a.pos + dir * 2
        }
    }
    for &u, i in w.units { u.prev = w.crowd.agents[i].pos }
    ve.crowd_step(&w.crowd, DT)
    for &a, i in w.crowd.agents {
        prev := w.units[i].prev
        if blocked(w, a.pos) {
            // slide along the wall: keep whichever axis stays free
            if !blocked(w, {a.pos.x, prev.y}) { a.pos.y = prev.y } else if !blocked(w, {prev.x, a.pos.y}) { a.pos.x = prev.x } else { a.pos = prev }
            a.vel = {}
        }
        a.pos = {min(max(a.pos.x, 0.3), W - 0.3), min(max(a.pos.y, 0.3), H - 0.3)}
    }
    // combat (damage applied after everyone chose, so order does not matter)
    dmg := make([]int, len(w.units), context.temp_allocator)
    for &u, i in w.units {
        u.cool = max(u.cool - DT, 0)
        k := KIND[u.kind]
        p := w.crowd.agents[i].pos
        if u.target >= 0 {
            q := w.crowd.agents[u.target].pos
            if !team_sees(w, int(u.team), q) {
                w.lost_sight += 1 // the target stepped out of view this tick: no shot
            } else if linalg.length(q - p) <= k.range + 0.7 && u.cool == 0 {
                dmg[u.target] += k.dmg
                u.cool = k.cooldown
                w.events += {.Hit}
            }
        } else if u.cool == 0 {
            eb := &w.teams[1 - u.team]
            if linalg.length(center(eb.base) - p) <= k.range + 1.5 && eb.base_hp > 0 {
                eb.base_hp -= k.dmg
                u.cool = k.cooldown
                w.events += {.Base_Hit}
            }
        }
    }
    for i := len(w.units) - 1; i >= 0; i -= 1 {
        if dmg[i] > 0 { w.units[i].hit_t = 0 }
        w.units[i].hp -= dmg[i]
        if w.units[i].hp <= 0 {
            w.events += {w.units[i].team == 0 ? .Unit_Down : .Enemy_Down}
            w.teams[1 - w.units[i].team].kills += 1
            kill_unit(w, i)
        }
    }
    for t, ti in w.teams { if t.base_hp <= 0 && w.winner < 0 { w.winner = 1 - ti } }
    if w.player && w.winner < 0 && w.t >= TIME_CAP {
        s0, s1 := score(w, 0), score(w, 1)
        w.winner = s0 > s1 ? 0 : s1 > s0 ? 1 : 2
    }
}

// The time-cap score: HQ hit points plus 10 per unit.
score :: proc(w: ^World, team: int) -> int { return max(w.teams[team].base_hp, 0) + 10 * team_units(w, team) }

// How the round ended for the player (team 0).
outcome :: proc(w: ^World) -> ve.Game_Outcome {
    switch w.winner {
    case 0: return .Win
    case 1: return .Lose
    case 2: return .Draw
    }
    return .None
}

world_hash :: proc(w: ^World) -> u64 {
    buf: [dynamic]u8
    defer delete(buf)
    for &a in w.crowd.agents { append(&buf, ..mem.ptr_to_bytes(&a.pos)) }
    for &u in w.units { append(&buf, ..mem.ptr_to_bytes(&u.hp)) }
    for &t in w.teams { append(&buf, ..mem.ptr_to_bytes(&t.base_hp)); append(&buf, ..mem.ptr_to_bytes(&t.kills)) }
    return ve.ser_hash(buf[:])
}

// Units standing in rock or water (must stay 0).
units_stuck :: proc(w: ^World) -> int {
    n := 0
    for a in w.crowd.agents { if blocked(w, a.pos) { n += 1 } }
    return n
}

run :: proc(w: ^World, seconds: int) {
    for w.tick < seconds * 10 && w.winner < 0 {
        step(w)
        free_all(context.temp_allocator)
    }
}
