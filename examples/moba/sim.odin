package moba

// The match: two teams of two heroes, three lanes from the blue base (south
// west) to the red base (north east), two towers a lane a team and a nexus
// in each base. Minion waves walk every lane on a timer and fight what they
// meet (lane AI: the nearest foe within aggro range, else on along the
// lane). Heroes move, auto-attack the nearest foe and use four abilities
// from data/abilities.json (engine abilities.odin: costs, cooldowns, a cast
// time, effects that tick and modify stats); the game resolves the targets
// and the damage the kit leaves to it. Kills give experience, levels raise
// health, mana and power. The match ends when a nexus falls (or, after
// fifteen minutes, on nexus health).
//
// The server steps this World; a client draws a World of its own (`view`)
// filled from snapshots (online.odin), and the bots read either one through
// the same fields, so a bot plays the same on the server and in a client.

import "core:fmt"
import "core:math"
import ve "voidengine:core"

HZ :: 60
DT :: f32(1.0 / 60)
MAP :: f32(80)
HEROES :: 4
TOWERS :: 14 // 3 lanes x 2 tiers x 2 teams, then the two nexuses (unit indices 0 ..< TOWERS)
WAVE_EVERY :: f32(24)
FIRST_WAVE :: f32(2)
TIME_CAP :: f32(12 * 60)
FOUNTAIN_R :: f32(7)
ATTACK_RANGE :: f32(5)
ATTACK_COOL :: f32(0.8)
AGGRO :: f32(6)
TOWER_RANGE :: f32(7.5)
XP_RANGE :: f32(12)
MAX_LEVEL :: 10
FIRST_MINION_ID :: 100

ABILITIES_JSON :: #load("data/abilities.json", string)

Kind :: enum u8 { Hero, Melee, Ranged, Tower, Nexus }
Lane :: enum u8 { Top, Mid, Bot }

Event :: enum u8 { Attack, Flare, Ward, Rush, Cinder, Minion_Down, Hero_Down, Tower_Down, Level_Up, Wave, Won, Lost, Deny, Respawn, Hurt }

TEAM_NAME := [2]string{"Blue", "Red"}
HERO_NAME := [HEROES]string{"Ash", "Wren", "Cinder", "Moss"}
BASE := [2][2]f32{{9, 71}, {71, 9}}
FOUNTAIN := [2][2]f32{{4, 76}, {76, 4}}

Lane_Path :: struct {
    pts: [3][2]f32, // blue base to red base
    n:   int,
    len: f32,
}

LANE_PATHS := [Lane]Lane_Path{
    .Top = {pts = {{9, 71}, {9, 9}, {71, 9}}, n = 3},
    .Mid = {pts = {{9, 71}, {71, 9}, {}}, n = 2},
    .Bot = {pts = {{9, 71}, {71, 71}, {71, 9}}, n = 3},
}

lane_len :: proc(l: Lane) -> f32 {
    p := LANE_PATHS[l]
    s: f32
    for i in 1 ..< p.n { s += dist(p.pts[i - 1], p.pts[i]) }
    return s
}

// The point at distance d along a lane from the blue base.
lane_point :: proc(l: Lane, d_: f32) -> [2]f32 {
    p := LANE_PATHS[l]
    d := max(d_, 0)
    for i in 1 ..< p.n {
        seg := dist(p.pts[i - 1], p.pts[i])
        if d <= seg { return p.pts[i - 1] + (p.pts[i] - p.pts[i - 1]) * (d / seg) }
        d -= seg
    }
    return p.pts[p.n - 1]
}

// How far along a lane (from the blue base) the point nearest q is.
lane_progress :: proc(l: Lane, q: [2]f32) -> f32 {
    p := LANE_PATHS[l]
    best, at, acc: f32 = 1e9, 0, 0
    for i in 1 ..< p.n {
        a, b := p.pts[i - 1], p.pts[i]
        ab := b - a
        seg := dist(a, b)
        u := clamp(((q.x - a.x) * ab.x + (q.y - a.y) * ab.y) / (seg * seg), 0, 1)
        if d := dist(a + ab * u, q); d < best { best, at = d, acc + u * seg }
        acc += seg
    }
    return at
}

dist :: proc "contextless" (a, b: [2]f32) -> f32 {
    d := b - a
    return math.sqrt(d.x * d.x + d.y * d.y)
}

dir_to :: proc "contextless" (a, b: [2]f32) -> [2]f32 {
    d := b - a
    l := math.sqrt(d.x * d.x + d.y * d.y)
    return l > 1e-4 ? d / l : {}
}

Unit :: struct {
    id:    u32,
    kind:  Kind,
    team:  u8,
    lane:  Lane,
    tier:  u8, // towers: 0 inner, 1 outer
    pos:   [2]f32,
    hp:    f32,
    maxhp: f32,
    dmg:   f32,
    range: f32,
    cool:  f32,
    face:  f32,
    wp:    int, // minions: the lane point it walks to
    last_hero: int, // the hero that hit it last (-1 none)
}

