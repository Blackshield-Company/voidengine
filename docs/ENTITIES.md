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

## Tables for large worlds

An `Ecs_World` can also keep component types in **archetype tables** (genre Phase 6, `ecs_archetype.odin`,
[SCALE](SCALE.md)). Entities with the same set of table components share an archetype, which keeps one contiguous
column per component, so a system over thousands of units walks plain arrays.

- **Turn tables on** with `ecs_init_tables(&w)` (every new type) or `ecs_table_register(&w, T)` (one type, before
  its first add). The same `ecs_add` / `ecs_get` / `ecs_has` / `ecs_remove` / `ecs_query` / `ecs_each2` /
  `ecs_each3` / `ecs_parallel_each` work on both storages.
- **Walk the rows** with `ecs_chunks` + `ecs_chunk_column` (typed slices of at most `grain` rows), or with
  `ecs_parallel_chunks` on the job system (same result as serial when each chunk only writes its own rows).
- **Change structure during a walk** through an `Ecs_Commands` buffer (`ecs_defer_create` / `_add` / `_remove` /
  `_destroy`, then `ecs_flush`); one buffer per worker, flushed in worker order (`ecs_flush_all`).
- A pointer from `ecs_add` / `ecs_get` on a table type is valid until the next structural change.

`Ent_World` stays on the sparse-set pools; a game can keep its names and scenes there and register its hot
per-unit components (position, velocity, health) as table types in the same world. The scale lab
(`examples/scale_lab --view archetypes`, `--bench`) shows and measures it.

## Scenes and prefabs

`ent_spawn_scene` turns every node of a Studio scene into an entity, parents before children, with its name,
transform (the document's world matrix), props and node id. Prefab instances are already expanded by
`scene_doc_load`: each node of an instance becomes an entity whose `Ent_Info.instance` is the instance's node id,
with the instance's overrides applied. A game then reads the `kind` prop (or any prop) and adds its own
components. Strings and props of spawned entities live in the world's arena; they outlive the document and are
freed by `ent_world_destroy`.

Props are typed (`ent_prop_f32`, `_int`, `_bool`, `_string`, `_vec3`, each with a default) and can be set by code
(`ent_set_prop`). Behaviours (EC2) read their data from the same props.

## Behaviours

Behaviours are Odin procs registered by name (`entity_behaviour.odin`); entities name the ones they run, usually
from the scene, and the behaviours read their data from the entity's props. No scripting language: Odin is the
gameplay language, and Studio edits the data.

```odin
Patrol :: struct { leg: int }                        // the behaviour's state: a component

patrol_start :: proc(ctx: ^ve.Ent_Behaviour_Ctx) { ve.ecs_add(&ctx.w.ecs, ctx.e, Patrol{}) }
patrol_update :: proc(ctx: ^ve.Ent_Behaviour_Ctx) {
    p := ve.ecs_get(&ctx.w.ecs, ctx.e, Patrol)
    speed := ve.ent_behaviour_f32(ctx, "speed", 1.5)  // prop "patrol.speed", else "speed"
    game := (^Game)(ctx.user)
    ...
}

reg: ve.Ent_Behaviour_Registry
ve.ent_behaviour_registry_init(&reg)
ve.ent_behaviours_register_builtin(&reg)            // "spin", "bob"
ve.ent_behaviour_register(&reg, "patrol", {start = patrol_start, update = patrol_update})
ve.ent_behaviours_attach_from_props(&ents)          // node prop "behaviour" = "patrol bob"
// each fixed step:
ve.ent_behaviours_update(&ents, &reg, dt, time, &game)
```

- **Attach:** a node's `behaviour` prop lists names separated by spaces or commas (in Studio: add a string prop
  `behaviour`); code can also `ent_behaviour_attach` / `ent_behaviour_detach` (runs `stop`) /
  `ent_behaviour_enable`. Up to `ENT_MAX_BEHAVIOURS` per entity.
- **Data:** `ent_behaviour_f32` / `_int` / `_bool` / `_string` / `_vec3` read `"<behaviour>.<key>"` first, then
  `"<key>"`, so one node configures several behaviours (`bob.height`, `spin.deg_per_s`).
- **State:** keep it in components the behaviour adds (or in the game's own state), never in globals: it is
  then saved with the world and survives a reload.
- **Order:** entities in spawn order, behaviours in attach order, `start` once before the first `update`:
  deterministic for replays and lockstep. Unknown names are skipped and listed once in `reg.missing`.
- **Hot reload:** entities hold names, not proc pointers. After new game code loads, call
  `ent_behaviour_registry_clear` and register again; the same entities run the new procs with their state.
  `ent_behaviours_restart` makes `start` run again (after loading a save, if `start` caches derived state).
- **Built-ins:** `spin` (`deg_per_s`) and `bob` (`height`, `hz`), functions of the clock passed to the update, so
  replays and loads agree without saving them.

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
prefab instances) as an entity with a `Prop` component that the renderer draws (`sim_props`). The relic node
carries `behaviour = "spin bob"` with `spin.deg_per_s` and `bob.*` props; the sim updates behaviours every step,
the renderer draws the relic at its entity's pose, and the smoke checks the behaviours ran.
