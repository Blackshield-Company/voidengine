package topdown_rpg

// The last ten seconds of play, restorable (engine: playtest_run.odin,
// docs/AI-PLAYTEST-PARTNER.md). game_update steps the simulation through
// playtest_tick, which keeps a snapshot each second, every tick's input and a
// trace of what happened. Input is one ve.Input_Frame per tick; the bag and
// the journal change the simulation while it waits, so what they changed goes
// into the next tick as a command.
//
// playtest_check (run by --seed N, no window, no audio) plays through the real
// game_update and bindings, takes a checkpoint after the first kill, and
// proves the moment can be brought back: in another game made from another
// seed, and in the same game after playing on.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import ve "voidengine:core"

@(private = "file")
Button :: enum uint { Attack, Dash, Talk, Drink, Ability_1, Ability_2, Ability_3 }

input_encode :: proc(in_: Sim_Input) -> (f: ve.Input_Frame) {
    set :: proc(f: ^ve.Input_Frame, b: Button, on: bool) { if on { f.buttons |= 1 << uint(b) } }
    ve.input_frame_set_axis(&f, 0, in_.move.x)
    ve.input_frame_set_axis(&f, 1, in_.move.y)
    set(&f, .Attack, in_.attack)
    set(&f, .Dash, in_.dash)
    set(&f, .Talk, in_.talk)
    set(&f, .Drink, in_.drink)
    if in_.ability >= 1 && in_.ability <= 3 { set(&f, Button(uint(Button.Ability_1) + uint(in_.ability - 1)), true) }
    return
}

input_decode :: proc(f: ve.Input_Frame) -> (in_: Sim_Input) {
    on :: proc(f: ve.Input_Frame, b: Button) -> bool { return ve.input_frame_button(f, uint(b)) }
    in_ = {move = {ve.input_frame_axis(f, 0), ve.input_frame_axis(f, 1)}, attack = on(f, .Attack), dash = on(f, .Dash), talk = on(f, .Talk), drink = on(f, .Drink)}
    for i in 0 ..< 3 { if on(f, Button(uint(Button.Ability_1) + uint(i))) { in_.ability = i + 1 } }
    return
}

playtest_sim :: proc(g: ^Game) -> ve.Playtest_Sim {
    return {user = g, save = play_save, load = play_load, step = play_step, trace = play_trace}
}

playtest_setup :: proc(g: ^Game) {
    ve.playtest_run_init(&g.play, playtest_sim(g))
    bag_look(g, &g.bag_seen)
}

playtest_teardown :: proc(g: ^Game) {
    ve.playtest_run_destroy(&g.play)
    delete(g.bag_seen)
}

// The simulation was replaced (F9, new ability data): the old window cannot lead here.
playtest_cut :: proc(g: ^Game) {
    ve.playtest_run_cut(&g.play)
    bag_look(g, &g.bag_seen)
}

playtest_tick :: proc(g: ^Game, in_: Sim_Input) {
    now := make([dynamic]u8, context.temp_allocator)
    bag_look(g, &now)
    if !slice.equal(now[:], g.bag_seen[:]) { ve.playtest_run_command(&g.play, now[:]) }
    ve.playtest_run_tick(&g.play, input_encode(in_))
    bag_look(g, &g.bag_seen)
}

// What the panels can change: the bag's slots and the tracked quest.
@(private = "file")
bag_look :: proc(g: ^Game, out: ^[dynamic]u8) {
    clear(out)
    w := ve.Ser_Writer{buf = out^}
    ve.inv_grid_write(&w, &g.sim.bag, &items)
    ve.ser_write_i32(&w, i32(g.sim.quests.tracked))
    out^ = w.buf
}

@(private = "file")
bag_apply :: proc(g: ^Game, cmd: []u8) {
    r := ve.ser_reader(cmd)
    ve.inv_grid_read(&r, &g.sim.bag, &items)
    t := int(ve.ser_read_i32(&r))
    if !r.err && t < len(g.sim.quests.quests) { g.sim.quests.tracked = t }
}

@(private = "file")
play_save :: proc(user: rawptr, out: ^[dynamic]u8) {
    g := (^Game)(user)
    w := ve.Ser_Writer{buf = out^}
    sim_save(&g.sim, &w)
    err := ve.ser_write_state(&w, &g.cam) // the trace asks what was on screen
    assert(err == "", err)
    out^ = w.buf
}

@(private = "file")
play_load :: proc(user: rawptr, state: []u8) -> bool {
    g := (^Game)(user)
    // a new level (its door is solid again) and the moving parts into it; the
    // running one is dropped only when all of it has loaded
    sim: Sim
    sim_init(&sim, g.seed)
    cam := g.cam
    r := ve.ser_reader(state)
    if !sim_read(&sim, &r) || !ve.ser_read_state(&r, &cam) { sim_destroy(&sim); return false }
    sim_destroy(&g.sim)
    g.sim, g.cam = sim, cam
    ve.light2d_occluders_from_grid(&g.lights, &g.sim.grid)
    return true
}

