package futsal

// Simulation: five-a-side indoor football at a fixed 120 Hz, deterministic
// from the seed. The ball is a rigid body (rigid3d.odin: bounces, rolls with
// friction, rebounds off the boards and the goal nets in the collision
// world); players are crowd agents (crowd.odin) steering to targets their team
// AI picks: the player nearest the ball chases it (approaching from behind,
// so a touch sends it toward the opponents' goal), team-mates hold a shape
// shifted toward the ball, the keeper tracks the ball's line on the goal
// mouth. On the ball a player shoots when in range and the goal is open,
// passes to the team-mate in the best attacking position, or dribbles.
// A goal is the ball fully over the line inside the goal mouth; a kick-off
// follows after a short pause.
//
// One team-0 player can be under player control (Match.human): it moves,
// passes, shoots (hold to charge) and tackles from Player_Input; the rest of
// both teams keep the team AI. The active player switches to the team-0
// outfield player nearest the ball when you do not have it (with a hold-off),
// or on the switch button. Match.skill scales a team's pace and tackling
// (1 = normal; the scripted input check weakens one side so its outcome is
// certain, the game itself always plays at 1).

import "core:math"
import "core:math/linalg"
import "core:mem"
import ve "voidengine:core"

L :: f32(40) // pitch length (x)
Wd :: f32(20) // width (z)
GOAL_W :: f32(3)
GOAL_D :: f32(1.2)
HZ :: 120
DT :: f32(1) / HZ
PER_TEAM :: 5
KICK_R :: f32(0.75)
KICKOFF_WAIT :: f32(1.5) // seconds everyone holds before the whistle
SWITCH_HOLD :: f32(0.7)  // seconds between automatic switches
CHARGE_S :: f32(0.8)     // seconds to a full-power shot
TACKLE_COOL :: f32(0.9)

Player :: struct {
    team:  int,
    keeper: bool,
    home:  [2]f32, // formation spot (team attacking +x for team 0)
    cool:  f32,    // kick cooldown
    agent: int,    // crowd index
    speed: f32,    // top speed, m/s (before Match.skill)
}

// One step of the human player's controls. move is screen-relative: +x right
// along the pitch, +y up the screen (away from the broadcast camera, -z).
Player_Input :: struct {
    move:     [2]f32,
    pass:     bool, // pressed this step
    shoot:    bool, // held (release kicks)
    tackle:   bool, // pressed
    switch_:  bool, // pressed
    sprint:   bool, // held
}

Event :: enum u8 { Kick, Pass, Shot, Goal, Whistle, Tackle, Switch, Full_Time }

Match :: struct {
    world:  ve.R3D_Collision_World,
    bodies: ve.R3D_Body_World,
    ball:   int,
    crowd:  ve.Crowd,
    players: [2 * PER_TEAM]Player,
    score:  [2]int,
    shots, passes, turnovers, tackles: [2]int,
    poss:   [2]f32, // seconds in possession (last touch)
    last_touch: int,
    t:      f32,
    rng:    ve.Rng,
    max_out: f32, // worst ball excursion outside the arena (must stay 0)
    carrier: int, // player with the ball at their feet (-1 = loose ball)
    decide:  f32, // seconds until the carrier's next decision
    min_y:  f32,
    steps:  int,
    // player control
    human:   int,          // index under player control (-1: AI plays everyone)
    pin:     Player_Input, // this step's input for the human
    face:    [2]f32,       // human's facing on the ground (x, z)
    charge:  f32,          // 0..1 while the shot is held
    charging: bool,
    tackle_cool: f32,
    switch_hold: f32,
    skill:   [2]f32,       // pace and tackling per team (1 = normal)
    length:  f32,          // match length, s of game time (0: no clock)
    wait:    f32,          // kick-off pause left, s
    over:    bool,         // full time
    goal_team: int,        // team that scored last (-1 none)
    events:  bit_set[Event],
}

