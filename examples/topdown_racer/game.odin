package topdown_racer

// The race: the track, four cars, surfaces, the barrier, laps, invariants,
// save / load and the state hash. No SDL here.

import "core:math"
import ve "voidengine:core"

CARS :: 4
HZ :: 120
DT :: f32(1) / HZ
LAPS :: 3
HALF_W :: f32(30)
BARRIER :: f32(34) // beyond the edge, sand then a barrier
CAR_R :: f32(8)
WORLD_W, WORLD_H :: 1400, 960
TIME_LIMIT :: f32(200)

// Clockwise on screen: the bottom straight runs left, then up the west side,
// a hairpin at the top, a chicane in the middle and a long sweeper east.
TRACK_CTRL := [][2]f32{
    {760, 830}, {470, 840}, {230, 790}, {140, 600}, {170, 380}, {290, 200}, {480, 140}, {640, 210},
    {660, 380}, {790, 480}, {940, 420}, {1000, 250}, {1150, 150}, {1290, 250}, {1300, 470}, {1210, 660}, {1020, 790},
}

SAND :: ve.Surface2D{grip = 0.55, drag = 4}

Car :: struct {
    v:      ve.Vehicle2D,
    lap:    ve.Race2D_Lap,
    driver: ve.Race2D_Driver,
    off:    bool, // on the sand this step
    hint:   int,
}

Sim :: struct {
    seed:    u64,
    track:   ve.Track2D,
    params:  ve.Vehicle2D_Params,
    cars:    [CARS]Car,
    time:    f32,
    ticks:   int,
    bumps:   int,
    walls:   int,
    max_jump: f32, // largest progress change in one step (teleport check)
    touching: u32, // pair bits in contact last step (bumps counts new contacts)
}

sim_init :: proc(s: ^Sim, seed: u64) {
    s^ = {}
    s.seed = seed
    s.params = ve.VEHICLE2D_DEFAULT
    s.track = ve.track2d_make(TRACK_CTRL, HALF_W)
    ve.track2d_speed_limits(&s.track, s.params.grip * 0.92, s.params.max_speed, s.params.brake * 0.8)
    rng := ve.rng_make(seed)
    order := [CARS]int{0, 1, 2, 3}
    for i := CARS - 1; i > 0; i -= 1 { j := ve.rng_range_i(&rng, 0, i); order[i], order[j] = order[j], order[i] }
    for i in 0 ..< CARS {
        slot := order[i]
        back := 26 + f32(slot / 2) * 30 + f32(slot % 2) * 14
        pos, tan := ve.track2d_sample(&s.track, s.track.length - back)
        side := f32(slot % 2 == 0 ? -11 : 11)
        c := &s.cars[i]
        c.v.pos = pos + [2]f32{-tan.y, tan.x} * side
        c.v.heading = math.atan2(tan.y, tan.x)
        c.driver = {skill = 0.9 + ve.rng_range_f(&rng, 0, 0.08), lane = ve.rng_range_f(&rng, -8, 8), look = 24 + ve.rng_range_f(&rng, 0, 8)}
        ve.race2d_lap_start(&s.track, &c.lap, c.v.pos)
        c.hint = c.lap.hint
    }
}

sim_destroy :: proc(s: ^Sim) { ve.track2d_destroy(&s.track) }

finished :: proc(s: ^Sim) -> bool {
    for &c in s.cars { if !c.lap.finished { return false } }
    return true
}

// One fixed step. `player` drives car 0 when not nil; everyone else (and car
// 0 when nil) is on the AI. Finished cars coast to a stop.
sim_step :: proc(s: ^Sim, player: ^ve.Vehicle2D_Input) {
    t := &s.track
    for &c, i in s.cars {
        ctl: ve.Vehicle2D_Input
        if c.lap.finished { ctl.brake = 0.4 } else if i == 0 && player != nil { ctl = player^ } else { ctl = ve.race2d_drive(t, &c.v, &s.params, passing_lane(s, i), c.hint) }
        pp := ve.track2d_project(t, c.v.pos, c.hint)
        c.off = abs(pp.offset) > HALF_W
        ve.vehicle2d_step(&c.v, &s.params, ctl, c.off ? SAND : ve.SURFACE_TARMAC, DT)
        // the barrier: back inside, outward speed gone
        pp = ve.track2d_project(t, c.v.pos, pp.index)
        c.hint = pp.index
        lim := HALF_W + BARRIER
        if abs(pp.offset) > lim {
            n := [2]f32{-pp.tangent.y, pp.tangent.x} * math.sign(pp.offset)
            c.v.pos -= n * (abs(pp.offset) - lim)
            out := c.v.vel.x * n.x + c.v.vel.y * n.y
            if out > 0 { c.v.vel -= n * out * 1.3 }
            s.walls += 1
        }
    }
    bit := u32(1)
    touching := u32(0)
    for i in 0 ..< CARS {
        for j in i + 1 ..< CARS {
            if ve.vehicle2d_bump(&s.cars[i].v, &s.cars[j].v, CAR_R) { touching |= bit; if s.touching & bit == 0 { s.bumps += 1 } }
            bit <<= 1
        }
    }
    s.touching = touching
    s.time += DT
    s.ticks += 1
    for &c in s.cars {
        before := c.lap.progress
        ve.race2d_update(t, &c.lap, c.v.pos, s.time, LAPS)
        s.max_jump = max(s.max_jump, abs(c.lap.progress - before))
    }
}

