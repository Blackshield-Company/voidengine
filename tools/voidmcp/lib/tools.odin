package voidmcp

// MCP tools. Scene tools speak the editor protocol (doc.odin); build / test /
// bench / play run the engine's own make targets and binaries in `root`;
// self-check tools (replay_check, gate_check, image_check) let an agent prove a
// change before it reports success. Every scene edit is issued as "script" and
// is one undo step (labelled "Agent: ...").

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

Tool :: struct {
    name, title, description, schema: string,
}

// JSON Schemas are written out by hand (draft 2020-12 subset MCP clients accept).
TOOLS := [?]Tool{
    {"scene_summary", "Scene summary", "Generated summary of the current document (or the running game's scene): node counts, top-level groups with child and instance counts, asset histogram, look values, undo state. Start here.", `{"type":"object","properties":{"max_nodes":{"type":"integer","description":"list every node when the scene has at most this many (default 40)"}}}`},
    {"scene_query", "Query nodes", "Find nodes by name substring and/or parent id. Returns id, parent, name, transform and properties.", `{"type":"object","properties":{"name":{"type":"string"},"parent":{"type":"integer","description":"direct children of this id (0 = root level)"},"limit":{"type":"integer"}}}`},
    {"scene_create_node", "Create node", "Create a node (one undo step) with an optional transform and typed properties (bool, integer, number, string, [x,y,z]).", `{"type":"object","properties":{"name":{"type":"string"},"parent":{"type":"integer"},"pos":{"type":"array","items":{"type":"number"},"minItems":3,"maxItems":3},"rot_deg":{"type":"array","items":{"type":"number"},"minItems":3,"maxItems":3},"scale":{"type":"array","items":{"type":"number"},"minItems":3,"maxItems":3},"props":{"type":"object"}},"required":["name"]}`},
    {"scene_set_transform", "Set transform", "Move / rotate / scale a node (missing fields keep their value). On a live game this moves the object in the running frame.", `{"type":"object","properties":{"id":{"type":"integer"},"pos":{"type":"array","items":{"type":"number"}},"rot_deg":{"type":"array","items":{"type":"number"}},"scale":{"type":"array","items":{"type":"number"}}},"required":["id"]}`},
    {"scene_set_props", "Set properties", "Set one or more typed properties on a node as one undo step; null removes a property.", `{"type":"object","properties":{"id":{"type":"integer"},"props":{"type":"object"}},"required":["id","props"]}`},
    {"scene_delete_node", "Delete node", "Delete a node and its subtree (undoable).", `{"type":"object","properties":{"id":{"type":"integer"}},"required":["id"]}`},
    {"scene_prefab", "Prefab", "Prefabs (reusable node subtrees saved as *.vprefab.json): create one from a node's subtree (replaced by an instance), place an instance, apply an instance's overrides to its prefab, revert overrides, or unpack an instance into plain nodes. One undo step each.", `{"type":"object","properties":{"action":{"type":"string","enum":["create","place","apply","revert","unpack"]},"id":{"type":"integer","description":"node (create: subtree root; others: the instance)"},"path":{"type":"string","description":"project-relative *.vprefab.json (create, place)"},"parent":{"type":"integer"},"pos":{"type":"array","items":{"type":"number"},"minItems":3,"maxItems":3},"rot_deg":{"type":"array","items":{"type":"number"},"minItems":3,"maxItems":3},"key":{"type":"string","description":"revert: one override key (default all)"}},"required":["action"]}`},
    {"scene_undo", "Undo", "Undo the last edit (any issuer).", `{"type":"object","properties":{}}`},
    {"scene_redo", "Redo", "Redo the last undone edit.", `{"type":"object","properties":{}}`},
    {"scene_save", "Save scene", "Save the document as a project-relative *.vscene.json.", `{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}`},
    {"scene_load", "Load scene", "Load a project-relative *.vscene.json into the offline document.", `{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}`},
    {"set_look", "Set look", "Set the Look node's values (sun_elevation_deg, sun_azimuth_deg, sun_color, exposure, saturation, vignette, bloom_strength, fog_density, fog_sun_scatter); creates the Look node in an offline document. One undo step.", `{"type":"object","properties":{"values":{"type":"object"}},"required":["values"]}`},
    {"build", "Build", "Run a make target in the project (build, templar_valley, edserver, voidmcp, check, samples, studio-check).", `{"type":"object","properties":{"target":{"type":"string"}},"required":["target"]}`},
    {"run_tests", "Run tests", "Run the engine test suite (odin test tests/), optionally only the named tests.", `{"type":"object","properties":{"names":{"type":"array","items":{"type":"string"}}}}`},
    {"play", "Play", "Start a game with the editor live link and attach the document to it (scene tools then edit the running game).", `{"type":"object","properties":{"example":{"type":"string","description":"default templar_valley"},"port":{"type":"integer","description":"default 47800"},"args":{"type":"array","items":{"type":"string"}}}}`},
    {"stop", "Stop", "Stop the game started by play (or detach from an attached one).", `{"type":"object","properties":{}}`},
    {"link_attach", "Attach", "Attach to a game already running with --editor-link PORT.", `{"type":"object","properties":{"port":{"type":"integer"}},"required":["port"]}`},
    {"screenshot", "Screenshot", "Render the running game's current state and return it as a PNG (also written to path) with luminance stats.", `{"type":"object","properties":{"path":{"type":"string","description":"project-relative or /tmp/... .png (default /tmp/voidmcp-shot.png)"}}}`},
    {"stats", "Game stats", "Frame, fps and draw counts of the running game.", `{"type":"object","properties":{}}`},
    {"bench", "Bench", "Run templar_valley's riding (or on-foot) bench and return the BENCH line (fps, frame times).", `{"type":"object","properties":{"kind":{"type":"string","enum":["ride","foot"]},"quality":{"type":"string","enum":["low","medium","high","epic"]},"frames":{"type":"integer"},"size":{"type":"string","description":"WxH, default 1920x1080"}}}`},
    {"replay_check", "Deterministic replay check", "Self-check: the playtest recorder's bit-for-bit replay tests, sim replay and on-foot determinism tests, then the templar_valley fixture twice with identical output.", `{"type":"object","properties":{}}`},
    {"gate_check", "Test gates", "Self-check: make check, make test and the 8 fixture routes; reports each gate.", `{"type":"object","properties":{"skip_tests":{"type":"boolean"}}}`},
    {"image_check", "Screenshot check", "Self-check on PNGs: luminance stats and blank detection; diff against a reference (mean abs diff, changed fraction); or a fade check over a sequence.", `{"type":"object","properties":{"path":{"type":"string"},"reference":{"type":"string"},"sequence":{"type":"array","items":{"type":"string"}},"fade":{"type":"string","enum":["in","out"]},"max_changed":{"type":"number","description":"diff passes when changed fraction <= this (default 0.01)"}}}`},
}

