package physics3d

// "Topple": a small physics game on the engine's rigid bodies (rigid3d +
// rigid3d_shapes). A launcher faces a stand of crates, logs and orange target
// blocks; aim, hold fire to charge, let go to launch a heavy iron ball. Four
// shots a level; knock every target off the stand (below its top or off its
// footprint) to clear the level, clear all three to win; run out of shots
// with targets standing and you lose.
//
//   physics3d                    play in a window: the title, then the levels.
//   physics3d --seed N           headless: the rigid-body invariants (below)
//                                and the scripted input check (a good player
//                                wins, Play again, a bad player loses, back to
//                                the title), each run twice for identical hashes.
//   physics3d --input-check      headless: only the scripted input check.
//   physics3d --check            headless: the demo scene's stacks stand and
//                                sleep before the throw, the tower falls after
//                                it, nothing sinks or explodes, and a second run
//                                ends bit for bit the same.
//   physics3d --shot out.ppm [--size WxH] [--menu title|pause|settings|controls]
//             [--result win|lose|draw]   one frame offscreen (SDL_VIDEODRIVER=offscreen)
//   physics3d --shot out.ppm --at SECONDS   the demo scene at that time.
//   physics3d --lab hulls|joints|trigger|ccd [--shot out.ppm --at SECONDS]
//                                the rigid-body lab (genre Phase 4, lab.odin).
//   physics3d --lab-check        headless: every lab scene twice, checked.
// Prints one PHYSICS3D line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Topple"

Check :: struct {
    asleep_before, bodies_before: int,
    tower_drift:                 f32,
    toppled, asleep_end, sunk:   int,
    finite:                      bool,
    hash:                        u64,
    total:                       int,
}

run_check :: proc() -> (c: Check) {
    s: Scene
    scene_init(&s)
    defer scene_destroy(&s)
    c.finite = true
    for s.time < 8 {
        if !s.thrown && s.time + STEP >= THROW_AT && c.bodies_before == 0 {
            // the stacks (crates and logs) stand still and sleep; loose stones may still roll
            for &b, i in s.bodies.bodies {
                if s.kinds[i] != .Crate && s.kinds[i] != .Log { continue }
                c.bodies_before += 1
                if b.sleeping { c.asleep_before += 1 }
            }
            top := s.bodies.bodies[s.tower[7]].pos
            c.tower_drift = linalg.length(top.xz - {-1.5, 0})
        }
        scene_step(&s)
        for &b in s.bodies.bodies {
            if !(abs(b.pos.x) < 1e6 && abs(b.pos.y) < 1e6 && abs(b.pos.z) < 1e6) { c.finite = false }
        }
    }
    for i in s.tower {
        b := &s.bodies.bodies[i]
        if linalg.length(b.pos.xz - {-1.5, 0}) > 0.5 { c.toppled += 1 }
    }
    for &b, i in s.bodies.bodies {
        if b.sleeping { c.asleep_end += 1 }
        floor := s.kinds[i] == .Crate ? CRATE * 0.9 : b.radius * 0.9
        if b.pos.y < floor * 0.5 { c.sunk += 1 }
    }
    c.hash = scene_hash(&s)
    c.total = len(s.bodies.bodies)
    return
}

// The demo scene's invariants; prints the PHYSICS3D fields.
demo_check :: proc() -> (ok: bool, line: string) {
    a := run_check()
    b := run_check()
    ok = a.finite && a.asleep_before == a.bodies_before && a.tower_drift < 0.02 && a.toppled >= 3 && a.sunk == 0 && a.hash == b.hash
    line = fmt.tprintf("bodies=%d stacks_asleep_before_throw=%d/%d tower_drift=%.1f mm toppled=%d/8 asleep_at_8s=%d sunk=%d deterministic=%v",
        a.total, a.asleep_before, a.bodies_before, a.tower_drift * 1000, a.toppled, a.asleep_end, a.sunk, a.hash == b.hash)
    return
}

