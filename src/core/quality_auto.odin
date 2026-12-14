package voidengine

import "core:fmt"
import "core:slice"
import "core:strings"

// ============================================================================
// quality_auto: a frame-time governor that steps the render quality up and
// down. Six tiers over the engine's look tiers (look3d.odin) and render
// scale (gl3d_upscale.odin):
//
//   Ultra       high    scale 1.00
//   Very high   high    0.77
//   High        medium  1.00
//   Medium      medium  0.67
//   Low         low     0.59
//   Performance low     0.50
//
// Each frame the game feeds the CPU frame time and, when the GL timer
// queries have it, the GPU frame time (r3d_quality_profiler_sample reads
// both from the profiler). Over a rolling window (120 frames, a fixed array)
// the governor takes p50 and p95 and compares p95 with the frame budget
// (1000 / target fps; the display refresh by default, 60 when unknown):
//
//   step down  p95 > budget * 1.15, the window full, confirmed by
//              confirm_down checks in a row (a check every window / 4 frames)
//   step up    p95 < budget * 0.75 and the GPU (when known) under
//              budget * 0.8, confirmed by confirm_up checks in a row, and not
//              sooner than 2 cooldowns after the last step down
//
// After a step: a cooldown (4 s) and a cleared window. Sampling pauses while
// the window is hidden or minimised (r3d_quality_auto_set_hidden) and for a
// moment after a loading hitch (r3d_quality_hitch). Modes: Auto (the
// governor), Fixed (one tier, the governor off), Off (the game's own
// quality untouched). The decision is pure (r3d_quality_auto_frame); the GL
// side is gl3d_quality_apply. Each step keeps a reason ("p95 21.4 ms >
// 19.2 ms budget, GPU-bound") for the readout; gl3d_quality_apply logs it
// once. Guide: docs/AUTO-QUALITY.md.
// ============================================================================

R3D_Quality_Tier :: enum u8 { Performance, Low, Medium, High, Very_High, Ultra }

R3D_Quality_Mode :: enum u8 { Auto, Fixed, Off }

R3D_Quality_Tier_Spec :: struct {
    look:  R3D_Quality, // look3d tier: shadows, AO, TAA, volumetrics
    scale: f32,         // render scale (1 = native, below: upscaled)
}

R3D_QUALITY_TIERS := [R3D_Quality_Tier]R3D_Quality_Tier_Spec{
    .Performance = {.Low, R3D_UPSCALE_PERFORMANCE},
    .Low         = {.Low, R3D_UPSCALE_BALANCED},
    .Medium      = {.Medium, R3D_UPSCALE_QUALITY},
    .High        = {.Medium, 1},
    .Very_High   = {.High, 1.0 / 1.3},
    .Ultra       = {.High, 1},
}

R3D_QUALITY_TIER_NAMES := [R3D_Quality_Tier]string{
    .Performance = "Performance", .Low = "Low", .Medium = "Medium", .High = "High", .Very_High = "Very high", .Ultra = "Ultra",
}

// Lower-case keys for settings files.
R3D_QUALITY_TIER_KEYS := [R3D_Quality_Tier]string{
    .Performance = "performance", .Low = "low", .Medium = "medium", .High = "high", .Very_High = "very_high", .Ultra = "ultra",
}

R3D_QUALITY_MODE_KEYS := [R3D_Quality_Mode]string{.Auto = "auto", .Fixed = "fixed", .Off = "off"}

R3D_QUALITY_WINDOW :: 120 // frames in the rolling window (the most it holds)