tool_exists :: proc(name: string) -> bool {
    for t in TOOLS { if t.name == name { return true } }
    return false
}

tools_write_list :: proc(b: ^strings.Builder) {
    strings.write_string(b, `{"tools":[`)
    for t, i in TOOLS {
        if i > 0 { strings.write_byte(b, ',') }
        fmt.sbprintf(b, `{{"name":%s,"title":%s,"description":%s,"inputSchema":%s}}`, jstr(t.name), jstr(t.title), jstr(t.description), t.schema)
    }
    strings.write_string(b, "]}")
}

@(private="file")
fail :: proc(f: string, args: ..any) -> Tool_Result { return {text = fmt.tprintf(f, ..args), is_error = true} }

@(private="file")
okr :: proc(f: string, args: ..any) -> Tool_Result { return {text = fmt.tprintf(f, ..args)} }

tool_call :: proc(s: ^Server, name: string, a: json.Object) -> Tool_Result {
    switch name {
    case "scene_summary": return tool_scene_summary(s, a)
    case "scene_query":
        body := strings.builder_make(context.temp_allocator)
        strings.write_string(&body, `{"op":"query"`)
        if v, ok := a["name"].(json.String); ok { fmt.sbprintf(&body, `,"name":%s`, jstr(v)) }
        if v, ok := jnum(a["parent"]); ok { fmt.sbprintf(&body, `,"parent":%d`, i64(v)) }
        if v, ok := jnum(a["limit"]); ok { fmt.sbprintf(&body, `,"limit":%d`, i64(v)) }
        strings.write_byte(&body, '}')
        resp, p := doc_request(s, strings.to_string(body))
        if len(p) > 0 { return fail("query: %s", p) }
        return okr("%s", json_text(resp["result"]))
    case "scene_create_node": return tool_create(s, a)
    case "scene_set_transform": return tool_set_transform(s, a)
    case "scene_set_props":
        id, ok := jnum(a["id"])
        props, pok := a["props"].(json.Object)
        if !ok || !pok { return fail("need id and props") }
        return apply_props(s, i64(id), props, fmt.tprintf("Agent: set %d props", len(props)))
    case "scene_delete_node":
        id, ok := jnum(a["id"])
        if !ok { return fail("need id") }
        _, p := doc_request(s, fmt.tprintf(`{{"op":"apply","issuer":"script","label":"Agent: delete","cmd":{{"op":"delete_node","target":%d}}}}`, i64(id)))
        if len(p) > 0 { return fail("delete: %s", p) }
        return okr("deleted node %d (undo restores it)", i64(id))
    case "scene_prefab":
        action, _ := a["action"].(json.String)
        id, _ := jnum(a["id"])
        path, _ := a["path"].(json.String)
        key, _ := a["key"].(json.String)
        parent, _ := jnum(a["parent"])
        body := strings.builder_make(context.temp_allocator)
        switch action {
        case "create", "apply", "revert", "unpack":
            fmt.sbprintf(&body, `{{"op":"prefab_%s","issuer":"script","ids":[%d],"path":%s,"key":%s}}`, action, i64(id), jstr(path), jstr(key))
        case "place":
            pos, rot := [3]f64{}, [3]f64{}
            if arr, ok := a["pos"].(json.Array); ok && len(arr) == 3 { for i in 0 ..< 3 { pos[i], _ = jnum(arr[i]) } }
            if arr, ok := a["rot_deg"].(json.Array); ok && len(arr) == 3 { for i in 0 ..< 3 { rot[i], _ = jnum(arr[i]) } }
            fmt.sbprintf(&body, `{{"op":"prefab_place","issuer":"script","path":%s,"parent":%d,"pos":[%v,%v,%v],"rot_deg":[%v,%v,%v]}}`, jstr(path), i64(parent), pos[0], pos[1], pos[2], rot[0], rot[1], rot[2])
        case:
            return fail("action must be create, place, apply, revert or unpack")
        }
        resp, p := doc_request(s, strings.to_string(body))
        if len(p) > 0 { return fail("prefab %s: %s", action, p) }
        return okr("prefab %s ok (node %s, one undo step)", action, json_text(doc_result(resp)["target"]))
    case "scene_undo", "scene_redo":
        op := name == "scene_undo" ? "undo" : "redo"
        resp, p := doc_request(s, fmt.tprintf(`{{"op":%s,"issuer":"script"}}`, jstr(op)))
        if len(p) > 0 { return fail("%s: %s", op, p) }
        return okr("%s ok: %s", op, json_text(doc_result(resp)["history"]))
    case "scene_save", "scene_load":
        path, _ := a["path"].(json.String)
        op := name == "scene_save" ? "save" : "load"
        if s.linked && op == "load" { return fail("load replaces the document; stop or detach from the game first") }
        _, p := doc_request(s, fmt.tprintf(`{{"op":%s,"path":%s}}`, jstr(op), jstr(path)))
        if len(p) > 0 { return fail("%s: %s", op, p) }
        return okr("%s %s", op == "save" ? "saved" : "loaded", path)
    case "set_look": return tool_set_look(s, a)
    case "build":
        target, _ := a["target"].(json.String)
        allowed := []string{"build", "templar_valley", "edserver", "voidmcp", "check", "samples", "studio-check", "shared"}
        if !slice.contains(allowed, target) { return fail("target must be one of %v", allowed) }
        if s.no_spawn { return okr("make %s: skipped (no_spawn)", target) }
        code, out := run_cmd(s, {"nice", "-n", "19", "make", target}, 1800)
        return {text = fmt.tprintf("make %s: exit %d\n%s", target, code, tail_lines(out, 40)), is_error = code != 0}
    case "run_tests":
        cmd := make([dynamic]string, context.temp_allocator)
        append(&cmd, "nice", "-n", "19", "odin", "test", "tests/", "-out:/tmp/voidmcp-tests")
        if names, ok := a["names"].(json.Array); ok && len(names) > 0 {
            qual := make([dynamic]string, context.temp_allocator)
            for n in names { if v, isv := n.(json.String); isv { append(&qual, strings.contains(v, ".") ? v : fmt.tprintf("voidengine_test.%s", v)) } }
            append(&cmd, fmt.tprintf("-define:ODIN_TEST_NAMES=%s", strings.join(qual[:], ",", context.temp_allocator)))
        }
        if s.no_spawn { return okr("%v: skipped (no_spawn)", cmd[:]) }
        code, out := run_cmd(s, cmd[:], 1800)
        return {text = fmt.tprintf("tests: exit %d\n%s", code, test_digest(out)), is_error = code != 0}
    case "play": return tool_play(s, a)
    case "stop":
        was := s.linked
        game_stop(s)
        link_close(s)
        return okr("stopped (%s)", was ? "game closed" : "nothing attached")
    case "link_attach":
        port, ok := jnum(a["port"])
        if !ok { return fail("need port") }
        if !link_open(s, int(port), 4) { return fail("no live link on 127.0.0.1:%d", int(port)) }
        return okr("attached to 127.0.0.1:%d\n%s", int(port), summary_text(s, 0))
    case "screenshot": return tool_screenshot(s, a)
    case "stats":
        if !s.linked { return fail("no game attached (play or link_attach first)") }
        resp, p := doc_request(s, `{"op":"stats"}`)
        if len(p) > 0 { return fail("stats: %s", p) }
        return okr("%s", json_text(resp["result"]))
    case "bench": return tool_bench(s, a)
    case "replay_check": return tool_replay_check(s)
    case "gate_check": return tool_gate_check(s, a)
    case "image_check": return tool_image_check(s, a)
    }
    return fail("unknown tool %s", name)
}

