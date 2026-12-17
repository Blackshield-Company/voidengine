package voidengine

// ============================================================================
// abilities: stats with modifiers, timed effects (buffs, debuffs, damage and
// healing over time) and abilities with costs, cooldowns, charges and cast
// times, for any genre (an ARPG's skills, a shooter's ammo and grenades, a
// tactics game's spells). Everything is data: Ability_Db holds the stat,
// effect, ability and stat block definitions, loaded from JSON with
// validation (abilities_json.odin, docs/ABILITIES.md). A Caster is one
// actor's live state (stats, resources, effects, ability slots); it is plain
// values, stepped at the game's fixed rate, deterministic and serializable.
//
// Stats. Each stat has a base value (its definition, a stat block, or
// stat_set_base), optional derived terms (base + scale * the final value of
// an earlier stat), modifiers and a clamp range. The final value is, in this
// order:
//   1. b = base + derived terms + the sum of Flat modifiers
//   2. b *= 1 + the sum of Percent_Add modifiers (0.5 = +50 %)
//   3. b *= each Multiply modifier in turn
//   4. an Override modifier replaces the result (the last one added wins)
//   5. clamp to the stat's min .. max
// Modifiers come from the caster's own list (equipment, auras: stat_mod_add
// with a source id) and from its active effects (multiplied by their stack
// count), in that order. A resource stat (hp, mana, stamina, ammo) also has
// a current value in 0 .. its final value, optionally regenerating by the
// final value of another stat per second. Changes mark the caster dirty;
// values recompute on the next read or step, so reads are always current.
//
// Effects. Duration (0 instant, < 0 until dispelled), an instant change of a
// resource on apply, a tick (every N seconds change a resource: damage or
// healing over time), stat modifiers, tags (dispel by tag) and a stacking
// rule: Refresh (one instance, a new apply restarts its time), Stack (one
// instance, a new apply adds a stack up to max_stacks and restarts its time;
// ticks and modifiers scale with the stacks) or Independent (every apply is
// its own instance). Each instance keeps its source (the caster that applied
// it).
//
// Abilities. Costs (any resource stats), a cooldown, an optional global
// cooldown, charges (each recharging in the cooldown), a cast time, a
// targeting kind (Self, Unit, Point, Area: range and radius are data; the
// game picks the targets in range or in the area) and the effects applied to
// the targets and to the caster. ability_can_use says why not (cooldown,
// cost, range, casting, ...). Costs are paid when the ability fires: at once
// without a cast time, else when the cast completes.
//
//   db, errs := ve.ability_db_load_file("data/abilities.json")
//   hero := ve.caster_make(&db, "hero", id = 1)
//   if ok, why := ve.ability_can_use(&db, &hero, 0, target); ok {
//       ve.ability_use(&db, &hero, 0, target, targets[:])  // effects land, costs paid, cooldown starts
//   }
//   ve.caster_step(&db, &hero, STEP)   // cooldowns, regen, ticks, expiry -> hero.events
// ============================================================================

import "core:strings"

ABL_MAX_STATS :: 32
ABL_MAX_DERIVED :: 2   // derived terms per stat
ABL_MAX_EFFECT_MODS :: 4
ABL_MAX_COSTS :: 3
ABL_MAX_ABILITY_EFFECTS :: 4
ABL_MAX_TAGS :: 32
CASTER_MAX_EFFECTS :: 16
CASTER_MAX_ABILITIES :: 8
CASTER_MAX_MODS :: 16
CASTER_MAX_EVENTS :: 32

Stat_Mod_Op :: enum u8 {
    Flat,        // + value
    Percent_Add, // summed, then * (1 + sum)
    Multiply,    // * value, each in turn
    Override,    // the value, replacing the result (last one wins)
}

Stat_Mod :: struct {
    stat:   int,
    op:     Stat_Mod_Op,
    value:  f32,
    source: u32, // who added it (equipment slot, aura id, effect instance); 0 = none
}

Stat_Derived :: struct {
    from:  int, // an earlier stat
    scale: f32,
}

Stat_Def :: struct {
    name:     string,
    base:     f32,
    min, max: f32,
    resource: bool, // has a current value in 0 .. the final value
    regen:    int,  // resource: the stat whose final value is regen per second (-1 none)
    start_full: bool, // resource: starts at its maximum (else at `start`)
    start:    f32,
    derived:  [ABL_MAX_DERIVED]Stat_Derived,
    nderived: int,
}

