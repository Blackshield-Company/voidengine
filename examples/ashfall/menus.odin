package ashfall

// Controls, the shared menus (Game_Menu: Title / Pause / Settings / Controls),
// the round (Game_Flow + Game_Result: raid -> extracted or lost -> Play again /
// Title / Quit) and the stash: what you extract is added to it, what you
// carry when you fall or the storm takes you is lost. A raid takes up to
// KIT_MEDKITS medkits from the stash (they are lost with the bag too). The
// stash is kept between raids and between runs of the game (save_write in
// the per-user data folder; in memory without one). play_frame is one frame
// without the renderer: the window calls it with the real input, the headless
// input check (check.odin) with scripted input.

import "core:fmt"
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
attack: SPACE MOUSE_LEFT PAD_X
interact: F PAD_A
heal: H PAD_Y
pause: ESCAPE PAD_START
axis move_x: -move_left +move_right PAD_LEFTX
axis move_y: -move_back +move_forward -PAD_LEFTY
axis look: -look_left +look_right PAD_RIGHTX
` + ve.UI_MENU_CONTROLS_DEFAULT

// The pause action stays on Esc / pad Start so the menu is always reachable.
REBINDABLE := [?]string{"move_forward", "move_back", "move_left", "move_right", "look_left", "look_right", "sprint", "attack", "interact", "heal", "move_x", "move_y", "look"}

SAVE_SLOT :: "stash"
SAVE_MAGIC :: 0x41534846 // "ASHF"
SAVE_VERSION :: 1

Play :: struct {
    controls: ve.Input_Action_Map,
    menu:     ve.Game_Menu,
    result:   ve.Game_Result,
    flow:     ve.Game_Flow,
    sim:      Sim,
    seed:     u64,
    data_dir: string,
    stash:    ve.Inventory,
    raids:    int, // raids extracted from (kept with the stash)
    banked:   int, // the value the last extraction added
    saves:    int,
    acc:      f32,
    quit:     bool,
    restarts: int,
    rounds:   int,
    events:   bit_set[Sim_Event], // this frame's sim events (sound)
    click:    bool,               // a menu press this frame (UI sound)
    shift:    [3]f32,             // floating-origin shifts this frame (the camera follows)
}

play_init :: proc(p: ^Play, seed: u64, data_dir: string) {
    p.seed = seed
    p.data_dir = data_dir
    if ok, line := ve.input_action_map_load_text(&p.controls, CONTROLS); !ok { fmt.eprintln("ashfall: bad CONTROLS line", line) }
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    p.flow = ve.game_flow_make()
    if data_dir != "" {
        if slot, err := ve.save_read(data_dir, SAVE_SLOT, SAVE_MAGIC); err == .None {
            if !stash_load(p, slot.payload) { ve.inventory_destroy(&p.stash) }
            ve.save_slot_destroy(&slot)
        }
    }
    sim_init(&p.sim, seed)
}

play_destroy :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    ve.inventory_destroy(&p.stash)
    ve.input_action_map_destroy(&p.controls)
}

// The stash as bytes (the save's payload: save_write adds the magic, the
// version and the checksum) and back.
stash_save :: proc(p: ^Play, allocator := context.allocator) -> []u8 {
    w := ve.Ser_Writer{buf = make([dynamic]u8, allocator)}
    ve.ser_write_u32(&w, u32(p.raids))
    ve.inventory_write(&w, &p.stash)
    return w.buf[:]
}

stash_load :: proc(p: ^Play, payload: []u8) -> bool {
    r := ve.Ser_Reader{data = payload}
    raids := ve.ser_read_u32(&r)
    ve.inventory_destroy(&p.stash)
    if !ve.inventory_read(&r, &p.stash) || r.err { return false }
    p.raids = int(raids)
    return true
}

stash_write :: proc(p: ^Play) {
    p.saves += 1
    if p.data_dir == "" { return }
    blob := stash_save(p, context.temp_allocator)
    ve.save_write(p.data_dir, SAVE_SLOT, SAVE_MAGIC, SAVE_VERSION, fmt.tprintf("%d raids, worth %d", p.raids, loot_value(&p.stash)), blob)
}

play_new_round :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    kit := min(ve.inventory_count(&p.stash, "medkit"), KIT_MEDKITS)
    if kit > 0 { ve.inventory_remove(&p.stash, "medkit", kit) }
    sim_init(&p.sim, p.seed, kit)
    p.rounds += 1
    p.acc = 0
    p.banked = 0
    ve.game_flow_start(&p.flow)
}

// The round is over: an extraction adds the bag to the stash; a loss leaves
// it on the island. Either way the stash is written (the kit left it).
play_bank :: proc(p: ^Play) {
    s := &p.sim
    if s.outcome == .Win {
        p.banked = loot_value(&s.bag)
        for st in s.bag.stacks { ve.inventory_add(&p.stash, st.id, st.count) }
        p.raids += 1
    }
    stash_write(p)
}

player_input :: proc(controls: ^ve.Input_Action_Map, input: ^ve.InputState) -> (in_: Sim_Input) {
    in_.move = {ve.input_axis_value(controls, input, "move_x"), ve.input_axis_value(controls, input, "move_y")}
    in_.look = ve.input_axis_value(controls, input, "look")
    in_.sprint = ve.input_action_held(controls, input, "sprint")
    in_.attack = ve.input_action_pressed(controls, input, "attack")
    in_.interact = ve.input_action_held(controls, input, "interact")
    in_.heal = ve.input_action_pressed(controls, input, "heal")
    return
}

// One frame: menus first (they swallow the frame), then the result screen,
// then fixed simulation steps for dt. mixer and window may be nil.
play_frame :: proc(p: ^Play, input: ^ve.InputState, dt: f32, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil, view_scale: f32 = 1) {
    p.events = {}
    p.click = false
    p.shift = {}
    on_title := p.menu.open && ve.game_menu_page(&p.menu) == .Title
    res := ve.game_menu_update(&p.menu, input, view_scale, mixer, window)
    p.click |= res.click
    if res.quit { p.quit = true }
    if res.to_title {
        if ve.game_flow_playing(&p.flow) && p.sim.outcome == .None { p.sim.outcome, p.sim.why = .Lose, "abandoned"; play_bank(p) } // leaving a raid loses the bag
        ve.game_flow_to_title(&p.flow)
        ve.game_result_close(&p.result)
    }
    if res.closed && on_title { play_new_round(p) } // Title's Play
    if res.handled { return }
    if p.result.open {
        choice, _, click := ve.game_result_update(&p.result, input, &p.controls, view_scale)
        p.click |= click
        switch choice {
        case .Play_Again:
            p.restarts += 1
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
        in_.attack, in_.heal = false, false // a press counts once
        p.events += p.sim.events
        p.shift += p.sim.shift
        if p.sim.outcome != .None { break }
    }
    if p.sim.outcome != .None {
        play_bank(p)
        ve.game_flow_finish(&p.flow, p.sim.outcome)
        result_open(p)
    }
}

result_open :: proc(p: ^Play) {
    s := &p.sim
    switch {
    case s.outcome == .Win: ve.game_result_open(&p.result, .Win, "Extracted")
    case s.why == "fell to the husks": ve.game_result_open(&p.result, .Lose, "Fallen")
    case: ve.game_result_open(&p.result, .Lose, "Lost to the storm")
    }
    if s.outcome == .Win {
        ve.game_result_line(&p.result, fmt.tprintf("Banked %d  ·  %d items from %d crates", p.banked, bag_count(&s.bag), s.crates))
    } else {
        ve.game_result_line(&p.result, fmt.tprintf("The bag is lost: %d items worth %d", bag_count(&s.bag), loot_value(&s.bag)))
    }
    ve.game_result_line(&p.result, fmt.tprintf("Stash worth %d  ·  %d raids extracted", loot_value(&p.stash), p.raids))
    ve.game_result_line(&p.result, fmt.tprintf("Husks %d  ·  time %.0f s of %.0f", s.kills, s.time, TIME_LIMIT))
}
