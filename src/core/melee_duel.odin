package voidengine

// ============================================================================
// melee_duel — sword-and-shield melee for third-person action games.
//
//  - Directional blows: a forehand cut from the attacker's right, a backhand
//    from its left, an overhead and a thrust, each a wind-up, a strike window
//    and a recovery.
//  - Directional guards: the shield on the left arm covers the left side and
//    the front, it is raised over the head against an overhead; the right side
//    is covered with the sword. A guard only covers blows from the front arc.
//  - Timed parries: raising (or moving) the guard within parry_window of the
//    blow landing deflects it: the attacker is thrown off balance (staggered)
//    and the defender has a riposte window in which its own blow winds up
//    faster. Every raise or side change re-arms the window only after
//    parry_relock, so waving the guard about does not parry everything.
//  - Stamina: blows, blocks and parries cost it, it comes back after a short
//    pause (slower with the guard up). Below `exhausted` the guard is weak
//    (part of a blocked blow gets through, blows wind up slower and hit
//    softer); a block that empties the bar breaks the guard.
//  - Glancing vs solid: the blade's travel against the armour's normal where
//    it lands (zone of the body, the defender's turn, the curve of the plate)
//    and the armour's quality decide whether a blow bites or skids off.
//  - Interrupts: a solid hit staggers (a blow being wound up is lost); a
//    blocked blow throws the attacker back into a longer recovery, whose
//    second half (like any recovery's) can be turned into a guard.
//  - Duel_Brain: an opponent that reads wind-ups after a reaction time,
//    blocks the right side (or the wrong one, by skill), times parries,
//    ripostes, attacks the side the guard leaves open and backs off to
//    breathe when its stamina is low. Seeded Rng: deterministic.
//
// Plain data, fixed step, no allocation; saves through Ser_Writer.
//
//   f := ve.duel_fighter_make(ve.DUEL_KNIGHT)
//   ve.duel_attack(&f, .Right)                  // on the attack button
//   ve.duel_guard_set(&f, held, .Left)          // every step
//   if ve.duel_step(&f, STEP) && in_reach {     // true while the blow can land
//       geo := ve.duel_blow_geometry(f.dir, a_pos, a_fwd, d_pos, d_fwd, ve.duel_landing(&f, &foe))
//       r := ve.duel_resolve(&f, &foe, geo)       // r.damage to the foe's health
//   }
// ============================================================================

import "core:math"
import "core:math/linalg"

// A blow, as the attacker swings it.
Duel_Dir :: enum u8 {
    Right,  // forehand: from the attacker's right shoulder across (lands on the defender's left)
    Left,   // backhand: from the attacker's left (lands on the defender's right)
    Over,   // overhead, down onto the helm and shoulders
    Thrust, // the point, straight in
}

// Where a guard is held (and where a blow lands), from the defender's side.
Duel_Guard :: enum u8 {
    Left,   // shield side
    Right,  // sword side
    High,   // shield over the head
    Centre, // shield square in front
}

Duel_State :: enum u8 { Ready, Windup, Strike, Recover, Guard, Stagger, Broken }

Duel_Outcome :: enum u8 { None, Parried, Blocked, Guard_Broken, Glance, Hit }

Duel_Def :: struct {
    windup, strike, recover: f32, // blow timeline (seconds)
    damage:  f32,                  // a solid blow on unarmoured flesh
    reach:   f32,                  // metres from the attacker's origin (for the caller's range test)
    stamina: f32,                  // maximum
    regen:       f32,              // per second, ready
    regen_guard: f32,              // per second, guard up
    regen_delay: f32,              // seconds after spending before it comes back
    cost_blow:         f32,
    cost_block_shield: f32,        // per point of the blow's damage
    cost_block_sword:  f32,
    cost_parry:        f32,        // the parrier's cost
    cost_parried:      f32,        // the parried attacker's loss
    parry_window:   f32,           // seconds after a raise during which a block is a parry
    parry_relock:   f32,           // seconds after a raise before another raise can parry
    riposte_window: f32,           // seconds after a parry that a blow is a riposte
    riposte_speed:  f32,           // wind-up scale of a riposte (< 1 is faster)
    stagger:         f32,          // seconds off balance after a solid hit
    parried_stagger: f32,          // ... after being parried
    broken:          f32,          // ... after a guard break
    recoil:          f32,          // extra recovery after a blow is blocked
    exhausted: f32,                // fraction of the bar below which the guard is weak
    armour:    f32,                // 0 cloth .. 1 full plate (glance threshold and damage)
}

