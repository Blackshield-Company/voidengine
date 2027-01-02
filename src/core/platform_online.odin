package voidengine

// ============================================================================
// Platform online backends (genre Phase 7, docs/ONLINE.md): one interface a
// game codes against for identity, lobbies, matchmaking, achievements and
// leaderboards, so a store build can swap the backend without touching the
// game.
//
//   online_backend_local(...)  works today: the engine's own lobby server
//                              (net_lobby.odin) over the UDP transport, with
//                              achievements and scores kept in memory (and in
//                              a file when given one).
//   online_backend_steam()     STUBS. Every call returns .Unavailable. No
//   online_backend_eos()       SDK is downloaded, linked or called, and no
//                              account, app id or key exists in this repo.
//                              docs/ONLINE.md lists which SDK call each entry
//                              maps to, for whoever wires a real one in a
//                              game repo that ships on that store.
//
//   b := online_backend_local(&host, lobby_ep, "Ada", 1200)
//   online_init(&b); online_find_match(&b, "duel", 2)
//   for e in online_update(&b, now_ms) { if e.kind == .Match_Started { ... online_match(&b) ... } }
// ============================================================================

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"

Online_Result :: enum u8 { Ok, Pending, Unavailable, Failed, Not_Signed_In }

Online_Event_Kind :: enum u8 { Signed_In, Lobby_List, Lobby_Updated, Lobby_Closed, Matched, Match_Started, Error, Disconnected }

Online_Event :: struct {
    kind: Online_Event_Kind,
    code: int,
}

Online_User :: struct {
    id:   u64,
    name: string,
}

Online_Backend :: struct {
    name:   string,
    data:   rawptr,
    init:          proc(b: ^Online_Backend) -> Online_Result,
    shutdown:      proc(b: ^Online_Backend),
    update:        proc(b: ^Online_Backend, now_ms: i64) -> []Online_Event,
    user:          proc(b: ^Online_Backend) -> Online_User,
    list_lobbies:  proc(b: ^Online_Backend) -> Online_Result,
    create_lobby:  proc(b: ^Online_Backend, name, mode: string, max: int, public: bool) -> Online_Result,
    join_lobby:    proc(b: ^Online_Backend, id: u64) -> Online_Result,
    leave_lobby:   proc(b: ^Online_Backend) -> Online_Result,
    set_ready:     proc(b: ^Online_Backend, ready: bool) -> Online_Result,
    start_match:   proc(b: ^Online_Backend) -> Online_Result,
    find_match:    proc(b: ^Online_Backend, mode: string, size: int) -> Online_Result,
    cancel_match:  proc(b: ^Online_Backend) -> Online_Result,
    unlock_achievement: proc(b: ^Online_Backend, id: string) -> Online_Result,
    submit_score:  proc(b: ^Online_Backend, board: string, score: i64) -> Online_Result,
}

online_init :: proc(b: ^Online_Backend) -> Online_Result { return b.init(b) }
online_shutdown :: proc(b: ^Online_Backend) { if b.shutdown != nil { b.shutdown(b) } }
online_update :: proc(b: ^Online_Backend, now_ms: i64) -> []Online_Event { return b.update(b, now_ms) }
online_user :: proc(b: ^Online_Backend) -> Online_User { return b.user(b) }
online_list_lobbies :: proc(b: ^Online_Backend) -> Online_Result { return b.list_lobbies(b) }
online_create_lobby :: proc(b: ^Online_Backend, name, mode: string, max: int, public := true) -> Online_Result { return b.create_lobby(b, name, mode, max, public) }
online_join_lobby :: proc(b: ^Online_Backend, id: u64) -> Online_Result { return b.join_lobby(b, id) }
online_leave_lobby :: proc(b: ^Online_Backend) -> Online_Result { return b.leave_lobby(b) }
online_set_ready :: proc(b: ^Online_Backend, ready: bool) -> Online_Result { return b.set_ready(b, ready) }
online_start_match :: proc(b: ^Online_Backend) -> Online_Result { return b.start_match(b) }
online_find_match :: proc(b: ^Online_Backend, mode: string, size: int) -> Online_Result { return b.find_match(b, mode, size) }
online_cancel_match :: proc(b: ^Online_Backend) -> Online_Result { return b.cancel_match(b) }
online_unlock_achievement :: proc(b: ^Online_Backend, id: string) -> Online_Result { return b.unlock_achievement(b, id) }
online_submit_score :: proc(b: ^Online_Backend, board: string, score: i64) -> Online_Result { return b.submit_score(b, board, score) }

