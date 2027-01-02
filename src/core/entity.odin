package voidengine

// ============================================================================
// entity — the recommended entity model for 2D and 3D games (EC1).
//
// One model: the sparse-set ECS (ecs.odin) for storage and systems, plus
// what every game needs on top of it, kept here so games do not each invent
// it again:
//
//   - Ent_Info: name, parent, the scene node it came from (and prefab
//     instance), its props, depth in the hierarchy;
//   - Ent_Transform: the local transform (Studio's convention: pos, rot_deg as
//     pitch / yaw / roll, scale) and the composed world matrix;
//   - lookup by name and by scene node id;
//   - ent_spawn_scene: every node of a Studio scene (*.vscene.json, prefab
//     instances already expanded by scene_doc_load) becomes an entity.
//
// Game components are plain structs added with ecs_add on `w.ecs`, and
// systems are ecs_each2 / ecs_each3 / ecs_query over them. A 2D game uses the
// same transform with pos.xy (pos.z as a draw layer if it wants) and rot_deg.z
// as its angle (ent_pos2d, ent_angle2d, ent_set_pos2d). See docs/ENTITIES.md.
//
//   ents: ve.Ent_World
//   ve.ent_world_init(&ents)
//   defer ve.ent_world_destroy(&ents)
//   doc, _ := ve.scene_doc_load("scenes/level.vscene.json")
//   ve.ent_spawn_scene(&ents, &doc)
//   ve.scene_doc_destroy(&doc)            // entities keep their own copies
//   for e in ve.ent_with_kind(&ents, "prop", context.temp_allocator) {
//       ve.ecs_add(&ents.ecs, e, Prop{model = ve.ent_prop_string(&ents, e, "model")})
//   }
//
// Strings and props of spawned entities live in the world's arena, so they
// outlive the scene document and are freed by ent_world_destroy. Pointers from
// ecs_get stay valid until a component of the same type is added or removed.
// The older per-entity map (`Entity` in engine.odin) keeps working unchanged
// for code that uses it; new games use this.
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

Ent_Info :: struct {
    name:     string,
    parent:   Ecs_Entity, // {} = top level
    node:     Ed_Id,      // scene node id (0 = spawned by code)
    instance: Ed_Id,      // prefab instance the node comes from (see Scene_Doc_Node.instance)
    props:    map[string]Ed_Value,
    depth:    int,        // 0 = top level
}

Ent_Transform :: struct {
    local: Ed_Transform,
    world: linalg.Matrix4f32,
}

Ent_World :: struct {
    ecs:     Ecs_World,
    arena:   virtual.Arena, // names and props of entities
    by_name: map[string]Ecs_Entity, // the first live entity with each name
    by_node: map[Ed_Id]Ecs_Entity,
}

ent_world_init :: proc(w: ^Ent_World) {
    ecs_init(&w.ecs)
    _ = virtual.arena_init_growing(&w.arena)
    w.by_name = make(map[string]Ecs_Entity)
    w.by_node = make(map[Ed_Id]Ecs_Entity)
}

ent_world_destroy :: proc(w: ^Ent_World) {
    ecs_destroy(&w.ecs)
    delete(w.by_name)
    delete(w.by_node)
    virtual.arena_destroy(&w.arena)
    w^ = {}
}

// The allocator of the world's arena (entity names and props).
ent_allocator :: proc(w: ^Ent_World) -> mem.Allocator { return virtual.arena_allocator(&w.arena) }

// A new entity with a name and a local transform, under `parent` (or top level).
ent_spawn :: proc(w: ^Ent_World, name: string, local := ED_TRANSFORM_IDENTITY, parent := Ecs_Entity{}) -> Ecs_Entity {
    e := ecs_create(&w.ecs)
    a := ent_allocator(w)
    info := Ent_Info{name = strings.clone(name, a), parent = parent, props = make(map[string]Ed_Value, a)}
    pw := linalg.MATRIX4F32_IDENTITY
    if pi := ecs_get(&w.ecs, parent, Ent_Info); pi != nil {
        info.depth = pi.depth + 1
        if pt := ecs_get(&w.ecs, parent, Ent_Transform); pt != nil { pw = pt.world }
    } else {
        info.parent = {}
    }
    ecs_add(&w.ecs, e, info)
    ecs_add(&w.ecs, e, Ent_Transform{local = local, world = pw * scene_doc_local_matrix(local)})
    if _, taken := w.by_name[info.name]; !taken && len(info.name) > 0 { w.by_name[info.name] = e }
    return e
}

