package fighter

// Fighting-game genre sample (GENRES.md G8): two CPU players fight
// rounds over a simulated network with rollback netcode. Each peer runs its own
// Rollback_Session (rollback.odin) and its own CPU brain, which reads that
// peer's *predicted* state, the way a human would; the peers exchange inputs
// through a fake network with latency and jitter (out-of-order arrival). The
// match uses frame data, hit / block stun, pushback and chip (fight.odin), and
// motion inputs read from a buffer (236 + punch = lunge); a connected jab
// cancels into the lunge (fight_cancel), a 2-hit combo the plain link is not.
// At the end both peers must hold the identical confirmed state, equal to an
// offline replay of the logged inputs with no network at all: rollback hid the
// latency without changing the result. The last frame of peer 0 is rendered
// headless (SDL software renderer + engine UI) to a BMP.
// Jumps (up, up-forward, up-back), a launcher (down + punch) and an air kick
// (kick in the air) give air juggles: the engine's juggle limit, no air block
// and knockdown on landing (fight.odin, air section).
//   fighter                          play in a window against the CPU (P1: A / D walk, W jump, S crouch, F punch,
//                                    G kick; 236 = S, S+D, D); --play 2 for two players on one keyboard (P2:
//                                    arrows, K punch, L kick); R new match, Esc / pad Start pauses
//   fighter --seed N [--frames N] [--latency N] [--udp] [--shot out.bmp [--menu title|pause|settings|controls]]
//                                    the headless rollback match
// --udp sends the inputs through real loopback UDP sockets (net_udp.odin) with
// 1 in 4 packets dropped; each packet repeats the last 8 inputs.
// Prints one FIGHTER summary line; exit code 1 if the peers or the replay differ.

import "core:fmt"
import "core:mem"
import "core:net"
import "core:slice"
import "core:os"
import "core:strconv"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

TITLE :: "Void Engine fighter"

BTN_P :: u32(1) // punch
BTN_K :: u32(2) // kick
STAGE :: f32(4.5)
WALK :: f32(0.045)
MAX_HP :: 100

Move :: enum { Jab, Heavy, Sweep, Lunge, Rising, Air_Kick }

AIR := ve.FIGHT_AIR_DEFAULT

MOVES := [Move]ve.Fight_Move{
    .Jab   = {startup = 4, active = 2, recovery = 7, hitbox = {{0.2, 1.1}, {0.95, 1.4}}, damage = 5, hitstun = 14, blockstun = 8, pushback = 0.25, cancel_into = 1 << uint(Move.Lunge), cancel_window = 4},
    .Heavy = {startup = 9, active = 3, recovery = 16, hitbox = {{0.2, 0.9}, {1.15, 1.35}}, damage = 12, hitstun = 18, blockstun = 12, pushback = 0.45, chip = 1},
    .Sweep = {startup = 7, active = 3, recovery = 18, hitbox = {{0.2, 0.0}, {1.1, 0.4}}, damage = 9, hitstun = 16, blockstun = 10, pushback = 0.3},
    .Lunge = {startup = 10, active = 4, recovery = 20, hitbox = {{0.3, 0.6}, {1.45, 1.4}}, damage = 16, hitstun = 22, blockstun = 14, pushback = 0.8, chip = 3},
    // the launcher: an uppercut that lifts on hit, then jabs and air kicks juggle
    .Rising = {startup = 6, active = 4, recovery = 18, hitbox = {{0.1, 0.9}, {0.85, 2.1}}, damage = 8, hitstun = 20, blockstun = 10, pushback = 0.1, launch = {0.012, 0.13}, juggle = 1},
    .Air_Kick = {startup = 4, active = 5, recovery = 8, hitbox = {{0.1, -0.2}, {1.0, 0.7}}, damage = 7, hitstun = 16, blockstun = 9, pushback = 0.2, juggle = 1},
}

