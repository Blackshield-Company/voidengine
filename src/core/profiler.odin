package voidengine

// ============================================================================
// profiler — the engine profiler: named CPU scopes, GPU times (GL timer
// queries, gl3d_profile.odin) and an overlay drawn into the UI draw list, so
// it shows on the 2D, GL 3D and Vulkan paths alike. A game gets it for free:
// engine_run times events / update / render / present, gl3d times shadows,
// scene, post and UI on the GPU, and the overlay toggles with
// EngineConfig.profiler_key (F10 by default; VOID_PROFILE=1 starts with it on,
// and prints a PROFILE summary at shutdown).
//
//   ve.prof_scope("ai")                 // until the end of the block
//   think(&world)
//
//   ve.prof_begin("pathfind"); find(...); ve.prof_end()
//   ve.gl3d_prof_gpu_begin(r, "terrain"); draw_terrain(); ve.gl3d_prof_gpu_end(r)
//
// Scope names must outlive the profiler (string literals). Times are moving
// averages over about a second (EMA) with a decaying peak; the overlay shows
// both plus a frame time graph. With hot reload the game library uses the
// host's profiler (engine_game_module_attach).
// ============================================================================

import "core:fmt"
import "core:strings"
import "core:time"

PROF_MAX_SCOPES :: 64
PROF_MAX_DEPTH  :: 32
PROF_HISTORY    :: 180 // frames in the overlay's graph
PROF_EMA        :: 0.08 // weight of a new frame in the averages

Prof_Stat :: struct {
    name:       string,
    depth:      int, // nesting depth when first seen (overlay indentation)
    cpu_ms:     f32, // average per frame (EMA)
    cpu_peak:   f32, // decaying peak per frame
    gpu_ms:     f32,
    gpu_peak:   f32,
    has_gpu:    bool,
    calls:      int, // in the last frame
    frame_cpu:  f32, // accumulating in the frame in progress
    frame_calls: int,
}

Profiler :: struct {
    enabled:    bool, // collect (on by default; a scope costs two clock reads)
    overlay:    bool, // drawn by gl3d / vk3d / engine_run's 2D path
    stats:      [PROF_MAX_SCOPES]Prof_Stat,
    count:      int,
    stack:      [PROF_MAX_DEPTH]struct { stat: int, start: time.Tick },
    depth:      int,
    frame_start: time.Tick,
    in_frame:   bool,
    frames:     int,
    frame_ms:   f32, // EMA of whole frames (CPU, begin to begin)
    frame_peak: f32,
    gpu_frame_ms: f32,
    history:    [PROF_HISTORY]f32, // frame ms, ring
    gpu_history: [PROF_HISTORY]f32,
    hist_at:    int,
    ui:         Ui, // the overlay's draw list
    ui_ready:   bool,
}

@(private="file")
prof_default: Profiler = {enabled = true}

// The profiler scopes report to: the engine's (engine_init), or a default one.
// Per thread, so worker threads and tests never mix into the main loop's.
@(thread_local)
prof_active: ^Profiler

prof_get :: proc() -> ^Profiler {
    if prof_active == nil { prof_active = &prof_default }
    return prof_active
}

prof_stat_index :: proc(p: ^Profiler, name: string) -> int {
    for i in 0 ..< p.count { if p.stats[i].name == name { return i } }
    if p.count >= PROF_MAX_SCOPES { return -1 }
    p.stats[p.count] = {name = name, depth = p.depth}
    p.count += 1
    return p.count - 1
}

prof_begin :: proc(name: string) {
    p := prof_get()
    if !p.enabled || p.depth >= PROF_MAX_DEPTH { p.depth += 1; return }
    i := prof_stat_index(p, name)
    p.stack[p.depth] = {stat = i, start = time.tick_now()}
    p.depth += 1
}

prof_end :: proc() {
    p := prof_get()
    if p.depth <= 0 { return }
    p.depth -= 1
    if !p.enabled || p.depth >= PROF_MAX_DEPTH { return }
    e := p.stack[p.depth]
    if e.stat < 0 { return }
    s := &p.stats[e.stat]
    s.frame_cpu += f32(time.duration_milliseconds(time.tick_since(e.start)))
    s.frame_calls += 1
}

// A scope until the end of the enclosing block.
@(deferred_none=prof_end)
prof_scope :: proc(name: string) { prof_begin(name) }