json_text :: proc(v: json.Value) -> string {
    data, err := json.marshal(v, {}, context.temp_allocator)
    if err != nil { return "null" }
    return string(data)
}

// ---------------------------------------------------------------------------
// Scene
// ---------------------------------------------------------------------------

@(private="file")
prop_wire :: proc(key: string, v: json.Value) -> (string, bool) {
    k := jstr(key)
    #partial switch x in v {
    case nil: return fmt.tprintf(`"key":%s,"vtype":""`, k), true
    case json.Null: return fmt.tprintf(`"key":%s,"vtype":""`, k), true
    case json.Boolean: return fmt.tprintf(`"key":%s,"vtype":"bool","b":%v`, k, x), true
    case json.Integer: return fmt.tprintf(`"key":%s,"vtype":"int","i":%d`, k, x), true
    case json.Float: return fmt.tprintf(`"key":%s,"vtype":"float","f":%v`, k, x), true
    case json.String: return fmt.tprintf(`"key":%s,"vtype":"string","s":%s`, k, jstr(x)), true
    case json.Array:
        if v3, ok := jvec3(x); ok { return fmt.tprintf(`"key":%s,"vtype":"vec3","v":%s`, k, jvec3_text(v3)), true }
    }
    return "", false
}

@(private="file")
apply_props :: proc(s: ^Server, id: i64, props: json.Object, label: string, own_group := true, rollback_created := false) -> Tool_Result {
    keys := make([dynamic]string, context.temp_allocator)
    for k in props { append(&keys, k) }
    slice.sort(keys[:])
    for k in keys {
        if len(k) == 0 { return fail("property keys must not be empty") }
        if _, ok := prop_wire(k, props[k]); !ok { return fail("property %q: use bool, integer, number, string, [x,y,z] or null", k) }
    }
    if own_group { doc_request(s, fmt.tprintf(`{{"op":"begin_group","issuer":"script","label":%s}}`, jstr(label))) }
    applied := 0
    for k in keys {
        w, _ := prop_wire(k, props[k])
        _, p := doc_request(s, fmt.tprintf(`{{"op":"apply","issuer":"script","cmd":{{"op":"set_prop","target":%d,%s}}}}`, id, w))
        if len(p) > 0 {
            doc_request(s, `{"op":"end_group"}`)
            if applied > 0 || rollback_created { doc_request(s, `{"op":"undo","issuer":"script"}`) }
            return fail("set %s on %d: %s", k, id, p)
        }
        applied += 1
    }
    if own_group { doc_request(s, `{"op":"end_group"}`) }
    return okr("node %d: set %v (one undo step %q)", id, keys[:], label)
}

