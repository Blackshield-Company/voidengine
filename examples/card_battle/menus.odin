package card_battle

// Shared production menus. Settings and every gameplay/menu binding live in
// the starter's own per-user data folder; deterministic shots use defaults.

import ve "voidengine:core"

REBINDABLE := [?]string{"pointer", "confirm", "end_turn", "target_next", "skip_reward", "save", "load", "card_1", "card_2", "card_3", "card_4", "card_5", "card_6", "card_7", "card_8", "card_9"}

menu_setup :: proc(g: ^Game, load_settings: bool, page: ve.Game_Menu_Page) {
    if load_settings && len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "card_battle") }
    ve.game_menu_init(&g.menu, TITLE, g.data_dir, &g.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&g.menu, &sfx.mixer, g.e.window) }
    ve.game_menu_open(&g.menu, page)
}

// Escape first cancels targeting; pad Start always opens the pause page.
// Consume open and closing frames so menu input never plays a card.
menu_update :: proc(g: ^Game) -> bool {
    if !g.menu.open && g.selected >= 0 && ve.input_is_key_pressed(&g.e.input, .ESCAPE) {
        g.selected = -1
        g.menu.wait_release = true // cancelling must not also open Pause in a catch-up update
        return true
    }
    res := ve.game_menu_update(&g.menu, &g.e.input, 1, &sfx.mixer, g.e.window)
    if res.changed { ve.audio_mixer_apply(sfx.audio, &sfx.mixer) } // volumes apply while the menu is open
    if res.quit { g.e.running = false }
    return res.handled
}
