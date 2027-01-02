package ashfall

// The simulation: a raid on an island streamed round the player
// (world_stream.odin: cells, props, the floating origin), walking and
// swimming on the KCC (kcc3d.odin, water3d.odin), husks with the melee brain
// (gameplay.odin: Foe_Brain, Attack_State, Health) holding three ruins, and
// salvage crates that are props of the stream: taking one is an edit of its
// cell. The bag (Inventory) holds BAG_CAP items; a lift pad takes you out if
// you hold interact on it for LIFT_S with no husk close. The storm closes the
// island at TIME_LIMIT. Fixed 60 Hz steps, deterministic per seed: the sim
// only looks NEAR metres round the player and those cells are always loaded.

import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

STEP :: f32(1) / 60
WORLD_TEXT :: #load("data/ashfall.vworld.json", string)

TIME_LIMIT :: f32(300)  // the storm closes the island
STORM_FROM :: f32(180)  // it starts rolling in
NEAR :: f32(150)        // the sim's reach round the player (m); its cells are kept loaded
LOOT_REACH :: f32(1.6)  // beyond the crate's radius
LOOT_S :: f32(1.0)      // holding interact at a crate opens it
LIFT_R :: f32(6)
LIFT_S :: f32(3)        // holding interact on a lift pad calls the lift
LIFT_CLEAR :: f32(14)   // no husk this close to call it
BAG_CAP :: 12
SEARCH_R :: f32(100)    // crates are looked for this close (inside the loaded square)
SEE_R :: f32(18)
RUINS :: 3
LIFTS :: 2
HUSKS_PER_RUIN :: 4
MEDKIT_HEAL :: f32(45)
KIT_MEDKITS :: 2        // medkits a raid takes from the stash

KIND_CRATE :: 4

PLAYER_SWING :: ve.Attack_Def{windup = 0.12, active = 0.12, recovery = 0.22, damage = 36, reach = 2.4, arc_deg = 120, height = 2}
FOE_SWING :: ve.Attack_Def{windup = 0.45, active = 0.15, recovery = 0.5, damage = 8, reach = 1.9, arc_deg = 90, height = 2}

// The loot: what a crate can hold and what it is worth in the stash.
LOOT_NAMES := [?]string{"scrap", "circuits", "medkit", "relic"}
LOOT_VALUE := [?]int{10, 35, 25, 120}

loot_value :: proc(inv: ^ve.Inventory) -> (v: int) {
    for n, i in LOOT_NAMES { v += ve.inventory_count(inv, n) * LOOT_VALUE[i] }
    return
}

bag_count :: proc(inv: ^ve.Inventory) -> (n: int) {
    for st in inv.stacks { n += st.count }
    return
}

Foe :: struct {
    pos:   [3]f32,
    yaw:   f32,
    brain: ve.Foe_Brain,
    hp:    ve.Health,
    atk:   ve.Attack_State,
    ruin:  int,
    flash: f32, // hit flash (render)
}

Sim_Event :: enum u8 { Swing, Hit, Hurt, Foe_Down, Loot, Full, Heal, Lift, Splash, Rebase, Win, Lose }

Sim_Input :: struct {
    move:     [2]f32, // x right, y forward (camera relative)
    look:     f32,    // camera yaw rate -1..1
    sprint:   bool,
    attack:   bool,   // press
    interact: bool,   // held: open a crate, call the lift
    heal:     bool,   // press: use a medkit
}

Sim :: struct {
    seed:     u64,
    desc:     ve.World_Desc,
    level:    ve.Scene_Level_Source, // Studio's Level tab pieces, and where their origin is
    col:      ve.R3D_Collision_World,
    ws:       ve.World_Stream,
    ww:       ve.Water_World,
    kcc:      ve.R3D_Kcc,
    yaw:      f32, // facing
    cam_yaw:  f32,
    hp:       ve.Health,
    atk:      ve.Attack_State,
    foes:     [dynamic]Foe,
    ruins:    [RUINS][3]f32, // local
    lifts:    [LIFTS][3]f32, // local
    bag:      ve.Inventory,
    target:   ve.World_Prop_Hit, // the crate being opened
    has_target: bool,
    loot_t:   f32,
    lift_t:   f32,
    lift:     int, // the pad being held, or -1
    time:     f32,
    steps:    int,
    outcome:  ve.Game_Outcome,
    why:      string,
    events:   bit_set[Sim_Event],
    shift:    [3]f32, // this step's floating-origin shift
    kills:    int,
    crates:   int,
    healed:   int,
    primes:   int,
    regen_s:  f32,
}

