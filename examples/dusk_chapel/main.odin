package dusk_chapel

// Dusk Chapel: a 3D vertical slice on Void Engine (made from the engine's
// templates/game). A knight crosses a meadow at dusk, fights the chapel's
// guardian, and takes the relic from the altar.
//
//   ./dusk_chapel                 play (WASD / left stick, Shift run, F or J / pad B attack,
//                                 Space jump, Q/E turn the camera, F5 save, F9 load, Esc quit)
//   ./dusk_chapel --smoke 2400    headless: an autopilot plays the slice (fight, enter, take the
//                                 relic), checks it and a mid-run save/load replay
//   ./dusk_chapel --shot out.ppm  render one frame to a PPM and exit (--at fight|chapel|altar|relic)
//   ./dusk_chapel --showcase DIR  a scripted fight with the guardian (guard, swings, hit
//                                 reactions, its death), every step saved as DIR/f_NNNNN.ppm
//   ./dusk_chapel --size 1600x900
//   ./dusk_chapel --hot           take the game code from game.so and reload it when rebuilt (make hot, hot.odin)
//   ./dusk_chapel --reload-check A.so B.so          hot reload without a window (make reload-check)
//   ./dusk_chapel --hot-check A.so B.so out.ppm     autopilot on A.so, reload B.so mid-fight, shoot (make hot-check)
//
// Layout: game.odin = simulation (headless, deterministic; level in
// scenes/level.vscene.json), render.odin = drawing, animation, sound and HUD,
// assets/ = fetched (tools/fetch_assets.py) and generated (tools/gen_chapel.py) files.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Dusk Chapel"

// Rendering: a named look (the engine's docs/RENDERING-LOOK.md) and a quality tier.
LOOK :: "templar_dusk"
QUALITY :: ve.R3D_Quality.Medium

CONTROLS :: `
move_up: W UP PAD_DPAD_UP
move_down: S DOWN PAD_DPAD_DOWN
move_left: A LEFT PAD_DPAD_LEFT
move_right: D RIGHT PAD_DPAD_RIGHT
run: LSHIFT PAD_X
jump: SPACE PAD_A
attack: F J PAD_B
attack_back: G K
attack_over: T I
attack_thrust: V L
guard: R PAD_Y
turn_left: Q PAD_LEFTSHOULDER
turn_right: E PAD_RIGHTSHOULDER
quit: ESCAPE PAD_BACK
save: F5
load: F9
nav_debug: F3
entity_labels: F4
`

main :: proc() {
    // As game.so (hot reload) the runtime calls main when the library is
    // loaded; the host is already running, so there is nothing to start.
    when ODIN_BUILD_MODE == .Dynamic { return }
    smoke := 0
    shot, at := "", ""
    nav, labels, hot := false, false, false
    showcase := ""
    reload_a, reload_b, hot_a, hot_b := "", "", "", ""
    width, height: i32 = 1280, 720
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--smoke" && i + 1 < len(args):
            i += 1; smoke, _ = strconv.parse_int(args[i])
        case args[i] == "--shot" && i + 1 < len(args):
            i += 1; shot = args[i]
        case args[i] == "--nav":
            nav = true
        case args[i] == "--no-bake":
            no_bake = true
        case args[i] == "--ents":
            labels = true
        case args[i] == "--hot":
            hot = true
        case args[i] == "--reload-check" && i + 2 < len(args):
            reload_a, reload_b = args[i + 1], args[i + 2]
            i += 2
        case args[i] == "--hot-check" && i + 3 < len(args):
            hot_a, hot_b, shot = args[i + 1], args[i + 2], args[i + 3]
            i += 3
        case args[i] == "--showcase" && i + 1 < len(args):
            i += 1; showcase = args[i]
        case args[i] == "--at" && i + 1 < len(args):
            i += 1; at = args[i]
        case args[i] == "--size" && i + 1 < len(args):
            i += 1
            parts := strings.split(args[i], "x", context.temp_allocator)
            if len(parts) == 2 {
                w, _ := strconv.parse_int(parts[0]); h, _ := strconv.parse_int(parts[1])
                width, height = i32(w), i32(h)
            }
        case:
            fmt.eprintln("usage: dusk_chapel [--smoke N] [--shot FILE.ppm [--at fight|chapel|altar|relic|nav|overview]] [--size WxH] [--showcase DIR] [--nav] [--ents] [--no-bake] [--hot] [--reload-check A.so B.so] [--hot-check A.so B.so FILE.ppm]")
            os.exit(2)
        }
    }
    if !ve.game_enter_dir("assets") {
        fmt.eprintln("dusk_chapel: assets/ not found next to the executable or in the working directory")
        os.exit(1)
    }
    if smoke > 0 { os.exit(run_smoke(smoke) ? 0 : 1) }
    if len(reload_a) > 0 { os.exit(run_reload_check(reload_a, reload_b, 1200) ? 0 : 1) }
    if len(hot_a) > 0 { os.exit(run_window(width, height, shot, "fight", false, false, true, hot_a, hot_b) ? 0 : 1) }
    if len(showcase) > 0 { os.exit(run_window(width, height, "", "", showcase = showcase) ? 0 : 1) }
    run_window(width, height, shot, at, nav || at == "nav", labels, hot)
}

