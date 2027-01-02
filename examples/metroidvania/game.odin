package metroidvania

// The simulation: five rooms joined by doors, two ability gates, the player
// on the platformer controller with earned abilities, the room map, the
// autopilot, invariants, save / load and the hash. No SDL here.

import "core:math"
import ve "voidengine:core"

STEP :: f32(1.0 / 60)
TILE :: f32(16)
ROOM_W, ROOM_H :: 30, 17
BODY_W, BODY_H :: f32(10), f32(22)

// '#' rock, '=' ledge you can jump through, 'C' cracked wall (solid until a
// dash hits it), 'P' start, 'D' dash shrine, 'J' double-jump shrine, 'B' bell.
Room_Id :: enum u8 { Hall, Gallery, Cistern, Shaft, Belfry }

ROOMS := [Room_Id][ROOM_H]string{
    .Hall = {
        "##############################",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#.......=====.......=====....#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "..C...........................",
        "..C...........................",
        "..C...........................",
        "..C...........P...............",
        "##############################",
    },
    .Gallery = {
        "##############################",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#.................======.....#",
        "#............................#",
        "#............................#",
        "#............................#",
        "..............................",
        "...........D..................",
        "..........###.................",
        ".......########...............",
        "##############################",
    },
    .Cistern = {
        "##############################",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#.........======.............#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#.............................",
        "#.............................",
        "#.....J.......................",
        "#....###......................",
        "##############################",
    },
    .Shaft = {
        "#######################....###",
        "#............................#",
        "#............................#",
        "#....................========#",
        "#............................#",
        "#............................#",
        "#...............=====........#",
        "#............................#",
        "#............................#",
        "#.........=====..............#",
        "#............................#",
        "#............................#",
        "..................############",
        "..................############",
        "..................############",
        "..................############",
        "##############################",
    },
    .Belfry = {
        "##############################",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#....=====...................#",
        "#............................#",
        "#............................#",
        "#............................#",
        "#.....B......................#",
        "#............................#",
        "#######################....###",
    },
}

ROOM_NAMES := [Room_Id]string{.Hall = "Hall", .Gallery = "Gallery", .Cistern = "Cistern", .Shaft = "Shaft", .Belfry = "Belfry"}

// Doors: rect in tiles, the room and door they lead to, spawn offset in px.
Door_Def :: struct { room: Room_Id, name: string, tiles: [4]int, to: Room_Id, to_door: string, offset: [2]f32 }

DOORS := []Door_Def{
    {.Hall, "west", {0, 12, 1, 4}, .Cistern, "east", {24, 0}},
    {.Hall, "east", {29, 12, 1, 4}, .Gallery, "west", {-24, 0}},
    {.Gallery, "west", {0, 12, 1, 4}, .Hall, "east", {24, 0}},
    {.Gallery, "east", {29, 12, 1, 4}, .Shaft, "west", {-24, 0}},
    {.Cistern, "east", {29, 12, 1, 4}, .Hall, "west", {-24, 0}},
    {.Shaft, "west", {0, 12, 1, 4}, .Gallery, "east", {24, 0}},
    {.Shaft, "up", {23, 0, 4, 1}, .Belfry, "down", {0, 32}},
    {.Belfry, "down", {23, 16, 4, 1}, .Shaft, "up", {-40, -16}},
}

ABILITY_DASH :: u32(1)
ABILITY_DOUBLE :: u32(2)

// The gates, for the progression check: which passages need what.
LINKS := []ve.Progress_Link{
    {from = int(Room_Id.Hall), to = int(Room_Id.Gallery)},
    {from = int(Room_Id.Hall), to = int(Room_Id.Cistern), needs = ABILITY_DASH},    // the cracked wall
    {from = int(Room_Id.Gallery), to = int(Room_Id.Shaft)},
    {from = int(Room_Id.Shaft), to = int(Room_Id.Belfry), needs = ABILITY_DOUBLE},   // the ledge
}
PICKUPS := []ve.Progress_Pickup{
    {room = int(Room_Id.Gallery), gives = ABILITY_DASH},
    {room = int(Room_Id.Cistern), gives = ABILITY_DOUBLE},
}

MAP_LAYOUT := []ve.Map_Room{
    int(Room_Id.Hall) = {cell = {2, 1}, size = {2, 1}},
    int(Room_Id.Gallery) = {cell = {4, 1}, size = {2, 1}},
    int(Room_Id.Cistern) = {cell = {0, 1}, size = {2, 1}},
    int(Room_Id.Shaft) = {cell = {6, 1}, size = {2, 1}},
    int(Room_Id.Belfry) = {cell = {6, 0}, size = {2, 1}},
}

Sim_Input :: struct { move_x: f32, jump, jump_held, dash: bool }