fwd_of :: proc "contextless" (yaw: f32) -> [3]f32 { return {-math.sin(yaw), 0, -math.cos(yaw)} }
yaw_of :: proc "contextless" (d: [3]f32) -> f32 { return math.atan2(-d.x, -d.z) }

rng_next :: proc "contextless" (r: ^u64) -> f32 {
    r^ = r^ * 6364136223846793005 + 1442695040888963407
    return f32(r^ >> 40) / f32(1 << 24)
}

// A raid: the island fresh, the player at the drop with `medkits` from the stash.
sim_init :: proc(s: ^Sim, seed: u64, medkits := 0) {
    s^ = {seed = seed, lift = -1}
    err: string
    s.desc, err = ve.world_desc_parse(WORLD_TEXT)
    assert(err == "", err)
    ve.world_stream_init(&s.ws, s.desc, &s.col)
    ve.water_add_ocean(&s.ww, s.desc.water_level)
    drop := ve.world_stream_poi_local(&s.ws, ve.world_stream_poi_find(&s.ws, "drop"))
    ve.world_stream_prime(&s.ws, drop)
    s.level = {level = &studio_level, offset = drop} // the Level tab's origin is here
    ve.scene_level_collide_moving(&s.level, &s.col)
    s.kcc = ve.r3d_kcc_default()
    s.kcc.walk_speed, s.kcc.run_speed, s.kcc.swim_speed = 3.2, 6.5, 2.4
    rng := seed * 0x9E3779B97F4A7C15 + 0xA5F0
    a := rng_next(&rng) * math.TAU
    ve.r3d_kcc_place(&s.kcc, &s.col, drop + {math.cos(a) * 6, 2, math.sin(a) * 6})
    s.hp = ve.health_make(100)
    if medkits > 0 { ve.inventory_add(&s.bag, "medkit", medkits) }
    for name, i in ([RUINS]string{"mill", "yard", "chapel"}) {
        p := ve.world_stream_poi_local(&s.ws, ve.world_stream_poi_find(&s.ws, name))
        s.ruins[i] = p
        for _ in 0 ..< HUSKS_PER_RUIN {
            fa := rng_next(&rng) * math.TAU
            d := 5 + rng_next(&rng) * 12
            fp := p + {math.cos(fa) * d, 0, math.sin(fa) * d}
            fp.y = ve.world_stream_height(&s.ws, fp.x, fp.z)
            f := Foe{pos = fp, yaw = rng_next(&rng) * math.TAU, hp = ve.health_make(60), ruin = i}
            f.brain = ve.foe_brain_make(fp)
            f.brain.aggro_range, f.brain.attack_range, f.brain.leash, f.brain.cooldown = SEE_R, 1.6, 40, 1.0
            append(&s.foes, f)
        }
    }
    for name, i in ([LIFTS]string{"north lift", "east lift"}) {
        s.lifts[i] = ve.world_stream_poi_local(&s.ws, ve.world_stream_poi_find(&s.ws, name))
    }
}

sim_destroy :: proc(s: ^Sim) {
    ve.world_stream_destroy(&s.ws)
    ve.r3d_world_destroy(&s.col)
    ve.world_desc_destroy(&s.desc)
    ve.water_destroy(&s.ww)
    delete(s.foes)
    ve.inventory_destroy(&s.bag)
}

// What crate `id` holds for this seed (one or two items).
crate_loot :: proc(seed, id: u64) -> (items: [2]int, n: int) {
    r := (seed ~ id * 0x9E3779B97F4A7C15) * 0xBF58476D1CE4E5B9 + 7
    roll :: proc(r: ^u64) -> int {
        x := rng_next(r)
        switch {
        case x < 0.5: return 0  // scrap
        case x < 0.75: return 1 // circuits
        case x < 0.9: return 2  // medkit
        }
        return 3                // relic
    }
    items[0], n = roll(&r), 1
    if rng_next(&r) < 0.35 { items[1], n = roll(&r), 2 }
    return
}

