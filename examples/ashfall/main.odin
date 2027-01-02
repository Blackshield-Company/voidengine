package ashfall

// "Ashfall": an extraction starter on the engine's open-world stack
// (docs/OPEN-WORLD.md): an island streamed in cells round the player
// (world_stream.odin, gl3d_world.odin) with a floating origin, a hero on the
// KCC who swims in the sea (water3d.odin), salvage crates that are props of
// the stream (opening one is an edit of its cell), husks with the melee brain
// (Foe_Brain, Attack_State) holding three ruins, two lift pads and a storm
// that closes the island. What you extract goes into a stash kept between
// raids (save_write); what you carry when you fall is lost.
//
//   ashfall                          play in a window: the title, then raid.
//   ashfall --seed N                 headless: the good pilot loots and extracts (must win with
//                                    loot, across rebases), the bad pilot walks into the husks (must
//                                    lose), invariants every step, every run twice for identical
//                                    hashes; the stash check; then the input check.
//   ashfall --input-check [--seed N] headless: only the scripted input check.
//   ashfall --shot out.ppm [--size WxH] [--at SECONDS] [--menu title|pause|settings|controls] [--result win|lose]
//                                    one frame offscreen (SDL_VIDEODRIVER=offscreen)
// Prints one ASHFALL line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Ashfall"

Shot :: struct {
    path:   string,
    at:     f32,
    menu:   int,
    result: ve.Game_Outcome,
}

input_check_line :: proc(seed: u64) -> (ok: bool, line: string) {
    a := input_check(seed)
    b := input_check(seed)
    ok = a.ok && b.ok && a.hash == b.hash
    why := a.why
    if a.ok && !b.ok { why = b.why }
    if a.ok && b.ok && a.hash != b.hash { why = "input check rerun differs" }
    line = fmt.tprintf("input_check=%s,%s stash=%d restarts=%d frames=%d play_hash=%x rerun_match=%v%s%s",
        ve.game_outcome_name(a.outcomes[0]), ve.game_outcome_name(a.outcomes[1]), a.stash, a.restarts, a.frames, a.hash, a.hash == b.hash,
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
    st := stash_check(seed, tmp)
    os.remove_all(tmp)
    switch {
    case good.outcome != .Win: why = fmt.tprintf("the good pilot did not extract (%s at %.0f s)", good.why, good.time)
    case good.value == 0: why = "the good pilot extracted with nothing"
    case good.rebases == 0: why = "the floating origin never rebased"
    case bad.outcome != .Lose || bad.why != "fell to the husks": why = fmt.tprintf("the bad pilot did not fall (%s)", bad.why)
    case good.hash != good2.hash || bad.hash != bad2.hash: why = "rerun differs"
    case !st.ok: why = fmt.tprintf("stash check: %s", st.why)
    }
    iok, iline := input_check_line(seed)
    if why == "" && !iok { why = "input check" }
    ok := why == ""
    fmt.printfln("ASHFALL seed=%d good=%s,%.1fs,crates=%d,items=%d,value=%d,kills=%d,healed=%d,hp=%.0f,rebases=%d,primes=%d,step_us=%.1f bad=%s(%s,%.0fs) stash=%s,%d,%dB %s %s%s",
        seed, ve.game_outcome_name(good.outcome), good.time, good.crates, good.items, good.value, good.kills, good.healed, good.hp, good.rebases, good.primes, good.step_us,
        ve.game_outcome_name(bad.outcome), bad.why, bad.time, st.ok ? "ok" : "FAIL", st.value, st.bytes, iline, ok ? "OK" : "FAIL ", ok ? "" : why)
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
            fmt.eprintln("usage: ashfall [--seed N] [--input-check] [--shot FILE.ppm [--size WxH] [--at SECONDS] [--menu title|pause|settings|controls] [--result win|lose]] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if only_input {
        ok, line := input_check_line(seed)
        fmt.printfln("ASHFALL seed=%d %s %s", seed, line, ok ? "OK" : "FAIL")
        os.exit(ok ? 0 : 1)
    }
    if len(shot.path) > 0 || !headless {
        run_window(width, height, seed, shot)
        os.exit(0)
    }
    os.exit(run_headless(seed) ? 0 : 1)
}
