package horde

// The simulation: a lantern-keeper in a ring of standing stones holds out
// until dawn against a tide of hollow men. The foes are one engine crowd
// (crowd.odin, grid path: each walks to a slot on a ring round the keeper,
// parked ones shoulder aside); every weapon finds its targets through one
// spatial grid built from the foes each step (spatial_grid.odin). Weapons
// fire on their own (bolts at the nearest foe, orbiting blades); the player
// moves, dashes and sets off the nova. Kills drop embers (XP) and now and
// then a heart; a level offers three upgrades. Fixed step, seeded:
// deterministic for a seed.

import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

STEP :: f32(1.0 / 30)
ARENA_R :: f32(40)     // the stone ring
DAWN :: f32(150)       // survive this long: win
WARDEN_AT :: f32(100)  // the Warden walks in
MAX_FOES :: 420
MAX_GEMS :: 500
CROWD_EVERY :: 2       // the crowd is steered every other step (15 Hz), the rest move on their velocity
GRID_CELL :: f32(2)
PLAYER_R :: f32(0.45)

Foe_Kind :: enum u8 { Grunt, Runner, Brute, Warden }

Foe_Stats :: struct { hp, speed, radius, dps: f32, xp: int, scale: f32 }

FOE := [Foe_Kind]Foe_Stats{
    .Grunt  = {hp = 10, speed = 2.7, radius = 0.36, dps = 9, xp = 1, scale = 1},
    .Runner = {hp = 6, speed = 4.0, radius = 0.32, dps = 6, xp = 1, scale = 0.88},
    .Brute  = {hp = 70, speed = 1.6, radius = 0.6, dps = 20, xp = 5, scale = 1.55},
    .Warden = {hp = 2400, speed = 2.0, radius = 1.0, dps = 34, xp = 40, scale = 2.4},
}

FOE_NAMES := [Foe_Kind]string{.Grunt = "hollow", .Runner = "runner", .Brute = "brute", .Warden = "Warden"}

Foe :: struct {
    id:       u32,
    kind:     Foe_Kind,
    hp:       f32,
    flash:    f32, // hit flash (s)
    blade_cd: f32, // a blade hit each 0.35 s at most
    knock:    [2]f32,
    yaw:      f32,
    phase:    f32,
    attacking: bool,
}

Upgrade :: enum u8 { Bolt_Rate, Bolt_Damage, Multishot, Pierce, Nova, Blades, Vigor, Swift, Magnet }

UPGRADE_NAMES := [Upgrade]string{
    .Bolt_Rate = "Quick bolts", .Bolt_Damage = "Heavy bolts", .Multishot = "Split bolts", .Pierce = "Piercing bolts",
    .Nova = "Wider nova", .Blades = "Ember blade", .Vigor = "Vigor", .Swift = "Swift feet", .Magnet = "Ember pull",
}
UPGRADE_TEXT := [Upgrade]string{
    .Bolt_Rate = "bolts 20% faster", .Bolt_Damage = "+6 bolt damage", .Multishot = "+1 bolt per volley", .Pierce = "bolts pass one more foe",
    .Nova = "nova +1 m and +15 damage", .Blades = "+1 orbiting blade", .Vigor = "+25 health, healed", .Swift = "+12% speed", .Magnet = "+1.5 m pickup reach",
}
UPGRADE_MAX :: 5

Bolt :: struct {
    pos, vel: [2]f32,
    dmg:      f32,
    pierce:   int,
    ttl:      f32,
    hits:     [4]u32,
    nhits:    int,
}

Gem :: struct {
    pos:   [2]f32,
    xp:    int,
    heart: bool,
    pull:  bool, // flying to the player
}

Corpse :: struct { pos: [2]f32, yaw, t: f32, kind: Foe_Kind }

