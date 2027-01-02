package voidengine_test

import "core:fmt"
import "core:testing"
import engine "../src/core"

@(private = "file")
STEP :: f32(1.0 / 60)

@(private = "file")
run :: proc(f: ^engine.Duel_Fighter, seconds: f32) -> (striking_steps: int) {
    n := int(seconds / STEP + 0.5)
    for _ in 0 ..< n { if engine.duel_step(f, STEP) { striking_steps += 1 } }
    return
}

// Face to face, 1.5 m apart along z: the attacker at the origin looking +z.
@(private = "file")
square :: proc(d: engine.Duel_Dir) -> engine.Duel_Blow_Geo {
    return engine.duel_blow_geometry(d, {0, 0, 0}, {0, 0, 1}, {0, 0, 1.5}, {0, 0, -1}, 0)
}

// Wind-up, strike, recovery, ready: the blow can land only in the strike window.
@(test)
test_duel_timeline :: proc(t: ^testing.T) {
    f := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    testing.expect(t, engine.duel_attack(&f, .Right))
    testing.expect_value(t, f.state, engine.Duel_State.Windup)
    testing.expect(t, !engine.duel_attack(&f, .Left)) // committed
    testing.expect_value(t, f.stamina, engine.DUEL_KNIGHT.stamina - engine.DUEL_KNIGHT.cost_blow)
    strikes := run(&f, 0.4)
    testing.expect_value(t, strikes, 0)
    testing.expect_value(t, f.state, engine.Duel_State.Windup)
    strikes = run(&f, 0.1)
    testing.expect_value(t, f.state, engine.Duel_State.Strike)
    testing.expect(t, strikes > 0)
    run(&f, 0.2)
    testing.expect_value(t, f.state, engine.Duel_State.Recover)
    run(&f, 0.4)
    testing.expect_value(t, f.state, engine.Duel_State.Ready)
    testing.expect_value(t, f.blows, 1)
}

// A guard on the side the blow lands stops it; the shield is cheaper than the
// sword and the attacker reels back into a longer recovery.
@(test)
test_duel_block_sides :: proc(t: ^testing.T) {
    k := engine.DUEL_KNIGHT
    for d in ([2]engine.Duel_Dir{.Right, .Left}) {
        a := engine.duel_fighter_make(k)
        b := engine.duel_fighter_make(k)
        side := engine.duel_guard_for(d)
        engine.duel_guard_set(&b, true, side)
        run(&b, 1) // well past the parry window
        engine.duel_attack(&a, d)
        for !engine.duel_step(&a, STEP) { engine.duel_step(&b, STEP) }
        before := b.stamina
        r := engine.duel_resolve(&a, &b, square(d))
        testing.expect_value(t, r.outcome, engine.Duel_Outcome.Blocked)
        testing.expect_value(t, r.damage, 0)
        cost := before - b.stamina
        if d == .Right {
            testing.expect(t, r.shield) // the forehand lands on the shield side
            testing.expectf(t, abs(cost - k.damage * k.cost_block_shield) < 1e-3, "shield block cost %v", cost)
        } else {
            testing.expect(t, !r.shield)
            testing.expectf(t, abs(cost - k.damage * k.cost_block_sword) < 1e-3, "sword block cost %v", cost)
        }
        testing.expect_value(t, a.state, engine.Duel_State.Recover)
        testing.expect_value(t, a.dur, k.recover + k.recoil)
        testing.expect(t, !engine.duel_step(&a, STEP)) // the blow is spent
    }
}

