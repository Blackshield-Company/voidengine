package voidengine_test

// Auto quality (src/core/quality_auto.odin): synthetic frame-time streams
// against the governor: steps down once per cooldown and never below the
// floor, steps up only with headroom and confirmations, no oscillation on a
// noisy threshold or when a lower tier is fast, Fixed / Off never move,
// hidden and hitch pause it; the settings fields round-trip.

import "core:strings"
import "core:testing"
import engine "../src/core"

@(private = "file")
Change :: struct { at: f32, tier: engine.R3D_Quality_Tier }

// Feed `seconds` of frames: ms(tier, frame) gives the CPU ms, gpu the GPU ms
// (<= 0 unknown). Returns the changes in order.
@(private = "file")
feed :: proc(q: ^engine.R3D_Quality_Auto, seconds: f32, ms: proc(tier: engine.R3D_Quality_Tier, i: int) -> f32, gpu: f32 = -1) -> [dynamic]Change {
    out := make([dynamic]Change, context.temp_allocator)
    t := f32(0)
    for i := 0; t < seconds; i += 1 {
        f := ms(q.tier, i)
        if engine.r3d_quality_auto_frame(q, f, gpu, f / 1000) { append(&out, Change{t, q.tier}) }
        t += f / 1000
    }
    return out
}

@(test)
test_quality_auto_sustained_slow :: proc(t: ^testing.T) {
    q: engine.R3D_Quality_Auto
    engine.r3d_quality_auto_init(&q, .Ultra, 60)
    q.min_tier = .Medium
    changes := feed(&q, 60, proc(_: engine.R3D_Quality_Tier, _: int) -> f32 { return 30 }, 28)
    testing.expect_value(t, len(changes), 3) // Ultra -> Very high -> High -> Medium, then the floor
    testing.expect_value(t, q.tier, engine.R3D_Quality_Tier.Medium)
    for c, i in changes {
        testing.expect(t, c.at >= q.cooldown - 0.05) // not before the first cooldown either
        if i > 0 { testing.expectf(t, c.at - changes[i - 1].at >= q.cooldown - 0.05, "steps %v and %v closer than the cooldown", changes[i - 1], c) }
        testing.expect(t, c.tier >= q.min_tier)
    }
    why := engine.r3d_quality_reason(&q)
    testing.expectf(t, strings.contains(why, "p95 30.0 ms > 19.2 ms budget, GPU-bound"), "reason %q", why)
    testing.expect(t, strings.contains(engine.r3d_quality_readout(&q), "Medium"))
}

@(test)
test_quality_auto_steps_up_with_hysteresis :: proc(t: ^testing.T) {
    q: engine.R3D_Quality_Auto
    engine.r3d_quality_auto_init(&q, .Low, 60)
    q.max_tier = .Very_High
    changes := feed(&q, 60, proc(_: engine.R3D_Quality_Tier, _: int) -> f32 { return 8 }, 5)
    testing.expect_value(t, q.tier, engine.R3D_Quality_Tier.Very_High)
    testing.expect_value(t, len(changes), 3)
    // the window fills (120 frames), then confirm_up checks a quarter window apart
    first := f32(120 + (q.confirm_up - 1) * 30) * 0.008
    testing.expect(t, changes[0].at >= max(first, q.cooldown) - 0.05)
    for c, i in changes { if i > 0 { testing.expect(t, c.at - changes[i - 1].at >= q.cooldown - 0.05) } }
    // fast frames but a busy GPU: no step up
    engine.r3d_quality_auto_init(&q, .Low, 60)
    testing.expect_value(t, len(feed(&q, 30, proc(_: engine.R3D_Quality_Tier, _: int) -> f32 { return 8 }, 15)), 0)
    // a single fast check is not enough: alternate fast and middling windows
    engine.r3d_quality_auto_init(&q, .Low, 60)
    testing.expect_value(t, len(feed(&q, 30, proc(_: engine.R3D_Quality_Tier, i: int) -> f32 { return (i / 30) % 2 == 0 ? 8 : 15 })), 0)
}

// Frame cost per tier with deterministic noise; High sits right on the
// step-down line.
@(private = "file")
noisy :: proc(tier: engine.R3D_Quality_Tier, i: int) -> f32 {
    cost := [engine.R3D_Quality_Tier]f32{.Performance = 9, .Low = 11, .Medium = 14, .High = 18.2, .Very_High = 21, .Ultra = 24}
    h := u32(i) * 2654435761
    n := f32(h >> 8 & 0xffff) / 65535 // 0..1
    return cost[tier] + (n - 0.5) * 2.4
}

@(test)
test_quality_auto_noisy_no_oscillation :: proc(t: ^testing.T) {
    q: engine.R3D_Quality_Auto
    engine.r3d_quality_auto_init(&q, .High, 60)
    changes := feed(&q, 120, noisy, -1)
    reversals := 0
    for c, i in changes {
        if i >= 2 && (changes[i].tier > changes[i - 1].tier) != (changes[i - 1].tier > changes[i - 2].tier) { reversals += 1 }
        _ = c
    }
    testing.expectf(t, len(changes) <= 1 && reversals == 0, "changes %v", changes[:])
    // a lower tier that is fast enough to step back up: down, then up no
    // sooner than two cooldowns later, and it settles instead of flapping
    engine.r3d_quality_auto_init(&q, .High, 60)
    pp := feed(&q, 120, proc(tier: engine.R3D_Quality_Tier, i: int) -> f32 { return tier >= .High ? 23 : 11 }, -1)
    for c, i in pp {
        if i > 0 && c.tier > pp[i - 1].tier { testing.expectf(t, c.at - pp[i - 1].at >= 2 * q.cooldown - 0.05, "up %v too soon after down %v", c, pp[i - 1]) }
    }
    testing.expectf(t, len(pp) <= 120 / int(3 * q.cooldown) * 2 + 1, "flapping: %d changes", len(pp))
}