// The smoke autopilot: a deterministic function of the simulation state, so a
// replay from a save produces the same input. Fight the guardian, then walk
// through the door up the aisle to the altar.
AUTOPILOT_ROUTE :: [?][3]f32{{0, 0, 3.5}, {0, 0, -1}, {0, 0, -12}, {0, 0, -18.3}}

// The autopilot fences with the engine's duel brain (a better hand than the
// guardian: it reads more blows and parries more of them).
AUTOPILOT_SKILL, AUTOPILOT_PARRY, AUTOPILOT_AGGRESSION :: f32(0.9), f32(0.5), f32(1.1)
AUTOPILOT_SEED :: u64(0x70696C67) // "pilg"

Autopilot :: struct { leg: int, fence: ve.Duel_Brain, fencing: bool }

autopilot_input :: proc(s: ^Sim, a: ^Autopilot) -> (in_: Sim_Input) {
    p := &s.player
    if p.hp.dead { return }
    if !a.fencing { a.fence = ve.duel_brain_make(AUTOPILOT_SEED, AUTOPILOT_SKILL, AUTOPILOT_PARRY, AUTOPILOT_AGGRESSION); a.fencing = true }
    if !s.foe.hp.dead {
        d := s.foe.body.pos - p.body.pos
        dist := linalg.length(d.xz)
        if dist > 2.4 {
            in_.move_world = {d.x, 0, d.z}
            in_.run = dist > 4
            return
        }
        it := ve.duel_brain_step(&a.fence, &p.duel, &s.foe.duel, dist, STEP)
        in_.attack, in_.attack_dir = it.attack, it.dir
        in_.guard, in_.guard_side = it.guard, it.side
        if abs(it.advance) > 0.01 && dist > 1e-3 { in_.move_world = [3]f32{d.x, 0, d.z} / dist * it.advance }
        return
    }
    if relic_taken(s) { return }
    route := AUTOPILOT_ROUTE
    for a.leg < len(route) {
        d := route[a.leg] - p.body.pos
        if linalg.length(d.xz) > 0.5 { in_.move_world = {d.x, 0, d.z}; in_.run = a.leg < 2; break }
        a.leg += 1
    }
    return
}

