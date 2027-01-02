package card_battle

// The rules: cards, enemies with shown intents, turns, rewards, the autopilot,
// invariants, save / load and the state hash. No SDL here.

import ve "voidengine:core"

Card :: enum u16 { Strike, Guard, Cleave, Heavy, Focus, Ember, Brace, Mend, Weaken, Twin }

Card_Def :: struct {
    name:    string,
    text:    string,
    cost:    int,
    dmg:     int,
    hits:    int, // 0 = 1
    block:   int,
    draw:    int,
    heal:    int,
    burn:    int,
    weak:    int,
    all:     bool, // every enemy
    exhaust: bool,
}

CARDS := [Card]Card_Def{
    .Strike = {name = "Strike", text = "Deal 6.", cost = 1, dmg = 6},
    .Guard  = {name = "Guard", text = "Block 5.", cost = 1, block = 5},
    .Cleave = {name = "Cleave", text = "Deal 5 to all.", cost = 1, dmg = 5, all = true},
    .Heavy  = {name = "Heavy Blow", text = "Deal 14.", cost = 2, dmg = 14},
    .Focus  = {name = "Focus", text = "Draw 2. Exhaust.", cost = 0, draw = 2, exhaust = true},
    .Ember  = {name = "Ember", text = "Deal 3. Burn 4.", cost = 1, dmg = 3, burn = 4},
    .Brace  = {name = "Brace", text = "Block 9. Draw 1.", cost = 2, block = 9, draw = 1},
    .Mend   = {name = "Mend", text = "Heal 6. Exhaust.", cost = 1, heal = 6, exhaust = true},
    .Weaken = {name = "Weaken", text = "Weak 2: hits 25% less.", cost = 1, weak = 2},
    .Twin   = {name = "Twin Cut", text = "Deal 4 twice.", cost = 1, dmg = 4, hits = 2},
}

card_def :: proc(id: u16) -> Card_Def { return CARDS[Card(id)] }
card_targets :: proc(id: u16) -> bool { d := card_def(id); return !d.all && (d.dmg > 0 || d.burn > 0 || d.weak > 0) }

Intent_Kind :: enum u8 { Attack, Block, Buff }
Intent :: struct { kind: Intent_Kind, value: int, hits: int }

Foe :: enum u8 { Slime, Cultist, Brute }
Foe_Def :: struct { name: string, hp: int, pattern: []Intent }

FOES := [Foe]Foe_Def{
    .Slime   = {name = "Bog Slime", hp = 22, pattern = {{.Attack, 7, 1}, {.Block, 6, 0}, {.Attack, 4, 2}}},
    .Cultist = {name = "Ash Cultist", hp = 30, pattern = {{.Buff, 3, 0}, {.Attack, 5, 1}, {.Attack, 5, 1}}},
    .Brute   = {name = "Kiln Brute", hp = 66, pattern = {{.Attack, 13, 1}, {.Block, 10, 0}, {.Attack, 6, 2}, {.Buff, 3, 0}}},
}

FIGHTS := [][]Foe{{.Slime, .Slime}, {.Cultist, .Slime}, {.Brute}}

Enemy :: struct {
    foe:      Foe,
    hp, max:  int,
    block:    int,
    burn:     int,
    weak:     int,
    strength: int,
    intent:   int, // index into the pattern
    alive:    bool,
}

Phase :: enum u8 { Player, Reward, Won, Lost }

MAX_ENEMIES :: 3
HAND :: 5
ENERGY :: 3
START_DECK := []u16{0, 0, 0, 0, 0, 1, 1, 1, 1, 5}

Sim :: struct {
    seed:      u64,
    rng:       ve.Rng,
    deck:      ve.Card_Deck,
    energy:    ve.Card_Energy,
    hp, max:   int,
    block:     int,
    fight:     int,
    turn:      int,
    enemies:   [MAX_ENEMIES]Enemy,
    n_enemies: int,
    phase:     Phase,
    offer:     [3]u16,
    actions:   int,
    deck_size: int, // cards the deck owns (conservation check)
    dealt:     int, // damage dealt in total
    taken:     int,
}

