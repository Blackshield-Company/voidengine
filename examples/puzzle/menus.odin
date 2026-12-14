package puzzle

// Title, pause, settings and controls. The board never advances on a menu
// input frame, including the frame that closes a menu.

import engine "voidengine:core"

CONTROLS :: `
select: MOUSE_LEFT
pause: ESCAPE PAD_START
` + engine.UI_MENU_CONTROLS_DEFAULT

REBINDABLE := [?]string{"select"}

puzzle_controls: engine.Input_Action_Map
puzzle_menu: engine.Game_Menu

puzzle_menu_setup :: proc(e: ^engine.Engine, load_settings: bool, page: engine.Game_Menu_Page) {
    engine.input_action_map_load_text(&puzzle_controls, CONTROLS)
    data_dir := engine.game_data_dir("voidengine", "voidengine-puzzle")
    engine.game_menu_init(&puzzle_menu, TITLE, data_dir, &puzzle_controls, CONTROLS, REBINDABLE[:])
    if load_settings { engine.game_menu_load(&puzzle_menu, nil, e.window) }
    engine.game_menu_open(&puzzle_menu, page)
}

puzzle_menu_update :: proc(e: ^engine.Engine) -> bool {
    res := engine.game_menu_update(&puzzle_menu, &e.input, 1, nil, e.window)
    if res.quit { e.running = false }
    return res.handled
}

puzzle_menu_shutdown :: proc() {
    engine.input_action_map_destroy(&puzzle_controls)
    puzzle_menu = {}
    if hud_ready {
        engine.ui_destroy(&hud_ui)
        hud_ready = false
    }
}
