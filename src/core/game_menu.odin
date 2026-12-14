package voidengine

// A ready-to-use Title / Pause / Settings / Controls flow for games and
// starters. Game_Menu owns only menu state; the action map, strings and slices
// passed to game_menu_init remain owned by the game. Load the game's default
// controls before game_menu_load so saved bindings can be merged over them.
//
// The Title page has Play / Settings / Controls / Quit. Pause has Resume /
// Settings / Controls / Title / Quit. Settings and controls are written next
// to the game's saves by game_settings_save. Menu navigation always goes
// through ui_menu_nav_actions, including the six menu_* rows on the Controls
// page, so players can rebind both gameplay and menu input.
//
// game_menu_update returns handled for every frame a menu is open, the frames
// it opens and closes and the frame that releases a menu press. A fixed-step
// game must skip simulation whenever handled is true; this prevents the press
// that opens, starts or resumes play from also becoming a gameplay action or
// being seen twice by fixed catch-up updates.

import "core:fmt"
import "core:strings"
import SDL "vendor:sdl2"

Game_Menu_Page :: enum u8 {
    Title,
    Pause,
    Settings,
    Controls,
}

GAME_MENU_ACTION_COUNT :: 6

Game_Menu :: struct {
    ui:               Ui_Menu,
    settings:         Game_Settings,
    title:            string,
    data_dir:         string,
    default_controls: string,
    pause_action:     string,
    rebindable:       []string, // gameplay actions and axes; menu_* rows are added automatically
    controls:         ^Input_Action_Map,
    nav_actions:      Ui_Menu_Actions,
    open:             bool,
    capturing:        int, // game_menu_control_name index, or -1
    items:            [GAME_MENU_MAX_ROWS]Ui_Menu_Item,
    item_count:       int,
    wait_release:     bool, // one physical menu press per render frame, including fixed catch-up updates
    quality_row:      bool, // Settings shows "Quality: Auto / Ultra / ... / Off" (game_menu_enable_quality)
    quality_choice:   int,  // R3D_QUALITY_CHOICES index, kept in step with settings
    language_row:     bool, // Settings shows "Language" and "Text sample" (game_menu_enable_language)
    language_choice:  int,  // Game_Lang, kept in step with settings.language
    controls_row:     int,  // item index of the Settings page's Controls row (built by game_menu_items)
    language_item:    int,  // item index of the Language row, -1 without it
    quality_item:     int,  // item index of the Quality row, -1 without it
    // genre Phase 2 rows (game_menu_enable_local_play / _split / _haptics / _touch / _calibration)
    local_row:        bool, // Title: "Local multiplayer" after Play (Game_Menu_Result.local_play)
    split_row:        bool, // Settings: Split screen Auto / Top-bottom / Side by side
    haptics_row:      bool, // Settings: Rumble on / off and its strength
    touch_row:        bool, // Settings: Touch controls Auto / On / Off
    calibrate_row:    bool, // Settings: Calibrate timing (Game_Menu_Result.calibrate)
    split_choice:     int,
    touch_choice:     int,
    split_names:      [3]string,
    touch_names:      [3]string,
    split_item, haptics_item, strength_item, touch_item, calibrate_item: int,
    title_keys:       [6]Game_Text_Key, // the Title page's rows, in order
    title_count:      int,
    // per-player bindings on the Controls page (game_menu_set_players): a
    // "Player" row picks Solo (controls) or a local player's own map
    players:          ^Input_Players,
    player_names:     [INPUT_MAX_PLAYERS + 1]string,
    edit_player:      int, // 0 = Solo, k = local player k
    player_item:      int, // item index of the Player row, -1 without it
}

Game_Menu_Result :: struct {
    handled:  bool, // skip simulation: open, opened / closed by input, or releasing a menu press
    opened:   bool,
    closed:   bool,
    to_title: bool, // Pause -> Title; reset game progress here when the game wants a fresh run
    quit:     bool,
    changed:  bool, // a setting or binding changed
    saved:    bool, // settings and controls were written while leaving a sub-page
    click:    bool, // a press moved the cursor, chose, changed or went back, opened Pause or ended a capture: play a UI click
    quality:  bool, // the Quality row changed settings.quality / quality_tier: reconfigure the governor (r3d_quality_auto_configure)
    language: bool, // the Language row changed settings.language (the menus already follow it)
    local_play: bool, // Title: Local multiplayer was chosen (the menu closed; open the join screen)
    calibrate:  bool, // Settings: Calibrate timing was chosen (the menu stays on Settings; show the calibration)
    haptics:    bool, // the Rumble rows changed settings.haptics / haptics_strength
}