R3D_Quality_Auto :: struct {
    mode:         R3D_Quality_Mode,
    tier:         R3D_Quality_Tier,
    min_tier:     R3D_Quality_Tier, // never below
    max_tier:     R3D_Quality_Tier, // never above
    target_fps:   f32,
    window:       int,  // frames sampled (<= R3D_QUALITY_WINDOW)
    cooldown:     f32,  // seconds after a step before the next one
    down_ratio:   f32,  // p95 above budget * this: too slow
    up_ratio:     f32,  // p95 below budget * this: room to spare
    gpu_headroom: f32,  // and the GPU p95 below budget * this (when known)
    confirm_down: int,  // checks in a row before stepping down
    confirm_up:   int,  // checks in a row before stepping up
    // state
    cpu, gpu:     [R3D_QUALITY_WINDOW]f32, // rings; gpu < 0 = unknown that frame
    count, at:    int,
    clock:        f32, // seconds the governor has run (sampling or not)
    since_change: f32,
    last_down:    f32, // clock of the last step down (-1e9: none)
    check_frames: int, // frames since the last check
    pending:      int, // -1 down, +1 up, 0 none
    pending_n:    int,
    hidden:       bool,
    hitch_left:   f32, // seconds of a loading hitch still ignored
    // results
    p50, p95:     f32, // CPU frame ms of the last check
    gpu_p95:      f32, // -1 when unknown
    changed:      bool, // the tier changed this frame (gl3d_quality_apply clears it)
    steps:        int,
    views:        int,               // split-screen views drawn per frame (r3d_quality_auto_set_views; 0 = 1)
    tier_1view:   R3D_Quality_Tier,  // the tier before the views went up (restored when back to one)
    reason_buf:   [128]u8,
    reason_len:   int,
}

@(private = "file", thread_local)
quality_active: ^R3D_Quality_Auto

// A governor in Auto at tier start. target_fps 0: 60.
r3d_quality_auto_init :: proc(q: ^R3D_Quality_Auto, start := R3D_Quality_Tier.High, target_fps: f32 = 0) {
    q^ = {
        mode = .Auto, tier = start, min_tier = .Performance, max_tier = .Ultra,
        target_fps = target_fps > 0 ? target_fps : 60, window = R3D_QUALITY_WINDOW, cooldown = 4,
        down_ratio = 1.15, up_ratio = 0.75, gpu_headroom = 0.8, confirm_down = 2, confirm_up = 4,
        last_down = -1e9, gpu_p95 = -1,
    }
    quality_active = q
}

// Settings onto a governor: mode, tier clamps, the fixed tier and the target
// (settings target_fps 0 = refresh_hz, or 60 when that is unknown too).
r3d_quality_auto_configure :: proc(q: ^R3D_Quality_Auto, s: Game_Settings, refresh_hz: f32 = 0) {
    lo, hi := min(s.quality_min, s.quality_max), max(s.quality_min, s.quality_max)
    q.min_tier, q.max_tier = lo, hi
    q.target_fps = s.target_fps > 0 ? f32(s.target_fps) : (refresh_hz > 0 ? refresh_hz : 60)
    prev_mode, prev_tier := q.mode, q.tier
    q.mode = s.quality
    switch q.mode {
    case .Fixed: q.tier = s.quality_tier
    case .Auto: q.tier = R3D_Quality_Tier(quality_clamp_int(int(q.tier), int(lo), int(hi)))
    case .Off:
    }
    if q.mode != prev_mode || q.tier != prev_tier {
        r3d_quality_auto_reset(q)
        if q.tier != prev_tier {
            q.changed = true
            r3d_quality_set_reason(q, q.mode == .Fixed ? "fixed by the settings" : "clamped by the settings")
        }
    }
}

