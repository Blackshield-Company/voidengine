package campaign3d

// The company's run: the engine's campaign layer (campaign.odin: overworld,
// travel days, food, wages, recruits, markets) with every road ambush fought
// on the squad tactics layer (squad_tactics.odin) by the company's own
// members. Everything the player (or the autopilot) decides is a Command;
// a save plus the commands after it must replay to the same company.
// No drawing here (render.odin).

import "core:fmt"
import ve "voidengine:core"

DAYS :: 60
START_GOLD :: 160
START_FOOD :: 16

NAMES := [?]string{"Ines", "Bram", "Oda", "Kel", "Maro", "Tilde", "Ruck", "Senna", "Hob", "Vey", "Corin", "Asha", "Dunn", "Lisle", "Pell", "Wynn", "Garet", "Isolde", "Fenn", "Rhea", "Tam", "Ulla", "Brisk", "Noll"}
CLASSES := [?]string{"Sword", "Bow", "Spear", "Shield"}
TOWN_NAMES := [?]string{"Greyford", "Ashwick", "Holloway", "Marrow End", "Eastmere", "Corrin's Cross", "Fallow", "Stonebridge", "Wending", "Larkspur", "Thornby", "Old Quay", "Brackwater", "Kestle"}
PLACE_NAMES := [?]string{"Burnt Mill", "Gallows Hill", "the Sunken Road", "Crow Camp", "the Old Fort", "Weir Ruins", "Tanner's Camp", "Black Ford", "the Standing Stones", "Wolf Hollow"}

member_name :: proc(m: ve.Campaign_Member) -> string { return NAMES[(m.id & 0xff) % len(NAMES)] }
member_class :: proc(m: ve.Campaign_Member) -> int { return int((m.id >> 8) & 0x3) }

node_name :: proc(c: ^ve.Campaign, i: int) -> string {
    n := c.world.nodes[i]
    return n.kind == .Town ? TOWN_NAMES[int(n.name) % len(TOWN_NAMES)] : PLACE_NAMES[int(n.name) % len(PLACE_NAMES)]
}

make_recruit :: proc(c: ^ve.Campaign, r: ^ve.Rng) -> ve.Campaign_Member {
    class := ve.rng_range_i(r, 0, 3)
    hp := 8 + ve.rng_range_i(r, 0, 3) + (class == 3 ? 2 : 0)
    aim := 62 + ve.rng_range_i(r, 0, 12) + (class == 1 ? 6 : 0)
    return {
        id = u32(ve.rng_range_i(r, 0, len(NAMES) - 1)) | u32(class) << 8,
        level = 1, hp = hp, hp_max = hp, wage = 5 + ve.rng_range_i(r, 0, 3), morale = 65,
        stats = {i16(aim), i16(class == 2 ? 7 : 6), 3, i16(class == 0 ? 6 : 5)},
    }
}

Command_Kind :: enum u8 { Day, Buy, Sell, Hire, Travel, Contract }
Command :: struct { kind: Command_Kind, a, b: int }

// A posted job: take the caravan to `to` for `pay` on arrival.
Contract :: struct { to, pay, days: int }
CONTRACTS :: 2
CONTRACT_DAYS :: 12 // nobody posts a longer caravan

Battle_Report :: struct { day, node, danger, enemies, foes_down, lost: int, won: bool, rounds: int }

Sim :: struct {
    seed:     u64,
    c:        ve.Campaign,
    cmds:     [dynamic]Command,
    battles:  [dynamic]Battle_Report,
    visited:  [dynamic]bool,
    hired, deserted, lost: int,
    job:      Contract, // the contract in hand (to = -1: none); saved with the campaign
    jobs_done: int,
    bad:      [dynamic]string,
    // the last ambush, enough to set it up again for drawing
    last_seed:   u64,
    last_danger: int,
    last_team:   [dynamic]ve.Campaign_Member,
}

