package voidengine

// Undo history on disk: undo and redo survive closing and reopening a project.
//
// `save` in the editor protocol writes the scene and, next to it in a folder of
// its own, the history that leads to exactly that scene; `load` brings both
// back (Ed_Proto.persist_history, on in tools/edserver and tools/voidmcp, off
// for a running game's live link and for scene_doc_load).
//
//   <project>/scenes/main.vscene.json
//   <project>/.voidengine/history/scenes/main.vscene.json.hist
//
// The folder is one person's editor state, not project content: new projects
// ignore .voidengine/ and the folder also carries its own .gitignore, so older
// projects need no change.
//
// An undo step only makes sense on the document it was made on. The file names
// its scene by length and hash, and the prefab files its steps touch the same
// way: a scene or prefab that changed in a text editor, a merge or a checkout
// opens without a history (the file stays until the next save, so going back to
// the old scene brings it back). Before a history is accepted every step is
// undone and redone once on the loaded document, checking the state on both
// sides of each command; a damaged or made-up file is dropped as a whole and
// the document opens as its file says.
//
// File: the checksummed container of serialize.odin around
//   scene length, scene hash, cursor, steps (label, issuer, commands with their
//   undo data), the deleted nodes and assets the steps refer to (the scene file
//   holds only live ones), and the prefab files.
// Written to <file>.tmp and renamed. Limits: ED_HISTORY_MAX_BYTES / _STEPS /
// _CMDS; the steps nearest to the current state are kept.

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"

ED_HISTORY_DIR :: ".voidengine"
ED_HISTORY_EXT :: ".hist"
ED_HISTORY_MAGIC :: 0x48444556 // "VEDH"
ED_HISTORY_VERSION :: 2 // 1: deleted assets without import settings, still read
ED_HISTORY_MAX_BYTES :: 16 * 1024 * 1024
ED_HISTORY_MAX_STEPS :: 1000
ED_HISTORY_MAX_CMDS :: 200_000 // in all steps together

Ed_History_Limits :: struct {
    bytes, steps, cmds: int,
}

ED_HISTORY_LIMITS :: Ed_History_Limits{ED_HISTORY_MAX_BYTES, ED_HISTORY_MAX_STEPS, ED_HISTORY_MAX_CMDS}

// ---------------------------------------------------------------------------
// Writing
// ---------------------------------------------------------------------------

@(private="file")
Ed_Hist_Refs :: struct {
    nodes, assets: map[Ed_Id]bool,
    prefabs:       map[string]bool,
}

@(private="file")
ed_hist_refs_make :: proc() -> Ed_Hist_Refs {
    ta := context.temp_allocator
    return {make(map[Ed_Id]bool, ta), make(map[Ed_Id]bool, ta), make(map[string]bool, ta)}
}