// The wrong side, or a guard facing away, lets the blow in.
@(test)
test_duel_wrong_guard :: proc(t: ^testing.T) {
    a := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    b := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    engine.duel_guard_set(&b, true, .Left)
    run(&b, 1)
    engine.duel_attack(&a, .Left) // backhand: lands on b's right, sword side
    for !engine.duel_step(&a, STEP) {}
    r := engine.duel_resolve(&a, &b, square(.Left))
    testing.expect_value(t, r.outcome, engine.Duel_Outcome.Hit)
    testing.expect(t, r.damage > 0)
    testing.expect_value(t, b.state, engine.Duel_State.Stagger)
    // the shield guard covers the front, but not from behind
    c := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    engine.duel_guard_set(&c, true, .Centre)
    run(&c, 1)
    a2 := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    engine.duel_attack(&a2, .Thrust)
    for !engine.duel_step(&a2, STEP) {}
    behind := engine.duel_blow_geometry(.Thrust, {0, 0, 0}, {0, 0, 1}, {0, 0, 1.5}, {0, 0, 1}, 0)
    testing.expect(t, behind.facing_cos < 0)
    r = engine.duel_resolve(&a2, &c, behind)
    testing.expect(t, r.outcome == .Hit || r.outcome == .Glance)
    testing.expect(t, engine.duel_guard_covers(.Left, .Centre) && engine.duel_guard_covers(.Centre, .Left))
    testing.expect(t, !engine.duel_guard_covers(.Left, .Right) && !engine.duel_guard_covers(.Left, .High))
}

// A raise just before the blow lands parries it: the attacker is staggered,
// the defender gets a riposte window and a faster blow out of it.
@(test)
test_duel_parry_riposte :: proc(t: ^testing.T) {
    k := engine.DUEL_KNIGHT
    a := engine.duel_fighter_make(k)
    b := engine.duel_fighter_make(k)
    engine.duel_attack(&a, .Over)
    for engine.duel_time_to_strike(&a) > 0.1 { engine.duel_step(&a, STEP); engine.duel_step(&b, STEP) }
    engine.duel_guard_set(&b, true, .High)
    testing.expect(t, b.armed)
    for !engine.duel_step(&a, STEP) { engine.duel_step(&b, STEP) }
    testing.expect(t, engine.duel_parrying(&b))
    r := engine.duel_resolve(&a, &b, square(.Over))
    testing.expect_value(t, r.outcome, engine.Duel_Outcome.Parried)
    testing.expect_value(t, a.state, engine.Duel_State.Stagger)
    testing.expect_value(t, a.dur, k.parried_stagger)
    testing.expect_value(t, b.parries, 1)
    testing.expect(t, b.riposte_s > 0)
    engine.duel_step(&b, STEP)
    testing.expect(t, engine.duel_attack(&b, .Thrust))
    testing.expect(t, b.riposte)
    testing.expectf(t, abs(b.dur - k.windup * k.riposte_speed) < 1e-4, "riposte wind-up %v", b.dur)
    // the riposte lands before the parried attacker has its feet back
    testing.expect(t, b.dur < a.dur - a.t)
    testing.expect_value(t, b.ripostes, 1)
}

// Raising the guard again inside the relock does not parry (no flailing).
@(test)
test_duel_parry_relock :: proc(t: ^testing.T) {
    a := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    b := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    engine.duel_guard_set(&b, true, .Left)
    run(&b, 0.1)
    engine.duel_guard_set(&b, false, .Left)
    run(&b, 0.1)
    engine.duel_guard_set(&b, true, .Left) // 0.2 s after the first raise
    testing.expect(t, !b.armed)
    engine.duel_attack(&a, .Right)
    for !engine.duel_step(&a, STEP) { engine.duel_step(&b, STEP) }
    r := engine.duel_resolve(&a, &b, square(.Right))
    testing.expect_value(t, r.outcome, engine.Duel_Outcome.Blocked)
    // a guard turned out of a recovery blocks but cannot parry
    c := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    engine.duel_attack(&c, .Right)
    for c.state != .Recover { engine.duel_step(&c, STEP) }
    engine.duel_guard_set(&c, true, .Left)
    testing.expect_value(t, c.state, engine.Duel_State.Recover) // too early
    for c.t < c.dur * 0.5 { engine.duel_step(&c, STEP) }
    engine.duel_guard_set(&c, true, .Left)
    testing.expect_value(t, c.state, engine.Duel_State.Guard)
    testing.expect(t, !c.armed && !engine.duel_parrying(&c))
    // moving a held guard counts as a raise: armed again after the relock
    run(&b, 1)
    engine.duel_guard_set(&b, true, .High)
    testing.expect(t, b.armed && engine.duel_parrying(&b))
}

