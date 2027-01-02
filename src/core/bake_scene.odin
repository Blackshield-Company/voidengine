package voidengine

// ============================================================================
// Scene bakes (L2): bake volumes, reflection probes and bake lighting placed in
// a scene document (Studio, .vscene.json) instead of game code, baked offline
// by `tools/bake` (or `bake_scene_build` with .Bake_Missing) and loaded by the
// game at start.
//
// Scene nodes, by their "kind" prop (every other prop optional):
//   bake_volume       box at the node (prop "bounds": half extents, scaled and
//                     rotated by the node; Studio draws it), "voxel" (m, 0.5),
//                     "skyvis" / "irradiance" (bool, true), "rays", "bounces"
//   reflection_probe  traced at the node; "bounds" is the parallax box
//                     (half extents, centred "box_offset" from the node in its
//                     frame), "size" (64), "samples" (2)
//   bake_lighting     one per scene: "look" (a look preset's sun and sky,
//                     R3D_LOOK_DEFAULT), "sun_azimuth_deg" (turns the look's sun),
//                     or "sun_dir", "sun_color", "amb_up", "amb_down" outright;
//                     "ground_y" adds a ground plane to occlude the lower sky
//   bake_light        point light in the bake: "color" (linear), "radius" (m),
//                     "intensity" (1)
// Static geometry: every node with a "model" prop naming a .glb/.gltf file
// (its static primitives at the node's world matrix), unless "bake" is false.
//
// Results are world-space files in one directory, a file per node and kind
// (`<node>-skyvis.bin`, `<node>-irr.bin`, `<node>-probe.bin`), keyed by a hash
// of the geometry, materials, lighting and settings: a stale or missing file is
// reported (load) or baked again (bake).
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

Bake_Volume_Def :: struct {
    name:       string,
    bmin, bmax: [3]f32, // world AABB
    voxel:      f32,
    skyvis:     bool,
    irradiance: bool,
    rays:       int,
    bounces:    int,
}

Bake_Probe_Def :: struct {
    name:             string,
    center:           [3]f32,
    box_min, box_max: [3]f32, // world parallax box
    size, samples:    int,
}

Bake_Model_Ref :: struct {
    path:  string,
    world: linalg.Matrix4f32,
}

Bake_Plan :: struct {
    volumes:  [dynamic]Bake_Volume_Def,
    probes:   [dynamic]Bake_Probe_Def,
    models:   [dynamic]Bake_Model_Ref,
    lights:   [dynamic]R3D_Bake_Light,
    sun_dir, sun_color, amb_up, amb_down: [3]f32,
    ground:   bool,
    ground_y: f32,
}

Bake_Mode :: enum {
    Load_Only,    // the game at start: load what is up to date, report the rest
    Bake_Missing, // bake what is missing or stale (tools/bake)
    Force,        // bake everything again
}

Bake_Item_Kind :: enum { Sky_Vis, Irradiance, Probe }

Bake_Report :: struct {
    name:   string,
    kind:   Bake_Item_Kind,
    path:   string,
    hash:   u64,
    status: enum { Loaded, Baked, Missing, Failed },
    ms:     f64,
    res:    [3]int,
}

// Loaded or baked results, parallel to the plan (an entry is zero when not
// requested or missing).
Bake_Scene_Data :: struct {
    skyvis:  [dynamic]R3D_Sky_Vis,
    irr:     [dynamic]R3D_Irradiance_Volume,
    probes:  [dynamic]R3D_Reflection_Probe,
    reports: [dynamic]Bake_Report,
    tris:    int,
}

