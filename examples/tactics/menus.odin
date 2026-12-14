package tactics

// Shared production menus. Settings and every gameplay/menu binding live in
// the starter's own per-user data folder; deterministic shots use defaults.

import ve "voidengine:core"

REBINDABLE := [?]string{"select", "end_phase"}

menu_setup :: proc(g: ^Game, load_settings: bool, page: ve.Game_Menu_Page) {
    data_dir := ve.game_data_dir("voidengine", "tactics")
    ve.game_menu_init(&g.menu, TITLE, data_dir, &g.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&g.menu, nil, g.e.window) }
    ve.game_menu_open(&g.menu, page)
}

// Consume open and closing frames so confirm / pause never selects or ends a phase.
menu_update :: proc(g: ^Game) -> bool {
    res := ve.game_menu_update(&g.menu, &g.e.input, 1, nil, g.e.window)
    if res.quit { g.e.running = false }
    return res.handled
}
