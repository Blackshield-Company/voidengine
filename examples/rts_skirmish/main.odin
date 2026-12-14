package rts_skirmish

// "Riverline Skirmish": a real-time strategy starter. You command the blue
// army against the red army's AI commander over a seeded map of rock fields
// and a river crossed by two bridges. Each HQ trains soldiers (melee) and
// archers (ranged) every three seconds. Pan, zoom and turn the RTS camera,
// click or drag to select, right-click to move or to attack a unit or the
// red HQ (a group move forms a line or a block at the point: formation.odin). Fog of war hides what your units do not see. Destroy the red HQ to
// win; lose yours and you lose (TIME_CAP: higher HQ hit points + 10 per unit
// wins). Engine systems: crowd avoidance, flow fields, grid fog of war,
// utility AI, the RTS camera rig (camera_rigs.odin: ground picking, box
// select), Game_Menu / Game_Flow / Game_Result, gl3d (PBR, shadows, sky).
//
//   rts_skirmish                      play in a window (Title, Esc / pad Start pauses)
//   rts_skirmish --seed N [--seconds N]
//                                     headless: AI vs AI for N seconds (300) twice, hash-identical, nobody in
//                                     rock or water; then the scripted input check (below)
//   rts_skirmish --input-check [--seed N]
//                                     headless: a scripted player wins a round, plays again, loses one, goes to Title
//   rts_skirmish --shot FILE.ppm [--size WxH] [--menu title|pause|settings|controls] [--result win|lose|draw] [--formations]
//                                     one frame offscreen (SDL_VIDEODRIVER=offscreen); --formations: the army
//                                     just ordered to a point, forming up (formation slots ringed)
//   rts_skirmish --map FILE.bmp [--seed N] the AI-vs-AI end as a top-down map, no window
//
// Prints one RTS summary line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Riverline Skirmish"

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed: u64 = 5
    seconds := 300
    shot, map_path := "", ""
    width, height := i32(1280), i32(720)
    shot_menu := -1
    shot_result := ve.Game_Outcome.None
    headless, only_input := false, false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        a := args[i]
        has := i + 1 < len(args)
        switch {
        case a == "--seed" && has: i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case a == "--seconds" && has: i += 1; v, _ := strconv.parse_int(args[i]); seconds = max(v, 1); headless = true
        case a == "--input-check": only_input = true
        case a == "--formations": shot_formations = true
        case a == "--shot" && has: i += 1; shot = args[i]
        case a == "--map" && has: i += 1; map_path = args[i]
        case a == "--menu" && has:
            i += 1
            page, ok := ve.game_menu_page_from_string(args[i])
            if !ok { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case a == "--result" && has:
            i += 1
            o, ok := ve.game_outcome_from_string(args[i])
            if !ok { fmt.eprintln("--result: win, lose or draw"); os.exit(2) }
            shot_result = o
        case a == "--size" && has:
            i += 1
            if wh := strings.split(args[i], "x", context.temp_allocator); len(wh) == 2 {
                x, _ := strconv.parse_int(wh[0]); y, _ := strconv.parse_int(wh[1])
                width, height = i32(max(x, 64)), i32(max(y, 64))
            }
        case:
            fmt.eprintln("usage: rts_skirmish [--seed N] [--seconds N] [--input-check] [--shot FILE.ppm [--size WxH] [--menu title|pause|settings|controls] [--result win|lose|draw] [--formations]] [--map FILE.bmp]")
            os.exit(2)
        }
    }
    if len(map_path) > 0 {
        w := world_make(seed)
        run(&w, seconds)
        saved := render_map(&w, true, map_path)
        world_destroy(&w)
        os.exit(saved ? 0 : 1)
    }
    if len(shot) > 0 { os.exit(run_window(width, height, seed, shot, shot_menu, shot_result) ? 0 : 1) }
    if only_input {
        c := input_check(seed)
        fmt.printfln("RTS seed=%d input_check=%s restarts=%d orders=%d round_s=%.0f/%.0f frames=%d hash=%x %s%s",
            seed, check_outcomes_text(&c), c.restarts, c.orders, c.times[0], c.times[1], c.frames, c.hash, c.ok ? "OK" : "FAIL ", c.why)
        os.exit(c.ok ? 0 : 1)
    }
    if headless { os.exit(headless_check(seed, seconds) ? 0 : 1) }
    run_window(width, height, seed, "", -1, .None)
}

// AI vs AI twice (identical hashes, nobody in rock or water), then the
// scripted input check twice (identical, a win, a restart, a loss).
headless_check :: proc(seed: u64, seconds: int) -> bool {
    hashes: [2]u64
    w: World
    for pass in 0 ..< 2 {
        if pass == 1 { world_destroy(&w) }
        w = world_make(seed)
        run(&w, seconds)
        hashes[pass] = world_hash(&w)
    }
    defer world_destroy(&w)
    why := ""
    if hashes[0] != hashes[1] { why = "rerun differs" }
    stuck := units_stuck(&w)
    if stuck > 0 && why == "" { why = "unit in rock or water" }
    a := input_check(seed)
    b := input_check(seed)
    if !a.ok && why == "" { why = a.why }
    if a.hash != b.hash && why == "" { why = "input check rerun differs" }
    n := [2]int{team_units(&w, 0), team_units(&w, 1)}
    ok := why == ""
    fmt.printfln("RTS seed=%d time=%ds winner=%d base_hp=%d/%d units=%d/%d trained=%d/%d kills=%d/%d order_changes=%d min_gap=%.2f in_rock=%d lost_sight=%d hash=%x rerun_match=%v input_check=%s restarts=%d orders=%d round_s=%.0f/%.0f input_rerun=%v %s%s",
        seed, int(w.t), w.winner, max(w.teams[0].base_hp, 0), max(w.teams[1].base_hp, 0), n[0], n[1], w.teams[0].trained, w.teams[1].trained,
        w.teams[0].kills, w.teams[1].kills, w.order_changes, w.crowd.min_gap, stuck, w.lost_sight, hashes[0], hashes[0] == hashes[1],
        check_outcomes_text(&a), a.restarts, a.orders, a.times[0], a.times[1], a.hash == b.hash, ok ? "OK" : "FAIL ", why)
    return ok
}
