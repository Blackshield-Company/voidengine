## Playing Topple

A launcher faces a concrete stand piled with wooden crates, logs and orange target blocks. Aim, hold fire to
charge the power meter, let go to launch a heavy iron ball. After each shot the pile settles (everything asleep,
or four seconds), then the targets are counted.

- **Loop:** Title -> level 1 -> 2 -> 3 -> result screen (Play again / Title / Quit). Esc / pad Start pauses.
- **Win:** knock every target of a level down (below the top of its stand, its centre off the stand's
  footprint, or a statue toppled) to clear it; clear all four levels (The tower, Over the wall, The ledge, The
  gate yard) to win.
- **The gate yard** (genre Phase 4 physics): two convex-hull rocks on a hinged seesaw, a statue built as one
  compound body (two boxes and a sphere) behind a wooden gate on a hinge, and a pit behind the stand: a trigger
  zone that lights up when a target falls in.
- **Lose:** four shots a level; out of shots with a target still standing ends the run.
- **HUD:** level, shots left, targets standing, the power meter and the arc the ball will fly at this power.

| Action | Keyboard / mouse | Pad |
|---|---|---|
| Aim (left / right / up / down) | A D W S or the arrow keys; hold right mouse and move the mouse | either stick, D-pad |
| Charge / launch | hold Space or left mouse, let go | hold right trigger or A, let go |
| Restart the level | R | Y |
| Orbit the view | Q / E | shoulders |
| Pause | Esc | Start |

Every action is rebindable on the Controls page (also the menu keys); settings and bindings are saved in this
game's per-user data folder.

Command line:

    physics3d                     play in a window
    physics3d --seed N            headless: the rigid-body checks on the demo scene and the scripted input check
                                  (a scripted player clears all levels, Play again, a weak player runs out of
                                  shots, back to Title), each twice for identical hashes; exit 1 on a failure
    physics3d --input-check       only the scripted input check
    physics3d --check             only the rigid-body checks (stacks sleep, the tower falls, nothing sinks, reruns match)
    physics3d --shot F.ppm [--size WxH] [--menu title|pause|settings|controls] [--result win|lose|draw]
    physics3d --shot F.ppm --at SECONDS   the rigid-body demo scene at that time
    physics3d --lab hulls|joints|trigger|ccd [--shot F.ppm --at SECONDS]   the rigid-body lab: convex hulls and
                                  compounds; hinges, a slider, motors and ball joints with cones; a trigger zone
                                  with its enter / stay / exit log; continuous collision at 200 m/s
    physics3d --lab-check         headless: every lab scene twice (the stack sleeps, joints hold their limits and
                                  motor speeds, trigger counts, the swept ball stops at the wall), reruns identical

Gaps: four hand-built levels and no level select or saved progress; the launcher and the stands are boxes and a
capsule; no score beyond shots and time; the camera does not follow the ball, it cuts to a fixed view of the stand
while a shot lands.
