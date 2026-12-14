package voidengine_test

// The governor's scale knobs (src/core/quality_scale.odin) on a synthetic
// heavy scene: frame time made of a fixed part plus unit drawing and crowd
// costs that follow the knobs, with deterministic noise.

import "core:testing"
import engine "../src/core"

@(private = "file")
scene_units := 4000

// Frame ms of the synthetic scene at a tier: 5 ms fixed, units cost with the
// LOD distance (area: scale squared), the pose rate and the crowd rate, plus
// +-1.2 ms noise.
@(private = "file")
scene_ms :: proc(tier: engine.R3D_Quality_Tier, i: int) -> f32 {
    k := engine.R3D_QUALITY_SCALE[tier]
    units := f32(scene_units) / 1000
    draw := units * 3.2 * min(k.inst_lod_scale * k.inst_lod_scale, 1.6) / f32(k.pose_scale) * 0.6 + units * 0.8
    crowd := units * 1.6 / f32(k.crowd_every)
    h := u32(i) * 2654435761
    noise := (f32(h >> 16 & 0xffff) / 65535 - 0.5) * 2.4
    return 5 + draw + crowd + noise
}

@(test)
test_quality_scale_knobs_monotonic :: proc(t: ^testing.T) {
    prev := engine.R3D_QUALITY_SCALE[.Performance]
    for tier in engine.R3D_Quality_Tier {
        if tier == .Performance { continue }
        k := engine.R3D_QUALITY_SCALE[tier]
        testing.expectf(t, k.inst_lod_scale >= prev.inst_lod_scale && k.pose_scale <= prev.pose_scale && k.crowd_every <= prev.crowd_every &&
            k.crowd_neighbors >= prev.crowd_neighbors && k.particle_budget >= prev.particle_budget && k.shadow_lods >= prev.shadow_lods &&
            k.shadow_cascades >= prev.shadow_cascades, "%v is cheaper than the tier below", tier)
        prev = k
    }
    // the knobs land on the systems
    s: engine.Inst_Set
    engine.inst_set_init(&s)
    defer engine.inst_set_destroy(&s)
    c: engine.Crowd
    engine.crowd_init(&c)
    defer engine.crowd_destroy(&c)
    e := engine.make_particle_emitter(10, 1000)
    defer delete(e.particles)
    k := engine.R3D_QUALITY_SCALE[.Low]
    engine.r3d_quality_scale_apply_inst(k, &s)
    engine.r3d_quality_scale_apply_crowd(k, &c)
    engine.r3d_quality_scale_apply_particles(k, &e)
    testing.expect(t, s.lod_scale == k.inst_lod_scale && s.pose_scale == k.pose_scale && s.shadow_lods == k.shadow_lods)
    testing.expect_value(t, c.max_neighbors, k.crowd_neighbors)
    testing.expect_value(t, e.max_particles, k.particle_budget)
}

// A heavy scene at Ultra steps down until it fits the 60 fps budget, then
// holds for two minutes of noisy frames (no oscillation); when the army
// shrinks it steps back up, never past what fits.
@(test)
test_quality_scale_heavy_scene :: proc(t: ^testing.T) {
    q: engine.R3D_Quality_Auto
    engine.r3d_quality_auto_init(&q, .Ultra, 60)
    scene_units = 4000
    before := scene_ms(.Ultra, 0)
    downs, ups, changes := 0, 0, 0
    last := q.tier
    clock: f32
    settled_at: f32 = -1
    for i := 0; clock < 150; i += 1 {
        f := scene_ms(q.tier, i)
        if engine.r3d_quality_auto_frame(&q, f, -1, f / 1000) {
            changes += 1
            if q.tier < last { downs += 1 } else { ups += 1 }
            last = q.tier
            settled_at = clock
        }
        clock += f / 1000
    }
    budget := engine.r3d_quality_budget_ms(&q)
    after := scene_ms(q.tier, 7)
    testing.expectf(t, before > budget * 1.15, "the scene should start too slow (%.1f ms)", before)
    testing.expectf(t, after <= budget * 1.15, "settled at %v but %.1f ms > budget %.1f", q.tier, after, budget)
    testing.expect_value(t, ups, 0)
    testing.expectf(t, settled_at < 60, "still changing at %.0f s", settled_at)
    testing.expect(t, downs >= 1 && downs <= 5)
    // the tier one up would not fit: the governor sits at the highest fitting tier or just below
    if q.tier < .Ultra {
        up := engine.R3D_Quality_Tier(int(q.tier) + 1)
        testing.expectf(t, scene_ms(up, 3) > budget * q.up_ratio, "%v would fit with headroom: should have stayed higher", up)
    }
    // fewer units: headroom, it climbs back
    scene_units = 600
    held := q.tier
    for i := 0; clock < 300; i += 1 {
        f := scene_ms(q.tier, i)
        engine.r3d_quality_auto_frame(&q, f, -1, f / 1000)
        clock += f / 1000
    }
    testing.expectf(t, q.tier > held, "no step up with headroom (%v)", q.tier)
    testing.expect(t, scene_ms(q.tier, 1) <= budget * q.down_ratio)
    scene_units = 4000
}

// Fixed locks the tier (and its knobs) against slow frames.
@(test)
test_quality_scale_locked :: proc(t: ^testing.T) {
    q: engine.R3D_Quality_Auto
    engine.r3d_quality_auto_init(&q, .Ultra, 60)
    q.mode = .Fixed
    for i in 0 ..< 3000 { engine.r3d_quality_auto_frame(&q, 40, -1, 0.04) }
    testing.expect_value(t, q.tier, engine.R3D_Quality_Tier.Ultra)
    testing.expect(t, engine.r3d_quality_scale(&q) == engine.R3D_QUALITY_SCALE[.Ultra])
    q.mode = .Off
    testing.expect(t, engine.r3d_quality_scale(&q) == engine.R3D_QUALITY_SCALE[.High])
}

// The crowd pacer steps every N frames with the summed time, capped.
@(test)
test_quality_crowd_pacer :: proc(t: ^testing.T) {
    p: engine.Crowd_Pacer
    due := 0
    total: f32
    for _ in 0 ..< 30 {
        if dt, ok := engine.crowd_pacer_due(&p, 3, 1.0 / 60); ok { due += 1; total += dt }
    }
    testing.expect_value(t, due, 10)
    testing.expect(t, abs(total - 0.5) < 1e-4)
    _, ok := engine.crowd_pacer_due(&p, 1, 5)
    testing.expect(t, ok)
    p = {}
    dt, _ := engine.crowd_pacer_due(&p, 1, 5)
    testing.expect_value(t, dt, f32(0.1))
}
