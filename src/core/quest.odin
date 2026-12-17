package voidengine

// ============================================================================
// quest: a quest log / journal for any genre. Quests have an id, a title, a
// description and objectives with counters ("Clear the slimes 2 / 4");
// objectives can be optional and can listen for a named event, so gameplay
// advances them with one call (quest_notify(&log, "kill:slime")) instead of
// knowing which quest cares. A quest is Hidden until started, then Active,
// then Complete (every required objective done) or Failed. One quest is
// tracked (the HUD tracker shows it); when it ends the next active one is.
// Events (started, progress, objective done, completed, failed) are queued
// for the game's notices and sounds. Save / load writes states and counters
// by id, so a save survives quests added or reordered later.
//
// Strings (ids, titles, texts) are borrowed: give it literals or strings
// that live as long as the log.
//
//   q := ve.quest_add(&log, "cellar", "The cellar key", "The warden wants the slimes gone.")
//   ve.quest_objective(&log, q, "slimes", "Clear the slimes", need = 4, event = "kill:slime")
//   ve.quest_start(&log, "cellar")
//   ve.quest_notify(&log, "kill:slime")           // every listening objective +1
//   ve.quest_progress(&log, "cellar", "door")     // one objective by id
// ============================================================================

QUEST_MAX_OBJECTIVES :: 8
QUEST_MAX_EVENTS :: 32

Quest_State :: enum u8 { Hidden, Active, Complete, Failed }

Quest_Objective :: struct {
    id:       string,
    text:     string,
    event:    string, // quest_notify name that advances it ("" none)
    count:    i32,
    need:     i32,
    optional: bool,
}

Quest :: struct {
    id:          string,
    title:       string,
    description: string,
    state:       Quest_State,
    objectives:  [QUEST_MAX_OBJECTIVES]Quest_Objective,
    nobj:        int,
    started:     int, // order of starting (the journal lists newest first)
}

Quest_Event_Kind :: enum u8 { Started, Progress, Objective_Done, Completed, Failed, Tracked }

Quest_Event :: struct {
    kind:      Quest_Event_Kind,
    quest:     int,
    objective: int, // -1 for quest-level events
}

Quest_Log :: struct {
    quests:   [dynamic]Quest,
    tracked:  int, // -1 none
    starts:   int,
    events:   [QUEST_MAX_EVENTS]Quest_Event,
    nevents:  int,
}

quest_log_make :: proc(allocator := context.allocator) -> Quest_Log {
    return {quests = make([dynamic]Quest, allocator), tracked = -1}
}

quest_log_destroy :: proc(log: ^Quest_Log) { delete(log.quests); log^ = {} }

@(private = "file")
quest_event :: proc "contextless" (log: ^Quest_Log, e: Quest_Event) {
    if log.nevents >= QUEST_MAX_EVENTS { return }
    log.events[log.nevents] = e
    log.nevents += 1
}

quest_events :: proc "contextless" (log: ^Quest_Log) -> []Quest_Event { return log.events[:log.nevents] }
quest_events_clear :: proc "contextless" (log: ^Quest_Log) { log.nevents = 0 }

// Defines a quest (Hidden until quest_start); returns its index.
quest_add :: proc(log: ^Quest_Log, id, title, description: string) -> int {
    append(&log.quests, Quest{id = id, title = title, description = description})
    return len(log.quests) - 1
}

// Adds an objective to quest q; need is the count to reach (1: done once).
quest_objective :: proc(log: ^Quest_Log, q: int, id, text: string, need := 1, event := "", optional := false) -> int {
    if q < 0 || q >= len(log.quests) { return -1 }
    qq := &log.quests[q]
    if qq.nobj >= QUEST_MAX_OBJECTIVES { return -1 }
    qq.objectives[qq.nobj] = {id = id, text = text, event = event, need = i32(max(need, 1)), optional = optional}
    qq.nobj += 1
    return qq.nobj - 1
}

