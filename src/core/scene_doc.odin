package voidengine

// ============================================================================
// scene_doc — load a Studio scene (*.vscene.json) into a running game.
//
// Studio and edserver save levels as `void.scene` documents (editor_proto.odin:
// nodes with a parent, a name, a transform and typed props, plus an asset
// list). A game reads one at start-up and builds its world from it:
//
//   doc, err := ve.scene_doc_load("scenes/level.vscene.json")
//   if len(err) > 0 { report_eprintln(err); os.exit(1) }
//   defer ve.scene_doc_destroy(&doc)
//   for &n in doc.nodes {
//       switch ve.scene_doc_string(&n, "kind") {
//       case "enemy":  spawn_enemy(ve.scene_doc_pos(&n), ve.scene_doc_f32(&n, "hp", 10))
//       case "pickup": add_pickup(n.name, ve.scene_doc_pos(&n))
//       case "block":  add_block(n.world, ve.scene_doc_vec3(&n, "bounds", {0.5, 0.5, 0.5}))
//       }
//   }
//
// Node names, props and asset paths live in the document: clone what must
// outlive scene_doc_destroy. The same validation as the editor's own `load` runs (a file Studio can open,
// the game can open, and the reverse). World matrices compose parents with the
// editor's convention: T * Ry(yaw) * Rx(pitch) * Rz(roll) * S, rot_deg =
// (pitch, yaw, roll) in degrees (studio/src/math3d.ts).
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"

Scene_Doc_Node :: struct {
    id, parent: Ed_Id,
    name:       string,
    local:      Ed_Transform,
    world:      linalg.Matrix4f32,
    props:      ^map[string]Ed_Value,
    depth:      int, // 0 = top level
    instance:   Ed_Id, // the scene's prefab instance this node comes from (itself for an instance), 0 = authored directly
}

Scene_Doc_Asset :: struct {
    id:   Ed_Id,
    path: string,
    kind: string,
    settings: ^map[string]Ed_Value, // import settings (docs/EDITOR-PROTOCOL.md "Import settings")
}

Scene_Doc :: struct {
    proto:  Ed_Proto, // owns every string and map the nodes point at
    nodes:  [dynamic]Scene_Doc_Node, // parents before children, then by id
    assets: [dynamic]Scene_Doc_Asset,
}

// Rotation and scale part of a transform, the editor's convention.
scene_doc_local_matrix :: proc "contextless" (t: Ed_Transform) -> (m: linalg.Matrix4f32) {
    rx, ry, rz := math.to_radians(t.rot_deg.x), math.to_radians(t.rot_deg.y), math.to_radians(t.rot_deg.z)
    cx, sx := math.cos(rx), math.sin(rx)
    cy, sy := math.cos(ry), math.sin(ry)
    cz, sz := math.cos(rz), math.sin(rz)
    r00 := cy * cz + sy * sx * sz; r01 := -cy * sz + sy * sx * cz; r02 := sy * cx
    r10 := cx * sz;                r11 := cx * cz;                 r12 := -sx
    r20 := -sy * cz + cy * sx * sz; r21 := sy * sz + cy * sx * cz; r22 := cy * cx
    s := t.scale
    m = {
        r00 * s.x, r01 * s.y, r02 * s.z, t.pos.x,
        r10 * s.x, r11 * s.y, r12 * s.z, t.pos.y,
        r20 * s.x, r21 * s.y, r22 * s.z, t.pos.z,
        0, 0, 0, 1,
    }
    return
}

// Parse a document body. err is "" on success, else the same message the
// editor's `load` gives. Prefab instances are expanded with their files read
// relative to the working directory (see scene_doc_parse_in).
scene_doc_parse :: proc(text: string) -> (doc: Scene_Doc, err: string) {
    return scene_doc_parse_in(text, "")
}

@(private="file")
scene_doc_prefab_reader :: proc(user: rawptr, path: string) -> (string, bool) {
    root := (^string)(user)^
    full := len(root) == 0 ? path : fmt.tprintf("%s/%s", root, path)
    data, ok := asset_read(full, context.temp_allocator)
    return string(data), ok
}

