package voidengine

// Input action map: games ask for named actions ("jump", "interact") instead
// of hard-coded keys and pad buttons, so controls can be rebound, saved and
// shown in a controls screen from one table, and binding conflicts (one pad
// button doing three things) are visible in data. Shared by 2D and 3D games.
//
// Text form (one action or axis per line, '#' comments):
//     jump: SPACE PAD_A
//     attack: F MOUSE_LEFT PAD_TRIGGERRIGHT
//     axis move_x: -move_left +move_right PAD_LEFTX
//     axis look_x: MOUSE_X*0.004 PAD_RIGHTX*2
// Key names are SDL scancode names as in the SDL.Scancode enum (W, LSHIFT,
// SPACE, UP), or KEY_<number> for a key SDL has no name for; pad buttons are
// PAD_ + the SDL.GameControllerButton name; mouse buttons
// MOUSE_LEFT / MIDDLE / RIGHT / X1 / X2 / WHEEL_UP / WHEEL_DOWN. A pad axis can
// act as a button past half travel: PAD_TRIGGERLEFT, PAD_TRIGGERRIGHT,
// PAD_LEFTX+ (stick right), PAD_LEFTY- (stick up) and so on.
//
// Axes ("axis NAME: sources") give an analog value. Sources: a pad axis
// (PAD_LEFTX, PAD_LEFTY, PAD_RIGHTX, PAD_RIGHTY, PAD_TRIGGERLEFT,
// PAD_TRIGGERRIGHT; deadzone INPUT_AXIS_DEADZONE, rescaled), the mouse
// (MOUSE_X, MOUSE_Y: pixels moved this frame; MOUSE_WHEEL: notches), or an
// action as one side (+name / -name: 1 or -1 while held), so keys reach axes
// through actions and stay rebindable there. A leading '-' inverts, '*k'
// scales. input_axis_value sums the sources: pad and action parts are
// clamped to -1..1, mouse parts are added on top unclamped (a fast flick turns
// further).

import "core:math"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:fmt"
import SDL "vendor:sdl2"

INPUT_ACTION_MAX_BINDINGS :: 4

// Mouse buttons as bindings (values are SDL's button numbers; the wheel
// notches count as buttons pressed for the frame they happen in).
Input_Mouse :: enum u8 {
    LEFT = 1, MIDDLE = 2, RIGHT = 3, X1 = 4, X2 = 5, WHEEL_UP = 6, WHEEL_DOWN = 7,
}

// A pad axis used as a button: held past INPUT_AXIS_PRESS of its travel in
// one direction (triggers only go positive).
Input_Pad_Dir :: struct {
    axis: SDL.GameControllerAxis,
    neg:  bool,
}

INPUT_AXIS_PRESS :: 0.5
INPUT_AXIS_DEADZONE :: 0.2

Input_Action :: struct {
    name:  string,
    keys:  [INPUT_ACTION_MAX_BINDINGS]SDL.Scancode,
    nkeys: int,
    pads:  [INPUT_ACTION_MAX_BINDINGS]SDL.GameControllerButton,
    npads: int,
    mice:  [INPUT_ACTION_MAX_BINDINGS]Input_Mouse,
    nmice: int,
    dirs:  [INPUT_ACTION_MAX_BINDINGS]Input_Pad_Dir,
    ndirs: int,
}

Input_Axis_Kind :: enum u8 {
    Pad,     // a pad axis (deadzone, rescaled)
    Mouse_X, // pixels moved this frame
    Mouse_Y,
    Wheel,   // notches this frame
    Action,  // an action held: 1 (times scale)
}

Input_Axis_Source :: struct {
    kind:   Input_Axis_Kind,
    pad:    SDL.GameControllerAxis,
    action: string, // owned
    scale:  f32,    // sign and size (1, -1, 0.004, ...)
}

INPUT_AXIS_MAX_SOURCES :: 8

Input_Axis :: struct {
    name: string,
    srcs: [INPUT_AXIS_MAX_SOURCES]Input_Axis_Source,
    n:    int,
}

Input_Action_Map :: struct {
    actions: [dynamic]Input_Action,
    axes:    [dynamic]Input_Axis,
}

