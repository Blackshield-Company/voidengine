package stealth_yard

// "Lantern Yard": a third-person stealth game. Cross a walled yard at night
// to the lit gate in the east wall while four guards walk their rounds.
// Crouch behind low walls, take cover, peek, vault, and take guards down
// from behind; a guard who sees you long enough has caught you. Win: out
// through the gate unseen. Lose: caught (or dawn at 8:00).
// An intro cutscene opens the first round: a camera rail over the yard,
// the handler's briefing with subtitles and voices, then a blend into the
// shoulder camera.
// Engine systems: cover3d (over-the-shoulder camera, cover from collision,
// peek, vault), kcc3d (the character controller), behavior (one behaviour
// tree for every guard), perception (sight cones, line of sight, hearing
// through walls), pathfind (A*), cine_seq + cine_seq_tracks (the intro:
// rails, subtitles from a dialogue script, clips, move-to markers, blend,
// the audio clock, export to .vev), dialogue, audio_stream, gl3d (PBR,
// cascaded shadows, spot lights at night), game_menu / game_flow.
//
//   stealth_yard                        play in a window (Title, then the intro: Enter / pad A skips it)
//                                       WASD / left stick move, mouse / right stick look, C / Ctrl / pad B crouch,
//                                       Shift run, Space / pad A cover, E / pad Y vault, right mouse peek,
//                                       F / left mouse / pad X take down, Q shoulder, Esc / pad Start pause
//   stealth_yard --seed N               headless: the guards' patrol (rerun hash-identical), the intro
//                                       played and skipped, cover, then the scripted input check
//                                       (a careful pilot sneaks out, plays again, a careless one is caught)
//   stealth_yard --input-check [--seed N]  the scripted input check alone
//   stealth_yard --shot FILE.ppm [--size WxH] [--menu title|pause|settings|controls] [--result win|lose]
//                                       [--view intro|talk|cover|guard|takedown|faces] [--at SECONDS]  one frame offscreen
//                                       (SDL_VIDEODRIVER=offscreen)
//   stealth_yard --cutscene FILE.vev [--size WxH]  the intro rendered offscreen to the engine's video
// Prints one STEALTH summary line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Lantern Yard"

// What was built in Studio's Level tab: the pieces and terrain of the scene the
// game was started with (docs/LEVEL-TOOLS.md). Empty without any.
studio_level: ve.Scene_Level

main :: proc() {
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed: u64 = 1
    seconds := 90
    shot, view, export := "", "", ""
    at: f32 = -1
    shot_menu := -1
    shot_result := ve.Game_Outcome.None
    width, height := i32(1280), i32(720)
    headless, only_input := false, false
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
        case a == "--cutscene" && has: i += 1; export = args[i]
        case a == "--view" && has:
            i += 1
            view = args[i]
            if view != "intro" && view != "talk" && view != "cover" && view != "guard" && view != "takedown" && view != "faces" { fmt.eprintln("--view: intro, talk, cover, guard, takedown or faces"); os.exit(2) }
        case a == "--at" && has: i += 1; v, _ := strconv.parse_f32(args[i]); at = v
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
            fmt.eprintln("usage: stealth_yard [--seed N] [--seconds N] [--input-check] [--shot FILE.ppm [--size WxH] [--menu title|pause|settings|controls] [--result win|lose] [--view intro|talk|cover|guard|takedown|faces] [--at S]] [--cutscene FILE.vev [--size WxH]] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if len(shot) > 0 || len(export) > 0 { os.exit(run_window(width, height, seed, shot, shot_menu, shot_result, view, at, export) ? 0 : 1) }
    if only_input {
        c := input_check(seed)

        fmt.printfln("STEALTH input-check seed=%d %s %s%s", seed, check_line(&c), c.ok ? "OK" : "FAIL ", c.why)
        ok := c.ok
        delete(c.outcomes)
        os.exit(ok ? 0 : 1)
    }
    if headless { os.exit(headless_check(seed, f32(seconds)) ? 0 : 1) }
    run_window(width, height, seed, "", -1, .None)
}

check_line :: proc(c: ^Check) -> string {
    names := make([dynamic]string, context.temp_allocator)
    for o in c.outcomes { append(&names, ve.game_outcome_name(o)) }
    return fmt.tprintf("input_check=%s restarts=%d intro_skipped_after=%d frames handoff=%d takedowns=%d win_time=%.1fs frames=%d hash=%x",
        strings.join(names[:], ",", context.temp_allocator), c.restarts, c.intro_frames, c.handoffs, c.takedowns, c.win_time, c.frames, c.hash)
}

// The guards' patrol twice from the seed, the intro, cover, then the
// scripted input check twice (the same outcome and hash).
headless_check :: proc(seed: u64, seconds: f32) -> bool {
    why := ""
    pok, pline := patrol_check(seed, seconds)
    fmt.println(pline)
    if !pok { why = "patrol" }
    iok, iline := intro_check()
    fmt.println(iline)
    if !iok && why == "" { why = "intro" }
    cok, cline := cover_check(seed)
    fmt.println(cline)
    if !cok && why == "" { why = "cover" }
    rok, rline := ragdoll_check(seed)
    fmt.println(rline)
    if !rok && why == "" { why = "ragdoll" }
    fok, fline := face_check()
    fmt.println(fline)
    if !fok && why == "" { why = "face" }
    c := input_check(seed)
    c2 := input_check(seed)
    defer { delete(c.outcomes); delete(c2.outcomes) }
    if why == "" && !c.ok { why = c.why }
    if why == "" && (c.hash != c2.hash || c.frames != c2.frames) { why = "input check rerun differs" }
    ok := why == ""
    fmt.printfln("STEALTH seed=%d %s rerun_match=%v %s%s", seed, check_line(&c), c.hash == c2.hash, ok ? "OK" : "FAIL ", why)
    return ok
}
