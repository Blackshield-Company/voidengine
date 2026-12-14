package fps_arena

// The arena in 3D sound (engine audio_3d.odin on the audio stream): the bots'
// gunfire is placed where each bot stands, heard from the player's eyes, and
// muffled when cover stands between (occlusion: a ray through the arena's
// collision world, -12 dB and a low-pass behind a wall); a generator hums in
// the middle of the arena so the walls can be heard as you move. The arena is
// a hall (a long reverb); the four corner spawns are small rooms (short).
// The pause menu muffles it all (an Audio_Stream snapshot).
//
// Hooks: arena_audio_init once (with the audio device in a window; without, a
// virtual stream: the check), arena_audio_step once a frame. The --seed check
// (arena_audio_check_line) measures the occlusion in dB at matched distances,
// the zones and their decay times, and the bots' shots heard through cover.

import "core:fmt"
import "core:math"
import ve "voidengine:core"

SHOT_VARIANTS :: 3
CORNER :: f32(8) // the corner rooms, m from each corner
HUM_POS :: [3]f32{f32(SIZE) / 2, 0.5, f32(SIZE) / 2} // a generator on the floor in the middle

Arena_Audio :: struct {
    ready:    bool,
    stream:   ve.Audio_Stream,
    world:    ve.Audio_World,
    shot_src: [SHOT_VARIANTS]int,
    hum_src:  int,
    hum:      int, // the generator's emitter
    arena:    ^Arena,
    shots_seen: [FIGHTERS]int,
    paused:   bool,
    // counted for the check
    shots, occluded: int,
}

arena_audio: Arena_Audio

SHOT_FALLOFF :: ve.Audio_Falloff3D{base = {min_distance = 3, max_distance = 60, rolloff = 0.8, pan_width = 0.9}, curve = .Inverse}
HUM_FALLOFF :: ve.Audio_Falloff3D{base = {min_distance = 2, max_distance = 30, rolloff = 1, pan_width = 0.8}, curve = .Log}

// The occlusion hook: a ray from the listener to the source through the
// arena's walls and crates; blocked short of the source = behind cover.
arena_occlusion :: proc(user: rawptr, from, to: [3]f32) -> f32 {
    a := (^Arena)(user)
    d := to - from
    dist := math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z)
    if dist < 0.5 { return 0 }
    t, _, hit := ve.r3d_raycast(&a.world, from, d / dist, dist, MASK)
    if !hit || t > dist - 0.4 { return 0 }
    return 0.85
}

arena_audio_init :: proc(aa: ^Arena_Audio, a: ^Arena, audio: ^ve.AudioEngine) {
    aa^ = {arena = a, hum = -1}
    ve.audio_stream_init(&aa.stream)
    if audio != nil { ve.audio_stream_attach(&aa.stream, audio) }
    aa.stream.max_voices = 20
    for i in 0 ..< SHOT_VARIANTS {
        pcm := ve.audio_sfx_samples(.Shot, u32(i + 1) * 7919, context.temp_allocator)
        aa.shot_src[i] = ve.audio_stream_add_source(&aa.stream, fmt.tprintf("arena_shot_%d", i), pcm)
    }
    aa.hum_src = ve.audio_stream_add_source(&aa.stream, "arena_hum", ve.audio_tone_loop_samples(110, 1, 0.5, context.temp_allocator))
    w := &aa.world
    ve.audio_world_init(w, &aa.stream)
    w.occlusion, w.occlusion_user = arena_occlusion, a
    S :: f32(SIZE)
    ve.audio_world_zone(w, {0, -1, 0}, {S, 6, S}, .Hall, 0.4)
    for q in 0 ..< 4 { // the corner rooms (added last: they win inside the hall)
        x0 := q % 2 == 0 ? 0 : S - CORNER
        z0 := q < 2 ? 0 : S - CORNER
        ve.audio_world_zone(w, {x0, -1, z0}, {x0 + CORNER, 6, z0 + CORNER}, .Room, 0.25)
    }
    for &b, i in a.bots { aa.shots_seen[i] = b.shots }
    aa.ready = true
}

arena_audio_destroy :: proc(aa: ^Arena_Audio) {
    if !aa.ready { return }
    ve.audio_stream_destroy(&aa.stream)
    aa.ready = false
}

arena_listener :: proc(b: ^Fighter) -> ve.Audio_Listener {
    return {position = eye_of(b), forward = aim_of(b), up = {0, 1, 0}}
}

