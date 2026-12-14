package voidengine

// Local multiplayer input: up to INPUT_MAX_PLAYERS players on one machine,
// each bound to a device (a pad slot, the whole keyboard, or one half of it)
// with an action map of its own, built on input_actions.odin. A game reads a
// player's input through input_players_view, an InputState holding only that
// player's device, so every input_action_* / input_axis_* call works per
// player unchanged.
//
//   ps: ve.Input_Players
//   ve.input_players_init(&ps, 4, {pad = PAD_CONTROLS, keyboard_left = KB_LEFT, keyboard_right = KB_RIGHT})
//   join screen, every frame:
//       j := ve.input_players_join_update(&ps, &e.input)   // Enter / Space / pad A joins, again starts
//       if j.start { begin the match with ve.input_players_count(&ps) players }
//   in play, every frame:
//       ve.input_players_hotplug(&ps, &e.input)              // an unplugged pad's player waits for the next one
//       for i in 0 ..< ve.INPUT_MAX_PLAYERS {
//           if !ps.players[i].joined { continue }
//           view := ve.input_players_view(&ps, &e.input, i)
//           steer := ve.input_axis_value(&ps.players[i].controls, &view, "steer")
//       }
//
// Pads live in InputState.pads by slot (opened at start and on
// CONTROLLERDEVICEADDED, freed on REMOVED). Scripted checks attach virtual
// pads (input_pad_attach_virtual) and set their buttons / axes directly, so
// two or four players can be driven headless with no device.
//
// Join keys (fixed, shown on the join screen): Enter joins on the right half
// of the keyboard (arrows), Space on the left half (WASD), pad A or Start on
// that pad; the same key again, once at least min_players have joined,
// starts. Backspace / Q / pad B leave (right half, left half, pad).
// Per-player bindings save as controls_p<N>_<device>.cfg next to the
// settings (input_players_save / _load), so player 2's pad layout is kept
// apart from player 1's keyboard one.

import "core:fmt"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"

INPUT_MAX_PADS :: 4
INPUT_MAX_PLAYERS :: 4

Input_Pad :: struct {
    ctrl:      ^SDL.GameController, // nil for a virtual pad (scripted checks)
    id:        SDL.JoystickID,      // instance id (SDL), -1 for virtual
    connected: bool,
    virtual:   bool,
    serial:    u32, // order of connection (InputState.pad_serial when it came)
    buttons:   [15]bool,
    prev:      [15]bool,
    axes:      [6]f32, // SDL.GameControllerAxis order, -1..1 (triggers 0..1)
    axes_prev: [6]f32,
    // motion sensors when the pad has them (input_pad_sensors_enable)
    has_gyro:  bool,
    has_accel: bool,
    gyro:      [3]f32, // rad/s
    accel:     [3]f32, // m/s^2
}

// Open SDL joystick device index `device_index` into the first free slot
// (no-op when it is already open). Returns the slot or -1.
input_pads_open :: proc(input: ^InputState, device_index: i32) -> int {
    if !SDL.IsGameController(device_index) { return -1 }
    id := SDL.JoystickGetDeviceInstanceID(device_index)
    for p in input.pads { if p.connected && !p.virtual && p.id == id { return -1 } }
    for &p, i in input.pads {
        if p.connected { continue }
        c := SDL.GameControllerOpen(device_index)
        if c == nil { return -1 }
        input.pad_serial += 1
        p = {ctrl = c, id = id, connected = true, serial = input.pad_serial}
        report_println("Gamepad connected:", SDL.GameControllerName(c), "slot", i)
        input_pads_sync_primary(input)
        input.pads_changed = true
        return i
    }
    return -1
}

// A pad with no device in a slot, for scripted input (set its buttons / axes
// each frame). Returns the slot or -1 when the slot is taken by a real pad.
input_pad_attach_virtual :: proc(input: ^InputState, slot: int) -> int {
    if slot < 0 || slot >= INPUT_MAX_PADS { return -1 }
    p := &input.pads[slot]
    if p.connected && !p.virtual { return -1 }
    input.pad_serial += 1
    p^ = {id = -1, connected = true, virtual = true, serial = input.pad_serial}
    input.pads_changed = true
    return slot
}

// Unplug a slot (real or virtual), as CONTROLLERDEVICEREMOVED does.
input_pad_detach :: proc(input: ^InputState, slot: int) {
    if slot < 0 || slot >= INPUT_MAX_PADS { return }
    p := &input.pads[slot]
    if !p.connected { return }
    if p.ctrl != nil { SDL.GameControllerClose(p.ctrl) }
    p^ = {id = -1}
    input.pads_changed = true
    input_pads_sync_primary(input)
}

