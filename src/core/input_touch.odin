package voidengine

// Touch input: fingers from SDL touch events (or the mouse acting as a
// finger, for testing touch games on a desktop), gestures recognised from
// them (tap, swipe, drag, pinch, long press), on-screen virtual controls
// (a stick and buttons drawn with the UI kit) that feed the action map, so a
// game reads "jump" or the "move_x" axis the same from keys, a pad or the
// screen. Haptics are in input_haptics.odin.
//
//   e.input.touch.from_mouse = true                 // desktop: left button = one finger
//   ve.input_touch_set_screen(&e.input.touch, {w, h})  // SDL gives 0..1; gestures work in pixels
//   for g in ve.input_touch_gestures(&e.input.touch) {
//       if g.kind == .Swipe { ... g.start, g.dir (-1/0/1 each way), g.delta ... }
//   }
//   vc: ve.Touch_Controls
//   ve.touch_controls_default(&vc, {w, h}, "move_x", "move_y", {"attack", "dash"}, {"A", "B"})
//   each frame after the events: ve.touch_controls_update(&vc, &e.input)  // feeds the action map
//   in the HUD: ve.touch_controls_draw(ui, &vc)
//
// Fingers are in window pixels. Gesture thresholds scale with the
// screen's short side (TOUCH_*_FRAC), so they feel the same on a phone and a
// desktop. Scripted checks call input_touch_finger (down / move / up with a
// time stamp), which is what the SDL event path calls too.

import "core:math"
import SDL "vendor:sdl2"

INPUT_MAX_FINGERS :: 10
TOUCH_MOUSE_FINGER :: i64(-7) // finger id of the mouse acting as a finger
TOUCH_MAX_GESTURES :: 8
TOUCH_MAX_VIRTUAL :: 16

TOUCH_TAP_MS :: 300           // a tap is shorter than this
TOUCH_LONG_MS :: 550          // a held finger that has not moved is a long press after this
TOUCH_SLOP_FRAC :: f32(0.02)  // movement under this (of the short side) is still a tap
TOUCH_SWIPE_FRAC :: f32(0.05) // a swipe travels at least this far ...
TOUCH_SWIPE_MS :: 600         // ... within this time

Input_Finger :: struct {
    id:       i64,
    down:     bool,
    pos:      [2]f32, // window pixels
    start:    [2]f32,
    delta:    [2]f32, // moved this frame
    t_down:   u32,    // ms (event time stamps)
    t_now:    u32,
    pressed:  bool,   // went down this frame
    released: bool,   // went up this frame (pos is where)
    dragging: bool,   // moved past the tap slop
    long:     bool,   // a long press was reported
    claimed:  bool,   // a virtual control owns it (gestures skip it)
}

Touch_Gesture_Kind :: enum u8 { Tap, Swipe, Drag_Begin, Drag, Drag_End, Pinch, Long_Press }

Touch_Gesture :: struct {
    kind:   Touch_Gesture_Kind,
    finger: i64,
    pos:    [2]f32, // where it is / ended
    start:  [2]f32, // where it began
    delta:  [2]f32, // Drag: moved this frame; Swipe: end - start
    dir:    [2]i8,  // Swipe: the main direction (one of x / y is 0)
    scale:  f32,    // Pinch: distance now / distance at the start
    centre: [2]f32, // Pinch: between the two fingers
    ms:     u32,    // how long the finger was down
}

Input_Touch :: struct {
    fingers:       [INPUT_MAX_FINGERS]Input_Finger,
    from_mouse:    bool,    // the left mouse button acts as finger TOUCH_MOUSE_FINGER
    screen:        [2]f32,  // window size (SDL finger x / y are 0..1); default 1280 x 720
    gestures:      [TOUCH_MAX_GESTURES]Touch_Gesture,
    n_gestures:    int,
    pinch_d0:      f32,     // finger distance when the pinch began (0 = none)
    pinch_ids:     [2]i64,
    any_touch:     bool,    // a real touch screen was used (show the virtual controls in Auto)
    mouse_is_touch: bool,   // the last mouse button / motion event was one SDL made from a touch
    // actions and axes held by virtual controls this frame (input_action_held /
    // input_axis_value read them like any binding)
    virtual_held:  [TOUCH_MAX_VIRTUAL]string,
    n_held:        int,
    virtual_prev:  [TOUCH_MAX_VIRTUAL]string,
    n_prev:        int,
    virtual_axes:  [4]Touch_Axis_Value,
    n_axes:        int,
}