run_smoke :: proc(steps: int) -> bool {
    s: Sim
    if err := sim_init(&s); len(err) > 0 { fmt.eprintln("dusk_chapel:", err); return false }
    defer sim_destroy(&s)
    ap: Autopilot
    half := steps / 2
    saved: Sim_Snapshot
    saved_ap: Autopilot
    swings, hits_taken, foe_died_at, relic_at := 0, 0, -1, -1
    for i in 0 ..< steps {
        if i == half { saved = smoke_save(&s); saved_ap = ap }
        sim_step(&s, autopilot_input(&s, &ap))
        when #config(DUEL_DEBUG, false) {
            if !s.foe.hp.dead && (i % 10 == 0 || s.events & {.Hit_Foe, .Hit_Player, .Blocked, .Foe_Blocked, .Parried, .Foe_Parried, .Guard_Broken, .Glance} != {}) && linalg.length((s.player.body.pos - s.foe.body.pos).xz) < 4 {
                pd, fd := &s.player.duel, &s.foe.duel
                fmt.printfln("DUEL t=%.2f d=%.2f P %v %v/%v st=%.0f | F %v %v/%v st=%.0f | %v hp %.0f/%.0f", f32(i) * STEP, linalg.length((s.player.body.pos - s.foe.body.pos).xz),
                    pd.state, pd.dir, pd.guard, pd.stamina, fd.state, fd.dir, fd.guard, fd.stamina, s.events, s.player.hp.hp, s.foe.hp.hp)
            }
        }
        if .Swing in s.events { swings += 1 }
        if .Hit_Player in s.events { hits_taken += 1 }
        if .Foe_Died in s.events { foe_died_at = i }
        if .Pickup in s.events { relic_at = i }
        p := s.player.body.pos
        if p.y < -3 || abs(p.x) > 78 || abs(p.z) > 78 { fmt.eprintln("SMOKE: player left the level at step", i); return false }
    }
    ok := s.foe.hp.dead && relic_taken(&s) && s.deaths == 0
    if !s.nav_ok { ok = false; fmt.eprintln("SMOKE: navmesh build failed") }
    // the relic's behaviours (scene prop "behaviour") ran and every name resolved
    relic_yaw := ve.ent_transform(&s.ents, s.relic_ent).local.rot_deg.y
    behaviours_ok := len(s.behaviours.missing) == 0 && ve.ent_behaviour_has(&s.ents, s.relic_ent, "spin") && abs(relic_yaw - math.mod(23 * s.time, 360)) < 0.01
    if !behaviours_ok { ok = false; fmt.eprintln("SMOKE: entity behaviours did not run", s.behaviours.missing[:], relic_yaw) }
    end_pos, end_hp, end_foe, end_relic := s.player.body.pos, s.player.hp.hp, s.foe.hp.hp, relic_taken(&s)
    end_ap := ap
    ap = saved_ap
    if !smoke_load_and_replay(&s, saved, half, steps, &ap) || s.player.body.pos != end_pos || s.player.hp.hp != end_hp ||
       s.foe.hp.hp != end_foe || relic_taken(&s) != end_relic || ap != end_ap {
        ok = false
        fmt.eprintln("SMOKE: save/load replay diverged")
    }
    pd, fd := &s.player.duel, &s.foe.duel
    fmt.printfln("SMOKE duel blows=%d/%d hits=%d/%d glances=%d/%d blocks=%d/%d parries=%d/%d ripostes=%d/%d breaks=%d/%d (player/guardian)",
        pd.blows, fd.blows, fd.hits, pd.hits, fd.glances, pd.glances, pd.blocks, fd.blocks, pd.parries, fd.parries, pd.ripostes, fd.ripostes, pd.breaks, fd.breaks)
    fmt.printfln("SMOKE dusk_chapel steps=%d swings=%d foe_down=%.1f s relic=%.1f s hp=%.0f hits_taken=%d deaths=%d pos=(%.1f, %.1f, %.1f) %s",
        s.steps, swings, f32(foe_died_at + 1) * STEP, f32(relic_at + 1) * STEP, s.player.hp.hp, hits_taken, s.deaths,
        s.player.body.pos.x, s.player.body.pos.y, s.player.body.pos.z, ok ? "OK" : "FAIL")
    t1 := nav_trial()
    t2 := nav_trial()
    if !t1.ok || t1 != t2 { ok = false; fmt.eprintln("SMOKE: nav trial failed or was not deterministic", t1, t2) }
    fmt.printfln("SMOKE entities=%d behaviours=%d relic_yaw=%.1f %s", s.ents.ecs.alive, ve.ecs_count(&s.ents.ecs, ve.Ent_Behaviours), relic_yaw, behaviours_ok ? "OK" : "FAIL")
    fmt.printfln("SMOKE nav polys=%d cached=%v/%v trial: corners=%d path=%.1f m reached=%.2f s foe=(%.2f, %.2f) %s",
        len(s.nav.polys), s.nav_cached, t2.cached, t1.corners, t1.length, f32(t1.steps) * STEP, t1.end.x, t1.end.z, t1.ok && t1 == t2 ? "OK" : "FAIL")
    return ok
}