// A knight in mail and plate with a heater shield and an arming sword.
DUEL_KNIGHT :: Duel_Def{
    windup = 0.42, strike = 0.16, recover = 0.38, damage = 30, reach = 1.75,
    stamina = 100, regen = 24, regen_guard = 14, regen_delay = 0.5,
    cost_blow = 12, cost_block_shield = 0.35, cost_block_sword = 0.7, cost_parry = 6, cost_parried = 12,
    parry_window = 0.15, parry_relock = 0.45, riposte_window = 0.7, riposte_speed = 0.55,
    stagger = 0.5, parried_stagger = 0.6, broken = 1.1, recoil = 0.15,
    exhausted = 0.25, armour = 0.6,
}

DUEL_GUARD_ARC_COS :: f32(0.3) // a guard covers blows from within ~72 degrees of the facing

Duel_Fighter :: struct {
    def:       Duel_Def,
    state:     Duel_State,
    t, dur:    f32,        // seconds in the state; length of a timed state
    dir:       Duel_Dir,   // the blow (Windup, Strike, Recover)
    guard:     Duel_Guard, // the side guarded (Guard)
    stamina:   f32,
    spent_s:   f32,        // seconds since stamina was last spent
    guard_s:   f32,        // seconds since the guard was raised or moved
    armed:     bool,       // this raise can parry (it came after the relock)
    relock_s:  f32,        // > 0: a raise now does not parry
    riposte_s: f32,        // > 0: a blow started now is a riposte
    riposte:   bool,       // the current blow is a riposte
    hit_done:  bool,       // the current blow has connected (hit, block or parry)
    last:      Duel_Outcome, // of the last blow this fighter received
    // counts (HUD, tests, showcase lines)
    blows, hits, glances, blocks, parries, breaks, ripostes, staggers, interrupts: int,
}

duel_fighter_make :: proc "contextless" (def: Duel_Def) -> Duel_Fighter {
    return {def = def, state = .Ready, stamina = def.stamina, spent_s = 99, guard_s = 99}
}

// The guard that meets a blow: a forehand lands on the defender's left, etc.
duel_guard_for :: proc "contextless" (d: Duel_Dir) -> Duel_Guard {
    switch d {
    case .Right: return .Left
    case .Left: return .Right
    case .Over: return .High
    case .Thrust: return .Centre
    }
    return .Centre
}

// Whether a guard held on `g` stops a blow landing on `zone`. The shield
// held on the left also covers the front and the shield held in front also
// covers the left; the sword side and the head need their own guard.
duel_guard_covers :: proc "contextless" (g, zone: Duel_Guard) -> bool {
    if g == zone { return true }
    return (g == .Left && zone == .Centre) || (g == .Centre && zone == .Left)
}

// The shield takes blows on the left, high and centre; the sword on the right.
duel_guard_shield :: proc "contextless" (g: Duel_Guard) -> bool { return g != .Right }

duel_exhausted :: proc "contextless" (f: ^Duel_Fighter) -> bool { return f.stamina < f.def.exhausted * f.def.stamina }

// Ready or guarding: free to start a blow or change the guard.
duel_can_act :: proc "contextless" (f: ^Duel_Fighter) -> bool { return f.state == .Ready || f.state == .Guard }

// A blow is under way (wind-up, strike or recovery).
duel_busy :: proc "contextless" (f: ^Duel_Fighter) -> bool { return f.state == .Windup || f.state == .Strike || f.state == .Recover }

// A block made now would be a parry.
duel_parrying :: proc "contextless" (f: ^Duel_Fighter) -> bool {
    return f.state == .Guard && f.armed && f.guard_s <= f.def.parry_window
}