sim_init :: proc(s: ^Sim, seed: u64) {
    s^ = {}
    s.seed = seed
    ve.campaign_init(&s.c, seed, seed * 7919 + 1, 14, 160)
    s.c.make_recruit = make_recruit
    s.c.gold = START_GOLD
    s.c.cargo[.Food] = START_FOOD
    for &m in s.c.markets { // bread is cheap and plentiful here
        m.base[.Food] = max(1, m.base[.Food] - 1)
        m.level[.Food] *= 3
        m.stock[.Food] = m.level[.Food]
    }
    s.job.to = -1
    r := ve.rng_make(seed * 104729)
    for _ in 0 ..< 4 {
        m := make_recruit(&s.c, &r)
        s.c.next_id += 1
        m.id |= s.c.next_id << 16
        append(&s.c.roster, m)
    }
    resize(&s.visited, len(s.c.world.nodes))
    s.visited[0] = true
}

sim_destroy :: proc(s: ^Sim) {
    ve.campaign_destroy(&s.c)
    delete(s.cmds); delete(s.battles); delete(s.visited); delete(s.bad); delete(s.last_team)
}

bad :: proc(s: ^Sim, format: string, args: ..any) {
    if len(s.bad) < 10 { append(&s.bad, fmt.aprintf(format, ..args)) }
}

// Jobs posted in a town this week: caravans to other towns, paid by the
// road days and the worst danger on the way.
contracts_at :: proc(s: ^Sim, node: int) -> (offer: [CONTRACTS]Contract) {
    c := &s.c
    for &o in offer { o.to = -1 }
    if c.world.nodes[node].kind != .Town { return }
    r := ve.rng_make(s.seed ~ u64(node + 1) * 0x9E3779B97F4A7C15 ~ u64(c.day / 7 + 1) * 0xD1B54A32D192ED03)
    towns := make([dynamic]int, context.temp_allocator)
    for nd, i in c.world.nodes { if i != node && nd.kind == .Town { append(&towns, i) } }
    for &o in offer {
        if len(towns) == 0 { break }
        j := ve.rng_range_i(&r, 0, len(towns) - 1)
        to := towns[j]
        unordered_remove(&towns, j)
        path, days, ok := ve.overworld_route(&c.world, node, to, context.temp_allocator)
        if !ok || days > CONTRACT_DAYS { continue }
        worst := 0
        for n in path { worst = max(worst, c.world.nodes[n].danger) }
        o = {to = to, pay = 18 * days + 10 * worst + ve.rng_range_i(&r, 0, 10), days = days}
    }
    return
}

// Apply one command (the autopilot's or the player's); false when refused.
apply :: proc(s: ^Sim, cmd: Command) -> bool {
    c := &s.c
    ok := false
    switch cmd.kind {
    case .Buy: ok = ve.campaign_buy(c, ve.Good(cmd.a), cmd.b)
    case .Sell: ok = ve.campaign_sell(c, ve.Good(cmd.a), cmd.b)
    case .Hire:
        ok = ve.campaign_hire(c, cmd.a)
        if ok { s.hired += 1 }
    case .Travel: ok = ve.campaign_set_route(c, cmd.a)
    case .Contract:
        offer := contracts_at(s, c.at)
        if s.job.to < 0 && !ve.campaign_travelling(c) && cmd.a >= 0 && cmd.a < CONTRACTS && offer[cmd.a].to >= 0 {
            s.job = offer[cmd.a]
            ok = ve.campaign_set_route(c, s.job.to)
        }
    case .Day:
        from := c.at
        before := len(c.roster)
        danger := ve.campaign_day(c)
        s.deserted += max(0, before - len(c.roster))
        if c.at != from {
            if ve.overworld_road(&c.world, from, c.at) < 0 { bad(s, "day %d: jumped %d -> %d off the roads", c.day, from, c.at) }
            s.visited[c.at] = true
            if c.at == s.job.to && !ve.campaign_travelling(c) {
                ve.campaign_reward(c, s.job.pay)
                s.job = {to = -1}
                s.jobs_done += 1
            }
        }
        if danger > 0 && len(c.roster) > 0 { fight(s, danger) }
        ok = true
    }
    if ok { append(&s.cmds, cmd) }
    check(s)
    return ok
}

BATTLE_W :: 14
BATTLE_H :: 10
BATTLE_MAX_PHASES :: 120

raiders :: proc(danger: int) -> int { return min(1 + (danger + 1) / 2, 4) }