// ---------------------------------------------------------------------------
// Local backend: the engine lobby
// ---------------------------------------------------------------------------

Online_Local :: struct {
    lobby:        Lobby_Client,
    host:         ^Net_Udp_Host,
    to:           net.Endpoint,
    name:         string,
    rating:       int,
    events:       [dynamic]Online_Event,
    achievements: map[string]bool,
    scores:       map[string]i64, // best per board
    save_path:    string, // "" = memory only
}

online_backend_local :: proc(host: ^Net_Udp_Host, lobby: net.Endpoint, name: string, rating := 1000, save_path := "") -> Online_Backend {
    d := new(Online_Local)
    d.host, d.to, d.name, d.rating, d.save_path = host, lobby, name, rating, save_path
    return {
        name = "local", data = d,
        init = local_init, shutdown = local_shutdown, update = local_update, user = local_user,
        list_lobbies = proc(b: ^Online_Backend) -> Online_Result { return ok(lobby_client_list(&L(b).lobby)) },
        create_lobby = proc(b: ^Online_Backend, name, mode: string, max: int, public: bool) -> Online_Result { return ok(lobby_client_create(&L(b).lobby, name, mode, max, public)) },
        join_lobby = proc(b: ^Online_Backend, id: u64) -> Online_Result { return ok(lobby_client_join(&L(b).lobby, u32(id))) },
        leave_lobby = proc(b: ^Online_Backend) -> Online_Result { return ok(lobby_client_leave(&L(b).lobby)) },
        set_ready = proc(b: ^Online_Backend, ready: bool) -> Online_Result { return ok(lobby_client_ready(&L(b).lobby, ready)) },
        start_match = proc(b: ^Online_Backend) -> Online_Result { return ok(lobby_client_start(&L(b).lobby)) },
        find_match = proc(b: ^Online_Backend, mode: string, size: int) -> Online_Result { return ok(lobby_client_queue(&L(b).lobby, mode, size)) },
        cancel_match = proc(b: ^Online_Backend) -> Online_Result { return ok(lobby_client_cancel(&L(b).lobby)) },
        unlock_achievement = local_unlock, submit_score = local_score,
    }
}

@(private="file")
L :: proc(b: ^Online_Backend) -> ^Online_Local { return (^Online_Local)(b.data) }
@(private="file")
ok :: proc(sent: bool) -> Online_Result { return sent ? .Pending : .Not_Signed_In }

// The lobby client behind the local backend (lobby state, start credentials).
online_local_lobby :: proc(b: ^Online_Backend) -> ^Lobby_Client { return b.name == "local" ? &L(b).lobby : nil }

// The match credentials once Match_Started arrived (local backend).
online_match :: proc(b: ^Online_Backend) -> (Lobby_Start, bool) {
    if b.name != "local" { return {}, false }
    d := L(b)
    return d.lobby.start, d.lobby.started
}

@(private="file")
local_init :: proc(b: ^Online_Backend) -> Online_Result {
    d := L(b)
    if !lobby_client_open(&d.lobby, d.host, d.to, d.name, d.rating) { return .Failed }
    if d.save_path != "" {
        if data, rerr := os.read_entire_file(d.save_path, context.temp_allocator); rerr == nil {
            for line in strings.split_lines(string(data), context.temp_allocator) {
                f := strings.fields(line, context.temp_allocator)
                if len(f) == 2 && f[0] == "achievement" { d.achievements[strings.clone(f[1])] = true }
                if len(f) == 3 && f[0] == "score" {
                    v: i64
                    for ch in f[2] { if ch >= '0' && ch <= '9' { v = v * 10 + i64(ch - '0') } }
                    if len(f[2]) > 0 && f[2][0] == '-' { v = -v }
                    d.scores[strings.clone(f[1])] = v
                }
            }
        }
    }
    return .Pending
}

@(private="file")
local_save :: proc(d: ^Online_Local) {
    if d.save_path == "" { return }
    sb := strings.builder_make(context.temp_allocator)
    for k in d.achievements { fmt.sbprintf(&sb, "achievement %s\n", k) }
    for k, v in d.scores { fmt.sbprintf(&sb, "score %s %d\n", k, v) }
    _ = os.write_entire_file(d.save_path, transmute([]u8)strings.to_string(sb))
}