// One frame: the listener at the player's eyes; a 3D shot for every bot
// that fired since the last frame; the hum; paused muffles.
arena_audio_step :: proc(aa: ^Arena_Audio, listener: ve.Audio_Listener, dt: f32, paused: bool, mixer: ^ve.Audio_Mixer) {
    if !aa.ready { return }
    a := aa.arena
    ve.audio_stream_advance(&aa.stream, f64(dt)) // virtual streams only
    if mixer != nil { ve.audio_stream_sync_mixer(&aa.stream, mixer) }
    if paused != aa.paused {
        ve.audio_stream_snapshot(&aa.stream, paused ? ve.AUDIO_SNAPSHOT_PAUSED : ve.AUDIO_SNAPSHOT_DEFAULT, 0.25)
        aa.paused = paused
    }
    w := &aa.world
    ve.audio_world_listener(w, listener)
    if aa.hum < 0 || !w.emitters[aa.hum].active {
        aa.hum = ve.audio_world_emit(w, aa.hum_src, HUM_POS, {bus = .Ambience, loop = true, gain = 0.35, priority = 20, falloff = HUM_FALLOFF, occludes = true})
    }
    first := a.human ? 1 : 0 // the player's own gun stays in the head (game_sfx)
    for i in first ..< FIGHTERS {
        b := &a.bots[i]
        if b.shots > aa.shots_seen[i] {
            pos := eye_of(b)
            e := ve.audio_world_emit(w, aa.shot_src[(b.shots + i) % SHOT_VARIANTS], pos, {bus = .Sfx, gain = 0.7, priority = 8, falloff = SHOT_FALLOFF, occludes = true, send = 1})
            aa.shots += 1
            if e >= 0 && w.emitters[e].occlusion > 0.5 { aa.occluded += 1 }
        }
        aa.shots_seen[i] = b.shots
    }
    ve.audio_world_update(w, dt)
}

arena_audio_debug_draw :: proc(aa: ^Arena_Audio, ui: ^ve.Ui, pos: [2]f32, scale: f32) {
    if !aa.ready { return }
    ve.audio_world_debug_draw(&aa.world, ui, pos, scale, 8)
}

// RMS of the left channel for `frames` (rendered from the stream).
@(private = "file")
rms :: proc(st: ^ve.Audio_Stream, frames: int) -> f32 {
    buf := make([]f32, frames * 2, context.temp_allocator)
    ve.audio_stream_render(st, buf, frames)
    sum: f64
    for i in 0 ..< frames { sum += f64(buf[i * 2]) * f64(buf[i * 2]) }
    return f32(math.sqrt(sum / f64(frames)))
}

Arena_Audio_Result :: struct {
    occl_db:       f32, // the hum heard from behind cover vs in the open, at matched distance (curve removed)
    clear_d, block_d: f32,
    hall, room:    bool, // the zones switched as the listener walked in
    rt60_hall, rt60_room: f32,
    shots, occluded: int,
    peak:          f32,
    why:           string,
}

