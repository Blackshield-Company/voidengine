package voidengine_test

import "core:strings"
import "core:testing"
import engine "../src/core"

ABL_STARTER_JSON :: #load("../examples/topdown_rpg/data/abilities.json", string)

@(private = "file")
load_starter :: proc(t: ^testing.T) -> (db: engine.Ability_Db, ok: bool) {
    errs: []string
    db, errs = engine.ability_db_parse(ABL_STARTER_JSON)
    for e in errs { testing.expectf(t, false, "starter data: %s", e) }
    return db, len(errs) == 0
}

// The starter's data loads: stats, derived hp, blocks, full resources.
@(test)
test_abl_load_starter :: proc(t: ^testing.T) {
    db, ok := load_starter(t)
    defer engine.ability_db_destroy(&db)
    if !ok { return }
    testing.expect_value(t, len(db.abilities), 3)
    testing.expect_value(t, db.global_cooldown, 0.5)
    hp, mana := engine.ability_db_stat(&db, "hp"), engine.ability_db_stat(&db, "mana")
    hero := engine.caster_make(&db, "hero", 1)
    testing.expect_value(t, engine.stat_get(&db, &hero, hp), 6) // 2 + vitality 4
    testing.expect_value(t, engine.resource_get(&db, &hero, hp), 6)
    testing.expect_value(t, engine.resource_get(&db, &hero, mana), 40)
    testing.expect_value(t, hero.abilities[2].def, engine.ability_db_ability(&db, "ember"))
    testing.expect_value(t, hero.abilities[2].charges, 2)
    slime := engine.caster_make(&db, "slime", 2)
    testing.expect_value(t, engine.stat_get(&db, &slime, hp), 3)
    testing.expect_value(t, slime.abilities[0].def, -1)
    // derived: raising vitality raises max hp; lowering it clamps the current value
    vit := engine.ability_db_stat(&db, "vitality")
    engine.stat_set_base(&hero, vit, 5)
    testing.expect_value(t, engine.stat_get(&db, &hero, hp), 7)
    engine.stat_set_base(&hero, vit, 0)
    testing.expect_value(t, engine.stat_get(&db, &hero, hp), 2)
    testing.expect_value(t, engine.resource_get(&db, &hero, hp), 2)
}

// Modifier order: (base + flat) * (1 + sum of percent) * each multiply, then
// override, then clamp; removing a source recomputes.
@(test)
test_abl_modifier_order :: proc(t: ^testing.T) {
    db, errs := engine.ability_db_parse(`{"stats": [{"name": "power", "base": 10, "min": 0, "max": 40}],
        "effects": [{"name": "e", "duration": 1, "mods": [{"stat": "power", "op": "flat", "value": 1}]}],
        "abilities": []}`)
    defer engine.ability_db_destroy(&db)
    testing.expect_value(t, len(errs), 0)
    c := engine.caster_make(&db, "", 1)
    P :: 0
    engine.stat_mod_add(&c, {stat = P, op = .Multiply, value = 1.5, source = 3})
    engine.stat_mod_add(&c, {stat = P, op = .Percent_Add, value = 0.5, source = 2})
    engine.stat_mod_add(&c, {stat = P, op = .Flat, value = 5, source = 1})
    engine.stat_mod_add(&c, {stat = P, op = .Percent_Add, value = 0.5, source = 2})
    testing.expect_value(t, engine.stat_get(&db, &c, P), 40) // (10 + 5) * 2 * 1.5 = 45, clamped to 40
    engine.stat_mods_remove_source(&c, 3)
    testing.expect_value(t, engine.stat_get(&db, &c, P), 30) // the order of adding does not matter
    engine.stat_mod_add(&c, {stat = P, op = .Override, value = 7, source = 4})
    testing.expect_value(t, engine.stat_get(&db, &c, P), 7)
    engine.stat_mod_add(&c, {stat = P, op = .Override, value = 9, source = 5})
    testing.expect_value(t, engine.stat_get(&db, &c, P), 9) // the last override wins
    engine.stat_mods_remove_source(&c, 4)
    engine.stat_mods_remove_source(&c, 5)
    engine.effect_apply(&db, &c, 0, 9) // effect modifiers count after the caster's own
    testing.expect_value(t, engine.stat_get(&db, &c, P), 32) // (10 + 5 + 1) * 2
    engine.caster_step(&db, &c, 1)
    testing.expect_value(t, engine.stat_get(&db, &c, P), 30) // expired
}

