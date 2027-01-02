# VoidEngine Studio

A Tauri v2 + React desktop editor for games made with **VoidEngine**.

## How it is built

The scene document is not kept in TypeScript. It lives in the engine's command layer
(`src/core/editor_cmd.odin`), served by `edserver` (`tools/edserver`, `make edserver`) as JSON lines on
stdin/stdout. The Tauri backend owns that process; the React front end sends commands and re-reads
snapshots after every event. Every edit (from a panel, a drag, the palette) is a command, so every edit is
undoable and the same history is available to scripts and tests. Protocol: `docs/EDITOR-PROTOCOL.md`;
TypeScript mirror: `src/protocol.ts`.

```
React panels ──invoke──▶ Tauri (src-tauri/src/edserver.rs) ──stdin──▶ edserver (Odin, authoritative)
      ▲                                   │                                   │
      └──── ed-event / snapshot ◀─────────┴────────────── stdout ◀────────────┘
```

## Panels

- **Menu bar**: File (New, Open, Save, Save As, Restart document server), Edit (Undo "label", Redo
  "label", Rename, Delete, Select none, Create node), View, Play, Build, Tools.
- **Toolbar**: project and example, Play / Stop, Rebuild + restart, Hot reload, and the launcher's
  `make check / test / all / shared / clean` (output streams to the console).
- **Hierarchy**: tree from parent ids. + Node, + Child, Rename (F2 or double click), Delete, Unparent;
  drag a row onto another to reparent (cycles are refused by the command layer and reported).
- **Prefabs**: *Prefab* (Hierarchy) turns the selected subtree into `prefabs/NAME.vprefab.json` and replaces it
  with an instance; *Place* on a `.vprefab.json` in Assets adds an instance at the root. Instances carry a `⧉`
  badge (with the override count; red when the prefab cannot be read); the prefab's own nodes show greyed under
  them and select the instance when clicked (in the scene view too, drawn in violet). The Inspector's Prefab box
  lists the prefab's props (root and nodes, merged); editing one sets an override on the instance (highlighted,
  ↺ reverts it); *Apply to prefab*, *Revert all* and *Unpack* are one undo step each. Open a game folder (one with
  a Makefile) as the project so scene and prefab paths match what the game reads; its `make edserver` builds the
  document server there.
- **Inspector**: name, transform (drag a field's axis label to scrub, or type a value), typed properties
  (bool, int, float, string, vec3), add and remove properties. A scrub is one undo step (one `merge_key` per
  gesture, `commit_merge` on release).
- **Components**: the Inspector shows each engine system on the node as a box (src/core/editor_components.odin,
  44 components: game flow, health, abilities, inventory, crafting, dialogue, AI behaviour, perception,
  navigation, rigid bodies and joints 2D / 3D, vehicles, flight, character controller, animator, cinematic
  sequence, cameras, time of day, weather, sky and look, lights, procgen, render settings, instanced batches,
  crowd, formation, net session, lobby, world stream and cells, water, voxel world, destructible, mods, script,
  sound emitter, sprite, tilemap, blockout, terrain). Fields come from the schema (checkbox, number with scrub, choice list, text,
  vec3); the document server checks type, range and choices. *Add component…* lists them by category; ✕ removes
  one. *Edit > Place component node…* adds a node with one component. Add, remove and each edit are one undo
  step. The tooltip on a component's title names the engine source and the doc.
- **Render** (right tab): the scene's render settings (quality preset Auto / Performance … Ultra with the
  governor's min and max, probe GI, reflection probe, shadows, exposure and auto exposure, bloom, tone map, AO,
  saturation, vignette, the cinematic path, instancing, GPU culling, the stats readout) and environment (sky and
  look, sun, fog, time of day, weather). Undoable, saved with the scene; the 3D starters read them at start.
  Attached to a running game that answers `stats`, the live numbers show below.
- **New project** (File > New project…): every kind `make new` makes (templates, 2D and 3D starters; online ones
  marked), a name, a title and a folder (default next to the engine). Creates the game with
  `tools/new-game.sh` (the `make new` code path), then opens it with its `scenes/main.vscene.json`.
- **Scene view**: a canvas drawing of the document (grid, nodes as boxes, parent links) with a perspective or
  top camera. Click to select (Shift adds), drag a selected node to move it on its ground plane as one undo
  step, optional 0.5 m snap. Right drag orbits (pans in top view), Shift+right drag pans, wheel zooms.
- **Level** (centre tab): the scene view as a level tool, with its tools on the right. Draw boxes, walls, floors,
  ramps and stairs on a snap grid; move, lift, resize and duplicate them; add a terrain and paint it (raise, lower,
  smooth, flatten); or type a layout and preview it before applying. Plugin commands show under *More tools*.
  [docs/LEVEL-TOOLS.md](../docs/LEVEL-TOOLS.md).
- **Live scene mirror**: attached to a running game (Play > Play with live link, or Attach), the hierarchy holds
  the game's whole scene: terrain, sun, camera, characters, buildings and the instanced props as per-cell
  aggregates (`×N` badge; groups over 24 children start collapsed). Live nodes (camera, rider) follow the game
  through `mirror_sync` every 0.5 s without touching undo; selecting shows the real properties; moving a building
  or an aggregate moves it in the running game with undo. Nodes with `bounds_min/max` draw as boxes; boxes under
  ~2.5 px draw as dots and only the selection and large nodes get labels, so 3k+ nodes stay cheap. *Frame all*
  fits the scene.
