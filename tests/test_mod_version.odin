package voidengine_test

import "core:testing"
import engine "../src/core"

// Manifest versions accept one to three numeric components, compare
// numerically and reject dangling separators, signs and integer overflow.
@(test)
test_mod_version_parse_and_order_edges :: proc(t: ^testing.T) {
    valid := []struct{text: string, parts: [3]int}{
        {"0", {}}, {"1", {1, 0, 0}}, {"1.2", {1, 2, 0}}, {"1.2.10", {1, 2, 10}}, {"00.01.002", {0, 1, 2}},
    }
    for c in valid {
        parts, ok := engine.mod_version_parse(c.text)
        testing.expectf(t, ok, "rejected %q", c.text)
        testing.expect_value(t, parts, c.parts)
    }
    for bad in ([]string{"", ".", "1.", "1.2.", ".1", "1..2", "-1", "+1", "1.a", "1.2.3.4", "999999999999999999999999"}) {
        _, ok := engine.mod_version_parse(bad)
        testing.expectf(t, !ok, "accepted malformed version %q", bad)
    }
    testing.expect(t, engine.mod_version_less("1.9", "1.10"))
    testing.expect(t, !engine.mod_version_less("1.10", "1.9"))
    testing.expect(t, engine.mod_version_less("1.2", "1.2.1"))
    testing.expect(t, !engine.mod_version_less("1.2.0", "1.2"))
    testing.expect(t, !engine.mod_version_less("2.0.0", "2.0.0"))
}
