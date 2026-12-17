package voidengine_test

import "core:math"
import "core:sync"
import "core:testing"
import engine "../src/core"

@(private = "file")
kit_items :: proc() -> (db: engine.Item_Db) {
    engine.item_db_add(&db, {id = "gel", name = "Slime gel", description = "Sticky.", max_stack = 5, icon = .Potion})
    engine.item_db_add(&db, {id = "key", name = "Cellar key", max_stack = 1, icon = .Key})
    engine.item_db_add(&db, {id = "blade", name = "Short blade", stats = "+1 attack", max_stack = 1, icon = .Sword, equip = 1})
    return
}

// Adding fills stacks to max_stack, then free slots; what does not fit comes back.
@(test)
test_inv_grid_add_remove :: proc(t: ^testing.T) {
    db := kit_items()
    defer engine.item_db_destroy(&db)
    g := engine.inv_grid_make(3, 2)
    defer engine.inv_grid_destroy(&g)
    testing.expect_value(t, engine.inv_grid_add(&g, &db, 0, 12), 0) // 5 + 5 + 2
    testing.expect_value(t, g.slots[0], engine.Inv_Slot{0, 5})
    testing.expect_value(t, g.slots[1], engine.Inv_Slot{0, 5})
    testing.expect_value(t, g.slots[2], engine.Inv_Slot{0, 2})
    testing.expect_value(t, engine.inv_grid_add(&g, &db, 0, 4), 0) // tops up slot 2 first
    testing.expect_value(t, g.slots[2].count, 5)
    testing.expect_value(t, g.slots[3].count, 1)
    testing.expect_value(t, engine.inv_grid_add(&g, &db, 1, 3), 1) // keys do not stack: two slots left
    testing.expect_value(t, engine.inv_grid_count(&g, 0), 16)
    testing.expect(t, !engine.inv_grid_remove(&g, 0, 17))
    testing.expect(t, engine.inv_grid_remove(&g, 0, 7)) // from the last stacks
    testing.expect_value(t, engine.inv_grid_count(&g, 0), 9)
    testing.expect_value(t, g.slots[3], engine.INV_EMPTY)
    testing.expect_value(t, g.slots[0].count, 5)
}

// Move, split, merge (up to the max stack), swap, equip slots, sort.
@(test)
test_inv_grid_move_split_merge :: proc(t: ^testing.T) {
    db := kit_items()
    defer engine.item_db_destroy(&db)
    g := engine.inv_grid_make(4, 2)
    defer engine.inv_grid_destroy(&g)
    weapon := engine.inv_grid_add_equip(&g, 1, "Weapon")
    testing.expect_value(t, weapon, 8)
    engine.inv_grid_add(&g, &db, 0, 8) // 5 + 3
    engine.inv_grid_add(&g, &db, 2, 1) // blade in slot 2
    r, n := engine.inv_grid_move(&g, &db, 1, 5)
    testing.expect(t, r == .Moved && n == 3)
    testing.expect_value(t, g.slots[1], engine.INV_EMPTY)
    to := engine.inv_grid_split(&g, &db, 0) // 5 -> 3 + 2 in the first free slot (1)
    testing.expect_value(t, to, 1)
    testing.expect(t, g.slots[0].count == 3 && g.slots[1].count == 2)
    r, n = engine.inv_grid_move(&g, &db, 5, 0) // 3 onto 3: only 2 fit
    testing.expect(t, r == .Merged && n == 2)
    testing.expect(t, g.slots[0].count == 5 && g.slots[5].count == 1)
    r, n = engine.inv_grid_move(&g, &db, 5, 3, 1)
    testing.expect_value(t, r, engine.Inv_Move.Moved)
    r, _ = engine.inv_grid_move(&g, &db, 1, 2) // gel onto the blade: whole stacks swap
    testing.expect_value(t, r, engine.Inv_Move.Swapped)
    testing.expect(t, g.slots[1].item == 2 && g.slots[2].item == 0 && g.slots[2].count == 2)
    r, _ = engine.inv_grid_move(&g, &db, 0, 1, 2) // part of a stack onto another item: refused
    testing.expect_value(t, r, engine.Inv_Move.None)
    r, _ = engine.inv_grid_move(&g, &db, 0, weapon) // gel is not a weapon
    testing.expect_value(t, r, engine.Inv_Move.None)
    r, _ = engine.inv_grid_move(&g, &db, 1, weapon)
    testing.expect_value(t, r, engine.Inv_Move.Moved)
    testing.expect(t, engine.inv_grid_is_equip(&g, weapon) && g.slots[weapon].item == 2)
    testing.expect_value(t, engine.inv_grid_count(&g, 0), 8)
    engine.inv_grid_sort(&g, &db)
    testing.expect(t, g.slots[0] == engine.Inv_Slot{0, 5} && g.slots[1] == engine.Inv_Slot{0, 3} && g.slots[2] == engine.INV_EMPTY)
    testing.expect_value(t, g.slots[weapon].item, 2) // equip slots stay
    testing.expect_value(t, engine.inv_item_tooltip(&db, g.slots[weapon]), "Short blade\n+1 attack")
}