sim_init :: proc(s: ^Sim, seed: u64) {
    s^ = {}
    s.seed = seed
    s.rng = ve.rng_make(seed ~ 0x9e3779b97f4a7c15)
    s.deck = ve.card_deck_make(START_DECK, seed)
    s.deck_size = len(START_DECK)
    s.energy.max = ENERGY
    s.hp, s.max = 64, 64
    fight_start(s, 0)
}

sim_destroy :: proc(s: ^Sim) { ve.card_deck_destroy(&s.deck) }

fight_start :: proc(s: ^Sim, f: int) {
    s.fight = f
    s.turn = 0
    s.n_enemies = len(FIGHTS[f])
    for foe, i in FIGHTS[f] {
        d := FOES[foe]
        hp := d.hp + ve.rng_range_i(&s.rng, -2, 2)
        s.enemies[i] = {foe = foe, hp = hp, max = hp, alive = true, intent = ve.rng_range_i(&s.rng, 0, len(d.pattern) - 1)}
    }
    for i in s.n_enemies ..< MAX_ENEMIES { s.enemies[i] = {} }
    ve.card_deck_reset(&s.deck)
    s.phase = .Player
    turn_start(s)
}

turn_start :: proc(s: ^Sim) {
    s.turn += 1
    s.block = 0
    ve.card_energy_refill(&s.energy)
    ve.card_draw(&s.deck, HAND)
}

intent_of :: proc(e: ^Enemy) -> Intent { p := FOES[e.foe].pattern; return p[e.intent % len(p)] }

// What an attack intent will really hit for (strength, weak).
intent_damage :: proc(e: ^Enemy) -> int {
    it := intent_of(e)
    if it.kind != .Attack { return 0 }
    d := it.value + e.strength
    if e.weak > 0 { d = d * 3 / 4 }
    return max(d, 0)
}

incoming :: proc(s: ^Sim) -> int {
    n := 0
    for &e in s.enemies[:s.n_enemies] {
        if !e.alive { continue }
        it := intent_of(&e)
        if it.kind == .Attack { n += intent_damage(&e) * max(it.hits, 1) }
    }
    return n
}

hit_enemy :: proc(s: ^Sim, e: ^Enemy, dmg: int) {
    d := dmg
    if e.block > 0 { a := min(e.block, d); e.block -= a; d -= a }
    e.hp -= d
    s.dealt += d
    if e.hp <= 0 { e.hp = 0; e.alive = false }
}

alive_count :: proc(s: ^Sim) -> int {
    n := 0
    for &e in s.enemies[:s.n_enemies] { if e.alive { n += 1 } }
    return n
}

// Can the hand card at `hi` be played on `target` (ignored when it needs none)?
can_play :: proc(s: ^Sim, hi: int, target: int) -> bool {
    if s.phase != .Player || hi < 0 || hi >= ve.card_count(&s.deck, .Hand) { return false }
    id := s.deck.piles[.Hand][hi]
    if card_def(id).cost > s.energy.cur { return false }
    if card_targets(id) { return target >= 0 && target < s.n_enemies && s.enemies[target].alive }
    return true
}

play :: proc(s: ^Sim, hi: int, target: int) -> bool {
    if !can_play(s, hi, target) { return false }
    id := s.deck.piles[.Hand][hi]
    d := card_def(id)
    ve.card_energy_spend(&s.energy, d.cost)
    ve.card_play(&s.deck, hi, d.exhaust ? .Exhaust : .Discard)
    for _ in 0 ..< max(d.hits, 1) {
        if d.dmg > 0 {
            if d.all { for &e in s.enemies[:s.n_enemies] { if e.alive { hit_enemy(s, &e, d.dmg) } } } else if s.enemies[target].alive { hit_enemy(s, &s.enemies[target], d.dmg) }
        }
    }
    if d.burn > 0 && s.enemies[target].alive { s.enemies[target].burn += d.burn }
    if d.weak > 0 { s.enemies[target].weak += d.weak }
    s.block += d.block
    s.hp = min(s.hp + d.heal, s.max)
    if d.draw > 0 { ve.card_draw(&s.deck, d.draw) }
    s.actions += 1
    if alive_count(s) == 0 { fight_won(s) }
    return true
}

