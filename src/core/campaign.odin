package voidengine

// Campaign layer (mercenary / caravan / squad-management games): the map
// between battles and the money that keeps a company alive.
//
//   Overworld        nodes (towns, camps, ruins, crossroads) with a danger
//                    level, linked by roads that take whole days; seeded
//                    generation that is always connected; cheapest routes
//   Campaign         day counter, gold, cargo of goods, the roster, where the
//                    company is and where it is going
//   travel           one day at a time along a route: everyone eats one food
//                    a day (hunger costs morale and health), each day on a
//                    road rolls for an encounter by the danger of its ends
//   upkeep / wages   every `pay_every` days the roster's wages are due;
//                    unpaid members lose morale and leave at zero
//   recruiting       towns offer a few recruits (seeded per town and week),
//                    hiring costs a signing fee
//   markets          per-town stock and prices: scarce goods cost more,
//                    buying raises the price and selling lowers it, stock
//                    drifts back to its level day by day
//   save / load      the whole state but the overworld (made from its seed),
//                    and a hash for replay checks
//
// Who the members are (names, classes, stats) is the game's: a member
// carries an id and a few numbers. Battles are the game's too (a squad
// tactics fight, say); campaign_battle_result folds the outcome back in.

import "core:math"
import "core:slice"

Overworld_Kind :: enum u8 { Town, Camp, Ruin, Crossroads }

Overworld_Node :: struct {
    kind:   Overworld_Kind,
    pos:    [2]f32,
    danger: int, // 0 (safe) .. 5
    name:   u32, // the game's name index
}

Overworld_Road :: struct { a, b: int, days: int }

Overworld :: struct {
    nodes: [dynamic]Overworld_Node,
    roads: [dynamic]Overworld_Road,
}

overworld_destroy :: proc(w: ^Overworld) { delete(w.nodes); delete(w.roads); w^ = {} }

overworld_link :: proc(w: ^Overworld, a, b, days: int) {
    for r in w.roads { if (r.a == a && r.b == b) || (r.a == b && r.b == a) { return } }
    append(&w.roads, Overworld_Road{a = a, b = b, days = max(days, 1)})
}

// The road between two nodes, -1 if none.
overworld_road :: proc(w: ^Overworld, a, b: int) -> int {
    for r, i in w.roads { if (r.a == a && r.b == b) || (r.a == b && r.b == a) { return i } }
    return -1
}

