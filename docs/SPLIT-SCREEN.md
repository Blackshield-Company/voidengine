# Split screen and local multiplayer

Two to four players on one machine: each on a device of their own (a pad, the
whole keyboard, or one half of it), each with their own bindings, each with
their own view of the world. Built on the action map (`input_actions.odin`),
the shared menus (`game_menu.odin`) and the GL renderer; nothing here is a
second input or menu system.

Files: `src/core/input_players.odin` (pads by slot, players, join, views,
saved bindings, scripted input), `src/core/split_screen.odin` (layouts, shared
2D camera, SDL sub-views, the join screen widget), `src/core/gl3d_split.odin`
(3D views), `src/core/quality_auto.odin` (`r3d_quality_auto_set_views`).
Wired into racer3d (`examples/kart_racer/local.odin`, `split.odin`).

## Pads by slot, hot-plug

`InputState.pads[INPUT_MAX_PADS]` holds every connected pad by slot. The
engine opens the pads present at start and handles `CONTROLLERDEVICEADDED` /
`REMOVED` in `input_process_event`; `pads_changed` is set on the frame one
comes or goes. The old single-pad fields (`input.pad`, `pad_buttons`,
`pad_axes`) still mirror the first real pad, so one-player code is unchanged.

Scripted checks attach virtual pads (`input_pad_attach_virtual(input, slot)`)
and set `pads[slot].buttons` / `axes` each frame after `input_script_frame`
(which clears them); `input_pad_detach` unplugs one. Motion sensors:
`input_pad_sensors_enable` (see [TOUCH.md](TOUCH.md)).

## Players

```odin
ps: ve.Input_Players
ve.input_players_init(&ps, 4, {pad = PAD_CONTROLS, keyboard_left = KEYS_LEFT, keyboard_right = KEYS_RIGHT},
                      min_players = 2, data_dir = ve.game_data_dir("voidengine", APP_ID))
// join screen, every frame
j := ve.input_players_join_update(&ps, &e.input)
if j.start { start the match with ve.input_players_count(&ps) players }
// in play, every frame
h := ve.input_players_hotplug(&ps, &e.input)  // h.lost: pause; h.found: back
for i in 0 ..< ve.input_players_count(&ps) {
    view := ve.input_players_view(&ps, &e.input, i)  // only player i's device
    steer := ve.input_axis_value(&ps.players[i].controls, &view, "steer")
}
```

- **Devices**: `.Pad` (a slot), `.Keyboard` (keys and mouse, one player),
  `.Keyboard_Left` (WASD side), `.Keyboard_Right` (arrows side). The game
  gives one controls text per kind (`Input_Player_Layouts`), in the action map's
  text form; a player seated on a device gets that layout, then their saved
  bindings over it.
- **Join keys** (fixed, drawn by the join screen): Enter joins on the right
  half, Space on the left half, pad A or Start on that pad; the same key again
  starts once `min_players` are seated. Backspace / Q / pad B leave (seats
  close up: player 2 becomes player 1). The whole keyboard and a half exclude
  each other.
- **Views**: `input_players_view` (or `input_device_view`) builds an
  `InputState` holding only that device: keys for the keyboard kinds (and the
  mouse for `.Keyboard`), the pad's slot in the `pad_*` fields for a pad. Every
  `input_action_*` / `input_axis_*` call then works per player unchanged.
