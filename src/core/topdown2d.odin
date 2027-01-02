package voidengine

// Top-down 2D movement and melee (action games, ARPGs, twin-sticks, Zelda-like
// adventures): a mover with acceleration and friction, normalised diagonals,
// a dash with cooldown, knockback that decays, 4/8-way facing for sprites,
// and a hit box in front of the body for any facing. Collision is the tile
// grid of collision2d.odin with no gravity (Solid tiles block; one-way and
// slopes are side-view features and are not used here).
//
//   m: Topdown_Mover
//   res := topdown_step(&m, &body, &grid, input_dir, dash_pressed, TOPDOWN_DEFAULT, dt)
//   if hit { topdown_knockback(&m, attacker_centre, body_centre, 220) }
//   hb := topdown_melee_rect(body, m.facing, reach, width)
//
// Enemies use the same mover with an input from topdown_seek (A* on a
// Nav_Grid with a straight line when the target is in sight).

import "core:math"

Topdown_Params :: struct {
    max_speed:     f32, // px / s
    accel:         f32, // px / s^2 toward the input velocity
    friction:      f32, // px / s^2 when there is no input
    dash_speed:    f32, // px / s during a dash (0 = no dash)
    dash_time:     f32, // s
    dash_cooldown: f32, // s from the dash's start
    knock_decay:   f32, // 1 / s exponential decay of knockback
}

TOPDOWN_DEFAULT :: Topdown_Params{max_speed = 90, accel = 900, friction = 1100, dash_speed = 260, dash_time = 0.14, dash_cooldown = 0.6, knock_decay = 9}

Topdown_Mover :: struct {
    vel:     [2]f32, // walking velocity
    knock:   [2]f32, // knockback velocity (added, decays)
    facing:  [2]f32, // unit; last non-zero input (starts down)
    dash_t:  f32,    // > 0 while dashing
    dash_cd: f32,    // > 0 while the dash recharges
    dashes:  int,
}

// Unit vector of an input (sticks keep their magnitude up to 1; keys give
// the same speed on diagonals as on axes).
topdown_input_dir :: proc "contextless" (v: [2]f32) -> [2]f32 {
    l := math.sqrt(v.x * v.x + v.y * v.y)
    if l < 1e-4 { return {} }
    return l > 1 ? v / l : v
}

// One fixed step. `input` is the wanted direction (x right, y down), any length
// up to 1; `dash` starts a dash in the facing direction when it is ready.
topdown_step :: proc(m: ^Topdown_Mover, body: ^Rect2, grid: ^Collision_Grid, input: [2]f32, dash: bool, p: Topdown_Params, dt: f32) -> Move_Result {
    if m.facing == {} { m.facing = {0, 1} }
    dir := topdown_input_dir(input)
    if dir != {} {
        l := math.sqrt(dir.x * dir.x + dir.y * dir.y)
        m.facing = dir / l
    }
    m.dash_cd = max(m.dash_cd - dt, 0)
    if dash && p.dash_speed > 0 && m.dash_cd <= 0 && m.dash_t <= 0 {
        m.dash_t, m.dash_cd = p.dash_time, p.dash_cooldown
        m.dashes += 1
    }
    v: [2]f32
    if m.dash_t > 0 {
        m.dash_t -= dt
        v = m.facing * p.dash_speed
        m.vel = m.facing * p.max_speed // leave the dash at walking speed
    } else {
        want := dir * p.max_speed
        rate := dir != {} ? p.accel : p.friction
        d := want - m.vel
        dl := math.sqrt(d.x * d.x + d.y * d.y)
        if dl <= rate * dt { m.vel = want } else { m.vel += d / dl * rate * dt }
        v = m.vel
    }
    v += m.knock
    m.knock *= math.exp(-p.knock_decay * dt)
    if abs(m.knock.x) + abs(m.knock.y) < 1 { m.knock = {} }
    res := body_move(grid, body, v * dt)
    // walls stop the walking velocity and the knockback along their normal
    if res.hit_left || res.hit_right { m.vel.x = 0; m.knock.x = 0 }
    if (v.y < 0 && res.hit_ceiling) || (v.y > 0 && res.on_ground) { m.vel.y = 0; m.knock.y = 0 }
    return res
}