Touch_Axis_Value :: struct {
    name:  string,
    value: f32,
}

input_touch_set_screen :: proc "contextless" (t: ^Input_Touch, screen: [2]f32) { t.screen = screen }

@(private = "file")
touch_screen :: proc "contextless" (t: ^Input_Touch) -> [2]f32 {
    return t.screen.x > 0 && t.screen.y > 0 ? t.screen : {1280, 720}
}

@(private = "file")
touch_px :: proc "contextless" (t: ^Input_Touch, frac: f32) -> f32 {
    s := touch_screen(t)
    return frac * min(s.x, s.y)
}

// Start of a frame (input_update_prev_state calls it): fingers that lifted
// last frame go, per-frame flags and gestures clear, virtual holds move to prev.
input_touch_frame :: proc "contextless" (t: ^Input_Touch) {
    for &f in t.fingers {
        if f.released { f = {} }
        f.pressed = false
        f.delta = {}
    }
    t.n_gestures = 0
    t.virtual_prev = t.virtual_held
    t.n_prev = t.n_held
    t.n_held = 0
    t.n_axes = 0
}

@(private = "file")
touch_push :: proc "contextless" (t: ^Input_Touch, g: Touch_Gesture) {
    if t.n_gestures < TOUCH_MAX_GESTURES { t.gestures[t.n_gestures] = g; t.n_gestures += 1 }
}

input_touch_gestures :: proc(t: ^Input_Touch) -> []Touch_Gesture { return t.gestures[:t.n_gestures] }

input_touch_find :: proc "contextless" (t: ^Input_Touch, id: i64) -> ^Input_Finger {
    for &f in t.fingers { if (f.down || f.released) && f.id == id { return &f } }
    return nil
}

// Was the mouse click this frame one SDL made from a finger? A game that
// reads both clicks and touch gestures skips such clicks (or a tap counts twice).
input_mouse_is_touch :: proc "contextless" (input: ^InputState) -> bool {
    return input.touch.mouse_is_touch || input.touch.from_mouse
}

input_touch_down_count :: proc "contextless" (t: ^Input_Touch) -> (n: int) {
    for f in t.fingers { if f.down { n += 1 } }
    return
}

Touch_Phase :: enum u8 { Down, Move, Up }

