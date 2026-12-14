package visual_novel

// Shared production menus. Settings and every gameplay/menu binding live in
// the starter's own per-user data folder; deterministic shots use defaults.

import ve "voidengine:core"

REBINDABLE := [?]string{"advance", "select", "choice_up", "choice_down", "choice_1", "choice_2", "choice_3", "choice_4", "backlog", "save", "load"}

menu_setup :: proc(g: ^Game, load_settings: bool, page: ve.Game_Menu_Page) {
    data_dir := ve.game_data_dir("voidengine", "visual_novel")
    ve.game_menu_init(&g.menu, TITLE, data_dir, &g.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&g.menu, nil, g.e.window) }
    ve.game_menu_open(&g.menu, page)
}

// Backlog has first claim on pause. Consume open and closing frames so the
// press that closes a page never advances the story or chooses a response.
menu_update :: proc(g: ^Game) -> bool {
    if g.backlog && !g.menu.open && ve.input_action_pressed(&g.controls, &g.e.input, "pause") {
        g.backlog = false
        g.menu.wait_release = true // the same Escape must not also open Pause in a catch-up update
        return true
    }
    res := ve.game_menu_update(&g.menu, &g.e.input, 1, nil, g.e.window)
    if res.quit { g.e.running = false }
    return res.handled
}
