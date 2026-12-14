package voidengine_test

import "core:testing"
import engine "../src/core"

GAME_FLOW_TEST_CONTROLS :: `
fire: MOUSE_LEFT PAD_TRIGGERRIGHT
jump: SPACE PAD_A
brake: PAD_TRIGGERLEFT
left: A
right: D
pause: ESCAPE PAD_START
axis steer: -left +right PAD_LEFTX
axis look_x: MOUSE_X*0.004 PAD_RIGHTX*2
axis turn: -left +right
` + engine.UI_MENU_CONTROLS_DEFAULT

// Title -> countdown -> play -> result -> play again: the states, the
// countdown numbers and the counters.
@(test)
test_game_flow_round :: proc(t: ^testing.T) {
    f := engine.game_flow_make(3)
    testing.expect_value(t, f.state, engine.Game_Flow_State.Title)
    testing.expect(t, !engine.game_flow_finish(&f, .Win)) // not playing yet
    engine.game_flow_start(&f)
    testing.expect_value(t, f.state, engine.Game_Flow_State.Countdown)
    testing.expect_value(t, engine.game_flow_countdown_number(&f), 3)
    testing.expect(t, !engine.game_flow_tick(&f, 1.2))
    testing.expect_value(t, engine.game_flow_countdown_number(&f), 2)
    testing.expect(t, !engine.game_flow_playing(&f))
    began := false
    for _ in 0 ..< 200 { if engine.game_flow_tick(&f, 1.0 / 60) { began = true; break } }
    testing.expect(t, began)
    testing.expect(t, engine.game_flow_playing(&f))
    testing.expect_value(t, engine.game_flow_countdown_number(&f), 0)
    for _ in 0 ..< 60 { engine.game_flow_tick(&f, 0.5) }
    testing.expect(t, abs(f.play_time - 30) < 1e-3)
    testing.expect(t, engine.game_flow_finish(&f, .Lose))
    testing.expect(t, !engine.game_flow_finish(&f, .Win)) // decided once
    testing.expect_value(t, f.outcome, engine.Game_Outcome.Lose)
    testing.expect_value(t, f.losses, 1)
    testing.expect_value(t, f.wins, 0)
    engine.game_flow_start(&f) // play again
    testing.expect_value(t, f.outcome, engine.Game_Outcome.None)
    testing.expect_value(t, f.play_time, f32(0))
    for !engine.game_flow_playing(&f) { engine.game_flow_tick(&f, 0.25) }
    testing.expect(t, engine.game_flow_finish(&f, .Win))
    engine.game_flow_to_title(&f)
    testing.expect_value(t, f.state, engine.Game_Flow_State.Title)
    testing.expect_value(t, f.rounds, 2)
    testing.expect_value(t, f.wins, 1)
    testing.expect_value(t, engine.game_flow_summary(&f), "rounds=2 wins=1 losses=1 draws=0")
    // no countdown: straight into play
    g := engine.game_flow_make()
    engine.game_flow_start(&g)
    testing.expect(t, engine.game_flow_playing(&g))
    testing.expect(t, engine.game_flow_finish(&g, .Draw))
    testing.expect_value(t, g.draws, 1)
    for name, o in ([?]string{"win", "lose", "draw"}) {
        got, ok := engine.game_outcome_from_string(name)
        testing.expect(t, ok)
        testing.expect_value(t, got, engine.Game_Outcome(o + 1))
        testing.expect_value(t, engine.game_outcome_name(got), name)
    }
    _, ok := engine.game_outcome_from_string("tie")
    testing.expect(t, !ok)
}

