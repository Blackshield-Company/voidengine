package voidengine

// Top-down 2D driving: a bicycle-model car with a lateral grip limit (turn
// harder than the tyres hold and it slides; the handbrake cuts rear grip for
// a drift), surfaces that scale grip and drag, car-to-car bumps, a closed
// track from control points (Catmull-Rom centre line with arc length,
// projection, sampling and grip-limited corner speeds), lap and position
// tracking from progress along the centre line (cutting across or reversing
// over the line does not count), and an AI driver (pure pursuit to a point
// ahead on its lane, braking for the corner speeds ahead).
// Units are the game's (pixels, pixels / s); angles in radians, heading 0 = +x.
//
//   t := track2d_make(ctrl_points, half_width)
//   track2d_speed_limits(&t, grip, max_speed, brake)
//   ctl := race2d_drive(&t, &car, &params, driver, hint)   // or the player's keys
//   vehicle2d_step(&car, &params, ctl, surface, dt)
//   race2d_update(&t, &lap_state, car.pos, time, laps)

import "core:math"
import "core:slice"

Vehicle2D_Params :: struct {
    max_speed:   f32, // forward top speed
    accel:       f32, // throttle acceleration
    brake:       f32, // braking deceleration
    reverse:     f32, // reverse top speed
    drag:        f32, // speed loss per second, a fraction of speed
    roll:        f32, // constant rolling loss per second (coasting stops)
    wheelbase:   f32,
    max_steer:   f32, // front wheel angle at full lock
    steer_speed: f32, // how fast the wheels turn (radians / s)
    steer_fade:  f32, // 0..1: how much lock is lost at top speed
    grip:        f32, // lateral acceleration the tyres hold
    drift_grip:  f32, // grip multiplier with the handbrake
    drift_yaw:   f32, // extra yaw multiplier while sliding (lets the tail come round)
}

VEHICLE2D_DEFAULT :: Vehicle2D_Params{
    max_speed = 230, accel = 170, brake = 320, reverse = 70, drag = 0.25, roll = 8,
    wheelbase = 14, max_steer = 0.55, steer_speed = 4, steer_fade = 0.45,
    grip = 520, drift_grip = 0.4, drift_yaw = 1.35,
}

Vehicle2D :: struct {
    pos:      [2]f32,
    heading:  f32,
    vel:      [2]f32,
    steer:    f32,  // current wheel angle
    yaw_rate: f32,
    slip:     f32,  // lateral speed left after grip (0 = gripping)
    sliding:  bool,
}

Vehicle2D_Input :: struct {
    throttle:  f32, // 0..1
    brake:     f32, // 0..1 (reverses when stopped)
    steer:     f32, // -1..1 (positive turns toward +heading, clockwise on screen)
    handbrake: bool,
}

// What the ground does to the tyres: 1, 1 on tarmac.
Surface2D :: struct { grip, drag: f32 }
SURFACE_TARMAC :: Surface2D{1, 1}

vehicle2d_forward :: proc "contextless" (v: ^Vehicle2D) -> [2]f32 { return {math.cos(v.heading), math.sin(v.heading)} }
vehicle2d_speed :: proc "contextless" (v: ^Vehicle2D) -> f32 { f := vehicle2d_forward(v); return v.vel.x * f.x + v.vel.y * f.y }

