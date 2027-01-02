package tactics3d

// "Ashfall Yard": a 3D squad tactics battle (cover shooter) on the engine's
// squad tactics layer. Four Wardens against four Reavers in a ruined yard:
// half cover (low walls, crates: breakable) and full cover (broken walls),
// flanks, two raised terraces, hit chance from aim, cover, range and height,
// two action points, overwatch and reaction fire, one grenade each that
// blows cover away (stray shots chip it too). Every hit is confirmed
// against the yard's geometry with a hitscan. Realistic look: PBR surfaces
// generated in code, cascaded shadows, sky, fog and grade (the engine looks).
//
//   tactics3d --seed N               headless: AI vs AI to the end, invariants,
//                                    rerun hash, mid-battle save / load replay,
//                                    the intro played through and skipped
//   tactics3d --intro-check          headless: the intro alone (intro.odin)
//   tactics3d --seed N --shot F.ppm  one frame offscreen (SDL_VIDEODRIVER=offscreen)
//             [--phase N] [--size WxH] [--look NAME] [--view overview|action]
//             [--menu title|pause|settings|controls] [--intro SECONDS]
//             [--quality-readout] [--gi on|off] [--refl on|off]
//             [--tier low|medium|high] [--view deck]
//             [--bench FRAMES [--tier-cycle N]]  averages over FRAMES frames
//             after a warm-up (frame, GPU, GI update and capture ms); the
//             cycle rotates the probe tier every N frames
//   tactics3d [--seed N]             play the Wardens in a window: the intro
//                                    (Esc / pad B skips), the title; Esc menu,
//                                    F3 the auto quality readout
//
// Prints one TACTICS3D line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Ashfall Yard"
LOOK :: "neutral_day"
SAVE_AT :: 6 // phase of the headless save / load replay

// What was built in Studio's Level tab: the pieces and terrain of the scene the
// game was started with (docs/LEVEL-TOOLS.md). Empty without any.
studio_level: ve.Scene_Level

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot, look, view := "", LOOK, "overview"
    phase := 5
    shot_menu := -1
    width, height := i32(1280), i32(720)
    headless := false
    shot_intro := f32(-1)
    phase_set := false
    show_quality := false
    // probe GI and the live probe default from the render settings (scenes/main.vscene.json; engine render_settings.odin)
    rs := ve.render_settings_load_args(os.args)
    gi, refl := rs.gi, rs.reflections
    bench := 0
    tier_cycle := 0
    tier := QUALITY
    args := os.args[1:]
    studio_level = ve.scene_level_load_args(os.args)
    for i := 0; i < len(args); i += 1 {
        a := args[i]
        has := i + 1 < len(args)
        switch {
        case a == "--seed" && has: i += 1; seed = u64(num(args[i])); headless = true
        case a == "--shot" && has: i += 1; shot = args[i]
        case a == "--menu" && has:
            i += 1
            page, ok := ve.game_menu_page_from_string(args[i])
            if !ok { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case a == "--phase" && has: i += 1; phase = num(args[i]); phase_set = true
        case a == "--look" && has: i += 1; look = args[i]
        case a == "--view" && has: i += 1; view = args[i]
        case a == "--play": headless = false
        case a == "--intro" && has: i += 1; v, _ := strconv.parse_f64(args[i]); shot_intro = f32(v)
        case a == "--quality-readout": show_quality = true
        case a == "--bench" && has: i += 1; bench = num(args[i])
        case a == "--tier-cycle" && has: i += 1; tier_cycle = num(args[i])
        case a == "--gi" && has: i += 1; gi = args[i] != "off"
        case a == "--refl" && has: i += 1; refl = args[i] != "off"
        case ve.render_settings_flag(a) && has: i += 1 // --quality / --scene: render_settings_load_args (render.odin)
        case a == "--tier" && has:
            i += 1
            q, ok := ve.r3d_quality_from_name(args[i])
            if !ok { fmt.eprintln("--tier: low, medium, high or epic"); os.exit(2) }
            tier = q
        case a == "--intro-check":
            line, ok := intro_check()
            fmt.printfln("TACTICS3D %s", line)
            os.exit(ok ? 0 : 1)
        case a == "--size" && has:
            i += 1
            if wh := strings.split(args[i], "x", context.temp_allocator); len(wh) == 2 {
                width, height = i32(num(wh[0])), i32(num(wh[1]))
            }
        case:
            fmt.eprintln("usage: tactics3d [--seed N] [--intro-check] [--shot FILE.ppm [--phase N] [--size WxH] [--look NAME] [--view overview|action] [--menu title|pause|settings|controls] [--intro SECONDS] [--quality-readout] [--gi on|off] [--refl on|off] [--tier low|medium|high] [--bench FRAMES [--tier-cycle N]]] [--play] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if shot_intro >= 0 && !phase_set { phase = 0 } // the intro plays before the first move
    if len(shot) > 0 || !headless {
        os.exit(run_window(width, height, seed, shot, phase, look, view, shot_menu, shot_intro, show_quality, gi, refl, tier, bench, tier_cycle) ? 0 : 1)
    }
    os.exit(headless_check(seed) ? 0 : 1)
}

// AI vs AI to the end twice (hash-identical), then again with a save at
// SAVE_AT loaded into a fresh battle that must finish the same way.
headless_check :: proc(seed: u64) -> bool {
    a, b, c: Sim
    sim_init(&a, seed); defer sim_destroy(&a)
    winner := sim_play(&a)
    sim_init(&b, seed); defer sim_destroy(&b)
    sim_play(&b)
    rerun := ve.squad_battle_hash(&a.b) == ve.squad_battle_hash(&b.b)
    // save mid-battle, load into a fresh sim, play out
    sim_init(&c, seed); defer sim_destroy(&c)
    sim_play(&c, SAVE_AT)
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_save(&c, &w)
    d: Sim
    sim_init(&d, seed); defer sim_destroy(&d)
    loaded := sim_load(&d, w.buf[:])
    sim_play(&d)
    replay := loaded && ve.squad_battle_hash(&d.b) == ve.squad_battle_hash(&a.b)
    survivors := 0
    for u in a.b.units { if u.alive { survivors += 1 } }
    intro, intro_ok := intro_check()
    ok := winner >= 0 && rerun && replay && len(a.bad) == 0 && len(d.bad) == 0 && a.b.turn.round <= 60 && intro_ok
    fmt.printfln("TACTICS3D seed=%d winner=%s rounds=%d phases=%d shots=%d hits=%d crits=%d reactions=%d blasts=%d cover_hits=%d cover_broken=%d survivors=%d hash=%x rerun_match=%v save_replay=%v %s%s",
        seed, winner >= 0 ? TEAM_NAMES[winner] : "none", a.b.turn.round, a.phases, a.b.shots, a.b.hits, a.b.crits, a.b.reactions,
        a.b.blasts, a.b.cover_hits, a.broken, survivors, ve.squad_battle_hash(&a.b), rerun, replay, intro, ok ? "" : " FAIL")
    for m in a.bad { fmt.eprintln("  invariant:", m) }
    for m in d.bad { fmt.eprintln("  invariant (after load):", m) }
    return ok
}

num :: proc(s: string) -> int { v, _ := strconv.parse_int(s); return v }
