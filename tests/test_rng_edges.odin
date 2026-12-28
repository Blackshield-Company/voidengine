package voidengine_test

import "core:testing"
import engine "../src/core"

// Known SplitMix64 output anchors the seeding algorithm; range and weighted
// selection also cover empty, reversed and extreme inputs.
@(test)
test_rng_reference_and_extreme_ranges :: proc(t: ^testing.T) {
    state: u64
    testing.expect_value(t, engine.splitmix64(&state), u64(0xe220a8397b1dcdaf))
    testing.expect_value(t, engine.splitmix64(&state), u64(0x6e789e6aa1b965f4))

    a, b := engine.rng_make(12345), engine.rng_make(12345)
    for _ in 0 ..< 100 { testing.expect_value(t, engine.rng_next(&a), engine.rng_next(&b)) }
    fixed := engine.rng_make(9)
    before := fixed
    testing.expect_value(t, engine.rng_range_i(&fixed, 7, 7), 7)
    testing.expect_value(t, engine.rng_range_i(&fixed, 7, -7), 7)
    testing.expect(t, fixed == before, "a degenerate range does not consume randomness")

    lo, hi := engine.rng_make(77), engine.rng_make(77)
    for _ in 0 ..< 32 {
        // The full signed range must not overflow its span calculation.
        testing.expect_value(t, engine.rng_range_i(&lo, min(int), max(int)), engine.rng_range_i(&hi, min(int), max(int)))
    }
}

@(test)
test_rng_weighted_empty_negative_and_huge :: proc(t: ^testing.T) {
    r := engine.rng_make(4)
    before := r
    testing.expect_value(t, engine.rng_pick_weighted(&r, {}), -1)
    testing.expect_value(t, engine.rng_pick_weighted(&r, {0, -1, 0}), -1)
    testing.expect(t, r == before, "no eligible weight does not advance the stream")

    a, b := engine.rng_make(88), engine.rng_make(88)
    counts: [4]int
    weights := [?]f32{-2, 0, 2, 3}
    for _ in 0 ..< 1000 {
        pick := engine.rng_pick_weighted(&a, weights[:])
        testing.expect(t, pick == 2 || pick == 3)
        if pick >= 0 { counts[pick] += 1 }
        testing.expect_value(t, pick, engine.rng_pick_weighted(&b, weights[:]))
    }
    testing.expect(t, counts[2] > 0 && counts[3] > 0)

    // Two large finite weights used to overflow their f32 sum and always pick
    // the final entry.
    huge := [?]f32{max(f32), max(f32)}
    huge_counts: [2]int
    hr := engine.rng_make(19)
    for _ in 0 ..< 256 {
        pick := engine.rng_pick_weighted(&hr, huge[:])
        testing.expect(t, pick == 0 || pick == 1)
        if pick >= 0 { huge_counts[pick] += 1 }
    }
    testing.expectf(t, huge_counts[0] > 0 && huge_counts[1] > 0, "huge-weight picks: %v", huge_counts)
}