// The bake placement and lighting a scene document describes.
bake_scene_plan :: proc(doc: ^Scene_Doc) -> (p: Bake_Plan) {
    look, _ := r3d_look_by_name(R3D_LOOK_DEFAULT)
    p.sun_dir, p.sun_color = look.sun_direction, look.sun_color
    p.amb_up, p.amb_down = bake_look_ambient(&look, {0, 1, 0}), bake_look_ambient(&look, {0, -1, 0})
    for &n in doc.nodes {
        kind := scene_doc_string(&n, "kind")
        switch kind {
        case "bake_volume":
            lo, hi := bake_node_box(&n)
            append(&p.volumes, Bake_Volume_Def{
                name = n.name, bmin = lo, bmax = hi,
                voxel = max(scene_doc_f32(&n, "voxel", 0.5), 0.05),
                skyvis = scene_doc_bool(&n, "skyvis", true), irradiance = scene_doc_bool(&n, "irradiance", true),
                rays = scene_doc_int(&n, "rays", R3D_IRRADIANCE_RAYS), bounces = scene_doc_int(&n, "bounces", 2),
            })
        case "reflection_probe":
            lo, hi := bake_node_box(&n, scene_doc_vec3(&n, "box_offset"))
            append(&p.probes, Bake_Probe_Def{
                name = n.name, center = scene_doc_pos(&n), box_min = lo, box_max = hi,
                size = math.clamp(scene_doc_int(&n, "size", R3D_REFPROBE_SIZE), 8, 512), samples = math.clamp(scene_doc_int(&n, "samples", 2), 1, 16),
            })
        case "bake_lighting":
            if name := scene_doc_string(&n, "look"); len(name) > 0 {
                if l, ok := r3d_look_by_name(name); ok { look = l }
            }
            if scene_doc_has(&n, "sun_azimuth_deg") {
                d := look.sun_direction
                h := linalg.length(d.xz)
                a := math.to_radians(scene_doc_f32(&n, "sun_azimuth_deg"))
                look.sun_direction = {math.sin(a) * h, d.y, math.cos(a) * h}
            }
            p.sun_dir = linalg.normalize(scene_doc_vec3(&n, "sun_dir", look.sun_direction))
            p.sun_color = scene_doc_vec3(&n, "sun_color", look.sun_color)
            p.amb_up = scene_doc_vec3(&n, "amb_up", bake_look_ambient(&look, {0, 1, 0}))
            p.amb_down = scene_doc_vec3(&n, "amb_down", bake_look_ambient(&look, {0, -1, 0}))
            if scene_doc_has(&n, "ground_y") { p.ground, p.ground_y = true, scene_doc_f32(&n, "ground_y") }
        case "bake_light":
            append(&p.lights, R3D_Bake_Light{
                pos = scene_doc_pos(&n),
                color = scene_doc_vec3(&n, "color", {1, 0.8, 0.6}) * scene_doc_f32(&n, "intensity", 1),
                radius = scene_doc_f32(&n, "radius", 4),
            })
        }
        if m := scene_doc_string(&n, "model"); scene_doc_bool(&n, "bake", true) {
            ext := strings.to_lower(filepath.ext(m), context.temp_allocator)
            if ext == ".glb" || ext == ".gltf" { append(&p.models, Bake_Model_Ref{path = m, world = n.world}) }
        }
    }
    return
}

bake_plan_destroy :: proc(p: ^Bake_Plan) {
    delete(p.volumes); delete(p.probes); delete(p.models); delete(p.lights)
    p^ = {}
}

// The renderer's analytic sky ambient for a look (gl3d_env_ambient without an
// HDRI), so a bake needs no GL context.
bake_look_ambient :: proc(l: ^R3D_Look, n: [3]f32) -> [3]f32 {
    e := &l.env
    hemi := n.y * 0.5 + 0.5
    sky := linalg.lerp(e.sky_horizon, e.sky_zenith, 0.5) * e.ambient_sky
    gnd := e.sky_ground * e.ambient_ground + l.sun_color * e.ambient_ground * 0.08
    return linalg.lerp(gnd, sky, hemi) + l.ambient
}

// World AABB of a node's "bounds" box (half extents in the node's frame,
// centred at offset in that frame).
bake_node_box :: proc(n: ^Scene_Doc_Node, offset := [3]f32{}) -> (lo, hi: [3]f32) {
    h := scene_doc_vec3(n, "bounds", {1, 1, 1})
    lo, hi = max(f32), -max(f32)
    for k in 0 ..< 8 {
        c := offset + [3]f32{k & 1 != 0 ? h.x : -h.x, k & 2 != 0 ? h.y : -h.y, k & 4 != 0 ? h.z : -h.z}
        w := r3d_mat4_transform_point(n.world, c)
        lo, hi = linalg.min(lo, w), linalg.max(hi, w)
    }
    return
}

