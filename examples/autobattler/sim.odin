package autobattler

// The game: four players, 20 health each. Every round has a shop phase
// (gold, five offers, buy / sell / bench / reroll / ready) and a battle
// phase: players are paired, each pair's boards fight on their own (the
// units choose their targets and move and attack by themselves), the loser
// loses health for what survived. Three copies of a unit of one star merge
// into the next star. Two units of a trait on the board turn its bonus on.
// The last player standing wins.
//
// The server owns Match (online.odin); a battle is a pure function of the
// two boards and a seed (battle_run), so a client replays the battle it is
// shown and checks its result hash against the server's.

import "core:fmt"
import ve "voidengine:core"

HZ :: 60
DT :: f32(1.0 / 60)
PLAYERS :: 4
START_HP :: 30
SHOP_SLOTS :: 5
BENCH :: 6
BOARD_W :: 7
BOARD_D :: 3 // rows a side owns
SHOP_TIME :: f32(20)
REROLL_COST :: 1
MAX_STAR :: 3
BATTLE_STEP :: f32(0.1)
BATTLE_MAX :: 400 // steps (40 s)
MOVE_EVERY :: 5   // steps between moves
ROUND_CAP :: 40

Trait :: enum u8 { Iron, Ember, Wild }
TRAIT_NAME := [Trait]string{.Iron = "Iron", .Ember = "Ember", .Wild = "Wild"}
TRAIT_COL := [Trait][3]u8{.Iron = {170, 180, 196}, .Ember = {255, 130, 60}, .Wild = {120, 210, 110}}

Unit_Def :: struct {
    name:  string,
    tier:  int,
    hp:    f32,
    atk:   f32,
    range: int,
    cool:  f32, // seconds between attacks
    trait: Trait,
}

UNITS := [?]Unit_Def{
    {"Squire", 1, 62, 6, 1, 1.0, .Iron},
    {"Archer", 1, 40, 7, 3, 1.2, .Wild},
    {"Cinderling", 1, 46, 6, 2, 1.0, .Ember},
    {"Hound", 1, 52, 6, 1, 0.8, .Wild},
    {"Knight", 2, 100, 9, 1, 1.1, .Iron},
    {"Pyromancer", 2, 62, 12, 3, 1.4, .Ember},
    {"Ranger", 2, 68, 10, 3, 1.1, .Wild},
    {"Warden", 3, 160, 13, 1, 1.2, .Iron},
    {"Phoenix", 3, 104, 17, 2, 1.2, .Ember},
}
KINDS :: len(UNITS)

Piece :: struct {
    kind: u8, // index into UNITS
    star: u8, // 1 .. MAX_STAR (0: empty)
}

Player :: struct {
    hp:      int,
    gold:    int,
    shop:    [SHOP_SLOTS]i8, // kind or -1
    board:   [dynamic]Piece,
    bench:   [BENCH]Piece,
    ready:   bool,
    alive:   bool,
    place:   int, // finishing place (1 best), 0 while in
    wins, losses: int,
    rng:     ve.Rng,
    last_opp: int,
    last_won: int, // 1 won, 0 draw, -1 lost (last battle)
}

Phase :: enum u8 { Shop, Battle, Over }

Event :: enum u8 { Buy, Sell, Merge, Reroll, Deny, Ready, Battle, Hit, Fall, Won_Round, Lost_Round, Out, Won, Lost }

Match :: struct {
    seed:    u64,
    round:   int,
    phase:   Phase,
    timer:   f32,
    players: [PLAYERS]Player,
    pairs:   [PLAYERS]int, // opponent of each player this round (ghost: the same board of another)
    battles: [PLAYERS]Battle_Result,
    winner:  int,
    events:  [PLAYERS]bit_set[Event],
    out_order: int,
}

board_cap :: proc(round: int) -> int { return min(2 + round / 2, BOARD_W) }

match_init :: proc(m: ^Match, seed: u64) {
    m.seed = seed
    m.winner = -1
    for &p, i in m.players {
        p.hp, p.alive, p.last_opp = START_HP, true, -1
        p.rng = ve.rng_make(ve.rng_seed_derive(seed, u64(100 + i)))
    }
    round_start(m)
}

match_destroy :: proc(m: ^Match) {
    for &p in m.players { delete(p.board) }
}

TIER_ODDS := [4][3]int{{100, 0, 0}, {70, 30, 0}, {50, 38, 12}, {35, 40, 25}}

