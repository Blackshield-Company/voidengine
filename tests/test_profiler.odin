package voidengine_test

import "core:strings"
import "core:testing"
import "core:time"
import engine "../src/core"

@(test)
test_profiler_scopes :: proc(t: ^testing.T) {
    p: engine.Profiler
    p.enabled = true
    engine.prof_active = &p
    defer engine.prof_active = nil
    spin :: proc(ms: f64) {
        start := time.tick_now()
        for time.duration_milliseconds(time.tick_since(start)) < ms {}
    }
    for _ in 0 ..< 3 {
        engine.prof_frame()
        {
            engine.prof_scope("update")
            for _ in 0 ..< 2 {
                engine.prof_scope("physics")
                spin(0.5)
            }
        }
        engine.prof_begin("render")
        spin(0.3)
        engine.prof_end()
    }
    engine.prof_frame()
    testing.expect_value(t, p.count, 3)
    testing.expect_value(t, p.depth, 0)
    testing.expect_value(t, p.frames, 3)
    up, ph, rd := p.stats[0], p.stats[1], p.stats[2]
    testing.expect_value(t, up.name, "update")
    testing.expect_value(t, ph.depth, 1)
    testing.expect_value(t, up.depth, 0)
    testing.expect_value(t, ph.calls, 2)
    testing.expect_value(t, rd.calls, 1)
    testing.expect(t, ph.cpu_ms >= 0.95, "two 0.5 ms physics scopes per frame")
    testing.expect(t, up.cpu_ms >= ph.cpu_ms, "a parent includes its children")
    testing.expect(t, rd.cpu_ms >= 0.28 && rd.cpu_peak >= rd.cpu_ms * 0.9, "render time and peak")
    testing.expect(t, p.frame_ms >= up.cpu_ms + rd.cpu_ms, "the frame covers its scopes")

    // GPU times: a new name, then one shared with a CPU scope
    engine.prof_gpu_report("shadows", 2)
    engine.prof_gpu_report("shadows", 4)
    engine.prof_gpu_report("render", 1.5)
    engine.prof_gpu_frame(3.5)
    sh := p.stats[3]
    testing.expect_value(t, sh.name, "shadows")
    testing.expect(t, sh.has_gpu && abs(sh.gpu_ms - (2 + 2 * engine.PROF_EMA)) < 1e-4, "gpu average")
    testing.expect(t, p.stats[2].has_gpu && abs(p.stats[2].gpu_ms - 1.5) < 1e-5, "gpu on a cpu scope")

    // the overlay is a draw list only while it is on
    testing.expect(t, engine.prof_overlay_cmds({1280, 720}) == nil, "off: no draw list")
    p.overlay = true
    cmds := engine.prof_overlay_cmds({1280, 720})
    testing.expect(t, len(cmds) > 20, "overlay panel, graph and rows")
    for c in cmds {
        testing.expect(t, c.rect.x >= 0 && c.rect.x + c.rect.w <= 1280.5, "inside the screen")
    }
    sum := engine.prof_summary()
    testing.expect(t, strings.has_prefix(sum, "PROFILE frame "), "summary frame line")
    testing.expect(t, strings.contains(sum, "PROFILE physics cpu="), "summary scope line")
    testing.expect(t, strings.contains(sum, "calls=2 gpu=-"), "summary calls")
    testing.expect_value(t, strings.count(sum, "\n"), 5)

    // unbalanced ends are ignored; reset keeps the overlay setting
    engine.prof_end()
    testing.expect_value(t, p.depth, 0)
    engine.prof_reset()
    testing.expect_value(t, p.count, 0)
    testing.expect(t, p.overlay && p.enabled, "reset keeps the settings")
    if p.ui_ready { engine.ui_destroy(&p.ui) }
}