// Every node of a scene document becomes an entity (parents first), with its
// name, transform, props, node id and prefab instance. Returns how many.
ent_spawn_scene :: proc(w: ^Ent_World, doc: ^Scene_Doc) -> int {
    a := ent_allocator(w)
    n := 0
    for &node in doc.nodes {
        parent := w.by_node[node.parent] if node.parent != 0 else Ecs_Entity{}
        e := ent_spawn(w, node.name, node.local, parent)
        info := ecs_get(&w.ecs, e, Ent_Info)
        info.node, info.instance = node.id, node.instance
        if node.props != nil {
            for k, v in node.props^ {
                val := v
                if s, is_str := v.(string); is_str { val = strings.clone(s, a) }
                info.props[strings.clone(k, a)] = val
            }
        }
        // the document's world matrix is authoritative (same convention)
        ecs_get(&w.ecs, e, Ent_Transform).world = node.world
        w.by_node[node.id] = e
        n += 1
    }
    return n
}

// Destroys e and everything below it.
ent_destroy :: proc(w: ^Ent_World, e: Ecs_Entity) -> bool {
    if !ecs_alive(&w.ecs, e) { return false }
    kids := ent_children(w, e, context.temp_allocator)
    for k in kids { ent_destroy(w, k) }
    if info := ecs_get(&w.ecs, e, Ent_Info); info != nil {
        if w.by_name[info.name] == e { delete_key(&w.by_name, info.name) }
        if info.node != 0 && w.by_node[info.node] == e { delete_key(&w.by_node, info.node) }
    }
    return ecs_destroy_entity(&w.ecs, e)
}

ent_alive :: proc "contextless" (w: ^Ent_World, e: Ecs_Entity) -> bool { return ecs_alive(&w.ecs, e) }

// The first live entity with this name ({} if none).
ent_find :: proc(w: ^Ent_World, name: string) -> Ecs_Entity {
    e, ok := w.by_name[name]
    return ok && ecs_alive(&w.ecs, e) ? e : {}
}

// The entity spawned from a scene node ({} if none).
ent_from_node :: proc(w: ^Ent_World, id: Ed_Id) -> Ecs_Entity {
    e, ok := w.by_node[id]
    return ok && ecs_alive(&w.ecs, e) ? e : {}
}

ent_info :: proc(w: ^Ent_World, e: Ecs_Entity) -> ^Ent_Info { return ecs_get(&w.ecs, e, Ent_Info) }

ent_name :: proc(w: ^Ent_World, e: Ecs_Entity) -> string {
    if i := ent_info(w, e); i != nil { return i.name }
    return ""
}

ent_parent :: proc(w: ^Ent_World, e: Ecs_Entity) -> Ecs_Entity {
    if i := ent_info(w, e); i != nil { return i.parent }
    return {}
}

// Live entities with Ent_Info, in spawn order (by entity index then generation).
ent_all :: proc(w: ^Ent_World, allocator := context.allocator) -> []Ecs_Entity {
    out := make([dynamic]Ecs_Entity, 0, ecs_count(&w.ecs, Ent_Info), allocator)
    if raw, ok := w.ecs.pools[Ent_Info]; ok { append(&out, ..(^Ecs_Pool(Ent_Info))(raw).entities[:]) }
    slice.sort_by(out[:], proc(a, b: Ecs_Entity) -> bool { return a.index < b.index })
    return out[:]
}

ent_children :: proc(w: ^Ent_World, e: Ecs_Entity, allocator := context.allocator) -> []Ecs_Entity {
    out := make([dynamic]Ecs_Entity, allocator)
    if raw, ok := w.ecs.pools[Ent_Info]; ok {
        p := (^Ecs_Pool(Ent_Info))(raw)
        for info, i in p.data { if info.parent == e { append(&out, p.entities[i]) } }
    }
    slice.sort_by(out[:], proc(a, b: Ecs_Entity) -> bool { return a.index < b.index })
    return out[:]
}

// Entities whose "kind" prop equals kind, in spawn order.
ent_with_kind :: proc(w: ^Ent_World, kind: string, allocator := context.allocator) -> []Ecs_Entity {
    out := make([dynamic]Ecs_Entity, allocator)
    for e in ent_all(w, context.temp_allocator) {
        if ent_prop_string(w, e, "kind") == kind { append(&out, e) }
    }
    return out[:]
}

// ---- props (the scene's typed values, or set by code) ----

ent_has_prop :: proc(w: ^Ent_World, e: Ecs_Entity, key: string) -> bool {
    i := ent_info(w, e)
    return i != nil && key in i.props
}

ent_prop :: proc(w: ^Ent_World, e: Ecs_Entity, key: string) -> (Ed_Value, bool) {
    if i := ent_info(w, e); i != nil {
        v, ok := i.props[key]
        return v, ok
    }
    return nil, false
}

