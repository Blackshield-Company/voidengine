package fps_arena

// "Crossfire Yard": a first-person arena shooter. You and three bots, free
// for all, in a seeded yard of crates and cover walls. First to 10 frags wins;
// a bot there first means you lose; when the 4:00 clock runs out you win only
// with strictly the most frags. The dead respawn after two seconds.
// Engine systems: kcc3d (capsule character controller: walk, jump, steps),
// behavior (one behaviour tree for every bot), perception (sight cones, line
// of sight, hearing through walls), pathfind (A*), collide3d / ray3d (hitscan
// that cover stops), gl3d (PBR, cascaded shadows, sky), ui, game_menu and
// game_flow (title, pause, settings, controls, countdown, result screen).
//
//   fps_arena                         play in a window (Title first; WASD / left stick move, mouse / right
//                                     stick look, Space / pad A jump, left mouse / right trigger fire,
//                                     R / pad X reload, Esc / pad Start pause)
//   fps_arena --seed N [--seconds N]  headless: four bots free for all (rerun hash-identical, nobody inside a
//                                     box or outside, someone scores), then the scripted input check (a
//                                     player wins, plays again, loses, back to Title)
//   fps_arena --input-check [--seed N] the scripted input check alone
//   fps_arena --shot FILE.ppm [--size WxH] [--menu title|pause|settings|controls] [--result win|lose]
//                                     one frame offscreen (SDL_VIDEODRIVER=offscreen)
//   fps_arena --shot FILE.ppm --ads    the gameplay frame aimed down the sights
//   fps_arena --shot FILE.ppm --recoil-debug  a spray with the rifle and its recoil pattern over the crosshair
//   fps_arena --shot FILE.ppm --ragdoll death|pile  a bot falling as a ragdoll / three piled up
//   fps_arena --map FILE.bmp [--seed N] the arena from above after the AI-vs-AI run (software renderer)
//   fps_arena --online ...            any of the above online (online.odin): a listen server on 127.0.0.1,
//                                     you as client 1 and a bot as client 2 (sealed UDP, simulated latency,
//                                     prediction, interpolation); with --seed the online check runs too:
//                                     two bot clients, then prediction equal to the server
//   fps_arena --online --bench [--seed N] prediction / interpolation / bandwidth at 50-200 ms and 0-20 % loss
//   --net-lag MS (one way, default 30) --net-loss PCT (default 1) --net-stats (the overlay; F3 in play)
// Prints one ARENA summary line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Crossfire Yard"

