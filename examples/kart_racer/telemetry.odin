package kart_racer

// The sim car's telemetry (engine vehicle3d_sim.odin): a rev bar with the
// redline and the limiter, the gear, speed, traction control, each wheel's
// slip ratio and slip angle as bars, and a small tyre plot. --tyre-plot
// (shots) draws the tyre plot large: the longitudinal force against slip
// ratio, the lateral force against slip angle (both over the load, with the
// peaks marked), and the friction ellipse with each wheel's force in it.

import "core:fmt"
import "core:math"
import ve "voidengine:core"

tyre_plot := false

GREEN :: ve.Ui_Color{120, 230, 140, 255}
BLUE :: ve.Ui_Color{110, 180, 255, 255}
GRID :: ve.Ui_Color{200, 205, 215, 60}
DIM :: ve.Ui_Color{200, 205, 215, 160}
WHEEL_NAMES := [4]string{"FL", "FR", "RL", "RR"}

gear_text :: proc(g: int) -> string {
    switch g {
    case -1: return "R"
    case 0: return "N"
    }
    return fmt.tprint(g)
}

dot :: proc(ui: ^ve.Ui, x, y, size: f32, c: ve.Ui_Color) { ve.ui_rect(ui, {x - size / 2, y - size / 2, size, size}, c) }

// The telemetry panel (bottom right, above the speed) for a sim car.
draw_telemetry :: proc(ui: ^ve.Ui, v: ^ve.R3D_Vehicle, x, y, k: f32) {
    S := &v.sim
    E := &S.engine
    W, H := 330 * k, 228 * k
    ve.ui_rect(ui, {x, y, W, H}, PANEL)
    // revs: a bar to the limiter, the redline zone red, the needle white
    bx, by, bw, bh := x + 14 * k, y + 14 * k, W - 28 * k, 22 * k
    top := E.limiter_rpm * 1.05
    ve.ui_rect(ui, {bx, by, bw, bh}, {30, 34, 42, 220})
    red := bx + bw * E.redline_rpm / top
    ve.ui_rect(ui, {red, by, bx + bw - red, bh}, {150, 40, 36, 220})
    fill := bw * clamp(S.rpm / top, 0, 1)
    ve.ui_rect(ui, {bx, by + 3 * k, fill, bh - 6 * k}, S.limiter ? RED : S.rpm > E.redline_rpm ? AMBER : GREEN)
    for r := f32(1000); r < top; r += 1000 { ve.ui_rect(ui, {bx + bw * r / top, by + bh, 1.5 * k, 5 * k}, DIM) }
    ve.ui_text_scaled(ui, bx, by + bh + 8 * k, fmt.tprintf("%.0f rpm", S.rpm), INK, 1.3 * k, SHADOW)
    text_right(ui, bx + bw, by + bh + 8 * k, S.gearbox.mode == .Manual ? "MANUAL" : "AUTO", DIM, 1.1 * k)
    // gear, big; shifting shows the gear it goes to, dimmed
    gtxt := gear_text(S.shift_t > 0 ? S.next_gear : S.gear)
    ve.ui_text_scaled(ui, x + 18 * k, y + 64 * k, gtxt, S.shift_t > 0 ? DIM : INK, 5 * k, SHADOW)
    ve.ui_text_scaled(ui, x + 18 * k, y + 136 * k, "GEAR", DIM, 1.1 * k, SHADOW)
    // traction control and the clutch
    tc := S.tc_scale < 0.97
    ve.ui_rect(ui, {x + 18 * k, y + 160 * k, 52 * k, 20 * k}, tc ? ve.Ui_Color{230, 170, 40, 230} : {40, 46, 56, 220})
    ve.ui_text_scaled(ui, x + 30 * k, y + 164 * k, "TC", tc ? ve.Ui_Color{20, 20, 20, 255} : DIM, 1.1 * k)
    ve.ui_text_scaled(ui, x + 18 * k, y + 190 * k, fmt.tprintf("clutch %3.0f%%", S.clutch * 100), DIM, 1.0 * k, SHADOW)
    // per wheel: slip ratio (left bar, centre zero) and slip angle (right bar), peaks marked
    T := &S.tyre
    gx := x + 112 * k
    ve.ui_text_scaled(ui, gx, y + 64 * k, "slip ratio", DIM, 1.0 * k, SHADOW)
    ve.ui_text_scaled(ui, gx + 112 * k, y + 64 * k, "slip angle", DIM, 1.0 * k, SHADOW)
    for i in 0 ..< 4 {
        ry := y + (84 + f32(i) * 26) * k
        ve.ui_text_scaled(ui, gx - 24 * k, ry + 2 * k, WHEEL_NAMES[i], DIM, 1.0 * k)
        slip_bar(ui, gx, ry, 100 * k, 14 * k, S.slip_ratio[i] / (T.peak_slip * 3), 1.0 / 3)
        slip_bar(ui, gx + 112 * k, ry, 100 * k, 14 * k, S.slip_angle[i] / (T.peak_angle * 3), 1.0 / 3)
    }
}