quest_find :: proc(log: ^Quest_Log, id: string) -> int {
    for q, i in log.quests { if q.id == id { return i } }
    return -1
}

quest_objective_find :: proc(log: ^Quest_Log, q: int, id: string) -> int {
    if q < 0 || q >= len(log.quests) { return -1 }
    for o, i in log.quests[q].objectives[:log.quests[q].nobj] { if o.id == id { return i } }
    return -1
}

quest_state :: proc(log: ^Quest_Log, id: string) -> Quest_State {
    q := quest_find(log, id)
    return q >= 0 ? log.quests[q].state : .Hidden
}

quest_objective_done :: proc "contextless" (o: Quest_Objective) -> bool { return o.count >= o.need }

// Starts a Hidden quest (tracked when nothing is). False if unknown or
// already started.
quest_start :: proc(log: ^Quest_Log, id: string) -> bool {
    q := quest_find(log, id)
    if q < 0 || log.quests[q].state != .Hidden { return false }
    log.quests[q].state = .Active
    log.quests[q].started = log.starts
    log.starts += 1
    quest_event(log, {kind = .Started, quest = q, objective = -1})
    if log.tracked < 0 { log.tracked = q; quest_event(log, {kind = .Tracked, quest = q, objective = -1}) }
    return true
}

@(private = "file")
quest_check_complete :: proc(log: ^Quest_Log, q: int) {
    qq := &log.quests[q]
    if qq.state != .Active { return }
    for o in qq.objectives[:qq.nobj] { if !o.optional && !quest_objective_done(o) { return } }
    qq.state = .Complete
    quest_event(log, {kind = .Completed, quest = q, objective = -1})
    quest_track_next(log, q)
}

// When the tracked quest ends, track the most recently started active one.
@(private = "file")
quest_track_next :: proc(log: ^Quest_Log, ended: int) {
    if log.tracked != ended { return }
    best, best_start := -1, -1
    for q, i in log.quests { if q.state == .Active && q.started > best_start { best, best_start = i, q.started } }
    log.tracked = best
    if best >= 0 { quest_event(log, {kind = .Tracked, quest = best, objective = -1}) }
}

@(private = "file")
quest_add_count :: proc(log: ^Quest_Log, q, o: int, amount: int) -> bool {
    obj := &log.quests[q].objectives[o]
    if quest_objective_done(obj^) || amount == 0 { return false }
    obj.count = clamp_i32(obj.count + i32(amount), 0, obj.need)
    quest_event(log, {kind = .Progress, quest = q, objective = o})
    if quest_objective_done(obj^) { quest_event(log, {kind = .Objective_Done, quest = q, objective = o}) }
    quest_check_complete(log, q)
    return true
}

@(private = "file")
clamp_i32 :: proc "contextless" (v, lo, hi: i32) -> i32 { return v < lo ? lo : (v > hi ? hi : v) }

// Advances one objective of an active quest by amount; true if it changed.
quest_progress :: proc(log: ^Quest_Log, quest_id, objective_id: string, amount := 1) -> bool {
    q := quest_find(log, quest_id)
    if q < 0 || log.quests[q].state != .Active { return false }
    o := quest_objective_find(log, q, objective_id)
    if o < 0 { return false }
    return quest_add_count(log, q, o, amount)
}

// Sets an objective's count (e.g. "carry 3 gel" follows the inventory).
quest_set_count :: proc(log: ^Quest_Log, quest_id, objective_id: string, count: int) -> bool {
    q := quest_find(log, quest_id)
    if q < 0 || log.quests[q].state != .Active { return false }
    o := quest_objective_find(log, q, objective_id)
    if o < 0 { return false }
    return quest_add_count(log, q, o, count - int(log.quests[q].objectives[o].count))
}