Effect_Stacking :: enum u8 { Refresh, Stack, Independent }

Effect_Def :: struct {
    name:         string,
    title:        string, // shown to the player (default: name)
    description:  string,
    icon:         string, // a Ui_Icon name (ui_icon_from_name) or the game's own
    color:        Ui_Color,
    tags:         bit_set[0 ..< ABL_MAX_TAGS; u32],
    duration:     f32,    // seconds; 0 instant (only the on-apply change), < 0 until dispelled
    apply_stat:   int,    // resource changed once on apply (-1 none)
    apply_amount: f32,
    tick_every:   f32,    // seconds between ticks (0 none)
    tick_stat:    int,
    tick_amount:  f32,    // per tick and stack (negative: damage)
    mods:         [ABL_MAX_EFFECT_MODS]Stat_Mod,
    nmods:        int,
    stacking:     Effect_Stacking,
    max_stacks:   int,
}

Ability_Target_Kind :: enum u8 { Self, Unit, Point, Area }

Ability_Cost :: struct {
    stat:   int,
    amount: f32,
}

Ability_Def :: struct {
    name:         string,
    title:        string,
    description:  string,
    icon:         string,
    costs:        [ABL_MAX_COSTS]Ability_Cost,
    ncosts:       int,
    cooldown:     f32,
    gcd:          bool, // starts and waits for the global cooldown
    charges:      int,  // 1 = plain cooldown; more: each charge recharges in `cooldown`
    cast_time:    f32,
    target:       Ability_Target_Kind,
    range:        f32,  // Unit / Point / Area: max distance from the caster (0 any)
    radius:       f32,  // Area: radius of the area (the game gathers the targets)
    effects:      [ABL_MAX_ABILITY_EFFECTS]int, // applied to the targets
    neffects:     int,
    self_effects: [ABL_MAX_ABILITY_EFFECTS]int, // applied to the caster
    nself:        int,
}

// A named set of base values (and starting resources) for a kind of actor,
// plus the abilities it has.
Stat_Block_Def :: struct {
    name:      string,
    base:      [ABL_MAX_STATS]f32,
    has_base:  [ABL_MAX_STATS]bool,
    abilities: [CASTER_MAX_ABILITIES]int,
    nabilities: int,
}

Ability_Db :: struct {
    stats:     [dynamic]Stat_Def,
    effects:   [dynamic]Effect_Def,
    abilities: [dynamic]Ability_Def,
    blocks:    [dynamic]Stat_Block_Def,
    tags:      [dynamic]string,
    global_cooldown: f32,
    strings:   [dynamic]string, // owned copies (freed by ability_db_destroy)
}

ability_db_destroy :: proc(db: ^Ability_Db) {
    for s in db.strings { delete(s) }
    delete(db.strings)
    delete(db.stats); delete(db.effects); delete(db.abilities); delete(db.blocks); delete(db.tags)
    db^ = {}
}

ability_db_stat :: proc(db: ^Ability_Db, name: string) -> int {
    for s, i in db.stats { if s.name == name { return i } }
    return -1
}
ability_db_effect :: proc(db: ^Ability_Db, name: string) -> int {
    for e, i in db.effects { if e.name == name { return i } }
    return -1
}
ability_db_ability :: proc(db: ^Ability_Db, name: string) -> int {
    for a, i in db.abilities { if a.name == name { return i } }
    return -1
}
ability_db_block :: proc(db: ^Ability_Db, name: string) -> int {
    for b, i in db.blocks { if b.name == name { return i } }
    return -1
}
ability_db_tag :: proc(db: ^Ability_Db, name: string) -> int {
    for t, i in db.tags { if t == name { return i } }
    return -1
}

// ---------------------------------------------------------------------------
// Casters
// ---------------------------------------------------------------------------

Effect_Instance :: struct {
    def:       int,
    id:        u32, // unique per caster (modifier source of this instance)
    source:    u32, // the caster that applied it (caster id)
    remaining: f32, // seconds; < 0 until dispelled
    duration:  f32, // at the last (re)apply: the HUD's sweep
    tick_t:    f32, // seconds to the next tick
    stacks:    int,
}

Ability_Slot :: struct {
    def:      int, // -1 empty
    cooldown: f32, // seconds until the next charge (or until usable)
    charges:  int,
}