// The history of `e` as a file body, for the document whose scene file holds
// `doc`. `read` returns prefab files as they are on disk. Returns nil when there
// is no step to keep; `steps` counts the kept ones.
ed_history_encode :: proc(e: ^Ed_Editor, doc: string, read: Ed_Prefab_Reader, user: rawptr, limits := ED_HISTORY_LIMITS, allocator := context.allocator) -> (blob: []u8, steps: int) {
    ta := context.temp_allocator
    refs := ed_hist_refs_make()
    cursor, count := e.cursor, len(e.history)
    // a save inside a group just opened: the step holds nothing yet
    if count > 0 && len(e.history[count - 1].cmds) == 0 {
        count -= 1
        cursor = min(cursor, count)
    }

    // from the current state outwards, undo and redo in turn, while it fits
    entries := make([][]u8, count, ta)
    lo, hi, cmds := cursor, cursor, 0
    size := SER_CONTAINER_HEADER + 64 // the container and the fixed fields
    more_undo, more_redo := true, true
    for more_undo || more_redo {
        for redo in ([2]bool{false, true}) {
            more := redo ? &more_redo : &more_undo
            if !more^ { continue }
            i := redo ? hi : lo - 1
            more^ = false
            if i < 0 || i >= count || hi - lo >= limits.steps { continue }
            entry := &e.history[i]
            if cmds + len(entry.cmds) > limits.cmds { continue }
            needs := ed_hist_refs_make()
            body, cost, ok := ed_hist_encode_entry(e, entry, &refs, &needs)
            if !ok || size + cost > limits.bytes { continue }
            for id in needs.nodes { refs.nodes[id] = true }
            for id in needs.assets { refs.assets[id] = true }
            for path in needs.prefabs { refs.prefabs[path] = true }
            entries[i] = body
            size += cost
            cmds += len(entry.cmds)
            if redo { hi += 1 } else { lo -= 1 }
            more^ = true
        }
    }
    if hi == lo { return nil, 0 }

    w := Ser_Writer{buf = make([dynamic]u8, 0, size, ta)}
    ser_write_uvar(&w, u64(len(doc)))
    ser_write_u64(&w, ser_hash(transmute([]u8)doc))
    ser_write_uvar(&w, u64(cursor - lo))
    ser_write_uvar(&w, u64(hi - lo))
    for i in lo ..< hi { append(&w.buf, ..entries[i]) }
    ids := ed_hist_sorted(refs.nodes)
    ser_write_uvar(&w, u64(len(ids)))
    for id in ids { ed_hist_write_node(&w, &e.nodes[int(id) - 1]) }
    ids = ed_hist_sorted(refs.assets)
    ser_write_uvar(&w, u64(len(ids)))
    for id in ids { ed_hist_write_asset(&w, &e.assets[int(id) - 1]) }
    paths := ed_hist_sorted(refs.prefabs)
    ser_write_uvar(&w, u64(len(paths)))
    for path in paths {
        body, exists := read(user, path)
        ser_write_string(&w, path)
        ser_write_bool(&w, path in e.prefabs)
        ser_write_bool(&w, exists)
        ser_write_u64(&w, exists ? ser_hash(transmute([]u8)body) : 0)
    }
    return ser_container_pack(ED_HISTORY_MAGIC, ED_HISTORY_VERSION, w.buf[:], allocator), hi - lo
}

@(private="file")
ed_hist_sorted :: proc(m: map[$K]bool) -> []K {
    keys := make([dynamic]K, 0, len(m), context.temp_allocator)
    for k in m { append(&keys, k) }
    slice.sort(keys[:])
    return keys[:]
}

// Notes the deleted nodes and assets and the prefabs a command refers to.
@(private="file")
ed_hist_refs :: proc(e: ^Ed_Editor, c: ^Ed_Cmd, refs: ^Ed_Hist_Refs) {
    node :: proc(e: ^Ed_Editor, id: Ed_Id, refs: ^Ed_Hist_Refs) {
        if id > 0 && int(id) <= len(e.nodes) && !e.nodes[int(id) - 1].alive { refs.nodes[id] = true }
    }
    switch c.kind {
    case .None:
    case .Create_Node, .Delete_Node, .Reparent, .Rename, .Set_Transform, .Set_Prop:
        node(e, c.target, refs)
        node(e, c.parent, refs)
        node(e, c.prev_parent, refs)
        for id in c.removed { node(e, id, refs) }
    case .Asset_Add, .Asset_Remove, .Asset_Rename, .Asset_Prop:
        if ed_asset(e, c.target) == nil { refs.assets[c.target] = true }
    case .Prefab_Set:
        refs.prefabs[c.name] = true
    }
}

// One step, the records it needs, and what it adds to a file that has the
// records in `have`. ok = false: the step cannot be kept (a number JSON cannot hold,
// so the scene file does not match it, or a prefab that is not a project file).
@(private="file")
ed_hist_encode_entry :: proc(e: ^Ed_Editor, entry: ^Ed_Entry, have, needs: ^Ed_Hist_Refs) -> (body: []u8, cost: int, ok: bool) {
    w := Ser_Writer{buf = make([dynamic]u8, context.temp_allocator)}
    ser_write_string(&w, entry.label)
    ser_write_string(&w, entry.issuer)
    ser_write_uvar(&w, u64(len(entry.cmds)))
    for &c in entry.cmds {
        if !ed_hist_finite(c.transform) || !ed_hist_finite(c.prev_transform) || !ed_hist_finite(c.value) || !ed_hist_finite(c.prev_value) { return nil, 0, false }
        if c.kind == .Prefab_Set && !ed_prefab_path_ok(c.name) { return nil, 0, false }
        ed_hist_write_cmd(&w, &c)
        ed_hist_refs(e, &c, needs)
    }
    body = w.buf[:]
    r := Ser_Writer{buf = make([dynamic]u8, context.temp_allocator)}
    for id in needs.nodes { if id not_in have.nodes { ed_hist_write_node(&r, &e.nodes[int(id) - 1]) } }
    for id in needs.assets { if id not_in have.assets { ed_hist_write_asset(&r, &e.assets[int(id) - 1]) } }
    cost = len(body) + len(r.buf)
    for path in needs.prefabs { if path not_in have.prefabs { cost += len(path) + 20 } }
    return body, cost, true
}