Player :: struct {
    pos, vel:  [2]f32,
    facing:    f32,
    hp, max_hp: f32,
    speed:     f32,
    dash_cd, dash_t: f32,
    dash_dir:  [2]f32,
    nova_cd:   f32,
    nova_t:    f32, // the ring's age (visual), < 0 none
    bolt_cd:   f32,
    blade_a:   f32,
    hurt:      f32, // last hurt (s ago, visual)
    xp, level, next_xp: int,
    magnet:    f32,
    ups:       [Upgrade]int,
}

Sim_Event :: enum u8 { Bolt, Hit, Kill, Hurt, Gem, Level, Nova, Dash, Warden, Win, Lose }

Sim_Input :: struct {
    move: [2]f32, // x right, y down the screen (+z)
    dash: bool,
    nova: bool,
    pick: int, // 1..3 on a level-up offer
}

Sim :: struct {
    seed:     u64,
    rng:      ve.Rng,
    time:     f32,
    steps:    int,
    player:   Player,
    foes:     [dynamic]Foe,
    crowd:    ve.Crowd,
    grid:     ve.Spatial_Grid,
    pts:      [dynamic][2]f32,
    bolts:    [dynamic]Bolt,
    gems:     [dynamic]Gem,
    corpses:  [dynamic]Corpse,
    near:     [dynamic]i32,
    next_id:  u32,
    spawn_acc: f32,
    surges:   int,
    warden:   bool, // has walked in
    warden_down: bool,
    kills:    int,
    choosing: bool,
    offer:    [3]Upgrade,
    offers:   int,
    events:   bit_set[Sim_Event],
    outcome:  ve.Game_Outcome,
    why:      string,
    peak:     int, // most foes at once
    damage_taken: f32,
}

sim_init :: proc(s: ^Sim, seed: u64) {
    s^ = {}
    s.seed = seed
    s.rng = ve.rng_make(seed ~ 0x4f52_4445)
    ve.crowd_init(&s.crowd)
    s.crowd.use_grid = true
    s.crowd.parked_yield = true
    s.crowd.max_neighbors = 6
    s.crowd.neighbor_dist = 4
    s.crowd.time_horizon = 1.2
    s.crowd.arrive_dist = 0.3
    s.crowd.jobs = jobs_get()
    p := &s.player
    p.hp, p.max_hp, p.speed = 100, 100, 5.2
    p.level, p.next_xp = 1, 5
    p.magnet = 2.2
    p.nova_t = -1
    p.facing = 0
    p.hurt = 99
    // a first handful at the stones
    for i in 0 ..< 18 {
        a := f32(i) / 18 * math.TAU + ve.rng_range_f(&s.rng, -0.1, 0.1)
        foe_add(s, .Grunt, {math.cos(a), math.sin(a)} * ve.rng_range_f(&s.rng, 18, 26))
    }
    grid_rebuild(s)
}

sim_destroy :: proc(s: ^Sim) {
    delete(s.foes); delete(s.bolts); delete(s.gems); delete(s.corpses); delete(s.pts); delete(s.near)
    ve.crowd_destroy(&s.crowd)
    ve.spatial_grid_destroy(&s.grid)
    s^ = {}
}

@(private = "file")
horde_jobs: ve.Job_System
@(private = "file")
horde_jobs_up: bool

// One job system for the program, started by main (jobs_start): the crowd's
// velocity choice runs in parallel chunks; each agent's choice depends only
// on the step's start, so the result is the same as serial. Without it (the
// tests, which run on several threads at once) everything runs serially.
jobs_start :: proc() {
    if !horde_jobs_up { ve.jobs_init(&horde_jobs); horde_jobs_up = true }
}

jobs_get :: proc() -> ^ve.Job_System { return horde_jobs_up ? &horde_jobs : nil }

foe_add :: proc(s: ^Sim, kind: Foe_Kind, pos: [2]f32) {
    if len(s.foes) >= MAX_FOES && kind != .Warden { return }
    st := FOE[kind]
    speed := st.speed * ve.rng_range_f(&s.rng, 0.9, 1.1)
    ve.crowd_add(&s.crowd, pos, s.player.pos, st.radius, speed)
    s.next_id += 1
    append(&s.foes, Foe{id = s.next_id, kind = kind, hp = st.hp, phase = ve.rng_range_f(&s.rng, 0, 3), yaw = math.atan2(-pos.x, -pos.y)})
    s.peak = max(s.peak, len(s.foes))
}