// The grid follows the engine's Inventory counts both ways; save / load by id.
@(test)
test_inv_grid_inventory_sync_and_save :: proc(t: ^testing.T) {
    db := kit_items()
    defer engine.item_db_destroy(&db)
    g := engine.inv_grid_make(2, 2)
    defer engine.inv_grid_destroy(&g)
    inv: engine.Inventory
    defer engine.inventory_destroy(&inv)
    engine.inventory_add(&inv, "gel", 7)
    engine.inventory_add(&inv, "key")
    engine.inventory_add(&inv, "mystery", 2)
    overflow, unknown := engine.inv_grid_from_inventory(&g, &db, &inv)
    testing.expect(t, overflow == 0 && unknown == 1)
    testing.expect_value(t, engine.inv_grid_count(&g, 0), 7)
    engine.inv_grid_move(&g, &db, 0, 3, 2)
    back: engine.Inventory
    defer engine.inventory_destroy(&back)
    engine.inv_grid_to_inventory(&g, &db, &back)
    testing.expect_value(t, engine.inventory_count(&back, "gel"), 7)
    testing.expect_value(t, engine.inventory_count(&back, "key"), 1)
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.inv_grid_write(&w, &g, &db)
    h := engine.inv_grid_make(2, 2)
    defer engine.inv_grid_destroy(&h)
    r := engine.ser_reader(w.buf[:])
    testing.expect(t, engine.inv_grid_read(&r, &h, &db))
    for s, i in g.slots { testing.expect_value(t, h.slots[i], s) }
    other := engine.inv_grid_make(3, 3) // another shape: refused
    defer engine.inv_grid_destroy(&other)
    r2 := engine.ser_reader(w.buf[:])
    testing.expect(t, !engine.inv_grid_read(&r2, &other, &db))
    h.slots[0] = engine.INV_EMPTY
    before := make([]engine.Inv_Slot, len(h.slots), context.temp_allocator)
    copy(before, h.slots[:])
    truncated := engine.ser_reader(w.buf[:len(w.buf) - 1])
    testing.expect(t, !engine.inv_grid_read(&truncated, &h, &db))
    for slot, i in before { testing.expect_value(t, h.slots[i], slot) }
}

