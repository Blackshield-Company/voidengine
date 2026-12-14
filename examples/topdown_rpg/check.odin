package topdown_rpg

// The scripted input check (run after the autopilot by --seed N): a session
// driven through the game's own game_update and bindings (ve.input_script_*),
// no window, no audio device. Each step checks what the player would see:
//
//   Title -> Play (menu_confirm)
//   the autopilot's moves as key holds until the warden has talked (the iron
//     blade is in the bag; the autopilot does not touch the bag here)
//   Tab opens the bag; the arrow keys and Enter carry the iron blade to the
//     Weapon slot (a swap with the rusty blade); the mouse drags the charm to
//     the Charm slot and right-drags half the draughts to an empty slot (a
//     split); Tab closes it: attack 2, max mana 55
//   2 (battle cry): 30 stamina paid, the cooldown runs, fury is on, attack 3;
//     five seconds later fury has expired and attack is 2 again
//   walk to a slime, 3 (ember): after the cast 12 mana is paid, a charge is
//     used and the slime burns; the "Arms from the warden" objectives (equip
//     the blade, burn a slime) are done
//   L opens the journal, Esc closes it
//   F5 saves (into a temporary folder), the game plays on, F9 loads: the
//     simulation is the one saved
//
// Prints one "TOPDOWN input_check=..." line.

import "core:fmt"
import "core:os"
import "core:strings"
import ve "voidengine:core"

@(private = "file")
script_frame :: proc(g: ^Game, holds: ..string) {
    in_ := &g.e.input
    ve.input_script_frame(in_)
    in_.mouse_dx, in_.mouse_dy = 0, 0
    for h in holds { ve.input_script_hold(&g.controls, in_, h) }
    game_update(g.e, f64(STEP))
}

// One press: held one frame, released the next.
@(private = "file")
script_press :: proc(g: ^Game, action: string) {
    script_frame(g, action)
    script_frame(g)
}

@(private = "file")
script_mouse :: proc(g: ^Game, p: [2]f32, left, right: bool) {
    in_ := &g.e.input
    ve.input_script_frame(in_)
    ve.input_script_mouse(in_, 1, 1, i32(p.x), i32(p.y))
    in_.mouse_buttons[1], in_.mouse_buttons[3] = left, right
    game_update(g.e, f64(STEP))
}

// One frame of the autopilot's decisions as key holds (presses on every
// other frame, so held keys repeat as presses).
@(private = "file")
script_pilot :: proc(g: ^Game, frame: int) {
    a := autopilot(&g.sim, use_kit = false)
    in_ := &g.e.input
    ve.input_script_frame(in_)
    ve.input_script_axis(&g.controls, in_, "move_x", a.move.x)
    ve.input_script_axis(&g.controls, in_, "move_y", a.move.y)
    if frame % 2 == 0 {
        if a.attack { ve.input_script_hold(&g.controls, in_, "attack") }
        if a.talk { ve.input_script_hold(&g.controls, in_, "talk") }
        if a.dash { ve.input_script_hold(&g.controls, in_, "dash") }
    }
    game_update(g.e, f64(STEP))
}

@(private = "file")
slot_centre :: proc(g: ^Game, slot: int) -> [2]f32 {
    r := ve.inv_layout_slot_rect(INV_LAYOUT, &g.sim.bag, slot)
    return {r.x + r.w / 2, r.y + r.h / 2}
}

@(private = "file")
find_item :: proc(g: ^Game, it: Item) -> int {
    for sl, i in g.sim.bag.slots[:WEAPON_SLOT] { if sl.item == i32(it) { return i } }
    return -1
}