foe_remove :: proc(s: ^Sim, i: int) {
    unordered_remove(&s.foes, i)
    unordered_remove(&s.crowd.agents, i)
}

clamp_arena :: proc(p: [2]f32, margin: f32) -> [2]f32 {
    d := linalg.length(p)
    lim := ARENA_R - margin
    return d > lim ? p / d * lim : p
}

// A spawn point 18-25 m from the keeper inside the ring (outside the view).
spawn_point :: proc(s: ^Sim) -> [2]f32 {
    pp := s.player.pos
    best: [2]f32
    for _ in 0 ..< 6 {
        a := ve.rng_range_f(&s.rng, 0, math.TAU)
        q := clamp_arena(pp + [2]f32{math.cos(a), math.sin(a)} * ve.rng_range_f(&s.rng, 18, 25), 1)
        best = q
        if linalg.length(q - pp) > 12 { break }
    }
    return best
}

spawn_step :: proc(s: ^Sim) {
    t := s.time
    rate := 2.6 + t * 0.11 // foes per second
    s.spawn_acc += rate * STEP
    for s.spawn_acc >= 1 {
        s.spawn_acc -= 1
        r := ve.rng_f32(&s.rng)
        kind := Foe_Kind.Grunt
        if t > 25 && r < 0.28 { kind = .Runner }
        if t > 50 && r > 0.9 { kind = .Brute }
        foe_add(s, kind, spawn_point(s))
    }
    // surges: a ring steps out of the stones and closes in
    SURGE := [2]f32{60, 125}
    if s.surges < len(SURGE) && t >= SURGE[s.surges] {
        s.surges += 1
        n := 50 + 20 * s.surges
        gap := ve.rng_range_f(&s.rng, 0, math.TAU) // one break in the ring
        for i in 0 ..< n {
            a := gap + 0.5 + f32(i) / f32(n) * (math.TAU - 1)
            foe_add(s, i % 7 == 0 ? .Brute : .Grunt, [2]f32{math.cos(a), math.sin(a)} * (ARENA_R - 2))
        }
    }
    if !s.warden && t >= WARDEN_AT {
        s.warden = true
        s.events += {.Warden}
        foe_add(s, .Warden, spawn_point(s))
    }
}

grid_rebuild :: proc(s: ^Sim) {
    resize(&s.pts, len(s.foes))
    for a, i in s.crowd.agents { s.pts[i] = a.pos }
    ve.spatial_grid_build_bounds(&s.grid, s.pts[:], GRID_CELL, {-ARENA_R - 2, -ARENA_R - 2}, {ARENA_R + 2, ARENA_R + 2})
}

// Foes within r of p (indices into foes; ascending).
foes_near :: proc(s: ^Sim, p: [2]f32, r: f32) -> []i32 {
    ve.spatial_grid_query(&s.grid, s.pts[:], p, r, &s.near)
    return s.near[:]
}

foe_hurt :: proc(s: ^Sim, i: int, dmg: f32, push: [2]f32 = {}) {
    f := &s.foes[i]
    if f.hp <= 0 { return }
    f.hp -= dmg
    f.flash = 0.12
    w: f32 = f.kind == .Warden ? 0.1 : (f.kind == .Brute ? 0.4 : 1)
    f.knock += push * w
    s.events += {.Hit}
}

