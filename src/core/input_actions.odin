package voidengine

// Input action map: games ask for named actions ("jump", "interact") instead
// of hard-coded keys and pad buttons, so controls can be rebound, saved and
// shown in a controls screen from one table, and binding conflicts (one pad
// button doing three things) are visible in data. Shared by 2D and 3D games.
//
// Text form (one action per line, '#' comments):
//     jump: SPACE PAD_A
//     interact: E PAD_Y
// Key names are SDL scancode names as in the SDL.Scancode enum (W, LSHIFT,
// SPACE, UP); pad buttons are PAD_ + the SDL.GameControllerButton name.

import "core:reflect"
import "core:strings"
import "core:fmt"
import SDL "vendor:sdl2"

INPUT_ACTION_MAX_BINDINGS :: 4

Input_Action :: struct {
    name:  string,
    keys:  [INPUT_ACTION_MAX_BINDINGS]SDL.Scancode,
    nkeys: int,
    pads:  [INPUT_ACTION_MAX_BINDINGS]SDL.GameControllerButton,
    npads: int,
}

Input_Action_Map :: struct {
    actions: [dynamic]Input_Action,
}

input_action_map_destroy :: proc(m: ^Input_Action_Map) {
    for a in m.actions { delete(a.name) }
    delete(m.actions)
    m^ = {}
}

input_action_find :: proc(m: ^Input_Action_Map, name: string) -> ^Input_Action {
    for &a in m.actions { if a.name == name { return &a } }
    return nil
}

@(private="file")
input_action_get_or_add :: proc(m: ^Input_Action_Map, name: string) -> ^Input_Action {
    if a := input_action_find(m, name); a != nil { return a }
    append(&m.actions, Input_Action{name = strings.clone(name)})
    return &m.actions[len(m.actions) - 1]
}

input_action_bind_key :: proc(m: ^Input_Action_Map, name: string, key: SDL.Scancode) -> bool {
    a := input_action_get_or_add(m, name)
    for i in 0 ..< a.nkeys { if a.keys[i] == key { return true } }
    if a.nkeys >= INPUT_ACTION_MAX_BINDINGS { return false }
    a.keys[a.nkeys] = key
    a.nkeys += 1
    return true
}

input_action_bind_pad :: proc(m: ^Input_Action_Map, name: string, button: SDL.GameControllerButton) -> bool {
    a := input_action_get_or_add(m, name)
    for i in 0 ..< a.npads { if a.pads[i] == button { return true } }
    if a.npads >= INPUT_ACTION_MAX_BINDINGS { return false }
    a.pads[a.npads] = button
    a.npads += 1
    return true
}

input_action_clear :: proc(m: ^Input_Action_Map, name: string) {
    if a := input_action_find(m, name); a != nil { a.nkeys = 0; a.npads = 0 }
}

input_action_held :: proc(m: ^Input_Action_Map, input: ^InputState, name: string) -> bool {
    a := input_action_find(m, name)
    if a == nil { return false }
    for i in 0 ..< a.nkeys { if input_is_key_held(input, a.keys[i]) { return true } }
    for i in 0 ..< a.npads { if input_pad_held(input, a.pads[i]) { return true } }
    return false
}

// True on the frame any binding goes down while no other binding was already
// held (holding Space then pressing pad A is not a second press).
input_action_pressed :: proc(m: ^Input_Action_Map, input: ^InputState, name: string) -> bool {
    a := input_action_find(m, name)
    if a == nil { return false }
    any_now, any_before := false, false
    for i in 0 ..< a.nkeys {
        idx := int(a.keys[i])
        if idx < 0 || idx >= len(input.keys) { continue }
        any_now |= input.keys[idx]
        any_before |= input.keys_prev[idx]
    }
    for i in 0 ..< a.npads {
        idx := int(a.pads[i])
        if idx < 0 || idx >= len(input.pad_buttons) { continue }
        any_now |= input.pad_buttons[idx]
        any_before |= input.pad_prev[idx]
    }
    return any_now && !any_before
}

