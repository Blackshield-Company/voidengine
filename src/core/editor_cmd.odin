package voidengine

// Editor command layer: every edit to an editor document is an Ed_Cmd that is
// applied through ed_apply, recorded in a linear history and can be undone and
// redone. UI panels, scripts, replays and (later) an MCP server or the in-editor
// playtest partner all go through this one entry point, so every change is visible,
// reversible and loggable. See docs/EDITOR-ROADMAP.md.
//
// Document model: a flat table of nodes (scene tree via parent ids, transform,
// typed properties) plus an asset table. Ids are stable: deleting marks the
// node (and its subtree) dead instead of freeing it, so undo just revives it
// and replayed logs keep referring to the same ids.
//
// Continuous edits (a gizmo drag, a slider) pass the same non-zero merge_key on
// every step; consecutive commands of the same kind, target, key and merge_key
// collapse into one history entry that undoes to the value before the drag.
// ed_begin_group/ed_end_group wrap several commands into one undo step.
//
// Serialization: ed_cmd_to_json / ed_cmd_from_json give one JSON object per
// command (the "wire" form, no undo data), so sessions can be logged and
// replayed (ed_replay) deterministically. editor_history.odin keeps the history
// itself, undo data included, on disk between editor sessions.
//
// Memory: all document and history strings live in the editor's arena and are
// released by ed_destroy.

import "core:encoding/json"
import "core:mem"
import "core:mem/virtual"
import "core:strings"

Ed_Id :: distinct i64 // 0 = none / root

Ed_Value :: union {
    bool,
    i64,
    f64,
    string,
    [3]f32,
}

Ed_Transform :: struct {
    pos:     [3]f32,
    rot_deg: [3]f32,
    scale:   [3]f32,
}

ED_TRANSFORM_IDENTITY :: Ed_Transform{scale = {1, 1, 1}}

Ed_Node :: struct {
    id:        Ed_Id,
    name:      string,
    parent:    Ed_Id,
    transform: Ed_Transform,
    props:     map[string]Ed_Value,
    alive:     bool,
}

Ed_Asset :: struct {
    id:       Ed_Id,
    path:     string,
    kind:     string,
    alive:    bool,
    settings: map[string]Ed_Value, // import settings; keys with '@' are the editor's own (editor_assets.odin)
}

Ed_Cmd_Kind :: enum u8 {
    None,
    Create_Node,
    Delete_Node,
    Reparent,
    Rename,
    Set_Transform,
    Set_Prop,
    Asset_Add,
    Asset_Remove,
    Asset_Rename,
    Prefab_Set, // name = prefab path, value = document body (string) or nil to forget it
    Asset_Prop, // an import setting: key, value (nil = remove it)
}

Ed_Cmd :: struct {
    kind:      Ed_Cmd_Kind,
    target:    Ed_Id,        // node or asset id (Create_Node/Asset_Add: filled on apply)
    parent:    Ed_Id,        // Create_Node, Reparent
    name:      string,       // Create_Node/Rename name, Asset path
    key:       string,       // Set_Prop / Asset_Prop key, Asset kind
    value:     Ed_Value,     // Set_Prop, Asset_Prop (nil = remove it)
    transform: Ed_Transform, // Set_Transform, Create_Node
    merge_key: u64,          // non-zero: collapse with the previous identical-kind edit
    // undo data, filled by ed_apply
    prev_value:     Ed_Value,
    had_prev:       bool,
    prev_transform: Ed_Transform,
    prev_parent:    Ed_Id,
    prev_name:      string,
    removed:        []Ed_Id, // Delete_Node: the subtree marked dead
}

Ed_Event :: enum u8 { Apply, Undo, Redo }

Ed_Listener :: #type proc(user: rawptr, event: Ed_Event, cmd: ^Ed_Cmd)

Ed_Entry :: struct {
    label:  string,
    cmds:   [dynamic]Ed_Cmd,
    issuer: string, // Ed_Editor.issuer when the step was made ("" = not said)
}

