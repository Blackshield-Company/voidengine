# Abilities: stats, effects and abilities (ABL)

`src/core/abilities.odin` and `src/core/abilities_json.odin`. Genre Phase 1. Engine-generic: nothing in it
knows about a genre, a renderer or a game's actors. A game keeps one `Ability_Db` (definitions, read from JSON)
and one `Caster` per actor (plain values: copy, save and hash them). Everything is a fixed step and
deterministic; there are no allocations after the db is loaded.

## Model

**Stats.** Each stat has a base, optional derived terms (`base + scale * other_stat`, from stats defined earlier),
a min / max clamp and, for a **resource** (hp, mana, stamina), a current value with an optional regeneration
stat. `caster_recalc` (run by `caster_step` and whenever a modifier changes) computes each value in this order:

1. base, plus the derived terms
2. plus every **Flat** modifier
3. times `1 + sum(Percent_Add)`
4. times each **Multiply** modifier (stacks multiply again)
5. **Override**: the last one wins
6. clamp to min..max; a resource's current value is clamped to its new maximum

Modifiers carry a `source` (an effect instance, an item, a game id), so `stat_mods_remove_source` takes off
everything one source added.

**Effects.** Duration (0: instant, only the on-apply change; < 0: until dispelled), an on-apply change to a
resource, ticks (every N seconds, a resource change times the stacks), up to four modifiers while active, tags
(`effect_dispel_tag`), the applying caster (`source`, `effect_remove_source`), and a stacking rule:
**refresh** (one instance, the duration restarts), **stack** (one instance, stacks up to `max_stacks`, ticks scale)
or **independent** (each application is its own instance).

**Abilities.** Up to three resource costs, a cooldown, the global cooldown (`gcd`, on by default; length
`global_cooldown` in the file), charges (each recharges in `cooldown`, one at a time), a cast time, a target kind
(Self, Unit, Point, Area with `range` and `radius`), effects on the targets and effects on the caster.
`ability_can_use` answers with a reason (`Ability_Fail`: Empty_Slot, Casting, Global_Cooldown, Cooldown,
No_Charges, Cost with the stat short, Wrong_Target, Out_Of_Range) and the seconds to wait;
`ability_fail_text` turns it into a line for the HUD.

## Using it

```odin
db, errs := ve.ability_db_parse(#load("data/abilities.json", string)) // or ability_db_load_file(path)
for e in errs { fmt.eprintln(e) }               // every error names its place: abilities[2].costs[0].stat: ...
hero := ve.caster_make(&db, "hero", 1)          // a block's bases and abilities; the id is the effect source

hp := ve.ability_db_stat(&db, "hp")
check := ve.ability_can_use(&db, &hero, 2, target)
res, _ := ve.ability_use(&db, &hero, 2, target, targets[:]) // .Fired, .Casting or .Failed
ve.caster_step(&db, &hero, 1.0 / 60)            // cooldowns, cast, regen, ticks, expiry
for e in ve.caster_events(&hero) {
    if e.kind == .Cast_Done { ve.ability_finish_cast(&db, &hero, e.slot, targets[:]) } // the game re-picks targets
}
ve.caster_events_clear(&hero)

ve.stat_mod_add(&hero, {stat = attack, op = .Flat, value = 1, source = ITEM_SOURCE}) // equipment
ve.caster_write(&w, &db, &hero)                 // by name: survives reordered data
```

Events (`Caster_Event`): Ability_Fired, Cast_Started, Cast_Done, Effect_Applied, Effect_Expired,
Effect_Dispelled, Effect_Tick (the change actually made), Resource_Empty. The game resolves targets (who is in
range, who is in the area) and hands the casters to `ability_use` / `ability_finish_cast`; the system checks
range from `Ability_Target.from` / `point`.

`caster_hash` and `ability_db_digest` give bytes for determinism checks; `caster_write` / `caster_read` save a
caster by stat, effect and ability **names**, so a save survives a data file whose order changed (unknown names
are skipped).

## The JSON format

Strict JSON (JSON5 comments are accepted). Unknown fields are errors, so a typo never silently does nothing.
Stat names are lowercase identifiers. Up to 32 errors are reported at once, each with its place; any error
leaves the db empty.