// Blocks drain the bar; tired, the guard lets part of a blow through, and the
// block that empties it breaks the guard. The bar comes back after the pause.
@(test)
test_duel_stamina_guard_break :: proc(t: ^testing.T) {
    k := engine.DUEL_KNIGHT
    b := engine.duel_fighter_make(k)
    engine.duel_guard_set(&b, true, .Left) // shield side
    run(&b, 1)
    blow :: proc(k: engine.Duel_Def, b: ^engine.Duel_Fighter) -> engine.Duel_Result {
        a := engine.duel_fighter_make(k)
        engine.duel_attack(&a, .Right)
        for !engine.duel_step(&a, STEP) {}
        return engine.duel_resolve(&a, b, square(.Right))
    }
    // fresh: the shield takes it all
    r := blow(k, &b)
    testing.expect_value(t, r.outcome, engine.Duel_Outcome.Blocked)
    testing.expect_value(t, r.damage, 0)
    testing.expect(t, b.stamina < k.stamina)
    // tired: still a block, but some of it gets through and it costs more
    b.stamina = k.stamina * k.exhausted - 1
    testing.expect(t, engine.duel_exhausted(&b))
    before := b.stamina
    r = blow(k, &b)
    testing.expect_value(t, r.outcome, engine.Duel_Outcome.Blocked)
    testing.expect(t, r.damage > 0)
    testing.expect(t, before - b.stamina > k.damage * k.cost_block_shield)
    // the next one empties the bar and breaks the guard
    r = blow(k, &b)
    testing.expect_value(t, r.outcome, engine.Duel_Outcome.Guard_Broken)
    testing.expect(t, r.damage > 0)
    testing.expect_value(t, b.state, engine.Duel_State.Broken)
    testing.expect_value(t, b.stamina, 0)
    testing.expect(t, !engine.duel_attack(&b, .Right)) // reeling
    run(&b, k.broken + 0.05)
    testing.expect_value(t, b.state, engine.Duel_State.Ready)
    s0 := b.stamina
    run(&b, k.regen_delay + 1)
    testing.expect(t, b.stamina > s0 + k.regen * 0.9)
    // an empty bar cannot pay for a blow
    c := engine.duel_fighter_make(k)
    c.stamina = k.cost_blow * 0.4
    testing.expect(t, !engine.duel_attack(&c, .Right))
}

// Square blows bite, skimming ones glance: a thrust into the breast is solid,
// the same thrust at a man turned away skids off his flank, more plate
// glances more, and a glance does much less harm.
@(test)
test_duel_glance :: proc(t: ^testing.T) {
    k := engine.DUEL_KNIGHT
    hit :: proc(k: engine.Duel_Def, armour: f32, g: engine.Duel_Blow_Geo) -> engine.Duel_Result {
        a := engine.duel_fighter_make(k)
        dk := k
        dk.armour = armour
        b := engine.duel_fighter_make(dk)
        engine.duel_attack(&a, .Thrust)
        for !engine.duel_step(&a, STEP) {}
        return engine.duel_resolve(&a, &b, g)
    }
    sq := square(.Thrust)
    testing.expectf(t, sq.incidence > 0.99, "square thrust %v", sq.incidence)
    r := hit(k, k.armour, sq)
    testing.expect_value(t, r.outcome, engine.Duel_Outcome.Hit)
    // the defender turned 55 degrees: the point meets the breast at a slant
    turned := engine.duel_blow_geometry(.Thrust, {0, 0, 0}, {0, 0, 1}, {0, 0, 1.5}, {0.819, 0, -0.574}, 0)
    rg := hit(k, k.armour, turned)
    testing.expect_value(t, rg.outcome, engine.Duel_Outcome.Glance)
    testing.expect(t, rg.damage < r.damage * 0.25)
    // the same slant on an unarmoured man bites
    testing.expect_value(t, hit(k, 0, turned).outcome, engine.Duel_Outcome.Hit)
    // the helm is round: an off-centre overhead skids, a square one does not
    over_sq := engine.duel_blow_geometry(.Over, {0, 0, 0}, {0, 0, 1}, {0, 0, 1.5}, {0, 0, -1}, 0)
    over_off := engine.duel_blow_geometry(.Over, {0, 0, 0}, {0, 0, 1}, {0, 0, 1.5}, {0, 0, -1}, 1)
    testing.expect(t, over_off.incidence < over_sq.incidence * 0.7)
    // landings spread over -1..1 and repeat for the same counts
    a := engine.duel_fighter_make(k)
    b := engine.duel_fighter_make(k)
    lo, hi := f32(1), f32(-1)
    for i in 0 ..< 64 {
        a.blows = i
        l := engine.duel_landing(&a, &b)
        testing.expect_value(t, engine.duel_landing(&a, &b), l)
        lo, hi = min(lo, l), max(hi, l)
    }
    testing.expect(t, lo < -0.5 && hi > 0.5)
}

