package __NAME__

// Title, pause, settings and controls menus (the engine's ve.Ui_Menu). The
// game starts on the title page; the "pause" action (Esc / pad Start) opens
// the pause page. While a menu is open the simulation does not step, nor on
// the frame that closes it (the press that starts play never also jumps).
// Menu keys are the menu_* actions in CONTROLS (ve.ui_menu_nav_actions;
// Enter / pad A confirm, Space does not). Settings
// (volumes, fullscreen) apply at once; they and the controls (REBINDABLE in
// main.odin, "press a key" through ve.input_action_capture) are kept in
// settings.cfg / controls.cfg in the per-user data dir (ve.game_settings_*).
// Add pages to Page and items to menu_items.

import "core:strings"
import ve "voidengine:core"

Page :: enum { Title, Pause, Settings, Controls }

menu_open :: proc(g: ^Game, page: Page) {
    ve.ui_menu_open(&g.menu, int(page))
    g.in_menu = true
    g.capturing = -1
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
            ve.ui_menu_action("Controls"),
            ve.ui_menu_back())
    case .Controls:
        for name, i in REBINDABLE {
            prompt := ve.input_axis_find(&g.controls, name) != nil ? "Push a stick or move the mouse (Esc cancels)" : "Press a key, button or mouse button (Esc cancels)"
            detail := g.capturing == i ? prompt : ve.input_action_binding_text(&g.controls, name)
            append(&items, ve.ui_menu_action(action_label(name), detail))
        }
        append(&items, ve.ui_menu_action("Reset to defaults"), ve.ui_menu_back())
    }
    return items[:]
}

// "move_left" -> "Move left"
action_label :: proc(name: string) -> string {
    if len(name) == 0 { return name }
    l, _ := strings.replace_all(name, "_", " ", context.temp_allocator)
    return strings.concatenate({strings.to_upper(l[:1], context.temp_allocator), l[1:]}, context.temp_allocator)
}

menu_title :: proc(g: ^Game) -> string {
    switch Page(ve.ui_menu_page(&g.menu)) {
    case .Title: return TITLE
    case .Pause: return "Paused"
    case .Settings: return "Settings"
    case .Controls: return "Controls"
    }
    return ""
}

settings_load :: proc(g: ^Game) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "__NAME__") }
    g.settings, _ = ve.game_settings_load(g.data_dir, &g.controls) // CONTROLS must be loaded first
    ve.game_settings_apply_audio(g.settings, &g.mixer)
    ve.game_settings_apply_window(g.settings, g.e.window)
}

// One frame of menu input. Returns true while a menu is open and on the frame
// it closes (the caller skips the simulation step). view_scale: window pixels
// per menu unit.
menu_update :: proc(g: ^Game, view_scale: f32) -> bool {
    e := g.e
    if !g.in_menu {
        if ve.input_action_pressed(&g.controls, &e.input, "pause") { menu_open(g, .Pause); return true }
        return false
    }
    // "press a key": the next key or pad button pressed becomes the binding
    if g.capturing >= 0 {
        res, _ := ve.input_action_capture(&g.controls, &e.input, REBINDABLE[g.capturing])
        if res != .Waiting {
            g.capturing = -1
            ve.audio_mixer_play(&e.audio, &g.mixer, "click_0", .Ui, 0.5)
        }
        return true
    }
    nav := ve.ui_menu_nav_actions(&e.input, &g.controls, ve.UI_MENU_ACTIONS_DEFAULT, view_scale)
    items := menu_items(g)
    ev := ve.ui_menu_step(&g.menu, items, nav)
    if nav.up || nav.down || ev.kind != .None { ve.audio_mixer_play(&e.audio, &g.mixer, "click_0", .Ui, 0.5) }
    page := Page(ve.ui_menu_page(&g.menu))
    #partial switch ev.kind {
    case .Change:
        ve.game_settings_apply_audio(g.settings, &g.mixer)
        ve.game_settings_apply_window(g.settings, e.window)
    case .Activate:
        switch page {
        case .Title, .Pause:
            switch ev.item {
            case 0: g.in_menu = false
            case 1: ve.ui_menu_push(&g.menu, int(Page.Settings))
            case 2: e.running = false
            }
        case .Settings: ve.ui_menu_push(&g.menu, int(Page.Controls))
        case .Controls:
            if ev.item < len(REBINDABLE) {
                g.capturing = ev.item
            } else { // reset: the defaults from CONTROLS
                ve.input_action_map_destroy(&g.controls)
                ve.input_action_map_load_text(&g.controls, CONTROLS)
            }
        }
    case .Back:
        switch page {
        case .Settings, .Controls:
            ve.game_settings_save(g.data_dir, g.settings, &g.controls)
            ve.ui_menu_pop(&g.menu)
        case .Pause: g.in_menu = false
        case .Title:
        }
    }
    return true // open, or closed by this frame's press
}

menu_draw :: proc(g: ^Game, ui: ^ve.Ui, screen: [2]f32, scale: f32) {
    if !g.in_menu { return }
    style := ve.UI_MENU_STYLE_DEFAULT
    style.scale = scale
    page := Page(ve.ui_menu_page(&g.menu))
    if page == .Title { style.shade[3] = 170 }
    if page == .Controls { style.scale *= 0.8 } // a longer list
    ve.ui_menu_draw(ui, &g.menu, menu_title(g), menu_items(g), screen, style)
}
