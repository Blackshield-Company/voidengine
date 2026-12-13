package voidengine_test

import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:testing"
import engine "../src/core"

BAKE_SCENE_DOC :: `{"format":"void.scene","version":2,"nodes":[
{"id":1,"parent":0,"name":"Light rig","transform":{"pos":[0,0,0],"rot_deg":[0,0,0],"scale":[1,1,1]},
 "props":[{"key":"kind","type":"string","value":"bake_lighting"},{"key":"look","type":"string","value":"templar_dusk"},
          {"key":"sun_azimuth_deg","type":"float","value":90},{"key":"ground_y","type":"float","value":0}]},
{"id":2,"parent":0,"name":"Hall/A","transform":{"pos":[1,2,3],"rot_deg":[0,90,0],"scale":[2,1,1]},
 "props":[{"key":"kind","type":"string","value":"bake_volume"},{"key":"bounds","type":"vec3","value":[1,1,2]},
          {"key":"voxel","type":"float","value":1},{"key":"rays","type":"int","value":16},{"key":"bounces","type":"int","value":1}]},
{"id":3,"parent":0,"name":"Probe","transform":{"pos":[1,1,3],"rot_deg":[0,0,0],"scale":[1,1,1]},
 "props":[{"key":"kind","type":"string","value":"reflection_probe"},{"key":"bounds","type":"vec3","value":[1,1,1]},
          {"key":"box_offset","type":"vec3","value":[0,1,0]},{"key":"size","type":"int","value":8},{"key":"samples","type":"int","value":1}]},
{"id":4,"parent":0,"name":"Lamp","transform":{"pos":[1,1.5,3],"rot_deg":[0,0,0],"scale":[1,1,1]},
 "props":[{"key":"kind","type":"string","value":"bake_light"},{"key":"color","type":"vec3","value":[1,0.5,0.25]},
          {"key":"intensity","type":"float","value":2},{"key":"radius","type":"float","value":3}]},
{"id":5,"parent":0,"name":"Crate","transform":{"pos":[0,0,0],"rot_deg":[0,0,0],"scale":[1,1,1]},
 "props":[{"key":"model","type":"string","value":"crate"}]}
],"assets":[]}`

@(test)
test_bake_scene_plan_and_build :: proc(t: ^testing.T) {
    doc, err := engine.scene_doc_parse(BAKE_SCENE_DOC)
    testing.expect_value(t, err, "")
    defer engine.scene_doc_destroy(&doc)
    plan := engine.bake_scene_plan(&doc)
    defer engine.bake_plan_destroy(&plan)
    near :: proc(a, b: [3]f32) -> bool { return linalg.length(a - b) < 1e-4 }

    testing.expect_value(t, len(plan.volumes), 1)
    testing.expect_value(t, len(plan.probes), 1)
    testing.expect_value(t, len(plan.lights), 1)
    testing.expect_value(t, len(plan.models), 0) // "crate" is not a glTF file
    v := plan.volumes[0]
    // half extents (1,1,2) scaled x2 in x, then turned 90 deg: x and z swap
    testing.expectf(t, near(v.bmin, {-1, 1, 1}) && near(v.bmax, {3, 3, 5}), "volume box %v %v", v.bmin, v.bmax)
    testing.expect(t, v.skyvis && v.irradiance && v.rays == 16 && v.bounces == 1 && v.voxel == 1, "volume settings")
    pr := plan.probes[0]
    testing.expect(t, near(pr.center, {1, 1, 3}) && near(pr.box_min, {0, 1, 2}) && near(pr.box_max, {2, 3, 4}), "probe box offset")
    testing.expect_value(t, pr.size, 8)
    testing.expect(t, near(plan.lights[0].color, {2, 1, 0.5}) && plan.lights[0].radius == 3, "bake light")
    testing.expect(t, plan.ground && plan.ground_y == 0, "ground plane")
    look, _ := engine.r3d_look_by_name("templar_dusk")
    testing.expect(t, abs(plan.sun_dir.y - linalg.normalize(look.sun_direction).y) < 1e-4 && plan.sun_dir.x > 0.1 && abs(plan.sun_dir.z) < 1e-4, "sun turned to +x")
    testing.expect(t, plan.amb_up.z > plan.amb_down.z, "sky above brighter in blue than the ground")

    dir := fmt.tprintf("/tmp/voidengine_test_bake_scene_%d", os.get_pid())
    testing.expectf(t, engine.bake_scene_path(dir, "Hall/A", .Irradiance) == fmt.tprintf("%s/Hall_A-irr.bin", dir), "file-safe name")
    // nothing baked yet: the game's load reports all three missing
    {
        d, ok := engine.bake_scene_build(&plan, "", dir, .Load_Only)
        defer engine.bake_scene_data_destroy(&d)
        testing.expect(t, !ok && len(d.reports) == 3, "missing before the bake")
        for r in d.reports { testing.expect(t, r.status == .Missing, "missing") }
    }
    {
        d, ok := engine.bake_scene_build(&plan, "", dir, .Bake_Missing)
        defer engine.bake_scene_data_destroy(&d)
        testing.expect(t, ok && d.tris == 2, "baked (ground quad only)")
        for r in d.reports { testing.expectf(t, r.status == .Baked, "baked: %v", r.status) }
        testing.expect_value(t, d.skyvis[0].res, [3]int{4, 2, 4})
        testing.expect(t, d.probes[0].size == 8, "probe baked")
    }
    {
        d, ok := engine.bake_scene_build(&plan, "", dir, .Load_Only)
        defer engine.bake_scene_data_destroy(&d)
        testing.expect(t, ok, "loads after the bake")
        for r in d.reports { testing.expect(t, r.status == .Loaded, "loaded") }
    }
    // moving the light makes the bounce light and the probe stale, not the sky visibility
    plan.lights[0].pos.y += 0.5
    {
        d, ok := engine.bake_scene_build(&plan, "", dir, .Load_Only)
        defer engine.bake_scene_data_destroy(&d)
        testing.expect(t, !ok, "stale after a light moved")
        want := [3]bool{false, true, true}
        for r, i in d.reports { testing.expectf(t, (r.status == .Missing) == want[i], "%v stale=%v", r.kind, r.status) }
    }
    for k in engine.Bake_Item_Kind { os.remove(engine.bake_scene_path(dir, k == .Probe ? "Probe" : "Hall/A", k)) }
    os.remove(dir)
}