box_tris :: proc(tris: ^[dynamic]ve.R3D_Tri, lo, hi: [3]f32) {
    l, h := lo, hi
    v := [8][3]f32{{l.x, l.y, l.z}, {h.x, l.y, l.z}, {h.x, l.y, h.z}, {l.x, l.y, h.z}, {l.x, h.y, l.z}, {h.x, h.y, l.z}, {h.x, h.y, h.z}, {l.x, h.y, h.z}}
    faces := [6][4]int{{4, 7, 6, 5}, {0, 1, 2, 3}, {0, 1, 5, 4}, {1, 2, 6, 5}, {2, 3, 7, 6}, {3, 0, 4, 7}}
    for f in faces { append(tris, ve.r3d_tri_make(v[f[0]], v[f[1]], v[f[2]], 0xffffffff), ve.r3d_tri_make(v[f[0]], v[f[2]], v[f[3]], 0xffffffff)) }
}

goal_dir :: proc(team: int) -> f32 { return team == 0 ? 1 : -1 } // team 0 attacks +x

STRIKER :: 4 // index in a team of the player who kicks off

match_make :: proc(m: ^Match, seed: u64) {
    m.rng = ve.rng_make(seed)
    tris: [dynamic]ve.R3D_Tri
    // floor (big, under the goals too) and boards 1 m high, open at the goal mouths
    box_tris(&tris, {-5, -1, -5}, {L + 5, 0, Wd + 5})
    T :: f32(0.5)
    box_tris(&tris, {-T, 0, -T}, {L + T, 1, 0}) // side boards
    box_tris(&tris, {-T, 0, Wd}, {L + T, 1, Wd + T})
    g0, g1 := Wd / 2 - GOAL_W / 2, Wd / 2 + GOAL_W / 2
    for x in ([2]f32{-T, L}) {
        box_tris(&tris, {x, 0, 0}, {x + T, 1, g0})
        box_tris(&tris, {x, 0, g1}, {x + T, 1, Wd})
    }
    // goals: back net, side nets, crossbar roof (2 m)
    for side in 0 ..< 2 {
        x0 := side == 0 ? -GOAL_D - T : L + GOAL_D
        box_tris(&tris, {x0, 0, g0 - T}, {x0 + T, 2, g1 + T})
        xa, xb := side == 0 ? -GOAL_D : L, side == 0 ? f32(0) : L + GOAL_D
        box_tris(&tris, {xa, 0, g0 - T}, {xb, 2, g0})
        box_tris(&tris, {xa, 0, g1}, {xb, 2, g1 + T})
        box_tris(&tris, {xa, 2, g0}, {xb, 2.2, g1})
    }
    // safety netting above the boards and behind the goals, up to the hall
    // roof: a lofted shot drops back in instead of leaving the hall
    NET_H :: f32(9)
    box_tris(&tris, {-T, 1, -T}, {L + T, NET_H, 0})
    box_tris(&tris, {-T, 1, Wd}, {L + T, NET_H, Wd + T})
    for x in ([2]f32{-T, L}) {
        box_tris(&tris, {x, 1, 0}, {x + T, NET_H, g0})
        box_tris(&tris, {x, 1, g1}, {x + T, NET_H, Wd})
    }
    for side in 0 ..< 2 {
        x0 := side == 0 ? -GOAL_D - T : L + GOAL_D
        box_tris(&tris, {x0, 2, g0 - T}, {x0 + T, NET_H, g1 + T})
        xa, xb := side == 0 ? -GOAL_D - T : L, side == 0 ? f32(0) : L + GOAL_D + T
        box_tris(&tris, {xa, 2.2, g0 - T}, {xb, NET_H, g0}) // the sides above the goal
        box_tris(&tris, {xa, 2.2, g1}, {xb, NET_H, g1 + T})
    }
    ve.r3d_world_add_mesh(&m.world, tris)
    ve.scene_level_collide(&studio_level, &m.world, 0xffffffff)
    ve.r3d_bodies_init(&m.bodies)
    m.bodies.sleep_speed = 0 // keep the ball live
    m.ball = ve.r3d_body_add(&m.bodies, {L / 2, 0.11, Wd / 2}, 0.11, 0.43)
    b := &m.bodies.bodies[m.ball]
    b.restitution = 0.55
    b.ccd = !ve.scene_level_empty(&studio_level) // terrain is a thin shell: a hard shot must not pass through it
    b.friction = 0.35
    ve.crowd_init(&m.crowd)
    m.crowd.neighbor_dist = 4
    m.crowd.arrive_dist = 0.3
    // 1-2-1 diamond plus a keeper, attacking +x for team 0 (mirrored for team 1)
    shape := [PER_TEAM][2]f32{{1.5, 10}, {9, 10}, {14, 5}, {14, 15}, {18, 10}}
    for i in 0 ..< 2 * PER_TEAM {
        team := i / PER_TEAM
        k := i % PER_TEAM
        h := shape[k]
        if team == 1 { h = {L - h.x, Wd - h.y} }
        speed: f32 = k == 0 ? 4.5 : 6.0
        m.players[i] = {team = team, keeper = k == 0, home = h, speed = speed, agent = ve.crowd_add(&m.crowd, h, h, 0.35, speed)}
    }
    m.last_touch = -1
    m.carrier = -1
    m.min_y = 1
    m.human = -1
    m.goal_team = -1
    m.skill = {1, 1}
    m.face = {1, 0}
}

