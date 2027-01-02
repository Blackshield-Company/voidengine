package voidengine_test

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import engine "../src/core"

// The undo history on disk (src/core/editor_history.odin): it comes back with
// its document, step for step, and never with another one.

@(private="file")
SCENE :: "scenes/main.vscene.json"

@(private="file")
hs_open :: proc(t: ^testing.T, p: ^engine.Ed_Proto, dir: string) {
    testing.expect(t, engine.ed_proto_init(p, dir))
    p.persist_history = true
}

// One request; returns the response line and the text of its `history` event ("" if none).
@(private="file")
hs_send :: proc(t: ^testing.T, p: ^engine.Ed_Proto, line: string, ok := true) -> (resp, event: string) {
    lines := engine.ed_proto_handle(p, line)
    resp = lines[len(lines) - 1]
    testing.expectf(t, strings.contains(resp, `"ok":true`) == ok, "%s -> %s", line, resp)
    for l in lines[:len(lines) - 1] { if strings.has_prefix(l, `{"event":"history"`) { event = l } }
    return
}

@(private="file")
hs_save :: proc(t: ^testing.T, p: ^engine.Ed_Proto) -> string { _, ev := hs_send(t, p, `{"id":1,"op":"save","path":"scenes/main.vscene.json"}`); return ev }
@(private="file")
hs_load :: proc(t: ^testing.T, p: ^engine.Ed_Proto) -> string { _, ev := hs_send(t, p, `{"id":1,"op":"load","path":"scenes/main.vscene.json"}`); return ev }

// Nodes and assets of the document as text.
@(private="file")
hs_doc :: proc(t: ^testing.T, p: ^engine.Ed_Proto) -> string {
    line, _ := hs_send(t, p, `{"id":1,"op":"snapshot"}`)
    return line[strings.index(line, `"nodes":`):strings.index(line, `,"selection":`)]
}

@(private="file")
hs_dir :: proc(t: ^testing.T) -> string {
    dir, err := os.make_directory_temp("", "edhist-*", context.allocator)
    testing.expect(t, err == nil)
    return dir
}

@(private="file")
hs_done :: proc(dir: string) { os.remove_all(dir); delete(dir) }

@(private="file")
hs_file :: proc(dir: string) -> string { return fmt.tprintf("%s/%s", dir, engine.ed_history_path(SCENE)) }

@(private="file")
hs_read :: proc(path: string) -> []u8 {
    data, _ := os.read_entire_file_from_path(path, context.temp_allocator)
    return data
}

// Every kind of step, by every issuer, then two undone (the redo tail).
@(private="file")
hs_build :: proc(t: ^testing.T, p: ^engine.Ed_Proto) {
    for line in ([]string{
        `{"id":1,"op":"apply","label":"Build keep","cmd":{"op":"create_node","name":"Keep","pos":[1.1,0,-3.3]}}`,
        `{"id":2,"op":"apply","issuer":"script","cmd":{"op":"create_node","name":"Gate","parent":1}}`,
        `{"id":3,"op":"apply","issuer":"script","cmd":{"op":"create_node","name":"Torch \"x\"\n","parent":2}}`,
        `{"id":4,"op":"apply","issuer":"plugin","cmd":{"op":"set_prop","target":3,"key":"heat","vtype":"float","f":0.1}}`,
        `{"id":5,"op":"apply","cmd":{"op":"set_transform","target":1,"pos":[2,0,0],"merge_key":5}}`, // a drag
        `{"id":6,"op":"apply","cmd":{"op":"set_transform","target":1,"pos":[3,0,0],"merge_key":5}}`,
        `{"id":7,"op":"apply","cmd":{"op":"set_transform","target":1,"pos":[4.4,0,0],"merge_key":5}}`,
        `{"id":8,"op":"commit_merge"}`,
        `{"id":9,"op":"begin_group","issuer":"partner","label":"Dress gate"}`,
        `{"id":10,"op":"apply","issuer":"partner","cmd":{"op":"set_prop","target":2,"key":"open","vtype":"bool","b":true}}`,
        `{"id":11,"op":"apply","issuer":"partner","cmd":{"op":"set_prop","target":2,"key":"tint","vtype":"vec3","v":[0.1,0.2,0.3]}}`,
        `{"id":12,"op":"apply","issuer":"partner","cmd":{"op":"rename","target":2,"name":"East gate"}}`,
        `{"id":13,"op":"end_group"}`,
        `{"id":14,"op":"apply","cmd":{"op":"asset_add","name":"assets/keep.glb","key":"model"}}`,
        `{"id":15,"op":"apply","cmd":{"op":"asset_rename","target":1,"name":"assets/keep2.glb"}}`,
        `{"id":16,"op":"apply","cmd":{"op":"reparent","target":3,"parent":1}}`,
        `{"id":17,"op":"apply","cmd":{"op":"reparent","target":3,"parent":2}}`,
        `{"id":18,"op":"apply","cmd":{"op":"set_prop","target":2,"key":"open","vtype":""}}`,
        `{"id":19,"op":"apply","cmd":{"op":"delete_node","target":2}}`, // with Torch below it
        `{"id":20,"op":"apply","cmd":{"op":"asset_remove","target":1}}`,
        `{"id":21,"op":"apply","cmd":{"op":"create_node","name":"Well"}}`,
        `{"id":22,"op":"apply","issuer":"plugin","cmd":{"op":"set_prop","target":4,"key":"depth","vtype":"int","i":-9007199254740993}}`,
        `{"id":23,"op":"undo"}`,
        `{"id":24,"op":"undo"}`,
    }) { hs_send(t, p, line) }
}

