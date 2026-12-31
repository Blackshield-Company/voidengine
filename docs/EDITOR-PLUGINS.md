# Editor plugins

A plugin adds commands to the editor. It has two parts:

- a **manifest** (`*.plugin.json`), which Studio lists and validates before any code runs
  (`src/core/editor_plugin.odin`);
- a **shared library**, the manifest's `entry`, which runs the commands.

The library runs inside the document server (edserver). It edits the scene through the same editor
protocol Studio uses, so every edit can be undone, and Studio sees every change as it happens.

## Write one

```odin
package my_tools

import "core:fmt"
import vp "../../src/plugin_sdk"   // the engine checkout's src/plugin_sdk

@(export)
void_plugin_run :: proc "c" (host: ^vp.Host, command, args: cstring) -> cstring {
    context = vp.plugin_context()
    free_all(context.temp_allocator)
    switch string(command) {
    case "my.raise":
        nodes, sel, err := vp.snapshot(host)
        if len(err) > 0 { return "no snapshot" }
        for id in sel {
            for &n in nodes {
                if n.id != id { continue }
                p := n.pos + {0, 1, 0}
                vp.apply(host, fmt.tprintf(`"op":"set_transform","target":%d,"pos":[%f,%f,%f],"rot_deg":[%f,%f,%f],"scale":[%f,%f,%f]`,
                    id, p.x, p.y, p.z, n.rot_deg.x, n.rot_deg.y, n.rot_deg.z, n.scale.x, n.scale.y, n.scale.z))
            }
        }
        return nil        // success
    }
    return "unknown command"  // an error: the run's edits are undone
}
```

Build it next to the manifest with
`odin build my_tools -build-mode:shared -out:plugins/my_tools.so`.
The manifest's `entry` names the library. Its extension is swapped for the platform's (`.so`, `.dll`,
`.dylib`), so one manifest works on every OS.

`src/plugin_sdk` depends on nothing but Odin's core library, so a plugin does not link the engine.

| SDK | does |
|---|---|
| `vp.request(host, json)` | any protocol request (docs/EDITOR-PROTOCOL.md); returns its `result` or the error message |
| `vp.snapshot(host)` | the document's nodes (id, parent, name, local transform, props) and the selection |
| `vp.apply(host, fields, label)` | one editor command (`create_node`, `set_prop`, `set_transform`, ...); returns its target |
| `vp.prop_string` / `_f32` / `_vec3` | read a node's props |
| `vp.log(host, ...)` | a line for Studio's console (returned in the run's `log`) |

## What a run is

Studio's palette (Ctrl+P) lists every command in every manifest. Running one sends
`plugin_run {plugin, command, args, dirs}` to edserver. edserver then:

1. finds the manifest and checks the command is in it;
2. loads the library. It copies the file to the temp directory first, and loads it again when the file
   changes, so you can rebuild a plugin with Studio open;
3. calls `void_plugin_run`, inside one undo group labelled with the command's label and issued by
   `plugin`.

Everything the plugin applies, places or selects goes through the protocol, and Studio receives the
events when the run ends.

If the command returns an error, its edits are undone and nothing is left to redo. Inside a run the
plugin may not undo, redo, load, save, start another run or open groups.

If a command is a manifest `asset_types` importer, Studio asks for the file and passes `{"path": ...}`
as `args`.

## Import settings

An asset type can declare what its importer may be told per asset:

```json
"asset_types": [{"kind": "model", "extensions": [".glb", ".gltf"], "importer": "my.import", "settings": [
  {"name": "scale", "type": "float", "default": 1, "min": 0.01, "max": 100, "help": "size factor"},
  {"name": "up", "type": "choice", "default": "y", "choices": ["y", "z"]}
]}]
```

`type` is `bool`, `int`, `float`, `string`, `vec3` or `choice`; `default` is required and must fit; `min` and `max` (int
and float) come together. A manifest with a bad setting is reported like any other manifest problem. The editor keeps the
changed values with the asset, in the scene and in the undo history (docs/EDITOR-PROTOCOL.md, "Import settings").

`asset_import` and `asset_reimport` run the importer with

```json
{"path": "models/keep.glb", "asset": 3, "kind": "model", "reimport": true, "settings": {"scale": 2.5, "up": "y"}}
```

`settings` holds every setting, changed or default. On `"reimport": true` the importer has to find what it made before
and update it instead of making it again; an edit that changes nothing is best left out, then the reimport makes no undo
step. The file was checked before the importer runs, and an error undoes everything, so a bad file never costs the good
import. A plugin cannot start an import itself.

## The example

`examples/plugins/templar_tools` implements its manifest:

- **scatter props**: instances of a prefab around each selected node. The defaults come from the
  node's `scatter.*` props or its `bounds`. Spacing is kept, yaw is random, and the result is seeded.
- **paint road**: a Road node with a point every 2 m through the selected nodes.
- **set look**: sets or cycles the `look` of the scene's `bake_lighting` node (docs/BAKING.md),
  adding one when there is none.
- **import glTF**: a node for a `.glb` file, sized by the import setting `scale`. A reimport resizes the nodes that use
  the file and keeps where they were moved to.

`make plugin-check` builds the plugin and runs `tools/plugincheck`, which drives all four commands the
way Studio does: undo and redo of a scatter, a failing import that must change nothing, an asset
imported and reimported with another setting, and a reload after the library changes. The gate runs it.

Not done yet: plugin panels (manifest `panels`) are listed but not drawn.
