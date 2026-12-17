package topdown_rpg

// The game kit in the simulation: items in a bag with equip slots
// (inventory_grid.odin), the quests (quest.odin) and stats, effects and
// abilities from data/abilities.json (abilities.odin). All of it is part of
// Sim: fixed step, deterministic, saved with the rest.
//
//   1 Mend (mana)        heals one heart every two seconds for six
//   2 Battle cry (stamina) swings hit half again as hard, you move faster
//   3 Ember (mana)       a coal at the nearest slime: it burns (two charges)
//   R                    drink a healing draught from the bag
// The hero's hearts and each slime's health stay ve.Health; the casters'
// hp resource mirrors them each step (effects heal and burn through it).

import "base:runtime"
import "core:fmt"
import "core:math"
import ve "voidengine:core"

// The data file is compiled in (#load), so a game made with new-game.sh
// carries it; a window run also watches the file next to the sources for
// tuning changes (hot reload, render.odin).
ABILITIES_JSON :: #load("data/abilities.json", string)
ABILITIES_FILE :: "data/abilities.json"

abl: ve.Ability_Db
items: ve.Item_Db
kit_ok: bool

Stat_Ids :: struct { hp, mana, stamina, attack, speed: int }
STAT: Stat_Ids

Item :: enum i32 { Rusty_Blade, Iron_Blade, Draught, Gel, Key, Charm }

EQUIP_WEAPON, EQUIP_CHARM :: u8(1), u8(2)
BAG_COLS, BAG_ROWS :: 4, 3
WEAPON_SLOT :: BAG_COLS * BAG_ROWS
CHARM_SLOT :: WEAPON_SLOT + 1
EQUIP_SOURCE :: u32(0xE000_0000) // modifier source of equipped items
HERO_ID :: u32(1)                // caster ids: the hero 1, slime i is i + 2

// Parses the ability data and fills the item table (once).
kit_init :: proc() {
    if kit_ok { return }
    // This database outlives any one game or test: do not tie it to a caller's arena.
    previous := context.allocator
    context.allocator = runtime.heap_allocator()
    defer { context.allocator = previous }
    errs: []string
    abl, errs = ve.ability_db_parse(ABILITIES_JSON)
    if len(errs) > 0 {
        for e in errs { fmt.eprintln("abilities.json:", e) }
        panic("data/abilities.json is invalid")
    }
    kit_stats()
    C :: proc(r, g, b: u8) -> ve.Ui_Color { return {r, g, b, 255} }
    add :: proc(d: ve.Item_Def) { ve.item_db_add(&items, d) }
    add({id = "rusty_blade", name = "Rusty blade", description = "It has seen better cellars.", stats = "Weapon", max_stack = 1, icon = .Sword, color = C(170, 150, 130), equip = EQUIP_WEAPON})
    add({id = "iron_blade", name = "Iron blade", description = "The warden's spare.", stats = "Weapon  +1 attack", max_stack = 1, icon = .Sword, color = C(200, 220, 255), equip = EQUIP_WEAPON})
    add({id = "draught", name = "Healing draught", description = "Two hearts back. Drink with R.", max_stack = 5, icon = .Potion, color = C(235, 80, 90)})
    add({id = "gel", name = "Slime gel", description = "Sticky. The warden pays for it.", max_stack = 10, icon = .Gem, color = C(110, 210, 100)})
    add({id = "key", name = "Cellar key", description = "Opens the iron door.", max_stack = 1, icon = .Key, color = C(240, 210, 110)})
    add({id = "charm", name = "Ember charm", description = "Warm to the touch.", stats = "Charm  +15 max mana", max_stack = 1, icon = .Star, color = C(255, 150, 80), equip = EQUIP_CHARM})
    kit_ok = true
}

kit_stats :: proc() {
    STAT = {
        hp = ve.ability_db_stat(&abl, "hp"), mana = ve.ability_db_stat(&abl, "mana"), stamina = ve.ability_db_stat(&abl, "stamina"),
        attack = ve.ability_db_stat(&abl, "attack"), speed = ve.ability_db_stat(&abl, "speed"),
    }
}