// Stacking rules, ticks scaling with stacks, dispel by tag, source tracking.
@(test)
test_abl_effect_stacking :: proc(t: ^testing.T) {
    db, ok := load_starter(t)
    defer engine.ability_db_destroy(&db)
    if !ok { return }
    hp := engine.ability_db_stat(&db, "hp")
    burning, regen := engine.ability_db_effect(&db, "burning"), engine.ability_db_effect(&db, "regeneration")
    s := engine.caster_make(&db, "slime", 2)
    for _ in 0 ..< 5 { engine.effect_apply(&db, &s, burning, 1) }
    testing.expect_value(t, s.neffects, 1)
    testing.expect_value(t, engine.effect_stacks(&s, burning), 3) // capped
    engine.caster_events_clear(&s)
    engine.caster_step(&db, &s, 1)
    testing.expect_value(t, engine.resource_get(&db, &s, hp), 1.5) // 3 - 0.5 * 3 stacks
    ticks := 0
    for e in engine.caster_events(&s) { if e.kind == .Effect_Tick { ticks += 1; testing.expect_value(t, e.amount, -1.5); testing.expect_value(t, e.source, 1) } }
    testing.expect_value(t, ticks, 1)
    // refresh: one instance, time restarts
    h := engine.caster_make(&db, "hero", 1)
    engine.effect_apply(&db, &h, regen, 1)
    engine.caster_step(&db, &h, 4)
    engine.effect_apply(&db, &h, regen, 7)
    testing.expect_value(t, h.neffects, 1)
    testing.expect_value(t, h.effects[0].remaining, 6)
    testing.expect_value(t, h.effects[0].source, 7)
    // dispel by tag: fire goes, the heal stays
    engine.effect_apply(&db, &h, burning, 2)
    testing.expect(t, engine.effect_has_tag(&db, &h, "fire"))
    testing.expect_value(t, engine.effect_dispel_tag(&db, &h, "fire"), 1)
    testing.expect(t, !engine.effect_has_tag(&db, &h, "fire"))
    testing.expect(t, engine.effect_has_tag(&db, &h, "heal"))
    testing.expect_value(t, engine.effect_remove_source(&h, 7), 1)
    testing.expect_value(t, h.neffects, 0)
    // independent: one instance per apply
    db2, errs := engine.ability_db_parse(`{"stats": [{"name": "hp", "base": 10, "resource": true}],
        "effects": [{"name": "bleed", "duration": 2, "stacking": "independent", "tick": {"every": 1, "stat": "hp", "amount": -1}}]}`)
    defer engine.ability_db_destroy(&db2)
    testing.expect_value(t, len(errs), 0)
    b := engine.caster_make(&db2, "", 3)
    engine.effect_apply(&db2, &b, 0, 1)
    engine.caster_step(&db2, &b, 1)
    engine.effect_apply(&db2, &b, 0, 2)
    testing.expect_value(t, b.neffects, 2)
    engine.caster_step(&db2, &b, 1) // both tick; the first one ends
    testing.expect_value(t, b.current[0], 7)
    testing.expect_value(t, b.neffects, 1)
    engine.caster_step(&db2, &b, 1)
    testing.expect_value(t, b.current[0], 6)
    testing.expect_value(t, b.neffects, 0)
}