// One finger event in window pixels at time ms: what SDL finger events and
// the mouse-as-finger turn into, and what scripted checks call.
input_touch_finger :: proc(t: ^Input_Touch, id: i64, phase: Touch_Phase, pos: [2]f32, ms: u32) {
    slop := touch_px(t, TOUCH_SLOP_FRAC)
    switch phase {
    case .Down:
        if input_touch_find(t, id) != nil { return }
        for &f in t.fingers {
            if f.down || f.released { continue }
            f = {id = id, down = true, pos = pos, start = pos, t_down = ms, t_now = ms, pressed = true}
            break
        }
        touch_pinch_check(t)
    case .Move:
        f := input_touch_find(t, id)
        if f == nil || !f.down { return }
        f.delta += pos - f.pos
        f.pos = pos
        f.t_now = ms
        if f.claimed { return }
        d := pos - f.start
        if !f.dragging && math.sqrt(d.x * d.x + d.y * d.y) > slop && t.pinch_d0 == 0 {
            f.dragging = true
            touch_push(t, {kind = .Drag_Begin, finger = id, pos = pos, start = f.start, ms = ms - f.t_down})
        }
        if f.dragging && t.pinch_d0 == 0 {
            touch_push(t, {kind = .Drag, finger = id, pos = pos, start = f.start, delta = f.delta, ms = ms - f.t_down})
        }
        touch_pinch_update(t)
    case .Up:
        f := input_touch_find(t, id)
        if f == nil || !f.down { return }
        f.pos = pos
        f.t_now = ms
        f.down, f.released = false, true
        if t.pinch_d0 > 0 && (id == t.pinch_ids[0] || id == t.pinch_ids[1]) {
            // the pinch ends; neither finger taps or swipes (the other one,
            // lifting later, is claimed so it does not either)
            t.pinch_d0 = 0
            other := input_touch_find(t, id == t.pinch_ids[0] ? t.pinch_ids[1] : t.pinch_ids[0])
            if other != nil { other.claimed = true }
            return
        }
        if f.claimed { return }
        dur := ms - f.t_down
        d := pos - f.start
        dist := math.sqrt(d.x * d.x + d.y * d.y)
        if f.dragging { touch_push(t, {kind = .Drag_End, finger = id, pos = pos, start = f.start, delta = d, ms = dur}) }
        switch {
        case dist >= touch_px(t, TOUCH_SWIPE_FRAC) && dur <= TOUCH_SWIPE_MS:
            g := Touch_Gesture{kind = .Swipe, finger = id, pos = pos, start = f.start, delta = d, ms = dur}
            if abs(d.x) >= abs(d.y) { g.dir.x = d.x > 0 ? 1 : -1 } else { g.dir.y = d.y > 0 ? 1 : -1 }
            touch_push(t, g)
        case dist <= slop && dur <= TOUCH_TAP_MS && !f.long:
            touch_push(t, {kind = .Tap, finger = id, pos = pos, start = f.start, ms = dur})
        }
    }
}

// Long presses: a finger held still for TOUCH_LONG_MS (call once a frame with
// the current time in ms; input_touch_event does it on every event too).
input_touch_tick :: proc(t: ^Input_Touch, ms: u32) {
    slop := touch_px(t, TOUCH_SLOP_FRAC)
    for &f in t.fingers {
        if !f.down || f.long || f.dragging || f.claimed || t.pinch_d0 > 0 { continue }
        d := f.pos - f.start
        if ms - f.t_down >= TOUCH_LONG_MS && math.sqrt(d.x * d.x + d.y * d.y) <= slop {
            f.long = true
            touch_push(t, {kind = .Long_Press, finger = f.id, pos = f.pos, start = f.start, ms = ms - f.t_down})
        }
    }
}

@(private = "file")
touch_pinch_check :: proc(t: ^Input_Touch) {
    if t.pinch_d0 > 0 { return }
    a, b: ^Input_Finger
    for &f in t.fingers {
        if !f.down || f.claimed { continue }
        if a == nil { a = &f } else if b == nil { b = &f }
    }
    if a == nil || b == nil { return }
    d := a.pos - b.pos
    t.pinch_d0 = max(math.sqrt(d.x * d.x + d.y * d.y), 1)
    t.pinch_ids = {a.id, b.id}
}

@(private = "file")
touch_pinch_update :: proc(t: ^Input_Touch) {
    if t.pinch_d0 <= 0 { return }
    a, b := input_touch_find(t, t.pinch_ids[0]), input_touch_find(t, t.pinch_ids[1])
    if a == nil || b == nil || !a.down || !b.down { return }
    d := a.pos - b.pos
    dist := math.sqrt(d.x * d.x + d.y * d.y)
    touch_push(t, {kind = .Pinch, finger = a.id, pos = a.pos, start = a.start, scale = dist / t.pinch_d0, centre = (a.pos + b.pos) * 0.5})
}