// The bag, the quests and the casters of a new sim.
kit_sim_init :: proc(s: ^Sim) {
    kit_init()
    s.bag = ve.inv_grid_make(BAG_COLS, BAG_ROWS)
    ve.inv_grid_add_equip(&s.bag, EQUIP_WEAPON, "Weapon")
    ve.inv_grid_add_equip(&s.bag, EQUIP_CHARM, "Charm")
    s.bag.slots[WEAPON_SLOT] = {i32(Item.Rusty_Blade), 1}
    ve.inv_grid_add(&s.bag, &items, i32(Item.Draught), 2)
    ve.inv_grid_add(&s.bag, &items, i32(Item.Charm), 1)

    s.quests = ve.quest_log_make()
    q := ve.quest_add(&s.quests, "cellar", "The cellar key", "Slimes got into the keep's cellar and one of them swallowed the key to the iron door. Clear them out, take the key and leave by the stairs.")
    ve.quest_objective(&s.quests, q, "talk", "Talk to the warden", event = "talk:warden")
    ve.quest_objective(&s.quests, q, "slimes", "Clear out the slimes", need = len(s.slimes), event = "kill:slime")
    ve.quest_objective(&s.quests, q, "key", "Take the key", event = "take:key")
    ve.quest_objective(&s.quests, q, "door", "Open the iron door", event = "open:door")
    ve.quest_objective(&s.quests, q, "out", "Take the stairs out", event = "exit:stairs")
    e := ve.quest_add(&s.quests, "arms", "Arms from the warden", "The warden handed over an iron blade and taught you the ember trick. Put both to use; he will buy any slime gel you bring.")
    ve.quest_objective(&s.quests, e, "blade", "Equip the iron blade", event = "equip:iron_blade")
    ve.quest_objective(&s.quests, e, "ember", "Burn a slime with Ember", event = "cast:ember")
    ve.quest_objective(&s.quests, e, "gel", "Collect slime gel", need = 4, event = "loot:gel", optional = true)
    ve.quest_start(&s.quests, "cellar")

    s.hero_c = ve.caster_make(&abl, "hero", HERO_ID)
    for _, i in s.slimes { append(&s.slime_c, ve.caster_make(&abl, "slime", u32(i + 2))) }
    equip_sync(s)
}

kit_sim_destroy :: proc(s: ^Sim) {
    ve.inv_grid_destroy(&s.bag)
    ve.quest_log_destroy(&s.quests)
    delete(s.slime_c)
}

// Equipped items as stat modifiers (rebuilt each step: a swap in the bag
// takes effect on the next step).
equip_sync :: proc(s: ^Sim) {
    c := &s.hero_c
    ve.stat_mods_remove_source(c, EQUIP_SOURCE)
    if s.bag.slots[WEAPON_SLOT].item == i32(Item.Iron_Blade) { ve.stat_mod_add(c, {stat = STAT.attack, op = .Flat, value = 1, source = EQUIP_SOURCE}) }
    if s.bag.slots[CHARM_SLOT].item == i32(Item.Charm) { ve.stat_mod_add(c, {stat = STAT.mana, op = .Flat, value = 15, source = EQUIP_SOURCE}) }
    c.dirty = true
}

hit_push :: proc(s: ^Sim, pos: [2]f32, amount: f32, kind: Hit_Kind, target: int) {
    if s.nhits < len(s.hits) { s.hits[s.nhits] = {pos, amount, kind, target}; s.nhits += 1 }
}

// The nearest live slime (any distance), -1 none.
nearest_slime :: proc(s: ^Sim, from: [2]f32) -> (best: int, d: f32) {
    best, d = -1, 1e9
    for &a, i in s.slimes {
        if a.hp.dead { continue }
        if k := dist(from, ve.topdown_centre(a.body)); k < d { best, d = i, k }
    }
    return
}