Hero :: struct {
    id:        u32,
    team:      u8,
    lane:      Lane,
    pos:       [2]f32,
    face:      f32,
    c:         ve.Caster,
    dead_s:    f32, // > 0 while down: seconds to the respawn
    level, xp: int,
    kills, deaths, minions: int,
    cool:      f32, // auto attack
    speed:     f32, // the speed of the last step (the own state; prediction uses it)
    aggro_t:   f32, // > 0 a while after it hit an enemy hero (towers take it first)
    last_hit:  int, // the hero that hit it last (-1 none)
    down:      bool, // health reached 0 this tick (regen must not save it)
    cast_at:   [2]f32,
    ev:        bit_set[Event], // since its client's last snapshot
    // what everyone reads: the bots, the HUD, a client's view
    hp, hpmax, mana, manamax: f32,
    cd:        [4]f32, // cooldown fraction per slot (0 ready)
    haste, mend, casting: bool,
}

Fx_Kind :: enum u8 { Shot, Tower_Shot, Flare, Cinder, Burst, Ward }

Fx :: struct {
    kind:     Fx_Kind,
    team:     u8,
    from, to: [2]f32,
    t:        f32, // age, s
}

FX_LIFE := [Fx_Kind]f32{.Shot = 0.15, .Tower_Shot = 0.25, .Flare = 0.3, .Cinder = 0.6, .Burst = 0.35, .Ward = 0.5}

Stats :: struct { hp, mana, power, speed: int }

Deco :: struct {
    pos:  [2]f32,
    size: f32,
    tree: bool,
}

World :: struct {
    seed:     u64,
    db:       ve.Ability_Db,
    st:       Stats,
    fx_haste, fx_mend: int,
    heroes:   [HEROES]Hero,
    units:    [dynamic]Unit, // the towers and nexuses first (TOWERS), then minions in id order
    next_id:  u32,
    t:        f32,
    wave:     int,
    wave_t:   f32,
    over:     bool,
    winner:   int, // -1, 0 blue, 1 red
    events:   bit_set[Event],
    fx:       [dynamic]Fx,
    deco:     [dynamic]Deco,
    log:      [dynamic]string,
    frozen:   bool, // the online check's quiet phase: only heroes move
    view:     bool, // a client's picture: drawn and read, never stepped
    me:       int,  // a view: the hero its client plays (-1 none yet; the server: -1)
    frame:    int,
    kills:    [2]int,
}

world_init :: proc(w: ^World, seed: u64, view := false) {
    w.seed, w.view, w.winner = seed, view, -1
    db, errs := ve.ability_db_parse(ABILITIES_JSON)
    if len(errs) > 0 {
        for e in errs { fmt.eprintln("abilities.json:", e) }
        panic("data/abilities.json is invalid")
    }
    delete(errs)
    w.db = db
    w.st = {ve.ability_db_stat(&w.db, "hp"), ve.ability_db_stat(&w.db, "mana"), ve.ability_db_stat(&w.db, "power"), ve.ability_db_stat(&w.db, "speed")}
    w.fx_haste = ve.ability_db_effect(&w.db, "haste")
    w.fx_mend = ve.ability_db_effect(&w.db, "mending")
    id := u32(HEROES)
    for team in 0 ..< 2 {
        for lane in Lane {
            L := lane_len(lane)
            for tier in 0 ..< 2 {
                d := tier == 0 ? f32(14) : f32(30)
                if team == 1 { d = L - d }
                hp := tier == 0 ? f32(2200) : f32(1800)
                append(&w.units, Unit{id = id, kind = .Tower, team = u8(team), lane = lane, tier = u8(tier), pos = lane_point(lane, d), hp = hp, maxhp = hp, dmg = 100, range = TOWER_RANGE, last_hero = -1})
                id += 1
            }
        }
    }
    for team in 0 ..< 2 {
        append(&w.units, Unit{id = id, kind = .Nexus, team = u8(team), lane = .Mid, pos = BASE[team], hp = 3500, maxhp = 3500, dmg = 120, range = 7, last_hero = -1})
        id += 1
    }
    w.next_id = FIRST_MINION_ID
    lanes := [HEROES]Lane{.Mid, .Bot, .Mid, .Bot}
    for &h, i in w.heroes {
        h.id = u32(i)
        h.team = u8(i / 2)
        h.lane = lanes[i]
        h.level = 1
        h.last_hit = -1
        hero_spawn(w, i)
    }
    w.wave_t = FIRST_WAVE
    // trees and rocks off the lanes, from the seed
    r := ve.rng_make(ve.rng_seed_derive(seed, 77))
    for len(w.deco) < 70 {
        p := [2]f32{ve.rng_range_f(&r, 2, MAP - 2), ve.rng_range_f(&r, 2, MAP - 2)}
        clear_ := true
        for l in Lane { if dist(lane_point(l, lane_progress(l, p)), p) < 5 { clear_ = false } }
        for b in BASE { if dist(b, p) < 12 { clear_ = false } }
        if !clear_ { continue }
        append(&w.deco, Deco{pos = p, size = ve.rng_range_f(&r, 0.6, 1.4), tree = ve.rng_chance(&r, 0.7)})
    }
    hero_sync_all(w)
}

world_destroy :: proc(w: ^World) {
    ve.ability_db_destroy(&w.db)
    delete(w.units)
    delete(w.fx)
    delete(w.deco)
    for s in w.log { delete(s) }
    delete(w.log)
    w^ = {}
}

log_push :: proc(w: ^World, s: string) {
    if !w.view { return }
    append(&w.log, fmt.aprint(s))
}