Ed_Editor :: struct {
    arena:         virtual.Arena,
    alloc:         mem.Allocator,
    nodes:         [dynamic]Ed_Node,  // index = id - 1
    assets:        [dynamic]Ed_Asset, // index = id - 1
    history:       [dynamic]Ed_Entry,
    cursor:        int,               // entries [0, cursor) are applied
    group_depth:   int,
    group_open:    bool,
    merge_open:    bool,              // the top entry may still absorb merges
    listener:      Ed_Listener,
    listener_user: rawptr,
    error:         string,            // last refusal reason (static string)
    prefabs:       map[string]string, // prefab path -> void.prefab body (editor_prefab.odin)
    issuer:        string,            // who is editing now (ui, script, plugin, partner): new steps record it
}

ed_init :: proc(e: ^Ed_Editor) -> bool {
    if virtual.arena_init_growing(&e.arena) != nil { return false }
    e.alloc = virtual.arena_allocator(&e.arena)
    e.nodes = make([dynamic]Ed_Node, e.alloc)
    e.assets = make([dynamic]Ed_Asset, e.alloc)
    e.history = make([dynamic]Ed_Entry, e.alloc)
    e.prefabs = make(map[string]string, e.alloc)
    return true
}

ed_destroy :: proc(e: ^Ed_Editor) {
    virtual.arena_destroy(&e.arena)
    e^ = {}
}

ed_node :: proc(e: ^Ed_Editor, id: Ed_Id) -> ^Ed_Node {
    i := int(id) - 1
    if i < 0 || i >= len(e.nodes) || !e.nodes[i].alive { return nil }
    return &e.nodes[i]
}

ed_asset :: proc(e: ^Ed_Editor, id: Ed_Id) -> ^Ed_Asset {
    i := int(id) - 1
    if i < 0 || i >= len(e.assets) || !e.assets[i].alive { return nil }
    return &e.assets[i]
}

ed_can_undo :: proc(e: ^Ed_Editor) -> bool { return e.cursor > 0 && e.group_depth == 0 }
ed_can_redo :: proc(e: ^Ed_Editor) -> bool { return e.cursor < len(e.history) && e.group_depth == 0 }

// Label of the step ed_undo would revert ("" if none).
ed_undo_label :: proc(e: ^Ed_Editor) -> string { return e.cursor > 0 ? e.history[e.cursor - 1].label : "" }
ed_redo_label :: proc(e: ^Ed_Editor) -> string { return e.cursor < len(e.history) ? e.history[e.cursor].label : "" }

// Who made the step ed_undo would revert / ed_redo would apply ("" if none, or not said).
ed_undo_issuer :: proc(e: ^Ed_Editor) -> string { return e.cursor > 0 ? e.history[e.cursor - 1].issuer : "" }
ed_redo_issuer :: proc(e: ^Ed_Editor) -> string { return e.cursor < len(e.history) ? e.history[e.cursor].issuer : "" }

ed_is_descendant :: proc(e: ^Ed_Editor, id, ancestor: Ed_Id) -> bool {
    cur := id
    for guard := 0; cur != 0 && guard <= len(e.nodes); guard += 1 {
        if cur == ancestor { return true }
        i := int(cur) - 1
        if i < 0 || i >= len(e.nodes) { return false }
        cur = e.nodes[i].parent
    }
    return false
}

ed_children :: proc(e: ^Ed_Editor, parent: Ed_Id, allocator := context.temp_allocator) -> []Ed_Id {
    out := make([dynamic]Ed_Id, allocator)
    for &n in e.nodes { if n.alive && n.parent == parent { append(&out, n.id) } }
    return out[:]
}

ed_begin_group :: proc(e: ^Ed_Editor, label: string) {
    if e.group_depth == 0 {
        ed_truncate_redo(e)
        append(&e.history, Ed_Entry{label = strings.clone(label, e.alloc), cmds = make([dynamic]Ed_Cmd, e.alloc), issuer = strings.clone(e.issuer, e.alloc)})
        e.cursor = len(e.history)
        e.group_open = true
        e.merge_open = false
    }
    e.group_depth += 1
}

ed_end_group :: proc(e: ^Ed_Editor) {
    if e.group_depth == 0 { return }
    e.group_depth -= 1
    if e.group_depth == 0 {
        e.group_open = false
        if len(e.history) > 0 && len(e.history[len(e.history) - 1].cmds) == 0 {
            pop(&e.history)
            e.cursor = len(e.history)
        }
    }
}