// Walks both documents to the start, to the end and back to where they were,
// comparing document, labels and issuers at every step.
@(private="file")
hs_same_walk :: proc(t: ^testing.T, a, b: ^engine.Ed_Proto) {
    testing.expect_value(t, len(b.ed.history), len(a.ed.history))
    testing.expect_value(t, b.ed.cursor, a.ed.cursor)
    if len(b.ed.history) != len(a.ed.history) || b.ed.cursor != a.ed.cursor { return }
    at := a.ed.cursor
    step :: proc(t: ^testing.T, a, b: ^engine.Ed_Proto, op: string) {
        line := fmt.tprintf(`{{"id":1,"op":"%s"}}`, op)
        hs_send(t, a, line)
        hs_send(t, b, line)
        testing.expect_value(t, hs_doc(t, b), hs_doc(t, a))
        testing.expect_value(t, engine.ed_undo_label(&b.ed), engine.ed_undo_label(&a.ed))
        testing.expect_value(t, engine.ed_undo_issuer(&b.ed), engine.ed_undo_issuer(&a.ed))
        testing.expect_value(t, engine.ed_redo_issuer(&b.ed), engine.ed_redo_issuer(&a.ed))
    }
    testing.expect_value(t, hs_doc(t, b), hs_doc(t, a))
    for a.ed.cursor > 0 { step(t, a, b, "undo") }
    for a.ed.cursor < len(a.ed.history) { step(t, a, b, "redo") }
    for a.ed.cursor > at { step(t, a, b, "undo") }
}

@(test)
test_editor_history_survives_reopen :: proc(t: ^testing.T) {
    dir := hs_dir(t)
    defer hs_done(dir)
    p, q: engine.Ed_Proto
    hs_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    hs_build(t, &p)
    testing.expect_value(t, hs_save(t, &p), "")

    hs_open(t, &q, dir)
    defer engine.ed_proto_destroy(&q)
    resp, ev := hs_send(t, &q, `{"id":1,"op":"load","path":"scenes/main.vscene.json"}`)
    testing.expect_value(t, ev, fmt.tprintf(`{{"event":"history","steps":%d,"cursor":%d,"problem":""}}`, len(p.ed.history), p.ed.cursor))
    testing.expect(t, strings.contains(resp, `"dirty":false`))
    testing.expect(t, strings.contains(resp, `"can_undo":true,"can_redo":true`))
    testing.expect(t, strings.contains(resp, `"undo_issuer":"ui","redo_issuer":"ui"`))
    testing.expect_value(t, len(q.issuers), len(q.ed.history))
    hs_same_walk(t, &p, &q)

    // the drag is one step back to the value before it
    for q.ed.history[q.ed.cursor - 1].cmds[0].kind != .Set_Transform { hs_send(t, &q, `{"id":1,"op":"undo"}`) }
    hs_send(t, &q, `{"id":1,"op":"undo"}`)
    testing.expect_value(t, engine.ed_node(&q.ed, 1).transform.pos, [3]f32{1.1, 0, -3.3})
    // the same merge key after a reopen does not continue the old drag
    for q.ed.history[q.ed.cursor - 1].cmds[0].kind != .Set_Transform { hs_send(t, &q, `{"id":1,"op":"redo"}`) }
    depth := q.ed.cursor
    hs_send(t, &q, `{"id":1,"op":"apply","cmd":{"op":"set_transform","target":1,"pos":[9,0,0],"merge_key":5}}`)
    testing.expect_value(t, len(q.ed.history), depth + 1) // and the redo tail is gone

    // nothing left behind but the history and the folder's own ignore file
    testing.expect_value(t, string(hs_read(fmt.tprintf("%s/.voidengine/.gitignore", dir))), "*\n")
    testing.expect(t, !os.exists(fmt.tprintf("%s.tmp", hs_file(dir))))
}

