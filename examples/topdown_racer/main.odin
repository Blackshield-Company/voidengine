package topdown_racer

// Top-down racing starter (2D genre kit): four cars, three laps of a desert
// loop with a hairpin, a chicane and a long sweeper. Tarmac grips, sand
// slows and slides, a barrier keeps everyone near the road. The car slides
// when asked to turn harder than its tyres hold; the handbrake swings the tail.
// Engine systems: vehicle2d (bicycle car with a grip limit, surfaces, bumps,
// Catmull-Rom track with projection and corner speeds, laps and positions, AI
// driver), particles, post2d, ui.
//
//   topdown_racer                       drive car 1 in a window (arrows / WASD, Space handbrake; R restart; Esc pause)
//   topdown_racer --seed N              headless, every car on the AI: everyone finishes inside the time limit, no
//                                       car leaves the world or passes the barrier, lap progress never jumps (no
//                                       shortcuts), every lap is no faster than the track allows, a rerun is
//                                       hash-identical and a save taken mid-race replays to the same finish
//   topdown_racer --shot out.bmp [--at S]  render the race S seconds in (default 9), offscreen;
//                                          --menu title|pause|settings|controls overlays a menu
// Prints one RACE2D summary line; exit code 1 if an invariant broke.

import "core:fmt"
import "core:os"
import "core:strconv"
import ve "voidengine:core"

TITLE :: "Dust Loop"
VIEW_W, VIEW_H :: 480, 270

post_look := "clear_day"

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot := ""
    at := f32(9)
    shot_menu := -1
    headless := false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args): i += 1; v, _ := strconv.parse_f32(args[i]); at = v
        case args[i] == "--post" && i + 1 < len(args): i += 1; post_look = args[i]
        case args[i] == "--menu" && i + 1 < len(args):
            i += 1
            page, parsed := ve.game_menu_page_from_string(args[i])
            if !parsed { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case:
            fmt.eprintln("usage: topdown_racer [--seed N] [--shot FILE.bmp [--at SECONDS] [--menu title|pause|settings|controls]] [--post LOOK|off]")
            os.exit(2)
        }
    }
    ok := true
    if headless { ok = run_headless(seed) }
    if len(shot) > 0 { ok = render_shot(shot, at, seed, shot_menu) && ok }
    if !headless && len(shot) == 0 { run_window(seed) }
    os.exit(ok ? 0 : 1)
}

SAVE_AT :: 2400 // ticks (20 s)

run_headless :: proc(seed: u64) -> bool {
    run :: proc(seed: u64, save: ^[dynamic]u8) -> (s: Sim, why: string) {
        sim_init(&s, seed)
        for !finished(&s) {
            if s.time > TIME_LIMIT { return s, "race did not finish" }
            if save != nil && s.ticks == SAVE_AT {
                w: ve.Ser_Writer
                sim_save(&s, &w)
                append(save, ..w.buf[:])
                ve.ser_writer_destroy(&w)
            }
            sim_step(&s, nil)
            if ok, w := sim_check(&s); !ok { return s, w }
        }
        return s, ""
    }
    saved: [dynamic]u8
    defer delete(saved)
    a, why := run(seed, &saved)
    defer sim_destroy(&a)
    b, _ := run(seed, nil)
    defer sim_destroy(&b)
    ok := why == ""
    ha := sim_hash(&a)
    if ha != sim_hash(&b) { ok = false; if why == "" { why = "rerun differs" } }
    min_lap := a.track.length / a.params.max_speed
    for &c in a.cars { if c.lap.best_lap > 0 && c.lap.best_lap < min_lap { ok = false; if why == "" { why = "a lap faster than the track allows" } } }
    c: Sim
    sim_init(&c, seed)
    defer sim_destroy(&c)
    if len(saved) == 0 || !sim_load(&c, saved[:]) { ok = false; if why == "" { why = "save did not load" } } else {
        for !finished(&c) && c.time <= TIME_LIMIT { sim_step(&c, nil) }
        if sim_hash(&c) != ha { ok = false; if why == "" { why = "save/load replay differs" } }
    }
    order: [CARS]int
    laps: [CARS]ve.Race2D_Lap
    for car, i in a.cars { laps[i] = car.lap }
    ve.race2d_order(laps[:], order[:])
    best := f32(1e9)
    for &car in a.cars { best = min(best, car.lap.best_lap) }
    fmt.printfln("RACE2D seed=%d track=%.0f px laps=%d winner=car %d %.2fs last=%.2fs best_lap=%.2fs bumps=%d walls=%d hash=%16x %s%s",
        seed, a.track.length, LAPS, order[0] + 1, a.cars[order[0]].lap.finish_t, a.cars[order[CARS - 1]].lap.finish_t, best,
        a.bumps, a.walls, ha, ok ? "OK" : "FAIL ", why)
    return ok
}
