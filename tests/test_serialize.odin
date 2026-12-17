package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

@(test)
test_ser_roundtrip_primitives :: proc(t: ^testing.T) {
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.ser_write_u8(&w, 200)
    engine.ser_write_u16(&w, 65000)
    engine.ser_write_u32(&w, 0xdeadbeef)
    engine.ser_write_u64(&w, 0x0123456789abcdef)
    engine.ser_write_i32(&w, -77)
    engine.ser_write_f32(&w, -1.5)
    engine.ser_write_f64(&w, math.PI)
    engine.ser_write_bool(&w, true)
    engine.ser_write_uvar(&w, 0)
    engine.ser_write_uvar(&w, 300)
    engine.ser_write_uvar(&w, max(u64))
    engine.ser_write_string(&w, "templar")
    engine.ser_write_quant(&w, 12.34, -100, 100, 16)
    r := engine.ser_reader(w.buf[:])
    testing.expect(t, engine.ser_read_u8(&r) == 200)
    testing.expect(t, engine.ser_read_u16(&r) == 65000)
    testing.expect(t, engine.ser_read_u32(&r) == 0xdeadbeef)
    testing.expect(t, engine.ser_read_u64(&r) == 0x0123456789abcdef)
    testing.expect(t, engine.ser_read_i32(&r) == -77)
    testing.expect(t, engine.ser_read_f32(&r) == -1.5)
    testing.expect(t, engine.ser_read_f64(&r) == math.PI)
    testing.expect(t, engine.ser_read_bool(&r))
    testing.expect(t, engine.ser_read_uvar(&r) == 0)
    testing.expect(t, engine.ser_read_uvar(&r) == 300)
    testing.expect(t, engine.ser_read_uvar(&r) == max(u64))
    testing.expect(t, engine.ser_read_string(&r) == "templar")
    q := engine.ser_read_quant(&r, -100, 100, 16)
    testing.expectf(t, abs(q - 12.34) <= 200.0 / 65535 * 0.5 + 1e-5, "quant %v", q)
    testing.expect(t, !r.err && r.pos == len(w.buf))
    // reading past the end latches the error and returns zeros, no panic
    testing.expect(t, engine.ser_read_u32(&r) == 0 && r.err)
    testing.expect(t, engine.ser_read_u8(&r) == 0)
}

@(test)
test_ser_hostile_input :: proc(t: ^testing.T) {
    // a length prefix that claims more than is there
    bad := []u8{0xff, 0xff, 0xff, 0x0f, 1, 2}
    r := engine.ser_reader(bad)
    testing.expect(t, engine.ser_read_bytes(&r) == nil && r.err)
    // an endless varint
    endless := []u8{0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80}
    r2 := engine.ser_reader(endless)
    _ = engine.ser_read_uvar(&r2)
    testing.expect(t, r2.err)
    // The tenth byte holds only bit 0: anything above u64 is corrupt.
    overflow_varint := []u8{0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02}
    r3 := engine.ser_reader(overflow_varint)
    _ = engine.ser_read_uvar(&r3)
    testing.expect(t, r3.err)
    out, ok := engine.ser_delta_decode(nil, []u8{0x10, 0x00, 0x00})
    testing.expect(t, !ok && out == nil)
    // Wrapped run lengths must never reach the output loops.
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.ser_write_uvar(&w, 1) // one output byte
    engine.ser_write_uvar(&w, max(u64))
    engine.ser_write_uvar(&w, 2)
    wrapped, wok := engine.ser_delta_decode(nil, w.buf[:])
    testing.expect(t, !wok && wrapped == nil)
}

@(test)
test_ser_container :: proc(t: ^testing.T) {
    MAGIC :: 0x56534156 // "VSAV"
    payload := []u8{1, 2, 3, 4, 5}
    blob := engine.ser_container_pack(MAGIC, 3, payload)
    defer delete(blob)
    p, v, err := engine.ser_container_open(blob, MAGIC)
    testing.expect(t, err == .None && v == 3 && len(p) == 5 && p[4] == 5)
    _, _, e2 := engine.ser_container_open(blob, MAGIC + 1)
    testing.expect(t, e2 == .Bad_Magic)
    blob[len(blob) - 1] ~= 0x40
    _, _, e3 := engine.ser_container_open(blob, MAGIC)
    testing.expect(t, e3 == .Bad_Checksum)
    _, _, e4 := engine.ser_container_open(blob[:10], MAGIC)
    testing.expect(t, e4 == .Truncated)
}

// A snapshot that barely changed encodes to a few bytes and decodes exactly,
// including growing, shrinking and an empty baseline.
@(test)
test_ser_delta :: proc(t: ^testing.T) {
    base := make([]u8, 1000)
    defer delete(base)
    for &b, i in base { b = u8(i * 31) }
    cur := make([]u8, 1000)
    defer delete(cur)
    copy(cur, base)
    cur[10] = 99; cur[11] = 98; cur[500] ~= 1; cur[999] = 7
    d := engine.ser_delta_encode(base, cur)
    defer delete(d)
    testing.expectf(t, len(d) < 24, "delta %d bytes", len(d))
    out, ok := engine.ser_delta_decode(base, d)
    defer delete(out)
    testing.expect(t, ok && len(out) == 1000)
    same := true
    for i in 0 ..< 1000 { if out[i] != cur[i] { same = false } }
    testing.expect(t, same)
    cases := [][2][]u8{{nil, cur[:37]}, {cur[:100], cur[:300]}, {cur[:300], cur[:5]}, {cur[:0], cur[:0]}, {cur[:50], cur[:50]}}
    for c in cases {
        dd := engine.ser_delta_encode(c[0], c[1])
        oo, k := engine.ser_delta_decode(c[0], dd)
        testing.expect(t, k && len(oo) == len(c[1]))
        for i in 0 ..< len(oo) { if oo[i] != c[1][i] { testing.fail(t); break } }
        delete(dd); delete(oo)
    }
}