// SDL events to fingers (engine_run calls it through input_process_event).
// Mouse events SDL makes from touches are skipped so a finger is not counted
// twice; with from_mouse the left button and motion are finger TOUCH_MOUSE_FINGER.
input_touch_event :: proc(input: ^InputState, event: ^SDL.Event) {
    t := &input.touch
    s := touch_screen(t)
    #partial switch event.type {
    case .FINGERDOWN, .FINGERMOTION, .FINGERUP:
        e := event.tfinger
        t.any_touch = true
        ph: Touch_Phase = event.type == .FINGERDOWN ? .Down : (event.type == .FINGERUP ? .Up : .Move)
        input_touch_finger(t, i64(e.fingerId), ph, {e.x * s.x, e.y * s.y}, e.timestamp)
        input_touch_tick(t, e.timestamp)
    case .MOUSEBUTTONDOWN, .MOUSEBUTTONUP:
        t.mouse_is_touch = event.button.which == SDL.TOUCH_MOUSEID
        if !t.from_mouse || event.button.which == SDL.TOUCH_MOUSEID || event.button.button != 1 { return }
        ph: Touch_Phase = event.type == .MOUSEBUTTONDOWN ? .Down : .Up
        input_touch_finger(t, TOUCH_MOUSE_FINGER, ph, {f32(event.button.x), f32(event.button.y)}, event.button.timestamp)
    case .MOUSEMOTION:
        t.mouse_is_touch = event.motion.which == SDL.TOUCH_MOUSEID
        if !t.from_mouse || event.motion.which == SDL.TOUCH_MOUSEID { return }
        input_touch_finger(t, TOUCH_MOUSE_FINGER, .Move, {f32(event.motion.x), f32(event.motion.y)}, event.motion.timestamp)
        input_touch_tick(t, event.motion.timestamp)
    }
}

// A synthetic SDL finger event (scripted checks and tests push these through
// input_process_event, the same path real touches take). pos in pixels.
input_touch_sdl_event :: proc(t: ^Input_Touch, id: i64, phase: Touch_Phase, pos: [2]f32, ms: u32) -> (e: SDL.Event) {
    s := touch_screen(t)
    e.type = phase == .Down ? .FINGERDOWN : (phase == .Up ? .FINGERUP : .FINGERMOTION)
    e.tfinger.type = e.type
    e.tfinger.timestamp = ms
    e.tfinger.touchId = 1
    e.tfinger.fingerId = SDL.FingerID(id)
    e.tfinger.x, e.tfinger.y = pos.x / s.x, pos.y / s.y
    e.tfinger.pressure = 1
    return
}

// ---------------------------------------------------------------------------
// Virtual holds: what the on-screen controls press (read by input_actions)
// ---------------------------------------------------------------------------

input_touch_hold :: proc "contextless" (t: ^Input_Touch, action: string) {
    for i in 0 ..< t.n_held { if t.virtual_held[i] == action { return } }
    if t.n_held < TOUCH_MAX_VIRTUAL { t.virtual_held[t.n_held] = action; t.n_held += 1 }
}

input_touch_set_axis :: proc "contextless" (t: ^Input_Touch, axis: string, value: f32) {
    for i in 0 ..< t.n_axes { if t.virtual_axes[i].name == axis { t.virtual_axes[i].value = value; return } }
    if t.n_axes < len(t.virtual_axes) { t.virtual_axes[t.n_axes] = {axis, value}; t.n_axes += 1 }
}

// Is action held by a virtual control (now, or last frame with prev)?
input_touch_action :: proc "contextless" (t: ^Input_Touch, action: string, prev: bool) -> bool {
    if prev {
        for i in 0 ..< t.n_prev { if t.virtual_prev[i] == action { return true } }
        return false
    }
    for i in 0 ..< t.n_held { if t.virtual_held[i] == action { return true } }
    return false
}

input_touch_axis :: proc "contextless" (t: ^Input_Touch, axis: string) -> f32 {
    for i in 0 ..< t.n_axes { if t.virtual_axes[i].name == axis { return t.virtual_axes[i].value } }
    return 0
}

// ---------------------------------------------------------------------------
// On-screen controls (UI kit widgets)
// ---------------------------------------------------------------------------

TOUCH_MAX_BUTTONS :: 6

