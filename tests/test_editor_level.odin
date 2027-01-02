package voidengine_test

// The Level tab's engine side: batches with references to their own new nodes,
// blockout pieces and the oracle, terrain strokes, layouts from a typed request.

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:testing"
import engine "../src/core"

@(private="file")
send :: proc(t: ^testing.T, p: ^engine.Ed_Proto, line: string) -> (res: json.Object, code: string, message: string) {
    lines := engine.ed_proto_handle(p, line)
    v, err := json.parse_string(lines[len(lines) - 1], json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    testing.expectf(t, err == nil, "unparseable response %q", lines[len(lines) - 1])
    o, _ := v.(json.Object)
    if ok, _ := o["ok"].(json.Boolean); ok { res, _ = o["result"].(json.Object); return res, "", "" }
    e, _ := o["error"].(json.Object)
    code, _ = e["code"].(json.String)
    message, _ = e["message"].(json.String)
    return
}

@(private="file")
alive :: proc(e: ^engine.Ed_Editor) -> (n: int) { for x in e.nodes { if x.alive { n += 1 } }; return }

@(private="file")
DRAW_RAMP :: `{"id":1,"op":"apply_batch","label":"Draw ramp","cmds":[{"op":"create_node","name":"Ramp","pos":[4,1,0],"scale":[2,2,5]},{"op":"set_prop","target":-1,"key":"@blockout","vtype":"bool","b":true},{"op":"set_prop","target":-1,"key":"blockout.shape","vtype":"string","s":"ramp"}]}`

@(test)
test_level_batch_is_one_undo_step :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    testing.expect(t, engine.ed_proto_init(&p, "."))
    defer engine.ed_proto_destroy(&p)
    // a node made and deleted before: ids of the batch must not collide with it
    send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"Gone"}}`)
    send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"delete_node","target":1}}`)
    depth := len(p.ed.history)

    res, code, _ := send(t, &p, DRAW_RAMP)
    testing.expect_value(t, code, "")
    testing.expect_value(t, res["created"].(json.Array)[0].(json.Integer), 2)
    n := engine.ed_node(&p.ed, 2)
    testing.expect(t, engine.ed_is_blockout(n))
    testing.expect_value(t, n.props["blockout.shape"].(string), "ramp")
    testing.expect_value(t, len(p.ed.history), depth + 1)
    testing.expect_value(t, engine.ed_undo_label(&p.ed), "Draw ramp")
    testing.expect(t, engine.ed_undo(&p.ed))
    testing.expect_value(t, alive(&p.ed), 0)
    testing.expect(t, engine.ed_redo(&p.ed))
    testing.expect_value(t, engine.ed_node(&p.ed, 2).props["blockout.shape"].(string), "ramp")

    // children of a new node, by reference
    res, code, _ = send(t, &p, `{"id":1,"op":"apply_batch","cmds":[{"op":"create_node","name":"Folder"},{"op":"create_node","name":"In","parent":-1},{"op":"rename","target":-2,"name":"Inner"}]}`)
    testing.expect_value(t, code, "")
    testing.expect_value(t, engine.ed_node(&p.ed, 4).parent, engine.Ed_Id(3))
    testing.expect_value(t, engine.ed_node(&p.ed, 4).name, "Inner")
}

@(test)
test_level_batch_is_all_or_nothing :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    testing.expect(t, engine.ed_proto_init(&p, "."))
    defer engine.ed_proto_destroy(&p)
    send(t, &p, DRAW_RAMP)
    engine.ed_undo(&p.ed) // something to redo: a refused batch must keep it
    rev, depth := p.revision, len(p.ed.history)
    for bad in ([]string{
        `{"id":1,"op":"apply_batch","cmds":[{"op":"create_node","name":"A"},{"op":"delete_node","target":77}]}`,
        `{"id":1,"op":"apply_batch","cmds":[{"op":"create_node","name":"A"},{"op":"rename","target":-2,"name":"x"}]}`,
        `{"id":1,"op":"apply_batch","cmds":[{"op":"set_prop","target":-1,"key":"k","vtype":"int","i":1}]}`,
        `{"id":1,"op":"apply_batch","cmds":[{"op":"create_node","name":"A","parent":-9223372036854775808}]}`,
    }) {
        _, code, _ := send(t, &p, bad)
        testing.expectf(t, code == "refused", "%s: %q", bad, code)
    }
    _, code, _ := send(t, &p, `{"id":1,"op":"apply_batch","cmds":[]}`)
    testing.expect_value(t, code, "bad_request")
    testing.expect_value(t, p.revision, rev)
    testing.expect_value(t, len(p.ed.history), depth)
    testing.expect_value(t, alive(&p.ed), 0)
    testing.expect(t, engine.ed_can_redo(&p.ed), "a refused batch forgot the redo steps")
}