@(private = "file")
duel_spend :: proc "contextless" (f: ^Duel_Fighter, n: f32) {
    f.stamina -= n
    f.spent_s = 0
}

@(private = "file")
duel_enter :: proc "contextless" (f: ^Duel_Fighter, s: Duel_State, dur: f32) {
    f.state, f.t, f.dur = s, 0, dur
}

// Start a blow. Refused while another blow, a stagger or a broken guard
// lasts, and when the bar cannot pay half the blow's cost.
duel_attack :: proc "contextless" (f: ^Duel_Fighter, d: Duel_Dir) -> bool {
    if !duel_can_act(f) || f.stamina < f.def.cost_blow * 0.5 { return false }
    scale := f32(1)
    f.riposte = f.riposte_s > 0
    if f.riposte { scale = f.def.riposte_speed; f.ripostes += 1 }
    if duel_exhausted(f) { scale *= 1.25 }
    f.riposte_s = 0
    f.dir = d
    f.hit_done = false
    f.blows += 1
    duel_spend(f, f.def.cost_blow)
    duel_enter(f, .Windup, f.def.windup * scale)
    return true
}

// Hold (up = true) or drop the guard, on a side. A raise, or moving a held
// guard to another side, opens a parry window when the last one was at
// least parry_relock ago.
duel_guard_set :: proc "contextless" (f: ^Duel_Fighter, up: bool, side: Duel_Guard) {
    switch f.state {
    case .Ready:
        if !up { return }
        f.state, f.t, f.dur = .Guard, 0, 0
    case .Guard:
        if !up { f.state, f.t = .Ready, 0; return }
        if side == f.guard { return }
    case .Recover:
        // the second half of a recovery can be turned into a guard, a block
        // only (the arm is still coming back: no parry from it)
        if !up || f.t < f.dur * 0.5 { return }
        f.state, f.t, f.dur = .Guard, 0, 0
        f.riposte = false
        f.guard, f.guard_s, f.armed = side, 0, false
        f.relock_s = f.def.parry_relock
        return
    case .Windup, .Strike, .Stagger, .Broken:
        return
    }
    f.guard = side
    f.guard_s = 0
    f.armed = f.relock_s <= 0
    f.relock_s = f.def.parry_relock
}

// Advance one step. Returns true while the current blow can land (the strike
// window, until it connects): the caller tests the reach and calls
// duel_resolve.
duel_step :: proc "contextless" (f: ^Duel_Fighter, dt: f32) -> (striking: bool) {
    f.t += dt
    f.spent_s += dt
    f.guard_s += dt
    f.relock_s = max(f.relock_s - dt, 0)
    f.riposte_s = max(f.riposte_s - dt, 0)
    for f.dur > 0 && f.t >= f.dur {
        rest := f.t - f.dur
        switch f.state {
        case .Windup:
            duel_enter(f, .Strike, f.def.strike)
        case .Strike:
            duel_enter(f, .Recover, f.def.recover)
        case .Recover, .Stagger, .Broken:
            // the arm comes back from a broken guard with some breath in it
            if f.state == .Broken { f.stamina = max(f.stamina, f.def.stamina * 0.3) }
            duel_enter(f, .Ready, 0)
            f.riposte = false
        case .Ready, .Guard:
            f.dur = 0
        }
        f.t = rest
        if f.state == .Ready { f.t = 0; break }
    }
    if f.spent_s >= f.def.regen_delay {
        rate := f32(0)
        #partial switch f.state {
        case .Ready: rate = f.def.regen
        case .Guard: rate = f.def.regen_guard
        }
        f.stamina = min(f.stamina + rate * dt, f.def.stamina)
    }
    return f.state == .Strike && !f.hit_done
}

// Geometry of one blow at the moment it lands, for duel_resolve.
Duel_Blow_Geo :: struct {
    facing_cos: f32,        // defender's facing . direction to the attacker (guard arc)
    zone:       Duel_Guard, // where on the defender it lands
    incidence:  f32,        // |blade travel . armour normal|, 0 skims .. 1 square
}