// The first connected real pad is input.pad (what single-player code reads).
@(private = "file")
input_pads_sync_primary :: proc(input: ^InputState) {
    input.pad = nil
    for p in input.pads {
        if p.connected && p.ctrl != nil { input.pad = p.ctrl; return }
    }
}

// Hot-plug events (engine_run passes every event through input_process_event).
input_pads_event :: proc(input: ^InputState, event: ^SDL.Event) {
    #partial switch event.type {
    case .CONTROLLERDEVICEADDED:
        input_pads_open(input, event.cdevice.which)
    case .CONTROLLERDEVICEREMOVED:
        for p, i in input.pads {
            if p.connected && !p.virtual && p.id == SDL.JoystickID(event.cdevice.which) {
                report_println("Gamepad disconnected: slot", i)
                input_pad_detach(input, i)
            }
        }
    case .CONTROLLERSENSORUPDATE:
        for &p in input.pads {
            if !p.connected || p.virtual || p.id != SDL.JoystickID(event.csensor.which) { continue }
            d := event.csensor.data
            if event.csensor.sensor == i32(SDL.SensorType.GYRO) { p.gyro = {d[0], d[1], d[2]} }
            if event.csensor.sensor == i32(SDL.SensorType.ACCEL) { p.accel = {d[0], d[1], d[2]} }
        }
    }
}

// Read every real pad's buttons and axes (virtual pads keep what the script set).
input_pads_poll :: proc(input: ^InputState) {
    for &p in input.pads {
        if !p.connected || p.ctrl == nil { continue }
        for b in 0 ..< len(p.buttons) {
            p.buttons[b] = SDL.GameControllerGetButton(p.ctrl, SDL.GameControllerButton(b)) != 0
        }
        for a in 0 ..< len(p.axes) {
            p.axes[a] = clamp(f32(SDL.GameControllerGetAxis(p.ctrl, SDL.GameControllerAxis(a))) / 32767, -1, 1)
        }
    }
}

// Ask a pad for its gyro and accelerometer (SDL 2.0.14+ sensor API).
// Returns which ones it has; readings then arrive in pads[slot].gyro / accel.
// Most pads have none; DualShock 4 / DualSense / Switch Pro do.
input_pad_sensors_enable :: proc(input: ^InputState, slot: int) -> (gyro, accel: bool) {
    if slot < 0 || slot >= INPUT_MAX_PADS { return }
    p := &input.pads[slot]
    if !p.connected || p.ctrl == nil { return }
    if SDL.GameControllerHasSensor(p.ctrl, .GYRO) {
        gyro = SDL.GameControllerSetSensorEnabled(p.ctrl, .GYRO, true) == 0
    }
    if SDL.GameControllerHasSensor(p.ctrl, .ACCEL) {
        accel = SDL.GameControllerSetSensorEnabled(p.ctrl, .ACCEL, true) == 0
    }
    p.has_gyro, p.has_accel = gyro, accel
    return
}

input_pads_connected :: proc(input: ^InputState) -> (n: int) {
    for p in input.pads { if p.connected { n += 1 } }
    return
}

// ---------------------------------------------------------------------------
// Players and devices
// ---------------------------------------------------------------------------

Input_Device_Kind :: enum u8 {
    None,
    Keyboard,       // the whole keyboard and the mouse (single player)
    Keyboard_Left,  // WASD side
    Keyboard_Right, // arrows side
    Pad,
}

INPUT_DEVICE_KEYS := [Input_Device_Kind]string{.None = "none", .Keyboard = "kb", .Keyboard_Left = "kbl", .Keyboard_Right = "kbr", .Pad = "pad"}

Input_Device :: struct {
    kind: Input_Device_Kind,
    pad:  int, // slot, for .Pad
}

Input_Player :: struct {
    joined:   bool,
    device:   Input_Device,
    controls: Input_Action_Map,
    lost:     bool, // its pad was unplugged: waits for the next pad (input_players_hotplug)
    lost_at:  u32,  // InputState.pad_serial when it was lost (only pads connected later are taken)
}

// Default controls text per device kind (the game's own action names).
Input_Player_Layouts :: struct {
    pad:            string,
    keyboard:       string, // whole keyboard; "" = keyboard_right then keyboard_left
    keyboard_left:  string,
    keyboard_right: string,
}

Input_Players :: struct {
    players:     [INPUT_MAX_PLAYERS]Input_Player,
    max_players: int,
    min_players: int,
    layouts:     Input_Player_Layouts,
    data_dir:    string, // "" = never saved
}