// A drag of several nodes is one step, also after a reopen.
@(test)
test_editor_history_selection_drag :: proc(t: ^testing.T) {
    dir := hs_dir(t)
    defer hs_done(dir)
    p, q: engine.Ed_Proto
    hs_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    hs_send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"A"}}`)
    hs_send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"B"}}`)
    depth := len(p.ed.history)
    before := hs_doc(t, &p)
    for x in 1 ..= 5 {
        hs_send(t, &p, fmt.tprintf(`{{"id":1,"op":"set_transforms","issuer":"script","label":"Drag two","merge_key":7,"cmds":[{{"op":"set_transform","target":1,"pos":[%d,0,0]}},{{"op":"set_transform","target":2,"rot_deg":[0,%d,0],"scale":[2,2,2]}}]}}`, x, x * 10))
    }
    testing.expect_value(t, len(p.ed.history), depth + 1)
    hs_save(t, &p)
    hs_open(t, &q, dir)
    defer engine.ed_proto_destroy(&q)
    hs_load(t, &q)
    hs_same_walk(t, &p, &q)
    testing.expect_value(t, engine.ed_undo_label(&q.ed), "Drag two")
    testing.expect_value(t, engine.ed_undo_issuer(&q.ed), "script")
    hs_send(t, &q, `{"id":1,"op":"undo"}`)
    testing.expect_value(t, hs_doc(t, &q), before)
}

// Random edits, undos and redos with a save, close and reopen every few steps:
// each reopened editor walks its whole history like the one that was closed.
@(test)
test_editor_history_random_sessions :: proc(t: ^testing.T) {
    for seed in 1 ..= 6 {
        dir := hs_dir(t)
        defer hs_done(dir)
        sessions: [2]engine.Ed_Proto // the editor open now, and the next one
        a := &sessions[0]
        hs_open(t, a, dir)
        rng := engine.rng_make(u64(seed))
        roll :: proc(r: ^engine.Rng, n: int) -> int { return int(engine.rng_next(r) % u64(n)) }
        num :: proc(r: ^engine.Rng) -> f64 { return (f64(engine.rng_next(r) >> 11) / f64(1 << 53) - 0.5) * 2000 }
        for i in 0 ..< 240 {
            id, other := roll(&rng, max(len(a.ed.nodes), 1)) + 1, roll(&rng, len(a.ed.nodes) + 1)
            cmd: string
            switch roll(&rng, 13) {
            case 0, 1, 2: cmd = fmt.tprintf(`"apply","cmd":{{"op":"create_node","name":"n%d","parent":%d,"pos":[%v,%v,%v]}}`, i, other, num(&rng), num(&rng), num(&rng))
            case 3: cmd = fmt.tprintf(`"apply","cmd":{{"op":"delete_node","target":%d}}`, id)
            case 4: cmd = fmt.tprintf(`"apply","cmd":{{"op":"reparent","target":%d,"parent":%d}}`, id, other)
            case 5: cmd = fmt.tprintf(`"apply","issuer":"script","cmd":{{"op":"rename","target":%d,"name":"r%d"}}`, id, i)
            case 6: cmd = fmt.tprintf(`"apply","cmd":{{"op":"set_transform","target":%d,"pos":[%v,0,1e-7],"merge_key":%d}}`, id, num(&rng), 1 + roll(&rng, 2))
            case 7: cmd = fmt.tprintf(`"apply","cmd":{{"op":"set_prop","target":%d,"key":"k%d","vtype":"float","f":%v}}`, id, roll(&rng, 3), num(&rng))
            case 8: cmd = fmt.tprintf(`"apply","cmd":{{"op":"set_prop","target":%d,"key":"k%d","vtype":"%s","s":"v%d"}}`, id, roll(&rng, 3), roll(&rng, 2) == 0 ? "" : "string", i)
            case 9: cmd = fmt.tprintf(`"apply","cmd":{{"op":"%s","target":%d,"name":"a%d","key":"model"}}`, roll(&rng, 2) == 0 ? "asset_remove" : "asset_rename", 1 + roll(&rng, 4), i)
            case 10: cmd = fmt.tprintf(`"apply","cmd":{{"op":"asset_add","name":"a%d","key":"model"}}`, i)
            case 11: cmd = `"undo"`
            case 12: cmd = roll(&rng, 3) == 0 ? `"redo"` : `"undo"`
            }
            engine.ed_proto_handle(a, fmt.tprintf(`{{"id":1,"op":%s}}`, cmd)) // some are refused
            if i % 17 == 16 {
                hs_save(t, a)
                b := a == &sessions[0] ? &sessions[1] : &sessions[0]
                hs_open(t, b, dir)
                ev := hs_load(t, b)
                testing.expectf(t, strings.contains(ev, `"problem":""`), "seed %d step %d: %s", seed, i, ev)
                hs_same_walk(t, a, b)
                engine.ed_proto_destroy(a)
                a = b
            }
        }
        testing.expectf(t, len(a.ed.history) >= 40, "seed %d: %d steps, cursor %d", seed, len(a.ed.history), a.ed.cursor)
        engine.ed_proto_destroy(a)
        free_all(context.temp_allocator)
        if testing.failed(t) { return }
    }
}