// A solid hit staggers and loses the defender's own blow; a glance only
// upsets a blow early in its wind-up.
@(test)
test_duel_interrupt :: proc(t: ^testing.T) {
    k := engine.DUEL_KNIGHT
    a := engine.duel_fighter_make(k)
    b := engine.duel_fighter_make(k)
    engine.duel_attack(&b, .Over)
    engine.duel_step(&b, STEP)
    engine.duel_attack(&a, .Thrust)
    for !engine.duel_step(&a, STEP) {}
    b.state, b.t = .Windup, 0.05 // still winding up
    r := engine.duel_resolve(&a, &b, square(.Thrust))
    testing.expect_value(t, r.outcome, engine.Duel_Outcome.Hit)
    testing.expect(t, r.interrupted)
    testing.expect_value(t, b.state, engine.Duel_State.Stagger)
    testing.expect(t, !engine.duel_step(&b, STEP)) // its blow is gone
    run(&b, k.stagger)
    testing.expect_value(t, b.state, engine.Duel_State.Ready)
    // glance late in the wind-up: the blow goes on
    c := engine.duel_fighter_make(k)
    engine.duel_attack(&c, .Right)
    run(&c, k.windup * 0.8)
    a2 := engine.duel_fighter_make(k)
    engine.duel_attack(&a2, .Thrust)
    for !engine.duel_step(&a2, STEP) {}
    slant := engine.duel_blow_geometry(.Thrust, {0, 0, 0}, {0, 0, 1}, {0, 0, 1.5}, {0.819, 0, -0.574}, 0)
    r = engine.duel_resolve(&a2, &c, slant)
    testing.expect_value(t, r.outcome, engine.Duel_Outcome.Glance)
    testing.expect(t, !r.interrupted)
    testing.expect_value(t, c.state, engine.Duel_State.Windup)
}

// A bout between two brains, both sides stepped the way a game does it.
@(private = "file")
Bout :: struct {
    f:      [2]engine.Duel_Fighter,
    b:      [2]engine.Duel_Brain,
    hp:     [2]f32,
    out:    [engine.Duel_Outcome]int,
    trace:  u64, // hash of every intent and outcome
    steps:  int,
}

@(private = "file")
bout_run :: proc(seed: u64, skill, parry: f32, max_steps: int) -> (bt: Bout) {
    k := engine.DUEL_KNIGHT
    for i in 0 ..< 2 {
        bt.f[i] = engine.duel_fighter_make(k)
        bt.b[i] = engine.duel_brain_make(seed + u64(i) * 977, skill, parry, 1)
        bt.hp[i] = 100
    }
    dist := f32(1.5)
    for s in 0 ..< max_steps {
        for i in 0 ..< 2 {
            it := engine.duel_brain_step(&bt.b[i], &bt.f[i], &bt.f[1 - i], dist, STEP)
            if it.attack { engine.duel_attack(&bt.f[i], it.dir) }
            engine.duel_guard_set(&bt.f[i], it.guard, it.side)
            bt.trace = bt.trace * 1099511628211 ~ u64(it.attack) ~ u64(it.dir) << 2 ~ u64(it.guard) << 4 ~ u64(it.side) << 5
        }
        for i in 0 ..< 2 {
            if engine.duel_step(&bt.f[i], STEP) {
                me, foe := &bt.f[i], &bt.f[1 - i]
                g := engine.duel_blow_geometry(me.dir, {0, 0, f32(i) * dist}, {0, 0, i == 0 ? 1 : -1}, {0, 0, f32(1 - i) * dist}, {0, 0, i == 0 ? -1 : 1}, engine.duel_landing(me, foe))
                st, gd, rp := foe.state, foe.guard, me.riposte
                r := engine.duel_resolve(me, foe, g)
                when #config(DUEL_TRACE, false) { fmt.printfln("t=%.2f %d->%d %v def_state=%v guard=%v riposte=%v => %v inc=%.2f", f32(s) * STEP, i, 1 - i, me.dir, st, gd, rp, r.outcome, g.incidence) }
                bt.out[r.outcome] += 1
                bt.hp[1 - i] -= r.damage
                bt.trace = bt.trace * 1099511628211 ~ u64(r.outcome)
            }
        }
        bt.steps = s + 1
        if bt.hp[0] <= 0 || bt.hp[1] <= 0 { break }
    }
    return
}