@(private="file")
tool_create :: proc(s: ^Server, a: json.Object) -> Tool_Result {
    name, _ := a["name"].(json.String)
    parent, _ := jnum(a["parent"])
    pos, _ := jvec3(a["pos"])
    rot, _ := jvec3(a["rot_deg"])
    scale, has_scale := jvec3(a["scale"])
    if !has_scale { scale = {1, 1, 1} }
    props, _ := a["props"].(json.Object)
    for k in props {
        if len(k) == 0 { return fail("property keys must not be empty") }
        if _, ok := prop_wire(k, props[k]); !ok { return fail("property %q: use bool, integer, number, string, [x,y,z] or null", k) }
    }
    label := fmt.tprintf("Agent: create %s", name)
    doc_request(s, fmt.tprintf(`{{"op":"begin_group","issuer":"script","label":%s}}`, jstr(label)))
    resp, p := doc_request(s, fmt.tprintf(`{{"op":"apply","issuer":"script","cmd":{{"op":"create_node","name":%s,"parent":%d,"pos":%s,"rot_deg":%s,"scale":%s}}}}`,
        jstr(name), i64(parent), jvec3_text(pos), jvec3_text(rot), jvec3_text(scale)))
    if len(p) > 0 { doc_request(s, `{"op":"end_group"}`); return fail("create: %s", p) }
    id, _ := doc_result(resp)["target"].(json.Integer)
    keys := make([dynamic]string, context.temp_allocator)
    for k in props { append(&keys, k) }
    slice.sort(keys[:])
    for k in keys {
        w, _ := prop_wire(k, props[k])
        _, p := doc_request(s, fmt.tprintf(`{{"op":"apply","issuer":"script","cmd":{{"op":"set_prop","target":%d,%s}}}}`, id, w))
        if len(p) > 0 {
            doc_request(s, `{"op":"end_group"}`)
            doc_request(s, `{"op":"undo","issuer":"script"}`)
            return fail("create property %q: %s", k, p)
        }
    }
    doc_request(s, `{"op":"end_group"}`)
    return okr("created node %d %q at %s with %d props (one undo step)", id, name, jvec3_text(pos), len(keys))
}

@(private="file")
find_node :: proc(s: ^Server, id: i64) -> (json.Object, bool) {
    resp, p := doc_request(s, `{"op":"query","limit":100000}`)
    if len(p) > 0 { return nil, false }
    nodes, _ := doc_result(resp)["nodes"].(json.Array)
    for n in nodes {
        o, _ := n.(json.Object)
        if v, _ := o["id"].(json.Integer); v == id { return o, true }
    }
    return nil, false
}

@(private="file")
tool_set_transform :: proc(s: ^Server, a: json.Object) -> Tool_Result {
    idf, ok := jnum(a["id"])
    if !ok { return fail("need id") }
    id := i64(idf)
    n, found := find_node(s, id)
    if !found { return fail("node %d does not exist", id) }
    t, _ := n["transform"].(json.Object)
    pos, _ := jvec3(t["pos"])
    rot, _ := jvec3(t["rot_deg"])
    scale, _ := jvec3(t["scale"])
    if v, ok2 := jvec3(a["pos"]); ok2 { pos = v }
    if v, ok2 := jvec3(a["rot_deg"]); ok2 { rot = v }
    if v, ok2 := jvec3(a["scale"]); ok2 { scale = v }
    _, p := doc_request(s, fmt.tprintf(`{{"op":"apply","issuer":"script","label":"Agent: transform","cmd":{{"op":"set_transform","target":%d,"pos":%s,"rot_deg":%s,"scale":%s}}}}`,
        id, jvec3_text(pos), jvec3_text(rot), jvec3_text(scale)))
    if len(p) > 0 { return fail("set_transform: %s", p) }
    return okr("node %d: pos %s rot_deg %s scale %s", id, jvec3_text(pos), jvec3_text(rot), jvec3_text(scale))
}

