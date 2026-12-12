# Entities

Void Engine has one recommended entity model for 2D and 3D games: the sparse-set ECS (`src/core/ecs.odin`) with the
entity layer on top of it (`src/core/entity.odin`, `Ent_World`). New games and samples use it; this page says
what it is, how scenes and prefabs become entities, and how it relates to the older pieces.

## The model

- **Entities** are generational ids (`Ecs_Entity`). A destroyed id goes stale and is refused everywhere.
- **Components** are plain Odin structs, stored packed per type (`ecs_add`, `ecs_get`, `ecs_remove`). Game code
  defines its own (`Health`, `Prop`, `Sprite`, ...); the engine does not need to know them.
- **Systems** are procedures over a join: `ecs_each2` / `ecs_each3` (typed), `ecs_query` (any with / without set),
  `ecs_parallel_each` (chunks on the job system). Destroy during a walk through `Ecs_Commands`.
- **`Ent_World`** wraps an `Ecs_World` (`w.ecs`) and gives every entity what all games need:
  - `Ent_Info`: name, parent, the scene node id and prefab instance it came from, its typed props, depth;
  - `Ent_Transform`: the local transform in Studio's convention (`pos`, `rot_deg` = pitch / yaw / roll, `scale`)
    and the composed world matrix;
  - lookups: `ent_find(name)`, `ent_from_node(id)`, `ent_children`, `ent_with_kind(kind)`, `ent_all` (spawn order).

```odin
ents: ve.Ent_World
ve.ent_world_init(&ents)
defer ve.ent_world_destroy(&ents)

doc, err := ve.scene_doc_load("scenes/level.vscene.json") // prefab instances expanded
ve.ent_spawn_scene(&ents, &doc)
ve.scene_doc_destroy(&doc)                                  // entities keep their own copies

Prop :: struct { model: string }
for e in ve.ent_with_kind(&ents, "prop", context.temp_allocator) {
    ve.ecs_add(&ents.ecs, e, Prop{model = ve.ent_prop_string(&ents, e, "model")})
}
```

## Scenes and prefabs

`ent_spawn_scene` turns every node of a Studio scene into an entity, parents before children, with its name,
transform (the document's world matrix), props and node id. Prefab instances are already expanded by
`scene_doc_load`: each node of an instance becomes an entity whose `Ent_Info.instance` is the instance's node id,
with the instance's overrides applied. A game then reads the `kind` prop (or any prop) and adds its own
components. Strings and props of spawned entities live in the world's arena; they outlive the document and are
freed by `ent_world_destroy`.

Props are typed (`ent_prop_f32`, `_int`, `_bool`, `_string`, `_vec3`, each with a default) and can be set by code
(`ent_set_prop`). Behaviours (EC2) read their data from the same props.

## Transforms

`ent_set_local` / `ent_set_pos` change an entity and recompose its subtree; after editing `Ent_Transform.local`
directly, call `ent_recompose(e)` or `ent_update_transforms()`. `ent_pos` and `ent_yaw` read the world matrix.

2D games use the same transform: `pos.xy` is the position (`pos.z` is free for a draw layer) and `rot_deg.z` the
angle. `ent_pos2d`, `ent_angle2d` and `ent_set_pos2d` are the 2D views.

## Rules of thumb

- Keep simulation state in components, not in closures or globals: it is what save/load writes and what survives
  a hot reload of game code.
- A pointer from `ecs_get` is valid until a component of the same type is added or removed. Hold ids, not
  pointers, across frames.
- Iteration order of `ent_all` / `ent_with_kind` is spawn order (deterministic); pool order (`ecs_each2`) is
  insertion order with swap-removal.
- A few unique actors (the player, a boss) can still be plain fields of the game's state struct; placed and
  repeated things (props, pickups, enemies, lights, triggers) are entities.

## The older pieces

- `Entity` / `Scene` in `engine.odin` (a component map per entity, 2D `Transform`, `Sprite`, `Collider`) keep
  working unchanged for code that uses them (the shmup example). New code uses `Ent_World`.
- `Ecs_World` on its own stays the storage for games that do not need names, scenes or hierarchy.

## In the samples

Dusk Chapel (`examples/dusk_chapel/game.odin`, `sim_init`) spawns its level into an `Ent_World` and builds the
world from the entities: the spawn, the chapel, the guardian, the relic, and every prop (fir, boulder and fern
prefab instances) as an entity with a `Prop` component that the renderer draws (`sim_props`).