@(private)
ed_truncate_redo :: proc(e: ^Ed_Editor) {
    if e.cursor < len(e.history) { resize(&e.history, e.cursor) }
}

@(private="file")
ed_clone_value :: proc(v: Ed_Value, a: mem.Allocator) -> Ed_Value {
    if s, ok := v.(string); ok { return strings.clone(s, a) }
    return v
}

@(private="file")
ed_kind_label :: proc(k: Ed_Cmd_Kind) -> string {
    switch k {
    case .None: return "none"
    case .Create_Node: return "Create"
    case .Delete_Node: return "Delete"
    case .Reparent: return "Reparent"
    case .Rename: return "Rename"
    case .Set_Transform: return "Transform"
    case .Set_Prop: return "Set property"
    case .Asset_Add: return "Add asset"
    case .Asset_Remove: return "Remove asset"
    case .Asset_Rename: return "Rename asset"
    case .Prefab_Set: return "Set prefab"
    case .Asset_Prop: return "Import setting"
    }
    return "?"
}

// Validates and executes cmd, fills its undo data. Does not touch history.
@(private)
ed_execute :: proc(e: ^Ed_Editor, c: ^Ed_Cmd) -> bool {
    a := e.alloc
    switch c.kind {
    case .None:
        e.error = "empty command"
        return false
    case .Create_Node:
        if c.parent != 0 && ed_node(e, c.parent) == nil { e.error = "parent does not exist"; return false }
        if c.target != 0 {
            // redo of a creation, or a replayed log that names its ids (see ed_apply)
            i := int(c.target) - 1
            if i < 0 || i > len(e.nodes) { e.error = "bad node id"; return false }
            if i == len(e.nodes) {
                append(&e.nodes, Ed_Node{id = c.target, props = make(map[string]Ed_Value, a)})
            } else if e.nodes[i].alive {
                e.error = "node id already in use"
                return false
            }
            n := &e.nodes[i]
            n.alive = true
            n.name = strings.clone(c.name, a)
            n.parent = c.parent
            n.transform = c.transform
            return true
        }
        id := Ed_Id(len(e.nodes) + 1)
        append(&e.nodes, Ed_Node{id = id, name = strings.clone(c.name, a), parent = c.parent, transform = c.transform, props = make(map[string]Ed_Value, a), alive = true})
        c.target = id
        return true
    case .Delete_Node:
        if ed_node(e, c.target) == nil { e.error = "node does not exist"; return false }
        removed := make([dynamic]Ed_Id, a)
        for &n in e.nodes {
            if n.alive && ed_is_descendant(e, n.id, c.target) { append(&removed, n.id) }
        }
        for id in removed { e.nodes[int(id) - 1].alive = false }
        c.removed = removed[:]
        return true
    case .Reparent:
        n := ed_node(e, c.target)
        if n == nil { e.error = "node does not exist"; return false }
        if c.parent != 0 && ed_node(e, c.parent) == nil { e.error = "parent does not exist"; return false }
        if c.parent != 0 && ed_is_descendant(e, c.parent, c.target) { e.error = "cannot parent a node under itself"; return false }
        c.prev_parent = n.parent
        n.parent = c.parent
        return true
    case .Rename:
        n := ed_node(e, c.target)
        if n == nil { e.error = "node does not exist"; return false }
        c.prev_name = n.name
        n.name = strings.clone(c.name, a)
        return true
    case .Set_Transform:
        n := ed_node(e, c.target)
        if n == nil { e.error = "node does not exist"; return false }
        c.prev_transform = n.transform
        n.transform = c.transform
        return true
    case .Set_Prop:
        n := ed_node(e, c.target)
        if n == nil { e.error = "node does not exist"; return false }
        if len(c.key) == 0 { e.error = "empty property key"; return false }
        c.prev_value, c.had_prev = n.props[c.key]
        if c.value == nil {
            delete_key(&n.props, c.key)
        } else {
            n.props[strings.clone(c.key, a)] = ed_clone_value(c.value, a)
        }
        return true
    case .Asset_Add:
        if len(c.name) == 0 { e.error = "empty asset path"; return false }
        if c.target != 0 {
            i := int(c.target) - 1
            if i < 0 || i > len(e.assets) || (i < len(e.assets) && e.assets[i].alive) { e.error = "bad asset id"; return false }
            if i == len(e.assets) { append(&e.assets, Ed_Asset{id = c.target}) }
            e.assets[i] = {id = c.target, path = strings.clone(c.name, a), kind = strings.clone(c.key, a), alive = true}
            return true
        }
        id := Ed_Id(len(e.assets) + 1)
        append(&e.assets, Ed_Asset{id = id, path = strings.clone(c.name, a), kind = strings.clone(c.key, a), alive = true})
        c.target = id
        return true
    case .Asset_Remove:
        s := ed_asset(e, c.target)
        if s == nil { e.error = "asset does not exist"; return false }
        s.alive = false
        return true
    case .Asset_Rename:
        s := ed_asset(e, c.target)
        if s == nil { e.error = "asset does not exist"; return false }
        if len(c.name) == 0 { e.error = "empty asset path"; return false }
        c.prev_name = s.path
        s.path = strings.clone(c.name, a)
        return true
    case .Prefab_Set:
        if len(c.name) == 0 { e.error = "empty prefab path"; return false }
        body, is_body := c.value.(string)
        if c.value != nil && !is_body { e.error = "prefab body must be a string"; return false }
        prev, had := e.prefabs[c.name]
        c.prev_value, c.had_prev = had ? Ed_Value(prev) : nil, had
        if c.value == nil {
            delete_key(&e.prefabs, c.name)
        } else {
            e.prefabs[strings.clone(c.name, a)] = strings.clone(body, a)
        }
        return true
    case .Asset_Prop:
        s := ed_asset(e, c.target)
        if s == nil { e.error = "asset does not exist"; return false }
        if len(c.key) == 0 { e.error = "empty setting key"; return false }
        c.prev_value, c.had_prev = s.settings[c.key]
        if c.value == nil {
            delete_key(&s.settings, c.key)
        } else {
            if s.settings == nil { s.settings = make(map[string]Ed_Value, a) }
            s.settings[strings.clone(c.key, a)] = ed_clone_value(c.value, a)
        }
        return true
    }
    return false
}