shop_roll :: proc(m: ^Match, p: ^Player) {
    odds := TIER_ODDS[min(m.round / 3, 3)]
    for &s in p.shop {
        r := ve.rng_range_i(&p.rng, 0, 99)
        tier := r < odds[0] ? 1 : (r < odds[0] + odds[1] ? 2 : 3)
        n := 0
        for d in UNITS { if d.tier == tier { n += 1 } }
        k := ve.rng_range_i(&p.rng, 0, n - 1)
        for d, i in UNITS {
            if d.tier != tier { continue }
            if k == 0 { s = i8(i); break }
            k -= 1
        }
    }
}

round_start :: proc(m: ^Match) {
    m.round += 1
    m.phase = .Shop
    m.timer = SHOP_TIME
    for &p in m.players {
        if !p.alive { continue }
        p.gold += 5 + min(p.gold / 10, 3) + (m.round == 1 ? -1 : 0)
        p.ready = false
        shop_roll(m, &p)
    }
}

piece_cost :: proc(pc: Piece) -> int {
    c := UNITS[pc.kind].tier
    for _ in 1 ..< int(pc.star) { c *= 3 }
    return c
}

// Three of a kind and star merge (on the board and the bench), repeatedly.
merge :: proc(m: ^Match, pi: int) -> bool {
    p := &m.players[pi]
    merged := false
    for {
        done := true
        for k in 0 ..< KINDS {
            for st in u8(1) ..< MAX_STAR {
                n := 0
                for pc in p.board { if int(pc.kind) == k && pc.star == st { n += 1 } }
                for pc in p.bench { if int(pc.kind) == k && pc.star == st { n += 1 } }
                if n < 3 { continue }
                // keep the first on the board (else the bench), drop two more
                kept := false
                left := 2
                for &pc in p.board {
                    if int(pc.kind) != k || pc.star != st { continue }
                    if !kept { pc.star += 1; kept = true } else if left > 0 { pc.star = 0; left -= 1 }
                }
                for &pc in p.bench {
                    if int(pc.kind) != k || pc.star != st { continue }
                    if !kept { pc.star += 1; kept = true } else if left > 0 { pc = {}; left -= 1 }
                }
                for i := len(p.board) - 1; i >= 0; i -= 1 { if p.board[i].star == 0 { ordered_remove(&p.board, i) } }
                done, merged = false, true
            }
        }
        if done { break }
    }
    if merged { m.events[pi] += {.Merge} }
    return merged
}

Cmd_Kind :: enum u8 { None, Buy, Sell, Toggle, Reroll, Ready }

// A command (from a client, a bot or the window): slot is the shop slot
// (Buy), or a roster index (Sell, Toggle: the board first, then the bench).
Cmd :: struct {
    kind: Cmd_Kind,
    slot: u8,
}

bench_free :: proc(p: ^Player) -> int {
    for pc, i in p.bench { if pc.star == 0 { return i } }
    return -1
}

roster_len :: proc(p: ^Player) -> int { return len(p.board) + BENCH }

// The piece at a roster index (nil when empty).
roster_at :: proc(p: ^Player, i: int) -> ^Piece {
    if i < len(p.board) { return &p.board[i] }
    b := i - len(p.board)
    if b < 0 || b >= BENCH || p.bench[b].star == 0 { return nil }
    return &p.bench[b]
}

