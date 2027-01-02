package rts_skirmish

// The player's side of a round, shared by the window and the headless input
// check: the RTS camera rig (pan, zoom, rotate), one pointer (the mouse, or a
// pad cursor moved by the right stick), click and box selection, and
// right-click orders picked through the camera (ground, an enemy unit, the
// enemy HQ). Session wraps a round: menus, result screen, flow and the fixed
// 10 Hz simulation under a real-time frame loop. No GPU here.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import SDL "vendor:sdl2"
import ve "voidengine:core"

UNIT_Y :: f32(0.8) // picking height of a unit's centre
CLICK_PX :: f32(7) // a select press that moved less is a click, more a box
PICK_PX :: f32(26) // a unit within this many pixels (at 720p) is under the pointer
CURSOR_SPEED :: f32(900) // pad cursor, pixels per second at 720p

View :: struct {
    rig:        ve.R3D_Rts_Rig,
    cam:        ve.R3D_Camera,
    size:       [2]f32, // screen pixels used for picking
    pointer:    [2]f32,
    mouse_last: [2]i32,
    pad_cursor: bool,   // the pad moved the pointer last (draw a cursor)
    dragging:   bool,
    drag_from:  [2]f32,
    selected:   [dynamic]u32,
    marker:     [2]f32, // last order point (map x, z)
    marker_t:   f32,    // seconds left to show it
    marker_attack: bool,
}

Player_Input :: struct {
    pan:          [2]f32, // x right, y up-screen
    zoom:         f32,    // + = closer (notches)
    rotate:       f32,    // radians
    pointer:      [2]f32,
    pad_cursor:   bool,
    select_held:  bool,
    order:        bool,
    select_all:   bool,
    add:          bool,   // keep the selection (shift)
    home:         bool,
}

view_init :: proc(v: ^View, w: ^World, size: [2]f32) {
    delete(v.selected)
    v^ = {}
    v.size = size
    v.rig = ve.r3d_rts_rig_default()
    v.rig.height = 34
    v.rig.min_height = 12
    v.rig.max_height = 70
    v.rig.focus = {f32(w.teams[0].base.x) + 12, 0, f32(w.teams[0].base.y) + 0.5}
    v.cam = ve.R3D_Camera{near_z = 0.5, far_z = 600}
    v.pointer = size / 2
    view_camera(v)
}

view_destroy :: proc(v: ^View) { delete(v.selected); v.selected = nil }

view_camera :: proc(v: ^View) {
    v.rig.focus.x = clamp(v.rig.focus.x, 0, W)
    v.rig.focus.z = clamp(v.rig.focus.z, 0, H)
    ve.r3d_rts_rig_apply(&v.rig, &v.cam)
}

// Everything the player does this frame, through the action map (rebindable).
player_input :: proc(controls: ^ve.Input_Action_Map, input: ^ve.InputState, v: ^View, dt: f32) -> (p: Player_Input) {
    held :: proc(c: ^ve.Input_Action_Map, i: ^ve.InputState, a: string) -> bool { return ve.input_action_held(c, i, a) }
    pressed :: proc(c: ^ve.Input_Action_Map, i: ^ve.InputState, a: string) -> bool { return ve.input_action_pressed(c, i, a) }
    k := v.size.y / 720
    p.pan = ve.input_axis_vector(controls, input, "camera_x", "camera_y")
    p.zoom = ve.input_axis_value(controls, input, "camera_zoom") + ve.input_axis_value(controls, input, "zoom_pad") * dt * 5
    p.rotate = ve.input_axis_value(controls, input, "camera_turn") * dt * 1.8
    p.pointer = v.pointer
    p.pad_cursor = v.pad_cursor
    m := [2]i32{input.mouse_x, input.mouse_y}
    stick := ve.input_axis_vector(controls, input, "cursor_x", "cursor_y")
    if m != v.mouse_last {
        p.pointer = {f32(m.x), f32(m.y)}
        p.pad_cursor = false
    } else if stick != {} {
        p.pointer += stick * CURSOR_SPEED * k * dt
        p.pad_cursor = true
    }
    p.pointer = {clamp(p.pointer.x, 0, v.size.x - 1), clamp(p.pointer.y, 0, v.size.y - 1)}
    v.mouse_last = m
    p.select_held = held(controls, input, "select")
    p.order = pressed(controls, input, "order")
    p.select_all = pressed(controls, input, "select_all")
    p.add = held(controls, input, "add")
    p.home = pressed(controls, input, "home")
    return
}