Caster_Cast :: struct {
    active:  bool,
    slot:    int,
    left:    f32,
    total:   f32,
    target:  Ability_Target,
}

Caster_Event_Kind :: enum u8 {
    Ability_Fired,   // slot, ability; costs were paid
    Cast_Started,
    Cast_Done,       // the game resolves targets and calls ability_finish_cast
    Effect_Applied,  // effect, source, stacks
    Effect_Expired,
    Effect_Dispelled,
    Effect_Tick,     // stat, amount (the change actually made)
    Resource_Empty,  // stat reached 0
}

Caster_Event :: struct {
    kind:    Caster_Event_Kind,
    slot:    int,
    ability: int,
    effect:  int,
    stat:    int,
    amount:  f32,
    source:  u32,
    stacks:  int,
}

Caster :: struct {
    id:        u32, // the game's id of this actor (effect sources)
    block:     int, // Stat_Block_Def it was made from (-1 none)
    base:      [ABL_MAX_STATS]f32,
    value:     [ABL_MAX_STATS]f32, // final values (current after caster_recalc)
    current:   [ABL_MAX_STATS]f32, // resources
    mods:      [CASTER_MAX_MODS]Stat_Mod,
    nmods:     int,
    effects:   [CASTER_MAX_EFFECTS]Effect_Instance,
    neffects:  int,
    next_effect_id: u32,
    abilities: [CASTER_MAX_ABILITIES]Ability_Slot,
    gcd:       f32,
    casting:   Caster_Cast,
    dirty:     bool,
    events:    [CASTER_MAX_EVENTS]Caster_Event, // since the last caster_events_clear
    nevents:   int,
    dropped_events: int,
}

// A caster with a block's base values and abilities ("" or unknown: the
// stat definitions' bases, no abilities). Resources start full unless their
// definition says otherwise.
caster_make :: proc(db: ^Ability_Db, block: string, id: u32 = 0) -> (c: Caster) {
    c.id = id
    c.block = ability_db_block(db, block)
    c.next_effect_id = 1
    for i in 0 ..< CASTER_MAX_ABILITIES { c.abilities[i].def = -1 }
    for s, i in db.stats { c.base[i] = s.base }
    if c.block >= 0 {
        b := &db.blocks[c.block]
        for i in 0 ..< len(db.stats) { if b.has_base[i] { c.base[i] = b.base[i] } }
        for k in 0 ..< b.nabilities { caster_set_ability(db, &c, k, b.abilities[k]) }
    }
    c.dirty = true
    caster_recalc(db, &c)
    for s, i in db.stats {
        if !s.resource { continue }
        c.current[i] = s.start_full ? c.value[i] : min(s.start, c.value[i])
    }
    return
}

// Puts ability `def` (-1 clears) in a slot, ready with full charges.
caster_set_ability :: proc(db: ^Ability_Db, c: ^Caster, slot, def: int) -> bool {
    if slot < 0 || slot >= CASTER_MAX_ABILITIES { return false }
    if def < 0 || def >= len(db.abilities) { c.abilities[slot] = {def = -1}; return def < 0 }
    c.abilities[slot] = {def = def, charges = max(db.abilities[def].charges, 1)}
    return true
}

@(private = "file")
caster_event :: proc "contextless" (c: ^Caster, e: Caster_Event) {
    if c.nevents >= CASTER_MAX_EVENTS { c.dropped_events += 1; return }
    c.events[c.nevents] = e
    c.nevents += 1
}

caster_events :: proc "contextless" (c: ^Caster) -> []Caster_Event { return c.events[:c.nevents] }
caster_events_clear :: proc "contextless" (c: ^Caster) { c.nevents = 0 }

