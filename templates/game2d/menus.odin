package __NAME__

// Title, pause and settings menus (the engine's ve.Ui_Menu). The game starts
// on the title page; the "pause" action (Esc / pad Start) opens the pause page.
// While a menu is open the simulation does not step. Settings (volumes,
// fullscreen) are applied at once and kept in settings.cfg in the per-user
// data dir (ve.game_settings_*). Add pages to Page and items to menu_items.

import ve "voidengine:core"

Page :: enum { Title, Pause, Settings }

menu_open :: proc(g: ^Game, page: Page) {
    ve.ui_menu_open(&g.menu, int(page))
    g.in_menu = true
}

menu_items :: proc(g: ^Game) -> []ve.Ui_Menu_Item {
    items := make([dynamic]ve.Ui_Menu_Item, context.temp_allocator)
    switch Page(ve.ui_menu_page(&g.menu)) {
    case .Title:
        append(&items, ve.ui_menu_action("Play"), ve.ui_menu_action("Settings"), ve.ui_menu_action("Quit"))
    case .Pause:
        append(&items, ve.ui_menu_action("Resume"), ve.ui_menu_action("Settings"), ve.ui_menu_action("Quit"))
    case .Settings:
        s := &g.settings
        append(&items,
            ve.ui_menu_slider("Master volume", &s.master, 0, 1, 0.1),
            ve.ui_menu_slider("Music", &s.music, 0, 1, 0.1),
            ve.ui_menu_slider("Effects", &s.sfx, 0, 1, 0.1),
            ve.ui_menu_toggle("Fullscreen", &s.fullscreen),
            ve.ui_menu_back())
    }
    return items[:]
}

menu_title :: proc(g: ^Game) -> string {
    switch Page(ve.ui_menu_page(&g.menu)) {
    case .Title: return TITLE
    case .Pause: return "Paused"
    case .Settings: return "Settings"
    }
    return ""
}

settings_load :: proc(g: ^Game) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "__NAME__") }
    g.settings, _ = ve.game_settings_load(g.data_dir)
    ve.game_settings_apply_audio(g.settings, &g.mixer)
    ve.game_settings_apply_window(g.settings, g.e.window)
}

// One frame of menu input. Returns true while a menu is open (the caller
// skips the simulation step). view_scale: window pixels per menu unit.
menu_update :: proc(g: ^Game, view_scale: f32) -> bool {
    e := g.e
    if !g.in_menu {
        if ve.input_action_pressed(&g.controls, &e.input, "pause") { menu_open(g, .Pause); return true }
        return false
    }
    nav := ve.ui_menu_nav_keys(&e.input, view_scale)
    items := menu_items(g)
    ev := ve.ui_menu_step(&g.menu, items, nav)
    if nav.up || nav.down || ev.kind != .None { ve.audio_mixer_play(&e.audio, &g.mixer, "click_0", .Ui, 0.5) }
    page := Page(ve.ui_menu_page(&g.menu))
    #partial switch ev.kind {
    case .Change:
        ve.game_settings_apply_audio(g.settings, &g.mixer)
        ve.game_settings_apply_window(g.settings, e.window)
    case .Activate:
        switch {
        case page == .Title && ev.item == 0, page == .Pause && ev.item == 0: g.in_menu = false
        case ev.item == 1: ve.ui_menu_push(&g.menu, int(Page.Settings))
        case ev.item == 2: e.running = false
        }
    case .Back:
        switch page {
        case .Settings:
            ve.game_settings_save(g.data_dir, g.settings)
            ve.ui_menu_pop(&g.menu)
        case .Pause: g.in_menu = false
        case .Title:
        }
    }
    return g.in_menu
}

menu_draw :: proc(g: ^Game, ui: ^ve.Ui, screen: [2]f32, scale: f32) {
    if !g.in_menu { return }
    style := ve.UI_MENU_STYLE_DEFAULT
    style.scale = scale
    if Page(ve.ui_menu_page(&g.menu)) == .Title { style.shade[3] = 170 }
    ve.ui_menu_draw(ui, &g.menu, menu_title(g), menu_items(g), screen, style)
}