match_destroy :: proc(m: ^Match) {
    ve.crowd_destroy(&m.crowd)
    ve.r3d_bodies_destroy(&m.bodies)
    ve.r3d_world_destroy(&m.world)
}

kickoff :: proc(m: ^Match, team: int) {
    b := &m.bodies.bodies[m.ball]
    b.pos = {L / 2, 0.11, Wd / 2}
    b.vel, b.ang_vel = {}, {}
    for &p in m.players {
        a := &m.crowd.agents[p.agent]
        a.pos = p.home
        a.vel = {}
        a.goal = p.home
    }
    // the kicking-off team's striker starts at the ball
    m.crowd.agents[m.players[team * PER_TEAM + STRIKER].agent].pos = {L / 2 - goal_dir(team) * 0.6, Wd / 2}
    m.carrier = -1
    m.charging, m.charge = false, 0
    if m.human >= 0 { m.human = STRIKER; m.face = {1, 0} } // you take over the striker at each kick-off
}

kick :: proc(m: ^Match, i: int, target: [2]f32, speed: f32, lift: f32) {
    p := &m.players[i]
    b := &m.bodies.bodies[m.ball]
    d := target - [2]f32{b.pos.x, b.pos.z}
    l := linalg.length(d)
    if l < 1e-3 { return }
    d /= l
    spread := ve.rng_range_f(&m.rng, -0.06, 0.06) // nobody is perfect
    c, s := math.cos(spread), math.sin(spread)
    d = {d.x * c - d.y * s, d.x * s + d.y * c}
    b.vel = {d.x * speed, lift, d.y * speed}
    b.ang_vel = {}
    ve.r3d_body_wake(b)
    p.cool = 0.5
    m.carrier = -1
    if m.last_touch >= 0 && m.players[m.last_touch].team != p.team { m.turnovers[p.team] += 1 }
    m.last_touch = i
    m.events += {.Kick}
}