// Remove the dead (highest index first so the swaps never move an unvisited
// dead one), drop their loot.
reap :: proc(s: ^Sim) {
    for i := len(s.foes) - 1; i >= 0; i -= 1 {
        f := s.foes[i]
        if f.hp > 0 { continue }
        pos := s.crowd.agents[i].pos
        st := FOE[f.kind]
        s.kills += 1
        s.events += {.Kill}
        if f.kind == .Warden { s.warden_down = true }
        if len(s.gems) < MAX_GEMS {
            append(&s.gems, Gem{pos = pos, xp = st.xp})
        } else {
            s.gems[i % MAX_GEMS].xp += st.xp
        }
        if ve.rng_chance(&s.rng, f.kind == .Grunt || f.kind == .Runner ? 0.012 : 0.25) {
            append(&s.gems, Gem{pos = pos + {0.4, 0}, heart = true})
        }
        if len(s.corpses) < 160 { append(&s.corpses, Corpse{pos = pos, yaw = f.yaw, kind = f.kind}) }
        foe_remove(s, i)
    }
}

// Out of the Level tab's pieces (the arena floor is flat: anything too tall to step over is a wall).
level_push :: proc(p: [2]f32, r: f32) -> [2]f32 { return ve.scene_level_push(&studio_level, {p.x, 0, p.y}, r, 1.8).xz }

offer_make :: proc(s: ^Sim) {
    s.choosing = true
    s.offers += 1
    pool := make([dynamic]Upgrade, 0, len(Upgrade), context.temp_allocator)
    for u in Upgrade { if s.player.ups[u] < UPGRADE_MAX { append(&pool, u) } }
    for len(pool) < 3 { append(&pool, Upgrade.Vigor) }
    ve.rng_shuffle(&s.rng, pool[:])
    for k in 0 ..< 3 { s.offer[k] = pool[k] }
}

upgrade_take :: proc(s: ^Sim, u: Upgrade) {
    p := &s.player
    p.ups[u] = min(p.ups[u] + 1, UPGRADE_MAX)
    switch u {
    case .Vigor: p.max_hp += 25; p.hp = p.max_hp
    case .Swift: p.speed *= 1.12
    case .Magnet: p.magnet += 1.5
    case .Bolt_Rate, .Bolt_Damage, .Multishot, .Pierce, .Nova, .Blades:
    }
}

