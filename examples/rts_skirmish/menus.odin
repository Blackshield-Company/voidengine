package rts_skirmish

// Title, pause, settings and controls from the engine's shared Game_Menu; the
// result screen (win / lose / draw, Play again / Title / Quit) from
// Game_Result. Gameplay and menu bindings live in one map, saved together in
// the per-user data folder; shots and the headless check keep the defaults.

import "core:fmt"
import ve "voidengine:core"

CONTROLS :: `
pan_left: A LEFT
pan_right: D RIGHT
pan_up: W UP
pan_down: S DOWN
turn_left: Q PAD_LEFTSHOULDER
turn_right: E PAD_RIGHTSHOULDER
select: MOUSE_LEFT PAD_A
order: MOUSE_RIGHT PAD_X
select_all: TAB PAD_Y
add: LSHIFT RSHIFT
home: H PAD_BACK
pause: ESCAPE PAD_START
axis camera_x: -pan_left +pan_right PAD_LEFTX
axis camera_y: -pan_down +pan_up -PAD_LEFTY
axis camera_turn: -turn_left +turn_right
axis camera_zoom: MOUSE_WHEEL
axis zoom_pad: PAD_TRIGGERRIGHT -PAD_TRIGGERLEFT
axis cursor_x: PAD_RIGHTX
axis cursor_y: PAD_RIGHTY
` + ve.UI_MENU_CONTROLS_DEFAULT

// Esc / pad Start always reach Pause; everything else rebinds.
REBINDABLE := [?]string{
    "pan_left", "pan_right", "pan_up", "pan_down", "turn_left", "turn_right",
    "select", "order", "select_all", "add", "home",
    "camera_x", "camera_y", "camera_zoom", "zoom_pad", "cursor_x", "cursor_y",
}

menu_init :: proc(s: ^Session, data_dir: string, load: bool) {
    ve.game_menu_init(&s.menu, TITLE, data_dir, &s.controls, CONTROLS, REBINDABLE[:])
    if load { ve.game_menu_load(&s.menu, s.mixer, s.window) }
    ve.game_menu_open(&s.menu, .Title)
}

// The round is decided: headline and the numbers that tell how.
result_open :: proc(s: ^Session) {
    w := &s.world
    head := "Draw"
    switch outcome(w) {
    case .Win: head = "Victory: the red HQ falls"
    case .Lose: head = "Defeat: your HQ is lost"
    case .Draw: head = "Draw at the time limit"
    case .None:
    }
    ve.game_result_open(&s.result, outcome(w), head)
    m, sec := int(w.t) / 60, int(w.t) % 60
    ve.game_result_line(&s.result, fmt.tprintf("Time %d:%02d", m, sec))
    ve.game_result_line(&s.result, fmt.tprintf("HQ  blue %d  ·  red %d", max(w.teams[0].base_hp, 0), max(w.teams[1].base_hp, 0)))
    ve.game_result_line(&s.result, fmt.tprintf("Units  blue %d  ·  red %d", team_units(w, 0), team_units(w, 1)))
    ve.game_result_line(&s.result, fmt.tprintf("Kills  blue %d  ·  red %d   ·   trained %d", w.teams[0].kills, w.teams[1].kills, w.teams[0].trained))
    if outcome(w) == .Draw || w.t >= TIME_CAP {
        ve.game_result_line(&s.result, fmt.tprintf("Score (HQ + 10 per unit)  %d  ·  %d", score(w, 0), score(w, 1)))
    }
}