// A bar from the centre: value in -1..1 of the full width, peak marks at +-peak.
@(private = "file")
slip_bar :: proc(ui: ^ve.Ui, x, y, w, h, value, peak: f32) {
    ve.ui_rect(ui, {x, y, w, h}, {30, 34, 42, 220})
    cx := x + w / 2
    v := clamp(value, -1, 1)
    c := abs(value) > peak * 1.15 ? RED : abs(value) > peak * 0.7 ? AMBER : GREEN
    if v >= 0 { ve.ui_rect(ui, {cx, y + 2, w / 2 * v, h - 4}, c) } else { ve.ui_rect(ui, {cx + w / 2 * v, y + 2, -w / 2 * v, h - 4}, c) }
    for s in ([]f32{-1, 1}) { ve.ui_rect(ui, {cx + s * w / 2 * peak - 1, y, 2, h}, INK) }
    ve.ui_rect(ui, {cx - 0.5, y, 1, h}, DIM)
}

// The tyre plot: force over load against slip, the friction ellipse.
draw_tyre_plot :: proc(ui: ^ve.Ui, v: ^ve.R3D_Vehicle, x, y, w, h, k: f32) {
    S := &v.sim
    T := &S.tyre
    ve.ui_rect(ui, {x, y, w, h}, {10, 12, 16, 200})
    ve.ui_text_scaled(ui, x + 16 * k, y + 12 * k, "Tyre: force / load against slip (own curve: rise u(2 - u) to the peak, then a bell down to the sliding share)", INK, 1.2 * k, SHADOW)
    pad := 16 * k
    gw := (w - pad * 4) / 3
    gy, gh := y + 52 * k, h - 92 * k
    load := T.nominal_load
    // graph 1: Fx / Fz against slip ratio 0..0.6
    plot_curve(ui, x + pad, gy, gw, gh, k, "longitudinal  Fx / Fz", "slip ratio", 0.6, T.mu_x * 1.1, T.peak_slip, BLUE, proc(T: ^ve.R3D_Tyre, s, load: f32) -> f32 {
        fx, _ := ve.r3d_tyre_force(T, s, 0, load, 1)
        return fx / load
    }, T, load, T.mu_x)
    // graph 2: |Fy| / Fz against slip angle 0..0.6 rad
    plot_curve(ui, x + pad * 2 + gw, gy, gw, gh, k, "lateral  |Fy| / Fz", "slip angle (rad)", 0.6, T.mu_y * 1.1, T.peak_angle, GREEN, proc(T: ^ve.R3D_Tyre, a, load: f32) -> f32 {
        _, fy := ve.r3d_tyre_force(T, 0, a, load, 1)
        return -fy / load
    }, T, load, T.mu_y)
    // graph 3: the friction ellipse with combined slip samples and the wheels
    ex := x + pad * 3 + gw * 2
    ve.ui_rect(ui, {ex, gy, gw, gh}, {22, 26, 32, 230})
    ve.ui_text_scaled(ui, ex + 8 * k, gy + 6 * k, "friction ellipse (combined slip)", INK, 1.1 * k, SHADOW)
    cx, cy := ex + gw / 2, gy + gh / 2 + 2 * k
    rx := min(gw, gh) * 0.36
    ry := rx
    for i in 0 ..< 180 {
        a := f32(i) / 180 * math.TAU
        dot(ui, cx + math.cos(a) * rx, cy - math.sin(a) * ry, 2 * k, DIM)
    }
    ve.ui_rect(ui, {cx - rx, cy, 2 * rx, 1}, GRID)
    ve.ui_rect(ui, {cx, cy - ry, 1, 2 * ry}, GRID)
    ve.ui_text_scaled(ui, cx + rx - 40 * k, cy + 4 * k, "Fx", DIM, 1.0 * k)
    ve.ui_text_scaled(ui, cx + 4 * k, cy - ry - 2 * k, "Fy", DIM, 1.0 * k)
    // combined-slip samples: rings of equal normalised slip
    for r in ([]f32{0.5, 1, 2}) {
        for i in 0 ..< 72 {
            th := f32(i) / 72 * math.TAU
            fx, fy := ve.r3d_tyre_force(T, r * T.peak_slip * math.cos(th), math.atan(r * math.tan(T.peak_angle) * math.sin(th)), load, 1)
            c := r == 1 ? BLUE : r < 1 ? GREEN : AMBER
            dot(ui, cx + fx / (T.mu_x * load) * rx, cy - fy / (T.mu_y * load) * ry, 2.5 * k, c)
        }
    }
    // the wheels now
    for i in 0 ..< 4 {
        fz := max(S.load[i], 1)
        px := cx + S.fx[i] / (T.mu_x * fz) * rx
        py := cy - S.fy[i] / (T.mu_y * fz) * ry
        dot(ui, px, py, 10 * k, INK)
        dot(ui, px, py, 7 * k, RED)
        // labels fanned out so wheels close together stay readable
        lx := px + (i % 2 == 0 ? -30 : 8) * k
        ly := py + (i < 2 ? -18 : 4) * k
        ve.ui_text_scaled(ui, lx, ly, WHEEL_NAMES[i], INK, 1.0 * k, SHADOW)
    }
    ve.ui_text_scaled(ui, ex + 8 * k, gy + gh - 18 * k, "rings: slip 0.5, 1, 2 x peak  ·  red: the wheels", DIM, 1.0 * k, SHADOW)
    ve.ui_text_scaled(ui, x + 16 * k, y + h - 30 * k,
        fmt.tprintf("mu_x %.2f  mu_y %.2f  peak slip %.2f  peak angle %.2f rad  slide %.2f / %.2f  load sensitivity %.2f  (dim: twice the nominal load)",
            T.mu_x, T.mu_y, T.peak_slip, T.peak_angle, T.slide_x, T.slide_y, T.load_sens), DIM, 1.1 * k, SHADOW)
}

