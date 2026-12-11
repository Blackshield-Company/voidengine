package futsal

// Sports genre sample (GENRES.md G8 / Sports): five-a-side indoor football,
// headless. The ball is a rigid body (rigid3d.odin: bounces, rolls with
// friction, rebounds off the boards and the goal nets in the collision
// world); players are crowd agents (crowd.odin) steering to targets their team
// AI picks: the player nearest the ball chases it (approaching from behind,
// so a touch sends it toward the opponents' goal), team-mates hold a shape
// shifted toward the ball, the keeper tracks the ball's line on the goal
// mouth. On the ball a player shoots when in range and the goal is open,
// passes to the team-mate in the best attacking position, or dribbles.
// A goal is the ball fully over the line inside the goal mouth; kick-off
// follows. The match is played twice from the seed and must be
// hash-identical; the ball must never leave the arena or sink into the floor.
//   futsal [--seed N] [--seconds N] [--shot out.bmp]
// Prints one FUTSAL summary line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import SDL "vendor:sdl2"
import ve "../../src/core"

L :: f32(40) // pitch length (x)
Wd :: f32(20) // width (z)
GOAL_W :: f32(3)
GOAL_D :: f32(1.2)
HZ :: 120
DT :: f32(1) / HZ
PER_TEAM :: 5
KICK_R :: f32(0.75)

Player :: struct {
    team:  int,
    keeper: bool,
    home:  [2]f32, // formation spot (team attacking +x for team 0)
    cool:  f32,    // kick cooldown
    agent: int,    // crowd index
}

Match :: struct {
    world:  ve.R3D_Collision_World,
    bodies: ve.R3D_Body_World,
    ball:   int,
    crowd:  ve.Crowd,
    players: [2 * PER_TEAM]Player,
    score:  [2]int,
    shots, passes, turnovers: [2]int,
    poss:   [2]f32, // seconds in possession (last touch)
    last_touch: int,
    t:      f32,
    rng:    ve.Rng,
    max_out: f32, // worst ball excursion outside the arena (must stay 0)
    carrier: int, // player with the ball at their feet (-1 = loose ball)
    decide:  f32, // seconds until the carrier's next decision
    min_y:  f32,
}

box_tris :: proc(tris: ^[dynamic]ve.R3D_Tri, lo, hi: [3]f32) {
    l, h := lo, hi
    v := [8][3]f32{{l.x, l.y, l.z}, {h.x, l.y, l.z}, {h.x, l.y, h.z}, {l.x, l.y, h.z}, {l.x, h.y, l.z}, {h.x, h.y, l.z}, {h.x, h.y, h.z}, {l.x, h.y, h.z}}
    faces := [6][4]int{{4, 7, 6, 5}, {0, 1, 2, 3}, {0, 1, 5, 4}, {1, 2, 6, 5}, {2, 3, 7, 6}, {3, 0, 4, 7}}
    for f in faces { append(tris, ve.r3d_tri_make(v[f[0]], v[f[1]], v[f[2]], 0xffffffff), ve.r3d_tri_make(v[f[0]], v[f[2]], v[f[3]], 0xffffffff)) }
}

goal_dir :: proc(team: int) -> f32 { return team == 0 ? 1 : -1 } // team 0 attacks +x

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
    ve.r3d_world_add_mesh(&m.world, tris)
    ve.r3d_bodies_init(&m.bodies)
    m.bodies.sleep_speed = 0 // keep the ball live
    m.ball = ve.r3d_body_add(&m.bodies, {L / 2, 0.11, Wd / 2}, 0.11, 0.43)
    b := &m.bodies.bodies[m.ball]
    b.restitution = 0.55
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
        m.players[i] = {team = team, keeper = k == 0, home = h, agent = ve.crowd_add(&m.crowd, h, h, 0.35, k == 0 ? 4.5 : 6.0)}
    }
    m.last_touch = -1
    m.carrier = -1
    m.min_y = 1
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
    m.crowd.agents[m.players[team * PER_TEAM + 4].agent].pos = {L / 2 - goal_dir(team) * 0.6, Wd / 2}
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
        soon := ball + ball_v * 0.3
        chaser, best := -1, f32(1e9)
        for k in 1 ..< PER_TEAM {
            i := team * PER_TEAM + k
            d := linalg.length(m.crowd.agents[m.players[i].agent].pos - soon)
            if d < best { chaser, best = i, d }
        }
        for k in 0 ..< PER_TEAM {
            i := team * PER_TEAM + k
            p := &m.players[i]
            a := &m.crowd.agents[p.agent]
            switch {
            case p.keeper:
                // on the goal mouth line, following the ball across; out to claim it when it is close
                z := min(max(ball.y, Wd / 2 - GOAL_W / 2 + 0.3), Wd / 2 + GOAL_W / 2 - 0.3)
                a.goal = {own.x + dir * 0.8, z}
                if linalg.length(ball - own) < 5 { a.goal = ball }
            case i == m.carrier:
                // run at goal; a defender in the way -> cut diagonally to the side with more room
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
                a.goal = a.pos + run * 3
            case i == chaser && m.carrier >= 0 && m.players[m.carrier].team == team:
                // a team-mate has it: make a run into space ahead instead of crowding
                a.goal = {min(max(ball.x + dir * 6, 1), L - 1), ball.y < Wd / 2 ? ball.y + 5 : ball.y - 5}
            case i == chaser:
                // approach from behind the ball, on the line from the goal through the ball
                to_goal := linalg.normalize(goal - ball)
                behind := ball - to_goal * 0.45
                a.goal = linalg.length(a.pos - ball) > 1.2 ? soon : behind
            case:
                // hold the shape, shifted toward the ball and up the pitch with it
                shift := [2]f32{(ball.x - L / 2) * 0.6, (ball.y - Wd / 2) * 0.35}
                h := p.home + shift
                a.goal = {min(max(h.x, 1), L - 1), min(max(h.y, 1), Wd - 1)}
            }
        }
    }
}