@(private="file")
ed_hist_finite :: proc {
    ed_hist_finite_transform,
    ed_hist_finite_value,
}

@(private="file")
ed_hist_finite_vec :: proc(v: [3]f32) -> bool {
    for x in v { if math.is_nan(x) || math.is_inf(x) { return false } }
    return true
}

@(private="file")
ed_hist_finite_transform :: proc(t: Ed_Transform) -> bool {
    return ed_hist_finite_vec(t.pos) && ed_hist_finite_vec(t.rot_deg) && ed_hist_finite_vec(t.scale)
}

@(private="file")
ed_hist_finite_value :: proc(v: Ed_Value) -> bool {
    #partial switch x in v {
    case f64: return !math.is_nan(x) && !math.is_inf(x)
    case [3]f32: return ed_hist_finite_vec(x)
    }
    return true
}

@(private="file")
ed_hist_write_vec :: proc(w: ^Ser_Writer, v: [3]f32) { for x in v { ser_write_f32(w, x) } }

@(private="file")
ed_hist_write_transform :: proc(w: ^Ser_Writer, t: Ed_Transform) {
    ed_hist_write_vec(w, t.pos)
    ed_hist_write_vec(w, t.rot_deg)
    ed_hist_write_vec(w, t.scale)
}

@(private="file")
ed_hist_write_value :: proc(w: ^Ser_Writer, v: Ed_Value) {
    switch x in v {
    case nil: ser_write_u8(w, 0)
    case bool: ser_write_u8(w, 1); ser_write_bool(w, x)
    case i64: ser_write_u8(w, 2); ser_write_u64(w, u64(x))
    case f64: ser_write_u8(w, 3); ser_write_f64(w, x)
    case string: ser_write_u8(w, 4); ser_write_string(w, x)
    case [3]f32: ser_write_u8(w, 5); ed_hist_write_vec(w, x)
    }
}

// The fields each kind of command uses, undo data included.
@(private="file")
ed_hist_write_cmd :: proc(w: ^Ser_Writer, c: ^Ed_Cmd) {
    ser_write_u8(w, u8(c.kind))
    ser_write_uvar(w, u64(c.target))
    switch c.kind {
    case .None, .Asset_Remove:
    case .Create_Node:
        ser_write_uvar(w, u64(c.parent))
        ser_write_string(w, c.name)
        ed_hist_write_transform(w, c.transform)
    case .Delete_Node:
        ser_write_uvar(w, u64(len(c.removed)))
        for id in c.removed { ser_write_uvar(w, u64(id)) }
    case .Reparent:
        ser_write_uvar(w, u64(c.parent))
        ser_write_uvar(w, u64(c.prev_parent))
    case .Rename, .Asset_Rename:
        ser_write_string(w, c.name)
        ser_write_string(w, c.prev_name)
    case .Set_Transform:
        ed_hist_write_transform(w, c.transform)
        ed_hist_write_transform(w, c.prev_transform)
        ser_write_uvar(w, c.merge_key)
    case .Set_Prop, .Asset_Prop:
        ser_write_string(w, c.key)
        ed_hist_write_value(w, c.value)
        ed_hist_write_value(w, c.had_prev ? c.prev_value : nil)
        ser_write_uvar(w, c.merge_key)
    case .Asset_Add:
        ser_write_string(w, c.name)
        ser_write_string(w, c.key)
    case .Prefab_Set:
        ser_write_string(w, c.name)
        ed_hist_write_value(w, c.value)
        ed_hist_write_value(w, c.had_prev ? c.prev_value : nil)
    }
}

@(private="file")
ed_hist_write_node :: proc(w: ^Ser_Writer, n: ^Ed_Node) {
    ser_write_uvar(w, u64(n.id))
    ser_write_uvar(w, u64(n.parent))
    ser_write_string(w, n.name)
    ed_hist_write_transform(w, n.transform)
    ed_hist_write_props(w, n.props)
}

