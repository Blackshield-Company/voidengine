package voidengine

// ============================================================================
// Playtest run: the recorder wired round a game's fixed step, and the replay
// of what it recorded. A checkpoint is a snapshot from the start of the window
// plus the input of every tick since, so restoring it re-runs exactly what
// happened up to the pause (docs/AI-PLAYTEST-PARTNER.md).
//
//   sim := Playtest_Sim{user = g, save = my_save, load = my_load, step = my_step, trace = my_trace}
//   playtest_run_init(&run, sim, seconds = 10)
//   each tick:   playtest_run_tick(&run, frame)                 // records, then calls step
//   on a note:   clip, ok := playtest_run_checkpoint(&run, "the door never opened", point)
//   any time:    rep := playtest_replay(&clip, sim)             // rep.ok: every tick's hash and event matched
//                rep := playtest_run_restore(&run, &clip)       // the same in the running game, which plays on from there
//
// Playtest_Sim is the rollback.odin contract (save, load and step over
// sim_replay.odin input frames) with two additions: commands, for anything
// that changes the simulation besides the frame (an item dragged in the bag, a
// dialogue choice, a second local player's frame), and trace. The simulation
// reads only its state, the frame and the commands. What step must reproduce,
// save must capture: ser_write_state and the *_write procs. Events for the
// trace come from the trace callback only: one added from outside has no
// counterpart in a replay and shows up as a difference.
//
// A change that is neither a command nor a cut is a mistake in the game. The run
// notices it when it takes the next snapshot (cuts goes up, the history before
// it is dropped), not at once: a checkpoint between the two still spans the
// change, and its replay reports where the states part.
// ============================================================================

Playtest_Input :: struct {
    frame:    Input_Frame,
    commands: []u8, // walk it with lockstep_next_command (each command as playtest_run_command got it)
}

Playtest_Sim :: struct {
    user:  rawptr,
    save:  proc(user: rawptr, out: ^[dynamic]u8), // append the full state (as Rollback_Callbacks.save)
    load:  proc(user: rawptr, state: []u8) -> bool,
    step:  proc(user: rawptr, input: Playtest_Input), // one tick
    trace: proc(user: rawptr, r: ^Playtest_Recorder), // optional, after each step: set r.view, then playtest_trace*; reads the state, never changes it
}

Playtest_Run :: struct {
    rec:       Playtest_Recorder,
    sim:       Playtest_Sim,
    tick:      u64, // ticks run; only ever grows (a loaded save does not turn it back)
    min_ticks: int, // a checkpoint reaches at least this far back when it can
    pending:   [dynamic]u8, // commands for the next tick
    hash_ticks: bool, // hash the state after every tick (one save per tick); else only on the tick before each snapshot
    last_hash: u64,   // after the last tick that was hashed
    cuts:      int,   // times the history was dropped because the state had changed outside step (seen at snapshots)
    scratch:   [dynamic]u8,
    running:   [dynamic]u8, // the commands step is reading now
}

// hash_ticks lets a replay name the tick that differed. Turn it off when one
// save per tick is too much: the state is then hashed once per snapshot
// interval, a replay compares it there, and the ticks after the last such one
// are checked by the trace alone.
playtest_run_init :: proc(p: ^Playtest_Run, sim: Playtest_Sim, seconds: f64 = 10, hz := 60, snapshot_every := 60, hash_ticks := true) {
    p^ = {}
    p.sim = sim
    p.min_ticks = max(int(seconds * f64(hz) + 0.5), 1)
    p.hash_ticks = hash_ticks
    // one more snapshot interval than asked, so a snapshot at or before the window start still has all its inputs
    playtest_init(&p.rec, p.min_ticks + max(snapshot_every, 1), snapshot_every)
}

playtest_run_destroy :: proc(p: ^Playtest_Run) {
    playtest_destroy(&p.rec)
    delete(p.pending)
    delete(p.running)
    delete(p.scratch)
    p^ = {}
}

// Queue a command (the game's own encoding) for the next tick's step. Called
// from inside step it is for the tick after.
playtest_run_command :: proc(p: ^Playtest_Run, cmd: []u8) {
    w := Ser_Writer{buf = p.pending}
    ser_write_bytes(&w, cmd)
    p.pending = w.buf
}