// Brains block what they read, parry some, riposte after a parry, and the
// whole bout repeats exactly for the same seed.
@(test)
test_duel_brain_bout :: proc(t: ^testing.T) {
    x := bout_run(7, 0.85, 0.45, 60 * 90)
    y := bout_run(7, 0.85, 0.45, 60 * 90)
    testing.expect_value(t, x.trace, y.trace)
    testing.expect_value(t, x.steps, y.steps)
    testing.expect_value(t, x.hp, y.hp)
    z := bout_run(8, 0.85, 0.45, 60 * 90)
    testing.expect(t, z.trace != x.trace)
    // every outcome turns up across a few bouts: blocks, parries (each
    // followed by a riposte), glances, solid hits
    total: [engine.Duel_Outcome]int
    ripostes, blows := 0, 0
    for seed in u64(1) ..= 6 {
        bt := bout_run(seed, 0.85, 0.45, 60 * 90)
        testing.expectf(t, bt.hp[0] <= 0 || bt.hp[1] <= 0, "seed %d: the bout ends within 90 s (hp %v, %v)", seed, bt.hp, bt.out)
        for n, o in bt.out { total[o] += n }
        ripostes += bt.f[0].ripostes + bt.f[1].ripostes
        blows += bt.f[0].blows + bt.f[1].blows
    }
    defended := total[.Blocked] + total[.Parried]
    testing.expectf(t, f32(defended) > 0.35 * f32(blows), "skilled brains defend a good share: %v of %d blows", total, blows)
    testing.expectf(t, total[.Parried] > 0 && total[.Blocked] > 0 && total[.Glance] > 0 && total[.Hit] > 0, "%v", total)
    testing.expectf(t, ripostes >= total[.Parried] / 2, "ripostes %d after %d parries", ripostes, total[.Parried])
    // poor brains take far more
    poor: [engine.Duel_Outcome]int
    for seed in u64(1) ..= 6 {
        bt := bout_run(seed, 0.3, 0, 60 * 90)
        for n, o in bt.out { poor[o] += n }
    }
    landed :: proc(o: [engine.Duel_Outcome]int) -> f32 {
        n := 0
        for v in o { n += v }
        return f32(o[.Hit] + o[.Glance] + o[.Guard_Broken]) / f32(max(n, 1))
    }
    testing.expectf(t, landed(poor) > landed(total) + 0.15, "unskilled %v vs skilled %v", poor, total)
    testing.expectf(t, poor[.Parried] * 3 < total[.Parried], "lucky parries only: %d vs %d", poor[.Parried], total[.Parried])
    when #config(DUEL_TRACE, false) { fmt.printfln("DUEL skilled %v blows %d ripostes %d; unskilled %v", total, blows, ripostes, poor) }
}

// Tired brains back off out of reach until they have their breath.
@(test)
test_duel_brain_rest :: proc(t: ^testing.T) {
    self := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    foe := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    b := engine.duel_brain_make(3, 1, 0, 1)
    self.stamina = 10
    it := engine.duel_brain_step(&b, &self, &foe, 1.5, STEP)
    testing.expect(t, b.resting)
    testing.expect(t, !it.attack && !it.guard && it.advance < 0) // out of reach, the bar fills faster with the guard down
    // staggered foe: punish even before the wait is over
    self.stamina = 100
    b.resting = false
    b.wait_s = 5
    foe.state, foe.dur = .Stagger, 0.5
    it = engine.duel_brain_step(&b, &self, &foe, 1.5, STEP)
    testing.expect(t, it.attack)
}