screen_of :: proc(v: ^View, p: [2]f32, y: f32 = UNIT_Y) -> (s: [2]f32, ok: bool) {
    s, ok = ve.r3d_project_to_screen(&v.cam, {p.x, y, p.y}, v.size.x, v.size.y)
    ok = ok && s.x >= 0 && s.y >= 0 && s.x < v.size.x && s.y < v.size.y
    return
}

// The unit of `team` nearest the pointer within PICK_PX (-1 none); enemy
// units the player cannot see are never picked.
unit_under :: proc(w: ^World, v: ^View, at: [2]f32, team: u8) -> int {
    best, pick := PICK_PX * v.size.y / 720, -1
    for u, i in w.units {
        if u.team != team { continue }
        p := w.crowd.agents[i].pos
        if team != 0 && !team_sees(w, 0, p) { continue }
        s, ok := screen_of(v, p)
        if !ok { continue }
        d := linalg.length(s - at)
        if d < best { best, pick = d, i }
    }
    return pick
}

is_selected :: proc(v: ^View, id: u32) -> bool {
    for s in v.selected { if s == id { return true } }
    return false
}

// Apply the frame's input: camera, selection, orders. Returns true when an
// order was given (a click sound).
player_apply :: proc(w: ^World, v: ^View, p: Player_Input, dt: f32, online: ^Rts_Online = nil) -> (ordered, selected: bool) {
    ve.r3d_rts_rig_input(&v.rig, p.pan, p.zoom, p.rotate, dt)
    if p.home { v.rig.focus = {f32(w.teams[0].base.x) + 6, 0, f32(w.teams[0].base.y) + 0.5} }
    view_camera(v)
    v.pointer, v.pad_cursor = p.pointer, p.pad_cursor
    v.marker_t = max(v.marker_t - dt, 0)
    // drop the dead from the selection
    for i := len(v.selected) - 1; i >= 0; i -= 1 { if unit_index(w, v.selected[i]) < 0 { unordered_remove(&v.selected, i) } }
    if p.select_all {
        clear(&v.selected)
        for u in w.units { if u.team == 0 { append(&v.selected, u.id) } }
        selected = true
    }
    // select: press starts a drag; release is a click (one unit) or a box
    if p.select_held && !v.dragging {
        v.dragging = true
        v.drag_from = p.pointer
    } else if !p.select_held && v.dragging {
        v.dragging = false
        if !p.add { clear(&v.selected) }
        if linalg.length(p.pointer - v.drag_from) < CLICK_PX {
            if i := unit_under(w, v, p.pointer, 0); i >= 0 && !is_selected(v, w.units[i].id) { append(&v.selected, w.units[i].id) }
        } else {
            pts := make([dynamic][3]f32, context.temp_allocator)
            ids := make([dynamic]u32, context.temp_allocator)
            for u, i in w.units {
                if u.team != 0 { continue }
                q := w.crowd.agents[i].pos
                append(&pts, [3]f32{q.x, UNIT_Y, q.y})
                append(&ids, u.id)
            }
            inside := make([dynamic]int, context.temp_allocator)
            ve.r3d_select_in_rect(&v.cam, v.size.x, v.size.y, v.drag_from, p.pointer, pts[:], &inside)
            for k in inside { if !is_selected(v, ids[k]) { append(&v.selected, ids[k]) } }
        }
        selected = true
    }
    // order: an enemy under the pointer, the enemy HQ, else the ground
    if p.order && len(v.selected) > 0 {
        cmd: Cmd
        if e := unit_under(w, v, p.pointer, 1); e >= 0 {
            cmd = {kind = .Attack_Unit, target = w.units[e].id, point = w.crowd.agents[e].pos}
        } else if g, ok := ve.r3d_pick_ground(&v.cam, p.pointer.x, p.pointer.y, v.size.x, v.size.y); ok {
            at := [2]f32{g.x, g.z}
            hq := center(w.teams[1].base)
            if linalg.length(at - hq) < 3.2 { // start positions are known: a click on the red HQ attacks it, scouted or not
                cmd = {kind = .Attack_Base, point = hq}
            } else {
                cmd = {kind = .Move, point = {clamp(at.x, 0.5, W - 0.5), clamp(at.y, 0.5, H - 0.5)}}
            }
        }
        if cmd.kind != .None {
            if online != nil { rts_online_order(online, v.selected[:], cmd) } else { give_order(w, v.selected[:], cmd) } // online: through the lockstep turns
            v.marker, v.marker_t, v.marker_attack = cmd.point, 1.2, cmd.kind != .Move
            ordered = true
        }
    }
    return
}

