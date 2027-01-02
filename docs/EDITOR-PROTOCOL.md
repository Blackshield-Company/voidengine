# Editor protocol (version 1)

The studio edits scenes through one authoritative document that lives in Odin: the command layer in
`src/core/editor_cmd.odin`. `src/core/editor_proto.odin` exposes it as a line protocol and `tools/edserver`
runs that protocol over stdin/stdout. Any client (the studio, a script, a test harness, later the playtest
partner) speaks the same messages and gets the same undo history.

Why this split, and what is landed: [EDITOR-ROADMAP.md](EDITOR-ROADMAP.md). TypeScript mirror of every shape
below: `studio/src/protocol.ts`.

## Transport

- `edserver [--root DIR]` (built by `make edserver`). `DIR` is the project directory; every path in the
  protocol is relative to it. `edserver --version` prints the protocol version and exits.
- UTF-8 JSON, **one object per line** (`\n`), no pretty printing. Blank lines are ignored.
- For each request line the server writes **zero or more event lines, then exactly one response line**, in that
  order, and flushes stdout after the response. Requests are handled strictly one at a time.
- stderr carries human diagnostics only; clients should log it, never parse it.
- The server exits on EOF on stdin or after answering `shutdown`.
- **Live link (E-2):** a running game can serve the same protocol over TCP on `127.0.0.1:PORT` (loopback only,
  one client at a time; `src/core/editor_link.odin`, polled once per frame). templar_valley: `--editor-link PORT`
  publishes a `Look` node (sun_elevation_deg, sun_azimuth_deg, sun_color, exposure, saturation, vignette,
  bloom_strength, fog_density, fog_sun_scatter) whose edits, undos and redos apply to the running frame. Same
  lines, same order guarantees; `shutdown` is not sent over the link (hanging up leaves the game running).
  Studio: Play > Play with live link (port 47800) or Play > Attach to running game.

## Messages

### Request

```json
{"id": 7, "op": "apply", "issuer": "ui", "label": "Move Keep", "cmd": {"op": "set_transform", "target": 1, "pos": [4, 0, 2], "merge_key": 9}}
```

| Field | Type | Used by | Meaning |
|---|---|---|---|
| `id` | integer >= 0 | all | Required. Echoed in the response. Clients use increasing ids. |
| `op` | string | all | Required. One of the ops below. |
| `issuer` | `"ui"` \| `"script"` \| `"plugin"` \| `"partner"` | all | Who sent it (default `"ui"`). Carried on events and recorded on the history entry an `apply`/`begin_group` creates (`undo_issuer`/`redo_issuer`). |
| `cmd` | Wire command | `apply` | The edit, see below. |
| `label` | string | `apply`, `begin_group`, `proposal_stage` | Undo menu text (default: the command kind, e.g. `"Rename"`; groups `"Group"`; proposals `"Proposal"`). |
| `cmds` | Wire command[] | `proposal_stage`, `apply_batch`, `set_transforms` | The commands, applied in order. In `proposal_stage` and `apply_batch` a `target` or `parent` of `-1` is the first node the batch creates, `-2` the second. A missing `scale` means `[1,1,1]`, as for `apply`. |
| `min_clearance_m` | number | `proposal_stage` | Required surface-to-surface clearance for the oracle (default `0` = none). |
| `force` | boolean | `proposal_apply` | Apply even when the proposal's oracle check failed (default `false`). |
| `path` | string | `save`, `load` | Project-relative `*.vscene.json` path. |
| `dirs` | string[] | `plugins` | Project-relative directories to scan (default `["examples/plugins"]`). |
| `ids` | integer[] | `select` | Node ids to select. |
| `protocol` | integer | `hello` | Client protocol version. |

Unknown fields are ignored.

### Response

```json
{"id": 7, "ok": true, "result": { ... }}
{"id": 7, "ok": false, "error": {"code": "refused", "message": "node does not exist"}}
```

`id` is `null` only when the request had no usable id (bad JSON, not an object, missing id).

### Event

```json
{"event": "apply", "issuer": "ui", "revision": 12, "cmd": { wire command }}
```

| `event` | When | Extra fields |
|---|---|---|
| `apply` | an edit was applied (also each command applied inside a group, and each merged step of a drag) | `issuer`, `revision`, `cmd` |
| `undo` / `redo` | one per command reverted / re-applied (a group of 3 gives 3 events) | `issuer`, `revision`, `cmd` |
| `selection` | `select` changed the selection | `ids` |
| `reset` | `new` or `load` replaced the whole document | none |
| `saved` | `save` wrote the file | `path` |
| `proposal` | a proposal was staged, applied or discarded | `active` (bool) |
| `history` | `load` found an undo history on disk, or `save` could not write it | `steps`, `cursor` (0 when it was not taken), `problem` (`""`, or why the document has no history) |