// Pairs of actions sharing a binding ("run" and "interact" both on PAD_X),
// as "a / b: BINDING" lines. Allowed when intended; the list makes it visible.
input_action_conflicts :: proc(m: ^Input_Action_Map, allocator := context.temp_allocator) -> []string {
    out := make([dynamic]string, allocator)
    for i in 0 ..< len(m.actions) {
        for j in i + 1 ..< len(m.actions) {
            a, b := &m.actions[i], &m.actions[j]
            for ki in 0 ..< a.nkeys { for kj in 0 ..< b.nkeys { if a.keys[ki] == b.keys[kj] {
                append(&out, fmt.aprintf("%s / %s: %v", a.name, b.name, a.keys[ki], allocator = allocator))
            } } }
            for pi in 0 ..< a.npads { for pj in 0 ..< b.npads { if a.pads[pi] == b.pads[pj] {
                append(&out, fmt.aprintf("%s / %s: PAD_%v", a.name, b.name, a.pads[pi], allocator = allocator))
            } } }
        }
    }
    return out[:]
}

input_action_map_to_text :: proc(m: ^Input_Action_Map, allocator := context.allocator) -> string {
    sb := strings.builder_make(allocator)
    for &a in m.actions {
        strings.write_string(&sb, a.name)
        strings.write_string(&sb, ":")
        for i in 0 ..< a.nkeys { fmt.sbprintf(&sb, " %v", a.keys[i]) }
        for i in 0 ..< a.npads { fmt.sbprintf(&sb, " PAD_%v", a.pads[i]) }
        strings.write_string(&sb, "\n")
    }
    return strings.to_string(sb)
}

// Adds the bindings in `text` to m. Returns false (and the 1-based line) on
// the first unknown name or malformed line; earlier lines stay applied.
input_action_map_load_text :: proc(m: ^Input_Action_Map, text: string) -> (ok: bool, bad_line: int) {
    line_no := 0
    it := text
    for line in strings.split_lines_iterator(&it) {
        line_no += 1
        l := strings.trim_space(line)
        if hash := strings.index_byte(l, '#'); hash >= 0 { l = strings.trim_space(l[:hash]) }
        if len(l) == 0 { continue }
        colon := strings.index_byte(l, ':')
        if colon <= 0 { return false, line_no }
        name := strings.trim_space(l[:colon])
        rest := l[colon + 1:]
        input_action_get_or_add(m, name)
        for tok in strings.fields_iterator(&rest) {
            if strings.has_prefix(tok, "PAD_") {
                b, found := reflect.enum_from_name(SDL.GameControllerButton, tok[4:])
                if !found || !input_action_bind_pad(m, name, b) { return false, line_no }
            } else {
                k, found := reflect.enum_from_name(SDL.Scancode, tok)
                if !found || !input_action_bind_key(m, name, k) { return false, line_no }
            }
        }
    }
    return true, 0
}

// ---------------------------------------------------------------------------
// Remapping flow ("press a key for Jump"): call every frame while the prompt
// is open. The first key or pad button that goes down this frame becomes the
// action's binding (replacing its keys or pads of that kind, or added when
// `replace` is false). If another action already used it, `taken_from` names
// it; with `steal` the binding moves (the other action loses it), otherwise
// both keep it (input_action_conflicts lists the pair). Escape cancels.
// ---------------------------------------------------------------------------

Input_Capture_Result :: enum u8 {
    Waiting,
    Bound,
    Cancelled,
}

input_action_capture :: proc(m: ^Input_Action_Map, input: ^InputState, name: string, replace := true, steal := true) -> (res: Input_Capture_Result, taken_from: string) {
    a := input_action_get_or_add(m, name)
    for k in 0 ..< len(input.keys) {
        if !input.keys[k] || input.keys_prev[k] { continue }
        sc := SDL.Scancode(k)
        if sc == .ESCAPE { return .Cancelled, "" }
        for &o in m.actions {
            if o.name == a.name { continue }
            for i in 0 ..< o.nkeys {
                if o.keys[i] != sc { continue }
                taken_from = o.name
                if steal {
                    for j in i ..< o.nkeys - 1 { o.keys[j] = o.keys[j + 1] }
                    o.nkeys -= 1
                }
                break
            }
        }
        a = input_action_find(m, name) // stable, but re-find after touching the array
        if replace { a.nkeys = 0 }
        input_action_bind_key(m, name, sc)
        return .Bound, taken_from
    }
    for b in 0 ..< len(input.pad_buttons) {
        if !input.pad_buttons[b] || input.pad_prev[b] { continue }
        pb := SDL.GameControllerButton(b)
        for &o in m.actions {
            if o.name == a.name { continue }
            for i in 0 ..< o.npads {
                if o.pads[i] != pb { continue }
                taken_from = o.name
                if steal {
                    for j in i ..< o.npads - 1 { o.pads[j] = o.pads[j + 1] }
                    o.npads -= 1
                }
                break
            }
        }
        a = input_action_find(m, name)
        if replace { a.npads = 0 }
        input_action_bind_pad(m, name, pb)
        return .Bound, taken_from
    }
    return .Waiting, ""
}