// --- heroes ------------------------------------------------------------------

LEVEL_HP :: f32(80)
LEVEL_MANA :: f32(25)
LEVEL_POWER :: f32(6)

xp_to_next :: proc(level: int) -> int { return 80 + 40 * level }

hero_spawn :: proc(w: ^World, i: int) {
    h := &w.heroes[i]
    h.c = ve.caster_make(&w.db, "warden", u32(i + 1))
    lv := f32(h.level - 1)
    h.c.base[w.st.hp] += LEVEL_HP * lv
    h.c.base[w.st.mana] += LEVEL_MANA * lv
    h.c.base[w.st.power] += LEVEL_POWER * lv
    h.c.dirty = true
    h.c.current[w.st.hp] = ve.stat_get(&w.db, &h.c, w.st.hp)
    h.c.current[w.st.mana] = ve.stat_get(&w.db, &h.c, w.st.mana)
    off := [2]f32{f32(i % 2) * 1.5 - 0.75, f32(i % 2) * -1.5 + 0.75}
    h.pos = FOUNTAIN[h.team] + off
    h.face = h.team == 0 ? -math.PI / 4 : 3 * math.PI / 4
    h.dead_s, h.cool, h.aggro_t, h.last_hit, h.down = 0, 0, 0, -1, false
    h.speed = ve.stat_get(&w.db, &h.c, w.st.speed)
}

hero_alive :: proc "contextless" (h: ^Hero) -> bool { return h.dead_s <= 0 }

hero_sync :: proc(w: ^World, i: int) {
    h := &w.heroes[i]
    db := &w.db
    h.hp = ve.resource_get(db, &h.c, w.st.hp)
    h.hpmax = ve.stat_get(db, &h.c, w.st.hp)
    h.mana = ve.resource_get(db, &h.c, w.st.mana)
    h.manamax = ve.stat_get(db, &h.c, w.st.mana)
    for k in 0 ..< 4 { h.cd[k] = ve.ability_cooldown_fraction(db, &h.c, k) }
    h.haste, h.mend = false, false
    for e in h.c.effects[:h.c.neffects] {
        if e.def == w.fx_haste { h.haste = true }
        if e.def == w.fx_mend { h.mend = true }
    }
    h.casting = h.c.casting.active
}

hero_sync_all :: proc(w: ^World) { for i in 0 ..< HEROES { hero_sync(w, i) } }

// The one movement rule, on the server and in a client's prediction.
hero_move :: proc "contextless" (pos: [2]f32, move: [2]f32, speed: f32) -> [2]f32 {
    d := move
    l := math.sqrt(d.x * d.x + d.y * d.y)
    if l < 0.05 { return pos }
    if l > 1 { d /= l }
    p := pos + d * speed * DT
    return {clamp(p.x, 0.5, MAP - 0.5), clamp(p.y, 0.5, MAP - 0.5)}
}

ABILITY_COST := [4]f32{40, 60, 30, 100}

// Is a slot ready (cooldown and mana), from the fields a view also has.
hero_ready :: proc "contextless" (h: ^Hero, slot: int) -> bool {
    return hero_alive(h) && h.cd[slot] <= 0 && h.mana >= ABILITY_COST[slot] && !h.casting
}

Hero_Input :: struct {
    move:    [2]f32,
    attack:  bool,
    ability: [4]bool,
}

// A foe: a hero or a unit index (-1 none).
Foe :: struct {
    hero: bool,
    i:    int,
}
NO_FOE :: Foe{false, -1}

foe_pos :: proc(w: ^World, f: Foe) -> [2]f32 { return f.hero ? w.heroes[f.i].pos : w.units[f.i].pos }

// Can a tower or nexus be hit yet: an inner tower after the outer one of its
// lane, a nexus after any inner tower of its team.
attackable :: proc(w: ^World, ui: int) -> bool {
    u := &w.units[ui]
    if u.hp <= 0 { return false }
    #partial switch u.kind {
    case .Tower:
        if u.tier == 1 { return true }
        return w.units[ui + 1].hp <= 0
    case .Nexus:
        base := int(u.team) * 6
        for k in 0 ..< 3 { if w.units[base + 2 * k].hp <= 0 { return true } }
        return false
    }
    return true
}

// The nearest foe of `team` within r of p: enemy heroes first when
// heroes_first, then minions, then a tower or nexus that can be hit.
nearest_foe :: proc(w: ^World, team: u8, p: [2]f32, r: f32, heroes_first: bool) -> Foe {
    best := r
    f := NO_FOE
    if heroes_first {
        for &h, i in w.heroes {
            if h.team == team || !hero_alive(&h) { continue }
            if d := dist(h.pos, p); d <= best { best, f = d, Foe{true, i} }
        }
        if f.i >= 0 { return f }
    }
    for i in TOWERS ..< len(w.units) {
        u := &w.units[i]
        if u.team == team || u.hp <= 0 { continue }
        if d := dist(u.pos, p); d <= best { best, f = d, Foe{false, i} }
    }
    if f.i >= 0 { return f }
    for i in 0 ..< TOWERS {
        u := &w.units[i]
        if u.team == team || !attackable(w, i) { continue }
        if d := dist(u.pos, p); d <= best + 1.2 { best, f = d, Foe{false, i} } // the body's edge
    }
    if f.i >= 0 || heroes_first { return f }
    for &h, i in w.heroes {
        if h.team == team || !hero_alive(&h) { continue }
        if d := dist(h.pos, p); d <= best { best, f = d, Foe{true, i} }
    }
    return f
}

