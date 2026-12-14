package tactics3d

// Title, pause, settings and controls from the engine's shared Game_Menu.
// Gameplay and menu bindings live in the same map and are saved together.
// Deterministic shots keep these defaults; only interactive play loads them.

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
next_unit: TAB
overwatch: O
grenade: G
end_phase: RETURN KP_ENTER
pause: ESCAPE PAD_START
axis camera_x: -pan_left +pan_right PAD_LEFTX
axis camera_y: -pan_down +pan_up -PAD_LEFTY
axis camera_zoom: MOUSE_WHEEL
` + ve.UI_MENU_CONTROLS_DEFAULT

// The pause action stays on Esc / pad Start so the menu is always reachable.
// Camera directions rebind their digital sources; the axes rebind stick/mouse.
REBINDABLE := [?]string{
    "pan_left", "pan_right", "pan_up", "pan_down", "turn_left", "turn_right",
    "select", "next_unit", "overwatch", "grenade", "end_phase",
    "camera_x", "camera_y", "camera_zoom",
}

menu_setup :: proc(g: ^Game, load_settings: bool) {
    data_dir := ve.game_data_dir("voidengine", "tactics3d")
    ve.game_menu_init(&g.menu, TITLE, data_dir, &g.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&g.menu, nil, g.e.window) }
}

menu_open :: proc(g: ^Game, page: Page) {
    ve.game_menu_open(&g.menu, page)
}

// Open and closing frames are consumed so they never also command the squad.
menu_update :: proc(g: ^Game) -> bool {
    res := ve.game_menu_update(&g.menu, &g.e.input, 1, nil, g.e.window)
    if res.quit { g.e.running = false }
    return res.handled
}

menu_draw :: proc(g: ^Game, ui: ^ve.Ui, screen: [2]f32, scale: f32) {
    ve.game_menu_draw(&g.menu, ui, screen, scale)
}
