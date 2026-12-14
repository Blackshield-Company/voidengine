package topdown_rpg

// Title, pause, settings and controls from the engine's shared Game_Menu.
// Settings and every gameplay/menu binding live in this starter's own per-user
// data folder; deterministic shots use defaults and never create that folder.

import ve "voidengine:core"

Page :: ve.Game_Menu_Page

// "pause" stays on Esc / pad Start so the menu is always reachable; the move
// axes follow the rebindable left / right / up / down actions.
REBINDABLE := [?]string{"left", "right", "up", "down", "attack", "dash", "talk", "save", "load"}

menu_init :: proc(g: ^Game) {
    ve.game_menu_init(&g.menu, TITLE, g.data_dir, &g.controls, CONTROLS, REBINDABLE[:])
}

menu_open :: proc(g: ^Game, page: Page) {
    ve.game_menu_open(&g.menu, page)
}

settings_load :: proc(g: ^Game) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", APP_ID) }
    menu_init(g)
    ve.game_menu_load(&g.menu, &g.mixer, g.e.window) // CONTROLS was loaded first
}

// Consume open, close and release frames so confirm / pause never attacks or
// dashes. Settings apply to the mixer while the page is open.
menu_update :: proc(g: ^Game, view_scale: f32) -> bool {
    res := ve.game_menu_update(&g.menu, &g.e.input, view_scale, &g.mixer, g.e.window)
    if res.changed { ve.audio_mixer_apply(&g.e.audio, &g.mixer) }
    if res.click { sound(g, "click_0", .Ui, 0.5) }
    if res.quit { g.e.running = false }
    return res.handled
}

menu_draw :: proc(g: ^Game, ui: ^ve.Ui, screen: [2]f32, scale: f32) {
    ve.game_menu_draw(&g.menu, ui, screen, scale)
}
