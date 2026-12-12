package voidengine_test

import "core:testing"
import engine "../src/core"

@(test)
test_ui_anchor_rect :: proc(t: ^testing.T) {
    s := [2]f32{1000, 500}
    testing.expect_value(t, engine.ui_anchor_rect(.Top_Left, 100, 20, s, 10), engine.Ui_Rect{10, 10, 100, 20})
    testing.expect_value(t, engine.ui_anchor_rect(.Bottom_Right, 100, 20, s, 10), engine.Ui_Rect{890, 470, 100, 20})
    testing.expect_value(t, engine.ui_anchor_rect(.Center, 100, 20, s), engine.Ui_Rect{450, 240, 100, 20})
    testing.expect_value(t, engine.ui_anchor_rect(.Bottom, 100, 20, s, 5), engine.Ui_Rect{450, 475, 100, 20})
}

@(test)
test_ui_bar_and_ghost :: proc(t: ^testing.T) {
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    engine.ui_hud_begin(&ui)
    engine.ui_bar(&ui, {0, 0, 104, 14}, 0.5, 0.75) // border 2: inner width 100
    cmds := engine.ui_end(&ui)
    testing.expect_value(t, len(cmds), 5) // (empty panel), border, back, ghost, fill
    testing.expect_value(t, cmds[0].rect.w, 0)
    testing.expect_value(t, cmds[3].rect.w, 75)
    testing.expect_value(t, cmds[4].rect.w, 50)
    testing.expect_value(t, cmds[4].color, engine.UI_BAR_HEALTH.fill)

    g := engine.ui_bar_ghost_make(1)
    engine.ui_bar_ghost_update(&g, 0.6, 0.1) // fresh damage: the trail holds
    testing.expect_value(t, g.value, 1)
    for _ in 0 ..< 5 { engine.ui_bar_ghost_update(&g, 0.6, 0.1) } // hold 0.5 s runs out
    engine.ui_bar_ghost_update(&g, 0.6, 0.5)
    testing.expect(t, abs(g.value - 0.7) < 1e-5)
    engine.ui_bar_ghost_update(&g, 0.5, 0.1) // more damage: holds again at 0.7
    testing.expect(t, abs(g.value - 0.7) < 1e-5)
    for _ in 0 ..< 40 { engine.ui_bar_ghost_update(&g, 0.5, 0.1) }
    testing.expect_value(t, g.value, 0.5)
    engine.ui_bar_ghost_update(&g, 0.9, 0.1) // healed: follows up at once
    testing.expect_value(t, g.value, 0.9)
}

@(test)
test_ui_notices :: proc(t: ^testing.T) {
    n: engine.Ui_Notices
    engine.ui_notice_push(&n, "Relic taken", 1)
    engine.ui_notice_push(&n, "Game saved", 3)
    testing.expect_value(t, n.count, 2)
    engine.ui_notices_tick(&n, 1.5)
    testing.expect_value(t, n.count, 1)
    testing.expect_value(t, engine.ui_notice_text(&n.items[0]), "Game saved")
    for i in 0 ..< 6 { engine.ui_notice_push(&n, "x", 1) }
    testing.expect_value(t, n.count, engine.UI_MAX_NOTICES)
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    engine.ui_hud_begin(&ui)
    engine.ui_notices_draw(&ui, &n, .Top, {800, 600})
    testing.expect(t, len(engine.ui_end(&ui)) > 0)
}