Touch_Stick :: struct {
    centre:  [2]f32, // rest position (pixels)
    radius:  f32,
    floating: bool,  // the base jumps to where the finger lands (within zone)
    zone:    Ui_Rect, // where a finger may grab it
    axis_x:  string,
    axis_y:  string,
    finger:  i64,
    active:  bool,
    base:    [2]f32,
    value:   [2]f32, // -1..1 each, length <= 1
}

Touch_Button :: struct {
    centre: [2]f32,
    radius: f32,
    action: string,
    label:  string,
    finger: i64,
    held:   bool,
}

Touch_Controls :: struct {
    stick:     Touch_Stick,
    buttons:   [TOUCH_MAX_BUTTONS]Touch_Button,
    n_buttons: int,
    visible:   bool,
}

// A stick on the left, buttons in an arc on the right, sized to the screen
// (up to TOUCH_MAX_BUTTONS - 1 of them).
touch_controls_default :: proc(tc: ^Touch_Controls, screen: [2]f32, axis_x, axis_y: string, actions: []string, labels: []string = nil) {
    tc^ = {visible = true}
    u := min(screen.x, screen.y)
    tc.stick = {centre = {u * 0.24, screen.y - u * 0.26}, radius = u * 0.13, floating = true,
                zone = {0, screen.y * 0.35, screen.x * 0.45, screen.y * 0.65}, axis_x = axis_x, axis_y = axis_y}
    n := min(len(actions), TOUCH_MAX_BUTTONS - 1) // one place is left for touch_controls_add_button (pause)
    for i in 0 ..< n {
        // the first button bottom-right, the rest around it from its left over
        // its top (left, up-left, up, up-right), all on screen
        ang := math.PI * (1 - 0.2 * f32(i - 1))
        c := [2]f32{screen.x - u * 0.16, screen.y - u * 0.17}
        if i > 0 { c += {math.cos(ang) * u * 0.24, -math.sin(ang) * u * 0.24} }
        tc.buttons[i] = {centre = c, radius = u * (i == 0 ? 0.085 : 0.07), action = actions[i], label = i < len(labels) ? labels[i] : actions[i]}
    }
    tc.n_buttons = n
}

// One more button anywhere (a pause button in a corner, say). False when full.
touch_controls_add_button :: proc(tc: ^Touch_Controls, centre: [2]f32, radius: f32, action: string, label := "") -> bool {
    if tc.n_buttons >= TOUCH_MAX_BUTTONS { return false }
    tc.buttons[tc.n_buttons] = {centre = centre, radius = radius, action = action, label = len(label) > 0 ? label : action}
    tc.n_buttons += 1
    return true
}

// Fingers on the controls this frame: the stick and buttons claim the
// fingers that landed on them (gestures leave those alone) and feed the
// action map through input.touch's virtual holds and axes.
touch_controls_update :: proc(tc: ^Touch_Controls, input: ^InputState) {
    t := &input.touch
    if !tc.visible {
        tc.stick.active = false
        tc.stick.value = {}
        for &b in tc.buttons[:tc.n_buttons] { b.held, b.finger = false, 0 }
        return
    }
    st := &tc.stick
    // the stick keeps its finger until it lifts
    if st.active {
        f := input_touch_find(t, st.finger)
        if f == nil || !f.down { st.active = false; st.value = {} } else {
            f.claimed = true
            d := (f.pos - st.base) / max(st.radius, 1)
            l := math.sqrt(d.x * d.x + d.y * d.y)
            if l > 1 { d /= l }
            st.value = d
        }
    }
    for &b in tc.buttons[:tc.n_buttons] {
        if b.held {
            f := input_touch_find(t, b.finger)
            if f == nil || !f.down { b.held = false } else { f.claimed = true }
        }
    }
    for &f in t.fingers {
        if !f.pressed || f.claimed { continue }
        if !st.active && (ui_rect_contains(st.zone, f.pos) || dist2(f.pos, st.centre) <= st.radius * st.radius * 1.6) {
            st.active, st.finger = true, f.id
            st.base = st.floating && ui_rect_contains(st.zone, f.pos) ? f.pos : st.centre
            st.value = {}
            f.claimed = true
            continue
        }
        for &b in tc.buttons[:tc.n_buttons] {
            if b.held || dist2(f.pos, b.centre) > b.radius * b.radius * 1.4 { continue }
            b.held, b.finger = true, f.id
            f.claimed = true
            break
        }
    }
    if len(st.axis_x) > 0 { input_touch_set_axis(t, st.axis_x, st.value.x) }
    if len(st.axis_y) > 0 { input_touch_set_axis(t, st.axis_y, st.value.y) }
    for b in tc.buttons[:tc.n_buttons] { if b.held { input_touch_hold(t, b.action) } }
}