@(test)
test_level_oracle_blockout :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    cmds := make([dynamic]engine.Ed_Cmd, context.temp_allocator)
    engine.ed_blockout_cmds(&cmds, 1, 0, "Floor", "floor", {0, -0.25, 0}, {10, 0.5, 10})
    engine.ed_blockout_cmds(&cmds, 2, 0, "Wall", "wall", {0, 1.55, 0}, {10, 3.1, 0.3})
    ids, err := engine.ed_apply_batch(&e, cmds[:])
    testing.expect_value(t, err, "")
    lo, hi := engine.ed_node_local_box(&e, ids[0])
    testing.expect_value(t, lo, [3]f32{-0.5, -0.5, -0.5})
    testing.expect_value(t, hi, [3]f32{0.5, 0.5, 0.5})
    // the wall stands on the floor: touching is not overlapping
    r := engine.ed_oracle_check(&e, ids, {})
    testing.expectf(t, r.ok, "%s", r.summary)
    // a player start (no box of its own) on the floor is no collision, a second piece in the wall is
    engine.ed_create_node(&e, 0, "Player")
    testing.expect(t, engine.ed_oracle_check(&e, ids, {}).ok)
    clear(&cmds)
    engine.ed_blockout_cmds(&cmds, 1, 0, "Box", "box", {0, 1, 0}, {2, 2, 2})
    box, _ := engine.ed_apply_batch(&e, cmds[:])
    r = engine.ed_oracle_check(&e, box, {})
    testing.expect_value(t, len(r.overlaps), 1)
}

@(private="file")
terrain_doc :: proc(t: ^testing.T, p: ^engine.Ed_Proto, quads := 64, pos := [3]f32{}) -> engine.Ed_Id {
    testing.expect(t, engine.ed_proto_init(p, "."))
    id, _ := engine.ed_create_node(&p.ed, 0, "Terrain", {pos = pos, scale = {1, 1, 1}})
    testing.expect_value(t, engine.ed_component_add(&p.ed, id, "terrain"), "")
    engine.ed_set_prop(&p.ed, id, "terrain.quads", i64(quads))
    return id
}

@(private="file")
height :: proc(p: ^engine.Ed_Proto, id: engine.Ed_Id, x, z: f32) -> f32 {
    hf, problem := engine.ed_terrain_read(&engine.ed_node(&p.ed, id).props, engine.ed_node_world_affine(&p.ed, id).t, context.temp_allocator)
    if problem != "" { return math.nan_f32() }
    return engine.r3d_hf_height(&hf, x, z)
}

@(test)
test_level_terrain_raise_undo_save :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    id := terrain_doc(t, &p)
    defer engine.ed_proto_destroy(&p)
    depth := len(p.ed.history)
    raise := `{"id":1,"op":"terrain_stroke","target":1,"brush":"raise","radius":6,"strength":3,"points":[[-10,0],[10,0]]`

    // a preview answers the same tiles and changes nothing
    pre, code, msg := send(t, &p, fmt.tprint(raise, `,"preview":true}`, sep = ""))
    testing.expectf(t, code == "", "%s", msg)
    testing.expect_value(t, len(p.ed.history), depth)
    testing.expect_value(t, height(&p, id, 0, 0), 0)
    res, _, _ := send(t, &p, fmt.tprint(raise, "}", sep = ""))
    a, b := pre["tiles"].(json.Array), res["tiles"].(json.Array)
    testing.expect_value(t, len(a), 4) // the path crosses the node: a tile on each side in x and z
    testing.expect_value(t, len(b), len(a))
    for q, i in a { testing.expect_value(t, q.(json.Object)["value"].(json.String), b[i].(json.Object)["value"].(json.String)) }

    testing.expect_value(t, len(p.ed.history), depth + 1)
    testing.expect_value(t, engine.ed_undo_label(&p.ed), "Raise terrain")
    for x in ([]f32{-10, -3, 0, 10}) { testing.expectf(t, abs(height(&p, id, x, 0) - 3) < 1e-5, "x %v: %v", x, height(&p, id, x, 0)) }
    testing.expect_value(t, height(&p, id, 0, 7), 0)
    side := height(&p, id, 0, 3)
    testing.expectf(t, side > 1.4 && side < 1.6, "half way out: %v", side)

    // save and load, then a game reads the same ground
    dir := test_tmpdir(t, "leveltab")
    delete(p.root)
    p.root = strings.clone(dir)
    _, code, msg = send(t, &p, `{"id":1,"op":"save","path":"t.vscene.json"}`)
    testing.expectf(t, code == "", "%s", msg)
    game, err := engine.scene_doc_load(test_tmpfile(dir, "t.vscene.json"))
    testing.expect_value(t, err, "")
    defer engine.scene_doc_destroy(&game)
    hf, has := engine.scene_doc_terrain(engine.scene_doc_find(&game, "Terrain"), context.temp_allocator)
    testing.expect(t, has)
    testing.expect_value(t, engine.r3d_hf_height(&hf, 0, 3), side)
    terrain: engine.R3D_Terrain
    testing.expect(t, engine.r3d_terrain_init(&terrain, &hf, 16), "the renderer's terrain refused the heightfield")
    engine.r3d_terrain_destroy(&terrain)

    testing.expect(t, engine.ed_undo(&p.ed))
    testing.expect_value(t, height(&p, id, 0, 0), 0)
    testing.expect_value(t, len(engine.ed_node(&p.ed, id).props), 3) // no empty tiles left behind
    testing.expect(t, engine.ed_redo(&p.ed))
    testing.expect_value(t, height(&p, id, 0, 3), side)
}

