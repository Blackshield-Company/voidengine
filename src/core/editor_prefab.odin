package voidengine

// Prefabs: a reusable node subtree with props, saved as its own file
// (*.vprefab.json, format "void.prefab", one root node) and placed in scenes as
// instances. An instance is an ordinary scene node whose "prefab" prop holds the
// prefab's path (relative to the project root, ending in .vprefab.json):
//
//   - the instance's own name and transform place the prefab root (the root's
//     transform in the prefab file is ignored);
//   - every other prop on the instance is an override: a plain key ("hp")
//     overrides the root's prop, a key with a name path ("Flame/color",
//     "Lamp/Flame/color") overrides the prop of the prefab node(s) at that path
//     below the root, through nested instances too;
//   - the prefab's children are not stored in the scene, so every instance
//     follows the prefab file when it changes.
//
// Prefabs nest (a prefab node may itself be an instance) and a prefab whose
// root is an instance is a variant of that prefab. Cycles are refused.
//
// The bodies of the prefabs a document uses live in Ed_Editor.prefabs, so
// editing a prefab (create, apply overrides) is an ordinary undoable command
// (Prefab_Set); edserver writes changed bodies next to the scene on save.
//
// Runtime: scene_doc_load expands every instance, so a game sees the prefab's
// nodes as ordinary scene nodes with world transforms and merged props.

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

ED_PREFAB_FORMAT :: "void.prefab"
ED_PREFAB_VERSION :: 1
ED_PREFAB_EXT :: ".vprefab.json"
ED_PREFAB_KEY :: "prefab"
ED_PREFAB_MAX_DEPTH :: 16

// One node produced by expanding an instance.
Ed_Prefab_Node :: struct {
    id, parent: Ed_Id,
    name:       string,
    transform:  Ed_Transform,
    props:      map[string]Ed_Value,
    path:       string, // name path below the outermost instance ("Lamp/Flame")
}

// Returns a prefab body by path.
Ed_Prefab_Reader :: #type proc(user: rawptr, path: string) -> (body: string, ok: bool)

// The node's prefab path if it is an instance, else "".
ed_prefab_of_node :: proc(n: ^Ed_Node) -> string {
    if s, ok := n.props[ED_PREFAB_KEY].(string); ok && strings.has_suffix(s, ED_PREFAB_EXT) { return s }
    return ""
}

ed_prefab_of :: proc(e: ^Ed_Editor, id: Ed_Id) -> string {
    n := ed_node(e, id)
    return n == nil ? "" : ed_prefab_of_node(n)
}

// A usable prefab path: relative, no "..", ends in .vprefab.json.
ed_prefab_path_ok :: proc(path: string) -> bool {
    if !strings.has_suffix(path, ED_PREFAB_EXT) || len(path) == len(ED_PREFAB_EXT) { return false }
    if path[0] == '/' || strings.contains_rune(path, '\\') || strings.contains_rune(path, 0) { return false }
    for part in strings.split(path, "/", context.temp_allocator) { if part == ".." { return false } }
    return true
}

// Override keys of an instance (every prop except "prefab"), sorted.
ed_prefab_overrides :: proc(e: ^Ed_Editor, id: Ed_Id, allocator := context.temp_allocator) -> []string {
    out := make([dynamic]string, allocator)
    n := ed_node(e, id)
    if n == nil || len(ed_prefab_of_node(n)) == 0 { return out[:] }
    for k in n.props { if k != ED_PREFAB_KEY { append(&out, k) } }
    slice.sort(out[:])
    return out[:]
}

// ---------------------------------------------------------------------------
// Expansion
// ---------------------------------------------------------------------------

@(private)
Ed_Prefab_Expander :: struct {
    read:    Ed_Prefab_Reader,
    user:    rawptr,
    next_id: Ed_Id,
    out:     ^[dynamic]Ed_Prefab_Node,
    recurse: bool, // false: one level (unpack), nested instances stay instances
    alloc:   mem.Allocator,
    stack:   [dynamic]string,
}

@(private)
ed_prefab_split_key :: proc(key: string) -> (node_path, prop: string) {
    i := strings.last_index_byte(key, '/')
    if i < 0 { return "", key }
    return key[:i], key[i + 1:]
}