input_check :: proc(seed: u64) -> bool {
    e := new(ve.Engine)
    defer free(e)
    g := new(Game)
    defer free(g)
    g.e, g.seed = e, seed
    e.user_data = g
    base, _ := os.temp_directory(context.temp_allocator)
    if len(base) == 0 { base = "." }
    g.data_dir = fmt.aprintf("%s/%s-input-check-%d-%d", strings.trim_right(base, "/\\"), APP_ID, os.get_pid(), seed)
    defer { os.remove_all(g.data_dir); delete(g.data_dir) }
    game_setup(g, nil)
    defer game_teardown(g)
    g.mixer = ve.audio_mixer_make()
    settings_load(g) // defaults: the folder is new
    menu_open(g, .Title)

    why := ""
    fail :: proc(why: ^string, msg: string) { if why^ == "" { why^ = msg } }
    c := &g.sim.hero_c
    stat :: proc(g: ^Game, id: int) -> f32 { return ve.stat_get(&abl, &g.sim.hero_c, id) }
    frames := 0
    // Title -> Play
    for i := 0; g.menu.open && i < 20; i += 1 { script_press(g, "menu_confirm") }
    if g.menu.open { fail(&why, "title did not start the game") }
    // play until the warden has talked
    for frames = 0; frames < 60 * 30 && why == "" && !(g.sim.talked && find_item(g, .Iron_Blade) >= 0); frames += 1 { script_pilot(g, frames) }
    if find_item(g, .Iron_Blade) < 0 { fail(&why, "no iron blade from the warden") }
    for _ in 0 ..< 4 { script_frame(g) }
    // the bag: keys move the iron blade to the weapon slot
    script_press(g, "inventory")
    if g.kit.panel != .Inventory { fail(&why, "Tab did not open the bag") }
    bag := &g.sim.bag
    b := find_item(g, .Iron_Blade)
    for n := 0; g.kit.inv.cursor != b && n < 12 && b >= 0; n += 1 {
        cur := g.kit.inv.cursor
        switch {
        case cur / BAG_COLS < b / BAG_COLS: script_press(g, "menu_down")
        case cur / BAG_COLS > b / BAG_COLS: script_press(g, "menu_up")
        case cur % BAG_COLS < b % BAG_COLS: script_press(g, "menu_right")
        case: script_press(g, "menu_left")
        }
    }
    script_press(g, "menu_confirm")
    if g.kit.inv.held_from != b { fail(&why, "Enter did not pick up the blade") }
    for n := 0; g.kit.inv.cursor != WEAPON_SLOT && n < 12; n += 1 {
        script_press(g, g.kit.inv.cursor >= WEAPON_SLOT ? "menu_up" : (g.kit.inv.cursor / BAG_COLS > 0 ? "menu_up" : "menu_right"))
    }
    script_press(g, "menu_confirm")
    if bag.slots[WEAPON_SLOT].item != i32(Item.Iron_Blade) || bag.slots[b].item != i32(Item.Rusty_Blade) { fail(&why, "the blade swap by keys failed") }
    // the mouse drags the charm onto the charm slot
    ch := find_item(g, .Charm)
    if ch < 0 { fail(&why, "no charm in the bag") } else {
        script_mouse(g, slot_centre(g, ch), false, false)
        script_mouse(g, slot_centre(g, ch), true, false)
        script_mouse(g, slot_centre(g, CHARM_SLOT) + {3, 2}, true, false)
        script_mouse(g, slot_centre(g, CHARM_SLOT), false, false)
        if bag.slots[CHARM_SLOT].item != i32(Item.Charm) { fail(&why, "dragging the charm failed") }
    }
    // a right-button drag splits the draughts
    d := find_item(g, .Draught)
    empty := -1
    for sl, i in bag.slots[:WEAPON_SLOT] { if sl.item < 0 { empty = i; break } }
    n0 := ve.inv_grid_count(bag, i32(Item.Draught))
    if d < 0 || empty < 0 { fail(&why, "no draughts to split") } else {
        script_mouse(g, slot_centre(g, d), false, true)
        script_mouse(g, slot_centre(g, empty), false, true)
        script_mouse(g, slot_centre(g, empty), false, false)
        if bag.slots[empty].item != i32(Item.Draught) || int(bag.slots[empty].count) != n0 / 2 || ve.inv_grid_count(bag, i32(Item.Draught)) != n0 {
            fail(&why, "splitting the draughts failed")
        }
    }
    script_press(g, "inventory")
    if g.kit.panel != .None { fail(&why, "Tab did not close the bag") }
    script_frame(g)
    if stat(g, STAT.attack) != 2 || stat(g, STAT.mana) != 55 { fail(&why, fmt.tprintf("equipment: attack %.2f max mana %.0f", stat(g, STAT.attack), stat(g, STAT.mana))) }
    // 2: battle cry
    fury := ve.ability_db_effect(&abl, "fury")
    st0 := c.current[STAT.stamina]
    script_press(g, "ability_2")
    paid := st0 - c.current[STAT.stamina]
    cry_ok := paid > 29 && paid <= 30 && c.abilities[1].cooldown > 11 && ve.effect_stacks(c, fury) == 1 && abs(stat(g, STAT.attack) - 3) < 1e-4
    if !cry_ok { fail(&why, fmt.tprintf("battle cry: paid %.2f cooldown %.2f fury %d attack %.2f", paid, c.abilities[1].cooldown, ve.effect_stacks(c, fury), stat(g, STAT.attack))) }
    for _ in 0 ..< 5 * 60 + 6 { script_frame(g) }
    if ve.effect_stacks(c, fury) != 0 || stat(g, STAT.attack) != 2 { fail(&why, "fury did not expire") }
    // walk to a slime, 3: ember
    for frames = 0; frames < 60 * 30 && why == ""; frames += 1 {
        if i, dd := nearest_slime(&g.sim, ve.topdown_centre(g.sim.hero.body)); i >= 0 && dd < 70 { break }
        script_pilot(g, frames)
    }
    target, _ := nearest_slime(&g.sim, ve.topdown_centre(g.sim.hero.body))
    burning := ve.ability_db_effect(&abl, "burning")
    m0 := c.current[STAT.mana]
    script_press(g, "ability_3")
    for _ in 0 ..< 16 { script_frame(g) } // the 0.25 s cast
    spent := m0 - c.current[STAT.mana]
    burns := target >= 0 && (g.sim.slimes[target].hp.dead || ve.effect_stacks(&g.sim.slime_c[target], burning) > 0)
    if !(spent > 10 && spent <= 12) || c.abilities[2].charges != 1 || !burns {
        fail(&why, fmt.tprintf("ember: mana %.2f charges %d burns %v", spent, c.abilities[2].charges, burns))
    }
    arms := ve.quest_find(&g.sim.quests, "arms")
    if arms < 0 || !ve.quest_objective_done(g.sim.quests.quests[arms].objectives[0]) || !ve.quest_objective_done(g.sim.quests.quests[arms].objectives[1]) {
        fail(&why, "quest objectives (blade, ember) not done")
    }
    talk_done := ve.quest_objective_done(g.sim.quests.quests[0].objectives[0])
    // the journal
    script_press(g, "journal")
    if g.kit.panel != .Journal { fail(&why, "L did not open the journal") }
    script_press(g, "menu_down")
    script_press(g, "menu_back")
    if g.kit.panel != .None || g.menu.open { fail(&why, "Esc did not close the journal") }
    // save, play on, load
    script_press(g, "save")
    h_saved := sim_hash(&g.sim)
    steps_saved := g.sim.steps
    for f in 0 ..< 90 { script_pilot(g, f) }
    script_press(g, "load")
    loaded := sim_hash(&g.sim) == h_saved && g.sim.steps == steps_saved
    if !loaded { fail(&why, "F9 did not restore the F5 save") }
    if g.sim.hero.hp.dead { fail(&why, "the hero died") }
    ok := why == ""
    fmt.printfln("TOPDOWN input_check=bag,abilities,quests,journal,save seed=%d equip=%v,%v split=%d/%d cry=%v ember=%v talk=%v arms=%v save_load=%v frames=%d %s%s",
        seed, bag.slots[WEAPON_SLOT].item == i32(Item.Iron_Blade), bag.slots[CHARM_SLOT].item == i32(Item.Charm),
        empty >= 0 ? int(bag.slots[empty].count) : 0, n0, cry_ok, burns, talk_done, arms >= 0 && g.sim.quests.quests[arms].objectives[1].count > 0, loaded,
        g.sim.steps, ok ? "OK" : "FAIL ", why)
    return ok
}
