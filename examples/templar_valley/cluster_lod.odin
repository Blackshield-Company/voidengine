package templar_valley

// --cluster-lod (rendering roadmap Phase 8k): the opaque full-detail
// primitives of the heavy props (at least GL3D_CULL_MESHLET_MIN meshlets;
// trunks, rocks, stumps; not alpha-tested leaves) draw through a
// cluster-LOD DAG (r3d_cluster_lod.odin) selected per instance on the GPU
// by projected error, inside the meshlet stage. A DAG takes seconds to build
// for the big scans, so it is baked to assets/generated/clod/ (gitignored)
// and reloaded while the source geometry is unchanged.

import "core:fmt"
import "core:os"
import "core:time"
import ve "../../src/core"

CLOD_DIR :: GENERATED + "/clod"

cluster_lod_attach :: proc(g: ^Game) {
    _ = os.make_directory_all(CLOD_DIR)
    built, loaded, prims, src_tris, dag_tris, levels, skipped := 0, 0, 0, 0, 0, 0, 0
    t0 := time.now()
    for ai in 0 ..< len(g.assets) {
        if ai == g.king || ai == g.horse { continue }
        a := g.assets[ai]
        for pi in 0 ..< len(a.model.prims) {
            count := 0 // plain meshlets of the primitive
            if g.use_vk {
                if pi < len(a.vk.meshlets) { count = a.vk.meshlets[pi].count }
            } else if pi < len(a.gl.meshlets) {
                count = a.gl.meshlets[pi].count
            }
            p := &a.model.prims[pi]
            if p.lod != 0 || p.skin >= 0 || count < ve.GL3D_CULL_MESHLET_MIN { continue }
            // alpha-tested cards (leaves): a collapse drags the UVs, so the
            // cut-out shape changes more than the geometric error says
            if p.material >= 0 && p.material < len(a.model.materials) && a.model.materials[p.material].alpha_mode != .Opaque { skipped += 1; continue }
            src := ve.r3d_cluster_lod_source_hash(p.vertices[:], p.indices[:])
            path := fmt.tprintf("%s/%s_%d_%16x.clod", CLOD_DIR, a.name, pi, src)
            cm, ok := ve.r3d_cluster_lod_load(path, src)
            if ok {
                loaded += 1
            } else {
                cm, ok = ve.r3d_cluster_lod_build(p.vertices[:], p.indices[:])
                if !ok { continue }
                if !ve.r3d_cluster_lod_save(&cm, src, path) { fmt.eprintln("templar_valley: cannot write", path) }
                built += 1
            }
            if g.use_vk ? ve.vk3d_model_attach_cluster_lod(g.vkr, &a.vk, pi, &cm) : ve.gl3d_model_attach_cluster_lod(&a.gl, pi, &cm) {
                prims += 1
                src_tris += len(p.indices) / 3
                dag_tris += len(cm.indices) / 3
                levels = max(levels, cm.levels)
            }
            ve.r3d_cluster_lod_destroy(&cm)
        }
    }
    fmt.printfln("templar_valley: cluster lod: %d primitives (%d built, %d loaded) in %.1f s, %d source triangles, %d in the DAGs, up to %d levels; %d alpha-tested kept on plain meshlets",
        prims, built, loaded, time.duration_seconds(time.since(t0)), src_tris, dag_tris, levels, skipped)
}