Sim_Event :: enum u8 { Jump, Air_Jump, Dash, Wall_Break, Pickup, Door, Bell, Land }

Sim :: struct {
    room:     Room_Id,
    grid:     ve.Collision_Grid,
    rooms:    [Room_Id]ve.Room,
    doors:    [Room_Id][dynamic]ve.Door,
    params:   ve.Platformer_Params,
    moves:    ve.Platformer_Moves,
    body:     ve.AABB,
    state:    ve.Platformer_State,
    ms:       ve.Platformer_Moves_State,
    rt:       ve.Room_Transition,
    broken:   [Room_Id]bool,
    got:      [2]bool,
    rang:     bool,
    map_:     ve.Room_Map,
    time:     f32,
    steps:    int,
    doors_used: int,
    events:   bit_set[Sim_Event],
    // autopilot
    goal:     int,
    goal_t:   f32,
}

marker :: proc(room: Room_Id, c: u8) -> (feet: [2]f32, ok: bool) {
    for row, y in ROOMS[room] {
        for x in 0 ..< len(row) { if row[x] == c { return {(f32(x) + 0.5) * TILE, f32(y + 1) * TILE}, true } }
    }
    return
}

load_room :: proc(s: ^Sim, r: Room_Id) {
    ve.collision_grid_destroy(&s.grid)
    rows := ROOMS[r]
    s.grid = ve.collision_grid_from_strings(rows[:], TILE)
    s.grid.edge_solid = true
    if !s.broken[r] {
        for row, y in rows { for x in 0 ..< len(row) { if row[x] == 'C' { ve.collision_grid_set(&s.grid, i32(x), i32(y), .Solid) } } }
    }
    s.room = r
}

sim_init :: proc(s: ^Sim) {
    s^ = {}
    s.params = ve.platformer_default_params()
    s.moves = ve.PLATFORMER_MOVES_DEFAULT
    for r in Room_Id {
        s.doors[r] = make([dynamic]ve.Door)
        for d in DOORS {
            if d.room != r { continue }
            t := d.tiles
            append(&s.doors[r], ve.Door{name = d.name, rect = {f32(t[0]) * TILE, f32(t[1]) * TILE, f32(t[2]) * TILE, f32(t[3]) * TILE},
                target_room = ROOM_NAMES[d.to], target_door = d.to_door, spawn_offset = d.offset})
        }
        s.rooms[r] = {name = ROOM_NAMES[r], bounds = {0, 0, ROOM_W * TILE, ROOM_H * TILE}, doors = s.doors[r][:]}
    }
    s.map_ = ve.room_map_make(MAP_LAYOUT)
    load_room(s, .Hall)
    start, _ := marker(.Hall, 'P')
    s.body = {start.x - BODY_W / 2, start.y - BODY_H, BODY_W, BODY_H}
    s.state.facing = 1
    s.rt.fade_time = 0.2
}

sim_destroy :: proc(s: ^Sim) {
    ve.collision_grid_destroy(&s.grid)
    for r in Room_Id { delete(s.doors[r]) }
    ve.room_map_destroy(&s.map_)
}

feet :: proc(s: ^Sim) -> [2]f32 { return {s.body.x + s.body.w / 2, s.body.y + s.body.h} }

pickup_rect :: proc(room: Room_Id, c: u8) -> (ve.Rect2, bool) {
    p, ok := marker(room, c)
    return {p.x - 8, p.y - 18, 16, 18}, ok
}

room_by_name :: proc(name: string) -> Room_Id {
    for n, r in ROOM_NAMES { if n == name { return r } }
    return .Hall
}