// The widget: keys pick and place (merge / swap), half picks split, back
// cancels; the mouse drags and drops, and dropping off the grid puts back.
@(test)
test_inv_widget_keys_and_mouse :: proc(t: ^testing.T) {
    sync.mutex_lock(&ui_image_test_mutex)
    defer sync.mutex_unlock(&ui_image_test_mutex)
    defer engine.ui_images_clear()
    db := kit_items()
    defer engine.item_db_destroy(&db)
    g := engine.inv_grid_make(3, 2)
    defer engine.inv_grid_destroy(&g)
    weapon := engine.inv_grid_add_equip(&g, 1, "Weapon")
    engine.inv_grid_add(&g, &db, 0, 4)
    engine.inv_grid_add(&g, &db, 2, 1) // blade in slot 1
    st: engine.Inv_Ui
    engine.ui_inventory_init(&st)
    l := engine.inv_layout_default(10, 10, 32)
    // half of the gel to slot 2 with the keys
    ev := engine.ui_inventory_step(&st, &g, &db, {half = true}, l)
    testing.expect(t, ev.kind == .Picked && ev.count == 2)
    engine.ui_inventory_step(&st, &g, &db, {right = true}, l)
    engine.ui_inventory_step(&st, &g, &db, {right = true}, l)
    ev = engine.ui_inventory_step(&st, &g, &db, {pick = true}, l)
    testing.expect(t, ev.kind == .Placed && ev.move == .Split && ev.to == 2)
    testing.expect(t, g.slots[0].count == 2 && g.slots[2].count == 2)
    // the cursor walks into the equip column from the right edge
    engine.ui_inventory_step(&st, &g, &db, {right = true}, l)
    testing.expect_value(t, st.cursor, weapon)
    engine.ui_inventory_step(&st, &g, &db, {left = true}, l)
    testing.expect_value(t, st.cursor, 2)
    // pick and cancel
    engine.ui_inventory_step(&st, &g, &db, {pick = true}, l)
    ev = engine.ui_inventory_step(&st, &g, &db, {back = true}, l)
    testing.expect_value(t, ev.kind, engine.Inv_Ui_Event_Kind.Cancelled)
    testing.expect_value(t, g.slots[2].count, 2)
    // mouse: drag the blade (slot 1) onto the weapon slot
    at := proc(l: engine.Inv_Layout, g: ^engine.Inv_Grid, slot: int) -> [2]f32 {
        r := engine.inv_layout_slot_rect(l, g, slot)
        return {r.x + r.w / 2, r.y + r.h / 2}
    }
    ev = engine.ui_inventory_step(&st, &g, &db, {pointer = at(l, &g, 1), pointer_moved = true, press = true}, l)
    testing.expect(t, ev.kind == .Picked && st.held_mouse)
    testing.expect_value(t, engine.inv_layout_slot_at(l, &g, at(l, &g, weapon)), weapon)
    ev = engine.ui_inventory_step(&st, &g, &db, {pointer = at(l, &g, weapon), pointer_moved = true, release = true}, l)
    testing.expect(t, ev.kind == .Placed && ev.to == weapon)
    testing.expect_value(t, g.slots[weapon].item, 2)
    // gel onto the weapon slot is refused; dropping outside puts it back
    engine.ui_inventory_step(&st, &g, &db, {pointer = at(l, &g, 0), pointer_moved = true, press = true}, l)
    ev = engine.ui_inventory_step(&st, &g, &db, {pointer = at(l, &g, weapon), pointer_moved = true, release = true}, l)
    testing.expect_value(t, ev.kind, engine.Inv_Ui_Event_Kind.Refused)
    engine.ui_inventory_step(&st, &g, &db, {pointer = at(l, &g, 0), pointer_moved = true, press = true}, l)
    ev = engine.ui_inventory_step(&st, &g, &db, {pointer = {900, 900}, pointer_moved = true, release = true}, l)
    testing.expect_value(t, ev.kind, engine.Inv_Ui_Event_Kind.Cancelled)
    testing.expect_value(t, engine.inv_grid_count(&g, 0), 4)
    // it draws: slots, icons, counts, a tooltip for the focused stack
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    engine.ui_hud_begin(&ui)
    engine.ui_inventory_draw(&ui, &st, &g, &db, l)
    cmds := engine.ui_end(&ui)
    images, glyphs := 0, 0
    for c in cmds { if c.image != 0 { images += 1 }; if c.glyph != 0 { glyphs += 1 } }
    testing.expect_value(t, images, 3) // gel, gel, blade
    testing.expect(t, glyphs > 10)
}