@(private="file")
tool_set_look :: proc(s: ^Server, a: json.Object) -> Tool_Result {
    values, ok := a["values"].(json.Object)
    if !ok { return fail("need values") }
    for k in values {
        if len(k) == 0 { return fail("property keys must not be empty") }
        if _, valid := prop_wire(k, values[k]); !valid { return fail("property %q: use bool, integer, number, string, [x,y,z] or null", k) }
    }
    resp, p := doc_request(s, `{"op":"query","name":"Look","parent":0,"limit":1}`)
    if len(p) > 0 { return fail("look: %s", p) }
    nodes, _ := doc_result(resp)["nodes"].(json.Array)
    id: i64
    grouped := false
    if len(nodes) > 0 {
        o, _ := nodes[0].(json.Object)
        id, _ = o["id"].(json.Integer)
    } else {
        if s.linked { return fail("the running game has no Look node") }
        // create + set as one undo step (groups nest)
        doc_request(s, `{"op":"begin_group","issuer":"script","label":"Agent: set look"}`)
        grouped = true
        r, p2 := doc_request(s, `{"op":"apply","issuer":"script","cmd":{"op":"create_node","name":"Look"}}`)
        if len(p2) > 0 { doc_request(s, `{"op":"end_group"}`); return fail("create Look: %s", p2) }
        id, _ = doc_result(r)["target"].(json.Integer)
    }
    res := apply_props(s, id, values, "Agent: set look", own_group = false, rollback_created = grouped)
    if grouped && !res.is_error { doc_request(s, `{"op":"end_group"}`) }
    return res
}

// Generated scene summary (also `voidmcp --summary`).
summary_text :: proc(s: ^Server, max_nodes: int) -> string {
    resp, p := doc_request(s, `{"op":"snapshot"}`)
    if len(p) > 0 { return fmt.tprintf("snapshot failed: %s", p) }
    return summary_from_snapshot(doc_result(resp), max_nodes, s.linked ? fmt.tprintf("live game on 127.0.0.1:%d", s.link_port) : "offline document")
}

summary_from_snapshot :: proc(snap: json.Object, max_nodes: int, source: string) -> string {
    nodes, _ := snap["nodes"].(json.Array)
    assets, _ := snap["assets"].(json.Array)
    b := strings.builder_make(context.temp_allocator)
    rev, _ := snap["revision"].(json.Integer)
    hist, _ := snap["history"].(json.Object)
    undo, _ := hist["undo_label"].(json.String)
    path, _ := snap["path"].(json.String)
    fmt.sbprintf(&b, "# Scene summary (%s)\n\n%d nodes, %d assets, revision %d, document %q, undo: %q\n\n", source, len(nodes), len(assets), rev, path, undo)
    Info :: struct { kids, instances: int, assets: map[string]int }
    info := make(map[i64]^Info, 64, context.temp_allocator)
    for n in nodes {
        o, _ := n.(json.Object)
        parent, _ := o["parent"].(json.Integer)
        if parent == 0 { continue }
        in_ := info[parent]
        if in_ == nil { in_ = new(Info, context.temp_allocator); in_.assets = make(map[string]int, 8, context.temp_allocator); info[parent] = in_ }
        in_.kids += 1
        props, _ := o["props"].(json.Array)
        for pr in props {
            po, _ := pr.(json.Object)
            key, _ := po["key"].(json.String)
            if key == "instances" { if v, isv := po["value"].(json.Integer); isv { in_.instances += int(v) } }
            if key == "asset" { if v, isv := po["value"].(json.String); isv { in_.assets[v] += 1 } }
        }
    }
    strings.write_string(&b, "## Top level\n\n")
    for n in nodes {
        o, _ := n.(json.Object)
        parent, _ := o["parent"].(json.Integer)
        if parent != 0 { continue }
        id, _ := o["id"].(json.Integer)
        name, _ := o["name"].(json.String)
        fmt.sbprintf(&b, "- **%s** (id %d)", name, id)
        if in_ := info[id]; in_ != nil {
            fmt.sbprintf(&b, ": %d children", in_.kids)
            if in_.instances > 0 { fmt.sbprintf(&b, ", %d instances", in_.instances) }
            if len(in_.assets) > 0 {
                Pair :: struct { k: string, v: int }
                ps := make([dynamic]Pair, context.temp_allocator)
                for k, v in in_.assets { append(&ps, Pair{k, v}) }
                slice.sort_by(ps[:], proc(x, y: Pair) -> bool { return x.v > y.v || (x.v == y.v && x.k < y.k) })
                strings.write_string(&b, ", assets:")
                for pr, i in ps[:min(len(ps), 6)] { fmt.sbprintf(&b, "%s %s x%d", i > 0 ? "," : "", pr.k, pr.v) }
            }
        }
        props, _ := o["props"].(json.Array)
        if len(props) > 0 && len(props) <= 12 {
            strings.write_string(&b, "; ")
            for pr, i in props {
                po, _ := pr.(json.Object)
                key, _ := po["key"].(json.String)
                if i > 0 { strings.write_string(&b, ", ") }
                fmt.sbprintf(&b, "%s=%s", key, short_value(po["value"]))
            }
        }
        strings.write_byte(&b, '\n')
    }
    if len(nodes) <= max_nodes {
        strings.write_string(&b, "\n## All nodes\n\n| id | parent | name | pos | rot_deg | scale | props |\n|---|---|---|---|---|---|---|\n")
        for n in nodes {
            o, _ := n.(json.Object)
            id, _ := o["id"].(json.Integer)
            parent, _ := o["parent"].(json.Integer)
            name, _ := o["name"].(json.String)
            t, _ := o["transform"].(json.Object)
            props, _ := o["props"].(json.Array)
            fmt.sbprintf(&b, "| %d | %d | %s | %s | %s | %s | %d |\n", id, parent, name, short_value(t["pos"]), short_value(t["rot_deg"]), short_value(t["scale"]), len(props))
        }
    }
    return strings.to_string(b)
}