vehicle2d_step :: proc(v: ^Vehicle2D, p: ^Vehicle2D_Params, ctl: Vehicle2D_Input, surf: Surface2D, dt: f32) {
    fwd := vehicle2d_forward(v)
    right := [2]f32{-fwd.y, fwd.x}
    vf := v.vel.x * fwd.x + v.vel.y * fwd.y
    vl := v.vel.x * right.x + v.vel.y * right.y
    // wheels turn toward the input at steer_speed; less lock at speed
    want := math.clamp(ctl.steer, -1, 1) * p.max_steer
    v.steer += math.clamp(want - v.steer, -p.steer_speed * dt, p.steer_speed * dt)
    fade := 1 - p.steer_fade * math.clamp(abs(vf) / max(p.max_speed, 1), 0, 1)
    // engine and brakes
    top := p.max_speed
    if ctl.throttle > 0 && vf < top { vf = min(vf + p.accel * ctl.throttle * dt, top) }
    if ctl.brake > 0 {
        if vf > 1 { vf = max(vf - p.brake * ctl.brake * dt, 0) } else { vf = max(vf - p.accel * 0.6 * ctl.brake * dt, -p.reverse) }
    }
    if ctl.handbrake { vf -= math.sign(vf) * min(abs(vf), p.brake * 0.25 * dt) }
    vf -= vf * p.drag * surf.drag * dt
    vf -= math.sign(vf) * min(abs(vf), p.roll * surf.drag * dt)
    // yaw from the bicycle model; a sliding car rotates a little more
    v.yaw_rate = vf * math.tan(v.steer * fade) / max(p.wheelbase, 1)
    if v.sliding { v.yaw_rate *= p.drift_yaw }
    v.heading += v.yaw_rate * dt
    v.heading = math.mod(v.heading + 3 * math.PI, 2 * math.PI) - math.PI
    // the velocity stays put in the world, so turning turns it into lateral
    // slip relative to the new heading; the tyres take out up to grip * dt
    world := fwd * vf + right * vl
    fwd2 := vehicle2d_forward(v)
    right2 := [2]f32{-fwd2.y, fwd2.x}
    vf2 := world.x * fwd2.x + world.y * fwd2.y
    vl2 := world.x * right2.x + world.y * right2.y
    hold := p.grip * surf.grip * (ctl.handbrake ? p.drift_grip : 1) * dt
    if abs(vl2) <= hold { vl2 = 0; v.sliding = false } else { vl2 -= math.sign(vl2) * hold; v.sliding = true }
    v.slip = abs(vl2)
    v.vel = fwd2 * vf2 + right2 * vl2
    v.pos += v.vel * dt
}

// Two cars of equal mass as circles: push apart, trade the closing speed
// (with `bounce` 0..1). Returns true on contact.
vehicle2d_bump :: proc "contextless" (a, b: ^Vehicle2D, radius: f32, bounce: f32 = 0.3) -> bool {
    d := b.pos - a.pos
    dist := math.sqrt(d.x * d.x + d.y * d.y)
    if dist >= 2 * radius || dist < 1e-4 { return false }
    n := d / dist
    push := (2 * radius - dist) / 2
    a.pos -= n * push
    b.pos += n * push
    closing := (a.vel.x - b.vel.x) * n.x + (a.vel.y - b.vel.y) * n.y
    if closing > 0 {
        j := closing * (1 + bounce) / 2
        a.vel -= n * j
        b.vel += n * j
    }
    return true
}

// ---------------------------------------------------------------------------
// Track: a closed centre line
// ---------------------------------------------------------------------------

Track2D :: struct {
    pts:    [dynamic][2]f32,
    s:      [dynamic]f32, // arc length at each point (len(pts) + 1 entries; the last is the length)
    max_v:  [dynamic]f32, // corner speed limit at each point (track2d_speed_limits)
    length: f32,
    half_w: f32,
}

Track2D_Pos :: struct {
    s:       f32,    // arc length of the projection
    offset:  f32,    // signed distance from the centre line (+ = right of travel)
    index:   int,    // segment start
    tangent: [2]f32,
}

// Catmull-Rom through `ctrl` (closed), sampled about every `step` units.
track2d_make :: proc(ctrl: [][2]f32, half_w: f32, step: f32 = 6, allocator := context.allocator) -> Track2D {
    t := Track2D{half_w = half_w}
    t.pts = make([dynamic][2]f32, allocator)
    t.s = make([dynamic]f32, allocator)
    t.max_v = make([dynamic]f32, allocator)
    n := len(ctrl)
    if n < 3 { return t }
    for i in 0 ..< n {
        p0, p1, p2, p3 := ctrl[(i + n - 1) % n], ctrl[i], ctrl[(i + 1) % n], ctrl[(i + 2) % n]
        d := p2 - p1
        sub := max(int(math.sqrt(d.x * d.x + d.y * d.y) / step), 2)
        for k in 0 ..< sub {
            u := f32(k) / f32(sub)
            u2, u3 := u * u, u * u * u
            pt := 0.5 * ((2 * p1) + (p2 - p0) * u + (2 * p0 - 5 * p1 + 4 * p2 - p3) * u2 + (3 * p1 - p0 - 3 * p2 + p3) * u3)
            append(&t.pts, pt)
        }
    }
    acc := f32(0)
    for i in 0 ..< len(t.pts) {
        append(&t.s, acc)
        d := t.pts[(i + 1) % len(t.pts)] - t.pts[i]
        acc += math.sqrt(d.x * d.x + d.y * d.y)
    }
    append(&t.s, acc)
    t.length = acc
    resize(&t.max_v, len(t.pts))
    for &v in t.max_v { v = 1e9 }
    return t
}