// The whole simulation state: plain data, no pointers, so a snapshot is a copy.
Match :: struct {
    f:      [2]ve.Fighter,
    input:  [2]ve.Fight_Input,
    wins:   [2]int,
    round:  int,
    frame:  int,
    hits:   [2]int,
    blocks: [2]int,
    lunges: [2]int,
    ko_wait: int, // frames of pause after a KO
    cancels:   [2]int, // jab -> lunge cancels (236P during a connected jab)
    max_combo: int,    // longest combo either side took
    jumps:     [2]int,
    launches:  [2]int, // launchers that lifted the other side
    juggles:   [2]int, // hits landed on an airborne opponent
    knockdowns: [2]int,
}

round_reset :: proc(m: ^Match) {
    for p in 0 ..< 2 {
        m.f[p] = {pos = {p == 0 ? -1.5 : 1.5, 0}, facing = p == 0 ? 1 : -1, hurtbox = {{-0.3, 0}, {0.3, 1.8}}, health = MAX_HP, move = -1}
        m.input[p] = {}
    }
}

match_step :: proc(m: ^Match, inputs: []ve.Input_Frame) {
    m.frame += 1
    if m.ko_wait > 0 {
        m.ko_wait -= 1
        if m.ko_wait == 0 { m.round += 1; round_reset(m) }
        return
    }
    moves := MOVES
    for p in 0 ..< 2 {
        f := &m.f[p]
        f.facing = m.f[1 - p].pos.x > f.pos.x ? 1 : -1
        dir := ve.fight_numpad(ve.input_frame_axis(inputs[p], 0), ve.input_frame_axis(inputs[p], 1), f.facing)
        ve.fight_input_push(&m.input[p], dir, inputs[p].buttons)
        f.blocking = (dir == 4 || dir == 1) && !f.airborne
        in_ := &m.input[p]
        if !ve.fight_actionable(f) {
            // special cancel: a connected jab into the lunge
            if f.move == int(Move.Jab) && ve.fight_input_motion(in_, "236", BTN_P) && ve.fight_cancel(f, slice.enumerated_array(&moves), int(Move.Lunge)) {
                ve.fight_input_consume(in_)
                m.cancels[p] += 1
                m.lunges[p] += 1
            }
            continue
        }
        started := false
        if f.airborne {
            switch {
            case ve.fight_input_motion(in_, "", BTN_K): started = ve.fight_start(f, int(Move.Air_Kick))
            case ve.fight_input_motion(in_, "", BTN_P): started = ve.fight_start(f, int(Move.Jab))
            }
            if started { ve.fight_input_consume(in_) }
            continue
        }
        switch {
        case ve.fight_input_motion(in_, "236", BTN_P): started = ve.fight_start(f, int(Move.Lunge)); if started { m.lunges[p] += 1 }
        case ve.fight_input_motion(in_, "", BTN_K): started = ve.fight_start(f, int(dir <= 3 ? Move.Sweep : Move.Heavy))
        case ve.fight_input_motion(in_, "", BTN_P): started = ve.fight_start(f, int(dir <= 3 ? Move.Rising : Move.Jab))
        }
        if started { ve.fight_input_consume(in_); continue }
        if dir >= 7 && ve.fight_jump(f, dir == 9 ? 1 : dir == 7 ? -1 : 0, AIR) { m.jumps[p] += 1; continue }
        if dir == 6 { f.pos.x += f.facing * WALK } else if dir == 4 { f.pos.x -= f.facing * WALK * 0.7 }
    }
    was_air := [2]bool{m.f[0].airborne, m.f[1].airborne}
    ev := ve.fight_step(&m.f[0], &m.f[1], slice.enumerated_array(&moves))
    if ev.a_hit { if ev.a_blocked { m.blocks[1] += 1 } else { m.hits[0] += 1 } }
    if ev.b_hit { if ev.b_blocked { m.blocks[0] += 1 } else { m.hits[1] += 1 } }
    if ev.a_hit && !ev.a_blocked { if was_air[1] { m.juggles[0] += 1 } else if m.f[1].airborne { m.launches[0] += 1 } }
    if ev.b_hit && !ev.b_blocked { if was_air[0] { m.juggles[1] += 1 } else if m.f[0].airborne { m.launches[1] += 1 } }
    for p in 0 ..< 2 {
        stunned := m.f[p].state == .Hitstun
        if ve.fight_air_step(&m.f[p], AIR) && stunned { m.knockdowns[p] += 1 }
    }
    m.max_combo = max(m.max_combo, m.f[0].combo, m.f[1].combo)
    // stage walls and body push: keep them apart and inside
    for p in 0 ..< 2 { m.f[p].pos.x = min(max(m.f[p].pos.x, -STAGE), STAGE) }
    gap := m.f[1].pos.x - m.f[0].pos.x
    if abs(gap) < 0.6 {
        mid := (m.f[0].pos.x + m.f[1].pos.x) * 0.5
        s: f32 = gap >= 0 ? 1 : -1
        m.f[0].pos.x = min(max(mid - s * 0.3, -STAGE), STAGE)
        m.f[1].pos.x = min(max(mid + s * 0.3, -STAGE), STAGE)
    }
    if m.f[0].health <= 0 || m.f[1].health <= 0 {
        if m.f[0].health > m.f[1].health { m.wins[0] += 1 } else if m.f[1].health > m.f[0].health { m.wins[1] += 1 }
        m.ko_wait = 60
    }
}