// Using abilities: costs, cooldowns, the global cooldown, charges, cast
// time, range and target checks, a buff applied and expiring.
@(test)
test_abl_ability_use :: proc(t: ^testing.T) {
    db, ok := load_starter(t)
    defer engine.ability_db_destroy(&db)
    if !ok { return }
    mana, attack := engine.ability_db_stat(&db, "mana"), engine.ability_db_stat(&db, "attack")
    hero := engine.caster_make(&db, "hero", 1)
    slime := engine.caster_make(&db, "slime", 2)
    self := engine.Ability_Target{kind = .Self}
    // battle cry: stamina paid, cooldown, fury on
    r, _ := engine.ability_use(&db, &hero, 1, self)
    testing.expect_value(t, r, engine.Ability_Use.Fired)
    testing.expect_value(t, hero.current[engine.ability_db_stat(&db, "stamina")], 20)
    testing.expect_value(t, engine.stat_get(&db, &hero, attack), 1.5)
    testing.expect_value(t, engine.stat_get_name(&db, &hero, "speed"), 1.25)
    c := engine.ability_can_use(&db, &hero, 1, self)
    testing.expect_value(t, c.reason, engine.Ability_Fail.Global_Cooldown)
    engine.caster_step(&db, &hero, 0.5)
    c = engine.ability_can_use(&db, &hero, 1, self)
    testing.expect_value(t, c.reason, engine.Ability_Fail.Cooldown)
    testing.expect(t, abs(c.wait - 11.5) < 1e-4)
    testing.expect(t, engine.ability_cooldown_fraction(&db, &hero, 1) > 0.9)
    for _ in 0 ..< 270 { engine.caster_step(&db, &hero, 1.0 / 60) } // 4.5 s more: fury (5 s) is over
    testing.expect_value(t, engine.stat_get(&db, &hero, attack), 1)
    expired := false
    for e in engine.caster_events(&hero) { if e.kind == .Effect_Expired && e.effect == engine.ability_db_effect(&db, "fury") { expired = true } }
    testing.expect(t, expired)
    // ember: a unit target in range, a cast time, two charges
    far := engine.Ability_Target{kind = .Unit, unit = 2, from = {0, 0}, point = {200, 0}}
    near := engine.Ability_Target{kind = .Unit, unit = 2, from = {0, 0}, point = {40, 0}}
    testing.expect_value(t, engine.ability_can_use(&db, &hero, 2, far).reason, engine.Ability_Fail.Out_Of_Range)
    testing.expect_value(t, engine.ability_can_use(&db, &hero, 2, self).reason, engine.Ability_Fail.Wrong_Target)
    m0 := hero.current[mana]
    r, _ = engine.ability_use(&db, &hero, 2, near)
    testing.expect_value(t, r, engine.Ability_Use.Casting)
    testing.expect_value(t, hero.current[mana], m0) // paid when the cast completes
    testing.expect_value(t, engine.ability_can_use(&db, &hero, 0, self).reason, engine.Ability_Fail.Casting)
    engine.caster_events_clear(&hero)
    done := -1
    for i in 0 ..< 30 {
        engine.caster_step(&db, &hero, 1.0 / 60)
        for e in engine.caster_events(&hero) { if e.kind == .Cast_Done && done < 0 { done = i } }
        engine.caster_events_clear(&hero)
    }
    testing.expect_value(t, done, 14) // 0.25 s at 60 Hz
    targets := [?]^engine.Caster{&slime}
    testing.expect(t, engine.ability_finish_cast(&db, &hero, 2, targets[:]))
    testing.expect_value(t, hero.current[mana], m0 - 12) // mana was full: regen had nothing to add
    testing.expect_value(t, engine.effect_stacks(&slime, engine.ability_db_effect(&db, "burning")), 1)
    testing.expect_value(t, slime.current[engine.ability_db_stat(&db, "hp")], 2.5) // the instant kick
    testing.expect_value(t, hero.abilities[2].charges, 1)
    // second charge at once (after the global cooldown), then none left
    for _ in 0 ..< 30 { engine.caster_step(&db, &hero, 1.0 / 60) }
    r, _ = engine.ability_use(&db, &hero, 2, near)
    testing.expect_value(t, r, engine.Ability_Use.Casting)
    for _ in 0 ..< 16 { engine.caster_step(&db, &hero, 1.0 / 60) }
    testing.expect(t, engine.ability_finish_cast(&db, &hero, 2, targets[:]))
    testing.expect_value(t, hero.abilities[2].charges, 0)
    for _ in 0 ..< 30 { engine.caster_step(&db, &hero, 1.0 / 60) }
    testing.expect_value(t, engine.ability_can_use(&db, &hero, 2, near).reason, engine.Ability_Fail.No_Charges)
    for _ in 0 ..< 60 * 4 { engine.caster_step(&db, &hero, 1.0 / 60) } // the first charge is back after 4 s
    testing.expect(t, hero.abilities[2].charges >= 1)
    // not enough mana
    hero.current[mana] = 5
    c = engine.ability_can_use(&db, &hero, 0, self)
    testing.expect_value(t, c.reason, engine.Ability_Fail.Cost)
    testing.expect_value(t, c.stat, mana)
    testing.expect_value(t, engine.ability_fail_text(&db, c), "Not enough mana")
}