// Every cell within NEAR of p is loaded (else load them now: a hitch, counted).
@(private="file")
ensure_near :: proc(s: ^Sim, p: [3]f32) {
    for dz in -1 ..= 1 {
        for dx in -1 ..= 1 {
            q := p + {f32(dx) * NEAR, 0, f32(dz) * NEAR} * 0.7071
            if ve.world_stream_cell(&s.ws, ve.world_stream_key_at_local(&s.ws, q)) == nil {
                ve.world_stream_prime(&s.ws, p)
                s.primes += 1
                return
            }
        }
    }
}

@(private="file")
rebase :: proc(s: ^Sim, shift: [3]f32) {
    s.kcc.pos -= shift
    s.level.offset -= shift
    for &f in s.foes { f.pos -= shift; f.brain.home -= shift }
    for &r in s.ruins { r -= shift }
    for &l in s.lifts { l -= shift }
    ve.water_origin_hook(shift, &s.ww)
    s.shift += shift
    s.events += {.Rebase}
}

// The nearest unopened crate in reach of the player (or within radius).
crate_near :: proc(s: ^Sim, p: [3]f32, radius: f32) -> (hit: ve.World_Prop_Hit, ok: bool) {
    hits := make([dynamic]ve.World_Prop_Hit, context.temp_allocator)
    ve.world_stream_props_near(&s.ws, p, radius, &hits)
    best := max(f32)
    for h in hits {
        pr := s.ws.cells[h.key].props[h.index]
        if int(pr.kind) != KIND_CRATE { continue }
        d := linalg.length((h.pos - p).xz)
        // ties broken by id: the hit order follows the loaded cells
        if d < best - 1e-4 || (ok && abs(d - best) <= 1e-4 && pr.id < s.ws.cells[hit.key].props[hit.index].id) { best, hit, ok = d, h, true }
    }
    return
}

crate_in_reach :: proc(s: ^Sim) -> (hit: ve.World_Prop_Hit, ok: bool) {
    hit, ok = crate_near(s, s.kcc.pos, LOOT_REACH + 0.6)
    return
}

husk_near :: proc(s: ^Sim, p: [3]f32, r: f32) -> bool {
    for &f in s.foes { if !f.hp.dead && linalg.length((f.pos - p).xz) < r { return true } }
    return false
}