// The company breaks off when it is down to fewer than half its fighters
// and outnumbered: the survivors flee the field.
must_flee :: proc(b: ^ve.Squad_Battle, start: int) -> bool {
    ours, theirs := 0, 0
    for u in b.units {
        if !u.alive { continue }
        if u.team == 0 { ours += 1 } else { theirs += 1 }
    }
    return ours * 2 < start && ours < theirs
}

// Set up a road ambush on the squad tactics layer: the company's first six
// (team 0, west edge) against raiders (team 1, east edge; more and tougher
// on dangerous roads) among carts, walls and rocks. Caller destroys.
battle_make :: proc(members: []ve.Campaign_Member, danger: int, seed: u64) -> ^ve.Squad_Battle {
    b := new(ve.Squad_Battle)
    W, H :: BATTLE_W, BATTLE_H
    ve.squad_battle_init(b, W, H, seed)
    br := ve.rng_make(seed ~ 0xA5A5)
    for _ in 0 ..< 9 {
        p := [2]int{ve.rng_range_i(&br, 3, W - 4), ve.rng_range_i(&br, 0, H - 1)}
        full := ve.rng_chance(&br, 0.3)
        ve.squad_map_set_obstacle(&b.m, p, full ? .Full : .Half, full ? 0 : 12)
    }
    n := min(len(members), 6)
    for i in 0 ..< n {
        m := members[i]
        ve.squad_add_unit(b, {name = member_name(m), team = 0, tile = {i % 2, 1 + i * (H - 2) / max(n, 1)}, hp = m.hp, hp_max = m.hp_max, aim = int(m.stats[0]) + m.level * 2, mobility = int(m.stats[1]), damage = {int(m.stats[2]), int(m.stats[3])}, blasts = member_class(m) == 3 ? 1 : 0})
    }
    foes := raiders(danger)
    for i in 0 ..< foes {
        hp := 5 + danger + ve.rng_range_i(&br, 0, 2)
        ve.squad_add_unit(b, {name = "Raider", team = 1, tile = {W - 1 - i % 2, 1 + i * (H - 2) / foes}, hp = hp, aim = 50 + danger * 2, mobility = 6, damage = {2, 3 + danger / 3}})
    }
    ve.squad_battle_start(b, 2)
    return b
}

// A road ambush, fought out by the AI on both sides; hp, deaths, loot and
// experience go back into the campaign. A lost (or stalled) fight: the
// survivors flee and drop a third of the purse.
fight :: proc(s: ^Sim, danger: int) {
    c := &s.c
    seed := ve.rng_next(&c.rng)
    clear(&s.last_team)
    append(&s.last_team, ..c.roster[:])
    s.last_seed, s.last_danger = seed, danger
    b := battle_make(c.roster[:], danger, seed)
    defer { ve.squad_battle_destroy(b); free(b) }
    start := min(len(c.roster), 6)
    for phase := 0; phase < BATTLE_MAX_PHASES && ve.squad_winner(b) < 0 && !must_flee(b, start); phase += 1 { ve.squad_ai_phase(b) }
    w := ve.squad_winner(b)
    hp_after := make([]int, len(c.roster), context.temp_allocator)
    for m, i in c.roster { hp_after[i] = m.hp }
    lost, down, foes := 0, 0, 0
    for u, i in b.units {
        if u.team == 0 {
            hp_after[i] = u.alive ? u.hp : 0
            if !u.alive { lost += 1 }
        } else {
            foes += 1
            if !u.alive { down += 1 }
        }
    }
    loot := w == 0 ? 10 * danger + 5 * down : -c.gold / 3
    ve.campaign_battle_result(c, hp_after, loot, w == 0 ? 35 + 10 * danger : 10)
    if w == 0 { c.cargo[.Hides] += down }
    s.lost += lost
    append(&s.battles, Battle_Report{day = c.day, node = c.at, danger = danger, enemies = foes, foes_down = down, lost = lost, won = w == 0, rounds = b.turn.round})
}

check :: proc(s: ^Sim) {
    c := &s.c
    if c.gold < 0 { bad(s, "day %d: gold %d", c.day, c.gold) }
    for g in ve.Good { if c.cargo[g] < 0 { bad(s, "day %d: cargo %v %d", c.day, g, c.cargo[g]) } }
    if len(c.roster) > 8 { bad(s, "roster of %d", len(c.roster)) }
    for m in c.roster {
        if m.morale < 0 || m.morale > 100 || m.hp < 1 || m.hp > m.hp_max { bad(s, "day %d: %s hp %d/%d morale %d", c.day, member_name(m), m.hp, m.hp_max, m.morale) }
    }
}