// Initialise a menu over an action map that already holds default_controls.
// rebindable lists gameplay names; the six menu actions are listed after them.
// data_dir normally comes from game_data_dir("voidengine", APP_ID). No files
// are read until game_menu_load, and no page is opened until game_menu_open.
game_menu_init :: proc(m: ^Game_Menu, title, data_dir: string, controls: ^Input_Action_Map, default_controls: string, rebindable: []string) {
    m^ = {
        title = title,
        data_dir = data_dir,
        controls = controls,
        default_controls = default_controls,
        rebindable = rebindable,
        pause_action = "pause",
        nav_actions = UI_MENU_ACTIONS_DEFAULT,
        settings = GAME_SETTINGS_DEFAULT,
        capturing = -1,
        player_item = -1,
    }
}

// Title gets "Local multiplayer" after Play: choosing it closes the menu and
// sets Game_Menu_Result.local_play (the game shows its join screen,
// input_players_join_update / ui_join_screen_draw).
game_menu_enable_local_play :: proc(m: ^Game_Menu) { m.local_row = true }

// Settings gets "Split screen: Auto / Top / bottom / Side by side" (settings.split).
game_menu_enable_split :: proc(m: ^Game_Menu) {
    m.split_row = true
    m.split_choice = int(m.settings.split)
}

// Settings gets "Rumble" (on / off) and "Rumble strength" (settings.haptics,
// haptics_strength; input_haptics.odin).
game_menu_enable_haptics :: proc(m: ^Game_Menu) { m.haptics_row = true }

// Settings gets "Touch controls: Auto / On / Off" (settings.touch_controls).
game_menu_enable_touch :: proc(m: ^Game_Menu) {
    m.touch_row = true
    m.touch_choice = int(m.settings.touch_controls)
}

// Settings gets "Calibrate timing": choosing it sets Game_Menu_Result.calibrate
// (rhythm games show their tap-along calibration, rhythm.odin).
game_menu_enable_calibration :: proc(m: ^Game_Menu) { m.calibrate_row = true }

// The Controls page gets a "Player" row: Solo edits the menu's own controls,
// Player N edits that local player's map (on its own device; saved with
// input_players_save when the page closes). The players must outlive the menu.
game_menu_set_players :: proc(m: ^Game_Menu, players: ^Input_Players) {
    m.players = players
    m.edit_player = 0
}

// The map the Controls page edits now, and the input it captures from.
@(private = "file")
game_menu_edit_map :: proc(m: ^Game_Menu) -> ^Input_Action_Map {
    if m.players != nil && m.edit_player > 0 && m.edit_player <= INPUT_MAX_PLAYERS {
        p := &m.players.players[m.edit_player - 1]
        if p.joined { return &p.controls }
    }
    return m.controls
}

@(private = "file")
game_menu_player_rows :: proc(m: ^Game_Menu) -> int {
    return m.players != nil && input_players_count(m.players) > 0 ? 1 : 0
}

// Load settings.cfg and controls.cfg, then apply volumes and window mode.
// found is false when settings.cfg did not exist. The action map must already
// contain the game's defaults; new actions survive older controls files.
game_menu_load :: proc(m: ^Game_Menu, mixer: ^Audio_Mixer = nil, window: ^SDL.Window = nil) -> (found: bool) {
    m.settings, found = game_settings_load(m.data_dir, m.controls)
    m.quality_choice = r3d_quality_choice_from_settings(m.settings)
    m.language_choice = int(m.settings.language)
    m.split_choice = int(m.settings.split)
    m.touch_choice = int(m.settings.touch_controls)
    if mixer != nil { game_settings_apply_audio(m.settings, mixer) }
    game_settings_apply_window(m.settings, window)
    return
}

// Show a Quality row on the Settings page (3D games with the auto quality
// governor, quality_auto.odin): Auto, the six tiers, Off. A change sets
// settings.quality / quality_tier and Game_Menu_Result.quality.
game_menu_enable_quality :: proc(m: ^Game_Menu) {
    m.quality_row = true
    m.quality_choice = r3d_quality_choice_from_settings(m.settings)
}

// Show a Language row (English, Русский, Ελληνικά, Čeština) and a Text
// sample row on the Settings page; the shared menus and the result screen
// follow settings.language (game_text.odin). The text draws through the
// font chain of text.odin, so Cyrillic, Greek and Latin Extended need no
// font of the game's own.
game_menu_enable_language :: proc(m: ^Game_Menu) {
    m.language_row = true
    m.language_choice = int(m.settings.language)
}