track2d_destroy :: proc(t: ^Track2D) {
    delete(t.pts); delete(t.s); delete(t.max_v)
    t^ = {}
}

track2d_wrap :: proc "contextless" (t: ^Track2D, s: f32) -> f32 {
    if t.length <= 0 { return 0 }
    r := math.mod(s, t.length)
    return r < 0 ? r + t.length : r
}

// Index of the point at or before arc length s.
track2d_index :: proc(t: ^Track2D, s: f32) -> int {
    s := track2d_wrap(t, s)
    i, _ := slice.binary_search(t.s[:len(t.pts)], s)
    if i >= len(t.pts) || t.s[i] > s { i -= 1 }
    return max(i, 0)
}

// Position and unit tangent at arc length s.
track2d_sample :: proc(t: ^Track2D, s: f32) -> (pos, tangent: [2]f32) {
    n := len(t.pts)
    if n == 0 { return }
    s := track2d_wrap(t, s)
    i := track2d_index(t, s)
    a, b := t.pts[i], t.pts[(i + 1) % n]
    seg := t.s[i + 1] - t.s[i]
    u := seg > 0 ? (s - t.s[i]) / seg : 0
    d := b - a
    l := max(math.sqrt(d.x * d.x + d.y * d.y), 1e-6)
    return a + d * u, d / l
}

// Closest point on the centre line. `hint` (a previous index, or -1) limits
// the search to nearby segments, which also keeps a car on its own part of a
// track that passes close to itself.
track2d_project :: proc(t: ^Track2D, p: [2]f32, hint: int = -1, window: int = 24) -> Track2D_Pos {
    n := len(t.pts)
    if n == 0 { return {} }
    best := Track2D_Pos{}
    best_d := f32(1e30)
    lo, hi := 0, n
    if hint >= 0 { lo, hi = hint - window, hint + window }
    for j in lo ..< hi {
        i := ((j % n) + n) % n
        a, b := t.pts[i], t.pts[(i + 1) % n]
        d := b - a
        l2 := max(d.x * d.x + d.y * d.y, 1e-9)
        u := math.clamp(((p.x - a.x) * d.x + (p.y - a.y) * d.y) / l2, 0, 1)
        q := a + d * u
        e := p - q
        dd := e.x * e.x + e.y * e.y
        if dd < best_d {
            best_d = dd
            l := math.sqrt(l2)
            tan := d / l
            best = {s = t.s[i] + u * l, index = i, tangent = tan, offset = e.x * -tan.y + e.y * tan.x}
        }
    }
    return best
}

// Corner speeds from the curvature (v = sqrt(grip * R)), capped at
// max_speed, then smoothed backwards so a car braking at `brake` makes them.
track2d_speed_limits :: proc(t: ^Track2D, grip, max_speed, brake: f32, span: int = 6) {
    n := len(t.pts)
    if n < 3 { return }
    for i in 0 ..< n {
        a, b, c := t.pts[(i - span + n) % n], t.pts[i], t.pts[(i + span) % n]
        ab, bc, ca := b - a, c - b, a - c
        cross := ab.x * bc.y - ab.y * bc.x
        la := math.sqrt(ab.x * ab.x + ab.y * ab.y)
        lb := math.sqrt(bc.x * bc.x + bc.y * bc.y)
        lc := math.sqrt(ca.x * ca.x + ca.y * ca.y)
        r := abs(cross) > 1e-6 ? la * lb * lc / (2 * abs(cross)) : 1e9
        t.max_v[i] = min(max_speed, math.sqrt(grip * r))
    }
    for _ in 0 ..< 2 {
        for k := n - 1; k >= 0; k -= 1 {
            nx := (k + 1) % n
            ds := t.s[k + 1] - t.s[k]
            t.max_v[k] = min(t.max_v[k], math.sqrt(t.max_v[nx] * t.max_v[nx] + 2 * brake * ds))
        }
    }
}