// Where on the plate a blow lands, as a signed offset (-1..1) from the
// square spot: a deterministic spread from the two fighters' counts.
duel_landing :: proc "contextless" (att, def: ^Duel_Fighter) -> f32 {
    h := u64(att.blows) * 0x9E3779B97F4A7C15 ~ u64(def.hits + def.blocks * 7 + def.glances * 13) * 0xBF58476D1CE4E5B9
    h ~= h >> 31
    h *= 0x94D049BB133111EB
    h ~= h >> 29
    return f32(h & 0xFFFF) / 32767.5 - 1
}

// The plate's curve by zone: how far an off-centre landing turns the
// surface away from the blade (the helm and pauldrons are round, the breast
// and the shield-side flank flatter).
DUEL_ZONE_CURVE :: [Duel_Guard]f32{.Left = 0.85, .Right = 0.85, .High = 0.9, .Centre = 0.9}

// Blade travel and armour normal from the fighters' positions and headings
// (horizontal unit vectors) for a blow `d`; `landing` from duel_landing.
duel_blow_geometry :: proc "contextless" (d: Duel_Dir, att_pos, att_fwd, def_pos, def_fwd: [3]f32, landing: f32) -> (g: Duel_Blow_Geo) {
    up := [3]f32{0, 1, 0}
    af := linalg.normalize0([3]f32{att_fwd.x, 0, att_fwd.z})
    df := linalg.normalize0([3]f32{def_fwd.x, 0, def_fwd.z})
    ar := linalg.cross(af, up) // attacker's right
    dr := linalg.cross(df, up) // defender's right
    travel: [3]f32
    switch d {
    case .Right: travel = -ar * 0.85 + af * 0.35 - up * 0.25
    case .Left: travel = ar * 0.85 + af * 0.35 - up * 0.25
    case .Over: travel = -up * 0.85 + af * 0.4
    case .Thrust: travel = af
    }
    travel = linalg.normalize0(travel)
    to_att := att_pos - def_pos
    to_att.y = 0
    g.facing_cos = linalg.dot(df, linalg.normalize0(to_att))
    g.zone = duel_guard_for(d)
    normal: [3]f32
    switch g.zone {
    case .Left: normal = -dr
    case .Right: normal = dr
    case .High: normal = linalg.normalize0(up + df * 0.5)
    case .Centre: normal = df
    }
    curve := DUEL_ZONE_CURVE
    off := min(max(landing, -1), 1) * curve[g.zone]
    g.incidence = abs(linalg.dot(travel, normal)) * math.sqrt(max(1 - off * off, 0))
    return
}

Duel_Result :: struct {
    outcome:     Duel_Outcome,
    damage:      f32,  // to the defender's health
    shield:      bool, // a block or parry made with the shield
    interrupted: bool, // the defender's own blow was lost
    incidence:   f32,
}

