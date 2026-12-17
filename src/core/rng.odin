package voidengine

import "base:intrinsics"

// ============================================================================
// Seeded RNG streams — deterministic, independent random sequences.
//
// One master seed (a run seed, a daily seed, a randomizer seed code) fans out
// into independent streams: drawing from the loot stream never shifts the
// world stream, so a seed always rebuilds the same map no matter how much the
// player fights. xoshiro256** per stream, seeded through splitmix64.
//
//   Streams :: enum { World, Loot, Combat, Fx }
//   rngs: [Streams]Rng
//   rng_streams_fill(&rngs, rng_seed_from_string("FRAY-7KQ2-ASHE"))
//   x := rng_range_i(&rngs[.Loot], 1, 6)
// ============================================================================

Rng :: struct {
    s: [4]u64,
}

GOLDEN_GAMMA :: u64(0x9E3779B97F4A7C15)

splitmix64 :: proc "contextless" (state: ^u64) -> u64 {
    state^ += GOLDEN_GAMMA
    z := state^
    z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
    z = (z ~ (z >> 27)) * 0x94D049BB133111EB
    return z ~ (z >> 31)
}

rng_make :: proc "contextless" (seed: u64) -> Rng {
    r: Rng
    st := seed
    for i in 0 ..< 4 {
        r.s[i] = splitmix64(&st)
    }
    if r.s[0] | r.s[1] | r.s[2] | r.s[3] == 0 {
        r.s[0] = 1 // xoshiro must not be all-zero
    }
    return r
}

// An independent stream derived from a master seed and a stream id.
rng_stream :: proc "contextless" (master_seed: u64, stream_id: u64) -> Rng {
    st := master_seed ~ (stream_id * 0xD1B54A32D192ED03)
    mixed := splitmix64(&st)
    return rng_make(mixed ~ stream_id)
}

// One stream per value of an enum, e.g. [Streams]Rng.
rng_streams_fill :: proc "contextless" (out: ^[$E]Rng, master_seed: u64) where intrinsics.type_is_enum(E) {
    for &r, e in out {
        r = rng_stream(master_seed, u64(e))
    }
}

@(private)
rotl64 :: #force_inline proc "contextless" (x: u64, k: u64) -> u64 {
    return (x << k) | (x >> (64 - k))
}

// xoshiro256**
rng_next :: proc "contextless" (r: ^Rng) -> u64 {
    result := rotl64(r.s[1] * 5, 7) * 9
    t := r.s[1] << 17
    r.s[2] ~= r.s[0]
    r.s[3] ~= r.s[1]
    r.s[1] ~= r.s[2]
    r.s[0] ~= r.s[3]
    r.s[2] ~= t
    r.s[3] = rotl64(r.s[3], 45)
    return result
}

// Uniform float in [0, 1).
rng_f32 :: proc "contextless" (r: ^Rng) -> f32 {
    return f32(rng_next(r) >> 40) * (1.0 / f32(1 << 24))
}

rng_range_f :: proc "contextless" (r: ^Rng, lo, hi: f32) -> f32 {
    return lo + (hi - lo) * rng_f32(r)
}

// Uniform integer in [lo, hi] inclusive, without modulo bias.
rng_range_i :: proc "contextless" (r: ^Rng, lo, hi: int) -> int {
    if hi <= lo { return lo }
    // Unsigned subtraction gives the span even when the signed subtraction would overflow.
    span := u64(hi) - u64(lo) + 1
    if span == 0 { return int(rng_next(r)) } // the full signed domain
    limit := max(u64) - (max(u64) % span)
    for {
        x := rng_next(r)
        if x < limit {
            return int(u64(lo) + x % span)
        }
    }
}

rng_chance :: proc "contextless" (r: ^Rng, p: f32) -> bool {
    return rng_f32(r) < p
}

// Stable 64-bit seed from text (seed codes like "FRAY-7KQ2-ASHE", or a date
// string for daily challenges). FNV-1a, then one splitmix64 round.
rng_seed_from_string :: proc "contextless" (s: string) -> u64 {
    h := u64(0xCBF29CE484222325)
    for i in 0 ..< len(s) {
        h ~= u64(s[i])
        h *= 0x100000001B3
    }
    return splitmix64(&h)
}

// ----------------------------------------------------------------------------
// Sub-seeds and splitting (genre Phase 5, docs/PROCGEN.md). A run seed fans
// out into a tree of seeds: one per floor, per chunk, per system, so floor 3
// is the same whatever happened on floors 1 and 2, and the loot of a floor
// never moves its layout. rng_seed_derive is a pure function of (seed, id);
// rng_split draws a child from a live stream (it advances the parent).
//
//   floor_seed := rng_seed_derive(run_seed, u64(depth))
//   layout     := rng_sub(floor_seed, PCG_STREAM_LAYOUT)
//   chunk      := rng_make(rng_seed_chunk(world_seed, cx, cy))
// ----------------------------------------------------------------------------

// A child seed of (seed, id); different ids give unrelated seeds.
rng_seed_derive :: proc "contextless" (seed: u64, id: u64) -> u64 {
    st := seed ~ rotl64(id * 0xD1B54A32D192ED03 + 0x632BE59BD9B4E019, 23)
    a := splitmix64(&st)
    st ~= id
    return a ~ (splitmix64(&st) >> 1)
}

// The stream of child id of seed.
rng_sub :: proc "contextless" (seed: u64, id: u64) -> Rng { return rng_make(rng_seed_derive(seed, id)) }

// A seed per 2D chunk (negative coordinates included).
rng_seed_chunk :: proc "contextless" (seed: u64, cx, cy: i64) -> u64 {
    return rng_seed_derive(rng_seed_derive(seed, u64(cx) * 0x9E3779B1 + 1), u64(cy) * 0x85EBCA77 + 2)
}

// An independent child stream drawn from a live one (advances the parent).
rng_split :: proc "contextless" (r: ^Rng) -> Rng { return rng_make(rng_next(r) ~ 0xA0761D6478BD642F) }

// Index picked with probability weight / sum(weights); -1 when every weight is <= 0.
rng_pick_weighted :: proc "contextless" (r: ^Rng, weights: []f32) -> int {
    total: f32
    for w in weights { if w > 0 { total += w } }
    if total <= 0 { return -1 }
    x := rng_f32(r) * total
    last := -1
    for w, i in weights {
        if w <= 0 { continue }
        last = i
        if x < w { return i }
        x -= w
    }
    return last
}

// Fisher-Yates shuffle in place.
rng_shuffle :: proc "contextless" (r: ^Rng, s: $T/[]$E) {
    for i := len(s) - 1; i > 0; i -= 1 {
        j := rng_range_i(r, 0, i)
        s[i], s[j] = s[j], s[i]
    }
}
