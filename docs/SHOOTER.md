# Shooter controller (CSH)

The pieces of a first- or third-person shooter, on top of the character controller (`kcc3d.odin`), the FPS
camera rig and hitscan (`camera_rigs.odin`) and projectiles (`projectile3d.odin`):

| File | What |
| --- | --- |
| `src/core/shooter.odin` | `Weapon_Def` / `Weapon_Db`, the `Weapon_Rig` (fire modes, spread, recoil, reload, aim, switching), damage falloff, shot directions, hitscan and projectile helpers, pickups |
| `src/core/shooter_json.odin` | the weapons file (`format: "weapons"`), validation, `WEAPONS_STARTER_JSON` |
| `src/core/shooter_view.odin` | `Viewmodel`: the weapon's motion in view (sway, bob, kick, aim, reload, switch) |
| `src/core/gl3d_viewmodel.odin` | the viewmodel pass: own FOV, depth cleared, so arms and weapon never clip into walls |
| `src/core/cover3d.odin` | `R3D_Shoulder_Rig` (over-the-shoulder camera) and cover: `r3d_cover_probe`, `R3D_Cover` |

All of it is pure CPU, fixed step and deterministic (the rig's spread comes from its own `Rng`), except the
viewmodel pass, which is GL.

## The weapon rig

```odin
db, errs := ve.weapon_db_parse(#load("data/weapons.json", string))   // errs name their place
rig := ve.weapon_rig_make(seed)
ve.weapon_rig_give(&rig, &db, ve.weapon_find(&db, "rifle"), 90)    // loaded, 90 spare rounds

// each fixed step
st := ve.weapon_rig_update(&rig, &db, {trigger = fire_held, ads = aim_held, reload = r_pressed,
                                      switch_to = -1, move = speed / run_speed, airborne = !on_floor}, dt)
view_pitch_deg += 0 // the game adds rig.recoil (degrees: pitch up, yaw right) to its aim and camera
for s in st.shots[:st.n] {
    dir := ve.weapon_shot_dir(aim_forward, {0, 1, 0}, s.yaw, s.pitch)
    hit, damage := ve.weapon_hitscan(&world, &db.weapons[st.def], eye, dir, mask, targets[:])
}
```

`weapon_rig_update` runs, in this order: switching (half the switch time puts the old weapon away, half draws the
new one; a switch cancels a reload), reload (start when asked with rounds missing and spare rounds left; the
tactical `reload` time with rounds in the magazine, `reload_empty` without; pulling the trigger with rounds left
cancels it and fires; finishing moves the rounds from the reserve), firing (semi: one round per press; auto: while
held, at `rate` rounds per minute with sub-step credit so 600 rpm is exactly 10 rounds a second at 60 Hz; burst: a
press fires `burst` rounds then waits `burst_gap`; an empty press dry-fires and starts the reload; the last round
starts it too), then recovery. Events: `Fire`, `Dry_Fire`, `Reload_Start`, `Reload_Done`, `Reload_Cancel`,
`Switch_Start`, `Switch_Done`, `Burst_Done`.

**Spread** is a cone (half angle, degrees): `lerp(hip, ads, aim) + move * spread_move + (airborne ? air) + bloom`,
bloom growing by `bloom` per round up to `max` and shrinking at `recover` deg/s. Each pellet is a point taken
uniformly over the disc of the cone (`weapon_spread_sample`: radius `cone * sqrt(u)`), so the density is even across
the circle the player sees; the HUD can draw the crosshair gap at the cone (`weapon_spread`).

**Recoil** is a pattern: each round adds the next `[pitch, yaw]` kick (degrees; the last entry repeats) to
`rig.recoil`, scaled by `ads_scale` when aimed. The game adds `rig.recoil` to its view and aim (the crosshair stays the
aim). After `delay` seconds without a round it recovers toward zero at `recover` deg/s, and the pattern starts again
once the trigger is let go and the view is back. Same seed and inputs, same shots and recoil, bit for bit.

**Damage** per pellet is full up to `falloff[0]` metres, then down linearly to `damage * falloff[2]` at
`falloff[1]`, flat after, and 0 past `range` (`weapon_damage_at`). Projectile weapons (`delivery: "projectile"`)
launch an `R3D_Projectile` (`weapon_projectile`: speed and gravity from the file); the game decides what a hit does
(the fps starter's launcher bursts with splash).

**Aim** blends 0..1 over `ads_time`; `weapon_fov(rig, db, base_fov)` eases the view to `ads_fov`.

**Pickups**: `Weapon_Pickup{pos, def, ammo, respawn_s}`; `weapon_pickups_update` takes the ones within reach that
give something (a weapon not carried comes loaded; a carried one tops up its reserve) and brings them back after
`respawn_s` (0: gone for good). A full player leaves a pickup where it is.

## The weapons file

```json
{
  "format": "weapons",
  "version": 1,
  "weapons": [
    {"name": "rifle", "look": "rifle", "mode": "auto", "rate": 600, "damage": 22, "falloff": [25, 60, 0.55], "range": 150,
     "spread": {"hip": 1.6, "ads": 0.2, "move": 1.8, "air": 5, "bloom": 0.22, "max": 5, "recover": 7},
     "recoil": {"pattern": [[0.54, 0.0], [0.6, 0.09], [0.63, 0.18]], "recover": 11, "delay": 0.12, "ads_scale": 0.6},
     "magazine": 30, "reserve": 150, "reload": 1.7, "reload_empty": 2.2, "ads_fov": 45, "ads_time": 0.2, "switch": 0.5, "pickup": 60}
  ]
}
```

Required: `name`, `rate` (1..3000), `damage`, `magazine`. Optional with defaults: `look` (a hint for the game's
model), `mode` (`semi`, `auto`, `burst`), `delivery` (`hitscan`, `projectile`), `burst`, `burst_gap`, `falloff`
`[start, end, min fraction]`, `range`, `pellets` (1..16), `projectile {speed, gravity}`, `spread {hip, ads, move, air,
bloom, max, recover}` (degrees, 0..45), `recoil {pattern, recover, delay, ads_scale}`, `reserve`, `reload`,
`reload_empty`, `ads_fov` (0: no zoom), `ads_time`, `switch`, `pickup`. Errors name their place, all of them at once:

- `weapons[0].mode: unknown fire mode "full" (semi, auto, burst)`
- `weapons[0].spread: unknown field "hipp" (known: hip, ads, move, air, bloom, max, recover)`
- `weapons[1].name: "a" is used twice`
- `weapons[1].falloff: the end (20) must not come before the start (40)`
- `weapons[1].recoil.pattern[1]: expected [pitch, yaw]`
- `weapons[2].rate: 0 is outside 1..3000`, `weapons[2]: missing "magazine"`
- `file.version: 2 is not supported (this engine reads 1)`

`WEAPONS_STARTER_JSON` is a starter set (pistol, rifle, burst carbine, eight-pellet shotgun, launcher); the fps
starter's `data/weapons.json` holds the same text.

## First-person arms and weapon

```odin
vm := ve.viewmodel_default()                // hip and aimed positions, own FOV, amounts
ve.viewmodel_update(&vm, &rig, &db, look_delta, speed_frac, on_floor, dt)   // once a frame
ve.gl3d_viewmodel_begin(r, &cam, vm.fov_y)  // after the world: own FOV, near 1 cm, depth cleared
ve.gl3d_pbr_draw_model(r, &pbr, &weapon_gl, nil, ve.viewmodel_matrix(&vm, &cam))
ve.gl3d_viewmodel_end(r)                    // back to the game camera, then the HUD
```

The motion: sway (a damped spring pulled against the look, so the weapon trails a turn; less when aimed), a walk
bob that follows the speed and stops in the air, a kick for each new round (a spring back and up), the aimed pose
(`aimed`: the sights on the view axis, blended with smoothstep), and the reload (down and rolled over) and switch
(down out of view for the first half, the new weapon up for the second) motions from the rig's phase. Arms are
procedural on simple meshes (the fps starter's are blocks in the weapon model, named `arms` so a pickup can hide
them); skinned arms through `anim3d` would plug into the same matrix.

## Third person

`R3D_Shoulder_Rig`: orbit (`yaw`, `pitch`, mouse sensitivity) around a pivot `pivot_height` above the feet, offset
`shoulder` metres to the side and `distance` behind. `r3d_shoulder_rig_apply` sweeps a sphere of `radius` from the
pivot to the shoulder point and from there back, so a wall beside or behind the character pulls the camera in (at
once) and it eases back out; `r3d_shoulder_rig_swap` eases to the other shoulder; aiming eases to `aim_distance`,
`aim_shoulder` and `aim_fov`. `r3d_shoulder_aim_point` is what the crosshair is on, so shots from the character's
muzzle hit what the camera sees.

Cover is found from the collision world alone, no authored markers:

- `r3d_cover_probe(world, mask, feet, dir)`: a ray at 0.5 m toward `dir` within `reach` must hit a near-vertical
  face. Its height is the lowest of probes in 0.1 m steps (up to 2.4 m) that pass over it (`low` under 1.25 m, no
  cover under 0.7 m); its edges come from probes along the wall every 0.1 m (`left`, `right`: metres to each end);
  low cover up to 1.1 m with room on the far side for the capsule can be vaulted (`vault`, `thickness`).
- `R3D_Cover` and `r3d_cover_update` drive the controller while in cover: take cover (a press near a wall), slide
  along it clamped to its edges, peek (aim at an edge steps out past it; aim behind low cover rises over the top:
  `r3d_cover_eye_height`), blind fire (fire without aiming), vault low cover (a 0.45 s hop to the far side), leave
  (the same press, or pulling away). It returns `moved = true` while it moved the controller, and events `Entered`,
  `Left`, `Vaulted`, `Peeked`, `Blind_Fire`.

## Where it is wired

- **fps starter** (`examples/fps_arena`, `--kind fps`): the player's rifle and pistol, shotgun and launcher pickups,
  ammo pickups, aim down sights, recoil, reload and cancel, switching, the arms and weapon in the viewmodel pass, a
  spread crosshair, `--ads` and `--recoil-debug` shots. Every `--seed` run prints a `WEAPONS` line: the rifle's
  30-round spray rerun identical (and its climb and group at 20 m), shotgun pellets inside the cone, the pistol's
  reload / cancel / empty reload / switch, a pickup taken in the arena, a launcher round that bursts.
- **stealth starter** (`examples/stealth_yard`, `--kind stealth`): third person on the shoulder rig, cover on the yard's
  walls and crates, peeking and the silenced pistol (see its README).

## Tests

`tests/test_shooter.odin`: the starter file loads; errors name their place; recoil is bit-identical from a seed,
differs on another seed, sums to the authored pattern without recovery and recovers after; the spread disc is
uniform (mean radius 2/3 of the cone, even quadrants, centred), aim tightens it and moving and jumping widen it;
falloff values and that damage never rises with distance; the reload state machine (full: nothing, tactical time
and rounds moved, cancel by the trigger, auto reload on the last round with the empty time, no cancel when empty,
dry fire, a switch cancels a reload); burst fires three per press, a shotgun eight pellets, aim and FOV, pickups (a
new weapon, a top-up, respawn, a full player leaves it); viewmodel kick, settle, sway, aim and reload motions; cover
on a test room (a 0.9 m wall: low, vaultable, its edges and thickness; a 2.2 m wall: high, its edges; nothing in
reach), sliding to an edge, peeking and vaulting; the shoulder camera's boom, a wall behind it, the shoulder swap and
the aim zoom.

## Gaps

- The viewmodel pass is GL only; on Vulkan the pass is not there yet.
- Arms are procedural blocks; skinned first-person arms with authored reload clips are not done.
- No weapon attachments, no per-weapon animation clips, no networked weapons (the rig is deterministic, so it
  could be replayed, but there is no prediction or lag compensation hook beyond `R3D_Lag_Track`).
- Cover is probed when asked (a press) and along one wall; corners where two walls meet are not followed, and
  there is no cover-to-cover move.
- Bots in the fps starter keep their own simple hitscan weapon; they do not use the weapon file or cover.