fx_add :: proc(w: ^World, kind: Fx_Kind, team: u8, from, to: [2]f32) {
    append(&w.fx, Fx{kind = kind, team = team, from = from, to = to})
}

// Damage to a foe; by_hero -1 for minions and towers.
damage :: proc(w: ^World, f: Foe, amount: f32, by_hero: int) {
    if f.i < 0 { return }
    if f.hero {
        h := &w.heroes[f.i]
        if !hero_alive(h) { return }
        ve.resource_add(&w.db, &h.c, w.st.hp, -amount)
        if ve.resource_get(&w.db, &h.c, w.st.hp) <= 0 { h.down = true }
        if by_hero >= 0 { h.last_hit = by_hero; w.heroes[by_hero].aggro_t = 2 }
        h.ev += {.Hurt}
    } else {
        u := &w.units[f.i]
        if u.hp <= 0 { return }
        u.hp = max(u.hp - amount, 0)
        if by_hero >= 0 { u.last_hero = by_hero }
    }
}

// What an auto attack hits: the nearest enemy hero in reach; else a tower or
// nexus in reach that our minions are tanking (siege); else the nearest
// minion, then any structure.
attack_target :: proc(w: ^World, h: ^Hero) -> Foe {
    best := ATTACK_RANGE
    f := NO_FOE
    for &e, j in w.heroes {
        if e.team == h.team || !hero_alive(&e) { continue }
        if d := dist(e.pos, h.pos); d <= best { best, f = d, Foe{true, j} }
    }
    if f.i >= 0 { return f }
    for i in 0 ..< TOWERS {
        u := &w.units[i]
        if u.team == h.team || !attackable(w, i) || dist(u.pos, h.pos) > ATTACK_RANGE + 1.2 { continue }
        if allies_near(w, h.team, u.pos, u.range) >= 2 { return Foe{false, i} }
    }
    return nearest_foe(w, h.team, h.pos, ATTACK_RANGE, false)
}

hero_use :: proc(w: ^World, hi: int, slot: int) -> bool {
    h := &w.heroes[hi]
    db := &w.db
    power := ve.stat_get(db, &h.c, w.st.power)
    switch slot {
    case 0: // flare: the nearest foe in range, heroes first
        f := nearest_foe(w, h.team, h.pos, 8, true)
        if f.i < 0 { return false }
        p := foe_pos(w, f)
        tgt := ve.Ability_Target{kind = .Unit, point = p, from = h.pos}
        targets: [1]^ve.Caster
        n := 0
        if f.hero { targets[0] = &w.heroes[f.i].c; n = 1; tgt.unit = w.heroes[f.i].c.id }
        use, _ := ve.ability_use(db, &h.c, 0, tgt, targets[:n])
        if use != .Fired { return false }
        damage(w, f, 120 + 0.5 * power, hi)
        fx_add(w, .Flare, h.team, h.pos, p)
        h.ev += {.Flare}
    case 1, 2:
        use, _ := ve.ability_use(db, &h.c, slot, {kind = .Self, from = h.pos})
        if use != .Fired { return false }
        h.ev += {slot == 1 ? Event.Ward : Event.Rush}
        if slot == 1 { fx_add(w, .Ward, h.team, h.pos, h.pos) }
    case 3: // cinderfall: on the nearest enemy hero in range, else the thickest minions
        at, ok := cinder_point(w, h.team, h.pos, 9)
        if !ok { return false }
        use, _ := ve.ability_use(db, &h.c, 3, {kind = .Area, point = at, from = h.pos})
        if use == .Failed { return false }
        h.cast_at = at
    }
    return true
}

cinder_point :: proc(w: ^World, team: u8, p: [2]f32, r: f32) -> (at: [2]f32, ok: bool) {
    best := r
    for &e in w.heroes {
        if e.team == team || !hero_alive(&e) { continue }
        if d := dist(e.pos, p); d <= best { best, at, ok = d, e.pos, true }
    }
    if ok { return }
    most := 2
    for i in TOWERS ..< len(w.units) {
        u := &w.units[i]
        if u.team == team || u.hp <= 0 || dist(u.pos, p) > r { continue }
        n := 0
        for j in TOWERS ..< len(w.units) {
            v := &w.units[j]
            if v.team != team && v.hp > 0 && dist(v.pos, u.pos) <= 3.5 { n += 1 }
        }
        if n > most { most, at, ok = n, u.pos, true }
    }
    return
}

cinder_land :: proc(w: ^World, hi: int) {
    h := &w.heroes[hi]
    db := &w.db
    R :: f32(3.5)
    targets: [HEROES]^ve.Caster
    hit: [HEROES]bool
    n := 0
    for &e, j in w.heroes {
        if e.team == h.team || !hero_alive(&e) || dist(e.pos, h.cast_at) > R { continue }
        targets[n] = &e.c
        hit[j] = true
        n += 1
    }
    if !ve.ability_finish_cast(db, &h.c, 3, targets[:n]) { return }
    amount := 240 + ve.stat_get(db, &h.c, w.st.power)
    for j in 0 ..< HEROES { if hit[j] { damage(w, Foe{true, j}, amount, hi) } }
    for i in TOWERS ..< len(w.units) {
        u := &w.units[i]
        if u.team != h.team && dist(u.pos, h.cast_at) <= R { damage(w, Foe{false, i}, amount, hi) }
    }
    fx_add(w, .Cinder, h.team, h.cast_at, h.cast_at)
    h.ev += {.Cinder}
}