@(test)
test_editor_history_drops_for_a_changed_scene :: proc(t: ^testing.T) {
    dir := hs_dir(t)
    defer hs_done(dir)
    p: engine.Ed_Proto
    hs_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    hs_build(t, &p)
    hs_save(t, &p)
    steps := len(p.ed.history)
    scene := fmt.tprintf("%s/%s", dir, SCENE)
    text := string(hs_read(scene))

    changed, _ := strings.replace_all(text, `"Keep"`, `"Tower"`, context.temp_allocator)
    testing.expect(t, os.write_entire_file(scene, changed) == nil)
    ev := hs_load(t, &p)
    testing.expect_value(t, ev, `{"event":"history","steps":0,"cursor":0,"problem":"the scene was changed outside the editor"}`)
    testing.expect_value(t, engine.ed_node(&p.ed, 1).name, "Tower")
    hs_send(t, &p, `{"id":1,"op":"undo"}`, ok = false)

    // the old scene again (git checkout and back): its history still fits
    testing.expect(t, os.write_entire_file(scene, text) == nil)
    hs_load(t, &p)
    testing.expect_value(t, len(p.ed.history), steps)
    // a save without any step leaves no stale file
    testing.expect(t, os.write_entire_file(scene, changed) == nil)
    hs_load(t, &p)
    hs_save(t, &p)
    testing.expect(t, !os.exists(hs_file(dir)))
}

@(test)
test_editor_history_off_or_empty_changes_nothing :: proc(t: ^testing.T) {
    dir := hs_dir(t)
    defer hs_done(dir)
    p, q: engine.Ed_Proto
    engine.ed_proto_init(&p, dir) // not an editor: a running game's link, a script
    defer engine.ed_proto_destroy(&p)
    hs_build(t, &p)
    testing.expect_value(t, hs_save(t, &p), "")
    testing.expect(t, !os.exists(fmt.tprintf("%s/.voidengine", dir)))
    // a project from before: opens silently, no history, no folder until there are steps
    hs_open(t, &q, dir)
    defer engine.ed_proto_destroy(&q)
    testing.expect_value(t, hs_load(t, &q), "")
    testing.expect_value(t, len(q.ed.history), 0)
    testing.expect_value(t, hs_save(t, &q), "")
    testing.expect(t, !os.exists(fmt.tprintf("%s/.voidengine", dir)))
}

// Loads `blob` as the history of the saved scene: either it is refused and the
// document is the file's, or it is taken and every step can be walked safely.
@(private="file")
hs_try_blob :: proc(t: ^testing.T, dir: string, blob: []u8, doc: string) -> (taken: bool, event: string) {
    testing.expect(t, os.write_entire_file(hs_file(dir), blob) == nil)
    p: engine.Ed_Proto
    hs_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    event = hs_load(t, &p)
    testing.expect_value(t, hs_doc(t, &p), doc)
    taken = len(p.ed.history) > 0
    if !taken {
        testing.expect(t, !strings.contains(event, `"problem":""`))
        return
    }
    at := p.ed.cursor
    for engine.ed_can_undo(&p.ed) { testing.expect(t, engine.ed_undo(&p.ed)) }
    for engine.ed_can_redo(&p.ed) { testing.expect(t, engine.ed_redo(&p.ed)) }
    for p.ed.cursor > at { testing.expect(t, engine.ed_undo(&p.ed)) }
    testing.expect_value(t, hs_doc(t, &p), doc)
    return
}