arena_audio_measure :: proc(seed: u64) -> (res: Arena_Audio_Result) {
    a := new(Arena)
    defer { arena_destroy(a); free(a) }
    arena_make(a, seed)
    aa: Arena_Audio
    arena_audio_init(&aa, a, nil)
    defer arena_audio_destroy(&aa)
    w := &aa.world
    // across the tallest piece of cover: the hum on the floor on one side,
    // the listener on the other; and a clear spot at the same distance
    best := -1
    for i in 5 ..< len(a.boxes) { // past the floor and the four outer walls
        bx := a.boxes[i]
        if best < 0 || bx.hi.y > a.boxes[best].hi.y { best = i }
    }
    if best < 0 { res.why = "no cover in the arena"; return }
    bx := a.boxes[best]
    mid := (bx.lo + bx.hi) / 2
    half := (bx.hi - bx.lo) / 2
    axis := half.x < half.z ? 0 : 2 // across the thin side
    src, block_p, clear_p: [3]f32
    found := false
    search: for off in ([]f32{1.5, 3, 5}) {
        for side in ([]f32{-1, 1}) {
            src = {mid.x, 0.5, mid.z}
            block_p = {mid.x, EYE, mid.z}
            src[axis] += side * (half[axis] + off)
            block_p[axis] -= side * (half[axis] + off)
            if arena_occlusion(a, block_p, src) < 0.5 { continue }
            dv := block_p - src
            res.block_d = math.sqrt(dv.x * dv.x + dv.y * dv.y + dv.z * dv.z)
            flat := math.sqrt(max(res.block_d * res.block_d - (EYE - 0.5) * (EYE - 0.5), 0))
            for k in 0 ..< 64 { // around the source at the same distance: the first clear spot in the arena
                ang := f32(k) * (2 * math.PI / 64)
                p := [3]f32{src.x + flat * math.cos(ang), EYE, src.z + flat * math.sin(ang)}
                if p.x < 1 || p.z < 1 || p.x > f32(SIZE) - 1 || p.z > f32(SIZE) - 1 { continue }
                if ve.nav_cost(&a.nav, {int(p.x), int(p.z)}) == ve.NAV_BLOCKED { continue }
                if arena_occlusion(a, p, src) == 0 { clear_p, found = p, true; break search }
            }
        }
    }
    if !found { res.why = "no matched covered and clear spots"; return }
    res.clear_d = res.block_d
    probe := ve.audio_world_emit(w, aa.hum_src, src, {bus = .Ambience, loop = true, gain = 0.35, priority = 20, falloff = HUM_FALLOFF, occludes = true})
    hear :: proc(aa: ^Arena_Audio, p, src: [3]f32) -> f32 {
        ve.audio_world_listener(&aa.world, {position = p, forward = src - p, up = {0, 1, 0}})
        for _ in 0 ..< 90 { // the occlusion settles
            ve.audio_stream_advance(&aa.stream, 1.0 / 60)
            ve.audio_world_update(&aa.world, 1.0 / 60)
        }
        return rms(&aa.stream, 22050)
    }
    lc := hear(&aa, clear_p, src)
    lb := hear(&aa, block_p, src)
    res.occl_db = 20 * math.log10(lb / lc)
    ve.audio_world_stop(w, probe, 0)
    centre := HUM_POS
    // the zones as the listener walks from the middle into a corner room
    ve.audio_world_listener(w, {position = centre, forward = {1, 0, 0}, up = {0, 1, 0}})
    ve.audio_world_update(w, 1.0 / 60)
    res.hall = w.zone >= 0 && w.zones[w.zone].preset == .Hall
    ve.audio_world_listener(w, {position = {2, EYE, 2}, forward = {1, 0, 0}, up = {0, 1, 0}})
    ve.audio_world_update(w, 1.0 / 60)
    res.room = w.zone >= 0 && w.zones[w.zone].preset == .Room
    res.rt60_hall = ve.audio_reverb_measure_rt60(.Hall)
    res.rt60_room = ve.audio_reverb_measure_rt60(.Room)
    // a bot match heard from bot 1's eyes: shots placed, some behind cover
    for a.t < 40 {
        step(a)
        arena_audio_step(&aa, arena_listener(&a.bots[0]), DT, false, nil)
        free_all(context.temp_allocator)
    }
    res.shots, res.occluded = aa.shots, aa.occluded
    res.peak = aa.stream.peak
    switch {
    case res.occl_db > -6: res.why = fmt.tprintf("cover lowered the hum only %.1f dB", res.occl_db)
    case !res.hall || !res.room: res.why = "the reverb zones did not follow the listener"
    case res.rt60_hall <= res.rt60_room: res.why = "the hall does not ring longer than a room"
    case res.shots == 0: res.why = "no bot shots heard"
    case res.occluded == 0: res.why = "no shot was ever behind cover"
    case res.peak > ve.AUDIO_LIMIT_CEILING + 1e-4: res.why = "a sample above the limiter's ceiling"
    }
    return
}

arena_audio_check_line :: proc(seed: u64) -> bool {
    a := arena_audio_measure(seed)
    b := arena_audio_measure(seed)
    why := a.why
    if why == "" && a != b { why = "rerun differs" }
    fmt.printfln("AUDIO3D seed=%d occlusion=%.1fdB (at %.1fm vs %.1fm) zones=hall:%v,room:%v rt60_hall=%.2fs rt60_room=%.2fs shots=%d behind_cover=%d peak=%.3f %s%s",
        seed, a.occl_db, a.block_d, a.clear_d, a.hall, a.room, a.rt60_hall, a.rt60_room, a.shots, a.occluded, a.peak, why == "" ? "OK" : "FAIL ", why)
    return why == ""
}
