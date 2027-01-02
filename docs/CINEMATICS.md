# Cinematics: the sequencer

`src/core/cine_seq.odin` (player, tracks, shot helpers) and `src/core/cine_seq_json.odin` (`*.vseq.json` files) play
authored sequences over a live 3D scene: camera moves, named transforms, events, audio cues and fades. The sequencer is
pure CPU and backend agnostic. It produces a sample and a list of what fired; the game draws and plays sounds. The
reference uses are the opening cinematic of `examples/tactics3d` (and the `--kind tactics3d` starter):
`scenes/intro.vseq.json` and `intro.odin`, and the talking intro of `examples/stealth_yard` (`--kind stealth`), which
uses every track below plus the Phase 3 ones in `src/core/cine_seq_tracks.odin` (see
[Character tracks, dialogue and export](#character-tracks-dialogue-and-export)).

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

## Character tracks, dialogue and export

Genre Phase 3 (CIN) adds five tracks to the same player, sample and firing rules (`src/core/cine_seq_tracks.odin`):

| Track | Keys | Behaviour |
| --- | --- | --- |
| rails | `time, end, points, look_at, look_track, look_offset, fov, ease` | from `time` to `end` the eye rides a centripetal Catmull-Rom spline through `points` at constant speed (the spline is re-parametrised by arc length, then eased), looking at `look_at` or at a transform track's position (`look_track` + `look_offset`); it overrides the camera keys while active |
| lines | `time, duration, speaker, text, voice, face` | a subtitle / dialogue line; fired once at its start (the game plays the `voice` cue), on screen until `time + duration`; `face` names who speaks |
| anims | `time, target, clip, loop, speed, blend` | a clip on a character; `r3d_seq_anim_at` returns the clip, its local time and the blend from the clip before at any time, so scrubbing and an offline export give the same pose |
| moves | `time, duration, target, from?, to, face, ease` | a move-to marker: the character walks from where the previous move left it (or `from`) to `to`, ending facing `face` degrees |
| blend | `blend_in`, `blend_out` (sequence fields, seconds) | the camera's weight from the gameplay camera into the sequence and back out |

Sampling at any time (also after a seek): `r3d_seq_rail_at`, `r3d_seq_line_at` (speaker, text, voice, face, elapsed,
progress), `r3d_seq_anim_at`, `r3d_seq_move_at`; `r3d_seq_camera_weight(player)` and
`r3d_seq_blend_camera(game_cam, sample, weight, &out)` (position lerped, yaw turned the short way, fov lerped).
`r3d_seq_draw_subtitle` draws the line in the bottom letterbox bar (`r3d_seq_draw_overlay` calls it).

**Dialogue.** `r3d_seq_add_dialogue(seq, script, label, start, cps, gap)` lays the lines of a `.dlg` script label
(`dialogue.odin`) on the timeline one after another, each on screen for `r3d_seq_line_seconds(text, cps)` (its length
at the typewriter rate plus 0.6 s), with `cmd voice NAME` before a line naming its voice cue and the speaker as its
face. Choices end it (a cutscene does not branch).

**Talking faces.** A line's `face` and its text drive the blend-shape faces of `src/core/face3d.odin`
([BLEND-SHAPES.md](BLEND-SHAPES.md)): the game calls `r3d_face_say(face, line.text, line.time, cps)` when the line
starts (visemes at the typewriter rate) and, when it has the voice's samples, `r3d_face_say_audio` with a lip-sync
track; Lantern Yard's `intro_faces` is the reference (the speaker talks, the listener blinks, expressions per line).

**Audio clock.** `r3d_seq_follow_clock(player, audio_stream_time(&stream))` starts following the stream's clock and
`r3d_seq_update_clock(player, now)` advances to it (a hitch never drifts the pictures from the sound; a clock that went
back holds the playhead). `r3d_seq_cue_frame(player, t, rate)` is the stream frame a cue or a voice at sequence time
`t` starts on, for `audio_stream_play(..., {at = frame})`: sample exact.

**Export.** `r3d_seq_export(seq, w, h, fps, render, user, on_fired, pcm)` plays the sequence at exactly `1 / fps` per
frame (no real time, so the bake is identical on any machine), calls `render` for each frame and encodes the frames
(and the soundtrack, when given) to the engine's `.vev` video (`video.odin`). It returns the bytes and
`R3D_Seq_Export_Stats{frames, bytes, fired, seconds}`. Decoding is incremental: to show frame k, decode from
`video_key_before(info, k)`.

The file format gains the same fields (`rails`, `lines`, `anims`, `moves`, `blend_in`, `blend_out`), with the same
validation (`rails[0].points: a rail needs at least 2 points (got 1)`, `rails[0].points[2]: expected 3 numbers`), and round-trips exactly.

**Lantern Yard's intro** (`examples/stealth_yard/scenes/intro.vseq.json` + `scenes/intro.dlg`): a rail over the yard
to the gate (0 to 6.4 s, 50 degrees), an over-the-shoulder key on the handler held until a cut at 11.2 s, a slow push
in on the handler's face (11.2 to 15.2 s, 28 to 26 degrees) during the long line, a cut back over the shoulder for the
agent's answer, and a 1.6 s `blend_out` into the shoulder camera; five dialogue lines from 2.6 s at 18 characters a
second with generated voices on the audio stream; clips and moves for both characters; a caption and the must-fire
`state play` hand-off. `--cutscene intro.vev --size 1280x720` bakes it: 448 frames at 24 fps (18.67 s), 921.5 MB of
`.vev` (the format stores run-length coded frame deltas of RGB; it is a check and capture format, not a delivery codec).


- `tests/test_cine_seq.odin`: the spline passes through every key and does not overshoot a step, easing endpoints
  and monotonicity, events in order across a big step and loop wraps, skip and seek, fade and transforms, shot
  framing keeping the box in view, the JSON round trip, and the error messages.
- `tactics3d --intro-check` (and every `tactics3d --seed N` run, so `make samples` and the starter's `make smoke` too)
  plays the shipped intro at 60 fps to its end and checks that every event and cue fires once, the camera stays sane,
  and a skip fires only the hand-off.
- `tactics3d --shot F.ppm --intro SECONDS` renders one intro frame offscreen.
- `tests/test_cine_tracks.odin`: constant rail speed, dialogue lines timed from their length, clips and moves at any
  time, blend weights, everything fires once (also across seeks), the audio clock, the JSON round trip of the new
  tracks, and an export whose frames decode back.
- `stealth_yard --seed N` (`INTRO` and `FACE` lines): the intro to its end (every line, voice, clip, move and cue fired
  once, the hand-off once, the camera blended back) and skipped half way; then the talking faces (see
  [BLEND-SHAPES.md](BLEND-SHAPES.md)). `--shot F.ppm --view intro|talk --at SECONDS` renders one frame,
  `--cutscene F.vev` the whole intro.
