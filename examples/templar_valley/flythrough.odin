package templar_valley

// Proof-scene flythrough (rendering roadmap Phase 9): the rider trots the
// spur road west from the meadows, turns north along the main road past the
// forest edge and on toward the village, with a slowly swinging follow
// camera. The sim steps at a fixed FLY_HZ, every FLY_STRIDE-th frame after a
// warm-up is saved as DIR/fly_NNNNN.ppm (wind and animation advance with the
// frame count, so a run is repeatable). Pick the look with --look
// (templar_dusk, templar_night, templar_rain, clear_day). --fly-chapel walks
// the chapel route instead: on foot from the yard through the door and down
// the nave to the altar step (chapel.odin), the camera boom shortening as the
// walker goes in.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import ve "../../src/core"

FLY_HZ :: f32(30)
FLY_STRIDE :: 2     // saved frames at 15 fps
FLY_WARMUP :: 45    // frames before the first save (TAA history, exposure)
FLY_SPEED :: f32(6) // m/s, a brisk trot
FLY_ROUTE := [?][2]f32{{240, -556}, {100, -562}, {-8, -540}, {10, -300}}
FLY_CHAPEL_SPEED :: f32(1.5) // m/s, walking
FLY_CHAPEL_ROUTE := [?][2]f32{{1.5, 16}, {0.4, 5}, {0, 0.4}, {0, -8}, {0, -15.5}} // chapel model space (x, z)

// The active route (world x, z) and pace; flythrough_chapel_route switches them.
fly_route: [][2]f32 = FLY_ROUTE[:]
fly_speed := FLY_SPEED

// Chapel route in world space (once the chapel is placed); false without it.
flythrough_chapel_route :: proc(g: ^Game) -> bool {
    c := &g.chapel
    if !c.on { return false }
    r := make([][2]f32, len(FLY_CHAPEL_ROUTE))
    for q, i in FLY_CHAPEL_ROUTE {
        w := ve.r3d_mat4_transform_point(c.mat, {q.x, 0, q.y})
        r[i] = {w.x, w.z}
    }
    fly_route = r
    fly_speed = FLY_CHAPEL_SPEED
    return true
}

flythrough_length :: proc() -> f32 {
    l := f32(0)
    for i in 1 ..< len(fly_route) { l += linalg.length(fly_route[i] - fly_route[i - 1]) }
    return l
}

// Position and heading `d` metres along the route; the heading eases across
// each corner (10 m either side) so the camera does not snap.
flythrough_at :: proc(d: f32) -> (pos: [2]f32, heading: f32) {
    seg_heading :: proc(i: int) -> f32 {
        v := fly_route[i + 1] - fly_route[i]
        return math.atan2(v.y, v.x)
    }
    acc := f32(0)
    n := len(fly_route) - 1
    for i in 0 ..< n {
        l := linalg.length(fly_route[i + 1] - fly_route[i])
        if d <= acc + l || i == n - 1 {
            u := clamp((d - acc) / l, 0, 1)
            pos = fly_route[i] + (fly_route[i + 1] - fly_route[i]) * u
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
    return fly_route[n], seg_heading(n - 1)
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
    d := max(t - f32(FLY_WARMUP) / FLY_HZ, 0) * fly_speed
    g.pos, g.heading = flythrough_at(d)
    if g.fly_chapel {
        g.mounted = false
        g.gait = 1
        g.follow = true
        step_sim(g, 1 / FLY_HZ)
        // boom 6 m in the yard, 2.2 m inside (chapel z: door at 0.9)
        q := chapel_local(&g.chapel, g.pos.x, g.pos.y)
        k := math.smoothstep(f32(-2), 5, q.y)
        ls := Look_Shot{mounted = false, yaw_deg = 12 * math.sin(t * 0.25), pitch_deg = math.lerp(f32(9), 13, k), zoom = math.lerp(f32(2.2), 6, k)}
        ls.yaw_deg += math.to_degrees(-g.heading) - 90 // behind the walker: boom along -heading
        follow_camera(g, &ls)
        return
    }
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
    return max(t - f32(FLY_WARMUP) / FLY_HZ, 0) * fly_speed < flythrough_length()
}