// Quests: start, events and progress, completion, tracking the next one,
// failure, journal order, save / load.
@(test)
test_quest_log :: proc(t: ^testing.T) {
    log := engine.quest_log_make()
    defer engine.quest_log_destroy(&log)
    a := engine.quest_add(&log, "cellar", "The cellar key", "Clear the cellar.")
    engine.quest_objective(&log, a, "talk", "Talk to the warden")
    engine.quest_objective(&log, a, "slimes", "Clear the slimes", need = 3, event = "kill:slime")
    engine.quest_objective(&log, a, "gel", "Bring gel", need = 2, event = "loot:gel", optional = true)
    b := engine.quest_add(&log, "rats", "Rats", "")
    engine.quest_objective(&log, b, "rats", "Rats", need = 2, event = "kill:rat")
    testing.expect_value(t, engine.quest_notify(&log, "kill:slime"), 0) // nothing started
    testing.expect(t, engine.quest_start(&log, "cellar"))
    testing.expect(t, !engine.quest_start(&log, "cellar"))
    testing.expect_value(t, log.tracked, a)
    engine.quest_start(&log, "rats")
    testing.expect_value(t, log.tracked, a) // the first one stays tracked
    testing.expect_value(t, engine.quest_notify(&log, "kill:slime", 2), 1)
    testing.expect_value(t, log.quests[a].objectives[1].count, 2)
    testing.expect(t, engine.quest_progress(&log, "cellar", "talk"))
    testing.expect(t, !engine.quest_progress(&log, "cellar", "talk")) // done already
    engine.quest_events_clear(&log)
    engine.quest_notify(&log, "kill:slime", 5) // clamped to need
    testing.expect_value(t, log.quests[a].objectives[1].count, 3)
    testing.expect_value(t, engine.quest_state(&log, "cellar"), engine.Quest_State.Complete) // the optional one is not needed
    kinds: bit_set[engine.Quest_Event_Kind]
    for e in engine.quest_events(&log) { kinds += {e.kind} }
    testing.expect(t, kinds >= {.Progress, .Objective_Done, .Completed, .Tracked})
    testing.expect_value(t, log.tracked, b) // the next active quest is tracked
    order := engine.quest_journal_order(&log)
    testing.expect(t, len(order) == 2 && order[0] == b && order[1] == a)
    engine.quest_notify(&log, "kill:rat")
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.quest_log_write(&w, &log)
    testing.expect(t, engine.quest_fail(&log, "rats"))
    testing.expect_value(t, log.tracked, -1)
    // load onto a freshly defined log
    l2 := engine.quest_log_make()
    defer engine.quest_log_destroy(&l2)
    a2 := engine.quest_add(&l2, "cellar", "The cellar key", "")
    engine.quest_objective(&l2, a2, "talk", "Talk")
    engine.quest_objective(&l2, a2, "slimes", "Slimes", need = 3, event = "kill:slime")
    engine.quest_objective(&l2, a2, "gel", "Gel", need = 2, optional = true)
    b2 := engine.quest_add(&l2, "rats", "Rats", "")
    engine.quest_objective(&l2, b2, "rats", "Rats", need = 2, event = "kill:rat")
    r := engine.ser_reader(w.buf[:])
    testing.expect(t, engine.quest_log_read(&r, &l2))
    testing.expect_value(t, engine.quest_state(&l2, "cellar"), engine.Quest_State.Complete)
    testing.expect_value(t, engine.quest_state(&l2, "rats"), engine.Quest_State.Active)
    testing.expect_value(t, l2.quests[b2].objectives[0].count, 1)
    testing.expect_value(t, l2.tracked, b2)
    engine.quest_notify(&l2, "kill:rat")
    testing.expect_value(t, engine.quest_state(&l2, "rats"), engine.Quest_State.Complete)
    // journal and tracker draw
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    js: engine.Quest_Journal_Ui
    engine.ui_hud_begin(&ui)
    engine.ui_quest_journal_draw(&ui, &js, &log, {0, 0, 400, 200})
    box := engine.ui_quest_tracker(&ui, &l2, {400, 0})
    cmds := engine.ui_end(&ui)
    testing.expect(t, len(cmds) > 20)
    testing.expect_value(t, box.w, 0) // nothing active to track in l2
    testing.expect_value(t, js.nrows, 2)
    l2.quests[a2].state = .Failed
    l2.quests[a2].objectives[1].count = 1
    l2.starts = 77
    truncated := engine.ser_reader(w.buf[:len(w.buf) - 1])
    testing.expect(t, !engine.quest_log_read(&truncated, &l2))
    testing.expect_value(t, l2.quests[a2].state, engine.Quest_State.Failed)
    testing.expect_value(t, l2.quests[a2].objectives[1].count, 1)
    testing.expect_value(t, l2.starts, 77)
}