input_action_map_destroy :: proc(m: ^Input_Action_Map) {
    for a in m.actions { delete(a.name) }
    delete(m.actions)
    for &x in m.axes {
        input_axis_clear_sources(&x, true)
        delete(x.name)
    }
    delete(m.axes)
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

input_action_bind_mouse :: proc(m: ^Input_Action_Map, name: string, button: Input_Mouse) -> bool {
    a := input_action_get_or_add(m, name)
    for i in 0 ..< a.nmice { if a.mice[i] == button { return true } }
    if a.nmice >= INPUT_ACTION_MAX_BINDINGS { return false }
    a.mice[a.nmice] = button
    a.nmice += 1
    return true
}

// A pad axis as a button (a trigger, or one direction of a stick).
input_action_bind_pad_dir :: proc(m: ^Input_Action_Map, name: string, dir: Input_Pad_Dir) -> bool {
    a := input_action_get_or_add(m, name)
    for i in 0 ..< a.ndirs { if a.dirs[i] == dir { return true } }
    if a.ndirs >= INPUT_ACTION_MAX_BINDINGS { return false }
    a.dirs[a.ndirs] = dir
    a.ndirs += 1
    return true
}

input_action_clear :: proc(m: ^Input_Action_Map, name: string) {
    if a := input_action_find(m, name); a != nil { a.nkeys = 0; a.npads = 0; a.nmice = 0; a.ndirs = 0 }
}

@(private="file")
mouse_down :: proc(input: ^InputState, b: Input_Mouse, prev: bool) -> bool {
    #partial switch b {
    case .WHEEL_UP: return !prev && input.wheel > 0
    case .WHEEL_DOWN: return !prev && input.wheel < 0
    }
    i := int(b)
    if i >= len(input.mouse_buttons) { return false }
    return prev ? input.mouse_buttons_prev[i] : input.mouse_buttons[i]
}

@(private="file")
pad_dir_down :: proc(input: ^InputState, d: Input_Pad_Dir, prev: bool) -> bool {
    i := int(d.axis)
    if i < 0 || i >= len(input.pad_axes) { return false }
    v := prev ? input.pad_axes_prev[i] : input.pad_axes[i]
    return d.neg ? v < -INPUT_AXIS_PRESS : v > INPUT_AXIS_PRESS
}

