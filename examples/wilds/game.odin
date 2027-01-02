package wilds

// The simulation: an island streamed round the player (world_stream.odin:
// cells, props, the floating origin), walking and swimming on the KCC
// (kcc3d.odin, water3d.odin), a horse to ride (horse3d.odin), raiders with
// the melee brain (gameplay.odin: Foe_Brain, Attack_State, Health) and the
// quest log (quest.odin). Fixed 60 Hz steps, deterministic per seed: the
// sim only looks NEAR metres round the player and those cells are always
// loaded (primed when streaming falls behind), so worker timing never
// changes a run.

import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

STEP :: f32(1) / 60
WORLD_TEXT :: #load("data/wilds.vworld.json", string)

BEACONS :: 3
FOES_PER_BEACON :: 3
TIME_LIMIT :: f32(720)
NEAR :: f32(150)        // the sim's reach round the player (m); its cells are kept loaded
CHARGE_S :: f32(1.5)    // holding interact at a cleared beacon lights it
BEACON_REACH :: f32(4)
CLEAR_R :: f32(22)      // no raider this close to a beacon to light it
SEE_R :: f32(20)        // raiders notice the player this close

PLAYER_SWING :: ve.Attack_Def{windup = 0.12, active = 0.12, recovery = 0.22, damage = 36, reach = 2.4, arc_deg = 120, height = 2}
FOE_SWING :: ve.Attack_Def{windup = 0.45, active = 0.15, recovery = 0.5, damage = 9, reach = 1.9, arc_deg = 90, height = 2}

Foe :: struct {
    pos:    [3]f32,
    yaw:    f32,
    brain:  ve.Foe_Brain,
    hp:     ve.Health,
    atk:    ve.Attack_State,
    beacon: int,
    flash:  f32, // hit flash (render)
    vel:    [3]f32, // this step's walk (render)
}

Beacon :: struct {
    poi:    int,
    name:   string,
    pos:    [3]f32, // local
    lit:    bool,
    charge: f32,
}

Sim_Event :: enum u8 { Swing, Hit, Hurt, Foe_Down, Beacon, Mount, Dismount, Splash, Rebase, Win, Lose }

Sim_Input :: struct {
    move:     [2]f32, // x right, y forward (camera relative)
    look:     f32,    // camera yaw rate -1..1
    sprint:   bool,
    attack:   bool,   // press
    interact: bool,   // held: light a beacon
    mount:    bool,   // press: mount / dismount the horse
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
    beacons:  [BEACONS]Beacon,
    quest:    ve.Quest_Log,
    horse:    ve.R3D_Horse,
    riding:   bool,
    time:     f32,
    steps:    int,
    outcome:  ve.Game_Outcome,
    why:      string,
    events:   bit_set[Sim_Event],
    shift:    [3]f32, // this step's floating-origin shift
    kills:    int,
    primes:   int,    // times the near cells had to be loaded synchronously
    ridden:   f32,    // metres on horseback
    swam:     f32,    // seconds swimming
    regen_s:  f32,
}

fwd_of :: proc "contextless" (yaw: f32) -> [3]f32 { return {-math.sin(yaw), 0, -math.cos(yaw)} }
yaw_of :: proc "contextless" (d: [3]f32) -> f32 { return math.atan2(-d.x, -d.z) }

rng_next :: proc "contextless" (r: ^u64) -> f32 {
    r^ = r^ * 6364136223846793005 + 1442695040888963407
    return f32(r^ >> 40) / f32(1 << 24)
}

