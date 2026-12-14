# Cinematics: the sequencer

`src/core/cine_seq.odin` (player, tracks, shot helpers) and `src/core/cine_seq_json.odin` (`*.vseq.json` files) play
authored sequences over a live 3D scene: camera moves, named transforms, events, audio cues and fades. The sequencer is
pure CPU and backend agnostic. It produces a sample and a list of what fired; the game draws and plays sounds. The
reference use is the opening cinematic of `examples/tactics3d` (and the `--kind tactics3d` starter):
`scenes/intro.vseq.json` and `intro.odin`.

## Tracks

| Track | Keys | Interpolation |
| --- | --- | --- |
| camera | `time, eye, target, fov (deg, 0 = carry), roll (deg), ease` | eye and target each on a **centripetal Catmull-Rom** spline (alpha 0.5: passes through every key, no overshoot on a step, no cusps or self-loops); the first and last segments duplicate their end point; fov and roll lerp |
| transforms | per `target` name: `time, position, rotation (quaternion x y z w), scale, ease` | position and scale lerp, rotation slerp |
| events | `time, kind, name, args, must_fire` | fired once when the playhead crosses `time` |
| cues | `time, cue, volume, position?` | fired like events; the game plays the sound (never on a skip) |
| fade | `time, amount 0..1, color, ease` | amount and colour lerp |