@(private)
ed_revert :: proc(e: ^Ed_Editor, c: ^Ed_Cmd) {
    switch c.kind {
    case .None:
    case .Create_Node:
        // the node and anything created under it later was already reverted
        e.nodes[int(c.target) - 1].alive = false
    case .Delete_Node:
        for id in c.removed { e.nodes[int(id) - 1].alive = true }
    case .Reparent:
        e.nodes[int(c.target) - 1].parent = c.prev_parent
    case .Rename:
        e.nodes[int(c.target) - 1].name = c.prev_name
    case .Set_Transform:
        e.nodes[int(c.target) - 1].transform = c.prev_transform
    case .Set_Prop:
        n := &e.nodes[int(c.target) - 1]
        if c.had_prev {
            n.props[strings.clone(c.key, e.alloc)] = c.prev_value
        } else {
            delete_key(&n.props, c.key)
        }
    case .Asset_Add:
        e.assets[int(c.target) - 1].alive = false
    case .Asset_Remove:
        e.assets[int(c.target) - 1].alive = true
    case .Asset_Rename:
        e.assets[int(c.target) - 1].path = c.prev_name
    case .Prefab_Set:
        if c.had_prev {
            e.prefabs[strings.clone(c.name, e.alloc)] = c.prev_value.(string)
        } else {
            delete_key(&e.prefabs, c.name)
        }
    case .Asset_Prop:
        s := &e.assets[int(c.target) - 1]
        if c.had_prev {
            s.settings[strings.clone(c.key, e.alloc)] = c.prev_value
        } else {
            delete_key(&s.settings, c.key)
        }
    }
}

@(private="file")
ed_mergeable :: proc(prev, next: ^Ed_Cmd) -> bool {
    return next.merge_key != 0 && prev.merge_key == next.merge_key && prev.kind == next.kind &&
        prev.target == next.target && prev.key == next.key && (next.kind == .Set_Transform || next.kind == .Set_Prop || next.kind == .Asset_Prop)
}