Events come from the command layer's listener (`Ed_Editor.listener`), so anything that edits through
`ed_apply`/`ed_undo`/`ed_redo` produces them. A client that only wants correctness can re-request `snapshot`
after any event; the `cmd` payload lets smarter clients patch their view instead.

## Wire command (`cmd`)

The flat `Ed_Cmd_Wire` struct (`ed_cmd_to_json` / `ed_cmd_from_json`). Missing fields are zero.

| Field | Type | Meaning |
|---|---|---|
| `op` | string | `create_node`, `delete_node`, `reparent`, `rename`, `set_transform`, `set_prop`, `asset_add`, `asset_remove`, `asset_rename`, `prefab_set`, `asset_prop` |
| `target` | integer | Node or asset id (0 for `create_node`/`asset_add`: the server picks the id and returns it; an id that was ever used is refused, also a deleted one, because undo brings that back) |
| `parent` | integer | `create_node`, `reparent` (0 = root) |
| `name` | string | `create_node`/`rename`: node name; `asset_*`: asset path; `prefab_set`: prefab path |
| `key` | string | `set_prop`: property key; `asset_prop`: setting key; `asset_add`: asset kind |
| `vtype` | `""` \| `"bool"` \| `"int"` \| `"float"` \| `"string"` \| `"vec3"` | `set_prop` / `asset_prop` value type; `""` removes the property or setting |
| `b`, `i`, `f`, `s`, `v` | bool, integer, number, string, [3]number | the value for the matching `vtype` |
| `pos`, `rot_deg`, `scale` | [3]number | `create_node`, `set_transform` (whole transform; send all three). Over the protocol a missing `scale` means `[1,1,1]`. |
| `merge_key` | integer | Non-zero: consecutive `set_transform`/`set_prop`/`asset_prop` edits of the same target and key with the same `merge_key` collapse into one undo step (one key per drag gesture). End the gesture with `commit_merge`. |

`prefab_set` carries a prefab body (`vtype` `"string"`, the body in `s`; `""` forgets the prefab); the prefab ops
below emit it, so clients see prefab edits as ordinary `apply` / `undo` / `redo` events.

## Ops