- **Scripted startup**: `voidengine-studio --project DIR --attach PORT --select NAME [--tab scene|level|engine] [--panel inspector|render|new_project]` opens
  DIR, attaches to `127.0.0.1:PORT` and selects (and frames) the first node named NAME, for unattended captures;
  `--scene PATH` instead of `--attach` loads a project-relative scene into the offline document.
- **Agent** (bottom tab, opt-in, off by default, no telemetry): an assistant for the open document, offline or a
  live game. Providers: Anthropic-compatible (Messages API), OpenAI-compatible (Chat Completions: OpenAI, Kimi,
  OpenRouter, vLLM, LM Studio, llama.cpp server ...) or a local endpoint (`http://127.0.0.1:PORT/v1`, no key).
  You give the **name** of the environment variable that holds the key (e.g. `ANTHROPIC_API_KEY`); the key is
  read at request time by the Rust side, passed to the system `curl` on stdin (never in argv), and never stored,
  logged or shown. Settings (provider, URL, model, variable name) live in the webview's local storage. The model
  can only call `propose_edits` (wire commands; `-1` targets the first node it creates); every proposal is shown
  as a before → after diff with **Accept** / **Reject**, and Accept applies it through the command layer as one
  undo step issued by `partner` (a refused batch is rolled back). `tools/agent_mock_endpoint.py` is a scripted
  local endpoint for demos and checks; scripted startup: `--agent-provider local --agent-url URL --agent-model M
  --agent-prompt TEXT`.
- **Engine frame**: renders the real engine view with the example's `--shots DIR --size WxH` mode (templar
  valley) and shows the result. The game opens its own window for the frames it renders, so this runs only
  when you press the button. In a game folder (a 3D starter) it renders one frame offscreen (no window) with
  `--shot FILE --size WxH` (with `--seed 1` when the game reads it), using the scene's render settings.
- **Assets**: project files by the plugins' `asset_types` and common extensions; *Add to project* /
  *Remove* go through `asset_add` / `asset_remove`.
- **Console**: build, play, edserver and studio output; filter by text, source and errors; `file(line:col)`
  references are links that open the file (`$VOIDENGINE_EDITOR`, else `code -g`, else `xdg-open`).
- **Plugins**: `*.plugin.json` from `examples/plugins` (and `plugins/` if the project has one), with commands,
  tools, panels, asset types and every validation problem. Plugin commands are listed in the command palette;
  running a plugin's code (`entry`) is milestone E-6 and not done yet.

## Shortcuts

| Key | Action |
|---|---|
| Ctrl+Z | Undo |
| Ctrl+Shift+Z, Ctrl+Y | Redo |
| Delete | Delete the selection (several nodes = one undo step) |
| Ctrl+D | Duplicate the selection |
| F2 | Rename the selected node |
| Esc | Select none |
| Ctrl+S | Save (asks for a path the first time) |
| F5 / Shift+F5 | Play / Stop |
| Ctrl+P | Command palette |
| V B W F R T, 1 2 3 4 | Level tab: its tools (docs/LEVEL-TOOLS.md) |

Inside text fields, Ctrl+Z and Delete edit the text; Ctrl+S, F5 and Ctrl+P still work.

## Play-in-editor and hot reload

*Play* runs `make <example>` and then `./<example>` in the project, streaming its output to the console;
*Stop* kills it. *Hot reload* watches `src/` and `examples/<example>/` (source files, assets skipped, mtimes
polled once a second); a change rebuilds the example and, if it is running, restarts it. Keeping the game's
state across a reload needs the game built as a library per the engine's hot reload contract
(`docs/EDITOR-ROADMAP.md`, E-5); the examples are not yet, so today it is rebuild + restart.

## Development

```bash
cd studio
npm ci                 # from the lockfile
npm run build          # type-check and bundle the front end
cd src-tauri && cargo check
npm run tauri:dev      # opens the desktop window
```

`make edserver` in the project builds the document server; the studio also builds it on start when the
binary is missing or older than its sources.

## Build release

```bash
cd studio
npm run tauri:build
```

The bundle is written to `src-tauri/target/release/bundle/` (on Linux a `.deb` and an `.rpm`; the executable itself
is `src-tauri/target/release/voidengine-studio` and runs from there). Checked on Arch with Tauri 2.13: `npm ci`,
`npm run tauri:build`, then the release executable started in a headless nested KWin session finds the engine,
builds `edserver` and shows "document server ok".

## Game projects

A folder made by `make new` / New project (a Makefile with `NAME := game`, no engine sources) is a game project:
the toolbar's example is the game, *Play* runs `make build` and `./game`, *Hot reload* watches the game's own
sources, the document server is the game's `make edserver` (the engine's `tools/edserver`), and the scene it
opens is `scenes/main.vscene.json`. The kind scenes are made by the engine (`make kind-scenes`).

## In a browser (no desktop build)

```bash
cd studio && npm run build && cd ..
python3 tools/studio-web.py --project ../my_game        # http://127.0.0.1:47900/
```

`tools/studio-web.py` serves the built front end and answers the same commands over HTTP on 127.0.0.1 (the
document server, New project, Play and Engine frame, both offscreen). The folder picker, the live link, opening
a source file and the agent need the desktop build. The scripted startup flags are the same (`--scene`,
`--select`, `--tab`, `--panel`), so headless captures work with `chromium --headless --screenshot`.

## Projects

The studio opens the engine it belongs to first: `$VOIDENGINE` if set, else the first folder with the engine
signature (`src/core/` + `examples/` + `Makefile`) at or above the working folder (`npm run tauri:dev` from
`studio/`) or above the executable (`src-tauri/target/release/`). It also lists projects under `~/Projects/*/*`
(and `~/projects/*/*`) by that signature. *Open…* adds any other project folder; `--project DIR` opens one at
start.