// A blow by `att` reaches `def`: block, parry, guard break, glance or hit,
// with both fighters' states, stamina and counts updated.
duel_resolve :: proc "contextless" (att, def: ^Duel_Fighter, g: Duel_Blow_Geo) -> (r: Duel_Result) {
    att.hit_done = true
    r.incidence = g.incidence
    dmg := att.def.damage
    if att.riposte { dmg *= 1.2 }
    if duel_exhausted(att) { dmg *= 0.75 }
    if def.state == .Guard && g.facing_cos > DUEL_GUARD_ARC_COS && duel_guard_covers(def.guard, g.zone) {
        r.shield = duel_guard_shield(def.guard)
        if duel_parrying(def) {
            r.outcome = .Parried
            duel_spend(def, def.def.cost_parry)
            def.riposte_s = def.def.riposte_window
            def.parries += 1
            att.stamina = max(att.stamina - att.def.cost_parried, 0)
            att.spent_s = 0
            duel_enter(att, .Stagger, att.def.parried_stagger)
            att.staggers += 1
            def.last = r.outcome
            return
        }
        weak := duel_exhausted(def)
        cost := dmg * (r.shield ? def.def.cost_block_shield : def.def.cost_block_sword) * (weak ? 1.25 : 1)
        duel_spend(def, cost)
        if def.stamina <= 0 {
            def.stamina = 0
            r.outcome = .Guard_Broken
            r.damage = dmg * 0.35
            duel_enter(def, .Broken, def.def.broken)
            def.breaks += 1
        } else {
            r.outcome = .Blocked
            if weak { r.damage = dmg * 0.2 } // a tired arm gives
            def.blocks += 1
        }
        // the blow rebounds: the attacker reels back into a longer recovery
        duel_enter(att, .Recover, att.def.recover + att.def.recoil)
        def.last = r.outcome
        return
    }
    armour := def.def.armour
    solid := g.incidence >= 0.45 + 0.35 * armour
    if solid {
        r.outcome = .Hit
        r.damage = dmg * (1 - 0.3 * armour)
        def.hits += 1
        if def.state == .Windup || def.state == .Strike { r.interrupted = true; def.interrupts += 1 }
        // off balance already (staggered, guard broken): the clock is not reset,
        // so a fighter is never hit-locked
        if def.state != .Broken && def.state != .Stagger { duel_enter(def, .Stagger, def.def.stagger); def.staggers += 1 }
    } else {
        r.outcome = .Glance
        r.damage = dmg * 0.15 * (1 - 0.5 * armour)
        def.glances += 1
        // a glance only throws off a blow that is still being wound up
        if def.state == .Windup && def.t < def.dur * 0.5 {
            r.interrupted = true
            def.interrupts += 1
            duel_enter(def, .Stagger, def.def.stagger * 0.4)
            def.staggers += 1
        }
    }
    def.last = r.outcome
    return
}

// Seconds until the current blow's strike window opens (0 when it is open,
// -1 when there is no blow coming).
duel_time_to_strike :: proc "contextless" (f: ^Duel_Fighter) -> f32 {
    switch f.state {
    case .Windup: return max(f.dur - f.t, 0)
    case .Strike: return f.hit_done ? -1 : 0
    case .Ready, .Recover, .Guard, .Stagger, .Broken: return -1
    }
    return -1
}

// ---------------------------------------------------------------------------
// Brain
// ---------------------------------------------------------------------------

Duel_Plan :: enum u8 { None, Block, Parry }

Duel_Brain :: struct {
    rng:        Rng,
    skill:      f32, // chance to read a blow's side
    parry:      f32, // chance to time a parry when it reads one (and has the breath)
    aggression: f32, // 0.2 patient .. 1.5 relentless
    react:      f32, // seconds to read a wind-up
    // state
    seen:       int, // the foe's blow count last read
    plan:       Duel_Plan,
    side:       Duel_Guard,
    read_s:     f32, // seconds since the blow started (reaction)
    react_s:    f32, // this blow's reaction time
    wait_s:     f32, // seconds until the next own blow
    resting:    bool,
    rest_side:  Duel_Guard, // the guard held between blows
}

duel_brain_make :: proc "contextless" (seed: u64, skill, parry, aggression: f32) -> Duel_Brain {
    return {rng = rng_make(seed), skill = skill, parry = parry, aggression = aggression, react = 0.16, wait_s = 0.5, rest_side = .Left}
}

Duel_Intent :: struct {
    attack:   bool,
    dir:      Duel_Dir,
    guard:    bool,
    side:     Duel_Guard,
    advance:  f32, // -1 back off .. 1 close in (the caller moves the body)
}