| op | Result | Errors |
|---|---|---|
| `hello` | `{"server":"edserver","protocol":1,"scene_format":"void.scene","root":".","ops":[...]}` | `version` if the client's `protocol` is newer |
| `apply` | `{"target": id, "history": H, "revision": n, "dirty": b}` | `bad_request` (unknown `cmd.op`), `refused` (the command layer said no; `message` is `Ed_Editor.error`) |
| `set_transforms` | same as undo. `cmds`: `set_transform` commands, one per node; optional `merge_key` (beside `cmds`) and `label`. Moves, turns or scales a multiple selection as **one** undo step; the same `merge_key` with the same nodes in the same order continues that step (end with `commit_merge`). One `apply` event per node. Transforms are local: of a selected parent and child send only the parent | `bad_request` (empty `cmds`, another op in it), `refused` (a node does not exist or is listed twice; nothing changes) |
| `transform_about` | same as undo. `ids`, `rot_deg` (pitch, yaw, roll about the world axes; default none), `scale` (one factor above 0; default 1), `pivot` (world point; default the middle of the nodes' positions), optional `merge_key` and `label`. Turns and scales a selection around one point as **one** undo step; a node whose parent is selected too just follows it. While a drag goes on with one `merge_key`, send the whole turn and scale since it began, not the last bit. One `apply` event (`set_transform`) per moved node | `refused` (no node, a node that does not exist or is listed twice, a scale of 0 or less, a turn that would shear a node below an unevenly scaled parent; nothing changes) |
| `undo` / `redo` | `{"history": H, "revision": n, "dirty": b}` | `empty_history`, `group_open` |
| `begin_group` | same as undo (`history.group_open` is true) | none |
| `end_group` | same | `no_group` |
| `commit_merge` | same | none |
| `snapshot` | Snapshot (below) | none |
| `select` | `{"selection": [ids]}`; unknown or dead ids are dropped | none |
| `new` | empty document, history cleared | none |
| `save` | `{"path": p}`; `path` defaults to the current document path | `bad_path`, `io` |
| `load` | Snapshot of the loaded document (ids preserved; history cleared, or the one saved with this scene, see Undo history) | `bad_path`, `io`, `bad_file` (document untouched) |
| `plugins` | `{"plugins":[{"path","manifest","problems":[...]}], "problems":[...]}` | none (per-file and per-dir problems are data) |
| `plugin_run` | same as undo plus `"plugin"`, `"command"`, `"changed"`, `"log":[...]`. `plugin` (manifest name), `command` (one of its ids), `args` (object, default `{}`), `dirs` (where manifests are, default `["examples/plugins"]`). Runs the plugin's library: everything it does through the host is **one** undo step issued by `plugin`, its events come before the response (docs/EDITOR-PLUGINS.md) | `not_found` (plugin or command), `bad_plugin` (manifest problems), `load_failed` (library missing, not loadable, no `void_plugin_run`), `plugin_failed` (the command returned an error; its edits are undone, no redo), `group_open`, `bad_request` (`args` not an object) |
| `asset_settings` | Import settings (below). `target` (asset id), `dirs` (as for `plugin_run`) | `refused` (no such asset), `bad_plugin` (the manifest that takes the file has problems) |
| `asset_set` | same as apply. `target`, `field`, `value` (`null` = back to the default), `dirs`, optional `merge_key` and `label`. The value is checked against the setting's type, range and choices; a value that is there already makes no step | `refused` (the setting does not exist or does not take the value), `bad_plugin`, `bad_request` (no `value`) |
| `asset_sources` | `{"assets":[{"id","path","kind","state","settings","problem"}]}`: the source file and the settings of every asset against its last import (Import and reimport, below) | none (problems are data) |
| `asset_import` | same as apply (`target` = the new asset) plus `"plugin"`, `"changed"`, `"log":[...]`. `path` (a file of the project), optional `kind`, `dirs`, `label`. The asset, what the importer does and the record of the file are **one** undo step | `source_missing`, `source_broken`, `source_busy` (the file; nothing changes), `not_found` (no plugin takes the file), `refused` (it is an asset already, a stored setting does not fit), `bad_path`, `bad_plugin`, `load_failed`, `plugin_failed` (all of it undone, no redo), `group_open` |
| `asset_reimport` | same, for the asset `target`: the importer runs again with the asset's settings. `changed` is false, and there is no step, when nothing came out different | the same |
| `proposal_stage` | Proposal (below) | `bad_request` (empty `cmds`, unknown op), `refused` (a command was refused against the shadow document; nothing changes) |
| `proposal_apply` | same as undo; the proposal is applied as **one** undo step (its `label`) under the issuer that staged it | `refused` (no active proposal, or the document changed since staging), `group_open` |
| `proposal_discard` | `{}` | none |
| `apply_batch` | same as undo plus `"created":[ids]`. `cmds`, optional `label`. Every command as **one** undo step, all or nothing | `bad_request` (empty `cmds`, unknown op), `refused` (a command was refused; nothing changes) |
| `level_stage` | `{"proposal": Proposal, "pieces": n, "notes": [...]}`. `text`: a layout request in the fixed vocabulary of docs/LEVEL-TOOLS.md, staged as a proposal; `notes` say what was not understood | `refused` (nothing to build; `message` says what it knows) |
| `terrain_stroke` | same as undo plus `"tiles":[{"key","value"}]`, the height tiles the stroke changes. `target` (a node with the `terrain` component), `brush` (`raise`, `lower`, `smooth`, `flatten`), `points` `[[x,z],...]` in world metres, `radius` (m), `strength` (m for raise and lower, 0..1 for smooth and flatten); `preview: true` answers the tiles and changes nothing | `bad_request` (unknown brush), `refused` |
| `prefab_create` | same as apply; `target` = the new instance. `ids`: `[root]`, `path`: new `*.vprefab.json`. The subtree becomes the prefab, an instance replaces it (one undo step) | `refused` (bad path, file exists, prefab already loaded, cycle). Inside an open group every prefab op joins that group's step |
| `prefab_place` | same as apply; `target` = the new instance. `path`, optional `parent`, `pos`, `rot_deg` | `refused` (cannot read or expand the prefab) |
| `prefab_apply` | same as apply. `ids`: `[instance]`; its overrides are written into the prefab (every instance follows) and cleared | `refused` (not an instance, no overrides) |
| `prefab_revert` | same as apply. `ids`: `[instance]`, optional `key` (one override; default all) | `refused` |
| `prefab_unpack` | same as apply. `ids`: `[instance]`; the instance becomes plain nodes (one level; nested instances stay) | `refused` |
| `shutdown` | `{}`, then the server exits | none |
| `mirror_sync` | `{"live_revision": n, "revision": n, "nodes": [node...]}`: nodes the host changed history-free since the last sync (see Scene mirror) | none |
| `query` | `{"nodes": [node...], "total": n}`; optional `name` (case-insensitive substring), `parent` (direct children of this id; omit for anywhere), `limit` (default 200; `total` counts all matches) | none |
| host ops | whatever a live game adds (listed in `hello.ops`); templar_valley: `stats`, `screenshot` | host-defined codes (`bad_path`, `io`, ...) |

`H` (history):

```json
{"can_undo": true, "can_redo": false, "undo_label": "Move Keep", "redo_label": "", "undo_issuer": "ui", "redo_issuer": "",
 "cursor": 3, "depth": 3, "group_open": false}
```

`undo_issuer` / `redo_issuer` name who created the step undo / redo would revert (`""` when there is none). They
are part of the history (`Ed_Entry.issuer`): `new` clears them with it, a history kept on disk brings them back.

Snapshot:

```json
{
  "path": "scenes/main.vscene.json",
  "nodes": [
    {"id": 1, "parent": 0, "name": "Keep",
     "transform": {"pos": [1.25, 0, -3], "rot_deg": [0, 90, 0], "scale": [2, 2, 2]},
     "props": [{"key": "guards", "type": "int", "value": 4}, {"key": "tint", "type": "vec3", "value": [0.75, 0.07, 0.12]}]}
  ],
  "assets": [{"id": 1, "path": "assets/keep.glb", "kind": "model"}],
  "selection": [1],
  "proposal": null,
  "history": H, "revision": 12, "dirty": true
}
```

Nodes are listed in id order (alive nodes only), props sorted by key. An asset with import settings also has
`"settings"`, in the form of a node's `props`; without any the member is absent. `revision` increases on every
apply/undo/redo/new/load. `dirty` is cleared by `save`/`load`/`new`. Ints above 2^53 lose precision in
JavaScript clients.

`proposal` is the active Proposal, or `null`.

When the document holds prefab instances the snapshot also has `instances`: one entry per instance
`{"id", "prefab", "problem", "overrides": [keys], "root": node, "nodes": [node...], "paths": [name paths]}`; `root` is
the instance node with its merged props (prefab root props plus overrides). `nodes` are the
expanded prefab nodes (read-only views; ids above 1000000, top-level ones parented to the instance), `paths[i]` is
`nodes[i]`'s name path below the instance (the prefix for an override key), `problem` is non-empty when the prefab
cannot be read or expanded. Clients without prefab support ignore the field.

### Prefabs

A prefab (`src/core/editor_prefab.odin`) is a node subtree with props saved as its own file:

```json
{"format": "void.prefab", "version": 1, "nodes": [{"id": 1, "parent": 0, "name": "Lamp", ...}, ...], "assets": []}
```

The same node format as a scene, with exactly one root node (its transform is ignored). An **instance** is a scene node
whose `prefab` prop is a project-relative path ending in `.vprefab.json`. The instance's name and transform place
the prefab root; its other props are **overrides**: `"hp"` overrides the root's prop, `"Flame/color"` the prop of the
node(s) at that name path below the root, also through nested instances (`"Lamp/Flame/color"`). The prefab's children
are not stored in the scene, so instances follow the prefab file. A prefab node may itself be an instance (nesting)
and a prefab whose root is an instance is a **variant**; cycles and nesting deeper than 16 are refused.

The bodies of the prefabs a document uses are part of the document (`prefab_set` commands, undoable like any edit;
`prefab_create` and `prefab_apply` emit one). `save` writes every prefab body whose file differs before the scene.
Games load scenes with `scene_doc_load`, which expands every instance into ordinary nodes (`Scene_Doc_Node.instance`
names the scene instance a node came from).

### Proposals

A proposal is a quarantined batch of commands (`src/core/editor_proposal.odin`). `proposal_stage` runs the commands
against a shadow copy of the document: the document, its history, `revision` and `dirty` do not change and no
`apply` events are sent. Staging replaces any earlier proposal. `proposal_apply` then applies the batch as one undo
step (normal `apply` events, issuer = the issuer that staged it) and clears the proposal; `proposal_discard` drops it.
A proposal whose oracle check failed (`oracle.ok` false) is refused with `oracle_failed` and kept, unless the request
sets `force: true`.
A proposal belongs to the `revision` it was staged against: after any edit, undo, redo, `new` or `load` it is stale
and `proposal_apply` refuses it (`new`/`load` also drop it). It is editor state, never saved.

```json
{"label": "Move Keep", "issuer": "partner",
 "previews": [{"id": 1, "name": "Keep", "kind": "set_transform", "parent": 0,
               "box_min": [-0.4, -0.4, -0.4], "box_max": [0.4, 0.4, 0.4],
               "before": {"pos": [0, 0, 0], "rot_deg": [0, 0, 0], "scale": [1, 1, 1]},
               "after":  {"pos": [7, 0, 0], "rot_deg": [0, 0, 0], "scale": [1, 1, 1]}}],
 "oracle": {"ok": true, "min_clearance_m": 6.2, "overlaps": [], "summary": "Preview ready (clearance 6.2 m)"}}
```

`previews` has one entry per node the proposal creates, deletes, moves, renames, reparents or changes a property of.
`kind` is the most significant command for that node (`create_node`/`delete_node` win). New nodes have the id they
will get on apply and an identity `before`; deleted nodes keep `after` = `before`. Transforms are local, relative to
`parent` (the parent after the change, or before it for a deleted node; `0` = root). `box_min` / `box_max` are the
node-local box the oracle used for the node (after the change; before it, for a deleted node). A blockout piece also
has `shape` and `steps`, how it is drawn.

The **oracle** (`src/core/editor_oracle.odin`) is a deterministic AABB check on the shadow document. Each node has a
node-local box: half-extents `0.5` for a blockout piece (its scale is its size), else its `bounds` vec3 property (half-extents around the origin), else its `bounds_min` / `bounds_max` vec3
properties, else half-extents `0.4` per axis (the cube the studio draws). The node's world transform (position,
rotation and scale of the whole parent chain; rotation `R = Ry(yaw) * Rx(pitch) * Rz(roll)` with
`rot_deg = [pitch, yaw, roll]`, as the studio draws it) carries that box to the world, and the check uses the
world-axis box around it. Nodes with `aggregate: true` (mirror cell envelopes around many instanced props),
`oracle_ignore: true` (terrain, folders), the `terrain` component, a `light` property (lights) or a `fov_y_deg` property (cameras) are never
judged. Every surviving touched node, and every alive descendant of one (moving a parent moves its children),
is compared with every other alive node (a blockout piece only with nodes that have a box of their own), skipping ancestor/descendant pairs. A pair involving a descendant that was
not itself touched is skipped when the change leaves the two boxes where they were relative to each other, so
children that move together are not judged against each other. Boxes that overlap on all three axes (by more than 0.1 mm: faces that touch are fine) give an
`overlaps` entry (`a`, `b`, `penetration_m` = the smallest per-axis depth), unless the two boxes already overlapped
before the change at least as deeply (a rider already sitting on its horse is not a new collision); otherwise the Euclidean gap between the boxes counts towards `min_clearance_m` (the smallest gap,
`-1` when no pair was checked). `ok` is true when there are no overlaps and `min_clearance_m` meets the request's
`min_clearance_m` (or no clearance was asked for, or nothing was checked).

