package fighter

// Menus and bindings belong to local play, never to Match or rollback state.

import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
p1_left: A PAD_DPAD_LEFT
p1_right: D PAD_DPAD_RIGHT
p1_up: W PAD_DPAD_UP
p1_down: S PAD_DPAD_DOWN
p1_punch: F PAD_X
p1_kick: G PAD_B
p2_left: LEFT
p2_right: RIGHT
p2_up: UP
p2_down: DOWN
p2_punch: K
p2_kick: L
reset: R
pause: ESCAPE PAD_START
` + ve.UI_MENU_CONTROLS_DEFAULT

REBINDABLE := [?]string{
    "p1_left", "p1_right", "p1_up", "p1_down", "p1_punch", "p1_kick",
    "p2_left", "p2_right", "p2_up", "p2_down", "p2_punch", "p2_kick", "reset",
}

local_menu_setup :: proc(l: ^Local, window: ^SDL.Window, load_settings: bool, page: ve.Game_Menu_Page) {
    ve.input_action_map_load_text(&l.controls, CONTROLS)
    data_dir := load_settings ? ve.game_data_dir("voidengine", "fighter") : "" // shots never create the player\'s folder
    ve.ui_init(&l.ui)
    ve.game_menu_init(&l.menu, TITLE, data_dir, &l.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&l.menu, &sfx.mixer, window) }
    ve.game_menu_open(&l.menu, page)
}

local_menu_update :: proc(l: ^Local, e: ^ve.Engine) -> bool {
    res := ve.game_menu_update(&l.menu, &e.input, 1, &sfx.mixer, e.window)
    if res.changed { ve.audio_mixer_apply(sfx.audio, &sfx.mixer) } // volumes apply while the menu is open
    if res.quit { e.running = false }
    return res.handled
}

local_menu_draw :: proc(l: ^Local, ren: ^SDL.Renderer) {
    if !l.menu.open { return }
    ve.ui_hud_begin(&l.ui)
    ve.game_menu_draw(&l.menu, &l.ui, {SW, SH}, 1.5)
    ve.ui_draw_sdl(ve.ui_end(&l.ui), ren)
}

local_menu_shutdown :: proc(l: ^Local) {
    ve.ui_destroy(&l.ui)
    ve.input_action_map_destroy(&l.controls)
}

shot_menu_draw :: proc(ren: ^SDL.Renderer, page: ve.Game_Menu_Page) {
    l: Local
    local_menu_setup(&l, nil, false, page)
    local_menu_draw(&l, ren)
    local_menu_shutdown(&l)
}