hero_step :: proc(w: ^World, hi: int, in_: Hero_Input) {
    h := &w.heroes[hi]
    if !hero_alive(h) {
        h.dead_s -= DT
        if h.dead_s <= 0 { hero_spawn(w, hi); h.ev += {.Respawn} }
        return
    }
    db := &w.db
    h.speed = ve.stat_get(db, &h.c, w.st.speed)
    h.pos = hero_move(h.pos, in_.move, h.speed)
    if in_.move.x * in_.move.x + in_.move.y * in_.move.y > 0.01 { h.face = math.atan2(in_.move.y, in_.move.x) }
    h.cool = max(h.cool - DT, 0)
    h.aggro_t = max(h.aggro_t - DT, 0)
    if in_.attack && h.cool <= 0 {
        f := attack_target(w, h)
        if f.i >= 0 {
            p := foe_pos(w, f)
            damage(w, f, ve.stat_get(db, &h.c, w.st.power), hi)
            fx_add(w, .Shot, h.team, h.pos, p)
            h.face = math.atan2(p.y - h.pos.y, p.x - h.pos.x)
            h.cool = ATTACK_COOL
            h.ev += {.Attack}
        }
    }
    for slot in 0 ..< 4 { if in_.ability[slot] { hero_use(w, hi, slot) } }
    ve.caster_step(db, &h.c, DT)
    for e in ve.caster_events(&h.c) {
        if e.kind == .Cast_Done && e.slot == 3 { cinder_land(w, hi) }
    }
    ve.caster_events_clear(&h.c)
    if ve.resource_get(db, &h.c, w.st.hp) <= 0 { h.down = true } // a damage tick
    if dist(h.pos, FOUNTAIN[h.team]) < FOUNTAIN_R {
        ve.resource_add(db, &h.c, w.st.hp, h.hpmax * 0.12 * DT)
        ve.resource_add(db, &h.c, w.st.mana, h.manamax * 0.12 * DT)
    }
}

give_xp :: proc(w: ^World, hi: int, xp: int) {
    h := &w.heroes[hi]
    if h.level >= MAX_LEVEL { return }
    h.xp += xp
    for h.level < MAX_LEVEL && h.xp >= xp_to_next(h.level) {
        h.xp -= xp_to_next(h.level)
        h.level += 1
        h.c.base[w.st.hp] += LEVEL_HP
        h.c.base[w.st.mana] += LEVEL_MANA
        h.c.base[w.st.power] += LEVEL_POWER
        h.c.dirty = true
        ve.caster_recalc(&w.db, &h.c)
        h.c.current[w.st.hp] += LEVEL_HP
        h.c.current[w.st.mana] += LEVEL_MANA
        h.ev += {.Level_Up}
    }
    if h.level >= MAX_LEVEL { h.xp = 0 }
}

// Experience for the enemies of `team` near p (an even share each).
share_xp :: proc(w: ^World, team: u8, p: [2]f32, xp: int) {
    for &h, i in w.heroes {
        if h.team != team && hero_alive(&h) && dist(h.pos, p) <= XP_RANGE { give_xp(w, i, xp) }
    }
}

// --- minions and towers ---------------------------------------------------------

spawn_wave :: proc(w: ^World) {
    w.wave += 1
    k := f32(w.wave - 1)
    hp_k := 1 + 0.07 * k
    dmg_k := 1 + 0.05 * k
    for team in 0 ..< 2 {
        for lane in Lane {
            L := lane_len(lane)
            for m in 0 ..< 4 {
                ranged := m == 3
                d := 4 + f32(m) * 1.3
                if team == 1 { d = L - d }
                u := Unit{id = w.next_id, team = u8(team), lane = lane, pos = lane_point(lane, d), last_hero = -1}
                w.next_id += 1
                if ranged {
                    u.kind, u.maxhp, u.dmg, u.range = .Ranged, 210 * hp_k, 22 * dmg_k, 5
                } else {
                    u.kind, u.maxhp, u.dmg, u.range = .Melee, 300 * hp_k, 16 * dmg_k, 1.3
                }
                u.hp = u.maxhp
                // the next lane point toward the enemy base
                p := LANE_PATHS[lane]
                u.wp = team == 0 ? 1 : p.n - 2
                append(&w.units, u)
            }
        }
    }
    w.events += {.Wave}
}

