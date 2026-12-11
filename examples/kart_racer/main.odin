package kart_racer

// Racing genre sample (GENRES.md G8): six AI cars race laps of a seeded closed
// track that crosses a hill, on the raycast vehicle (vehicle3d.odin: spring /
// damper suspension rays into the collision world, bicycle tyre model with grip
// saturation). Each driver steers by pure pursuit toward a look-ahead point on
// the centre line and brakes for the corners ahead from the grip limit
// (v = sqrt(mu g R)), scaled by a per-driver skill, and swing to the other
// side of a slower car in their lane to pass it. Cars bump each other
// (circle push in the ground plane). Laps are counted from progress along the
// centre line, so cutting a corner or driving backwards does not count.
// The race is run twice from the seed and must be hash-identical; every car
// must finish and stay on the track. The finish is rendered top-down headless.
//   kart_racer [--seed N] [--laps N] [--shot out.bmp]
// Prints one RACE summary line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import SDL "vendor:sdl2"
import ve "../../src/core"

N_PTS :: 480
HILL :: f32(3.5) // m
HALF_W :: f32(7) // track half width, m
CARS :: 6
HZ :: 120
DT :: f32(1) / HZ
GROUND :: f32(150)

Track :: struct {
    pts:    [N_PTS][2]f32, // centre line (x, z)
    s:      [N_PTS + 1]f32, // arc length at each point
    length: f32,
    max_v:  [N_PTS]f32, // grip-limited corner speed at each point
    hill:   [2]f32,
}

Car :: struct {
    v:         ve.R3D_Vehicle,
    skill:     f32,
    seg:       int, // nearest centre-line point
    laps:      int,
    lap_start: f32,
    best_lap:  f32,
    finished:  f32, // race time at the finish (0 = running)
    off_track: int, // ticks with the car centre off the tarmac
    max_air:   f32,
    lane:      f32, // lateral offset from the centre line it aims for (+ = left), m
}

Race :: struct {
    track: Track,
    world: ve.R3D_Collision_World,
    cars:  [CARS]Car,
    t:     f32,
    bumps: int,
    order: [CARS]int,
    overtakes: int, // rank changes between running cars
}

hill_h :: proc(t: ^Track, x, z: f32) -> f32 {
    d := linalg.length([2]f32{x, z} - t.hill)
    return HILL * math.exp(-(d * d) / (2 * 22 * 22))
}

track_make :: proc(t: ^Track, seed: u64) {
    rng := ve.rng_make(seed)
    a := ve.rng_range_f(&rng, 10, 18)
    b := ve.rng_range_f(&rng, 5, 10)
    pa := ve.rng_range_f(&rng, 0, math.TAU)
    pb := ve.rng_range_f(&rng, 0, math.TAU)
    for i in 0 ..< N_PTS {
        th := f32(i) / N_PTS * math.TAU
        r := 85 + a * math.sin(2 * th + pa) + b * math.cos(3 * th + pb)
        t.pts[i] = {math.cos(th) * r * 1.25, math.sin(th) * r * 0.8}
    }
    for i in 0 ..< N_PTS { t.s[i + 1] = t.s[i] + linalg.length(t.pts[(i + 1) % N_PTS] - t.pts[i]) }
    t.length = t.s[N_PTS]
    // radius of curvature from three points 8 apart, then speed limit
    for i in 0 ..< N_PTS {
        p0, p1, p2 := t.pts[(i - 8 + N_PTS) % N_PTS], t.pts[i], t.pts[(i + 8) % N_PTS]
        A, B, C := linalg.length(p1 - p0), linalg.length(p2 - p1), linalg.length(p2 - p0)
        cross := abs((p1.x - p0.x) * (p2.y - p0.y) - (p1.y - p0.y) * (p2.x - p0.x))
        R := cross > 1e-4 ? A * B * C / (2 * cross) : 1e4
        t.max_v[i] = min(math.sqrt(0.65 * 9.8 * R), 40) // under the tyre limit: pure pursuit lags and the car understeers
    }
    // the hill sits on the straightest stretch (a crest, not a banked corner), away from the start
    best := N_PTS / 3
    for i in N_PTS / 6 ..< N_PTS * 5 / 6 { if t.max_v[i] > t.max_v[best] { best = i } }
    t.hill = t.pts[best]
}

