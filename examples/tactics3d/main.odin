package tactics3d

// "Ashfall Yard": a 3D squad tactics battle (cover shooter) on the engine's
// squad tactics layer. Four Wardens against four Reavers in a ruined yard:
// half cover (low walls, crates: breakable) and full cover (broken walls),
// flanks, two raised terraces, hit chance from aim, cover, range and height,
// two action points, overwatch and reaction fire, one grenade each that
// blows cover away (stray shots chip it too). Every hit is confirmed
// against the yard's geometry with a hitscan. Realistic look: PBR surfaces
// generated in code, cascaded shadows, sky, fog and grade (the engine looks).
//
//   tactics3d --seed N               headless: AI vs AI to the end, invariants,
//                                    rerun hash, mid-battle save / load replay
//   tactics3d --seed N --shot F.ppm  one frame offscreen (SDL_VIDEODRIVER=offscreen)
//             [--phase N] [--size WxH] [--look NAME] [--view overview|action]
//             [--menu title|pause|settings|controls]
//   tactics3d [--seed N]             play the Wardens in a window, title first; Esc menu
//
// Prints one TACTICS3D line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Ashfall Yard"
LOOK :: "neutral_day"
SAVE_AT :: 6 // phase of the headless save / load replay

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot, look, view := "", LOOK, "overview"
    phase := 5
    shot_menu := -1
    width, height := i32(1280), i32(720)
    headless := false
    args := os.args[1:]
    for i := 0; i < len(args); i += 1 {
        a := args[i]
        has := i + 1 < len(args)
        switch {
        case a == "--seed" && has: i += 1; seed = u64(num(args[i])); headless = true
        case a == "--shot" && has: i += 1; shot = args[i]
        case a == "--menu" && has:
            i += 1
            page, ok := ve.game_menu_page_from_string(args[i])
            if !ok { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case a == "--phase" && has: i += 1; phase = num(args[i])
        case a == "--look" && has: i += 1; look = args[i]
        case a == "--view" && has: i += 1; view = args[i]
        case a == "--play": headless = false
        case a == "--size" && has:
            i += 1
            if wh := strings.split(args[i], "x", context.temp_allocator); len(wh) == 2 {
                width, height = i32(num(wh[0])), i32(num(wh[1]))
            }
        case:
            fmt.eprintln("usage: tactics3d [--seed N] [--shot FILE.ppm [--phase N] [--size WxH] [--look NAME] [--view overview|action] [--menu title|pause|settings|controls]] [--play]")
            os.exit(2)
        }
    }
    if len(shot) > 0 || !headless {
        os.exit(run_window(width, height, seed, shot, phase, look, view, shot_menu) ? 0 : 1)
    }
    os.exit(headless_check(seed) ? 0 : 1)
}

// AI vs AI to the end twice (hash-identical), then again with a save at
// SAVE_AT loaded into a fresh battle that must finish the same way.
headless_check :: proc(seed: u64) -> bool {
    a, b, c: Sim
    sim_init(&a, seed); defer sim_destroy(&a)
    winner := sim_play(&a)
    sim_init(&b, seed); defer sim_destroy(&b)
    sim_play(&b)
    rerun := ve.squad_battle_hash(&a.b) == ve.squad_battle_hash(&b.b)
    // save mid-battle, load into a fresh sim, play out
    sim_init(&c, seed); defer sim_destroy(&c)
    sim_play(&c, SAVE_AT)
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_save(&c, &w)
    d: Sim
    sim_init(&d, seed); defer sim_destroy(&d)
    loaded := sim_load(&d, w.buf[:])
    sim_play(&d)
    replay := loaded && ve.squad_battle_hash(&d.b) == ve.squad_battle_hash(&a.b)
    survivors := 0
    for u in a.b.units { if u.alive { survivors += 1 } }
    ok := winner >= 0 && rerun && replay && len(a.bad) == 0 && len(d.bad) == 0 && a.b.turn.round <= 60
    fmt.printfln("TACTICS3D seed=%d winner=%s rounds=%d phases=%d shots=%d hits=%d crits=%d reactions=%d blasts=%d cover_hits=%d cover_broken=%d survivors=%d hash=%x rerun_match=%v save_replay=%v%s",
        seed, winner >= 0 ? TEAM_NAMES[winner] : "none", a.b.turn.round, a.phases, a.b.shots, a.b.hits, a.b.crits, a.b.reactions,
        a.b.blasts, a.b.cover_hits, a.broken, survivors, ve.squad_battle_hash(&a.b), rerun, replay, ok ? "" : " FAIL")
    for m in a.bad { fmt.eprintln("  invariant:", m) }
    for m in d.bad { fmt.eprintln("  invariant (after load):", m) }
    return ok
}

num :: proc(s: string) -> int { v, _ := strconv.parse_int(s); return v }
