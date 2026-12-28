package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

// Entity snapshots round-trip their documented integer fields and reject
// counts, truncation and uvar values that cannot fit those fields.
@(test)
test_net_snapshot_wire_bounds_and_overflow :: proc(t: ^testing.T) {
    lo, hi := [3]f32{-10, -20, -30}, [3]f32{10, 20, 30}
    ents := []engine.Net_Snap_Entity{
        {id = max(u32), pos = {-100, 0, 100}, yaw = -math.PI / 2, bits = max(u32)},
        {id = 0, pos = {10, -20, -30}, yaw = 3 * math.PI, bits = 0},
    }
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.net_snap_write_entities(&w, ents, lo, hi)
    out: [dynamic]engine.Net_Snap_Entity
    defer delete(out)
    r := engine.ser_reader(w.buf[:])
    testing.expect(t, engine.net_snap_read_entities(&r, lo, hi, &out))
    testing.expect(t, !r.err && len(out) == 2)
    if len(out) == 2 {
        testing.expect(t, out[0].id == max(u32) && out[0].bits == max(u32))
        testing.expect_value(t, out[1].id, u32(0))
        testing.expect_value(t, out[0].pos.x, lo.x)
        testing.expect_value(t, out[0].pos.z, hi.z)
        testing.expect(t, abs(out[0].yaw - 3 * math.PI / 2) < 0.001)
        testing.expect(t, abs(out[1].yaw - math.PI) < 0.001)
    }
    q := engine.net_snap_quantize({-100, 0, 100}, lo, hi)
    testing.expect(t, q.x == lo.x && q.z == hi.z && abs(q.y) < 0.001)

    empty: engine.Ser_Writer
    defer engine.ser_writer_destroy(&empty)
    engine.net_snap_write_entities(&empty, nil, lo, hi)
    empty_out: [dynamic]engine.Net_Snap_Entity
    defer delete(empty_out)
    empty_r := engine.ser_reader(empty.buf[:])
    testing.expect(t, engine.net_snap_read_entities(&empty_r, lo, hi, &empty_out) && len(empty_out) == 0)

    too_many_w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&too_many_w)
    engine.ser_write_uvar(&too_many_w, 4097)
    too_many_r := engine.ser_reader(too_many_w.buf[:])
    testing.expect(t, !engine.net_snap_read_entities(&too_many_r, lo, hi, &empty_out))

    short_r := engine.ser_reader(w.buf[:len(w.buf) - 1])
    testing.expect(t, !engine.net_snap_read_entities(&short_r, lo, hi, &empty_out))

    write_bad :: proc(bits: bool) -> []u8 {
        bw: engine.Ser_Writer
        engine.ser_write_uvar(&bw, 1)
        engine.ser_write_uvar(&bw, bits ? 7 : u64(max(u32)) + 1)
        for _ in 0 ..< 4 { engine.ser_write_u16(&bw, 0) }
        engine.ser_write_uvar(&bw, bits ? u64(max(u32)) + 1 : 0)
        return bw.buf[:]
    }
    for bits in ([]bool{false, true}) {
        blob := write_bad(bits)
        br := engine.ser_reader(blob)
        bad_out: [dynamic]engine.Net_Snap_Entity
        testing.expectf(t, !engine.net_snap_read_entities(&br, lo, hi, &bad_out), "bits overflow case %v", bits)
        testing.expect_value(t, len(bad_out), 0)
        delete(bad_out)
        delete(blob)
    }
}