// A car close behind another in its lane moves over to pass on the side
// with more room.
passing_lane :: proc(s: ^Sim, i: int) -> ve.Race2D_Driver {
    d := s.cars[i].driver
    me := &s.cars[i]
    mine := ve.track2d_project(&s.track, me.v.pos, me.hint).offset
    for &o, j in s.cars {
        if j == i { continue }
        gap := o.lap.progress - me.lap.progress
        if gap <= 0 || gap > 46 { continue }
        theirs := ve.track2d_project(&s.track, o.v.pos, o.hint).offset
        if abs(theirs - mine) > 16 { continue }
        d.lane = theirs > 0 ? theirs - 20 : theirs + 20
        d.lane = math.clamp(d.lane, -HALF_W + 8, HALF_W - 8)
        if ve.vehicle2d_speed(&o.v) < ve.vehicle2d_speed(&me.v) - 25 { d.skill = min(d.skill, 0.88) } // no rear-ending
    }
    return d
}

sim_check :: proc(s: ^Sim) -> (bool, string) {
    for &c in s.cars {
        if c.v.pos.x < 0 || c.v.pos.y < 0 || c.v.pos.x > WORLD_W || c.v.pos.y > WORLD_H { return false, "car left the world" }
        pp := ve.track2d_project(&s.track, c.v.pos, c.hint)
        if abs(pp.offset) > HALF_W + BARRIER + 1 { return false, "car through the barrier" }
        if math.is_nan(c.v.pos.x) || math.is_nan(c.v.heading) { return false, "nan" }
    }
    if s.max_jump > s.params.max_speed * DT * 3 + 1 { return false, "progress jumped (a shortcut or a lost projection)" }
    return true, ""
}

save_vehicle :: proc(w: ^ve.Ser_Writer, v: ^ve.Vehicle2D) {
    for f in ([?]f32{v.pos.x, v.pos.y, v.heading, v.vel.x, v.vel.y, v.steer, v.yaw_rate, v.slip}) { ve.ser_write_f32(w, f) }
    ve.ser_write_bool(w, v.sliding)
}

sim_save :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    ve.ser_write_f32(w, s.time)
    ve.ser_write_i32(w, i32(s.ticks)); ve.ser_write_i32(w, i32(s.bumps)); ve.ser_write_i32(w, i32(s.walls))
    ve.ser_write_f32(w, s.max_jump)
    ve.ser_write_u32(w, s.touching)
    for &c in s.cars {
        save_vehicle(w, &c.v)
        l := &c.lap
        for f in ([?]f32{l.progress, l.last_s, l.lap_start, l.last_lap, l.best_lap, l.finish_t, c.driver.skill, c.driver.lane, c.driver.look}) { ve.ser_write_f32(w, f) }
        ve.ser_write_i32(w, i32(l.hint)); ve.ser_write_i32(w, i32(l.lap)); ve.ser_write_bool(w, l.finished)
        ve.ser_write_bool(w, c.off); ve.ser_write_i32(w, i32(c.hint))
    }
}

sim_load :: proc(s: ^Sim, data: []u8) -> bool {
    r := ve.ser_reader(data)
    s.time = ve.ser_read_f32(&r)
    s.ticks = int(ve.ser_read_i32(&r)); s.bumps = int(ve.ser_read_i32(&r)); s.walls = int(ve.ser_read_i32(&r))
    s.max_jump = ve.ser_read_f32(&r)
    s.touching = ve.ser_read_u32(&r)
    for &c in s.cars {
        f: [8]f32
        for &x in f { x = ve.ser_read_f32(&r) }
        c.v = {pos = {f[0], f[1]}, heading = f[2], vel = {f[3], f[4]}, steer = f[5], yaw_rate = f[6], slip = f[7]}
        c.v.sliding = ve.ser_read_bool(&r)
        g: [9]f32
        for &x in g { x = ve.ser_read_f32(&r) }
        l := &c.lap
        l.progress, l.last_s, l.lap_start, l.last_lap, l.best_lap, l.finish_t = g[0], g[1], g[2], g[3], g[4], g[5]
        c.driver = {skill = g[6], lane = g[7], look = g[8]}
        l.hint = int(ve.ser_read_i32(&r)); l.lap = int(ve.ser_read_i32(&r)); l.finished = ve.ser_read_bool(&r)
        c.off = ve.ser_read_bool(&r); c.hint = int(ve.ser_read_i32(&r))
    }
    return !r.err && r.pos == len(r.data)
}

sim_hash :: proc(s: ^Sim) -> u64 {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_save(s, &w)
    return ve.ser_hash(w.buf[:])
}