// The menus' current language.
game_menu_lang :: proc "contextless" (m: ^Game_Menu) -> Game_Lang { return m.settings.language }

game_menu_save :: proc(m: ^Game_Menu) -> bool {
    return game_settings_save(m.data_dir, m.settings, m.controls)
}

game_menu_open :: proc(m: ^Game_Menu, page: Game_Menu_Page) {
    ui_menu_open(&m.ui, int(page))
    m.open = true
    m.capturing = -1
    m.wait_release = false
}

game_menu_close :: proc(m: ^Game_Menu) {
    m.open = false
    m.capturing = -1
    m.wait_release = false
}

game_menu_page :: proc(m: ^Game_Menu) -> Game_Menu_Page {
    return Game_Menu_Page(ui_menu_page(&m.ui))
}

// Parse the page names accepted by the starter --menu command-line option.
game_menu_page_from_string :: proc(name: string) -> (page: Game_Menu_Page, ok: bool) {
    switch name {
    case "title": return .Title, true
    case "pause": return .Pause, true
    case "settings": return .Settings, true
    case "controls": return .Controls, true
    }
    return .Title, false
}

// The six rebindable actions after a game's own rebindable list.
game_menu_action_name :: proc(index: int) -> string {
    switch index {
    case 0: return "menu_up"
    case 1: return "menu_down"
    case 2: return "menu_left"
    case 3: return "menu_right"
    case 4: return "menu_confirm"
    case 5: return "menu_back"
    }
    return ""
}

// Rows a page can hold. The Controls page scrolls (ui_menu_draw), so a game
// can list up to GAME_MENU_MAX_GAME_ACTIONS gameplay actions; past that the
// list is cut and the six menu rows still follow.
GAME_MENU_MAX_ROWS :: 128
GAME_MENU_MAX_GAME_ACTIONS :: GAME_MENU_MAX_ROWS - GAME_MENU_ACTION_COUNT - 2 // reset and Back

game_menu_control_count :: proc(m: ^Game_Menu) -> int {
    if m.edit_player > 0 { return min(len(m.rebindable), GAME_MENU_MAX_GAME_ACTIONS) } // a local player's map: gameplay only
    return min(len(m.rebindable), GAME_MENU_MAX_GAME_ACTIONS) + GAME_MENU_ACTION_COUNT
}

game_menu_control_name :: proc(m: ^Game_Menu, index: int) -> string {
    if index < 0 || index >= game_menu_control_count(m) { return "" }
    n := min(len(m.rebindable), GAME_MENU_MAX_GAME_ACTIONS) // longer lists are cut, the menu rows always follow
    if index < n { return m.rebindable[index] }
    return game_menu_action_name(index - n)
}

// Menu actions (menu_*) and gameplay actions are separate input contexts: a
// key may move the cursor in a menu and the hero in play.
game_menu_is_menu_action :: proc(name: string) -> bool { return strings.has_prefix(name, "menu_") }

// "move_left" -> "Move left". The returned string uses the allocator.
game_menu_action_label :: proc(name: string, allocator := context.temp_allocator) -> string {
    if len(name) == 0 { return name }
    l, _ := strings.replace_all(name, "_", " ", allocator)
    return strings.concatenate({strings.to_upper(l[:1], allocator), l[1:]}, allocator)
}

@(private = "file")
game_menu_add_item :: proc(m: ^Game_Menu, item: Ui_Menu_Item) {
    if m.item_count >= len(m.items) { return }
    m.items[m.item_count] = item
    m.item_count += 1
}