// Push the mover away from `from` (e.g. the attacker's centre) at `speed` px/s.
topdown_knockback :: proc "contextless" (m: ^Topdown_Mover, from, at: [2]f32, speed: f32) {
    d := at - from
    l := math.sqrt(d.x * d.x + d.y * d.y)
    if l < 1e-4 { d, l = -m.facing, 1 }
    m.knock = d / l * speed
    m.dash_t = 0
}

// 0..3 = right, down, left, up (sprite rows); ties go to the horizontal.
topdown_dir4 :: proc "contextless" (facing: [2]f32) -> int {
    if abs(facing.x) >= abs(facing.y) { return facing.x >= 0 ? 0 : 2 }
    return facing.y > 0 ? 1 : 3
}

// 0..7 clockwise from right (y down): right, down-right, down, ... up-right.
topdown_dir8 :: proc "contextless" (facing: [2]f32) -> int {
    a := math.atan2(facing.y, facing.x) // y down: clockwise
    i := int(math.round(a / (math.PI / 4)))
    return (i % 8 + 8) % 8
}

// Hit box in front of the body along the 4-way facing: `reach` deep, `width`
// across (0 = the body's size across), touching the body's edge.
// eight_way = true follows the 8-way facing (topdown_dir8): the four straight
// directions give the same boxes as above; a diagonal gives a `reach` x
// `reach` square (or width x width when width > reach) off the body's corner
// in that direction, touching the corner, so a diagonal swing hits what is
// diagonal to the body.
topdown_melee_rect :: proc "contextless" (body: Rect2, facing: [2]f32, reach, width: f32, eight_way := false) -> Rect2 {
    cx, cy := body.x + body.w / 2, body.y + body.h / 2
    if eight_way {
        d8 := topdown_dir8(facing)
        if d8 % 2 == 1 { // 1 down-right, 3 down-left, 5 up-left, 7 up-right
            s := max(reach, width)
            right := d8 == 1 || d8 == 7
            down := d8 == 1 || d8 == 3
            x := right ? body.x + body.w : body.x - s
            y := down ? body.y + body.h : body.y - s
            return {x, y, s, s}
        }
        // straight: the 4-way box of that direction (dir8 0/2/4/6)
        facing4 := [4][2]f32{{1, 0}, {0, 1}, {-1, 0}, {0, -1}}
        return topdown_melee_rect(body, facing4[d8 / 2], reach, width)
    }
    switch topdown_dir4(facing) {
    case 0: w := width > 0 ? width : body.h; return {body.x + body.w, cy - w / 2, reach, w}
    case 2: w := width > 0 ? width : body.h; return {body.x - reach, cy - w / 2, reach, w}
    case 1: w := width > 0 ? width : body.w; return {cx - w / 2, body.y + body.h, w, reach}
    }
    w := width > 0 ? width : body.w
    return {cx - w / 2, body.y - reach, w, reach}
}

topdown_centre :: proc "contextless" (r: Rect2) -> [2]f32 { return {r.x + r.w / 2, r.y + r.h / 2} }

// Nav grid matching a collision grid (Solid = blocked), cell = tile.
topdown_nav_from_grid :: proc(g: ^Collision_Grid, allocator := context.allocator) -> Nav_Grid {
    n := nav_grid_make(int(g.width), int(g.height), g.tile_size, {}, allocator)
    for i in 0 ..< len(n.cost) { if g.shapes[i] == .Solid { n.cost[i] = NAV_BLOCKED } }
    return n
}

// Direction for a mover at `from` to reach `to`: straight when the line
// between their cells is clear, else toward the next corner of an A* path
// (smoothed). Zero when there is no path or it has arrived (within `arrive`).
topdown_seek :: proc(nav: ^Nav_Grid, from, to: [2]f32, arrive: f32 = 2) -> [2]f32 {
    d := to - from
    if d.x * d.x + d.y * d.y <= arrive * arrive { return {} }
    a, b := nav_cell_of(nav, from), nav_cell_of(nav, to)
    target := to
    if !nav_line_clear(nav, a, b) {
        cells, ok := nav_find_path(nav, a, b, 4096, context.temp_allocator)
        if !ok || len(cells) < 2 { return {} }
        pts := nav_smooth_path(nav, cells[:], context.temp_allocator)
        if len(pts) < 2 { return {} }
        target = pts[1]
    }
    d = target - from
    l := math.sqrt(d.x * d.x + d.y * d.y)
    return l > 1e-4 ? d / l : {}
}