// File of a node's result: the node name made file-safe, then the kind.
bake_scene_path :: proc(dir, node: string, kind: Bake_Item_Kind, allocator := context.temp_allocator) -> string {
    b := strings.builder_make(context.temp_allocator)
    for r in node {
        ok := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_'
        strings.write_rune(&b, ok ? r : '_')
    }
    suffix := [Bake_Item_Kind]string{.Sky_Vis = "skyvis", .Irradiance = "irr", .Probe = "probe"}
    return fmt.aprintf("%s/%s-%s.bin", dir, strings.to_string(b), suffix[kind], allocator = allocator)
}

// The bake mesh (static triangles of every model, mask = material across
// models) and linear albedo per mask. Paths are relative to root.
bake_scene_mesh :: proc(p: ^Bake_Plan, root: string) -> (mesh: R3D_Tri_Mesh, albedo: [dynamic][3]f32, ok: bool) {
    tris: [dynamic]R3D_Tri
    ok = true
    loaded := make(map[string]int, allocator = context.temp_allocator) // path -> first mask
    for ref in p.models {
        path := ref.path
        if !filepath.is_abs(ref.path) && len(root) > 0 { path, _ = filepath.join({root, ref.path}, context.temp_allocator) }
        m, mok := r3d_model_load(path)
        if !mok { report_eprintln("bake: cannot load", path); ok = false; continue }
        defer r3d_model_destroy(&m)
        base, seen := loaded[ref.path]
        if !seen {
            base = len(albedo)
            loaded[ref.path] = base
            for &mt in m.materials { append(&albedo, bake_material_albedo(&m, &mt)) }
            if len(m.materials) == 0 { append(&albedo, [3]f32{0.5, 0.5, 0.5}) }
        }
        pose: R3D_Model_Pose
        r3d_model_pose_init(&pose, &m)
        defer r3d_model_pose_destroy(&pose)
        // like r3d_model_static_tris, with the mask = the material (albedo index)
        for &prim in m.prims {
            if prim.skin >= 0 || prim.lod != 0 { continue }
            mat := ref.world
            if prim.node >= 0 && prim.node < len(pose.global) { mat = ref.world * pose.global[prim.node] }
            for i := 0; i + 2 < len(prim.indices); i += 3 {
                p0 := r3d_mat4_transform_point(mat, prim.vertices[prim.indices[i]].pos)
                p1 := r3d_mat4_transform_point(mat, prim.vertices[prim.indices[i + 1]].pos)
                p2 := r3d_mat4_transform_point(mat, prim.vertices[prim.indices[i + 2]].pos)
                if linalg.length2(linalg.cross(p1 - p0, p2 - p0)) < 1e-14 { continue }
                append(&tris, r3d_tri_make(p0, p1, p2, u32(base + max(prim.material, 0))))
            }
        }
    }
    if p.ground {
        // a wide ground quad under everything (occludes the lower sky like terrain)
        lo, hi := [3]f32{max(f32), 0, max(f32)}, [3]f32{-max(f32), 0, -max(f32)}
        for v in p.volumes { lo, hi = linalg.min(lo, v.bmin), linalg.max(hi, v.bmax) }
        for pr in p.probes { lo, hi = linalg.min(lo, pr.box_min), linalg.max(hi, pr.box_max) }
        if lo.x > hi.x { lo, hi = {-50, 0, -50}, {50, 0, 50} }
        pad: f32 = 200
        y := p.ground_y
        a, b, c, d := [3]f32{lo.x - pad, y, lo.z - pad}, [3]f32{hi.x + pad, y, lo.z - pad}, [3]f32{hi.x + pad, y, hi.z + pad}, [3]f32{lo.x - pad, y, hi.z + pad}
        gm := u32(len(albedo))
        append(&albedo, [3]f32{0.18, 0.16, 0.12}) // earth and grass
        append(&tris, r3d_tri_make(a, c, b, gm), r3d_tri_make(a, d, c, gm))
    }
    mesh = r3d_tri_mesh_build(tris)
    return
}