Input_Join_Result :: struct {
    joined: int, // player index that joined this frame, -1 none
    left:   int, // player index that left this frame, -1 none
    start:  bool,
    lost:   int, // player whose pad went away this frame (hotplug), -1 none
    found:  int, // lost player that got a pad back this frame, -1 none
}

input_players_init :: proc(ps: ^Input_Players, max_players := INPUT_MAX_PLAYERS, layouts: Input_Player_Layouts = {}, min_players := 1, data_dir := "") {
    input_players_destroy(ps)
    ps.max_players = clampv(max_players, 1, INPUT_MAX_PLAYERS)
    ps.min_players = clampv(min_players, 1, ps.max_players)
    ps.layouts = layouts
    ps.data_dir = data_dir
}

input_players_destroy :: proc(ps: ^Input_Players) {
    for &p in ps.players { input_action_map_destroy(&p.controls) }
    ps^ = {}
}

input_players_count :: proc(ps: ^Input_Players) -> (n: int) {
    for p in ps.players { if p.joined { n += 1 } }
    return
}

input_device_name :: proc(d: Input_Device) -> string {
    switch d.kind {
    case .None: return "-"
    case .Keyboard: return "Keyboard"
    case .Keyboard_Left: return "Keyboard (WASD)"
    case .Keyboard_Right: return "Keyboard (arrows)"
    case .Pad: return fmt.tprintf("Pad %d", d.pad + 1)
    }
    return "-"
}

@(private = "file")
layout_text :: proc(ps: ^Input_Players, kind: Input_Device_Kind) -> string {
    switch kind {
    case .Pad: return ps.layouts.pad
    case .Keyboard: return len(ps.layouts.keyboard) > 0 ? ps.layouts.keyboard : strings.concatenate({ps.layouts.keyboard_right, "\n", ps.layouts.keyboard_left}, context.temp_allocator)
    case .Keyboard_Left: return ps.layouts.keyboard_left
    case .Keyboard_Right: return ps.layouts.keyboard_right
    case .None:
    }
    return ""
}

// Who owns a device (-1 nobody).
input_players_owner :: proc(ps: ^Input_Players, d: Input_Device) -> int {
    for p, i in ps.players {
        if !p.joined || p.device.kind != d.kind { continue }
        if d.kind == .Pad && p.device.pad != d.pad { continue }
        return i
    }
    return -1
}

// Seat a player on a device with that device's default controls (and its
// saved bindings, when data_dir is set). Returns the player index or -1 when
// the device is taken or all seats are full.
input_players_join :: proc(ps: ^Input_Players, d: Input_Device) -> int {
    if d.kind == .None || input_players_owner(ps, d) >= 0 { return -1 }
    // the whole keyboard and its halves exclude each other
    if d.kind == .Keyboard || d.kind == .Keyboard_Left || d.kind == .Keyboard_Right {
        for p in ps.players {
            if !p.joined { continue }
            if p.device.kind == .Keyboard || (d.kind == .Keyboard && (p.device.kind == .Keyboard_Left || p.device.kind == .Keyboard_Right)) { return -1 }
        }
    }
    for &p, i in ps.players[:ps.max_players] {
        if p.joined { continue }
        input_action_map_destroy(&p.controls)
        p = {joined = true, device = d}
        if ok, line := input_action_map_load_text(&p.controls, layout_text(ps, d.kind)); !ok {
            report_eprintln("input_players: bad controls line", line, "for", INPUT_DEVICE_KEYS[d.kind])
        }
        input_players_load_one(ps, i)
        return i
    }
    return -1
}

input_players_leave :: proc(ps: ^Input_Players, i: int) {
    if i < 0 || i >= INPUT_MAX_PLAYERS { return }
    input_action_map_destroy(&ps.players[i].controls)
    ps.players[i] = {}
    // close the gap so seats stay 0..n-1 (player 2 becomes player 1)
    for j in i ..< INPUT_MAX_PLAYERS - 1 { ps.players[j] = ps.players[j + 1] }
    ps.players[INPUT_MAX_PLAYERS - 1] = {}
}

// The keys that join / leave from a device (shown by join screens).
INPUT_JOIN_KEY_RIGHT :: SDL.Scancode.RETURN
INPUT_JOIN_KEY_LEFT :: SDL.Scancode.SPACE
INPUT_LEAVE_KEY_RIGHT :: SDL.Scancode.BACKSPACE
INPUT_LEAVE_KEY_LEFT :: SDL.Scancode.Q