input_action_held :: proc(m: ^Input_Action_Map, input: ^InputState, name: string) -> bool {
    a := input_action_find(m, name)
    if a == nil { return false }
    for i in 0 ..< a.nkeys { if input_is_key_held(input, a.keys[i]) { return true } }
    for i in 0 ..< a.npads { if input_pad_held(input, a.pads[i]) { return true } }
    for i in 0 ..< a.nmice { if mouse_down(input, a.mice[i], false) { return true } }
    for i in 0 ..< a.ndirs { if pad_dir_down(input, a.dirs[i], false) { return true } }
    return input_touch_action(&input.touch, a.name, false) // on-screen controls (input_touch.odin)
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
    for i in 0 ..< a.nmice {
        any_now |= mouse_down(input, a.mice[i], false)
        any_before |= mouse_down(input, a.mice[i], true)
    }
    for i in 0 ..< a.ndirs {
        any_now |= pad_dir_down(input, a.dirs[i], false)
        any_before |= pad_dir_down(input, a.dirs[i], true)
    }
    any_now |= input_touch_action(&input.touch, a.name, false)
    any_before |= input_touch_action(&input.touch, a.name, true)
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
                append(&out, fmt.aprintf("%s / %s: %s", a.name, b.name, key_token(a.keys[ki]), allocator = allocator))
            } } }
            for pi in 0 ..< a.npads { for pj in 0 ..< b.npads { if a.pads[pi] == b.pads[pj] {
                append(&out, fmt.aprintf("%s / %s: PAD_%v", a.name, b.name, a.pads[pi], allocator = allocator))
            } } }
            for pi in 0 ..< a.nmice { for pj in 0 ..< b.nmice { if a.mice[pi] == b.mice[pj] {
                append(&out, fmt.aprintf("%s / %s: MOUSE_%v", a.name, b.name, a.mice[pi], allocator = allocator))
            } } }
            for pi in 0 ..< a.ndirs { for pj in 0 ..< b.ndirs { if a.dirs[pi] == b.dirs[pj] {
                append(&out, fmt.aprintf("%s / %s: %s", a.name, b.name, pad_dir_token(a.dirs[pi]), allocator = allocator))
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
        for i in 0 ..< a.nkeys { fmt.sbprintf(&sb, " %s", key_token(a.keys[i])) }
        for i in 0 ..< a.npads { fmt.sbprintf(&sb, " PAD_%v", a.pads[i]) }
        for i in 0 ..< a.ndirs { fmt.sbprintf(&sb, " %s", pad_dir_token(a.dirs[i])) }
        for i in 0 ..< a.nmice { fmt.sbprintf(&sb, " MOUSE_%v", a.mice[i]) }
        strings.write_string(&sb, "\n")
    }
    for &x in m.axes {
        fmt.sbprintf(&sb, "axis %s:", x.name)
        for i in 0 ..< x.n { strings.write_byte(&sb, ' '); axis_source_write(&sb, x.srcs[i]) }
        strings.write_string(&sb, "\n")
    }
    return strings.to_string(sb)
}

// Media and vendor keys send codes the enum does not name; they are bound and
// saved by number.
@(private="file")
key_token :: proc(k: SDL.Scancode) -> string {
    if name, ok := reflect.enum_name_from_value(k); ok { return name }
    return fmt.tprintf("KEY_%d", int(k))
}

@(private="file")
key_parse :: proc(tok: string) -> (k: SDL.Scancode, ok: bool) {
    if k, ok = reflect.enum_from_name(SDL.Scancode, tok); ok { return }
    if !strings.has_prefix(tok, "KEY_") { return }
    n := strconv.parse_int(tok[4:], 10) or_return
    if n < 0 || n >= int(SDL.Scancode.NUM_SCANCODES) { return }
    return SDL.Scancode(n), true
}

@(private="file")
pad_dir_token :: proc(d: Input_Pad_Dir) -> string {
    if d.axis == .TRIGGERLEFT || d.axis == .TRIGGERRIGHT { return fmt.tprintf("PAD_%v", d.axis) }
    return fmt.tprintf("PAD_%v%s", d.axis, d.neg ? "-" : "+")
}

@(private="file")
axis_source_write :: proc(sb: ^strings.Builder, src: Input_Axis_Source) {
    k := abs(src.scale)
    if src.scale < 0 { strings.write_byte(sb, '-') } else if src.kind == .Action { strings.write_byte(sb, '+') }
    switch src.kind {
    case .Pad: fmt.sbprintf(sb, "PAD_%v", src.pad)
    case .Mouse_X: strings.write_string(sb, "MOUSE_X")
    case .Mouse_Y: strings.write_string(sb, "MOUSE_Y")
    case .Wheel: strings.write_string(sb, "MOUSE_WHEEL")
    case .Action: strings.write_string(sb, src.action)
    }
    if k != 1 { fmt.sbprintf(sb, "*%v", k) }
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
        if strings.has_prefix(name, "axis ") {
            if !axis_load_line(m, strings.trim_space(name[5:]), rest) { return false, line_no }
            continue
        }
        input_action_get_or_add(m, name)
        for tok in strings.fields_iterator(&rest) {
            if strings.has_prefix(tok, "MOUSE_") {
                b, found := reflect.enum_from_name(Input_Mouse, tok[6:])
                if !found || !input_action_bind_mouse(m, name, b) { return false, line_no }
            } else if strings.has_prefix(tok, "PAD_") {
                if b, found := reflect.enum_from_name(SDL.GameControllerButton, tok[4:]); found {
                    if !input_action_bind_pad(m, name, b) { return false, line_no }
                    continue
                }
                d, dok := pad_dir_parse(tok[4:])
                if !dok || !input_action_bind_pad_dir(m, name, d) { return false, line_no }
            } else {
                k, found := key_parse(tok)
                if !found || !input_action_bind_key(m, name, k) { return false, line_no }
            }
        }
    }
    return true, 0
}

