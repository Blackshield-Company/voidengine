package kart_racer

// Engines in 3D (engine audio_3d.odin on the audio stream): every car has a
// looping engine whose pitch follows its speed (revs) and whose level follows
// the throttle; the AI cars are placed in the world around the listener (the
// camera), so a car passing comes in from behind, pans across and drops in
// pitch as it pulls away (doppler from both velocities). The pause menu
// muffles them (an Audio_Stream snapshot). In a split-screen race the
// listener is player 1's camera.
//
// Hooks: car_audio_init once (with the audio device in the window; without,
// a virtual stream: the check and shots), car_audio_step once a frame.
// --audio-debug draws every engine's distance, level, pan, doppler ratio and
// filter (window and shots). The --seed check (car_audio_check) measures
// passes from car 1's seat.

import "core:fmt"
import ve "voidengine:core"

audio_debug := false

Car_Audio :: struct {
    ready:      bool,
    stream:     ve.Audio_Stream,
    world:      ve.Audio_World,
    engine_src: int,
    emit:       [CARS]int,
    paused:     bool,
    pitch_lo, pitch_hi: f32, // the player's engine pitch range seen
}

car_audio: Car_Audio

ENGINE_FALLOFF :: ve.Audio_Falloff3D{base = {min_distance = 5, max_distance = 140, rolloff = 0.7, pan_width = 0.9}, curve = .Inverse}
PLAYER_FALLOFF :: ve.Audio_Falloff3D{base = {min_distance = 20, max_distance = 200, rolloff = 1, pan_width = 0.3}, curve = .Inverse}

car_audio_init :: proc(ca: ^Car_Audio, audio: ^ve.AudioEngine) {
    ca^ = {pitch_lo = 99}
    ve.audio_stream_init(&ca.stream)
    if audio != nil { ve.audio_stream_attach(&ca.stream, audio) }
    ca.stream.max_voices = 16
    ca.engine_src = ve.audio_stream_add_source(&ca.stream, "kart_engine", ve.audio_engine_loop_samples(55, 1, context.temp_allocator))
    ve.audio_world_init(&ca.world, &ca.stream)
    ca.world.doppler_scale = 1.4 // karts are slow: a little more than physical, so a pass is heard
    for &e in ca.emit { e = -1 }
    ca.ready = true
}

car_audio_destroy :: proc(ca: ^Car_Audio) {
    if !ca.ready { return }
    ve.audio_stream_destroy(&ca.stream)
    ca.ready = false
}

car_velocity :: proc(c: ^Car) -> [3]f32 {
    return ve.r3d_vehicle_forward(&c.v) * c.v.vx + ve.r3d_vehicle_left(&c.v) * c.v.vy + {0, c.v.vz, 0}
}

// Engine revs as pitch: idle 0.55, up to ~1.6 at full speed, a little more
// under throttle.
engine_pitch :: proc(c: ^Car) -> f32 {
    if c.v.model == .Sim { // the sim car: the pitch is the engine's revs (idle ~0.5, the redline ~1.7)
        S := &c.v.sim
        return 0.4 + S.rpm / S.engine.redline_rpm * 1.3
    }
    speed := ve.r3d_vehicle_speed(&c.v)
    return 0.55 + min(speed / 32, 1) * 0.95 + max(c.v.throttle, 0) * 0.1
}

// One frame: listener at the camera (moving with velocity), every car's
// engine placed, pitched and levelled; paused muffles.
car_audio_step :: proc(ca: ^Car_Audio, r: ^Race, listener: ve.Audio_Listener, listener_vel: [3]f32, dt: f32, paused: bool, mixer: ^ve.Audio_Mixer) {
    if !ca.ready { return }
    ve.audio_stream_advance(&ca.stream, f64(dt)) // virtual streams only
    if mixer != nil { ve.audio_stream_sync_mixer(&ca.stream, mixer) }
    if paused != ca.paused {
        ve.audio_stream_snapshot(&ca.stream, paused ? ve.AUDIO_SNAPSHOT_PAUSED : ve.AUDIO_SNAPSHOT_DEFAULT, 0.25)
        ca.paused = paused
    }
    w := &ca.world
    ve.audio_world_listener(w, listener, listener_vel)
    for &c, i in r.cars {
        mine := i == r.player
        pos := c.v.pos + {0, 0.5, 0}
        vel := car_velocity(&c)
        if ca.emit[i] < 0 || !w.emitters[ca.emit[i]].active {
            ca.emit[i] = ve.audio_world_emit(w, ca.engine_src, pos, {
                bus = .Sfx, loop = true, gain = 0.01, priority = mine ? 10 : 5,
                falloff = mine ? PLAYER_FALLOFF : ENGINE_FALLOFF, send = 0.2,
            }, vel)
        }
        pitch := engine_pitch(&c)
        level := (mine ? 0.3 : 0.5) * (0.55 + 0.45 * max(c.v.throttle, 0))
        if c.finished > 0 && !mine { level *= 0.6 }
        ve.audio_world_move(w, ca.emit[i], pos, vel)
        ve.audio_world_set(w, ca.emit[i], level, pitch)
        if mine && !paused {
            ca.pitch_lo = min(ca.pitch_lo, pitch)
            ca.pitch_hi = max(ca.pitch_hi, pitch)
        }
    }
    ve.audio_world_update(w, dt)
}

