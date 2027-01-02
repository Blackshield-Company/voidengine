package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file") size_a :: proc() -> int { return 64 }
@(private="file") size_b :: proc() -> int { return 72 }
@(private="file") reloaded :: proc(e: ^engine.Engine) {}

@(test)
test_hot_reload_plan :: proc(t: ^testing.T) {
    old := engine.GameAPI{memory_size = size_a}
    same := engine.GameAPI{memory_size = size_a, hot_reloaded = reloaded}
    grown := engine.GameAPI{memory_size = size_b, hot_reloaded = reloaded}
    no_hook := engine.GameAPI{memory_size = size_a}
    testing.expect_value(t, engine.hot_reload_plan(old, same, true), engine.Hot_Reload_Plan.Preserve)
    testing.expect_value(t, engine.hot_reload_plan(old, grown, true), engine.Hot_Reload_Plan.Restart)
    testing.expect_value(t, engine.hot_reload_plan(old, no_hook, true), engine.Hot_Reload_Plan.Restart)
    testing.expect_value(t, engine.hot_reload_plan(old, same, false), engine.Hot_Reload_Plan.Restart)
    testing.expect_value(t, engine.hot_reload_plan({}, same, true), engine.Hot_Reload_Plan.Restart)
}