// Parsed prefab body: nodes in depth-first order (root first), name paths.
@(private)
Ed_Prefab_Body :: struct {
    nodes: [dynamic]Ed_Scene_Node,
    paths: [dynamic]string, // "" for the root
    root:  int,
}

@(private)
ed_prefab_parse_body :: proc(path, text: string) -> (body: Ed_Prefab_Body, err: string) {
    ta := context.temp_allocator
    nodes, _, _, _, perr := ed_doc_parse(text, ED_PREFAB_FORMAT, ED_PREFAB_VERSION, ED_PREFAB_VERSION)
    if len(perr) > 0 { return {}, fmt.tprintf("prefab %s: %s", path, perr) }
    roots := 0
    for &n in nodes { if n.parent == 0 { roots += 1 } }
    if roots != 1 { return {}, fmt.tprintf("prefab %s: needs exactly one root node", path) }
    body.nodes = make([dynamic]Ed_Scene_Node, ta)
    body.paths = make([dynamic]string, ta)
    visit :: proc(all: []Ed_Scene_Node, parent: Ed_Id, prefix: string, body: ^Ed_Prefab_Body) {
        kids := make([dynamic]int, context.temp_allocator)
        for &n, i in all { if n.parent == parent { append(&kids, i) } }
        slice.sort_by(kids[:], proc(a, b: int) -> bool { return a < b })
        for i in kids {
            n := all[i]
            p := parent == 0 ? "" : (len(prefix) == 0 ? n.name : fmt.tprintf("%s/%s", prefix, n.name))
            append(&body.nodes, n)
            append(&body.paths, p)
            visit(all, n.id, p, body)
        }
    }
    visit(nodes[:], 0, "", &body)
    return body, ""
}

@(private)
ed_prefab_body_props :: proc(n: ^Ed_Scene_Node, a: mem.Allocator) -> map[string]Ed_Value {
    m := make(map[string]Ed_Value, a)
    for k, i in n.keys { m[k] = n.values[i] }
    return m
}

@(private)
ed_prefab_value_path :: proc(v: Ed_Value) -> string {
    if s, ok := v.(string); ok && strings.has_suffix(s, ED_PREFAB_EXT) { return s }
    return ""
}

// Expands the instance of `path` whose own props (overrides) are `own`, plus
// `extra` overrides handed down from an outer instance (they win). Children go
// to x.out (top-level ones with parent = inst). Returns the merged root props
// without the "prefab" key, except that a one-level expansion of a variant
// keeps it (pointing at the base prefab).
@(private)
ed_prefab_expand_one :: proc(x: ^Ed_Prefab_Expander, inst: Ed_Id, prefix, path: string, own, extra: map[string]Ed_Value) -> (root_props: map[string]Ed_Value, err: string) {
    if slice.contains(x.stack[:], path) {
        chain := strings.builder_make(context.temp_allocator)
        for s in x.stack { fmt.sbprintf(&chain, "%s -> ", s) }
        return nil, fmt.tprintf("prefab cycle: %s%s", strings.to_string(chain), path)
    }
    if len(x.stack) >= ED_PREFAB_MAX_DEPTH { return nil, fmt.tprintf("prefab %s: nested deeper than %d", path, ED_PREFAB_MAX_DEPTH) }
    text, ok := x.read(x.user, path)
    if !ok { return nil, fmt.tprintf("prefab %s: cannot read", path) }
    body, berr := ed_prefab_parse_body(path, text)
    if len(berr) > 0 { return nil, berr }
    append(&x.stack, path)
    defer pop(&x.stack)

    over := make(map[string]Ed_Value, x.alloc)
    for k, v in own { if k != ED_PREFAB_KEY { over[k] = v } }
    for k, v in extra { over[k] = v }

    root := &body.nodes[0]
    root_props = ed_prefab_body_props(root, x.alloc)
    if base := ed_prefab_value_path(root_props[ED_PREFAB_KEY]); len(base) > 0 {
        // a variant: the root is itself an instance of `base`
        if !x.recurse {
            for k, v in over { root_props[k] = v }
            return root_props, ""
        }
        return ed_prefab_expand_one(x, inst, prefix, base, root_props, over)
    }
    delete_key(&root_props, ED_PREFAB_KEY)
    for k, v in over { if !strings.contains_rune(k, '/') { root_props[k] = v } }

    ids := make([]Ed_Id, len(body.nodes), context.temp_allocator)
    ids[0] = inst
    for i in 1 ..< len(body.nodes) {
        bn := &body.nodes[i]
        bpath := body.paths[i]
        parent := inst
        for j in 0 ..< i { if body.nodes[j].id == bn.parent { parent = ids[j]; break } }
        props := ed_prefab_body_props(bn, x.alloc)
        deeper := make(map[string]Ed_Value, x.alloc)
        for k, v in over {
            np, prop := ed_prefab_split_key(k)
            if np == bpath { props[prop] = v; continue }
            if strings.has_prefix(np, bpath) && len(np) > len(bpath) && np[len(bpath)] == '/' {
                deeper[k[len(bpath) + 1:]] = v
            }
        }
        sub := ed_prefab_value_path(props[ED_PREFAB_KEY])
        if len(sub) > 0 && !x.recurse {
            for k, v in deeper { props[k] = v }
        }
        id := x.next_id
        x.next_id += 1
        ids[i] = id
        full := len(prefix) == 0 ? strings.clone(bpath, x.alloc) : fmt.aprintf("%s/%s", prefix, bpath, allocator = x.alloc)
        append(x.out, Ed_Prefab_Node{id = id, parent = parent, name = strings.clone(bn.name, x.alloc), transform = bn.transform, props = props, path = full})
        if len(sub) > 0 && x.recurse {
            at := len(x.out) - 1
            sub_props, serr := ed_prefab_expand_one(x, id, full, sub, props, deeper)
            if len(serr) > 0 { return nil, serr }
            sub_props[ED_PREFAB_KEY] = sub
            x.out[at].props = sub_props
        }
    }
    return root_props, ""
}

