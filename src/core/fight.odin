package voidengine

// ============================================================================
// fight — frame data and hit resolution for fighting games (and melee in
// action games): moves with startup / active / recovery frames, a hitbox per
// move in the attacker's facing space, hurtboxes, hit and block stun,
// pushback, one hit per move, simultaneous hits trade. The state is plain
// data (no pointers), so it snapshots for rollback (rollback.odin) as is.
// Frame advantage falls out of the simulation and matches the usual formula:
//   on block = blockstun - (active frames left after the hit + recovery).
// Air (2D fighters): fight_jump / fight_air_step give a fighter a jump arc;
// a move with `launch` sends a grounded defender into the air, hits on an
// airborne defender keep it up (juggle) until FIGHT_JUGGLE_LIMIT points are
// spent, nobody blocks in the air, and landing out of hitstun is a knockdown.
// All of it is zero by default: moves without launch and fighters that never
// jump behave as before.
// ============================================================================

Fight_Box :: struct { min, max: [2]f32 } // relative to the fighter, facing +x

Fight_Move :: struct {
    startup, active, recovery: int, // frames
    hitbox:     Fight_Box,
    damage:     int,
    hitstun:    int,
    blockstun:  int,
    pushback:   f32, // applied to the defender, away from the attacker
    chip:       int, // damage on block
    // Cancels: once this move has connected (hit or block), it may be cut short
    // into any move whose bit is set here (bit i = move i), during its active
    // frames and the first cancel_window recovery frames (fight_cancel).
    cancel_into:   u64,
    cancel_window: int,
    launch:        [2]f32, // on hit: defender velocity (x away from the attacker, y up), metres per frame
    juggle:        int,    // juggle points this move spends on an airborne defender (0 counts as 1)
}

Fighter_State :: enum u8 { Idle, Startup, Active, Recovery, Hitstun, Blockstun }

Fighter :: struct {
    pos:       [2]f32,
    facing:    f32, // +1 right, -1 left
    hurtbox:   Fight_Box,
    health:    int,
    blocking:  bool, // holding back
    state:     Fighter_State,
    move:      int, // index into the move list (-1 = none)
    frame:     int, // frames into the current state
    stun:      int, // frames of hit/block stun left
    connected: bool, // the current move already hit or was blocked
    combo:     int,  // hits taken in the current combo (each landing while still in hitstun adds one); 0 once free
    vel:       [2]f32, // metres per frame (air only)
    airborne:  bool,
    juggle:    int,    // juggle points spent on this fighter in the current air combo
}

fight_box_world :: proc "contextless" (f: ^Fighter, b: Fight_Box) -> Fight_Box {
    if f.facing >= 0 { return {f.pos + b.min, f.pos + b.max} }
    return {{f.pos.x - b.max.x, f.pos.y + b.min.y}, {f.pos.x - b.min.x, f.pos.y + b.max.y}}
}

fight_box_overlap :: proc "contextless" (a, b: Fight_Box) -> bool {
    return a.min.x < b.max.x && b.min.x < a.max.x && a.min.y < b.max.y && b.min.y < a.max.y
}

// Starts a move when the fighter is free to act (idle). Returns false otherwise.
fight_start :: proc "contextless" (f: ^Fighter, move: int) -> bool {
    if f.state != .Idle { return false }
    f.state = .Startup
    f.move = move
    f.frame = 0
    f.connected = false
    return true
}

// Cancels the current move into another one (a special cancel / chain): only
// after the current move connected, only into moves in its cancel_into mask,
// only during its active frames or the first cancel_window recovery frames.
// Returns false (and changes nothing) otherwise.
fight_cancel :: proc "contextless" (f: ^Fighter, moves: []Fight_Move, move: int) -> bool {
    if f.move < 0 || !f.connected || move < 0 || move >= 64 || move >= len(moves) { return false }
    m := moves[f.move]
    if m.cancel_into & (u64(1) << uint(move)) == 0 { return false }
    if !(f.state == .Active || (f.state == .Recovery && f.frame < m.cancel_window)) { return false }
    f.state = .Startup
    f.move = move
    f.frame = 0
    f.connected = false
    return true
}