cmd_apply :: proc(m: ^Match, pi: int, c: Cmd) -> bool {
    p := &m.players[pi]
    if m.phase != .Shop || !p.alive { return false }
    ok := false
    switch c.kind {
    case .None:
    case .Buy:
        if int(c.slot) >= SHOP_SLOTS || p.shop[c.slot] < 0 { break }
        k := p.shop[c.slot]
        cost := UNITS[k].tier
        if p.gold < cost { break }
        pc := Piece{kind = u8(k), star = 1}
        if len(p.board) < board_cap(m.round) {
            append(&p.board, pc)
        } else if b := bench_free(p); b >= 0 {
            p.bench[b] = pc
        } else {
            // a full bench still buys the third copy (it merges at once)
            n := 0
            for q in p.board { if q.kind == pc.kind && q.star == 1 { n += 1 } }
            for q in p.bench { if q.kind == pc.kind && q.star == 1 { n += 1 } }
            if n < 2 { break }
            append(&p.board, pc)
            p.gold -= cost
            p.shop[c.slot] = -1
            merge(m, pi)
            for len(p.board) > board_cap(m.round) { b := bench_free(p); if b < 0 { break }; p.bench[b] = pop(&p.board) }
            ok = true
            break
        }
        p.gold -= cost
        p.shop[c.slot] = -1
        merge(m, pi)
        m.events[pi] += {.Buy}
        ok = true
    case .Sell:
        pc := roster_at(p, int(c.slot))
        if pc == nil { break }
        p.gold += piece_cost(pc^)
        if int(c.slot) < len(p.board) { ordered_remove(&p.board, int(c.slot)) } else { pc^ = {} }
        m.events[pi] += {.Sell}
        ok = true
    case .Toggle:
        i := int(c.slot)
        if i < len(p.board) {
            b := bench_free(p)
            if b < 0 { break }
            p.bench[b] = p.board[i]
            ordered_remove(&p.board, i)
            ok = true
        } else if pc := roster_at(p, i); pc != nil && len(p.board) < board_cap(m.round) {
            append(&p.board, pc^)
            pc^ = {}
            ok = true
        }
    case .Reroll:
        if p.gold < REROLL_COST { break }
        p.gold -= REROLL_COST
        shop_roll(m, p)
        m.events[pi] += {.Reroll}
        ok = true
    case .Ready:
        p.ready = true
        m.events[pi] += {.Ready}
        ok = true
    }
    if !ok && c.kind != .None { m.events[pi] += {.Deny} }
    return ok
}

// --- battles ----------------------------------------------------------------------

Fighter :: struct {
    kind:    u8,
    star:    u8,
    side:    u8,
    cell:    [2]int, // column, row (0 .. 2*BOARD_D-1; side 0 at the bottom)
    hp, max: f32,
    atk:     f32,
    armor:   f32,
    cool:    f32, // steps to the next attack
    every:   f32, // steps between attacks
    range:   int,
    burn:    f32, // steps of burning left
    burns:   bool, // its attacks burn (Ember bonus)
    target:  int,
}

Battle_Shot :: struct {
    step:     int,
    from, to: int, // fighter indices
}

Battle :: struct {
    f:      [dynamic]Fighter,
    shots:  [dynamic]Battle_Shot, // every attack (for drawing)
    frames: [dynamic][dynamic]Fighter_Frame, // per step: where everyone stood (for drawing)
    steps:  int,
    record: bool,
}

Fighter_Frame :: struct {
    cell: [2]int,
    hp:   f32,
}

Battle_Result :: struct {
    winner: int, // 0, 1 (sides) or -1 draw
    left:   [2]int, // tier x star sum of the survivors
    steps:  int,
    hash:   u64,
}

traits_of :: proc(board: []Piece) -> (n: [Trait]int) {
    seen: [KINDS]bool
    for pc in board {
        if seen[pc.kind] { continue }
        seen[pc.kind] = true
        n[UNITS[pc.kind].trait] += 1
    }
    return
}

// Formation: melee in the front row from the middle out, ranged at the back.
formation :: proc(board: []Piece, out: ^[dynamic][2]int) {
    clear(out)
    ORDER := [BOARD_W]int{3, 2, 4, 1, 5, 0, 6}
    used: [BOARD_D][BOARD_W]bool
    for pc in board {
        want := UNITS[pc.kind].range == 1 ? 0 : 2
        placed := false
        for dr in 0 ..< BOARD_D {
            r := want == 0 ? dr : BOARD_D - 1 - dr
            for c in ORDER {
                if used[r][c] { continue }
                used[r][c] = true
                append(out, [2]int{c, r})
                placed = true
                break
            }
            if placed { break }
        }
    }
}

battle_add :: proc(b: ^Battle, board: []Piece, side: u8) {
    cells: [dynamic][2]int
    defer delete(cells)
    formation(board, &cells)
    tr := traits_of(board)
    for pc, i in board {
        d := UNITS[pc.kind]
        k := f32(1)
        for _ in 1 ..< int(pc.star) { k *= 1.8 }
        f := Fighter{kind = pc.kind, star = pc.star, side = side, hp = d.hp * k, max = d.hp * k, atk = d.atk * k, range = d.range, target = -1}
        f.every = d.cool / BATTLE_STEP
        if d.trait == .Wild && tr[.Wild] >= 2 { f.every *= 0.75 }
        if d.trait == .Iron && tr[.Iron] >= 2 { f.armor = 3 }
        f.burns = d.trait == .Ember && tr[.Ember] >= 2
        f.cool = f32(i % 3) // a staggered start
        r := cells[i]
        // side 0 owns the bottom rows (front row next to the middle), side 1 the top
        f.cell = side == 0 ? [2]int{r.x, BOARD_D + r.y} : [2]int{BOARD_W - 1 - r.x, BOARD_D - 1 - r.y}
        append(&b.f, f)
    }
}