// Every error names its place; a file with errors loads nothing.
@(test)
test_abl_json_errors :: proc(t: ^testing.T) {
    expect_err :: proc(t: ^testing.T, text, want: string, loc := #caller_location) {
        db, errs := engine.ability_db_parse(text)
        defer engine.ability_db_destroy(&db)
        found := false
        for e in errs { if strings.contains(e, want) { found = true } }
        testing.expectf(t, found, "want an error containing %q, got %v", want, errs, loc = loc)
        testing.expect(t, len(db.stats) == 0 && len(db.abilities) == 0, loc = loc)
    }
    expect_err(t, `{"stats": [`, "not valid JSON")
    expect_err(t, `[]`, "one object")
    expect_err(t, `{"stats": []}`, "at least one stat")
    expect_err(t, `{"stats": [{"name": "hp", "bse": 3}]}`, `stats[0]: unknown field "bse"`)
    expect_err(t, `{"stats": [{"name": "hp"}, {"name": "hp"}]}`, `"hp" is used twice`)
    expect_err(t, `{"stats": [{"name": "Hit Points"}]}`, "lowercase")
    expect_err(t, `{"stats": [{"name": "a", "derived": [{"from": "b"}]}, {"name": "b"}]}`, `stats[0].derived[0]: "b" must come before "a"`)
    expect_err(t, `{"stats": [{"name": "hp", "resource": true}], "abilities": [{"name": "x", "costs": [{"stat": "manna", "amount": 3}], "self_effects": []}]}`,
        `abilities[0].costs[0].stat: unknown stat "manna" (known: hp)`)
    expect_err(t, `{"stats": [{"name": "hp"}], "effects": [{"name": "e", "duration": 1, "tick": {"every": 1, "stat": "hp", "amount": 1}}]}`, "not a resource stat")
    expect_err(t, `{"stats": [{"name": "hp"}], "effects": [{"name": "e", "duration": 1, "mods": [{"stat": "hp", "op": "add", "value": 1}]}]}`, `mods[0].op: unknown "add"`)
    expect_err(t, `{"stats": [{"name": "hp"}], "effects": [{"name": "e", "duration": 1}], "abilities": [{"name": "a", "target": "area", "effects": ["e"]}]}`, "needs a radius")
    expect_err(t, `{"stats": [{"name": "hp"}], "effects": [{"name": "e", "duration": 1}], "abilities": [{"name": "a", "effects": ["f"]}]}`, `unknown effect "f" (known: e)`)
    expect_err(t, `{"stats": [{"name": "hp"}], "blocks": {"hero": {"hq": 3}}}`, `blocks.hero.hq: unknown stat "hq"`)
    expect_err(t, `{"stats": [{"name": "hp"}], "effects": [{"name": "e", "duration": 1, "stacking": "stak"}]}`, `unknown "stak"`)
    // many errors at once
    _, errs := engine.ability_db_parse(`{"stats": [{"name": "a", "x": 1, "y": 2}], "effects": [{"name": "b"}]}`)
    testing.expect(t, len(errs) >= 3)
    _, ferrs := engine.ability_db_load_file("/nonexistent/abilities.json")
    testing.expect(t, len(ferrs) == 1 && strings.contains(ferrs[0], "cannot read"))
}

