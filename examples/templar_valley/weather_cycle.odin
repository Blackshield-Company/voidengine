package templar_valley

// ============================================================================
// weather_cycle — opt-in rain, wetting and dry-down demonstration.
//
// Rain runs for twelve seconds, then stops while standing water drains and the
// surface films dry. The capture mode visits fixed times with fixed 30 Hz
// steps. A small stone strip beside the dirt road uses the existing ground
// textures, making the pavement / earth responses visible without new assets.
// ============================================================================

import "core:fmt"
import "core:math"
import ve "../../src/core"

WEATHER_RAIN_SECONDS :: f32(12)
WEATHER_CYCLE_SECONDS :: f32(82)

Weather_Cycle_Shot :: struct {
    name:    string,
    seconds: f32,
    pitch:   f32,
    zoom:    f32,
}

WEATHER_CYCLE_SHOTS := [?]Weather_Cycle_Shot{
    {name = "rain-start", seconds = 1.5, pitch = 4, zoom = 4},
    {name = "wet-peak", seconds = 11.5, pitch = 4, zoom = 4},
    {name = "dirt-vs-pavement", seconds = 11.5, pitch = 58, zoom = 9},
    {name = "puddles-draining", seconds = 12.5, pitch = 4, zoom = 4},
    {name = "mid-dry-down", seconds = 24, pitch = 4, zoom = 4},
    {name = "dry", seconds = 82, pitch = 4, zoom = 4},
}

weather_cycle_rain :: proc "contextless" (seconds: f32) -> f32 {
    return seconds >= 0 && seconds < WEATHER_RAIN_SECONDS ? 1 : 0
}

// Paint a demo-only stone / dirt patch across the east spur's wet-stone view.
// Ordinary look shots and interactive play without the flag never call this.
weather_cycle_paint :: proc(g: ^Game) {
    x0 := clamp(int(math.floor(f32(140) + HALF_EXTENT)), 0, SPLAT_RES - 1)
    x1 := clamp(int(math.ceil(f32(160) + HALF_EXTENT)), 0, SPLAT_RES - 1)
    z0 := clamp(int(math.floor(f32(-568) + HALF_EXTENT)), 0, SPLAT_RES - 1)
    z1 := clamp(int(math.ceil(f32(-552) + HALF_EXTENT)), 0, SPLAT_RES - 1)
    for z in z0 ..= z1 {
        wz := f32(z) + 0.5 - HALF_EXTENT
        for x in x0 ..= x1 {
            o := (z * SPLAT_RES + x) * 4
            if wz < -560 {
                g.splat[o], g.splat[o + 1], g.splat[o + 2], g.splat[o + 3] = 0, 255, 0, 0 // stone
            } else {
                g.splat[o], g.splat[o + 1], g.splat[o + 2], g.splat[o + 3] = 0, 0, 0, 255 // dirt
            }
        }
    }
}

weather_cycle_start :: proc(g: ^Game) {
    g.wetness = ve.r3d_wetness_make()
    g.gter.layer_wetness = {.Default, .Pavement, .Dirt, .Dirt}
    weather_cycle_paint(g)
    g.precip = ve.env_precip_3d_make(0x57EA)
}

// One interactive frame: rain intensity is the game-owned input to the same
// deterministic simulation used by the tests. The engine's existing emitter
// supplies visible rain and stops as soon as the input reaches zero.
weather_cycle_update :: proc(g: ^Game, dt: f32) {
    if dt <= 0 { return }
    ve.r3d_wetness_step(&g.wetness, dt, weather_cycle_rain(g.weather_time))
    g.weather_time += dt
    if g.weather_time >= WEATHER_CYCLE_SECONDS { g.weather_time = math.mod(g.weather_time, WEATHER_CYCLE_SECONDS) }
    mix := ve.Weather_Mix{rain = weather_cycle_rain(g.weather_time), wind = 0.45, wind_dir = 0.6}
    ground := ve.r3d_hf_height(&g.hf, g.cam.position.x, g.cam.position.z)
    ve.env_precip_3d_update(&g.precip, mix, g.cam.position, ground, dt)
}

// Fixed-step advance to a capture time. Large waits therefore exercise the
// same path as interactive play without depending on wall-clock frame times.
weather_cycle_advance_to :: proc(g: ^Game, target: f32) {
    for g.weather_time < target {
        dt := min(f32(1) / 30, target - g.weather_time)
        ve.r3d_wetness_step(&g.wetness, dt, weather_cycle_rain(g.weather_time))
        g.weather_time += dt
    }
}

// Re-seed and prewarm each capture so rain particles are repeatable and a new
// camera pose never inherits drops from the previous shot's position.
weather_cycle_precip_reset :: proc(g: ^Game) {
    ve.env_precip_3d_destroy(&g.precip)
    g.precip = ve.env_precip_3d_make(0x57EA)
    mix := ve.Weather_Mix{rain = weather_cycle_rain(g.weather_time), wind = 0.45, wind_dir = 0.6}
    ground := ve.r3d_hf_height(&g.hf, g.cam.position.x, g.cam.position.z)
    for _ in 0 ..< 45 { ve.env_precip_3d_update(&g.precip, mix, g.cam.position, ground, 1.0 / 30) }
}

weather_cycle_shot :: proc(g: ^Game) {
    if g.next_shot >= len(WEATHER_CYCLE_SHOTS) { g.e.running = false; return }
    spec := WEATHER_CYCLE_SHOTS[g.next_shot]
    weather_cycle_advance_to(g, spec.seconds)

    g.pos = {150, -560}
    g.heading = 0
    g.mounted = false
    g.gait = 0
    g.follow = true
    ve.r3d_anim_player_destroy(&g.horse_player)
    ve.r3d_anim_player_destroy(&g.king_player)
    g.horse_player, g.king_player = {}, {}
    ve.r3d_anim_player_init(&g.horse_player, g.clip_horse_walk)
    ve.r3d_anim_player_init(&g.king_player, g.clip_king_idle)
    step_sim(g, 1)
    pose := Look_Shot{mounted = false, yaw_deg = 90, pitch_deg = spec.pitch, zoom = spec.zoom}
    follow_camera(g, &pose)
    update_grass(g, ground_pos(g, g.pos))
    weather_cycle_precip_reset(g)

    ve.gl3d_exposure_reset(g.r)
    draw_world_settled(g)
    path := fmt.tprintf("%s/%s.png", g.weather_shots_dir, spec.name)
    ok := save_png(g, path)
    d := g.wetness.surfaces[.Default]
    p := g.wetness.surfaces[.Pavement]
    e := g.wetness.surfaces[.Dirt]
    fmt.printfln("WEATHER %s seconds=%.1f rain=%.2f default=%.3f/%.3f pavement=%.3f/%.3f dirt=%.3f/%.3f particles=%d",
        spec.name, g.weather_time, weather_cycle_rain(g.weather_time), d.wetness, d.puddles, p.wetness, p.puddles, e.wetness, e.puddles, len(g.precip.rain.particles))
    g.frame += 1
    g.next_shot += 1
    if !ok { g.exit_code = 1; g.e.running = false; return }
    if g.next_shot >= len(WEATHER_CYCLE_SHOTS) { g.e.running = false }
}