fight_won :: proc(s: ^Sim) {
    ve.card_discard_hand(&s.deck)
    if s.fight + 1 >= len(FIGHTS) { s.phase = .Won; return }
    s.phase = .Reward
    pool := []u16{2, 3, 4, 5, 6, 7, 8, 9}
    picked: [3]u16
    for i in 0 ..< 3 {
        for {
            c := pool[ve.rng_range_i(&s.rng, 0, len(pool) - 1)]
            dup := false
            for j in 0 ..< i { if picked[j] == c { dup = true } }
            if !dup { picked[i] = c; break }
        }
    }
    s.offer = picked
}

// Take offer `i` (or -1 to skip) and start the next fight.
take_reward :: proc(s: ^Sim, i: int) -> bool {
    if s.phase != .Reward { return false }
    if i >= 0 && i < 3 { ve.card_gain(&s.deck, s.offer[i]); s.deck_size += 1 }
    s.actions += 1
    fight_start(s, s.fight + 1)
    return true
}

end_turn :: proc(s: ^Sim) -> bool {
    if s.phase != .Player { return false }
    ve.card_discard_hand(&s.deck)
    for &e in s.enemies[:s.n_enemies] {
        if !e.alive { continue }
        if e.burn > 0 { hit_enemy(s, &e, e.burn); e.burn -= 1 }
        if !e.alive { continue }
        e.block = 0
        it := intent_of(&e)
        switch it.kind {
        case .Attack:
            for _ in 0 ..< max(it.hits, 1) {
                d := intent_damage(&e)
                a := min(s.block, d); s.block -= a; d -= a
                s.hp -= d
                s.taken += d
            }
        case .Block: e.block += it.value
        case .Buff: e.strength += it.value
        }
        if e.weak > 0 { e.weak -= 1 }
        e.intent += 1
    }
    s.actions += 1
    if alive_count(s) == 0 { fight_won(s); return true }
    if s.hp <= 0 { s.hp = 0; s.phase = .Lost; return true }
    turn_start(s)
    return true
}

// ---------------------------------------------------------------------------
// Autopilot: one action per call (a card, the end of the turn or a reward).
// ---------------------------------------------------------------------------

Plan :: struct { hand: int, target: int, end: bool, reward: int, score: f32 }

best_target :: proc(s: ^Sim, dmg: int) -> int {
    best, best_score := -1, f32(-1e9)
    for &e, i in s.enemies[:s.n_enemies] {
        if !e.alive { continue }
        eff := e.hp + e.block
        sc := f32(intent_damage(&e)) * 2 - f32(eff) * 0.5
        if dmg >= eff { sc += 100 } // a kill
        if sc > best_score { best, best_score = i, sc }
    }
    return best
}

ai_plan :: proc(s: ^Sim) -> Plan {
    if s.phase == .Reward {
        // prefer damage early, defence for the brute
        order := []Card{.Heavy, .Twin, .Cleave, .Brace, .Ember, .Focus, .Weaken, .Mend}
        for c in order { for o, i in s.offer { if Card(o) == c { return {reward = i} } } }
        return {reward = 0}
    }
    need := max(incoming(s) - s.block, 0)
    best := Plan{end = true, score = 0.1}
    for id, hi in s.deck.piles[.Hand] {
        d := card_def(id)
        if d.cost > s.energy.cur { continue }
        dmg := d.dmg * max(d.hits, 1)
        t := card_targets(id) ? best_target(s, dmg) : -1
        if card_targets(id) && t < 0 { continue }
        sc := f32(0)
        if dmg > 0 {
            if d.all {
                for &e in s.enemies[:s.n_enemies] { if e.alive { sc += f32(min(dmg, e.hp + e.block)) ; if dmg >= e.hp + e.block { sc += 12 } } }
            } else {
                e := &s.enemies[t]
                sc += f32(min(dmg, e.hp + e.block))
                if dmg >= e.hp + e.block { sc += 12 + f32(intent_damage(e)) }
            }
        }
        if d.block > 0 { sc += f32(min(d.block, need)) * 1.3 + 0.5 }
        if d.burn > 0 { sc += f32(d.burn) * 1.5 }
        if d.weak > 0 && t >= 0 { sc += f32(intent_damage(&s.enemies[t])) * 0.5 + 0.5 }
        if d.draw > 0 { sc += f32(d.draw) * 3 }
        if d.heal > 0 { sc += f32(min(d.heal, s.max - s.hp)) * 0.8 }
        sc /= f32(max(d.cost, 1)) * 0.5 + 0.5
        if sc > best.score { best = {hand = hi, target = t, score = sc} }
    }
    return best
}