// Nav trial: the player waits behind Boulder 1 and the guardian, straight in
// front of the boulder, has to path around it to reach striking range. Run
// twice (the second build comes from the cache) and both runs must match.
NAV_TRIAL_FOE :: [3]f32{-6, 0, 10.5}
NAV_TRIAL_PLAYER :: [3]f32{-6, 0, 17.5}

Nav_Trial :: struct { ok, cached: bool, corners, steps: int, length: f32, end: [3]f32 }

nav_trial :: proc() -> (t: Nav_Trial) {
    s: Sim
    if err := sim_init(&s); len(err) > 0 { return }
    defer sim_destroy(&s)
    t.cached = s.nav_cached
    foe, player := NAV_TRIAL_FOE, NAV_TRIAL_PLAYER
    foe.y, player.y = ground_height(foe.x, foe.z), ground_height(player.x, player.z)
    ve.r3d_kcc_place(&s.foe.body, &s.world, foe)
    ve.r3d_kcc_place(&s.player.body, &s.world, player)
    for i in 0 ..< 600 {
        sim_step(&s, {})
        if t.corners == 0 && len(s.foe_path) > 0 {
            t.corners = len(s.foe_path)
            t.length = ve.nav_path_length(s.foe_path[:])
        }
        if linalg.length((s.player.body.pos - s.foe.body.pos).xz) <= s.brain.attack_range + 0.05 || s.brain.state == .Attack {
            t.steps = i + 1
            t.end = s.foe.body.pos
            // a path that bends around the boulder, walked in about its length at chase speed
            t.ok = t.corners >= 3 && t.steps < 300
            return
        }
    }
    return
}

// Save/load check for --smoke: a save written to disk mid-run, loaded back and
// replayed with the same input must end exactly where the run ended.
Sim_Snapshot :: struct { dir: string }

smoke_save :: proc(s: ^Sim) -> Sim_Snapshot {
    tmp, _ := os.temp_directory(context.temp_allocator)
    dir := fmt.tprintf("%s/dusk_chapel-smoke", tmp)
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_save(s, &w)
    if ve.save_write(dir, "smoke", SAVE_MAGIC, SAVE_VERSION, "smoke", w.buf[:]) != .None { return {} }
    return {dir = dir}
}

smoke_load_and_replay :: proc(s: ^Sim, snap: Sim_Snapshot, from, to: int, ap: ^Autopilot) -> bool {
    if len(snap.dir) == 0 { return false }
    defer os.remove_all(snap.dir)
    slot, err := ve.save_read(snap.dir, "smoke", SAVE_MAGIC)
    if err != .None { return false }
    defer ve.save_slot_destroy(&slot)
    if slot.version != SAVE_VERSION || !sim_load(s, slot.payload) { return false }
    for _ in from ..< to { sim_step(s, autopilot_input(s, ap)) }
    return true
}

// Shots: run the autopilot to a moment of the slice, headless, then render it.
shot_prepare :: proc(s: ^Sim, at: string) {
    if at == "nav" { // the nav trial, halfway around the boulder
        foe, player := NAV_TRIAL_FOE, NAV_TRIAL_PLAYER
        foe.y, player.y = ground_height(foe.x, foe.z), ground_height(player.x, player.z)
        ve.r3d_kcc_place(&s.foe.body, &s.world, foe)
        ve.r3d_kcc_place(&s.player.body, &s.world, player)
        for _ in 0 ..< 45 { sim_step(s, {}) }
        return
    }
    ap: Autopilot
    for i in 0 ..< 3600 {
        switch at {
        case "fight": if s.foe.duel.state == .Strike || (s.player.duel.state == .Strike && s.foe.hp.hp < FOE_HP) { return }
        case "chapel": if s.foe.hp.dead && s.player.body.pos.z < -6 { return }
        case "altar": if s.player.body.pos.z < -14 { return }
        case "relic": if relic_taken(s) { return }
        case: return
        }
        sim_step(s, autopilot_input(s, &ap))
        _ = i
    }
    _ = math.PI
}