### Error codes

`bad_json`, `bad_request`, `unknown_op`, `version`, `refused`, `empty_history`, `group_open`, `no_group`,
`bad_path`, `io`, `bad_file`, `oracle_failed`, `not_found`, `bad_plugin`, `load_failed`, `plugin_failed`,
`source_missing`, `source_broken`, `source_busy`. `message` is a readable sentence for the console; clients branch on `code` only.

## Components and project kinds

`src/core/editor_components.odin` gives the editor typed schemas for the engine's systems. A component on a node is
ordinary properties, so undo, merge keys, groups, save / load, prefabs (overrides on `"<id>.<field>"`) and the live
link need nothing new:

```json
{"key": "@body3d", "type": "bool", "value": true}      the marker: the node has the component
{"key": "body3d.mass", "type": "float", "value": 12.5}  one property per field
```

44 components in 16 categories: Game (`game_flow`), Gameplay (`health`, `abilities`, `inventory`, `crafting`,
`dialogue`), AI (`ai_brain`, `perception`, `nav_agent`), Physics (`body3d`, `joint3d`, `body2d`, `joint2d`), Vehicles
(`vehicle3d`, `vehicle2d`, `flight`), Characters (`character`, `animator`, `cine_sequence`), Camera (`camera3d`,
`camera2d`), Environment (`env_clock`, `env_weather`, `sky`, `light`, `procgen`), Rendering (`render`), Scale
(`instancer`, `crowd`, `formation`), Online (`net_session`, `lobby`), Open world (`world_stream`, `world_cell`,
`water`), Frontier (`voxel_world`, `destructible`, `mod_runtime`, `script`), Audio (`audio_emitter`), 2D
(`sprite`, `tilemap`) and Level (`blockout`, `terrain`: docs/LEVEL-TOOLS.md). Each names the engine source it configures (`system`) and its doc.