storm :: proc(s: ^Sim) -> f32 { return clamp((s.time - STORM_FROM) / (TIME_LIMIT - STORM_FROM), 0, 1) }

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    s.shift = {}
    if s.outcome != .None { return }
    s.steps += 1
    s.time += STEP
    // the world round the player: stream, rebase, keep the near cells in
    ve.world_stream_update(&s.ws, s.kcc.pos)
    if s.ws.shift != {} { rebase(s, s.ws.shift) }
    ensure_near(s, s.kcc.pos)
    ve.water_step(&s.ww, STEP)
    s.cam_yaw += in_.look * 2.4 * STEP
    wish := ve.r3d_kcc_wish(&s.kcc, in_.move, in_.sprint, s.cam_yaw)
    if s.has_target { wish = {} } // opening a crate: stand still
    was := s.kcc.swimming
    ve.r3d_kcc_swim_step(&s.kcc, &s.col, &s.ww, wish, 0, STEP)
    if s.kcc.swimming && !was { s.events += {.Splash} }
    // trees, rubble and crates: push out of them
    hits := make([dynamic]ve.World_Prop_Hit, context.temp_allocator)
    ve.world_stream_props_near(&s.ws, s.kcc.pos, 3, &hits)
    for h in hits {
        pr := s.ws.cells[h.key].props[h.index]
        r := s.ws.desc.props[pr.kind].radius * pr.scale + s.kcc.radius
        d := (s.kcc.pos - h.pos).xz
        if l := linalg.length(d); l < r && l > 1e-4 { s.kcc.pos.xz += d / l * (r - l) }
    }
    if linalg.length(wish.xz) > 0.2 && !ve.attack_busy(&s.atk) {
        s.yaw += clamp(ve.r3d_wrap_pi(yaw_of(wish) - s.yaw), -10 * STEP, 10 * STEP)
    }
    p := s.kcc.pos
    // the player's swing
    ve.health_tick(&s.hp, STEP)
    if in_.attack && !s.kcc.swimming && ve.attack_start(&s.atk, PLAYER_SWING) {
        s.events += {.Swing}
        s.has_target = false
        best, bd := -1, PLAYER_SWING.reach + 1.2
        for &f, i in s.foes {
            if f.hp.dead { continue }
            if d := linalg.length((f.pos - p).xz); d < bd { best, bd = i, d }
        }
        if best >= 0 && bd > 1e-3 { s.yaw = yaw_of(s.foes[best].pos - p) }
    }
    if _, hitting := ve.attack_step(&s.atk, STEP); hitting {
        fwd := fwd_of(s.yaw)
        for &f, i in s.foes {
            if f.hp.dead || i >= 64 || s.atk.hit_mask & (u64(1) << u64(i)) != 0 { continue }
            to := (f.pos - p).xz
            d := linalg.length(to)
            if d > PLAYER_SWING.reach + 0.5 { continue }
            if d > 0.3 && linalg.dot(to / d, fwd.xz) < math.cos(math.to_radians(PLAYER_SWING.arc_deg / 2)) { continue }
            s.atk.hit_mask |= u64(1) << u64(i)
            _, killed := ve.health_damage(&f.hp, PLAYER_SWING.damage, 0.2)
            f.flash = 0.2
            f.pos.xz += to / max(d, 0.3) * 0.6
            s.events += {.Hit}
            if killed { s.kills += 1; s.events += {.Foe_Down} }
        }
    }
    // the husks near the player
    any_near := false
    for &f in s.foes {
        f.flash = max(f.flash - STEP, 0)
        if f.hp.dead { continue }
        d := linalg.length((f.pos - p).xz)
        if d > NEAR { continue }
        if d < SEE_R { any_near = true }
        ve.health_tick(&f.hp, STEP)
        sees := d < SEE_R && !s.kcc.swimming
        move, attack := ve.foe_brain_step(&f.brain, f.pos, p, sees, ve.attack_busy(&f.atk), f.hp.dead, STEP)
        if attack { ve.attack_start(&f.atk, FOE_SWING) }
        if linalg.length(move) > 0 {
            f.pos += move * 3.2 * STEP
            f.yaw = yaw_of(move)
        } else if f.brain.state == .Attack {
            to := p - f.pos
            to.y = 0
            if linalg.length(to) > 1e-3 { f.yaw = yaw_of(to) }
        }
        if !ve.scene_level_empty(&studio_level) { f.pos = ve.scene_level_push(&studio_level, f.pos - s.level.offset, 0.4, 1.8) + s.level.offset }
        f.pos.y = ve.world_stream_height(&s.ws, f.pos.x, f.pos.z)
        if _, hitting := ve.attack_step(&f.atk, STEP); hitting && f.atk.hit_mask == 0 {
            if linalg.length((p - f.pos).xz) <= FOE_SWING.reach + 0.4 {
                f.atk.hit_mask = 1
                if dmg, _ := ve.health_damage(&s.hp, FOE_SWING.damage, 0.35); dmg > 0 { s.events += {.Hurt}; s.has_target = false }
            }
        }
    }
    for i in 0 ..< len(s.foes) {
        a := &s.foes[i]
        if a.hp.dead { continue }
        for j in i + 1 ..< len(s.foes) {
            b := &s.foes[j]
            if b.hp.dead { continue }
            d := (b.pos - a.pos).xz
            l := linalg.length(d)
            if l < 1.1 && l > 1e-4 { push := d / l * (1.1 - l) * 0.5; a.pos.xz -= push; b.pos.xz += push }
        }
    }
    s.regen_s = any_near ? 0 : s.regen_s + STEP
    if s.regen_s > 4 { ve.health_heal(&s.hp, 2 * STEP) }
    // the storm: out in it past STORM_FROM costs health, slowly at first
    if st := storm(s); st > 0 { s.hp.hp = max(s.hp.hp - st * 1.5 * STEP, 0); if s.hp.hp <= 0 { s.hp.dead = true } }
    // a medkit
    if in_.heal && s.hp.hp < s.hp.max_hp && ve.inventory_remove(&s.bag, "medkit") {
        ve.health_heal(&s.hp, MEDKIT_HEAL)
        s.healed += 1
        s.events += {.Heal}
    }
    // opening a crate: hold interact next to one
    if in_.interact && !s.kcc.swimming {
        if h, ok := crate_in_reach(s); ok {
            pr := s.ws.cells[h.key].props[h.index]
            if !s.has_target || h.key != s.target.key || h.index != s.target.index { s.loot_t = 0 }
            s.target, s.has_target = h, true
            s.yaw = yaw_of(h.pos - p)
            items, n := crate_loot(s.seed, pr.id)
            if bag_count(&s.bag) + n > BAG_CAP {
                if s.loot_t == 0 { s.events += {.Full} }
                s.loot_t = STEP // blocked: the bag is full
            } else {
                s.loot_t += STEP
                if s.loot_t >= LOOT_S {
                    for k in 0 ..< n { ve.inventory_add(&s.bag, LOOT_NAMES[items[k]]) }
                    ve.world_stream_remove(&s.ws, h.key, pr.id)
                    s.crates += 1
                    s.loot_t, s.has_target = 0, false
                    s.events += {.Loot}
                }
            }
        } else {
            s.has_target, s.loot_t = false, 0
        }
    } else {
        s.has_target, s.loot_t = false, 0
    }
    // the lift: hold interact on a pad with no husk close
    on := -1
    for l, i in s.lifts { if linalg.length((l - p).xz) < LIFT_R { on = i } }
    if on >= 0 && in_.interact && !s.has_target && !husk_near(s, s.lifts[on], LIFT_CLEAR) {
        if s.lift != on { s.lift_t = 0 }
        s.lift = on
        s.lift_t += STEP
    } else {
        s.lift, s.lift_t = -1, 0
    }
    switch {
    case s.hp.dead:
        s.outcome, s.why = .Lose, storm(s) > 0 ? "lost in the storm" : "fell to the husks"
        s.events += {.Lose}
    case s.lift >= 0 && s.lift_t >= LIFT_S:
        s.outcome, s.why = .Win, "extracted"
        s.events += {.Lift, .Win}
    case s.time >= TIME_LIMIT:
        s.outcome, s.why = .Lose, "caught in the storm"
        s.events += {.Lose}
    }
}

