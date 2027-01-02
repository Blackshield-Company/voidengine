# Void Engine editor roadmap

Goal: the editor Odin developers reach for. Fast to open, honest about what it does, every change undoable,
scriptable through the same layer the UI uses, and game code that reloads without losing the running state.

## Audit (3D-5)

What exists:

| Piece | State |
|---|---|
| `studio/` (Tauri 2 + React/TypeScript/Vite, ~200 lines of UI, ~200 lines of Rust) | A project launcher: pick a folder, list `examples/`, run `make check / test / all / shared / clean` and an example, show stdout/stderr. No scene view, inspector, hierarchy, asset browser, console filtering, undo or engine connection. |
| Engine hot reload (`engine.odin`) | Polls `game.so` mtime, copies to a temp path, loads the new library before unloading the old one (safe on a half-written file). Until 3D-5 it always called old `shutdown` + new `init`, so every reload lost the game state. |
| Engine scene model (`engine.odin` Scene/Entity) | Entities with a `typeid -> rawptr` component map. No stable serialisable property model, no reflection, nothing an inspector can enumerate generically. |
| 3D tooling in examples | Debug/shot/bench modes in templar_valley (`--shots`, `--onfoot-shots`, `--leg-shots`, `--bench*`, `--fixture`), deterministic sim routes with CSV telemetry. These are the seeds of playtest replay. |
| Command/undo layer | none before 3D-5 |
| Plugin system | none before 3D-5 |

Box limits (3D-5): `studio/node_modules` was absent and network installs were off, so the TypeScript side could not be
type-checked then. Since the Editor MVP pass the studio is built (`npm ci && npm run build`, `cargo check`) as part of the gate.

Gaps versus Godot / Unity / Unreal, by how much they hurt:

1. **No undo anywhere.** Every serious editor's first invariant. (Foundation landed, below.)
2. **No scene view or inspector.** Godot's 2D/3D viewport + inspector is the baseline expectation.
3. **No live link to the running game.** Unity/Unreal play-in-editor; Godot's remote scene tree.
4. **No asset pipeline UI** (import settings and reimport on change have their protocol ops, not their panels; dependency
   view).
5. **No extension story.** Godot EditorPlugin / Unity packages / Unreal plugins. (Manifest landed, below.)
6. **Hot reload loses state.** Unreal Live Coding and Unity domain reload keep the editor state; Odin's
   strength here is that a game's state can be one plain struct. (Contract landed, below.)
7. Console: no filtering, no clickable `file(line:col)` errors.

## Foundation landed in 3D-5

### Command layer (`src/core/editor_cmd.odin`, tests in `tests/test_editor_cmd.odin`)

Why in the engine (Odin) rather than TypeScript: the engine is where the document will live once the scene view and
play-in-editor exist, scripts and tests are Odin, and an MCP server or the playtest partner can call the same procs over a thin
IPC without trusting UI code. The studio will be a client: it sends wire-format commands and renders state.

- `Ed_Editor` holds the document (nodes with parent ids, transform and typed properties `bool | i64 | f64 | string |
  [3]f32`; an asset table) and a linear history.
- Every edit is an `Ed_Cmd` applied with `ed_apply`: `Create_Node`, `Delete_Node` (whole subtree), `Reparent` (cycle
  checked), `Rename`, `Set_Transform`, `Set_Prop` (nil value removes), `Asset_Add`, `Asset_Remove`, `Asset_Rename`.
  Refused edits are not recorded and set `e.error` to a readable reason.
- `ed_undo` / `ed_redo`, `ed_undo_label` / `ed_redo_label` for menu text; a new edit drops the redo branch.
- **Merge:** continuous edits pass the same non-zero `merge_key` (one per drag/slider gesture); they collapse into a
  single step that undoes to the value before the gesture. `ed_commit_merge` ends the gesture (mouse-up).
- **Groups:** `ed_begin_group(label)` / `ed_end_group` make one undo step of many commands (e.g. "Build camp").
- **Stable ids:** delete marks nodes dead, so undo revives the same ids and logs stay valid.
- **Serialization:** `ed_cmd_to_json` / `ed_cmd_from_json` (flat wire struct, one JSON object per command) and
  `ed_replay`. A listener (`e.listener`) sees every Apply/Undo/Redo, which is where logging, UI refresh and the
  future IPC/MCP bridge attach.

Landed since: selection as editor state, command metadata (`Ed_Entry.issuer`) and history persistence per project
(`editor_history.odin`). Next on this layer: a binding to the 3D example's real data (props,
look preset) so templar_valley can be edited live.

### Hot reload contract (`engine.odin`, `tests/test_hot_reload.odin`)

