# voidmcp: the Void Engine MCP server

`tools/voidmcp` (`make voidmcp`) exposes the engine to any MCP client (Model Context Protocol, JSON-RPC 2.0).
Scene edits go through the editor command layer ([EDITOR-PROTOCOL.md](../EDITOR-PROTOCOL.md)): the in-process
document (the same `Ed_Proto` that `tools/edserver` serves) or, after `play` / `link_attach`, a running game's live
link. Every agent edit is one undo step, issued as `script` and labelled `Agent: ...`, so the user (or the studio)
can undo it like any other edit.

## Running it

```sh
make voidmcp
./voidmcp --root .                       # stdio: one JSON-RPC message per line on stdin/stdout
./voidmcp --root . --http 47900          # loopback HTTP: POST http://127.0.0.1:47900/mcp
./voidmcp --root . --link 47800          # start attached to a game already running with --editor-link 47800
./voidmcp --summary scenes/x.vscene.json # print the generated scene summary and exit (or --summary --link PORT)
```

Client config (any MCP client that launches stdio servers):

```json
{"mcpServers": {"voidengine": {"command": "/path/to/voidengine/voidmcp", "args": ["--root", "/path/to/voidengine"]}}}
```

- stdio: newline-delimited JSON-RPC; stdout carries protocol lines only (a game started by `play` logs to
  `/tmp/voidmcp-play-<example>.log`, never to stdout). Request lines may end in LF or CRLF; answers end in LF.
- HTTP: `POST /mcp`, one message per request, `application/json` answers, `202` for notifications, `405` for GET
  (no SSE stream). Binds 127.0.0.1 only; a request with an `Origin` header must come from localhost or the studio
  (DNS-rebinding guard); bodies are capped at 8 MiB; chunked bodies are refused.
- `VOIDMCP_LAUNCHER`: optional command prefix for GPU runs (`play`, `bench`), e.g. a script that opens the window
  on a particular workspace. It receives the full command line and must run it (and, for `bench`, relay stdout;
  it may return before the game does, `bench` waits until the output is closed).
  Split on spaces; double quotes keep a path with spaces together.
- MCP protocol version `2025-06-18`; methods `initialize`, `ping`, `tools/list`, `tools/call`. Tool failures come
  back as `isError: true` results with a readable text; protocol failures as JSON-RPC errors (-32700, -32600,
  -32601, -32602).