// One step for `self` facing `foe` at distance `dist` (metres between the
// origins). The intent is meant to be applied with duel_attack /
// duel_guard_set before the next duel_step.
duel_brain_step :: proc "contextless" (b: ^Duel_Brain, self, foe: ^Duel_Fighter, dist: f32, dt: f32) -> (it: Duel_Intent) {
    reach := self.def.reach
    b.wait_s -= dt
    // breath: back off and keep the shield up until the bar is back
    if duel_exhausted(self) { b.resting = true }
    if b.resting && self.stamina > self.def.stamina * 0.6 { b.resting = false }

    // a new blow coming: read it once
    if foe.blows != b.seen && duel_busy(foe) {
        b.seen = foe.blows
        b.read_s = 0
        b.react_s = b.react * rng_range_f(&b.rng, 0.8, 1.3)
        read := rng_chance(&b.rng, b.skill * (duel_exhausted(self) ? 0.8 : 1))
        want := duel_guard_for(foe.dir)
        b.side = want
        if !read { b.side = Duel_Guard((int(want) + rng_range_i(&b.rng, 1, 3)) % 4) }
        b.plan = .Block
        // a parry needs a raise that arms: not while the last raise's relock
        // outlasts the blow's wind-up (that would only block, late)
        if read && !duel_exhausted(self) && rng_chance(&b.rng, b.parry) && self.relock_s <= max(duel_time_to_strike(foe) - self.def.parry_window * 0.55, 0) { b.plan = .Parry }
    }
    b.read_s += dt
    incoming := duel_time_to_strike(foe)
    it.guard = self.state == .Guard
    // a guard that is up stays where it is (each move re-arms the relock and spoils a parry)
    it.side = it.guard ? self.guard : b.rest_side

    switch {
    case incoming >= 0 && b.read_s >= b.react_s && b.plan != .None:
        // defend this blow
        it.side = b.side
        it.guard = true
        if b.plan == .Parry && incoming > self.def.parry_window * 0.55 {
            // wait to meet it: a guard held elsewhere stays there (moving it
            // at the last moment is the parry); one already on the side is
            // dropped so that the raise is fresh
            if self.state == .Guard && self.guard != b.side {
                it.side = self.guard
            } else {
                it.guard = false
            }
        }
        it.advance = 0
        return
    case incoming >= 0:
        // not read yet: whatever guard is up stays
        return
    }
    if foe.state != .Windup && foe.state != .Strike { b.plan = .None }

    // the opening after a parry, a stagger or a broken guard: strike now
    off_balance := (foe.state == .Stagger || foe.state == .Broken) && foe.dur - foe.t > self.def.windup * 0.8
    punish := off_balance || self.riposte_s > 0
    // a foe reeling back from its own blow cannot guard in time either
    opening := foe.state == .Recover && foe.dur - foe.t > self.def.windup
    it.advance = dist > reach * 0.85 ? 1 : (dist < 0.95 ? -0.6 : 0)
    if b.resting && !punish {
        // out of reach, guard down (the bar comes back faster than behind the shield)
        it.guard = false
        it.advance = dist < reach + 0.8 ? -1 : 0
        return
    }
    if duel_can_act(self) && dist <= reach * 1.02 && (punish || opening || b.wait_s <= 0) {
        // the side the foe's guard leaves open
        open: [4]Duel_Dir
        n := 0
        for d in Duel_Dir {
            if foe.state == .Guard && duel_guard_covers(foe.guard, duel_guard_for(d)) { continue }
            open[n] = d
            n += 1
        }
        if n == 0 { open[0], n = .Over, 1 }
        it.attack = true
        it.dir = open[rng_range_i(&b.rng, 0, n - 1)]
        if punish && rng_chance(&b.rng, 0.5) { it.dir = .Thrust }
        it.guard = false
        b.wait_s = rng_range_f(&b.rng, 0.8, 2.2) / max(b.aggression, 0.1)
        return
    }
    // between blows: ready, guard down (raised when a blow is read)
    it.guard = false
    it.side = b.rest_side
    return
}

// What a fighter shows the other right now, for its pose and a caption: a
// blow or a riposte winding up, a parry being timed (the guard drawn in on
// the side it read, waiting for the blade), a fresh raise inside the parry
// window, a held guard. `b` is the fighter's brain, nil for a player (no
// timing to show before the raise).
Duel_Tell :: enum u8 { None, Guard, Parry_Wait, Parry, Blow, Riposte }