ent_set_prop :: proc(w: ^Ent_World, e: Ecs_Entity, key: string, value: Ed_Value) -> bool {
    i := ent_info(w, e)
    if i == nil { return false }
    a := ent_allocator(w)
    v := value
    if s, is_str := value.(string); is_str { v = strings.clone(s, a) }
    if _, exists := i.props[key]; exists { i.props[key] = v } else { i.props[strings.clone(key, a)] = v }
    return true
}

ent_prop_f32 :: proc(w: ^Ent_World, e: Ecs_Entity, key: string, default: f32 = 0) -> f32 {
    v, _ := ent_prop(w, e, key)
    switch x in v {
    case f64: return f32(x)
    case i64: return f32(x)
    case bool, string, [3]f32:
    }
    return default
}

ent_prop_int :: proc(w: ^Ent_World, e: Ecs_Entity, key: string, default := 0) -> int {
    v, _ := ent_prop(w, e, key)
    switch x in v {
    case i64: return int(x)
    case f64: return int(x)
    case bool, string, [3]f32:
    }
    return default
}

ent_prop_bool :: proc(w: ^Ent_World, e: Ecs_Entity, key: string, default := false) -> bool {
    v, _ := ent_prop(w, e, key)
    if b, ok := v.(bool); ok { return b }
    return default
}

ent_prop_string :: proc(w: ^Ent_World, e: Ecs_Entity, key: string, default := "") -> string {
    v, _ := ent_prop(w, e, key)
    if s, ok := v.(string); ok { return s }
    return default
}

ent_prop_vec3 :: proc(w: ^Ent_World, e: Ecs_Entity, key: string, default := [3]f32{}) -> [3]f32 {
    v, _ := ent_prop(w, e, key)
    if x, ok := v.([3]f32); ok { return x }
    return default
}

// ---- transforms ----

ent_transform :: proc(w: ^Ent_World, e: Ecs_Entity) -> ^Ent_Transform { return ecs_get(&w.ecs, e, Ent_Transform) }

ent_world :: proc(w: ^Ent_World, e: Ecs_Entity) -> linalg.Matrix4f32 {
    if t := ent_transform(w, e); t != nil { return t.world }
    return linalg.MATRIX4F32_IDENTITY
}

// World position.
ent_pos :: proc(w: ^Ent_World, e: Ecs_Entity) -> [3]f32 {
    m := ent_world(w, e)
    return {m[0, 3], m[1, 3], m[2, 3]}
}

// World yaw in radians (heading of +Z in the XZ plane), like scene_doc_yaw.
ent_yaw :: proc(w: ^Ent_World, e: Ecs_Entity) -> f32 {
    m := ent_world(w, e)
    return math.atan2(m[0, 2], m[2, 2])
}

// Sets the local transform and recomposes the world matrices of e and below.
ent_set_local :: proc(w: ^Ent_World, e: Ecs_Entity, local: Ed_Transform) -> bool {
    t := ent_transform(w, e)
    if t == nil { return false }
    t.local = local
    ent_recompose(w, e)
    return true
}

// Moves e (local position) and its subtree.
ent_set_pos :: proc(w: ^Ent_World, e: Ecs_Entity, pos: [3]f32) -> bool {
    t := ent_transform(w, e)
    if t == nil { return false }
    l := t.local
    l.pos = pos
    return ent_set_local(w, e, l)
}

// Recomposes the world matrix of e from its parent and local transform, then
// of its subtree. Call after changing Ent_Transform.local directly.
ent_recompose :: proc(w: ^Ent_World, e: Ecs_Entity) {
    t := ent_transform(w, e)
    if t == nil { return }
    pw := linalg.MATRIX4F32_IDENTITY
    if p := ent_parent(w, e); p != {} {
        if pt := ent_transform(w, p); pt != nil { pw = pt.world }
    }
    t.world = pw * scene_doc_local_matrix(t.local)
    for k in ent_children(w, e, context.temp_allocator) { ent_recompose(w, k) }
}

// Recomposes every world matrix (parents before children).
ent_update_transforms :: proc(w: ^Ent_World) {
    for e in ent_all(w, context.temp_allocator) {
        if ent_parent(w, e) == {} { ent_recompose(w, e) }
    }
}

// 2D views of the same transform: pos.xy, rot_deg.z (degrees) as the angle.
ent_pos2d :: proc(w: ^Ent_World, e: Ecs_Entity) -> [2]f32 { p := ent_pos(w, e); return {p.x, p.y} }

ent_angle2d :: proc(w: ^Ent_World, e: Ecs_Entity) -> f32 {
    m := ent_world(w, e)
    return math.atan2(m[1, 0], m[0, 0])
}

ent_set_pos2d :: proc(w: ^Ent_World, e: Ecs_Entity, pos: [2]f32) -> bool {
    t := ent_transform(w, e)
    if t == nil { return false }
    return ent_set_pos(w, e, {pos.x, pos.y, t.local.pos.z})
}