// Seeded map: `count` nodes at least `spacing` apart in a size x size area
// (node 0 is a town, about a third are towns), each linked to its nearest
// neighbours, components joined until connected. A road takes one day per
// `day_len` of distance (rounded up). Danger grows away from node 0, but the
// shortest route to every town stays at or below OVERWORLD_ROUTE_DANGER.
overworld_generate :: proc(w: ^Overworld, seed: u64, count: int, size, spacing, day_len: f32) {
    r := rng_make(seed)
    clear(&w.nodes); clear(&w.roads)
    for tries := 0; len(w.nodes) < count && tries < count * 200; tries += 1 {
        p := [2]f32{rng_range_f(&r, 0, size), rng_range_f(&r, 0, size)}
        ok := true
        for n in w.nodes { if dist2(n.pos, p) < spacing * spacing { ok = false; break } }
        if !ok { continue }
        kind := Overworld_Kind.Town
        if len(w.nodes) > 0 {
            k := rng_range_i(&r, 0, 8)
            kind = k < 3 ? .Town : k < 5 ? .Camp : k < 7 ? .Ruin : .Crossroads
        }
        append(&w.nodes, Overworld_Node{kind = kind, pos = p, name = u32(rng_next(&r) & 0xffff)})
    }
    n := len(w.nodes)
    if n == 0 { return }
    days :: proc(a, b: [2]f32, day_len: f32) -> int { return max(1, int(math.ceil(math.sqrt(dist2(a, b)) / day_len))) }
    // nearest two neighbours each
    for i in 0 ..< n {
        best := [2]int{-1, -1}
        bd := [2]f32{1e30, 1e30}
        for j in 0 ..< n {
            if j == i { continue }
            d := dist2(w.nodes[i].pos, w.nodes[j].pos)
            if d < bd[0] { bd[1], best[1] = bd[0], best[0]; bd[0], best[0] = d, j } else if d < bd[1] { bd[1], best[1] = d, j }
        }
        for b in best { if b >= 0 { overworld_link(w, i, b, days(w.nodes[i].pos, w.nodes[b].pos, day_len)) } }
    }
    // join components by their closest pair until one remains
    for {
        comp := overworld_components(w, context.temp_allocator)
        if slice.max(comp) == 0 { break }
        bi, bj, bd := -1, -1, f32(1e30)
        for i in 0 ..< n {
            for j in 0 ..< n {
                if comp[i] != 0 || comp[j] == 0 { continue }
                if d := dist2(w.nodes[i].pos, w.nodes[j].pos); d < bd { bi, bj, bd = i, j, d }
            }
        }
        overworld_link(w, bi, bj, days(w.nodes[bi].pos, w.nodes[bj].pos, day_len))
    }
    // danger: hops from the first town, with a seeded wobble
    hops := overworld_hops(w, 0, context.temp_allocator)
    for &nd, i in w.nodes {
        nd.danger = min(5, max(0, hops[i] + rng_range_i(&r, -1, 1)))
        if nd.kind == .Town { nd.danger = max(0, nd.danger - 2) }
    }
    w.nodes[0].danger = 0
    // every town can be reached from the start: on its shortest route no node
    // is above OVERWORLD_ROUTE_DANGER (a far town behind a chain of deadly
    // camps would otherwise sink a young company before it can grow)
    for i in 1 ..< n {
        if w.nodes[i].kind != .Town { continue }
        path, _, ok := overworld_route(w, 0, i, context.temp_allocator)
        if !ok { continue }
        for p in path { w.nodes[p].danger = min(w.nodes[p].danger, OVERWORLD_ROUTE_DANGER) }
    }
}

OVERWORLD_ROUTE_DANGER :: 3 // highest danger on the shortest route from the start to each town

@(private = "file")
dist2 :: proc "contextless" (a, b: [2]f32) -> f32 { d := a - b; return d.x * d.x + d.y * d.y }

// Component id per node (0 = the one holding node 0).
overworld_components :: proc(w: ^Overworld, allocator := context.allocator) -> []int {
    n := len(w.nodes)
    comp := make([]int, n, allocator)
    slice.fill(comp, -1)
    next := 0
    stack := make([dynamic]int, context.temp_allocator)
    for s in 0 ..< n {
        if comp[s] >= 0 { continue }
        comp[s] = next
        append(&stack, s)
        for len(stack) > 0 {
            v := pop(&stack)
            for r in w.roads {
                o := r.a == v ? r.b : r.b == v ? r.a : -1
                if o >= 0 && comp[o] < 0 { comp[o] = next; append(&stack, o) }
            }
        }
        next += 1
    }
    return comp
}

overworld_hops :: proc(w: ^Overworld, from: int, allocator := context.allocator) -> []int {
    n := len(w.nodes)
    h := make([]int, n, allocator)
    slice.fill(h, -1)
    h[from] = 0
    q := make([dynamic]int, context.temp_allocator)
    append(&q, from)
    for i := 0; i < len(q); i += 1 {
        v := q[i]
        for r in w.roads {
            o := r.a == v ? r.b : r.b == v ? r.a : -1
            if o >= 0 && h[o] < 0 { h[o] = h[v] + 1; append(&q, o) }
        }
    }
    return h
}