@(test)
test_editor_history_damaged_files :: proc(t: ^testing.T) {
    dir := hs_dir(t)
    defer hs_done(dir)
    p: engine.Ed_Proto
    hs_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    hs_build(t, &p)
    hs_save(t, &p)
    doc := strings.clone(hs_doc(t, &p))
    defer delete(doc)
    good := slice.clone(hs_read(hs_file(dir)))
    defer delete(good)
    taken, _ := hs_try_blob(t, dir, good, doc)
    testing.expect(t, taken)

    // cut short at every length, and one bit wrong at every byte: never taken
    for n in 0 ..< len(good) {
        cut, _ := hs_try_blob(t, dir, good[:n], doc)
        testing.expectf(t, !cut, "a file cut to %d bytes was taken", n)
        bad := slice.clone(good, context.temp_allocator)
        bad[n] ~= 1 << uint(n % 8)
        flipped, _ := hs_try_blob(t, dir, bad, doc)
        testing.expectf(t, !flipped, "a flipped bit at %d was taken", n)
        free_all(context.temp_allocator)
        if testing.failed(t) { return }
    }
    testing.expect(t, !testing.failed(t))
    // a version from the future is named, not guessed at
    payload, _, _ := engine.ser_container_open(good, engine.ED_HISTORY_MAGIC)
    _, ev := hs_try_blob(t, dir, engine.ser_container_pack(engine.ED_HISTORY_MAGIC, engine.ED_HISTORY_VERSION + 1, payload, context.temp_allocator), doc)
    testing.expect(t, strings.contains(ev, "version 3"))
}

// A made-up file with a correct checksum: every byte replaced by several values.
// Whatever is accepted must be safe to undo and redo and leave the document alone.
@(test)
test_editor_history_hostile_files :: proc(t: ^testing.T) {
    dir := hs_dir(t)
    defer hs_done(dir)
    p: engine.Ed_Proto
    hs_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    hs_build(t, &p)
    hs_save(t, &p)
    doc := strings.clone(hs_doc(t, &p))
    defer delete(doc)
    good := slice.clone(hs_read(hs_file(dir)))
    defer delete(good)
    payload, _, _ := engine.ser_container_open(good, engine.ED_HISTORY_MAGIC)
    refused := 0
    for n in 0 ..< len(payload) {
        for v in ([?]u8{0, 1, 2, 3, 5, 7, 0x7f, 0x80, 0xff}) {
            bad := slice.clone(payload, context.temp_allocator)
            if bad[n] == v { continue }
            bad[n] = v
            taken, _ := hs_try_blob(t, dir, engine.ser_container_pack(engine.ED_HISTORY_MAGIC, engine.ED_HISTORY_VERSION, bad, context.temp_allocator), doc)
            if !taken { refused += 1 }
        }
        free_all(context.temp_allocator)
        if testing.failed(t) { return }
    }
    testing.expect(t, refused > len(payload)) // most of them
}