1. Build game code as a shared library (`make shared` builds `src/core`; a game adds its own `-build-mode:shared`
   target) and set `EngineConfig.enable_hot_reload` + `game_so_path`.
2. Keep **all** game state in one struct allocated by the host and stored in `engine.user_data`.
3. Export `game_memory_size() -> int` (`size_of(Game)`) and `game_hot_reloaded(^Engine)` (re-bind anything that held
   procedure pointers into the old library: callbacks, vtables).
4. On a file change the engine loads the new library first. If both libraries export the hooks and the size matches,
   it keeps `user_data` and calls `game_hot_reloaded`; otherwise it shuts the old code down and calls `init` on the
   new one (a changed struct layout would read garbage).

Next: a `game_memory_version()` hash of the state layout (size alone misses reorders), a file watcher in the studio
that rebuilds the library on save, and an "F5 = reload" key in debug builds.

### Plugin manifest (`src/core/editor_plugin.odin`, example `examples/plugins/templar_tools.plugin.json`)

```json
{
  "format": 1, "name": "templar_tools", "version": "0.1.0", "description": "...", "engine": "3d-5",
  "entry": "templar_tools.so",
  "commands":    [{"id": "templar.scatter_props", "label": "...", "shortcut": "Ctrl+Shift+S", "undoable": true}],
  "tools":       [{"id": "templar.tool.scatter", "label": "Scatter", "command": "templar.scatter_props"}],
  "asset_types": [{"kind": "model", "extensions": [".glb", ".gltf"], "importer": "templar.import_glb",
                   "settings": [{"name": "scale", "type": "float", "default": 1, "min": 0.001, "max": 1000}]}],
  "panels":      [{"id": "templar.panel.look", "title": "Look", "dock": "right"}]
}
```

`ed_plugin_load` parses (JSON5: comments and trailing commas allowed) and validates, returning every problem as one
readable line: id syntax (lowercase, digits, `_`, `.`), duplicates across commands/tools/panels, tools and importers
naming undeclared commands, extensions (lowercase, leading dot), dock (`left|right|bottom|center|float`). Plugins edit
only through the command layer (`undoable: true` is the default expectation), so plugin edits are undoable like any
other.

## Decision (Editor MVP): the Odin command layer is authoritative

The studio does not keep its own copy of the scene. The document, its undo history, merge keys, groups and
validation live in `src/core/editor_cmd.odin`; `src/core/editor_proto.odin` exposes them as a JSON line protocol
([EDITOR-PROTOCOL.md](EDITOR-PROTOCOL.md)) and `tools/edserver` is the small headless process that speaks it on
stdin/stdout. The Tauri side owns that process and forwards requests; the React side renders snapshots and sends
commands. TypeScript never mutates document state.

Why:

- **One undo history for everyone.** UI, scripts, plugins and the playtest partner issue the same `Ed_Cmd`s
  through one `ed_apply`; a second document in TypeScript would need its own undo and would drift.
- **Testable without a window.** The protocol is a pure proc (one line in, lines out), covered by
  `tests/test_editor_proto.odin` in `make test`; no browser or Tauri needed to prove undo/redo/save/load.
- **Same transport for later milestones.** E-2 (live link) points the same messages at a running game instead of
  edserver; an MCP bridge or the partner can sit on the same op set.
- **Crash isolation and hot rebuilds.** edserver is a separate process: the studio restarts it if it dies, and
  rebuilding the engine does not tear down the UI.
- Cost: every edit is an IPC round trip (sub-millisecond on a pipe) and the UI re-reads snapshots after events.
  Fine for scenes of thousands of nodes; incremental events (`cmd` on each event) are there when it is not.

## Milestones

