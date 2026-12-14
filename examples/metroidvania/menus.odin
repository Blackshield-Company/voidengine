package metroidvania

// Shared production menus. Settings and every gameplay/menu binding live in
// the starter's own per-user data folder; deterministic shots use defaults.

import ve "voidengine:core"

REBINDABLE := [?]string{"left", "right", "jump", "dash", "map", "save", "load"}

menu_setup :: proc(g: ^Game, load_settings: bool, page: ve.Game_Menu_Page) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "metroidvania") }
    ve.game_menu_init(&g.menu, TITLE, g.data_dir, &g.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&g.menu, nil, g.e.window) }
    ve.game_menu_open(&g.menu, page)
}

// Consume open and closing frames so confirm / pause never jumps or dashes.
menu_update :: proc(g: ^Game) -> bool {
    res := ve.game_menu_update(&g.menu, &g.e.input, 1, nil, g.e.window)
    if res.quit { g.e.running = false }
    return res.handled
}
