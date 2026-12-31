# Level tools

The **Level** tab in Studio (View > Level) is a mode of the scene view for building a level's first shape: block it
out with simple pieces, sculpt the ground, or type a request and preview the layout it gives. Everything is stored
in the scene file as ordinary nodes and properties, every drag is one undo step, and `edserver` offers the same
operations to scripts and tools (docs/EDITOR-PROTOCOL.md, "Level tools").

## Blocking

| Tool | Key | Left drag |
|---|---|---|
| Select | V | Click selects (Shift adds). Drag the selection to move it, Shift+drag to lift it, drag a square handle to resize: the opposite face stays |
| Box | B | The footprint |
| Wall | W | From end to end, straight along X or Z; Shift for any angle |
| Floor | F | The area; its top is at the base height |
| Ramp | R | From the low end to the high end |
| Stairs | T | From the bottom step to the top step |

A click without a drag places a 2 m piece. *Snap to grid* (0.25, 0.5, 1, 2 or 4 m) holds for drawing, moving and
resizing. *Base* is the height new pieces stand on; *Build on top* sets it to the top of the selection. Ctrl+D copies
the selection, with its children, beside itself. Escape cancels a piece being drawn.

A piece is a node with the `blockout` component: `blockout.shape` (`box`, `ramp`, `stairs`, `wall`, `floor`) and
`blockout.steps`. The shape is a unit shape centred on the node, so **the node's scale is its size in metres**. Ramps
and stairs climb towards local -Z.

## Sculpting

*Add terrain* makes a node with the `terrain` component: `terrain.quads` a side (8 to 256) and `terrain.spacing` in
metres. The brushes (Raise 1, Lower 2, Smooth 3, Flatten 4) have a size (radius in metres) and a strength: metres a
stroke for raise and lower, 0 to 1 for smooth and flatten. Going over the same place twice in one stroke does not
add up; a second stroke does. Flatten levels to the height where the stroke began. The ground changes as a preview
while you paint and in the document when you release.

Heights are kept in the scene file as 32 x 32 tiles, `terrain.h_<tx>_<tz>`: base64 of little-endian 32-bit floats,
counted from the vertex at the node, so making a terrain larger keeps its hills where they are. Tiles without an edit
are not stored. A damaged tile reads as flat. Only the node's position moves a terrain, not its rotation or scale.

A game reads it as the engine's own height field:

```odin
if hf, ok := ve.scene_doc_terrain(&node); ok { /* R3D_Heightfield: mesh, collision, ground height */ }
```

## Start blocking from a request

Type a layout and press Enter: *two rooms 10x12 joined by a corridor, with stairs up to a platform and 4 crates*. It
is staged as a proposal; nothing changes until *Apply*, which is one undo step, and *Discard* drops it.

This is a fixed vocabulary (`src/core/editor_layout.odin`), not a language model: nothing leaves the machine, the same
words always give the same layout, and words it does not know are listed instead of guessed at. It knows rooms,
corridors, arenas, doors, platforms, towers, walls, floors, ramps, stairs, boxes (crates, cover) and pillars; counts;
sizes such as `10x12`, `4 m high`, `3 m wide`; and small, big, tall, low.

## In the game

Every 3D starter builds the pieces and terrain of its scene when it starts: `scenes/main.vscene.json`, or the file
given with `--scene FILE`. The plain `3d` starter also builds those in `scenes/level.vscene.json`. Restart the game
to see an edit. A scene without pieces changes nothing.

The code is `src/core/scene_level.odin`: `scene_level_load_args`, then `scene_level_collide` (solid),
`scene_level_add_gi` (probe light) and `scene_level_draw`. An older project gets the level by calling these four.

What the level does depends on how the game moves things:

| Starters | The level is |
| --- | --- |
| 3d, fps, fpsonline, stealth | solid, and you walk up ramps, stairs and hills; bots and guards walk round it |
| crpg | solid; paths go round pieces and over ramps and hills |
| openworld, survival, extraction, voxel | solid for the player and the camera; raiders and husks are kept out of walls but stay on the island's own ground |
| racer3d, arena | driven on; walls stop the cars |
| physics | solid for every thrown body |
| sports, horde, modkit | anything taller than 0.4 m is a wall; the floor stays flat, so nobody walks up a ramp |
| rts, rtsonline, tactics3d | cells and tiles it fills are closed and block sight |
| city | nothing can be built on tiles it fills |
| flight | ground: land on a flat top, crash into a side (valley course only, no flying under a piece) |
| space | solid for the ship |
| campaign | only seen, on the overworld map |

The level's origin (0, 0, 0) is the game's own origin, except where a game has no useful ground there:

| Starter | Level origin |
| --- | --- |
| openworld, survival, extraction | the camp, the landing, the drop |
| voxel | the grass you start on |
| flight | the middle of the runway |
| space | 400 m in front of the first station's slot |

## Adding a tool

- **A tool that draws or paints**: one entry in `studio/src/level/tools.ts`. The panel, the shortcut and the command
  palette come from that list; `level/useLevelInput.ts` holds what each kind of drag does.
- **A tool that is a command** (an importer, a generator, an outside program): an editor plugin
  (docs/EDITOR-PLUGINS.md). Its commands appear under *More tools*, and its edits are undoable like any other.

## Limits

- A game keeps its own ground, props and spawn points. A trench dug below that ground stays hidden, a piece on a
  spawn point can trap whoever starts there, and scripted routes (patrols, autopilots) do not plan round pieces.
- Flat terrain is drawn 2 cm high, so it covers a game's floor at the same height.
- Online, both players need the same scene file.
- The oracle checks world-axis boxes, so a slanted wall is judged by the box around it. Terrain is never judged.
- The scene view is a canvas without a depth buffer. A piece fully behind a hill shows as an outline; one partly
  behind it is drawn whole. Terrain over 64 quads a side is drawn coarser than it is stored.