// Expands one instance node for display or inspection without touching the
// document: children (recursively) are appended to `out` with ids from
// `next_id` on; root_props are the instance's merged props.
ed_prefab_expand_view :: proc(e: ^Ed_Editor, inst: Ed_Id, read: Ed_Prefab_Reader, user: rawptr, next_id: ^Ed_Id, out: ^[dynamic]Ed_Prefab_Node, allocator := context.temp_allocator) -> (root_props: map[string]Ed_Value, err: string) {
    n := ed_node(e, inst)
    if n == nil { return nil, "node does not exist" }
    path := ed_prefab_of_node(n)
    if len(path) == 0 { return nil, "node is not a prefab instance" }
    x := Ed_Prefab_Expander{read = read, user = user, next_id = next_id^, out = out, recurse = true, alloc = allocator}
    x.stack = make([dynamic]string, context.temp_allocator)
    root_props, err = ed_prefab_expand_one(&x, inst, "", path, n.props, nil)
    next_id^ = x.next_id
    return
}

// Expands every prefab instance of the document in place (what a game loads):
// each instance node gets its merged props (the "prefab" key kept), prefab
// children become ordinary nodes appended after the existing ones. `origin`
// maps every instance node and every expanded node to its outermost scene
// instance. Not undoable: meant for a runtime copy of the document.
ed_prefab_expand_document :: proc(e: ^Ed_Editor, read: Ed_Prefab_Reader, user: rawptr) -> (origin: map[Ed_Id]Ed_Id, err: string) {
    origin = make(map[Ed_Id]Ed_Id, allocator = context.temp_allocator)
    count := len(e.nodes)
    for i in 0 ..< count {
        n := &e.nodes[i]
        if !n.alive { continue }
        path := ed_prefab_of_node(n)
        if len(path) == 0 { continue }
        out := make([dynamic]Ed_Prefab_Node, context.temp_allocator)
        x := Ed_Prefab_Expander{read = read, user = user, next_id = Ed_Id(len(e.nodes) + 1), out = &out, recurse = true, alloc = context.temp_allocator}
        x.stack = make([dynamic]string, context.temp_allocator)
        root_props, xerr := ed_prefab_expand_one(&x, n.id, "", path, n.props, nil)
        if len(xerr) > 0 { return origin, fmt.tprintf("node %d (%s): %s", n.id, n.name, xerr) }
        a := e.alloc
        props := make(map[string]Ed_Value, a)
        for k, v in root_props { props[strings.clone(k, a)] = ed_prefab_clone_value(v, a) }
        props[ED_PREFAB_KEY] = strings.clone(path, a)
        e.nodes[i].props = props
        origin[e.nodes[i].id] = e.nodes[i].id
        for &o in out {
            p := make(map[string]Ed_Value, a)
            for k, v in o.props { p[strings.clone(k, a)] = ed_prefab_clone_value(v, a) }
            append(&e.nodes, Ed_Node{id = o.id, name = strings.clone(o.name, a), parent = o.parent, transform = o.transform, props = p, alive = true})
            origin[o.id] = e.nodes[i].id
        }
    }
    return origin, ""
}