// Recomputes final values if anything changed (the order is in the header)
// and clamps resources to their new maxima.
caster_recalc :: proc(db: ^Ability_Db, c: ^Caster) {
    if !c.dirty { return }
    c.dirty = false
    n := min(len(db.stats), ABL_MAX_STATS)
    flat, pct, mul: [ABL_MAX_STATS]f32
    over: [ABL_MAX_STATS]f32
    has_over: [ABL_MAX_STATS]bool
    for i in 0 ..< n { mul[i] = 1 }
    apply :: proc "contextless" (m: Stat_Mod, k: f32, flat, pct, mul, over: ^[ABL_MAX_STATS]f32, has_over: ^[ABL_MAX_STATS]bool, n: int) {
        if m.stat < 0 || m.stat >= n { return }
        switch m.op {
        case .Flat: flat[m.stat] += m.value * k
        case .Percent_Add: pct[m.stat] += m.value * k
        case .Multiply:
            v: f32 = 1
            for _ in 0 ..< int(k) { v *= m.value } // stacks multiply again
            mul[m.stat] *= v
        case .Override: over[m.stat] = m.value; has_over[m.stat] = true
        }
    }
    for m in c.mods[:c.nmods] { apply(m, 1, &flat, &pct, &mul, &over, &has_over, n) }
    for e in c.effects[:c.neffects] {
        d := &db.effects[e.def]
        for m in d.mods[:d.nmods] { apply(m, f32(max(e.stacks, 1)), &flat, &pct, &mul, &over, &has_over, n) }
    }
    for i in 0 ..< n {
        s := &db.stats[i]
        b := c.base[i]
        for k in 0 ..< s.nderived { b += s.derived[k].scale * c.value[s.derived[k].from] } // earlier stats: final already
        b += flat[i]
        b *= 1 + pct[i]
        b *= mul[i]
        if has_over[i] { b = over[i] }
        c.value[i] = clamp(b, s.min, s.max)
        if s.resource { c.current[i] = clamp(c.current[i], 0, c.value[i]) }
    }
}

// The final value of a stat (recomputed first when something changed).
stat_get :: proc(db: ^Ability_Db, c: ^Caster, stat: int) -> f32 {
    if stat < 0 || stat >= len(db.stats) { return 0 }
    caster_recalc(db, c)
    return c.value[stat]
}

stat_get_name :: proc(db: ^Ability_Db, c: ^Caster, name: string) -> f32 { return stat_get(db, c, ability_db_stat(db, name)) }

stat_set_base :: proc "contextless" (c: ^Caster, stat: int, v: f32) {
    if stat < 0 || stat >= ABL_MAX_STATS { return }
    c.base[stat] = v
    c.dirty = true
}

// Adds a modifier from a source (equipment, an aura); false when full.
stat_mod_add :: proc "contextless" (c: ^Caster, m: Stat_Mod) -> bool {
    if c.nmods >= CASTER_MAX_MODS { return false }
    c.mods[c.nmods] = m
    c.nmods += 1
    c.dirty = true
    return true
}

// Removes every modifier of a source; returns how many.
stat_mods_remove_source :: proc "contextless" (c: ^Caster, source: u32) -> int {
    w, n := 0, 0
    for i in 0 ..< c.nmods {
        if c.mods[i].source == source { n += 1; continue }
        c.mods[w] = c.mods[i]
        w += 1
    }
    c.nmods = w
    if n > 0 { c.dirty = true }
    return n
}

// The current value of a resource stat.
resource_get :: proc(db: ^Ability_Db, c: ^Caster, stat: int) -> f32 {
    if stat < 0 || stat >= len(db.stats) { return 0 }
    caster_recalc(db, c)
    return c.current[stat]
}

// current / max of a resource (0 when its max is 0).
resource_fraction :: proc(db: ^Ability_Db, c: ^Caster, stat: int) -> f32 {
    mx := stat_get(db, c, stat)
    return mx > 0 ? c.current[stat] / mx : 0
}

// Changes a resource by amount, clamped to 0 .. max; returns the change made.
resource_add :: proc(db: ^Ability_Db, c: ^Caster, stat: int, amount: f32) -> f32 {
    if stat < 0 || stat >= len(db.stats) || !db.stats[stat].resource { return 0 }
    caster_recalc(db, c)
    old := c.current[stat]
    c.current[stat] = clamp(old + amount, 0, c.value[stat])
    d := c.current[stat] - old
    if old > 0 && c.current[stat] <= 0 { caster_event(c, {kind = .Resource_Empty, stat = stat}) }
    return d
}

// ---------------------------------------------------------------------------
// Effects
// ---------------------------------------------------------------------------