@(private="file")
short_value :: proc(v: json.Value) -> string {
    #partial switch x in v {
    case json.Float: return fmt.tprintf("%.3g", x)
    case json.Integer: return fmt.tprintf("%d", x)
    case json.Boolean: return fmt.tprintf("%v", x)
    case json.String: return fmt.tprintf("%q", x)
    case json.Array:
        parts := make([dynamic]string, context.temp_allocator)
        for e in x { append(&parts, short_value(e)) }
        return fmt.tprintf("[%s]", strings.join(parts[:], ",", context.temp_allocator))
    }
    return "?"
}

@(private="file")
tool_scene_summary :: proc(s: ^Server, a: json.Object) -> Tool_Result {
    mx := 40
    if v, ok := jnum(a["max_nodes"]); ok { mx = int(v) }
    return okr("%s", summary_text(s, mx))
}

// ---------------------------------------------------------------------------
// Processes
// ---------------------------------------------------------------------------

// Runs a command in root, waits (timeout seconds), returns exit code and stdout+stderr.
run_cmd :: proc(s: ^Server, cmd: []string, timeout_s: int) -> (int, string) {
    full := make([dynamic]string, context.temp_allocator)
    append(&full, "timeout", fmt.tprintf("%d", timeout_s))
    append(&full, ..cmd)
    state, out, errb, err := os.process_exec({working_dir = s.root, command = full[:]}, context.temp_allocator)
    if err != nil { return -1, fmt.tprintf("cannot run %v (%v)", cmd, err) }
    return state.exit_code, fmt.tprintf("%s%s", string(out), string(errb))
}

tail_lines :: proc(s: string, n: int) -> string {
    lines := strings.split_lines(strings.trim_right_space(s), context.temp_allocator)
    if len(lines) <= n { return strings.join(lines, "\n", context.temp_allocator) }
    return strings.join(lines[len(lines) - n:], "\n", context.temp_allocator)
}

// The lines of an odin test run that matter: failures and the summary.
test_digest :: proc(out: string) -> string {
    b := strings.builder_make(context.temp_allocator)
    for l in strings.split_lines(out, context.temp_allocator) {
        if strings.contains(l, "[ERROR]") || strings.contains(l, "Finished") || strings.contains(l, "failed") || strings.contains(l, "Error:") {
            strings.write_string(&b, l)
            strings.write_byte(&b, '\n')
        }
    }
    if strings.builder_len(b) == 0 { return tail_lines(out, 20) }
    return strings.to_string(b)
}

game_stop :: proc(s: ^Server) {
    if s.linked && s.game_on {
        doc_request(s, `{"op":"quit"}`) // templar_valley host op: leave the frame loop
    }
    if !s.game_on { return }
    if _, err := os.process_wait(s.game, 8 * time.Second); err != nil { _ = os.process_kill(s.game) }
    s.game_on = false
}

