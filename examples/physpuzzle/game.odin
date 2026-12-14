package physpuzzle

// The puzzle on the engine's 2D rigid-body world (src/core/physics2d.odin).
// Each level is a static workshop scene with a ball (and targets); the player
// gets a few pieces to place in the build area, then presses Go: the ball is
// released and the physics runs. A run wins when the level's goal is met
// (the ball in the cup, every target knocked down); it fails when everything
// has come to rest or the run time is up, which costs a try. Three tries per
// level; out of tries is the loss, clearing every level the win.
// Sim is everything but drawing; one sim_step is one fixed 1/60 s frame.

import "core:math"
import ve "voidengine:core"

VIEW_W :: 640
VIEW_H :: 360
STEP :: f32(1) / 60
TRIES :: 3
RUN_LIMIT :: f32(9)  // seconds a run may take
REST_TIME :: f32(0.6) // everything asleep this long: the run is over
GRAVITY :: [2]f32{0, 700}
SNAP :: f32(5)        // pieces snap to this grid
TURN :: f32(math.PI / 12) // rotate steps (15 degrees)
CURSOR_SPEED :: f32(260)

Piece_Kind :: enum u8 { Plank, Ramp, Bumper, Weight }

PIECE_NAMES := [Piece_Kind]string{.Plank = "Plank", .Ramp = "Ramp", .Bumper = "Bumper", .Weight = "Weight"}

// A placed piece (a static body, or the weight: a dynamic box held until Go).
Placed :: struct {
    kind:  Piece_Kind,
    pos:   [2]f32,
    turns: int, // TURN steps
    body:  int,
}

Goal_Kind :: enum u8 { Cup, Topple }

Level :: struct {
    name:     string,
    hint:     string,
    goal:     Goal_Kind,
    pieces:   [Piece_Kind]int,           // how many of each the player gets
    area:     [4]f32,                    // build area x, y, w, h
    solution: []Placed,                  // the reference placements (the check's good pilot)
}

Phase :: enum u8 { Build, Run, Cleared, Failed }

Sim_Event :: enum u8 { Place, Remove, Deny, Go, Hit, Score, Cleared, Failed, Won, Lost }

Sim_Input :: struct {
    move:   [2]f32, // cursor stick -1..1
    point:  [2]f32, // the mouse in view pixels (used when has_point)
    has_point: bool,
    place, remove, next, rotate_l, rotate_r, go, restart: bool, // presses
}

Sim :: struct {
    seed:     u64,
    level:    int,
    phase:    Phase,
    world:    ve.P2D_World,
    ball:     int,
    targets:  [dynamic]int,
    cup:      int,           // the cup's sensor body (-1: none)
    trapdoor: int,           // a static flap the ball waits on, gone at Go (-1: none)
    cup_lip:  f32,
    placed:   [dynamic]Placed,
    piece:    Piece_Kind,    // selected
    turns:    int,           // selected rotation
    cursor:   [2]f32,
    tries:    int,           // left on this level
    run_t:    f32,
    rest_t:   f32,
    phase_t:  f32,           // time in this phase
    tries_used, pieces_used: int,
    steps:    int,
    won, lost: bool,
    events:   bit_set[Sim_Event],
    hits:     [dynamic][2]f32, // impact points this step (sparks)
    targets_down: int,
    ball_trail: [dynamic][2]f32,
}

// ---------------------------------------------------------------------------
// Pieces
// ---------------------------------------------------------------------------

piece_points :: proc(kind: Piece_Kind) -> (pts: [4][2]f32, n: int) {
    switch kind {
    case .Plank: return {{-80, -5}, {80, -5}, {80, 5}, {-80, 5}}, 4
    case .Ramp: return {{-40, 14}, {40, 14}, {40, -16}, {}}, 3 // a wedge rising to the right
    case .Weight: return {{-16, -16}, {16, -16}, {16, 16}, {-16, 16}}, 4
    case .Bumper:
    }
    return
}

BUMPER_R :: f32(14)

