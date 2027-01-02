package horde

// "Lantern Tide": a horde survival starter (genre Phase 6, docs/SCALE.md).
// A lantern-keeper in a ring of standing stones holds out until dawn (150 s)
// against hundreds of hollow men: one engine crowd on the grid path, drawn
// as instanced mannequins (inst_set.odin, baked pose palettes), weapons that
// find their targets through a spatial grid, embers (XP) and hearts as loot,
// three upgrade offers a level, the Warden at 100 s. The auto quality
// governor runs in Auto by default (Settings: Quality) and sets the instance
// LOD distances, pose rate, shadow-casting LODs and shadow cascades.
//
//   horde                            play in a window: the title, then hold until dawn.
//   horde --seed N                   headless: the good pilot must hold until dawn, the bad pilot must
//                                    fall, invariants every step, every run twice for identical hashes;
//                                    then the scripted input check.
//   horde --input-check [--seed N]   headless: only the scripted input check (dawn, Play again, a fall, Title).
//   horde --sweep A B                headless: the good and bad pilots on seeds A..B (one line each).
//   horde --shot out.ppm [--size WxH] [--at SECONDS] [--menu title|pause|settings|controls] [--result win|lose]
//                                    one frame offscreen (SDL_VIDEODRIVER=offscreen); quality fixed at High
//   horde --bench [--at SECONDS]     offscreen: the good pilot plays on while the governor runs in Auto;
//                                    prints frame times, foes and the tier it settled on
// Prints one HORDE line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Lantern Tide"

Shot :: struct {
    path:   string,
    at:     f32,
    menu:   int,
    result: ve.Game_Outcome,
    bench:  bool,
}

input_check_line :: proc(seed: u64) -> (ok: bool, line: string) {
    a := input_check(seed)
    b := input_check(seed)
    ok = a.ok && b.ok && a.hash == b.hash
    why := a.why
    if a.ok && !b.ok { why = b.why }
    if a.ok && b.ok && a.hash != b.hash { why = "input check rerun differs" }
    line = fmt.tprintf("input_check=%s,%s levels=%d,%d picks=%d restarts=%d frames=%d play_hash=%x rerun_match=%v%s%s",
        ve.game_outcome_name(a.outcomes[0]), ve.game_outcome_name(a.outcomes[1]), a.levels[0], a.levels[1], a.picks, a.restarts, a.frames,
        a.hash, a.hash == b.hash, len(why) > 0 ? " why=" : "", why)
    return
}

run_headless :: proc(seed: u64) -> bool {
    why := ""
    good := play_run(seed, true)
    good2 := play_run(seed, true)
    bad := play_run(seed, false)
    bad2 := play_run(seed, false)
    switch {
    case good.outcome != .Win: why = fmt.tprintf("the good pilot did not hold until dawn (%s at %.1f s)", good.why, good.time)
    case bad.outcome != .Lose: why = fmt.tprintf("the bad pilot did not fall (%s)", bad.why)
    case good.hash != good2.hash || bad.hash != bad2.hash: why = "rerun differs"
    }
    iok, iline := input_check_line(seed)
    if why == "" && !iok { why = "input check" }
    ok := why == ""
    fmt.printfln("HORDE seed=%d good=%s,%.1fs,kills=%d,peak=%d,level=%d,warden=%s,step_us=%.1f bad=%s,%.1fs,kills=%d %s %s%s",
        seed, ve.game_outcome_name(good.outcome), good.time, good.kills, good.peak, good.level, good.warden ? "felled" : "standing", good.step_us,
        ve.game_outcome_name(bad.outcome), bad.time, bad.kills, iline, ok ? "OK" : "FAIL ", ok ? "" : why)
    return ok
}

run_sweep :: proc(a, b: u64) -> bool {
    wins, losses, n := 0, 0, 0
    for seed in a ..= b {
        g := play_run(seed, true)
        x := play_run(seed, false)
        n += 1
        if g.outcome == .Win { wins += 1 }
        if x.outcome == .Lose { losses += 1 }
        fmt.printfln("HORDE sweep seed=%d good=%s,%.1fs,low_hp=%.0f,kills=%d,peak=%d,level=%d,warden=%v bad=%s,%.1fs %s", seed, ve.game_outcome_name(g.outcome), g.time, g.low, g.kills, g.peak, g.level, g.warden,
            ve.game_outcome_name(x.outcome), x.time, g.outcome == .Win && x.outcome == .Lose ? "OK" : "FAIL")
    }
    fmt.printfln("HORDE sweep %d..%d good won %d/%d, bad lost %d/%d %s", a, b, wins, n, losses, n, wins == n && losses == n ? "OK" : "FAIL")
    return wins == n && losses == n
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
    jobs_start()
    only_input, headless := false, false
    seed := u64(1)
    shot := Shot{at = -1, menu = -1}
    width, height: i32 = 1280, 720
    sweep_a, sweep_b: u64
    args := os.args
    studio_level = ve.scene_level_load_args(os.args)
    for i := 1; i < len(args); i += 1 {
        has := i + 1 < len(args)
        switch {
        case args[i] == "--input-check": only_input = true
        case args[i] == "--seed" && has: i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--sweep" && i + 2 < len(args):
            sweep_a, _ = strconv.parse_u64(args[i + 1]); sweep_b, _ = strconv.parse_u64(args[i + 2]); i += 2
        case args[i] == "--shot" && has: i += 1; shot.path = args[i]
        case ve.render_settings_flag(args[i]) && has: i += 1 // --gi / --refl / --quality / --scene: render_settings_load_args
        case args[i] == "--bench": shot.bench = true
        case args[i] == "--at" && has: i += 1; v, _ := strconv.parse_f32(args[i]); shot.at = clamp(v, 0, DAWN - 1)
        case args[i] == "--menu" && has:
            i += 1
            page, ok := ve.game_menu_page_from_string(args[i])
            if !ok { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot.menu = int(page)
        case args[i] == "--result" && has:
            i += 1
            o, ok := ve.game_outcome_from_string(args[i])
            if !ok || o == .Draw { fmt.eprintln("--result: win or lose"); os.exit(2) }
            shot.result = o
        case args[i] == "--size" && has:
            i += 1
            parts := strings.split(args[i], "x", context.temp_allocator)
            if len(parts) == 2 {
                w, _ := strconv.parse_int(parts[0]); h, _ := strconv.parse_int(parts[1])
                width, height = i32(w), i32(h)
            }
        case:
            fmt.eprintln("usage: horde [--seed N] [--input-check] [--sweep A B] [--shot FILE.ppm [--size WxH] [--at SECONDS] [--menu title|pause|settings|controls] [--result win|lose]] [--bench [--at SECONDS]] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if sweep_b >= sweep_a && sweep_b > 0 { os.exit(run_sweep(sweep_a, sweep_b) ? 0 : 1) }
    if only_input {
        ok, line := input_check_line(seed)
        fmt.printfln("HORDE seed=%d %s %s", seed, line, ok ? "OK" : "FAIL")
        os.exit(ok ? 0 : 1)
    }
    if len(shot.path) > 0 || shot.bench || !headless {
        run_window(width, height, seed, shot)
        os.exit(0)
    }
    os.exit(run_headless(seed) ? 0 : 1)
}
