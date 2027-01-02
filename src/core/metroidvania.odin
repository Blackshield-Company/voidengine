package voidengine

// Metroidvania pieces on top of platformer.odin and rooms.odin:
//  * movement abilities: air jumps (double jump), a dash, wall slide and wall
//    jump, each switched on by the game as the player earns it;
//  * a progression check: rooms linked by ability-gated passages plus the
//    pickups that grant abilities, solved to a fixpoint, so a level can prove
//    every room and every pickup is reachable in some order (no softlocks);
//  * a room map: rooms placed on a grid of map cells, explored cells filled in
//    as the player walks them, drawn into the HUD.
//
//   ms.abilities = {air_jumps = 1, dash = true}
//   delta, ev := platformer_moves_update(&params, &moves, &state, &ms, input, dt)
//   res := body_move(&grid, &body, delta, ...); platformer_apply_move(&state, res)
//
//   rep := progression_check(n_rooms, start, 0, links, pickups)   // rep.ok, rep.order
//
//   m := room_map_make(layout); room_map_explore(&m, room, frac_in_room)
//   room_map_draw(ui, &m, origin, cell_px, current_room, frac_in_room)

import "core:math"

Platformer_Abilities :: struct {
    air_jumps: int,  // extra jumps in the air (1 = double jump)
    dash:      bool,
    wall_jump: bool, // wall slide + wall jump
}

Platformer_Moves :: struct {
    air_jump_speed:   f32, // px/s upward for an air jump
    dash_speed:       f32,
    dash_time:        f32,
    dash_cooldown:    f32,
    wall_slide_speed: f32, // max fall speed while sliding down a wall
    wall_jump_x:      f32, // px/s away from the wall
    wall_jump_lock:   f32, // s of steering locked away from the wall after a wall jump
}

PLATFORMER_MOVES_DEFAULT :: Platformer_Moves{
    air_jump_speed = 300, dash_speed = 330, dash_time = 0.16, dash_cooldown = 0.35,
    wall_slide_speed = 70, wall_jump_x = 170, wall_jump_lock = 0.16,
}

Platformer_Moves_State :: struct {
    abilities:      Platformer_Abilities,
    air_jumps_left: int,
    dash_t:         f32, // > 0 while dashing
    dash_cd:        f32,
    dash_dir:       f32,
    dash_ready:     bool, // one air dash per jump
    lock_t:         f32,
    lock_dir:       f32,
    wall_sliding:   bool,
}

Platformer_Moves_Input :: struct {
    move_x:       f32,
    jump_pressed: bool,
    jump_held:    bool,
    dash_pressed: bool,
    wall_dir:     int, // -1 / +1 when a wall touches that side (platformer_wall_dir), 0 none
}

Move_Event :: enum u8 { Jump, Air_Jump, Dash, Wall_Jump }

// -1 / +1 when the body is pressed against a solid wall on that side, else 0.
platformer_wall_dir :: proc(g: ^Collision_Grid, b: AABB) -> int {
    if collision_box_blocked(g, {b.x - 1, b.y + 2, b.w, b.h - 4}) { return -1 }
    if collision_box_blocked(g, {b.x + 1, b.y + 2, b.w, b.h - 4}) { return 1 }
    return 0
}

platformer_dashing :: proc "contextless" (ms: ^Platformer_Moves_State) -> bool { return ms.dash_t > 0 }