@(private="file")
ed_hist_write_props :: proc(w: ^Ser_Writer, props: map[string]Ed_Value) {
    keys := make([dynamic]string, 0, len(props), context.temp_allocator)
    for k in props { append(&keys, k) }
    slice.sort(keys[:])
    ser_write_uvar(w, u64(len(keys)))
    for k in keys {
        ser_write_string(w, k)
        ed_hist_write_value(w, props[k])
    }
}

@(private="file")
ed_hist_write_asset :: proc(w: ^Ser_Writer, a: ^Ed_Asset) {
    ser_write_uvar(w, u64(a.id))
    ser_write_string(w, a.path)
    ser_write_string(w, a.kind)
    ed_hist_write_props(w, a.settings)
}

// ---------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------

@(private="file")
ED_HIST_DAMAGED :: "the history file is damaged"
@(private="file")
ED_HIST_MISMATCH :: "the history file does not fit the scene"

// Counts and ids are checked against what the file can hold, so a bad file
// never asks for more memory than its size justifies.
@(private="file")
ed_hist_read_count :: proc(r: ^Ser_Reader, item_bytes: int) -> int {
    n := ser_read_uvar(r)
    if r.err || n > u64((len(r.data) - r.pos) / item_bytes) { r.err = true; return 0 }
    return int(n)
}

@(private="file")
ed_hist_read_id :: proc(r: ^Ser_Reader) -> Ed_Id {
    n := ser_read_uvar(r)
    if n > ED_SCENE_MAX_ID { r.err = true; return 0 }
    return Ed_Id(n)
}

@(private="file")
ed_hist_read_vec :: proc(r: ^Ser_Reader) -> (v: [3]f32) {
    for &x in v { x = ser_read_f32(r) }
    if !ed_hist_finite_vec(v) { r.err = true }
    return
}

@(private="file")
ed_hist_read_transform :: proc(r: ^Ser_Reader) -> (t: Ed_Transform) {
    t.pos = ed_hist_read_vec(r)
    t.rot_deg = ed_hist_read_vec(r)
    t.scale = ed_hist_read_vec(r)
    return
}

@(private="file")
ed_hist_read_value :: proc(r: ^Ser_Reader) -> Ed_Value {
    switch ser_read_u8(r) {
    case 0: return nil
    case 1: return ser_read_bool(r)
    case 2: return i64(ser_read_u64(r))
    case 3:
        v := ser_read_f64(r)
        if math.is_nan(v) || math.is_inf(v) { r.err = true }
        return v
    case 4: return ser_read_string(r)
    case 5: return ed_hist_read_vec(r)
    }
    r.err = true
    return nil
}

@(private="file")
ed_hist_read_props :: proc(r: ^Ser_Reader, a: mem.Allocator) -> map[string]Ed_Value {
    count := ed_hist_read_count(r, 2)
    props := make(map[string]Ed_Value, a)
    for _ in 0 ..< count {
        key := ser_read_string(r)
        value := ed_hist_read_value(r)
        if len(key) == 0 || value == nil { r.err = true }
        if r.err { break }
        props[key] = value
    }
    return props
}