// Applies an effect from a source caster id; returns the instance index
// (-1: instant, unknown or no room). Stacking per the definition.
effect_apply :: proc(db: ^Ability_Db, c: ^Caster, def: int, source: u32 = 0) -> int {
    if def < 0 || def >= len(db.effects) { return -1 }
    d := &db.effects[def]
    if d.apply_stat >= 0 && d.apply_amount != 0 { resource_add(db, c, d.apply_stat, d.apply_amount) }
    if d.duration == 0 {
        caster_event(c, {kind = .Effect_Applied, effect = def, source = source, stacks = 1})
        return -1
    }
    if d.stacking != .Independent {
        for &e, i in c.effects[:c.neffects] {
            if e.def != def { continue }
            if d.stacking == .Stack { e.stacks = min(e.stacks + 1, max(d.max_stacks, 1)) }
            e.remaining, e.duration, e.source = d.duration, d.duration, source
            c.dirty = true
            caster_event(c, {kind = .Effect_Applied, effect = def, source = source, stacks = e.stacks})
            return i
        }
    }
    if c.neffects >= CASTER_MAX_EFFECTS { return -1 }
    i := c.neffects
    c.effects[i] = {def = def, id = c.next_effect_id, source = source, remaining = d.duration, duration = d.duration, tick_t = d.tick_every, stacks = 1}
    c.next_effect_id += 1
    c.neffects += 1
    c.dirty = true
    caster_event(c, {kind = .Effect_Applied, effect = def, source = source, stacks = 1})
    return i
}

@(private = "file")
effect_remove_at :: proc "contextless" (c: ^Caster, i: int) {
    for k in i ..< c.neffects - 1 { c.effects[k] = c.effects[k + 1] } // keep order: deterministic modifiers
    c.neffects -= 1
    c.dirty = true
}

// Removes effects that have any of the tag (by name); max 0 = all. Returns
// how many instances went.
effect_dispel_tag :: proc(db: ^Ability_Db, c: ^Caster, tag: string, max_count := 0) -> int {
    t := ability_db_tag(db, tag)
    if t < 0 { return 0 }
    n := 0
    for i := 0; i < c.neffects; {
        e := c.effects[i]
        if t in db.effects[e.def].tags && (max_count <= 0 || n < max_count) {
            effect_remove_at(c, i)
            caster_event(c, {kind = .Effect_Dispelled, effect = e.def, source = e.source, stacks = e.stacks})
            n += 1
            continue
        }
        i += 1
    }
    return n
}

// Removes every effect a source applied (e.g. its caster died).
effect_remove_source :: proc(c: ^Caster, source: u32) -> int {
    n := 0
    for i := 0; i < c.neffects; {
        if c.effects[i].source == source { effect_remove_at(c, i); n += 1; continue }
        i += 1
    }
    return n
}

// Stacks of an effect on the caster (0: not on it; Independent: instances).
effect_stacks :: proc(c: ^Caster, def: int) -> int {
    n := 0
    for e in c.effects[:c.neffects] { if e.def == def { n += max(e.stacks, 1) } }
    return n
}

effect_has_tag :: proc(db: ^Ability_Db, c: ^Caster, tag: string) -> bool {
    t := ability_db_tag(db, tag)
    if t < 0 { return false }
    for e in c.effects[:c.neffects] { if t in db.effects[e.def].tags { return true } }
    return false
}

// ---------------------------------------------------------------------------
// Abilities
// ---------------------------------------------------------------------------

Ability_Target :: struct {
    kind:   Ability_Target_Kind,
    unit:   u32,     // Unit: the target caster's id
    point:  [2]f32,  // Point / Area centre, or the Unit's position (range check)
    from:   [2]f32,  // the caster's position (range check)
}

Ability_Fail :: enum u8 {
    None,
    Empty_Slot,
    Casting,
    Global_Cooldown,
    Cooldown,
    No_Charges,
    Cost,         // not enough of a resource (Ability_Check.stat)
    Wrong_Target, // the target kind does not fit the ability
    Out_Of_Range,
}

Ability_Check :: struct {
    ok:     bool,
    reason: Ability_Fail,
    stat:   int, // Cost: the resource short
    wait:   f32, // Cooldown / Global_Cooldown / No_Charges: seconds left
}

