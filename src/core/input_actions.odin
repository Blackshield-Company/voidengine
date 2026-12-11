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