// Cheapest route in days (Dijkstra; ties on node index). path holds the
// nodes after `from` up to `to`.
overworld_route :: proc(w: ^Overworld, from, to: int, allocator := context.allocator) -> (path: []int, days: int, ok: bool) {
    n := len(w.nodes)
    if from < 0 || to < 0 || from >= n || to >= n { return }
    dist := make([]int, n, context.temp_allocator)
    prev := make([]int, n, context.temp_allocator)
    done := make([]bool, n, context.temp_allocator)
    slice.fill(dist, max(int)); slice.fill(prev, -1)
    dist[from] = 0
    for {
        v := -1
        for i in 0 ..< n { if !done[i] && dist[i] < max(int) && (v < 0 || dist[i] < dist[v]) { v = i } }
        if v < 0 || v == to { break }
        done[v] = true
        for r in w.roads {
            o := r.a == v ? r.b : r.b == v ? r.a : -1
            if o >= 0 && dist[v] + r.days < dist[o] { dist[o] = dist[v] + r.days; prev[o] = v }
        }
    }
    if dist[to] == max(int) { return }
    out := make([dynamic]int, allocator)
    for v := to; v != from; v = prev[v] { append(&out, v) }
    slice.reverse(out[:])
    return out[:], dist[to], true
}

// ---------------------------------------------------------------------------
// Goods and markets
// ---------------------------------------------------------------------------

Good :: enum u8 { Food, Hides, Iron, Wine }

Market :: struct {
    stock: [Good]int,
    level: [Good]int, // the stock it drifts back to
    base:  [Good]int, // price at that level
}

// Price of one unit: base at the level, up to twice it when the stock is
// gone, down to half when it holds twice the level. Selling fetches 70 %.
market_price :: proc "contextless" (m: ^Market, g: Good, selling := false) -> int {
    lvl := max(m.level[g], 1)
    f := 1 + f32(lvl - m.stock[g]) / f32(lvl)
    f = min(max(f, 0.5), 2)
    p := max(1, int(math.round(f32(m.base[g]) * f)))
    return selling ? max(1, p * 7 / 10) : p
}

// Stock moves a tenth of the way (at least one) back to its level each day.
market_day :: proc "contextless" (m: ^Market) {
    for g in Good {
        d := m.level[g] - m.stock[g]
        if d == 0 { continue }
        step := max(1, abs(d) / 10)
        m.stock[g] += d > 0 ? min(step, d) : -min(step, -d)
    }
}

// ---------------------------------------------------------------------------
// The company
// ---------------------------------------------------------------------------

Campaign_Member :: struct {
    id:      u32, // the game's (name, class, look)
    level, xp: int,
    hp, hp_max: int,
    wage:    int, // gold per pay period
    morale:  int, // 0..100; leaves at 0
    stats:   [4]i16, // the game's (aim, mobility, ...)
}

Campaign_Event_Kind :: enum u8 { Arrived, Encounter, Hungry, Paid, Unpaid, Deserted, Hired, Bought, Sold, Battle, Reward }

Campaign_Event :: struct {
    kind:   Campaign_Event_Kind,
    day:    int,
    node:   int,
    value:  int, // gold, count, danger
    member: u32,
}

CAMPAIGN_RECRUITS :: 3

Campaign :: struct {
    world:    Overworld,
    seed:     u64,
    rng:      Rng,
    day:      int,
    gold:     int,
    cargo:    [Good]int,
    roster:   [dynamic]Campaign_Member,
    at:       int,          // node the company stands on (or left last)
    route:    [dynamic]int, // nodes still ahead
    road_left: int,         // days left on the current road
    markets:  [dynamic]Market,  // one per node (towns trade)
    recruits: [dynamic][CAMPAIGN_RECRUITS]Campaign_Member, // per node
    recruit_week: [dynamic]int,
    pay_every: int,         // days between pay days
    hire_fee:  int,         // signing fee, in wages
    next_id:   u32,
    events:   [dynamic]Campaign_Event,
    make_recruit: proc(c: ^Campaign, r: ^Rng) -> Campaign_Member, // the game's
}

campaign_init :: proc(c: ^Campaign, world_seed, seed: u64, nodes: int = 14, size: f32 = 100) {
    overworld_generate(&c.world, world_seed, nodes, size, size * 0.14, size * 0.1)
    c.seed = seed
    c.rng = rng_make(seed)
    c.pay_every, c.hire_fee = 7, 2
    for nd in c.world.nodes {
        m: Market
        r := rng_make(world_seed ~ u64(nd.name) * 0x9E3779B97F4A7C15)
        bases := [Good]int{.Food = 3, .Hides = 9, .Iron = 16, .Wine = 12}
        for g in Good {
            m.base[g] = bases[g] + rng_range_i(&r, -1, 2)
            m.level[g] = nd.kind == .Town ? rng_range_i(&r, 10, 40) : 0
            m.stock[g] = m.level[g]
        }
        append(&c.markets, m)
        append(&c.recruits, [CAMPAIGN_RECRUITS]Campaign_Member{})
        append(&c.recruit_week, -1)
    }
}