// Minimap: fit, the world <-> map transform (with rotation), the circle's
// inside test, markers clipped to the map, objectives pinned to the edge.
@(test)
test_minimap_transform :: proc(t: ^testing.T) {
    m := engine.minimap_make({100, 50, 200, 100})
    engine.minimap_fit(&m, {0, 0}, {40, 10}, 0)
    testing.expect_value(t, m.zoom, 5) // min(200 / 40, 100 / 10)
    testing.expect_value(t, engine.minimap_to_map(&m, {20, 5}), [2]f32{200, 100})
    testing.expect_value(t, engine.minimap_to_map(&m, {0, 0}), [2]f32{100, 75})
    engine.minimap_heading_up(&m, math.PI / 2) // heading +y (down the world) points up the map
    q := engine.minimap_to_map(&m, {20, 6})
    testing.expect(t, abs(q.x - 200) < 1e-3 && abs(q.y - 95) < 1e-3)
    back := engine.minimap_to_world(&m, q)
    testing.expect(t, abs(back.x - 20) < 1e-3 && abs(back.y - 6) < 1e-3)
    c := engine.minimap_make({0, 0, 100, 100}, .Circle)
    testing.expect(t, engine.minimap_inside(&c, {50, 50}))
    testing.expect(t, !engine.minimap_inside(&c, {3, 3})) // a corner of the rect, outside the circle
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    engine.ui_hud_begin(&ui)
    c.zoom = 1
    engine.minimap_begin(&ui, &c)
    first := len(ui.cmds) // the border is outside; everything after it is clipped
    testing.expect(t, engine.minimap_marker(&ui, &c, {0, 0}, .Square, {255, 0, 0, 255}, 6))
    testing.expect(t, !engine.minimap_marker(&ui, &c, {80, 80}, .Square, {255, 0, 0, 255}, 6)) // off the map
    c.fog = proc(user: rawptr, p: [2]f32) -> bool { return p.x < 10 }
    testing.expect(t, !engine.minimap_marker(&ui, &c, {20, 0}, .Dot, {255, 0, 0, 255}, 6)) // in fog
    testing.expect(t, engine.minimap_objective(&ui, &c, {500, 0}, {255, 200, 0, 255}))     // pinned
    engine.minimap_arrow(&ui, &c, {0, 0}, 0, {255, 255, 255, 255}, 12)
    engine.minimap_end(&ui, &c)
    cmds := engine.ui_end(&ui)
    for cmd in cmds[first:] { // everything stays inside the map
        testing.expect(t, cmd.rect.x >= -0.01 && cmd.rect.y >= -0.01 && cmd.rect.x + cmd.rect.w <= 100.01 && cmd.rect.y + cmd.rect.h <= 100.01)
    }
    testing.expect(t, !ui.clipping) // restored
}

// ui_cmds_fade fades and moves only what was drawn after `first`.
@(test)
test_ui_cmds_fade :: proc(t: ^testing.T) {
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    engine.ui_hud_begin(&ui)
    engine.ui_rect(&ui, {0, 0, 10, 10}, {255, 255, 255, 200})
    first := len(ui.cmds)
    engine.ui_rect(&ui, {5, 5, 10, 10}, {255, 0, 0, 200})
    engine.ui_cmds_fade(&ui, first, 0.5, {0, 7})
    cmds := engine.ui_end(&ui)
    testing.expect_value(t, cmds[first - 1].color[3], 200)
    testing.expect_value(t, cmds[first].color[3], 100)
    testing.expect_value(t, cmds[first].rect.y, 12)
}

// The shared menu draws another language in the TrueType chain (no word
// mixes the HUD sans with fallback glyphs); English keeps the HUD sans.
@(test)
test_game_menu_language_font :: proc(t: ^testing.T) {
    controls: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&controls)
    engine.input_action_map_load_text(&controls, GAME_MENU_TEST_CONTROLS)
    m: engine.Game_Menu
    engine.game_menu_init(&m, "Test Game", "", &controls, GAME_MENU_TEST_CONTROLS, GAME_MENU_TEST_REBINDABLE[:])
    engine.game_menu_enable_language(&m)
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    for lang in ([]engine.Game_Lang{.English, .Czech}) {
        m.settings.language = lang
        engine.game_menu_open(&m, .Title)
        engine.ui_hud_begin(&ui)
        engine.game_menu_draw(&m, &ui, {640, 360}, 1)
        sans, ttf := 0, 0
        for c in engine.ui_end(&ui) {
            if c.glyph == 0 { continue }
            if c.font == 0 { sans += 1 } else { ttf += 1 }
        }
        if lang == .English { testing.expect(t, sans > 20 && ttf == 0) } else { testing.expect(t, ttf > 20 && sans == 0) }
        testing.expect_value(t, ui.hud_font, engine.Ui_Font.Sans) // restored
    }
}
