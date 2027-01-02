package campaign3d

// "The Ember Company": a 3D mercenary campaign sample on the engine's
// campaign layer (campaign.odin) and squad tactics (squad_tactics.odin). A
// sellsword company walks a generated overworld of towns, camps and ruins:
// every day it eats, every week it pays wages (unpaid hands lose heart and
// desert), towns sell food and buy hides at prices that follow their stock,
// recruits wait in the taverns, and dangerous roads spring ambushes that are
// fought on the squad tactics layer by the company's own members (their hp,
// aim and losses carry back into the campaign). Realistic look: generated PBR
// ground, a low sun, cascaded shadows, sky, fog, grade.
//
//   campaign3d --seed N                headless autopilot for DAYS days,
//                                      invariants, rerun hash, save at day
//                                      SAVE_DAY / load / replay the commands
//   campaign3d --sweep FIRST LAST      the autopilot once over each seed
//                                      FIRST..LAST: fails when a company
//                                      loses hands to desertion (unpaid
//                                      wages, hunger) or falls apart before
//                                      DAYS
//   campaign3d --seed N --shot F.ppm   one frame offscreen (SDL_VIDEODRIVER=offscreen)
//              [--at map|town|battle] [--day N] [--size WxH] [--look NAME]
//              [--menu title|pause|settings|controls]
//   campaign3d [--seed N]              play in a window, title first; Esc menu
//
// Prints one CAMPAIGN3D line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "The Ember Company"
LOOK :: "clear_day"
SAVE_DAY :: 20

num :: proc(s: string) -> int {
    v, _ := strconv.parse_int(s)
    return v
}