campaign_destroy :: proc(c: ^Campaign) {
    overworld_destroy(&c.world)
    delete(c.roster); delete(c.route); delete(c.markets); delete(c.recruits); delete(c.recruit_week); delete(c.events)
    c^ = {}
}

campaign_event :: proc(c: ^Campaign, kind: Campaign_Event_Kind, value := 0, member: u32 = 0) {
    append(&c.events, Campaign_Event{kind = kind, day = c.day, node = c.at, value = value, member = member})
}

campaign_wages :: proc(c: ^Campaign) -> int {
    t := 0
    for m in c.roster { t += m.wage }
    return t
}

// Recruits on offer in a town this week (rolled once per town and week).
// Only the town the company stands in keeps its roll (and what was hired
// from it); asking about another town returns a fresh temp copy, so looking
// never changes the saved state.
campaign_recruits :: proc(c: ^Campaign, node: int) -> []Campaign_Member {
    if c.world.nodes[node].kind != .Town || c.make_recruit == nil { return nil }
    week := c.day / 7
    if node != c.at {
        offer := make([]Campaign_Member, CAMPAIGN_RECRUITS, context.temp_allocator)
        if c.recruit_week[node] == week { copy(offer, c.recruits[node][:]); return offer }
        roll_recruits(c, node, week, offer)
        return offer
    }
    if c.recruit_week[node] != week {
        roll_recruits(c, node, week, c.recruits[node][:])
        c.recruit_week[node] = week
    }
    return c.recruits[node][:]
}

@(private = "file")
roll_recruits :: proc(c: ^Campaign, node, week: int, out: []Campaign_Member) {
    r := rng_make(c.seed ~ u64(node + 1) * 0x2545F4914F6CDD1D ~ u64(week + 1) * 0x9E3779B97F4A7C15)
    for &m in out {
        m = c.make_recruit(c, &r)
        m.morale = max(m.morale, 60)
    }
}

// Hire recruit `i` where the company stands: the signing fee is hire_fee
// wages. Returns false without the gold, outside a town or on an empty slot.
campaign_hire :: proc(c: ^Campaign, i: int) -> bool {
    offer := campaign_recruits(c, c.at)
    if i < 0 || i >= len(offer) || offer[i].hp_max <= 0 { return false }
    m := offer[i]
    fee := m.wage * c.hire_fee
    if c.gold < fee { return false }
    c.gold -= fee
    c.next_id += 1
    m.id = m.id | (c.next_id << 16)
    append(&c.roster, m)
    c.recruits[c.at][i] = {} // taken
    campaign_event(c, .Hired, fee, m.id)
    return true
}

campaign_buy :: proc(c: ^Campaign, g: Good, n: int) -> bool {
    m := &c.markets[c.at]
    if n <= 0 || m.stock[g] < n { return false }
    cost := 0
    for _ in 0 ..< n { cost += market_price(m, g); m.stock[g] -= 1 }
    if cost > c.gold { m.stock[g] += n; return false }
    c.gold -= cost
    c.cargo[g] += n
    campaign_event(c, .Bought, cost)
    return true
}

campaign_sell :: proc(c: ^Campaign, g: Good, n: int) -> bool {
    m := &c.markets[c.at]
    if n <= 0 || c.cargo[g] < n || c.world.nodes[c.at].kind != .Town { return false }
    got := 0
    for _ in 0 ..< n { got += market_price(m, g, true); m.stock[g] += 1 }
    c.gold += got
    c.cargo[g] -= n
    campaign_event(c, .Sold, got)
    return true
}