// Flat ground with the hill, as one triangle grid.
ground_build :: proc(r: ^Race) {
    tris: [dynamic]ve.R3D_Tri
    STEP :: f32(4)
    n := int(2 * GROUND / STEP)
    for j in 0 ..< n {
        for i in 0 ..< n {
            x0, z0 := -GROUND + f32(i) * STEP, -GROUND + f32(j) * STEP
            x1, z1 := x0 + STEP, z0 + STEP
            p := [4][3]f32{{x0, hill_h(&r.track, x0, z0), z0}, {x1, hill_h(&r.track, x1, z0), z0}, {x0, hill_h(&r.track, x0, z1), z1}, {x1, hill_h(&r.track, x1, z1), z1}}
            append(&tris, ve.r3d_tri_make(p[0], p[2], p[3], 1), ve.r3d_tri_make(p[0], p[3], p[1], 1))
        }
    }
    ve.r3d_world_add_mesh(&r.world, tris)
}

xz :: proc(p: [3]f32) -> [2]f32 { return {p.x, p.z} }

track_left :: proc(t: ^Track, i: int) -> [2]f32 {
    d := linalg.normalize(t.pts[(i + 1) % N_PTS] - t.pts[i])
    return {d.y, -d.x}
}

// Signed distance from the centre line at point i (+ = left).
lateral :: proc(t: ^Track, p: [2]f32, i: int) -> f32 { return linalg.dot(p - t.pts[i], track_left(t, i)) }

nearest_seg :: proc(t: ^Track, p: [2]f32, hint: int) -> int {
    best, bd := hint, max(f32)
    for k in -20 ..= 40 { // search ahead of the last known point (and a little behind)
        i := (hint + k + N_PTS) % N_PTS
        if d := linalg.length2(t.pts[i] - p); d < bd { bd = d; best = i }
    }
    return best
}

race_make :: proc(r: ^Race, seed: u64) {
    track_make(&r.track, seed)
    ground_build(r)
    rng := ve.rng_stream(seed, 7)
    t := &r.track
    for &c, i in r.cars {
        // two by two on the centre line behind the start
        row, col := i / 2, f32(i % 2) * 2 - 1
        k := N_PTS - 4 - row * 7
        gd := t.pts[(k + 1) % N_PTS] - t.pts[k]
        gf := linalg.normalize(gd)
        p := t.pts[k] + [2]f32{gf.y, -gf.x} * col * 2.5
        c.v = ve.r3d_vehicle_default({p.x, hill_h(t, p.x, p.y) + 0.7, p.y}, math.atan2(gd.x, gd.y))
        c.skill = 0.86 + 0.1 * ve.rng_f32(&rng)
        c.seg = nearest_seg(t, p, N_PTS - 10)
        c.laps = -1 // the grid is behind the line: crossing it starts lap 0
        r.order[i] = i
    }
}

