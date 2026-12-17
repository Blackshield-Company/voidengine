package farm

// Farming / life-sim starter (2D genre kit, genre Phase 5): Brightacre.
// Till, plant, water and harvest through three seasons of seven days; ship
// the harvest for gold; reach the gold goal before the morning of day 21.
// Time, seasons and weather come from the engine's environment kit
// (env_time.odin, env_weather.odin): the day-night tint and the lamps
// (light2d), rain and snow over the view, rain that waters the crops,
// rain and wind beds through the mixer. Sleeping saves the farm (save.odin).
// Engine systems: env (clock, calendar, sky, weather), light2d, game_flow
// (round, result screen, scripted input), game_menu (title, pause, settings,
// controls), input_actions (keys, pad, rebinding), save, post2d, ui, game_sfx.
//
//   farm                          play in a window: Title, then a farm; Esc / pad Start pauses
//   farm --seed N                 headless: the good pilot plays a farm (a rerun must be identical, a
//                                 save / load mid-farm must replay to the same end, every invariant holds
//                                 every frame), the bad pilot loses one, then the scripted input check
//                                 (farms until a win, Play again, a loss, Title)
//   farm --input-check [--seed N] the scripted input check alone
//   farm --sweep A B              both pilots over seeds A..B
//   farm --shot out.bmp [--seed N] [--day D] [--hour H] [--weather clear|cloudy|rain|storm|snow|fog]
//                       [--menu title|pause|settings|controls] [--result win|lose]
//                                 one frame without a window (software renderer)
// Prints one FARM summary line; exit code 1 if an invariant broke.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import ve "voidengine:core"

TITLE :: "Brightacre"

main :: proc() {
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot := ""
    day, hour := 17, f32(10)
    weather := -1
    shot_menu := -1
    outcome := ve.Game_Outcome.None
    headless, only_input := false, false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--input-check": only_input = true
        case args[i] == "--sweep" && i + 2 < len(args):
            a, _ := strconv.parse_u64(args[i + 1])
            b, _ := strconv.parse_u64(args[i + 2])
            os.exit(run_sweep(a, b) ? 0 : 1)
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--day" && i + 1 < len(args): i += 1; day, _ = strconv.parse_int(args[i])
        case args[i] == "--hour" && i + 1 < len(args): i += 1; h, _ := strconv.parse_f32(args[i]); hour = h
        case args[i] == "--weather" && i + 1 < len(args):
            i += 1
            weather = -1
            for name, k in ve.WEATHER_NAMES { if strings.equal_fold(name, args[i]) { weather = int(k) } }
            if weather < 0 { fmt.eprintln("--weather: clear, cloudy, rain, storm, snow or fog"); os.exit(2) }
        case args[i] == "--menu" && i + 1 < len(args):
            i += 1
            page, parsed := ve.game_menu_page_from_string(args[i])
            if !parsed { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case args[i] == "--result" && i + 1 < len(args):
            i += 1
            o, parsed := ve.game_outcome_from_string(args[i])
            if !parsed || o == .Draw { fmt.eprintln("--result: win or lose"); os.exit(2) }
            outcome = o
        case:
            fmt.eprintln("usage: farm [--seed N] [--input-check] [--sweep A B] [--shot FILE.bmp [--day D] [--hour H] [--weather W] [--menu title|pause|settings|controls] [--result win|lose]]")
            os.exit(2)
        }
    }
    ok := true
    if len(shot) > 0 {
        ok = render_shot(shot, seed, day, hour, weather, shot_menu, outcome)
        if !ok { fmt.eprintln("farm: cannot write", shot) }
    } else if only_input {
        ok = report_input(seed)
    } else if headless {
        ok = run_headless(seed)
    } else {
        run_window(seed)
    }
    os.exit(ok ? 0 : 1)
}

report_input :: proc(seed: u64) -> bool {
    a := input_check(seed)
    b := input_check(seed)
    ok := a.ok && a.hash == b.hash
    fmt.printfln("FARM input-check seed=%d frames=%d input_check=win,lose games_to_win=%d wins=%d losses=%d restarts=%d titles=%d hash=%16x rerun_match=%v %s%s",
        seed, a.frames, a.games, a.wins, a.losses, a.restarts, a.titles, a.hash, a.hash == b.hash, ok ? "OK" : "FAIL ", a.why)
    return ok
}