@(private="file")
ed_hist_read_cmd :: proc(r: ^Ser_Reader, a: mem.Allocator) -> (c: Ed_Cmd) {
    kind := ser_read_u8(r)
    if kind == 0 || kind > u8(max(Ed_Cmd_Kind)) { r.err = true; return }
    c.kind = Ed_Cmd_Kind(kind)
    c.target = ed_hist_read_id(r)
    if (c.target == 0) != (c.kind == .Prefab_Set) { r.err = true; return }
    switch c.kind {
    case .None, .Asset_Remove:
    case .Create_Node:
        c.parent = ed_hist_read_id(r)
        c.name = ser_read_string(r)
        c.transform = ed_hist_read_transform(r)
    case .Delete_Node:
        c.removed = make([]Ed_Id, ed_hist_read_count(r, 1), a)
        for &id in c.removed { id = ed_hist_read_id(r) }
    case .Reparent:
        c.parent = ed_hist_read_id(r)
        c.prev_parent = ed_hist_read_id(r)
    case .Rename, .Asset_Rename:
        c.name = ser_read_string(r)
        c.prev_name = ser_read_string(r)
    case .Set_Transform:
        c.transform = ed_hist_read_transform(r)
        c.prev_transform = ed_hist_read_transform(r)
        c.merge_key = ser_read_uvar(r)
    case .Set_Prop, .Asset_Prop:
        c.key = ser_read_string(r)
        c.value = ed_hist_read_value(r)
        c.prev_value = ed_hist_read_value(r)
        c.had_prev = c.prev_value != nil
        c.merge_key = ser_read_uvar(r)
    case .Asset_Add:
        c.name = ser_read_string(r)
        c.key = ser_read_string(r)
    case .Prefab_Set:
        c.name = ser_read_string(r)
        c.value = ed_hist_read_value(r)
        c.prev_value = ed_hist_read_value(r)
        c.had_prev = c.prev_value != nil
        _, value_ok := c.value.(string)
        _, prev_ok := c.prev_value.(string)
        if !ed_prefab_path_ok(c.name) || (c.value != nil && !value_ok) || (c.had_prev && !prev_ok) { r.err = true }
    }
    return
}

// Gives the just loaded document `e` (from the scene file text `doc`, no
// history yet) the history in `blob`. Returns the number of steps, or a problem:
// then no history is taken, and when `touched` is set the document itself was
// changed while checking and must be loaded again.
ed_history_restore :: proc(e: ^Ed_Editor, doc: string, blob: []u8, read: Ed_Prefab_Reader, user: rawptr) -> (steps: int, problem: string, touched: bool) {
    data, version, cerr := ser_container_open(blob, ED_HISTORY_MAGIC)
    if cerr != .None { return 0, ED_HIST_DAMAGED, false }
    if version < 1 || version > ED_HISTORY_VERSION { return 0, fmt.tprintf("the history file has version %d, this editor reads %d", version, ED_HISTORY_VERSION), false }
    head := ser_reader(data)
    doc_len, doc_hash := ser_read_uvar(&head), ser_read_u64(&head)
    if head.err { return 0, ED_HIST_DAMAGED, false }
    if doc_len != u64(len(doc)) || doc_hash != ser_hash(transmute([]u8)doc) { return 0, "the scene was changed outside the editor", false }

    // one copy in the document's arena; every string below points into it
    a := e.alloc
    r := ser_reader(slice.clone(data, a))
    r.pos = head.pos
    cursor := ser_read_uvar(&r)
    count := ed_hist_read_count(&r, 5)
    if r.err || count == 0 || count > ED_HISTORY_MAX_STEPS || cursor > u64(count) { return 0, ED_HIST_DAMAGED, false }
    history := make([dynamic]Ed_Entry, 0, count, a)
    total := 0
    for _ in 0 ..< count {
        entry := Ed_Entry{label = ser_read_string(&r), issuer = ser_read_string(&r)}
        n := ed_hist_read_count(&r, 2)
        total += n
        if r.err || n == 0 || total > ED_HISTORY_MAX_CMDS { return 0, ED_HIST_DAMAGED, false }
        entry.cmds = make([dynamic]Ed_Cmd, 0, n, a)
        for _ in 0 ..< n {
            append(&entry.cmds, ed_hist_read_cmd(&r, a))
            if r.err { return 0, ED_HIST_DAMAGED, false }
        }
        append(&history, entry)
    }

    // deleted nodes and assets: only into slots the scene file leaves empty
    touched = true
    n_nodes := ed_hist_read_count(&r, 40)
    for _ in 0 ..< n_nodes {
        n := Ed_Node{id = ed_hist_read_id(&r), parent = ed_hist_read_id(&r), name = ser_read_string(&r), transform = ed_hist_read_transform(&r)}
        n.props = ed_hist_read_props(&r, a)
        if r.err || n.id == 0 { return 0, ED_HIST_DAMAGED, true }
        if int(n.id) > len(e.nodes) { reserve(&e.nodes, int(n.id)) }
        for int(n.id) > len(e.nodes) { append(&e.nodes, Ed_Node{id = Ed_Id(len(e.nodes) + 1), props = make(map[string]Ed_Value, a)}) }
        if e.nodes[int(n.id) - 1].alive { return 0, ED_HIST_MISMATCH, true }
        e.nodes[int(n.id) - 1] = n
    }
    n_assets := ed_hist_read_count(&r, 3)
    for _ in 0 ..< n_assets {
        s := Ed_Asset{id = ed_hist_read_id(&r), path = ser_read_string(&r), kind = ser_read_string(&r)}
        if version >= 2 { s.settings = ed_hist_read_props(&r, a) }
        if r.err || s.id == 0 { return 0, ED_HIST_DAMAGED, true }
        if int(s.id) > len(e.assets) { reserve(&e.assets, int(s.id)) }
        for int(s.id) > len(e.assets) { append(&e.assets, Ed_Asset{id = Ed_Id(len(e.assets) + 1)}) }
        if e.assets[int(s.id) - 1].alive { return 0, ED_HIST_MISMATCH, true }
        e.assets[int(s.id) - 1] = s
    }
    n_prefabs := ed_hist_read_count(&r, 11)
    for _ in 0 ..< n_prefabs {
        path := ser_read_string(&r)
        in_table, existed, hash := ser_read_bool(&r), ser_read_bool(&r), ser_read_u64(&r)
        if r.err || !ed_prefab_path_ok(path) || (in_table && !existed) { return 0, ED_HIST_DAMAGED, true }
        body, exists := read(user, path)
        if exists != existed || (exists && ser_hash(transmute([]u8)body) != hash) {
            return 0, fmt.tprintf("%s was changed outside the editor", path), true
        }
        if in_table { e.prefabs[path] = strings.clone(body, a) }
    }
    if r.err || r.pos != len(r.data) { return 0, ED_HIST_DAMAGED, true }

    // walk the whole history once: back to its start, forward to its end, and
    // back to where the document is
    listener := e.listener
    e.listener = nil
    defer { e.listener = listener; e.error = "" }
    x := Ed_Hist_Walk{e = e, kids = make([]int, len(e.nodes) + 1, context.temp_allocator), seen = make([]int, len(e.nodes) + 1, context.temp_allocator), gone = make(map[Ed_Id]bool, context.temp_allocator)}
    for &n in e.nodes { if n.alive { x.kids[n.parent] += 1 } }
    back :: proc(x: ^Ed_Hist_Walk, steps: []Ed_Entry) -> bool {
        #reverse for &entry in steps { #reverse for &c in entry.cmds { if !ed_hist_back(x, &c) { return false } } }
        return true
    }
    if !back(&x, history[:cursor]) { return 0, ED_HIST_MISMATCH, true }
    for &entry in history { for &c in entry.cmds { if !ed_hist_forward(&x, &c) { return 0, ED_HIST_MISMATCH, true } } }
    if !back(&x, history[cursor:]) { return 0, ED_HIST_MISMATCH, true }

    e.history = history
    e.cursor = int(cursor)
    e.merge_open = false
    return count, "", true
}