// Split screen: n views per frame cost more than one (split_view_cost), so
// going from one view to more drops the tier at once (one step for two
// views, two for three or four, within the clamps) instead of waiting for
// slow frames; going back to one view restores the tier from before. The
// governor then keeps adjusting from the measured frames as usual.
r3d_quality_auto_set_views :: proc(q: ^R3D_Quality_Auto, n: int) {
    k := clampv(n, 1, 4)
    was := max(q.views, 1)
    if k == was { return }
    q.views = k
    if q.mode != .Auto { return }
    if was == 1 { q.tier_1view = q.tier }
    drop := k == 1 ? 0 : (k == 2 ? 1 : 2)
    base := k == 1 ? int(q.tier_1view) : int(q.tier_1view) - drop
    t := R3D_Quality_Tier(quality_clamp_int(base, int(q.min_tier), int(q.max_tier)))
    r3d_quality_auto_reset(q)
    if t != q.tier {
        q.tier = t
        q.changed = true
        r3d_quality_set_reason(q, k == 1 ? "split screen ended" : "split screen views")
    }
}

// Clear the window and the pending confirmations (the cooldown restarts).
r3d_quality_auto_reset :: proc "contextless" (q: ^R3D_Quality_Auto) {
    q.count, q.at, q.check_frames, q.pending, q.pending_n, q.since_change = 0, 0, 0, 0, 0, 0
}

// The window is hidden or minimised (frame times mean nothing): no samples.
r3d_quality_auto_set_hidden :: proc "contextless" (q: ^R3D_Quality_Auto, hidden: bool) {
    if hidden != q.hidden { r3d_quality_auto_reset(q) }
    q.hidden = hidden
}

// A loading hitch (streaming, a level load, a shader compile): drop the
// window and ignore the next seconds.
r3d_quality_auto_hitch :: proc "contextless" (q: ^R3D_Quality_Auto, seconds: f32 = 1) {
    r3d_quality_auto_reset(q)
    q.hitch_left = max(q.hitch_left, seconds)
}

// The same on the governor initialised last (the game's), for code that does
// not hold it (a loader, a streamer).
r3d_quality_hitch :: proc(seconds: f32 = 1) {
    if quality_active != nil { r3d_quality_auto_hitch(quality_active, seconds) }
}

r3d_quality_reason :: proc(q: ^R3D_Quality_Auto) -> string { return string(q.reason_buf[:q.reason_len]) }

@(private = "file")
r3d_quality_set_reason :: proc(q: ^R3D_Quality_Auto, text: string) {
    q.reason_len = copy(q.reason_buf[:], text)
}

r3d_quality_budget_ms :: proc "contextless" (q: ^R3D_Quality_Auto) -> f32 {
    return 1000 / (q.target_fps > 0 ? q.target_fps : 60)
}