@(private="file")
pad_dir_parse :: proc(t: string) -> (d: Input_Pad_Dir, ok: bool) {
    name, neg := t, false
    if strings.has_suffix(t, "+") { name = t[:len(t) - 1] } else if strings.has_suffix(t, "-") { name = t[:len(t) - 1]; neg = true }
    ax, found := reflect.enum_from_name(SDL.GameControllerAxis, name)
    if !found || ax == .INVALID || ax == .MAX { return }
    trigger := ax == .TRIGGERLEFT || ax == .TRIGGERRIGHT
    if trigger && neg { return }
    if !trigger && name == t { return } // a stick needs a direction
    return {ax, neg}, true
}

// "-PAD_LEFTY", "MOUSE_X*0.004", "+move_right"
@(private="file")
axis_source_parse :: proc(tok: string) -> (src: Input_Axis_Source, ok: bool) {
    t := tok
    sign: f32 = 1
    signed := false
    if len(t) > 0 && (t[0] == '-' || t[0] == '+') { sign = t[0] == '-' ? -1 : 1; signed = true; t = t[1:] }
    k: f32 = 1
    if star := strings.index_byte(t, '*'); star >= 0 {
        v, vok := strconv.parse_f32(t[star + 1:])
        if !vok || !(v > 0 && v <= max(f32)) { return } // also not nan or inf
        k = v
        t = t[:star]
    }
    src.scale = sign * k
    switch {
    case t == "MOUSE_X": src.kind = .Mouse_X
    case t == "MOUSE_Y": src.kind = .Mouse_Y
    case t == "MOUSE_WHEEL": src.kind = .Wheel
    case strings.has_prefix(t, "PAD_"):
        ax, found := reflect.enum_from_name(SDL.GameControllerAxis, t[4:])
        if !found || ax == .INVALID || ax == .MAX { return }
        src.kind, src.pad = .Pad, ax
    case:
        if !signed || len(t) == 0 { return } // an action side needs + or -
        src.kind = .Action
        src.action = t
    }
    return src, true
}

@(private="file")
axis_load_line :: proc(m: ^Input_Action_Map, name, rest: string) -> bool {
    if len(name) == 0 { return false }
    x := input_axis_get_or_add(m, name)
    r := rest
    for tok in strings.fields_iterator(&r) {
        src, ok := axis_source_parse(tok)
        if !ok || !input_axis_add_source(x, src) { return false }
    }
    return true
}

// ---------------------------------------------------------------------------
// Axes
// ---------------------------------------------------------------------------

input_axis_find :: proc(m: ^Input_Action_Map, name: string) -> ^Input_Axis {
    for &x in m.axes { if x.name == name { return &x } }
    return nil
}

input_axis_get_or_add :: proc(m: ^Input_Action_Map, name: string) -> ^Input_Axis {
    if x := input_axis_find(m, name); x != nil { return x }
    append(&m.axes, Input_Axis{name = strings.clone(name)})
    return &m.axes[len(m.axes) - 1]
}

// Adds a source (an Action source's name is copied). False when full.
input_axis_add_source :: proc(x: ^Input_Axis, src: Input_Axis_Source) -> bool {
    if x.n >= INPUT_AXIS_MAX_SOURCES { return false }
    s := src
    if s.kind == .Action { s.action = strings.clone(src.action) }
    x.srcs[x.n] = s
    x.n += 1
    return true
}

// Drops the axis's analog sources (pad and mouse), or all of them.
input_axis_clear_sources :: proc(x: ^Input_Axis, all := false) {
    n := 0
    for i in 0 ..< x.n {
        s := x.srcs[i]
        if all || s.kind != .Action {
            if s.kind == .Action { delete(s.action) }
            continue
        }
        x.srcs[n] = s
        n += 1
    }
    x.n = n
}

// A stick or trigger value past the deadzone, rescaled to 0..1 of the rest.
input_axis_deadzone :: proc(v: f32, dz: f32 = INPUT_AXIS_DEADZONE) -> f32 {
    a := abs(v)
    if a <= dz { return 0 }
    return math.sign(v) * min((a - dz) / (1 - dz), 1)
}