think :: proc(m: ^Match) {
    b := m.bodies.bodies[m.ball]
    ball := [2]f32{b.pos.x, b.pos.z}
    ball_v := [2]f32{b.vel.x, b.vel.z}
    for team in 0 ..< 2 {
        dir := goal_dir(team)
        goal := [2]f32{team == 0 ? L + 0.5 : -0.5, Wd / 2}
        own := [2]f32{team == 0 ? 0 : L, Wd / 2}
        // chaser: nearest outfield player to where the ball will be shortly
        // (the human is never picked: you chase the ball yourself)
        soon := ball + ball_v * 0.3
        chaser, best := -1, f32(1e9)
        for k in 1 ..< PER_TEAM {
            i := team * PER_TEAM + k
            if i == m.human { continue }
            d := linalg.length(m.crowd.agents[m.players[i].agent].pos - soon)
            if d < best { chaser, best = i, d }
        }
        for k in 0 ..< PER_TEAM {
            i := team * PER_TEAM + k
            if i == m.human { continue }
            p := &m.players[i]
            a := &m.crowd.agents[p.agent]
            switch {
            case p.keeper:
                // on the goal mouth line, following the ball across; out to claim it when it is close
                z := min(max(ball.y, Wd / 2 - GOAL_W / 2 + 0.3), Wd / 2 + GOAL_W / 2 - 0.3)
                a.goal = {own.x + dir * 0.8, z}
                if linalg.length(ball - own) < 5 { a.goal = ball }
            case i == m.carrier:
                a.goal = a.pos + carrier_run(m, i) * 3
            case i == chaser && m.carrier >= 0 && m.players[m.carrier].team == team:
                // a team-mate has it: make a run into space ahead instead of crowding
                a.goal = {min(max(ball.x + dir * 6, 1), L - 1), ball.y < Wd / 2 ? ball.y + 5 : ball.y - 5}
            case i == chaser:
                a.goal = chase_point(m, i)
            case:
                // hold the shape, shifted toward the ball and up the pitch with it
                shift := [2]f32{(ball.x - L / 2) * 0.6, (ball.y - Wd / 2) * 0.35}
                h := p.home + shift
                a.goal = {min(max(h.x, 1), L - 1), min(max(h.y, 1), Wd - 1)}
            }
        }
    }
}

// The carrier's running direction: at goal; a defender in the way -> cut
// diagonally to the side with more room.
carrier_run :: proc(m: ^Match, i: int) -> [2]f32 {
    p := &m.players[i]
    a := &m.crowd.agents[p.agent]
    team := p.team
    dir := goal_dir(team)
    goal := [2]f32{team == 0 ? L + 0.5 : -0.5, Wd / 2}
    fwd := linalg.normalize(goal - a.pos)
    run := fwd
    for &o in m.players {
        if o.team == team || o.keeper { continue }
        rel := m.crowd.agents[o.agent].pos - a.pos
        if linalg.length(rel) < 2.5 && linalg.dot(rel, fwd) > 0 {
            side: f32 = (fwd.x * rel.y - fwd.y * rel.x) > 0 ? -1 : 1 // away from the defender
            if (a.pos.y < 2 && side * dir < 0) || (a.pos.y > Wd - 2 && side * dir > 0) { side = -side } // not into the boards
            c, sn := math.cos(side * 1.0), math.sin(side * 1.0)
            run = {fwd.x * c - fwd.y * sn, fwd.x * sn + fwd.y * c}
            break
        }
    }
    return run
}

// Where a chaser runs: at the ball when far, else behind it on the line from
// the goal through the ball (a touch then sends it goalward).
chase_point :: proc(m: ^Match, i: int) -> [2]f32 {
    b := m.bodies.bodies[m.ball]
    ball := [2]f32{b.pos.x, b.pos.z}
    soon := ball + [2]f32{b.vel.x, b.vel.z} * 0.3
    team := m.players[i].team
    goal := [2]f32{team == 0 ? L + 0.5 : -0.5, Wd / 2}
    to_goal := linalg.normalize(goal - ball)
    behind := ball - to_goal * 0.45
    return linalg.length(m.crowd.agents[m.players[i].agent].pos - ball) > 1.2 ? soon : behind
}

// The team-mate a pass from i along dir would find: open, roughly in that
// direction, the nearer the better. -1 when nobody fits.
pass_target :: proc(m: ^Match, i: int, dir: [2]f32) -> int {
    p := &m.players[i]
    at := m.crowd.agents[p.agent].pos
    best, best_score := -1, f32(-1e9)
    for &q, j in m.players {
        if q.team != p.team || j == i || q.keeper { continue }
        qa := m.crowd.agents[q.agent].pos
        rel := qa - at
        d := linalg.length(rel)
        if d < 1.5 || d > 22 { continue }
        along := linalg.dot(rel / d, dir)
        if along < 0.35 { continue }
        score := along * 4 - d * 0.12
        if score > best_score { best, best_score = j, score }
    }
    return best
}