// One frame: cpu_ms the whole frame on the CPU, gpu_ms the GPU frame (< 0 or
// 0 when unknown), dt the frame's seconds. True when the tier changed (then
// apply it: gl3d_quality_apply). Allocation free.
r3d_quality_auto_frame :: proc(q: ^R3D_Quality_Auto, cpu_ms, gpu_ms: f32, dt: f32) -> bool {
    q.clock += dt
    if q.mode != .Auto { return false }
    if q.hidden { return false }
    if q.hitch_left > 0 {
        q.hitch_left -= dt
        return false
    }
    q.since_change += dt
    n := quality_clamp_int(q.window, 8, R3D_QUALITY_WINDOW)
    q.cpu[q.at] = cpu_ms
    q.gpu[q.at] = gpu_ms > 0 ? gpu_ms : -1
    q.at = (q.at + 1) % n
    q.count = min(q.count + 1, n)
    if q.count < n { return false }
    q.check_frames += 1
    if q.check_frames < max(n / 4, 1) { return false }
    q.check_frames = 0
    // percentiles over a sorted copy (stack, no allocation)
    tmp: [R3D_QUALITY_WINDOW]f32
    copy(tmp[:n], q.cpu[:n])
    slice.sort(tmp[:n])
    q.p50 = tmp[n / 2]
    q.p95 = tmp[min(n - 1, (n * 95) / 100)]
    known := 0
    for g in q.gpu[:n] { if g > 0 { tmp[known] = g; known += 1 } }
    q.gpu_p95 = -1
    if known >= n / 2 {
        slice.sort(tmp[:known])
        q.gpu_p95 = tmp[min(known - 1, (known * 95) / 100)]
    }
    budget := r3d_quality_budget_ms(q)
    dir := 0
    if q.p95 > budget * q.down_ratio && q.tier > q.min_tier {
        dir = -1
    } else if q.p95 < budget * q.up_ratio && q.tier < q.max_tier && (q.gpu_p95 < 0 || q.gpu_p95 < budget * q.gpu_headroom) {
        dir = 1
    }
    if dir == 0 || dir != q.pending {
        q.pending, q.pending_n = dir, dir == 0 ? 0 : 1
    } else {
        q.pending_n += 1
    }
    if dir == 0 || q.since_change < q.cooldown { return false }
    if q.pending_n < (dir < 0 ? q.confirm_down : q.confirm_up) { return false }
    if dir > 0 && q.clock - q.last_down < 2 * q.cooldown { return false } // no ping-pong
    q.tier = R3D_Quality_Tier(int(q.tier) + dir)
    if dir < 0 { q.last_down = q.clock }
    bound := "CPU-bound"
    if q.gpu_p95 < 0 { bound = "GPU time unknown" } else if q.gpu_p95 >= q.p95 * 0.85 { bound = "GPU-bound" }
    if dir < 0 {
        q.reason_len = len(fmt.bprintf(q.reason_buf[:], "p95 %.1f ms > %.1f ms budget, %s: down to %s", q.p95, budget * q.down_ratio, bound, R3D_QUALITY_TIER_NAMES[q.tier]))
    } else {
        q.reason_len = len(fmt.bprintf(q.reason_buf[:], "p95 %.1f ms < %.1f ms, headroom: up to %s", q.p95, budget * q.up_ratio, R3D_QUALITY_TIER_NAMES[q.tier]))
    }
    q.steps += 1
    q.changed = true
    r3d_quality_auto_reset(q)
    return true
}

// The last frame's CPU frame time and the GPU frame time from the profiler
// (engine_run's prof_frame; gl3d's timer queries). gpu_ms is -1 when the
// context has no timer queries.
r3d_quality_profiler_sample :: proc() -> (cpu_ms, gpu_ms: f32) {
    p := prof_get()
    cpu_ms = p.history[(p.hist_at + PROF_HISTORY - 1) % PROF_HISTORY]
    gpu_ms = p.gpu_frame_ms > 0 ? p.gpu_frame_ms : -1
    return
}

// One line for a debug readout: mode, tier, render scale, p50 / p95 against
// the budget, GPU p95 (temp allocator).
r3d_quality_readout :: proc(q: ^R3D_Quality_Auto) -> string {
    spec := R3D_QUALITY_TIERS[q.tier]
    mode := q.mode == .Auto ? "Auto" : q.mode == .Fixed ? "Fixed" : "Off"
    gpu := q.gpu_p95 >= 0 ? fmt.tprintf("  GPU p95 %.1f", q.gpu_p95) : ""
    return fmt.tprintf("Quality %s: %s  scale %.2f  p50 %.1f  p95 %.1f / %.1f ms%s%s", mode, R3D_QUALITY_TIER_NAMES[q.tier], spec.scale,
        q.p50, q.p95, r3d_quality_budget_ms(q), gpu, q.hidden || q.hitch_left > 0 ? "  (paused)" : "")
}

// The box r3d_quality_draw_readout fills when its text starts at x, y:
// {left, top, width, height}, padding included. Lay a HUD out around it.
r3d_quality_readout_rect :: proc(ui: ^Ui, q: ^R3D_Quality_Auto, x, y, scale: f32) -> [4]f32 {
    line := r3d_quality_readout(q)
    why := r3d_quality_reason(q)
    s := ui_text_size(ui, line, scale)
    w := s.x
    if len(why) > 0 { w = max(w, ui_text_size(ui, why, scale * 0.85).x) }
    h := len(why) > 0 ? s.y * 2.1 : s.y
    return {x - 6 * scale, y - 4 * scale, w + 12 * scale, h + 8 * scale}
}

