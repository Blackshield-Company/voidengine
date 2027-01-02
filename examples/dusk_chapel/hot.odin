package dusk_chapel

// Hot reload of the game code (Linux): `make hot` builds this package twice,
// as the game and as game.so, and starts the game with --hot. The running game
// takes its code from game.so; rebuild it (`make game.so` in another
// terminal) and the next frame runs the new code on the same state: the
// simulation, entities, camera, GPU resources and sounds stay as they were.
// When Game changes size (a field added or removed) the old code shuts down
// and the new one starts fresh instead.
//
// What survives: everything in Game (host memory). What the new code must
// redo: anything that lives in package variables or points into the code
// (sim_rebind: the behaviour registry's procs).
//
// --reload-check A.so B.so (make reload-check): the autopilot plays on library
// A, swaps to B halfway, and must end exactly where a straight run ends.
// --hot-check A.so B.so out.ppm (make hot-check): the same in the window, mid-fight.

import "core:fmt"
import ve "voidengine:core"

// Set by -define:HOT_CODE_VERSION=N (the checks build 1 and 2).
HOT_CODE_VERSION :: #config(HOT_CODE_VERSION, 1)

@(export)
game_memory_size :: proc() -> int { return size_of(Game) }

// Called on the new code instead of game_shutdown + game_init when Game kept its size.
@(export)
game_hot_reloaded :: proc(e: ^ve.Engine) {
    ve.engine_game_module_attach(e)
    g := cast(^Game)e.user_data
    sim_rebind(&g.sim)
    g.code_version = HOT_CODE_VERSION
    ve.ui_notice_push(&g.notices, fmt.tprintf("Code reloaded (%d)", e.hot_reloads), 3)
}

// --hot-check, on the shot frame: two loads, the second build running, one
// step per frame, the knights and the relic where a straight run puts them.
hot_check_report :: proc(g: ^Game) {
    ref: Sim
    if err := sim_init(&ref); len(err) > 0 { fmt.eprintln("hot-check:", err); return }
    ap: Autopilot
    for _ in 0 ..< g.sim.steps { sim_step(&ref, autopilot_input(&ref, &ap)) }
    same := ref.player.body.pos == g.sim.player.body.pos && ref.foe.body.pos == g.sim.foe.body.pos &&
        ref.foe.hp.hp == g.sim.foe.hp.hp && ve.ent_world(&ref.ents, ref.relic_ent) == ve.ent_world(&g.sim.ents, g.sim.relic_ent)
    sim_destroy(&ref)
    g.hot_ok = g.e.hot_reloads == 2 && g.code_version == 2 && g.sim.steps == g.frames && same &&
        len(g.sim.behaviours.missing) == 0
    fmt.printfln("HOT dusk_chapel reloads=%d code=%d frames=%d steps=%d foe_hp=%.0f pos=(%.2f, %.2f, %.2f) %s",
        g.e.hot_reloads, g.code_version, g.frames, g.sim.steps, g.sim.foe.hp.hp,
        g.sim.player.body.pos.x, g.sim.player.body.pos.y, g.sim.player.body.pos.z, g.hot_ok ? "OK" : "FAIL")
}

// ---- headless check (--reload-check) ----

@(export)
game_code_version :: proc() -> int { return HOT_CODE_VERSION }

@(export)
game_sim_size :: proc() -> int { return size_of(Sim) }

@(export)
game_sim_init :: proc(s: ^Sim) -> bool { return len(sim_init(s)) == 0 }

@(export)
game_sim_step :: proc(s: ^Sim, ap: ^Autopilot) { sim_step(s, autopilot_input(s, ap)) }

@(export)
game_sim_reloaded :: proc(s: ^Sim) { sim_rebind(s) }

@(export)
game_sim_destroy :: proc(s: ^Sim) { sim_destroy(s) }

// The autopilot on library A, then on library B from steps/2, against a
// straight run of this build: same end state, behaviours still resolving, and
// B reports another code version than A.
run_reload_check :: proc(a_path, b_path: string, steps: int) -> bool {
    ref: Sim
    if err := sim_init(&ref); len(err) > 0 { fmt.eprintln("reload-check:", err); return false }
    ref_ap: Autopilot
    for _ in 0 ..< steps { sim_step(&ref, autopilot_input(&ref, &ref_ap)) }
    want_pos, want_foe, want_steps := ref.player.body.pos, ref.foe.hp.hp, ref.steps
    want_relic := ve.ent_world(&ref.ents, ref.relic_ent)
    sim_destroy(&ref)

    Size :: proc() -> int
    Init :: proc(s: ^Sim) -> bool
    Step :: proc(s: ^Sim, ap: ^Autopilot)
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
    ap: Autopilot
    if !(Init)(init_a)(s) { return false }
    half := steps / 2
    for _ in 0 ..< half { (Step)(step_a)(s, &ap) }
    (Each)(reloaded_b)(s)
    for _ in half ..< steps { (Step)(step_b)(s, &ap) }
    got_pos, got_foe, got_steps := s.player.body.pos, s.foe.hp.hp, s.steps
    got_relic := ve.ent_world(&s.ents, s.relic_ent)
    missing := len(s.behaviours.missing)
    (Each)(destroy_b)(s)
    va, vb := (Size)(ver_a)(), (Size)(ver_b)()
    ok := got_pos == want_pos && got_foe == want_foe && got_steps == want_steps && got_relic == want_relic && missing == 0 && va != vb
    fmt.printfln("RELOAD dusk_chapel code %d -> %d at step %d of %d, state kept: foe_hp=%.0f pos=(%.2f, %.2f, %.2f) steps=%d %s",
        va, vb, half, steps, got_foe, got_pos.x, got_pos.y, got_pos.z, got_steps, ok ? "OK" : "FAIL")
    return ok
}
