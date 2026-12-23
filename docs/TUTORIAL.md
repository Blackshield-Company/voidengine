# Tutorial: from the template to a game loop

This walks through the 2D template's small game (coins to collect and a door to reach), adds something that hurts,
with health, HUD and sound, then gives it a mood and ships it. Nothing here is tied to a genre: coins could be data
shards, herbs or stars, the hazard a drone, a slime or a rolling barrel. Read docs/GETTING-STARTED.md first
(creating the game, where files go).

The finished result is a template too, so you can compare at any point or start from it:

```sh
voidengine/tools/new-game.sh mygame --kind 2d                 # start here and follow the lessons
voidengine/tools/new-game.sh finished --kind tutorial2d       # the lessons already done (templates/tutorial2d)
```

The engine's `make templates-check` builds and smoke-tests the finished version, so the code below stays in step
with the engine.

One rule shapes everything: **game state changes only in `sim_step`** (game.odin), at a fixed 60 Hz, with no
window. `render.odin` reads the state to draw and play sounds. That is what makes `--smoke`, save/load and
replays work, and every lesson keeps to it.

## Lesson 1: the pickups that are already there

The template is a whole loop in one room: take every coin, the door opens, leave through it. Coins are marked with
`C` in the level. The collision grid treats unknown characters as empty space, so markers live in the same strings
as the walls:

```odin
"#.C......C.................C.#",
```

Move, add or remove a `C` and run the game: the counter and the door follow. (`make smoke` plays a fixed route,
`SMOKE_ROUTE` in main.odin; lead it anew when it no longer reaches the coins.)

Each coin is a **trigger**: a rectangle that reports when a body enters or leaves it. `once = true` disables it
after the first entry. What the hero holds goes in an **inventory** (counts by id). In game.odin:

```odin
Sim :: struct {
    ...
    coins:  [dynamic]ve.Trigger2D, // one per 'C', disabled once taken
    bag:    ve.Inventory,          // what the hero holds, counted by name
}

// sim_init, while scanning LEVEL:
case 'C': append(&s.coins, ve.trigger2d_make("coin", ve.Rect2{at.x + 2, at.y + 2, 12, 12}, once = true))

// sim_step, after the hero moved:
for ev in ve.triggers2d_update(s.coins[:], s.body) {
    if ev.kind != .Enter { continue }
    ve.inventory_add(&s.bag, s.coins[ev.trigger].name)
    s.events += {.Pickup}
}
```

`s.events` is a `bit_set[Sim_Event]` cleared at the top of every `sim_step`. The simulation never plays sounds
itself; it says what happened and `render.odin` decides how that sounds and looks (lesson 3).

The same trigger works for checkpoints, level exits and cut-scene starts: check the trigger's `name` in the
event loop. In 3D the equivalent is `ve.Trigger` with boxes or spheres (`ve.triggers_update`).

## Lesson 2: health and a hazard

Put an `H` on the floor row of the level (`"#..P........H....C.../########"`). The hero gets a `ve.Health` (hit points, a short invulnerability after each hit, `dead`). The hazard is a box
driven by a `ve.Foe_Brain`: it notices the player inside `aggro_range`, chases, gives up past `leash` from home and
walks back. The brain only returns a direction; you decide how the body moves (here it hovers along its row; a
walking foe would use `ve.body_move` like the player).

