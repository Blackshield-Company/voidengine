# AI Playtest Partner (design, later milestone)

Status: approved as a later milestone. Design only; nothing here is built yet.
Depends on the engine prerequisites listed at the end.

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

| Prerequisite | Needed for |
|---|---|
| **Deterministic snapshot** (save/restore full sim state, bit-for-bit replay) | Checkpoints and replay |
| **Input recorder** (ring buffer of the last ~10 s of input, replayable) | The 10 s window |
| **Event trace bus** (timestamped events with on-screen and within-earshot flags) | Investigation |
| **Command layer with undo** (all editor edits as commands, history, undo/redo) | Safe, visible edits; MCP later |

Each is useful on its own (bug reports, replays, editor undo) and should land as engine work before
the AI partner itself.