| # | Milestone | Contents | Done when | Status |
|---|---|---|---|---|
| E-0 | Foundation | command layer, hot reload contract, plugin manifest | **landed 3D-5** | landed |
| E-1 | Studio shell | panels (hierarchy, inspector, console, viewport placeholder), undo/redo UI and Ctrl+Z / Ctrl+Shift+Z, shortcut map, readable build errors with clickable `file(line:col)` | studio builds on a machine with deps; undo label shown in the Edit menu | **landed (Editor MVP)** |
| E-2 | Live link | the game runs with an editor socket; studio sends wire-format commands, receives listener events; inspector edits a running templar_valley (look preset, props) | edit sun/fog live, undo it live | **landed (Phase A)**: `Ed_Link` (editor_link.odin, loopback TCP test), templar_valley `--editor-link` binds the look preset (Look node), studio Play with live link / Attach; checked live: exposure edit visible in the running frame, sun edit undone live. Props bound too: a `Buildings` node with one transform node per building (1055); `set_transform` moves the building in the running game, undo moves it back (checked live). The binding is the history baseline (`ed_clear_history`), so undo cannot unbind. **Scene-view mirror (engine-next):** the whole running scene is in the document (Terrain, Sun, Camera, Characters, 34,879 instanced props as 2,307 per-cell aggregate nodes, Grass; 3,373 nodes), live nodes follow the game through history-free `mirror_sync`, aggregate edits move every member with undo, `query` / host ops (`stats`, `screenshot`); studio patches live nodes every 0.5 s, draws bounds boxes with editor LOD, collapses big groups (EDITOR-PROTOCOL.md "Scene mirror") |
| E-3 | Scene view | embedded viewport (the game's own renderer), selection, transform gizmo with merge keys, grid/snapping | drag a prop, one undo step reverts it | partly: canvas view of the document, select, ground-plane drag as one undo step, grid, snap; on-demand engine frame. Embedded live renderer and rotate/scale gizmos left |
| E-4 | Assets | asset browser, import settings, reimport on change, plugin `asset_types` importers | drop a .glb, it appears and is undoable | partly: browser by plugin `asset_types` + common extensions, Add/Remove undoable via `asset_add`/`asset_remove`. Engine side of the rest is done: typed import settings per asset (`asset_types[].settings`, `asset_settings` / `asset_set`), `asset_import` and `asset_reimport` as one undo step each, `asset_sources` reports changed, missing and damaged files (`editor_assets.odin`, `editor_asset_source.odin`; EDITOR-PROTOCOL.md "Import settings"). Studio's side left: drop a file, a settings box, the changed mark |
| E-5 | Hot reload loop | studio watches sources, rebuilds the game library, engine reloads with state preserved | edit a gait constant, keep riding | partly: play-in-editor, source watch (mtime polling), rebuild + restart. State-preserving reload of a game library works from a terminal (`make hot` + `make game.so` in the 3D template and Dusk Chapel, docs/HOT-RELOAD.md); Studio still rebuilds and restarts instead of rebuilding `game.so` |
| E-6 | Plugins | load `*.plugin.json` from the project, register commands/tools/panels, run their entry | templar_tools scatter works with undo | done for commands: manifests loaded and validated through edserver; palette commands run the plugin's library in edserver (`plugin_run`, src/plugin_sdk, docs/EDITOR-PLUGINS.md), one undo step each, failures undone, reloaded when rebuilt; asset importers ask for the file. `make plugin-check` scatters, paints a road, sets a look and imports with the example `templar_tools`. Plugin panels left |
| E-7 | Playtest recorder | deterministic snapshot, input ring buffer (~10 s), event trace bus with on-screen / within-earshot flags, annotations (pause, point, note) | an annotation restores and replays the same 10 s bit-for-bit | partly (Phase A): engine side in `src/core/playtest_rec.odin` (input ring, periodic state snapshots, event trace with on-screen / earshot flags, annotations cut a self-contained clip that restores and replays bit-for-bit, checksummed save/load; tests/test_playtest_rec.odin). The on-foot controller is recordable: `r3d_kcc_write_state` / `r3d_kcc_read_state`, and tests/test_playtest_kcc.odin records a capsule run over a stair, a wall and jumps, then replays the annotated clip bit for bit (also after save/load; a changed stick value breaks it). `playtest_run.odin` wires it round a game's step (commands, per-tick hashes, checkpoint of the whole window, restore in the running game), `playtest_trace.odin` computes the flags and reads quests, triggers, contacts, animation and sequences, `state_snapshot.odin` captures state by type and both physics worlds; the topdown starter uses all of it (docs/AI-PLAYTEST-PARTNER.md section 9). Live link / MCP operations, templar_valley's own state and the studio's annotate/replay UI left |
| E-9 | Components, kinds, render settings (handoff) | typed component schemas for every engine system on nodes, New Project for every `make new` kind with a scene the editor opens, a render-settings panel the 3D starters read | every kind made, opened, a node of each component placed / edited / undone, saved and reloaded headless (`make editor-check`) | **landed (handoff pass)**: 42 components in 15 categories (`src/core/editor_components.odin`, ops `components`, `component_add` / `_set` / `_remove`, `kinds`, `kind_scene`), Inspector component boxes, File > New project (all 44 kinds through `tools/new-game.sh`), `templates/scenes/<kind>.vscene.json`, a Render tab over the Render and Environment nodes read by every 3D starter through `ve.render_settings_load_args` and `ve.Scene_Gfx` (probe GI, live reflections, auto quality), game folders as projects (Play = `make build` + `./game`, Engine frame offscreen), Studio in a browser (`tools/studio-web.py`). Components are data the game reads; the starters build their systems from code (KNOWN-GAPS) |
| E-10 | Level tab | block out a level with snapped pieces, sculpt terrain, stage a layout from a typed request (LEVEL-TOOLS.md) | draw, move, resize, duplicate, paint and undo each; the scene saves and loads the same | done; the 3D starters build the pieces and terrain at start-up (`scene_level.odin`); open: live reload of a level in a running game |
| E-8 | AI playtest partner (own milestone) | see below | the "restore power to the town" test case passes end to end | not started; command-layer hooks ready (`issuer` on every request/event) |

### Landed in the Editor MVP pass

- `src/core/editor_proto.odin` + `tools/edserver` (`make edserver`; `make check` covers it), spec in
  [EDITOR-PROTOCOL.md](EDITOR-PROTOCOL.md), tests in `tests/test_editor_proto.odin`.
- Selection as editor state (`select`, not undoable, pruned when nodes die); command metadata via `issuer`
  (`ui`/`script`/`plugin`/`partner`) on requests and events, recorded per history step (`undo_issuer`/`redo_issuer`).
- Undo history per project: undo and redo survive closing and reopening (`src/core/editor_history.odin`,
  `.voidengine/history/`, git-ignored; EDITOR-PROTOCOL.md "Undo history"). The issuer of each step lives in
  `Ed_Editor`. A scene changed outside the editor, or a damaged file, opens without a history.
- Scene files: `*.vscene.json` save/load (validated, ids preserved, atomic write).
- Studio (`studio/`): see `studio/README.md` for the panel list, shortcuts and the play / hot reload loop.

### Left (next passes)

- An embedded live viewport (the engine frame today is an on-demand `--shots` render, which opens the game's
  window for a moment), gizmos for rotation/scale, multi-select drag (the commands are there: `set_transforms` moves,
  turns or scales a selection as one undo step, `transform_about` turns and scales it around a shared pivot; the
  studio's canvas does not send them yet).
- Studio's side of import settings and reimport (E-4; the ops are there), state-preserving game-library reload (E-5).
- Starters that build their actors and systems from the components in `scenes/main.vscene.json` (today they
  read the render and environment components only), a live Render tab on an attached game (E-9).

## E-8: the AI built into the editor

Extends `docs/AI-PLAYTEST-PARTNER.md` (the design of record); nothing here changes it.

- **No MCP required.** The partner calls the command layer in process. An MCP server can sit on the same layer
  later (E-2's wire format is already the transport), so outside harnesses get the same commands and the same undo.
- **One visible, reversible edit at a time**, always through `ed_apply`, labelled as issued by the partner in the
  history, undoable by the user like any other step.
- **Pluggable providers:** local (Bonsai or Qwen4 on the user's machine), Kimi, or the user's own API key. The engine
  ships no model and no key. **Opt-in, off by default, no telemetry**: annotations, checkpoints, traces and project
  memory stay in the project unless the user sends them to a provider they chose.
- **Playtest flow:** pause the game, point at something, leave a note. The annotation carries the camera pose, the
  pointed object (and the object in use), quest and world state, and the last ~10 s of input and simulation
  (deterministic checkpoint + input ring buffer). The partner reads the event trace (with on-screen and
  within-earshot flags) and the capability manifest (installed systems, editor commands, asset types, and plugin
  manifests from E-6), **states its read and plan to the user and waits for confirmation before editing**, makes ONE
  edit through the command layer, then replays from the same checkpoint and compares before/after frames (same camera,
  same timestamps) plus the replay's trace. The user keeps or undoes.
- **Project memory:** each pass's note, read, confirmation/correction, edit, verdict and keep/undo decision is stored
  in the project and read by later passes.

AI features stay roadmap-only until these engine prerequisites land cleanly, in this build order:

1. Command layer with undo — **landed (E-0)**.
2. Deterministic snapshot of the full sim state (save/restore, bit-for-bit). **Engine side landed**; what follows
   is what templar_valley still needs. The on-foot routes are already
   deterministic per step (`test_onfoot_route_is_deterministic`); a snapshot needs the KCC, ride, horse keeper,
   animation controllers and RNG state captured as one value.
3. Input recorder (**landed**, `playtest_run.odin`; templar_valley not wired): ring buffer of the last ~10 s of per-tick input, replayable through the same step function
   (`step_with_ride` already takes all input as arguments, which makes this cheap for templar_valley).
4. Event trace bus with on-screen (frustum + occlusion) and within-earshot (audio attenuation) flags. **Landed**
   (`playtest_trace.odin`).
5. Annotations (E-7), then the capability manifest (commands + plugin manifests + asset types), then E-8.