minion_step :: proc(w: ^World, i: int) {
    u := &w.units[i]
    u.cool = max(u.cool - DT, 0)
    speed := f32(3.2)
    f := nearest_foe(w, u.team, u.pos, AGGRO, false)
    if f.i >= 0 {
        p := foe_pos(w, f)
        reach := u.range + (f.hero ? 0.5 : 0.4)
        if !f.hero && w.units[f.i].kind >= .Tower { reach += 1.2 }
        if dist(u.pos, p) <= reach {
            if u.cool <= 0 {
                damage(w, f, u.dmg, -1)
                u.cool = u.kind == .Ranged ? 1.5 : 1.0
                if u.kind == .Ranged { fx_add(w, .Shot, u.team, u.pos, p) }
            }
            u.face = math.atan2(p.y - u.pos.y, p.x - u.pos.x)
            return
        }
        d := dir_to(u.pos, p)
        u.pos += d * speed * DT
        u.face = math.atan2(d.y, d.x)
        return
    }
    path := LANE_PATHS[u.lane]
    to := path.pts[clamp(u.wp, 0, path.n - 1)]
    if dist(u.pos, to) < 0.6 {
        if u.team == 0 && u.wp < path.n - 1 { u.wp += 1 }
        if u.team == 1 && u.wp > 0 { u.wp -= 1 }
        to = path.pts[u.wp]
    }
    d := dir_to(u.pos, to)
    u.pos += d * speed * DT
    if d != {} { u.face = math.atan2(d.y, d.x) }
}

tower_step :: proc(w: ^World, i: int) {
    u := &w.units[i]
    if u.hp <= 0 { return }
    u.cool = max(u.cool - DT, 0)
    if u.cool > 0 { return }
    // an enemy hero that hit one of ours, then the nearest minion, then any hero
    f := NO_FOE
    best := u.range
    for &h, j in w.heroes {
        if h.team == u.team || !hero_alive(&h) || h.aggro_t <= 0 { continue }
        if d := dist(h.pos, u.pos); d <= best { best, f = d, Foe{true, j} }
    }
    if f.i < 0 { f = nearest_foe(w, u.team, u.pos, u.range, false) }
    if f.i < 0 || (!f.hero && f.i < TOWERS) { return } // towers do not shoot towers
    p := foe_pos(w, f)
    damage(w, f, u.dmg, -1)
    u.cool = 1
    fx_add(w, .Tower_Shot, u.team, u.pos + {0, -1.2}, p)
}

// Separation: minions of a team do not stack.
minions_spread :: proc(w: ^World) {
    for i in TOWERS ..< len(w.units) {
        a := &w.units[i]
        for j in i + 1 ..< len(w.units) {
            b := &w.units[j]
            d := b.pos - a.pos
            l2 := d.x * d.x + d.y * d.y
            if l2 >= 0.64 || l2 < 1e-8 { continue }
            l := math.sqrt(l2)
            push := d / l * (0.8 - l) * 0.25
            a.pos -= push
            b.pos += push
        }
    }
}

// --- the step -------------------------------------------------------------------

// One tick. ins[i] is hero i's input (the server fills the bots' and the
// clients'). Nothing happens once the match is over.
world_step :: proc(w: ^World, ins: []Hero_Input) {
    if w.over { return }
    w.frame += 1
    if w.frozen {
        for i in 0 ..< HEROES {
            h := &w.heroes[i]
            if !hero_alive(h) { continue }
            h.speed = ve.stat_get(&w.db, &h.c, w.st.speed)
            h.pos = hero_move(h.pos, ins[i].move, h.speed)
        }
        return
    }
    w.t += DT
    w.wave_t -= DT
    if w.wave_t <= 0 { spawn_wave(w); w.wave_t += WAVE_EVERY }
    for i in 0 ..< HEROES { hero_step(w, i, ins[i]) }
    for i in TOWERS ..< len(w.units) { minion_step(w, i) }
    minions_spread(w)
    for i in 0 ..< TOWERS { tower_step(w, i) }
    // the fallen
    for &h in w.heroes {
        if !hero_alive(&h) { continue }
        if !h.down && ve.resource_get(&w.db, &h.c, w.st.hp) > 0 { continue }
        h.down = false
        ve.resource_add(&w.db, &h.c, w.st.hp, -1e9)
        h.deaths += 1
        h.dead_s = 5 + 1.5 * f32(h.level)
        h.ev += {.Hero_Down}
        w.events += {.Hero_Down}
        w.kills[1 - h.team] += 1
        if k := h.last_hit; k >= 0 {
            w.heroes[k].kills += 1
            give_xp(w, k, 150)
        }
        share_xp(w, h.team, h.pos, 50)
    }
    for i := len(w.units) - 1; i >= TOWERS; i -= 1 {
        u := &w.units[i]
        if u.hp > 0 { continue }
        share_xp(w, u.team, u.pos, 26)
        if k := u.last_hero; k >= 0 { give_xp(w, k, 12); w.heroes[k].minions += 1 }
        w.events += {.Minion_Down}
        ordered_remove(&w.units, i)
    }
    for i in 0 ..< TOWERS {
        u := &w.units[i]
        if u.hp > 0 || u.maxhp < 0 { continue }
        u.maxhp = -u.maxhp // fallen: counted once
        w.events += {.Tower_Down}
        share_xp(w, u.team, u.pos, 120)
        fx_add(w, .Burst, u.team, u.pos, u.pos)
        if u.kind == .Nexus { w.over, w.winner = true, 1 - int(u.team) }
    }
    for &f in w.fx { f.t += DT }
    for i := len(w.fx) - 1; i >= 0; i -= 1 { if w.fx[i].t >= FX_LIFE[w.fx[i].kind] { ordered_remove(&w.fx, i) } }
    if !w.over && w.t >= TIME_CAP {
        w.over = true
        a, b := w.units[TOWERS - 2].hp / 3500, w.units[TOWERS - 1].hp / 3500
        w.winner = a > b ? 0 : 1
    }
    hero_sync_all(w)
}