sim_step :: proc(s: ^Sim, inp: Sim_Input) {
    s.events = {}
    s.time += STEP
    s.steps += 1
    if ve.room_transition_busy(&s.rt) {
        if ve.room_transition_update(&s.rt, STEP) {
            to := room_by_name(s.rt.target_room)
            load_room(s, to)
            di, _ := ve.room_door_find(&s.rooms[to], s.rt.target_door)
            sp := ve.door_spawn_point(s.rooms[to].doors[di])
            s.body.x, s.body.y = sp.x - BODY_W / 2, sp.y - BODY_H
            s.state.vel = {}
            s.ms.dash_t = 0
            s.doors_used += 1
            s.events += {.Door}
        }
        return
    }
    wall := ve.platformer_wall_dir(&s.grid, s.body)
    was := s.state.grounded
    delta, ev := ve.platformer_moves_update(&s.params, &s.moves, &s.state, &s.ms,
        {move_x = inp.move_x, jump_pressed = inp.jump, jump_held = inp.jump_held, dash_pressed = inp.dash, wall_dir = wall}, STEP)
    if .Jump in ev { s.events += {.Jump} }
    if .Air_Jump in ev { s.events += {.Air_Jump} }
    if .Dash in ev { s.events += {.Dash} }
    dashing := ve.platformer_dashing(&s.ms)
    res := ve.body_move(&s.grid, &s.body, delta, ve.Move_Options{grounded = s.state.grounded, snap_down = 6})
    ve.platformer_apply_move(&s.state, res)
    if !was && s.state.grounded { s.events += {.Land} }
    // a dash into a cracked wall breaks the whole wall
    if dashing && (res.hit_left || res.hit_right) && !s.broken[s.room] {
        dir := res.hit_left ? -1 : 1
        tx := i32(math.floor((dir < 0 ? s.body.x - 2 : s.body.x + s.body.w + 2) / TILE))
        ty := i32(math.floor((s.body.y + s.body.h / 2) / TILE))
        rows := ROOMS[s.room]
        if ty >= 0 && ty < ROOM_H && tx >= 0 && tx < ROOM_W && rows[ty][tx] == 'C' {
            s.broken[s.room] = true
            for row, y in rows { for x in 0 ..< len(row) { if row[x] == 'C' { ve.collision_grid_set(&s.grid, i32(x), i32(y), .Empty) } } }
            s.events += {.Wall_Break}
        }
    }
    // shrines and the bell
    if r, ok := pickup_rect(s.room, 'D'); ok && !s.got[0] && ve.rect2_overlaps(r, s.body) {
        s.got[0] = true; s.ms.abilities.dash = true; s.events += {.Pickup}
    }
    if r, ok := pickup_rect(s.room, 'J'); ok && !s.got[1] && ve.rect2_overlaps(r, s.body) {
        s.got[1] = true; s.ms.abilities.air_jumps = 1; s.events += {.Pickup}
    }
    if r, ok := pickup_rect(s.room, 'B'); ok && !s.rang && ve.rect2_overlaps(r, s.body) { s.rang = true; s.events += {.Bell} }
    f := feet(s)
    ve.room_map_explore(&s.map_, int(s.room), {f.x / (ROOM_W * TILE), (s.body.y + s.body.h / 2) / (ROOM_H * TILE)})
    ve.room_transition_check(&s.rt, &s.rooms[s.room], s.body)
}

// ---------------------------------------------------------------------------
// Autopilot: a route of goals; walk, jump toward targets above (air jump at
// the top of the arc), jump walls, dash into cracked walls.
// ---------------------------------------------------------------------------

Goal :: struct {
    room:    Room_Id,
    x, y:    f32,  // feet target in px (y < 0: any height)
    door:    bool, // done when the room changes
    dash:    bool, // dash when a cracked wall is ahead
    jump_dx: f32,  // start a jump toward a higher target within this distance (0 = 56)
}

ROUTE := []Goal{
    {room = .Hall, x = 476, y = -1, door = true},
    {room = .Gallery, x = 11.5 * TILE, y = 14 * TILE},           // the dash shrine
    {room = .Gallery, x = 4, y = -1, door = true},
    {room = .Hall, x = 4, y = -1, door = true, dash = true}, // break the wall
    {room = .Cistern, x = 6.5 * TILE, y = 15 * TILE},            // the double-jump shrine
    {room = .Cistern, x = 476, y = -1, door = true},
    {room = .Hall, x = 476, y = -1, door = true},
    {room = .Gallery, x = 476, y = -1, door = true},
    {room = .Shaft, x = 20 * TILE, y = 12 * TILE},               // the ledge (double jump)
    {room = .Shaft, x = 12 * TILE, y = 9 * TILE, jump_dx = 110},
    {room = .Shaft, x = 18 * TILE, y = 6 * TILE, jump_dx = 110},
    {room = .Shaft, x = 24.5 * TILE, y = 3 * TILE, jump_dx = 110},
    {room = .Shaft, x = 25 * TILE, y = 0, door = true, jump_dx = 40},
    {room = .Belfry, x = 6.5 * TILE, y = 16 * TILE},             // the bell
}

auto_input :: proc(s: ^Sim) -> (inp: Sim_Input, why: string) {
    inp.jump_held = true
    if s.goal >= len(ROUTE) || ve.room_transition_busy(&s.rt) { return }
    g := ROUTE[s.goal]
    if g.room != s.room { return inp, "autopilot in the wrong room" }
    f := feet(s)
    dx := g.x - f.x
    if abs(dx) > 3 { inp.move_x = math.sign(dx) }
    above := g.y >= 0 && g.y < f.y - 4
    jdx := g.jump_dx > 0 ? g.jump_dx : 56
    wall := ve.platformer_wall_dir(&s.grid, s.body)
    blocked := wall != 0 && f32(wall) == inp.move_x
    if s.state.grounded {
        if above && abs(dx) < jdx { inp.jump = true }
        if blocked && !(g.dash && s.ms.abilities.dash) { inp.jump = true }
    } else if (above || blocked) && s.state.vel.y > -40 && s.ms.air_jumps_left > 0 {
        inp.jump = true
    }
    if g.dash && s.ms.abilities.dash && !s.broken[s.room] {
        ahead := i32(math.floor((f.x + inp.move_x * 22) / TILE))
        ty := int(math.floor((s.body.y + s.body.h / 2) / TILE))
        if ahead >= 0 && ahead < ROOM_W && ROOMS[s.room][ty][ahead] == 'C' { inp.dash = true }
    }
    return inp, ""
}

