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
  `/tmp/voidmcp-play-<example>.log`, never to stdout).
- HTTP: `POST /mcp`, one message per request, `application/json` answers, `202` for notifications, `405` for GET
  (no SSE stream). Binds 127.0.0.1 only; a request with an `Origin` header must come from localhost or the studio
  (DNS-rebinding guard); bodies are capped at 8 MiB; chunked bodies are refused.
- `VOIDMCP_LAUNCHER`: optional command prefix for GPU runs (`play`, `bench`), e.g. a script that opens the window
  on a particular workspace. It receives the full command line and must run it (and, for `bench`, relay stdout).
- MCP protocol version `2025-06-18`; methods `initialize`, `ping`, `tools/list`, `tools/call`. Tool failures come
  back as `isError: true` results with a readable text; protocol failures as JSON-RPC errors (-32700, -32600,
  -32601, -32602).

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
| `play` / `stop` | Start an example with `--editor-link PORT` and attach; `stop` sends the `quit` host op and reaps it. |
| `link_attach` | Attach to a game already running with the live link. |
| `screenshot` | Renders the running game's current state (settled), writes the PNG, returns it as image content plus luminance stats. |
| `stats` | Frame, fps, size, quality, look and draw counts (host op). |
| `bench` | templar_valley's ride or on-foot bench; returns the `BENCH` / `PROFILE` lines. |
| `replay_check` | Self-check: playtest recorder clips replay bit for bit, sim replay, on-foot determinism tests, then the fixture twice with identical simulation output (wall-clock lines excluded). |
| `gate_check` | Self-check: make check, make test, build, the 8 fixture routes. |
| `image_check` | Self-check on PNGs: luminance stats and blank-frame detection; diff against a reference (mean abs diff, changed fraction, limit); fade in/out over a sequence. |

## Demo

[demo-transcript.md](demo-transcript.md) is a recorded session of `tools/voidmcp/demo_session.py`, a local scripted
client (no model): it plays templar_valley, reads the summary, halts the rider, adds five props next to him, sets
the look, takes and checks screenshots, runs tests and `replay_check`, undoes the look and stops.

```sh
make voidmcp templar_valley && python3 tools/voidmcp/demo_session.py --out docs/ai/demo-transcript.md --shots /tmp/shots
```

Tests: `tests/test_voidmcp.odin` (protocol, tools offline, HTTP parsing and guards, image checks, an end-to-end
session against a fake game on a real loopback live link).

## Studio agent panel

The studio has its own provider-agnostic agent panel (studio/README.md, "Agent"): Anthropic-compatible,
OpenAI-compatible or local endpoints, keys from environment variables only, every change a reviewable diff applied
as one undo step. It edits the same document (offline or live link) the MCP server does.