@(test)
test_editor_history_limits :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    for i in 0 ..< 50 { engine.ed_create_node(&e, 0, fmt.tprintf("node %d", i)) }
    for _ in 0 ..< 10 { engine.ed_undo(&e) }
    none :: proc(user: rawptr, path: string) -> (string, bool) { return "", false }
    size_of_all, all := engine.ed_history_encode(&e, "doc", none, nil, allocator = context.temp_allocator)
    testing.expect_value(t, all, 50)
    // steps: the nearest ones, undo and redo in turn
    _, n := engine.ed_history_encode(&e, "doc", none, nil, {1 << 20, 6, 1000}, context.temp_allocator)
    testing.expect_value(t, n, 6)
    // bytes: never more than asked for, and never empty while one step fits
    for limit in ([?]int{200, 500, 1000, len(size_of_all) - 1}) {
        blob, kept := engine.ed_history_encode(&e, "doc", none, nil, {limit, 1000, 1000}, context.temp_allocator)
        testing.expectf(t, len(blob) <= limit && kept > 0 && kept < 50, "limit %d: %d bytes, %d steps", limit, len(blob), kept)
    }
    // commands: a step too large for the file is not kept, nor what lies behind it
    engine.ed_begin_group(&e, "Scatter")
    for _ in 0 ..< 30 { engine.ed_create_node(&e, 0, "prop") }
    engine.ed_end_group(&e)
    engine.ed_create_node(&e, 0, "last")
    _, n = engine.ed_history_encode(&e, "doc", none, nil, {1 << 20, 1000, 20}, context.temp_allocator)
    testing.expect_value(t, n, 1)

    // a trimmed history still opens; an oversized file is not even read
    dir := hs_dir(t)
    defer hs_done(dir)
    p: engine.Ed_Proto
    hs_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    hs_send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"a"}}`)
    for i in 0 ..< engine.ED_HISTORY_MAX_STEPS + 20 {
        hs_send(t, &p, fmt.tprintf(`{{"id":1,"op":"apply","cmd":{{"op":"rename","target":1,"name":"a%d"}}}}`, i))
    }
    hs_save(t, &p)
    ev := hs_load(t, &p)
    testing.expect(t, strings.contains(ev, `"steps":1000,"cursor":1000,"problem":""`))
    for engine.ed_can_undo(&p.ed) { engine.ed_undo(&p.ed) }
    testing.expect_value(t, engine.ed_node(&p.ed, 1).name, "a19")
    big := make([]u8, engine.ED_HISTORY_MAX_BYTES + 1)
    defer delete(big)
    testing.expect(t, os.write_entire_file(hs_file(dir), big) == nil)
    testing.expect(t, strings.contains(hs_load(t, &p), "too large"))
}

@(test)
test_editor_history_prefabs :: proc(t: ^testing.T) {
    dir := hs_dir(t)
    defer hs_done(dir)
    p, q: engine.Ed_Proto
    hs_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    hs_send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"Lamp"}}`)
    hs_send(t, &p, `{"id":2,"op":"apply","cmd":{"op":"create_node","name":"Flame","parent":1}}`)
    hs_send(t, &p, `{"id":3,"op":"prefab_create","ids":[1],"path":"prefabs/lamp.vprefab.json"}`)
    hs_send(t, &p, `{"id":4,"op":"prefab_place","path":"prefabs/lamp.vprefab.json","pos":[5,0,0]}`)
    hs_send(t, &p, `{"id":5,"op":"apply","cmd":{"op":"set_prop","target":4,"key":"Flame/hot","vtype":"bool","b":true}}`)
    hs_send(t, &p, `{"id":6,"op":"prefab_apply","ids":[4]}`)
    hs_save(t, &p)

    hs_open(t, &q, dir)
    defer engine.ed_proto_destroy(&q)
    ev := hs_load(t, &q)
    testing.expectf(t, strings.contains(ev, `"problem":""`), "%s", ev)
    hs_same_walk(t, &p, &q)
    testing.expect_value(t, q.ed.prefabs["prefabs/lamp.vprefab.json"], p.ed.prefabs["prefabs/lamp.vprefab.json"])
    // saved after undoing the prefab edits, then reopened: redo is still there
    for _ in 0 ..< 3 { hs_send(t, &p, `{"id":1,"op":"undo"}`) }
    hs_save(t, &p)
    ev = hs_load(t, &q)
    testing.expectf(t, strings.contains(ev, `"problem":""`), "%s", ev)
    hs_same_walk(t, &p, &q)

    // the prefab was edited elsewhere: an undo would write the old one over it
    file := fmt.tprintf("%s/prefabs/lamp.vprefab.json", dir)
    text, _ := strings.replace_all(string(hs_read(file)), "Flame", "Spark", context.temp_allocator)
    testing.expect(t, os.write_entire_file(file, text) == nil)
    ev = hs_load(t, &q)
    testing.expect(t, strings.contains(ev, `"steps":0`) && strings.contains(ev, "prefabs/lamp.vprefab.json was changed outside the editor"))
    hs_save(t, &q)
    testing.expect_value(t, string(hs_read(file)), text)
}