// Linear albedo of a material: factor x mean texel (sRGB decoded), clamped.
bake_material_albedo :: proc(m: ^R3D_Model, mt: ^R3D_Material) -> [3]f32 {
    al := mt.base_color.xyz
    if t := mt.base_color_tex; t >= 0 && t < len(m.images) && m.images[t].pixels != nil {
        px := m.images[t].pixels
        sum: [3]f64
        n := 0
        for k := 0; k + 3 < len(px); k += 4 * 7 {
            for ch in 0 ..< 3 {
                v := f64(px[k + ch]) / 255
                sum[ch] += v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4)
            }
            n += 1
        }
        if n > 0 { al *= [3]f32{f32(sum[0] / f64(n)), f32(sum[1] / f64(n)), f32(sum[2] / f64(n))} }
    }
    return linalg.clamp(al, [3]f32{0.02, 0.02, 0.02}, [3]f32{0.9, 0.9, 0.9})
}

// Loads (and with .Bake_Missing / .Force bakes and saves) every result of the
// plan in dir. js spreads bakes over workers (nil: serial). Every item gets a
// report; ok is false when something requested is missing or failed.
bake_scene_build :: proc(p: ^Bake_Plan, root, dir: string, mode: Bake_Mode, js: ^Job_System = nil) -> (d: Bake_Scene_Data, ok: bool) {
    ok = true
    mesh, albedo, mok := bake_scene_mesh(p, root)
    defer r3d_tri_mesh_destroy(&mesh)
    defer delete(albedo)
    if !mok { ok = false }
    d.tris = len(mesh.tris)
    if mode != .Load_Only { os.make_directory(dir) }
    resize(&d.skyvis, len(p.volumes))
    resize(&d.irr, len(p.volumes))
    resize(&d.probes, len(p.probes))
    irr_keys := make([]u64, len(p.volumes), context.temp_allocator)
    env := R3D_Bake_Env{sun_dir = p.sun_dir, sun_color = p.sun_color, amb_up = p.amb_up, amb_down = p.amb_down, albedo = albedo[:], lights = p.lights[:]}
    for &v, i in p.volumes {
        if v.skyvis {
            key := r3d_skyvis_source_hash(&mesh, v.bmin, v.bmax, v.voxel)
            rep := Bake_Report{name = v.name, kind = .Sky_Vis, path = bake_scene_path(dir, v.name, .Sky_Vis, context.allocator), hash = key}
            t0 := time.tick_now()
            sv: R3D_Sky_Vis
            lok := false
            if mode != .Force { sv, lok = r3d_skyvis_load(rep.path, key) }
            if lok {
                rep.status = .Loaded
            } else if mode == .Load_Only {
                rep.status = .Missing; ok = false
            } else {
                sv = r3d_skyvis_bake(&mesh, v.bmin, v.bmax, v.voxel, js = js)
                rep.status = r3d_skyvis_save(&sv, key, rep.path) ? .Baked : .Failed
                if rep.status == .Failed { ok = false }
            }
            rep.ms, rep.res = time.duration_milliseconds(time.tick_since(t0)), sv.res
            d.skyvis[i] = sv
            append(&d.reports, rep)
        }
        if v.irradiance {
            e := env
            e.skyvis = len(d.skyvis[i].data) > 0 ? &d.skyvis[i] : nil
            key := r3d_irradiance_source_hash(&mesh, v.bmin, v.bmax, v.voxel, &e, v.rays, v.bounces)
            irr_keys[i] = key
            rep := Bake_Report{name = v.name, kind = .Irradiance, path = bake_scene_path(dir, v.name, .Irradiance, context.allocator), hash = key}
            t0 := time.tick_now()
            iv: R3D_Irradiance_Volume
            lok := false
            if mode != .Force { iv, lok = r3d_irradiance_load(rep.path, key) }
            if lok {
                rep.status = .Loaded
            } else if mode == .Load_Only {
                rep.status = .Missing; ok = false
            } else {
                iv = r3d_irradiance_bake(js, &mesh, v.bmin, v.bmax, v.voxel, &e, v.rays, v.bounces)
                rep.status = r3d_irradiance_save(&iv, key, rep.path) ? .Baked : .Failed
                if rep.status == .Failed { ok = false }
            }
            rep.ms, rep.res = time.duration_milliseconds(time.tick_since(t0)), iv.res
            d.irr[i] = iv
            append(&d.reports, rep)
        }
    }
    for &pr, i in p.probes {
        // bounce light from the first irradiance volume around the probe
        bounce: ^R3D_Irradiance_Volume
        lighting := r3d_irradiance_source_hash(&mesh, pr.box_min, pr.box_max, 1, &env, 0, 0)
        for &v, vi in p.volumes {
            if len(d.irr[vi].data[0]) == 0 { continue }
            if pr.center.x >= v.bmin.x && pr.center.x <= v.bmax.x && pr.center.y >= v.bmin.y && pr.center.y <= v.bmax.y && pr.center.z >= v.bmin.z && pr.center.z <= v.bmax.z {
                bounce, lighting = &d.irr[vi], irr_keys[vi]
                break
            }
        }
        key := r3d_refprobe_source_hash(lighting, bounce, pr.center, pr.box_min, pr.box_max, pr.size, pr.samples)
        rep := Bake_Report{name = pr.name, kind = .Probe, path = bake_scene_path(dir, pr.name, .Probe, context.allocator), hash = key}
        t0 := time.tick_now()
        pb: R3D_Reflection_Probe
        lok := false
        if mode != .Force { pb, lok = r3d_refprobe_load(rep.path, key) }
        if lok {
            rep.status = .Loaded
        } else if mode == .Load_Only {
            rep.status = .Missing; ok = false
        } else {
            pb = r3d_refprobe_bake(js, &mesh, &env, bounce, pr.center, pr.box_min, pr.box_max, pr.size, pr.samples)
            rep.status = r3d_refprobe_save(&pb, key, rep.path) ? .Baked : .Failed
            if rep.status == .Failed { ok = false }
        }
        rep.ms, rep.res = time.duration_milliseconds(time.tick_since(t0)), {pb.size, pb.size, 6}
        d.probes[i] = pb
        append(&d.reports, rep)
    }
    return
}

