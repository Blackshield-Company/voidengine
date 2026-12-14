package crpg3d

// Title, pause, settings and controls from the engine's shared Game_Menu.
// Number choices are shared by dialogue and party selection, keeping every
// listed binding useful without duplicating the same physical commands.

import ve "voidengine:core"

Page :: ve.Game_Menu_Page

CONTROLS :: `
pan_left: A
pan_right: D
pan_up: W
pan_down: S
turn_left: Q
turn_right: E
select: MOUSE_LEFT
advance: SPACE
toggle_pause: SPACE
end_turn: RETURN KP_ENTER
auto_turn: T
choice_1: NUM1
choice_2: NUM2
choice_3: NUM3
choice_4: NUM4
pause: ESCAPE PAD_START
axis camera_x: -pan_left +pan_right PAD_LEFTX
axis camera_y: -pan_down +pan_up -PAD_LEFTY
axis camera_zoom: MOUSE_WHEEL
` + ve.UI_MENU_CONTROLS_DEFAULT

// The pause action stays on Esc / pad Start so the menu is always reachable.
// Camera directions rebind their digital sources; the axes rebind stick/mouse.
REBINDABLE := [?]string{
    "pan_left", "pan_right", "pan_up", "pan_down", "turn_left", "turn_right",
    "select", "advance", "toggle_pause", "end_turn", "auto_turn",
    "choice_1", "choice_2", "choice_3", "choice_4",
    "camera_x", "camera_y", "camera_zoom",
}

menu_setup :: proc(g: ^Game, load_settings: bool) {
    data_dir := load_settings ? ve.game_data_dir("voidengine", "crpg3d") : "" // shots never create the player\'s folder
    ve.game_menu_init(&g.menu, TITLE, data_dir, &g.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&g.menu, &sfx.mixer, g.e.window) }
}

menu_open :: proc(g: ^Game, page: Page) {
    ve.game_menu_open(&g.menu, page)
}

// Open and closing frames are consumed so they never also advance play or AI.
menu_update :: proc(g: ^Game) -> bool {
    res := ve.game_menu_update(&g.menu, &g.e.input, 1, &sfx.mixer, g.e.window)
    if res.changed { ve.audio_mixer_apply(sfx.audio, &sfx.mixer) } // volumes apply while the menu is open
    if res.quit { g.e.running = false }
    return res.handled
}

menu_draw :: proc(g: ^Game, ui: ^ve.Ui, screen: [2]f32, scale: f32) {
    ve.game_menu_draw(&g.menu, ui, screen, scale)
}