sim_init :: proc(s: ^Sim, seed: u64) {
    s^ = {seed = seed}
    err: string
    s.desc, err = ve.world_desc_parse(WORLD_TEXT)
    assert(err == "", err)
    ve.world_stream_init(&s.ws, s.desc, &s.col)
    ve.water_add_ocean(&s.ww, s.desc.water_level)
    camp := ve.world_stream_poi_local(&s.ws, ve.world_stream_poi_find(&s.ws, "camp"))
    ve.world_stream_prime(&s.ws, camp)
    s.level = {level = &studio_level, offset = camp} // the Level tab's origin is here
    ve.scene_level_collide_moving(&s.level, &s.col)
    s.kcc = ve.r3d_kcc_default()
    s.kcc.walk_speed, s.kcc.run_speed, s.kcc.swim_speed = 3.2, 6.5, 2.4
    ve.r3d_kcc_place(&s.kcc, &s.col, camp + {0, 2, 6})
    s.yaw, s.cam_yaw = 0, 0
    s.hp = ve.health_make(100)
    s.horse = ve.r3d_horse_default()
    ve.r3d_horse_place(&s.horse, &s.col, camp + {7, 2, 3}, 0.6)
    // the beacons and their raiders (the seed moves them round each beacon)
    rng := seed * 0x9E3779B97F4A7C15 + 0x51ED2701
    names := [BEACONS]string{"north beacon", "east beacon", "west beacon"}
    for name, b in names {
        poi := ve.world_stream_poi_find(&s.ws, name)
        p := ve.world_stream_poi_local(&s.ws, poi)
        s.beacons[b] = {poi = poi, name = name, pos = p}
        for _ in 0 ..< FOES_PER_BEACON {
            a := rng_next(&rng) * math.TAU
            d := 6 + rng_next(&rng) * 9
            fp := p + {math.cos(a) * d, 0, math.sin(a) * d}
            fp.y = ve.world_stream_height(&s.ws, fp.x, fp.z)
            f := Foe{pos = fp, yaw = rng_next(&rng) * math.TAU, hp = ve.health_make(70), beacon = b}
            f.brain = ve.foe_brain_make(fp)
            f.brain.aggro_range, f.brain.attack_range, f.brain.leash, f.brain.cooldown = SEE_R, 1.6, 45, 0.9
            append(&s.foes, f)
        }
    }
    s.quest = ve.quest_log_make()
    q := ve.quest_add(&s.quest, "beacons", "Light the beacons", "Raiders hold the three beacon hills. Clear each hill and light its beacon.")
    ve.quest_objective(&s.quest, q, "lit", "Beacons lit", BEACONS)
    ve.quest_start(&s.quest, "beacons")
}

sim_destroy :: proc(s: ^Sim) {
    ve.world_stream_destroy(&s.ws)
    ve.r3d_world_destroy(&s.col)
    ve.world_desc_destroy(&s.desc)
    ve.water_destroy(&s.ww)
    delete(s.foes)
    ve.quest_log_destroy(&s.quest)
}