// The checked walk. kids[id] counts the live children of a node, so "nothing is
// left hanging under a removed node" costs no search; index 0 is the root.
@(private="file")
Ed_Hist_Walk :: struct {
    e:     ^Ed_Editor,
    kids:  []int,
    seen:  []int, // stamp of the last subtree check that passed a node
    stamp: int,
    gone:  map[Ed_Id]bool, // nodes and (negative) assets a step has deleted: no later step creates them
}

@(private="file")
ed_hist_prop_is :: proc(props: ^map[string]Ed_Value, key: string, want: Ed_Value) -> bool {
    v, has := props[key]
    if !has || want == nil { return !has && want == nil }
    return ed_value_equal(v, want)
}

// A prefab body read from its file joins the table outside the history, so
// "not there" also fits a table that has it.
@(private="file")
ed_hist_prefab_is :: proc(e: ^Ed_Editor, path: string, want: Ed_Value) -> bool {
    if want == nil { return true }
    body, has := e.prefabs[path]
    return has && body == want.(string)
}

// Every live node of c.removed hangs below c.target (which is one of them).
// Each node is passed once, however deep the tree.
@(private="file")
ed_hist_subtree_ok :: proc(x: ^Ed_Hist_Walk, c: ^Ed_Cmd) -> bool {
    e := x.e
    if ed_node(e, c.target) == nil || !slice.contains(c.removed, c.target) { return false }
    x.stamp += 1
    x.seen[c.target] = x.stamp
    for id in c.removed {
        top := id
        for guard := 0; x.seen[top] != x.stamp; guard += 1 {
            if guard > len(c.removed) { return false } // a cycle
            top = e.nodes[int(top) - 1].parent
            if ed_node(e, top) == nil { return false }
        }
        for cur := id; x.seen[cur] != x.stamp; cur = e.nodes[int(cur) - 1].parent { x.seen[cur] = x.stamp }
    }
    return true
}