car_audio_debug_draw :: proc(ca: ^Car_Audio, ui: ^ve.Ui, pos: [2]f32, scale: f32) {
    if !ca.ready { return }
    ve.audio_world_debug_draw(&ca.world, ui, pos, scale, CARS + 1)
}

// A listener where the chase camera sits (shots, before a camera exists).
chase_listener :: proc(c: ^Car) -> ve.Audio_Listener {
    fwd := ve.r3d_vehicle_forward(&c.v)
    return {position = c.v.pos - fwd * 8 + {0, 3.2, 0}, forward = fwd, up = {0, 1, 0}}
}

// The listener seated in a car (its driver's ears), for the check.
@(private = "file")
seat_listener :: proc(c: ^Car) -> ve.Audio_Listener {
    return {position = c.v.pos + {0, 0.9, 0}, forward = ve.r3d_vehicle_forward(&c.v), up = {0, 1, 0}}
}

// The 3D audio check: an AI race heard from car 1's seat on a virtual stream.
// Every other car that comes within 25 m and leaves again is a pass; its
// engine must be heard above its own pitch while closing and below while
// going away (doppler), the seat's own engine must rev across the speed
// range, the voice limit must hold, nothing may leave the limiter above its
// ceiling, and a rerun must measure the same.
Car_Audio_Result :: struct {
    passes:        int,
    max_ratio:     f32, // the highest doppler ratio heard (closing)
    min_ratio:     f32, // the lowest (going away)
    pitch_lo, pitch_hi: f32,
    peak:          f32,
    voices_max:    int,
    why:           string,
}

car_audio_measure :: proc(seed: u64) -> (res: Car_Audio_Result) {
    r := new(Race)
    defer { race_destroy(r); free(r) }
    race_make(r, seed, 2, -1)
    ca: Car_Audio
    car_audio_init(&ca, nil)
    defer car_audio_destroy(&ca)
    me := 0
    near: [CARS]bool
    hi, lo: [CARS]f32
    res.min_ratio = 9
    res.pitch_lo = 99
    frames := 0
    for r.t < 75 {
        for _ in 0 ..< HZ / 60 { step(r) }
        frames += 1
        c := &r.cars[me]
        car_audio_step(&ca, r, seat_listener(c), car_velocity(c), 1.0 / 60, false, nil)
        res.pitch_lo = min(res.pitch_lo, engine_pitch(c))
        res.pitch_hi = max(res.pitch_hi, engine_pitch(c))
        res.voices_max = max(res.voices_max, ve.audio_stream_voices_playing(&ca.stream))
        for i in 0 ..< CARS {
            if i == me || ca.emit[i] < 0 { continue }
            e := &ca.world.emitters[ca.emit[i]]
            if e.distance < 25 {
                if !near[i] { near[i], hi[i], lo[i] = true, 1, 1 }
                hi[i] = max(hi[i], e.ratio)
                lo[i] = min(lo[i], e.ratio)
            } else if near[i] {
                near[i] = false
                if hi[i] > 1.01 && lo[i] < 0.99 {
                    res.passes += 1
                    res.max_ratio = max(res.max_ratio, hi[i])
                    res.min_ratio = min(res.min_ratio, lo[i])
                }
            }
        }
    }
    res.peak = ca.stream.peak
    switch {
    case res.passes == 0: res.why = "no car passed with a doppler shift both ways"
    case res.pitch_hi - res.pitch_lo < 0.6: res.why = "the engine did not rev across its range"
    case res.voices_max > ca.stream.max_voices: res.why = "more voices than the limit"
    case res.peak > ve.AUDIO_LIMIT_CEILING + 1e-4: res.why = "a sample above the limiter's ceiling"
    }
    return
}

car_audio_check_line :: proc(seed: u64) -> bool {
    a := car_audio_measure(seed)
    b := car_audio_measure(seed)
    why := a.why
    if why == "" && a != b { why = "rerun differs" }
    // the physical ratio for the fastest pass, for reference: (c) / (c - v) with the scale
    fmt.printfln("AUDIO3D seed=%d passes=%d doppler_closing=%.4f doppler_leaving=%.4f engine_pitch=%.2f..%.2f peak=%.3f voices_max=%d %s%s",
        seed, a.passes, a.max_ratio, a.min_ratio, a.pitch_lo, a.pitch_hi, a.peak, a.voices_max, why == "" ? "OK" : "FAIL ", why)
    return why == ""
}