@(private = "file")
dist2 :: proc "contextless" (a, b: [2]f32) -> f32 { d := a - b; return d.x * d.x + d.y * d.y }

// A filled disc from horizontal strips on whole pixel rows (the UI draws
// rectangles and glyphs; rows that do not overlap keep a translucent disc even).
ui_disc :: proc(ui: ^Ui, centre: [2]f32, radius: f32, color: Ui_Color) {
    if radius <= 0 { return }
    step := max(math.ceil(radius / 48), 1) // at most ~96 strips
    y0 := math.floor(centre.y - radius)
    for y := y0; y < centre.y + radius; y += step {
        dy := y + step * 0.5 - centre.y
        w := math.sqrt(max(radius * radius - dy * dy, 0))
        if w > 0 { ui_rect(ui, {centre.x - w, y, 2 * w, step}, color) }
    }
}

// A ring (disc minus a disc) from strips on whole pixel rows.
ui_ring :: proc(ui: ^Ui, centre: [2]f32, radius, width: f32, color: Ui_Color) {
    if radius <= 0 { return }
    step := max(math.ceil(radius / 64), 1)
    inner := max(radius - width, 0)
    y0 := math.floor(centre.y - radius)
    for y := y0; y < centre.y + radius; y += step {
        dy := y + step * 0.5 - centre.y
        w := math.sqrt(max(radius * radius - dy * dy, 0))
        if w <= 0 { continue }
        wi := abs(dy) < inner ? math.sqrt(inner * inner - dy * dy) : 0
        if wi <= 0 { ui_rect(ui, {centre.x - w, y, 2 * w, step}, color); continue }
        ui_rect(ui, {centre.x - w, y, w - wi, step}, color)
        ui_rect(ui, {centre.x + wi, y, w - wi, step}, color)
    }
}

// Draw the stick and buttons (call between ui_hud_begin and ui_end).
touch_controls_draw :: proc(ui: ^Ui, tc: ^Touch_Controls, text_scale: f32 = 1.6) {
    if !tc.visible { return }
    st := &tc.stick
    base := st.active ? st.base : st.centre
    ui_ring(ui, base, st.radius, max(st.radius * 0.06, 2), {230, 232, 240, st.active ? 170 : 90})
    ui_disc(ui, base, st.radius * 0.94, {20, 22, 30, 60})
    knob := base + st.value * st.radius
    ui_disc(ui, knob, st.radius * 0.42, {235, 238, 245, st.active ? 200 : 110})
    for b in tc.buttons[:tc.n_buttons] {
        ui_disc(ui, b.centre, b.radius, b.held ? Ui_Color{255, 200, 80, 200} : Ui_Color{20, 22, 30, 110})
        ui_ring(ui, b.centre, b.radius, max(b.radius * 0.08, 2), {230, 232, 240, b.held ? 230 : 130})
        sz := ui_text_size(ui, b.label, text_scale)
        ui_text_scaled(ui, b.centre.x - sz.x / 2, b.centre.y - sz.y / 2, b.label, b.held ? Ui_Color{20, 20, 24, 255} : Ui_Color{240, 242, 248, 230}, text_scale)
    }
}