// After a step: advance the route when a goal is met.
auto_advance :: proc(s: ^Sim) {
    if s.goal >= len(ROUTE) { return }
    g := ROUTE[s.goal]
    s.goal_t += STEP
    done := false
    if g.door { done = s.room != g.room } else {
        f := feet(s)
        done = abs(g.x - f.x) < 6 && (g.y < 0 || (s.state.grounded && abs(f.y - g.y) < 4))
    }
    if done { s.goal += 1; s.goal_t = 0 }
}

sim_check :: proc(s: ^Sim) -> (bool, string) {
    if ve.collision_box_blocked(&s.grid, s.body) { return false, "player inside a wall" }
    // the gates hold: no Cistern before the dash, no shaft ledge before the double jump
    if s.room == .Cistern && !s.got[0] { return false, "passed the cracked wall without the dash" }
    if s.room == .Shaft && !s.got[1] && s.state.grounded && feet(s).y < 13 * TILE { return false, "on the shaft ledge without the double jump" }
    if s.room == .Belfry && !s.got[1] { return false, "reached the belfry without the double jump" }
    if s.goal_t > 15 { return false, "autopilot stuck" }
    return true, ""
}

sim_save :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    ve.ser_write_u8(w, u8(s.room))
    for f in ([?]f32{s.body.x, s.body.y, s.state.vel.x, s.state.vel.y, s.state.coyote_timer, s.state.buffer_timer, s.state.facing,
        s.ms.dash_t, s.ms.dash_cd, s.ms.dash_dir, s.ms.lock_t, s.ms.lock_dir, s.time, s.goal_t}) { ve.ser_write_f32(w, f) }
    for b in ([?]bool{s.state.grounded, s.state.rising, s.ms.abilities.dash, s.ms.abilities.wall_jump, s.ms.dash_ready, s.ms.wall_sliding, s.got[0], s.got[1], s.rang}) { ve.ser_write_bool(w, b) }
    for b in s.broken { ve.ser_write_bool(w, b) }
    for i in ([?]int{s.ms.abilities.air_jumps, s.ms.air_jumps_left, s.steps, s.doors_used, s.goal}) { ve.ser_write_i32(w, i32(i)) }
    for e in s.map_.explored { ve.ser_write_bool(w, e) }
    ve.ser_write_bool(w, s.rt.armed)
}

sim_load :: proc(s: ^Sim, data: []u8) -> bool {
    r := ve.ser_reader(data)
    room := Room_Id(ve.ser_read_u8(&r))
    f: [14]f32
    for &x in f { x = ve.ser_read_f32(&r) }
    b: [9]bool
    for &x in b { x = ve.ser_read_bool(&r) }
    for &x in s.broken { x = ve.ser_read_bool(&r) }
    n: [5]int
    for &x in n { x = int(ve.ser_read_i32(&r)) }
    for &e in s.map_.explored { e = ve.ser_read_bool(&r) }
    armed := ve.ser_read_bool(&r)
    if r.err || r.pos != len(r.data) || int(room) >= len(Room_Id) { return false }
    load_room(s, room)
    s.body = {f[0], f[1], BODY_W, BODY_H}
    s.state = {vel = {f[2], f[3]}, coyote_timer = f[4], buffer_timer = f[5], facing = f[6], grounded = b[0], rising = b[1]}
    s.ms = {abilities = {air_jumps = n[0], dash = b[2], wall_jump = b[3]}, air_jumps_left = n[1], dash_t = f[7], dash_cd = f[8], dash_dir = f[9],
        lock_t = f[10], lock_dir = f[11], dash_ready = b[4], wall_sliding = b[5]}
    s.time, s.goal_t = f[12], f[13]
    s.got = {b[6], b[7]}
    s.rang = b[8]
    s.steps, s.doors_used, s.goal = n[2], n[3], n[4]
    s.rt = {fade_time = 0.2, armed = armed}
    return true
}

sim_hash :: proc(s: ^Sim) -> u64 {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_save(s, &w)
    return ve.ser_hash(w.buf[:])
}