bolt_interval :: proc(p: ^Player) -> f32 { return 0.62 * math.pow(f32(0.8), f32(p.ups[.Bolt_Rate])) }
bolt_damage :: proc(p: ^Player) -> f32 { return 11 + 6 * f32(p.ups[.Bolt_Damage]) }
nova_radius :: proc(p: ^Player) -> f32 { return 4.5 + f32(p.ups[.Nova]) }
nova_damage :: proc(p: ^Player) -> f32 { return 30 + 15 * f32(p.ups[.Nova]) }
NOVA_COOLDOWN :: f32(7)
DASH_COOLDOWN :: f32(2.4)
DASH_TIME :: f32(0.22)

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    if s.outcome != .None { return }
    p := &s.player
    if s.choosing {
        if in_.pick >= 1 && in_.pick <= 3 {
            upgrade_take(s, s.offer[in_.pick - 1])
            s.choosing = false
            if p.xp >= p.next_xp { level_up(s) } // the next level waits its turn
        }
        return
    }
    s.steps += 1
    s.time += STEP
    spawn_step(s)
    // the keeper
    mv := in_.move
    if l := linalg.length(mv); l > 1 { mv /= l }
    p.dash_cd = max(p.dash_cd - STEP, 0)
    p.nova_cd = max(p.nova_cd - STEP, 0)
    p.hurt += STEP
    if in_.dash && p.dash_cd <= 0 {
        d := linalg.length(mv) > 0.1 ? linalg.normalize(mv) : [2]f32{math.sin(p.facing), math.cos(p.facing)}
        p.dash_dir, p.dash_t, p.dash_cd = d, DASH_TIME, DASH_COOLDOWN
        s.events += {.Dash}
    }
    if p.dash_t > 0 {
        p.dash_t -= STEP
        p.vel = p.dash_dir * 19
    } else {
        p.vel = mv * p.speed
    }
    p.pos = clamp_arena(level_push(p.pos + p.vel * STEP, PLAYER_R), PLAYER_R + 0.6)
    if linalg.length(mv) > 0.1 { p.facing = math.atan2(mv.x, mv.y) }
    // the horde: each foe walks to a slot on a ring round the keeper
    for &a, i in s.crowd.agents {
        f := &s.foes[i]
        d := a.pos - p.pos
        l := linalg.length(d)
        dir := l > 1e-4 ? d / l : [2]f32{math.cos(f32(i)), math.sin(f32(i))}
        a.goal = p.pos + dir * (PLAYER_R + a.radius + 0.05)
    }
    if s.steps % CROWD_EVERY == 0 {
        ve.crowd_step(&s.crowd, STEP * CROWD_EVERY)
    } else {
        for &a in s.crowd.agents { a.pos += a.vel * STEP }
    }
    for &a, i in s.crowd.agents {
        f := &s.foes[i]
        a.pos += f.knock * STEP
        f.knock *= 0.82
        a.pos = clamp_arena(level_push(a.pos, a.radius), a.radius)
        f.flash = max(f.flash - STEP, 0)
        f.blade_cd = max(f.blade_cd - STEP, 0)
        if linalg.length(a.vel) > 0.3 { f.yaw = math.atan2(a.vel.x, a.vel.y) }
    }
    grid_rebuild(s)
    // touched: hurt the keeper (not while dashing)
    for &f in s.foes { f.attacking = false }
    dps: f32
    for j in foes_near(s, p.pos, PLAYER_R + 1.2 + 0.15) {
        a := &s.crowd.agents[j]
        f := &s.foes[j]
        d := a.pos - p.pos
        if linalg.length(d) > PLAYER_R + a.radius + 0.15 { continue }
        f.attacking = true
        f.yaw = math.atan2(-d.x, -d.y)
        dps += FOE[f.kind].dps
    }
    if dps > 0 && p.dash_t <= 0 {
        p.hp -= dps * STEP
        s.damage_taken += dps * STEP
        if p.hurt > 0.3 { s.events += {.Hurt}; p.hurt = 0 }
    }
    // bolts: a volley at the nearest foe (more bolts fan out)
    p.bolt_cd -= STEP
    if p.bolt_cd <= 0 {
        t := ve.spatial_grid_nearest(&s.grid, s.pts[:], p.pos, 15)
        if t >= 0 {
            p.bolt_cd = bolt_interval(p)
            aim := s.pts[t] - p.pos
            base := math.atan2(aim.y, aim.x)
            n := 1 + p.ups[.Multishot]
            for k in 0 ..< n {
                a := base + (f32(k) - f32(n - 1) / 2) * 0.16
                append(&s.bolts, Bolt{pos = p.pos, vel = {math.cos(a), math.sin(a)} * 24, dmg = bolt_damage(p), pierce = 1 + p.ups[.Pierce], ttl = 0.75})
            }
            s.events += {.Bolt}
        } else {
            p.bolt_cd = 0.1
        }
    }
    for i := 0; i < len(s.bolts); {
        b := &s.bolts[i]
        b.pos += b.vel * STEP
        b.ttl -= STEP
        for j in foes_near(s, b.pos, 1.3) {
            if b.pierce <= 0 { break }
            f := &s.foes[j]
            if f.hp <= 0 || linalg.length(s.pts[j] - b.pos) > s.crowd.agents[j].radius + 0.25 { continue }
            seen := false
            for h in b.hits[:b.nhits] { if h == f.id { seen = true } }
            if seen { continue }
            foe_hurt(s, int(j), b.dmg, linalg.normalize0(b.vel) * 5)
            if b.nhits < len(b.hits) { b.hits[b.nhits] = f.id; b.nhits += 1 }
            b.pierce -= 1
        }
        if b.ttl <= 0 || b.pierce <= 0 || linalg.length(b.pos) > ARENA_R + 2 { unordered_remove(&s.bolts, i); continue }
        i += 1
    }
    // blades: orbiting embers
    nb := p.ups[.Blades]
    if nb > 0 {
        p.blade_a += STEP * 3.4
        for k in 0 ..< nb {
            bp := blade_pos(p, k, nb)
            for j in foes_near(s, bp, 1.6) {
                f := &s.foes[j]
                if f.blade_cd > 0 || linalg.length(s.pts[j] - bp) > s.crowd.agents[j].radius + 0.55 { continue }
                f.blade_cd = 0.35
                foe_hurt(s, int(j), 9, linalg.normalize0(s.pts[j] - p.pos) * 4)
            }
        }
    }
    // nova
    if p.nova_t >= 0 { p.nova_t += STEP; if p.nova_t > 0.45 { p.nova_t = -1 } }
    if in_.nova && p.nova_cd <= 0 {
        p.nova_cd = NOVA_COOLDOWN
        p.nova_t = 0
        s.events += {.Nova}
        r := nova_radius(p)
        for j in foes_near(s, p.pos, r) {
            d := s.pts[j] - p.pos
            foe_hurt(s, int(j), nova_damage(p), linalg.normalize0(d) * 16)
        }
    }
    reap(s)
    grid_rebuild(s) // the pilot and the renderer read the grid after the step
    // embers and hearts
    for i := 0; i < len(s.gems); {
        g := &s.gems[i]
        d := p.pos - g.pos
        l := linalg.length(d)
        if l < p.magnet { g.pull = true }
        if g.pull { g.pos += d / max(l, 1e-4) * min(14 * STEP, l) }
        if l < PLAYER_R + 0.35 {
            if g.heart { p.hp = min(p.hp + 20, p.max_hp) } else { p.xp += g.xp }
            s.events += {.Gem}
            unordered_remove(&s.gems, i)
            continue
        }
        i += 1
    }
    for i := 0; i < len(s.corpses); {
        s.corpses[i].t += STEP
        if s.corpses[i].t > 1.6 { ordered_remove(&s.corpses, i); continue }
        i += 1
    }
    if p.xp >= p.next_xp { level_up(s) }
    // the end
    if p.hp <= 0 {
        p.hp = 0
        s.outcome, s.why = .Lose, "the tide took the lantern"
        s.events += {.Lose}
    } else if s.time >= DAWN {
        s.outcome, s.why = .Win, "dawn"
        s.events += {.Win}
    }
}