// platformer_update with the abilities on top. Returns this step's displacement.
platformer_moves_update :: proc(p: ^Platformer_Params, mp: ^Platformer_Moves, s: ^Platformer_State, ms: ^Platformer_Moves_State, input: Platformer_Moves_Input, dt: f32) -> (delta: [2]f32, events: bit_set[Move_Event]) {
    ab := ms.abilities
    if s.facing == 0 { s.facing = 1 }
    if s.grounded { ms.air_jumps_left = ab.air_jumps; ms.dash_ready = true }
    ms.dash_cd = max(ms.dash_cd - dt, 0)
    ms.wall_sliding = false
    if ms.dash_t > 0 {
        ms.dash_t -= dt
        s.vel = {ms.dash_dir * mp.dash_speed, 0}
        if ms.dash_t <= 0 { s.vel.x = ms.dash_dir * p.run_speed }
        return s.vel * dt, events
    }
    if input.dash_pressed && ab.dash && ms.dash_cd <= 0 && ms.dash_ready {
        dir := abs(input.move_x) > 0.1 ? math.sign(input.move_x) : s.facing
        ms.dash_dir = dir
        s.facing = dir
        ms.dash_t = mp.dash_time
        ms.dash_cd = mp.dash_time + mp.dash_cooldown
        if !s.grounded { ms.dash_ready = false }
        s.vel = {dir * mp.dash_speed, 0}
        s.rising = false
        events += {.Dash}
        return s.vel * dt, events
    }
    pin := Platformer_Input{move_x = input.move_x, jump_pressed = input.jump_pressed, jump_held = input.jump_held}
    airborne := !s.grounded && s.coyote_timer <= 0
    if input.jump_pressed && airborne {
        if ab.wall_jump && input.wall_dir != 0 {
            s.vel = {-f32(input.wall_dir) * mp.wall_jump_x, -p.jump_speed}
            s.rising = true
            s.facing = -f32(input.wall_dir)
            ms.lock_t, ms.lock_dir = mp.wall_jump_lock, -f32(input.wall_dir)
            pin.jump_pressed = false
            events += {.Wall_Jump}
        } else if ms.air_jumps_left > 0 {
            s.vel.y = -mp.air_jump_speed
            s.rising = true
            ms.air_jumps_left -= 1
            pin.jump_pressed = false
            events += {.Air_Jump}
        }
    }
    if ms.lock_t > 0 { ms.lock_t -= dt; pin.move_x = ms.lock_dir }
    jumped: bool
    delta, jumped = platformer_update(p, s, pin, dt)
    if jumped { events += {.Jump} }
    if ab.wall_jump && !s.grounded && input.wall_dir != 0 && s.vel.y > 0 && input.move_x * f32(input.wall_dir) > 0.1 {
        s.vel.y = min(s.vel.y, mp.wall_slide_speed)
        delta.y = min(delta.y, mp.wall_slide_speed * dt)
        ms.wall_sliding = true
        ms.air_jumps_left = ab.air_jumps // a wall refreshes the air jumps
    }
    return
}

// ---------------------------------------------------------------------------
// Progression: can every room and pickup be reached, in what order?
// ---------------------------------------------------------------------------

Progress_Link :: struct {
    from, to: int,
    needs:    u32, // ability bits all required to pass (0 = free)
    one_way:  bool, // only from -> to (a drop); otherwise both ways
}

Progress_Pickup :: struct {
    room:  int,
    gives: u32,
}

Progress_Report :: struct {
    reachable: [dynamic]bool,
    order:     [dynamic]int, // pickups in the order they become reachable
    have:      u32,          // abilities at the end
    ok:        bool,         // every room and every pickup reached
}

progress_report_destroy :: proc(r: ^Progress_Report) { delete(r.reachable); delete(r.order); r^ = {} }

progression_check :: proc(n_rooms, start: int, have: u32, links: []Progress_Link, pickups: []Progress_Pickup, allocator := context.allocator) -> (rep: Progress_Report) {
    rep.reachable = make([dynamic]bool, n_rooms, allocator)
    rep.order = make([dynamic]int, allocator)
    rep.have = have
    taken := make([]bool, len(pickups), context.temp_allocator)
    if start < 0 || start >= n_rooms { return }
    rep.reachable[start] = true
    for changed := true; changed; {
        changed = false
        for l in links {
            if l.needs & rep.have != l.needs { continue }
            if l.from < 0 || l.to < 0 || l.from >= n_rooms || l.to >= n_rooms { continue }
            if rep.reachable[l.from] && !rep.reachable[l.to] { rep.reachable[l.to] = true; changed = true }
            if !l.one_way && rep.reachable[l.to] && !rep.reachable[l.from] { rep.reachable[l.from] = true; changed = true }
        }
        if changed { continue }
        for pk, i in pickups {
            if taken[i] || pk.room < 0 || pk.room >= n_rooms || !rep.reachable[pk.room] { continue }
            taken[i] = true
            append(&rep.order, i)
            rep.have |= pk.gives
            changed = true
        }
    }
    rep.ok = true
    for r in rep.reachable { if !r { rep.ok = false } }
    for t in taken { if !t { rep.ok = false } }
    return
}