// Called once per frame by engine_run (or a game's own loop): closes the
// last frame's accumulators into the averages and starts a new frame.
prof_frame :: proc() {
    p := prof_get()
    now := time.tick_now()
    if p.in_frame && p.enabled {
        ms := f32(time.duration_milliseconds(time.tick_diff(p.frame_start, now)))
        prof_fold(&p.frame_ms, &p.frame_peak, ms, p.frames)
        p.history[p.hist_at] = ms
        p.gpu_history[p.hist_at] = p.gpu_frame_ms
        p.hist_at = (p.hist_at + 1) % PROF_HISTORY
        for i in 0 ..< p.count {
            s := &p.stats[i]
            prof_fold(&s.cpu_ms, &s.cpu_peak, s.frame_cpu, p.frames)
            s.calls = s.frame_calls
            s.frame_cpu, s.frame_calls = 0, 0
        }
        p.frames += 1
    }
    p.frame_start = now
    p.in_frame = true
}

@(private="file")
prof_fold :: proc(avg, peak: ^f32, v: f32, frames: int) {
    avg^ = frames == 0 ? v : avg^ + (v - avg^) * PROF_EMA
    peak^ = max(v, peak^ * 0.985)
}

// GPU time of a named pass for one frame (from a renderer's timer queries,
// a few frames late); a name may also be a CPU scope.
prof_gpu_report :: proc(name: string, ms: f32) {
    p := prof_get()
    if !p.enabled { return }
    i := -1
    for j in 0 ..< p.count { if p.stats[j].name == name { i = j; break } }
    if i < 0 {
        if p.count >= PROF_MAX_SCOPES { return }
        i = p.count
        p.stats[i] = {name = name, depth = 0}
        p.count += 1
    }
    s := &p.stats[i]
    prof_fold(&s.gpu_ms, &s.gpu_peak, ms, s.has_gpu ? 1 : 0)
    s.has_gpu = true
}

// The whole GPU frame (sum of the top-level GPU passes of one frame).
prof_gpu_frame :: proc(ms: f32) {
    p := prof_get()
    p.gpu_frame_ms = p.gpu_frame_ms == 0 ? ms : p.gpu_frame_ms + (ms - p.gpu_frame_ms) * PROF_EMA
}

// The overlay's draw list for a screen (pixels), or nil when it is off.
prof_overlay_cmds :: proc(screen: [2]f32) -> []Ui_Cmd {
    p := prof_get()
    if !p.overlay { return nil }
    if !p.ui_ready { ui_init(&p.ui); p.ui_ready = true }
    ui := &p.ui
    ui_hud_begin(ui)
    prof_overlay_draw(ui, p, screen)
    return ui_end(ui)
}