match_hash :: proc(m: ^Match) -> u64 {
    return ve.ser_hash(mem.ptr_to_bytes(m))
}

// --- rollback callbacks ------------------------------------------------------

cb_save :: proc(user: rawptr, out: ^[dynamic]u8) {
    append(out, ..mem.ptr_to_bytes((^Match)(user)))
}
cb_load :: proc(user: rawptr, state: []u8) {
    mem.copy((^Match)(user), raw_data(state), size_of(Match))
}
cb_step :: proc(user: rawptr, inputs: []ve.Input_Frame) {
    match_step((^Match)(user), inputs)
}

// --- CPU brain (outside the simulation: it only produces input) --------------

Brain :: struct {
    rng:   ve.Rng,
    plan:  [8]struct { x, y: f32, btn: u32 },
    n, at: int,
    hold:  int, // frames left on the current plan step
}

brain_think :: proc(b: ^Brain, m: ^Match, p: int) -> (out: ve.Input_Frame) {
    me, them := m.f[p], m.f[1 - p]
    fwd := me.facing
    if b.at < b.n {
        s := b.plan[b.at]
        input_frame_set(&out, s.x * fwd, s.y, s.btn)
        b.hold -= 1
        if b.hold <= 0 { b.at += 1; b.hold = 1 }
        return
    }
    b.n, b.at, b.hold = 0, 0, 1
    d := abs(them.pos.x - me.pos.x)
    threat := them.state == .Startup || them.state == .Active
    r := ve.rng_f32(&b.rng)
    push :: proc(b: ^Brain, x, y: f32, btn: u32) { b.plan[b.n] = {x, y, btn}; b.n += 1 }
    switch {
    case threat && d < 1.6 && r < 0.55: // block a few frames (stand or crouch)
        y: f32 = ve.rng_chance(&b.rng, 0.4) ? -1 : 0
        for _ in 0 ..< 4 { push(b, -1, y, 0) }
        b.hold = 4
    case d > 1.9:
        if r < 0.12 && d < 2.6 { push(b, 0, -1, 0); push(b, 1, -1, 0); push(b, 1, 0, 0); push(b, 1, 0, BTN_P); push(b, 0, 0, 0) } // 236P lunge
        else { push(b, 1, 0, 0); b.hold = 6 }
    case r < 0.22: push(b, 0, 0, BTN_P); push(b, 0, 0, 0)
    case r < 0.35: // jab, then 236P: cancels into the lunge if the jab connected
        push(b, 0, 0, BTN_P); push(b, 0, 0, 0); push(b, 0, -1, 0); push(b, 1, -1, 0); push(b, 1, 0, BTN_P); push(b, 0, 0, 0)
    case r < 0.55: push(b, 0, 0, BTN_K); push(b, 0, 0, 0)
    case r < 0.70: push(b, 0, -1, BTN_K); push(b, 0, 0, 0)
    case r < 0.80: push(b, 0, -1, 0); push(b, 1, -1, 0); push(b, 1, 0, 0); push(b, 1, 0, BTN_P); push(b, 0, 0, 0)
    case r < 0.84 && d < 1.3: // launcher, then chase it up with a jump and an air kick
        push(b, 0, -1, BTN_P); for _ in 0 ..< 3 { push(b, 0, 0, 0) }; push(b, 1, 1, 0); push(b, 0, 0, 0); push(b, 0, 0, BTN_K)
        b.hold = 3
    case r < 0.87 && d > 1.2 && d < 2.6: // jump in with a kick
        push(b, 1, 1, 0); push(b, 0, 0, 0); push(b, 0, 0, 0); push(b, 0, 0, BTN_K); push(b, 0, 0, 0)
        b.hold = 5
    case r < 0.92: push(b, -1, 0, 0); b.hold = 8
    case: push(b, 0, 0, 0); b.hold = 3
    }
    return brain_think(b, m, p)
}

