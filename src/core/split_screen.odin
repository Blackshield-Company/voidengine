package voidengine

// Split screen: where each local player's view goes on the screen, a 2D
// camera that frames several players at once (shared screen), and the 2D SDL
// renderer's sub-views. The 3D renderer's views are gl3d_view_begin / _end
// (gl3d_split.odin).
//
//   rects, n := ve.split_view_rects(players, settings.split, {sw, sh}, gap = 4)
//   for i in 0 ..< n { draw player i's view into rects[i]; its HUD inside rects[i] too }
//
// Layouts: 1 player is the whole screen; 2 players stack (Horizontal: one
// above the other, the usual racing split) or sit side by side (Vertical);
// Auto picks Horizontal on wide screens and Vertical on tall ones; 3 and 4
// players get the four quarters (with 3 the fourth quarter is free for a map,
// split_view_spare).

import "core:fmt"
import "core:math"
import SDL "vendor:sdl2"

Split_Layout :: enum u8 { Auto, Horizontal, Vertical }
SPLIT_LAYOUT_KEYS := [Split_Layout]string{.Auto = "auto", .Horizontal = "horizontal", .Vertical = "vertical"}
SPLIT_LAYOUT_NAMES := [Split_Layout]string{.Auto = "Auto", .Horizontal = "Top / bottom", .Vertical = "Side by side"}

// The layout Auto resolves to for n players on a screen of this shape.
split_layout_resolve :: proc "contextless" (n: int, layout: Split_Layout, screen: [2]f32) -> Split_Layout {
    if layout != .Auto { return layout }
    return screen.x >= screen.y ? .Horizontal : .Vertical
}

// Pixel rectangles (top-left origin) of n views (1..4) on screen, gap pixels
// between them. count is how many rects are valid (n clamped to 1..4).
split_view_rects :: proc "contextless" (n: int, layout: Split_Layout, screen: [2]f32, gap: f32 = 0) -> (rects: [4]Ui_Rect, count: int) {
    count = clampv(n, 1, 4)
    w, h := screen.x, screen.y
    g := max(gap, 0)
    switch count {
    case 1:
        rects[0] = {0, 0, w, h}
    case 2:
        if split_layout_resolve(2, layout, screen) == .Vertical {
            hw := math.floor((w - g) / 2)
            rects[0] = {0, 0, hw, h}
            rects[1] = {w - hw, 0, hw, h}
        } else {
            hh := math.floor((h - g) / 2)
            rects[0] = {0, 0, w, hh}
            rects[1] = {0, h - hh, w, hh}
        }
    case:
        hw := math.floor((w - g) / 2)
        hh := math.floor((h - g) / 2)
        rects[0] = {0, 0, hw, hh}
        rects[1] = {w - hw, 0, hw, hh}
        rects[2] = {0, h - hh, hw, hh}
        rects[3] = {w - hw, h - hh, hw, hh}
    }
    return
}

// The quarter left free with 3 players (a map or scores), ok = false otherwise.
split_view_spare :: proc "contextless" (n: int, screen: [2]f32, gap: f32 = 0) -> (r: Ui_Rect, ok: bool) {
    if n != 3 { return }
    rects, _ := split_view_rects(4, .Auto, screen, gap)
    return rects[3], true
}

// The cost of drawing n views compared with one at the same total pixels:
// each view repeats the per-view work (culling, shadows, draw calls). The
// auto quality governor scales its frame budget by this
// (r3d_quality_auto_set_views).
split_view_cost :: proc "contextless" (n: int) -> f32 {
    k := clampv(n, 1, 4)
    return 1 + 0.45 * f32(k - 1)
}

// ---------------------------------------------------------------------------
// Shared screen (2D): one camera that keeps every player in view
// ---------------------------------------------------------------------------

// The centre and zoom of a Camera2D that frames every point with margin
// pixels to spare on a view of view_size pixels, the zoom clamped to
// [min_zoom, max_zoom] (when even min_zoom cannot fit everyone, the game
// should split the screen or pull players together). fits is false then.
camera2d_frame_points :: proc "contextless" (points: [][2]f32, view_size: [2]f32, margin: f32 = 64, min_zoom: f32 = 0.25, max_zoom: f32 = 2) -> (centre: [2]f32, zoom: f32, fits: bool) {
    if len(points) == 0 { return {}, clampv(f32(1), min_zoom, max_zoom), true }
    lo, hi := points[0], points[0]
    for p in points[1:] {
        lo = {min(lo.x, p.x), min(lo.y, p.y)}
        hi = {max(hi.x, p.x), max(hi.y, p.y)}
    }
    centre = (lo + hi) * 0.5
    span := hi - lo
    avail := [2]f32{max(view_size.x - 2 * margin, 1), max(view_size.y - 2 * margin, 1)}
    want := max_zoom
    if span.x > 0 { want = min(want, avail.x / span.x) }
    if span.y > 0 { want = min(want, avail.y / span.y) }
    fits = want >= min_zoom
    zoom = clampv(want, min_zoom, max_zoom)
    return
}

