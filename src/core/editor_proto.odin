package voidengine

// Editor protocol: the line-oriented JSON front door to the command layer.
// One request line in, zero or more event lines plus exactly one response line
// out. The studio (and any script or harness) drives the authoritative Odin
// document through this; nothing outside edits the document directly.
// tools/edserver wraps it in a stdin/stdout loop. Spec: docs/EDITOR-PROTOCOL.md.
//
//   request:  {"id": 7, "op": "apply", "cmd": {"op": "rename", "target": 1, "name": "Keep"}}
//   event:    {"event": "apply", "issuer": "ui", "revision": 12, "cmd": {...}}
//   response: {"id": 7, "ok": true, "result": {"target": 1, "history": {...}}}
//   error:    {"id": 7, "ok": false, "error": {"code": "refused", "message": "node does not exist"}}
//
// Pure apart from save/load/plugins, which touch files under `root` only.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import vp "../plugin_sdk"

ED_PROTO_VERSION :: 1
ED_SCENE_FORMAT :: "void.scene"
ED_SCENE_VERSION :: 1          // base version (no prefab instances)
ED_SCENE_VERSION_PREFABS :: 2  // written when the document holds prefab instances
ED_SCENE_VERSION_SETTINGS :: 3 // written when an asset has import settings (an older editor would drop them)
ED_SCENE_EXT :: ".vscene.json"
ED_SCENE_MAX_ID :: 1_000_000

ED_PROTO_OPS := [?]string{
    "hello", "apply", "undo", "redo", "begin_group", "end_group", "commit_merge", "set_transforms", "transform_about", "snapshot",
    "select", "new", "save", "load", "plugins", "plugin_run", "shutdown", "mirror_sync", "query",
    "proposal_stage", "proposal_apply", "proposal_discard",
    "prefab_create", "prefab_place", "prefab_apply", "prefab_revert", "prefab_unpack",
    "components", "component_add", "component_set", "component_remove", "kinds", "kind_scene",
    "asset_settings", "asset_set", "asset_sources", "asset_import", "asset_reimport",
    "apply_batch", "level_stage", "terrain_stroke",
}

// Host-answered op (a running game on the live link): write the JSON result
// object to `out` and return "" , or return an error code and message.
Ed_Host_Op :: #type proc(user: rawptr, p: ^Ed_Proto, op: string, req: json.Object, out: ^strings.Builder) -> (code: string, message: string)

// Called by `mirror_sync` before it reports changes: the host refreshes its
// live nodes with ed_mirror_set_transform / ed_mirror_set_prop.
Ed_Sync_Hook :: #type proc(user: rawptr, p: ^Ed_Proto)

Ed_Proto :: struct {
    ed:         Ed_Editor,
    root:       string,           // project directory; save/load/plugin paths resolve under it
    scene_path: string,           // current document file (relative to root), "" = unsaved
    selection:  [dynamic]Ed_Id,   // editor state: not undoable, not saved
    issuers:    [dynamic]string,  // who made each history entry: a view of ed.history[i].issuer, which owns it
    dirty:      bool,
    revision:   i64,              // bumped on every apply/undo/redo/load/new
    quit:       bool,             // set by "shutdown"
    proposal:   Ed_Proposal,      // staged, not yet applied change (editor_proposal.odin)
    // request in flight
    issuer:     string,
    out:        [dynamic]string,
    out_alloc:  mem.Allocator,
    // optional: the host (a running game on the live link, editor_link.odin)
    // is told about every apply/undo/redo after the event is emitted, to
    // mirror the document into its live state
    on_change:      Ed_Listener,
    on_change_user: rawptr,
    // scene-view mirror (editor_mirror.odin): live state outside the history
    live_revision:  i64,             // bumped by ed_mirror_set_*
    live_changed:   [dynamic]Ed_Id,  // ids changed since the last mirror_sync
    on_sync:        Ed_Sync_Hook,    // optional, run by mirror_sync (user = on_change_user)
    // extra ops answered by the host, listed in hello (user = on_change_user)
    host_ops:       []string,
    host_op:        Ed_Host_Op,
    // editor plugins (editor_plugin_host.odin)
    plugin_libs:    [dynamic]Ed_Plugin_Lib,
    plugin_builtin: [dynamic]Ed_Plugin_Builtin,
    plugin_gen:     int,
    plugin_running: bool,
    plugin_context: runtime.Context, // the request's, for the host's callbacks
    // keep the undo history on disk between sessions (editor_history.odin):
    // `save` writes it, `load` brings it back. Off unless an editor turns it on.
    persist_history: bool,
    sources: map[string]Ed_Source, // checked source files by path (editor_asset_source.odin)
}

Ed_Plugin_Builtin :: struct {
    name: string,
    run:  vp.Run_Proc,
}

Ed_Proto_Request :: struct {
    id:       i64,
    op:       string,
    cmd:      Ed_Cmd_Wire,
    label:    string,
    issuer:   string,   // ui | script | plugin | partner (default ui)
    path:     string,   // save / load, asset_import
    dirs:     []string, // plugins
    ids:      []i64,    // select
    protocol: int,      // hello: the client's protocol version
    cmds:     []Ed_Cmd_Wire, // proposal_stage, set_transforms, apply_batch
    min_clearance_m: f32,    // proposal_stage: required clearance (0 = none)
    force:    bool,     // proposal_apply: apply even when the oracle check failed
    parent:   i64,      // prefab_place: parent node (0 = root)
    pos:      [3]f32,   // prefab_place: local position
    rot_deg:  [3]f32,   // prefab_place: local rotation; transform_about: the turn
    pivot:    [3]f32,   // transform_about: world point (default: the middle of the nodes)
    scale:    f32,      // transform_about: one factor (default 1)
    key:      string,   // prefab_revert: one override key ("" = all)
    plugin:   string,   // plugin_run
    command:  string,   // plugin_run
    // components (editor_components.odin)
    target:    i64,     // component_add / _set / _remove: the node (component_add: 0 = place a new node); asset_*: the asset
    component: string,  // component id
    field:     string,  // component_set, asset_set
    name:      string,  // component_add with target 0: the new node's name (default: the component label)
    kind:      string,  // kind_scene, asset_import
    merge_key: u64,     // component_set, asset_set, set_transforms, transform_about: as for set_prop / set_transform
    // level tools (editor_level.odin, editor_layout.odin, editor_terrain.odin)
    text:     string,   // level_stage: the request
    brush:    string,   // terrain_stroke: raise | lower | smooth | flatten
    points:   [][2]f32, // terrain_stroke: the path, world (x, z)
    radius:   f32,      // terrain_stroke: metres
    strength: f32,      // terrain_stroke: metres (raise, lower) or 0..1 (smooth, flatten)
    preview:  bool,     // terrain_stroke: answer the tiles, change nothing
}

ed_proto_init :: proc(p: ^Ed_Proto, root: string) -> bool {
    if !ed_init(&p.ed) { return false }
    p.ed.listener = ed_proto_listener
    p.ed.listener_user = p
    p.root = strings.clone(root)
    p.selection = make([dynamic]Ed_Id)
    p.issuers = make([dynamic]string)
    return true
}

ed_proto_destroy :: proc(p: ^Ed_Proto) {
    ed_proposal_discard(p)
    ed_plugin_libs_destroy(p)
    ed_proto_sources_clear(p)
    ed_destroy(&p.ed)
    delete(p.root)
    delete(p.scene_path)
    delete(p.selection)
    delete(p.issuers)
    delete(p.live_changed)
    p^ = {}
}

