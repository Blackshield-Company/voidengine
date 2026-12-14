package twinstick

// Twin-stick shooter starter (2D genre kit): move with one stick, aim and
// fire with the other (or the mouse), dash; four waves of chasers and
// shooters come through the arena's gates.
// Engine systems: projectile2d (bullet pool with sub-stepped wall hits, team
// hits with pierce, spread fire, aim from stick or mouse, lead aiming, wave
// spawner), topdown2d (movers, knockback, dash), collision2d, gameplay
// (health), light2d, post2d (neon bloom), particles (sparks), ui.
//
//   twinstick                         play in a window (WASD / left stick move, mouse or right stick aim,
//                                     left mouse / right trigger / right stick fire, Space dash, Esc pause)
//   twinstick --seed N [--steps N]    headless: the autopilot plays all waves; checks nobody is ever inside
//                                     a pillar, no bullet inside a wall, the player survives, every wave is
//                                     cleared and a rerun is hash-identical
//   twinstick --shot out.bmp [--at wave1|wave3] [--post LOOK|off] [--lights on|off]
// Prints one TWINSTICK summary line; exit code 1 if an invariant broke.

import "core:fmt"
import "core:os"
import "core:strconv"
import ve "voidengine:core"

TITLE :: "Neon Arena"
VIEW_W, VIEW_H :: 480, 272

post_look := "neon_night"
lights_on := true

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    steps := 60 * 180
    shot, at := "", "wave3"
    shot_menu := -1
    headless := false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--steps" && i + 1 < len(args): i += 1; steps, _ = strconv.parse_int(args[i]); headless = true
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args): i += 1; at = args[i]
        case args[i] == "--post" && i + 1 < len(args): i += 1; post_look = args[i]
        case args[i] == "--lights" && i + 1 < len(args): i += 1; lights_on = args[i] != "off"
        case args[i] == "--menu" && i + 1 < len(args):
            i += 1
            page, parsed := ve.game_menu_page_from_string(args[i])
            if !parsed { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case:
            fmt.eprintln("usage: twinstick [--seed N] [--steps N] [--shot FILE.bmp [--at wave1|wave3] [--menu title|pause|settings|controls]] [--post LOOK|off] [--lights on|off]")
            os.exit(2)
        }
    }
    ok := true
    if headless { ok = run_headless(seed, steps) }
    if len(shot) > 0 { ok = render_shot(shot, at, seed, shot_menu) && ok }
    if !headless && len(shot) == 0 { run_window(seed) }
    os.exit(ok ? 0 : 1)
}

run_headless :: proc(seed: u64, steps: int) -> bool {
    run :: proc(seed: u64, steps: int) -> (s: Sim, why: string) {
        sim_init(&s, seed)
        for _ in 0 ..< steps {
            sim_step(&s, autopilot(&s))
            if ok, w := sim_check(&s); !ok { return s, w }
            if s.done { break }
        }
        return s, ""
    }
    a, why := run(seed, steps)
    defer sim_destroy(&a)
    b, _ := run(seed, steps)
    defer sim_destroy(&b)
    ok := why == ""
    if ok && !a.done { ok, why = false, "waves not cleared" }
    if why == "waves not cleared" { for &e in a.enemies { if e.alive { fmt.eprintfln("left: kind=%d body=%v in=%v", e.kind, e.body, in_arena(e.body)) } }; fmt.eprintln("player", a.body) }
    ha := sim_hash(&a)
    if ha != sim_hash(&b) { ok = false; if why == "" { why = "rerun differs" } }
    fmt.printfln("TWINSTICK seed=%d steps=%d (%.1f s) waves=%d/%d kills=%d score=%d hp=%.0f/%.0f shots=%d wall_hits=%d dashes=%d hash=%16x %s%s",
        seed, a.steps, f32(a.steps) * STEP, a.waves.wave, len(WAVES), a.kills, a.score, a.hp.hp, a.hp.max_hp,
        a.shots.fired, a.shots.wall_hits, a.mover.dashes, ha, ok ? "OK" : "FAIL ", why)
    return ok
}