level_up :: proc(s: ^Sim) {
    p := &s.player
    p.xp -= p.next_xp
    p.level += 1
    p.next_xp = 5 + p.level * 4 + p.level * p.level / 2
    s.events += {.Level}
    offer_make(s)
}

blade_pos :: proc(p: ^Player, k, n: int) -> [2]f32 {
    a := p.blade_a + f32(k) / f32(n) * math.TAU
    return p.pos + [2]f32{math.cos(a), math.sin(a)} * 2.1
}

sim_check :: proc(s: ^Sim) -> (ok: bool, why: string) {
    p := &s.player
    switch {
    case p.hp > p.max_hp + 1e-3: return false, "health over the most"
    case math.is_nan(p.pos.x) || math.is_nan(p.pos.y): return false, "the keeper's position is NaN"
    case linalg.length(p.pos) > ARENA_R: return false, "the keeper left the ring"
    case len(s.foes) != len(s.crowd.agents): return false, "foes and crowd agents differ"
    case len(s.foes) > MAX_FOES + 1: return false, "too many foes"
    case len(s.gems) > MAX_GEMS + 64: return false, "too many embers"
    }
    for a in s.crowd.agents {
        if math.is_nan(a.pos.x) || math.is_nan(a.pos.y) { return false, "a foe position is NaN" }
        if linalg.length(a.pos) > ARENA_R + 0.01 { return false, "a foe left the ring" }
    }
    for f in s.foes { if f.hp <= 0 { return false, "a dead foe stayed" } }
    return true, ""
}