cheb :: proc "contextless" (a, b: [2]int) -> int { return max(abs(a.x - b.x), abs(a.y - b.y)) }

battle_occupied :: proc(b: ^Battle, c: [2]int) -> bool {
    for &f in b.f { if f.hp > 0 && f.cell == c { return true } }
    return false
}

battle_destroy :: proc(b: ^Battle) {
    delete(b.f)
    delete(b.shots)
    for fr in b.frames { delete(fr) }
    delete(b.frames)
}

// The whole fight; deterministic from the boards and the seed.
battle_run :: proc(b: ^Battle, a_board, b_board: []Piece, seed: u64) -> (res: Battle_Result) {
    battle_add(b, a_board, 0)
    battle_add(b, b_board, 1)
    r := ve.rng_make(seed)
    step := 0
    for ; step < BATTLE_MAX; step += 1 {
        if b.record {
            fr := make([dynamic]Fighter_Frame, len(b.f))
            for f, i in b.f { fr[i] = {f.cell, f.hp} }
            append(&b.frames, fr)
        }
        alive: [2]int
        for &f in b.f { if f.hp > 0 { alive[f.side] += 1 } }
        if alive[0] == 0 || alive[1] == 0 { break }
        for i in 0 ..< len(b.f) {
            f := &b.f[i]
            if f.hp <= 0 { continue }
            if f.burn > 0 { f.burn -= 1; f.hp -= 0.3 } // 3 a second
            if f.hp <= 0 { continue }
            // the nearest enemy (ties: the lower index)
            best, bd := -1, 1 << 30
            for j in 0 ..< len(b.f) {
                e := &b.f[j]
                if e.side == f.side || e.hp <= 0 { continue }
                if d := cheb(f.cell, e.cell); d < bd { best, bd = j, d }
            }
            if best < 0 { continue }
            f.target = best
            f.cool -= 1
            if bd <= f.range {
                if f.cool <= 0 {
                    e := &b.f[best]
                    crit := ve.rng_chance(&r, 0.1)
                    dmg := max(f.atk * (crit ? 1.5 : 1) - e.armor, 1)
                    e.hp -= dmg
                    if f.burns { e.burn = 30 }
                    f.cool += f.every
                    if b.record { append(&b.shots, Battle_Shot{step, i, best}) }
                }
            } else if (step + i) % MOVE_EVERY == 0 {
                // a step toward the target: the free neighbour cell nearest it
                tc := b.f[best].cell
                nb, nd := f.cell, bd
                for dy in -1 ..= 1 {
                    for dx in -1 ..= 1 {
                        c := f.cell + {dx, dy}
                        if c.x < 0 || c.y < 0 || c.x >= BOARD_W || c.y >= 2 * BOARD_D || (dx == 0 && dy == 0) { continue }
                        if battle_occupied(b, c) { continue }
                        if d := cheb(c, tc); d < nd { nb, nd = c, d }
                    }
                }
                f.cell = nb
            }
            f.cool = max(f.cool, -1)
        }
    }
    res.steps = step
    alive: [2]int
    for &f in b.f {
        if f.hp <= 0 { continue }
        alive[f.side] += 1
        res.left[f.side] += UNITS[f.kind].tier * int(f.star)
    }
    switch {
    case alive[0] > 0 && alive[1] == 0: res.winner = 0
    case alive[1] > 0 && alive[0] == 0: res.winner = 1
    case: res.winner = -1
    }
    s: ve.Ser_Writer
    defer ve.ser_writer_destroy(&s)
    for &f in b.f {
        ve.ser_write_f32(&s, f.hp)
        ve.ser_write_i32(&s, i32(f.cell.x))
        ve.ser_write_i32(&s, i32(f.cell.y))
    }
    ve.ser_write_i32(&s, i32(step))
    res.hash = ve.ser_hash(s.buf[:])
    return
}

battle_seed :: proc(m: ^Match, a: int) -> u64 { return ve.rng_seed_derive(m.seed, u64(m.round * 16 + a)) }