@(private = "file")
plot_curve :: proc(ui: ^ve.Ui, x, y, w, h, k: f32, title, axis: string, max_x, max_y, peak: f32, c: ve.Ui_Color,
                   f: proc(T: ^ve.R3D_Tyre, s, load: f32) -> f32, T: ^ve.R3D_Tyre, load, mu: f32) {
    ve.ui_rect(ui, {x, y, w, h}, {22, 26, 32, 230})
    ve.ui_text_scaled(ui, x + 8 * k, y + 6 * k, title, INK, 1.1 * k, SHADOW)
    l, b := x + 34 * k, y + h - 26 * k
    pw, ph := w - 46 * k, h - 64 * k
    for i in 0 ..= 4 { // grid
        gy := b - ph * f32(i) / 4
        ve.ui_rect(ui, {l, gy, pw, 1}, GRID)
        ve.ui_text_scaled(ui, x + 4 * k, gy - 6 * k, fmt.tprintf("%.1f", max_y * f32(i) / 4), DIM, 0.9 * k)
    }
    for i in 0 ..= 6 {
        gx := l + pw * f32(i) / 6
        ve.ui_rect(ui, {gx, b - ph, 1, ph}, GRID)
        ve.ui_text_scaled(ui, gx - 8 * k, b + 6 * k, fmt.tprintf("%.1f", max_x * f32(i) / 6), DIM, 0.9 * k)
    }
    ve.ui_text_scaled(ui, l + pw - 90 * k, b - ph - 14 * k, axis, DIM, 1.0 * k)
    // the peak: a vertical line at the peak slip, a horizontal at mu
    px := l + pw * peak / max_x
    ve.ui_rect(ui, {px, b - ph, 1.5 * k, ph}, {255, 200, 80, 140})
    ve.ui_rect(ui, {l, b - ph * mu / max_y, pw, 1.5 * k}, {255, 200, 80, 140})
    ve.ui_text_scaled(ui, px + 4 * k, b - ph * mu / max_y - 16 * k, fmt.tprintf("peak %.2f @ %.2f", mu, peak), AMBER, 1.0 * k, SHADOW)
    N :: 240
    for i in 0 ..= N {
        s := max_x * f32(i) / N
        v2 := f(T, s, load * 2) // load sensitivity: the curve at twice the load, dimmer
        dot(ui, l + pw * s / max_x, b - ph * clamp(v2 / max_y, 0, 1), 2 * k, {c.r, c.g, c.b, 110})
        v := f(T, s, load)
        dot(ui, l + pw * s / max_x, b - ph * clamp(v / max_y, 0, 1), 3 * k, c)
    }
}