// Can the ability in `slot` be used on target now? Says why not.
ability_can_use :: proc(db: ^Ability_Db, c: ^Caster, slot: int, target: Ability_Target) -> (check: Ability_Check) {
    check.stat = -1
    if slot < 0 || slot >= CASTER_MAX_ABILITIES || c.abilities[slot].def < 0 { check.reason = .Empty_Slot; return }
    s := &c.abilities[slot]
    d := &db.abilities[s.def]
    if c.casting.active { check.reason = .Casting; check.wait = c.casting.left; return }
    if d.gcd && c.gcd > 0 { check.reason = .Global_Cooldown; check.wait = c.gcd; return }
    if s.charges <= 0 {
        check.reason = max(d.charges, 1) > 1 ? .No_Charges : .Cooldown
        check.wait = s.cooldown
        return
    }
    caster_recalc(db, c)
    for k in 0 ..< d.ncosts {
        cost := d.costs[k]
        if c.current[cost.stat] < cost.amount { check.reason = .Cost; check.stat = cost.stat; return }
    }
    switch d.target {
    case .Self:
    case .Unit: if target.kind != .Unit { check.reason = .Wrong_Target; return }
    case .Point, .Area: if target.kind != .Point && target.kind != .Area && target.kind != .Unit { check.reason = .Wrong_Target; return }
    }
    if d.target != .Self && d.range > 0 {
        dv := target.point - target.from
        if dv.x * dv.x + dv.y * dv.y > d.range * d.range { check.reason = .Out_Of_Range; return }
    }
    check.ok = true
    return
}

ability_fail_text :: proc(db: ^Ability_Db, check: Ability_Check) -> string {
    switch check.reason {
    case .None: return ""
    case .Empty_Slot: return "No ability"
    case .Casting: return "Already casting"
    case .Global_Cooldown, .Cooldown: return "Not ready"
    case .No_Charges: return "No charges"
    case .Cost:
        if check.stat >= 0 && check.stat < len(db.stats) { return strings.concatenate({"Not enough ", db.stats[check.stat].name}, context.temp_allocator) }
        return "Not enough"
    case .Wrong_Target: return "Needs a target"
    case .Out_Of_Range: return "Out of range"
    }
    return ""
}

Ability_Use :: enum u8 { Failed, Fired, Casting }

// Uses the ability in `slot`: with no cast time it fires at once (costs
// paid, a charge used, the cooldown and global cooldown start, effects
// applied to `targets` and the self effects to the caster); with a cast time
// the cast starts and ability_finish_cast fires it when caster_step reports
// Cast_Done. targets are the casters the game chose (Self: ignored, the
// caster itself).
ability_use :: proc(db: ^Ability_Db, c: ^Caster, slot: int, target: Ability_Target, targets: []^Caster = nil) -> (Ability_Use, Ability_Check) {
    check := ability_can_use(db, c, slot, target)
    if !check.ok { return .Failed, check }
    d := &db.abilities[c.abilities[slot].def]
    if d.cast_time > 0 {
        c.casting = {active = true, slot = slot, left = d.cast_time, total = d.cast_time, target = target}
        if d.gcd { c.gcd = max(c.gcd, db.global_cooldown) }
        caster_event(c, {kind = .Cast_Started, slot = slot, ability = c.abilities[slot].def})
        return .Casting, check
    }
    ability_fire(db, c, slot, targets)
    return .Fired, check
}

// Fires a completed cast (after caster_step reported Cast_Done): costs are
// checked again and paid. False when the caster can no longer pay.
ability_finish_cast :: proc(db: ^Ability_Db, c: ^Caster, slot: int, targets: []^Caster = nil) -> bool {
    if slot < 0 || slot >= CASTER_MAX_ABILITIES || c.abilities[slot].def < 0 { return false }
    d := &db.abilities[c.abilities[slot].def]
    caster_recalc(db, c)
    for k in 0 ..< d.ncosts { if c.current[d.costs[k].stat] < d.costs[k].amount { return false } }
    if c.abilities[slot].charges <= 0 { return false }
    ability_fire(db, c, slot, targets)
    return true
}

// Stops a cast in progress (no cost, no cooldown).
ability_interrupt :: proc "contextless" (c: ^Caster) { c.casting = {} }

@(private = "file")
ability_fire :: proc(db: ^Ability_Db, c: ^Caster, slot: int, targets: []^Caster) {
    s := &c.abilities[slot]
    d := &db.abilities[s.def]
    for k in 0 ..< d.ncosts { resource_add(db, c, d.costs[k].stat, -d.costs[k].amount) }
    if s.charges == max(d.charges, 1) { s.cooldown = d.cooldown } // the recharge starts with the first charge used
    s.charges -= 1
    if d.gcd { c.gcd = max(c.gcd, db.global_cooldown) }
    if d.target == .Self {
        for k in 0 ..< d.neffects { effect_apply(db, c, d.effects[k], c.id) }
    } else {
        for t in targets { if t != nil { for k in 0 ..< d.neffects { effect_apply(db, t, d.effects[k], c.id) } } }
    }
    for k in 0 ..< d.nself { effect_apply(db, c, d.self_effects[k], c.id) }
    caster_event(c, {kind = .Ability_Fired, slot = slot, ability = s.def})
}

