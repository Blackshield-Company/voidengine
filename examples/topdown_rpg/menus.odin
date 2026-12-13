package topdown_rpg

// Title, pause, settings and controls menus (the engine's ve.Ui_Menu), the
// same pages as templates/game2d. The window starts on the title page; the
// "pause" action (Esc / pad Start) opens the pause page, and quitting lives on
// those two pages (no key quits the game). While a menu is open the
// simulation does not step, and the frame that closes a menu does not step
// either, so the press that starts or resumes play never also swings or dashes.
// Menu keys come from the action map (the menu_* actions in CONTROLS, read by
// ve.ui_menu_nav_actions): Enter / pad A confirm, Space (dash) and J (attack)
// do not. Settings (volumes, fullscreen) apply at once; they and the controls
// (REBINDABLE, "press a key" through ve.input_action_capture) are kept in
// settings.cfg / controls.cfg in the per-user data dir (ve.game_settings_*).
// Add pages to Page and items to menu_items.

import "core:strings"
import ve "voidengine:core"

Page :: enum { Title, Pause, Settings, Controls }

// Actions players can rebind on the controls page. "pause" stays on Esc / pad
// Start so the menu is always reachable; the move axes follow left / right /
// up / down.
REBINDABLE := [?]string{"left", "right", "up", "down", "attack", "dash", "talk", "save", "load"}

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
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", APP_ID) }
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
        if ve.input_action_pressed(&g.controls, &e.input, "pause") { menu_open(g, .Pause); sound(g, "click_0", .Ui, 0.5); return true }
        return false
    }
    // "press a key": the next key or pad button pressed becomes the binding
    if g.capturing >= 0 {
        res, _ := ve.input_action_capture(&g.controls, &e.input, REBINDABLE[g.capturing])
        if res != .Waiting {
            g.capturing = -1
            sound(g, "click_0", .Ui, 0.5)
        }
        return true
    }
    nav := ve.ui_menu_nav_actions(&e.input, &g.controls, ve.UI_MENU_ACTIONS_DEFAULT, view_scale)
    items := menu_items(g)
    ev := ve.ui_menu_step(&g.menu, items, nav)
    if nav.up || nav.down || ev.kind != .None { sound(g, "click_0", .Ui, 0.5) }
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
    if page == .Title {
        // the title in large type above, the panel below it
        style.shade[3] = 150
        style.anchor, style.offset = .Center, {0, 34}
    }
    if page == .Controls { style.scale *= 0.8 } // a longer list
    ve.ui_menu_draw(ui, &g.menu, page == .Title ? "" : menu_title(g), menu_items(g), screen, style)
    if page == .Title {
        ts := ve.ui_text_size(ui, TITLE, scale * 2.4)
        ve.ui_text_scaled(ui, (screen.x - ts.x) / 2, screen.y * 0.16, TITLE, {240, 210, 150, 255}, scale * 2.4, ve.UI_HUD_SHADOW)
        hint := "Enter / pad A to choose  ·  Esc pauses in game"
        hs := ve.ui_text_size(ui, hint, scale * 0.8)
        ve.ui_text_scaled(ui, (screen.x - hs.x) / 2, screen.y - hs.y - 8, hint, {200, 204, 212, 220}, scale * 0.8, ve.UI_HUD_SHADOW)
    }
}
