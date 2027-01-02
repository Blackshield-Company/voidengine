package beacon_isle

// "Beacon Isle": a voxel sandbox starter on the engine's block worlds
// (docs/VOXELS.md): an island of blocks streamed in columns round the player
// (voxel.odin) and drawn as greedy meshes with corner occlusion
// (gl3d_voxel.odin), dug and built block by block, under a sky that turns to
// night. Dig crystal out of the ground and place one high enough: the beacon
// lights. Placed crystal makes lamps against the night cold; magma burns.
//
//   beacon_isle                          play in a window: the title, then play.
//   beacon_isle --seed N                 headless: the good pilot digs crystal and lights the beacon
//                                        (must win), the bad pilot digs into magma (must lose),
//                                        invariants every step, every run twice for identical hashes;
//                                        the world save / load and stream-out check; then the input check.
//   beacon_isle --input-check [--seed N] headless: only the scripted input check.
//   beacon_isle --shot out.ppm [--size WxH] [--at SECONDS] [--view edit] [--menu title|pause|settings|controls] [--result win|lose]
//                                        one frame offscreen (SDL_VIDEODRIVER=offscreen)
// Prints one BEACON line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Beacon Isle"

Shot :: struct {
    path:   string,
    at:     f32,
    menu:   int,
    result: ve.Game_Outcome,
    view:   string, // "edit": a wide view of what the pilot dug and built
}

input_check_line :: proc(seed: u64) -> (ok: bool, line: string) {
    a := input_check(seed)
    b := input_check(seed)
    ok = a.ok && b.ok && a.hash == b.hash
    why := a.why
    if a.ok && !b.ok { why = b.why }
    if a.ok && b.ok && a.hash != b.hash { why = "input check rerun differs" }
    line = fmt.tprintf("input_check=%s,%s restarts=%d frames=%d play_hash=%x rerun_match=%v%s%s",
        ve.game_outcome_name(a.outcomes[0]), ve.game_outcome_name(a.outcomes[1]), a.restarts, a.frames, a.hash, a.hash == b.hash,
        len(why) > 0 ? " why=" : "", why)
    return
}

run_headless :: proc(seed: u64) -> bool {
    why := ""
    good := play_run(seed, true)
    good2 := play_run(seed, true)
    bad := play_run(seed, false)
    bad2 := play_run(seed, false)
    tmp := check_tmpdir(seed)
    wc := world_check(seed, tmp)
    os.remove_all(tmp)
    switch {
    case good.outcome != .Win: why = fmt.tprintf("the good pilot did not light the beacon (%s at %.0f s)", good.why, good.time)
    case good.height < BEACON_Y: why = "the beacon is too low"
    case bad.outcome != .Lose || bad.why != "burned in the magma": why = fmt.tprintf("the bad pilot did not burn (%s)", bad.why)
    case good.hash != good2.hash || bad.hash != bad2.hash: why = "rerun differs"
    case !wc.ok: why = fmt.tprintf("world check: %s", wc.why)
    }
    iok, iline := input_check_line(seed)
    if why == "" && !iok { why = "input check" }
    ok := why == ""
    fmt.printfln("BEACON seed=%d good=%s,%.1fs,dug=%d,placed=%d,crystal=%d,beacon_y=%d,hp=%.0f,primes=%d,edits=%d,step_us=%.1f bad=%s(%s,%.0fs) world=%s,%dB,%d_chunks %s %s%s",
        seed, ve.game_outcome_name(good.outcome), good.time, good.dug, good.placed, good.crystal, good.height, good.hp, good.primes, good.edits, good.step_us,
        ve.game_outcome_name(bad.outcome), bad.why, bad.time, wc.ok ? "ok" : "FAIL", wc.bytes, wc.chunks, iline, ok ? "OK" : "FAIL ", ok ? "" : why)
    return ok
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
    only_input, headless := false, false
    seed := u64(1)
    shot := Shot{at = -1, menu = -1}
    width, height: i32 = 1280, 720
    args := os.args
    studio_level = ve.scene_level_load_args(os.args)
    for i := 1; i < len(args); i += 1 {
        has := i + 1 < len(args)
        switch {
        case args[i] == "--input-check": only_input = true
        case args[i] == "--seed" && has: i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--shot" && has: i += 1; shot.path = args[i]
        case ve.render_settings_flag(args[i]) && has: i += 1 // --gi / --refl / --quality / --scene: render_settings_load_args
        case args[i] == "--at" && has: i += 1; v, _ := strconv.parse_f32(args[i]); shot.at = max(v, 0)
        case args[i] == "--view" && has: i += 1; shot.view = args[i]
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
            fmt.eprintln("usage: beacon_isle [--seed N] [--input-check] [--shot FILE.ppm [--size WxH] [--at SECONDS] [--view edit] [--menu title|pause|settings|controls] [--result win|lose]] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if only_input {
        ok, line := input_check_line(seed)
        fmt.printfln("BEACON seed=%d %s %s", seed, line, ok ? "OK" : "FAIL")
        os.exit(ok ? 0 : 1)
    }
    if len(shot.path) > 0 || !headless {
        run_window(width, height, seed, shot)
        os.exit(0)
    }
    os.exit(run_headless(seed) ? 0 : 1)
}
