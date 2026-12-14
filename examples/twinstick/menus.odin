package twinstick

// Shared production menus. Settings and every gameplay/menu binding live in
// the starter's own per-user data folder; deterministic shots use defaults.

import ve "voidengine:core"

REBINDABLE := [?]string{"left", "right", "up", "down", "fire", "dash", "post", "lights", "move_x", "move_y", "aim_x", "aim_y"}

menu_setup :: proc(g: ^Game, load_settings: bool, page: ve.Game_Menu_Page) {
    data_dir := load_settings ? ve.game_data_dir("voidengine", "twinstick") : "" // shots never create the player\'s folder
    ve.game_menu_init(&g.menu, TITLE, data_dir, &g.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&g.menu, &sfx.mixer, g.e.window) }
    ve.game_menu_open(&g.menu, page)
}

// Consume open and closing frames so confirm / pause never fires or dashes.
menu_update :: proc(g: ^Game) -> bool {
    res := ve.game_menu_update(&g.menu, &g.e.input, 1, &sfx.mixer, g.e.window)
    if res.changed { ve.audio_mixer_apply(sfx.audio, &sfx.mixer) } // volumes apply while the menu is open
    if res.quit { g.e.running = false }
    return res.handled
}