| op | Request fields | Result | Errors |
|---|---|---|---|
| `components` | none | `{"components":[{"id","label","category","dims","system","doc","fields":[{"name","type","default","min"?,"max"?,"choices"?,"help"?}]}],"categories":[...]}`; `type` is `bool`, `int`, `float`, `string`, `vec3` or `choice` (a string from `choices`); `dims` 2 = 2D games, 3 = 3D, 0 = both | none |
| `component_add` | `component`, `target` (a node; `0` places a new node: `name` (default the label), `parent`, `pos`, `rot_deg`), `label` | same as apply, `target` = the node. Marker and every field at its default as **one** undo step (inside an open group it joins the group) | `not_found` (unknown component), `refused` (no such node, already there) |
| `component_set` | `target`, `component`, `field`, `value` (JSON bool, number, string or `[x,y,z]`), `merge_key`, `label` | same as apply. One `set_prop`; consecutive sets with the same non-zero `merge_key` are one step (end with `commit_merge`) | `refused`: wrong type, out of `min..max`, not one of `choices`, unknown field, the node lacks the component |
| `component_remove` | `target`, `component`, `label` | same as apply; the marker and every `"<id>."` property as one step | `refused` (the node lacks it) |
| `kinds` | none | `{"kinds":[{"kind","sample","dims","online","genre","scene","components":[...]}]}`: every kind `make new` / `tools/new-game.sh` makes, in the Makefile's `KINDS` order (a test keeps them equal) | none |
| `kind_scene` | `kind` | Snapshot: the document is replaced by that kind's editor scene (history cleared, path `scenes/main.vscene.json`, dirty) | `not_found` |

