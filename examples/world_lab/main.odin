package world_lab

// Debug views and measurements for genre Phase 8 (docs/OPEN-WORLD.md): the
// streamed open world (world_stream.odin, gl3d_world.odin), its budget, the
// floating origin and the per-cell edits. Not a starter: a tool to look at
// the open-world systems and to measure them.
//
//   world_lab --seed N      headless: a 24 km trip at 80 m/s round the island and out to sea (many
//                           rebases), every frame timed; the budget kept, no leaks, positions exact,
//                           edits kept across unload / reload and save / load; run twice, identical.
//   world_lab --bench [--seed N]
//                           WORLD lines: the headless trip's costs, then (offscreen GL) the same trip
//                           drawn: frame time p50 / p95 / max, cell uploads.
//   world_lab --shot FILE.ppm --view streaming|ground|water|underwater [--seed N] [--at METRES]
//                           one 1280 x 720 frame offscreen (SDL_VIDEODRIVER=offscreen)
//       streaming   the world from above the player with the stream map (cells by LOD ring, the
//                   radii, the budget)
//       ground      the view from near the ground: terrain LOD, props full and as impostors
//       water       the shoreline and a boat floating on the swell (water3d, gl3d_water)
//       underwater  under the boat: the underwater tint and fog, the surface from below
// Exit code 1 when a check breaks or the shot cannot be written.

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:time"
import ve "voidengine:core"

WORLD_TEXT :: #load("lab.vworld.json", string)

SPEED :: f32(80)    // m/s: a fast vehicle
STEP :: f32(1) / 60

// The trip: across the island, round it, then straight out to sea (the
// origin rebases all along). Waypoints in world metres (x, z).
TRIP := [?][2]f64{{0, 0}, {900, -700}, {1400, 600}, {-300, 1500}, {-1600, 200}, {-900, -1500}, {600, -1200}, {14000, -4000}}

world_desc :: proc() -> ve.World_Desc {
    d, err := ve.world_desc_parse(WORLD_TEXT)
    if err != "" { fmt.eprintln("world_lab:", err); os.exit(1) }
    return d
}

// Where the trip is after `metres` (world x, z) and its heading.
trip_at :: proc(metres: f64) -> (p: [2]f64, heading: f32) {
    left := metres
    for i in 0 ..< len(TRIP) - 1 {
        a, b := TRIP[i], TRIP[i + 1]
        dx, dz := b.x - a.x, b.y - a.y
        l := math.sqrt(dx * dx + dz * dz)
        heading = f32(math.atan2(dx, -dz))
        if left <= l { return a + {dx, dz} * (left / l), heading }
        left -= l
    }
    return TRIP[len(TRIP) - 1], heading
}

trip_length :: proc() -> (l: f64) {
    for i in 0 ..< len(TRIP) - 1 {
        dx, dz := TRIP[i + 1].x - TRIP[i].x, TRIP[i + 1].y - TRIP[i].y
        l += math.sqrt(dx * dx + dz * dz)
    }
    return
}

Trip :: struct {
    ok:         bool,
    why:        string,
    frames:     int,
    km:         f64,
    rebases:    int,
    loaded, unloaded, evicted: int,
    peak_mb, budget_mb: f64,
    p50, p95, pmax: f64, // update ms
    gen_avg, gen_max, integ_max, unload_max: f64, // ms
    rebase_max_us: f64,
    missing:    int, // frames the player's own cell was not loaded yet
    cell_kb:    f64,
    edit_us, save_us, restore_us: f64,
    save_bytes: int,
    hash:       u64,
}

percentile :: proc(v: []f64, p: f64) -> f64 {
    if len(v) == 0 { return 0 }
    slice.sort(v)
    return v[min(int(f64(len(v) - 1) * p + 0.5), len(v) - 1)]
}