// Build the current page in storage owned by m. The item pointers refer to
// m.settings and remain valid until the next game_menu_init. Use the items in
// the same frame; rebuilding a page overwrites this slice.
game_menu_items :: proc(m: ^Game_Menu) -> []Ui_Menu_Item {
    m.item_count = 0
    L := m.settings.language
    T :: game_text
    switch game_menu_page(m) {
    case .Title:
        m.title_count = 0
        add_title :: proc(m: ^Game_Menu, k: Game_Text_Key) { m.title_keys[m.title_count] = k; m.title_count += 1 }
        add_title(m, .Play)
        if m.local_row { add_title(m, .Local_Play) }
        add_title(m, .Settings)
        add_title(m, .Controls)
        add_title(m, .Quit)
        for k in m.title_keys[:m.title_count] { game_menu_add_item(m, ui_menu_action(T(L, k))) }
    case .Pause:
        game_menu_add_item(m, ui_menu_action(T(L, .Resume)))
        game_menu_add_item(m, ui_menu_action(T(L, .Settings)))
        game_menu_add_item(m, ui_menu_action(T(L, .Controls)))
        game_menu_add_item(m, ui_menu_action(T(L, .Title)))
        game_menu_add_item(m, ui_menu_action(T(L, .Quit)))
    case .Settings:
        s := &m.settings
        game_menu_add_item(m, ui_menu_slider(T(L, .Master_Volume), &s.master, 0, 1, 0.1))
        game_menu_add_item(m, ui_menu_slider(T(L, .Music), &s.music, 0, 1, 0.1))
        game_menu_add_item(m, ui_menu_slider(T(L, .Effects), &s.sfx, 0, 1, 0.1))
        fs := ui_menu_toggle(T(L, .Fullscreen), &s.fullscreen)
        fs.on_off = {T(L, .On), T(L, .Off)}
        game_menu_add_item(m, fs)
        m.quality_item, m.language_item = -1, -1
        if m.quality_row {
            m.quality_item = m.item_count
            game_menu_add_item(m, ui_menu_choice(T(L, .Quality), &m.quality_choice, R3D_QUALITY_CHOICES[:]))
        }
        if m.language_row {
            m.language_item = m.item_count
            game_menu_add_item(m, ui_menu_choice(T(L, .Language), &m.language_choice, GAME_LANG_NAMES[:]))
            game_menu_add_item(m, ui_menu_action(T(L, .Text_Sample), T(L, .Sample), disabled = true))
        }
        m.split_item, m.haptics_item, m.strength_item, m.touch_item, m.calibrate_item = -1, -1, -1, -1, -1
        if m.split_row {
            m.split_names = {T(L, .Auto), T(L, .Top_Bottom), T(L, .Side_By_Side)}
            m.split_item = m.item_count
            game_menu_add_item(m, ui_menu_choice(T(L, .Split_Screen), &m.split_choice, m.split_names[:]))
        }
        if m.haptics_row {
            m.haptics_item = m.item_count
            hp := ui_menu_toggle(T(L, .Rumble), &s.haptics)
            hp.on_off = {T(L, .On), T(L, .Off)}
            game_menu_add_item(m, hp)
            m.strength_item = m.item_count
            game_menu_add_item(m, ui_menu_slider(T(L, .Rumble_Strength), &s.haptics_strength, 0, 1, 0.1))
        }
        if m.touch_row {
            m.touch_names = {T(L, .Auto), T(L, .On), T(L, .Off)}
            m.touch_item = m.item_count
            game_menu_add_item(m, ui_menu_choice(T(L, .Touch_Controls), &m.touch_choice, m.touch_names[:]))
        }
        if m.calibrate_row {
            m.calibrate_item = m.item_count
            detail := fmt.tprintf("%+.0f ms / %+.0f ms", s.audio_offset_ms, s.video_offset_ms)
            game_menu_add_item(m, ui_menu_action(T(L, .Calibrate), detail))
        }
        m.controls_row = m.item_count
        game_menu_add_item(m, ui_menu_action(T(L, .Controls)))
        game_menu_add_item(m, ui_menu_back(T(L, .Back)))
    case .Controls:
        m.player_item = -1
        if game_menu_player_rows(m) > 0 {
            n := 1
            m.player_names[0] = T(L, .Solo)
            for p, i in m.players.players {
                if !p.joined { continue }
                m.player_names[n] = fmt.tprintf("%s %d · %s", T(L, .Player), i + 1, input_device_name(p.device))
                n += 1
            }
            m.edit_player = clampv(m.edit_player, 0, n - 1)
            m.player_item = m.item_count
            game_menu_add_item(m, ui_menu_choice(T(L, .Player), &m.edit_player, m.player_names[:n]))
        }
        edit := game_menu_edit_map(m)
        for i in 0 ..< game_menu_control_count(m) {
            name := game_menu_control_name(m, i)
            prompt := input_axis_find(edit, name) != nil ? T(L, .Move_Stick) : T(L, .Press_Key)
            detail := m.capturing == i ? prompt : input_action_binding_text(edit, name)
            game_menu_add_item(m, ui_menu_action(game_menu_action_label(name), detail))
        }
        game_menu_add_item(m, ui_menu_action(T(L, .Reset_Defaults)))
        game_menu_add_item(m, ui_menu_back(T(L, .Back)))
    }
    return m.items[:m.item_count]
}