A refused `component_add` / `component_remove` leaves nothing behind (no half step).

**Kind scenes.** `ed_kind_scene` builds one scene per kind: `Game` (`game_flow`; props `kind`, `sample`, `dims`), for
3D kinds `Environment` (`env_clock`, `env_weather`, `sky` with `look` = `game`, the starter's own look), `Render` (`render`), `Sun`
(`light`) and `Camera` (`camera3d`), for 2D `Camera` (`camera2d`), then `Player` and `Opponent` with the starter's
components and a `Systems` folder with one node per system (`net_session` in lockstep for `rtsonline`, rollback for
`fighter`, a listen server for the online 2D starters). `make kind-scenes` (`edserver --kind-scenes DIR`) writes them to
`templates/scenes/<kind>.vscene.json`; `tools/new-game.sh` copies the kind's file to the new game's
`scenes/main.vscene.json` with the game's title. `tests/test_editor_components.odin` fails when the committed files
differ from what the engine builds.

**Games read components** with `scene_doc_load` and the `scene_doc_*` getters on the `"<id>.<field>"` keys, or with
`render_settings_load` for the render and environment components (src/core/render_settings.odin).

**Render settings.** The 3D starters read the `render`, `sky`, `env_clock` and `env_weather` components of
`scenes/main.vscene.json` at start (`ve.render_settings_load_args`; a game without the file gets the schema
defaults) and run probe GI, the live reflection probe and the quality governor through `ve.Scene_Gfx`. The look
fields are multipliers of the game's look (`exposure`, `bloom`, `ao`, `saturation`, `vignette`, the sky's `fog`)
or `look` / `game` choices that keep the game's value, so a new game renders as its starter until someone edits
them. `quality` = `auto` runs the governor from `quality_start` between `quality_min` and `quality_max`; a shot
holds `quality_start`. The command line overrides the scene: `--gi on|off`, `--refl on|off`,
`--quality auto|performance|low|medium|high|very_high|ultra`, `--scene FILE`.

## Scene mirror (live link)

A running game can publish its whole scene, not just a few bound nodes (`src/core/editor_mirror.odin`):

- **Live state** (camera, characters, streamed counts) changes every frame. The game updates those nodes with
  `ed_mirror_set_transform` / `ed_mirror_set_prop`: no history entry, no event, `revision` unchanged. They bump
  `live_revision` and are returned once by the next `mirror_sync`; clients poll it (the studio every 0.5 s) and
  patch their view. The host's `on_sync` hook also runs before `snapshot` and `query`, so reads are current. An
  explicit `set_transform` on a live node is a normal undoable edit that the game applies (teleport the rider,
  switch to the fly camera at that pose).
- **Instanced content** (30k+ trees, rocks) is aggregated: one node per (kind, 64 m cell), named `"<Kind> cx,cz"`,
  with props `aggregate` (true), `kind`, `instances` and `bounds_min` / `bounds_max` (node-local box). Its
  transform is a pivot at the members' centroid; moving, turning (yaw) or scaling (uniform `scale.x`) it carries
  every member through `ed_mirror_delta(old, new)`, and undo carries them back.
- Any node may carry `bounds_min` / `bounds_max` (vec3, node-local); viewers draw that box instead of a marker.
- **Host ops**: `Ed_Proto.host_ops` names extra ops (listed in `hello`), answered by `Ed_Proto.host_op`.