// The human's controls for one step.
human_step :: proc(m: ^Match) {
    h := m.human
    if h < 0 { return }
    in_ := m.pin
    // switching: automatic to the team-mate nearest the ball when you do not
    // have it (held off so it does not flicker), or on the button
    m.switch_hold = max(m.switch_hold - DT, 0)
    if m.carrier != h {
        b := m.bodies.bodies[m.ball]
        ball := [2]f32{b.pos.x, b.pos.z}
        near, near_d := -1, f32(1e9)
        for k in 1 ..< PER_TEAM {
            i := k
            if in_.switch_ && i == h { continue }
            d := linalg.length(m.crowd.agents[m.players[i].agent].pos - ball)
            if d < near_d { near, near_d = i, d }
        }
        cur_d := linalg.length(m.crowd.agents[m.players[h].agent].pos - ball)
        if near >= 0 && near != h && (in_.switch_ || (m.switch_hold <= 0 && near_d + 1.5 < cur_d)) {
            m.human = near
            h = near
            m.switch_hold = SWITCH_HOLD
            m.charging, m.charge = false, 0
            m.events += {.Switch}
        }
    }
    p := &m.players[h]
    a := &m.crowd.agents[p.agent]
    mv := in_.move
    l := linalg.length(mv)
    if l > 1 { mv /= l; l = 1 }
    d := [2]f32{mv.x, -mv.y} // screen up is away from the camera: -z
    if l > 0.15 {
        m.face = d / l
        a.goal = a.pos + d / l * 3
        a.max_speed = p.speed * m.skill[p.team] * (in_.sprint ? 1.2 : 1) * l
    } else {
        a.goal = a.pos
        a.max_speed = p.speed * m.skill[p.team]
    }
    m.tackle_cool = max(m.tackle_cool - DT, 0)
    b := &m.bodies.bodies[m.ball]
    ball := [2]f32{b.pos.x, b.pos.z}
    has := m.carrier == h || (m.carrier < 0 && p.cool == 0 && b.pos.y < 0.6 && linalg.length(a.pos - ball) < KICK_R)
    if in_.pass && has {
        if j := pass_target(m, h, m.face); j >= 0 {
            kick(m, h, m.crowd.agents[m.players[j].agent].pos + m.crowd.agents[m.players[j].agent].vel * 0.4, 11, 0.4)
        } else {
            kick(m, h, ball + m.face * 9, 10, 0.3)
        }
        m.passes[0] += 1
        m.events += {.Pass}
        m.charging, m.charge = false, 0
        return
    }
    if in_.shoot && has {
        m.charging = true
        m.charge = min(m.charge + DT / CHARGE_S, 1)
    } else if !in_.shoot && m.charging {
        if has {
            // toward the far goal, aimed across the mouth by where you push
            aim_z := Wd / 2 + clamp(m.face.y * 3, -1, 1) * (GOAL_W / 2 - 0.35)
            kick(m, h, {L + 0.5, aim_z}, 12 + 10 * m.charge, 0.3 + 1.7 * m.charge)
            m.shots[0] += 1
            m.events += {.Shot}
        }
        m.charging, m.charge = false, 0
    }
    if !has && m.charging && !in_.shoot { m.charging, m.charge = false, 0 }
    if in_.tackle && m.tackle_cool == 0 && m.carrier != h {
        m.tackle_cool = TACKLE_COOL
        lunge := a.pos + m.face * 0.6
        a.pos = {min(max(lunge.x, 0.4), L - 0.4), min(max(lunge.y, 0.4), Wd - 0.4)}
        if m.carrier >= 0 && m.players[m.carrier].team != p.team && !m.players[m.carrier].keeper {
            opp := m.crowd.agents[m.players[m.carrier].agent].pos
            if linalg.length(opp - a.pos) < 1.5 && ve.rng_chance(&m.rng, 0.75) {
                m.players[m.carrier].cool = 0.8
                m.carrier, m.last_touch, m.decide = h, h, 0.25
                m.turnovers[0] += 1
                m.tackles[0] += 1
                m.events += {.Tackle}
            }
        } else if m.carrier < 0 && linalg.length(ball - a.pos) < 1.3 && b.pos.y < 0.6 {
            kick(m, h, ball + m.face * 5, 6, 0.2) // a poke
        }
    }
}