// The test body for a piece at a place (placement checks and the build).
piece_body :: proc(w: ^ve.P2D_World, kind: Piece_Kind, pos: [2]f32, turns: int, mass: f32 = 0) -> int {
    angle := f32(turns) * TURN
    i: int
    if kind == .Bumper {
        i = ve.p2d_add_circle(w, pos, BUMPER_R, mass)
        w.bodies[i].restitution = 0.7
    } else {
        pts, n := piece_points(kind)
        rot: [4][2]f32
        for k in 0 ..< n { rot[k] = ve.p2d_rotate(pts[k], angle) }
        i = ve.p2d_add_polygon(w, pos, rot[:n], mass)
    }
    return i
}

// ---------------------------------------------------------------------------
// Levels (positions in view pixels, y down; the floor top at y = 340)
// ---------------------------------------------------------------------------

FLOOR_Y :: f32(340)

LEVELS := [?]Level{
    {
        name = "The gap", hint = "Bridge the gap: roll the ball into the cup.",
        goal = .Cup, pieces = {.Plank = 1, .Ramp = 0, .Bumper = 0, .Weight = 0},
        area = {240, 120, 180, 200},
        solution = SOL_1[:],
    },
    {
        name = "Dominoes", hint = "Get the ball over the wall: topple all three dominoes.",
        goal = .Topple, pieces = {.Plank = 1, .Ramp = 1, .Bumper = 0, .Weight = 0},
        area = {40, 100, 270, 235},
        solution = SOL_2[:],
    },
    {
        name = "Seesaw", hint = "Drop the weight: fling the ball into the basket.",
        goal = .Cup, pieces = {.Plank = 0, .Ramp = 0, .Bumper = 1, .Weight = 1},
        area = {80, 30, 300, 200},
        solution = SOL_3[:],
    },
}

SOL_1 := [?]Placed{{kind = .Plank, pos = {330, 205}}}
SOL_2 := [?]Placed{{kind = .Plank, pos = {150, 210}, turns = 2}, {kind = .Ramp, pos = {270, 325}}}
SOL_3 := [?]Placed{{kind = .Bumper, pos = {320, 210}}, {kind = .Weight, pos = {180, 40}}}