player_pos :: proc(s: ^Sim) -> [3]f32 { return s.riding ? s.horse.pos : s.kcc.pos }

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
    s.horse.pos -= shift
    for &f in s.foes { f.pos -= shift; f.brain.home -= shift }
    for &b in s.beacons { b.pos -= shift }
    ve.water_origin_hook(shift, &s.ww)
    s.shift += shift
    s.events += {.Rebase}
}

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    s.shift = {}
    if s.outcome != .None { return }
    s.steps += 1
    s.time += STEP
    // the world round the player: stream, rebase, keep the near cells in
    ve.world_stream_update(&s.ws, player_pos(s))
    if s.ws.shift != {} { rebase(s, s.ws.shift) }
    ensure_near(s, player_pos(s))
    ve.water_step(&s.ww, STEP)
    s.cam_yaw += in_.look * 2.4 * STEP
    wish := ve.r3d_kcc_wish(&s.kcc, in_.move, in_.sprint, s.cam_yaw)
    // the horse: mount / dismount next to it
    if in_.mount {
        if s.riding {
            s.riding = false
            s.horse.rider = false
            side := [3]f32{math.cos(s.horse.yaw), 0, -math.sin(s.horse.yaw)} * 1.4
            ve.r3d_kcc_place(&s.kcc, &s.col, s.horse.pos + side + {0, 0.5, 0})
            s.events += {.Dismount}
        } else if linalg.length((s.horse.pos - s.kcc.pos).xz) < 3 && !s.kcc.swimming {
            s.riding = true
            s.horse.rider = true
            s.events += {.Mount}
        }
    }
    if s.riding {
        before := s.horse.pos
        hin: ve.R3D_Horse_Input
        if linalg.length(wish) > 0.1 {
            hin.steer = linalg.normalize(wish)
            want := in_.sprint ? ve.R3D_Horse_Gait.Gallop : ve.R3D_Horse_Gait.Trot
            if s.horse.gait != want { ve.r3d_horse_set_gait(&s.horse, want) }
        } else {
            hin.brake = true
        }
        ve.r3d_horse_update(&s.horse, &s.col, hin, STEP)
        s.ridden += linalg.length((s.horse.pos - before).xz)
        s.kcc.pos = s.horse.pos + {0, 1.1, 0}
        s.kcc.vel = s.horse.vel
        s.yaw = yaw_of(ve.r3d_horse_forward(s.horse.yaw))
        // into deep water: the rider slides off and swims
        if w := ve.water_sample(&s.ww, s.horse.pos.x, s.horse.pos.z); w.ok && w.height - s.horse.pos.y > 1.2 {
            s.riding, s.horse.rider = false, false
            ve.r3d_horse_set_gait(&s.horse, .Halt)
            s.events += {.Dismount}
        }
    } else {
        ve.r3d_horse_update(&s.horse, &s.col, {}, STEP)
        was := s.kcc.swimming
        ve.r3d_kcc_swim_step(&s.kcc, &s.col, &s.ww, wish, 0, STEP)
        if s.kcc.swimming { s.swam += STEP }
        if s.kcc.swimming && !was { s.events += {.Splash} }
        // trees and boulders: push out of their trunks
        hits := make([dynamic]ve.World_Prop_Hit, context.temp_allocator)
        ve.world_stream_props_near(&s.ws, s.kcc.pos, 3, &hits)
        for h in hits {
            kd := s.ws.desc.props[s.ws.cells[h.key].props[h.index].kind]
            r := kd.radius * s.ws.cells[h.key].props[h.index].scale + s.kcc.radius
            d := (s.kcc.pos - h.pos).xz
            if l := linalg.length(d); l < r && l > 1e-4 { s.kcc.pos.xz += d / l * (r - l) }
        }
        if linalg.length(wish.xz) > 0.2 && !ve.attack_busy(&s.atk) {
            want := yaw_of(wish)
            s.yaw += clamp(ve.r3d_wrap_pi(want - s.yaw), -10 * STEP, 10 * STEP)
        }
    }
    p := player_pos(s)
    // the player's swing
    ve.health_tick(&s.hp, STEP)
    if in_.attack && !s.riding && !s.kcc.swimming && ve.attack_start(&s.atk, PLAYER_SWING) {
        s.events += {.Swing}
        // a soft lock: the swing turns to the nearest raider in reach
        best, bd := -1, PLAYER_SWING.reach + 1.2
        for &f, i in s.foes {
            if f.hp.dead { continue }
            if d := linalg.length((f.pos - s.kcc.pos).xz); d < bd { best, bd = i, d }
        }
        if best >= 0 && bd > 1e-3 { s.yaw = yaw_of(s.foes[best].pos - s.kcc.pos) }
    }
    if _, hitting := ve.attack_step(&s.atk, STEP); hitting {
        fwd := fwd_of(s.yaw)
        for &f, i in s.foes {
            if f.hp.dead || i >= 64 || s.atk.hit_mask & (u64(1) << u64(i)) != 0 { continue }
            to := (f.pos - s.kcc.pos).xz
            d := linalg.length(to)
            if d > PLAYER_SWING.reach + 0.5 { continue }
            if d > 0.3 && linalg.dot(to / d, fwd.xz) < math.cos(math.to_radians(PLAYER_SWING.arc_deg / 2)) { continue }
            s.atk.hit_mask |= u64(1) << u64(i)
            _, killed := ve.health_damage(&f.hp, PLAYER_SWING.damage, 0.2)
            f.flash = 0.2
            f.pos.xz += to / max(d, 0.3) * 0.6 // knocked back
            s.events += {.Hit}
            if killed { s.kills += 1; s.events += {.Foe_Down} }
        }
    }
    // the raiders near the player
    any_near := false
    for &f in s.foes {
        f.flash = max(f.flash - STEP, 0)
        f.vel = {}
        if f.hp.dead { continue }
        if linalg.length((f.pos - p).xz) > NEAR { continue }
        d := linalg.length((f.pos - p).xz)
        if d < SEE_R { any_near = true }
        ve.health_tick(&f.hp, STEP)
        sees := d < SEE_R && !s.kcc.swimming
        move, attack := ve.foe_brain_step(&f.brain, f.pos, p, sees, ve.attack_busy(&f.atk), f.hp.dead, STEP)
        if attack { ve.attack_start(&f.atk, FOE_SWING) }
        if linalg.length(move) > 0 {
            f.vel = move * 3.4
            f.pos += f.vel * STEP
            f.yaw = yaw_of(move)
        } else if f.brain.state == .Attack {
            to := p - f.pos
            to.y = 0
            if linalg.length(to) > 1e-3 { f.yaw = yaw_of(to) }
        }
        if !ve.scene_level_empty(&studio_level) { f.pos = ve.scene_level_push(&studio_level, f.pos - s.level.offset, 0.4, 1.8) + s.level.offset }
        f.pos.y = ve.world_stream_height(&s.ws, f.pos.x, f.pos.z)
        if _, hitting := ve.attack_step(&f.atk, STEP); hitting && f.atk.hit_mask == 0 {
            to := (p - f.pos).xz
            if linalg.length(to) <= FOE_SWING.reach + 0.4 {
                f.atk.hit_mask = 1
                if dmg, _ := ve.health_damage(&s.hp, FOE_SWING.damage, 0.35); dmg > 0 { s.events += {.Hurt} }
            }
        }
    }
    // raiders keep apart (a ring, not a pile)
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
    // rest: health comes back away from raiders
    s.regen_s = any_near ? 0 : s.regen_s + STEP
    if s.regen_s > 3 { ve.health_heal(&s.hp, 4 * STEP) }
    // the beacons
    for &b, i in s.beacons {
        if b.lit { continue }
        if linalg.length((p - b.pos).xz) > BEACON_REACH || !in_.interact || s.riding { b.charge = max(b.charge - STEP, 0); continue }
        if beacon_guarded(s, i) { continue }
        b.charge += STEP
        if b.charge >= CHARGE_S {
            b.lit = true
            ve.quest_progress(&s.quest, "beacons", "lit")
            s.events += {.Beacon}
        }
    }
    lit := 0
    for b in s.beacons { if b.lit { lit += 1 } }
    switch {
    case s.hp.dead:
        s.outcome, s.why = .Lose, "fell to the raiders"
        s.events += {.Lose}
    case lit == BEACONS:
        s.outcome, s.why = .Win, "all beacons lit"
        s.events += {.Win}
    case s.time >= TIME_LIMIT:
        s.outcome, s.why = .Lose, "out of time"
        s.events += {.Lose}
    }
}

