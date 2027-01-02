package voidengine_test

// Every reader of a text or save format, fed a few thousand damaged copies of
// a good file: bytes flipped, pieces cut out or doubled, values replaced by
// extreme or wrong ones. It may refuse the file or read something odd; it must
// not crash, hang, leak or ask for absurd amounts of memory. The damage is
// seeded, so a failure repeats.

import "core:strings"
import "core:testing"
import engine "../src/core"

@(private="file")
SWAPS := [?]string{"-1", "0", "1e999", "-1e999", "99999999999999999999", "2147483648", "null", "true", "[]", "{}", `""`, `"x"`, "[[[]]]", "1.5"}

// A damaged copy of `src` (temp allocator).
@(private="file")
damage :: proc(r: ^engine.Rng, src: []u8, text: bool) -> []u8 {
    pick :: proc(r: ^engine.Rng, n: int) -> int { return int(engine.rng_next(r) % u64(max(n, 1))) }
    out := make([dynamic]u8, context.temp_allocator)
    append(&out, ..src)
    for _ in 0 ..= pick(r, 3) {
        if len(out) == 0 { break }
        at := pick(r, len(out))
        switch pick(r, text ? 7 : 6) {
        case 0: out[at] = u8(engine.rng_next(r))
        case 1: out[at] ~= 1 << uint(pick(r, 8))
        case 2: resize(&out, at)
        case 3: remove_range(&out, at, min(at + 1 + pick(r, 12), len(out)))
        case 4: // a piece twice
            piece := strings.clone(string(out[at:min(at + 1 + pick(r, 40), len(out))]), context.temp_allocator)
            inject_at(&out, at, ..transmute([]u8)piece)
        case 5: // a field of ones (a length, an index, a sign)
            for k in at ..< min(at + 4, len(out)) { out[k] = 0xff }
        case 6: // another value in place of one
            for at < len(out) && out[at] != ':' && out[at] != ',' { at += 1 }
            end := at + 1
            for end < len(out) && out[end] != ',' && out[end] != '}' && out[end] != ']' && out[end] != '\n' { end += 1 }
            if at >= len(out) || end > len(out) { continue }
            remove_range(&out, at + 1, end)
            inject_at(&out, at + 1, ..transmute([]u8)SWAPS[pick(r, len(SWAPS))])
        }
    }
    return out[:]
}

@(private="file")
mutate :: proc(src: string, rounds: int, read: proc(data: []u8)) {
    r := engine.rng_make(2026)
    read(transmute([]u8)src)
    for _ in 0 ..< rounds {
        read(damage(&r, transmute([]u8)src, true))
        free_all(context.temp_allocator)
    }
}

@(test)
test_mutated_scene_doc :: proc(t: ^testing.T) {
    mutate(#load("../templates/scenes/3d.vscene.json", string), 3000, proc(data: []u8) {
        doc, err := engine.scene_doc_parse(string(data))
        engine.scene_doc_destroy(&doc)
        _ = err
    })
}

@(test)
test_mutated_world_desc :: proc(t: ^testing.T) {
    mutate(#load("../examples/world_lab/lab.vworld.json", string), 3000, proc(data: []u8) {
        d, _ := engine.world_desc_parse(string(data), context.temp_allocator)
        _ = d
    })
}

@(test)
test_mutated_weapons :: proc(t: ^testing.T) {
    mutate(engine.WEAPONS_STARTER_JSON, 3000, proc(data: []u8) {
        db, _ := engine.weapon_db_parse(string(data))
        engine.weapon_db_destroy(&db)
    })
}

@(test)
test_mutated_abilities :: proc(t: ^testing.T) {
    mutate(ABL_STARTER_JSON, 3000, proc(data: []u8) {
        db, _ := engine.ability_db_parse(string(data))
        engine.ability_db_destroy(&db)
    })
}

@(test)
test_mutated_rhythm_chart :: proc(t: ^testing.T) {
    mutate(#load("../examples/rhythm/data/chart.json", string), 1000, proc(data: []u8) {
        c, _ := engine.rhythm_chart_parse(string(data))
        engine.rhythm_chart_destroy(&c)
    })
}

@(test)
test_mutated_sequence :: proc(t: ^testing.T) {
    mutate(#load("../examples/stealth_yard/scenes/intro.vseq.json", string), 3000, proc(data: []u8) {
        seq: engine.R3D_Sequence
        engine.r3d_seq_parse(string(data), &seq)
        engine.r3d_seq_destroy(&seq)
    })
}