// Possession: a loose ball within reach is controlled (keepers clear it); the
// carrier runs with it at their feet and decides every 0.25 s to shoot (in
// range with a clear lane), pass (an open team-mate further up), or keep
// going; opponents close by win it with a per-second tackle chance. The
// human carrier decides nothing here: human_step does.
touch :: proc(m: ^Match) {
    b := &m.bodies.bodies[m.ball]
    ball := [2]f32{b.pos.x, b.pos.z}
    if m.carrier < 0 {
        if b.pos.y > 0.6 { return } // in the air: no feet
        for &p, i in m.players {
            if p.cool > 0 || linalg.length(m.crowd.agents[p.agent].pos - ball) > KICK_R { continue }
            if i == m.human && m.charging { continue } // winding up: the ball is struck on release
            if p.keeper { kick(m, i, {L / 2 + goal_dir(p.team) * 6, ve.rng_range_f(&m.rng, 3, Wd - 3)}, 14, 3); return }
            if m.last_touch >= 0 && m.players[m.last_touch].team != p.team { m.turnovers[p.team] += 1 }
            m.carrier, m.last_touch, m.decide = i, i, 0.25
            break
        }
        if m.carrier < 0 { return }
    }
    i := m.carrier
    p := &m.players[i]
    a := m.crowd.agents[p.agent]
    dir := goal_dir(p.team)
    goal := [2]f32{p.team == 0 ? L : 0, Wd / 2}
    // the ball at the feet, a little ahead
    head := linalg.length(a.vel) > 0.1 ? linalg.normalize(a.vel) : (i == m.human ? m.face : [2]f32{dir, 0})
    at := a.pos + head * 0.45
    b.pos = {at.x, b.radius, at.y}
    b.vel = {a.vel.x, 0, a.vel.y}
    b.ang_vel = {}
    // tackles
    for &o, j in m.players {
        if o.team == p.team || o.keeper || o.cool > 0 || j == m.human { continue }
        if linalg.length(m.crowd.agents[o.agent].pos - at) < 0.9 && ve.rng_chance(&m.rng, 1.8 * DT * m.skill[o.team] * m.skill[o.team]) {
            m.turnovers[o.team] += 1
            m.tackles[o.team] += 1
            p.cool = 0.6 // beaten: a moment to recover
            m.carrier, m.last_touch, m.decide = j, j, 0.25
            m.charging, m.charge = false, 0
            m.events += {.Tackle}
            return
        }
    }
    if i == m.human { return }
    m.decide -= DT
    if m.decide > 0 { return }
    m.decide = 0.25
    dist_goal := linalg.length(goal - at)
    lane_clear := true
    for &o in m.players {
        if o.team == p.team || o.keeper { continue }
        op := m.crowd.agents[o.agent].pos
        seg := goal - at
        tt := min(max(linalg.dot(op - at, seg) / max(linalg.dot(seg, seg), 1e-4), 0), 1)
        if linalg.length(at + seg * tt - op) < 1 { lane_clear = false }
    }
    if dist_goal < 12 && (lane_clear || dist_goal < 7) {
        aim := goal + {0, ve.rng_range_f(&m.rng, -GOAL_W / 2 + 0.3, GOAL_W / 2 - 0.3)}
        kick(m, i, aim, 17, ve.rng_range_f(&m.rng, 0.5, 2.5))
        m.shots[p.team] += 1
        m.events += {.Shot}
        return
    }
    pressed := false
    for &o in m.players { if o.team != p.team && linalg.length(m.crowd.agents[o.agent].pos - at) < 2 { pressed = true } }
    best, best_score := -1, f32(-1e9)
    for &q, j in m.players {
        if q.team != p.team || j == i || q.keeper { continue }
        qa := m.crowd.agents[q.agent].pos
        lane_block := f32(9)
        for &o in m.players {
            if o.team == p.team { continue }
            op := m.crowd.agents[o.agent].pos
            seg := qa - at
            tt := min(max(linalg.dot(op - at, seg) / max(linalg.dot(seg, seg), 1e-4), 0), 1)
            lane_block = min(lane_block, linalg.length(at + seg * tt - op))
        }
        if lane_block < 1.2 { continue }
        score := (qa.x - at.x) * dir * 0.5 + min(lane_block, 4)
        if score > best_score { best, best_score = j, score }
    }
    if best >= 0 && (pressed || best_score > 5) && ve.rng_chance(&m.rng, pressed ? 0.8 : 0.35) {
        kick(m, i, m.crowd.agents[m.players[best].agent].pos, 11, 0.4)
        m.passes[p.team] += 1
        m.events += {.Pass}
    }
}