// The level's fixed scene: walls, ledges, the ball, targets, the cup.
level_build :: proc(s: ^Sim) {
    w := &s.world
    ve.p2d_world_destroy(w)
    ve.p2d_world_init(w, GRAVITY)
    clear(&s.targets)
    s.cup, s.trapdoor = -1, -1
    // the room: floor and side walls
    ve.p2d_add_box(w, {VIEW_W / 2, FLOOR_Y + 20}, {VIEW_W / 2 + 40, 20}, 0)
    ve.p2d_add_box(w, {-10, VIEW_H / 2}, {10, VIEW_H}, 0)
    ve.p2d_add_box(w, {VIEW_W + 10, VIEW_H / 2}, {10, VIEW_H}, 0)
    switch s.level {
    case 0:
        // a ramp down from the left to a ledge, a gap, a ledge with a pit (the cup) near the far wall
        ramp := [?][2]f32{{0, 110}, {200, 180}, {200, 200}, {0, 200}}
        ve.p2d_add_polygon(w, {}, ramp[:], 0)
        // the ledges each side of the gap (260..400) have a rebate 10 px deep, 20 wide: a plank fits flush
        ve.p2d_add_box(w, {220, 270}, {20, 70}, 0)          // left ledge 200..240, top 200
        ve.p2d_add_box(w, {250, 275}, {10, 65}, 0)          // its rebate 240..260, top 210
        ve.p2d_add_box(w, {410, 275}, {10, 65}, 0)          // the right rebate 400..420, top 210
        ve.p2d_add_box(w, {485, 270}, {65, 70}, 0)          // right ledge 420..550, top 200
        ve.p2d_add_box(w, {575, 290}, {25, 50}, 0)          // the pit's floor 550..600, top 240
        ve.p2d_add_box(w, {620, 270}, {20, 70}, 0)          // beyond the pit 600..640, top 200
        pit_make(s, {575, 240}, 25)
        s.ball = ve.p2d_add_circle(w, {30, 92}, 10, 1)
    case 1:
        // the ball waits on a trapdoor at the top left and drops straight down at Go; a low wall
        // splits the floor; three dominoes stand beyond it: topple them all
        ve.p2d_add_box(w, {330, 320}, {10, 20}, 0)          // the wall 320..340, top 300
        for k in 0 ..< 3 {
            t := ve.p2d_add_box(w, {470 + f32(k) * 42, FLOOR_Y - 32}, {7, 32}, 0.8)
            w.bodies[t].friction = 0.5
            append(&s.targets, t)
        }
        s.trapdoor = ve.p2d_add_box(w, {90, 62}, {22, 4}, 0)
        s.ball = ve.p2d_add_circle(w, {90, 47}, 11, 2)
    case 2:
        // a seesaw on a pivot, tipped right; the ball waits on its low end; a basket on a high shelf
        base := [?][2]f32{{225, 340}, {275, 340}, {250, 300}}
        ve.p2d_add_polygon(w, {}, base[:], 0)
        pivot := [2]f32{250, 292}
        plank := ve.p2d_add_box(w, pivot, {110, 5}, 3)
        j := ve.p2d_joint_revolute(w, plank, -1, pivot)
        ve.p2d_joint_limits(w, j, SEESAW_LOW, SEESAW_TIP)
        // a stop on the low end keeps the ball from rolling off (welded: one body with the plank)
        stop := ve.p2d_add_box(w, pivot + {106, -10}, {4, 5}, 0.2)
        ve.p2d_joint_weld(w, stop, plank, pivot + {106, -10})
        for i in ([]int{plank, stop}) { w.bodies[i].angle = SEESAW_TIP; w.bodies[i].pos = pivot + ve.p2d_rotate(w.bodies[i].pos - pivot, SEESAW_TIP) }
        ve.p2d_add_box(w, {560, SHELF_Y + 8}, {80, 8}, 0)    // the shelf 480..640
        cup_make(s, {CUP_X, SHELF_Y}, CUP_HW)
        s.ball = ve.p2d_add_circle(w, pivot + ve.p2d_rotate({90, -15.5}, SEESAW_TIP), 10, 0.4)
    }
    w.bodies[s.ball].friction = 0.4
    w.bodies[s.ball].gravity_scale = 0 // held until Go
    w.bodies[s.ball].restitution = 0.2
}

SEESAW_TIP :: f32(0.3)
SEESAW_LOW :: f32(0.1)
SHELF_Y :: f32(280)
CUP_X :: f32(545)
CUP_HW :: f32(34)

// A pit's sensor: the hollow between at.x - half_w and at.x + half_w above y = at.y.
pit_make :: proc(s: ^Sim, at: [2]f32, half_w: f32) {
    w := &s.world
    s.cup = ve.p2d_add_box(w, {at.x, at.y - 18}, {half_w - 2, 16}, 0)
    w.bodies[s.cup].sensor = true
    s.cup_lip = at.y - 40
}

// A basket: two posts and a sensor between them, standing on y = at.y.
cup_make :: proc(s: ^Sim, at: [2]f32, half_w: f32) {
    w := &s.world
    ve.p2d_add_box(w, {at.x - half_w - 3, at.y - 16}, {3, 16}, 0)
    ve.p2d_add_box(w, {at.x + half_w + 3, at.y - 40}, {3, 40}, 0) // the back post is tall: a backboard
    s.cup = ve.p2d_add_box(w, {at.x, at.y - 14}, {half_w, 14}, 0)
    w.bodies[s.cup].sensor = true
    s.cup_lip = at.y - 32
}

// ---------------------------------------------------------------------------
// The round
// ---------------------------------------------------------------------------

sim_init :: proc(s: ^Sim, seed: u64) {
    s^ = {seed = seed, ball = -1, cup = -1}
    level_start(s, 0)
}

sim_destroy :: proc(s: ^Sim) {
    ve.p2d_world_destroy(&s.world)
    delete(s.targets)
    delete(s.placed)
    delete(s.hits)
    delete(s.ball_trail)
}