```odin
PLAYER_HP :: f32(100)
TOUCH_DAMAGE :: f32(25)
HAZARD_SPEED :: f32(60) // px per second

Sim_Event :: enum u8 { Pickup, Door_Open, Win, Hurt, Respawn } // Hurt and Respawn are new

// Sim:
start:  [2]f32,
hp:     ve.Health,
hazard: ve.AABB,
brain:  ve.Foe_Brain,
deaths: int,

// sim_init, while scanning LEVEL:
case 'H':
    s.hazard = ve.AABB{at.x + 2, at.y + 4, 12, 12}
    s.brain = ve.foe_brain_make({at.x, 0, 0})
    s.brain.aggro_range, s.brain.attack_range, s.brain.leash = 120, 0, 160
// after the scan:
s.start = {s.body.x, s.body.y}
s.hp = ve.health_make(PLAYER_HP)

// sim_step, at the end (the finished version has it in a proc, hazard_step):
centre := proc(b: ve.AABB) -> [3]f32 { return {b.x + b.w / 2, 0, 0} }
sees := abs(s.body.y - s.hazard.y) < 3 * TILE
move, _ := ve.foe_brain_step(&s.brain, centre(s.hazard), centre(s.body), sees, false, false, STEP)
s.hazard.x += move.x * HAZARD_SPEED * STEP
if ve.rect2_overlaps(s.hazard, s.body) {
    if applied, _ := ve.health_damage(&s.hp, TOUCH_DAMAGE, invuln = 1); applied > 0 {
        s.events += {.Hurt}
        s.state.vel = {s.body.x < s.hazard.x ? -160 : 160, -180} // knocked back and up
    }
}
ve.health_tick(&s.hp, STEP)
if s.hp.dead { // back to the start with full health; coins stay taken
    s.body.x, s.body.y = s.start.x, s.start.y
    s.state = {facing = 1}
    s.hp = ve.health_make(PLAYER_HP)
    s.deaths += 1
    s.events += {.Respawn}
}
```

The brain works on `[3]f32` positions with `y` as up, so the same code drives a 3D foe; a 2D game passes its x in
the first component. For a foe that fights back with timed attacks, add a `ve.Attack_State` (wind-up, active,
recovery) and hit boxes from `ve.melee_rect2d` (2D) or `ve.melee_arc_hits` (3D): the Ashen Keep and Neon Relay
slices show melee and ranged versions.

## Saving what you added

Everything `sim_step` changes must be in the save, or loading a save and playing on gives a different game. The
template's `--smoke` checks exactly that: it saves halfway, loads, replays the second half and fails if the end
differs. The coins, the bag and `won` are already there; append the new state to `sim_save`:

```odin
ve.health_write(w, &s.hp)
ve.ser_write_f32(w, s.hazard.x)
ve.foe_brain_write(w, &s.brain)
ve.ser_write_i32(w, i32(s.deaths))
```

and read it back in the same order in `sim_load`, after `won` and before the last `if r.err`, into scratch copies
first, so a damaged save leaves the game untouched:

```odin
hp: ve.Health
ve.health_read(&r, &hp)
hazard_x := ve.ser_read_f32(&r)
brain := s.brain // the save holds the brain's state; its ranges and home come from sim_init
ve.foe_brain_read(&r, &brain)
deaths := int(ve.ser_read_i32(&r))
// ...and after the check, with the other assignments:
s.hp, s.hazard.x, s.brain, s.deaths = hp, hazard_x, brain, deaths
```

Two things worth knowing:

- Trigger saves hold only what changes in play (enabled, inside); the level rebuilds the rest. Likewise the brain:
  copy the existing one before reading into it. Reading into a zeroed `ve.Foe_Brain` loses its ranges, and the
  smoke's replay check catches it.
- Once players have saves, a layout change means bumping `SAVE_VERSION` and adding a `ve.Save_Migration` for the
  old layout (`ve.save_migrate`, docs/ai/API.md).

## Lesson 3: HUD and sound

In `render.odin`, sounds are generated at start (no files, nothing to license) and played on the mixer's buses
from the step's events:

