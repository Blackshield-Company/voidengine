package bake

// bake — bakes the lighting a scene document places (src/core/bake_scene.odin:
// bake_volume, reflection_probe, bake_lighting and bake_light nodes) into
// files the game loads at start:
//
//   bake SCENE.vscene.json [--root DIR] [--out DIR] [--force] [--check] [--serial]
//
//   --root DIR  the project: SCENE and the scene's model paths are relative to it (default: .)
//   --out DIR   where results go (default: ROOT/assets/generated/bake)
//   --force     bake everything again (default: only what is missing or stale)
//   --check     bake nothing; exit 1 when a result is missing or stale (CI)
//   --serial    one thread (default: every core through the job system)
//
// One line per item, then a summary:
//
//   BAKE Nave irr 34x16x58 baked 2380 ms assets/generated/bake/Nave-irr.bin
//   BAKE scene level.vscene.json volumes=1 probes=1 models=1 tris=18234 baked=3 loaded=0 missing=0 OK

import "core:fmt"
import "core:os"
import "core:path/filepath"
import ve "../../src/core"

main :: proc() {
    args := os.args
    scene, root, out := "", ".", ""
    mode := ve.Bake_Mode.Bake_Missing
    serial := false
    for i := 1; i < len(args); i += 1 {
        a := args[i]
        switch {
        case a == "--root" && i + 1 < len(args): i += 1; root = args[i]
        case a == "--out" && i + 1 < len(args):  i += 1; out = args[i]
        case a == "--force":  mode = .Force
        case a == "--check":  mode = .Load_Only
        case a == "--serial": serial = true
        case len(a) > 0 && a[0] != '-': scene = a
        case: usage()
        }
    }
    if len(scene) == 0 { usage() }
    if len(out) == 0 { out, _ = filepath.join({root, "assets/generated/bake"}, context.temp_allocator) }
    doc, err := ve.scene_doc_load_in(root, scene)
    if len(err) > 0 { fmt.eprintln("bake:", err); os.exit(1) }
    defer ve.scene_doc_destroy(&doc)
    plan := ve.bake_scene_plan(&doc)
    defer ve.bake_plan_destroy(&plan)
    if len(plan.volumes) + len(plan.probes) == 0 {
        fmt.eprintln("bake: no bake_volume or reflection_probe node in", scene)
        os.exit(1)
    }
    js: ve.Job_System
    if !serial && mode != .Load_Only { ve.jobs_init(&js) }
    defer if js.started { ve.jobs_destroy(&js) }
    data, ok := ve.bake_scene_build(&plan, root, out, mode, js.started ? &js : nil)
    defer ve.bake_scene_data_destroy(&data)
    counts: [4]int
    for r in data.reports {
        fmt.println(ve.bake_report_line(r))
        counts[int(r.status)] += 1
    }
    fmt.printfln("BAKE scene %s volumes=%d probes=%d models=%d tris=%d baked=%d loaded=%d missing=%d %s",
        filepath.base(scene), len(plan.volumes), len(plan.probes), len(plan.models), data.tris,
        counts[1], counts[0], counts[2] + counts[3], ok ? "OK" : (mode == .Load_Only ? "STALE" : "FAIL"))
    if !ok { os.exit(1) }
}

usage :: proc() -> ! {
    fmt.eprintln("usage: bake SCENE.vscene.json [--root DIR] [--out DIR] [--force] [--check] [--serial]")
    os.exit(2)
}