drive :: proc(r: ^Race, c: ^Car) {
    t := &r.track
    p := xz(c.v.pos)
    speed := ve.r3d_vehicle_speed(&c.v)
    look := 4 + speed * 0.3
    // look-ahead point along the centre line
    k := c.seg
    acc: f32 = 0
    for acc < look { acc += linalg.length(t.pts[(k + 1) % N_PTS] - t.pts[k]); k = (k + 1) % N_PTS }
    // overtaking: a slower car in our lane within reach ahead -> take the other side
    lane_goal: f32 = 0
    for &o in r.cars {
        if &o == c { continue }
        ds := t.s[o.seg] - t.s[c.seg]
        if ds < -t.length / 2 { ds += t.length } else if ds > t.length / 2 { ds -= t.length }
        if ds <= 0 || ds > 14 { continue }
        their := lateral(t, xz(o.v.pos), o.seg)
        if abs(their - c.lane) < 2.6 { lane_goal = their >= 0 ? -3 : 3; break }
    }
    step_l := 1.5 * DT
    c.lane += min(max(lane_goal - c.lane, -step_l), step_l)
    target := t.pts[k] + track_left(t, k) * c.lane
    fwd := xz(ve.r3d_vehicle_forward(&c.v))
    to := target - p
    // pure pursuit: curvature 2 sin(alpha) / L, steer = atan(wheelbase * curvature)
    alpha := math.atan2(fwd.x * to.y - fwd.y * to.x, linalg.dot(fwd, to))
    L := linalg.length(to)
    wb := c.v.cg_front + c.v.cg_rear
    steer := math.atan(wb * 2 * math.sin(alpha) / max(L, 1))
    if abs(alpha) > math.PI / 2 { steer = math.copy_sign(f32(1), alpha) } // target behind (spun): full lock toward it
    c.v.steer = min(max(-steer / c.v.max_steer, -1), 1) // alpha < 0 = target on the left (x-z cross product); positive steer = left
    // the slowest corner speed within braking distance
    want := f32(40)
    d: f32 = 0
    j := c.seg
    for d < 60 {
        brake_room := math.sqrt(t.max_v[j] * t.max_v[j] + 2 * 7 * d)
        want = min(want, brake_room)
        d += linalg.length(t.pts[(j + 1) % N_PTS] - t.pts[j])
        j = (j + 1) % N_PTS
    }
    want *= c.finished > 0 ? 0.55 : c.skill
    // recovery: wide of the tarmac or pointing the wrong way -> slow down and steer back
    if linalg.length(t.pts[c.seg] - p) > HALF_W * 0.7 { want = min(want, 12) }
    if abs(alpha) > math.PI / 2 { want = min(want, 5) }
    if speed < want { c.v.throttle = min((want - speed) * 0.6 + 0.3, 1); c.v.brake = 0 } else { c.v.throttle = 0; c.v.brake = min((speed - want) * 0.3, 1) }
}

step :: proc(r: ^Race) {
    r.t += DT
    for &c in r.cars {
        drive(r, &c) // finished cars keep driving a slow cool-down lap instead of parking on the line
        ve.r3d_vehicle_step(&c.v, &r.world, DT)
        ground := hill_h(&r.track, c.v.pos.x, c.v.pos.z)
        c.max_air = max(c.max_air, c.v.pos.y - ground - c.v.rest_len - 0.2)
        prev := c.seg
        c.seg = nearest_seg(&r.track, xz(c.v.pos), c.seg)
        if linalg.length(r.track.pts[c.seg] - xz(c.v.pos)) > 3 * HALF_W { // lost: search the whole line
            for p, k in r.track.pts { if linalg.length2(p - xz(c.v.pos)) < linalg.length2(r.track.pts[c.seg] - xz(c.v.pos)) { c.seg = k } }
            if c.seg < N_PTS / 4 && prev > N_PTS * 3 / 4 || c.seg > N_PTS * 3 / 4 && prev < N_PTS / 4 { prev = c.seg } // no lap from a jump
        }
        if c.finished == 0 && linalg.length(r.track.pts[c.seg] - xz(c.v.pos)) > HALF_W { c.off_track += 1 }
        // crossing point 0 forward = a lap
        if prev > N_PTS * 3 / 4 && c.seg < N_PTS / 4 {
            c.laps += 1
            if c.laps > 0 {
                lap := r.t - c.lap_start
                c.best_lap = c.best_lap == 0 ? lap : min(c.best_lap, lap)
            }
            c.lap_start = r.t
        } else if prev < N_PTS / 4 && c.seg > N_PTS * 3 / 4 {
            c.laps -= 1 // backed over the line
        }
    }
    // bumps: circle push, equal share, scrub a little speed
    for i in 0 ..< CARS {
        for j in i + 1 ..< CARS {
            a, b := &r.cars[i].v, &r.cars[j].v
            d := xz(b.pos) - xz(a.pos)
            l := linalg.length(d)
            if l < 2.2 && l > 1e-4 {
                push := d / l * (2.2 - l) * 0.5
                a.pos.x -= push.x; a.pos.z -= push.y
                b.pos.x += push.x; b.pos.z += push.y
                a.vx *= 0.995; b.vx *= 0.995
                r.bumps += 1
            }
        }
    }
}

// f64: finished cars rank by time on a scale where f32 could not tell 0.2 s apart
progress :: proc(r: ^Race, i: int) -> f64 {
    c := &r.cars[i]
    if c.finished > 0 { return 1e9 - f64(c.finished) }
    return f64(c.laps) * f64(r.track.length) + f64(r.track.s[c.seg])
}

