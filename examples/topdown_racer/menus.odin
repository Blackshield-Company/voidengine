package topdown_racer

// Shared production menus. Settings and every gameplay/menu binding live in
// the starter's own per-user data folder; deterministic shots use defaults.

import ve "voidengine:core"

REBINDABLE := [?]string{"throttle", "brake", "left", "right", "handbrake", "restart"}

menu_setup :: proc(g: ^Game, load_settings: bool, page: ve.Game_Menu_Page) {
    data_dir := load_settings ? ve.game_data_dir("voidengine", "topdown_racer") : "" // shots never create the player\'s folder
    ve.game_menu_init(&g.menu, TITLE, data_dir, &g.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&g.menu, &sfx.mixer, g.e.window) }
    ve.game_menu_open(&g.menu, page)
}

// Consume open and closing frames so confirm / pause never drives or restarts.
menu_update :: proc(g: ^Game) -> bool {
    res := ve.game_menu_update(&g.menu, &g.e.input, 1, &sfx.mixer, g.e.window)
    if res.changed { ve.audio_mixer_apply(sfx.audio, &sfx.mixer) } // volumes apply while the menu is open
    if res.quit { g.e.running = false }
    return res.handled
}
