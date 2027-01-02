package visual_novel

// Visual novel starter (2D genre kit): a short branching story (story.odin)
// in the engine's dialogue script language: speakers, narration, choices with
// conditions, variables, jumps, backgrounds and portrait slots with
// expressions, game commands (thunder, flash), three endings.
// Engine systems: dialogue (parse, run, choices, conditions, stage, typewriter,
// backlog, save / load), save slots, ui (text, rects), light2d, post2d.
//
//   visual_novel                       read in a window (Space / Enter / click: next or finish the line,
//                                      Up / Down / 1-4 / click: choose, L: backlog, F5 save, F9 load, Esc pause)
//   visual_novel --seed N              headless: parses the story (no errors), walks EVERY choice path
//                                      (each must reach an end, every line and every ending must be reached),
//                                      plays the path the seed picks with the typewriter, saves mid-story,
//                                      loads into a fresh runner and checks it ends the same way
//   visual_novel --shot out.bmp [--at N] [--choice] [--menu title|pause|settings|controls]
//                                      render after N lines (or at the first choice), optionally with a menu page
// Prints one NOVEL summary line; exit code 1 if an invariant broke.

import "core:fmt"
import "core:os"
import "core:strconv"
import ve "voidengine:core"

TITLE :: "The Last Lamp"
VIEW_W, VIEW_H :: 480, 270

post_look := "templar_dusk"

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot := ""
    at := 3
    choice := false
    shot_menu := -1
    headless := false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args): i += 1; at, _ = strconv.parse_int(args[i])
        case args[i] == "--choice": choice = true
        case args[i] == "--post" && i + 1 < len(args): i += 1; post_look = args[i]
        case args[i] == "--menu" && i + 1 < len(args):
            i += 1
            page, parsed := ve.game_menu_page_from_string(args[i])
            if !parsed { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case:
            fmt.eprintln("usage: visual_novel [--seed N] [--shot FILE.bmp [--at LINES] [--choice] [--menu title|pause|settings|controls]] [--post LOOK|off]")
            os.exit(2)
        }
    }
    ok := true
    if headless { ok = run_headless(seed) }
    if len(shot) > 0 { ok = render_shot(shot, at, choice, seed, shot_menu) && ok }
    if !headless && len(shot) == 0 { run_window(seed) }
    os.exit(ok ? 0 : 1)
}

// Play a list of choice indices from the start; returns the runner's state.
play_path :: proc(script: ^ve.Dialogue_Script, r: ^ve.Dialogue_Runner, path: []int, said: []bool) -> bool {
    ve.dialogue_start(r, script, "start")
    k := 0
    for guard := 0; guard < 1000; guard += 1 {
        switch ve.dialogue_state(r) {
        case .Line:
            if said != nil { said[r.pc - 1] = true }
            ve.dialogue_advance(r) // finishes the typewriter
            ve.dialogue_advance(r)
        case .Choice:
            if k >= len(path) { return true } // stopped at a menu
            if !ve.dialogue_choose(r, path[k]) { return false }
            k += 1
        case .End:
            return true
        }
    }
    return false
}

run_headless :: proc(seed: u64) -> bool {
    script, errs := ve.dialogue_parse(STORY)
    defer { ve.dialogue_script_destroy(&script); for e in errs { delete(e) }; delete(errs) }
    ok := true
    why := ""
    for e in errs { fmt.eprintln("story:", e); ok = false; why = "script errors" }
    // every choice path: depth-first over menus by replaying prefixes
    said := make([]bool, len(script.stmts))
    defer delete(said)
    endings: [4]int
    paths := 0
    stack := make([dynamic][dynamic]int)
    defer { for p in stack { delete(p) }; delete(stack) }
    append(&stack, make([dynamic]int))
    for len(stack) > 0 && paths < 10000 {
        p := pop(&stack)
        defer delete(p)
        r: ve.Dialogue_Runner
        if !play_path(&script, &r, p[:], said) { ok = false; why = "a path does not end" }
        switch ve.dialogue_state(&r) {
        case .Choice:
            for i := len(r.choices) - 1; i >= 0; i -= 1 {
                q := make([dynamic]int, len(p))
                copy(q[:], p[:])
                append(&q, i)
                append(&stack, q)
            }
        case .End:
            paths += 1
            endings[clamp(ve.dialogue_var(&r, "ending"), 0, 3)] += 1
        case .Line:
            ok = false; why = "path stuck on a line"
        }
        ve.dialogue_runner_destroy(&r)
    }
    unread := 0
    for st, i in script.stmts { if st.op == .Say && !said[i] { unread += 1; fmt.eprintfln("story: line %d is never shown", st.line) } }
    if unread > 0 && why == "" { ok = false; why = "unreachable lines" }
    if (endings[1] == 0 || endings[2] == 0 || endings[3] == 0) && why == "" { ok = false; why = "an ending is unreachable" }
    // the seed's path with the typewriter at 40 chars/s, a save after 6 lines
    rng := ve.rng_make(seed)
    r: ve.Dialogue_Runner
    defer ve.dialogue_runner_destroy(&r)
    ve.dialogue_start(&r, &script, "start")
    picks: [dynamic]int
    defer delete(picks)
    saved: [dynamic]u8
    defer delete(saved)
    saved_pick := 0
    frames := 0
    for guard := 0; guard < 100000 && ve.dialogue_state(&r) != .End; guard += 1 {
        if r.lines == 6 && len(saved) == 0 && ve.dialogue_state(&r) == .Line {
            w: ve.Ser_Writer
            ve.dialogue_save(&r, &w)
            append(&saved, ..w.buf[:])
            ve.ser_writer_destroy(&w)
            saved_pick = len(picks)
        }
        switch ve.dialogue_state(&r) {
        case .Line:
            ve.dialogue_reveal(&r, 1.0 / 60, 40)
            frames += 1
            if ve.dialogue_revealed(&r) { ve.dialogue_advance(&r) }
        case .Choice:
            i := ve.rng_range_i(&rng, 0, len(r.choices) - 1)
            append(&picks, i)
            ve.dialogue_choose(&r, i)
        case .End:
        }
    }
    if ve.dialogue_state(&r) != .End && why == "" { ok = false; why = "seeded play did not end" }
    // load into a fresh runner and replay the remaining picks
    r2: ve.Dialogue_Runner
    defer ve.dialogue_runner_destroy(&r2)
    if len(saved) == 0 || !ve.dialogue_load(&r2, &script, saved[:]) {
        if why == "" { ok = false; why = "save did not load" }
    } else {
        k := saved_pick
        for guard := 0; guard < 10000 && ve.dialogue_state(&r2) != .End; guard += 1 {
            if ve.dialogue_state(&r2) == .Choice { ve.dialogue_choose(&r2, picks[k]); k += 1 } else { ve.dialogue_advance(&r2) }
        }
        same := ve.dialogue_var(&r2, "ending") == ve.dialogue_var(&r, "ending") && ve.dialogue_var(&r2, "trust") == ve.dialogue_var(&r, "trust") &&
            r2.lines == r.lines && len(r2.history) == len(r.history)
        if !same && why == "" { ok = false; why = "save/load replay differs" }
    }
    fmt.printfln("NOVEL seed=%d statements=%d paths=%d endings=together %d / steady %d / lost %d unread=%d seed_path: lines=%d choices=%d ending=%d typewriter=%d frames %s%s",
        seed, len(script.stmts), paths, endings[1], endings[2], endings[3], unread, r.lines, r.chosen, ve.dialogue_var(&r, "ending"), frames, ok ? "OK" : "FAIL ", why)
    return ok
}