| Key | Fields |
|---|---|
| top level | `format` ("abilities"), `version` (1), `global_cooldown` (seconds), `tags` (optional list; tags used by effects are added), `stats`, `effects`, `abilities`, `blocks` |
| `stats[]` | `name`, `base`, `min`, `max`, `resource` (bool), `start` (a resource's starting value; default full), `regen` (name of the stat that regenerates it per second), `derived` (`[{from, scale}]`, earlier stats only, at most 2) |
| `effects[]` | `name`, `title`, `description`, `icon` (a Ui_Icon name: heart, shield, coin, key, star, gem, potion, sword, skull, gear; or the game's own), `color` ([r, g, b] or [r, g, b, a]), `tags`, `duration` (required; 0 instant, -1 until dispelled), `apply` (`{stat, amount}` once), `tick` (`{every, stat, amount}`), `mods` (`[{stat, op, value}]`, op: flat, percent_add, multiply, override; at most 4), `stacking` (refresh, stack, independent), `max_stacks` |
| `abilities[]` | `name`, `title`, `description`, `icon`, `costs` (`[{stat, amount}]`, resources only, at most 3), `cooldown`, `gcd` (default true), `charges` (default 1), `cast_time`, `target` (self, unit, point, area), `range`, `radius` (area: required), `effects`, `self_effects` (names; at most 4 each; an ability must do something) |
| `blocks` | `{ name: { stat: base, ..., "abilities": [names] } }`: a kind of actor's bases (a resource's base is its starting value) and its ability slots in order (at most 8) |

### Example (examples/topdown_rpg/data/abilities.json, shortened)

```json
{
  "format": "abilities", "version": 1, "global_cooldown": 0.5,
  "stats": [
    {"name": "vitality", "base": 3},
    {"name": "hp", "base": 2, "min": 0, "resource": true, "derived": [{"from": "vitality", "scale": 1}]},
    {"name": "mana_regen", "base": 2.5},
    {"name": "mana", "base": 40, "min": 0, "resource": true, "regen": "mana_regen"},
    {"name": "attack", "base": 1, "min": 0, "max": 10}
  ],
  "effects": [
    {"name": "fury", "title": "Fury", "icon": "sword", "tags": ["buff"], "duration": 5,
     "mods": [{"stat": "attack", "op": "percent_add", "value": 0.5}], "stacking": "refresh"},
    {"name": "burning", "title": "Burning", "icon": "star", "tags": ["fire", "dot", "debuff"], "duration": 3,
     "tick": {"every": 1, "stat": "hp", "amount": -0.5}, "stacking": "stack", "max_stacks": 3}
  ],
  "abilities": [
    {"name": "ember", "title": "Ember", "icon": "star", "costs": [{"stat": "mana", "amount": 12}],
     "cooldown": 4, "charges": 2, "cast_time": 0.25, "target": "unit", "range": 96, "effects": ["burning"]}
  ],
  "blocks": {"hero": {"vitality": 4, "abilities": ["ember"]}, "slime": {"vitality": 1, "mana": 0}}
}
```

Errors read like `abilities[0].costs[0].stat: unknown stat "manna" (known: vitality, hp, mana_regen, mana, attack)`
or `effects[1].mods[0].op: unknown "add" (flat, percent_add, multiply, override)`.

## Hot reload

`ability_db_reload(&db, text)` swaps new definitions in when every stat, effect, ability, block and tag keeps
its name and place (tuning numbers, texts, icons, costs and effect lists may change): `.Reloaded`. A rename or a
reorder answers `.Restart` and keeps the old data; bad text answers `.Invalid` with the errors and keeps the
old data; equal data answers `.Unchanged`. Casters keep working across a reload (they hold indices). The topdown
starter checks `data/abilities.json` once a second in a window run.

## In the topdown starter

Mend (mana, heals over time), Battle cry (stamina, Fury: +50 % attack, x1.25 speed) and Ember (a 0.25 s cast,
two charges, a stacking burn on the nearest slime). The hero's hearts and the slimes' health stay
`ve.Health`; each step the casters' hp resource mirrors them, and heals and burns flow back. Equipped items
are modifiers with their own source. The HUD shows cooldown sweeps, charges, the cast bar, mana and stamina bars
and buff / debuff icons (examples/topdown_rpg/kit_ui.odin).

Tests: tests/test_abilities.odin (modifier order, derived stats and clamps, every stacking rule and dispel,
costs / cooldowns / global cooldown / charges / casts with every refusal reason, save / load and hashes,
JSON errors with their places, hot reload).

Gaps: area targeting has no starter using it yet; no diminishing returns, immunities or absorb shields; effects
change resources and stats only (game logic hooks go through the events).
