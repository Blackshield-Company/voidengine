# Touch, on-screen controls, rumble and gyro

Touch input works the same way as keys and pads: fingers go into the action
map, so a game reads `attack` or the `move_x` axis whether it came from a
key, a stick or a thumb on the screen. Gestures (tap, swipe, drag, pinch,
long press) are there for games that play by touch directly, like the
match-3 puzzle. Rumble goes through SDL's game controller API, scaled by
the player's settings.

Files:
- `src/core/input_touch.odin`: fingers, gestures, the mouse as a finger,
  on-screen controls, and the virtual holds they feed into
  `input_actions.odin`.
- `src/core/input_haptics.odin`: rumble.
- `src/core/input_players.odin`: per-pad gyro and accelerometer.

Wired into:
- the puzzle (`examples/puzzle/touch.odin`): tap, swipe and drag play;
- topdown (`examples/topdown_rpg/touch.odin`): on-screen controls;
- the fps arena (`play_rumble` in `examples/fps_arena/menus.odin`) and
  racer3d (`rumble_events` in `examples/kart_racer/local.odin`): rumble.

## Fingers and gestures

`engine_run` already sends SDL's `FINGERDOWN`, `FINGERMOTION` and `FINGERUP`
to `input_touch_event` (through `input_process_event`). Each frame
`input_update_prev_state` starts a new touch frame: fingers that lifted are
dropped and the gesture list is cleared.

```odin
t := &e.input.touch
ve.input_touch_set_screen(t, {VIEW_W, VIEW_H})   // SDL gives 0..1; this sets the pixel space
for g in ve.input_touch_gestures(t) {
    switch g.kind {
    case .Tap:        // g.pos
    case .Swipe:      // g.start, g.dir ({-1,0} left ...), g.delta = end - start, g.ms
    case .Drag_Begin, .Drag, .Drag_End: // g.delta (Drag: moved this frame; Drag_End: end - start)
    case .Pinch:      // g.scale (now / at the start), g.centre
    case .Long_Press: // g.pos
    }
}
```

| Gesture | When |
|---|---|
| Tap | up within `TOUCH_TAP_MS` (300 ms), having moved under the slop (2 % of the short side) |
| Swipe | up within `TOUCH_SWIPE_MS` (600 ms), at least 5 % of the short side away; `dir` is the main axis |
| Drag | `Drag_Begin` once the finger passes the slop, `Drag` while it moves, `Drag_End` on lift (a quick swipe is also a drag) |
| Long press | held still for `TOUCH_LONG_MS` (550 ms); no tap follows on lift |
| Pinch | two free fingers down; `scale` per move. When it ends, neither finger taps or swipes |

- **Units.** Thresholds scale with the screen's short side, so they feel the
  same on a phone and a monitor.
- **Event times.** Gestures use the events' own timestamps.
  `input_touch_tick(t, ms)` reports long presses for fingers that are not
  moving; the event path calls it on every finger event.
- **Fingers.** `input_touch_find`, `input_touch_down_count` and
  `t.fingers[]` expose the raw state: pos, start, delta, pressed, released,
  dragging.
- **Mouse as a finger.** Set `t.from_mouse = true` and the left button plus
  motion become finger `TOUCH_MOUSE_FINGER`, for building and testing touch
  play on a desktop.
- **Touch clicks.** SDL also makes mouse clicks from touches; those are not
  counted as a second finger. A game that reads both clicks and gestures
  skips clicks when `input_mouse_is_touch(&e.input)` is true, or a tap counts
  twice.
- **Scripted checks.** `input_touch_sdl_event(t, id, phase, pos, ms)` builds
  the SDL event a real finger would send; pass it to `input_process_event`.
  `input_touch_finger(t, id, phase, pos, ms)` goes in one level lower.

## On-screen controls

```odin
vc: ve.Touch_Controls
ve.touch_controls_default(&vc, {VIEW_W, VIEW_H}, "move_x", "move_y", {"attack", "dash", "talk", "drink"}, {"Atk", "Dash", "Talk", "Drink"})
ve.touch_controls_add_button(&vc, {VIEW_W / 2, 14}, 11, "pause", "II")
// each frame, after events and before reading actions:
vc.visible = ve.touch_controls_shown(settings.touch_controls, e.input.touch.any_touch) && !menu.open
ve.touch_controls_update(&vc, &e.input)
// in the HUD (between ui_hud_begin and ui_end):
ve.touch_controls_draw(ui, &vc, text_scale)
```

- **Stick.** A floating stick sits on the left. A finger landing in its zone
  (the lower-left part of the screen) puts the base under it. Its value
  (length at most 1) feeds the two axes through `input_touch_set_axis`, and
  `input_axis_value` adds it to the keys and pads.
- **Buttons.** The first button sits bottom-right and the rest arc around it,
  from its left to over its top, all kept on screen (up to five). Pressing
  one holds its action through `input_touch_hold`, so
  `input_action_held` / `input_action_pressed` see it like a key, presses on
  the first frame included.
- **Claimed fingers.** Fingers on the controls make no gestures.
- **Settings.** `Game_Settings.touch_controls` is `Auto` (shown once a
  touch screen is used, `InputState.touch.any_touch`), `On` (always; the
  starters also make the mouse a finger) or `Off`.
  `game_menu_enable_touch` adds the "Touch controls" row to Settings.

## Rumble