race_hash :: proc(r: ^Race) -> u64 {
    buf: [dynamic]u8
    defer delete(buf)
    for &c in r.cars { append(&buf, ..mem.ptr_to_bytes(&c.v.pos)); append(&buf, ..mem.ptr_to_bytes(&c.v.yaw)); append(&buf, ..mem.ptr_to_bytes(&c.finished)) }
    return ve.ser_hash(buf[:])
}

// Re-ranks the running field; every pair that swapped since the last check is an overtake.
count_overtakes :: proc(r: ^Race) {
    prev := r.order
    for i in 1 ..< CARS {
        for j := i; j > 0 && progress(r, r.order[j]) > progress(r, r.order[j - 1]); j -= 1 {
            r.order[j], r.order[j - 1] = r.order[j - 1], r.order[j]
        }
    }
    if r.t < 5 { return } // the start sorts itself out
    for a in 0 ..< CARS {
        for b in a + 1 ..< CARS {
            ca, cb := prev[a], prev[b] // ca was ahead of cb
            if r.cars[ca].finished > 0 || r.cars[cb].finished > 0 { continue }
            for k in 0 ..< CARS { if r.order[k] == cb { r.overtakes += 1; break } else if r.order[k] == ca { break } }
        }
    }
}

run :: proc(r: ^Race, laps: int) {
    for r.t < f32(laps) * 60 + 60 {
        step(r)
        all := true
        for &c in r.cars {
            if c.finished == 0 && c.laps >= laps { c.finished = r.t }
            if c.finished == 0 { all = false }
        }
        if all { break }
        if int(r.t * HZ) % (HZ / 2) == 0 { count_overtakes(r) }
    }
    ctx := r
    // insertion sort by progress (descending), stable and allocation-free
    for i in 1 ..< CARS {
        for j := i; j > 0 && progress(ctx, r.order[j]) > progress(ctx, r.order[j - 1]); j -= 1 {
            r.order[j], r.order[j - 1] = r.order[j - 1], r.order[j]
        }
    }
}