// The autopilot's choices for today, then the day itself: in a town it
// sells the hides, takes the best-paid job per day on the road (else walks
// to the nearest town not seen lately), buys food for the march and hires
// while the purse covers two weeks of costs.
autopilot_day :: proc(s: ^Sim) {
    c := &s.c
    hp, hp_max := 0, 0
    for m in c.roster { hp += m.hp; hp_max += m.hp_max }
    resting := hp * 10 < hp_max * 7 // under 70 %: rest in town before the next job
    if !ve.campaign_travelling(c) && c.world.nodes[c.at].kind == .Town {
        if c.cargo[.Hides] > 0 { apply(s, {kind = .Sell, a = int(ve.Good.Hides), b = c.cargo[.Hides]}) }
        if s.job.to < 0 && !resting {
            offer := contracts_at(s, c.at)
            best, best_v := -1, f32(0)
            for o, i in offer {
                if o.to < 0 { continue }
                v := f32(o.pay) / f32(o.days + 1) - (s.visited[o.to] ? 0 : -2)
                if v > best_v { best, best_v = i, v }
            }
            if best >= 0 { apply(s, {kind = .Contract, a = best}) }
        }
        if !ve.campaign_travelling(c) && !resting {
            target, best_d := -1, max(int)
            for nd, i in c.world.nodes {
                if i == c.at || nd.kind != .Town { continue }
                _, d, ok := ve.overworld_route(&c.world, c.at, i, context.temp_allocator)
                if ok && d < best_d { target, best_d = i, d }
            }
            if target >= 0 { apply(s, {kind = .Travel, a = target}) }
        }
        week := ve.campaign_wages(c) + len(c.roster) * 7 * ve.market_price(&c.markets[c.at], .Food)
        for m, i in ve.campaign_recruits(c, c.at) {
            if len(c.roster) >= 6 || m.hp_max <= 0 { continue }
            if c.gold >= m.wage * c.hire_fee + 2 * week { apply(s, {kind = .Hire, a = i}) }
        }
    }
    stock_up(s)
    apply(s, {kind = .Day})
}

// Food for the march to the end of the route (and three days over), bought
// in any town the company stands in, as far as stock and purse allow.
stock_up :: proc(s: ^Sim) {
    c := &s.c
    if c.world.nodes[c.at].kind != .Town { return }
    if ve.campaign_travelling(c) && c.road_left < c.world.roads[ve.overworld_road(&c.world, c.at, c.route[0])].days { return } // already left
    days := 3
    if len(c.route) > 0 { _, days, _ = ve.overworld_route(&c.world, c.at, c.route[len(c.route) - 1], context.temp_allocator) }
    want := min(len(c.roster) * (days + 3) - c.cargo[.Food], c.markets[c.at].stock[.Food])
    for want > 0 {
        if apply(s, {kind = .Buy, a = int(ve.Good.Food), b = want}) { break }
        want /= 2 // what the purse allows
    }
}

sim_run :: proc(s: ^Sim, days := DAYS) {
    for s.c.day < days && len(s.c.roster) > 0 { autopilot_day(s) }
}

// The save: the campaign plus the contract in hand.
sim_write :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    ve.campaign_write(&s.c, w)
    for v in ([?]int{s.job.to, s.job.pay, s.job.days, s.jobs_done}) { ve.ser_write_i32(w, i32(v)) }
}

sim_load :: proc(s: ^Sim, data: []u8) -> bool {
    tail :: 16
    if len(data) < tail || !ve.campaign_load(&s.c, data[:len(data) - tail]) { return false }
    r := ve.ser_reader(data[len(data) - tail:])
    s.job.to, s.job.pay = int(ve.ser_read_i32(&r)), int(ve.ser_read_i32(&r))
    s.job.days, s.jobs_done = int(ve.ser_read_i32(&r)), int(ve.ser_read_i32(&r))
    return true
}

sim_hash :: proc(s: ^Sim) -> u64 {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_write(s, &w)
    return ve.ser_hash(w.buf[:])
}