// A fallen tower keeps its place with its max health negated.
tower_max :: proc "contextless" (u: ^Unit) -> f32 { return abs(u.maxhp) }

towers_standing :: proc(w: ^World, team: int) -> (n: int) {
    for i in 0 ..< TOWERS - 2 { if int(w.units[i].team) == team && w.units[i].hp > 0 { n += 1 } }
    return
}

minion_count :: proc(w: ^World) -> int { return len(w.units) - TOWERS }

world_hash :: proc(w: ^World) -> u64 {
    s: ve.Ser_Writer
    defer ve.ser_writer_destroy(&s)
    ve.ser_write_f32(&s, w.t)
    ve.ser_write_i32(&s, i32(w.winner))
    for &h in w.heroes {
        ve.ser_write_f32(&s, h.pos.x); ve.ser_write_f32(&s, h.pos.y)
        ve.ser_write_f32(&s, h.hp); ve.ser_write_f32(&s, h.mana)
        ve.ser_write_i32(&s, i32(h.level)); ve.ser_write_i32(&s, i32(h.xp))
        ve.ser_write_i32(&s, i32(h.kills)); ve.ser_write_i32(&s, i32(h.deaths))
    }
    for &u in w.units {
        ve.ser_write_u32(&s, u.id)
        ve.ser_write_f32(&s, u.pos.x); ve.ser_write_f32(&s, u.pos.y)
        ve.ser_write_f32(&s, u.hp)
    }
    return ve.ser_hash(s.buf[:])
}

// The invariants (every tick in the checks); "" when they hold.
world_check :: proc(w: ^World) -> string {
    if len(w.units) < TOWERS { return "a tower went missing" }
    for i in 0 ..< TOWERS {
        u := &w.units[i]
        if u.hp < 0 || u.hp > tower_max(u) { return fmt.tprintf("tower %d health %.1f", i, u.hp) }
        if (i < TOWERS - 2) != (u.kind == .Tower) { return "towers out of order" }
    }
    for i in TOWERS ..< len(w.units) {
        u := &w.units[i]
        if u.hp <= 0 || u.hp > u.maxhp + 0.01 { return fmt.tprintf("minion %d health %.1f", u.id, u.hp) }
        if u.pos.x < -1 || u.pos.y < -1 || u.pos.x > MAP + 1 || u.pos.y > MAP + 1 { return "a minion left the map" }
        if i > TOWERS && w.units[i - 1].id >= u.id { return "minions out of id order" }
    }
    for &h in w.heroes {
        if h.pos.x < 0 || h.pos.y < 0 || h.pos.x > MAP || h.pos.y > MAP { return "a hero left the map" }
        if h.hp < 0 || h.hp > h.hpmax + 0.01 { return fmt.tprintf("hero %d health %.1f of %.1f", h.id, h.hp, h.hpmax) }
        if h.level < 1 || h.level > MAX_LEVEL { return "hero level" }
    }
    if w.over && (w.winner < 0 || w.winner > 1) { return "over without a winner" }
    return ""
}

// --- the bots --------------------------------------------------------------------

Skill :: enum u8 {
    Good, // the pilot that wins: wave clear with Flare, Cinderfall, trades well
    Bot,  // the usual bot: slower to react, no Cinderfall
    Idle, // the bad pilot: stays home
}

Brain :: struct {
    retreat: bool,
    seen:    int, // ticks an enemy hero has been near (it reacts after a delay)
    t:       int,
}

// Any enemy tower (standing) whose range covers p.
under_enemy_tower :: proc(w: ^World, team: u8, p: [2]f32, margin: f32 = 0.5) -> int {
    for i in 0 ..< TOWERS {
        u := &w.units[i]
        if u.team != team && u.hp > 0 && dist(u.pos, p) <= u.range + margin { return i }
    }
    return -1
}

allies_near :: proc(w: ^World, team: u8, p: [2]f32, r: f32) -> (n: int) {
    for i in TOWERS ..< len(w.units) { if w.units[i].team == team && dist(w.units[i].pos, p) <= r { n += 1 } }
    return
}

// Lane progress toward the enemy base for a team.
team_progress :: proc(l: Lane, team: u8, p: [2]f32) -> f32 {
    d := lane_progress(l, p)
    return team == 0 ? d : lane_len(l) - d
}