// Pairs for this round: the alive players in a rotating order; an odd one
// out fights a ghost (the board of another alive player).
pair_up :: proc(m: ^Match) {
    alive: [dynamic]int
    defer delete(alive)
    for &p, i in m.players { if p.alive { append(&alive, i) } }
    m.pairs = {-1, -1, -1, -1}
    n := len(alive)
    if n < 2 { return }
    // rotate: round r pairs alive[0] with alive[1 + r % (n-1)] and so on
    order := make([]int, n, context.temp_allocator)
    order[0] = alive[0]
    rest := alive[1:]
    sh := m.round % len(rest)
    for k in 0 ..< len(rest) { order[1 + k] = rest[(k + sh) % len(rest)] }
    for k := 0; k + 1 < n; k += 2 { m.pairs[order[k]] = order[k + 1]; m.pairs[order[k + 1]] = order[k] }
    if n % 2 == 1 { m.pairs[order[n - 1]] = order[0] } // a ghost of the first board
}

battles_start :: proc(m: ^Match) {
    m.phase = .Battle
    pair_up(m)
    longest := 0
    done: [PLAYERS]bool
    for i in 0 ..< PLAYERS {
        o := m.pairs[i]
        if o < 0 || done[i] { continue }
        b: Battle
        res := battle_run(&b, m.players[i].board[:], m.players[o].board[:], battle_seed(m, min(i, o)))
        battle_destroy(&b)
        m.battles[i] = res
        done[i] = true
        if m.pairs[o] == i {
            // the mirror result for the other side
            m.battles[o] = {winner = res.winner < 0 ? -1 : 1 - res.winner, left = {res.left[1], res.left[0]}, steps = res.steps, hash = res.hash}
            done[o] = true
        }
        longest = max(longest, res.steps)
        m.events[i] += {.Battle}
        m.events[o] += {.Battle}
    }
    m.timer = f32(longest) * BATTLE_STEP + 1.5
}

// Damage from the battles, eliminations, the end.
battles_end :: proc(m: ^Match) {
    for i in 0 ..< PLAYERS {
        p := &m.players[i]
        o := m.pairs[i]
        if !p.alive || o < 0 { continue }
        ghost := m.pairs[o] != i
        r := m.battles[i]
        p.last_opp = o
        switch r.winner {
        case 0: p.wins += 1; p.last_won = 1; m.events[i] += {.Won_Round}
        case 1:
            p.losses += 1
            p.last_won = -1
            p.hp -= 2 + r.left[1] / 2
            m.events[i] += {.Lost_Round}
        case: p.hp -= 1; p.last_won = 0
        }
        _ = ghost
    }
    out: [dynamic]int
    defer delete(out)
    for &p, i in m.players {
        if p.alive && p.hp <= 0 { append(&out, i) }
    }
    alive_n := 0
    for &p in m.players { if p.alive { alive_n += 1 } }
    for i in out {
        m.players[i].alive = false
        m.players[i].place = alive_n - len(out) + 1
        m.events[i] += {.Out}
    }
    left := 0
    last := -1
    for &p, i in m.players { if p.alive { left += 1; last = i } }
    if left <= 1 || m.round >= ROUND_CAP {
        if left == 0 {
            // all out at once: the most health wins
            best := -1
            for i in out { if best < 0 || m.players[i].hp > m.players[best].hp { best = i } }
            last = best
        } else if left > 1 {
            for &p, i in m.players { if p.alive && (last < 0 || p.hp > m.players[last].hp) { last = i } }
        }
        m.winner = last
        m.players[last].place = 1
        m.phase = .Over
        return
    }
    round_start(m)
}

// One server tick: the timers (the bots and clients act through cmd_apply).
match_tick :: proc(m: ^Match) {
    switch m.phase {
    case .Shop:
        m.timer -= DT
        all := true
        for &p in m.players { if p.alive && !p.ready { all = false } }
        if all || m.timer <= 0 { battles_start(m) }
    case .Battle:
        m.timer -= DT
        if m.timer <= 0 { battles_end(m) }
    case .Over:
    }
}

match_hash :: proc(m: ^Match) -> u64 {
    s: ve.Ser_Writer
    defer ve.ser_writer_destroy(&s)
    ve.ser_write_i32(&s, i32(m.round))
    ve.ser_write_i32(&s, i32(m.winner))
    for &p in m.players {
        ve.ser_write_i32(&s, i32(p.hp))
        ve.ser_write_i32(&s, i32(p.gold))
        for pc in p.board { ve.ser_write_u8(&s, pc.kind); ve.ser_write_u8(&s, pc.star) }
        for pc in p.bench { ve.ser_write_u8(&s, pc.kind); ve.ser_write_u8(&s, pc.star) }
    }
    return ve.ser_hash(s.buf[:])
}