@(test)
test_level_terrain_brushes :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    id := terrain_doc(t, &p, 64, {100, 5, -40}) // away from the origin, 5 m up
    defer engine.ed_proto_destroy(&p)
    stroke :: proc(t: ^testing.T, p: ^engine.Ed_Proto, brush: engine.Ed_Brush, r, s: f32, pts: ..[2]f32) -> int {
        tiles, err := engine.ed_terrain_stroke(&p.ed, 1, {brush = brush, points = pts, radius = r, strength = s})
        testing.expectf(t, err == "", "%s", err)
        return len(tiles)
    }
    stroke(t, &p, .Raise, 5, 4, {100, -40})
    testing.expect(t, abs(height(&p, id, 100, -40) - 9) < 1e-5)
    // back and forth in one stroke counts once
    stroke(t, &p, .Lower, 5, 4, {100, -40}, {104, -40}, {100, -40}, {104, -40})
    testing.expect(t, abs(height(&p, id, 100, -40) - 5) < 1e-5)

    // smooth: the peak comes down, the ground round it comes up, nothing overshoots
    stroke(t, &p, .Raise, 2, 6, {110, -40})
    peak := height(&p, id, 110, -40)
    foot := height(&p, id, 112, -40)
    stroke(t, &p, .Smooth, 8, 1, {110, -40})
    testing.expect(t, height(&p, id, 110, -40) < peak - 1)
    testing.expect(t, height(&p, id, 112, -40) > foot)
    testing.expect(t, height(&p, id, 110, -40) > 5)

    // flatten: towards the height where the stroke began
    stroke(t, &p, .Raise, 8, 3, {90, -30})
    start := height(&p, id, 90, -30)
    stroke(t, &p, .Flatten, 3, 1, {90, -30}, {97, -30})
    testing.expect(t, abs(height(&p, id, 95, -30) - start) < 1e-4)

    // off the terrain, or level ground smoothed: no undo step
    depth := len(p.ed.history)
    testing.expect_value(t, stroke(t, &p, .Raise, 3, 1, {900, 900}), 0)
    testing.expect_value(t, stroke(t, &p, .Smooth, 3, 1, {75, -65}), 0)
    testing.expect_value(t, len(p.ed.history), depth)

    // a bigger terrain keeps its hills where they are
    before := height(&p, id, 95, -30)
    engine.ed_set_prop(&p.ed, id, "terrain.quads", i64(128))
    testing.expect_value(t, height(&p, id, 95, -30), before)
}

