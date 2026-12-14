# Tweens and easing (A2D)

`src/core/tween.odin`. Genre Phase 1. Easing curves and tweens for 2D motion and UI: a menu sliding in, a
button pulsing, damage numbers rising and fading, a sprite bobbing, squashing or flashing.

## Easing

`ease(e: Ease, t: f32) -> f32` maps 0..1 to 0..1 (t is clamped). Curves: Linear; Quad, Cubic, Quart, Quint,
Sine, Expo, Circ, Back, Elastic and Bounce, each In, Out and In_Out (31 in all). Back overshoots; Elastic rings
around the end (Out) or the start (In). Helpers: `ease_mix(a, b, e, t)` for vec4s, `ease_color(a, b, e, t)` for
`Ui_Color`, `tween_color_vec` / `tween_vec_color` to tween colours as vec4.

## Tweens

```odin
ts: ve.Tweens
ve.tweens_init(&ts, 64)                         // the pool is reserved here
defer ve.tweens_destroy(&ts)

id := ve.tween_f32(&ts, &panel_y, -24, 0, 0.35, .Back_Out)            // writes through the pointer
ve.tween_vec2(&ts, &fx.scale, {1.4, 0.65}, {1, 1}, 0.4, .Elastic_Out) // squash and stretch
ve.tween_vec4(&ts, &fx.tint, {255, 110, 110, 255}, {255, 255, 255, 255}, 0.3) // a hit flash
pulse := ve.tween_f32(&ts, &glow, 0, 1, 0.7, .Sine_In_Out)
ve.tween_repeat(&ts, pulse, -1, yoyo = true)    // forever, back and forth
fade := ve.tween_f32(&ts, &alpha, 1, 0, 0.35, .Quad_In, delay = 0.45)
ve.tween_on_done(&ts, fade, proc(user: rawptr, _: ve.Tween_Id) { (^Floater)(user).active = false }, f)

ve.tweens_step(&ts, 1.0 / 60)                   // each fixed step
v := ve.tween_value(&ts, id)                    // or read by id ([4]f32)
done := ve.tween_finished(&ts, id)
ve.tween_cancel(&ts, id, snap = true)           // stop; snap writes the end value first
ts.timescale = 0.5                              // the whole pool at half speed (0 freezes it)
```

A tween writes its value each step through its pointer (or pass nil and read it by id). Repeats: a count of
extra plays or -1 forever; yoyo plays back and forth. `tween_after(&ts, id, other)` holds a tween until another
has finished (up to `TWEEN_MAX_WAIT` = 4 waits). A callback runs once when the tween reaches its end (not when
cancelled); it may start new tweens.

## Sequences

```odin
seq := ve.tween_sequence(&ts)
ve.tween_seq_add(&seq, ve.tween_f32(&ts, &alpha, 0, 1, 0.2))              // step 1
ve.tween_seq_join(&seq, ve.tween_vec2(&ts, &pos, {0, 20}, {0, 0}, 0.2))  // runs alongside step 1
ve.tween_seq_wait(&seq, 0.5)                                              // step 2: a pause
ve.tween_seq_add(&seq, ve.tween_f32(&ts, &alpha, 1, 0, 0.3))              // step 3
if ve.tween_seq_done(&seq) { ... }
```

A step starts when every tween of the step before it has finished. `tweens_step` runs in three passes (free
finished slots, start the tweens whose waits are over, advance), so timing does not depend on the order tweens
sit in the pool.

## Guarantees

- **Deterministic**: a fixed dt gives the same values on every machine (tests compare runs).
- **No allocation in steady state**: tweens live in a pool reserved by `tweens_init`; finished slots are reused
  and old ids read as finished (`Tween_Id` has a generation). `Tweens.grown` counts the times the pool had to
  grow past its capacity (a test keeps it at 0); `started` and `finished` are counters for stats.
- A finished tween stays readable for the step it ended in.

## UI helper

`ui_cmds_fade(ui, first, alpha, offset)` (ui.odin) fades and moves everything drawn since command `first`:
a panel or a whole `Game_Menu` page slides and fades in by drawing normally and tweening two numbers.

## In the topdown starter

examples/topdown_rpg/kit_ui.odin: two pools, one stepped with the game (damage numbers that drift up and fade,
slime squash / stretch and hit or burn flashes, the hero's walk bob as a forever yoyo) and one stepped every
frame including while paused (the pause menu and the bag / journal panels sliding and fading in, a pulsing
cursor row in the menu, ability slots that pop when used or ready again). Shots: `--menu pause --tween-at 0.12`
(mid-animation) and `--at hit` (a slime a few frames after a hit).

Tests: tests/test_tween.odin (every curve's ends and range, monotonic curves, f32 / vec2 / vec4 values, delay,
repeat and yoyo, callbacks, cancel with and without snap, sequences with parallel members and waits whose
timing does not depend on pool order, timescale, no growth in steady state, determinism).

Gaps: no bezier / path tweens, no tweening of arbitrary struct fields beyond f32 / vec2 / vec4 pointers, no
per-tween timescale.