@(private="file")
tool_play :: proc(s: ^Server, a: json.Object) -> Tool_Result {
    if s.no_spawn { return okr("play: skipped (no_spawn)") }
    example := "templar_valley"
    if v, ok := a["example"].(json.String); ok && len(v) > 0 { example = v }
    for c in example { if !(c == '_' || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) { return fail("bad example name") } }
    port := 47800
    if v, ok := jnum(a["port"]); ok { port = int(v) }
    game_stop(s)
    link_close(s)
    bin := fmt.tprintf("./%s", example)
    if !os.exists(fmt.tprintf("%s/%s", s.root, example)) { return fail("%s is not built (build target %s)", bin, example) }
    cmd := make([dynamic]string, context.temp_allocator)
    append(&cmd, ..s.launcher)
    append(&cmd, bin, "--editor-link", fmt.tprintf("%d", port))
    if extra, ok := a["args"].(json.Array); ok { for e in extra { if v, isv := e.(json.String); isv { append(&cmd, v) } } }
    // the game's output must never reach our stdout (the stdio transport): log file
    null_r, _ := os.open("/dev/null", {.Read})
    log_path := fmt.tprintf("/tmp/voidmcp-play-%s.log", example)
    log_w, _ := os.open(log_path, {.Write, .Create, .Trunc}, os.Permissions_Default_File)
    p, err := os.process_start({working_dir = s.root, command = cmd[:], stdin = null_r, stdout = log_w, stderr = log_w})
    if null_r != nil { os.close(null_r) }
    if log_w != nil { os.close(log_w) }
    if err != nil { return fail("cannot start %v (%v)", cmd[:], err) }
    s.game = p
    s.game_on = true
    if !link_open(s, port, 120) { game_stop(s); return fail("%s did not open the live link on %d within 60 s", example, port) }
    return okr("playing %s (log %s), document attached to its live link on 127.0.0.1:%d\n%s", example, log_path, port, summary_text(s, 0))
}

@(private="file")
tool_screenshot :: proc(s: ^Server, a: json.Object) -> Tool_Result {
    if !s.linked { return fail("no game attached (play or link_attach first)") }
    path := "/tmp/voidmcp-shot.png"
    if v, ok := a["path"].(json.String); ok && len(v) > 0 { path = v }
    resp, p := doc_request(s, fmt.tprintf(`{{"op":"screenshot","path":%s}}`, jstr(path)))
    if len(p) > 0 { return fail("screenshot: %s", p) }
    full := strings.has_prefix(path, "/") ? path : fmt.tprintf("%s/%s", s.root, path)
    data, rerr := os.read_entire_file_from_path(full, context.temp_allocator)
    if rerr != nil { return fail("screenshot written but unreadable: %s", full) }
    im, perr := png_load(full, context.temp_allocator)
    st: Lum_Stats
    if len(perr) == 0 { st = lum_stats(im) }
    r := okr("%s\nluma mean %.1f stddev %.1f dark %.3f bright %.3f blank %v", json_text(resp["result"]), st.mean, st.stddev, st.dark_frac, st.bright_frac, st.blank)
    r.image = base64.encode(data, allocator = context.temp_allocator)
    return r
}

@(private="file")
tool_bench :: proc(s: ^Server, a: json.Object) -> Tool_Result {
    kind := "ride"
    if v, ok := a["kind"].(json.String); ok { kind = v }
    q := "high"
    if v, ok := a["quality"].(json.String); ok { q = v }
    frames := kind == "ride" ? 600 : 1200
    if v, ok := jnum(a["frames"]); ok { frames = clamp(int(v), 30, 5000) }
    size := "1920x1080"
    if v, ok := a["size"].(json.String); ok && len(v) > 0 { size = v }
    if kind != "ride" && kind != "foot" { return fail("kind is ride or foot") }
    if q != "low" && q != "medium" && q != "high" && q != "epic" { return fail("quality is low, medium, high or epic") }
    for c in size { if !(c == 'x' || (c >= '0' && c <= '9')) { return fail("size is WxH") } }
    cmd := make([dynamic]string, context.temp_allocator)
    append(&cmd, ..s.launcher)
    append(&cmd, "./templar_valley", "--size", size, kind == "ride" ? "--bench" : "--bench-onfoot", fmt.tprintf("%d", frames), "--quality", q)
    if s.no_spawn { return okr("bench %v: skipped (no_spawn)", cmd[:]) }
    code, out := run_cmd(s, cmd[:], 300)
    lines := make([dynamic]string, context.temp_allocator)
    for l in strings.split_lines(out, context.temp_allocator) { if strings.has_prefix(l, "BENCH") || strings.has_prefix(l, "PROFILE") { append(&lines, l) } }
    if len(lines) == 0 { return fail("bench produced no BENCH line (exit %d)\n%s", code, tail_lines(out, 15)) }
    return okr("%s", strings.join(lines[:], "\n", context.temp_allocator))
}

@(private="file")
tool_replay_check :: proc(s: ^Server) -> Tool_Result {
    names := "voidengine_test.test_playtest_clip_replays_bit_for_bit,voidengine_test.test_playtest_kcc_clip_replays,voidengine_test.test_sim_replay_roundtrip_and_divergence,voidengine_test.test_onfoot_route_is_deterministic"
    if s.no_spawn { return okr("replay_check: skipped (no_spawn)") }
    code, out := run_cmd(s, {"nice", "-n", "19", "odin", "test", "tests/", "-out:/tmp/voidmcp-replay", fmt.tprintf("-define:ODIN_TEST_NAMES=%s", names)}, 900)
    b := strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&b, "recorder / replay tests: %s\n%s", code == 0 ? "PASS" : "FAIL", test_digest(out))
    pass := code == 0
    c1, o1 := run_cmd(s, {"./templar_valley", "--fixture", "all"}, 600)
    c2, o2 := run_cmd(s, {"./templar_valley", "--fixture", "all"}, 600)
    d1, n1 := sim_lines(o1)
    d2, _ := sim_lines(o2)
    same := d1 == d2
    routes := strings.count(o1, ": PASS")
    fmt.sbprintf(&b, "fixture run twice: exit %d/%d, %d routes PASS, simulation output identical: %v (%d lines compared, wall-clock timing lines excluded)\n", c1, c2, routes, same, n1)
    pass = pass && c1 == 0 && c2 == 0 && same
    fmt.sbprintf(&b, "replay_check: %s", pass ? "PASS" : "FAIL")
    return {text = strings.to_string(b), is_error = !pass}
}