// A raider still stands within CLEAR_R of beacon i.
beacon_guarded :: proc(s: ^Sim, i: int) -> bool {
    for &f in s.foes {
        if f.beacon == i && !f.hp.dead && linalg.length((f.pos - s.beacons[i].pos).xz) < CLEAR_R { return true }
    }
    return false
}

beacons_lit :: proc(s: ^Sim) -> (n: int) {
    for b in s.beacons { if b.lit { n += 1 } }
    return
}

sim_check :: proc(s: ^Sim) -> (bool, string) {
    p := player_pos(s)
    for v in p { if !(abs(v) < 1e5) { return false, "the player's position blew up" } }
    if abs(p.x) > s.desc.origin_threshold + 64 || abs(p.z) > s.desc.origin_threshold + 64 { return false, "the floating origin fell behind" }
    if s.hp.hp < 0 || s.hp.hp > s.hp.max_hp { return false, "health out of range" }
    if !s.kcc.swimming && !s.riding {
        g := ve.world_stream_height(&s.ws, s.kcc.pos.x, s.kcc.pos.z)
        if s.kcc.pos.y < g - 0.6 { return false, "the player fell under the ground" }
    }
    for &f in s.foes { for v in f.pos { if !(abs(v) < 1e5) { return false, "a raider's position blew up" } } }
    if len(s.col.tiles) != len(s.ws.cells) { return false, "collision tiles out of step with the cells" }
    return true, ""
}