// Applies an edit and records it. Returns the target id (the new id for
// Create_Node / Asset_Add) and false (with e.error) if the edit was refused.
// A creation may name its id (a replayed log does), but only a new one: a deleted
// node or asset keeps its record under its id for undo.
ed_apply :: proc(e: ^Ed_Editor, cmd: Ed_Cmd, label := "") -> (Ed_Id, bool) {
    c := cmd
    c.name = strings.clone(cmd.name, e.alloc)
    c.key = strings.clone(cmd.key, e.alloc)
    c.value = ed_clone_value(cmd.value, e.alloc)
    if c.kind == .Create_Node && c.transform == {} { c.transform = ED_TRANSFORM_IDENTITY }
    e.error = ""
    if c.target > 0 && ((c.kind == .Create_Node && int(c.target) <= len(e.nodes)) || (c.kind == .Asset_Add && int(c.target) <= len(e.assets))) {
        e.error = "ids are not used twice (0 = pick one)"
        return 0, false
    }
    // merge into the previous step of a continuous edit
    if !e.group_open && e.merge_open && e.cursor == len(e.history) && e.cursor > 0 {
        top := &e.history[e.cursor - 1]
        if len(top.cmds) == 1 && ed_mergeable(&top.cmds[0], &c) {
            prev := &top.cmds[0]
            keep_value, keep_had, keep_tf := prev.prev_value, prev.had_prev, prev.prev_transform
            if !ed_execute(e, &c) { return 0, false }
            c.prev_value, c.had_prev, c.prev_transform = keep_value, keep_had, keep_tf
            prev^ = c
            if e.listener != nil { e.listener(e.listener_user, .Apply, prev) }
            return c.target, true
        }
    }
    if !ed_execute(e, &c) { return 0, false }
    if e.group_open {
        top := &e.history[len(e.history) - 1]
        append(&top.cmds, c)
        if e.listener != nil { e.listener(e.listener_user, .Apply, &top.cmds[len(top.cmds) - 1]) }
    } else {
        ed_truncate_redo(e)
        entry := Ed_Entry{label = strings.clone(len(label) > 0 ? label : ed_kind_label(c.kind), e.alloc), cmds = make([dynamic]Ed_Cmd, e.alloc), issuer = strings.clone(e.issuer, e.alloc)}
        append(&entry.cmds, c)
        append(&e.history, entry)
        e.cursor = len(e.history)
        e.merge_open = c.merge_key != 0
        top := &e.history[e.cursor - 1]
        if e.listener != nil { e.listener(e.listener_user, .Apply, &top.cmds[0]) }
    }
    return c.target, true
}

// Ends a continuous edit: the next edit with the same merge_key starts a new
// undo step (call on mouse-up / slider release).
ed_commit_merge :: proc(e: ^Ed_Editor) { e.merge_open = false }

// Forget the undo history (the document stays as it is): the current state
// becomes the baseline, e.g. after a game binds its live state into the
// document, so an editor's undo cannot unbind it. No-op inside a group.
ed_clear_history :: proc(e: ^Ed_Editor) {
    if e.group_depth > 0 { return }
    clear(&e.history)
    e.cursor = 0
    e.merge_open = false
}

ed_undo :: proc(e: ^Ed_Editor) -> bool {
    if !ed_can_undo(e) { return false }
    e.cursor -= 1
    entry := &e.history[e.cursor]
    #reverse for &c in entry.cmds {
        ed_revert(e, &c)
        if e.listener != nil { e.listener(e.listener_user, .Undo, &c) }
    }
    e.merge_open = false
    return true
}

// Executes a recorded command again.
@(private)
ed_reapply :: proc(e: ^Ed_Editor, c: ^Ed_Cmd) -> bool {
    keep := c^
    if !ed_execute(e, c) { return false }
    // keep the original undo data for merged edits (pre-drag value)
    if c.kind == .Set_Prop || c.kind == .Asset_Prop { c.prev_value, c.had_prev = keep.prev_value, keep.had_prev }
    if c.kind == .Set_Transform { c.prev_transform = keep.prev_transform }
    if c.kind == .Prefab_Set { c.prev_value, c.had_prev = keep.prev_value, keep.had_prev }
    return true
}

ed_redo :: proc(e: ^Ed_Editor) -> bool {
    if !ed_can_redo(e) { return false }
    entry := &e.history[e.cursor]
    for &c in entry.cmds {
        if !ed_reapply(e, &c) { return false } // cannot happen on a consistent history
        if e.listener != nil { e.listener(e.listener_user, .Redo, &c) }
    }
    e.cursor += 1
    e.merge_open = false
    return true
}