input_frame_set :: proc(f: ^ve.Input_Frame, x, y: f32, btn: u32) {
    ve.input_frame_set_axis(f, 0, x)
    ve.input_frame_set_axis(f, 1, y)
    f.buttons = btn
}

// --- fake network --------------------------------------------------------------

Packet :: struct { to, player: int, tick: i64, frame: ve.Input_Frame, arrive: int }

Peer :: struct {
    m:     Match,
    s:     ve.Rollback_Session,
    brain: Brain,
}

SW, SH :: 960, 400

render :: proc(m: ^Match, stats: string, path: string, shot_menu: int = -1) -> bool {
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    draw(ren, m, stats, shot_menu)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

draw :: proc(ren: ^SDL.Renderer, m: ^Match, stats: string, shot_menu: int = -1) {
    SDL.SetRenderDrawColor(ren, 22, 20, 30, 255)
    SDL.RenderClear(ren)
    PX :: f32(90) // pixels per metre
    GY :: i32(330)
    to_px :: proc(p: [2]f32) -> [2]i32 { return {i32(480 + p.x * PX), GY - i32(p.y * PX)} }
    fill :: proc(ren: ^SDL.Renderer, b: ve.Fight_Box, c: [4]u8) {
        a, z := to_px(b.min), to_px(b.max)
        r := SDL.Rect{a.x, z.y, z.x - a.x, a.y - z.y}
        SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], c[3])
        SDL.RenderFillRect(ren, &r)
    }
    fill(ren, {{-STAGE - 0.3, -0.6}, {STAGE + 0.3, 0}}, {60, 54, 70, 255})
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    for p in 0 ..< 2 { // shadows stay on the floor while airborne
        f := &m.f[p]
        w := 0.35 - min(f.pos.y, 1.5) * 0.1
        fill(ren, {{f.pos.x - w, -0.08}, {f.pos.x + w, 0}}, {0, 0, 0, 120})
    }
    moves := MOVES
    colors := [2][4]u8{{80, 140, 230, 255}, {230, 110, 70, 255}}
    for p in 0 ..< 2 {
        f := &m.f[p]
        c := colors[p]
        if f.state == .Hitstun { c = {250, 250, 250, 255} } else if f.state == .Blockstun { c = {200, 200, 120, 255} }
        // a figure from boxes in the fighter's facing space (x forward, y up, metres)
        part :: proc(ren: ^SDL.Renderer, f: ^ve.Fighter, x0, y0, x1, y1: f32, c: [4]u8) {
            fill(ren, ve.fight_box_world(f, {{x0, y0}, {x1, y1}}), c)
        }
        dark := [4]u8{u8(f32(c[0]) * 0.6), u8(f32(c[1]) * 0.6), u8(f32(c[2]) * 0.6), 255}
        skin := [4]u8{226, 188, 150, 255}
        tuck := f.airborne ? f32(0.25) : 0
        lean := f.state == .Hitstun ? f32(-0.12) : f.state == .Active ? f32(0.08) : 0
        crouch := f.move == int(Move.Sweep) ? f32(0.4) : 0
        part(ren, f, -0.22, tuck, -0.04, 0.8 - crouch, dark)                       // back leg
        part(ren, f, 0.04, tuck * 0.6, 0.22, 0.8 - crouch, dark)                   // front leg
        part(ren, f, -0.24 + lean, 0.78 - crouch, 0.22 + lean, 1.45 - crouch, c)    // torso
        part(ren, f, -0.24 + lean, 0.78 - crouch, 0.22 + lean, 0.86 - crouch, {40, 30, 30, 255}) // belt
        part(ren, f, -0.12 + lean * 1.5, 1.48 - crouch, 0.14 + lean * 1.5, 1.78 - crouch, skin) // head
        part(ren, f, -0.12 + lean * 1.5, 1.66 - crouch, 0.14 + lean * 1.5, 1.72 - crouch, {200, 40, 40, 255}) // headband
        if (f.state == .Startup || f.state == .Active) && f.move >= 0 {
            hb := moves[Move(f.move)].hitbox
            ext := f.state == .Active ? hb.max.x : 0.35
            my := (hb.min.y + hb.max.y) / 2
            part(ren, f, 0.1, my - 0.07, ext, my + 0.07, f.move == int(Move.Heavy) || f.move == int(Move.Sweep) || f.move == int(Move.Air_Kick) ? dark : skin)
        } else {
            part(ren, f, 0.12 + lean, 1.05 - crouch, 0.34 + lean, 1.35 - crouch, skin) // guard
        }
        if f.state == .Active { fill(ren, ve.fight_box_world(f, moves[Move(f.move)].hitbox), {240, 40, 40, 70}) }
    }
    ui: ve.Ui
    th := ve.UI_THEME_DEFAULT
    th.text_scale = 1.5
    ve.ui_init(&ui, th)
    defer ve.ui_destroy(&ui)
    ve.ui_begin(&ui, {}, 20, 12, SW - 40)
    for p in 0 ..< 2 {
        w := f32(400) * f32(max(m.f[p].health, 0)) / MAX_HP
        x: f32 = p == 0 ? 470 - w : 490
        ve.ui_rect(&ui, {x, 16, w, 14}, {colors[p][0], colors[p][1], colors[p][2], 255})
    }
    ui.cursor.y += 26
    ve.ui_label(&ui, fmt.tprintf("round %d   wins %d - %d   frame %d", m.round + 1, m.wins[0], m.wins[1], m.frame))
    ve.ui_label(&ui, stats)
    ve.ui_draw_sdl(ve.ui_end(&ui), ren)
    if shot_menu >= 0 { shot_menu_draw(ren, ve.Game_Menu_Page(shot_menu)) }
}

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed: u64 = 3
    frames := 3600
    latency := 6
    shot := ""
    shot_menu := -1
    use_udp := false
    play := 0 // 0 headless, 1 vs CPU, 2 two players
    args := os.args
    if len(args) == 1 { play = 1 }
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--play": play = 1; if i + 1 < len(args) && args[i + 1] == "2" { i += 1; play = 2 }
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v
        case args[i] == "--frames" && i + 1 < len(args): i += 1; v, _ := strconv.parse_int(args[i]); frames = v
        case args[i] == "--latency" && i + 1 < len(args): i += 1; v, _ := strconv.parse_int(args[i]); latency = min(max(v, 0), ve.RB_REACH - 6)
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--menu" && i + 1 < len(args):
            i += 1
            page, parsed := ve.game_menu_page_from_string(args[i])
            if !parsed { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case args[i] == "--udp": use_udp = true
        case:
            fmt.eprintln("usage: fighter [--play [2]] | [--seed N] [--frames N] [--latency N] [--udp] [--shot FILE.bmp [--menu title|pause|settings|controls]]")
            os.exit(2)
        }
    }
    if play > 0 { run_window(play, seed); return }
    DELAY :: 2
    peers: [2]Peer
    for p in 0 ..< 2 {
        round_reset(&peers[p].m)
        peers[p].brain.rng = ve.rng_stream(seed, u64(p + 1))
        ve.rollback_init(&peers[p].s, 2, p, DELAY, {user = &peers[p].m, save = cb_save, load = cb_load, step = cb_step})
    }
    defer for &pe in peers { ve.rollback_destroy(&pe.s) }
    net_rng := ve.rng_stream(seed, 99)
    wire: [dynamic]Packet
    defer delete(wire)
    sent: [2][dynamic]ve.Input_Frame // what each player sent, by tick
    defer for s in sent { delete(s) }
    // --udp: the inputs travel through real loopback sockets (net_udp.odin), each
    // packet carrying the sender's last REDUNDANT inputs, with every 4th packet
    // dropped on both sides; what arrives still waits out the simulated latency.
    hosts: [2]ve.Net_Udp_Host
    conn: [2]int
    udp_lost, udp_packets: int
    if use_udp {
        if !ve.net_udp_open(&hosts[0], 0, true) || !ve.net_udp_open(&hosts[1], 0, false) { fmt.eprintln("fighter: no UDP sockets"); os.exit(1) }
        conn[1] = ve.net_udp_connect(&hosts[1], {net.IP4_Loopback, hosts[0].port})
        conn[0] = -1
        for k in 0 ..< 200 {
            now := i64(k) * 10
            for ev in ve.net_udp_poll(&hosts[0], now) { if ev.kind == .Connected { conn[0] = ev.conn } }
            ve.net_udp_poll(&hosts[1], now)
            if conn[0] >= 0 && ve.net_udp_connected(&hosts[1], conn[1]) { break }
        }
        if conn[0] < 0 { fmt.eprintln("fighter: UDP handshake failed"); os.exit(1) }
        hosts[0].drop_every = 4
        hosts[1].drop_every = 4
    }
    defer if use_udp { ve.net_udp_close(&hosts[0]); ve.net_udp_close(&hosts[1]) }
    REDUNDANT :: 8
    udp_send :: proc(h: ^ve.Net_Udp_Host, conn: int, sent: []ve.Input_Frame, t: i64) {
        buf: [dynamic]u8
        defer delete(buf)
        for k := max(t - REDUNDANT + 1, 0); k <= t; k += 1 {
            tk := k
            append(&buf, ..mem.ptr_to_bytes(&tk))
            f := sent[k]
            append(&buf, ..mem.ptr_to_bytes(&f))
        }
        ve.net_udp_send(h, conn, .Unreliable, buf[:])
    }
    udp_recv :: proc(h: ^ve.Net_Udp_Host, to, from: int, now: i64, frame, latency: int, wire: ^[dynamic]Packet, net_rng: ^ve.Rng) -> (packets: int) {
        REC :: size_of(i64) + size_of(ve.Input_Frame)
        for ev in ve.net_udp_poll(h, now) {
            if ev.kind != .Message { continue }
            packets += 1
            for o := 0; o + REC <= len(ev.data); o += REC {
                pk := Packet{to = to, player = from, arrive = frame + latency + ve.rng_range_i(net_rng, 0, 3)}
                mem.copy(&pk.tick, &ev.data[o], size_of(i64))
                mem.copy(&pk.frame, &ev.data[o + size_of(i64)], size_of(ve.Input_Frame))
                append(wire, pk)
            }
        }
        return
    }
    last_t: [2]i64
    for frame in 0 ..< frames {
        for p in 0 ..< 2 {
            pe := &peers[p]
            f := brain_think(&pe.brain, &pe.m, p)
            t := ve.rollback_add_local_input(&pe.s, f)
            for i64(len(sent[p])) <= t { append(&sent[p], ve.Input_Frame{}) }
            sent[p][t] = f
            last_t[p] = t
            if use_udp { udp_send(&hosts[p], conn[p], sent[p][:], t); udp_packets += 1 } else {
                append(&wire, Packet{to = 1 - p, player = p, tick = t, frame = f, arrive = frame + latency + ve.rng_range_i(&net_rng, 0, 3)})
            }
        }
        if use_udp {
            now := i64(frame) * 16
            for p in 0 ..< 2 { udp_recv(&hosts[p], p, 1 - p, now, frame, latency, &wire, &net_rng) }
        }
        // deliver (any order: jitter reorders packets)
        for i := 0; i < len(wire); {
            if wire[i].arrive <= frame {
                pk := wire[i]
                ve.rollback_add_remote_input(&peers[pk.to].s, pk.player, pk.tick, pk.frame)
                unordered_remove(&wire, i)
            } else { i += 1 }
        }
        for &pe in peers { ve.rollback_advance(&pe.s) }
    }
    if use_udp {
        // the last packets may have been dropped: repeat them (redundancy covers the tail), then collect
        for k in 0 ..< 4 {
            for p in 0 ..< 2 { udp_send(&hosts[p], conn[p], sent[p][:], last_t[p]); udp_packets += 1 }
            now := i64(frames + k) * 16
            for p in 0 ..< 2 { udp_recv(&hosts[p], p, 1 - p, now, frames, 0, &wire, &net_rng) }
        }
        udp_lost = hosts[0].sent_count / 4 + hosts[1].sent_count / 4
    }
    // drain the wire, apply the last corrections, then compare a confirmed tick
    for pk in wire { ve.rollback_add_remote_input(&peers[pk.to].s, pk.player, pk.tick, pk.frame) }
    for &pe in peers { ve.rollback_advance(&pe.s) }
    c := min(ve.rollback_confirmed_tick(&peers[0].s), ve.rollback_confirmed_tick(&peers[1].s))
    bad := 0
    hashes: [2]u64
    for p in 0 ..< 2 {
        s := &peers[p].s
        slot := int(c % ve.RB_WINDOW) // state before tick c = after ticks 0 .. c-1, all confirmed
        if s.desync || s.state_tick[slot] != c { bad += 1; fmt.eprintfln("peer %d: no state for tick %d (desync %v)", p, c, s.desync); continue }
        hashes[p] = ve.ser_hash(s.state[slot][:])
    }
    // offline replay of the logged inputs, no network, no rollback
    ref: Match
    round_reset(&ref)
    for t in 0 ..< c {
        ins: [2]ve.Input_Frame
        for p in 0 ..< 2 { if t >= DELAY && t < i64(len(sent[p])) { ins[p] = sent[p][t] } }
        match_step(&ref, ins[:])
    }
    ref_hash := match_hash(&ref)
    if hashes[0] != hashes[1] { bad += 1; fmt.eprintln("peers disagree") }
    if hashes[0] != ref_hash { bad += 1; fmt.eprintln("peer state differs from the offline replay") }
    for f in ref.f { if abs(f.pos.x) > STAGE || f.health > MAX_HP || f.pos.y < 0 || f.juggle > ve.FIGHT_JUGGLE_LIMIT { bad += 1 } }
    m := &peers[0].m
    stats := fmt.tprintf("%slatency %d-%d frames, delay %d   rollbacks %d   resim %d ticks   peers == replay: %v", use_udp ? "UDP loopback, 1 in 4 lost, " : "", latency, latency + 3, DELAY, peers[0].s.rollbacks + peers[1].s.rollbacks, peers[0].s.resim_ticks + peers[1].s.resim_ticks, bad == 0)
    saved := len(shot) == 0 || render(m, stats, shot, shot_menu)
    fmt.printfln("FIGHTER seed=%d frames=%d latency=%d confirmed_tick=%d rounds=%d wins=%d-%d hits=%d/%d blocks=%d/%d lunges=%d/%d cancels=%d/%d max_combo=%d jumps=%d/%d launches=%d/%d juggles=%d/%d knockdowns=%d/%d rollbacks=%d resim=%d udp_packets=%d udp_dropped~%d hash=%x replay_match=%v shot=%s%s",
        seed, frames, latency, c, ref.round, ref.wins[0], ref.wins[1], ref.hits[0], ref.hits[1], ref.blocks[0], ref.blocks[1], ref.lunges[0], ref.lunges[1], ref.cancels[0], ref.cancels[1], ref.max_combo,
        ref.jumps[0], ref.jumps[1], ref.launches[0], ref.launches[1], ref.juggles[0], ref.juggles[1], ref.knockdowns[0], ref.knockdowns[1],
        peers[0].s.rollbacks + peers[1].s.rollbacks, peers[0].s.resim_ticks + peers[1].s.resim_ticks, udp_packets, udp_lost, ref_hash, bad == 0, shot, saved ? "" : " (not saved)")
    if bad > 0 { os.exit(1) }
}