// What was built in Studio's Level tab: the pieces and terrain of the scene the
// game was started with (docs/LEVEL-TOOLS.md). Empty without any.
studio_level: ve.Scene_Level

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed: u64 = 2
    seconds := 120
    shot, map_path := "", ""
    shot_menu := -1
    shot_result := ve.Game_Outcome.None
    width, height := i32(1280), i32(720)
    headless, only_input := false, false
    shot_ads, recoil_debug := false, false
    ragdoll := ""
    bench := false
    args := os.args
    studio_level = ve.scene_level_load_args(os.args)
    for i := 1; i < len(args); i += 1 {
        a := args[i]
        has := i + 1 < len(args)
        switch {
        case a == "--seed" && has: i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case a == "--seconds" && has: i += 1; v, _ := strconv.parse_int(args[i]); seconds = max(v, 1); headless = true
        case a == "--input-check": only_input = true
        case a == "--shot" && has: i += 1; shot = args[i]
        case ve.render_settings_flag(a) && has: i += 1 // --gi / --refl / --quality / --scene: render_settings_load_args
        case a == "--map" && has: i += 1; map_path = args[i]
        case a == "--ads": shot_ads = true
        case a == "--ragdoll" && has:
            i += 1
            ragdoll = args[i]
            if ragdoll != "death" && ragdoll != "pile" { fmt.eprintln("--ragdoll: death or pile"); os.exit(2) }
        case a == "--recoil-debug": recoil_debug = true
        case a == "--online": want_online = true
        case a == "--bench": bench = true
        case a == "--net-stats": net_stats_on = true
        case a == "--net-lag" && has: i += 1; v, _ := strconv.parse_f64(args[i]); net_cond.latency_ms = max(v, 0); net_cond.jitter_ms = net_cond.latency_ms / 8
        case a == "--net-loss" && has: i += 1; v, _ := strconv.parse_f64(args[i]); net_cond.loss = f32(min(max(v, 0), 90) / 100)
        case a == "--menu" && has:
            i += 1
            page, ok := ve.game_menu_page_from_string(args[i])
            if !ok { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case a == "--result" && has:
            i += 1
            o, ok := ve.game_outcome_from_string(args[i])
            if !ok || o == .Draw { fmt.eprintln("--result: win or lose"); os.exit(2) }
            shot_result = o
        case a == "--size" && has:
            i += 1
            if wh := strings.split(args[i], "x", context.temp_allocator); len(wh) == 2 {
                w, _ := strconv.parse_int(wh[0]); h, _ := strconv.parse_int(wh[1])
                width, height = i32(max(w, 64)), i32(max(h, 64))
            }
        case:
            fmt.eprintln("usage: fps_arena [--seed N] [--seconds N] [--input-check] [--shot FILE.ppm [--size WxH] [--menu title|pause|settings|controls] [--result win|lose] [--ads] [--recoil-debug] [--ragdoll death|pile]] [--map FILE.bmp] [--online [--bench] [--net-lag MS] [--net-loss PCT] [--net-stats]] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if bench { online_bench(seed); return }
    if len(shot) > 0 { os.exit(run_window(width, height, seed, shot, shot_menu, shot_result, shot_ads, recoil_debug, ragdoll) ? 0 : 1) }
    if only_input {
        c := input_check(seed)
        fmt.printfln("ARENA input-check seed=%d %s %s%s", seed, check_line(&c), c.ok ? "OK" : "FAIL ", c.why)
        os.exit(c.ok ? 0 : 1)
    }
    if headless || len(map_path) > 0 { os.exit(headless_check(seed, seconds, map_path) ? 0 : 1) }
    run_window(width, height, seed, "", -1, .None)
}

check_line :: proc(c: ^Check) -> string {
    names := make([dynamic]string, context.temp_allocator)
    for o in c.outcomes { append(&names, ve.game_outcome_name(o)) }
    return fmt.tprintf("input_check=%s restarts=%d win_frags=%d lose_bot_frags=%d frames=%d hash=%x rumble=%d/%d hurt,%d",
        strings.join(names[:], ",", context.temp_allocator), c.restarts, c.win_frags, c.lose_best, c.frames, c.hash, c.hurt_rumbles, c.hurts, c.rumbles)
}

// Four bots free for all, twice from the seed (hash-identical), then the
// scripted input check twice (the same outcome and hash).
headless_check :: proc(seed: u64, seconds: int, map_path: string) -> bool {
    hashes: [2]u64
    a := new(Arena)
    defer free(a)
    for pass in 0 ..< 2 {
        if pass == 1 { arena_destroy(a); a^ = {} }
        arena_make(a, seed)
        for a.t < f32(seconds) { step(a); free_all(context.temp_allocator) }
        hashes[pass] = arena_hash(a)
    }
    defer arena_destroy(a)
    why := ""
    if hashes[0] != hashes[1] { why = "rerun differs" }
    inside := misplaced(a, proc(i: int, p: [3]f32, why: string) { fmt.eprintfln("bot %d %s at %v", i, why, p) })
    if inside > 0 && why == "" { why = "a bot inside a box or outside" }
    frags, shots, hits := 0, 0, 0
    for &b in a.bots { frags += b.frags; shots += b.shots; hits += b.hits }
    if frags == 0 && why == "" { why = "nobody scored" }
    saved := true
    if len(map_path) > 0 { saved = render_map(a, hashes[0] == hashes[1], map_path) }
    c := input_check(seed)
    c2 := input_check(seed)
    defer { delete(c.outcomes); delete(c2.outcomes) }
    if why == "" && !c.ok { why = c.why }
    if why == "" && (c.hash != c2.hash || c.frames != c2.frames) { why = "input check rerun differs" }
    if want_online && !online_check(seed) && why == "" { why = "online check" } // two clients, a listen server (online.odin)
    if !arena_audio_check_line(seed) && why == "" { why = "3D audio check" } // occlusion, zones, shots (audio3d.odin)
    if !weapons_check_line(seed) && why == "" { why = "weapons check" } // recoil, spread, reload, switch, pickups (check.odin)
    rag_ok := a.rag_started > 0 && a.rag_socket < 0.1 && a.rag_limit < 0.12
    fmt.printfln("RAGDOLL deaths=%d asleep_before_respawn=%d max_socket=%.3fm max_limit=%.3frad %s", a.rag_started, a.rag_settled, a.rag_socket, a.rag_limit, rag_ok ? "OK" : "FAIL")
    if !rag_ok && why == "" { why = "ragdolls" }
    ok := why == ""
    fmt.printfln("ARENA seed=%d time=%ds frags=%d/%d/%d/%d shots=%d hits=%d acc=%d%% cover_saves=%d inside=%d hash=%x rerun_match=%v %s%s %s%s",
        seed, seconds, a.bots[0].frags, a.bots[1].frags, a.bots[2].frags, a.bots[3].frags, shots, hits, shots > 0 ? 100 * hits / shots : 0,
        a.wall_blocked, inside, hashes[0], hashes[0] == hashes[1], check_line(&c), len(map_path) > 0 ? fmt.tprintf(" map=%s%s", map_path, saved ? "" : " (not saved)") : "",
        ok ? "OK" : "FAIL ", why)
    return ok
}
