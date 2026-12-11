package templar_valley

// Proof-scene flythrough (rendering roadmap Phase 9): the rider trots the
// spur road west from the meadows, turns north along the main road past the
// forest edge and on toward the village, with a slowly swinging follow
// camera. The sim steps at a fixed FLY_HZ, every FLY_STRIDE-th frame after a
// warm-up is saved as DIR/fly_NNNNN.ppm (wind and animation advance with the
// frame count, so a run is repeatable). Pick the look with --look
// (templar_dusk, templar_night, templar_rain, clear_day).

import "core:fmt"
import "core:math"
import "core:math/linalg"

FLY_HZ :: f32(30)
FLY_STRIDE :: 2     // saved frames at 15 fps
FLY_WARMUP :: 45    // frames before the first save (TAA history, exposure)
FLY_SPEED :: f32(6) // m/s, a brisk trot
FLY_ROUTE := [?][2]f32{{240, -556}, {100, -562}, {-8, -540}, {10, -300}}

flythrough_length :: proc() -> f32 {
    l := f32(0)
    for i in 1 ..< len(FLY_ROUTE) { l += linalg.length(FLY_ROUTE[i] - FLY_ROUTE[i - 1]) }
    return l
}

// Position and heading `d` metres along the route; the heading eases across
// each corner (10 m either side) so the camera does not snap.
flythrough_at :: proc(d: f32) -> (pos: [2]f32, heading: f32) {
    seg_heading :: proc(i: int) -> f32 {
        v := FLY_ROUTE[i + 1] - FLY_ROUTE[i]
        return math.atan2(v.y, v.x)
    }
    acc := f32(0)
    n := len(FLY_ROUTE) - 1
    for i in 0 ..< n {
        l := linalg.length(FLY_ROUTE[i + 1] - FLY_ROUTE[i])
        if d <= acc + l || i == n - 1 {
            u := clamp((d - acc) / l, 0, 1)
            pos = FLY_ROUTE[i] + (FLY_ROUTE[i + 1] - FLY_ROUTE[i]) * u
            heading = seg_heading(i)
            BLEND :: f32(10)
            into := d - acc        // metres into this segment
            left := acc + l - d    // metres to its end
            if i > 0 && into < BLEND {
                heading = angle_lerp(seg_heading(i - 1), heading, 0.5 + 0.5 * into / BLEND)
            } else if i < n - 1 && left < BLEND {
                heading = angle_lerp(heading, seg_heading(i + 1), 0.5 - 0.5 * left / BLEND)
            }
            return
        }
        acc += l
    }
    return FLY_ROUTE[n], seg_heading(n - 1)
}

@(private="file")
angle_lerp :: proc(a, b, t: f32) -> f32 {
    d := b - a
    for d > math.PI { d -= 2 * math.PI }
    for d < -math.PI { d += 2 * math.PI }
    return a + d * t
}

flythrough_step :: proc(g: ^Game) {
    t := f32(g.frame) / FLY_HZ
    d := max(t - f32(FLY_WARMUP) / FLY_HZ, 0) * FLY_SPEED
    g.pos, g.heading = flythrough_at(d)
    g.mounted = true
    g.gait = 2
    g.follow = true
    step_sim(g, 1 / FLY_HZ)
    // a slow swing from behind-left to behind-right, a touch lower mid-route
    ls := Look_Shot{mounted = true, yaw_deg = 25 * math.sin(t * 0.21), pitch_deg = 11 + 4 * math.cos(t * 0.13), zoom = 9, ahead = 2}
    follow_camera(g, &ls)
}

// Save the frame if due; false once the route is done.
flythrough_save :: proc(g: ^Game) -> bool {
    f := g.frame - 1 // draw already advanced the counter
    if f >= FLY_WARMUP && (f - FLY_WARMUP) % FLY_STRIDE == 0 {
        save_ppm(g, fmt.tprintf("%s/fly_%05d.ppm", g.fly_dir, (f - FLY_WARMUP) / FLY_STRIDE))
    }
    t := f32(f) / FLY_HZ
    return max(t - f32(FLY_WARMUP) / FLY_HZ, 0) * FLY_SPEED < flythrough_length()
}