// Fraction of the cooldown left (0 ready .. 1 just used) of a slot, for a
// HUD sweep; with charges left it is the recharge of the next one.
ability_cooldown_fraction :: proc(db: ^Ability_Db, c: ^Caster, slot: int) -> f32 {
    if slot < 0 || slot >= CASTER_MAX_ABILITIES || c.abilities[slot].def < 0 { return 0 }
    d := &db.abilities[c.abilities[slot].def]
    if d.cooldown <= 0 { return 0 }
    return clamp(c.abilities[slot].cooldown / d.cooldown, 0, 1)
}

// One fixed step: cooldowns and charges, the global cooldown, the cast,
// resource regeneration, effect ticks and expiry. Events go to c.events
// (clear them when handled, caster_events_clear).
caster_step :: proc(db: ^Ability_Db, c: ^Caster, dt: f32) {
    caster_recalc(db, c)
    c.gcd = max(c.gcd - dt, 0)
    for &s in c.abilities {
        if s.def < 0 { continue }
        d := &db.abilities[s.def]
        mx := max(d.charges, 1)
        if s.charges >= mx { s.cooldown = 0; continue }
        s.cooldown -= dt
        for s.cooldown <= 1e-6 && s.charges < mx {
            s.charges += 1
            if s.charges < mx { s.cooldown += d.cooldown } else { s.cooldown = 0 }
            if d.cooldown <= 0 { s.charges = mx; s.cooldown = 0 }
        }
    }
    if c.casting.active {
        c.casting.left -= dt
        if c.casting.left <= 1e-6 { // f32 steps: 15 * (1 / 60) leaves a crumb above 0.25
            slot := c.casting.slot
            c.casting.active = false
            caster_event(c, {kind = .Cast_Done, slot = slot, ability = c.abilities[slot].def})
        }
    }
    for s, i in db.stats {
        if !s.resource || s.regen < 0 { continue }
        r := c.value[s.regen]
        if r != 0 { c.current[i] = clamp(c.current[i] + r * dt, 0, c.value[i]) }
    }
    for i := 0; i < c.neffects; {
        e := &c.effects[i]
        d := &db.effects[e.def]
        if d.tick_every > 0 && d.tick_stat >= 0 {
            e.tick_t -= dt
            for e.tick_t <= 1e-6 {
                e.tick_t += d.tick_every
                got := resource_add(db, c, d.tick_stat, d.tick_amount * f32(max(e.stacks, 1)))
                caster_event(c, {kind = .Effect_Tick, effect = e.def, stat = d.tick_stat, amount = got, source = e.source, stacks = e.stacks})
            }
        }
        if e.remaining >= 0 {
            e.remaining -= dt
            if e.remaining <= 1e-6 {
                caster_event(c, {kind = .Effect_Expired, effect = e.def, source = e.source, stacks = e.stacks})
                effect_remove_at(c, i)
                continue
            }
        }
        i += 1
    }
    caster_recalc(db, c)
}

// ---------------------------------------------------------------------------
// Save / load: definitions are written by name, so a save survives a data
// file whose order changed (unknown names are skipped on load).
// ---------------------------------------------------------------------------