// Ease a Camera2D toward the framing (rate per second, exponential), so the
// view does not jump when a player dashes. screen is the view's size in
// pixels: the camera's world view becomes screen / zoom.
camera2d_frame_follow :: proc(cam: ^Camera2D, centre: [2]f32, zoom: f32, screen: [2]f32, dt: f32, rate: f32 = 6) {
    a := 1 - math.exp(-rate * max(dt, 0))
    if dt <= 0 || rate <= 0 { a = 1 }
    cam.center += (centre - cam.center) * a
    want := screen / max(zoom, 1e-3)
    cam.view += (want - cam.view) * a
}

// ---------------------------------------------------------------------------
// 2D SDL renderer views
// ---------------------------------------------------------------------------

// Draw into one view: the SDL viewport moves to rect (so drawing at 0, 0 is
// the view's top-left) and drawing is clipped to it. End with sdl_view_end.
sdl_view_begin :: proc(renderer: ^SDL.Renderer, rect: Ui_Rect) {
    if renderer == nil { return }
    r := SDL.Rect{i32(rect.x), i32(rect.y), i32(rect.w), i32(rect.h)}
    SDL.RenderSetViewport(renderer, &r)
    clip := SDL.Rect{0, 0, r.w, r.h}
    SDL.RenderSetClipRect(renderer, &clip)
}

sdl_view_end :: proc(renderer: ^SDL.Renderer) {
    if renderer == nil { return }
    SDL.RenderSetClipRect(renderer, nil)
    SDL.RenderSetViewport(renderer, nil)
}

// clamp for any ordered type, contextless (the package's own clamp is f32 only).
clampv :: proc "contextless" (v, lo, hi: $T) -> T { return v < lo ? lo : (v > hi ? hi : v) }

// ---------------------------------------------------------------------------
// Join screen (UI kit): seats for the local players, who is on which device,
// and the keys that join, start and leave (input_players_join_update)
// ---------------------------------------------------------------------------

// Draw the join screen over the whole screen (between ui_hud_begin and
// ui_end). colors: one per seat (the players' colours in the game), or nil.
ui_join_screen_draw :: proc(ui: ^Ui, ps: ^Input_Players, screen: [2]f32, title: string, colors: []Ui_Color = nil, scale: f32 = 1, style := UI_MENU_STYLE_DEFAULT) {
    k := scale
    ui_rect(ui, {0, 0, screen.x, screen.y}, {6, 8, 12, 200})
    ts := ui_text_size(ui, title, 3.2 * k)
    ui_text_scaled(ui, (screen.x - ts.x) / 2, screen.y * 0.1, title, style.ink, 3.2 * k, style.shadow)
    seats := max(ps.max_players, 1)
    gap := 18 * k
    cw := min((screen.x - gap * f32(seats + 1)) / f32(seats), 280 * k)
    ch := 230 * k
    x0 := (screen.x - (cw * f32(seats) + gap * f32(seats - 1))) / 2
    y0 := screen.y * 0.3
    for i in 0 ..< seats {
        p := &ps.players[i]
        r := Ui_Rect{x0 + f32(i) * (cw + gap), y0, cw, ch}
        col := i < len(colors) ? colors[i] : style.accent
        ui_rect(ui, r, p.joined ? Ui_Color{20, 24, 32, 230} : Ui_Color{14, 16, 22, 170})
        ui_rect(ui, {r.x, r.y, r.w, 6 * k}, p.joined ? col : Ui_Color{60, 64, 72, 200})
        label := fmt.tprintf("P%d", i + 1)
        ls := ui_text_size(ui, label, 4 * k)
        ui_text_scaled(ui, r.x + (r.w - ls.x) / 2, r.y + 26 * k, label, p.joined ? col : style.dim, 4 * k, style.shadow)
        line1, line2: string
        switch {
        case p.joined && p.lost:
            line1, line2 = input_device_name(p.device), "pad unplugged: plug one in"
        case p.joined:
            line1, line2 = input_device_name(p.device), "ready"
        case i == input_players_count(ps):
            line1, line2 = "press to join", "Enter · Space · pad A"
        case:
            line1, line2 = "-", ""
        }
        s1 := ui_text_size(ui, line1, 1.5 * k)
        ui_text_scaled(ui, r.x + (r.w - s1.x) / 2, r.y + 120 * k, line1, p.joined ? style.ink : style.dim, 1.5 * k, style.shadow)
        s2 := ui_text_size(ui, line2, 1.1 * k)
        ui_text_scaled(ui, r.x + (r.w - s2.x) / 2, r.y + 160 * k, line2, style.dim, 1.1 * k, style.shadow)
    }
    n := input_players_count(ps)
    hint := "Enter (arrow keys) · Space (WASD) · pad A or Start: join"
    hint2 := n >= ps.min_players ? "the same key again: start  ·  Backspace / Q / pad B: leave  ·  Esc: back" : fmt.tprintf("%d players needed  ·  Backspace / Q / pad B: leave  ·  Esc: back", ps.min_players)
    h1 := ui_text_size(ui, hint, 1.3 * k)
    ui_text_scaled(ui, (screen.x - h1.x) / 2, y0 + ch + 40 * k, hint, style.ink, 1.3 * k, style.shadow)
    h2 := ui_text_size(ui, hint2, 1.1 * k)
    ui_text_scaled(ui, (screen.x - h2.x) / 2, y0 + ch + 74 * k, hint2, style.dim, 1.1 * k, style.shadow)
}