templar_valley (`--editor-link PORT`) document, in id order: `Look`, `Buildings` (one child per building,
`asset`, bounds), `Terrain` (extent, heightfield size, spacing, height range), `Sun` (directional; `rot_deg` =
(elevation, azimuth), editing it moves the sun and the Look node follows), `Camera` (live; `fov_y_deg`, `near`,
`far`, `mode`), `Characters/King`, `Characters/Horse` (live pose; King `gait` 0/1/2 and `mounted` edit live), `Trees` and `Clutter` (aggregates), `Grass`
(streamed; cell count). Nodes a client creates with a string `asset` prop naming a loaded model spawn it at the node (scale 1 = that
model's typical scale in the valley); deleting or undoing hides it. Host ops: `quit` (leave the frame loop), `stats` → `{frame, fps, width, height, quality, look, chunks, trees,
buildings, clutter, grass, props, aggregates, nodes}`; `screenshot {"path"}` renders the current state settled
and writes a PNG (project-relative without `..`, or under `/tmp/`) → `{path, width, height, frame}`.

Large snapshots (templar_valley: ~3.4k nodes, ~1.4 MB) go out over several non-blocking sends; `ed_link_poll`
drops the bytes a partial send reports before retrying (before this fix such lines arrived corrupted).

## Import settings

`src/core/editor_assets.odin`. A plugin's manifest says which typed settings its importer takes for an asset type
([EDITOR-PLUGINS](EDITOR-PLUGINS.md#import-settings)). The asset stores only what was changed (`settings` in the
snapshot and the scene file); everything else follows the manifest's default. `asset_settings` returns both:

```json
{"target": 1, "path": "models/keep.glb", "kind": "model", "plugin": "templar_tools", "importer": "templar.import_glb",
 "fields": [{"name": "scale", "type": "float", "default": 1, "min": 0.01, "max": 100, "help": "size factor",
             "value": 2.5, "set": true, "problem": ""}],
 "unknown": []}
