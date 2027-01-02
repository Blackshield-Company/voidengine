package voidengine

// A debug panel for a lockstep session (lockstep.odin): the turn, the input
// delay, turn time and input latency, stalls, the turns waiting, and the
// desync report (turn, peer, expected and got) when the host found one.
//   lockstep_overlay_draw(&ui, lockstep_overlay_info(&peer, rtt_ms), 16, 200)

import "core:fmt"

Lockstep_Overlay_Info :: struct {
    turn:          i64,
    delay:         int, // turns
    turn_ticks:    int,
    turn_ms:       f64, // mean time between turns
    latency_ms:    f64, // mean input latency (command given -> executed)
    latency_max:   i64,
    stalls:        int,
    ticks:         i64,
    backlog:       int, // bundled turns not yet run
    hashes:        int, // turn hashes computed (sent every hash_every turns)
    rtt_ms:        f32, // the transport's, when known
    desync:        Lockstep_Desync,
}

lockstep_overlay_info :: proc(p: ^Lockstep_Peer, rtt_ms: f32 = 0) -> Lockstep_Overlay_Info {
    return {
        turn = p.turn, delay = p.delay, turn_ticks = p.turn_ticks, turn_ms = lockstep_peer_turn_ms(p),
        latency_ms = lockstep_peer_input_latency_ms(p), latency_max = p.lat_max, stalls = p.stalls, ticks = p.ticks,
        backlog = lockstep_peer_backlog(p), hashes = len(p.hashes), rtt_ms = rtt_ms, desync = p.desync,
    }
}

// The panel at (x0, y0); returns its height.
lockstep_overlay_draw :: proc(ui: ^Ui, n: Lockstep_Overlay_Info, x0, y0: f32, scale: f32 = 1, title := "Lockstep") -> f32 {
    line := 17 * scale
    rows := n.desync.found ? 11 : 8
    w := 330 * scale
    h := 10 * scale + line * f32(rows + 1) + 10 * scale
    ui_rect(ui, {x0, y0, w, h}, {10, 12, 16, 215})
    ink := Ui_Color{226, 228, 232, 255}
    dim := Ui_Color{150, 156, 166, 255}
    warn := Ui_Color{240, 190, 90, 255}
    bad := Ui_Color{255, 96, 86, 255}
    x, y := x0 + 10 * scale, y0 + 8 * scale
    ui_text_scaled(ui, x, y, title, {150, 200, 240, 255}, 1.25 * scale)
    y += line
    row :: proc(ui: ^Ui, x, y, scale: f32, k, v: string, ink, dim: Ui_Color) {
        ui_text_scaled(ui, x, y, k, dim, 1.1 * scale)
        ui_text_scaled(ui, x + 150 * scale, y, v, ink, 1.1 * scale)
    }
    row(ui, x, y, scale, "turn", fmt.tprintf("%d (%d tick%s each)", n.turn, n.turn_ticks, n.turn_ticks == 1 ? "" : "s"), ink, dim); y += line
    row(ui, x, y, scale, "input delay", fmt.tprintf("%d turns", n.delay), ink, dim); y += line
    row(ui, x, y, scale, "turn time", fmt.tprintf("%.0f ms", n.turn_ms), ink, dim); y += line
    row(ui, x, y, scale, "input latency", fmt.tprintf("%.0f ms (max %d)", n.latency_ms, n.latency_max), ink, dim); y += line
    row(ui, x, y, scale, "ping (rtt)", n.rtt_ms > 0 ? fmt.tprintf("%.0f ms", n.rtt_ms) : "-", ink, dim); y += line
    row(ui, x, y, scale, "stalls", fmt.tprintf("%d of %d ticks", n.stalls, n.ticks + i64(n.stalls)), n.stalls > 0 ? warn : ink, dim); y += line
    row(ui, x, y, scale, "turns waiting", fmt.tprintf("%d", n.backlog), ink, dim); y += line
    if !n.desync.found {
        row(ui, x, y, scale, "state hashes", fmt.tprintf("%d, in sync", n.hashes), {140, 230, 140, 255}, dim)
        return h
    }
    row(ui, x, y, scale, "state hashes", "DESYNC", bad, dim); y += line
    row(ui, x, y, scale, "at turn / peer", fmt.tprintf("%d / %d", n.desync.turn, n.desync.player), bad, dim); y += line
    row(ui, x, y, scale, "expected", fmt.tprintf("%016x", n.desync.expected), ink, dim); y += line
    row(ui, x, y, scale, "got", fmt.tprintf("%016x", n.desync.got), bad, dim)
    return h
}