// The headless trip plus the edit checks.
trip_run :: proc(seed: u64) -> (r: Trip) {
    d := world_desc()
    defer ve.world_desc_destroy(&d)
    d.seed ~= seed * 0x9E3779B97F4A7C15
    col: ve.R3D_Collision_World
    defer ve.r3d_world_destroy(&col)
    ws: ve.World_Stream
    if !ve.world_stream_init(&ws, d, &col) { r.why = "init"; return }
    fail :: proc(r: ^Trip, why: string) { if r.why == "" { r.why = why } }
    total := trip_length()
    times := make([dynamic]f64, 0, 20000)
    defer delete(times)
    start, _ := trip_at(0)
    player := ve.world_stream_local_pos(&ws, {start.x, 0, start.y})
    if !ve.world_stream_prime(&ws, player) { fail(&r, "prime") }
    player = ws.focus
    walked := f64(0)
    for walked < total {
        walked += f64(SPEED * STEP)
        wp, _ := trip_at(walked)
        player = ve.world_stream_local_pos(&ws, {wp.x, 0, wp.y})
        t0 := time.tick_now()
        ve.world_stream_update(&ws, player)
        append(&times, time.duration_milliseconds(time.tick_since(t0)))
        player -= ws.shift
        w := ve.world_stream_world_pos(&ws, player)
        if abs(w.x - wp.x) > 1e-3 || abs(w.z - wp.y) > 1e-3 { fail(&r, fmt.tprintf("position drifted at %.0f m: %v vs %v", walked, w, wp)) }
        if abs(player.x) > d.origin_threshold + 4 || abs(player.z) > d.origin_threshold + 4 { fail(&r, "the origin fell behind") }
        if ws.stats.bytes > ws.stats.budget_bytes { fail(&r, "over the budget") }
        if ve.world_stream_cell(&ws, ve.world_stream_key_at_local(&ws, player)) == nil { r.missing += 1 }
        if len(col.tiles) != len(ws.cells) { fail(&r, "collision tiles out of step") }
        r.frames += 1
    }
    r.km = walked / 1000
    st := &ws.stats
    r.rebases, r.loaded, r.unloaded, r.evicted = st.rebases, st.loaded_total, st.unloaded_total, st.budget_evictions
    r.peak_mb, r.budget_mb = f64(st.peak_bytes) / 1048576, f64(st.budget_bytes) / 1048576
    r.p50, r.p95, r.pmax = percentile(times[:], 0.5), percentile(times[:], 0.95), percentile(times[:], 1)
    r.gen_avg = st.loaded_total > 0 ? st.gen_us_sum / f64(st.loaded_total) / 1000 : 0
    r.gen_max, r.integ_max, r.unload_max = st.gen_us_max / 1000, st.integrate_us_max / 1000, st.unload_us_max / 1000
    r.rebase_max_us = st.rebase_us_max
    r.cell_kb = st.cells > 0 ? f64(st.bytes) / f64(st.cells) / 1024 : 0
    if r.rebases < 10 { fail(&r, "too few rebases") }

    // edits: back home, a hut and a fence placed, a tree cut, a mound raised
    home := ve.world_stream_local_pos(&ws, {180, 0, 260})
    if !ve.world_stream_prime(&ws, home) { fail(&r, "prime home") }
    home = ve.world_stream_local_pos(&ws, {180, 0, 260})
    t0 := time.tick_now()
    k1, _ := ve.world_stream_place(&ws, 3, home + {6, ve.world_stream_height(&ws, home.x + 6, home.z) - home.y, 0}, 0.4, 1.5)
    k2, _ := ve.world_stream_place(&ws, 2, home + {-40, ve.world_stream_height(&ws, home.x - 40, home.z + 30) - home.y, 30})
    hits := make([dynamic]ve.World_Prop_Hit, context.temp_allocator)
    ve.world_stream_props_near(&ws, home, 200, &hits)
    cut := len(hits) > 3 ? hits[3] : ve.World_Prop_Hit{}
    if len(hits) > 3 { ve.world_stream_remove(&ws, cut.key, ws.cells[cut.key].props[cut.index].id) } else { fail(&r, "no props round the harbour") }
    ve.world_stream_edit_height(&ws, home.x + 90, home.z - 64, 20, 5)
    r.edit_us = f64(time.duration_microseconds(time.tick_since(t0))) / 4
    keys := [?]ve.Stream_Key{k1, k2, cut.key, ve.world_stream_key_at_local(&ws, home + {90, 0, -64})}
    before: [len(keys)]u64
    for k, i in keys { before[i] = ve.world_stream_cell_hash(&ws, k) }
    // away (the cells unload) and back
    if !ve.world_stream_prime(&ws, ve.world_stream_local_pos(&ws, {6000, 0, 260})) { fail(&r, "prime away") }
    for k in keys { if ve.world_stream_cell(&ws, k) != nil { fail(&r, "a home cell stayed loaded") } }
    t1 := time.tick_now()
    if !ve.world_stream_prime(&ws, ve.world_stream_local_pos(&ws, {180, 0, 260})) { fail(&r, "prime back") }
    r.restore_us = f64(time.duration_microseconds(time.tick_since(t1)))
    for k, i in keys { if ve.world_stream_cell_hash(&ws, k) != before[i] { fail(&r, "an edit was lost across unload / reload") } }
    // save, load into a fresh stream
    t2 := time.tick_now()
    blob := ve.world_stream_save(&ws)
    r.save_us = f64(time.duration_microseconds(time.tick_since(t2)))
    r.save_bytes = len(blob)
    defer delete(blob)
    ws2: ve.World_Stream
    ve.world_stream_init(&ws2, d)
    if !ve.world_stream_load(&ws2, blob) { fail(&r, "load") }
    if !ve.world_stream_prime(&ws2, {180, 0, 260}) { fail(&r, "prime loaded") }
    for k, i in keys { if ve.world_stream_cell_hash(&ws2, k) != before[i] { fail(&r, "an edit was lost across save / load") } }
    r.hash = 1469598103934665603
    for b in before { r.hash = (r.hash ~ b) * 1099511628211 }
    // the loaded cells in any order (the map's order follows the workers' timing)
    sum := u64(0)
    for k in ws2.cells { sum += ve.world_stream_cell_hash(&ws2, k) }
    r.hash = (r.hash ~ sum) * 1099511628211 ~ u64(len(ws2.cells))
    ve.world_stream_destroy(&ws2)
    if ws2.stats.live_cells != 0 { fail(&r, "cells leaked (loaded stream)") }
    ve.world_stream_destroy(&ws)
    if ws.stats.live_cells != 0 { fail(&r, "cells leaked") }
    r.ok = r.why == ""
    return
}

