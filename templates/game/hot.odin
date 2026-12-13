package __NAME__

// Hot reload of the game code (Linux): `make hot` builds this package twice,
// as the game and as game.so, and starts the game with --hot. The running game
// takes its code from game.so; rebuild it (`make game.so` in another
// terminal) and the next frame runs the new code on the same state: the
// simulation, camera, GPU resources and menus stay as they were. When Game
// changes size (a field added or removed) the old code shuts down and the new
// one starts fresh instead.
//
// What survives: everything in Game (host memory). What the new code must
// redo: anything that lives in package variables or points into the code
// (game_rebind below). Keep state in Game and Sim, not in globals.
//
// --reload-check A.so B.so (make reload-check) proves it without a window:
// the simulation runs on library A, swaps to B halfway, and must end exactly
// where a straight run of the same input ends.

import "core:fmt"
import ve "voidengine:core"

// Set by -define:HOT_CODE_VERSION=N (make reload-check builds 1 and 2) so the
// check can tell which build is running.
HOT_CODE_VERSION :: #config(HOT_CODE_VERSION, 1)

// Size of the state block the host keeps across reloads.
@(export)
game_memory_size :: proc() -> int { return size_of(Game) }

// Called on the new code instead of game_shutdown + game_init when Game kept its size.
@(export)
game_hot_reloaded :: proc(e: ^ve.Engine) {
    ve.engine_game_module_attach(e)
    g := cast(^Game)e.user_data
    game_rebind(g)
    g.code_version = HOT_CODE_VERSION
    g.notice = fmt.aprintf("Code reloaded (%d)", e.hot_reloads)
    g.notice_t = 2
}

// Re-point what lives in the code rather than in Game: proc values, tables
// built from package constants, caches of package variables. The template
// stores none; add yours here.
game_rebind :: proc(g: ^Game) {
    sim_rebind(&g.sim)
}

// --hot-check: called on the shot frame. The window, GPU resources and
// simulation must have carried on through the switch: two loads, the second
// build running, one simulation step per frame from start to end, and the
// player where a straight run of the same scripted input puts it.
hot_check_report :: proc(g: ^Game) {
    ref: Sim
    if err := sim_init(&ref); len(err) > 0 { fmt.eprintln("hot-check:", err); return }
    for i in 0 ..< g.sim.steps { sim_step(&ref, smoke_input(i)) }
    same := ref.player.pos == g.sim.player.pos
    sim_destroy(&ref)
    g.hot_ok = g.e.hot_reloads == 2 && g.code_version == 2 && g.sim.steps == g.frames && same
    fmt.printfln("HOT __NAME__ reloads=%d code=%d frames=%d steps=%d pos=(%.2f, %.2f, %.2f) %s",
        g.e.hot_reloads, g.code_version, g.frames, g.sim.steps, g.sim.player.pos.x, g.sim.player.pos.y, g.sim.player.pos.z,
        g.hot_ok ? "OK" : "FAIL")
}

// ---- headless check (--reload-check) ----

@(export)
game_code_version :: proc() -> int { return HOT_CODE_VERSION }

@(export)
game_sim_size :: proc() -> int { return size_of(Sim) }

@(export)
game_sim_init :: proc(s: ^Sim) -> bool { return len(sim_init(s)) == 0 }

@(export)
game_sim_step :: proc(s: ^Sim, step: int) { sim_step(s, smoke_input(step)) }

@(export)
game_sim_reloaded :: proc(s: ^Sim) { sim_rebind(s) }

@(export)
game_sim_destroy :: proc(s: ^Sim) { sim_destroy(s) }

// The simulation on library A, then on library B from step steps/2, against
// a straight run of this build: same end state and step count, and B reports
// another code version than A.
run_reload_check :: proc(a_path, b_path: string, steps: int) -> bool {
    ref: Sim
    if err := sim_init(&ref); len(err) > 0 { fmt.eprintln("reload-check:", err); return false }
    for i in 0 ..< steps { sim_step(&ref, smoke_input(i)) }
    want_pos, want_steps := ref.player.pos, ref.steps
    sim_destroy(&ref)

    Size :: proc() -> int
    Init :: proc(s: ^Sim) -> bool
    Step :: proc(s: ^Sim, step: int)
    Each :: proc(s: ^Sim)
    a, ok_a := ve.game_lib_load(a_path)
    if !ok_a { fmt.eprintln("reload-check: cannot load", a_path); return false }
    defer ve.game_lib_unload(&a)
    b, ok_b := ve.game_lib_load(b_path)
    if !ok_b { fmt.eprintln("reload-check: cannot load", b_path); return false }
    defer ve.game_lib_unload(&b)
    sym :: proc(l: ve.Game_Lib, name: string) -> rawptr {
        p := ve.game_lib_symbol(l, name)
        if p == nil { fmt.eprintln("reload-check: missing export", name) }
        return p
    }
    size_a, size_b := sym(a, "game_sim_size"), sym(b, "game_sim_size")
    init_a, step_a, step_b := sym(a, "game_sim_init"), sym(a, "game_sim_step"), sym(b, "game_sim_step")
    reloaded_b, destroy_b := sym(b, "game_sim_reloaded"), sym(b, "game_sim_destroy")
    ver_a, ver_b := sym(a, "game_code_version"), sym(b, "game_code_version")
    if size_a == nil || size_b == nil || init_a == nil || step_a == nil || step_b == nil || reloaded_b == nil || destroy_b == nil || ver_a == nil || ver_b == nil { return false }
    if (Size)(size_a)() != size_of(Sim) || (Size)(size_b)() != size_of(Sim) { fmt.eprintln("reload-check: Sim layout differs"); return false }

    // the state lives here, in host memory, across the swap
    s := new(Sim)
    defer free(s)
    if !(Init)(init_a)(s) { return false }
    half := steps / 2
    for i in 0 ..< half { (Step)(step_a)(s, i) }
    (Each)(reloaded_b)(s)
    for i in half ..< steps { (Step)(step_b)(s, i) }
    got_pos, got_steps := s.player.pos, s.steps
    (Each)(destroy_b)(s)
    va, vb := (Size)(ver_a)(), (Size)(ver_b)()
    ok := got_pos == want_pos && got_steps == want_steps && va != vb
    fmt.printfln("RELOAD __NAME__ code %d -> %d at step %d of %d, state kept: pos=(%.2f, %.2f, %.2f) steps=%d %s",
        va, vb, half, steps, got_pos.x, got_pos.y, got_pos.z, got_steps, ok ? "OK" : "FAIL")
    return ok
}