// One frame of a join screen: devices join, leave and start (see the file
// header). Also runs input_players_hotplug.
input_players_join_update :: proc(ps: ^Input_Players, input: ^InputState) -> (res: Input_Join_Result) {
    res = input_players_hotplug(ps, input)
    res.joined, res.left = -1, -1
    n := input_players_count(ps)
    press :: proc(ps: ^Input_Players, res: ^Input_Join_Result, d: Input_Device, n: int) {
        if owner := input_players_owner(ps, d); owner >= 0 {
            if n >= ps.min_players { res.start = true }
            return
        }
        if j := input_players_join(ps, d); j >= 0 && res.joined < 0 { res.joined = j }
    }
    if input_is_key_pressed(input, INPUT_JOIN_KEY_RIGHT) { press(ps, &res, {kind = .Keyboard_Right}, n) }
    if input_is_key_pressed(input, INPUT_JOIN_KEY_LEFT) { press(ps, &res, {kind = .Keyboard_Left}, n) }
    for p, slot in input.pads {
        if !p.connected { continue }
        a := p.buttons[int(SDL.GameControllerButton.A)] && !p.prev[int(SDL.GameControllerButton.A)]
        st := p.buttons[int(SDL.GameControllerButton.START)] && !p.prev[int(SDL.GameControllerButton.START)]
        if a || st { press(ps, &res, {kind = .Pad, pad = slot}, n) }
        if p.buttons[int(SDL.GameControllerButton.B)] && !p.prev[int(SDL.GameControllerButton.B)] {
            if o := input_players_owner(ps, {kind = .Pad, pad = slot}); o >= 0 { input_players_leave(ps, o); res.left = o }
        }
    }
    if input_is_key_pressed(input, INPUT_LEAVE_KEY_RIGHT) {
        if o := input_players_owner(ps, {kind = .Keyboard_Right}); o >= 0 { input_players_leave(ps, o); res.left = o }
    }
    if input_is_key_pressed(input, INPUT_LEAVE_KEY_LEFT) {
        if o := input_players_owner(ps, {kind = .Keyboard_Left}); o >= 0 { input_players_leave(ps, o); res.left = o }
    }
    if res.start && input_players_count(ps) < ps.min_players { res.start = false }
    return
}

// Pads coming and going: a player whose pad is gone is marked lost; a lost
// player takes the next pad connected after that (any slot) that nobody owns,
// so plugging the pad back in (or another one) brings the player back, while
// an idle pad that was already there (someone else's, not joined) is left alone.
input_players_hotplug :: proc(ps: ^Input_Players, input: ^InputState) -> (res: Input_Join_Result) {
    res = {joined = -1, left = -1, lost = -1, found = -1}
    for &p, i in ps.players {
        if !p.joined || p.device.kind != .Pad { continue }
        if !p.lost && !input.pads[p.device.pad].connected { p.lost, p.lost_at = true, input.pad_serial; res.lost = i }
    }
    for &p, i in ps.players {
        if !p.joined || !p.lost { continue }
        for q, slot in input.pads {
            if !q.connected || q.serial <= p.lost_at || input_players_owner(ps, {kind = .Pad, pad = slot}) >= 0 { continue }
            p.device.pad = slot
            p.lost = false
            res.found = i
            break
        }
    }
    return
}

// Player i's input: an InputState with only its device in it (keys and
// mouse for the keyboard kinds, its pad slot in pad_* for a pad). Action
// maps read it as they read the whole input.
input_players_view :: proc(ps: ^Input_Players, input: ^InputState, i: int) -> (v: InputState) {
    if i < 0 || i >= INPUT_MAX_PLAYERS || !ps.players[i].joined { return }
    return input_device_view(input, ps.players[i].device, ps.players[i].lost)
}

// The InputState of one device (see input_players_view).
input_device_view :: proc(input: ^InputState, d: Input_Device, lost := false) -> (v: InputState) {
    switch d.kind {
    case .None:
    case .Keyboard, .Keyboard_Left, .Keyboard_Right:
        v.keys, v.keys_prev = input.keys, input.keys_prev
        if d.kind == .Keyboard {
            v.mouse_x, v.mouse_y, v.mouse_dx, v.mouse_dy = input.mouse_x, input.mouse_y, input.mouse_dx, input.mouse_dy
            v.mouse_buttons, v.mouse_buttons_prev, v.wheel = input.mouse_buttons, input.mouse_buttons_prev, input.wheel
        }
    case .Pad:
        if lost || d.pad < 0 || d.pad >= INPUT_MAX_PADS { return }
        p := &input.pads[d.pad]
        if !p.connected { return }
        v.pad = p.ctrl
        v.pad_buttons, v.pad_prev = p.buttons, p.prev
        v.pad_axes, v.pad_axes_prev = p.axes, p.axes_prev
        dz :: proc(x: f32) -> f32 { return abs(x) > 8000.0 / 32767 ? x : 0 }
        v.pad_lx, v.pad_ly = dz(p.axes[0]), dz(p.axes[1])
    }
    return
}