// One step of abilities, effects and the drink: before movement and melee.
kit_step :: proc(s: ^Sim, in_: Sim_Input) {
    c := &s.hero_c
    hc := ve.topdown_centre(s.hero.body)
    ve.caster_events_clear(c)
    // the casters' hp mirrors ve.Health
    c.current[STAT.hp] = s.hero.hp.hp
    for &a, i in s.slimes { ve.caster_events_clear(&s.slime_c[i]); s.slime_c[i].current[STAT.hp] = a.hp.hp }
    equip_sync(s)
    if in_.ability > 0 && in_.ability <= 3 {
        slot := in_.ability - 1
        tgt := ve.Ability_Target{kind = .Self}
        targets: [1]^ve.Caster
        if def := c.abilities[slot].def; def >= 0 && abl.abilities[def].target == .Unit {
            if i, _ := nearest_slime(s, hc); i >= 0 {
                tgt = {kind = .Unit, unit = u32(i + 2), point = ve.topdown_centre(s.slimes[i].body), from = hc}
                targets[0] = &s.slime_c[i]
            } else {
                tgt.kind = .Unit // nobody to target: the range check fails
                tgt.point = hc + {1e6, 0}
                tgt.from = hc
            }
        }
        if r, check := ve.ability_use(&abl, c, slot, tgt, targets[:]); r == .Failed {
            s.refused = check
            s.events += {.Ability_Refused}
        } else if r == .Casting {
            s.events += {.Cast_Begin}
        }
    }
    ve.caster_step(&abl, c, STEP)
    for &a, i in s.slimes { if !a.hp.dead { ve.caster_step(&abl, &s.slime_c[i], STEP) } }
    // a finished cast fires at its target if it still stands
    for e in ve.caster_events(c) {
        if e.kind != .Cast_Done { continue }
        i := int(c.casting.target.unit) - 2
        if i >= 0 && i < len(s.slimes) && !s.slimes[i].hp.dead {
            ve.ability_finish_cast(&abl, c, e.slot, {&s.slime_c[i]})
        }
    }
    for e in ve.caster_events(c) {
        #partial switch e.kind {
        case .Ability_Fired:
            if e.slot >= 0 && e.slot < len(s.casts) { s.casts[e.slot] += 1 }
            name := abl.abilities[e.ability].name
            switch name {
            case "mend": s.events += {.Mend}
            case "battle_cry": s.events += {.Battle_Cry}
            case "ember": s.events += {.Ember}
            }
            ve.quest_notify(&s.quests, fmt.tprintf("cast:%s", name))
        case .Effect_Expired:
            s.events += {.Buff_End}
        }
    }
    // the drink
    if in_.drink {
        if ve.inv_grid_count(&s.bag, i32(Item.Draught)) > 0 && s.hero.hp.hp < s.hero.hp.max_hp {
            ve.inv_grid_remove(&s.bag, i32(Item.Draught), 1)
            c.current[STAT.hp] = min(c.current[STAT.hp] + 2, s.hero.hp.max_hp)
            s.events += {.Drink}
        } else {
            s.events += {.Drink_Refused}
        }
    }
    // back into ve.Health: heals and burns
    if d := c.current[STAT.hp] - s.hero.hp.hp; abs(d) > 1e-4 {
        s.hero.hp.hp = clamp(c.current[STAT.hp], 0, s.hero.hp.max_hp)
        hit_push(s, hc + {0, -10}, d, d > 0 ? .Heal : .Burn, -1)
        if s.hero.hp.hp <= 0 { s.hero.hp.dead = true }
    }
    for &a, i in s.slimes {
        if a.hp.dead { continue }
        d := a.hp.hp - s.slime_c[i].current[STAT.hp]
        if d <= 1e-4 { continue }
        a.hp.hp = max(a.hp.hp - d, 0)
        a.hurt_s = min(a.hurt_s, 0.13) // a flash, no stun
        hit_push(s, ve.topdown_centre(a.body) + {0, -8}, -d, .Burn, i)
        s.events += {.Burn}
        if a.hp.hp <= 0 { a.hp.dead = true; slime_down(s, i) }
    }
}

