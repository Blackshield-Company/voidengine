package voidengine_test

import "core:testing"
import engine "../src/core"

@(test)
test_rng_inclusive_integer_extremes :: proc(t: ^testing.T) {
    r := engine.rng_make(0x51de)
    ranges := [][2]int{
        {min(int), max(int)},
        {min(int), 0},
        {min(int), min(int) + 2},
        {max(int) - 2, max(int)},
        {-7, 11},
        {5, 5},
    }
    for bounds in ranges {
        for _ in 0 ..< 256 {
            v := engine.rng_range_i(&r, bounds[0], bounds[1])
            testing.expectf(t, v >= bounds[0] && v <= bounds[1], "%d outside [%d, %d]", v, bounds[0], bounds[1])
        }
    }
    testing.expect_value(t, engine.rng_range_i(&r, 9, 4), 9)
}