step :: proc(m: ^Match) {
    m.events = {}
    m.steps += 1
    if m.over { return }
    if m.wait > 0 { // kick-off: everyone holds their spot until the whistle
        m.wait -= DT
        if m.wait <= 0 { m.wait = 0; m.events += {.Whistle} }
        return
    }
    m.t += DT
    for &p in m.players { p.cool = max(p.cool - DT, 0) }
    if int(m.t * HZ) % 12 == 0 { think(m) }
    for &p, i in m.players { // pace (the human's is set by the stick in human_step)
        if i != m.human { m.crowd.agents[p.agent].max_speed = p.speed * m.skill[p.team] }
    }
    human_step(m)
    ve.crowd_step(&m.crowd, DT)
    for &a in m.crowd.agents { // on the court; behind the line only inside a goal mouth
        a.pos = ve.scene_level_push(&studio_level, {a.pos.x, 0, a.pos.y}, a.radius, 1.8).xz // round Level tab pieces
        a.pos.y = min(max(a.pos.y, 0.4), Wd - 0.4)
        in_mouth := abs(a.pos.y - Wd / 2) < GOAL_W / 2 - 0.35
        a.pos.x = min(max(a.pos.x, in_mouth ? -GOAL_D + 0.4 : 0.4), in_mouth ? L + GOAL_D - 0.4 : L - 0.4)
    }
    touch(m)
    ve.r3d_bodies_step(&m.bodies, &m.world, DT)
    b := &m.bodies.bodies[m.ball]
    b.pos = ve.scene_level_lift(&studio_level, b.pos, b.radius) // dribbled into a low piece or a hill: on top of it
    if m.last_touch >= 0 { m.poss[m.players[m.last_touch].team] += DT }
    m.min_y = min(m.min_y, b.pos.y)
    out := max(-b.pos.x - GOAL_D - 0.6, b.pos.x - L - GOAL_D - 0.6, -b.pos.z - 0.6, b.pos.z - Wd - 0.6, 0)
    m.max_out = max(m.max_out, out)
    // goal: wholly over the line inside the mouth
    in_mouth := abs(b.pos.z - Wd / 2) < GOAL_W / 2 && b.pos.y < 2
    scored := -1
    if in_mouth && b.pos.x < -b.radius { scored = 1 } else if in_mouth && b.pos.x > L + b.radius { scored = 0 }
    if scored >= 0 {
        m.score[scored] += 1
        m.goal_team = scored
        m.events += {.Goal}
        kickoff(m, 1 - scored)
        if m.human >= 0 { m.wait = KICKOFF_WAIT }
    }
    if m.length > 0 && m.t >= m.length {
        m.over = true
        m.events += {.Full_Time}
    }
}

// Seconds of game time left on the clock (0 without a clock).
clock_left :: proc(m: ^Match) -> f32 { return m.length > 0 ? max(m.length - m.t, 0) : 0 }

match_hash :: proc(m: ^Match) -> u64 {
    buf: [dynamic]u8
    defer delete(buf)
    append(&buf, ..mem.ptr_to_bytes(&m.bodies.bodies[m.ball].pos))
    for &a in m.crowd.agents { append(&buf, ..mem.ptr_to_bytes(&a.pos)) }
    append(&buf, ..mem.ptr_to_bytes(&m.score))
    return ve.ser_hash(buf[:])
}
