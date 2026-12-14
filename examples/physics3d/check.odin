package physics3d

// Scripted players for the headless input check (and the shots): they press
// the game's own actions through ve.input_script_*, so they use the same
// bindings, axes and menus as a person.
//   good: for the next standing target, the ballistic aim (yaw, pitch and a
//         power the charge can reach exactly) whose arc clears the level's
//         static geometry, preferring arcs that do not plough through the pile
//         first; steers the aim axes there, holds fire for the charge, lets go.
//   bad:  taps fire: weak lobs that land by the launcher.
// input_check: Title -> Play -> good pilot wins every level -> result -> Play
// again -> bad pilot runs out of shots -> result -> Title.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

GRAVITY :: f32(9.8)

Pilot :: struct {
    good:      bool,
    planned:   bool,
    want_yaw:  f32,
    want_pitch: f32,
    hold_n:    int, // steps to hold fire
    held:      int,
    target:    int,
}

// Power after holding fire n steps, by the same float steps as sim_step.
power_after :: proc(n: int) -> f32 {
    p := f32(0)
    for _ in 0 ..< n { p = min(p + CHARGE, 1) }
    return p
}

// Pitch that puts the muzzle's arc through t at speed v (low or high arc).
solve_pitch :: proc(t: [3]f32, yaw, v: f32, high: bool) -> (pitch: f32, ok: bool) {
    pitch = 0.3
    for _ in 0 ..< 6 {
        m := muzzle(yaw, pitch)
        d := t - m
        dx := linalg.length(d.xz)
        dy := d.y
        disc := v * v * v * v - GRAVITY * (GRAVITY * dx * dx + 2 * dy * v * v)
        if disc < 0 || dx < 1e-3 { return 0, false }
        r := math.sqrt(disc)
        pitch = math.atan((v * v + (high ? r : -r)) / (GRAVITY * dx))
    }
    return pitch, pitch >= PITCH_MIN && pitch <= PITCH_MAX
}

// Does the arc reach t without touching static geometry? crowded: it passes
// close to another body on the way (it would hit the pile first).
arc_clear :: proc(s: ^Sim, t: [3]f32, yaw, pitch, v: f32, target_body: int) -> (clear: bool, crowded: bool) {
    m := muzzle(yaw, pitch)
    vel := aim_dir(yaw, pitch) * v
    reach := linalg.length((t - m).xz) - 0.45
    prev := m
    for i in 1 ..< 400 {
        tt := f32(i) * 0.02
        p := m + vel * tt + {0, -0.5 * GRAVITY * tt * tt, 0}
        if linalg.length((p - m).xz) >= reach { break }
        for off in ([2]f32{0, -BALL_R * 0.9}) {
            a := prev + {0, off, 0}
            d := (p - prev)
            l := linalg.length(d)
            if l < 1e-5 { continue }
            if _, _, hit := ve.r3d_raycast(&s.scene.world, a, d / l, l, 1); hit { return false, false }
        }
        for &b, bi in s.scene.bodies.bodies {
            if bi == target_body || s.scene.kinds[bi] == .Ball { continue }
            if linalg.length(b.pos - p) < BALL_R + 0.45 { crowded = true }
        }
        prev = p
    }
    return true, crowded
}

// The shot to take: candidate aims (every standing target, a spread of
// powers the charge reaches exactly, low and high arcs whose path clears the
// static geometry) are each tried on a copy of the scene; the one that knocks
// the most targets down wins (ties: the first, the strongest and flattest).
pilot_plan :: proc(pl: ^Pilot, s: ^Sim) -> bool {
    Cand :: struct { yaw, pitch: f32, n: int }
    cands: [dynamic]Cand
    defer delete(cands)
    for ti in 0 ..< len(s.targets) {
        if s.down[ti] { continue }
        body := s.targets[ti]
        for aim_y in ([2]f32{0.12, -0.1}) {
            t := s.scene.bodies.bodies[body].pos + {0, aim_y, 0}
            yaw := math.atan2(t.z - LAUNCHER.z, t.x - LAUNCHER.x)
            if abs(yaw) > YAW_MAX { continue }
            for n := CHARGE_STEPS; n >= 24; n -= 6 {
                v := launch_speed(power_after(n))
                for high in ([2]bool{false, true}) {
                    pitch, ok := solve_pitch(t, yaw, v, high)
                    if !ok { continue }
                    if clear, _ := arc_clear(s, t, yaw, pitch, v, body); clear { append(&cands, Cand{yaw, pitch, n}) }
                }
            }
        }
    }
    best, best_score := -1, -1
    for c, ci in cands {
        if ci >= 40 { break }
        score := try_shot(s, c.yaw, c.pitch, power_after(c.n))
        if score > best_score { best, best_score = ci, score }
        if score == targets_left(s) { break }
    }
    if best < 0 { return false }
    c := cands[best]
    pl.want_yaw, pl.want_pitch, pl.hold_n, pl.held = c.yaw, c.pitch, c.n, 0
    pl.planned = true
    return true
}