// ---------------------------------------------------------------------------
// Room map
// ---------------------------------------------------------------------------

Map_Room :: struct {
    cell: [2]int, // top-left map cell
    size: [2]int, // in map cells
}

Room_Map :: struct {
    layout:   []Map_Room, // not owned
    explored: [dynamic]bool, // per room, size.x * size.y cells each, packed
    first:    [dynamic]int,  // index of each room's first cell in `explored`
}

room_map_make :: proc(layout: []Map_Room, allocator := context.allocator) -> Room_Map {
    m := Room_Map{layout = layout, explored = make([dynamic]bool, allocator), first = make([dynamic]int, allocator)}
    for r in layout {
        append(&m.first, len(m.explored))
        resize(&m.explored, len(m.explored) + max(r.size.x * r.size.y, 1))
    }
    return m
}

room_map_destroy :: proc(m: ^Room_Map) { delete(m.explored); delete(m.first); m^ = {} }

// Mark the cell under `frac` (0..1 across the room in x and y).
room_map_explore :: proc(m: ^Room_Map, room: int, frac: [2]f32) {
    if room < 0 || room >= len(m.layout) { return }
    r := m.layout[room]
    cx := math.clamp(int(frac.x * f32(r.size.x)), 0, r.size.x - 1)
    cy := math.clamp(int(frac.y * f32(r.size.y)), 0, r.size.y - 1)
    m.explored[m.first[room] + cy * r.size.x + cx] = true
}

room_map_explored :: proc(m: ^Room_Map, room: int) -> (cells, total: int) {
    r := m.layout[room]
    total = r.size.x * r.size.y
    for i in 0 ..< total { if m.explored[m.first[room] + i] { cells += 1 } }
    return
}

room_map_visited :: proc(m: ^Room_Map, room: int) -> bool { c, _ := room_map_explored(m, room); return c > 0 }

// Explored cells filled, visited rooms outlined, the player's cell marked.
room_map_draw :: proc(ui: ^Ui, m: ^Room_Map, origin: [2]f32, cell: f32, current: int, frac: [2]f32,
                      fill_color := Ui_Color{70, 110, 160, 230}, edge := Ui_Color{200, 220, 240, 255}, you := Ui_Color{255, 214, 120, 255}) {
    for r, ri in m.layout {
        if !room_map_visited(m, ri) { continue }
        x0 := origin.x + f32(r.cell.x) * cell
        y0 := origin.y + f32(r.cell.y) * cell
        for cy in 0 ..< r.size.y {
            for cx in 0 ..< r.size.x {
                if m.explored[m.first[ri] + cy * r.size.x + cx] {
                    ui_rect(ui, {x0 + f32(cx) * cell + 1, y0 + f32(cy) * cell + 1, cell - 2, cell - 2}, fill_color)
                }
            }
        }
        w, h := f32(r.size.x) * cell, f32(r.size.y) * cell
        ui_rect(ui, {x0, y0, w, 1}, edge); ui_rect(ui, {x0, y0 + h - 1, w, 1}, edge)
        ui_rect(ui, {x0, y0, 1, h}, edge); ui_rect(ui, {x0 + w - 1, y0, 1, h}, edge)
    }
    if current >= 0 && current < len(m.layout) {
        r := m.layout[current]
        px := origin.x + (f32(r.cell.x) + frac.x * f32(r.size.x)) * cell
        py := origin.y + (f32(r.cell.y) + frac.y * f32(r.size.y)) * cell
        ui_rect(ui, {px - 2, py - 2, 4, 4}, you)
    }
}
