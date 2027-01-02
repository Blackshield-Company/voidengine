package voidengine_test

// Lockstep messages with numbers no honest host or peer sends: turns from the
// far future, negative ones, log chunks that claim more than they hold. They
// are refused, cost no memory and do not disturb the game.

import "core:testing"
import engine "../src/core"

@(private="file")
message :: proc(kind: engine.Lockstep_Msg, turn: u64, rest: ..u8) -> []u8 {
    w := engine.Ser_Writer{buf = make([dynamic]u8, context.temp_allocator)}
    engine.ser_write_u8(&w, u8(kind))
    if kind == .Cmd || kind == .Hash { engine.ser_write_u8(&w, 0) } // the sender
    engine.ser_write_uvar(&w, turn)
    for b in rest { engine.ser_write_u8(&w, b) }
    return w.buf[:]
}

@(private="file")
FAR := [?]u64{1 << 24, 1 << 40, 1 << 62, 1 << 63, max(u64), max(u64) - 5}

@(test)
test_lockstep_peer_refuses_far_turns :: proc(t: ^testing.T) {
    p: engine.Lockstep_Peer
    engine.lockstep_peer_init(&p, 2, 0, 3, 6, {})
    defer engine.lockstep_peer_destroy(&p)
    for turn in FAR {
        testing.expectf(t, !engine.lockstep_peer_receive(&p, message(.Turn, turn, 2, 1, 7, 0)), "turn %d", turn)
        testing.expectf(t, !engine.lockstep_peer_receive(&p, message(.Log, turn, 1, 2, 1, 7, 0)), "log from %d", turn)
        testing.expect_value(t, len(p.turns), 0)
        if testing.failed(t) { return }
    }
    // a chunk that claims a negative or an absurd number of turns
    testing.expect(t, !engine.lockstep_peer_receive(&p, message(.Log, 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 1)))
    testing.expect(t, !engine.lockstep_peer_receive(&p, message(.Log, 0, 0xff, 0xff, 0x7f)))
    // a report about a player that is not in the game
    testing.expect(t, !engine.lockstep_peer_receive(&p, message(.Desync, 1, 200, 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0)))
    testing.expect(t, !p.desync.found)
    // the game goes on
    testing.expect(t, engine.lockstep_peer_receive(&p, message(.Turn, 0, 2, 1, 7, 0)))
    testing.expect(t, engine.lockstep_peer_receive(&p, message(.Log, 1, 2, 2, 0, 0, 2, 0, 0)))
    testing.expect_value(t, len(p.turns), 3)
    testing.expect(t, engine.lockstep_peer_ready(&p))
}

@(test)
test_lockstep_host_refuses_far_turns :: proc(t: ^testing.T) {
    h: engine.Lockstep_Host
    engine.lockstep_host_init(&h, 2, 3, 100)
    defer engine.lockstep_host_destroy(&h)
    engine.lockstep_host_update(&h, 0)
    testing.expect_value(t, h.next, 3) // the empty first turns
    for turn in FAR {
        testing.expectf(t, !engine.lockstep_host_receive(&h, 0, message(.Cmd, turn, 1, 7), 0), "commands for %d", turn)
        testing.expectf(t, !engine.lockstep_host_receive(&h, 0, message(.Hash, turn, 1, 2, 3, 4, 5, 6, 7, 8), 0), "hash of %d", turn)
    }
    // the state after a turn that nobody has yet
    testing.expect(t, !engine.lockstep_host_receive(&h, 0, message(.Hash, 3, 1, 2, 3, 4, 5, 6, 7, 8), 0))
    testing.expect_value(t, len(h.queued[0]), 0)
    testing.expect_value(t, len(h.hashes), 0)
    testing.expect_value(t, h.newest[0], -1) // still waited for
    // honest messages count
    testing.expect(t, engine.lockstep_host_receive(&h, 0, message(.Cmd, 3, 1, 7), 0))
    testing.expect(t, engine.lockstep_host_receive(&h, 1, message(.Cmd, 3, 0), 0))
    testing.expect(t, engine.lockstep_host_receive(&h, 0, message(.Hash, 2, 1, 2, 3, 4, 5, 6, 7, 8), 0))
    testing.expect_value(t, engine.lockstep_host_update(&h, 0), 1)
    testing.expect_value(t, len(h.log[3].cmds[0]), 1)
}