// Packs held actions into a deterministic Input_Frame (sim_replay.odin):
// bit i = names[i] held (up to 32). Axes are left to the caller
// (input_frame_set_axis), e.g. from the move stick or WASD.
input_frame_from_actions :: proc(m: ^Input_Action_Map, input: ^InputState, names: []string) -> (f: Input_Frame) {
    for name, i in names {
        if i >= 32 { break }
        if input_action_held(m, input, name) { f.buttons |= 1 << uint(i) }
    }
    return
}

// ---------------------------------------------------------------------------
// Controls screens and saved bindings
// ---------------------------------------------------------------------------

// A key as players read it ("Space", "Left Shift", "W"); SDL's names.
input_key_display_name :: proc(key: SDL.Scancode) -> string {
    n := string(SDL.GetScancodeName(key))
    return len(n) > 0 ? n : fmt.tprintf("%v", key)
}

// A pad button as players read it ("Pad A", "Pad Up", "Pad LB").
input_pad_display_name :: proc(b: SDL.GameControllerButton) -> string {
    #partial switch b {
    case .DPAD_UP: return "Pad Up"
    case .DPAD_DOWN: return "Pad Down"
    case .DPAD_LEFT: return "Pad Left"
    case .DPAD_RIGHT: return "Pad Right"
    case .LEFTSHOULDER: return "Pad LB"
    case .RIGHTSHOULDER: return "Pad RB"
    case .LEFTSTICK: return "Pad L3"
    case .RIGHTSTICK: return "Pad R3"
    case .START: return "Pad Start"
    case .BACK: return "Pad Back"
    case .GUIDE: return "Pad Home"
    }
    return fmt.tprintf("Pad %v", b)
}

// An action's bindings for a controls screen: "W, Up · Pad Up"; "-" when unbound.
input_action_binding_text :: proc(m: ^Input_Action_Map, name: string, allocator := context.temp_allocator) -> string {
    a := input_action_find(m, name)
    if a == nil || a.nkeys + a.npads == 0 { return strings.clone("-", allocator) }
    sb := strings.builder_make(allocator)
    for i in 0 ..< a.nkeys {
        if i > 0 { strings.write_string(&sb, ", ") }
        strings.write_string(&sb, input_key_display_name(a.keys[i]))
    }
    for i in 0 ..< a.npads {
        strings.write_string(&sb, i == 0 ? (a.nkeys > 0 ? "  ·  " : "") : ", ")
        strings.write_string(&sb, input_pad_display_name(a.pads[i]))
    }
    return strings.to_string(sb)
}

// Bindings from `text` replace those of the actions it names; actions it does
// not name keep theirs (a saved controls file from an older build leaves new
// actions on their defaults). All or nothing: on a bad line m is unchanged.
input_action_map_merge_text :: proc(m: ^Input_Action_Map, text: string) -> (ok: bool, bad_line: int) {
    fresh: Input_Action_Map
    defer input_action_map_destroy(&fresh)
    if ok, bad_line = input_action_map_load_text(&fresh, text); !ok { return }
    for &f in fresh.actions {
        input_action_clear(m, f.name)
        for i in 0 ..< f.nkeys { input_action_bind_key(m, f.name, f.keys[i]) }
        for i in 0 ..< f.npads { input_action_bind_pad(m, f.name, f.pads[i]) }
        if f.nkeys + f.npads == 0 { input_action_get_or_add(m, f.name) }
    }
    return true, 0
}