// Save and load: a fighter and a brain read back equal.
@(test)
test_duel_save :: proc(t: ^testing.T) {
    f := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    engine.duel_attack(&f, .Over)
    run(&f, 0.3)
    f.parries, f.glances = 3, 2
    b := engine.duel_brain_make(11, 0.8, 0.4, 1.2)
    other := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    engine.duel_brain_step(&b, &other, &f, 1.5, STEP)
    w: engine.Ser_Writer
    defer delete(w.buf)
    engine.duel_fighter_write(&w, &f)
    engine.duel_brain_write(&w, &b)
    r := engine.ser_reader(w.buf[:])
    f2: engine.Duel_Fighter
    b2 := engine.duel_brain_make(0, 0.8, 0.4, 1.2)
    engine.duel_fighter_read(&r, &f2, engine.DUEL_KNIGHT)
    engine.duel_brain_read(&r, &b2)
    testing.expect(t, !r.err)
    testing.expect_value(t, f2, f)
    testing.expect_value(t, b2, b)
}

// What a brain shows before it acts: the read blow's side while it times a
// parry (Parry_Wait), the fresh raise (Parry), then the riposte's wind-up.
// A raise still inside its relock cannot arm, so the brain only plans a block.
@(test)
test_duel_brain_tells :: proc(t: ^testing.T) {
    att := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    def := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    b := engine.duel_brain_make(5, 1, 1, 1)
    b.wait_s = 100 // only defends
    tell, side := engine.duel_tell(&def, &att, &b)
    testing.expect_value(t, tell, engine.Duel_Tell.None)
    testing.expect(t, engine.duel_attack(&att, .Left))
    tell, side = engine.duel_tell(&att, &def, nil)
    testing.expect_value(t, tell, engine.Duel_Tell.Blow)
    testing.expect_value(t, side, engine.duel_guard_for(.Left))
    seen: bit_set[engine.Duel_Tell]
    wait_side := engine.Duel_Guard.High
    outcome := engine.Duel_Outcome.None
    for _ in 0 ..< 120 {
        it := engine.duel_brain_step(&b, &def, &att, 1.5, STEP)
        if it.attack { engine.duel_attack(&def, it.dir) }
        engine.duel_guard_set(&def, it.guard, it.side)
        tl, sd := engine.duel_tell(&def, &att, &b)
        if tl == .Parry_Wait { wait_side = sd }
        seen += {tl}
        if engine.duel_step(&att, STEP) && outcome == .None {
            r := engine.duel_resolve(&att, &def, square(.Left))
            outcome = r.outcome
        }
        engine.duel_step(&def, STEP)
        if def.riposte { break }
    }
    testing.expect_value(t, outcome, engine.Duel_Outcome.Parried)
    testing.expectf(t, .Parry_Wait in seen && .Parry in seen, "tells %v", seen)
    testing.expect_value(t, wait_side, engine.duel_guard_for(.Left))
    // the parry opens the riposte: the brain takes it at once and shows it
    testing.expect(t, def.riposte)
    tell, _ = engine.duel_tell(&def, &att, &b)
    testing.expect_value(t, tell, engine.Duel_Tell.Riposte)
    testing.expect_value(t, def.ripostes, 1)

    // the guard was raised a moment ago: the relock outlasts the wind-up, a block is planned
    a2 := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    d2 := engine.duel_fighter_make(engine.DUEL_KNIGHT)
    b2 := engine.duel_brain_make(5, 1, 1, 1)
    b2.wait_s = 100
    engine.duel_guard_set(&d2, true, .Left)
    d2.relock_s = 2
    engine.duel_attack(&a2, .Right)
    engine.duel_brain_step(&b2, &d2, &a2, 1.5, STEP)
    testing.expect_value(t, b2.plan, engine.Duel_Plan.Block)
}