sim_check :: proc(s: ^Sim) -> (bool, string) {
    p := s.kcc.pos
    for v in p { if !(abs(v) < 1e5) { return false, "the player's position blew up" } }
    if abs(p.x) > s.desc.origin_threshold + 64 || abs(p.z) > s.desc.origin_threshold + 64 { return false, "the floating origin fell behind" }
    if s.hp.hp < 0 || s.hp.hp > s.hp.max_hp { return false, "health out of range" }
    if !s.kcc.swimming {
        g := ve.world_stream_height(&s.ws, p.x, p.z)
        if p.y < g - 0.6 { return false, "the player fell under the ground" }
    }
    if bag_count(&s.bag) > BAG_CAP { return false, "the bag is over capacity" }
    if len(s.col.tiles) != len(s.ws.cells) { return false, "collision tiles out of step with the cells" }
    return true, ""
}

sim_hash :: proc(s: ^Sim) -> u64 {
    h := u64(14695981039346656037)
    mix :: proc(h: ^u64, v: f32) { h^ = (h^ ~ u64(transmute(u32)v)) * 1099511628211 }
    w := ve.world_stream_world_pos(&s.ws, s.kcc.pos)
    mix(&h, f32(w.x)); mix(&h, f32(w.y)); mix(&h, f32(w.z)); mix(&h, s.hp.hp); mix(&h, s.yaw)
    for &f in s.foes { mix(&h, f.pos.x); mix(&h, f.pos.z); mix(&h, f.hp.hp) }
    for n in LOOT_NAMES { h = (h ~ u64(ve.inventory_count(&s.bag, n))) * 1099511628211 }
    // the edits (opened crates), whatever order the cells loaded in
    e := u64(0)
    for k, we in s.ws.edits {
        c := u64(transmute(u32)k.x) << 32 | u64(transmute(u32)k.y)
        for ed in we.edits { e += (c ~ ed.id ~ u64(ed.kind) << 56) * 0x9E3779B97F4A7C15 }
    }
    h = (h ~ e) * 1099511628211
    h = (h ~ u64(s.steps)) * 1099511628211
    h = (h ~ u64(s.ws.stats.rebases)) * 1099511628211
    return h
}

