package topdown_rpg

// Title, pause, settings and controls from the engine's shared Game_Menu.
// Settings and every gameplay/menu binding live in this starter's own per-user
// data folder; deterministic shots use defaults and never create that folder.

import ve "voidengine:core"

Page :: ve.Game_Menu_Page

// "pause" stays on Esc / pad Start so the menu is always reachable; the move
// axes follow the rebindable left / right / up / down actions.
REBINDABLE := [?]string{"left", "right", "up", "down", "attack", "dash", "talk", "save", "load", "ability_1", "ability_2", "ability_3", "drink", "inventory", "journal"}

menu_init :: proc(g: ^Game) {
    ve.game_menu_init(&g.menu, TITLE, g.data_dir, &g.controls, CONTROLS, REBINDABLE[:])
    ve.game_menu_enable_language(&g.menu) // Settings: Language and a text sample (game_text.odin)
    ve.game_menu_enable_touch(&g.menu)    // Settings: Touch controls Auto / On / Off (touch.odin)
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

// The menu slides and fades in when it opens and its cursor row pulses
// (tweens in kit_ui.odin).
menu_draw :: proc(g: ^Game, ui: ^ve.Ui, screen: [2]f32, scale: f32) {
    k := &g.kit
    st := ve.UI_MENU_STYLE_DEFAULT
    st.offset.y = k.menu_y
    p := 0.35 * clamp(k.pulse, 0, 1)
    for i in 0 ..< 3 { st.accent[i] = u8(f32(st.accent[i]) * (1 - p) + 255 * p) }
    first := len(ui.cmds)
    ve.game_menu_draw(&g.menu, ui, screen, scale, st)
    if k.menu_a < 1 { ve.ui_cmds_fade(ui, first, k.menu_a) }
}