// ---------------------------------------------------------------------------
// Convenience constructors (what UI code calls)
// ---------------------------------------------------------------------------

ed_create_node :: proc(e: ^Ed_Editor, parent: Ed_Id, name: string, transform := ED_TRANSFORM_IDENTITY) -> (Ed_Id, bool) {
    return ed_apply(e, {kind = .Create_Node, parent = parent, name = name, transform = transform})
}
ed_delete_node :: proc(e: ^Ed_Editor, id: Ed_Id) -> bool { _, ok := ed_apply(e, {kind = .Delete_Node, target = id}); return ok }
ed_reparent :: proc(e: ^Ed_Editor, id, parent: Ed_Id) -> bool { _, ok := ed_apply(e, {kind = .Reparent, target = id, parent = parent}); return ok }
ed_rename :: proc(e: ^Ed_Editor, id: Ed_Id, name: string) -> bool { _, ok := ed_apply(e, {kind = .Rename, target = id, name = name}); return ok }
ed_set_transform :: proc(e: ^Ed_Editor, id: Ed_Id, t: Ed_Transform, merge_key: u64 = 0) -> bool {
    _, ok := ed_apply(e, {kind = .Set_Transform, target = id, transform = t, merge_key = merge_key})
    return ok
}
// Moves, turns or scales several nodes as ONE undo step (a gizmo drag on a
// multiple selection): ids[i] gets to[i], its whole local transform. All or
// nothing. With the same non-zero merge_key and the same nodes, consecutive
// calls collapse into that step, as for one node. A child follows its parent
// anyway: list only the topmost of the selected nodes to move them rigidly.
ed_set_transforms :: proc(e: ^Ed_Editor, ids: []Ed_Id, to: []Ed_Transform, label := "", merge_key: u64 = 0) -> bool {
    e.error = ""
    if len(ids) != len(to) { e.error = "needs one transform for each node"; return false }
    if !ed_selection_ok(e, ids) { return false }
    if len(ids) == 1 {
        _, ok := ed_apply(e, {kind = .Set_Transform, target = ids[0], transform = to[0], merge_key = merge_key}, label)
        return ok
    }
    if top := ed_continued_step(e, ids, merge_key); top != nil {
        for id, i in ids { // the step keeps the transforms from before the drag
            ed_node(e, id).transform = to[i]
            top.cmds[i].transform = to[i]
            if e.listener != nil { e.listener(e.listener_user, .Apply, &top.cmds[i]) }
        }
        return true
    }
    joined := e.group_open
    ed_begin_group(e, len(label) > 0 ? label : ed_kind_label(.Set_Transform))
    for id, i in ids { ed_apply(e, {kind = .Set_Transform, target = id, transform = to[i], merge_key = merge_key}) }
    ed_end_group(e)
    if !joined { e.merge_open = merge_key != 0 }
    return true
}

// Live nodes, at least one, none twice.
@(private)
ed_selection_ok :: proc(e: ^Ed_Editor, ids: []Ed_Id) -> bool {
    if len(ids) == 0 { e.error = "no node given"; return false }
    seen := make(map[Ed_Id]bool, context.temp_allocator)
    for id in ids {
        if ed_node(e, id) == nil { e.error = "node does not exist"; return false }
        if seen[id] { e.error = "a node is listed twice"; return false }
        seen[id] = true
    }
    return true
}

// The newest step, if it is a drag of exactly these nodes with this merge_key
// that may still go on; else nil.
@(private)
ed_continued_step :: proc(e: ^Ed_Editor, ids: []Ed_Id, merge_key: u64) -> ^Ed_Entry {
    if merge_key == 0 || e.group_open || !e.merge_open || e.cursor != len(e.history) || e.cursor == 0 { return nil }
    top := &e.history[e.cursor - 1]
    if len(top.cmds) != len(ids) { return nil }
    for &c, i in top.cmds { if c.kind != .Set_Transform || c.target != ids[i] || c.merge_key != merge_key { return nil } }
    return top
}