A key's `ease` shapes the way to the next key: `linear`, `smoothstep`, `quad_in`, `quad_out`, `quad_in_out`,
`cubic_in`, `cubic_out`, `cubic_in_out`, `step` (jumps half way) and `hold` (keeps the key's value until the next key).
`r3d_ease(kind, t)` is the shared curve: every kind maps 0 to 0 and 1 to 1 and never decreases.

The sequence itself has `name`, `duration`, `loop`, `letterbox` (each bar's height as a fraction of the screen, 0 to
0.5; the bars slide in and out over 0.6 s on a one-shot sequence) and `skippable`.

## Playback

```odin
seq: ve.R3D_Sequence
if err := ve.r3d_seq_load("scenes/intro.vseq.json", &seq); err != "" { fmt.eprintln(err) }
player: ve.R3D_Seq_Player
ve.r3d_seq_play(&player, &seq)          // start or restart: every event and cue is armed again

// each frame
for f in ve.r3d_seq_update(&player, dt) {   // what fired this step, in time order
    switch f.kind {
    case .Event: handle_event(f.event^)     // f.skipped: fired by a skip / forward seek
    case .Cue:   ve.game_sfx_play(&sfx, f.cue.cue, f.cue.volume)
    }
}
s := ve.r3d_seq_sample(&player)
ve.r3d_seq_apply_camera(s, &cam)            // while it plays the sequence has the camera
// ... draw the scene with cam ...
ve.r3d_seq_draw_overlay(&ui, s, {w, h})     // letterbox and fade, after the scene, before menus
if ve.r3d_seq_is_done(&player) { /* hand the camera back */ }
```

Firing rules:

- An event fires when the playhead reaches its time (`time <= playhead`), so a time-0 event fires on the first update.
- One long step (a hitch, a fast-forward) fires everything it crosses, in time order, events before cues on a tie.
- A looping sequence fires each entry once per cycle; a big step across several wraps fires each crossing once.
- `r3d_seq_seek` forward over armed entries acts like a skip over that stretch. Seeking backwards does not re-arm
  anything; only `r3d_seq_play` does.
- `r3d_seq_skip` jumps to the end and fires only the remaining events marked `must_fire` (state changes such as "start
  the battle"), with `skipped = true`; no cue plays. It returns `ok = false` and does nothing on a sequence that is
  not `skippable`, unless called with `force = true`.
- `r3d_seq_pause` / `r3d_seq_resume` hold and release the playhead. `speed` on the player scales time.
- One update reports at most `R3D_SEQ_MAX_FIRED` (64) entries. More are dropped and counted in `player.dropped`.

The sample (`R3D_Seq_Sample`) carries `has_camera`, `eye`, `target`, `fov_y` (radians, 0 = keep the game's), `roll`
(radians; `R3D_Camera` has no roll, so a game that wants it applies it itself), `fade`, `fade_color`, `letterbox` and
`transforms` (one per track: `target`, `position`, `rotation`, `scale`). The game finds its node or entity by name and
places it.

**Hooking a game:** while a sequence plays, the game skips its own camera control and gameplay input, takes the camera
from the sample, draws the overlay and checks a skip action. When the sequence is done (or its hand-off event fires) the
game takes the camera back. tactics3d uses its must-fire `state battle` event to open the title menu, binds
`skip_intro: ESCAPE PAD_B PAD_START`, and fades back in over 0.8 s after the hand-off.

## Shot helpers

`r3d_seq_frame_shot(lo, hi, framing, yaw_deg, pitch_deg, fov_deg) -> (eye, target)` frames an AABB:

| Framing | Fill of the vertical view |
| --- | --- |
| `Establishing` | 0.12 (the subject small in its surroundings) |
| `Wide` | 0.3 |
| `Full` | 0.8 (all of it, the bounding sphere inside the view) |
| `Medium` | 1.7 (the upper part: head to waist on a figure) |
| `Close` | 3.2 |
| `Extreme_Close` | 6 |

Up to `Full` the whole box stays inside the view from any angle. Tighter framings aim at the top of the subject. `yaw`
follows `R3D_Camera` (0 looks down -Z, so the eye sits on +Z of the target); `pitch` raises the camera so it looks down.

`r3d_seq_shot_move(eye, target, move, amount, t0, t1, fov, ease) -> (a, b)` turns a framed shot into two camera keys:
`Static`, `Dolly_In` / `Dolly_Out` (`amount` = fraction of the distance), `Orbit_Left` / `Orbit_Right` (degrees about
the target's vertical axis), `Crane_Up` / `Crane_Down` (metres; it keeps looking at the target).

Code-built sequences use `r3d_seq_make`, `r3d_seq_add_camera`, `r3d_seq_add_fade`, `r3d_seq_add_event`,
`r3d_seq_add_cue` and `r3d_seq_add_xform_track`. These clone strings, so `r3d_seq_destroy` frees a built sequence the
same way as a loaded one. Run `r3d_seq_validate` before playing; `r3d_seq_save` writes the file.

## The `*.vseq.json` format

```json
{
  "format": "vseq",
  "version": 1,
  "name": "tactics3d intro",
  "duration": 13,
  "loop": false,
  "letterbox": 0.11,
  "skippable": true,
  "camera": [
    {"time": 0, "eye": [46.85, 37.78, -28.06], "target": [16, 1.5, 16], "fov": 50, "roll": 0, "ease": "smoothstep"},
    {"time": 4, "eye": [62.58, 32.78, -10.89], "target": [16, 1.5, 16], "fov": 50, "roll": 0, "ease": "smoothstep"}
  ],
  "transforms": [
    {"target": "banner", "keys": [
      {"time": 0, "position": [0, 0, 0], "rotation": [0, 0, 0, 1], "scale": [1, 1, 1], "ease": "quad_out"},
      {"time": 3, "position": [0, 2.5, 0], "rotation": [0, 0.7071, 0, 0.7071], "scale": [1, 1.25, 1], "ease": "linear"}
    ]}
  ],
  "events": [
    {"time": 1.2, "kind": "title", "name": "show", "args": "Ashfall Yard", "must_fire": false},
    {"time": 13, "kind": "state", "name": "battle", "args": "", "must_fire": true}
  ],
  "cues": [
    {"time": 0.3, "cue": "phase", "volume": 0.8},
    {"time": 9.4, "cue": "rifle", "volume": 0.45, "position": [10, 1.5, 31]}
  ],
  "fade": [
    {"time": 0, "amount": 1, "color": [0.01, 0.01, 0.015], "ease": "linear"},
    {"time": 2.2, "amount": 0, "color": [0.01, 0.01, 0.015], "ease": "smoothstep"}
  ]
}
```

`version` and `duration` are required, along with each key's `time` (and `eye` / `target` for camera keys, `amount`
for fades, `kind` for events, `cue` for cues). Everything else has a default: `fov` 0 (carry the previous key's fov,
or the game's own), `roll` 0, `ease` linear, `rotation` identity, `scale` 1, `volume` 1, no cue `position`, black fade.
The loader validates the file and names the place of the first problem:

- `events[0]: unknown field "tme" (known: time, kind, name, args, must_fire)`
- `camera[1].time: keys out of order (1 after 2)` (interpolated keys strictly increase; events and cues may share a time)
- `events[0].time: 7 is outside the sequence (0..5)`
- `fade[0].ease: unknown easing "fast" (linear, smoothstep, ...)`
- `version 2 is not supported (this engine reads version 1)`
- `cues[0].position: expected 3 numbers`, `fade[0].amount: 2 is outside 0..1`, `transforms: at most 32 tracks`

The writer (`r3d_seq_to_json`, `r3d_seq_save`) uses a fixed field order and the shortest numbers that read back exactly,
so save, load and save again produce the same text. A game can ship a sequence inside its binary with
`#load("scenes/intro.vseq.json", string)` and `r3d_seq_parse`, as tactics3d does; `make new` copies a sample's
`scenes/` folder along with its sources.

## Checks

- `tests/test_cine_seq.odin`: the spline passes through every key and does not overshoot a step, easing endpoints
  and monotonicity, events in order across a big step and loop wraps, skip and seek, fade and transforms, shot
  framing keeping the box in view, the JSON round trip, and the error messages.
- `tactics3d --intro-check` (and every `tactics3d --seed N` run, so `make samples` and the starter's `make smoke` too)
  plays the shipped intro at 60 fps to its end and checks that every event and cue fires once, the camera stays sane,
  and a skip fires only the hand-off.
- `tactics3d --shot F.ppm --intro SECONDS` renders one intro frame offscreen.
