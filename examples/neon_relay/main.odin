package neon_relay

// Neon Relay: a 2D vertical slice on Void Engine (made from the engine's
// templates/game2d), in the engine's neon look (cyan and magenta over matte
// black). A merc crosses a rain-soaked rooftop into a server hall, takes down
// the security droid and grabs the data core.
//
//   ./neon_relay                       play (A/D or arrows / left stick, Space jump, J or F / pad B fire,
//                                      S+Space drop, F5 save, F9 load, Esc quit)
//   ./neon_relay --smoke 1800          headless: an autopilot plays the slice (fight, climb, take the core),
//                                      checks it and a mid-run save/load replay
//   ./neon_relay --post off              2D post (bloom + grade) off; or another look name (default neon_night, F7 toggles)
//   ./neon_relay --shot out.bmp        render one frame at window size without a window (software renderer) and exit
//                [--post LOOK|off] [--at start|fight|core]
//
// Layout: game.odin = simulation, render.odin = window, drawing, sound and HUD,
// art.odin = the pixel art (text sprites), assets/ = files loaded at run time.

import "core:fmt"
import "core:os"
import "core:strconv"
import ve "voidengine:core"

TITLE :: "Neon Relay"
VIEW_W, VIEW_H :: 480, 270 // internal resolution (16:9), scaled to the window

CONTROLS :: `
left: A LEFT PAD_DPAD_LEFT
right: D RIGHT PAD_DPAD_RIGHT
down: S DOWN PAD_DPAD_DOWN
jump: SPACE W UP PAD_A
attack: J F K PAD_B
quit: ESCAPE PAD_BACK
save: F5
load: F9
post: F7
`

// 2D post look (engine post2d.odin: bloom + grade from the same presets as 3D), "off" for none
post_look := "neon_night"

main :: proc() {
    smoke := 0
    shot, at := "", ""
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--smoke" && i + 1 < len(args):
            i += 1; smoke, _ = strconv.parse_int(args[i])
        case args[i] == "--shot" && i + 1 < len(args):
            i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args):
            i += 1; at = args[i]
        case args[i] == "--post" && i + 1 < len(args):
            i += 1; post_look = args[i]
        case:
            fmt.eprintln("usage: neon_relay [--smoke N] [--shot FILE.bmp [--post LOOK|off] [--at start|fight|core]]")
            os.exit(2)
        }
    }
    if !ve.game_enter_dir("assets") {
        fmt.eprintln("neon_relay: assets/ not found next to the executable or in the working directory")
        os.exit(1)
    }
    if smoke > 0 { os.exit(run_smoke(smoke) ? 0 : 1) }
    if len(shot) > 0 { os.exit(render_shot(shot, at) ? 0 : 1) }
    run_window()
}

// The smoke autopilot: a deterministic function of the simulation state (a
// replay from a save gives the same input). Shoot the droid from range, then
// go right, hopping over whatever blocks the way, to the data core.
autopilot_input :: proc(s: ^Sim) -> (in_: Sim_Input) {
    p := &s.player
    if p.hp.dead { return }
    target := s.core.x + s.core.w / 2
    foe_up := !s.foe.hp.dead
    if foe_up { target = centre_x(s.foe.body) }
    d := target - centre_x(p.body)
    dy := abs((p.body.y + p.body.h) - (s.foe.body.y + s.foe.body.h))
    if foe_up && abs(d) < 170 && dy < 40 {
        in_.attack = true // stand and fire (the shot turns toward the droid)
        return
    }
    if core_taken(s) { return }
    in_.move_x = d > 0 ? 1 : -1
    // blocked while pushing on the ground: jump
    if p.state.grounded && abs(p.state.vel.x) < 20 && s.steps % 30 == 0 { in_.jump = true }
    in_.jump_held = in_.jump || (!p.state.grounded && p.state.vel.y < 0)
    return
}

run_smoke :: proc(steps: int) -> bool {
    s: Sim
    sim_init(&s)
    defer sim_destroy(&s)
    half := steps / 2
    saved: Sim_Snapshot
    shots, hits_taken, foe_died_at, core_at := 0, 0, -1, -1
    for i in 0 ..< steps {
        if i == half { saved = smoke_save(&s) }
        sim_step(&s, autopilot_input(&s))
        if .Shot in s.events { shots += 1 }
        if .Hit_Player in s.events { hits_taken += 1 }
        if .Foe_Died in s.events { foe_died_at = i }
        if .Pickup in s.events { core_at = i }
        // never inside a wall (inset: on a ramp the body stands on its centre, so a
        // corner may graze the next tile by a few px where the ramp meets the floor)
        b := s.player.body
        if ve.collision_box_blocked(&s.grid, {b.x + 1, b.y + 1, b.w - 2, b.h - 6}) { fmt.eprintln("SMOKE: player inside a wall at step", i); return false }
    }
    ok := s.foe.hp.dead && core_taken(&s) && s.deaths == 0 && hits_taken > 0
    end_body, end_hp, end_foe, end_core := s.player.body, s.player.hp.hp, s.foe.hp.hp, core_taken(&s)
    if !smoke_load_and_replay(&s, saved, half, steps) || s.player.body != end_body || s.player.hp.hp != end_hp ||
       s.foe.hp.hp != end_foe || core_taken(&s) != end_core {
        ok = false
        fmt.eprintln("SMOKE: save/load replay diverged")
    }
    fmt.printfln("SMOKE neon_relay steps=%d shots=%d foe_down=%.1f s core=%.1f s hp=%.0f hits_taken=%d deaths=%d jumps=%d pos=(%.0f, %.0f) %s",
        s.steps, shots, f32(foe_died_at + 1) * STEP, f32(core_at + 1) * STEP, s.player.hp.hp, hits_taken, s.deaths, s.jumps,
        s.player.body.x, s.player.body.y, ok ? "OK" : "FAIL")
    return ok
}

// Save/load check for --smoke: a save written to disk mid-run, loaded back and
// replayed with the same input must end exactly where the run ended.
Sim_Snapshot :: struct { dir: string }

smoke_save :: proc(s: ^Sim) -> Sim_Snapshot {
    tmp, _ := os.temp_directory(context.temp_allocator)
    dir := fmt.tprintf("%s/neon_relay-smoke", tmp)
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_save(s, &w)
    if ve.save_write(dir, "smoke", SAVE_MAGIC, SAVE_VERSION, "smoke", w.buf[:]) != .None { return {} }
    return {dir = dir}
}

smoke_load_and_replay :: proc(s: ^Sim, snap: Sim_Snapshot, from, to: int) -> bool {
    if len(snap.dir) == 0 { return false }
    defer os.remove_all(snap.dir)
    slot, err := ve.save_read(snap.dir, "smoke", SAVE_MAGIC)
    if err != .None { return false }
    defer ve.save_slot_destroy(&slot)
    if slot.version != SAVE_VERSION || !sim_load(s, slot.payload) { return false }
    for _ in from ..< to { sim_step(s, autopilot_input(s)) }
    return true
}

// Shots: run the autopilot headless to a moment of the slice.
shot_prepare :: proc(s: ^Sim, at: string) -> bit_set[Sim_Event] {
    ev: bit_set[Sim_Event]
    for _ in 0 ..< 3600 {
        switch at {
        case "fight":
            live := 0
            for b in s.bolts { if b.life > 0 { live += 1 } }
            if s.foe.hp.hp < FOE_HP * 0.6 && live >= 2 { return ev }
        case "core": if core_taken(s) { return ev }
        case: return ev
        }
        sim_step(s, autopilot_input(s))
        ev += s.events
    }
    return ev
}