match_check :: proc(m: ^Match) -> string {
    alive := 0
    for &p, i in m.players {
        if p.gold < 0 { return fmt.tprintf("player %d gold %d", i, p.gold) }
        if len(p.board) > board_cap(m.round) { return fmt.tprintf("player %d board over the cap", i) }
        for pc in p.board { if pc.star < 1 || pc.star > MAX_STAR || int(pc.kind) >= KINDS { return "a bad piece on a board" } }
        for pc in p.bench { if pc.star > MAX_STAR || int(pc.kind) >= KINDS { return "a bad piece on a bench" } }
        if p.alive { alive += 1 }
        if p.alive && p.hp <= 0 && m.phase == .Shop { return "a player at 0 health still in" }
    }
    if m.phase == .Over && (m.winner < 0 || m.winner >= PLAYERS) { return "over without a winner" }
    if m.phase != .Over && alive < 2 { return "fewer than two in and not over" }
    return ""
}

// --- the bots -------------------------------------------------------------------

Skill :: enum u8 {
    Good, // buys toward merges and traits, keeps interest, rerolls for copies late
    Bot,  // buys the best it can afford
    Idle, // the bad pilot: buys nothing
}

// The value of buying shop slot s for player p.
buy_value :: proc(p: ^Player, k: int, skill: Skill) -> f32 {
    d := UNITS[k]
    v := f32(d.tier) * 10
    if skill == .Good {
        copies := 0
        for pc in p.board { if int(pc.kind) == k { copies += 1 } }
        for pc in p.bench { if pc.star > 0 && int(pc.kind) == k { copies += 1 } }
        v += f32(copies) * 14
        tr := traits_of(p.board[:])
        if tr[d.trait] == 1 { v += 8 } // turns a bonus on
    }
    return v
}

// The bot's next command for player pi (Ready when it has nothing to do).
bot_cmd :: proc(m: ^Match, pi: int, skill: Skill) -> Cmd {
    p := &m.players[pi]
    if m.phase != .Shop || !p.alive || p.ready { return {} }
    if skill == .Idle { return {kind = .Ready} }
    // fill the board from the bench
    if len(p.board) < board_cap(m.round) {
        sb, sv := -1, 0
        for pc, b in p.bench { if pc.star > 0 && piece_cost(pc) > sv { sb, sv = b, piece_cost(pc) } }
        if sb >= 0 { return {kind = .Toggle, slot = u8(len(p.board) + sb)} }
    }
    keep := skill == .Good && m.round >= 6 ? 10 : 0 // interest
    best, bv := -1, f32(0)
    for s in 0 ..< SHOP_SLOTS {
        k := int(p.shop[s])
        if k < 0 || UNITS[k].tier > p.gold { continue }
        room := len(p.board) < board_cap(m.round) || bench_free(p) >= 0
        if !room { continue }
        v := buy_value(p, k, skill)
        if skill == .Good && p.gold - UNITS[k].tier < keep && v < 30 { continue }
        if skill == .Bot { best = s; break } // the plain bot takes the first it can afford
        if v > bv { best, bv = s, v }
    }
    if best >= 0 { return {kind = .Buy, slot = u8(best)} }
    // a full board and bench: sell the weakest bench piece for a better offer
    if skill == .Good && bench_free(p) < 0 {
        weak, wv := -1, 1 << 30
        for pc, b in p.bench { if pc.star > 0 && piece_cost(pc) < wv { weak, wv = b, piece_cost(pc) } }
        for s in 0 ..< SHOP_SLOTS {
            k := int(p.shop[s])
            if k >= 0 && weak >= 0 && UNITS[k].tier > wv && UNITS[k].tier <= p.gold + wv { return {kind = .Sell, slot = u8(len(p.board) + weak)} }
        }
    }
    // swap a weaker board piece for a stronger bench one
    if skill == .Good && bench_free(p) >= 0 {
        sv := 0
        for pc in p.bench { if pc.star > 0 { sv = max(sv, piece_cost(pc)) } }
        wi, wv := -1, 1 << 30
        for q, i in p.board { if piece_cost(q) < wv { wi, wv = i, piece_cost(q) } }
        if wi >= 0 && sv > wv { return {kind = .Toggle, slot = u8(wi)} }
    }
    if skill == .Good && m.round >= 3 && p.gold > keep + REROLL_COST + 2 { return {kind = .Reroll} }
    return {kind = .Ready}
}