@(test)
test_mutated_dialogue_script :: proc(t: ^testing.T) {
    mutate(TEST_DIALOGUE, 3000, proc(data: []u8) {
        s, errs := engine.dialogue_parse(string(data))
        defer engine.dialogue_script_destroy(&s)
        for e in errs { delete(e) }
        delete(errs)
        r: engine.Dialogue_Runner
        defer engine.dialogue_runner_destroy(&r)
        engine.dialogue_start(&r, &s, "start")
        for _ in 0 ..< 40 {
            #partial switch engine.dialogue_state(&r) {
            case .Choice: engine.dialogue_choose(&r, 0)
            case .Line: engine.dialogue_advance(&r); engine.dialogue_advance(&r)
            }
        }
    })
}

@(test)
test_mutated_controls_and_settings :: proc(t: ^testing.T) {
    mutate("run: LSHIFT PAD_X\njump: SPACE PAD_A MOUSE_LEFT KEY_300\naxis look: MOUSE_X*0.004 -PAD_RIGHTX*2 +run\nmaster 0.5\n", 3000, proc(data: []u8) {
        m: engine.Input_Action_Map
        defer engine.input_action_map_destroy(&m)
        engine.input_action_map_load_text(&m, string(data))
        engine.input_action_map_merge_text(&m, string(data))
        engine.game_settings_from_text(string(data))
    })
}

// A saved conversation. A refused one leaves the running conversation alone.
@(test)
test_mutated_dialogue_save :: proc(t: ^testing.T) {
    s, errs := engine.dialogue_parse(TEST_DIALOGUE)
    defer engine.dialogue_script_destroy(&s)
    delete(errs)
    r: engine.Dialogue_Runner
    defer engine.dialogue_runner_destroy(&r)
    engine.dialogue_start(&r, &s, "start")
    engine.dialogue_advance(&r); engine.dialogue_advance(&r)
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.dialogue_save(&r, &w)
    rng := engine.rng_make(7)
    for i in 0 ..< 3000 {
        bad := damage(&rng, w.buf[8:], false) // behind the script's hash
        data := make([dynamic]u8, context.temp_allocator)
        append(&data, ..w.buf[:8])
        append(&data, ..bad)
        q: engine.Dialogue_Runner
        engine.dialogue_start(&q, &s, "start")
        text, history := strings.clone(q.text, context.temp_allocator), len(q.history)
        if engine.dialogue_load(&q, &s, data[:]) {
            engine.dialogue_choose(&q, 0)
            engine.dialogue_advance(&q)
        } else {
            testing.expectf(t, q.text == text && len(q.history) == history && q.script == &s, "round %d: refused, but the conversation changed", i)
        }
        engine.dialogue_runner_destroy(&q)
        free_all(context.temp_allocator)
        if testing.failed(t) { return }
    }
}

// A saved squad battle: refused, or a battle the AI can go on with.
@(test)
test_mutated_squad_battle :: proc(t: ^testing.T) {
    make_battle :: proc(b: ^engine.Squad_Battle) {
        engine.squad_battle_init(b, 14, 10, 3)
        engine.squad_map_set_obstacle(&b.m, {4, 2}, .Half, 20)
        engine.squad_map_set_obstacle(&b.m, {6, 4}, .Full)
        for i in 0 ..< 3 {
            engine.squad_add_unit(b, {team = 0, tile = {1, 2 + i * 3}, hp = 9, aim = 70, mobility = 5, damage = {3, 5}})
            engine.squad_add_unit(b, {team = 1, tile = {12, 2 + i * 3}, hp = 9, aim = 65, mobility = 5, damage = {3, 5}})
        }
        engine.squad_battle_start(b, 2)
    }
    b: engine.Squad_Battle
    make_battle(&b)
    defer engine.squad_battle_destroy(&b)
    for _ in 0 ..< 3 { engine.squad_ai_phase(&b) }
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.squad_battle_write(&b, &w)
    rng := engine.rng_make(7)
    for i in 0 ..< 1500 {
        q: engine.Squad_Battle
        make_battle(&q)
        before := engine.squad_battle_hash(&q)
        if engine.squad_battle_load(&q, damage(&rng, w.buf[:], false)) {
            engine.squad_ai_phase(&q)
        } else {
            testing.expectf(t, engine.squad_battle_hash(&q) == before, "round %d: refused, but the battle changed", i)
        }
        engine.squad_battle_destroy(&q)
        free_all(context.temp_allocator)
        if testing.failed(t) { return }
    }
}

@(test)
test_mutated_card_deck :: proc(t: ^testing.T) {
    d := engine.card_deck_make({1, 2, 3, 4, 5, 6, 7, 8}, 9)
    defer engine.card_deck_destroy(&d)
    engine.card_draw(&d, 3)
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.card_deck_save(&d, &w)
    rng := engine.rng_make(7)
    for _ in 0 ..< 3000 {
        q: engine.Card_Deck
        r := engine.ser_reader(damage(&rng, w.buf[:], false))
        if engine.card_deck_load(&q, &r) { engine.card_draw(&q, 2) }
        engine.card_deck_destroy(&q)
        free_all(context.temp_allocator)
    }
}