// The readout and the last step's reason at x, y (between ui_hud_begin and
// ui_end).
r3d_quality_draw_readout :: proc(ui: ^Ui, q: ^R3D_Quality_Auto, x, y, scale: f32) {
    line := r3d_quality_readout(q)
    why := r3d_quality_reason(q)
    s := ui_text_size(ui, line, scale)
    w := s.x
    if len(why) > 0 { w = max(w, ui_text_size(ui, why, scale * 0.85).x) }
    h := len(why) > 0 ? s.y * 2.1 : s.y
    ui_rect(ui, {x - 6 * scale, y - 4 * scale, w + 12 * scale, h + 8 * scale}, {10, 12, 16, 190})
    ui_text_scaled(ui, x, y, line, {235, 238, 242, 255}, scale, UI_HUD_SHADOW)
    if len(why) > 0 { ui_text_scaled(ui, x, y + s.y * 1.15, why, {190, 196, 206, 230}, scale * 0.85, UI_HUD_SHADOW) }
}

// Settings choice row: "Auto", the six tiers best first, "Off".
R3D_QUALITY_CHOICES := [8]string{"Auto", "Ultra", "Very high", "High", "Medium", "Low", "Performance", "Off"}

// The settings' quality as a choice index and back.
r3d_quality_choice_from_settings :: proc "contextless" (s: Game_Settings) -> int {
    switch s.quality {
    case .Auto: return 0
    case .Off: return 7
    case .Fixed: return 1 + int(R3D_Quality_Tier.Ultra) - int(s.quality_tier)
    }
    return 0
}

r3d_quality_choice_to_settings :: proc "contextless" (choice: int, s: ^Game_Settings) {
    switch {
    case choice <= 0: s.quality = .Auto
    case choice >= 7: s.quality = .Off
    case:
        s.quality = .Fixed
        s.quality_tier = R3D_Quality_Tier(int(R3D_Quality_Tier.Ultra) - (choice - 1))
    }
}

r3d_quality_tier_from_key :: proc(key: string) -> (R3D_Quality_Tier, bool) {
    k := strings.to_lower(key, context.temp_allocator)
    for name, t in R3D_QUALITY_TIER_KEYS { if name == k { return t, true } }
    return .High, false
}

// Put a tier on the GL renderer: the look tier (gl3d_look_apply with the
// game's look; the cascade map size stays what gl3d_env_init got) and the
// render scale (internal size out_w x out_h times the scale, upscaled to the
// output with gl3d_set_upscale; 1 renders at the output size). Logs the
// step's reason once and clears q.changed. The game's UI and picking must use
// gl3d_output_size for the window and r.width / r.height for the frame.
gl3d_quality_apply :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, look: R3D_Look, q: ^R3D_Quality_Auto, out_w, out_h: i32) {
    if r == nil || out_w <= 0 || out_h <= 0 { return }
    if q.changed && q.reason_len > 0 { fmt.printfln("quality: %s (%s)", R3D_QUALITY_TIER_NAMES[q.tier], r3d_quality_reason(q)) }
    q.changed = false
    if q.mode == .Off { return }
    spec := R3D_QUALITY_TIERS[q.tier]
    gl3d_look_apply(r, env, look, spec.look)
    iw, ih := out_w, out_h
    if spec.scale < 1 {
        iw = max(i32(f32(out_w) * spec.scale + 0.5), 1)
        ih = max(i32(f32(out_h) * spec.scale + 0.5), 1)
    }
    if iw != r.width || ih != r.height { gl3d_resize(r, iw, ih) }
    gl3d_set_upscale(r, out_w, out_h)
}

@(private = "file")
quality_clamp_int :: proc "contextless" (v, lo, hi: int) -> int { return v < lo ? lo : (v > hi ? hi : v) }