@(private)
ed_prefab_clone_value :: proc(v: Ed_Value, a: mem.Allocator) -> Ed_Value {
    if s, ok := v.(string); ok { return strings.clone(s, a) }
    return v
}

// Reads bodies from the editor's own prefab table.
ed_prefab_read_loaded :: proc(user: rawptr, path: string) -> (string, bool) {
    e := (^Ed_Editor)(user)
    body, ok := e.prefabs[path]
    return body, ok
}

// ---------------------------------------------------------------------------
// Prefab file body
// ---------------------------------------------------------------------------

// Writes a void.prefab body for `nodes` (ids, parents and props as given; one
// node with parent 0).
ed_prefab_write_body :: proc(nodes: []Ed_Node, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    fmt.sbprintf(&b, `{{"format":%s,"version":%d,"nodes":[`, pj_tstr(ED_PREFAB_FORMAT), ED_PREFAB_VERSION)
    for &n, i in nodes {
        if i > 0 { strings.write_byte(&b, ',') }
        ed_proto_write_node(&b, &n)
    }
    strings.write_string(&b, "],\"assets\":[]}\n")
    return strings.to_string(b)
}

// Body of the subtree under `root` (root first, depth first by id; the root's
// transform reset, since an instance places it).
ed_prefab_body_of_subtree :: proc(e: ^Ed_Editor, root: Ed_Id, allocator := context.allocator) -> string {
    order := make([dynamic]Ed_Id, context.temp_allocator)
    append(&order, root)
    visit :: proc(e: ^Ed_Editor, parent: Ed_Id, out: ^[dynamic]Ed_Id) {
        for &n in e.nodes { if n.alive && n.parent == parent { append(out, n.id); visit(e, n.id, out) } }
    }
    visit(e, root, &order)
    remap := make(map[Ed_Id]Ed_Id, allocator = context.temp_allocator)
    for id, i in order { remap[id] = Ed_Id(i + 1) }
    nodes := make([]Ed_Node, len(order), context.temp_allocator)
    for id, i in order {
        src := ed_node(e, id)
        nodes[i] = Ed_Node{id = Ed_Id(i + 1), name = src.name, parent = i == 0 ? 0 : remap[src.parent], transform = i == 0 ? ED_TRANSFORM_IDENTITY : src.transform, props = src.props, alive = true}
    }
    return ed_prefab_write_body(nodes, allocator)
}

// ---------------------------------------------------------------------------
// Commands (each is one undo step)
// ---------------------------------------------------------------------------

// Turns the subtree under `root` into the prefab `path` and replaces it with an
// instance at the same place. Returns the instance id.
ed_prefab_create :: proc(e: ^Ed_Editor, root: Ed_Id, path: string) -> (Ed_Id, bool) {
    if !ed_prefab_path_ok(path) { e.error = "prefab path must be relative, without '..', ending in .vprefab.json"; return 0, false }
    if path in e.prefabs { e.error = "a prefab with that path is already loaded"; return 0, false }
    n := ed_node(e, root)
    if n == nil { e.error = "node does not exist"; return 0, false }
    for &m in e.nodes {
        if m.alive && ed_is_descendant(e, m.id, root) && ed_prefab_of_node(&m) == path { e.error = "a prefab cannot contain itself"; return 0, false }
    }
    body := ed_prefab_body_of_subtree(e, root, context.temp_allocator)
    name, parent, tf := strings.clone(n.name, context.temp_allocator), n.parent, n.transform
    ed_begin_group(e, fmt.tprintf("Create prefab %s", name))
    defer ed_end_group(e)
    if _, ok := ed_apply(e, {kind = .Prefab_Set, name = path, value = body}); !ok { return 0, false }
    if _, ok := ed_apply(e, {kind = .Delete_Node, target = root}); !ok { return 0, false }
    id, ok := ed_apply(e, {kind = .Create_Node, parent = parent, name = name, transform = tf})
    if !ok { return 0, false }
    if _, sok := ed_apply(e, {kind = .Set_Prop, target = id, key = ED_PREFAB_KEY, value = path}); !sok { return 0, false }
    return id, true
}

