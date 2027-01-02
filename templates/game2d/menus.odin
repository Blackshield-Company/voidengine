package __NAME__

// Title, pause, settings and controls from the engine's shared Game_Menu.
// CONTROLS and REBINDABLE live in main.odin; the helper adds the menu_* rows,
// loads and saves settings.cfg / controls.cfg in the per-user data folder and
// consumes opening, closing and release frames so menu input never jumps.

import ve "voidengine:core"

Page :: ve.Game_Menu_Page

menu_init :: proc(g: ^Game) {
    ve.game_menu_init(&g.menu, TITLE, g.data_dir, &g.controls, CONTROLS, REBINDABLE[:])
}

menu_open :: proc(g: ^Game, page: Page) {
    ve.game_menu_open(&g.menu, page)
}

settings_load :: proc(g: ^Game) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "__NAME__") }
    menu_init(g)
    ve.game_menu_load(&g.menu, &g.mixer, g.e.window) // CONTROLS was loaded first
}

// True while a menu is open and on the frames it opens, closes or releases a
// press. The caller skips simulation for all of them.
menu_update :: proc(g: ^Game, view_scale: f32) -> bool {
    res := ve.game_menu_update(&g.menu, &g.e.input, view_scale, &g.mixer, g.e.window)
    if res.changed { ve.audio_mixer_apply(&g.e.audio, &g.mixer) } // volume sliders drive live sound
    if res.click { ve.audio_mixer_play(&g.e.audio, &g.mixer, "click_0", .Ui, 0.5) }
    if res.quit { g.e.running = false }
    return res.handled
}

menu_draw :: proc(g: ^Game, ui: ^ve.Ui, screen: [2]f32, scale: f32) {
    ve.game_menu_draw(&g.menu, ui, screen, scale)
}