// Draws the overlay into ui: frame and GPU times, a frame time graph (16.7
// and 33.3 ms lines) and one row per scope (CPU average / peak, GPU average).
prof_overlay_draw :: proc(ui: ^Ui, p: ^Profiler, screen: [2]f32) {
    scale := clamp(screen.y / 720, 0.75, 2)
    line := 17 * scale
    col_w := [4]f32{170, 76, 76, 76} * scale
    width := (col_w[0] + col_w[1] + col_w[2] + col_w[3]) + 20 * scale
    rows := 0
    for i in 0 ..< p.count { if p.stats[i].calls > 0 || p.stats[i].has_gpu { rows += 1 } }
    graph_h := 60 * scale
    height := 10 * scale + line * 2 + graph_h + 8 * scale + line * f32(rows + 1) + 8 * scale
    x0 := screen.x - width - 12 * scale
    y0 := 12 * scale
    ui_rect(ui, {x0, y0, width, height}, {10, 12, 16, 205})
    ink := Ui_Color{226, 228, 232, 255}
    dim := Ui_Color{150, 156, 166, 255}
    x, y := x0 + 10 * scale, y0 + 8 * scale
    fps := p.frame_ms > 0 ? 1000 / p.frame_ms : 0
    ui_text_scaled(ui, x, y, fmt.tprintf("Frame %.2f ms  (%.0f fps)  peak %.1f", p.frame_ms, fps, p.frame_peak), ink, 1.2 * scale)
    y += line
    gpu := p.gpu_frame_ms > 0 ? fmt.tprintf("GPU %.2f ms", p.gpu_frame_ms) : "GPU  -  (no timer queries on this path)"
    ui_text_scaled(ui, x, y, gpu, {150, 200, 240, 255}, 1.2 * scale)
    y += line + 4 * scale
    // graph: newest at the right; CPU bars, GPU as a lighter overlay
    gw := width - 20 * scale
    ui_rect(ui, {x, y, gw, graph_h}, {24, 27, 34, 230})
    ms_to_h :: proc(ms, graph_h: f32) -> f32 { return min(ms / 50, 1) * graph_h } // 50 ms full height
    bw := gw / PROF_HISTORY
    for k in 0 ..< PROF_HISTORY {
        idx := (p.hist_at + k) % PROF_HISTORY
        ms := p.history[idx]
        if ms <= 0 { continue }
        h := ms_to_h(ms, graph_h)
        c := ms <= 16.8 ? Ui_Color{90, 190, 120, 230} : (ms <= 33.4 ? Ui_Color{220, 180, 70, 230} : Ui_Color{220, 80, 70, 230})
        ui_rect(ui, {x + f32(k) * bw, y + graph_h - h, max(bw - 0.5, 0.5), h}, c)
        if g := p.gpu_history[idx]; g > 0 {
            gh := ms_to_h(g, graph_h)
            ui_rect(ui, {x + f32(k) * bw, y + graph_h - gh, max(bw - 0.5, 0.5), max(1, 1.5 * scale)}, {150, 200, 240, 255})
        }
    }
    for ref in ([]f32{16.67, 33.33}) {
        ui_rect(ui, {x, y + graph_h - ms_to_h(ref, graph_h), gw, 1}, {200, 200, 210, 90})
    }
    y += graph_h + 8 * scale
    // table
    cx := [4]f32{x, x + col_w[0], x + col_w[0] + col_w[1], x + col_w[0] + col_w[1] + col_w[2]}
    heads := [4]string{"scope", "cpu ms", "peak", "gpu ms"}
    for h, i in heads { ui_text_scaled(ui, cx[i], y, h, dim, 1.1 * scale) }
    y += line
    for i in 0 ..< p.count {
        s := &p.stats[i]
        if s.calls == 0 && !s.has_gpu { continue }
        name := s.name
        if s.calls > 1 { name = fmt.tprintf("%s x%d", s.name, s.calls) }
        ui_text_scaled(ui, cx[0] + f32(min(s.depth, 6)) * 8 * scale, y, name, ink, 1.1 * scale)
        if s.calls > 0 {
            ui_text_scaled(ui, cx[1], y, fmt.tprintf("%.2f", s.cpu_ms), ink, 1.1 * scale)
            ui_text_scaled(ui, cx[2], y, fmt.tprintf("%.2f", s.cpu_peak), dim, 1.1 * scale)
        }
        if s.has_gpu { ui_text_scaled(ui, cx[3], y, fmt.tprintf("%.2f", s.gpu_ms), {150, 200, 240, 255}, 1.1 * scale) }
        y += line
    }
}

// One line per scope for logs and CI ("PROFILE update cpu=0.42 ms peak=0.90
// calls=1 gpu=-"), and a frame line first.
prof_summary :: proc(allocator := context.temp_allocator) -> string {
    p := prof_get()
    b := strings.builder_make(allocator)
    fmt.sbprintf(&b, "PROFILE frame %.2f ms peak=%.2f gpu=%.2f ms frames=%d\n", p.frame_ms, p.frame_peak, p.gpu_frame_ms, p.frames)
    for i in 0 ..< p.count {
        s := &p.stats[i]
        gpu := s.has_gpu ? fmt.tprintf("%.3f", s.gpu_ms) : "-"
        fmt.sbprintf(&b, "PROFILE %s cpu=%.3f ms peak=%.3f calls=%d gpu=%s\n", s.name, s.cpu_ms, s.cpu_peak, s.calls, gpu)
    }
    return strings.to_string(b)
}

// Clears every scope and the history (the overlay setting stays).
prof_reset :: proc() {
    p := prof_get()
    overlay, enabled, ui, ready := p.overlay, p.enabled, p.ui, p.ui_ready
    p^ = {}
    p.overlay, p.enabled, p.ui, p.ui_ready = overlay, enabled, ui, ready
}