bake_scene_data_destroy :: proc(d: ^Bake_Scene_Data) {
    for &s in d.skyvis { r3d_skyvis_destroy(&s) }
    for &v in d.irr { if len(v.data[0]) > 0 { r3d_irradiance_destroy(&v) } }
    for &p in d.probes { if p.size > 0 { r3d_refprobe_destroy(&p) } }
    for r in d.reports { delete(r.path) }
    delete(d.skyvis); delete(d.irr); delete(d.probes); delete(d.reports)
    d^ = {}
}

// One line per item: "BAKE Nave irr 64x18x80 baked 3412 ms <path>".
bake_report_line :: proc(r: Bake_Report) -> string {
    kinds := [Bake_Item_Kind]string{.Sky_Vis = "skyvis", .Irradiance = "irr", .Probe = "probe"}
    st := [4]string{"loaded", "baked", "missing", "FAILED"}
    return fmt.tprintf("BAKE %s %s %dx%dx%d %s %.0f ms %s", r.name, kinds[r.kind], r.res.x, r.res.y, r.res.z, st[int(r.status)], r.ms, r.path)
}

// Hands the results to the renderer: the first volume's sky visibility and
// bounce light (GL3D_Env holds one of each) and the first two probes. Returns
// the number of items applied.
bake_scene_apply :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, d: ^Bake_Scene_Data, probe_fade: f32 = 0.3) -> int {
    n := 0
    for &s in d.skyvis {
        if len(s.data) == 0 { continue }
        gl3d_env_set_sky_vis(env, &s); n += 1
        break
    }
    for &v in d.irr {
        if len(v.data[0]) == 0 { continue }
        gl3d_env_set_irradiance(env, &v); n += 1
        break
    }
    slot := 0
    for &p in d.probes {
        if p.size == 0 || slot >= GL3D_ENV_REFPROBES { continue }
        if gl3d_env_set_reflection_probe(r, env, slot, &p, fade = probe_fade) { slot += 1; n += 1 }
    }
    return n
}