caster_write :: proc(w: ^Ser_Writer, db: ^Ability_Db, c: ^Caster) {
    ser_write_u32(w, c.id)
    ser_write_u8(w, u8(len(db.stats)))
    for s, i in db.stats {
        ser_write_string(w, s.name)
        ser_write_f32(w, c.base[i])
        ser_write_f32(w, c.current[i])
    }
    ser_write_u8(w, u8(c.nmods))
    for m in c.mods[:c.nmods] {
        ser_write_string(w, db.stats[m.stat].name)
        ser_write_u8(w, u8(m.op)); ser_write_f32(w, m.value); ser_write_u32(w, m.source)
    }
    ser_write_u32(w, c.next_effect_id)
    ser_write_u8(w, u8(c.neffects))
    for e in c.effects[:c.neffects] {
        ser_write_string(w, db.effects[e.def].name)
        ser_write_u32(w, e.id); ser_write_u32(w, e.source)
        ser_write_f32(w, e.remaining); ser_write_f32(w, e.duration); ser_write_f32(w, e.tick_t)
        ser_write_u8(w, u8(e.stacks))
    }
    for s in c.abilities {
        ser_write_string(w, s.def >= 0 ? db.abilities[s.def].name : "")
        ser_write_f32(w, s.cooldown); ser_write_u8(w, u8(s.charges))
    }
    ser_write_f32(w, c.gcd)
    ser_write_bool(w, c.casting.active)
    ser_write_u8(w, u8(c.casting.slot)); ser_write_f32(w, c.casting.left); ser_write_f32(w, c.casting.total)
    ser_write_u8(w, u8(c.casting.target.kind)); ser_write_u32(w, c.casting.target.unit)
    ser_write_f32(w, c.casting.target.point.x); ser_write_f32(w, c.casting.target.point.y)
    ser_write_f32(w, c.casting.target.from.x); ser_write_f32(w, c.casting.target.from.y)
}

// Reads over a caster made for the same db (caster_make); false on damage.
caster_read :: proc(r: ^Ser_Reader, db: ^Ability_Db, current: ^Caster) -> bool {
    c := current^
    c.id = ser_read_u32(r)
    ns := int(ser_read_u8(r))
    for _ in 0 ..< ns {
        name := ser_read_string(r)
        b := ser_read_f32(r)
        cur := ser_read_f32(r)
        if i := ability_db_stat(db, name); i >= 0 { c.base[i] = b; c.current[i] = cur }
    }
    c.nmods = 0
    nm := int(ser_read_u8(r))
    for _ in 0 ..< nm {
        name := ser_read_string(r)
        op := ser_read_u8(r)
        v := ser_read_f32(r)
        src := ser_read_u32(r)
        if i := ability_db_stat(db, name); i >= 0 && op < u8(len(Stat_Mod_Op)) { stat_mod_add(&c, {stat = i, op = Stat_Mod_Op(op), value = v, source = src}) }
    }
    c.next_effect_id = ser_read_u32(r)
    c.neffects = 0
    ne := int(ser_read_u8(r))
    for _ in 0 ..< ne {
        name := ser_read_string(r)
        e: Effect_Instance
        e.id = ser_read_u32(r)
        e.source = ser_read_u32(r)
        e.remaining = ser_read_f32(r)
        e.duration = ser_read_f32(r)
        e.tick_t = ser_read_f32(r)
        e.stacks = int(ser_read_u8(r))
        e.def = ability_db_effect(db, name)
        if e.def >= 0 && c.neffects < CASTER_MAX_EFFECTS { c.effects[c.neffects] = e; c.neffects += 1 }
    }
    for &s in c.abilities {
        name := ser_read_string(r)
        s.def = len(name) > 0 ? ability_db_ability(db, name) : -1
        s.cooldown = ser_read_f32(r)
        s.charges = int(ser_read_u8(r))
    }
    c.gcd = ser_read_f32(r)
    c.casting.active = ser_read_bool(r)
    c.casting.slot = int(ser_read_u8(r))
    c.casting.left = ser_read_f32(r)
    c.casting.total = ser_read_f32(r)
    k := ser_read_u8(r)
    c.casting.target.kind = k < u8(len(Ability_Target_Kind)) ? Ability_Target_Kind(k) : .Self
    c.casting.target.unit = ser_read_u32(r)
    c.casting.target.point.x = ser_read_f32(r)
    c.casting.target.point.y = ser_read_f32(r)
    c.casting.target.from.x = ser_read_f32(r)
    c.casting.target.from.y = ser_read_f32(r)
    if c.casting.slot < 0 || c.casting.slot >= CASTER_MAX_ABILITIES || c.abilities[c.casting.slot].def < 0 { c.casting = {} }
    c.dirty = true
    c.nevents = 0
    if r.err { return false }
    caster_recalc(db, &c)
    current^ = c
    return true
}

// A hash of the caster's state (determinism checks).
caster_hash :: proc(db: ^Ability_Db, c: ^Caster) -> u64 {
    w: Ser_Writer
    defer ser_writer_destroy(&w)
    caster_write(&w, db, c)
    return ser_hash(w.buf[:])
}