// Save / load round trip mid-fight; the two copies then run identically.
@(test)
test_abl_save_load :: proc(t: ^testing.T) {
    db, ok := load_starter(t)
    defer engine.ability_db_destroy(&db)
    if !ok { return }
    hero := engine.caster_make(&db, "hero", 1)
    engine.ability_use(&db, &hero, 1, {kind = .Self})
    engine.ability_use(&db, &hero, 0, {kind = .Self}) // global cooldown: fails
    engine.caster_step(&db, &hero, 0.6)
    engine.ability_use(&db, &hero, 0, {kind = .Self})
    engine.effect_apply(&db, &hero, engine.ability_db_effect(&db, "burning"), 5)
    engine.stat_mod_add(&hero, {stat = engine.ability_db_stat(&db, "attack"), op = .Flat, value = 2, source = 77})
    engine.ability_use(&db, &hero, 2, {kind = .Unit, unit = 2, point = {10, 0}}) // a cast in progress
    engine.caster_step(&db, &hero, 0.1)
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.caster_write(&w, &db, &hero)
    copy_ := engine.caster_make(&db, "hero", 0)
    r := engine.ser_reader(w.buf[:])
    testing.expect(t, engine.caster_read(&r, &db, &copy_))
    testing.expect_value(t, engine.caster_hash(&db, &copy_), engine.caster_hash(&db, &hero))
    testing.expect_value(t, engine.stat_get_name(&db, &copy_, "attack"), engine.stat_get_name(&db, &hero, "attack"))
    for _ in 0 ..< 300 {
        engine.caster_step(&db, &hero, 1.0 / 60)
        engine.caster_step(&db, &copy_, 1.0 / 60)
    }
    testing.expect_value(t, engine.caster_hash(&db, &copy_), engine.caster_hash(&db, &hero))
    // damaged data fails cleanly
    bad := engine.ser_reader(w.buf[:len(w.buf) / 2])
    junk := engine.caster_make(&db, "hero", 0)
    before := engine.caster_hash(&db, &junk)
    testing.expect(t, !engine.caster_read(&bad, &db, &junk))
    testing.expect_value(t, engine.caster_hash(&db, &junk), before)
}

// Hot reload: new numbers swap in, a changed structure asks for a restart,
// a broken file keeps the old data.
@(test)
test_abl_hot_reload :: proc(t: ^testing.T) {
    db, ok := load_starter(t)
    defer engine.ability_db_destroy(&db)
    if !ok { return }
    res, _ := engine.ability_db_reload(&db, ABL_STARTER_JSON)
    testing.expect_value(t, res, engine.Ability_Reload.Unchanged)
    tuned, _ := strings.replace(ABL_STARTER_JSON, `"cooldown": 8`, `"cooldown": 6`, 1, context.temp_allocator)
    res, _ = engine.ability_db_reload(&db, tuned)
    testing.expect_value(t, res, engine.Ability_Reload.Reloaded)
    testing.expect_value(t, db.abilities[engine.ability_db_ability(&db, "mend")].cooldown, 6)
    renamed, _ := strings.replace_all(ABL_STARTER_JSON, `"mend"`, `"mend2"`, context.temp_allocator) // the name and the hero's list
    res, _ = engine.ability_db_reload(&db, renamed)
    testing.expect_value(t, res, engine.Ability_Reload.Restart)
    errs: []string
    res, errs = engine.ability_db_reload(&db, `{"stats": 3}`)
    testing.expect_value(t, res, engine.Ability_Reload.Invalid)
    testing.expect(t, len(errs) > 0)
    testing.expect_value(t, db.abilities[engine.ability_db_ability(&db, "mend")].cooldown, 6) // kept
}