- **Hot-plug**: a player whose pad is pulled is `lost` (their view is empty,
  `Input_Join_Result.lost` names them; pause the game). A lost player takes
  the next pad plugged in after the loss, in any slot, that nobody owns
  (`found`). An idle pad that was already connected is left alone (it may be
  someone's who has not joined).
- **Saved bindings**: `input_players_save` writes each seated player's map
  as `controls_p<N>_<device>.cfg` (`kb`, `kbl`, `kbr`, `pad`) next to
  `settings.cfg`; joining loads it over the defaults.
  `input_players_reset_controls` goes back to the device's defaults.
- **Scripted input**: `input_script_player_hold` / `_axis` press a player's
  action through their own device (a key, or the pad's first button / axis),
  `input_script_pad_button` presses a pad button on a slot (join screens).

## Menus

- `game_menu_enable_local_play`: a "Local multiplayer" row after Play on the
  Title page; choosing it closes the menu and sets `Game_Menu_Result.local_play`.
- `game_menu_enable_split`: Settings row "Split screen: Auto / Top / bottom /
  Side by side" (`settings.split`).
- `game_menu_set_players(&menu, &ps)`: the Controls page gets a "Player" row
  first: Solo edits the menu's own controls, "Player N · device" edits that
  player's map (gameplay actions only), capturing from that player's device;
  leaving the page saves them too.
- `ui_join_screen_draw(ui, &ps, screen, title, colors)`: the seats, who is on
  which device (and "pad unplugged"), and the join / start / leave keys.

Settings keys: `players` (last count, 0 = never chosen) and `split`
(`auto`, `horizontal`, `vertical`).

## Layouts

`split_view_rects(n, layout, screen, gap)` returns up to four rectangles in
UI pixels (top-left origin), never overlapping, gap pixels apart:

| players | layout |
|---|---|
| 1 | the whole screen |
| 2 | Horizontal: one above the other (Auto on wide screens); Vertical: side by side (Auto on tall ones) |
| 3 | quarters; the fourth is free (`split_view_spare`: a map, scores) |
| 4 | quarters |

The same rectangles place each player's HUD.

## 3D: gl3d views

```odin
ve.gl3d_begin_frame(r)
rects, n := ve.split_view_rects(players, layout, {sw, sh}, 4)
for i in 0 ..< n {
    ve.gl3d_env_update_view(r, &env, &cams[i], rects[i], {sw, sh}) // cascades for this camera and view shape
    (the cascade shadow passes)
    ve.gl3d_view_begin(r, rects[i], {sw, sh}, &cams[i])
    ve.gl3d_env_draw_sky(r, &env); draw the world
    ve.gl3d_view_end(r)
}
draw the HUD (every view's, then menus over the whole frame)
ve.gl3d_end_frame(r)
```

Inside a view the projection uses the view's aspect (`gl3d_aspect`), draws are
scissored to it, and `gl3d_view_end` draws that view's debug lines, decals
and particles. The post pass (exposure, bloom, grade, tonemap, FXAA) and the
UI run once over the whole frame.

A frame with two or more views turns off what needs one camera for the whole
frame: TAA (its history restarts after the split), SSAO and contact shadows,
volumetric light and clouds, depth of field and motion blur, and the Hi-Z
pyramid. One view in a frame (a letterboxed cinematic, picture in picture)
behaves like a normal frame in a sub-rectangle.

Shadow cascades are fitted to one camera: redraw them per view (racer3d does,
all cascades, before each view) or fit them to the player who matters most.

**Auto quality**: `r3d_quality_auto_set_views(&q, n)` drops the tier at once
when the views go up (one step for two views, two for three or four, within
the clamps) and restores the one-view tier after; the governor then keeps
adjusting from measured frames. `split_view_cost(n)` is the rough per-frame
cost factor (1 + 0.45 per extra view).

## 2D

- **Shared screen**: `camera2d_frame_points(points, view_size, margin,
  min_zoom, max_zoom)` gives the centre and zoom that keep everyone in view
  (`fits` is false when even the minimum zoom cannot: split or pull players
  together); `camera2d_frame_follow` eases a `Camera2D` there.
- **Split views**: `sdl_view_begin(renderer, rect)` / `sdl_view_end` move the
  SDL viewport to a rectangle and clip to it.

## racer3d

Title -> Local multiplayer -> the join screen -> a race with every player on
the front rows of the grid, the AI behind -> the result with every player's
place (the best-placed player decides win / lose for the room). Each player:
own chase / bumper camera, own HUD (player colour, lap, place, time, speed,
wrong way), own pad rumble on bumps and resets. Any player's pad Start pauses;
a pulled pad pauses and the next pad plugged in gives control back.

Headless: `kart_racer --seed N` adds the `LOCAL` line: two players (one on the
arrow keys, one on a pad) join, start, drive (the keyboard player through a
sigma-delta on the keys), pause from the pad, survive a pad being pulled and
another plugged in, both finish; run twice, the race hash must match.
Shots: `--players 2..4` (a race well under way), `--join` (the join screen).

## Gaps

- No online play here (the engine's netcode and rollback are separate).
- Split frames skip TAA, SSAO, volumetrics, clouds, depth of field and motion
  blur (see above); per-view versions of those are not built.
- Per-view shadows cost a full cascade redraw per view.
- The 2D starters have no split-screen wiring yet (the helpers exist).
- Virtual pads do not mirror into the single-pad fields, so scripted checks
  press player-specific pad buttons through the slots.