// The axis's value this frame (0 for an unknown name): pad axes and action
// sides summed and clamped to -1..1, mouse movement added on top.
input_axis_value :: proc(m: ^Input_Action_Map, input: ^InputState, name: string) -> f32 {
    x := input_axis_find(m, name)
    if x == nil { return 0 }
    sum, mouse: f32
    for i in 0 ..< x.n {
        s := x.srcs[i]
        switch s.kind {
        case .Pad:
            ai := int(s.pad)
            if ai >= 0 && ai < len(input.pad_axes) { sum += input_axis_deadzone(input.pad_axes[ai]) * s.scale }
        case .Action:
            if input_action_held(m, input, s.action) { sum += s.scale }
        case .Mouse_X: mouse += f32(input.mouse_dx) * s.scale
        case .Mouse_Y: mouse += f32(input.mouse_dy) * s.scale
        case .Wheel: mouse += input.wheel * s.scale
        }
    }
    sum += input_touch_axis(&input.touch, x.name) // a virtual stick (input_touch.odin)
    return clamp(sum, -1, 1) + mouse
}

// Two axes as a 2D vector (movement): its length is capped at 1, so a
// diagonal on keys is not faster than one on a stick.
input_axis_vector :: proc(m: ^Input_Action_Map, input: ^InputState, x_name, y_name: string) -> [2]f32 {
    v := [2]f32{input_axis_value(m, input, x_name), input_axis_value(m, input, y_name)}
    l := math.sqrt(v.x * v.x + v.y * v.y)
    return l > 1 ? v / l : v
}

// ---------------------------------------------------------------------------
// Remapping flow ("press a key for Jump"): call every frame while the prompt
// is open. The first key or pad button that goes down this frame becomes the
// action's binding (replacing its keys or pads of that kind, or added when
// `replace` is false). If another action already used it, `taken_from` names
// it; with `steal` the binding moves (the other action loses it), otherwise
// both keep it (input_action_conflicts lists the pair). Escape cancels. Adding to
// an action whose slots are all taken gives .Full and changes nothing.
// ---------------------------------------------------------------------------

Input_Capture_Result :: enum u8 {
    Waiting,
    Bound,
    Cancelled,
    Full, // `replace` is false and the action has no free slot: nothing changed
}