On Windows the program is `voidmcp.exe`, there is no `make`, and `/tmp` means the temp folder: see
[Windows](#windows).

## Tools

| Tool | What it does |
|---|---|
| `scene_summary` | Generated summary: node/asset counts, top-level groups with child and instance counts, asset histogram, look values, undo label; the full node table for small scenes. Start here. |
| `scene_query` | Nodes by name substring and/or parent (`query` op). Reads refresh a live game's camera and characters first. |
| `scene_create_node` | Node + transform + typed props in one undo step. In templar_valley a node with `asset` (crate, hay, house_1..3, tree and rock models) spawns that model at the node (scale 1 = the valley's typical size). |
| `scene_set_transform` | Partial transform (missing fields keep their value). Live: moves buildings, aggregates (every member), the rider, the camera. |
| `scene_set_props` | Several props as one undo step; `null` removes. Live: Look values, King `gait` / `mounted`, Sun color... |
| `scene_delete_node`, `scene_undo`, `scene_redo` | Command-layer delete / undo / redo. |
| `scene_prefab` | Prefabs: `create` (a subtree becomes a `*.vprefab.json`, replaced by an instance), `place`, `apply` / `revert` overrides, `unpack`. One undo step each; see docs/EDITOR-PROTOCOL.md "Prefabs". |
| `scene_save`, `scene_load` | `*.vscene.json` under the root (load only offline). |
| `set_look` | Look node values in one undo step (creates the node offline). |
| `build` | `make` with a whitelisted target: build, templar_valley, edserver, voidmcp, check, samples, studio-check, shared. |
| `run_tests` | `odin test tests/`, optionally only the named tests; returns failures and the summary line. |
| `play` / `stop` | Start an example with `--editor-link PORT` and attach; `stop` sends the `quit` host op and reaps it. A port that is already taken, or a game that ends while loading, is reported at once with the end of its log. |
| `link_attach` | Attach to a game already running with the live link. |
| `screenshot` | Renders the running game's current state (settled), writes the PNG, returns it as image content plus luminance stats. |
| `stats` | Frame, fps, size, quality, look and draw counts (host op). |
| `bench` | templar_valley's ride or on-foot bench; returns the `BENCH` / `PROFILE` lines. |
| `replay_check` | Self-check: playtest recorder clips replay bit for bit, sim replay, on-foot determinism tests, then the fixture twice with identical simulation output (wall-clock lines excluded). |
| `gate_check` | Self-check: make check, make test, build, the 8 fixture routes. |
| `image_check` | Self-check on PNGs: luminance stats and blank-frame detection; diff against a reference (mean abs diff, changed fraction, limit); fade in/out over a sequence. |

## Windows

The same server and the same tools. Everything below is typed in Git Bash, in the engine folder.

**You need** what [QUICKSTART.md](../QUICKSTART.md) lists for Windows: Git for Windows, the Visual Studio Build Tools
("Desktop development with C++") and the pinned Odin with its folder on `PATH`. A short engine path such as
`C:\dev\voidengine` avoids path length problems. `play`, `screenshot` and `bench` use `templar_valley`, whose assets are
downloaded once (about 200 MB); that takes [Python 3](https://www.python.org/downloads/windows/) and Pillow:

```sh
py -m pip install pillow
py examples/templar_valley/tools/fetch_assets.py
py examples/templar_valley/tools/pack_ground.py
```

**Build:**

```sh
bash tools/windows/build-voidmcp.sh --game     # voidmcp.exe, templar_valley.exe and the SDL DLLs, into the engine folder
```

Leave `--game` out to build only the server. Use this rather than the copies in `build-win/`: `ci-build.sh` empties that
folder on every run and builds without optimisation (`play` and `bench` fall back to it, and `bench` says so).

**Register it** with any MCP client that launches stdio servers. Use absolute paths; in JSON write `/` or `\\`:

```json
{"mcpServers": {"voidengine": {"command": "C:/dev/voidengine/voidmcp.exe", "args": ["--root", "C:/dev/voidengine"]}}}
```

The client must see `odin` on `PATH` for `build` and `run_tests`: start it again after changing `PATH`.

**What differs from Linux:**

- `build` and `gate_check` read the commands of a target from the `Makefile` and run them directly, after checking the
  Odin version (`ODIN_STRICT=0` skips the check). `ODIN` in the environment names another compiler; the path may
  contain spaces. A target that needs more of make (a conditional, a function, other shell commands) is refused with
  the reason. `samples` runs `ci-build.sh` and `smoke.sh`, and `studio-check` its
  checks, through Git Bash; if that is not found, set `VOIDMCP_BASH` to its `bin/bash.exe`.
- `build` with target `voidmcp` moves the running server to `voidmcp-old.exe`; restart the client to use the new one.
  Stop the game before building `templar_valley`: Windows does not overwrite a running program.
- `/tmp/x.png` in a tool argument is `%TEMP%\x.png`, as in Git Bash. Logs are there too
  (`%TEMP%\voidmcp-play-templar_valley.log`). `screenshot` writes only under the project or the temp folder.
- Commands run at normal priority (no `nice`).

### Check it (Windows)

1. `bash tools/windows/build-voidmcp.sh --game` ends with `build-voidmcp: OK`.
2. `./voidmcp.exe --version` prints `voidmcp 0.1.0 (MCP 2025-06-18)`.
3. `bash tools/windows/voidmcp-check.sh --no-game` runs one session without a window: every line says `PASS` and the last
   is `voidmcp-check: OK`. Among them: `scene_summary` with `# Scene summary (offline document)`, `edit: create a node`
   with `created node ...`, `undo` with `undo ok: ...`, and `the node is gone`.
4. `bash tools/windows/voidmcp-check.sh` runs it again with the game. A 1280x720 window with the valley and a rider opens
   for a few seconds and closes by itself; a second one runs the bench. Expect 19 `PASS` lines, among them `play` with
   `playing templar_valley (log ...)`, `live edit` and `live undo`, `screenshot` with the picture's path and size, `stop`
   with `stopped (game closed)` and `bench` with `BENCH templar_valley 1280x720 ... fps_avg=...`.
5. Open `%TEMP%\voidmcp-check.png`: the valley with the rider, right way up, not black.
6. Task Manager shows no `templar_valley.exe` or `voidmcp.exe` left over.
7. In your MCP client, with the server registered, ask for the scene summary, then to add a node named `Test` and undo
   it. The client lists 23 tools and the undo reports `undo ok`.

If a step fails, send the `FAIL` lines, the session folder the check prints on its first line, and
`%TEMP%\voidmcp-play-templar_valley.log`.

On Linux the same check runs against `./voidmcp`, and against a cross-built `voidmcp.exe` under Wine
(`bash tools/windows/build-voidmcp.sh --cross --game`, then `WINE=wine bash tools/windows/voidmcp-check.sh`); that covers
the Windows code paths but not a real driver, MSVC or a Windows client.

## Demo

[demo-transcript.md](demo-transcript.md) is a recorded session of `tools/voidmcp/demo_session.py`, a local scripted
client (no model): it plays templar_valley, reads the summary, halts the rider, adds five props next to him, sets
the look, takes and checks screenshots, runs tests and `replay_check`, undoes the look and stops.

```sh
make voidmcp templar_valley && python3 tools/voidmcp/demo_session.py --out docs/ai/demo-transcript.md --shots /tmp/shots
```

Tests: `tests/test_voidmcp.odin` (protocol, tools offline, HTTP parsing and guards, image checks, the Windows paths,
commands and build recipes, child processes, an end-to-end session against a fake game on a real loopback live link).

## Studio agent panel

The studio has its own provider-agnostic agent panel (studio/README.md, "Agent"): Anthropic-compatible,
OpenAI-compatible or local endpoints, keys from environment variables only, every change a reviewable diff applied
as one undo step. It edits the same document (offline or live link) the MCP server does.