trip_line :: proc(seed: u64, a: Trip) -> string {
    return fmt.tprintf("WORLD seed=%d trip=%.1fkm frames=%d rebases=%d cells_in=%d out=%d evicted=%d peak=%.2f/%.1fMB cell=%.1fKB update_ms p50=%.3f p95=%.3f max=%.3f gen_ms avg=%.2f max=%.2f integrate_ms max=%.2f unload_ms max=%.3f rebase_us max=%.0f missing_frames=%d edit_us=%.1f save_us=%.1f(%dB) restore_ms=%.1f hash=%x",
        seed, a.km, a.frames, a.rebases, a.loaded, a.unloaded, a.evicted, a.peak_mb, a.budget_mb, a.cell_kb, a.p50, a.p95, a.pmax,
        a.gen_avg, a.gen_max, a.integ_max, a.unload_max, a.rebase_max_us, a.missing, a.edit_us, a.save_us, a.save_bytes, a.restore_us / 1000, a.hash)
}

main :: proc() {
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot, view := "", "streaming"
    at := f64(-1)
    bench, headless := false, false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        a := args[i]
        has := i + 1 < len(args)
        switch {
        case a == "--seed" && has: i += 1; seed, _ = strconv.parse_u64(args[i]); headless = true
        case a == "--shot" && has: i += 1; shot = args[i]
        case a == "--view" && has: i += 1; view = args[i]
        case a == "--at" && has: i += 1; at, _ = strconv.parse_f64(args[i])
        case a == "--bench": bench = true
        case:
            fmt.eprintln("usage: world_lab [--seed N] [--bench] [--shot FILE.ppm --view streaming|ground|water|underwater [--at METRES]]")
            os.exit(2)
        }
    }
    switch view {
    case "streaming", "ground", "water", "underwater":
    case:
        fmt.eprintln("world_lab: --view streaming|ground|water|underwater")
        os.exit(2)
    }
    ok := true
    if len(shot) > 0 {
        ok = run_window(.Shot, shot, view, seed, at)
        os.exit(ok ? 0 : 1)
    }
    if headless || bench {
        a := trip_run(seed)
        b := trip_run(seed)
        ok = a.ok && b.ok && a.hash == b.hash
        why := a.why != "" ? a.why : b.why
        if why == "" && a.hash != b.hash { why = "rerun differs" }
        fmt.printfln("%s rerun_match=%v %s%s", trip_line(seed, a), a.hash == b.hash, ok ? "OK" : "FAIL ", why)
    }
    if bench { ok = run_window(.Bench, "", "ground", seed, -1) && ok }
    if !headless && !bench && len(shot) == 0 {
        fmt.eprintln("world_lab: --seed N, --bench or --shot FILE")
        os.exit(2)
    }
    os.exit(ok ? 0 : 1)
}