@(private = "file")
play_step :: proc(user: rawptr, input: ve.Playtest_Input) {
    g := (^Game)(user)
    pos := 0
    for {
        cmd, ok := ve.lockstep_next_command(input.commands, &pos)
        if !ok { break }
        bag_apply(g, cmd)
    }
    sim_step(&g.sim, input_decode(input.frame))
    view_step(g)
}

@(private = "file")
play_trace :: proc(user: rawptr, r: ^ve.Playtest_Recorder) {
    g := (^Game)(user)
    s := &g.sim
    r.view = ve.playtest_view_2d(ve.camera2d_view_rect(&g.cam), {min_distance = 60, max_distance = 320, rolloff = 1})
    at :: proc(r: ^ve.Playtest_Recorder, kind: ve.Playtest_Event_Kind, name, subject: string, p: [2]f32) {
        ve.playtest_trace(r, kind, name, subject, {p.x, p.y, 0}, 6)
    }
    hc := ve.topdown_centre(s.hero.body)
    for h in s.hits[:s.nhits] {
        who := h.target < 0 ? "hero" : fmt.tprintf("slime:%d", h.target)
        switch h.kind {
        case .Melee: at(r, .Contact, "hit", who, h.pos)
        case .Burn:  at(r, .Script, "burn", who, h.pos)
        case .Heal:  at(r, .Script, "heal", who, h.pos)
        }
        if h.target >= 0 && s.slimes[h.target].hp.dead { at(r, .Script, "died", who, h.pos) }
    }
    for e in s.events {
        #partial switch e {
        case .Talk:       at(r, .Trigger, "talk", "warden", ve.topdown_centre(s.warden))
        case .Gift:       at(r, .Script, "gift", "iron_blade", hc)
        case .Key_Drop:   at(r, .Script, "key_drop", "key", s.key_pos)
        case .Key_Taken:  at(r, .Trigger, "key_taken", "key", s.key_pos)
        case .Door_Open:  at(r, .Trigger, "door_open", "door", ([2]f32{f32(s.door.x), f32(s.door.y)} + 0.5) * TILE)
        case .Exit:       at(r, .Trigger, "exit", "stairs", {s.exit.x + s.exit.w / 2, s.exit.y + s.exit.h / 2})
        case .Mend:       at(r, .Script, "ability", "mend", hc)
        case .Battle_Cry: at(r, .Script, "ability", "battle_cry", hc)
        case .Ember:      at(r, .Script, "ability", "ember", hc)
        }
        if snd, ok := event_sound(e, s.steps); ok { ve.playtest_trace_global(r, .Sound, snd.name, "", snd.gain) }
    }
    ve.playtest_trace_quests(r, &s.quests)
}

// ---------------------------------------------------------------------------
// The check
// ---------------------------------------------------------------------------

