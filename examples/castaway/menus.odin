package castaway

// Controls, the shared menus (Game_Menu: Title / Pause / Settings / Controls)
// and the round (Game_Flow + Game_Result: survive -> rescued or lost -> Play
// again / Title / Quit). The island is saved at every dawn and when you are
// rescued (in memory, and in the per-user data folder in a window); on the
// title the continue action switches between a new island and the saved one.
// play_frame is one frame without the renderer: the window calls it with the
// real input, the headless input check (check.odin) with scripted input.

import "core:fmt"
import "core:slice"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
move_forward: W UP
move_back: S DOWN
move_left: A
move_right: D
look_left: Q LEFT PAD_LEFTSHOULDER
look_right: E RIGHT PAD_RIGHTSHOULDER
sprint: LSHIFT PAD_LEFTSTICK
gather: F PAD_A
craft_axe: NUM1 PAD_DPAD_UP
craft_shelter: NUM2 PAD_DPAD_RIGHT
craft_fire: NUM3 PAD_DPAD_DOWN
craft_stew: NUM4 PAD_DPAD_LEFT
build: B PAD_Y
eat: X PAD_X
continue: C PAD_BACK
pause: ESCAPE PAD_START
axis move_x: -move_left +move_right PAD_LEFTX
axis move_y: -move_back +move_forward -PAD_LEFTY
axis look: -look_left +look_right PAD_RIGHTX
` + ve.UI_MENU_CONTROLS_DEFAULT

REBINDABLE := [?]string{"move_forward", "move_back", "move_left", "move_right", "look_left", "look_right", "sprint", "gather", "craft_axe", "craft_shelter", "craft_fire", "craft_stew", "build", "eat", "continue", "move_x", "move_y", "look"}

Play :: struct {
    controls: ve.Input_Action_Map,
    menu:     ve.Game_Menu,
    result:   ve.Game_Result,
    flow:     ve.Game_Flow,
    sim:      Sim,
    seed:     u64,
    data_dir: string,
    saved:    []u8, // the last saved island ("" data dir: memory only)
    resume:   bool, // the title's choice: continue the saved island
    loaded:   bool, // this round continued a saved island
    acc:      f32,
    quit:     bool,
    restarts: int,
    rounds:   int,
    saves:    int,
    events:   bit_set[Sim_Event],
    click:    bool,
    shift:    [3]f32,
}

SAVE_SLOT :: "island"

play_init :: proc(p: ^Play, seed: u64, data_dir: string) {
    p.seed = seed
    p.data_dir = data_dir
    if ok, line := ve.input_action_map_load_text(&p.controls, CONTROLS); !ok { fmt.eprintln("castaway: bad CONTROLS line", line) }
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    p.flow = ve.game_flow_make()
    sim_init(&p.sim, seed)
    if data_dir != "" {
        if slot, err := ve.save_read(data_dir, SAVE_SLOT, SAVE_MAGIC); err == .None {
            p.saved = slice.clone(slot.payload) // the payload borrows the slot blob
            ve.save_slot_destroy(&slot)
            p.resume = true
        }
    }
}

play_destroy :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    delete(p.saved)
    ve.input_action_map_destroy(&p.controls)
}

play_new_round :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    sim_init(&p.sim, p.seed)
    p.loaded = false
    if p.resume && len(p.saved) > 0 {
        if island_load(&p.sim, p.saved) {
            p.loaded = true
        } else { // a broken save: a new island
            sim_destroy(&p.sim)
            sim_init(&p.sim, p.seed)
        }
    }
    p.rounds += 1
    p.acc = 0
    ve.game_flow_start(&p.flow)
}

play_save :: proc(p: ^Play) {
    delete(p.saved)
    p.saved = island_save(&p.sim)
    p.saves += 1
    if p.data_dir != "" {
        ve.save_write(p.data_dir, SAVE_SLOT, SAVE_MAGIC, SAVE_VERSION, fmt.tprintf("night %d", p.sim.nights), p.saved)
    }
}

player_input :: proc(controls: ^ve.Input_Action_Map, input: ^ve.InputState) -> (in_: Sim_Input) {
    in_.move = {ve.input_axis_value(controls, input, "move_x"), ve.input_axis_value(controls, input, "move_y")}
    in_.look = ve.input_axis_value(controls, input, "look")
    in_.sprint = ve.input_action_held(controls, input, "sprint")
    in_.interact = ve.input_action_held(controls, input, "gather")
    for a, i in ([?]string{"craft_axe", "craft_shelter", "craft_fire", "craft_stew"}) {
        if ve.input_action_pressed(controls, input, a) { in_.craft = i + 1 }
    }
    in_.build = ve.input_action_pressed(controls, input, "build")
    in_.eat = ve.input_action_pressed(controls, input, "eat")
    return
}

play_frame :: proc(p: ^Play, input: ^ve.InputState, dt: f32, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil, view_scale: f32 = 1) {
    p.events = {}
    p.click = false
    p.shift = {}
    on_title := p.menu.open && ve.game_menu_page(&p.menu) == .Title
    if on_title && ve.input_action_pressed(&p.controls, input, "continue") && len(p.saved) > 0 {
        p.resume = !p.resume
        p.click = true
    }
    res := ve.game_menu_update(&p.menu, input, view_scale, mixer, window)
    p.click |= res.click
    if res.quit { p.quit = true }
    if res.to_title { ve.game_flow_to_title(&p.flow); ve.game_result_close(&p.result) }
    if res.closed && on_title { play_new_round(p) } // Title's Play
    if res.handled { return }
    if p.result.open {
        choice, _, click := ve.game_result_update(&p.result, input, &p.controls, view_scale)
        p.click |= click
        switch choice {
        case .Play_Again:
            p.restarts += 1
            p.resume = false // Play again: a new island
            play_new_round(p)
        case .Title:
            ve.game_flow_to_title(&p.flow)
            ve.game_menu_open(&p.menu, .Title)
        case .Quit:
            p.quit = true
        case .None:
        }
        return
    }
    if !ve.game_flow_playing(&p.flow) { return }
    in_ := player_input(&p.controls, input)
    p.acc += dt
    for p.acc >= STEP - 1e-6 {
        p.acc -= STEP
        ve.game_flow_tick(&p.flow, STEP)
        sim_step(&p.sim, in_)
        in_.craft, in_.build, in_.eat = 0, false, false // a press counts once
        p.events += p.sim.events
        p.shift += p.sim.shift
        if .Dawn in p.sim.events && p.sim.outcome == .None { play_save(p); p.events += {.Saved} } // not the winning dawn: continuing it would end at once
        if p.sim.outcome != .None { break }
    }
    if p.sim.outcome != .None {
        ve.game_flow_finish(&p.flow, p.sim.outcome)
        result_open(p)
    }
}

result_open :: proc(p: ^Play) {
    s := &p.sim
    if s.outcome == .Win {
        ve.game_result_open(&p.result, .Win, "Rescued")
    } else {
        ve.game_result_open(&p.result, .Lose, s.why == "starved" ? "Starved" : "Lost to the cold")
    }
    ve.game_result_line(&p.result, fmt.tprintf("Nights survived %d / %d", s.nights, NIGHTS_TO_WIN))
    ve.game_result_line(&p.result, fmt.tprintf("Gathered: %d trees, %d stones, %d bushes  ·  crafted %d", s.gathered[0] + s.gathered[1], s.gathered[2], s.gathered[3], s.crafted))
    ve.game_result_line(&p.result, fmt.tprintf("Shelter %s  ·  campfire %s", .Shelter in s.built ? "built" : "none", .Fire in s.built ? "built" : "none"))
}