@(test)
test_quality_auto_fixed_off_pause :: proc(t: ^testing.T) {
    q: engine.R3D_Quality_Auto
    engine.r3d_quality_auto_init(&q, .Ultra, 60)
    s := engine.GAME_SETTINGS_DEFAULT
    s.quality, s.quality_tier = .Fixed, .Low
    engine.r3d_quality_auto_configure(&q, s, 144)
    testing.expect(t, q.mode == .Fixed && q.tier == .Low && q.changed && q.target_fps == 144)
    q.changed = false
    testing.expect_value(t, len(feed(&q, 30, proc(_: engine.R3D_Quality_Tier, _: int) -> f32 { return 40 })), 0)
    testing.expect_value(t, len(feed(&q, 30, proc(_: engine.R3D_Quality_Tier, _: int) -> f32 { return 2 })), 0)
    testing.expect(t, q.tier == .Low && !q.changed)
    s.quality = .Off
    engine.r3d_quality_auto_configure(&q, s)
    testing.expect_value(t, len(feed(&q, 30, proc(_: engine.R3D_Quality_Tier, _: int) -> f32 { return 40 })), 0)
    testing.expect(t, q.tier == .Low)
    // Auto with clamps: the tier is pulled inside them
    s.quality, s.quality_min, s.quality_max, s.target_fps = .Auto, .Medium, .High, 30
    engine.r3d_quality_auto_configure(&q, s)
    testing.expect(t, q.mode == .Auto && q.tier == .Medium && q.target_fps == 30)
    // hidden: no samples at all, then the window starts again
    engine.r3d_quality_auto_init(&q, .Ultra, 60)
    engine.r3d_quality_auto_set_hidden(&q, true)
    testing.expect_value(t, len(feed(&q, 30, proc(_: engine.R3D_Quality_Tier, _: int) -> f32 { return 50 })), 0)
    testing.expect_value(t, q.count, 0)
    engine.r3d_quality_auto_set_hidden(&q, false)
    // a hitch: the next 3 s are ignored, then the window refills (120 frames
    // of 50 ms: 6 s) before the one step 12 s of slow frames can make
    engine.r3d_quality_hitch(3) // the governor initialised last
    testing.expect(t, q.hitch_left == 3)
    c := feed(&q, 12, proc(_: engine.R3D_Quality_Tier, _: int) -> f32 { return 50 })
    testing.expect_value(t, len(c), 1)
    testing.expect(t, len(c) == 1 && c[0].at >= 3 + 6 - 0.1)
    testing.expect(t, strings.contains(engine.r3d_quality_readout(&q), "Quality Auto: Very high"))
}

@(test)
test_quality_settings_round_trip :: proc(t: ^testing.T) {
    s := engine.GAME_SETTINGS_DEFAULT
    s.quality, s.quality_tier, s.quality_min, s.quality_max, s.target_fps = .Fixed, .Very_High, .Low, .High, 75
    text := engine.game_settings_to_text(s, context.temp_allocator)
    back, ok := engine.game_settings_from_text(text)
    testing.expect(t, ok)
    testing.expect_value(t, back, s)
    testing.expect(t, strings.contains(text, "quality fixed\nquality_tier very_high\n"))
    // defaults when an older file has no quality lines; bad values flagged
    old, ok2 := engine.game_settings_from_text("master 0.5\n")
    testing.expect(t, ok2 && old.quality == .Auto && old.quality_max == .Ultra && old.quality_tier == .High)
    _, ok3 := engine.game_settings_from_text("quality fast\n")
    _, ok4 := engine.game_settings_from_text("quality_min potato\n")
    _, ok5 := engine.game_settings_from_text("target_fps -3\n")
    testing.expect(t, !ok3 && !ok4 && !ok5)
    // through the files
    dir := test_tmpfile(test_tmpdir(t, "quality_settings"), "cfg")
    testing.expect(t, engine.game_settings_save(dir, s))
    loaded, found := engine.game_settings_load(dir)
    testing.expect(t, found)
    testing.expect_value(t, loaded, s)
    // the menu's choice row maps to every mode and tier and back
    for c in 0 ..< len(engine.R3D_QUALITY_CHOICES) {
        x := engine.GAME_SETTINGS_DEFAULT
        engine.r3d_quality_choice_to_settings(c, &x)
        testing.expect_value(t, engine.r3d_quality_choice_from_settings(x), c)
    }
    m: engine.Game_Menu
    engine.game_menu_init(&m, "Q", "", nil, "", nil)
    engine.game_menu_open(&m, .Settings)
    testing.expect_value(t, len(engine.game_menu_items(&m)), 6)
    engine.game_menu_enable_quality(&m)
    items := engine.game_menu_items(&m)
    testing.expect(t, len(items) == 7 && items[4].label == "Quality" && items[4].choice^ == 0 && items[5].label == "Controls")
}