fight_actionable :: proc "contextless" (f: ^Fighter) -> bool { return f.state == .Idle }

@(private="file")
fight_advance :: proc "contextless" (f: ^Fighter, moves: []Fight_Move) {
    f.frame += 1
    switch f.state {
    case .Idle:
    case .Startup:
        if f.frame > moves[f.move].startup { f.state = .Active; f.frame = 0 } // startup frames before the first active one
    case .Active:
        if f.frame >= moves[f.move].active { f.state = .Recovery; f.frame = 0 }
    case .Recovery:
        if f.frame >= moves[f.move].recovery { f.state = .Idle; f.frame = 0; f.move = -1 }
    case .Hitstun, .Blockstun:
        f.stun -= 1
        if f.stun <= 0 { f.state = .Idle; f.frame = 0; f.combo = 0 }
    }
}

// Does a's active hitbox touch b's hurtbox this frame?
@(private="file")
fight_hits :: proc "contextless" (a, b: ^Fighter, moves: []Fight_Move) -> bool {
    if a.state != .Active || a.connected { return false }
    if b.airborne && b.state == .Hitstun && b.juggle + max(moves[a.move].juggle, 1) > FIGHT_JUGGLE_LIMIT { return false }
    return fight_box_overlap(fight_box_world(a, moves[a.move].hitbox), fight_box_world(b, b.hurtbox))
}

@(private="file")
fight_apply :: proc "contextless" (att, def: ^Fighter, m: Fight_Move) -> (blocked: bool) {
    att.connected = true
    // a block needs the defender holding back and free to act (or already blocking)
    blocked = def.blocking && !def.airborne && (def.state == .Idle || def.state == .Blockstun)
    if blocked {
        def.health -= m.chip
        def.state = .Blockstun
        def.stun = m.blockstun + 1 // stun frames count after the hit frame
    } else {
        def.combo = def.state == .Hitstun ? def.combo + 1 : 1
        def.health -= m.damage
        def.state = .Hitstun
        def.stun = m.hitstun + 1
        def.move = -1
        if m.launch != {} {
            def.vel = {att.facing * m.launch.x, m.launch.y}
            def.airborne = true
        } else if def.airborne {
            def.vel = {att.facing * 0.015, max(def.vel.y, FIGHT_AIR_POP)}
        }
        if def.airborne { def.juggle += max(m.juggle, 1) }
    }
    def.frame = 0
    def.pos.x += att.facing * m.pushback
    return
}

Fight_Event :: struct { a_hit, b_hit, a_blocked, b_blocked: bool }

// One frame: advance both fighters, then resolve hits simultaneously (both
// hitboxes are checked before either hit is applied, so they trade).
fight_step :: proc "contextless" (a, b: ^Fighter, moves: []Fight_Move) -> (ev: Fight_Event) {
    fight_advance(a, moves)
    fight_advance(b, moves)
    a_lands := fight_hits(a, b, moves)
    b_lands := fight_hits(b, a, moves)
    ma, mb: Fight_Move
    if a_lands { ma = moves[a.move] }
    if b_lands { mb = moves[b.move] }
    if a_lands { ev.a_hit = true; ev.a_blocked = fight_apply(a, b, ma) }
    if b_lands { ev.b_hit = true; ev.b_blocked = fight_apply(b, a, mb) }
    return
}

// Frame advantage of a move that connects on its first active frame.
fight_advantage :: proc "contextless" (m: Fight_Move, blocked: bool) -> int {
    stun := blocked ? m.blockstun : m.hitstun
    return stun - (m.active - 1 + m.recovery)
}

// ---------------------------------------------------------------------------
// Input buffer and motion inputs. Directions are numpad notation relative to
// the fighter's facing (6 = forward, 2 = down, 3 = down-forward, 4 = back,
// 5 = neutral). A motion such as 236 (quarter circle forward) matches when
// its directions appear in order within `window` frames, with any other
// directions in between; a button press is buffered for `buffer` frames.
// ---------------------------------------------------------------------------

FIGHT_INPUT_HISTORY :: 64