// Advance input by one frame. mixer and window are optional; when supplied,
// volume and fullscreen changes apply immediately. Settings and bindings save
// when a Settings or Controls page returns to its parent.
game_menu_update :: proc(m: ^Game_Menu, input: ^InputState, view_scale: f32 = 1, mixer: ^Audio_Mixer = nil, window: ^SDL.Window = nil) -> (res: Game_Menu_Result) {
    // engine_run may make several fixed updates for one render frame, with
    // exactly the same pressed edges. Do not let one press activate twice (or
    // open Pause and immediately Back out of it). Consume the release frame
    // too, including after the menu has closed.
    if m.wait_release {
        nav := ui_menu_nav_actions(input, m.controls, m.nav_actions, view_scale)
        res.handled = true
        if nav.up || nav.down || nav.left || nav.right || nav.confirm || nav.back || nav.click { return }
        m.wait_release = false
        return
    }
    if !m.open {
        if m.controls != nil && len(m.pause_action) > 0 && input_action_pressed(m.controls, input, m.pause_action) {
            game_menu_open(m, .Pause)
            m.wait_release = true
            res.handled, res.opened, res.click = true, true, true
        }
        return
    }
    res.handled = true // also when this frame closes the menu
    if m.capturing >= 0 {
        name := game_menu_control_name(m, m.capturing)
        edit := game_menu_edit_map(m)
        // a local player binds on its own device (its pad, not player 1's)
        cap_input := input
        view: InputState
        if edit != m.controls {
            view = input_device_view(input, m.players.players[m.edit_player - 1].device)
            if input_is_key_pressed(input, .ESCAPE) { view.keys[int(SDL.Scancode.ESCAPE)] = true } // Esc always cancels
            cap_input = &view
        }
        // a new binding is taken from other actions of its own context only:
        // binding a gameplay action to Up must not take Up from menu_up
        before := make([]Input_Action, len(edit.actions), context.temp_allocator)
        copy(before, edit.actions[:])
        capture, _ := input_action_capture(edit, cap_input, name)
        if capture == .Bound {
            mine := game_menu_is_menu_action(name)
            for &o, i in edit.actions[:min(len(before), len(edit.actions))] {
                if o.name == name || game_menu_is_menu_action(o.name) == mine { continue }
                o.keys, o.nkeys = before[i].keys, before[i].nkeys
                o.pads, o.npads = before[i].pads, before[i].npads
                o.mice, o.nmice = before[i].mice, before[i].nmice
            }
        }
        if capture != .Waiting {
            m.capturing = -1
            m.wait_release = true
            res.changed, res.click = true, true
        }
        return
    }

    nav := ui_menu_nav_actions(input, m.controls, m.nav_actions, view_scale)
    items := game_menu_items(m)
    ev := ui_menu_step(&m.ui, items, nav)
    page := game_menu_page(m)
    #partial switch ev.kind {
    case .Change:
        if m.quality_row && page == .Settings && ev.item == m.quality_item {
            r3d_quality_choice_to_settings(m.quality_choice, &m.settings)
            res.quality = true
        }
        if m.language_row && page == .Settings && ev.item == m.language_item {
            m.settings.language = Game_Lang(max(min(m.language_choice, len(Game_Lang) - 1), 0))
            res.language = true
        }
        if m.split_row && page == .Settings && ev.item == m.split_item {
            m.settings.split = Split_Layout(clampv(m.split_choice, 0, len(Split_Layout) - 1))
        }
        if m.touch_row && page == .Settings && ev.item == m.touch_item {
            m.settings.touch_controls = Touch_Controls_Mode(clampv(m.touch_choice, 0, len(Touch_Controls_Mode) - 1))
        }
        if m.haptics_row && page == .Settings && (ev.item == m.haptics_item || ev.item == m.strength_item) { res.haptics = true }
        if mixer != nil { game_settings_apply_audio(m.settings, mixer) }
        game_settings_apply_window(m.settings, window)
        res.changed = true
    case .Activate:
        switch page {
        case .Title:
            key := ev.item >= 0 && ev.item < m.title_count ? m.title_keys[ev.item] : Game_Text_Key.Quit
            if ev.item < 0 || ev.item >= m.title_count { break }
            #partial switch key {
            case .Play:
                game_menu_close(m)
                res.closed = true
            case .Local_Play:
                game_menu_close(m)
                res.closed, res.local_play = true, true
            case .Settings: ui_menu_push(&m.ui, int(Game_Menu_Page.Settings))
            case .Controls: ui_menu_push(&m.ui, int(Game_Menu_Page.Controls))
            case .Quit: res.quit = true
            }
        case .Pause:
            switch ev.item {
            case 0:
                game_menu_close(m)
                res.closed = true
            case 1: ui_menu_push(&m.ui, int(Game_Menu_Page.Settings))
            case 2: ui_menu_push(&m.ui, int(Game_Menu_Page.Controls))
            case 3:
                game_menu_open(m, .Title)
                res.to_title = true
            case 4: res.quit = true
            }
        case .Settings:
            if ev.item == m.controls_row { ui_menu_push(&m.ui, int(Game_Menu_Page.Controls)) }
            if m.calibrate_row && ev.item == m.calibrate_item { res.calibrate = true }
        case .Controls:
            count := game_menu_control_count(m)
            first := m.player_item >= 0 ? 1 : 0 // the Player row comes first
            row := ev.item - first
            if ev.item == m.player_item {
                // a choice: nothing to activate
            } else if row >= 0 && row < count {
                m.capturing = row
            } else if row == count && m.edit_player > 0 {
                input_players_reset_controls(m.players, m.edit_player - 1)
                res.changed = true
            } else if row == count && m.controls != nil {
                input_action_map_destroy(m.controls)
                input_action_map_load_text(m.controls, m.default_controls)
                res.changed = true
            }
        }
    case .Back:
        switch page {
        case .Settings, .Controls:
            res.saved = game_menu_save(m)
            if m.players != nil { res.saved = input_players_save(m.players) && res.saved }
            ui_menu_pop(&m.ui)
        case .Pause:
            game_menu_close(m)
            res.closed = true
        case .Title:
            // Escape never quits the game; Quit is an explicit menu item.
        }
    }
    if nav.up || nav.down || ev.kind != .None { res.click = true }
    if nav.up || nav.down || nav.left || nav.right || nav.confirm || nav.back || nav.click { m.wait_release = true }
    return
}