// Possession: a loose ball within reach is controlled (keepers clear it); the
// carrier runs with it at their feet and decides every 0.25 s to shoot (in
// range with a clear lane), pass (an open team-mate further up), or keep
// going; opponents close by win it with a per-second tackle chance.
touch :: proc(m: ^Match) {
    b := &m.bodies.bodies[m.ball]
    ball := [2]f32{b.pos.x, b.pos.z}
    if m.carrier < 0 {
        if b.pos.y > 0.6 { return } // in the air: no feet
        for &p, i in m.players {
            if p.cool > 0 || linalg.length(m.crowd.agents[p.agent].pos - ball) > KICK_R { continue }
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
    head := linalg.length(a.vel) > 0.1 ? linalg.normalize(a.vel) : [2]f32{dir, 0}
    at := a.pos + head * 0.45
    b.pos = {at.x, b.radius, at.y}
    b.vel = {a.vel.x, 0, a.vel.y}
    b.ang_vel = {}
    // tackles
    for &o, j in m.players {
        if o.team == p.team || o.keeper || o.cool > 0 { continue }
        if linalg.length(m.crowd.agents[o.agent].pos - at) < 0.9 && ve.rng_chance(&m.rng, 1.8 * DT) {
            m.turnovers[o.team] += 1
            p.cool = 0.6 // beaten: a moment to recover
            m.carrier, m.last_touch, m.decide = j, j, 0.25
            return
        }
    }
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
    }
}

step :: proc(m: ^Match) {
    m.t += DT
    for &p in m.players { p.cool = max(p.cool - DT, 0) }
    if int(m.t * HZ) % 12 == 0 { think(m) }
    ve.crowd_step(&m.crowd, DT)
    for &a in m.crowd.agents { a.pos = {min(max(a.pos.x, -GOAL_D + 0.4), L + GOAL_D - 0.4), min(max(a.pos.y, 0.4), Wd - 0.4)} }
    touch(m)
    ve.r3d_bodies_step(&m.bodies, &m.world, DT)
    b := &m.bodies.bodies[m.ball]
    if m.last_touch >= 0 { m.poss[m.players[m.last_touch].team] += DT }
    m.min_y = min(m.min_y, b.pos.y)
    out := max(-b.pos.x - GOAL_D - 0.6, b.pos.x - L - GOAL_D - 0.6, -b.pos.z - 0.6, b.pos.z - Wd - 0.6, 0)
    m.max_out = max(m.max_out, out)
    // goal: wholly over the line inside the mouth
    in_mouth := abs(b.pos.z - Wd / 2) < GOAL_W / 2 && b.pos.y < 2
    if in_mouth && b.pos.x < -b.radius { m.score[1] += 1; kickoff(m, 0) } else if in_mouth && b.pos.x > L + b.radius { m.score[0] += 1; kickoff(m, 1) }
}

match_hash :: proc(m: ^Match) -> u64 {
    buf: [dynamic]u8
    defer delete(buf)
    append(&buf, ..mem.ptr_to_bytes(&m.bodies.bodies[m.ball].pos))
    for &a in m.crowd.agents { append(&buf, ..mem.ptr_to_bytes(&a.pos)) }
    append(&buf, ..mem.ptr_to_bytes(&m.score))
    return ve.ser_hash(buf[:])
}

render :: proc(m: ^Match, rerun_ok: bool, path: string) -> bool {
    S :: f32(20)
    SW, SH :: i32((L + 4) * S), i32((Wd + 4) * S) + 60
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    px :: proc(x, z: f32) -> [2]i32 { return {i32((x + 2) * S), i32((z + 2) * S) + 60} }
    SDL.SetRenderDrawColor(ren, 28, 30, 36, 255)
    SDL.RenderClear(ren)
    a, b := px(0, 0), px(L, Wd)
    pitch := SDL.Rect{a.x, a.y, b.x - a.x, b.y - a.y}
    SDL.SetRenderDrawColor(ren, 60, 110, 170, 255)
    SDL.RenderFillRect(ren, &pitch)
    SDL.SetRenderDrawColor(ren, 230, 230, 235, 255)
    SDL.RenderDrawRect(ren, &pitch)
    c0, c1 := px(L / 2, 0), px(L / 2, Wd)
    SDL.RenderDrawLine(ren, c0.x, c0.y, c1.x, c1.y)
    for side in 0 ..< 2 {
        x0 := side == 0 ? -GOAL_D : L
        g0 := px(x0, Wd / 2 - GOAL_W / 2)
        g1 := px(x0 + GOAL_D, Wd / 2 + GOAL_W / 2)
        r := SDL.Rect{g0.x, g0.y, g1.x - g0.x, g1.y - g0.y}
        SDL.RenderDrawRect(ren, &r)
    }
    colors := [2][3]u8{{235, 80, 60}, {250, 220, 70}}
    for &p in m.players {
        q := m.crowd.agents[p.agent].pos
        s := px(q.x, q.y)
        c := colors[p.team]
        if p.keeper { c = c / 2 + 60 }
        SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], 255)
        r := SDL.Rect{s.x - 7, s.y - 7, 14, 14}
        SDL.RenderFillRect(ren, &r)
    }
    bp := m.bodies.bodies[m.ball].pos
    bs := px(bp.x, bp.z)
    SDL.SetRenderDrawColor(ren, 255, 255, 255, 255)
    br := SDL.Rect{bs.x - 4, bs.y - 4 - i32(bp.y * 6), 8, 8}
    SDL.RenderFillRect(ren, &br)
    ui: ve.Ui
    th := ve.UI_THEME_DEFAULT
    th.text_scale = 1.5
    ve.ui_init(&ui, th)
    defer ve.ui_destroy(&ui)
    ve.ui_begin(&ui, {}, 10, 6, f32(SW - 20))
    tot := max(m.poss[0] + m.poss[1], 1e-3)
    ve.ui_label(&ui, fmt.tprintf("RED %d - %d YELLOW    %02d:%02d    possession %d%% / %d%%    shots %d / %d    passes %d / %d    rerun identical: %v",
        m.score[0], m.score[1], int(m.t) / 60, int(m.t) % 60, int(100 * m.poss[0] / tot), int(100 * m.poss[1] / tot), m.shots[0], m.shots[1], m.passes[0], m.passes[1], rerun_ok))
    ve.ui_draw_sdl(ve.ui_end(&ui), ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

main :: proc() {
    seed: u64 = 5
    seconds := 240
    shot := "futsal.bmp"
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v
        case args[i] == "--seconds" && i + 1 < len(args): i += 1; v, _ := strconv.parse_int(args[i]); seconds = max(v, 1)
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        }
    }
    hashes: [2]u64
    m := new(Match)
    defer free(m)
    for pass in 0 ..< 2 {
        if pass == 1 { match_destroy(m); m^ = {} }
        match_make(m, seed)
        kickoff(m, 0)
        for m.t < f32(seconds) { step(m); free_all(context.temp_allocator) }
        hashes[pass] = match_hash(m)
    }
    defer match_destroy(m)
    bad := 0
    if hashes[0] != hashes[1] { bad += 1; fmt.eprintln("rerun differs") }
    if m.max_out > 0 { bad += 1; fmt.eprintfln("ball left the arena by %.2f m", m.max_out) }
    if m.min_y < 0.05 { bad += 1; fmt.eprintfln("ball sank to y %.3f", m.min_y) }
    saved := render(m, hashes[0] == hashes[1], shot)
    tot := max(m.poss[0] + m.poss[1], 1e-3)
    fmt.printfln("FUTSAL seed=%d time=%ds score=%d-%d shots=%d/%d passes=%d/%d turnovers=%d/%d possession=%d/%d ball_min_y=%.3f out=%.2f hash=%x rerun_match=%v shot=%s%s",
        seed, seconds, m.score[0], m.score[1], m.shots[0], m.shots[1], m.passes[0], m.passes[1], m.turnovers[0], m.turnovers[1],
        int(100 * m.poss[0] / tot), int(100 * m.poss[1] / tot), m.min_y, m.max_out, hashes[0], hashes[0] == hashes[1], shot, saved ? "" : " (not saved)")
    if bad > 0 { os.exit(1) }
}