Fight_Input :: struct {
    dir:     [FIGHT_INPUT_HISTORY]u8,  // numpad direction per frame (ring)
    pressed: [FIGHT_INPUT_HISTORY]u32, // buttons newly pressed that frame
    held:    u32,
    head:    int, // next write
    count:   int,
}

// Numpad direction from a stick (x right, y up) and facing (+1 / -1).
fight_numpad :: proc "contextless" (x, y: f32, facing: f32, dead: f32 = 0.5) -> u8 {
    fx := x * (facing >= 0 ? 1 : -1)
    col := fx > dead ? 2 : (fx < -dead ? 0 : 1)
    row := y > dead ? 2 : (y < -dead ? 0 : 1)
    return u8(1 + row * 3 + col)
}

fight_input_push :: proc "contextless" (in_: ^Fight_Input, dir: u8, buttons: u32) {
    in_.dir[in_.head] = dir
    in_.pressed[in_.head] = buttons & ~in_.held
    in_.held = buttons
    in_.head = (in_.head + 1) % FIGHT_INPUT_HISTORY
    in_.count = min(in_.count + 1, FIGHT_INPUT_HISTORY)
}

// k frames ago (0 = this frame).
@(private="file")
fight_input_at :: proc "contextless" (in_: ^Fight_Input, k: int) -> (dir: u8, pressed: u32) {
    i := (in_.head - 1 - k + 2 * FIGHT_INPUT_HISTORY) % FIGHT_INPUT_HISTORY
    return in_.dir[i], in_.pressed[i]
}

// True when `button` was pressed within the last `buffer` frames and the
// motion (e.g. "236") was completed in order within `window` frames before
// (or on) that press.
fight_input_motion :: proc "contextless" (in_: ^Fight_Input, motion: string, button: u32, window: int = 12, buffer: int = 4) -> bool {
    for k in 0 ..< min(buffer, in_.count) {
        _, pr := fight_input_at(in_, k)
        if pr & button == 0 { continue }
        if len(motion) == 0 { return true }
        // walk back from the press, matching the motion from its last direction
        need := len(motion) - 1
        for j in k ..< min(k + window, in_.count) {
            d, _ := fight_input_at(in_, j)
            if d == motion[need] - '0' {
                if need == 0 { return true }
                need -= 1
            }
        }
    }
    return false
}

// Clears the buffer once a move has consumed it (so one input is one move).
fight_input_consume :: proc "contextless" (in_: ^Fight_Input) {
    for &p in in_.pressed { p = 0 }
}

// ---------------------------------------------------------------------------
// Air
// ---------------------------------------------------------------------------

FIGHT_JUGGLE_LIMIT :: 4
FIGHT_AIR_POP :: f32(0.07) // upward speed a plain hit gives an airborne defender

Fight_Air :: struct {
    gravity:   f32, // metres per frame per frame
    jump_vy:   f32,
    jump_vx:   f32, // forward / back jump speed
    knockdown: int, // frames down after landing out of hitstun
}

FIGHT_AIR_DEFAULT :: Fight_Air{gravity = 0.008, jump_vy = 0.16, jump_vx = 0.04, knockdown = 24}

// Jump from the ground when free to act: dir -1 back, 0 up, +1 forward.
fight_jump :: proc "contextless" (f: ^Fighter, dir: f32, p: Fight_Air) -> bool {
    if f.airborne || f.state != .Idle { return false }
    f.vel = {dir * f.facing * p.jump_vx, p.jump_vy}
    f.airborne = true
    return true
}

// Integrate the arc; returns true on the frame the fighter lands. Call after
// fight_step each frame.
fight_air_step :: proc "contextless" (f: ^Fighter, p: Fight_Air) -> (landed: bool) {
    if !f.airborne { if f.state != .Hitstun { f.juggle = 0 }; return false }
    if f.state == .Hitstun && f.stun < 2 { f.stun = 2 } // no recovering in mid-air
    f.pos += f.vel
    f.vel.y -= p.gravity
    if f.pos.y <= 0 {
        f.pos.y = 0
        f.vel = {}
        f.airborne = false
        if f.state == .Hitstun { f.stun = max(f.stun, p.knockdown) }
        f.juggle = 0
        return true
    }
    return false
}