// Places an instance of a loaded prefab under `parent`.
ed_prefab_place :: proc(e: ^Ed_Editor, path: string, parent: Ed_Id, transform := ED_TRANSFORM_IDENTITY) -> (Ed_Id, bool) {
    text, loaded := e.prefabs[path]
    if !loaded { e.error = "prefab is not loaded"; return 0, false }
    body, berr := ed_prefab_parse_body(path, text)
    if len(berr) > 0 { e.error = "prefab body is not valid"; return 0, false }
    if parent != 0 && ed_node(e, parent) == nil { e.error = "parent does not exist"; return 0, false }
    // a prefab that cannot expand (a cycle through other prefabs) is refused
    out := make([dynamic]Ed_Prefab_Node, context.temp_allocator)
    x := Ed_Prefab_Expander{read = ed_prefab_read_loaded, user = e, next_id = ED_SCENE_MAX_ID + 1, out = &out, recurse = true, alloc = context.temp_allocator}
    x.stack = make([dynamic]string, context.temp_allocator)
    if _, xerr := ed_prefab_expand_one(&x, 0, "", path, nil, nil); len(xerr) > 0 { e.error = "prefab does not expand (cycle or missing nested prefab)"; return 0, false }
    name := body.nodes[0].name
    ed_begin_group(e, fmt.tprintf("Place %s", name))
    defer ed_end_group(e)
    id, ok := ed_apply(e, {kind = .Create_Node, parent = parent, name = name, transform = transform})
    if !ok { return 0, false }
    if _, sok := ed_apply(e, {kind = .Set_Prop, target = id, key = ED_PREFAB_KEY, value = path}); !sok { return 0, false }
    return id, true
}

// Sets an override on an instance: node_path "" = the prefab root.
ed_prefab_set_override :: proc(e: ^Ed_Editor, inst: Ed_Id, node_path, key: string, value: Ed_Value, merge_key: u64 = 0) -> bool {
    if len(ed_prefab_of(e, inst)) == 0 { e.error = "node is not a prefab instance"; return false }
    if key == ED_PREFAB_KEY || strings.contains_rune(key, '/') || len(key) == 0 { e.error = "bad override key"; return false }
    full := len(node_path) == 0 ? key : fmt.tprintf("%s/%s", node_path, key)
    return ed_set_prop(e, inst, full, value, merge_key)
}

// Removes one override (key) or all of them (key == "").
ed_prefab_revert :: proc(e: ^Ed_Editor, inst: Ed_Id, key := "") -> bool {
    if len(ed_prefab_of(e, inst)) == 0 { e.error = "node is not a prefab instance"; return false }
    keys := ed_prefab_overrides(e, inst)
    if len(key) > 0 {
        if !slice.contains(keys, key) { e.error = "no such override"; return false }
        keys = []string{key}
    }
    if len(keys) == 0 { e.error = "instance has no overrides"; return false }
    ed_begin_group(e, len(key) > 0 ? fmt.tprintf("Revert %s", key) : "Revert overrides")
    defer ed_end_group(e)
    for k in keys {
        if _, ok := ed_apply(e, {kind = .Set_Prop, target = inst, key = k, value = nil}); !ok { return false }
    }
    return true
}