// A slime died (blade or fire): count it, drop gel, the last one the key.
slime_down :: proc(s: ^Sim, i: int) {
    a := &s.slimes[i]
    s.kills += 1
    s.events += {.Slime_Died}
    ve.quest_notify(&s.quests, "kill:slime")
    if ve.inv_grid_add(&s.bag, &items, i32(Item.Gel), 1) == 0 {
        s.events += {.Loot}
        ve.quest_notify(&s.quests, "loot:gel")
    }
    if alive_slimes(s) == 0 && s.key_state == 0 { // the last one drops the key
        s.key_state = 1
        s.key_pos = ve.topdown_centre(a.body)
        s.events += {.Key_Drop}
    }
}

// Quest events from what happened this step.
kit_quests :: proc(s: ^Sim) {
    ev := s.events
    if .Talk in ev {
        ve.quest_notify(&s.quests, "talk:warden")
        if ve.quest_state(&s.quests, "arms") == .Hidden {
            ve.quest_start(&s.quests, "arms")
            ve.inv_grid_add(&s.bag, &items, i32(Item.Iron_Blade), 1)
            s.events += {.Gift}
        }
    }
    if .Key_Taken in ev { ve.inv_grid_add(&s.bag, &items, i32(Item.Key), 1); ve.quest_notify(&s.quests, "take:key") }
    if .Door_Open in ev { ve.inv_grid_remove(&s.bag, i32(Item.Key), 1); ve.quest_notify(&s.quests, "open:door") }
    if .Exit in ev { ve.quest_notify(&s.quests, "exit:stairs") }
    if s.bag.slots[WEAPON_SLOT].item == i32(Item.Iron_Blade) && ve.quest_state(&s.quests, "arms") == .Active {
        ve.quest_progress(&s.quests, "arms", "blade")
    }
    for e in ve.quest_events(&s.quests) {
        #partial switch e.kind {
        case .Objective_Done: s.events += {.Quest_Step}
        case .Completed: s.events += {.Quest_Done}
        }
    }
}

kit_save :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    ve.inv_grid_write(w, &s.bag, &items)
    ve.quest_log_write(w, &s.quests)
    ve.caster_write(w, &abl, &s.hero_c)
    for &c in s.slime_c { ve.caster_write(w, &abl, &c) }
}

kit_load :: proc(s: ^Sim, r: ^ve.Ser_Reader) -> bool {
    if !ve.inv_grid_read(r, &s.bag, &items) { return false }
    if !ve.quest_log_read(r, &s.quests) { return false }
    if !ve.caster_read(r, &abl, &s.hero_c) { return false }
    for &c in s.slime_c { if !ve.caster_read(r, &abl, &c) { return false } }
    return true
}

// The autopilot's use of the kit: equip the iron blade once it has it, mend
// when hurt, a battle cry and embers when slimes are near, a draught when low.
autopilot_kit :: proc(s: ^Sim, in_: ^Sim_Input) {
    if s.bag.slots[WEAPON_SLOT].item != i32(Item.Iron_Blade) {
        for sl, i in s.bag.slots[:WEAPON_SLOT] {
            if sl.item == i32(Item.Iron_Blade) { ve.inv_grid_move(&s.bag, &items, i, WEAPON_SLOT); break }
        }
    }
    c := &s.hero_c
    hc := ve.topdown_centre(s.hero.body)
    self := ve.Ability_Target{kind = .Self}
    h := &s.hero.hp
    i, d := nearest_slime(s, hc)
    switch {
    case h.hp <= 2 && ve.inv_grid_count(&s.bag, i32(Item.Draught)) > 0:
        in_.drink = true
    case h.hp <= h.max_hp - 2 && ve.ability_can_use(&abl, c, 0, self).ok:
        in_.ability = 1
    case i >= 0 && d < 40 && ve.ability_can_use(&abl, c, 1, self).ok:
        in_.ability = 2
    case i >= 0 && d < 90 && s.talked:
        t := ve.Ability_Target{kind = .Unit, unit = u32(i + 2), point = ve.topdown_centre(s.slimes[i].body), from = hc}
        if ve.ability_can_use(&abl, c, 2, t).ok { in_.ability = 3 }
    }
}

// Seconds as a short label: "4", "0.6".
secs :: proc(t: f32) -> string { return t >= 1 ? fmt.tprintf("%.0f", math.ceil(t)) : fmt.tprintf("%.1f", t) }
