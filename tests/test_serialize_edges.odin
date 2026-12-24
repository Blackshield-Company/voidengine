package voidengine_test

import "core:testing"
import engine "../src/core"

// The tenth LEB128 byte has only one payload bit in a u64. Larger payloads and
// a continuation there are malformed, not another wrapping value.
@(test)
test_ser_uvar_overflow_and_quantization_bounds :: proc(t: ^testing.T) {
    valid: [10]u8
    for i in 0 ..< 9 { valid[i] = 0xff }
    valid[9] = 1
    r := engine.ser_reader(valid[:])
    testing.expect_value(t, engine.ser_read_uvar(&r), max(u64))
    testing.expect(t, !r.err && r.pos == len(valid))

    for last in ([]u8{2, 0x7f, 0x80, 0x81, 0xff}) {
        bad: [10]u8
        for i in 0 ..< 9 { bad[i] = 0x80 }
        bad[9] = last
        br := engine.ser_reader(bad[:])
        testing.expect_value(t, engine.ser_read_uvar(&br), u64(0))
        testing.expectf(t, br.err, "accepted overflowing final byte %#x", last)
        testing.expect_value(t, engine.ser_read_u8(&br), u8(0))
    }

    for bits in ([]uint{1, 8, 16, 32}) {
        top := bits == 32 ? max(u32) : u32((u64(1) << bits) - 1)
        testing.expect_value(t, engine.ser_quantize(-100, -10, 10, bits), u32(0))
        testing.expect_value(t, engine.ser_quantize(100, -10, 10, bits), top)
        q := engine.ser_quantize(0, -10, 10, bits)
        got := engine.ser_dequantize(q, -10, 10, bits)
        tolerance := 20 / (f32(top) * 2) + 0.0001
        testing.expectf(t, abs(got) <= tolerance, "bits %d: %v (q %d)", bits, got, q)
        testing.expect_value(t, engine.ser_dequantize(0, -10, 10, bits), f32(-10))
        testing.expect_value(t, engine.ser_dequantize(top, -10, 10, bits), f32(10))
    }
    testing.expect_value(t, engine.ser_quantize(7, 7, 7, 16), u32(0))
    testing.expect_value(t, engine.ser_dequantize(123, 7, 7, 16), f32(7))
}