input_action_capture :: proc(m: ^Input_Action_Map, input: ^InputState, name: string, replace := true, steal := true) -> (res: Input_Capture_Result, taken_from: string) {
    if input_action_find(m, name) == nil && input_axis_find(m, name) != nil {
        return input_axis_capture(m, input, name), ""
    }
    a := input_action_get_or_add(m, name)
    for k in 0 ..< len(input.keys) {
        if !input.keys[k] || input.keys_prev[k] { continue }
        sc := SDL.Scancode(k)
        if sc == .ESCAPE { return .Cancelled, "" }
        if !replace && a.nkeys >= INPUT_ACTION_MAX_BINDINGS && !slice.contains(a.keys[:a.nkeys], sc) { return .Full, "" }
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
        if !replace && a.npads >= INPUT_ACTION_MAX_BINDINGS && !slice.contains(a.pads[:a.npads], pb) { return .Full, "" }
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
    // mouse buttons (not the wheel: scrolling a menu should not rebind) and triggers
    for mb in Input_Mouse.LEFT ..= Input_Mouse.X2 {
        if !mouse_down(input, mb, false) || mouse_down(input, mb, true) { continue }
        for &o in m.actions {
            if o.name == a.name { continue }
            for i in 0 ..< o.nmice {
                if o.mice[i] != mb { continue }
                taken_from = o.name
                if steal {
                    for j in i ..< o.nmice - 1 { o.mice[j] = o.mice[j + 1] }
                    o.nmice -= 1
                }
                break
            }
        }
        a = input_action_find(m, name)
        if replace { a.nmice = 0 }
        input_action_bind_mouse(m, name, mb)
        return .Bound, taken_from
    }
    for ax in ([]SDL.GameControllerAxis{.TRIGGERLEFT, .TRIGGERRIGHT}) {
        d := Input_Pad_Dir{axis = ax}
        if !pad_dir_down(input, d, false) || pad_dir_down(input, d, true) { continue }
        for &o in m.actions {
            if o.name == a.name { continue }
            for i in 0 ..< o.ndirs {
                if o.dirs[i] != d { continue }
                taken_from = o.name
                if steal {
                    for j in i ..< o.ndirs - 1 { o.dirs[j] = o.dirs[j + 1] }
                    o.ndirs -= 1
                }
                break
            }
        }
        a = input_action_find(m, name)
        if replace { a.ndirs = 0 }
        input_action_bind_pad_dir(m, name, d)
        return .Bound, taken_from
    }
    return .Waiting, ""
}

INPUT_AXIS_CAPTURE_PIXELS :: 24 // mouse movement in one frame that counts as "moved the mouse"
INPUT_AXIS_MOUSE_SCALE :: 0.005 // default mouse scale for a captured mouse axis

// Rebinding an axis ("move the stick you want for Look"): the first stick or
// trigger pushed past INPUT_AXIS_PRESS, or the mouse moved by
// INPUT_AXIS_CAPTURE_PIXELS in a frame, replaces the axis's analog sources.
// The direction pushed becomes positive (push a stick up for "move forward").
// Action sides (keys) are kept: rebind those actions on their own. Escape cancels.
input_axis_capture :: proc(m: ^Input_Action_Map, input: ^InputState, name: string) -> Input_Capture_Result {
    if input_is_key_pressed(input, .ESCAPE) { return .Cancelled }
    x := input_axis_get_or_add(m, name)
    src: Input_Axis_Source
    found := false
    for ai in 0 ..< len(input.pad_axes) {
        v, p := input.pad_axes[ai], input.pad_axes_prev[ai]
        if abs(v) > INPUT_AXIS_PRESS && abs(p) <= INPUT_AXIS_PRESS {
            src = {kind = .Pad, pad = SDL.GameControllerAxis(ai), scale = v < 0 ? -1 : 1}
            found = true
            break
        }
    }
    if !found {
        dx, dy := input.mouse_dx, input.mouse_dy
        k: f32 = INPUT_AXIS_MOUSE_SCALE
        for i in 0 ..< x.n { if s := x.srcs[i]; s.kind == .Mouse_X || s.kind == .Mouse_Y { k = abs(s.scale); break } }
        if abs(dx) >= INPUT_AXIS_CAPTURE_PIXELS && abs(dx) >= abs(dy) {
            src = {kind = .Mouse_X, scale = dx < 0 ? -k : k}
            found = true
        } else if abs(dy) >= INPUT_AXIS_CAPTURE_PIXELS {
            src = {kind = .Mouse_Y, scale = dy < 0 ? -k : k}
            found = true
        }
    }
    if !found { return .Waiting }
    input_axis_clear_sources(x)
    input_axis_add_source(x, src)
    return .Bound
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
    if key == .RETURN { return "Enter" } // SDL calls it "Return"; players and the docs say Enter
    n := string(SDL.GetScancodeName(key))
    return len(n) > 0 ? n : key_token(key)
}

// An action's first binding as a short label for on-screen hints ("F5",
// "Mouse Left", "Pad A"): a key first, then a mouse button, then a pad button;
// "-" when unbound. Hints built from it follow the player's rebinding.
input_action_key_text :: proc(m: ^Input_Action_Map, name: string) -> string {
    a := input_action_find(m, name)
    if a == nil { return "-" }
    if a.nkeys > 0 { return input_key_display_name(a.keys[0]) }
    if a.nmice > 0 { return input_mouse_display_name(a.mice[0]) }
    if a.npads > 0 { return input_pad_display_name(a.pads[0]) }
    if a.ndirs > 0 { return input_pad_dir_display_name(a.dirs[0]) }
    return "-"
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

// A mouse binding as players read it ("Mouse Left", "Wheel Up").
input_mouse_display_name :: proc(b: Input_Mouse) -> string {
    switch b {
    case .LEFT: return "Mouse Left"
    case .MIDDLE: return "Mouse Middle"
    case .RIGHT: return "Mouse Right"
    case .X1: return "Mouse 4"
    case .X2: return "Mouse 5"
    case .WHEEL_UP: return "Wheel Up"
    case .WHEEL_DOWN: return "Wheel Down"
    }
    return "Mouse"
}

@(private="file")
pad_axis_display_name :: proc(a: SDL.GameControllerAxis) -> string {
    #partial switch a {
    case .LEFTX: return "Left Stick X"
    case .LEFTY: return "Left Stick Y"
    case .RIGHTX: return "Right Stick X"
    case .RIGHTY: return "Right Stick Y"
    case .TRIGGERLEFT: return "Pad LT"
    case .TRIGGERRIGHT: return "Pad RT"
    }
    return fmt.tprintf("Pad %v", a)
}

// A pad axis used as a button ("Pad RT", "Left Stick Up").
input_pad_dir_display_name :: proc(d: Input_Pad_Dir) -> string {
    #partial switch d.axis {
    case .TRIGGERLEFT: return "Pad LT"
    case .TRIGGERRIGHT: return "Pad RT"
    case .LEFTX: return d.neg ? "Left Stick Left" : "Left Stick Right"
    case .LEFTY: return d.neg ? "Left Stick Up" : "Left Stick Down"
    case .RIGHTX: return d.neg ? "Right Stick Left" : "Right Stick Right"
    case .RIGHTY: return d.neg ? "Right Stick Up" : "Right Stick Down"
    }
    return fmt.tprintf("Pad %v", d.axis)
}

