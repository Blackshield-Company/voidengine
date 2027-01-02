# AI Playtest Partner (design; engine groundwork built)

Status: the partner itself (sections 1 to 7) is **design only**. Its engine prerequisites are built: the state
snapshot, the input recorder with replay, the event trace, and the command layer. Section 8 lists them, section 9
is how a game uses them today. Not built: the annotate UI, the live link and MCP operations for it, the capability
manifest, frame capture for before / after clips, project memory, and anything that talks to a model.

## What it is

A shared playtest editor. You play the game in the editor; when something is wrong you pause,
point at it and leave a note. An optional AI partner reads that note, works out what happened,
checks its understanding with you, makes one visible and reversible edit, and replays the same
moment so you both can see whether the fix worked.

## 1. Annotate a moment

Pausing and pointing creates an **annotation**: your note plus a restorable checkpoint of the moment.

| Captured | Why |
|---|---|
| Camera pose (position, orientation, FOV, mode) | The AI sees what you saw |
| The object you pointed at and the object being used / interacted with | The subject of the note |
| Quest state (active quests, steps, flags) and world state (time of day, weather, entity states, inventories) | The context the bug lives in |
| The last ~10 s of input and simulation state | So the moment can be replayed, not just described |

The checkpoint is a deterministic snapshot at the start of the 10 s window plus the recorded input
for the window, so "restore" means re-running exactly what happened, up to the pause.

## 2. Investigate

The AI does not guess from the screenshot alone. It has two sources:

- **Event trace.** A timeline of what fired and when: triggers, quest step changes, scripted
  events, sounds, animation events, physics contacts. Each event records whether it was on screen
  (inside the camera frustum and not occluded) and whether it was within earshot (inside the audio
  attenuation range of the listener). "The generator started, but off screen and out of earshot"
  is a finding.
- **Capability manifest.** What is installed in this project and engine build (systems, components,
  editor commands, asset types), plus the reusable working sequences the project already contains
  (for example "how a lever powers a door" as it is actually wired in existing content).

When the operation the fix would need does not exist in the manifest, the AI says so and names
exactly where it got stuck ("there is no command to retarget a power link; I stopped at step 3,
after finding the breaker and the town lights"). It does not invent a workaround.

## 3. Confirm before editing

Before touching anything, the AI states its read back to you: what it thinks happened, why, and
what it intends to change. It attaches **reference clips**: short replays of the relevant span of
the checkpoint, and where helpful the matching working sequence from elsewhere in the project. You
confirm, correct, or stop it. No edit happens without that confirmation.

## 4. One edit, then replay

- The AI makes **one visible edit** through the **editor command layer**, the same layer the
  editor UI uses. Every edit is a command with undo, shows up in the editor's history, and is
  undoable by you like any other edit.
- It then **replays from the same checkpoint**. A vision model is given the same before and after
  frames (same camera, same timestamps) to judge whether the visible problem changed, alongside the
  event trace of the replay.
- Result: fixed, not fixed, or changed something else. Either way you see both runs and decide to
  keep or undo.

## 5. Project memory

Each pass's decisions (the note, the AI's read, your confirmation or correction, the edit, the
replay verdict, kept or undone) are written to **project memory** inside the project. Later passes
read it, so the partner learns the project's conventions and does not repeat rejected fixes.

## 6. Providers, privacy, integration

- **Pluggable providers:** a local model (Bonsai or Qwen4 on your own machine), Kimi, or the user's
  own API key for any compatible provider. The engine ships no model and no key.
- **Opt-in** and off by default. **No telemetry**: annotations, checkpoints, traces and project
  memory stay in the project unless the user sends them to a provider they chose.
- **MCP later:** because every action goes through the command layer, an MCP server can sit on the
  same layer later, so outside harnesses get the same commands with the same undo.

## 7. First slice

The smallest end-to-end pass:

1. Annotate one moment (note + checkpoint).
2. Inspect it (event trace + capability manifest, read confirmed with the user).
3. Make one reversible edit through the command layer.
4. Replay from the checkpoint and compare before/after frames.

**Test case: a "restore power to the town" quest.** For example, the player throws the breaker,
the quest step completes, but the town lights stay off; or the lights come on, but the cue fires off
screen and out of earshot, so the player never notices. The partner should find the broken or
unseen link in the trace, confirm, fix it with one undoable edit (relink the power target, or move
the cue on screen), and replay to show the lights coming on.

## 8. Engine prerequisites

| Prerequisite | Needed for | Status |
|---|---|---|
| **Deterministic snapshot** (save/restore full sim state, bit-for-bit replay) | Checkpoints and replay | built, per game: `state_snapshot.odin`, the `*_write` procs, `Playtest_Sim` |
| **Input recorder** (ring buffer of the last ~10 s of input, replayable) | The 10 s window | built: `playtest_rec.odin`, `playtest_run.odin` |
| **Event trace bus** (timestamped events with on-screen and within-earshot flags) | Investigation | built: `playtest_trace.odin` |
| **Command layer with undo** (all editor edits as commands, history, undo/redo) | Safe, visible edits; MCP later | built: `editor_cmd.odin` |

