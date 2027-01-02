package voidengine_test

import "core:testing"
import engine "../src/core"

// The direct save codec preserves arbitrary bytes and empty values, validates
// slot names at their documented boundary and rejects damaged inner data even
// when an attacker gives it a fresh valid container checksum.
@(test)
test_save_format_names_and_malformed_payload :: proc(t: ^testing.T) {
    testing.expect(t, engine.save_slot_name_ok("a-Z_09"))
    name := make([]u8, 65, context.temp_allocator)
    for &c in name { c = 'a' }
    testing.expect(t, engine.save_slot_name_ok(string(name[:64])))
    testing.expect(t, !engine.save_slot_name_ok(string(name)))
    for bad in ([]string{"", "../slot", "a/b", "a.b", "é", "a b"}) {
        testing.expectf(t, !engine.save_slot_name_ok(bad), "accepted slot %q", bad)
    }

    payload := []u8{0, 1, 0, 255, 42}
    blob := engine.save_encode(0x12345678, 99, "", payload)
    defer delete(blob)
    version, summary, decoded, ok := engine.save_decode(blob, 0x12345678)
    testing.expect(t, ok)
    testing.expect_value(t, version, u32(99))
    testing.expect_value(t, summary, "")
    testing.expect(t, len(decoded) == len(payload))
    for b, i in payload { testing.expect_value(t, decoded[i], b) }

    empty := engine.save_encode(7, 0, "empty", nil)
    defer delete(empty)
    _, _, p, eok := engine.save_decode(empty, 7)
    testing.expect(t, eok && len(p) == 0)
    _, _, _, wrong := engine.save_decode(blob, 0x12345679)
    testing.expect(t, !wrong)

    big := make([]u8, 70000, context.temp_allocator)
    for &c in big { c = 'x' }
    large := engine.save_encode(8, 2, string(big), nil)
    defer delete(large)
    _, large_summary, _, large_ok := engine.save_decode(large, 8)
    testing.expect(t, large_ok && len(large_summary) == len(big))
    testing.expect(t, large_summary[69999] == 'x')

    bad_inner := engine.ser_container_pack(0x12345678, 3, []u8{2, 'x'})
    defer delete(bad_inner)
    _, _, _, bad_ok := engine.save_decode(bad_inner, 0x12345678)
    testing.expect(t, !bad_ok)
    for n in ([]int{0, 1, 10, 19}) {
        _, _, _, short_ok := engine.save_decode(blob[:n], 0x12345678)
        testing.expectf(t, !short_ok, "accepted a %d-byte save", n)
    }
}
