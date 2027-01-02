package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
gen_terrain :: proc() -> engine.R3D_Heightfield {
    hf := engine.r3d_heightfield_make(33, 1, {0, 0})
    for z in 0 ..< 33 { for x in 0 ..< 33 { hf.heights[z * 33 + x] = f32(x) * 0.1 } } // the "generator"
    return hf
}

@(test)
test_world_edits :: proc(t: ^testing.T) {
    we: engine.World_Edits
    defer engine.world_edits_destroy(&we)
    GEN_TREE :: u64(77) // a prop from the generator
    hut := engine.world_edits_place(&we, 3, {4, 0, 4}, 0.5)
    fence := engine.world_edits_place(&we, 5, {6, 0, 6})
    testing.expect(t, hut >= engine.WORLD_EDIT_FIRST_ID && fence == hut + 1)
    engine.world_edits_move(&we, hut, {5, 0, 4}, 1.0)
    engine.world_edits_move(&we, hut, {5, 0, 5}, 1.5)
    engine.world_edits_remove(&we, fence)            // placed then removed: gone from the log
    engine.world_edits_move(&we, GEN_TREE, {10, 0, 10}, 0)
    engine.world_edits_move(&we, GEN_TREE, {11, 0, 10}, 0)
    engine.world_edits_height(&we, 16, 16, 6, 2)     // a mound
    engine.world_edits_height(&we, 16, 16, 3, -0.5)  // dug into
    engine.world_edits_remove(&we, 78)               // a generated rock cleared
    // compaction keeps the result
    before_hut_e, before_hut_p, before_hut_y := engine.world_edits_prop(&we, hut, false)
    before_tree_e, before_tree_p, _ := engine.world_edits_prop(&we, GEN_TREE, true, {1, 0, 1})
    n_before := len(we.edits)
    engine.world_edits_compact(&we)
    testing.expectf(t, len(we.edits) == 5 && n_before == 10, "compacted %d -> %d", n_before, len(we.edits))
    e1, p1, y1 := engine.world_edits_prop(&we, hut, false)
    testing.expect(t, e1 == before_hut_e && p1 == before_hut_p && y1 == before_hut_y && p1 == {5, 0, 5} && y1 == 1.5)
    e2, p2, _ := engine.world_edits_prop(&we, GEN_TREE, true, {1, 0, 1})
    testing.expect(t, e2 == before_tree_e && p2 == before_tree_p && p2 == {11, 0, 10})
    e3, _, _ := engine.world_edits_prop(&we, fence, false)
    testing.expect(t, !e3)
    e4, _, _ := engine.world_edits_prop(&we, 78, true)
    testing.expect(t, !e4)
    // the terrain: regenerated + brushes is the same every time; outside the brushes untouched
    a := gen_terrain(); defer engine.r3d_heightfield_destroy(&a)
    b := gen_terrain(); defer engine.r3d_heightfield_destroy(&b)
    engine.world_edits_apply_heights(&we, &a)
    engine.world_edits_apply_heights(&we, &b)
    testing.expect(t, a.heights[16 * 33 + 16] == b.heights[16 * 33 + 16])
    testing.expectf(t, abs(a.heights[16 * 33 + 16] - (1.6 + 2 - 0.5)) < 1e-4, "centre %v", a.heights[16 * 33 + 16])
    testing.expect(t, a.heights[16 * 33 + 23] == 2.3 && a.heights[0] == 0)
    // save / load round trip, then tamper and truncation are refused
    blob := engine.world_edits_save(&we)
    defer delete(blob)
    back, ok := engine.world_edits_load(blob)
    testing.expect(t, ok)
    defer engine.world_edits_destroy(&back)
    testing.expect(t, len(back.edits) == len(we.edits) && back.next_id == we.next_id)
    for e, i in we.edits { testing.expect(t, e == back.edits[i]) }
    nid := engine.world_edits_place(&back, 1, {})
    testing.expect_value(t, nid, fence + 1) // ids continue after a load
    bad := make([]u8, len(blob)); defer delete(bad)
    copy(bad, blob)
    bad[len(bad) - 3] ~= 0x40
    _, bok := engine.world_edits_load(bad)
    testing.expect(t, !bok)
    _, tok := engine.world_edits_load(blob[:len(blob) / 2])
    testing.expect(t, !tok)
}