// Set out for `to` along the cheapest route.
campaign_set_route :: proc(c: ^Campaign, to: int) -> bool {
    path, _, ok := overworld_route(&c.world, c.at, to, context.temp_allocator)
    if !ok || len(path) == 0 { return false }
    clear(&c.route)
    append(&c.route, ..path)
    c.road_left = c.world.roads[overworld_road(&c.world, c.at, c.route[0])].days
    return true
}

campaign_travelling :: proc(c: ^Campaign) -> bool { return len(c.route) > 0 }

// One day passes (travelling or resting): food, markets, pay day, and on a
// road an encounter roll. Returns the danger of an encounter (> 0) the game
// must fight today, else 0.
campaign_day :: proc(c: ^Campaign) -> (encounter: int) {
    c.day += 1
    // everyone eats
    need := len(c.roster)
    ate := min(need, c.cargo[.Food])
    c.cargo[.Food] -= ate
    if ate < need {
        campaign_event(c, .Hungry, need - ate)
        for &m, i in c.roster {
            if i < ate { continue }
            m.morale = max(0, m.morale - 8)
            m.hp = max(1, m.hp - 2)
        }
    } else {
        for &m in c.roster { m.hp = min(m.hp_max, m.hp + 1) }
    }
    for &m in c.markets { market_day(&m) }
    // pay day
    if c.day % c.pay_every == 0 {
        due := campaign_wages(c)
        if c.gold >= due {
            c.gold -= due
            for &m in c.roster { m.morale = min(100, m.morale + 5) }
            campaign_event(c, .Paid, due)
        } else {
            // pay in roster order while the gold lasts; the rest go without
            for &m in c.roster {
                if c.gold >= m.wage { c.gold -= m.wage; continue }
                m.morale = max(0, m.morale - 25)
            }
            campaign_event(c, .Unpaid, due)
        }
    }
    // deserters
    for i := len(c.roster) - 1; i >= 0; i -= 1 {
        if c.roster[i].morale <= 0 { campaign_event(c, .Deserted, 0, c.roster[i].id); ordered_remove(&c.roster, i) }
    }
    // the road
    if len(c.route) > 0 {
        nxt := c.route[0]
        danger := max(c.world.nodes[c.at].danger, c.world.nodes[nxt].danger)
        if danger > 0 && rng_chance(&c.rng, f32(danger) * 0.07) {
            encounter = danger
            campaign_event(c, .Encounter, danger)
        }
        c.road_left -= 1
        if c.road_left <= 0 {
            c.at = nxt
            ordered_remove(&c.route, 0)
            campaign_event(c, .Arrived)
            if len(c.route) > 0 { c.road_left = c.world.roads[overworld_road(&c.world, c.at, c.route[0])].days }
        }
    }
    campaign_recruits(c, c.at) // the week's offer where the company stands
    return
}

// Fold a battle back in: hp after the fight per roster member (<= 0 = dead),
// loot, and experience for the living (a level per 100).
campaign_battle_result :: proc(c: ^Campaign, hp_after: []int, loot, xp: int) {
    for i := len(c.roster) - 1; i >= 0; i -= 1 {
        if i < len(hp_after) && hp_after[i] <= 0 { ordered_remove(&c.roster, i); continue }
        m := &c.roster[i]
        if i < len(hp_after) { m.hp = min(hp_after[i], m.hp_max) }
        m.xp += xp
        for m.xp >= 100 { m.xp -= 100; m.level += 1; m.hp_max += 2; m.wage += 1 }
        m.morale = min(100, m.morale + 6)
    }
    c.gold += loot
    campaign_event(c, .Battle, loot)
}

// The game pays the company (a contract done, a bounty): gold and an event.
campaign_reward :: proc(c: ^Campaign, gold: int) {
    c.gold += gold
    campaign_event(c, .Reward, gold)
}

// ---------------------------------------------------------------------------
// Save / load / hash
// ---------------------------------------------------------------------------

@(private = "file")
write_member :: proc(w: ^Ser_Writer, m: Campaign_Member) {
    ser_write_u32(w, m.id)
    for v in ([?]int{m.level, m.xp, m.hp, m.hp_max, m.wage, m.morale}) { ser_write_i32(w, i32(v)) }
    for s in m.stats { ser_write_u16(w, u16(s)) }
}

