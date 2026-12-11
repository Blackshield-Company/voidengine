package voidengine

// ============================================================================
// Rollback session (G2 slice): GGPO-style prediction and resimulation for
// peer-to-peer games on a deterministic simulation (fighting, co-op action,
// small RTS). Transport-agnostic: the game sends what rollback_add_local_input
// returns and feeds what arrives into rollback_add_remote_input.
//
// Every tick the session saves the state (game callback), steps with the
// confirmed inputs it has and a prediction (the player's last confirmed
// input, repeated) for the rest. When a remote input arrives for a tick that
// was simulated with a different prediction, the next rollback_advance loads
// the state saved before that tick and resimulates up to the present.
// Local input is scheduled `delay` ticks ahead, which hides that much latency
// without any rollback.
//
// The simulation must follow the sim_replay.odin contract (state + inputs +
// seeded Rng only); save/load must capture all of it (serialize.odin).
// ============================================================================

RB_MAX_PLAYERS :: 4
RB_WINDOW :: 32 // ring size: RB_REACH ticks of history behind, RB_REACH of future inputs ahead
RB_REACH :: RB_WINDOW / 2 // the most a correction can reach back

Rollback_Callbacks :: struct {
    user: rawptr,
    save: proc(user: rawptr, out: ^[dynamic]u8), // append the full state to out
    load: proc(user: rawptr, state: []u8),
    step: proc(user: rawptr, inputs: []Input_Frame), // one tick, one frame per player
}

Rollback_Session :: struct {
    players, local, delay: int,
    cb:          Rollback_Callbacks,
    tick:        i64, // next tick to simulate
    input:       [RB_WINDOW][RB_MAX_PLAYERS]Input_Frame,
    input_tick:  [RB_WINDOW][RB_MAX_PLAYERS]i64, // which tick the slot holds (-1 none)
    used:        [RB_WINDOW][RB_MAX_PLAYERS]Input_Frame, // what the last simulation of that tick used
    last_conf:      [RB_MAX_PLAYERS]Input_Frame,
    last_conf_tick: [RB_MAX_PLAYERS]i64,
    state:       [RB_WINDOW][dynamic]u8, // state[t % W] = state before simulating t
    state_tick:  [RB_WINDOW]i64,
    rollback_to: i64, // earliest mispredicted tick, -1 = none
    // stats
    rollbacks:   int,
    resim_ticks: int,
    desync:      bool, // a correction older than the window arrived (cannot recover)
}

rollback_init :: proc(s: ^Rollback_Session, players, local, delay: int, cb: Rollback_Callbacks) {
    s^ = {}
    s.players = clamp_i(players, 1, RB_MAX_PLAYERS)
    s.local = local
    s.delay = clamp_i(delay, 0, RB_REACH - 1)
    s.cb = cb
    s.rollback_to = -1
    for i in 0 ..< RB_WINDOW {
        s.state_tick[i] = -1
        for p in 0 ..< RB_MAX_PLAYERS { s.input_tick[i][p] = -1 }
    }
    for p in 0 ..< RB_MAX_PLAYERS { s.last_conf_tick[p] = -1 }
}

@(private="file")
clamp_i :: proc "contextless" (v, lo, hi: int) -> int { return min(max(v, lo), hi) }

rollback_destroy :: proc(s: ^Rollback_Session) {
    for &b in s.state { delete(b); b = nil }
}

@(private="file")
rb_store :: proc(s: ^Rollback_Session, p: int, t: i64, f: Input_Frame) -> (changed_past: bool) {
    slot := int(t % RB_WINDOW)
    s.input[slot][p] = f
    s.input_tick[slot][p] = t
    if t > s.last_conf_tick[p] { s.last_conf_tick[p] = t; s.last_conf[p] = f }
    return t < s.tick && s.used[slot][p] != f
}

// Local input for the current frame; returns the tick it applies to (send
// (tick, frame) to the other peers).
rollback_add_local_input :: proc(s: ^Rollback_Session, f: Input_Frame) -> i64 {
    t := s.tick + i64(s.delay)
    rb_store(s, s.local, t, f)
    return t
}

// A peer's input for `tick` arrived. Returns false if it is too old to fix
// (outside the window): the session is desynchronised.
rollback_add_remote_input :: proc(s: ^Rollback_Session, player: int, tick: i64, f: Input_Frame) -> bool {
    if player < 0 || player >= s.players || player == s.local { return true }
    if tick < s.tick - RB_REACH { s.desync = true; return false }
    if tick >= s.tick + RB_REACH { return true } // too far ahead to hold yet: the sender repeats inputs
    if rb_store(s, player, tick, f) {
        if s.rollback_to < 0 || tick < s.rollback_to { s.rollback_to = tick }
    }
    return true
}

// Input for player p at tick t: confirmed if we have it, else predicted.
// Ticks before the input delay carry no input.
rollback_input :: proc "contextless" (s: ^Rollback_Session, p: int, t: i64) -> (f: Input_Frame, confirmed: bool) {
    if t < i64(s.delay) { return {}, true }
    slot := int(t % RB_WINDOW)
    if s.input_tick[slot][p] == t { return s.input[slot][p], true }
    if s.last_conf_tick[p] >= 0 { return s.last_conf[p], false }
    return {}, false
}

@(private="file")
rb_save :: proc(s: ^Rollback_Session, t: i64) {
    slot := int(t % RB_WINDOW)
    clear(&s.state[slot])
    s.cb.save(s.cb.user, &s.state[slot])
    s.state_tick[slot] = t
}

@(private="file")
rb_step :: proc(s: ^Rollback_Session, t: i64) {
    frames: [RB_MAX_PLAYERS]Input_Frame
    for p in 0 ..< s.players { frames[p], _ = rollback_input(s, p, t) }
    s.used[int(t % RB_WINDOW)] = frames
    s.cb.step(s.cb.user, frames[:s.players])
}

// Simulates one tick (after resimulating any corrected ticks first).
rollback_advance :: proc(s: ^Rollback_Session) {
    if s.rollback_to >= 0 {
        rt := s.rollback_to
        s.rollback_to = -1
        slot := int(rt % RB_WINDOW)
        if s.state_tick[slot] != rt { s.desync = true } else {
            s.cb.load(s.cb.user, s.state[slot][:])
            s.rollbacks += 1
            for t := rt; t < s.tick; t += 1 {
                if t > rt { rb_save(s, t) }
                rb_step(s, t)
                s.resim_ticks += 1
            }
        }
    }
    rb_save(s, s.tick)
    rb_step(s, s.tick)
    s.tick += 1
}

// Latest tick whose inputs (and every earlier tick's) are all confirmed: its
// state can no longer change. Ticks older than the window count as confirmed.
rollback_confirmed_tick :: proc "contextless" (s: ^Rollback_Session) -> i64 {
    t := max(s.tick - RB_REACH, 0)
    for t < s.tick {
        for p in 0 ..< s.players {
            if _, ok := rollback_input(s, p, t); !ok { return t - 1 }
        }
        t += 1
    }
    return s.tick - 1
}