```odin
h := ve.haptics_from_settings(menu.settings)                          // Settings: Rumble on / off, Rumble strength
if res.haptics { ve.haptics_apply_settings(&h, menu.settings) }       // after game_menu_update
ve.haptics_rumble(&h, &e.input, slot = 0, low = 0.7, high = 0.35, seconds = 0.18)
ve.haptics_close(&h)
```

- **Motors.** `low` is the heavy motor and `high` the light one. Both are
  multiplied by the strength, clamped to 0..1 and sent with
  `GameControllerRumble`. Pads that only expose SDL's haptic API fall back to
  `HapticRumblePlay`.
- **Off.** When Rumble is off or the strength is 0, nothing is asked for.
- **Counting.** Every request that passes the toggle is counted
  (`count`, and `sent` when a device took it) and remembered (`last_low`,
  `last_high`, `last_ms`), so checks can verify rumble without a pad.
- **Settings row.** `game_menu_enable_haptics` adds the two Settings rows.

Wiring:
- **fps arena.** Pad 1 gets:
  - a thud when the player dies;
  - a jolt when hit;
  - a buzz on a frag;
  - a tick when a shot lands;
  - a faint kick on firing.
- **racer3d.** Each local player's pad rumbles on resets, bumps and
  off-road (split screen: each player's own pad).

## Gyro and accelerometer

`input_pad_sensors_enable(&e.input, slot)` turns on a pad's sensors where
SDL has them (SDL 2.0.14+ sensor API) and returns which ones it has.
Readings arrive in:
- `input.pads[slot].gyro` (rad/s, from `CONTROLLERSENSORUPDATE`);
- `input.pads[slot].accel` (m/s²).

Pads with motion sensors include DualShock 4, DualSense and Switch Pro;
most others have none (`has_gyro` stays false). No starter uses the gyro
yet. A gyro-aim example would add `gyro.y` (yaw) and `gyro.x` (pitch) times
a sensitivity to the look delta.

## The starters

- **Puzzle (match-3).** Play by touch:
  - tap a gem then its neighbour;
  - swipe a gem into its neighbour;
  - drag it there slowly (past half a cell);
  - a long press shows the best swap.

  With Touch controls set to On, the mouse is a finger, so swipes work with
  a mouse too. Clicks SDL makes from touches are skipped.
  `puzzle --seed N` prints a `TOUCH` line. It plays the seed's game for 12
  moves with synthetic SDL finger events, rotating swipe, tap-tap, slow
  drag and mouse drag, and checks:
  - the long press hint shows the best move, with no tap;
  - a swipe that makes no match is put back, with the board and score unchanged;
  - a pinch, a tap on the score bar and a swipe off the board's edge do nothing;
  - the board and score end identical to the autopilot's.

  `--shot out.bmp --touch` draws a finger mid-swipe and the hint.

  ```
  TOUCH seed=1 moves=12 swipe=3 tap=3 drag=3 mouse=3 gestures=tap:7,swipe:5,drag:11,long:1,pinch:12 hint=true reject=true pinch_ignored=true score=430 hash=de10eef94c4525c7 OK
  ```

- **Topdown.** A floating stick moves the hero; Attack, Dash, Talk and
  Drink sit in an arc on the right and a pause button at the top. They are
  hidden over menus and the bag. `topdown_rpg --seed N` prints a `TOUCH`
  line after its other checks. Through `game_update` it:
  - starts from the title;
  - checks the controls are hidden until the first touch;
  - walks the hero right then left with the stick;
  - swings with Attack;
  - dashes while walking (two fingers);
  - pauses with the pause button, with the controls hidden over the menu;
  - sets Touch controls to Off and checks the same fingers no longer move
    the hero.

  `--shot out.bmp --touch` shows the controls in use.

  ```
  TOUCH seed=1 stick_right=60.6 stick_left=-60.6 attack=true dashes=1 paused=true off_moved=0.0 OK
  ```

- **fps arena.** The `ARENA` line's input check ends with `rumble=20/20
  hurt,45`: every step where the player was hit asked for a rumble at
  0.7 × the default strength (0.8), and 45 requests were made in all. There
  is no pad, so they are counted rather than sent.

## Tests

`tests/test_touch.odin` covers:
- tap, swipe (direction, delta), slow drag (begin, moves, end, no swipe
  after 600 ms), and fingers dropped after lifting;
- long press (no tap after it), pinch scale and centre, no drag while
  pinching, and no swipe from either finger when the pinch ends;
- the mouse as a finger, and touch-made clicks being flagged and not
  counted twice;
- on-screen controls: the floating stick feeding the axes with length at
  most 1, a button giving held and pressed on the first frame, release on
  lift, no gestures from claimed fingers, and hidden controls taking no
  fingers;
- haptics: strength scaling and clamping, the toggle, strength 0, and bad
  slots.

## Gaps

- **Phone vibration.** There is no vibration on phones or tablets.
  Rumble goes to game controllers only; SDL's haptic device for a phone's
  vibrator is not opened.
- **Multitouch in menus.** Menus take touches as the mouse clicks SDL makes
  from them (one finger). There is no touch scrolling or drag-to-scroll in
  long lists.
- **Gestures.** There is no rotation gesture and no double tap; a game can
  build either from `Tap` times and finger positions.
- **Controls layout.** The on-screen controls are one stick and up to six
  buttons. There is no second stick for twin-stick aiming, and players
  cannot move or resize the controls.
- **Gyro.** Gyro is exposed but no starter uses it. There is no gyro
  calibration or drift correction.
- **Testing.** Real devices were not used in testing: the checks run
  synthetic SDL events through the engine's event path.