sim_hash :: proc(s: ^Sim) -> u64 {
    h := u64(14695981039346656037)
    mix :: proc(h: ^u64, v: u64) { h^ = (h^ ~ v) * 1099511628211 }
    mixf :: proc(h: ^u64, f: f32) { mix(h, u64(transmute(u32)f)) }
    p := &s.player
    mixf(&h, p.pos.x); mixf(&h, p.pos.y); mixf(&h, p.hp); mix(&h, u64(p.xp)); mix(&h, u64(p.level))
    mix(&h, u64(s.kills)); mix(&h, u64(len(s.foes))); mix(&h, u64(s.steps)); mix(&h, u64(len(s.gems)))
    for a in s.crowd.agents { mixf(&h, a.pos.x); mixf(&h, a.pos.y) }
    for u in Upgrade { mix(&h, u64(p.ups[u])) }
    return h
}

// ---------------------------------------------------------------- pilots

// The good pilot looks half a second ahead along 16 headings (and standing)
// and takes the one with the least danger, a pull toward embers and away
// from the stones; sets off the nova in a crowd, dashes out when pressed in.
// The bad pilot walks at the nearest foe and never uses an ability.
Pilot :: struct {
    good: bool,
}

PICK_ORDER := [?]Upgrade{.Multishot, .Bolt_Rate, .Blades, .Bolt_Damage, .Vigor, .Nova, .Pierce, .Swift, .Magnet}

pilot_input :: proc(pl: ^Pilot, s: ^Sim) -> (in_: Sim_Input) {
    p := &s.player
    if s.choosing {
        in_.pick = 1
        if pl.good {
            best := 99
            for k in 0 ..< 3 {
                for u, r in PICK_ORDER { if u == s.offer[k] && r < best { best = r; in_.pick = k + 1 } }
            }
        }
        return
    }
    if !pl.good {
        if len(s.foes) > 0 {
            t := ve.spatial_grid_nearest(&s.grid, s.pts[:], p.pos, 100)
            if t >= 0 { in_.move = linalg.normalize0(s.pts[t] - p.pos) }
        }
        return
    }
    near := foes_near(s, p.pos, 10)
    crowded := 0
    pressed := 0
    for j in near {
        d := linalg.length(s.pts[j] - p.pos)
        if d < nova_radius(p) - 0.5 { crowded += 1 }
        if d < PLAYER_R + s.crowd.agents[j].radius + 0.8 { pressed += 1 }
    }
    // the nearest embers (a few, cheap)
    gem_at, gem_d := [2]f32{}, f32(1e9)
    for g in s.gems {
        d := linalg.length(g.pos - p.pos)
        if d < gem_d { gem_d, gem_at = d, g.pos }
    }
    best, best_cost := [2]f32{}, f32(1e30)
    LOOK :: f32(0.5)
    for k in 0 ..= 16 {
        dir := k == 16 ? [2]f32{} : [2]f32{math.cos(f32(k) / 16 * math.TAU), math.sin(f32(k) / 16 * math.TAU)}
        q := p.pos + dir * p.speed * LOOK
        cost: f32
        for j in near {
            a := &s.crowd.agents[j]
            fq := a.pos + a.vel * LOOK
            d := max(linalg.length(fq - q) - a.radius - PLAYER_R, 0.15)
            w: f32 = s.foes[j].kind == .Warden ? 6 : (s.foes[j].kind == .Brute ? 2.5 : 1)
            cost += w / (d * d)
        }
        edge := linalg.length(q) - (ARENA_R - 12)
        if edge > 0 { cost += edge * edge * 0.5 }
        cost += linalg.length(q) * 0.05 // a pull to the middle
        if gem_d < 12 && p.hp > p.max_hp * 0.35 { cost += linalg.length(gem_at - q) * 0.12 }
        if k == 16 { cost += 0.4 } // keep moving
        if cost < best_cost { best_cost, best = cost, dir }
    }
    in_.move = best
    in_.nova = crowded >= 5 || (s.warden && !s.warden_down && crowded >= 1 && p.hp < p.max_hp * 0.5)
    in_.dash = (pressed >= 2 || best_cost > 6) && linalg.length(best) > 0.1
    return
}