@(test)
test_level_terrain_refuses :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    id := terrain_doc(t, &p)
    defer engine.ed_proto_destroy(&p)
    engine.ed_create_node(&p.ed, 0, "Plain")
    depth := len(p.ed.history)
    for bad in ([]string{
        `"target":9,"brush":"raise","radius":3,"strength":1,"points":[[0,0]]`,
        `"target":2,"brush":"raise","radius":3,"strength":1,"points":[[0,0]]`,
        `"target":1,"brush":"dig","radius":3,"strength":1,"points":[[0,0]]`,
        `"target":1,"brush":"raise","radius":0,"strength":1,"points":[[0,0]]`,
        `"target":1,"brush":"raise","radius":1e30,"strength":1,"points":[[0,0]]`,
        `"target":1,"brush":"raise","radius":3,"strength":-1,"points":[[0,0]]`,
        `"target":1,"brush":"smooth","radius":3,"strength":2,"points":[[0,0]]`,
        `"target":1,"brush":"raise","radius":3,"strength":1,"points":[]`,
        `"target":1,"brush":"raise","radius":3,"strength":1,"points":[[1e30,0]]`,
    }) {
        _, code, _ := send(t, &p, fmt.tprintf(`{{"id":1,"op":"terrain_stroke",%s}}`, bad))
        testing.expectf(t, code == "refused" || code == "bad_request", "accepted: %s", bad)
    }
    testing.expect_value(t, len(p.ed.history), depth)
    // a damaged tile reads as flat ground, and is not sculpted over
    engine.ed_set_prop(&p.ed, id, "terrain.h_0_0", "AAAA")
    hf, problem := engine.ed_terrain_read(&engine.ed_node(&p.ed, id).props, {}, context.temp_allocator)
    testing.expect(t, problem != "" && hf.heights[len(hf.heights) - 1] == 0)
    _, code, _ := send(t, &p, `{"id":1,"op":"terrain_stroke","target":1,"brush":"raise","radius":3,"strength":1,"points":[[0,0]]}`)
    testing.expect_value(t, code, "refused")
}

@(private="file")
count_of :: proc(l: engine.Ed_Layout, name: string) -> (n: int) {
    for q in l.pieces { if strings.has_prefix(q.name, name) { n += 1 } }
    return
}

@(private="file")
piece :: proc(l: engine.Ed_Layout, name: string) -> engine.Ed_Layout_Piece {
    for q in l.pieces { if q.name == name { return q } }
    return {}
}

@(test)
test_level_layout_reads_requests :: proc(t: ^testing.T) {
    l, err := engine.ed_layout_plan("Two rooms 10x12 joined by a corridor, with stairs up to a platform 3 m high and 4 crates")
    testing.expect_value(t, err, "")
    testing.expectf(t, len(l.notes) == 0, "%v", l.notes)
    testing.expect_value(t, count_of(l, "Floor"), 3) // room, corridor, room
    testing.expect_value(t, count_of(l, "Lintel"), 2) // the two ways into the corridor
    testing.expect_value(t, count_of(l, "Box"), 4)
    f1, f2 := piece(l, "Floor 1"), piece(l, "Floor 2")
    testing.expect_value(t, f1.size.z, 13) // 12 m inside and a wall each side
    testing.expect_value(t, f2.size.z, 4)  // the corridor lies between them
    // the stairs meet the platform and are as high
    s, q := piece(l, "Stairs 1"), piece(l, "Platform 1")
    testing.expect_value(t, q.size.y, 3)
    testing.expect_value(t, s.size.y, 3)
    testing.expect_value(t, s.pos.z - s.size.z / 2, q.pos.z + q.size.z / 2)
    testing.expect_value(t, s.pos.x, q.pos.x)

    // sizes before and after the noun, words for numbers, doors
    l, _ = engine.ed_layout_plan("a 20 by 30 room 5 m high with two doors")
    testing.expect_value(t, piece(l, "Floor 1").size, [3]f32{21, 0.5, 31})
    testing.expect_value(t, piece(l, "Wall 1").size.y, 5)
    testing.expect_value(t, count_of(l, "Lintel"), 2)
    l, _ = engine.ed_layout_plan("a 4 m wide corridor 12 m long")
    testing.expect_value(t, piece(l, "Floor 1").size, [3]f32{13, 0.5, 5})
    l, _ = engine.ed_layout_plan("a ramp")
    testing.expect_value(t, len(l.pieces), 1)
    testing.expect_value(t, l.pieces[0].shape, "ramp")

    // what it does not know it says, and builds the rest
    l, err = engine.ed_layout_plan("a room with a dragon and 2 pillars")
    testing.expect_value(t, err, "")
    testing.expect_value(t, count_of(l, "Pillar"), 2)
    testing.expect(t, len(l.notes) == 1 && strings.contains(l.notes[0], "dragon"))
    for nothing in ([]string{"", "   ", "make it scary", "???", "12 34 x", "zero rooms"}) {
        _, err = engine.ed_layout_plan(nothing)
        testing.expectf(t, err != "", "%q built something", nothing)
    }
    // too much for the space is said too
    l, _ = engine.ed_layout_plan("a small room with 60 crates")
    testing.expect(t, count_of(l, "Box") > 0 && count_of(l, "Box") < 60 && len(l.notes) == 1)
    _, err = engine.ed_layout_plan("999999999999999999999 rooms 1e9x-5, 500000 x 500000 floor")
    l, _ = engine.ed_layout_plan("64 corridors, 64 rooms, 64 arenas")
}