// ---------------------------------------------------------------------------
// A round of play: menus, result, flow, simulation
// ---------------------------------------------------------------------------

Session :: struct {
    seed:     u64,
    world:    World,
    view:     View,
    controls: ve.Input_Action_Map,
    menu:     ve.Game_Menu,
    result:   ve.Game_Result,
    flow:     ve.Game_Flow,
    acc:      f32,
    mixer:    ^ve.Audio_Mixer, // window only
    window:   ^SDL.Window,     // window only
    clicks:   int,             // UI clicks this frame (sound)
    quit:     bool,
    restarts: int,
    ordered:  bool,            // the player gave an order this frame (sound)
    online:   ^Rts_Online,     // lockstep play (online.odin): orders go through the turns
}

session_init :: proc(s: ^Session, seed: u64, size: [2]f32, data_dir: string, load: bool) {
    s.seed = seed
    ve.input_action_map_load_text(&s.controls, CONTROLS)
    s.world = world_make(seed, true)
    view_init(&s.view, &s.world, size)
    s.flow = ve.game_flow_make(0)
    if want_online {
        s.online = new(Rts_Online)
        if !rts_online_open(s.online, &s.world, seed, net_cond) { fmt.eprintln("rts_skirmish: no loopback sockets for online play") }
    }
    menu_init(s, data_dir, load)
}

session_destroy :: proc(s: ^Session) {
    if s.online != nil { rts_online_close(s.online); free(s.online) }
    world_destroy(&s.world)
    view_destroy(&s.view)
    ve.input_action_map_destroy(&s.controls)
}

// A fresh map for the next round (a new seed each round) and its camera.
session_new_world :: proc(s: ^Session) {
    world_destroy(&s.world)
    s.world = world_make(s.seed + u64(s.flow.rounds), true)
    if s.online != nil { rts_online_restart(s.online, &s.world, s.seed + u64(s.flow.rounds)) }
    view_init(&s.view, &s.world, s.view.size)
    s.acc = 0
}

session_start :: proc(s: ^Session) {
    if s.world.tick > 0 { session_new_world(s) }
    ve.game_flow_start(&s.flow)
}

// One frame. Returns the events of the simulation steps it ran.
session_frame :: proc(s: ^Session, input: ^ve.InputState, dt: f32) -> (events: bit_set[Sim_Event]) {
    s.clicks = 0
    s.ordered = false
    if s.result.open {
        choice, _, click := ve.game_result_update(&s.result, input, &s.controls, 1)
        if click { s.clicks += 1 }
        switch choice {
        case .Play_Again:
            s.restarts += 1
            session_start(s)
        case .Title:
            ve.game_flow_to_title(&s.flow)
            session_new_world(s)
            ve.game_menu_open(&s.menu, .Title)
        case .Quit:
            s.quit = true
        case .None:
        }
        return
    }
    res := ve.game_menu_update(&s.menu, input, 1, s.mixer, s.window)
    if res.click { s.clicks += 1 }
    if res.quit { s.quit = true }
    if res.to_title {
        ve.game_flow_to_title(&s.flow)
        session_new_world(s)
    }
    if res.closed && s.flow.state == .Title { session_start(s) }
    if res.handled || s.menu.open { return }
    ve.game_flow_tick(&s.flow, dt)
    p := player_input(&s.controls, input, &s.view, dt)
    ordered, picked := player_apply(&s.world, &s.view, p, dt, s.online)
    if picked { s.clicks += 1 }
    s.ordered = ordered
    if !ve.game_flow_playing(&s.flow) { return }
    s.acc += dt
    if s.online != nil { rts_online_advance(s.online, dt); rts_online_pump(s.online) }
    defer if s.online != nil { rts_online_pump(s.online) }
    for s.acc >= DT {
        if s.online != nil { // lockstep: the tick runs when its turn is here
            if !rts_online_tick(s.online) { s.acc = min(s.acc, DT); break }
        } else {
            step(&s.world)
        }
        s.acc -= DT
        events += s.world.events
        free_all(context.temp_allocator)
        if o := outcome(&s.world); o != .None {
            ve.game_flow_finish(&s.flow, o)
            result_open(s)
            break
        }
    }
    return
}

// Interpolation between the last two simulation steps (drawing).
session_alpha :: proc(s: ^Session) -> f32 { return ve.game_flow_playing(&s.flow) ? clamp(s.acc / DT, 0, 1) : 1 }

unit_pos :: proc(s: ^Session, i: int) -> [2]f32 {
    a := session_alpha(s)
    return math.lerp(s.world.units[i].prev, s.world.crowd.agents[i].pos, a)
}