// Parse a document body whose prefab paths are relative to `root` (the
// project directory; "" = the working directory, as games run). Every prefab
// instance is expanded: its prefab's nodes become ordinary nodes under it (with
// the instance's overrides merged in), each with `instance` set.
scene_doc_parse_in :: proc(text: string, root: string) -> (doc: Scene_Doc, err: string) {
    if !ed_proto_init(&doc.proto, len(root) == 0 ? "." : root) { return {}, "cannot initialise the document" }
    if e := ed_proto_load_document(&doc.proto, text); len(e) > 0 {
        ed_proto_destroy(&doc.proto)
        return {}, e
    }
    ed := &doc.proto.ed
    root_copy := root
    origin, xerr := ed_prefab_expand_document(ed, scene_doc_prefab_reader, &root_copy)
    if len(xerr) > 0 {
        ed_proto_destroy(&doc.proto)
        return {}, xerr
    }
    // order: depth first by id, so a node's parent is always earlier
    order := make([dynamic]Ed_Id, context.temp_allocator)
    visit :: proc(ed: ^Ed_Editor, parent: Ed_Id, out: ^[dynamic]Ed_Id) {
        for &n in ed.nodes {
            if n.alive && n.parent == parent { append(out, n.id); visit(ed, n.id, out) }
        }
    }
    visit(ed, 0, &order)
    index := make(map[Ed_Id]int, allocator = context.temp_allocator)
    for id in order {
        n := ed_node(ed, id)
        local := scene_doc_local_matrix(n.transform)
        world := local
        depth := 0
        if n.parent != 0 {
            p := &doc.nodes[index[n.parent]]
            world = p.world * local
            depth = p.depth + 1
        }
        index[id] = len(doc.nodes)
        append(&doc.nodes, Scene_Doc_Node{id = id, parent = n.parent, name = n.name, local = n.transform, world = world, props = &n.props, depth = depth, instance = origin[id]})
    }
    for &a in ed.assets {
        if a.alive { append(&doc.assets, Scene_Doc_Asset{a.id, a.path, a.kind, &a.settings}) }
    }
    return doc, ""
}

scene_doc_load :: proc(path: string) -> (doc: Scene_Doc, err: string) {
    data, rok := asset_read(path, context.temp_allocator)
    if !rok { return {}, "cannot read scene file" }
    return scene_doc_parse(string(data))
}

// Load `path` (relative to `root`) with prefab paths relative to `root`, as
// edserver resolves them for a project.
scene_doc_load_in :: proc(root, path: string) -> (doc: Scene_Doc, err: string) {
    data, rok := asset_read(fmt.tprintf("%s/%s", root, path), context.temp_allocator)
    if !rok { return {}, "cannot read scene file" }
    return scene_doc_parse_in(string(data), root)
}

scene_doc_destroy :: proc(doc: ^Scene_Doc) {
    delete(doc.nodes)
    delete(doc.assets)
    ed_proto_destroy(&doc.proto)
    doc^ = {}
}

scene_doc_find :: proc(doc: ^Scene_Doc, name: string) -> ^Scene_Doc_Node {
    for &n in doc.nodes { if n.name == name { return &n } }
    return nil
}

// World position (translation of the world matrix).
scene_doc_pos :: proc "contextless" (n: ^Scene_Doc_Node) -> [3]f32 { return {n.world[0, 3], n.world[1, 3], n.world[2, 3]} }

// World yaw in radians (heading of the node's +Z axis in the XZ plane).
scene_doc_yaw :: proc "contextless" (n: ^Scene_Doc_Node) -> f32 { return math.atan2(n.world[0, 2], n.world[2, 2]) }

scene_doc_has :: proc(n: ^Scene_Doc_Node, key: string) -> bool { return key in n.props^ }

scene_doc_f32 :: proc(n: ^Scene_Doc_Node, key: string, default: f32 = 0) -> f32 {
    switch v in n.props^[key] {
    case f64: return f32(v)
    case i64: return f32(v)
    case bool, string, [3]f32:
    }
    return default
}

scene_doc_int :: proc(n: ^Scene_Doc_Node, key: string, default := 0) -> int {
    switch v in n.props^[key] {
    case i64: return int(v)
    case f64: return int(v)
    case bool, string, [3]f32:
    }
    return default
}

scene_doc_bool :: proc(n: ^Scene_Doc_Node, key: string, default := false) -> bool {
    if v, ok := n.props^[key].(bool); ok { return v }
    return default
}

scene_doc_string :: proc(n: ^Scene_Doc_Node, key: string, default := "") -> string {
    if v, ok := n.props^[key].(string); ok { return v }
    return default
}

scene_doc_vec3 :: proc(n: ^Scene_Doc_Node, key: string, default := [3]f32{}) -> [3]f32 {
    if v, ok := n.props^[key].([3]f32); ok { return v }
    return default
}