@(private="file")
local_shutdown :: proc(b: ^Online_Backend) {
    d := L(b)
    lobby_client_close(&d.lobby)
    for k in d.achievements { delete(k) }
    delete(d.achievements)
    for k in d.scores { delete(k) }
    delete(d.scores)
    delete(d.events)
    free(d)
    b.data = nil
}

@(private="file")
local_update :: proc(b: ^Online_Backend, now_ms: i64) -> []Online_Event {
    d := L(b)
    clear(&d.events)
    for e in lobby_client_update(&d.lobby, now_ms) {
        switch e.kind {
        case .Welcome: append(&d.events, Online_Event{kind = .Signed_In})
        case .Lobbies: append(&d.events, Online_Event{kind = .Lobby_List})
        case .State: append(&d.events, Online_Event{kind = .Lobby_Updated})
        case .Closed: append(&d.events, Online_Event{kind = .Lobby_Closed})
        case .Matched: append(&d.events, Online_Event{kind = .Matched, code = int(e.waited_ms)})
        case .Started: append(&d.events, Online_Event{kind = .Match_Started})
        case .Error: append(&d.events, Online_Event{kind = .Error, code = int(e.err)})
        case .Lost: append(&d.events, Online_Event{kind = .Disconnected})
        case .Punch, .Pong:
        }
    }
    return d.events[:]
}

@(private="file")
local_user :: proc(b: ^Online_Backend) -> Online_User {
    d := L(b)
    return {id = u64(d.lobby.id), name = d.name}
}

@(private="file")
local_unlock :: proc(b: ^Online_Backend, id: string) -> Online_Result {
    d := L(b)
    if !d.achievements[id] { d.achievements[strings.clone(id)] = true; local_save(d) }
    return .Ok
}

@(private="file")
local_score :: proc(b: ^Online_Backend, board: string, score: i64) -> Online_Result {
    d := L(b)
    if old, has := d.scores[board]; !has || score > old {
        if has { d.scores[board] = score } else { d.scores[strings.clone(board)] = score }
        local_save(d)
    }
    return .Ok
}

online_local_achieved :: proc(b: ^Online_Backend, id: string) -> bool { return b.name == "local" && L(b).achievements[id] }
online_local_best :: proc(b: ^Online_Backend, board: string) -> (i64, bool) {
    if b.name != "local" { return 0, false }
    v, has := L(b).scores[board]
    return v, has
}

// ---------------------------------------------------------------------------
// Store backends: stubs (see the header and docs/ONLINE.md)
// ---------------------------------------------------------------------------

@(private="file")
stub_backend :: proc(name: string) -> Online_Backend {
    return {
        name = name,
        init = proc(b: ^Online_Backend) -> Online_Result { return .Unavailable },
        shutdown = proc(b: ^Online_Backend) {},
        update = proc(b: ^Online_Backend, now_ms: i64) -> []Online_Event { return nil },
        user = proc(b: ^Online_Backend) -> Online_User { return {} },
        list_lobbies = proc(b: ^Online_Backend) -> Online_Result { return .Unavailable },
        create_lobby = proc(b: ^Online_Backend, name, mode: string, max: int, public: bool) -> Online_Result { return .Unavailable },
        join_lobby = proc(b: ^Online_Backend, id: u64) -> Online_Result { return .Unavailable },
        leave_lobby = proc(b: ^Online_Backend) -> Online_Result { return .Unavailable },
        set_ready = proc(b: ^Online_Backend, ready: bool) -> Online_Result { return .Unavailable },
        start_match = proc(b: ^Online_Backend) -> Online_Result { return .Unavailable },
        find_match = proc(b: ^Online_Backend, mode: string, size: int) -> Online_Result { return .Unavailable },
        cancel_match = proc(b: ^Online_Backend) -> Online_Result { return .Unavailable },
        unlock_achievement = proc(b: ^Online_Backend, id: string) -> Online_Result { return .Unavailable },
        submit_score = proc(b: ^Online_Backend, board: string, score: i64) -> Online_Result { return .Unavailable },
    }
}

// Steam: a stub (no SDK in the engine). See docs/ONLINE.md for the mapping.
online_backend_steam :: proc() -> Online_Backend { return stub_backend("steam") }

// Epic Online Services: a stub (no SDK in the engine). See docs/ONLINE.md.
online_backend_eos :: proc() -> Online_Backend { return stub_backend("eos") }