```

`plugin` and `importer` are `""` and `fields` is empty when no plugin takes the file: the first manifest (by `dirs`, then
file name) with the asset's `kind` and the file's extension counts. `problem` says why a stored value does not fit the
field any more, `unknown` names stored settings the plugin does not have; both stay as they are until someone changes them.

`asset_set` is the checked way to change a setting. The wire command `asset_prop` underneath only knows types; keys that
start with `@` are the editor's own.

### Import and reimport

`asset_import` runs the `importer` of the asset's type with the settings as they count and keeps a fingerprint of the
file (its bytes and those of every file a glTF model names) beside them, as the setting `@source`. An asset type without
an importer is only recorded. Because the fingerprint is part of the undo step, undoing a reimport brings the state
`changed` back.

A fingerprint of the stored settings is kept the same way (`@settings`), and `asset_sources` answers it as `settings`:
`same`, `changed` (a setting was changed since the last import; `asset_reimport` uses it) or `unknown` (never imported, or
imported before this was kept; the next import settles it). It is apart from `state`, which is about the file, and it
compares what the asset stores: a new default in the plugin's manifest does not count, writing the default out does.

edserver writes only in answer to a request, so a client asks: send `asset_sources` every second or so, as with
`mirror_sync`. Files whose size and time stamp did not move are not read again. `state` is one of

| `state` | Meaning |
|---|---|
| `same` | the file is the one that was imported |
| `changed` | whole, but not the one that was imported: `asset_reimport` takes it |
| `untracked` | whole, never imported (added with `asset_add`); `asset_reimport` does its first import |
| `busy` | changed less than a second ago, in a format without a sure end; ask again |
| `missing` | the file, or a file it names, is not there |
| `broken` | damaged, cut short, not readable, or outside the project |

A `missing`, `broken` or `busy` file is never imported (`source_missing`, `source_broken`, `source_busy`; `problem` /
`message` name the file), so the document keeps what the last good import made. That protects the document, not the file:
a game that loads the damaged file itself still reads it. What is checked: `.glb` length, chunks and glTF content, `.gltf`
JSON and the length of its buffers, `.png` checksums, `.jpg` markers, `.wav` chunk sizes. `.obj` must parse; it and every
other format (`.ogg`, text, ...) also have to rest for a second. The file is checked again after the importer ran; if it
changed meanwhile the import is undone.

Paths stay inside the project: no `..` out of it, no absolute path, no URL in a glTF file, and no symbolic link that
leads out. All files of one asset together may have 1 GiB.

## Scene file (`*.vscene.json`)

What `save` writes and `load` reads: the snapshot's `nodes` and `assets`, wrapped:

```json
{"format": "void.scene", "version": 1, "nodes": [...], "assets": [...]}
```

`version` is 1, or 2 when the document holds prefab instances (so an older engine refuses a scene it would expand
wrongly), or 3 when an asset has import settings (an older engine would drop them on its next save). `load` reads all
three. A scene without import settings is written byte for byte as before.

`load` validates everything before touching the document: object shapes and types, ids 1..1000000 and unique,
parents exist, no parent cycles, prop types match their values. Ids are preserved (gaps stay dead) so logs and
references keep resolving; the next created node gets the next unused id. Selection, history and merge state are
editor state and are not in this file. Paths must be relative, without `..`, and end in `.vscene.json`; `save` writes
`<file>.tmp` and renames it over the target.

## Undo history

edserver and voidmcp keep the undo history between sessions (`src/core/editor_history.odin`,
`Ed_Proto.persist_history`; a running game's live link does not). `save` writes it to
`.voidengine/history/<scene path>.hist` under the project root, `load` brings it back: undo, redo (also the undone
steps), labels, issuers, and a finished drag as the one step it was. What was not saved is not in it.

- **It only fits its own scene.** The file names the scene by length and hash, and every prefab file its steps change
  too. A scene or prefab changed outside the editor opens without a history and the `history` event says so. The
  file stays until the next `save`, so checking the old scene out again brings the history back.
- **It is checked before it is used.** A checksum catches damage; then each step is undone and redone once on the
  loaded document, with the state compared on both sides of every command. Anything that does not fit drops the whole
  history, and the document is what its scene file says.
- **Limits:** 16 MiB, 1000 steps, 200,000 commands. The steps nearest to the current state are kept. A step with a
  number JSON cannot hold (the scene file has 0 there) ends the kept part.
- **Writing** goes to `<file>.tmp` and renames, after the scene. A history that cannot be written does not fail the
  save. A save without any step writes nothing and removes an old file.
- **Not project content:** new projects ignore `/.voidengine/`, and the folder holds a `.gitignore` of its own for
  projects made before. Deleting the folder only forgets the undo steps.
- The file is binary (`serialize.odin` container, version 2; version 1, from before import settings, is still read);
  another version is refused, not guessed at.

## Example session

```
> {"id":1,"op":"hello","protocol":1}
< {"id":1,"ok":true,"result":{"server":"edserver","protocol":1,...}}
> {"id":2,"op":"apply","label":"Create Keep","cmd":{"op":"create_node","name":"Keep"}}
< {"event":"apply","issuer":"ui","revision":1,"cmd":{"op":"create_node","target":1,...}}
< {"id":2,"ok":true,"result":{"target":1,"history":{"can_undo":true,"undo_label":"Create Keep",...},"revision":1,"dirty":true}}
> {"id":3,"op":"apply","cmd":{"op":"set_transform","target":1,"pos":[1,0,0],"merge_key":5}}
> {"id":4,"op":"apply","cmd":{"op":"set_transform","target":1,"pos":[2,0,0],"merge_key":5}}
> {"id":5,"op":"commit_merge"}            (the drag is one undo step back to [0,0,0])
> {"id":6,"op":"apply","cmd":{"op":"delete_node","target":9}}
< {"id":6,"ok":false,"error":{"code":"refused","message":"node does not exist"}}
> {"id":7,"op":"proposal_stage","issuer":"partner","label":"Move Keep","min_clearance_m":2,"cmds":[{"op":"set_transform","target":1,"pos":[7,0,0]}]}
< {"event":"proposal","active":true}
< {"id":7,"ok":true,"result":{"label":"Move Keep","issuer":"partner","previews":[...],"oracle":{"ok":true,...}}}
> {"id":8,"op":"proposal_apply"}
< {"event":"apply","issuer":"partner","revision":4,"cmd":{"op":"set_transform","target":1,...}}
< {"event":"proposal","active":false}
< {"id":8,"ok":true,"result":{"history":{"undo_label":"Move Keep","undo_issuer":"partner",...},...}}
> {"id":9,"op":"save","path":"scenes/main.vscene.json"}
< {"event":"saved","path":"scenes/main.vscene.json"}
< {"id":9,"ok":true,"result":{"path":"scenes/main.vscene.json"}}
```

## Versioning

- `protocol` is an integer, currently `1`. Additive changes (new ops, new optional fields, new event kinds, new
  error codes) keep the number; clients must ignore unknown fields and events and treat unknown error codes as
  failures. Removing or changing the meaning of a field bumps it.
- Clients send `hello` first with their `protocol`. A server older than the client answers `version`; clients that use
  ops added later should check `result.ops` before sending them.
- The scene file has its own `version` (1; 2 = holds prefab instances), bumped on incompatible changes; `load` refuses versions it
  does not know rather than guessing.

In templar_valley's live link (`--editor-link PORT`) the document holds a `Look` node (sun, fog, grade properties)
and a `Buildings` node with one child per building whose node transform is the building's (pos = base, rot_deg.y = yaw,
scale.x = uniform scale); `set_transform` on a building moves it in the running game. The bound document is the undo
baseline: undo stops there.