// What a bot does this tick, from what it can see of w (the server's world
// or a client's view).
brain_input :: proc(w: ^World, hi: int, b: ^Brain, skill: Skill) -> (in_: Hero_Input) {
    b.t += 1
    h := &w.heroes[hi]
    if !hero_alive(h) || skill == .Idle || w.over { b.retreat = false; return }
    home := FOUNTAIN[h.team]
    hpf := h.hp / max(h.hpmax, 1)
    low := skill == .Good ? f32(0.35) : f32(0.42)
    if hpf < low { b.retreat = true }
    if b.retreat && hpf > 0.95 && h.mana > h.manamax * 0.5 { b.retreat = false }
    if b.retreat {
        in_.move = dir_to(h.pos, home)
        if hpf < 0.7 && hero_ready(h, 1) { in_.ability[1] = true }
        if skill == .Good && hero_ready(h, 2) && dist(h.pos, home) > 20 { in_.ability[2] = true }
        // still swing at what is in reach on the way
        in_.attack = true
        return
    }
    if hpf < 0.55 && hero_ready(h, 1) { in_.ability[1] = true }
    // an enemy hero near
    eh := -1
    best := f32(9)
    for &e, j in w.heroes {
        if e.team == h.team || !hero_alive(&e) { continue }
        if d := dist(e.pos, h.pos); d < best { best, eh = d, j }
    }
    react := skill == .Good ? 6 : 40
    if eh >= 0 { b.seen += 1 } else { b.seen = 0 }
    if eh >= 0 && b.seen > react {
        e := &w.heroes[eh]
        ehp := e.hp / max(e.hpmax, 1)
        dived := under_enemy_tower(w, h.team, e.pos) >= 0 && allies_near(w, h.team, e.pos, 7) < 3
        if !dived || ehp < 0.25 {
            if best <= 8 && hero_ready(h, 0) { in_.ability[0] = true }
            if skill == .Good && hero_ready(h, 3) && best <= 9 && (ehp < 0.55 || hpf < 0.5) { in_.ability[3] = true }
            if skill == .Good && hero_ready(h, 2) && ehp < 0.3 && best > ATTACK_RANGE { in_.ability[2] = true }
            in_.attack = true
            if best > ATTACK_RANGE - 0.5 {
                in_.move = dir_to(h.pos, e.pos)
            } else if skill == .Good && best < ATTACK_RANGE - 1.5 {
                in_.move = dir_to(e.pos, h.pos) * 0.6 // keep at range
            }
            return
        }
    }
    // a bot defends: the nearest of its team goes to a tower an enemy hero is at
    if skill == .Bot {
        for i in 0 ..< TOWERS {
            u := &w.units[i]
            if u.team != h.team || u.hp <= 0 { continue }
            threat := false
            for &e in w.heroes { if e.team != h.team && hero_alive(&e) && dist(e.pos, u.pos) < 10 { threat = true } }
            if !threat { continue }
            nearest := true
            for &a, j in w.heroes { if j != hi && a.team == h.team && hero_alive(&a) && dist(a.pos, u.pos) < dist(h.pos, u.pos) { nearest = false } }
            if nearest && dist(h.pos, u.pos) > 5 {
                in_.move = dir_to(h.pos, u.pos)
                in_.attack = true
                return
            }
        }
    }
    // laning: stand behind the front of our wave (the good pilot split-pushes
    // the top lane, where no hero stands)
    lane := skill == .Good ? Lane.Top : h.lane
    front_d: f32 = -1
    front: [2]f32
    for i in TOWERS ..< len(w.units) {
        u := &w.units[i]
        if u.team != h.team || u.lane != lane { continue }
        if d := team_progress(lane, h.team, u.pos); d > front_d { front_d, front = d, u.pos }
    }
    L := lane_len(lane)
    anchor: [2]f32
    if front_d >= 0 {
        back := front_d - 2.5
        anchor = lane_point(lane, h.team == 0 ? back : L - back)
    } else {
        // no wave: wait by our foremost standing tower of the lane
        d := f32(12)
        for i in 0 ..< TOWERS - 2 {
            u := &w.units[i]
            if u.team == h.team && u.lane == lane && u.hp > 0 { d = max(d, team_progress(lane, h.team, u.pos) - 2) }
        }
        anchor = lane_point(lane, h.team == 0 ? d : L - d)
    }
    // hit what is in reach, but stay out of a tower's range unless our minions tank it
    tw := under_enemy_tower(w, h.team, anchor, 1)
    if tw >= 0 && allies_near(w, h.team, w.units[tw].pos, TOWER_RANGE) < 2 {
        out := w.units[tw].pos + dir_to(w.units[tw].pos, anchor) * (TOWER_RANGE + 1.5)
        if dist(out, h.pos) < dist(anchor, h.pos) || dist(w.units[tw].pos, h.pos) < TOWER_RANGE + 1 { anchor = lane_point(lane, lane_progress(lane, out)) }
        if dist(w.units[tw].pos, anchor) < TOWER_RANGE + 1 { anchor = h.pos + dir_to(w.units[tw].pos, h.pos) * 2 }
    }
    f := nearest_foe(w, h.team, h.pos, ATTACK_RANGE + 0.5, false)
    if f.i >= 0 {
        safe := f.hero || under_enemy_tower(w, h.team, h.pos) < 0 || allies_near(w, h.team, foe_pos(w, f), TOWER_RANGE) >= 2
        if safe { in_.attack = true }
    }
    if skill == .Good && h.mana > h.manamax * 0.6 && hero_ready(h, 0) && f.i >= 0 && !f.hero { in_.ability[0] = true }
    if skill == .Good && h.mana > h.manamax * 0.8 && hero_ready(h, 3) {
        if _, ok := cinder_point(w, h.team, h.pos, 9); ok { in_.ability[3] = true }
    }
    if dist(h.pos, anchor) > 0.8 { in_.move = dir_to(h.pos, anchor) }
    if skill == .Good && dist(h.pos, anchor) > 24 && hero_ready(h, 2) && h.mana > 120 { in_.ability[2] = true }
    return
}