duel_tell :: proc "contextless" (self, foe: ^Duel_Fighter, b: ^Duel_Brain) -> (tell: Duel_Tell, side: Duel_Guard) {
    #partial switch self.state {
    case .Windup, .Strike:
        return self.riposte ? .Riposte : .Blow, duel_guard_for(self.dir)
    }
    if duel_parrying(self) { return .Parry, self.guard }
    if b != nil && b.plan == .Parry && b.read_s >= b.react_s && duel_time_to_strike(foe) >= 0 { return .Parry_Wait, b.side }
    if self.state == .Guard { return .Guard, self.guard }
    return .None, self.guard
}

duel_fighter_write :: proc(w: ^Ser_Writer, f: ^Duel_Fighter) {
    ser_write_u8(w, u8(f.state)); ser_write_f32(w, f.t); ser_write_f32(w, f.dur)
    ser_write_u8(w, u8(f.dir)); ser_write_u8(w, u8(f.guard))
    ser_write_f32(w, f.stamina); ser_write_f32(w, f.spent_s); ser_write_f32(w, f.guard_s)
    ser_write_bool(w, f.armed); ser_write_f32(w, f.relock_s); ser_write_f32(w, f.riposte_s)
    ser_write_bool(w, f.riposte); ser_write_bool(w, f.hit_done); ser_write_u8(w, u8(f.last))
    for n in ([9]int{f.blows, f.hits, f.glances, f.blocks, f.parries, f.breaks, f.ripostes, f.staggers, f.interrupts}) { ser_write_i32(w, i32(n)) }
}

// The definition is not saved: pass the one the fighter was made with.
duel_fighter_read :: proc "contextless" (r: ^Ser_Reader, f: ^Duel_Fighter, def: Duel_Def) {
    f.def = def
    f.state = Duel_State(min(ser_read_u8(r), u8(Duel_State.Broken))); f.t = ser_read_f32(r); f.dur = ser_read_f32(r)
    f.dir = Duel_Dir(min(ser_read_u8(r), u8(Duel_Dir.Thrust))); f.guard = Duel_Guard(min(ser_read_u8(r), u8(Duel_Guard.Centre)))
    f.stamina = ser_read_f32(r); f.spent_s = ser_read_f32(r); f.guard_s = ser_read_f32(r)
    f.armed = ser_read_bool(r); f.relock_s = ser_read_f32(r); f.riposte_s = ser_read_f32(r)
    f.riposte = ser_read_bool(r); f.hit_done = ser_read_bool(r); f.last = Duel_Outcome(min(ser_read_u8(r), u8(Duel_Outcome.Hit)))
    f.blows = int(ser_read_i32(r)); f.hits = int(ser_read_i32(r)); f.glances = int(ser_read_i32(r))
    f.blocks = int(ser_read_i32(r)); f.parries = int(ser_read_i32(r)); f.breaks = int(ser_read_i32(r))
    f.ripostes = int(ser_read_i32(r)); f.staggers = int(ser_read_i32(r)); f.interrupts = int(ser_read_i32(r))
}

duel_brain_write :: proc(w: ^Ser_Writer, b: ^Duel_Brain) {
    for v in b.rng.s { ser_write_u64(w, v) }
    ser_write_i32(w, i32(b.seen)); ser_write_u8(w, u8(b.plan)); ser_write_u8(w, u8(b.side))
    ser_write_f32(w, b.read_s); ser_write_f32(w, b.react_s); ser_write_f32(w, b.wait_s)
    ser_write_bool(w, b.resting); ser_write_u8(w, u8(b.rest_side))
}

// Tuning (skill, parry, aggression, react) is not saved: read into a brain made with it.
duel_brain_read :: proc "contextless" (r: ^Ser_Reader, b: ^Duel_Brain) {
    for &v in b.rng.s { v = ser_read_u64(r) }
    b.seen = int(ser_read_i32(r)); b.plan = Duel_Plan(min(ser_read_u8(r), u8(Duel_Plan.Parry))); b.side = Duel_Guard(min(ser_read_u8(r), u8(Duel_Guard.Centre)))
    b.read_s = ser_read_f32(r); b.react_s = ser_read_f32(r); b.wait_s = ser_read_f32(r)
    b.resting = ser_read_bool(r); b.rest_side = Duel_Guard(min(ser_read_u8(r), u8(Duel_Guard.Centre)))
}