```odin
// game_init:
ve.audio_sfx_register(&e.audio, "pickup", .Pickup, 2) // already there: plays as "pickup_0", "pickup_1"
ve.audio_sfx_register(&e.audio, "hurt", .Hurt, 2)

// game_update, after sim_step:
ev := g.sim.events
if .Pickup in ev { ve.audio_mixer_play(&e.audio, &g.mixer, g.sim.steps % 2 == 0 ? "pickup_0" : "pickup_1", .Sfx) }
if .Hurt in ev { ve.audio_mixer_play(&e.audio, &g.mixer, "hurt_0", .Sfx) }
if .Respawn in ev { g.notice, g.notice_t = "Try again", 2 }
```

Other generated kinds: `.Swing`, `.Hit`, `.Death`, `.Click`, `.Shot`, `.Explosion`, `.Beep`, `.Power_Up`, or your
own `ve.Audio_Sfx_Recipe` with `ve.audio_sfx_register_recipe`. Recorded files load with `ve.audio_load_sound`.

The HUD uses the engine's HUD font (light ink with a drop shadow, crisp at any scale) and bar helpers:

```odin
ve.ui_bar(ui, {10, 70, 120, 10}, ve.health_fraction(s.hp)) // in draw, under the goal line
```

`ve.Ui_Bar_Style` recolours a bar; `ve.Ui_Bar_Ghost` adds the trail that shows damage just taken. Draw
the hazard with a few `world_rect` calls (art.odin; `draw_hazard` in the finished version), and flicker the hero while
`hp.invuln_s > 0`, so a hit reads on screen. The hero, the coins, the tiles and the door are all in art.odin: sprites
are rows of letters, so a new hat is a few changed characters.

## Lesson 4: the smoke test proves it

`main.odin` already runs the game headless with scripted input and fails when it picks nothing up. Add what is new
to its report (`hp=%.0f deaths=%d` with `s.hp.hp, s.deaths`). The
template's `SMOKE_ROUTE` already jumps over the hazard on the way out and back; a hit throws it off, and `won=false`
shows it:

```sh
make smoke                  # SMOKE mygame steps=600 ... coins=5/5 won=true hp=100 deaths=0 OK
./mygame --shot shot.bmp --at 200   # the picture at step 200 of that run
```

Keep the smoke honest as the game grows: once the level is settled, also fail it when the route does not win
(`if !s.won { ok = false }`). The slices run a whole playthrough this way, and packaging reruns it from the packed build.

## Lesson 5: the mood

The engine has no house style; the mood comes from data:

- **3D:** a look preset sets sun, sky, fog, exposure, tone mapping, grading and the colour of practical lights.
  The 3D template has a one-line switch in `main.odin` (`LOOK :: "neutral_day"`, or `--look NAME`): try
  `neon_night` (cyan and magenta over matte black), `templar_dusk` (warm medieval dusk) or register your own with
  `ve.r3d_look_register` (docs/RENDERING-LOOK.md).
- **2D:** the palette is yours: the colours in `draw`, sprites as pixel rows with a palette
  (`ve.pixel_sprite_texture`), a backdrop, parallax layers. Neon Relay and Ashen Keep are the same game in two
  palettes.
- **Music:** `ve.audio_music_register(&e.audio, "theme", seed, bpm)` is a slow modal drone; a pulsing synth line is
  `ve.audio_music_register_style(..., .Synth_Pulse)`. Seeds give different tunes in the same style.
- **HUD:** `ve.UI_HUD_INK` is a neutral light ink; tint text and bars to match the palette.

## Lesson 6: ship it

```sh
make package           # Linux tarball; reruns the smoke from the unpacked archive
make package-windows   # Windows zip, cross-built on this Linux machine; smoke under Wine when installed
```

Details, pinned inputs and the icon: docs/PACKAGING.md.

## Where next

- 3D: the same steps on the 3D template (`ve.Trigger`, `ve.r3d_kcc_*`, `ve.melee_arc_hits`); the Dusk Chapel
  slice is a complete example.
- Levels in Studio, models and animation, AI navigation: docs/GETTING-STARTED.md "Grow it".
- Every system and its state: docs/GAME-READY.md; the full API: docs/ai/API.md.