playtest_check :: proc(seed: u64) -> bool {
    make_game :: proc(seed: u64) -> ^Game {
        g := new(Game)
        g.e, g.seed = new(ve.Engine), seed
        g.e.user_data = g
        game_setup(g, nil)
        g.mixer = ve.audio_mixer_make()
        return g
    }
    drop_game :: proc(g: ^Game) { game_teardown(g); free(g.e); free(g) }
    why := ""
    fail :: proc(why: ^string, msg: string) { if why^ == "" { why^ = msg } }

    g := make_game(seed)
    defer drop_game(g)
    base, _ := os.temp_directory(context.temp_allocator)
    if len(base) == 0 { base = "." }
    g.data_dir = fmt.aprintf("%s/%s-playtest-check-%d-%d", strings.trim_right(base, "/\\"), APP_ID, os.get_pid(), seed)
    defer { os.remove_all(g.data_dir); delete(g.data_dir) }
    settings_load(g) // defaults: the folder is new
    menu_open(g, .Title)
    for i := 0; g.menu.open && i < 20; i += 1 { script_press(g, "menu_confirm") }

    // look round for twelve seconds, so that the window has to drop old ticks
    for i in 0 ..< 720 { script_frame(g, i / 40 % 2 == 0 ? "up" : "down") }
    // play to the warden's gift, drag the iron blade to the weapon slot with
    // the mouse (a change from outside the step), then on to the first kill
    f := 0
    for ; f < 60 * 30 && find_item(g, .Iron_Blade) < 0; f += 1 { script_pilot(g, f) }
    if b := find_item(g, .Iron_Blade); b < 0 { fail(&why, "no iron blade from the warden") } else {
        script_frame(g)
        script_press(g, "inventory")
        script_mouse(g, slot_centre(g, b), false, false)
        script_mouse(g, slot_centre(g, b), true, false)
        script_mouse(g, slot_centre(g, WEAPON_SLOT) + {3, 2}, true, false)
        script_mouse(g, slot_centre(g, WEAPON_SLOT), false, false)
        script_press(g, "inventory")
    }
    if g.sim.bag.slots[WEAPON_SLOT].item != i32(Item.Iron_Blade) { fail(&why, "the blade was not equipped") }
    for f = 0; f < 60 * 60 && g.sim.kills == 0; f += 1 { script_pilot(g, f) }
    if g.sim.kills == 0 { fail(&why, "no kill to look at") }

    // pause and point: the checkpoint, through its file form
    hc := ve.topdown_centre(g.sim.hero.body)
    taken, ok := ve.playtest_run_checkpoint(&g.play, "first kill", {hc.x, hc.y, 0})
    defer ve.playtest_clip_destroy(&taken)
    if !ok { fail(&why, "no checkpoint") }
    h_end := sim_hash(&g.sim)
    blob := ve.playtest_clip_save(&taken)
    defer delete(blob)
    clip, loaded := ve.playtest_clip_load(blob)
    defer ve.playtest_clip_destroy(&clip)
    if !loaded { fail(&why, "the clip did not load back") }
    if len(clip.inputs) < 600 || clip.start_tick == 0 { fail(&why, fmt.tprintf("the window holds %d ticks from %d", len(clip.inputs), clip.start_tick)) }
    if len(clip.hashes) != len(clip.inputs) { fail(&why, "ticks without a hash") }
    if len(clip.commands) == 0 { fail(&why, "the bag drag was not recorded") }
    if g.play.cuts != 0 { fail(&why, "the simulation changed outside its step") }
    seen, heard: int
    kinds: bit_set[ve.Playtest_Event_Kind]
    for e in clip.events { kinds += {e.kind}; seen += int(e.on_screen); heard += int(e.in_earshot) }
    if kinds < {.Quest, .Sound, .Contact, .Script} || seen == 0 { fail(&why, fmt.tprintf("the trace is thin: %v, %d on screen", kinds, seen)) }

    // another game, another seed: only the clip can bring the moment back
    other := make_game(seed + 1000)
    defer drop_game(other)
    rep := ve.playtest_replay(&clip, playtest_sim(other))
    if !rep.ok { fail(&why, fmt.tprintf("the replay differs: %v", rep)) }
    if sim_hash(&other.sim) != h_end { fail(&why, "the replay ended elsewhere") }

    // the same game plays on, then goes back
    for i in 0 ..< 180 { script_pilot(g, i) }
    moved := sim_hash(&g.sim) != h_end
    back := ve.playtest_run_restore(&g.play, &clip)
    if !moved || !back.ok || sim_hash(&g.sim) != h_end { fail(&why, fmt.tprintf("the running game did not go back: %v", back)) }
    // and both go on alike, recording again
    for i in 0 ..< 300 { script_pilot(g, i); ve.playtest_run_tick(&other.play, g.play.rec.inputs[int((g.play.tick - 1) % u64(g.play.rec.window))]) }
    if sim_hash(&g.sim) != sim_hash(&other.sim) { fail(&why, "play after the restore differs") }
    again, ok2 := ve.playtest_run_checkpoint(&g.play, "after the restore")
    defer ve.playtest_clip_destroy(&again)
    if !ok2 || !ve.playtest_replay(&again, playtest_sim(other)).ok { fail(&why, "recording did not go on after the restore") }

    // a clip that does not load leaves the running game and its history alone
    h_now, cam_now := sim_hash(&g.sim), g.cam
    whole := clip.snapshot
    clip.snapshot = whole[:len(whole) - 1]
    half := play_load(g, clip.snapshot) || sim_hash(&g.sim) != h_now || g.cam != cam_now // the game's own load does not touch it either
    broken := ve.playtest_run_restore(&g.play, &clip)
    clip.snapshot = whole
    kept, ok3 := ve.playtest_run_checkpoint(&g.play, "after a clip that did not load")
    defer ve.playtest_clip_destroy(&kept)
    if half || broken.ok || broken.loaded || sim_hash(&g.sim) != h_now || g.cam != cam_now { fail(&why, "a clip that did not load changed the game") }
    if !ok3 || !ve.playtest_replay(&kept, playtest_sim(other)).ok { fail(&why, "a clip that did not load cost the history") }

    // the check has teeth: one changed input, or the lost bag drag, is found
    at := len(clip.inputs) / 3
    clip.inputs[at].axes[0] = clip.inputs[at].axes[0] > 0 ? -32767 : 32767
    bad := ve.playtest_replay(&clip, playtest_sim(other))
    if bad.ok || bad.diverged_tick < i64(clip.start_tick) + i64(at) { fail(&why, "a changed input was not noticed") }
    clip.inputs[at] = taken.inputs[at]
    for &c in clip.commands { delete(c); c = nil }
    if ve.playtest_replay(&clip, playtest_sim(other)).ok { fail(&why, "a lost command was not noticed") }

    good := why == ""
    if !good { fmt.print(ve.playtest_trace_text(taken.events[:], taken.start_tick)) }
    fmt.printfln("TOPDOWN playtest_check=record,restore,replay seed=%d ticks=%d..%d snapshot=%dB clip=%dB events=%d (%d on screen, %d heard) changed_input=tick %d found at %d hash=%16x %s%s",
        seed, taken.start_tick, taken.end_tick, len(taken.snapshot), len(blob), len(taken.events), seen, heard,
        taken.start_tick + u64(at), bad.diverged_tick, h_end, good ? "OK" : "FAIL ", why)
    return good
}