level_start :: proc(s: ^Sim, level: int) {
    s.level = level
    s.tries = TRIES
    clear(&s.placed)
    build_phase(s)
    lv := &LEVELS[level]
    s.cursor = {lv.area[0] + lv.area[2] / 2, lv.area[1] + lv.area[3] / 2}
    s.turns = 0
    s.piece = first_piece(s)
}

// Back to building: the scene as the level starts, the placed pieces kept.
build_phase :: proc(s: ^Sim) {
    level_build(s)
    for &p in s.placed { p.body = piece_body(&s.world, p.kind, p.pos, p.turns, 0) }
    s.phase, s.phase_t, s.run_t, s.rest_t = .Build, 0, 0, 0
    s.targets_down = 0
    clear(&s.ball_trail)
}

pieces_left :: proc(s: ^Sim, k: Piece_Kind) -> int {
    n := LEVELS[s.level].pieces[k]
    for &p in s.placed { if p.kind == k { n -= 1 } }
    return n
}

first_piece :: proc(s: ^Sim) -> Piece_Kind {
    for k in Piece_Kind { if pieces_left(s, k) > 0 { return k } }
    for k in Piece_Kind { if LEVELS[s.level].pieces[k] > 0 { return k } }
    return .Plank
}

snap :: proc(p: [2]f32) -> [2]f32 { return {math.round(p.x / SNAP) * SNAP, math.round(p.y / SNAP) * SNAP} }

// Can the selected piece go at the snapped cursor? Inside the build area, on
// nothing, the ball's path not blocked at its start.
can_place :: proc(s: ^Sim, kind: Piece_Kind, pos: [2]f32, turns: int) -> bool {
    if pieces_left(s, kind) <= 0 { return false }
    a := LEVELS[s.level].area
    if pos.x < a[0] || pos.x > a[0] + a[2] || pos.y < a[1] || pos.y > a[1] + a[3] { return false }
    probe := ve.p2d_world_clone(&s.world)
    defer ve.p2d_world_destroy(&probe)
    i := piece_body(&probe, kind, pos, turns, 0)
    return !ve.p2d_overlaps(&probe, &probe.bodies[i], i)
}

placed_at :: proc(s: ^Sim, p: [2]f32) -> int {
    out: [8]int
    n := ve.p2d_query_point(&s.world, p, out[:])
    for k in 0 ..< n { for &q, i in s.placed { if q.body == out[k] { return i } } }
    return -1
}

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    clear(&s.hits)
    s.steps += 1
    s.phase_t += STEP
    if s.won || s.lost { return }
    switch s.phase {
    case .Build: build_step(s, in_)
    case .Run: run_step(s, in_)
    case .Cleared:
        if s.phase_t > 1.4 {
            if s.level + 1 >= len(LEVELS) { s.won = true; s.events += {.Won}; return }
            level_start(s, s.level + 1)
        }
    case .Failed:
        if s.phase_t > 1.2 {
            if s.tries <= 0 { s.lost = true; s.events += {.Lost}; return }
            build_phase(s)
        }
    }
}

build_step :: proc(s: ^Sim, in_: Sim_Input) {
    if in_.has_point { s.cursor = in_.point } else { s.cursor += in_.move * CURSOR_SPEED * STEP }
    a := LEVELS[s.level].area
    s.cursor = {clamp(s.cursor.x, a[0], a[0] + a[2]), clamp(s.cursor.y, a[1], a[1] + a[3])}
    if in_.next {
        for k in 1 ..= len(Piece_Kind) {
            c := Piece_Kind((int(s.piece) + k) % len(Piece_Kind))
            if LEVELS[s.level].pieces[c] > 0 { s.piece = c; break }
        }
    }
    if in_.rotate_l { s.turns = (s.turns + 23) % 24 }
    if in_.rotate_r { s.turns = (s.turns + 1) % 24 }
    if in_.restart && len(s.placed) > 0 { // clear the pieces
        clear(&s.placed)
        build_phase(s)
        s.events += {.Remove}
    }
    if in_.remove {
        if i := placed_at(s, s.cursor); i >= 0 {
            ordered_remove(&s.placed, i)
            build_phase(s)
            s.events += {.Remove}
        }
    }
    if in_.place {
        pos := snap(s.cursor)
        if can_place(s, s.piece, pos, s.turns) {
            append(&s.placed, Placed{kind = s.piece, pos = pos, turns = s.turns, body = piece_body(&s.world, s.piece, pos, s.turns, 0)})
            s.pieces_used += 1
            s.events += {.Place}
            if pieces_left(s, s.piece) == 0 { s.piece = first_piece(s) }
        } else {
            s.events += {.Deny}
        }
    }
    if in_.go { run_begin(s) }
}

