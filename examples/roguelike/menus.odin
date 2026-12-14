package roguelike

// Window-owned menus: no menu or binding state is part of the dungeon save.

import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
left: LEFT H KP_4 PAD_DPAD_LEFT
right: RIGHT L KP_6 PAD_DPAD_RIGHT
up: UP K KP_8 PAD_DPAD_UP
down: DOWN J KP_2 PAD_DPAD_DOWN
up_left: Y KP_7
up_right: U KP_9
down_left: B KP_1
down_right: N KP_3
wait: PERIOD KP_5 PAD_X
quaff: Q PAD_Y
save: F5
load: F9
new_dungeon: RETURN KP_ENTER PAD_A
pause: ESCAPE PAD_START
` + ve.UI_MENU_CONTROLS_DEFAULT

REBINDABLE := [?]string{
    "left", "right", "up", "down", "up_left", "up_right", "down_left", "down_right",
    "wait", "quaff", "save", "load", "new_dungeon",
}

window_menu_setup :: proc(w: ^Window_Game, window: ^SDL.Window, load_settings: bool, page: ve.Game_Menu_Page) {
    ve.input_action_map_load_text(&w.controls, CONTROLS)
    if load_settings && len(w.data_dir) == 0 { w.data_dir = ve.game_data_dir("voidengine", "roguelike") }
    ve.ui_init(&w.ui)
    ve.game_menu_init(&w.menu, TITLE, w.data_dir, &w.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&w.menu, &sfx.mixer, window) }
    ve.game_menu_open(&w.menu, page)
}

window_menu_update :: proc(w: ^Window_Game, e: ^ve.Engine) -> bool {
    res := ve.game_menu_update(&w.menu, &e.input, 1, &sfx.mixer, e.window)
    if res.changed { ve.audio_mixer_apply(sfx.audio, &sfx.mixer) } // volumes apply while the menu is open
    if res.quit { e.running = false }
    return res.handled
}

window_menu_draw :: proc(w: ^Window_Game, ren: ^SDL.Renderer) {
    if !w.menu.open { return }
    ve.ui_hud_begin(&w.ui)
    ve.game_menu_draw(&w.menu, &w.ui, {SW, SH}, 1.5)
    ve.ui_draw_sdl(ve.ui_end(&w.ui), ren)
}

window_menu_shutdown :: proc(w: ^Window_Game) {
    ve.ui_destroy(&w.ui)
    ve.input_action_map_destroy(&w.controls)
}

shot_menu_draw :: proc(ren: ^SDL.Renderer, page: ve.Game_Menu_Page) {
    w: Window_Game
    window_menu_setup(&w, nil, false, page)
    window_menu_draw(&w, ren)
    window_menu_shutdown(&w)
}