// ---------------------------------------------------------------------------
// Pilots: the good one opens the crates it finds on its way round the island
// (fighting husks that come close, healing when hurt) until the bag is
// nearly full or the storm is near, then goes to the nearest lift pad and
// extracts. The bad one walks into the mill's husks and never swings.

Pilot :: struct {
    good:  bool,
    way:   int,  // the next waypoint while no crate is in sight
    stuck: f32,
    last:  [3]f32,
    side:  f32,
}

pilot_input :: proc(pl: ^Pilot, s: ^Sim) -> (in_: Sim_Input) {
    p := s.kcc.pos
    steer :: proc(s: ^Sim, in_: ^Sim_Input, dir: [3]f32, speed: f32) {
        if linalg.length(dir.xz) < 1e-4 { return }
        diff := ve.r3d_wrap_pi(yaw_of(dir) - s.cam_yaw)
        in_.look = clamp(diff * 4, -1, 1)
        f := fwd_of(s.cam_yaw)
        r := [3]f32{-f.z, 0, f.x}
        d := linalg.normalize(dir)
        in_.move = {linalg.dot(d, r), linalg.dot(d, f)} * speed
    }
    go :: proc(pl: ^Pilot, s: ^Sim, in_: ^Sim_Input, to: [3]f32) {
        p := s.kcc.pos
        d := to - p
        d.y = 0
        steer(s, in_, d, 1)
        in_.sprint = true
        if s.steps % 60 == 0 {
            if linalg.length((p - pl.last).xz) < 1 { pl.stuck = 1.2; pl.side = pl.side >= 0 ? -1 : 1 }
            pl.last = p
        }
        if pl.stuck > 0 {
            pl.stuck -= STEP
            r := [3]f32{-d.z, 0, d.x} * pl.side
            steer(s, in_, linalg.normalize(d) + linalg.normalize(r) * 1.5, 1)
        }
    }
    if !pl.good {
        go(pl, s, &in_, s.ruins[0])
        in_.sprint = false
        return
    }
    tap := s.steps % 2 == 0
    if s.hp.hp < 45 && ve.inventory_count(&s.bag, "medkit") > 0 && tap { in_.heal = true; return }
    // a husk close: fight it
    foe, fd := -1, f32(1e9)
    for &f, i in s.foes {
        if f.hp.dead { continue }
        if d := linalg.length((f.pos - p).xz); d < fd && d < 8 { foe, fd = i, d }
    }
    if foe >= 0 {
        to := s.foes[foe].pos - p
        to.y = 0
        if fd > 1.9 { steer(s, &in_, to, 1) } else { steer(s, &in_, to, 0); in_.attack = tap }
        return
    }
    // home: the bag nearly full, or the storm close
    if bag_count(&s.bag) >= BAG_CAP - 3 || s.time > STORM_FROM - 60 {
        best, bd := 0, f32(1e9)
        for l, i in s.lifts { if d := linalg.length((l - p).xz); d < bd { best, bd = i, d } }
        if bd > LIFT_R - 2 { go(pl, s, &in_, s.lifts[best]); return }
        in_.interact = true
        return
    }
    // a crate in sight (and the bag takes what it holds)
    if h, ok := crate_near(s, p, SEARCH_R); ok {
        pr := s.ws.cells[h.key].props[h.index]
        _, n := crate_loot(s.seed, pr.id)
        if bag_count(&s.bag) + n <= BAG_CAP && !husk_near(s, h.pos, SEE_R + 4) {
            if linalg.length((h.pos - p).xz) > LOOT_REACH + 0.4 { go(pl, s, &in_, h.pos); return }
            in_.interact = true
            return
        }
    }
    // no crate in sight: round the island by the drop and between the ruins (not into them)
    ways := [?][3]f32{s.lifts[1] + {-120, 0, -60}, s.ruins[1] + {-50, 0, 70}, s.lifts[0] + {-60, 0, 90}, s.ruins[0] + {80, 0, 60}, s.ruins[2] + {90, 0, -40}}
    w := ways[pl.way % len(ways)]
    if linalg.length((w - p).xz) < 12 { pl.way += 1 }
    go(pl, s, &in_, w)
    return
}