render :: proc(r: ^Race, rerun_ok: bool, path: string) -> bool {
    PANEL :: 300
    SW, SH :: 820 + PANEL, 560
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    SC :: f32(3.0)
    to_px :: proc(p: [2]f32) -> [2]f32 { return {410 + p.x * SC, 280 + p.y * SC} }
    // grass shaded by the hill
    for y: i32 = 0; y < SH; y += 4 {
        for x: i32 = 0; x < SW - PANEL; x += 4 {
            wx, wz := (f32(x) - 410) / SC, (f32(y) - 280) / SC
            h := hill_h(&r.track, wx, wz) / 3.5
            SDL.SetRenderDrawColor(ren, u8(40 + 40 * h), u8(78 + 50 * h), u8(40 + 20 * h), 255)
            rc := SDL.Rect{x, y, 4, 4}
            SDL.RenderFillRect(ren, &rc)
        }
    }
    // tarmac: discs along the centre line
    SDL.SetRenderDrawColor(ren, 70, 70, 76, 255)
    rad := i32(math.round(HALF_W * SC))
    for p in r.track.pts {
        q := to_px(p)
        for dy := -rad; dy <= rad; dy += 1 {
            dx := i32(math.sqrt(f32(rad * rad - dy * dy)))
            SDL.RenderDrawLine(ren, i32(q.x) - dx, i32(q.y) + dy, i32(q.x) + dx, i32(q.y) + dy)
        }
    }
    // start line
    t := &r.track
    fwd := linalg.normalize(t.pts[1] - t.pts[0])
    left := [2]f32{fwd.y, -fwd.x}
    a, b := to_px(t.pts[0] + left * HALF_W), to_px(t.pts[0] - left * HALF_W)
    SDL.SetRenderDrawColor(ren, 240, 240, 240, 255)
    SDL.RenderDrawLine(ren, i32(a.x), i32(a.y), i32(b.x), i32(b.y))
    colors := [CARS][3]u8{{230, 60, 50}, {60, 130, 240}, {250, 210, 60}, {80, 200, 90}, {220, 120, 230}, {240, 240, 240}}
    for &c, i in r.cars {
        f := xz(ve.r3d_vehicle_forward(&c.v))
        l := [2]f32{f.y, -f.x}
        p := xz(c.v.pos)
        corners := [5][2]f32{p + f * 2.2 + l, p + f * 2.2 - l, p - f * 2.2 - l, p - f * 2.2 + l, p + f * 2.2 + l}
        pts: [5]SDL.Point
        for q, k in corners { s := to_px(q); pts[k] = {i32(s.x), i32(s.y)} }
        col := colors[i]
        SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], 255)
        SDL.RenderDrawLines(ren, &pts[0], 5)
        n := to_px(p + f * 3.5); m := to_px(p)
        SDL.RenderDrawLine(ren, i32(m.x), i32(m.y), i32(n.x), i32(n.y))
    }
    ui: ve.Ui
    th := ve.UI_THEME_DEFAULT
    th.text_scale = 1.5
    ve.ui_init(&ui, th)
    defer ve.ui_destroy(&ui)
    ve.ui_begin(&ui, {}, f32(SW - PANEL + 8), 8, PANEL - 16)
    ve.ui_label(&ui, "VoidEngine kart racer")
    ve.ui_label(&ui, fmt.tprintf("track %.0f m   race %.1f s", r.track.length, r.t))
    ve.ui_label(&ui, "pos car   finish   best lap")
    for ci, pos in r.order {
        c := &r.cars[ci]
        ve.ui_rect(&ui, {f32(SW - PANEL + 14), ui.cursor.y + 3, 10, 10}, {colors[ci][0], colors[ci][1], colors[ci][2], 255})
        ui.cursor.x += 18
        ve.ui_label(&ui, fmt.tprintf("%d  #%d  %6.2f  %6.2f", pos + 1, ci + 1, c.finished, c.best_lap))
        ui.cursor.x -= 18
    }
    ve.ui_label(&ui, fmt.tprintf("bumps %d", r.bumps))
    ve.ui_label(&ui, fmt.tprintf("rerun identical: %v", rerun_ok))
    ve.ui_draw_sdl(ve.ui_end(&ui), ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

main :: proc() {
    seed: u64 = 4
    laps := 3
    shot := "kart_racer.bmp"
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v
        case args[i] == "--laps" && i + 1 < len(args): i += 1; v, _ := strconv.parse_int(args[i]); laps = max(v, 1)
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        }
    }
    hashes: [2]u64
    r := new(Race)
    defer free(r)
    for pass in 0 ..< 2 {
        if pass == 1 { ve.r3d_world_destroy(&r.world); r^ = {} }
        race_make(r, seed)
        run(r, laps)
        hashes[pass] = race_hash(r)
    }
    defer ve.r3d_world_destroy(&r.world)
    bad := 0
    if hashes[0] != hashes[1] { bad += 1; fmt.eprintln("rerun differs") }
    off, dnf := 0, 0
    best := f32(0)
    for &c in r.cars {
        off += c.off_track
        if c.finished == 0 { dnf += 1 }
        if c.best_lap > 0 && (best == 0 || c.best_lap < best) { best = c.best_lap }
    }
    if dnf > 0 { bad += 1; fmt.eprintfln("%d cars did not finish", dnf) }
    if off > 0 { bad += 1; fmt.eprintfln("%d ticks off the track", off) }
    if bad > 0 { for &c, i in r.cars { fmt.eprintfln("  car #%d laps %d off %d seg %d skill %.2f speed %.1f", i + 1, c.laps, c.off_track, c.seg, c.skill, ve.r3d_vehicle_speed(&c.v)) } }
    saved := render(r, hashes[0] == hashes[1], shot)
    w := &r.cars[r.order[0]]
    air := f32(0)
    for &c in r.cars { air = max(air, c.max_air) }
    fmt.printfln("RACE seed=%d laps=%d track=%.0fm winner=#%d time=%.2fs best_lap=%.2fs avg_speed=%.1fm/s gap_last=%.2fs overtakes=%d bumps=%d off_track_ticks=%d dnf=%d max_air=%.2fm hash=%x rerun_match=%v shot=%s%s",
        seed, laps, r.track.length, r.order[0] + 1, w.finished, best, r.track.length * f32(laps) / max(w.finished, 1), r.cars[r.order[CARS - 1]].finished - w.finished,
        r.overtakes, r.bumps, off, dnf, air, hashes[0], hashes[0] == hashes[1], shot, saved ? "" : " (not saved)")
    if bad > 0 { os.exit(1) }
}