// Draw the open page between ui_hud_begin and ui_end. scale > 0 replaces the
// style's text scale; scale 0 keeps it. The style is a value, so recolouring a
// game does not change the engine default.
game_menu_draw :: proc(m: ^Game_Menu, ui: ^Ui, screen: [2]f32, scale: f32 = 0, style := UI_MENU_STYLE_DEFAULT) {
    if !m.open { return }
    // another language: whole strings in the TrueType chain (text.odin), so
    // a word does not mix the HUD sans with fallback glyphs; English keeps
    // the HUD sans look
    old_font := ui.hud_font
    if m.settings.language != .English && ui.hud_font == .Sans { ui.hud_font = .Text }
    defer ui.hud_font = old_font
    st := style
    if scale > 0 { st.scale = scale }
    page := game_menu_page(m)
    page_title := m.title
    L := m.settings.language
    if page == .Title {
        st.shade[3] = max(st.shade[3], 170)
        st.offset += {0, 34}
        page_title = ""
    } else {
        switch page {
        case .Pause: page_title = game_text(L, .Paused)
        case .Settings: page_title = game_text(L, .Settings)
        case .Controls:
            page_title = game_text(L, .Controls)
            st.scale *= 0.8 // a long list shrinks further, then scrolls with the cursor (ui_menu_draw)
        case .Title:
        }
    }
    ui_menu_draw(ui, &m.ui, page_title, game_menu_items(m), screen, st)
    if page == .Title {
        s := st.scale > 0 ? st.scale : 1
        ts := ui_text_size(ui, m.title, s * 1.6)
        ui_text_scaled(ui, (screen.x - ts.x) / 2, screen.y * 0.12, m.title, st.ink, s * 1.6, st.shadow)
        hint := fmt.tprintf("Enter / pad A %s  ·  Esc %s", game_text(L, .Choose), game_text(L, .Pauses_In_Game)) // no action map: the default bindings
        if m.controls != nil {
            hint = fmt.tprintf("%s %s  ·  %s %s", input_action_key_text(m.controls, m.nav_actions.confirm), game_text(L, .Choose),
                input_action_key_text(m.controls, m.pause_action), game_text(L, .Pauses_In_Game))
        }
        hs := ui_text_size(ui, hint, s * 0.55)
        ui_text_scaled(ui, (screen.x - hs.x) / 2, screen.y - hs.y - 8, hint, st.dim, s * 0.55, st.shadow)
    }
}