// The state jumped (a save was loaded, a new round): recording starts afresh.
playtest_run_cut :: proc(p: ^Playtest_Run) {
    playtest_forget(&p.rec)
    clear(&p.pending)
}

@(private = "file")
run_save :: proc(sim: ^Playtest_Sim, buf: ^[dynamic]u8) -> u64 {
    clear(buf)
    sim.save(sim.user, buf)
    return ser_hash(buf[:])
}

// Record and run one tick.
playtest_run_tick :: proc(p: ^Playtest_Run, f: Input_Frame) {
    r := &p.rec
    if playtest_snapshot_due(r, p.tick) {
        h := run_save(&p.sim, &p.scratch)
        // a state that is not the one the last tick left, and no command to
        // account for it: a replay across this point could not match
        if len(r.snapshots) > 0 && len(p.pending) == 0 && h != p.last_hash { p.cuts += 1; playtest_forget(r) }
        playtest_snapshot(r, p.tick, p.scratch[:])
    }
    playtest_input(r, p.tick, f)
    // step may queue commands of its own: they go into the other buffer
    p.running, p.pending = p.pending, p.running
    clear(&p.pending)
    playtest_commands(r, p.tick, p.running[:])
    p.sim.step(p.sim.user, {f, p.running[:]})
    if p.sim.trace != nil { p.sim.trace(p.sim.user, r) }
    if p.hash_ticks || playtest_snapshot_due(r, p.tick + 1) {
        p.last_hash = run_save(&p.sim, &p.scratch)
        playtest_hash(r, p.tick, p.last_hash)
    }
    p.tick += 1
}

// The moment after the last tick as a clip that stands on its own (destroy it
// with playtest_clip_destroy). ok = false before the first tick. Changes made
// since that tick are not in it. Without hash_ticks its end_hash is 0 (not
// known) unless the last tick happened to be hashed.
playtest_run_checkpoint :: proc(p: ^Playtest_Run, note: string, point: [3]f32 = {}) -> (clip: Playtest_Clip, ok: bool) {
    if p.tick == 0 || len(p.rec.snapshots) == 0 { return }
    // never from the state as it is now: that may have changed since the tick
    slot := int((p.tick - 1) % u64(p.rec.window))
    h := p.rec.hashed[slot] ? p.rec.hashes[slot] : 0
    return playtest_annotate(&p.rec, p.tick, h, note, point, p.min_ticks)
}

// ---------------------------------------------------------------------------
// Replay
// ---------------------------------------------------------------------------

Playtest_Report :: struct {
    ok:            bool, // loaded, ran to the end, and nothing differed
    loaded:        bool, // the snapshot loaded and saves back to the same bytes
    ticks:         int,  // ticks replayed
    diverged_tick: i64,  // first hashed tick whose state differed afterwards (a clip with no inputs: its start), -1 none
    event_diff:    int,  // first trace event that differed (index into both traces), -1 none
    hashed:        int,  // states compared; 0: ok rests on the trace alone
}

// A replay one tick at a time, so a game can draw it as it runs. rec.events is
// the replay's own trace. begin, step until it returns false, report, destroy.
Playtest_Player :: struct {
    clip:   ^Playtest_Clip,
    sim:    Playtest_Sim,
    at:     int, // next input
    rec:    Playtest_Recorder,
    report: Playtest_Report,
    scratch: [dynamic]u8,
}

playtest_player_begin :: proc(pl: ^Playtest_Player, clip: ^Playtest_Clip, sim: Playtest_Sim) -> bool {
    pl^ = {clip = clip, sim = sim, report = {diverged_tick = -1, event_diff = -1}}
    playtest_init(&pl.rec, len(clip.inputs) + 1, max(int))
    if !sim.load(sim.user, clip.snapshot) { return false }
    // what load leaves must be what save wrote, or the replay starts from another state
    h := run_save(&pl.sim, &pl.scratch)
    pl.report.loaded = h == ser_hash(clip.snapshot)
    if len(clip.inputs) == 0 && clip.end_hash != 0 { // no step will compare the end
        pl.report.hashed = 1
        if h != clip.end_hash { pl.report.diverged_tick = i64(clip.start_tick) }
    }
    return pl.report.loaded
}