// The input check twice: both runs must agree.
input_check_line :: proc(seed: u64) -> (ok: bool, line: string) {
    a := input_check(seed)
    b := input_check(seed)
    ok = a.ok && b.ok && a.hash == b.hash
    why := a.why
    if a.ok && !b.ok { why = b.why }
    if a.ok && b.ok && a.hash != b.hash { why = "input check rerun differs" }
    line = fmt.tprintf("input_check=%s,%s restarts=%d levels=%d/%d good_shots=%d frames=%d play_hash=%x rerun_match=%v%s%s",
        ve.game_outcome_name(a.first), ve.game_outcome_name(a.second), a.restarts, a.levels, len(LEVELS), a.shots, a.frames, a.hash, a.hash == b.hash,
        len(why) > 0 ? " why=" : "", why)
    return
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
    check, only_input, headless, labcheck := false, false, false, false
    lab := ""
    seed := u64(1)
    shot := ""
    at: f32 = -1
    shot_menu := -1
    shot_result := ve.Game_Outcome.None
    width, height: i32 = 1280, 720
    args := os.args
    studio_level = ve.scene_level_load_args(os.args)
    for i := 1; i < len(args); i += 1 {
        has := i + 1 < len(args)
        switch {
        case args[i] == "--check": check = true
        case args[i] == "--input-check": only_input = true
        case args[i] == "--lab-check": labcheck = true
        case args[i] == "--lab" && has:
            i += 1
            lab = args[i]
            known := false
            for n in LAB_NAMES { if n == lab { known = true } }
            if !known { fmt.eprintln("--lab: hulls, joints, trigger or ccd"); os.exit(2) }
        case args[i] == "--seed" && has: i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--shot" && has: i += 1; shot = args[i]
        case ve.render_settings_flag(args[i]) && has: i += 1 // --gi / --refl / --quality / --scene: render_settings_load_args
        case args[i] == "--at" && has: i += 1; v, _ := strconv.parse_f32(args[i]); at = max(v, 0)
        case args[i] == "--menu" && has:
            i += 1
            page, ok := ve.game_menu_page_from_string(args[i])
            if !ok { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case args[i] == "--result" && has:
            i += 1
            o, ok := ve.game_outcome_from_string(args[i])
            if !ok { fmt.eprintln("--result: win, lose or draw"); os.exit(2) }
            shot_result = o
        case args[i] == "--size" && has:
            i += 1
            parts := strings.split(args[i], "x", context.temp_allocator)
            if len(parts) == 2 {
                w, _ := strconv.parse_int(parts[0]); h, _ := strconv.parse_int(parts[1])
                width, height = i32(w), i32(h)
            }
        case:
            fmt.eprintln("usage: physics3d [--seed N] [--input-check] [--check] [--lab-check] [--lab hulls|joints|trigger|ccd] [--shot FILE.ppm [--size WxH] [--menu title|pause|settings|controls] [--result win|lose|draw] [--at SECONDS]] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if labcheck {
        ok, line := lab_check()
        fmt.printfln("LAB %s %s", line, ok ? "OK" : "FAIL")
        os.exit(ok ? 0 : 1)
    }
    if check {
        ok, line := demo_check()
        lok, lline := lab_check()
        fmt.printfln("PHYSICS3D %s %s", line, ok ? "OK" : "FAIL")
        fmt.printfln("LAB %s %s", lline, lok ? "OK" : "FAIL")
        os.exit(ok && lok ? 0 : 1)
    }
    if only_input {
        ok, line := input_check_line(seed)
        fmt.printfln("PHYSICS3D seed=%d %s %s", seed, line, ok ? "OK" : "FAIL")
        os.exit(ok ? 0 : 1)
    }
    if len(shot) > 0 || !headless || len(lab) > 0 {
        run_window(width, height, seed, shot, at, shot_menu, shot_result, lab)
        os.exit(0)
    }
    dok, dline := demo_check()
    iok, iline := input_check_line(seed)
    lok, lline := lab_check()
    ok := dok && iok && lok
    fmt.printfln("PHYSICS3D seed=%d %s %s %s", seed, dline, iline, ok ? "OK" : "FAIL")
    fmt.printfln("LAB %s %s", lline, lok ? "OK" : "FAIL")
    os.exit(ok ? 0 : 1)
}