// Writes the instance's overrides into its prefab (every instance follows) and
// clears them from the instance. Overrides that address no prefab node stay.
ed_prefab_apply :: proc(e: ^Ed_Editor, inst: Ed_Id) -> bool {
    path := ed_prefab_of(e, inst)
    if len(path) == 0 { e.error = "node is not a prefab instance"; return false }
    text, loaded := e.prefabs[path]
    if !loaded { e.error = "prefab is not loaded"; return false }
    body, berr := ed_prefab_parse_body(path, text)
    if len(berr) > 0 { e.error = "prefab body is not valid"; return false }
    keys := ed_prefab_overrides(e, inst)
    if len(keys) == 0 { e.error = "instance has no overrides"; return false }
    n := ed_node(e, inst)
    ta := context.temp_allocator
    props := make([]map[string]Ed_Value, len(body.nodes), ta)
    for &bn, i in body.nodes { props[i] = ed_prefab_body_props(&bn, ta) }
    applied := make([dynamic]string, ta)
    for k in keys {
        v := n.props[k]
        np, prop := ed_prefab_split_key(k)
        hit := false
        for p, i in body.paths { if p == np { props[i][prop] = v; hit = true } }
        if !hit {
            // inside a nested instance (or a variant root): the longest prefix
            // that is an instance takes the rest of the key as its override
            best := -1
            for p, i in body.paths {
                if len(ed_prefab_value_path(props[i][ED_PREFAB_KEY])) == 0 { continue }
                if len(p) == 0 || (strings.has_prefix(k, p) && len(k) > len(p) && k[len(p)] == '/') {
                    if best < 0 || len(p) > len(body.paths[best]) { best = i }
                }
            }
            if best >= 0 {
                bp := body.paths[best]
                props[best][len(bp) == 0 ? k : k[len(bp) + 1:]] = v
                hit = true
            }
        }
        if hit { append(&applied, k) }
    }
    if len(applied) == 0 { e.error = "no override addresses a node of the prefab"; return false }
    nodes := make([]Ed_Node, len(body.nodes), ta)
    for &bn, i in body.nodes {
        nodes[i] = Ed_Node{id = bn.id, name = bn.name, parent = bn.parent, transform = bn.transform, props = props[i], alive = true}
    }
    new_body := ed_prefab_write_body(nodes, ta)
    ed_begin_group(e, "Apply overrides to prefab")
    defer ed_end_group(e)
    if _, ok := ed_apply(e, {kind = .Prefab_Set, name = path, value = new_body}); !ok { return false }
    for k in applied {
        if _, ok := ed_apply(e, {kind = .Set_Prop, target = inst, key = k, value = nil}); !ok { return false }
    }
    return true
}

// Replaces an instance by a plain copy of its prefab (one level: nested
// instances stay instances, with the overrides that address them).
ed_prefab_unpack :: proc(e: ^Ed_Editor, inst: Ed_Id) -> bool {
    n := ed_node(e, inst)
    if n == nil { e.error = "node does not exist"; return false }
    path := ed_prefab_of_node(n)
    if len(path) == 0 { e.error = "node is not a prefab instance"; return false }
    out := make([dynamic]Ed_Prefab_Node, context.temp_allocator)
    x := Ed_Prefab_Expander{read = ed_prefab_read_loaded, user = e, next_id = ED_SCENE_MAX_ID + 1, out = &out, recurse = false, alloc = context.temp_allocator}
    x.stack = make([dynamic]string, context.temp_allocator)
    root_props, xerr := ed_prefab_expand_one(&x, inst, "", path, n.props, nil)
    if len(xerr) > 0 { e.error = "prefab does not expand (missing, invalid or a cycle)"; return false }
    ed_begin_group(e, fmt.tprintf("Unpack %s", n.name))
    defer ed_end_group(e)
    old := make([dynamic]string, context.temp_allocator)
    for k in n.props { append(&old, k) }
    slice.sort(old[:])
    for k in old {
        if k in root_props { continue }
        if _, ok := ed_apply(e, {kind = .Set_Prop, target = inst, key = k, value = nil}); !ok { return false }
    }
    if !ed_prefab_apply_props(e, inst, root_props) { return false }
    remap := make(map[Ed_Id]Ed_Id, allocator = context.temp_allocator)
    remap[inst] = inst
    for &o in out {
        id, ok := ed_apply(e, {kind = .Create_Node, parent = remap[o.parent], name = o.name, transform = o.transform})
        if !ok { return false }
        remap[o.id] = id
        if !ed_prefab_apply_props(e, id, o.props) { return false }
    }
    return true
}

@(private)
ed_prefab_apply_props :: proc(e: ^Ed_Editor, id: Ed_Id, props: map[string]Ed_Value) -> bool {
    keys := make([dynamic]string, context.temp_allocator)
    for k in props { append(&keys, k) }
    slice.sort(keys[:])
    for k in keys {
        if _, ok := ed_apply(e, {kind = .Set_Prop, target = id, key = k, value = props[k]}); !ok { return false }
    }
    return true
}
