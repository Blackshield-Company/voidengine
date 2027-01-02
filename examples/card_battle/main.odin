package card_battle

// Card battler starter (2D genre kit): a deck of attacks and skills against
// three fights of enemies that show their next move. Five cards a turn, three
// energy; block lasts a turn, burn ticks down, weak cuts damage by a quarter.
// Win a fight, pick one of three new cards for the deck.
// Engine systems: cards (draw / hand / discard / exhaust piles, seeded
// shuffle, reshuffle, hand limit, energy, save), rng, serialize / save,
// light2d, post2d, particles, ui.
//
//   card_battle                         play in a window (click a card, then an enemy if it needs one; keys 1-9
//                                       pick cards, Tab the target, E ends the turn; F5 / F9 save / load; Esc pause)
//   card_battle --seed N                headless on the autopilot: the deck never gains or loses cards except
//                                       rewards, the hand limit and energy hold, hp stays in range, the run ends,
//                                       a rerun is hash-identical and a save taken mid-run replays to the same end
//   card_battle --shot out.bmp [--at N] render after N actions (default 6), the next card aimed; --reward for the
//                                       reward screen; --menu title|pause|settings|controls overlays a menu
// Prints one CARDS summary line; exit code 1 if an invariant broke.

import "core:fmt"
import "core:os"
import "core:strconv"
import ve "voidengine:core"

TITLE :: "Kiln Road"
VIEW_W, VIEW_H :: 480, 270

post_look := "templar_night"

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot := ""
    at := 6
    reward := false
    shot_menu := -1
    headless := false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args): i += 1; at, _ = strconv.parse_int(args[i])
        case args[i] == "--reward": reward = true
        case args[i] == "--post" && i + 1 < len(args): i += 1; post_look = args[i]
        case args[i] == "--menu" && i + 1 < len(args):
            i += 1
            page, parsed := ve.game_menu_page_from_string(args[i])
            if !parsed { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case:
            fmt.eprintln("usage: card_battle [--seed N] [--shot FILE.bmp [--at ACTIONS | --reward] [--menu title|pause|settings|controls]] [--post LOOK|off]")
            os.exit(2)
        }
    }
    ok := true
    if headless { ok = run_headless(seed) }
    if len(shot) > 0 { ok = render_shot(shot, at, reward, seed, shot_menu) && ok }
    if !headless && len(shot) == 0 { run_window(seed) }
    os.exit(ok ? 0 : 1)
}

MAX_ACTIONS :: 2000
SAVE_AT :: 25

run_headless :: proc(seed: u64) -> bool {
    run :: proc(seed: u64, save: ^[dynamic]u8) -> (s: Sim, why: string) {
        sim_init(&s, seed)
        for s.phase == .Player || s.phase == .Reward {
            if s.actions > MAX_ACTIONS { return s, "run did not end" }
            if save != nil && s.actions == SAVE_AT && len(save) == 0 {
                w: ve.Ser_Writer
                sim_save(&s, &w)
                append(save, ..w.buf[:])
                ve.ser_writer_destroy(&w)
            }
            if !ai_step(&s) { return s, "autopilot made an illegal move" }
            if ok, w := sim_check(&s); !ok { return s, w }
        }
        return s, ""
    }
    saved: [dynamic]u8
    defer delete(saved)
    a, why := run(seed, &saved)
    defer sim_destroy(&a)
    b, _ := run(seed, nil)
    defer sim_destroy(&b)
    ok := why == ""
    ha := sim_hash(&a)
    if ha != sim_hash(&b) { ok = false; if why == "" { why = "rerun differs" } }
    c: Sim
    sim_init(&c, seed)
    defer sim_destroy(&c)
    if len(saved) == 0 || !sim_load(&c, saved[:]) { ok = false; if why == "" { why = "save did not load" } } else {
        for (c.phase == .Player || c.phase == .Reward) && c.actions <= MAX_ACTIONS { if !ai_step(&c) { break } }
        if sim_hash(&c) != ha { ok = false; if why == "" { why = "save/load replay differs" } }
    }
    fmt.printfln("CARDS seed=%d result=%s fights=%d/%d hp=%d/%d deck=%d shuffles=%d dealt=%d taken=%d actions=%d hash=%16x %s%s",
        seed, a.phase == .Won ? "won" : "lost", a.phase == .Won ? len(FIGHTS) : a.fight, len(FIGHTS), a.hp, a.max, a.deck_size,
        a.deck.shuffles, a.dealt, a.taken, a.actions, ha, ok ? "OK" : "FAIL ", why)
    return ok
}