run_headless :: proc(seed: u64) -> bool {
    gs := ve.rng_seed_derive(seed, 0)
    // the good pilot, timed per frame (sim + environment step)
    a: World
    world_init(&a, gs)
    defer world_destroy(&a)
    ps: Pilot
    why := ""
    t: time.Duration
    frames := 0
    save_blob: []u8
    save_frame := -1
    for ; frames < 600_000 && !a.over; frames += 1 {
        in_ := good_pilot(&a, &ps)
        t0 := time.tick_now()
        sim_apply(&a, in_)
        t += time.tick_since(t0)
        if s := world_check(&a); s != "" { why = s; break }
        if save_frame < 0 && a.day >= 5 && ps.head >= len(ps.queue) {
            save_blob = world_encode(&a) // a save mid-farm, between two of the pilot's presses
            save_frame = frames
        }
        free_all(context.temp_allocator)
    }
    pilot_destroy(&ps)
    if why == "" && !a.over { why = "the farm did not end" }
    if why == "" && (save_frame < 0 || save_blob == nil) { why = "no mid-farm save" }
    step_us := frames > 0 ? time.duration_microseconds(t) / f64(frames) : 0
    ha := world_hash(&a)
    // a rerun must match
    b: World
    world_init(&b, gs)
    defer world_destroy(&b)
    if w2 := autoplay_from(&b); why == "" && w2 != "" { why = w2 }
    if why == "" && world_hash(&b) != ha { why = "rerun differs" }
    // load the save and play on: the same end
    loaded := false
    c: World
    defer world_destroy(&c)
    if save_blob != nil {
        defer delete(save_blob)
        loaded = world_decode(&c, save_blob)
        if why == "" && !loaded { why = "the save does not load" }
        if loaded {
            if w3 := autoplay_from(&c); why == "" && w3 != "" { why = w3 }
            if why == "" && world_hash(&c) != ha { why = "save / load replay differs" }
        }
    }
    // the bad pilot
    bad: World
    world_init(&bad, gs)
    defer world_destroy(&bad)
    _, why_bad := autoplay(&bad, false)
    if why == "" { why = why_bad }
    if why == "" && bad.won { why = "the bad pilot won" }
    ic := input_check(seed)
    ic2 := input_check(seed)
    if why == "" && !ic.ok { why = fmt.tprintf("input check: %s", ic.why) }
    if why == "" && ic.hash != ic2.hash { why = "input check rerun differs" }
    ok := why == ""
    d := ve.env_date(a.env.clock)
    fmt.printfln("FARM seed=%d frames=%d end=%s (%s %d) gold=%d harvested=%d shipped=%d rainy_days=%d step_us=%.2f save_load=%v bad_end=%s gold %d hash=%16x rerun_match=%v input_check=win,lose games_to_win=%d wins=%d losses=%d %s%s",
        seed, frames, a.end_kind, ve.SEASON_NAMES[d.season], d.day_of_season + 1, a.gold, a.harvested, a.shipped, a.rainy_days, step_us, loaded,
        bad.end_kind, bad.gold, ha, ha == world_hash(&b), ic.games, ic.wins, ic.losses, ok ? "OK" : "FAIL ", why)
    return ok
}

// The good pilot from wherever the world is (a fresh one, or a loaded save).
// The pilot plans from the world alone, so a loaded farm plays on the same.
autoplay_from :: proc(w: ^World) -> string {
    _, why := autoplay(w, true)
    return why
}

// --sweep A B: the good and the bad pilot over seeds A..B.
run_sweep :: proc(a, b: u64) -> bool {
    wins, losses, n, broken := 0, 0, 0, 0
    first := ""
    min_gold, max_day := 1 << 30, 0
    for s in a ..= b {
        for good in ([2]bool{true, false}) {
            w: World
            world_init(&w, ve.rng_seed_derive(s, 0))
            _, why := autoplay(&w, good)
            if why != "" { broken += 1; if first == "" { first = fmt.aprintf("seed %d good=%v: %s", s, good, why) } }
            if good && w.won { wins += 1; min_gold = min(min_gold, w.gold); max_day = max(max_day, w.day) }
            if !good && !w.won { losses += 1 }
            world_destroy(&w)
        }
        n += 1
    }
    fmt.printfln("FARM sweep seeds=%d..%d good_wins=%d/%d bad_losses=%d/%d latest_win_day=%d broken=%d %s", a, b, wins, n, losses, n, max_day, broken, first)
    return broken == 0
}