// ---------------------------------------------------------------------------
// Laps and positions
// ---------------------------------------------------------------------------

Race2D_Lap :: struct {
    progress:  f32, // arc length travelled past the start line (negative on the grid)
    last_s:    f32,
    hint:      int,
    lap:       int, // laps completed
    lap_start: f32,
    last_lap:  f32,
    best_lap:  f32,
    finished:  bool,
    finish_t:  f32,
}

// Start tracking a car at `pos` (on the grid behind the line).
race2d_lap_start :: proc(t: ^Track2D, l: ^Race2D_Lap, pos: [2]f32) {
    pp := track2d_project(t, pos)
    l^ = {last_s = pp.s, hint = pp.index}
    l.progress = pp.s > t.length / 2 ? pp.s - t.length : pp.s
}

// Advance by the car's projection; returns true when a lap was completed.
race2d_update :: proc(t: ^Track2D, l: ^Race2D_Lap, pos: [2]f32, time: f32, laps: int) -> bool {
    pp := track2d_project(t, pos, l.hint)
    l.hint = pp.index
    ds := pp.s - l.last_s
    if ds < -t.length / 2 { ds += t.length }
    if ds > t.length / 2 { ds -= t.length }
    l.last_s = pp.s
    l.progress += ds
    if l.finished { return false }
    done := int(math.floor(l.progress / t.length))
    if done > l.lap {
        l.lap = done
        l.last_lap = time - l.lap_start
        if l.best_lap == 0 || l.last_lap < l.best_lap { l.best_lap = l.last_lap }
        l.lap_start = time
        if l.lap >= laps { l.finished = true; l.finish_t = time }
        return true
    }
    return false
}

// Race order: finishers by time, then the rest by progress. `out` gets indices.
race2d_order :: proc(laps: []Race2D_Lap, out: []int) {
    for i in 0 ..< len(out) { out[i] = i }
    less :: proc(a, b: Race2D_Lap) -> bool {
        if a.finished != b.finished { return a.finished }
        if a.finished { return a.finish_t < b.finish_t }
        return a.progress > b.progress
    }
    // insertion sort: a handful of cars
    for i in 1 ..< len(out) {
        k := out[i]
        j := i - 1
        for j >= 0 && less(laps[k], laps[out[j]]) { out[j + 1] = out[j]; j -= 1 }
        out[j + 1] = k
    }
}

// ---------------------------------------------------------------------------
// AI driver
// ---------------------------------------------------------------------------

Race2D_Driver :: struct {
    skill: f32, // fraction of the corner speeds it dares (0.8..1)
    lane:  f32, // preferred offset from the centre line
    look:  f32, // base look-ahead distance
}

race2d_drive :: proc(t: ^Track2D, v: ^Vehicle2D, p: ^Vehicle2D_Params, d: Race2D_Driver, hint: int) -> Vehicle2D_Input {
    pp := track2d_project(t, v.pos, hint)
    speed := vehicle2d_speed(v)
    look := d.look + max(speed, 0) * 0.3
    target, tan := track2d_sample(t, pp.s + look)
    target += [2]f32{-tan.y, tan.x} * d.lane
    to := target - v.pos
    ang := math.atan2(to.y, to.x) - v.heading
    for ang > math.PI { ang -= 2 * math.PI }
    for ang < -math.PI { ang += 2 * math.PI }
    ctl := Vehicle2D_Input{steer = math.clamp(ang / max(p.max_steer, 0.01) * 1.6, -1, 1)}
    // slowest corner within the distance it takes to brake from here
    reach := speed * speed / (2 * max(p.brake, 1)) + 20
    vt := f32(1e9)
    for k := f32(0); k <= reach; k += 12 {
        vt = min(vt, t.max_v[track2d_index(t, pp.s + k)])
    }
    vt *= d.skill
    if abs(pp.offset) > t.half_w { vt = min(vt, p.max_speed * 0.6) }
    if speed < vt - 4 { ctl.throttle = 1 } else if speed > vt + 6 { ctl.brake = math.clamp((speed - vt) / 40, 0.3, 1) }
    if speed < 20 && abs(ang) > 2 { ctl.throttle, ctl.brake = 0, 1 } // facing backwards: reverse round
    return ctl
}