// Go: the ball is let go; a weight becomes a falling box.
run_begin :: proc(s: ^Sim) {
    w := &s.world
    w.bodies[s.ball].gravity_scale = 1
    ve.p2d_body_wake(w, s.ball)
    if s.trapdoor >= 0 { w.bodies[s.trapdoor].disabled = true }
    for &p in s.placed {
        if p.kind != .Weight { continue }
        // the held weight is swapped for a heavy dynamic box
        w.bodies[p.body].disabled = true
        p.body = piece_body(w, .Weight, p.pos, p.turns, 6)
        w.bodies[p.body].friction = 0.7
    }
    s.phase, s.phase_t, s.run_t, s.rest_t = .Run, 0, 0, 0
    s.tries_used += 1
    s.events += {.Go}
}

run_step :: proc(s: ^Sim, in_: Sim_Input) {
    w := &s.world
    if in_.restart { run_fail(s); return } // give up this try
    ve.p2d_step(w, STEP)
    s.run_t += STEP
    for h in w.hits { if h.speed > 120 { s.events += {.Hit}; append(&s.hits, h.point) } }
    if s.steps % 3 == 0 { append(&s.ball_trail, w.bodies[s.ball].pos); if len(s.ball_trail) > 40 { ordered_remove(&s.ball_trail, 0) } }
    // the goal
    done := false
    switch LEVELS[s.level].goal {
    case .Cup:
        for ev in w.events { if ev.kind == .Enter && int(ev.sensor) == s.cup && int(ev.body) == s.ball { done = true } }
    case .Topple:
        down := 0
        for t in s.targets { if abs(w.bodies[t].angle) > 1.0 { down += 1 } } // toppled
        if down > s.targets_down { s.events += {.Score} }
        s.targets_down = down
        done = down == len(s.targets)
    }
    if done {
        s.phase, s.phase_t = .Cleared, 0
        s.events += {.Cleared}
        return
    }
    // over: everything at rest, the ball gone off the bottom, or out of time
    moving := false
    for &b in w.bodies { if b.kind == .Dynamic && !b.asleep && !b.disabled { moving = true; break } }
    s.rest_t = moving ? 0 : s.rest_t + STEP
    if s.rest_t > REST_TIME || s.run_t > RUN_LIMIT { run_fail(s) }
}

run_fail :: proc(s: ^Sim) {
    s.tries -= 1
    s.phase, s.phase_t = .Failed, 0
    s.events += {.Failed}
}

sim_done :: proc(s: ^Sim) -> bool { return s.won || s.lost }

// Invariants every step: bodies inside the room, the phase consistent.
sim_check :: proc(s: ^Sim) -> (bool, string) {
    for &b in s.world.bodies {
        if b.disabled || b.kind != .Dynamic { continue }
        if b.pos.x < -40 || b.pos.x > VIEW_W + 40 || b.pos.y > VIEW_H + 40 || b.pos.y < -400 { return false, "a body left the room" }
        if math.is_nan(b.pos.x) || math.is_nan(b.pos.y) { return false, "a body's position is not a number" }
    }
    if s.tries < 0 || s.tries > TRIES { return false, "tries out of range" }
    if len(s.placed) > 8 { return false, "too many pieces" }
    return true, ""
}

sim_hash :: proc(s: ^Sim) -> u64 {
    h := ve.p2d_hash(&s.world)
    h = (h ~ u64(s.level)) * 1099511628211
    h = (h ~ u64(s.tries_used)) * 1099511628211
    h = (h ~ u64(s.steps)) * 1099511628211
    return h
}