// Handles one request line. Returns the event lines followed by the response
// line (no trailing newlines), allocated in `allocator`.
ed_proto_handle :: proc(p: ^Ed_Proto, line: string, allocator := context.temp_allocator) -> []string {
    p.out = make([dynamic]string, allocator)
    p.out_alloc = allocator
    ed_proto_set_issuer(p, "ui")
    defer { ed_proto_set_issuer(p, ""); p.out_alloc = {} }

    parsed, perr := json_read(line, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    if perr != nil {
        ed_proto_error(p, -1, "bad_json", fmt.tprintf("request is not valid JSON (%v)", perr))
        return p.out[:]
    }
    obj, is_obj := parsed.(json.Object)
    if !is_obj {
        ed_proto_error(p, -1, "bad_request", "request must be a JSON object")
        return p.out[:]
    }
    id: i64 = -1
    if v, ok := obj["id"].(json.Integer); ok && v >= 0 { id = v }
    if id < 0 {
        ed_proto_error(p, -1, "bad_request", "request needs a non-negative integer \"id\"")
        return p.out[:]
    }
    req: Ed_Proto_Request
    if err := json_fill(line, &req, allocator = context.temp_allocator); err != nil {
        ed_proto_error(p, id, "bad_request", fmt.tprintf("request fields have the wrong types (%v)", err))
        return p.out[:]
    }
    switch req.issuer {
    case "", "ui": ed_proto_set_issuer(p, "ui")
    case "script": ed_proto_set_issuer(p, "script")
    case "plugin": ed_proto_set_issuer(p, "plugin")
    case "partner": ed_proto_set_issuer(p, "partner")
    case:
        ed_proto_error(p, id, "bad_request", fmt.tprintf("issuer %q must be ui, script, plugin or partner", req.issuer))
        return p.out[:]
    }

    b := strings.builder_make(context.temp_allocator)
    switch req.op {
    case "hello":
        strings.write_string(&b, `{"server":"edserver","protocol":`)
        strings.write_int(&b, ED_PROTO_VERSION)
        strings.write_string(&b, `,"scene_format":`)
        pj_str(&b, ED_SCENE_FORMAT)
        strings.write_string(&b, `,"root":`)
        pj_str(&b, p.root)
        strings.write_string(&b, `,"ops":[`)
        for op, i in ED_PROTO_OPS {
            if i > 0 { strings.write_byte(&b, ',') }
            pj_str(&b, op)
        }
        for op in p.host_ops {
            strings.write_byte(&b, ',')
            pj_str(&b, op)
        }
        strings.write_string(&b, "]}")
        if req.protocol > ED_PROTO_VERSION {
            ed_proto_error(p, id, "version", fmt.tprintf("client speaks protocol %d, server %d", req.protocol, ED_PROTO_VERSION))
            return p.out[:]
        }
    case "apply":
        c, ok := ed_cmd_from_wire(req.cmd)
        if !ok {
            ed_proto_error(p, id, "bad_request", fmt.tprintf("unknown command op %q", req.cmd.op))
            return p.out[:]
        }
        // a transform without "scale" means unit scale, not a collapsed node
        if cobj, _ := obj["cmd"].(json.Object); !("scale" in cobj) { c.transform.scale = {1, 1, 1} }
        cursor_before, depth_before := p.ed.cursor, len(p.ed.history)
        target, applied := ed_apply(&p.ed, c, req.label)
        if !applied {
            ed_proto_error(p, id, "refused", p.ed.error)
            return p.out[:]
        }
        // a new history entry (not a merge or a step inside an open group)
        ed_proto_note_issuer(p, p.ed.cursor != cursor_before || len(p.ed.history) != depth_before)
        strings.write_string(&b, `{"target":`)
        strings.write_i64(&b, i64(target))
        ed_proto_write_tail(&b, p)
    case "set_transforms":
        ids := make([]Ed_Id, len(req.cmds), context.temp_allocator)
        to := make([]Ed_Transform, len(req.cmds), context.temp_allocator)
        raw, _ := obj["cmds"].(json.Array)
        if len(req.cmds) == 0 || len(raw) != len(req.cmds) {
            ed_proto_error(p, id, "bad_request", "set_transforms needs a non-empty \"cmds\" array")
            return p.out[:]
        }
        for w, i in req.cmds {
            c, ok := ed_cmd_from_wire(w)
            if !ok || c.kind != .Set_Transform {
                ed_proto_error(p, id, "bad_request", fmt.tprintf("cmds[%d]: op must be \"set_transform\"", i))
                return p.out[:]
            }
            ids[i], to[i] = c.target, c.transform
            if cobj, _ := raw[i].(json.Object); !("scale" in cobj) { to[i].scale = {1, 1, 1} } // as for "apply"
        }
        cursor_before, depth_before := p.ed.cursor, len(p.ed.history)
        if !ed_set_transforms(&p.ed, ids, to, req.label, req.merge_key) {
            ed_proto_error(p, id, "refused", p.ed.error)
            return p.out[:]
        }
        ed_proto_note_issuer(p, p.ed.cursor != cursor_before || len(p.ed.history) != depth_before)
        strings.write_string(&b, "{")
        ed_proto_write_tail(&b, p, false)
    case "transform_about":
        ids := make([]Ed_Id, len(req.ids), context.temp_allocator)
        for v, i in req.ids { ids[i] = Ed_Id(v) }
        pivot: Maybe([3]f32)
        if "pivot" in obj { pivot = req.pivot }
        cursor_before, depth_before := p.ed.cursor, len(p.ed.history)
        if !ed_transform_about(&p.ed, ids, req.rot_deg, "scale" in obj ? req.scale : 1, pivot, req.label, req.merge_key) {
            ed_proto_error(p, id, "refused", p.ed.error)
            return p.out[:]
        }
        ed_proto_note_issuer(p, p.ed.cursor != cursor_before || len(p.ed.history) != depth_before)
        strings.write_string(&b, "{")
        ed_proto_write_tail(&b, p, false)
    case "undo", "redo":
        if p.ed.group_depth > 0 {
            ed_proto_error(p, id, "group_open", "end the open group first")
            return p.out[:]
        }
        done: bool
        if req.op == "undo" { done = ed_undo(&p.ed) } else { done = ed_redo(&p.ed) }
        if !done {
            ed_proto_error(p, id, "empty_history", req.op == "undo" ? "nothing to undo" : "nothing to redo")
            return p.out[:]
        }
        strings.write_string(&b, "{")
        ed_proto_write_tail(&b, p, false)
    case "begin_group":
        opened := p.ed.group_depth == 0
        ed_begin_group(&p.ed, len(req.label) > 0 ? req.label : "Group")
        ed_proto_note_issuer(p, opened)
        strings.write_string(&b, "{")
        ed_proto_write_tail(&b, p, false)
    case "end_group":
        if p.ed.group_depth == 0 {
            ed_proto_error(p, id, "no_group", "no group is open")
            return p.out[:]
        }
        ed_end_group(&p.ed)
        strings.write_string(&b, "{")
        ed_proto_write_tail(&b, p, false)
    case "commit_merge":
        ed_commit_merge(&p.ed)
        strings.write_string(&b, "{")
        ed_proto_write_tail(&b, p, false)
    case "snapshot":
        if p.on_sync != nil { p.on_sync(p.on_change_user, p) } // live nodes current (they stay in live_changed for mirror_sync)
        ed_proto_write_snapshot(&b, p)
    case "select":
        clear(&p.selection)
        for raw in req.ids {
            nid := Ed_Id(raw)
            if ed_node(&p.ed, nid) != nil && !slice.contains(p.selection[:], nid) { append(&p.selection, nid) }
        }
        sel := strings.builder_make(context.temp_allocator)
        ed_proto_write_ids(&sel, p.selection[:])
        ed_proto_emit(p, fmt.tprintf(`{{"event":"selection","ids":%s}}`, strings.to_string(sel)))
        strings.write_string(&b, `{"selection":`)
        strings.write_string(&b, strings.to_string(sel))
        strings.write_string(&b, "}")
    case "new":
        ed_proto_reset(p)
        ed_proto_set_path(p, "")
        ed_proto_emit(p, `{"event":"reset"}`)
        strings.write_string(&b, "{")
        ed_proto_write_tail(&b, p, false)
    case "save":
        // a temp copy: a plain save names p.scene_path, which ed_proto_set_path replaces below
        rel := strings.clone(len(req.path) > 0 ? req.path : p.scene_path, context.temp_allocator)
        full, perr := ed_proto_scene_path(p, rel)
        if len(perr) > 0 {
            ed_proto_error(p, id, "bad_path", perr)
            return p.out[:]
        }
        if werr := ed_proto_save_prefabs(p); len(werr) > 0 {
            ed_proto_error(p, id, "io", werr)
            return p.out[:]
        }
        doc := strings.builder_make(context.temp_allocator)
        ed_proto_write_document(&doc, p)
        if dir, _ := os.split_path(full); len(dir) > 0 { os.make_directory_all(dir) }
        tmp := fmt.tprintf("%s.tmp", full)
        if err := os.write_entire_file(tmp, strings.to_string(doc)); err != nil {
            ed_proto_error(p, id, "io", fmt.tprintf("cannot write %s (%v)", rel, err))
            return p.out[:]
        }
        if err := os.rename(tmp, full); err != nil {
            os.remove(tmp)
            ed_proto_error(p, id, "io", fmt.tprintf("cannot replace %s (%v)", rel, err))
            return p.out[:]
        }
        ed_proto_set_path(p, rel)
        p.dirty = false
        ed_proto_emit(p, fmt.tprintf(`{{"event":"saved","path":%s}}`, pj_tstr(rel)))
        if p.persist_history { ed_proto_history_save(p, rel, strings.to_string(doc)) }
        strings.write_string(&b, `{"path":`)
        pj_str(&b, rel)
        strings.write_string(&b, "}")
    case "load":
        full, perr := ed_proto_scene_path(p, req.path)
        if len(perr) > 0 {
            ed_proto_error(p, id, "bad_path", perr)
            return p.out[:]
        }
        data, rerr := os.read_entire_file_from_path(full, context.temp_allocator)
        if rerr != nil {
            ed_proto_error(p, id, "io", fmt.tprintf("cannot read %s (%v)", req.path, rerr))
            return p.out[:]
        }
        if lerr := ed_proto_load_document(p, string(data)); len(lerr) > 0 {
            ed_proto_error(p, id, "bad_file", fmt.tprintf("%s: %s", req.path, lerr))
            return p.out[:]
        }
        ed_proto_set_path(p, req.path)
        ed_proto_emit(p, `{"event":"reset"}`)
        if p.persist_history { ed_proto_history_load(p, p.scene_path, string(data)) }
        ed_proto_write_snapshot(&b, p)
    case "plugins":
        dirs := len(req.dirs) > 0 ? req.dirs : ED_PLUGIN_DIRS[:]
        ed_proto_write_plugins(&b, p, dirs)
    case "plugin_run":
        dirs := len(req.dirs) > 0 ? req.dirs : ED_PLUGIN_DIRS[:]
        args := "{}"
        if av, has := obj["args"]; has {
            if _, is_obj := av.(json.Object); !is_obj {
                ed_proto_error(p, id, "bad_request", "plugin_run \"args\" must be an object")
                return p.out[:]
            }
            if data, merr := json.marshal(av, {}, context.temp_allocator); merr == nil { args = string(data) }
        }
        if code, msg := ed_proto_plugin_run(p, req.plugin, req.command, args, dirs, &b); len(code) > 0 {
            ed_proto_error(p, id, code, msg)
            return p.out[:]
        }
    case "proposal_stage":
        cmds, cerr := ed_proto_wire_cmds(req.cmds, obj, req.op)
        if len(cerr) > 0 {
            ed_proto_error(p, id, "bad_request", cerr)
            return p.out[:]
        }
        if staged, serr := ed_proposal_stage(p, cmds, req.label, p.issuer, {min_clearance_m = req.min_clearance_m}); !staged {
            ed_proto_error(p, id, "refused", serr)
            return p.out[:]
        }
        ed_proto_emit(p, `{"event":"proposal","active":true}`)
        ed_proto_write_proposal(&b, p)
    case "level_stage":
        pieces, notes, lerr := ed_level_stage(p, req.text)
        if len(lerr) > 0 {
            ed_proto_error(p, id, "refused", lerr)
            return p.out[:]
        }
        ed_proto_emit(p, `{"event":"proposal","active":true}`)
        strings.write_string(&b, `{"proposal":`)
        ed_proto_write_proposal(&b, p)
        fmt.sbprintf(&b, `,"pieces":%d,"notes":`, pieces)
        pj_strs(&b, notes)
        strings.write_byte(&b, '}')
    case "apply_batch":
        cmds, cerr := ed_proto_wire_cmds(req.cmds, obj, req.op)
        if len(cerr) > 0 {
            ed_proto_error(p, id, "bad_request", cerr)
            return p.out[:]
        }
        depth_before, cursor_before := len(p.ed.history), p.ed.cursor
        created, berr := ed_apply_batch(&p.ed, cmds, req.label)
        if len(berr) > 0 {
            ed_proto_error(p, id, "refused", berr)
            return p.out[:]
        }
        ed_proto_note_issuer(p, p.ed.cursor != cursor_before || len(p.ed.history) != depth_before)
        strings.write_string(&b, `{"created":`)
        ed_proto_write_ids(&b, created)
        ed_proto_write_tail(&b, p)
    case "terrain_stroke":
        brush, known := ed_brush_parse(req.brush)
        if !known {
            ed_proto_error(p, id, "bad_request", fmt.tprintf("brush %q must be raise, lower, smooth or flatten", req.brush))
            return p.out[:]
        }
        stroke := Ed_Stroke{brush = brush, points = req.points, radius = req.radius, strength = req.strength}
        depth_before, cursor_before := len(p.ed.history), p.ed.cursor
        tiles: []Ed_Terrain_Tile
        terr: string
        if req.preview { tiles, terr = ed_terrain_stroke_tiles(&p.ed, Ed_Id(req.target), stroke) } else { tiles, terr = ed_terrain_stroke(&p.ed, Ed_Id(req.target), stroke) }
        if len(terr) > 0 {
            ed_proto_error(p, id, "refused", terr)
            return p.out[:]
        }
        ed_proto_note_issuer(p, p.ed.cursor != cursor_before || len(p.ed.history) != depth_before)
        strings.write_string(&b, `{"tiles":[`)
        for t, i in tiles {
            if i > 0 { strings.write_byte(&b, ',') }
            strings.write_string(&b, `{"key":`)
            pj_str(&b, t.key)
            strings.write_string(&b, `,"value":`)
            pj_str(&b, t.text)
            strings.write_byte(&b, '}')
        }
        strings.write_byte(&b, ']')
        ed_proto_write_tail(&b, p)
    case "proposal_apply":
        if p.ed.group_depth > 0 {
            ed_proto_error(p, id, "group_open", "end the open group first")
            return p.out[:]
        }
        if applied, aerr := ed_proposal_apply(p, req.force); !applied {
            ed_proto_error(p, id, aerr == ED_PROPOSAL_ORACLE_FAILED ? "oracle_failed" : "refused", aerr)
            return p.out[:]
        }
        ed_proto_emit(p, `{"event":"proposal","active":false}`)
        strings.write_string(&b, "{")
        ed_proto_write_tail(&b, p, false)
    case "proposal_discard":
        ed_proposal_discard(p)
        ed_proto_emit(p, `{"event":"proposal","active":false}`)
        strings.write_string(&b, "{}")
    case "prefab_create", "prefab_place", "prefab_apply", "prefab_revert", "prefab_unpack":
        // inside an open group the prefab op joins that group's undo step
        depth_before := len(p.ed.history)
        target: Ed_Id
        done: bool
        problem := ""
        if req.op == "prefab_place" {
            if lerr := ed_proto_prefab_load(p, req.path); len(lerr) > 0 { problem = lerr }
        } else if len(req.ids) != 1 {
            problem = fmt.tprintf("%s needs \"ids\" with exactly one node", req.op)
        } else if req.op != "prefab_create" {
            if pp := ed_prefab_of(&p.ed, Ed_Id(req.ids[0])); len(pp) > 0 {
                if lerr := ed_proto_prefab_load(p, pp); len(lerr) > 0 { problem = lerr }
            }
        }
        if len(problem) == 0 {
            switch req.op {
            case "prefab_create":
                if !ed_prefab_path_ok(req.path) {
                    problem = "prefab path must be relative, without '..', ending in .vprefab.json"
                } else if _, serr := os.stat(fmt.tprintf("%s/%s", p.root, req.path), context.temp_allocator); serr == nil {
                    problem = fmt.tprintf("%s already exists", req.path)
                } else {
                    target, done = ed_prefab_create(&p.ed, Ed_Id(req.ids[0]), req.path)
                }
            case "prefab_place":
                tf := ED_TRANSFORM_IDENTITY
                tf.pos, tf.rot_deg = req.pos, req.rot_deg
                target, done = ed_prefab_place(&p.ed, req.path, Ed_Id(req.parent), tf)
            case "prefab_apply":
                target, done = Ed_Id(req.ids[0]), ed_prefab_apply(&p.ed, Ed_Id(req.ids[0]))
            case "prefab_revert":
                target, done = Ed_Id(req.ids[0]), ed_prefab_revert(&p.ed, Ed_Id(req.ids[0]), req.key)
            case "prefab_unpack":
                target, done = Ed_Id(req.ids[0]), ed_prefab_unpack(&p.ed, Ed_Id(req.ids[0]))
            }
            if !done && len(problem) == 0 { problem = p.ed.error }
        }
        if len(problem) > 0 {
            ed_proto_error(p, id, "refused", problem)
            return p.out[:]
        }
        ed_proto_note_issuer(p, len(p.ed.history) != depth_before)
        strings.write_string(&b, `{"target":`)
        strings.write_i64(&b, i64(target))
        ed_proto_write_tail(&b, p)
    case "components":
        ed_components_write(&b)
    case "kinds":
        ed_kinds_write(&b)
    case "kind_scene":
        if ed_kind_find(req.kind) == nil {
            ed_proto_error(p, id, "not_found", fmt.tprintf("unknown kind %q", req.kind))
            return p.out[:]
        }
        ed_proto_reset(p)
        if kerr := ed_kind_scene(&p.ed, req.kind); len(kerr) > 0 {
            ed_proto_error(p, id, "refused", kerr)
            return p.out[:]
        }
        ed_proto_set_path(p, ED_KIND_SCENE_PATH)
        p.dirty = true
        ed_proto_emit(p, `{"event":"reset"}`)
        ed_proto_write_snapshot(&b, p)
    case "component_add", "component_set", "component_remove":
        target, code, msg := ed_proto_component_op(p, req, obj)
        if len(code) > 0 {
            ed_proto_error(p, id, code, msg)
            return p.out[:]
        }
        strings.write_string(&b, `{"target":`)
        strings.write_i64(&b, i64(target))
        ed_proto_write_tail(&b, p)
    case "asset_settings", "asset_set", "asset_sources", "asset_import", "asset_reimport":
        if code, msg := ed_proto_asset_op(p, req, obj, &b); len(code) > 0 {
            ed_proto_error(p, id, code, msg)
            return p.out[:]
        }
    case "shutdown":
        p.quit = true
        strings.write_string(&b, "{}")
    case "mirror_sync":
        // live state changed by the host since the last sync (history-free)
        if p.on_sync != nil { p.on_sync(p.on_change_user, p) }
        changed := ed_mirror_take_changed(p)
        fmt.sbprintf(&b, `{{"live_revision":%d,"revision":%d,"nodes":[`, p.live_revision, p.revision)
        first := true
        for nid in changed {
            n := ed_node(&p.ed, nid)
            if n == nil || !n.alive { continue }
            if !first { strings.write_byte(&b, ',') }
            first = false
            ed_proto_write_node(&b, n)
        }
        strings.write_string(&b, "]}")
    case "query":
        // nodes whose name contains `name` (case-insensitive), optionally under `parent`
        // (direct children; -1 = anywhere), at most `limit` (default 200)
        if p.on_sync != nil { p.on_sync(p.on_change_user, p) }
        needle := ""
        if v, ok := obj["name"].(json.String); ok { needle = strings.to_lower(v, context.temp_allocator) }
        under: i64 = -1
        if v, ok := obj["parent"].(json.Integer); ok { under = v }
        limit: i64 = 200
        if v, ok := obj["limit"].(json.Integer); ok && v > 0 { limit = v }
        strings.write_string(&b, `{"nodes":[`)
        count, total: i64
        for &n in p.ed.nodes {
            if !n.alive { continue }
            if under >= 0 && i64(n.parent) != under { continue }
            if len(needle) > 0 && !strings.contains(strings.to_lower(n.name, context.temp_allocator), needle) { continue }
            total += 1
            if count >= limit { continue }
            if count > 0 { strings.write_byte(&b, ',') }
            count += 1
            ed_proto_write_node(&b, &n)
        }
        fmt.sbprintf(&b, `],"total":%d}}`, total)
    case "":
        ed_proto_error(p, id, "bad_request", "request needs an \"op\"")
        return p.out[:]
    case:
        if p.host_op != nil {
            for hop in p.host_ops {
                if hop != req.op { continue }
                code, msg := p.host_op(p.on_change_user, p, req.op, obj, &b)
                if len(code) > 0 {
                    ed_proto_error(p, id, code, msg)
                    return p.out[:]
                }
                ed_proto_ok(p, id, strings.to_string(b))
                return p.out[:]
            }
        }
        ed_proto_error(p, id, "unknown_op", fmt.tprintf("unknown op %q", req.op))
        return p.out[:]
    }
    ed_proto_ok(p, id, strings.to_string(b))
    return p.out[:]
}

// ---------------------------------------------------------------------------
// Output
// ---------------------------------------------------------------------------

@(private)
ed_proto_emit :: proc(p: ^Ed_Proto, line: string) {
    append(&p.out, strings.clone(line, p.out_alloc))
}

@(private="file")
ed_proto_ok :: proc(p: ^Ed_Proto, id: i64, result: string) {
    ed_proto_emit(p, fmt.tprintf(`{{"id":%d,"ok":true,"result":%s}}`, id, result))
}

@(private)
ed_proto_error :: proc(p: ^Ed_Proto, id: i64, code, message: string) {
    idtext := id < 0 ? "null" : fmt.tprintf("%d", id)
    ed_proto_emit(p, fmt.tprintf(`{{"id":%s,"ok":false,"error":{{"code":%s,"message":%s}}}}`, idtext, pj_tstr(code), pj_tstr(message)))
}

@(private)
ed_proto_listener :: proc(user: rawptr, event: Ed_Event, cmd: ^Ed_Cmd) {
    p := (^Ed_Proto)(user)
    p.dirty = true
    p.revision += 1
    defer if p.on_change != nil { p.on_change(p.on_change_user, event, cmd) }
    if p.out_alloc.procedure == nil { return } // edit made outside a request (e.g. a test)
    name := event == .Apply ? "apply" : event == .Undo ? "undo" : "redo"
    wire, _ := ed_cmd_to_json(cmd^, context.temp_allocator)
    ed_proto_emit(p, fmt.tprintf(`{{"event":%s,"issuer":%s,"revision":%d,"cmd":%s}}`, pj_tstr(name), pj_tstr(len(p.issuer) > 0 ? p.issuer : "ui"), p.revision, wire))
}

// The commands of a request's "cmds". A transform without "scale" means unit
// scale, as for "apply".
@(private="file")
ed_proto_wire_cmds :: proc(wire: []Ed_Cmd_Wire, obj: json.Object, op: string) -> (cmds: []Ed_Cmd, err: string) {
    raw, _ := obj["cmds"].(json.Array)
    if len(wire) == 0 { return nil, fmt.tprintf("%s needs a non-empty \"cmds\" array", op) }
    cmds = make([]Ed_Cmd, len(wire), context.temp_allocator)
    for w, i in wire {
        c, ok := ed_cmd_from_wire(w)
        if !ok { return nil, fmt.tprintf("cmds[%d]: unknown command op %q", i, w.op) }
        if i < len(raw) {
            if cobj, _ := raw[i].(json.Object); !("scale" in cobj) { c.transform.scale = {1, 1, 1} }
        }
        cmds[i] = c
    }
    return
}

// Writes `,"history":{...},"revision":n,"dirty":b}` (or without the leading
// comma when `comma` is false) to close a result object.
@(private)
ed_proto_write_tail :: proc(b: ^strings.Builder, p: ^Ed_Proto, comma := true) {
    if comma { strings.write_byte(b, ',') }
    strings.write_string(b, `"history":`)
    ed_proto_write_history(b, p)
    fmt.sbprintf(b, `,"revision":%d,"dirty":%v}}`, p.revision, p.dirty)
}

@(private="file")
ed_proto_write_history :: proc(b: ^strings.Builder, p: ^Ed_Proto) {
    e := &p.ed
    fmt.sbprintf(b, `{{"can_undo":%v,"can_redo":%v,"undo_label":%s,"redo_label":%s,"undo_issuer":%s,"redo_issuer":%s,"cursor":%d,"depth":%d,"group_open":%v}}`,
        ed_can_undo(e), ed_can_redo(e), pj_tstr(ed_undo_label(e)), pj_tstr(ed_redo_label(e)), pj_tstr(ed_undo_issuer(e)), pj_tstr(ed_redo_issuer(e)),
        e.cursor, len(e.history), e.group_depth > 0)
}

// The issuer of the edits that follow: events name it, new history steps record it.
@(private)
ed_proto_set_issuer :: proc(p: ^Ed_Proto, issuer: string) {
    p.issuer = issuer
    p.ed.issuer = issuer
}

// Brings Ed_Proto.issuers in step with the history; `created`: the newest
// applied entry is new (the command layer recorded its issuer).
ed_proto_note_issuer :: proc(p: ^Ed_Proto, created: bool) {
    resize(&p.issuers, len(p.ed.history))
    if created && p.ed.cursor > 0 { p.issuers[p.ed.cursor - 1] = p.ed.history[p.ed.cursor - 1].issuer }
}

@(private="file")
ed_proto_write_ids :: proc(b: ^strings.Builder, ids: []Ed_Id) {
    strings.write_byte(b, '[')
    for id, i in ids {
        if i > 0 { strings.write_byte(b, ',') }
        strings.write_i64(b, i64(id))
    }
    strings.write_byte(b, ']')
}

@(private="file")
ed_proto_write_vec3 :: proc(b: ^strings.Builder, v: [3]f32) {
    strings.write_byte(b, '[')
    for x, i in v {
        if i > 0 { strings.write_byte(b, ',') }
        pj_f32(b, x)
    }
    strings.write_byte(b, ']')
}

// The members of a "props" or "settings" array, by key: {"key","type","value"}.
@(private)
ed_proto_write_props :: proc(b: ^strings.Builder, props: map[string]Ed_Value) {
    keys := make([dynamic]string, context.temp_allocator)
    for k in props { append(&keys, k) }
    slice.sort(keys[:])
    for k, i in keys {
        if i > 0 { strings.write_byte(b, ',') }
        strings.write_string(b, `{"key":`)
        pj_str(b, k)
        switch v in props[k] {
        case bool: fmt.sbprintf(b, `,"type":"bool","value":%v}}`, v)
        case i64: fmt.sbprintf(b, `,"type":"int","value":%d}}`, v)
        case f64:
            strings.write_string(b, `,"type":"float","value":`)
            pj_f64(b, v)
            strings.write_byte(b, '}')
        case string:
            strings.write_string(b, `,"type":"string","value":`)
            pj_str(b, v)
            strings.write_byte(b, '}')
        case [3]f32:
            strings.write_string(b, `,"type":"vec3","value":`)
            ed_proto_write_vec3(b, v)
            strings.write_byte(b, '}')
        }
    }
}

// One node object: {"id","parent","name","transform","props"}.
ed_proto_write_node :: proc(b: ^strings.Builder, n: ^Ed_Node) {
    fmt.sbprintf(b, `{{"id":%d,"parent":%d,"name":`, n.id, n.parent)
    pj_str(b, n.name)
    strings.write_string(b, `,"transform":{"pos":`)
    ed_proto_write_vec3(b, n.transform.pos)
    strings.write_string(b, `,"rot_deg":`)
    ed_proto_write_vec3(b, n.transform.rot_deg)
    strings.write_string(b, `,"scale":`)
    ed_proto_write_vec3(b, n.transform.scale)
    strings.write_string(b, `},"props":[`)
    ed_proto_write_props(b, n.props)
    strings.write_string(b, "]}")
}

// nodes + assets: the part of the document that is saved.
@(private="file")
ed_proto_write_nodes_assets :: proc(b: ^strings.Builder, p: ^Ed_Proto) {
    strings.write_string(b, `"nodes":[`)
    first := true
    for &n in p.ed.nodes {
        if !n.alive { continue }
        if !first { strings.write_byte(b, ',') }
        first = false
        ed_proto_write_node(b, &n)
    }
    strings.write_string(b, `],"assets":[`)
    first = true
    for &a in p.ed.assets {
        if !a.alive { continue }
        if !first { strings.write_byte(b, ',') }
        first = false
        fmt.sbprintf(b, `{{"id":%d,"path":%s,"kind":%s`, a.id, pj_tstr(a.path), pj_tstr(a.kind))
        if len(a.settings) > 0 {
            strings.write_string(b, `,"settings":[`)
            ed_proto_write_props(b, a.settings)
            strings.write_byte(b, ']')
        }
        strings.write_byte(b, '}')
    }
    strings.write_byte(b, ']')
}

@(private)
ed_proto_write_snapshot :: proc(b: ^strings.Builder, p: ^Ed_Proto) {
    // drop selected ids that an undo/delete removed
    for i := len(p.selection) - 1; i >= 0; i -= 1 {
        if ed_node(&p.ed, p.selection[i]) == nil { ordered_remove(&p.selection, i) }
    }
    strings.write_string(b, `{"path":`)
    pj_str(b, p.scene_path)
    strings.write_byte(b, ',')
    ed_proto_write_nodes_assets(b, p)
    strings.write_string(b, `,"selection":`)
    ed_proto_write_ids(b, p.selection[:])
    strings.write_string(b, `,"proposal":`)
    if p.proposal.active { ed_proto_write_proposal(b, p) } else { strings.write_string(b, "null") }
    ed_proto_write_instances(b, p)
    ed_proto_write_tail(b, p)
}

// `,"instances":[...]` when the document holds prefab instances: per instance
// its expanded prefab nodes (ids above ED_SCENE_MAX_ID, read-only views), their
// name paths (for overrides), the override keys and any expansion problem.
@(private="file")
ed_proto_write_instances :: proc(b: ^strings.Builder, p: ^Ed_Proto) {
    first := true
    next_id := Ed_Id(ED_SCENE_MAX_ID + 1)
    for i in 0 ..< len(p.ed.nodes) {
        n := &p.ed.nodes[i]
        if !n.alive { continue }
        path := ed_prefab_of_node(n)
        if len(path) == 0 { continue }
        strings.write_string(b, first ? `,"instances":[` : ",")
        first = false
        out := make([dynamic]Ed_Prefab_Node, context.temp_allocator)
        root_props, err := ed_prefab_expand_view(&p.ed, n.id, ed_proto_prefab_reader, p, &next_id, &out)
        fmt.sbprintf(b, `{{"id":%d,"prefab":%s,"problem":%s,"overrides":`, n.id, pj_tstr(path), pj_tstr(err))
        pj_strs(b, ed_prefab_overrides(&p.ed, n.id))
        // the instance with its merged props (what a game sees at the instance)
        strings.write_string(b, `,"root":`)
        merged := make(map[string]Ed_Value, context.temp_allocator)
        if len(err) == 0 { for k, v in root_props { merged[k] = v } } else { for k, v in n.props { merged[k] = v } }
        merged[ED_PREFAB_KEY] = path
        root_view := Ed_Node{id = n.id, name = n.name, parent = n.parent, transform = n.transform, props = merged, alive = true}
        ed_proto_write_node(b, &root_view)
        strings.write_string(b, `,"nodes":[`)
        if len(err) == 0 {
            for &o, j in out {
                if j > 0 { strings.write_byte(b, ',') }
                view := Ed_Node{id = o.id, name = o.name, parent = o.parent, transform = o.transform, props = o.props, alive = true}
                ed_proto_write_node(b, &view)
            }
        }
        strings.write_string(b, `],"paths":`)
        paths := make([]string, len(err) == 0 ? len(out) : 0, context.temp_allocator)
        for j in 0 ..< len(paths) { paths[j] = out[j].path }
        pj_strs(b, paths)
        strings.write_byte(b, '}')
    }
    if !first { strings.write_byte(b, ']') }
}

// Prefab bodies: the editor's table first, else the file under the project
// root (kept in the table as the unedited baseline, outside the history).
ed_proto_prefab_reader :: proc(user: rawptr, path: string) -> (string, bool) {
    p := (^Ed_Proto)(user)
    if body, ok := p.ed.prefabs[path]; ok { return body, true }
    if !ed_prefab_path_ok(path) { return "", false }
    data, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s", p.root, path), context.temp_allocator)
    if err != nil { return "", false }
    a := p.ed.alloc
    p.ed.prefabs[strings.clone(path, a)] = strings.clone(string(data), a)
    return p.ed.prefabs[path], true
}

// Makes `path` (and every prefab it nests) available to the prefab commands;
// returns a problem if it cannot be read or expanded.
ed_proto_prefab_load :: proc(p: ^Ed_Proto, path: string) -> string {
    if !ed_prefab_path_ok(path) { return fmt.tprintf("%q must be relative, without '..', ending in %s", path, ED_PREFAB_EXT) }
    out := make([dynamic]Ed_Prefab_Node, context.temp_allocator)
    x := Ed_Prefab_Expander{read = ed_proto_prefab_reader, user = p, next_id = ED_SCENE_MAX_ID + 1, out = &out, recurse = true, alloc = context.temp_allocator}
    x.stack = make([dynamic]string, context.temp_allocator)
    _, err := ed_prefab_expand_one(&x, 0, "", path, nil, nil)
    return err
}

// Writes every prefab body whose file differs (created or edited prefabs).
@(private="file")
ed_proto_save_prefabs :: proc(p: ^Ed_Proto) -> string {
    paths := make([dynamic]string, context.temp_allocator)
    for path in p.ed.prefabs { append(&paths, path) }
    slice.sort(paths[:])
    for path in paths {
        body := p.ed.prefabs[path]
        if !ed_prefab_path_ok(path) { continue }
        full := fmt.tprintf("%s/%s", p.root, path)
        if cur, rerr := os.read_entire_file_from_path(full, context.temp_allocator); rerr == nil && string(cur) == body { continue }
        if dir, _ := os.split_path(full); len(dir) > 0 { os.make_directory_all(dir) }
        tmp := fmt.tprintf("%s.tmp", full)
        if err := os.write_entire_file(tmp, body); err != nil { return fmt.tprintf("cannot write %s (%v)", path, err) }
        if err := os.rename(tmp, full); err != nil {
            os.remove(tmp)
            return fmt.tprintf("cannot replace %s (%v)", path, err)
        }
    }
    return ""
}

@(private="file")
ed_proto_write_transform :: proc(b: ^strings.Builder, t: Ed_Transform) {
    strings.write_string(b, `{"pos":`)
    ed_proto_write_vec3(b, t.pos)
    strings.write_string(b, `,"rot_deg":`)
    ed_proto_write_vec3(b, t.rot_deg)
    strings.write_string(b, `,"scale":`)
    ed_proto_write_vec3(b, t.scale)
    strings.write_byte(b, '}')
}

// The active proposal: {"label","issuer","previews":[...],"oracle":{...}}.
@(private="file")
ed_proto_write_proposal :: proc(b: ^strings.Builder, p: ^Ed_Proto) {
    prop := &p.proposal
    strings.write_string(b, `{"label":`)
    pj_str(b, prop.label)
    strings.write_string(b, `,"issuer":`)
    pj_str(b, prop.issuer)
    strings.write_string(b, `,"previews":[`)
    for pv, i in prop.previews {
        if i > 0 { strings.write_byte(b, ',') }
        fmt.sbprintf(b, `{{"id":%d,"name":`, pv.id)
        pj_str(b, pv.name)
        strings.write_string(b, `,"kind":`)
        pj_str(b, ed_cmd_to_wire(Ed_Cmd{kind = pv.kind}).op)
        fmt.sbprintf(b, `,"parent":%d,"box_min":`, pv.parent)
        ed_proto_write_vec3(b, pv.box_min)
        strings.write_string(b, `,"box_max":`)
        ed_proto_write_vec3(b, pv.box_max)
        strings.write_string(b, `,"before":`)
        ed_proto_write_transform(b, pv.before)
        strings.write_string(b, `,"after":`)
        ed_proto_write_transform(b, pv.after)
        if len(pv.shape) > 0 {
            strings.write_string(b, `,"shape":`)
            pj_str(b, pv.shape)
            fmt.sbprintf(b, `,"steps":%d`, pv.steps)
        }
        strings.write_byte(b, '}')
    }
    fmt.sbprintf(b, `],"oracle":{{"ok":%v,"min_clearance_m":`, prop.oracle.ok)
    pj_f32(b, prop.oracle.min_clearance_m)
    strings.write_string(b, `,"overlaps":[`)
    for o, i in prop.oracle.overlaps {
        if i > 0 { strings.write_byte(b, ',') }
        fmt.sbprintf(b, `{{"a":%d,"b":%d,"penetration_m":`, o.a, o.b)
        pj_f32(b, o.penetration_m)
        strings.write_byte(b, '}')
    }
    strings.write_string(b, `],"summary":`)
    pj_str(b, prop.oracle.summary)
    strings.write_string(b, "}}")
}

// The *.vscene.json file body.
@(private)
ed_proto_write_document :: proc(b: ^strings.Builder, p: ^Ed_Proto) {
    version := ED_SCENE_VERSION
    for &n in p.ed.nodes {
        if n.alive && len(ed_prefab_of_node(&n)) > 0 { version = ED_SCENE_VERSION_PREFABS; break }
    }
    for &a in p.ed.assets { if a.alive && len(a.settings) > 0 { version = ED_SCENE_VERSION_SETTINGS; break } }
    fmt.sbprintf(b, `{{"format":%s,"version":%d,`, pj_tstr(ED_SCENE_FORMAT), version)
    ed_proto_write_nodes_assets(b, p)
    strings.write_string(b, "}\n")
}

@(private="file")
ed_proto_write_plugins :: proc(b: ^strings.Builder, p: ^Ed_Proto, dirs: []string) {
    strings.write_string(b, `{"plugins":[`)
    dir_problems := make([dynamic]string, context.temp_allocator)
    first := true
    for dir in dirs {
        if !ed_proto_rel_ok(dir) {
            append(&dir_problems, fmt.tprintf("%s: plugin dirs must be relative to the project, without '..'", dir))
            continue
        }
        full := fmt.tprintf("%s/%s", p.root, dir)
        entries, err := os.read_all_directory_by_path(full, context.temp_allocator)
        if err != nil && err != .Not_Exist {
            // one retry: the listing opens every entry, and a transient
            // per-entry failure there fails the whole listing
            entries, err = os.read_all_directory_by_path(full, context.temp_allocator)
        }
        if err != nil {
            append(&dir_problems, fmt.tprintf("%s: cannot list (%v)", dir, err))
            continue
        }
        names := make([dynamic]string, context.temp_allocator)
        for fi in entries {
            if !strings.has_suffix(fi.name, ".plugin.json") { continue }
            kind := fi.type
            if kind != .Regular && kind != .Directory {
                // some filesystems leave the entry type unset; ask stat instead
                if st, serr := os.stat(fmt.tprintf("%s/%s", full, fi.name), context.temp_allocator); serr == nil { kind = st.type }
            }
            if kind == .Regular { append(&names, fi.name) }
        }
        slice.sort(names[:])
        for name in names {
            m, problems := ed_plugin_load(fmt.tprintf("%s/%s", full, name), context.temp_allocator)
            manifest, merr := json.marshal(m, {}, context.temp_allocator)
            if merr == nil { // JSON5 numbers JSON does not have (Infinity) would break the whole response
                _, jerr := json_read(string(manifest), json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
                if jerr != nil { manifest = transmute([]byte)string("null") }
            }
            if !first { strings.write_byte(b, ',') }
            first = false
            strings.write_string(b, `{"path":`)
            pj_str(b, fmt.tprintf("%s/%s", dir, name))
            strings.write_string(b, `,"manifest":`)
            strings.write_string(b, merr == nil ? string(manifest) : "null")
            strings.write_string(b, `,"problems":`)
            pj_strs(b, problems)
            strings.write_byte(b, '}')
        }
    }
    strings.write_string(b, `],"problems":`)
    pj_strs(b, dir_problems[:])
    strings.write_byte(b, '}')
}

// ---------------------------------------------------------------------------
// Document files
// ---------------------------------------------------------------------------

@(private)
ed_proto_rel_ok :: proc(rel: string) -> bool {
    if len(rel) == 0 || rel[0] == '/' || strings.contains_rune(rel, '\\') || strings.contains_rune(rel, 0) { return false }
    for part in strings.split(rel, "/", context.temp_allocator) {
        if part == ".." { return false }
    }
    return true
}

// Resolves a scene path under the project root; returns a problem string on refusal.
@(private="file")
ed_proto_scene_path :: proc(p: ^Ed_Proto, rel: string) -> (full: string, problem: string) {
    if len(rel) == 0 { return "", "no path given and the document has never been saved" }
    if !ed_proto_rel_ok(rel) { return "", fmt.tprintf("%q must be relative to the project, without '..'", rel) }
    if !strings.has_suffix(rel, ED_SCENE_EXT) { return "", fmt.tprintf("%q must end in %s", rel, ED_SCENE_EXT) }
    return fmt.tprintf("%s/%s", p.root, rel), ""
}

@(private)
ed_proto_set_path :: proc(p: ^Ed_Proto, rel: string) {
    old := p.scene_path // rel may be p.scene_path itself: copy before freeing
    p.scene_path = strings.clone(rel)
    delete(old)
}

@(private)
ed_proto_reset :: proc(p: ^Ed_Proto) {
    ed_proposal_discard(p)
    ed_proto_sources_clear(p)
    ed_destroy(&p.ed)
    ed_init(&p.ed)
    p.ed.listener = ed_proto_listener
    p.ed.listener_user = p
    p.ed.issuer = p.issuer
    clear(&p.selection)
    clear(&p.issuers)
    p.dirty = false
    p.revision += 1
}

@(private)
Ed_Scene_Node :: struct {
    id, parent: Ed_Id,
    name:       string,
    transform:  Ed_Transform,
    keys:       [dynamic]string,
    values:     [dynamic]Ed_Value,
}

@(private)
sj_num :: proc(v: json.Value) -> (f64, bool) {
    #partial switch x in v {
    case json.Integer: return f64(x), true
    case json.Float: return x, true
    }
    return 0, false
}

@(private)
sj_vec3 :: proc(v: json.Value) -> ([3]f32, bool) {
    arr, ok := v.(json.Array)
    if !ok || len(arr) != 3 { return {}, false }
    out: [3]f32
    for i in 0 ..< 3 {
        x, nok := sj_num(arr[i])
        if !nok { return {}, false }
        out[i] = f32(x)
    }
    return out, true
}

@(private)
Ed_Scene_Asset :: struct { id: Ed_Id, path, kind: string, keys: [dynamic]string, values: [dynamic]Ed_Value }

// A "props" or "settings" array: typed values under unique keys. `what` and `at`
// name it in the error message.
@(private="file")
ed_doc_parse_props :: proc(pv: json.Value, what, at: string, keys: ^[dynamic]string, values: ^[dynamic]Ed_Value) -> (err: string) {
    props, props_ok := pv.(json.Array)
    if !props_ok { err = fmt.tprintf("%s must be an array", what); return }
    for prop, j in props {
        po, po_ok := prop.(json.Object)
        if !po_ok { err = fmt.tprintf("%s[%d] must be an object", at, j); return }
        key, _ := po["key"].(json.String)
        kind, _ := po["type"].(json.String)
        if len(key) == 0 { err = fmt.tprintf("%s[%d]: empty key", at, j); return }
        if slice.contains(keys[:], key) { err = fmt.tprintf("%s[%d]: duplicate key %q", at, j, key); return }
        value: Ed_Value
        switch kind {
        case "bool":
            x, xok := po["value"].(json.Boolean)
            if !xok { err = fmt.tprintf("%s[%d]: value must be a bool", at, j); return }
            value = x
        case "int":
            x, xok := po["value"].(json.Integer)
            if !xok { err = fmt.tprintf("%s[%d]: value must be an integer", at, j); return }
            value = i64(x)
        case "float":
            x, xok := sj_num(po["value"])
            if !xok { err = fmt.tprintf("%s[%d]: value must be a number", at, j); return }
            value = x
        case "string":
            x, xok := po["value"].(json.String)
            if !xok { err = fmt.tprintf("%s[%d]: value must be a string", at, j); return }
            value = x
        case "vec3":
            x, xok := sj_vec3(po["value"])
            if !xok { err = fmt.tprintf("%s[%d]: value must be 3 numbers", at, j); return }
            value = x
        case:
            err = fmt.tprintf("%s[%d]: type %q must be bool, int, float, string or vec3", at, j, kind)
            return
        }
        append(keys, key)
        append(values, value)
    }
    return
}

// Parses and validates a document body of the given format (scene or prefab):
// nodes with unique ids, existing parents, no parent cycles, typed props, and
// an optional asset list. Everything lives in the temp allocator.
@(private)
ed_doc_parse :: proc(text, format: string, min_version, max_version: int) -> (nodes: [dynamic]Ed_Scene_Node, assets: [dynamic]Ed_Scene_Asset, max_id, max_asset: Ed_Id, err: string) {
    ta := context.temp_allocator
    v, jerr := json_read(text, json.DEFAULT_SPECIFICATION, true, ta)
    if jerr != nil { err = fmt.tprintf("not valid JSON (%v)", jerr); return }
    root, ok := v.(json.Object)
    if !ok { err = "document must be a JSON object"; return }
    if f, _ := root["format"].(json.String); f != format { err = fmt.tprintf("format must be %q", format); return }
    if ver, _ := root["version"].(json.Integer); ver < i64(min_version) || ver > i64(max_version) {
        err = min_version == max_version ? fmt.tprintf("version must be %d", min_version) : fmt.tprintf("version must be %d to %d", min_version, max_version)
        return
    }
    nodes_v, nodes_ok := root["nodes"].(json.Array)
    if !nodes_ok { err = "\"nodes\" must be an array"; return }
    assets_v, assets_ok := root["assets"].(json.Array)
    if !assets_ok && root["assets"] != nil { err = "\"assets\" must be an array"; return }

    nodes = make([dynamic]Ed_Scene_Node, ta)
    by_id := make(map[Ed_Id]int, allocator = ta)
    for nv, i in nodes_v {
        no, is_obj := nv.(json.Object)
        if !is_obj { err = fmt.tprintf("nodes[%d] must be an object", i); return }
        id, _ := no["id"].(json.Integer)
        parent, _ := no["parent"].(json.Integer)
        name, name_ok := no["name"].(json.String)
        if id <= 0 || id > ED_SCENE_MAX_ID { err = fmt.tprintf("nodes[%d]: id must be 1..%d", i, ED_SCENE_MAX_ID); return }
        if parent < 0 { err = fmt.tprintf("nodes[%d]: parent must be >= 0", i); return }
        if !name_ok { err = fmt.tprintf("nodes[%d]: name must be a string", i); return }
        if Ed_Id(id) in by_id { err = fmt.tprintf("nodes[%d]: duplicate id %d", i, id); return }
        n := Ed_Scene_Node{id = Ed_Id(id), parent = Ed_Id(parent), name = name, transform = ED_TRANSFORM_IDENTITY}
        n.keys = make([dynamic]string, ta)
        n.values = make([dynamic]Ed_Value, ta)
        if tv, has_tf := no["transform"]; has_tf {
            to, tf_ok := tv.(json.Object)
            if !tf_ok { err = fmt.tprintf("nodes[%d]: transform must be an object", i); return }
            vok: bool
            if n.transform.pos, vok = sj_vec3(to["pos"]); !vok { err = fmt.tprintf("nodes[%d]: transform.pos must be 3 numbers", i); return }
            if n.transform.rot_deg, vok = sj_vec3(to["rot_deg"]); !vok { err = fmt.tprintf("nodes[%d]: transform.rot_deg must be 3 numbers", i); return }
            if n.transform.scale, vok = sj_vec3(to["scale"]); !vok { err = fmt.tprintf("nodes[%d]: transform.scale must be 3 numbers", i); return }
        }
        if pv, has_props := no["props"]; has_props {
            if err = ed_doc_parse_props(pv, fmt.tprintf("nodes[%d]: props", i), fmt.tprintf("nodes[%d].props", i), &n.keys, &n.values); len(err) > 0 { return }
        }
        by_id[n.id] = len(nodes)
        append(&nodes, n)
    }
    for &n in nodes {
        if n.parent != 0 && !(n.parent in by_id) { err = fmt.tprintf("node %d: parent %d does not exist", n.id, n.parent); return }
        // walk to the root; more steps than nodes means a cycle
        cur := n.parent
        for steps := 0; cur != 0; steps += 1 {
            if steps > len(nodes) || cur == n.id { err = fmt.tprintf("node %d: parent chain has a cycle", n.id); return }
            cur = nodes[by_id[cur]].parent
        }
        max_id = max(max_id, n.id)
    }
    assets = make([dynamic]Ed_Scene_Asset, ta)
    for av, i in assets_v {
        ao, ao_ok := av.(json.Object)
        if !ao_ok { err = fmt.tprintf("assets[%d] must be an object", i); return }
        id, _ := ao["id"].(json.Integer)
        path, _ := ao["path"].(json.String)
        kind, _ := ao["kind"].(json.String)
        if id <= 0 || id > ED_SCENE_MAX_ID { err = fmt.tprintf("assets[%d]: id must be 1..%d", i, ED_SCENE_MAX_ID); return }
        if len(path) == 0 { err = fmt.tprintf("assets[%d]: empty path", i); return }
        for a in assets { if a.id == Ed_Id(id) { err = fmt.tprintf("assets[%d]: duplicate id %d", i, id); return } }
        s := Ed_Scene_Asset{id = Ed_Id(id), path = path, kind = kind, keys = make([dynamic]string, ta), values = make([dynamic]Ed_Value, ta)}
        if sv, has := ao["settings"]; has {
            if err = ed_doc_parse_props(sv, fmt.tprintf("assets[%d]: settings", i), fmt.tprintf("assets[%d].settings", i), &s.keys, &s.values); len(err) > 0 { return }
        }
        append(&assets, s)
        max_asset = max(max_asset, Ed_Id(id))
    }
    return
}

// Parses and validates a *.vscene.json body, then replaces the document
// (history cleared, ids preserved). On any problem the document is untouched.
// Version 1 to 3 (2 = may hold prefab instances, 3 = also import settings) are read.
ed_proto_load_document :: proc(p: ^Ed_Proto, text: string) -> string {
    nodes, assets, max_id, max_asset, err := ed_doc_parse(text, ED_SCENE_FORMAT, ED_SCENE_VERSION, ED_SCENE_VERSION_SETTINGS)
    if len(err) > 0 { return err }

    // valid: replace the document
    ed_proto_reset(p)
    e := &p.ed
    a := e.alloc
    for i in 0 ..< int(max_id) {
        append(&e.nodes, Ed_Node{id = Ed_Id(i + 1), props = make(map[string]Ed_Value, a)})
    }
    for &n in nodes {
        dst := &e.nodes[int(n.id) - 1]
        dst.alive = true
        dst.name = strings.clone(n.name, a)
        dst.parent = n.parent
        dst.transform = n.transform
        for key, k in n.keys {
            val := n.values[k]
            if s, is_s := val.(string); is_s { val = strings.clone(s, a) }
            dst.props[strings.clone(key, a)] = val
        }
    }
    for i in 0 ..< int(max_asset) { append(&e.assets, Ed_Asset{id = Ed_Id(i + 1)}) }
    for s in assets {
        dst := &e.assets[int(s.id) - 1]
        dst^ = {id = s.id, path = strings.clone(s.path, a), kind = strings.clone(s.kind, a), alive = true}
        if len(s.keys) > 0 { dst.settings = make(map[string]Ed_Value, a) }
        for key, k in s.keys {
            val := s.values[k]
            if str, is_s := val.(string); is_s { val = strings.clone(str, a) }
            dst.settings[strings.clone(key, a)] = val
        }
    }
    return ""
}

// ---------------------------------------------------------------------------
// JSON writing helpers
// ---------------------------------------------------------------------------

@(private)
pj_str :: proc(b: ^strings.Builder, s: string) {
    strings.write_byte(b, '"')
    for r in s {
        switch r {
        case '"': strings.write_string(b, `\"`)
        case '\\': strings.write_string(b, `\\`)
        case '\n': strings.write_string(b, `\n`)
        case '\r': strings.write_string(b, `\r`)
        case '\t': strings.write_string(b, `\t`)
        case:
            if r < 0x20 || r == 0x2028 || r == 0x2029 {
                fmt.sbprintf(b, `\u%04x`, int(r))
            } else {
                strings.write_rune(b, r)
            }
        }
    }
    strings.write_byte(b, '"')
}

@(private)
pj_tstr :: proc(s: string) -> string {
    b := strings.builder_make(context.temp_allocator)
    pj_str(&b, s)
    return strings.to_string(b)
}

@(private)
pj_strs :: proc(b: ^strings.Builder, list: []string) {
    strings.write_byte(b, '[')
    for s, i in list {
        if i > 0 { strings.write_byte(b, ',') }
        pj_str(b, s)
    }
    strings.write_byte(b, ']')
}

@(private="file")
pj_float :: proc(b: ^strings.Builder, f: f64, bits: int) {
    if math.is_nan(f) || math.is_inf(f) {
        strings.write_byte(b, '0') // JSON has no NaN/Inf
        return
    }
    if f == math.trunc(f) && abs(f) < 1e15 {
        strings.write_i64(b, i64(f))
        return
    }
    strings.write_float(b, f, 'g', -1, bits)
}

@(private="file")
pj_f32 :: proc(b: ^strings.Builder, f: f32) { pj_float(b, f64(f), 32) }

@(private="file")
pj_f64 :: proc(b: ^strings.Builder, f: f64) { pj_float(b, f, 64) }