Each is useful on its own (bug reports, replays, editor undo) and should land as engine work before
the AI partner itself.

## 9. What is built, and how a game uses it

The checkpoint of section 1 is a `Playtest_Clip`: a snapshot from the start of the window, the input of every tick
since, the state's hash after each of those ticks, and the event trace. It stands on its own and saves to a
checksummed file.

**Decision.** One recorder, extended, on the contract the engine already had. A game that can roll back can already
save, load and step from per-tick input, so `Playtest_Sim` is the shape of `Rollback_Callbacks` (`rollback.odin`)
over `Input_Frame` (`sim_replay.odin`), and the bytes are `serialize.odin`'s. Commands reuse lockstep's blob
encoding. The flags reuse `audio_attenuation`, `R3D_Frustum` and `Audio_Occlusion_Proc`. Not reused:
`net_snapshot.odin` (quantised for the wire, so not exact) and `Rollback_Session` itself (a 16-tick reach and
prediction, neither of which fits a 10 s window).

```odin
sim := ve.Playtest_Sim{user = g, save = my_save, load = my_load, step = my_step, trace = my_trace}
ve.playtest_run_init(&g.play, sim)                       // 10 s at 60 Hz, a snapshot each second

ve.playtest_run_tick(&g.play, frame)                     // each tick, instead of calling the step yourself
ve.playtest_run_command(&g.play, bytes)                  // a change from outside the step, before the next tick
ve.playtest_run_cut(&g.play)                             // the state jumped: a save was loaded, a round began

clip, ok := ve.playtest_run_checkpoint(&g.play, "the door never opened", point)
report := ve.playtest_run_restore(&g.play, &clip)        // the running game re-runs it and plays on from there
report = ve.playtest_replay(&clip, sim)                  // or any other instance of the game
fmt.print(ve.playtest_trace_text(clip.events[:], clip.start_tick))
```

- **Snapshot.** `save` appends everything the step reads. `ser_write_state` writes a whole struct by its type
  (dynamic arrays included) and names any field it cannot capture; `r3d_bodies_write_state` and `p2d_write_state` do
  the 3D and 2D physics worlds with the solver's memory; the rest have their own `*_write` procs (controller,
  health, attack, abilities, quests, inventory, dialogue, voxels, streamed worlds).
- **Input.** The step sees one `Input_Frame` per tick (32 buttons, 4 quantised axes) and the tick's commands, and
  nothing else. Step the live game from the frame, not from the raw stick, or the replay will differ. Anything a
  menu or panel changes in the simulation is a command. One queued from inside the step is for the tick after.
- **Trace.** `trace` runs after each step: set `r.view` from the camera, call `playtest_trace` for the game's own
  events and the taps for quests, triggers, contacts, animation graphs and sequences. It only reads the state. The
  camera must be in the snapshot, or the on-screen flags of a replay will differ.
- **Report.** `ok`, or the first tick whose state differed (`diverged_tick`) and the first trace event that did
  (`event_diff`). After an edit these say where the replay went another way. `Playtest_Player` runs a clip one tick
  at a time, for drawing it. A clip whose snapshot does not load (`loaded = false`) leaves a game restored with
  `playtest_run_restore` as it was, history included.

The topdown starter does all of this (`examples/topdown_rpg/playtest.odin`); `topdown_rpg --seed N` proves it
through the real input path, and `tests/test_playtest_run.odin` does so for physics, with a small "restore power"
station whose generator starts off screen and out of earshot.

**Limits.**

- The game decides what is in the snapshot. A field left out of `save` is not in the hash either: it shows only
  when it changes something that is, or an event. Reload the clip in a fresh instance to catch it.
- A clip needs the build, level and data it was recorded with. It carries no version of them. What `ser_write_state`
  wrote is refused when the type has changed (a field, enum value or union variant added, renamed or moved).
- A change that is neither a command nor a `playtest_run_cut` is noticed at the next snapshot (`cuts` goes up), not at
  once. A checkpoint taken in between does not replay, and its report names the tick.
- `Ent_World` / `Ecs_World` have no whole-world writer (pools keyed by type id, names in an arena). `ser_write_state`
  also refuses crowds, ragdolls, 3D vehicles, flight craft, horses and rides, fracture worlds, animation graphs,
  sequence players and tweens, for a pointer, proc or string inside; a game that has them in its simulation writes
  their moving fields itself. Cloth, 2D vehicles, water, weather, behaviour tree instances, perception memory,
  cameras and `Rng` go through as they are.
- Maps are refused: Odin's map order depends on the allocation, so a step that walks one is not deterministic.
- Audio playback, music, particles, tweens and other presentation are not restored. Sounds are in the trace because
  the game says which event plays which sound, not because the mixer was recorded.
- 3D contacts come from the solver's warm-start memory: boxes, capsules, hulls and spheres touching those. Sphere
  against sphere or level is not listed.
- Floating point is exact on one build and machine type. Between platforms it is not promised.
- Hashing costs one `save` per tick; `hash_ticks = false` hashes only the tick before each snapshot, for large states.
  The replay then compares the state there and the trace everywhere; `hashed` in the report counts the states compared.
  Such a clip has no `end_hash` (0) unless its last tick was one of those.