// ---------------------------------------------------------------------------
// Saved per-player bindings
// ---------------------------------------------------------------------------

input_players_controls_file :: proc(i: int, kind: Input_Device_Kind) -> string {
    return fmt.tprintf("controls_p%d_%s.cfg", i + 1, INPUT_DEVICE_KEYS[kind])
}

// Write every joined player's bindings (data_dir set). False on a write error.
input_players_save :: proc(ps: ^Input_Players) -> bool {
    if len(ps.data_dir) == 0 { return true }
    os.make_directory_all(ps.data_dir)
    ok := true
    for &p, i in ps.players {
        if !p.joined { continue }
        path := strings.concatenate({ps.data_dir, "/", input_players_controls_file(i, p.device.kind)}, context.temp_allocator)
        text := input_action_map_to_text(&p.controls, context.temp_allocator)
        if os.write_entire_file(path, transmute([]u8)text) != nil { ok = false }
    }
    return ok
}

@(private = "file")
input_players_load_one :: proc(ps: ^Input_Players, i: int) {
    if len(ps.data_dir) == 0 { return }
    p := &ps.players[i]
    path := strings.concatenate({ps.data_dir, "/", input_players_controls_file(i, p.device.kind)}, context.temp_allocator)
    if data, err := os.read_entire_file(path, context.temp_allocator); err == nil {
        input_action_map_merge_text(&p.controls, string(data)) // a bad file keeps the defaults
    }
}

// Reset one player's bindings to its device's defaults.
input_players_reset_controls :: proc(ps: ^Input_Players, i: int) {
    if i < 0 || i >= INPUT_MAX_PLAYERS || !ps.players[i].joined { return }
    p := &ps.players[i]
    input_action_map_destroy(&p.controls)
    input_action_map_load_text(&p.controls, layout_text(ps, p.device.kind))
}

// ---------------------------------------------------------------------------
// Scripted input for several players
// ---------------------------------------------------------------------------

// Hold an action for player i this frame through its device: a key for the
// keyboard kinds, the first pad button / direction for a pad. Call after
// input_script_frame. False when the action has no binding of that kind.
input_script_player_hold :: proc(ps: ^Input_Players, input: ^InputState, i: int, name: string) -> bool {
    if i < 0 || i >= INPUT_MAX_PLAYERS || !ps.players[i].joined { return false }
    p := &ps.players[i]
    a := input_action_find(&p.controls, name)
    if a == nil { return false }
    if p.device.kind == .Pad {
        pad := &input.pads[p.device.pad]
        if a.npads > 0 { pad.buttons[int(a.pads[0])] = true; return true }
        if a.ndirs > 0 { d := a.dirs[0]; pad.axes[int(d.axis)] = d.neg ? -1 : 1; return true }
        return false
    }
    if a.nkeys > 0 { input.keys[int(a.keys[0])] = true; return true }
    return false
}

// Set an axis for player i (pad axis for a pad, else the action side).
input_script_player_axis :: proc(ps: ^Input_Players, input: ^InputState, i: int, name: string, value: f32) -> bool {
    if i < 0 || i >= INPUT_MAX_PLAYERS || !ps.players[i].joined { return false }
    p := &ps.players[i]
    x := input_axis_find(&p.controls, name)
    if x == nil { return false }
    if p.device.kind == .Pad {
        pad := &input.pads[p.device.pad]
        for k in 0 ..< x.n {
            s := x.srcs[k]
            if s.kind != .Pad || s.scale == 0 { continue }
            want := clamp(value / s.scale, -1, 1)
            pad.axes[int(s.pad)] = want == 0 ? 0 : (want > 0 ? 1 : -1) * (abs(want) * (1 - INPUT_AXIS_DEADZONE) + INPUT_AXIS_DEADZONE)
            return true
        }
    }
    if abs(value) < 0.5 { return true }
    for k in 0 ..< x.n {
        s := x.srcs[k]
        if s.kind == .Action && (s.scale > 0) == (value > 0) { return input_script_player_hold(ps, input, i, s.action) }
    }
    return false
}

// Press a pad button on a slot this frame (join screens in scripted checks).
input_script_pad_button :: proc(input: ^InputState, slot: int, b: SDL.GameControllerButton) {
    if slot < 0 || slot >= INPUT_MAX_PADS { return }
    input.pads[slot].buttons[int(b)] = true
}