ed_set_prop :: proc(e: ^Ed_Editor, id: Ed_Id, key: string, value: Ed_Value, merge_key: u64 = 0) -> bool {
    _, ok := ed_apply(e, {kind = .Set_Prop, target = id, key = key, value = value, merge_key = merge_key})
    return ok
}
ed_asset_add :: proc(e: ^Ed_Editor, path, kind: string) -> (Ed_Id, bool) { return ed_apply(e, {kind = .Asset_Add, name = path, key = kind}) }

// ---------------------------------------------------------------------------
// Wire format (one JSON object per command)
// ---------------------------------------------------------------------------

Ed_Cmd_Wire :: struct {
    op:        string,
    target:    i64,
    parent:    i64,
    name:      string,
    key:       string,
    vtype:     string, // "", "bool", "int", "float", "string", "vec3"
    b:         bool,
    i:         i64,
    f:         f64,
    s:         string,
    v:         [3]f32,
    pos:       [3]f32,
    rot_deg:   [3]f32,
    scale:     [3]f32,
    merge_key: u64,
}

@(private="file")
ED_OP_NAMES := [Ed_Cmd_Kind]string{
    .None = "none", .Create_Node = "create_node", .Delete_Node = "delete_node", .Reparent = "reparent",
    .Rename = "rename", .Set_Transform = "set_transform", .Set_Prop = "set_prop",
    .Asset_Add = "asset_add", .Asset_Remove = "asset_remove", .Asset_Rename = "asset_rename",
    .Prefab_Set = "prefab_set", .Asset_Prop = "asset_prop",
}

// Flat wire form of a command (no undo data).
ed_cmd_to_wire :: proc(c: Ed_Cmd) -> Ed_Cmd_Wire {
    w := Ed_Cmd_Wire{
        op = ED_OP_NAMES[c.kind], target = i64(c.target), parent = i64(c.parent), name = c.name, key = c.key,
        pos = c.transform.pos, rot_deg = c.transform.rot_deg, scale = c.transform.scale, merge_key = c.merge_key,
    }
    switch v in c.value {
    case bool: w.vtype = "bool"; w.b = v
    case i64: w.vtype = "int"; w.i = v
    case f64: w.vtype = "float"; w.f = v
    case string: w.vtype = "string"; w.s = v
    case [3]f32: w.vtype = "vec3"; w.v = v
    }
    return w
}

// Command from its wire form; false for an unknown op. Strings are not copied.
ed_cmd_from_wire :: proc(w: Ed_Cmd_Wire) -> (Ed_Cmd, bool) {
    kind := Ed_Cmd_Kind.None
    for name, k in ED_OP_NAMES { if name == w.op { kind = k } }
    if kind == .None { return {}, false }
    c := Ed_Cmd{
        kind = kind, target = Ed_Id(w.target), parent = Ed_Id(w.parent), name = w.name, key = w.key,
        transform = {pos = w.pos, rot_deg = w.rot_deg, scale = w.scale}, merge_key = w.merge_key,
    }
    switch w.vtype {
    case "bool": c.value = w.b
    case "int": c.value = w.i
    case "float": c.value = w.f
    case "string": c.value = w.s
    case "vec3": c.value = w.v
    }
    return c, true
}

ed_cmd_to_json :: proc(c: Ed_Cmd, allocator := context.allocator) -> (string, bool) {
    data, err := json.marshal(ed_cmd_to_wire(c), {}, allocator)
    if err != nil { return "", false }
    return string(data), true
}

// Strings in the returned command point into `allocator`.
ed_cmd_from_json :: proc(line: string, allocator := context.temp_allocator) -> (Ed_Cmd, bool) {
    w: Ed_Cmd_Wire
    if json_fill(line, &w, allocator = allocator) != nil { return {}, false }
    return ed_cmd_from_wire(w)
}

// Re-applies a logged session (one JSON command per entry). Creation commands
// carry their ids, so later commands in the log resolve to the same nodes.
ed_replay :: proc(e: ^Ed_Editor, lines: []string) -> (applied: int, ok: bool) {
    for line in lines {
        if len(strings.trim_space(line)) == 0 { continue }
        c, parsed := ed_cmd_from_json(line)
        if !parsed { e.error = "unparseable command"; return applied, false }
        if _, done := ed_apply(e, c); !done { return applied, false }
        applied += 1
    }
    return applied, true
}