// The fixture output without wall-clock lines (sim cost, setup and build timings).
sim_lines :: proc(out: string) -> (string, int) {
    b := strings.builder_make(context.temp_allocator)
    n := 0
    for l in strings.split_lines(out, context.temp_allocator) {
        if strings.contains(l, " wall ") || strings.contains(l, "setup (") || strings.contains(l, "occluders in") || strings.contains(l, " ms)") { continue }
        strings.write_string(&b, l)
        strings.write_byte(&b, '\n')
        n += 1
    }
    return strings.to_string(b), n
}

@(private="file")
tool_gate_check :: proc(s: ^Server, a: json.Object) -> Tool_Result {
    if s.no_spawn { return okr("gate_check: skipped (no_spawn)") }
    b := strings.builder_make(context.temp_allocator)
    pass := true
    gate :: proc(s: ^Server, b: ^strings.Builder, name: string, cmd: []string, pass: ^bool) -> string {
        code, out := run_cmd(s, cmd, 1800)
        fmt.sbprintf(b, "%-10s %s\n", name, code == 0 ? "PASS" : "FAIL")
        if code != 0 { pass^ = false; fmt.sbprintf(b, "%s\n", tail_lines(out, 15)) }
        return out
    }
    gate(s, &b, "check", {"nice", "-n", "19", "make", "check"}, &pass)
    skip, _ := a["skip_tests"].(json.Boolean)
    if !skip {
        out := gate(s, &b, "test", {"nice", "-n", "19", "make", "test"}, &pass)
        fmt.sbprintf(&b, "           %s\n", strings.trim_space(test_digest(out)))
    }
    gate(s, &b, "build", {"nice", "-n", "19", "make", "templar_valley"}, &pass)
    code, out := run_cmd(s, {"./templar_valley", "--fixture", "all"}, 900)
    routes := strings.count(out, ": PASS")
    ok := code == 0 && routes == 8
    fmt.sbprintf(&b, "%-10s %s (%d/8 routes)\n", "fixtures", ok ? "PASS" : "FAIL", routes)
    pass = pass && ok
    fmt.sbprintf(&b, "gate_check: %s", pass ? "PASS" : "FAIL")
    return {text = strings.to_string(b), is_error = !pass}
}

@(private="file")
tool_image_check :: proc(s: ^Server, a: json.Object) -> Tool_Result {
    resolve :: proc(s: ^Server, p: string) -> string { return strings.has_prefix(p, "/") ? p : fmt.tprintf("%s/%s", s.root, p) }
    if seq, ok := a["sequence"].(json.Array); ok && len(seq) > 0 {
        kind := Fade_Kind.In
        if v, _ := a["fade"].(json.String); v == "out" { kind = .Out }
        means := make([dynamic]f64, context.temp_allocator)
        for e in seq {
            p, _ := e.(json.String)
            im, err := png_load(resolve(s, p), context.temp_allocator)
            if len(err) > 0 { return fail("%s", err) }
            append(&means, lum_stats(im).mean)
        }
        good, why := fade_check(means[:], kind)
        return {text = fmt.tprintf("fade %v over %d frames, luma %v: %s %s", kind, len(means), means[:], good ? "PASS" : "FAIL", why), is_error = !good}
    }
    path, _ := a["path"].(json.String)
    if len(path) == 0 { return fail("need path (or sequence)") }
    im, err := png_load(resolve(s, path), context.temp_allocator)
    if len(err) > 0 { return fail("%s", err) }
    st := lum_stats(im)
    b := strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&b, "%s %dx%d: luma mean %.2f stddev %.2f min %.0f max %.0f dark %.3f bright %.3f blank %v\n", path, im.w, im.h, st.mean, st.stddev, st.min, st.max, st.dark_frac, st.bright_frac, st.blank)
    pass := !st.blank
    if ref, ok := a["reference"].(json.String); ok && len(ref) > 0 {
        rim, rerr := png_load(resolve(s, ref), context.temp_allocator)
        if len(rerr) > 0 { return fail("%s", rerr) }
        d := image_diff(im, rim)
        lim := 0.01
        if v, isv := jnum(a["max_changed"]); isv { lim = v }
        same := d.same_size && d.changed_frac <= lim
        fmt.sbprintf(&b, "vs %s: same size %v, mean abs diff %.3f, changed %.4f (limit %.4f), max delta %d: %s\n", ref, d.same_size, d.mean_abs, d.changed_frac, lim, d.max_delta, same ? "MATCH" : "DIFFERENT")
        pass = pass && same
    }
    fmt.sbprintf(&b, "image_check: %s", pass ? "PASS" : "FAIL")
    return {text = strings.to_string(b), is_error = !pass}
}