// Undoes c if the document is in the state c left behind.
@(private="file")
ed_hist_back :: proc(x: ^Ed_Hist_Walk, c: ^Ed_Cmd) -> bool {
    e := x.e
    switch c.kind {
    case .None: return false
    case .Create_Node:
        n := ed_node(e, c.target)
        if n == nil || n.name != c.name || n.parent != c.parent || n.transform != c.transform || x.kids[c.target] != 0 { return false }
        x.kids[n.parent] -= 1
    case .Delete_Node:
        if c.target <= 0 || int(c.target) > len(e.nodes) { return false }
        parent := e.nodes[int(c.target) - 1].parent
        if parent != 0 && ed_node(e, parent) == nil { return false }
        for id in c.removed {
            if id <= 0 || int(id) > len(e.nodes) || e.nodes[int(id) - 1].alive { return false }
            e.nodes[int(id) - 1].alive = true
        }
        if !ed_hist_subtree_ok(x, c) { return false }
        for id in c.removed { x.kids[e.nodes[int(id) - 1].parent] += 1 }
        return true
    case .Reparent:
        n := ed_node(e, c.target)
        if n == nil || n.parent != c.parent { return false }
        if c.prev_parent != 0 && (ed_node(e, c.prev_parent) == nil || ed_is_descendant(e, c.prev_parent, c.target)) { return false }
        x.kids[c.parent] -= 1
        x.kids[c.prev_parent] += 1
    case .Rename:
        n := ed_node(e, c.target)
        if n == nil || n.name != c.name { return false }
    case .Set_Transform:
        n := ed_node(e, c.target)
        if n == nil || n.transform != c.transform { return false }
    case .Set_Prop:
        n := ed_node(e, c.target)
        if n == nil || len(c.key) == 0 || !ed_hist_prop_is(&n.props, c.key, c.value) { return false }
    case .Asset_Add:
        s := ed_asset(e, c.target)
        if s == nil || s.path != c.name || s.kind != c.key { return false }
    case .Asset_Remove:
        if int(c.target) > len(e.assets) || e.assets[int(c.target) - 1].alive { return false }
    case .Asset_Rename:
        s := ed_asset(e, c.target)
        if s == nil || s.path != c.name { return false }
    case .Asset_Prop:
        s := ed_asset(e, c.target)
        if s == nil || len(c.key) == 0 || !ed_hist_prop_is(&s.settings, c.key, c.value) { return false }
    case .Prefab_Set:
        if !ed_hist_prefab_is(e, c.name, c.value) { return false }
    }
    ed_revert(e, c)
    return true
}

// Applies c again if the document is in the state c was made on.
@(private="file")
ed_hist_forward :: proc(x: ^Ed_Hist_Walk, c: ^Ed_Cmd) -> bool {
    e := x.e
    switch c.kind {
    case .None: return false
    case .Create_Node:
        if int(c.target) > len(e.nodes) || x.gone[c.target] { return false }
        if !ed_reapply(e, c) { return false }
        x.kids[c.parent] += 1
        return true
    case .Delete_Node:
        // by the recorded subtree, which must be the whole one
        for id in c.removed { if ed_node(e, id) == nil { return false } }
        if !ed_hist_subtree_ok(x, c) { return false }
        for id in c.removed {
            n := ed_node(e, id)
            if n == nil { return false } // named twice
            n.alive = false
            x.gone[id] = true
            x.kids[n.parent] -= 1
        }
        for id in c.removed { if x.kids[id] != 0 { return false } }
        return true
    case .Reparent:
        n := ed_node(e, c.target)
        if n == nil || n.parent != c.prev_parent || !ed_reapply(e, c) { return false }
        x.kids[c.prev_parent] -= 1
        x.kids[c.parent] += 1
        return true
    case .Rename:
        n := ed_node(e, c.target)
        if n == nil || n.name != c.prev_name { return false }
    case .Set_Transform:
        n := ed_node(e, c.target)
        if n == nil || n.transform != c.prev_transform { return false }
    case .Set_Prop:
        n := ed_node(e, c.target)
        if n == nil || !ed_hist_prop_is(&n.props, c.key, c.prev_value) { return false }
    case .Asset_Add:
        if int(c.target) > len(e.assets) || x.gone[-c.target] { return false }
    case .Asset_Remove:
        x.gone[-c.target] = true
    case .Asset_Rename:
        s := ed_asset(e, c.target)
        if s == nil || s.path != c.prev_name { return false }
    case .Asset_Prop:
        s := ed_asset(e, c.target)
        if s == nil || !ed_hist_prop_is(&s.settings, c.key, c.prev_value) { return false }
    case .Prefab_Set:
        if !ed_hist_prefab_is(e, c.name, c.prev_value) { return false }
    }
    return ed_reapply(e, c)
}