// What was built in Studio's Level tab: the pieces and terrain of the scene the
// game was started with (docs/LEVEL-TOOLS.md). Empty without any.
studio_level: ve.Scene_Level

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot, look, at := "", LOOK, "map"
    day := 24
    shot_menu := -1
    width, height := i32(1280), i32(720)
    headless := false
    sweep := [2]int{-1, -1}
    args := os.args[1:]
    studio_level = ve.scene_level_load_args(os.args)
    for i := 0; i < len(args); i += 1 {
        a := args[i]
        has := i + 1 < len(args)
        switch {
        case a == "--seed" && has: i += 1; seed = u64(num(args[i])); headless = true
        case a == "--sweep" && i + 2 < len(args): sweep = {num(args[i + 1]), num(args[i + 2])}; i += 2
        case a == "--shot" && has: i += 1; shot = args[i]
        case ve.render_settings_flag(a) && has: i += 1 // --gi / --refl / --quality / --scene: render_settings_load_args
        case a == "--menu" && has:
            i += 1
            page, ok := ve.game_menu_page_from_string(args[i])
            if !ok { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case a == "--at" && has: i += 1; at = args[i]
        case a == "--day" && has: i += 1; day = num(args[i])
        case a == "--look" && has: i += 1; look = args[i]
        case a == "--play": headless = false
        case a == "--size" && has:
            i += 1
            if wh := strings.split(args[i], "x", context.temp_allocator); len(wh) == 2 {
                width, height = i32(num(wh[0])), i32(num(wh[1]))
            }
        case:
            fmt.eprintln("usage: campaign3d [--sweep FIRST LAST] [--seed N] [--shot FILE.ppm [--at map|town|battle] [--day N] [--size WxH] [--look NAME] [--menu title|pause|settings|controls]] [--play] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if sweep[0] >= 0 { os.exit(sweep_check(sweep[0], sweep[1]) ? 0 : 1) }
    if len(shot) > 0 || !headless { os.exit(run_window(width, height, seed, shot, at, day, look, shot_menu) ? 0 : 1) }
    os.exit(headless_check(seed) ? 0 : 1)
}

headless_check :: proc(seed: u64) -> bool {
    a, b, d: Sim
    sim_init(&a, seed); defer sim_destroy(&a)
    saved: ve.Ser_Writer
    defer ve.ser_writer_destroy(&saved)
    save_at := -1
    save_hash: u64
    for a.c.day < DAYS && len(a.c.roster) > 0 {
        if a.c.day == SAVE_DAY && save_at < 0 {
            sim_write(&a, &saved)
            save_hash = sim_hash(&a)
            save_at = len(a.cmds)
        }
        autopilot_day(&a)
    }
    sim_init(&b, seed); defer sim_destroy(&b)
    sim_run(&b)
    rerun := sim_hash(&a) == sim_hash(&b) && len(a.battles) == len(b.battles)
    // load the day-SAVE_DAY save into a fresh company and replay the commands after it
    sim_init(&d, seed); defer sim_destroy(&d)
    loaded := save_at >= 0 && sim_load(&d, saved.buf[:])
    replayed := loaded
    if loaded && sim_hash(&d) != save_hash { fmt.eprintln("  replay: the loaded save hashes differently"); replayed = false }
    if loaded {
        for cmd, i in a.cmds[save_at:] {
            if !apply(&d, cmd) { replayed = false; fmt.eprintfln("  replay: command %d (%v) refused on day %d", save_at + i, cmd, d.c.day); break }
        }
    }
    replay := replayed && sim_hash(&d) == sim_hash(&a)

    towns, seen := 0, 0
    for nd, i in a.c.world.nodes {
        if nd.kind == .Town { towns += 1; if a.visited[i] { seen += 1 } }
    }
    won, paid, unpaid := 0, 0, 0
    for r in a.battles { if r.won { won += 1 } }
    for e in a.c.events {
        #partial switch e.kind {
        case .Paid: paid += 1
        case .Unpaid: unpaid += 1
        }
    }
    comps := ve.overworld_components(&a.c.world, context.temp_allocator)
    connected := true
    for v in comps { if v != comps[0] { connected = false } }
    // the economy: nowhere sells an item back for more than it costs there
    arbitrage := false
    for &m, i in a.c.markets {
        if a.c.world.nodes[i].kind != .Town { continue }
        for g in ve.Good { if ve.market_price(&m, g, true) > ve.market_price(&m, g) { arbitrage = true } }
    }
    if os.get_env("CAMPAIGN3D_TRACE", context.temp_allocator) != "" {
        x: Sim
        sim_init(&x, seed); defer sim_destroy(&x)
        for x.c.day < DAYS && len(x.c.roster) > 0 {
            autopilot_day(&x)
            fmt.eprintfln("  day %d at %s route %v gold %d food %d roster %d morale0 %d job %v", x.c.day, node_name(&x.c, x.c.at), x.c.route[:], x.c.gold, x.c.cargo[.Food], len(x.c.roster), len(x.c.roster) > 0 ? x.c.roster[0].morale : -1, x.job)
        }
    }
    ok := a.c.day == DAYS && len(a.c.roster) > 0 && len(a.battles) > 0 && won > 0 && a.hired > 0 && paid > 0 && a.jobs_done > 0 &&
        seen >= 2 && connected && !arbitrage && rerun && replay && len(a.bad) == 0 && len(d.bad) == 0
    fmt.printfln("CAMPAIGN3D seed=%d day=%d towns=%d/%d battles=%d won=%d lost_hands=%d jobs=%d hired=%d deserted=%d paydays=%d unpaid=%d roster=%d gold=%d food=%d hash=%x rerun_match=%v save_replay=%v%s",
        seed, a.c.day, seen, towns, len(a.battles), won, a.lost, a.jobs_done, a.hired, a.deserted, paid, unpaid, len(a.c.roster), a.c.gold,
        a.c.cargo[.Food], sim_hash(&a), rerun, replay, ok ? "" : " FAIL")
    for m in a.bad { fmt.eprintln("  invariant:", m) }
    for m in d.bad { fmt.eprintln("  invariant (after load):", m) }
    if !ok {
        for r in a.battles { fmt.eprintfln("  battle day %d danger %d foes %d down %d lost %d won %v rounds %d", r.day, r.danger, r.enemies, r.foes_down, r.lost, r.won, r.rounds) }
    }
    return ok
}

// The autopilot once over each seed of a run: no company may lose hands to
// desertion (unpaid wages, hunger) or fall apart before DAYS.
sweep_check :: proc(first, last: int) -> bool {
    bad := 0
    for seed in first ..= last {
        s: Sim
        sim_init(&s, u64(seed))
        sim_run(&s)
        won, unpaid := 0, 0
        for r in s.battles { if r.won { won += 1 } }
        for e in s.c.events { if e.kind == .Unpaid { unpaid += 1 } }
        ok := s.deserted == 0 && s.c.day == DAYS && len(s.c.roster) > 0
        if !ok { bad += 1 }
        fmt.printfln("SWEEP seed=%d day=%d battles=%d won=%d lost_hands=%d jobs=%d hired=%d deserted=%d unpaid=%d roster=%d gold=%d%s",
            seed, s.c.day, len(s.battles), won, s.lost, s.jobs_done, s.hired, s.deserted, unpaid, len(s.c.roster), s.c.gold, ok ? "" : " FAIL")
        sim_destroy(&s)
        free_all(context.temp_allocator)
    }
    fmt.printfln("CAMPAIGN3D sweep seeds %d-%d: %d of %d companies lasted %d days without a deserter%s",
        first, last, last - first + 1 - bad, last - first + 1, DAYS, bad == 0 ? "" : " FAIL")
    return bad == 0
}