// Whatever the request, the pieces of one layout do not run into each other:
// the oracle passes and Apply is one step.
@(test)
test_level_layout_stages_clean :: proc(t: ^testing.T) {
    REQUESTS := [?]string{
        "two rooms 10x12 joined by a corridor, with stairs up to a platform and 4 crates",
        "an arena 40x40 with 4 doors, 8 pillars, two platforms with ramps and 12 cover",
        "three small rooms, a big room 6 m high with a tower",
        "a room 7x9 with 3 doors and a corridor and a courtyard with stairs",
        "a 30x30 floor with 5 boxes, two walls and a ramp up to a platform",
        "a ramp, stairs, a wall 12 m long",
        "a tall tower and four low walls",
        "3 corridors 2x2 and a room 3x3 with 9 doors and a platform",
    }
    for text in REQUESTS {
        p: engine.Ed_Proto
        testing.expect(t, engine.ed_proto_init(&p, "."))
        defer engine.ed_proto_destroy(&p)
        engine.ed_create_node(&p.ed, 0, "Player")
        depth := len(p.ed.history)
        for round in 0 ..< 2 { // the second layout goes beside the first
            line := fmt.tprintf(`{{"id":1,"op":"level_stage","text":"%s"}}`, text)
            res, code, msg := send(t, &p, line)
            testing.expectf(t, code == "", "%s: %s", text, msg)
            testing.expect_value(t, len(p.ed.history), depth + round)
            prop := res["proposal"].(json.Object)
            oracle := prop["oracle"].(json.Object)
            testing.expectf(t, oracle["ok"].(json.Boolean), "%s (round %d): %s", text, round, oracle["summary"].(json.String))
            testing.expect(t, slice.contains([]string{"box", "ramp", "stairs", "wall", "floor"}, prop["previews"].(json.Array)[1].(json.Object)["shape"].(json.String)))
            for &pv in p.proposal.previews { testing.expectf(t, pv.after.scale.x > 0 && pv.after.scale.y > 0 && pv.after.scale.z > 0, "%s: %s has size %v", text, pv.name, pv.after.scale) }
            _, code, msg = send(t, &p, `{"id":2,"op":"proposal_apply"}`)
            testing.expectf(t, code == "", "%s: apply: %s", text, msg)
            testing.expect_value(t, len(p.ed.history), depth + round + 1)
        }
        testing.expect(t, strings.has_prefix(engine.ed_undo_label(&p.ed), "Block out: "))
        engine.ed_undo(&p.ed)
        engine.ed_undo(&p.ed)
        testing.expect_value(t, alive(&p.ed), 1)
    }
}

// The same words give the same layout, and odd input is survived.
@(test)
test_level_layout_is_repeatable :: proc(t: ^testing.T) {
    a, _ := engine.ed_layout_plan("two rooms with 5 crates and an arena with a tower")
    b, _ := engine.ed_layout_plan("two rooms with 5 crates and an arena with a tower")
    testing.expect(t, slice.equal(a.pieces, b.pieces))
    WORDS := [?]string{"room", "x", "by", "3", "10", "m", "high", ",", "and", "corridor", "joined", "a", "-", "0", "stairs", "platform", "wide", "crates", "99", "ö", ".5", "door", "wall", "small", "floor", "\"", "between"}
    rng := engine.rng_make(11)
    for _ in 0 ..< 400 {
        parts := make([dynamic]string, context.temp_allocator)
        for _ in 0 ..< 12 { append(&parts, WORDS[engine.rng_range_i(&rng, 0, len(WORDS) - 1)]) }
        l, err := engine.ed_layout_plan(strings.join(parts[:], " ", context.temp_allocator))
        testing.expectf(t, err != "" || len(l.pieces) > 0, "%v: no pieces and no reason", parts[:])
        for q in l.pieces { testing.expectf(t, min(q.size.x, q.size.y, q.size.z) > 0 && abs(q.pos.x) < 1e6, "%v: %v", parts[:], q) }
        free_all(context.temp_allocator)
    }
}