// The result screen: lines are copied and capped, the press that ended the
// round is ignored, then menu_down / menu_confirm choose; Back is Title.
@(test)
test_game_result_screen :: proc(t: ^testing.T) {
    controls: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&controls)
    ok, _ := engine.input_action_map_load_text(&controls, GAME_FLOW_TEST_CONTROLS)
    testing.expect(t, ok)
    r: engine.Game_Result
    input: engine.InputState
    choice, handled, _ := engine.game_result_update(&r, &input, &controls)
    testing.expect(t, !handled) // closed: nothing to do
    buf := [8]u8{'F', 'r', 'a', 'g', 's', ' ', '9', '9'}
    engine.game_result_open(&r, .Win, "Victory")
    testing.expect(t, engine.game_result_line(&r, string(buf[:])))
    buf[6] = '0' // copied, not referenced
    testing.expect_value(t, engine.game_result_line_text(&r, 0), "Frags 99")
    testing.expect_value(t, engine.game_result_headline(&r), "Victory")
    for i in 1 ..< engine.GAME_RESULT_MAX_LINES { testing.expect(t, engine.game_result_line(&r, "x")) }
    testing.expect(t, !engine.game_result_line(&r, "one too many"))
    items := engine.game_result_items(&r)
    testing.expect_value(t, len(items), 3)
    testing.expect_value(t, items[0].label, "Play again")
    testing.expect_value(t, items[1].label, "Title")
    testing.expect_value(t, items[2].label, "Quit")

    // fire held through the end of the round: no choice; confirm held on
    // open is ignored until released
    engine.input_script_frame(&input)
    engine.input_script_hold(&controls, &input, "menu_confirm")
    choice, handled, _ = engine.game_result_update(&r, &input, &controls)
    testing.expect(t, handled)
    testing.expect_value(t, choice, engine.Game_Result_Choice.None)
    engine.input_script_frame(&input)
    choice, _, _ = engine.game_result_update(&r, &input, &controls) // released
    testing.expect_value(t, choice, engine.Game_Result_Choice.None)
    engine.input_script_frame(&input)
    engine.input_script_hold(&controls, &input, "menu_confirm")
    choice, _, _ = engine.game_result_update(&r, &input, &controls)
    testing.expect_value(t, choice, engine.Game_Result_Choice.Play_Again)
    testing.expect(t, !r.open)

    // down to Title, confirm
    engine.game_result_open(&r, .Lose, "Defeat")
    script := [?]string{"", "menu_down", "", "menu_confirm"}
    for step in script {
        engine.input_script_frame(&input)
        if len(step) > 0 { engine.input_script_hold(&controls, &input, step) }
        choice, _, _ = engine.game_result_update(&r, &input, &controls)
    }
    testing.expect_value(t, choice, engine.Game_Result_Choice.Title)
    // Back is Title too; Quit only from its row and the screen stays open
    engine.game_result_open(&r, .Draw, "Draw")
    script2 := [?]string{"", "menu_back"}
    for step in script2 {
        engine.input_script_frame(&input)
        if len(step) > 0 { engine.input_script_hold(&controls, &input, step) }
        choice, _, _ = engine.game_result_update(&r, &input, &controls)
    }
    testing.expect_value(t, choice, engine.Game_Result_Choice.Title)
    engine.game_result_open(&r, .Draw, "Draw")
    script3 := [?]string{"", "menu_up", "", "menu_confirm"}
    for step in script3 {
        engine.input_script_frame(&input)
        if len(step) > 0 { engine.input_script_hold(&controls, &input, step) }
        choice, _, _ = engine.game_result_update(&r, &input, &controls)
    }
    testing.expect_value(t, choice, engine.Game_Result_Choice.Quit)
    testing.expect(t, r.open)

    // the draw call builds commands without touching the menu state
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    engine.ui_hud_begin(&ui)
    engine.game_result_draw(&r, &ui, {640, 360}, 1.5)
    cmds := engine.ui_end(&ui)
    testing.expect(t, len(cmds) > 10)
}

// Scripted input reaches actions and axes through the game's own bindings.
@(test)
test_input_script :: proc(t: ^testing.T) {
    m: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&m)
    engine.input_action_map_load_text(&m, GAME_FLOW_TEST_CONTROLS)
    input: engine.InputState
    engine.input_script_frame(&input)
    testing.expect(t, engine.input_script_hold(&m, &input, "jump"))
    testing.expect(t, engine.input_script_hold(&m, &input, "fire")) // a mouse button
    testing.expect(t, engine.input_script_hold(&m, &input, "brake")) // a pad direction (trigger)
    testing.expect(t, !engine.input_script_hold(&m, &input, "nothing"))
    testing.expect(t, engine.input_action_pressed(&m, &input, "jump"))
    testing.expect(t, engine.input_action_held(&m, &input, "fire"))
    testing.expect(t, engine.input_action_held(&m, &input, "brake"))
    engine.input_script_frame(&input)
    engine.input_script_hold(&m, &input, "jump")
    testing.expect(t, engine.input_action_held(&m, &input, "jump"))
    testing.expect(t, !engine.input_action_pressed(&m, &input, "jump")) // held, not a new press
    testing.expect(t, !engine.input_action_held(&m, &input, "fire"))    // released
    // a pad axis reads back the scripted value through the deadzone
    engine.input_script_frame(&input)
    testing.expect(t, engine.input_script_axis(&m, &input, "steer", 0.6))
    testing.expect(t, abs(engine.input_axis_value(&m, &input, "steer") - 0.6) < 1e-4)
    engine.input_script_frame(&input)
    testing.expect(t, engine.input_script_axis(&m, &input, "steer", -1))
    testing.expect(t, abs(engine.input_axis_value(&m, &input, "steer") + 1) < 1e-4)
    // a scaled pad source: value / scale
    engine.input_script_frame(&input)
    engine.input_script_axis(&m, &input, "look_x", 1)
    testing.expect(t, abs(engine.input_axis_value(&m, &input, "look_x") - 1) < 1e-4)
    // keys only: the side's action is held
    engine.input_script_frame(&input)
    testing.expect(t, engine.input_script_axis(&m, &input, "turn", -1))
    testing.expect(t, engine.input_action_held(&m, &input, "left"))
    testing.expect_value(t, engine.input_axis_value(&m, &input, "turn"), f32(-1))
    // the mouse
    engine.input_script_frame(&input)
    engine.input_script_mouse(&input, 250, 0)
    testing.expect(t, abs(engine.input_axis_value(&m, &input, "look_x") - 1) < 1e-4)
    engine.input_script_frame(&input)
    testing.expect_value(t, engine.input_axis_value(&m, &input, "look_x"), f32(0))
}