// Bindings for a controls screen: "W, Up  ·  Mouse Left  ·  Pad Up, Pad RT";
// for an axis its analog sources ("Right Stick X, Mouse X"); "-" when unbound.
input_action_binding_text :: proc(m: ^Input_Action_Map, name: string, allocator := context.temp_allocator) -> string {
    a := input_action_find(m, name)
    if a == nil {
        if x := input_axis_find(m, name); x != nil { return input_axis_binding_text(x, allocator) }
    }
    if a == nil || a.nkeys + a.npads + a.nmice + a.ndirs == 0 { return strings.clone("-", allocator) }
    sb := strings.builder_make(allocator)
    group := 0
    sep :: proc(sb: ^strings.Builder, group: ^int, first: bool) {
        if first && group^ > 0 { strings.write_string(sb, "  ·  ") } else if !first { strings.write_string(sb, ", ") }
        if first { group^ += 1 }
    }
    for i in 0 ..< a.nkeys { sep(&sb, &group, i == 0); strings.write_string(&sb, input_key_display_name(a.keys[i])) }
    for i in 0 ..< a.nmice { sep(&sb, &group, i == 0); strings.write_string(&sb, input_mouse_display_name(a.mice[i])) }
    for i in 0 ..< a.npads + a.ndirs {
        sep(&sb, &group, i == 0)
        strings.write_string(&sb, i < a.npads ? input_pad_display_name(a.pads[i]) : input_pad_dir_display_name(a.dirs[i - a.npads]))
    }
    return strings.to_string(sb)
}

// An axis's analog sources as players read them ("Left Stick Y (inverted)").
input_axis_binding_text :: proc(x: ^Input_Axis, allocator := context.temp_allocator) -> string {
    sb := strings.builder_make(allocator)
    n := 0
    for i in 0 ..< x.n {
        s := x.srcs[i]
        label: string
        switch s.kind {
        case .Pad: label = pad_axis_display_name(s.pad)
        case .Mouse_X: label = "Mouse X"
        case .Mouse_Y: label = "Mouse Y"
        case .Wheel: label = "Wheel"
        case .Action: continue // keys: shown on their actions
        }
        if n > 0 { strings.write_string(&sb, ", ") }
        strings.write_string(&sb, label)
        if s.scale < 0 { strings.write_string(&sb, " (inverted)") }
        n += 1
    }
    if n == 0 { strings.write_string(&sb, "-") }
    return strings.to_string(sb)
}

// Bindings from `text` replace those of the actions and axes it names; ones it does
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
        for i in 0 ..< f.nmice { input_action_bind_mouse(m, f.name, f.mice[i]) }
        for i in 0 ..< f.ndirs { input_action_bind_pad_dir(m, f.name, f.dirs[i]) }
        if f.nkeys + f.npads + f.nmice + f.ndirs == 0 { input_action_get_or_add(m, f.name) }
    }
    for &f in fresh.axes {
        x := input_axis_get_or_add(m, f.name)
        input_axis_clear_sources(x, true)
        for i in 0 ..< f.n { input_axis_add_source(x, f.srcs[i]) }
    }
    return true, 0
}