sim_hash :: proc(s: ^Sim) -> u64 {
    h := u64(14695981039346656037)
    mix :: proc(h: ^u64, v: f32) { h^ = (h^ ~ u64(transmute(u32)v)) * 1099511628211 }
    w := ve.world_stream_world_pos(&s.ws, player_pos(s))
    mix(&h, f32(w.x)); mix(&h, f32(w.y)); mix(&h, f32(w.z)); mix(&h, s.hp.hp); mix(&h, s.yaw)
    for &f in s.foes { mix(&h, f.pos.x); mix(&h, f.pos.z); mix(&h, f.hp.hp) }
    h = (h ~ u64(s.steps)) * 1099511628211
    h = (h ~ u64(beacons_lit(s))) * 1099511628211
    h = (h ~ u64(s.ws.stats.rebases)) * 1099511628211
    return h
}

// ---------------------------------------------------------------------------
// Pilots: the good one clears and lights each beacon in turn (riding the
// horse to the far ones), the bad one walks into the raiders and never swings.

Pilot :: struct {
    good:   bool,
    target: int,  // beacon
    stuck:  f32,
    last:   [3]f32,
    side:   f32,
}

pilot_input :: proc(pl: ^Pilot, s: ^Sim) -> (in_: Sim_Input) {
    p := player_pos(s)
    // the camera turns toward the way the pilot goes (input is camera relative)
    steer :: proc(s: ^Sim, in_: ^Sim_Input, dir: [3]f32, speed: f32) {
        if linalg.length(dir.xz) < 1e-4 { return }
        want := yaw_of(dir)
        diff := ve.r3d_wrap_pi(want - s.cam_yaw)
        in_.look = clamp(diff * 4, -1, 1)
        // move along dir, expressed in the camera frame
        f := fwd_of(s.cam_yaw)
        r := [3]f32{-f.z, 0, f.x}
        d := linalg.normalize(dir)
        in_.move = {linalg.dot(d, r), linalg.dot(d, f)} * speed
    }
    // the nearest unlit beacon
    best, bd := -1, f32(1e9)
    for b, i in s.beacons {
        if b.lit { continue }
        if d := linalg.length((b.pos - p).xz); d < bd { best, bd = i, d }
    }
    if best < 0 { return }
    if !pl.good {
        // straight at the first raiders, no swings
        b := &s.beacons[0]
        steer(s, &in_, b.pos - p, 1)
        return
    }
    // the nearest raider in reach of the fight
    foe, fd := -1, f32(1e9)
    for &f, i in s.foes {
        if f.hp.dead { continue }
        d := linalg.length((f.pos - p).xz)
        if d < fd && (d < 9 || (f.beacon == best && linalg.length((f.pos - s.beacons[best].pos).xz) < CLEAR_R && bd < 40)) { foe, fd = i, d }
    }
    if foe >= 0 {
        if s.riding { in_.mount = s.steps % 2 == 0; return } // off the horse to fight
        f := &s.foes[foe]
        to := f.pos - p
        to.y = 0
        if fd > 1.9 {
            steer(s, &in_, to, 1)
            in_.sprint = fd > 5
        } else {
            // swing (the swing turns to it); a press, not a hold
            steer(s, &in_, to, 0)
            in_.attack = s.steps % 2 == 0
        }
        return
    }
    b := &s.beacons[best]
    to := b.pos - p
    to.y = 0
    // far: ride (mount first if the horse is near), near: walk in and hold interact
    if bd > 60 && !s.riding && linalg.length((s.horse.pos - p).xz) < 2.5 { in_.mount = s.steps % 2 == 0; return }
    if bd > 60 && !s.riding && linalg.length((s.horse.pos - p).xz) < 70 {
        steer(s, &in_, s.horse.pos - p, 1)
        return
    }
    if bd < 30 && s.riding { in_.mount = s.steps % 2 == 0; return }
    if bd > BEACON_REACH - 1.5 {
        steer(s, &in_, to, 1)
        in_.sprint = true
        // stuck against something: side step for a while
        if s.steps % 60 == 0 {
            if linalg.length((p - pl.last).xz) < 1 { pl.stuck = 1.2; pl.side = pl.side >= 0 ? -1 : 1 }
            pl.last = p
        }
        if pl.stuck > 0 {
            pl.stuck -= STEP
            r := [3]f32{-to.z, 0, to.x} * pl.side
            steer(s, &in_, linalg.normalize(to) + linalg.normalize(r) * 1.5, 1)
        }
        return
    }
    in_.interact = true
    return
}