@(private = "file")
read_member :: proc(r: ^Ser_Reader) -> (m: Campaign_Member) {
    m.id = ser_read_u32(r)
    m.level, m.xp = int(ser_read_i32(r)), int(ser_read_i32(r))
    m.hp, m.hp_max = int(ser_read_i32(r)), int(ser_read_i32(r))
    m.wage, m.morale = int(ser_read_i32(r)), int(ser_read_i32(r))
    for &s in m.stats { s = i16(ser_read_u16(r)) }
    return
}

campaign_write :: proc(c: ^Campaign, w: ^Ser_Writer) {
    for v in c.rng.s { ser_write_u64(w, v) }
    for v in ([?]int{c.day, c.gold, c.at, c.road_left, int(c.next_id)}) { ser_write_i32(w, i32(v)) }
    for g in Good { ser_write_i32(w, i32(c.cargo[g])) }
    ser_write_uvar(w, u64(len(c.roster)))
    for m in c.roster { write_member(w, m) }
    ser_write_uvar(w, u64(len(c.route)))
    for v in c.route { ser_write_uvar(w, u64(v)) }
    for m in c.markets { for g in Good { ser_write_i32(w, i32(m.stock[g])) } }
    for i in 0 ..< len(c.recruits) {
        ser_write_i32(w, i32(c.recruit_week[i]))
        for m in c.recruits[i] { write_member(w, m) }
    }
}

campaign_hash :: proc(c: ^Campaign) -> u64 {
    w: Ser_Writer
    defer ser_writer_destroy(&w)
    campaign_write(c, &w)
    return ser_hash(w.buf[:])
}

// Load into a campaign made with the same seeds (the overworld is rebuilt
// from them, not saved). Events are not saved. A damaged save is
// refused and leaves c as it was.
campaign_load :: proc(c: ^Campaign, data: []u8) -> bool {
    r := ser_reader(data)
    n: Campaign // read here first
    for &v in n.rng.s { v = ser_read_u64(&r) }
    n.day, n.gold, n.at = int(ser_read_i32(&r)), int(ser_read_i32(&r)), int(ser_read_i32(&r))
    n.road_left, n.next_id = int(ser_read_i32(&r)), u32(ser_read_i32(&r))
    for g in Good { n.cargo[g] = int(ser_read_i32(&r)) }
    members := ser_read_uvar(&r)
    if r.err || members > 1000 || n.at < 0 || n.at >= len(c.world.nodes) { return false }
    roster := make([]Campaign_Member, int(members), context.temp_allocator)
    for &m in roster { m = read_member(&r) }
    stops := ser_read_uvar(&r)
    if r.err || stops > u64(len(c.world.nodes)) { return false }
    route := make([]int, int(stops), context.temp_allocator)
    from := n.at
    for &v in route { // each stop a node that a road joins to the one before
        to := ser_read_uvar(&r)
        if r.err || to >= u64(len(c.world.nodes)) || overworld_road(&c.world, from, int(to)) < 0 { return false }
        v = int(to)
        from = v
    }
    stock := make([][Good]int, len(c.markets), context.temp_allocator)
    for &m in stock { for g in Good { m[g] = int(ser_read_i32(&r)) } }
    weeks := make([]int, len(c.recruits), context.temp_allocator)
    recruits := make([][CAMPAIGN_RECRUITS]Campaign_Member, len(c.recruits), context.temp_allocator)
    for &offer, i in recruits {
        weeks[i] = int(ser_read_i32(&r))
        for &m in offer { m = read_member(&r) }
    }
    if r.err { return false }

    c.rng = n.rng
    c.day, c.gold, c.at, c.road_left, c.next_id, c.cargo = n.day, n.gold, n.at, n.road_left, n.next_id, n.cargo
    clear(&c.roster)
    append(&c.roster, ..roster)
    clear(&c.route)
    append(&c.route, ..route)
    for &m, i in c.markets { m.stock = stock[i] }
    copy(c.recruit_week[:], weeks)
    copy(c.recruits[:], recruits)
    return true
}
