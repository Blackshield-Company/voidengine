package kart_racer

// Local multiplayer: two to four players on one machine race each other and
// the AI in split screen (engine input_players.odin, gl3d_split.odin). Title
// -> Local multiplayer -> the join screen (Enter: arrow keys, Space: WASD,
// pad A: a pad; the same key again starts) -> the race, one view per player
// -> the result with every player's place. Each player has their own
// bindings for their device, rebindable on the Controls page (Player row) and
// saved per player. A pad pulled out mid-race pauses the game; plugging a pad
// in gives that player control back. Bumps and resets rumble the player's pad
// (Settings: Rumble).

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

PAD_CONTROLS :: `
throttle: PAD_A
brake: PAD_B
steer_left: PAD_DPAD_LEFT
steer_right: PAD_DPAD_RIGHT
handbrake: PAD_X
reset: PAD_Y
camera: PAD_RIGHTSHOULDER
axis steer: -steer_left +steer_right PAD_LEFTX
axis accel: +throttle PAD_TRIGGERRIGHT
axis decel: +brake PAD_TRIGGERLEFT
`
KEYS_LEFT :: `
throttle: W
brake: S
steer_left: A
steer_right: D
handbrake: LSHIFT
reset: R
camera: C
axis steer: -steer_left +steer_right
axis accel: +throttle
axis decel: +brake
`
KEYS_RIGHT :: `
throttle: UP
brake: DOWN
steer_left: LEFT
steer_right: RIGHT
handbrake: RCTRL
reset: RSHIFT
camera: PERIOD
axis steer: -steer_left +steer_right
axis accel: +throttle
axis decel: +brake
`

PLAYER_COLORS := [MAX_HUMANS]ve.Ui_Color{{230, 60, 50, 255}, {70, 130, 240, 255}, {240, 190, 40, 255}, {60, 190, 90, 255}}

local_init :: proc(p: ^Play, data_dir: string) {
    ve.input_players_init(&p.players, MAX_HUMANS, {pad = PAD_CONTROLS, keyboard_left = KEYS_LEFT, keyboard_right = KEYS_RIGHT}, min_players = 2, data_dir = data_dir)
    ve.game_menu_enable_local_play(&p.menu)
    ve.game_menu_enable_split(&p.menu)
    ve.game_menu_enable_haptics(&p.menu)
    ve.game_menu_set_players(&p.menu, &p.players)
    p.haptics = ve.haptics_from_settings(p.menu.settings)
}

// Title -> the join screen (players from the last session stay seated).
local_open_join :: proc(p: ^Play) {
    p.join_open = true
    ve.game_menu_close(&p.menu)
}

// One join-screen frame: seats fill and empty; start with two or more; Esc back.
local_join_frame :: proc(p: ^Play, input: ^ve.InputState) {
    if ve.input_is_key_pressed(input, .ESCAPE) { // Backspace and pad B leave a seat instead
        p.join_open = false
        ve.game_menu_open(&p.menu, .Title)
        return
    }
    j := ve.input_players_join_update(&p.players, input)
    if j.start { local_start(p) }
}

// A race with every seated player on the front rows, then the countdown.
local_start :: proc(p: ^Play) {
    p.join_open = false
    p.local = true
    n := ve.input_players_count(&p.players)
    race_destroy(&p.race)
    race_make(&p.race, p.seed, p.laps, 0, n)
    p.acc = 0
    p.finish_pos, p.dnf = 0, false
    p.local_pos = {}
    p.pevents = {}
    p.menu.settings.players = n
    ve.game_menu_close(&p.menu)
    ve.game_result_close(&p.result)
    ve.game_flow_start(&p.flow)
    p.countdown = ve.game_flow_countdown_number(&p.flow)
}

// Every local player's controls this frame (their own device and map).
local_inputs :: proc(p: ^Play, input: ^ve.InputState) {
    r := &p.race
    for i in 0 ..< r.humans {
        view := ve.input_players_view(&p.players, input, i)
        pin := player_input(&p.players.players[i].controls, &view)
        if pin.camera { p.local_cam[i] = (p.local_cam[i] + 1) % 2 }
        if i == 0 { r.pin = pin } else { r.pins[i] = pin }
    }
}

// Any player's pad Start pauses (Esc and player 1's pad go through the menu).
local_pause_pressed :: proc(p: ^Play, input: ^ve.InputState) -> bool {
    for i in 0 ..< p.race.humans {
        pl := &p.players.players[i]
        if pl.device.kind != .Pad || pl.lost { continue }
        pad := &input.pads[pl.device.pad]
        st := int(SDL.GameControllerButton.START)
        if pad.buttons[st] && !pad.prev[st] { return true }
    }
    return false
}

// The local rule: the race ends when every player has finished (or DNF_S
// after the leader); the best-placed player decides the outcome (top three:
// a win for the room).
local_decided :: proc(p: ^Play) -> bool {
    r := &p.race
    all_done := true
    for i in 0 ..< r.humans {
        c := &r.cars[i]
        if c.finished > 0 && p.local_pos[i] == 0 { p.local_pos[i] = position_of(r, i) }
        if c.finished == 0 { all_done = false }
    }
    timeout := r.leader_t > 0 && r.t - r.leader_t > DNF_S
    if !all_done && !timeout { return false }
    best, best_i := CARS + 1, -1
    for i in 0 ..< r.humans {
        if p.local_pos[i] > 0 && p.local_pos[i] < best { best, best_i = p.local_pos[i], i }
    }
    outcome := best <= PODIUM ? ve.Game_Outcome.Win : .Lose
    p.finish_pos = best_i >= 0 ? best : 0
    p.dnf = best_i < 0
    ve.game_flow_finish(&p.flow, outcome)
    headline := best_i < 0 ? "Nobody finished" : (best == 1 ? fmt.tprintf("P%d wins the race!", best_i + 1) : fmt.tprintf("P%d best of the room", best_i + 1))
    ve.game_result_open(&p.result, outcome, headline)
    for i in 0 ..< r.humans {
        c := &r.cars[i]
        dev := ve.input_device_name(p.players.players[i].device)
        if p.local_pos[i] > 0 {
            ve.game_result_line(&p.result, fmt.tprintf("P%d (%s): %s, %s, best lap %s", i + 1, dev, ordinal(p.local_pos[i]), lap_text(c.finished), lap_text(c.best_lap)))
        } else {
            ve.game_result_line(&p.result, fmt.tprintf("P%d (%s): did not finish (lap %d of %d)", i + 1, dev, clamp(c.laps + 1, 1, r.laps), r.laps))
        }
    }
    return true
}

// Bumps and resets rumble the player's pad: each local player's own pad, or
// in one-player races the first pad.
rumble_events :: proc(p: ^Play, input: ^ve.InputState) {
    r := &p.race
    for i in 0 ..< max(r.humans, 0) {
        ev := p.pevents[i]
        slot := -1
        if p.local {
            pl := &p.players.players[i]
            if pl.device.kind == .Pad && !pl.lost { slot = pl.device.pad }
        } else {
            for pad, k in input.pads { if pad.connected { slot = k; break } }
        }
        if slot < 0 { continue }
        switch {
        case .Reset in ev: ve.haptics_rumble(&p.haptics, input, slot, 0.8, 0.4, 0.35)
        case .Bump in ev: ve.haptics_rumble(&p.haptics, input, slot, 0.55, 0.25, 0.12)
        case .Offroad in ev: ve.haptics_rumble(&p.haptics, input, slot, 0.15, 0.3, 0.08)
        }
    }
}