@(test)
test_editor_history_save_edge_cases :: proc(t: ^testing.T) {
    dir := hs_dir(t)
    defer hs_done(dir)
    p, q: engine.Ed_Proto
    hs_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    hs_open(t, &q, dir)
    defer engine.ed_proto_destroy(&q)
    // saved inside an open group: empty, then with one command
    hs_send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"a"}}`)
    hs_send(t, &p, `{"id":2,"op":"begin_group","label":"Two"}`)
    hs_save(t, &p)
    testing.expect(t, strings.contains(hs_load(t, &q), `"steps":1,"cursor":1,"problem":""`))
    hs_send(t, &p, `{"id":3,"op":"apply","cmd":{"op":"create_node","name":"b"}}`)
    hs_save(t, &p)
    testing.expect(t, strings.contains(hs_load(t, &q), `"steps":2,"cursor":2,"problem":""`))
    testing.expect(t, engine.ed_can_undo(&q.ed)) // closed on the other side
    hs_send(t, &p, `{"id":4,"op":"end_group"}`)
    // a number JSON cannot hold is saved as 0: that step and older ones stay behind, later ones are kept
    hs_send(t, &p, `{"id":5,"op":"apply","cmd":{"op":"set_transform","target":2,"pos":[1e300,0,0]}}`)
    hs_send(t, &p, `{"id":6,"op":"apply","cmd":{"op":"rename","target":1,"name":"c"}}`)
    hs_save(t, &p)
    testing.expect(t, strings.contains(hs_load(t, &q), `"steps":1,"cursor":1,"problem":""`))
    // the history cannot be written: the scene is saved all the same, and it is said
    testing.expect(t, os.remove_all(fmt.tprintf("%s/.voidengine", dir)) == nil)
    testing.expect(t, os.write_entire_file(fmt.tprintf("%s/.voidengine", dir), "in the way") == nil)
    ev := hs_save(t, &p)
    testing.expect(t, strings.contains(ev, "cannot keep the undo history"))
    testing.expect_value(t, hs_load(t, &q), "")
    testing.expect_value(t, engine.ed_node(&q.ed, 1).name, "c")
}

// The command layer alone records who made a step.
@(test)
test_editor_issuer_in_history :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    n, _ := engine.ed_create_node(&e, 0, "a") // nobody said
    e.issuer = "script"
    engine.ed_rename(&e, n, "b")
    e.issuer = "partner"
    engine.ed_begin_group(&e, "Both")
    engine.ed_rename(&e, n, "c")
    e.issuer = "ui" // the group stays its opener's
    engine.ed_rename(&e, n, "d")
    engine.ed_end_group(&e)
    engine.ed_undo(&e)
    testing.expect_value(t, engine.ed_undo_issuer(&e), "script")
    testing.expect_value(t, engine.ed_redo_issuer(&e), "partner")
    engine.ed_undo(&e)
    testing.expect_value(t, engine.ed_undo_issuer(&e), "")
}

// Ids are never used twice. A create (or asset add) that names the id of a
// deleted one is refused: it would write over what undo brings back, here and
// in the saved history.
@(test)
test_editor_history_id_of_a_deleted_node :: proc(t: ^testing.T) {
    dir := hs_dir(t)
    defer hs_done(dir)
    p, q: engine.Ed_Proto
    hs_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    for line in ([]string{
        `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"Root"}}`,
        `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"Keep","parent":1,"pos":[1,2,3]}}`,
        `{"id":1,"op":"apply","cmd":{"op":"set_prop","target":2,"key":"heat","vtype":"int","i":7}}`,
        `{"id":1,"op":"apply","cmd":{"op":"asset_add","name":"a.glb","key":"model"}}`,
    }) { hs_send(t, &p, line) }
    before := hs_doc(t, &p)
    hs_send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"asset_remove","target":1}}`)
    hs_send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"delete_node","target":2}}`)
    after := hs_doc(t, &p)

    refused :: proc(t: ^testing.T, p: ^engine.Ed_Proto) {
        doc, steps, cursor := hs_doc(t, p), len(p.ed.history), p.ed.cursor
        hs_send(t, p, `{"id":1,"op":"apply","cmd":{"op":"create_node","target":2,"name":"Thief"}}`, false)
        hs_send(t, p, `{"id":1,"op":"apply","cmd":{"op":"asset_add","target":1,"name":"thief.glb","key":"sound"}}`, false)
        hs_send(t, p, `{"id":1,"op":"proposal_stage","cmds":[{"op":"create_node","target":2,"name":"Thief"}]}`, false)
        testing.expect_value(t, hs_doc(t, p), doc)
        testing.expect(t, len(p.ed.history) == steps && p.ed.cursor == cursor)
    }
    walk :: proc(t: ^testing.T, p: ^engine.Ed_Proto, before, after: string) {
        refused(t, p)
        for _ in 0 ..< 2 { hs_send(t, p, `{"id":1,"op":"undo"}`) }
        testing.expect_value(t, hs_doc(t, p), before)
        for _ in 0 ..< 2 { hs_send(t, p, `{"id":1,"op":"redo"}`) }
        testing.expect_value(t, hs_doc(t, p), after)
    }
    walk(t, &p, before, after)
    hs_save(t, &p)
    hs_open(t, &q, dir)
    defer engine.ed_proto_destroy(&q)
    hs_load(t, &q)
    testing.expect_value(t, len(q.ed.history), len(p.ed.history))
    walk(t, &q, before, after)
    hs_same_walk(t, &p, &q)

    // nor the id of a node whose creation was undone: redo still has it
    hs_send(t, &q, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"Well"}}`)
    hs_send(t, &q, `{"id":1,"op":"undo"}`)
    hs_send(t, &q, `{"id":1,"op":"apply","cmd":{"op":"create_node","target":3,"name":"Thief"}}`, false)
    hs_send(t, &q, `{"id":1,"op":"redo"}`)
    testing.expect_value(t, engine.ed_node(&q.ed, 3).name, "Well")
    // the next free id may still be named, as a replayed log does
    hs_send(t, &q, `{"id":1,"op":"apply","cmd":{"op":"create_node","target":4,"name":"Next"}}`)
    testing.expect_value(t, engine.ed_node(&q.ed, 4).name, "Next")
}