// Runs the next tick; false when the clip has no more.
playtest_player_step :: proc(pl: ^Playtest_Player) -> bool {
    c := pl.clip
    if pl.at >= len(c.inputs) { return false }
    tick := c.start_tick + u64(pl.at)
    cmds := pl.at < len(c.commands) ? c.commands[pl.at] : nil
    playtest_input(&pl.rec, tick, c.inputs[pl.at])
    pl.sim.step(pl.sim.user, {c.inputs[pl.at], cmds})
    if pl.sim.trace != nil { pl.sim.trace(pl.sim.user, &pl.rec) }
    after := pl.at < len(c.hashes) ? c.hashes[pl.at] : 0 // 0: not hashed
    end := pl.at == len(c.inputs) - 1 ? c.end_hash : 0
    if pl.report.diverged_tick < 0 && (after != 0 || end != 0) {
        h := run_save(&pl.sim, &pl.scratch)
        if after != 0 && h != after || end != 0 && h != end { pl.report.diverged_tick = i64(tick) }
        pl.report.hashed += 1
    }
    pl.at += 1
    pl.report.ticks = pl.at
    return true
}

playtest_player_report :: proc(pl: ^Playtest_Player) -> Playtest_Report {
    rep := pl.report
    if pl.sim.trace != nil { rep.event_diff = playtest_trace_diff(pl.clip.events[:], pl.rec.events[:]) }
    rep.ok = rep.loaded && pl.at == len(pl.clip.inputs) && rep.diverged_tick < 0 && rep.event_diff < 0
    return rep
}

playtest_player_destroy :: proc(pl: ^Playtest_Player) {
    playtest_destroy(&pl.rec)
    delete(pl.scratch)
    pl^ = {}
}

// The whole clip at once. The sim is left at the moment the clip ends, or, when
// the report says it was not loaded, as sim.load left it: for a running game
// use playtest_run_restore.
playtest_replay :: proc(clip: ^Playtest_Clip, sim: Playtest_Sim) -> Playtest_Report {
    pl: Playtest_Player
    defer playtest_player_destroy(&pl)
    if playtest_player_begin(&pl, clip, sim) { for playtest_player_step(&pl) {} }
    return playtest_player_report(&pl)
}

// Put the running game at the checkpoint by re-running it; play and recording
// go on from there. A clip whose snapshot does not load (rep.loaded = false)
// changes nothing: the game keeps its state and its history. One that loads but
// replays differently (after an edit) does leave the game where the replay ended.
playtest_run_restore :: proc(p: ^Playtest_Run, clip: ^Playtest_Clip) -> Playtest_Report {
    now: [dynamic]u8
    defer delete(now)
    h := run_save(&p.sim, &now)
    pl: Playtest_Player
    defer playtest_player_destroy(&pl)
    if !playtest_player_begin(&pl, clip, p.sim) {
        // load may have stopped half way: put back what it changed
        if run_save(&p.sim, &p.scratch) != h && !p.sim.load(p.sim.user, now[:]) { playtest_run_cut(p) }
        return playtest_player_report(&pl)
    }
    playtest_run_cut(p)
    // a step can queue commands: the clip has those for its own ticks, only the last tick's are still to come
    for pl.at < len(clip.inputs) {
        clear(&p.pending)
        playtest_player_step(&pl)
    }
    return playtest_player_report(&pl)
}

// The first index at which two traces differ, -1 when they are the same. After
// an edit this is where the replay started to go another way. Places and gains
// are compared bit for bit, so a NaN equals itself.
playtest_trace_diff :: proc(a, b: []Playtest_Event) -> int {
    for i in 0 ..< min(len(a), len(b)) {
        x, y := a[i], b[i]
        if transmute([3]u32)x.pos != transmute([3]u32)y.pos || transmute(u32)x.gain != transmute(u32)y.gain { return i }
        x.pos, x.gain, y.pos, y.gain = {}, 0, {}, 0
        if x != y { return i }
    }
    return len(a) == len(b) ? -1 : min(len(a), len(b))
}