// Sends a gameplay event to every active quest: each objective listening
// for it advances by amount. Returns how many objectives moved.
quest_notify :: proc(log: ^Quest_Log, event: string, amount := 1) -> int {
    n := 0
    for &qq, q in log.quests {
        if qq.state != .Active { continue }
        for o in 0 ..< qq.nobj {
            if qq.objectives[o].event == event && quest_add_count(log, q, o, amount) { n += 1 }
            if qq.state != .Active { break }
        }
    }
    return n
}

quest_fail :: proc(log: ^Quest_Log, id: string) -> bool {
    q := quest_find(log, id)
    if q < 0 || log.quests[q].state != .Active { return false }
    log.quests[q].state = .Failed
    quest_event(log, {kind = .Failed, quest = q, objective = -1})
    quest_track_next(log, q)
    return true
}

// Tracks an active quest (the HUD tracker); false if it is not active.
quest_track :: proc(log: ^Quest_Log, id: string) -> bool {
    q := quest_find(log, id)
    if q < 0 || log.quests[q].state != .Active { return false }
    if log.tracked != q { log.tracked = q; quest_event(log, {kind = .Tracked, quest = q, objective = -1}) }
    return true
}

// Journal order: active (newest first), then complete, then failed.
quest_journal_order :: proc(log: ^Quest_Log, allocator := context.temp_allocator) -> []int {
    out := make([dynamic]int, 0, len(log.quests), allocator)
    for st in ([]Quest_State{.Active, .Complete, .Failed}) {
        first := len(out)
        for q, i in log.quests { if q.state == st { append(&out, i) } }
        part := out[first:]
        for a in 1 ..< len(part) { // newest first, stable
            k := part[a]
            j := a
            for j > 0 && log.quests[part[j - 1]].started < log.quests[k].started { part[j] = part[j - 1]; j -= 1 }
            part[j] = k
        }
    }
    return out[:]
}

quest_log_write :: proc(w: ^Ser_Writer, log: ^Quest_Log) {
    ser_write_u32(w, u32(len(log.quests)))
    for &q in log.quests {
        ser_write_string(w, q.id)
        ser_write_u8(w, u8(q.state))
        ser_write_i32(w, i32(q.started))
        ser_write_u8(w, u8(q.nobj))
        for o in q.objectives[:q.nobj] { ser_write_string(w, o.id); ser_write_i32(w, o.count) }
    }
    ser_write_string(w, log.tracked >= 0 ? log.quests[log.tracked].id : "")
    ser_write_i32(w, i32(log.starts))
}

// Reads states and counters onto a log that has the same quests defined
// (unknown ids are skipped). False on damaged data.
quest_log_read :: proc(r: ^Ser_Reader, log: ^Quest_Log) -> bool {
    n := int(ser_read_u32(r))
    if r.err || n > 4096 { return false }
    next := log^
    next.quests = make([dynamic]Quest, len(log.quests), context.temp_allocator)
    copy(next.quests[:], log.quests[:])
    for _ in 0 ..< n {
        id := ser_read_string(r)
        st := ser_read_u8(r)
        started := ser_read_i32(r)
        no := int(ser_read_u8(r))
        q := quest_find(&next, id)
        if q >= 0 && st < u8(len(Quest_State)) { next.quests[q].state = Quest_State(st); next.quests[q].started = int(started) }
        for _ in 0 ..< no {
            oid := ser_read_string(r)
            c := ser_read_i32(r)
            if q < 0 { continue }
            if o := quest_objective_find(&next, q, oid); o >= 0 { next.quests[q].objectives[o].count = clamp_i32(c, 0, next.quests[q].objectives[o].need) }
        }
        if r.err { return false }
    }
    tid := ser_read_string(r)
    next.tracked = len(tid) > 0 ? quest_find(&next, tid) : -1
    next.starts = int(ser_read_i32(r))
    next.nevents = 0
    if r.err { return false }
    copy(log.quests[:], next.quests[:])
    log.tracked, log.starts, log.nevents = next.tracked, next.starts, 0
    return true
}