// A file in which a deleted id is created again (no editor writes one) is not
// taken: its undo would bring back the wrong node.
@(test)
test_editor_history_refuses_a_reused_id :: proc(t: ^testing.T) {
    dir := hs_dir(t)
    defer hs_done(dir)
    p, q: engine.Ed_Proto
    hs_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    hs_send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"A"}}`)
    hs_send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"delete_node","target":1}}`)
    hs_send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"A"}}`)
    p.ed.history[2].cmds[0].target = 1 // as if the second one had taken id 1
    p.ed.nodes[0].alive = true
    pop(&p.ed.nodes)
    hs_save(t, &p)
    hs_open(t, &q, dir)
    defer engine.ed_proto_destroy(&q)
    ev := hs_load(t, &q)
    testing.expectf(t, strings.contains(ev, `"steps":0`), "%s", ev)
    testing.expect_value(t, hs_doc(t, &q), hs_doc(t, &p))
}

// Import settings in a history file with a correct checksum: a value that is
// not the scene's, before or after the step, refuses the whole history.
@(test)
test_editor_history_settings_checked :: proc(t: ^testing.T) {
    dir := hs_dir(t)
    defer hs_done(dir)
    p: engine.Ed_Proto
    hs_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    hs_send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"asset_add","name":"a.glb","key":"model"}}`)
    hs_send(t, &p, `{"id":2,"op":"apply","cmd":{"op":"asset_prop","target":1,"key":"tag","vtype":"string","s":"first_value"}}`)
    hs_send(t, &p, `{"id":3,"op":"apply","cmd":{"op":"asset_prop","target":1,"key":"tag","vtype":"string","s":"other_value"}}`)
    hs_send(t, &p, `{"id":4,"op":"undo"}`)
    hs_save(t, &p)
    doc := strings.clone(hs_doc(t, &p), context.temp_allocator)
    good := slice.clone(hs_read(hs_file(dir)), context.temp_allocator)
    taken, _ := hs_try_blob(t, dir, good, doc)
    testing.expect(t, taken)
    payload, _, _ := engine.ser_container_open(good, engine.ED_HISTORY_MAGIC)
    // the scene holds first_value: what the undo step set, and what the redo step starts from
    found := 0
    for at := 0; at < len(payload); {
        next := strings.index(string(payload[at:]), "first_value")
        if next < 0 { break }
        bad := slice.clone(payload, context.temp_allocator)
        bad[at + next] = 'F'
        taken, _ = hs_try_blob(t, dir, engine.ser_container_pack(engine.ED_HISTORY_MAGIC, engine.ED_HISTORY_VERSION, bad, context.temp_allocator), doc)
        testing.expectf(t, !taken, "a history with another value at %d was taken", at + next)
        found += 1
        at += next + len("first_value")
    }
    testing.expect_value(t, found, 2)
}