ai_step :: proc(s: ^Sim) -> bool {
    p := ai_plan(s)
    switch s.phase {
    case .Reward: return take_reward(s, p.reward)
    case .Player: if p.end { return end_turn(s) }; return play(s, p.hand, p.target)
    case .Won, .Lost: return false
    }
    return false
}

// Invariants after every action.
sim_check :: proc(s: ^Sim) -> (bool, string) {
    if ve.card_deck_total(&s.deck) != s.deck_size { return false, "card count changed" }
    if ve.card_count(&s.deck, .Hand) > s.deck.hand_max { return false, "hand over its limit" }
    if s.energy.cur < 0 || s.energy.cur > s.energy.max { return false, "energy out of range" }
    if s.hp < 0 || s.hp > s.max { return false, "hp out of range" }
    for &e in s.enemies[:s.n_enemies] {
        if e.hp < 0 || e.hp > e.max || e.alive != (e.hp > 0) { return false, "enemy hp out of range" }
    }
    if s.phase == .Player && alive_count(s) == 0 { return false, "fight not closed" }
    return true, ""
}

sim_save :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    ve.card_deck_save(&s.deck, w)
    for v in s.rng.s { ve.ser_write_u64(w, v) }
    for v in ([?]int{s.energy.cur, s.energy.max, s.hp, s.max, s.block, s.fight, s.turn, s.n_enemies, int(s.phase), s.actions, s.deck_size, s.dealt, s.taken}) { ve.ser_write_i32(w, i32(v)) }
    for o in s.offer { ve.ser_write_u16(w, o) }
    for &e in s.enemies {
        ve.ser_write_u8(w, u8(e.foe))
        for v in ([?]int{e.hp, e.max, e.block, e.burn, e.weak, e.strength, e.intent}) { ve.ser_write_i32(w, i32(v)) }
        ve.ser_write_bool(w, e.alive)
    }
}

sim_load :: proc(s: ^Sim, data: []u8) -> bool {
    r := ve.ser_reader(data)
    if !ve.card_deck_load(&s.deck, &r) { return false }
    for &v in s.rng.s { v = ve.ser_read_u64(&r) }
    vals: [13]int
    for &v in vals { v = int(ve.ser_read_i32(&r)) }
    s.energy.cur, s.energy.max, s.hp, s.max, s.block, s.fight, s.turn = vals[0], vals[1], vals[2], vals[3], vals[4], vals[5], vals[6]
    s.n_enemies, s.phase, s.actions, s.deck_size, s.dealt, s.taken = vals[7], Phase(vals[8]), vals[9], vals[10], vals[11], vals[12]
    for &o in s.offer { o = ve.ser_read_u16(&r) }
    for &e in s.enemies {
        e.foe = Foe(ve.ser_read_u8(&r))
        ev: [7]int
        for &v in ev { v = int(ve.ser_read_i32(&r)) }
        e.hp, e.max, e.block, e.burn, e.weak, e.strength, e.intent = ev[0], ev[1], ev[2], ev[3], ev[4], ev[5], ev[6]
        e.alive = ve.ser_read_bool(&r)
    }
    return !r.err && r.pos == len(r.data) && s.n_enemies <= MAX_ENEMIES && s.fight < len(FIGHTS)
}

sim_hash :: proc(s: ^Sim) -> u64 {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_save(s, &w)
    return ve.ser_hash(w.buf[:])
}