// Targets a shot would knock down, tried on a copy of the scene.
try_shot :: proc(s: ^Sim, yaw, pitch, power: f32) -> int {
    sc := scene_clone(&s.scene)
    defer scene_destroy(&sc)
    throw_ball(&sc, muzzle(yaw, pitch), aim_dir(yaw, pitch) * launch_speed(power))
    for _ in 0 ..< int(SETTLE_MAX * 60) {
        ve.r3d_bodies_step(&sc.bodies, &sc.world, STEP)
        park_fallen(&sc)
    }
    n := 0
    for body, ti in s.targets {
        if !s.down[ti] && body_is_down(&sc.bodies.bodies[body], LEVELS[s.level].stand) { n += 1 }
    }
    return n
}

// This frame's input for the pilot (call after ve.input_script_frame).
pilot_frame :: proc(pl: ^Pilot, s: ^Sim, controls: ^ve.Input_Action_Map, input: ^ve.InputState) {
    if s.phase != .Aim { pl.planned = false; return }
    if !pl.good {
        // taps: a weak lob each time
        if pl.held < 2 { ve.input_script_hold(controls, input, "fire") }
        pl.held = pl.held >= 3 ? 0 : pl.held + 1
        return
    }
    if !pl.planned && !pilot_plan(pl, s) {
        pl.want_yaw, pl.want_pitch, pl.hold_n, pl.held, pl.planned = 0, 0.4, 60, 0, true // nothing clean: a strong straight shot
    }
    ey, ep := pl.want_yaw - s.yaw, pl.want_pitch - s.pitch
    if abs(ey) > 1e-4 || abs(ep) > 1e-4 {
        ve.input_script_axis(controls, input, "aim_x", clamp(ey / (YAW_RATE * STEP), -1, 1))
        ve.input_script_axis(controls, input, "aim_y", clamp(ep / (PITCH_RATE * STEP), -1, 1))
        return
    }
    if pl.held < pl.hold_n {
        ve.input_script_hold(controls, input, "fire")
        pl.held += 1
    } // then let go: the shot leaves
}

// One scripted frame: hold `action` (empty: nothing), or let the pilot play.
script_frame :: proc(p: ^Play, input: ^ve.InputState, action: string, pilot: ^Pilot = nil) {
    ve.input_script_frame(input)
    if len(action) > 0 { ve.input_script_hold(&p.controls, input, action) }
    if pilot != nil && ve.game_flow_playing(&p.flow) && !p.menu.open && !p.result.open { pilot_frame(pilot, &p.sim, &p.controls, input) }
    play_frame(p, input, STEP)
}

Input_Check :: struct {
    ok:        bool,
    why:       string,
    first, second: ve.Game_Outcome,
    levels:    int, // levels the good pilot cleared
    shots:     int, // the good pilot's shots
    restarts:  int,
    frames:    int,
    hash:      u64,
}

input_check :: proc(seed: u64) -> (c: Input_Check) {
    p := new(Play)
    defer { play_destroy(p); free(p) }
    play_init(p, seed, "")
    ve.game_menu_open(&p.menu, .Title)
    input: ve.InputState
    fail :: proc(c: ^Input_Check, why: string) -> Input_Check { c.ok = false; c.why = why; return c^ }
    // Title: Play
    script_frame(p, &input, "")
    script_frame(p, &input, "menu_confirm")
    for i := 0; i < 5 && !ve.game_flow_playing(&p.flow); i += 1 { script_frame(p, &input, "") }
    if !ve.game_flow_playing(&p.flow) { return fail(&c, "Play on the title did not start a round") }
    // the good pilot to the end
    play_until :: proc(p: ^Play, input: ^ve.InputState, pl: ^Pilot, c: ^Input_Check) -> string {
        for i := 0; i < 60 * 240 && !p.result.open; i += 1 {
            script_frame(p, input, "", pl)
            c.frames += 1
            if ok, why := sim_check(&p.sim); !ok { return why }
        }
        if !p.result.open { return "the round never ended" }
        return ""
    }
    good := Pilot{good = true}
    if why := play_until(p, &input, &good, &c); len(why) > 0 { return fail(&c, why) }
    c.first = p.flow.outcome
    c.levels = p.sim.outcome == .Win ? len(LEVELS) : p.sim.level
    c.shots = p.sim.shots_fired
    c.hash = sim_hash(&p.sim)
    // the result screen: Play again
    script_frame(p, &input, "")
    script_frame(p, &input, "menu_confirm")
    script_frame(p, &input, "")
    if !ve.game_flow_playing(&p.flow) || p.result.open { return fail(&c, "Play again did not start a round") }
    if p.sim.level != 0 || p.sim.shots_left != SHOTS { return fail(&c, "Play again did not reset the run") }
    bad := Pilot{good = false}
    if why := play_until(p, &input, &bad, &c); len(why) > 0 { return fail(&c, why) }
    c.second = p.flow.outcome
    c.hash = c.hash * 1099511628211 ~ sim_hash(&p.sim)
    // the result screen: down to Title
    for a in ([?]string{"", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    c.restarts = p.restarts
    switch {
    case c.first != .Win: return fail(&c, fmt.tprintf("the good pilot did not win (%v on level %d, %d targets left)", c.first, c.levels + 1, targets_left(&p.sim)))
    case c.second != .Lose: return fail(&c, "the bad pilot did not lose")
    case p.flow.wins != 1 || p.flow.losses != 1: return fail(&c, "round counters")
    case c.restarts != 1: return fail(&c, "no restart")
    case !p.menu.open || ve.game_menu_page(&p.menu) != .Title || p.flow.state != .Title: return fail(&c, "the result screen did not go back to the title")
    }
    c.ok = true
    return
}