// ---------------------------------------------------------------------------
// Files (save / load of the editor protocol)
// ---------------------------------------------------------------------------

// Where the history of a scene lives, relative to the project root (temp allocator).
ed_history_path :: proc(scene: string) -> string {
    return fmt.tprintf("%s/history/%s%s", ED_HISTORY_DIR, scene, ED_HISTORY_EXT)
}

// A prefab file as it is on disk, whatever the document holds.
@(private="file")
ed_hist_prefab_file :: proc(user: rawptr, path: string) -> (string, bool) {
    p := (^Ed_Proto)(user)
    data, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s", p.root, path), context.temp_allocator)
    return string(data), err == nil
}

@(private="file")
ed_hist_event :: proc(p: ^Ed_Proto, steps: int, problem: string) {
    ed_proto_emit(p, fmt.tprintf(`{{"event":"history","steps":%d,"cursor":%d,"problem":%s}}`, steps, steps > 0 ? p.ed.cursor : 0, pj_tstr(problem)))
}

// After `scene` was written with the text `doc`. The scene is safe by then: a
// history that cannot be written is reported as an event and does not fail the
// save (the old file no longer matches the scene, so it is not used).
@(private)
ed_proto_history_save :: proc(p: ^Ed_Proto, scene, doc: string) {
    full := fmt.tprintf("%s/%s", p.root, ed_history_path(scene))
    blob, _ := ed_history_encode(&p.ed, doc, ed_hist_prefab_file, p, ED_HISTORY_LIMITS, context.temp_allocator)
    if blob == nil {
        if os.exists(full) { os.remove(full) }
        return
    }
    dir, _ := os.split_path(full)
    os.make_directory_all(dir)
    // one person's editor state: keeps itself out of git in every project
    ignore := fmt.tprintf("%s/%s/.gitignore", p.root, ED_HISTORY_DIR)
    if !os.exists(ignore) { _ = os.write_entire_file(ignore, "*\n") }
    tmp := fmt.tprintf("%s.tmp", full)
    err := os.write_entire_file(tmp, blob)
    if err == nil { err = os.rename(tmp, full) }
    if err != nil {
        os.remove(tmp)
        ed_hist_event(p, 0, fmt.tprintf("cannot keep the undo history (%v)", err))
    }
}

// After `scene` was loaded from the text `doc`. No file: nothing happens.
@(private)
ed_proto_history_load :: proc(p: ^Ed_Proto, scene, doc: string) {
    full := fmt.tprintf("%s/%s", p.root, ed_history_path(scene))
    st, serr := os.stat(full, context.temp_allocator)
    if serr != nil { return }
    steps: int
    touched: bool
    problem := "the history file is too large"
    if st.size <= ED_HISTORY_MAX_BYTES {
        blob, rerr := os.read_entire_file_from_path(full, context.temp_allocator)
        if rerr != nil {
            problem = fmt.tprintf("cannot read the history file (%v)", rerr)
        } else {
            steps, problem, touched = ed_history_restore(&p.ed, doc, blob, ed_hist_prefab_file, p)
        }
    }
    if len(problem) > 0 && touched { ed_proto_load_document(p, doc) } // it loaded a moment ago
    clear(&p.issuers)
    for entry in p.ed.history { append(&p.issuers, entry.issuer) }
    ed_hist_event(p, steps, problem)
}
