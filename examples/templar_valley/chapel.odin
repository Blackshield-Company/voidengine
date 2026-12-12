package templar_valley

// Chapel proof scene (roadmap Phase 9c): a stone chapel generated in Blender
// (tools/gen_church.py, CC0 Poly Haven textures) set on a levelled plot near
// the west village. Optional: loaded when assets/generated/church.glb exists,
// never in headless runs (the fixtures keep their terrain), off with
// --no-church.
//
// Model space (glTF): the door faces +z, the nave runs to -z, the floor top is
// y = 0 and the foundation reaches 2.5 m below it.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import ve "../../src/core"

CHAPEL_GLB :: GENERATED + "/church.glb"
CHAPEL_LIGHTS :: GENERATED + "/church_lights.txt"
CHAPEL_MIN :: [2]f32{-4.9, -22.9} // model-space footprint (x, z), walls included
CHAPEL_MAX :: [2]f32{4.9, 0.9}
CHAPEL_FOUND :: f32(2.5)        // foundation depth below the floor
CHAPEL_YARD :: f32(2.0)         // level, bare yard around the walls (m)
CHAPEL_BLEND :: f32(8.0)        // terrain blend back to the valley beyond the yard (m)
CHAPEL_VILLAGE :: [2]f32{-521, -774} // the west village the chapel serves

Chapel_Light :: struct {
    pos:    [3]f32, // world
    sconce: bool,   // wall sconce (else an altar candle)
}

Chapel :: struct {
    on:     bool,
    asset:  int,
    mat:    linalg.Matrix4f32,
    inv:    linalg.Matrix4f32,
    yaw:    f32,
    site:   [2]f32, // footprint centre (world x, z)
    floor:  f32,    // floor top (world y)
    lights: [dynamic]Chapel_Light,
    mesh:   ve.R3D_Tri_Mesh, // model-space triangles (mask = material) for the bakes
    sv:     ve.R3D_Sky_Vis,
    vol_min, vol_max: [3]f32, // baked volume bounds (model space)
    irr_look: string,         // look the irradiance volume was baked for
}

// World (x, z) of a model-space footprint point.
@(private="file")
chapel_world :: proc(site: [2]f32, yaw: f32, m: [2]f32) -> [2]f32 {
    c := (CHAPEL_MIN + CHAPEL_MAX) * 0.5
    d := m - c
    s, co := math.sin(yaw), math.cos(yaw)
    // R_y(yaw): (x, z) -> (x cos + z sin, -x sin + z cos)
    return site + {d.x * co + d.y * s, -d.x * s + d.y * co}
}

// Model-space (x, z) of a world point, relative to the placed chapel.
chapel_local :: proc(c: ^Chapel, x, z: f32) -> [2]f32 {
    q := ve.r3d_mat4_transform_point(c.inv, {x, c.floor, z})
    return {q.x, q.z}
}

// Distance (m) outside the footprint rectangle (0 inside).
chapel_outside :: proc(c: ^Chapel, x, z: f32) -> f32 {
    q := chapel_local(c, x, z)
    dx := max(CHAPEL_MIN.x - q.x, 0, q.x - CHAPEL_MAX.x)
    dz := max(CHAPEL_MIN.y - q.y, 0, q.y - CHAPEL_MAX.y)
    return math.sqrt(dx * dx + dz * dz)
}

// Buildings from the Godot bake (x, z, clearance radius), read before the
// props are built so the site search can run on the raw heightfield.
@(private="file")
chapel_buildings :: proc() -> [dynamic][3]f32 {
    out: [dynamic][3]f32
    data, err := os.read_entire_file_from_path(ASSETS + "/valley_props.csv", context.temp_allocator)
    if err != nil { return out }
    text := string(data)
    for line in strings.split_lines_iterator(&text) {
        if len(line) < 3 || line[0] != 'b' { continue }
        f := strings.split(line, ",", context.temp_allocator)
        if len(f) < 7 { continue }
        x, _ := strconv.parse_f32(f[1]); z, _ := strconv.parse_f32(f[3])
        sx, _ := strconv.parse_f32(f[4]); sz, _ := strconv.parse_f32(f[6])
        append(&out, [3]f32{x, z, 0.5 * math.sqrt(sx * sx + sz * sz) * 2.0})
    }
    return out
}

// Pick a site near the village (flattest footprint clear of roads and
// houses, door toward the village), then level the terrain under it. Call
// after build_heightfield and before the terrain and splat are built.
chapel_site :: proc(g: ^Game) {
    c := &g.chapel
    if g.headless || g.no_church || !os.exists(CHAPEL_GLB) { return }
    houses := chapel_buildings()
    defer delete(houses)
    vc := CHAPEL_VILLAGE
    sum: [2]f32
    n := 0
    for h in houses { if linalg.length(h.xy - CHAPEL_VILLAGE) < 200 { sum += h.xy; n += 1 } }
    if n > 0 { vc = sum / f32(n) }
    half := linalg.length(CHAPEL_MAX - CHAPEL_MIN) * 0.5
    best := max(f32)
    for r := f32(35); r <= 160; r += 5 {
        for k in 0 ..< 36 {
            a := f32(k) * math.TAU / 36
            site := vc + {math.cos(a), math.sin(a)} * r
            to := linalg.normalize(vc - site)
            yaw := math.atan2(to.x, to.y) // door (+z) toward the village
            clear_ok := true
            for h in houses {
                if linalg.length(h.xy - site) < h.z + half + 4 { clear_ok = false; break }
            }
            if !clear_ok { continue }
            lo, hi := max(f32), min(f32)
            for mz := CHAPEL_MIN.y - CHAPEL_YARD; mz <= CHAPEL_MAX.y + CHAPEL_YARD + 0.01; mz += 2 {
                for mx := CHAPEL_MIN.x - CHAPEL_YARD; mx <= CHAPEL_MAX.x + CHAPEL_YARD + 0.01; mx += 2 {
                    w := chapel_world(site, yaw, {mx, mz})
                    if road_distance(&g.valley, w.x, w.y) < ROAD_HALF_WIDTH + CHAPEL_YARD + 2 { clear_ok = false }
                    h := ve.r3d_hf_height(&g.hf, w.x, w.y)
                    lo = min(lo, h); hi = max(hi, h)
                }
            }
            if !clear_ok || hi - lo > 2 * (CHAPEL_FOUND - 0.5) { continue }
            score := (hi - lo) + r * 0.01
            if score < best { best = score; c.site = site; c.yaw = yaw; c.floor = (lo + hi) * 0.5 + 0.1 }
        }
    }
    if best == max(f32) { fmt.eprintln("templar_valley: no level site for the chapel; skipped"); return }
    c.on = true
    // level the plot: the floor height across the footprint and yard, then a
    // smooth blend back to the valley
    hf := &g.hf
    reach := half + CHAPEL_YARD + CHAPEL_BLEND + 2
    i0 := int((c.site.x - reach - hf.origin[0]) / hf.spacing); i1 := int((c.site.x + reach - hf.origin[0]) / hf.spacing) + 1
    j0 := int((c.site.y - reach - hf.origin[1]) / hf.spacing); j1 := int((c.site.y + reach - hf.origin[1]) / hf.spacing) + 1
    pos := chapel_world(c.site, c.yaw, {0, 0})
    c.mat = yaw_scale_matrix({pos.x, c.floor, pos.y}, c.yaw, {1, 1, 1})
    c.inv = linalg.matrix4_inverse(c.mat)
    for j in max(j0, 0) ..= min(j1, hf.size - 1) {
        for i in max(i0, 0) ..= min(i1, hf.size - 1) {
            x := hf.origin[0] + f32(i) * hf.spacing
            z := hf.origin[1] + f32(j) * hf.spacing
            d := chapel_outside(c, x, z)
            t := math.smoothstep(f32(CHAPEL_YARD), CHAPEL_YARD + CHAPEL_BLEND, d)
            h := &hf.heights[j * hf.size + i]
            h^ = math.lerp(c.floor - 0.04, h^, t)
        }
    }
    fmt.printfln("templar_valley: chapel at (%.1f, %.1f) yaw %.0f deg, floor %.2f m (plot relief %.2f m)",
        c.site.x, c.site.y, math.to_degrees(c.yaw), c.floor, best - linalg.length(c.site - vc) * 0.01)
}

// Bare, trodden ground over the plot (also keeps the grass out of the nave).
chapel_paint_splat :: proc(g: ^Game) {
    c := &g.chapel
    if !c.on { return }
    reach := linalg.length(CHAPEL_MAX - CHAPEL_MIN) * 0.5 + CHAPEL_YARD + 4
    for j in int(c.site.y - reach + HALF_EXTENT) ..= int(c.site.y + reach + HALF_EXTENT) {
        for i in int(c.site.x - reach + HALF_EXTENT) ..= int(c.site.x + reach + HALF_EXTENT) {
            if i < 0 || j < 0 || i >= SPLAT_RES || j >= SPLAT_RES { continue }
            d := chapel_outside(c, f32(i) + 0.5 - HALF_EXTENT, f32(j) + 0.5 - HALF_EXTENT)
            t := math.smoothstep(f32(CHAPEL_YARD - 0.5), CHAPEL_YARD + 3, d)
            o := (j * SPLAT_RES + i) * 4
            for k in 0 ..< 4 {
                target: f32 = k == DIRT ? 255 : 0
                g.splat[o + k] = u8(math.lerp(target, f32(g.splat[o + k]), t) + 0.5)
            }
        }
    }
}

// Load the model and lights, drop trees and clutter on the plot and add the
// chapel as a prop (kind 'h': drawn like a building, collides, no torches).
chapel_props :: proc(g: ^Game) {
    c := &g.chapel
    if !c.on { return }
    c.asset = load_asset(g, "church", CHAPEL_GLB, true)
    a := g.assets[c.asset]
    kept := 0
    for p in g.props {
        if p.kind != 'b' && chapel_outside(c, p.center.x, p.center.z) < CHAPEL_YARD + (p.kind == 't' ? 3 : 1) { continue }
        g.props[kept] = p
        kept += 1
    }
    removed := len(g.props) - kept
    resize(&g.props, kept)
    p: Prop
    p.kind = 'h'
    p.asset = c.asset
    p.mat = c.mat
    mid := (a.bmin + a.bmax) * 0.5
    p.center = ve.r3d_mat4_transform_point(c.mat, mid)
    p.radius = linalg.length(a.bmax - a.bmin) * 0.5
    append(&g.props, p)
    // lights (glTF space)
    if data, err := os.read_entire_file_from_path(CHAPEL_LIGHTS, context.temp_allocator); err == nil {
        text := string(data)
        for line in strings.split_lines_iterator(&text) {
            if len(line) == 0 || line[0] == '#' { continue }
            f := strings.fields(line, context.temp_allocator)
            if len(f) < 4 { continue }
            v: [3]f32
            for k in 0 ..< 3 { v[k], _ = strconv.parse_f32(f[k]) }
            append(&c.lights, Chapel_Light{ve.r3d_mat4_transform_point(c.mat, v), f[3] == "sconce"})
        }
    }
    fmt.printfln("templar_valley: chapel %d lights, %d props cleared from the plot", len(c.lights), removed)
    if !g.no_skyvis { chapel_skyvis(g) }
}

// Sky visibility over the chapel (roadmap Phase 9d): baked once from the
// model's triangles (cached under assets/generated/skyvis), so the nave gets
// the sky light that comes in through the door and windows, not the open
// field's.
CHAPEL_SKYVIS_VOXEL :: f32(0.4)
CHAPEL_SKYVIS_MARGIN :: f32(2.5)

chapel_skyvis :: proc(g: ^Game) {
    c := &g.chapel
    a := g.assets[c.asset]
    tris: [dynamic]ve.R3D_Tri
    for &prim in a.model.prims {
        if prim.skin >= 0 || prim.lod != 0 { continue }
        m := linalg.MATRIX4F32_IDENTITY
        if prim.node >= 0 { m = a.pose.global[prim.node] }
        for i := 0; i + 2 < len(prim.indices); i += 3 {
            p0 := ve.r3d_mat4_transform_point(m, prim.vertices[prim.indices[i]].pos)
            p1 := ve.r3d_mat4_transform_point(m, prim.vertices[prim.indices[i + 1]].pos)
            p2 := ve.r3d_mat4_transform_point(m, prim.vertices[prim.indices[i + 2]].pos)
            if linalg.length2(linalg.cross(p1 - p0, p2 - p0)) < 1e-14 { continue }
            append(&tris, ve.r3d_tri_make(p0, p1, p2, u32(max(prim.material, 0)))) // mask = material (irradiance bake)
        }
    }
    c.mesh = ve.r3d_tri_mesh_build(tris)
    c.vol_min = [3]f32{a.bmin.x - CHAPEL_SKYVIS_MARGIN, -0.4, a.bmin.z - CHAPEL_SKYVIS_MARGIN}
    c.vol_max = a.bmax + CHAPEL_SKYVIS_MARGIN
    key := ve.r3d_skyvis_source_hash(&c.mesh, c.vol_min, c.vol_max, CHAPEL_SKYVIS_VOXEL)
    dir := GENERATED + "/skyvis"
    path := fmt.tprintf("%s/church-%016x.bin", dir, key)
    t0 := time.tick_now()
    ok: bool
    c.sv, ok = ve.r3d_skyvis_load(path, key)
    if !ok {
        if !g.jobs.started { ve.jobs_init(&g.jobs) }
        c.sv = ve.r3d_skyvis_bake(&c.mesh, c.vol_min, c.vol_max, CHAPEL_SKYVIS_VOXEL, js = &g.jobs)
        os.make_directory(dir)
        if !ve.r3d_skyvis_save(&c.sv, key, path) { fmt.eprintln("templar_valley: cannot write", path) }
    }
    ve.gl3d_env_set_sky_vis(&g.env, &c.sv, c.mat)
    fmt.printfln("templar_valley: chapel sky visibility %dx%dx%d @ %.1f m, %d tris, %s in %.0f ms", c.sv.res.x, c.sv.res.y, c.sv.res.z,
        c.sv.voxel, len(c.mesh.tris), ok ? "cached" : "baked", time.duration_milliseconds(time.tick_since(t0)))
}

// Bounce light in the chapel (baked irradiance volume, r3d_irradiance.odin):
// rebaked for the look the camera sees it in (sun, sky and its own lights),
// cached per lighting under assets/generated/irr. Call after gl3d_env_update;
// true when the Env block must be uploaded again.
CHAPEL_IRR_VOXEL :: f32(0.5)
CHAPEL_IRR_RANGE :: f32(150)

chapel_irradiance :: proc(g: ^Game, r: ^ve.GL3D_Renderer, eye: [3]f32) -> bool {
    c := &g.chapel
    if !c.on || g.no_skyvis || g.no_bounce || len(c.mesh.tris) == 0 { return false }
    if linalg.length([2]f32{eye.x, eye.z} - c.site) > CHAPEL_IRR_RANGE { return false }
    if c.irr_look == g.preset.name { return false }
    c.irr_look = g.preset.name
    a := g.assets[c.asset]
    // linear albedo per material: factor x mean texel (sRGB decoded)
    albedo := make([][3]f32, max(len(a.model.materials), 1), context.temp_allocator)
    for &mt, mi in a.model.materials {
        al := mt.base_color.xyz
        if t := mt.base_color_tex; t >= 0 && t < len(a.model.images) && a.model.images[t].pixels != nil {
            px := a.model.images[t].pixels
            sum: [3]f64
            n := 0
            for k := 0; k + 3 < len(px); k += 4 * 7 { // every 7th texel is plenty for a mean
                for ch in 0 ..< 3 {
                    v := f64(px[k + ch]) / 255
                    sum[ch] += v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4)
                }
                n += 1
            }
            if n > 0 { al *= [3]f32{f32(sum[0] / f64(n)), f32(sum[1] / f64(n)), f32(sum[2] / f64(n))} }
        }
        albedo[mi] = linalg.clamp(al, [3]f32{0.02, 0.02, 0.02}, [3]f32{0.9, 0.9, 0.9})
    }
    lights := make([]ve.R3D_Bake_Light, len(c.lights), context.temp_allocator)
    for l, i in c.lights {
        p := ve.r3d_mat4_transform_point(c.inv, l.pos)
        lights[i] = l.sconce ? {p, CHAPEL_SCONCE_COLOR * 0.9, CHAPEL_SCONCE_RADIUS} : {p, CHAPEL_CANDLE_COLOR * 0.9, CHAPEL_CANDLE_RADIUS}
    }
    rot := c.inv
    rot[0, 3], rot[1, 3], rot[2, 3] = 0, 0, 0
    env := ve.R3D_Bake_Env{
        sun_dir = ve.r3d_mat4_transform_point(rot, r.sun.direction), sun_color = r.sun.color,
        amb_up = ve.gl3d_env_ambient(r, &g.env, {0, 1, 0}), amb_down = ve.gl3d_env_ambient(r, &g.env, {0, -1, 0}),
        albedo = albedo, skyvis = &c.sv, lights = lights,
    }
    key := ve.r3d_irradiance_source_hash(&c.mesh, c.vol_min, c.vol_max, CHAPEL_IRR_VOXEL, &env)
    dir := GENERATED + "/irr"
    path := fmt.tprintf("%s/church-%016x.bin", dir, key)
    t0 := time.tick_now()
    v, ok := ve.r3d_irradiance_load(path, key)
    if !ok {
        if !g.jobs.started { ve.jobs_init(&g.jobs) }
        v = ve.r3d_irradiance_bake(&g.jobs, &c.mesh, c.vol_min, c.vol_max, CHAPEL_IRR_VOXEL, &env)
        os.make_directory(dir)
        if !ve.r3d_irradiance_save(&v, key, path) { fmt.eprintln("templar_valley: cannot write", path) }
    }
    defer ve.r3d_irradiance_destroy(&v)
    ve.gl3d_env_set_irradiance(&g.env, &v, c.mat)
    fmt.printfln("templar_valley: chapel irradiance (%s) %dx%dx%d @ %.1f m, %s in %.0f ms", c.irr_look, v.res.x, v.res.y, v.res.z,
        v.voxel, ok ? "cached" : "baked", time.duration_milliseconds(time.tick_since(t0)))
    if !g.no_refprobe { chapel_refprobe(g, r, &env, key, &v) }
    return true
}

// Reflection probe for the nave (gl3d_refprobe.odin): traced from the middle
// of the nave with the bounce volume's lighting, its box the nave's inner
// walls, floor and ceiling (found by casting rays), cached per lighting under
// assets/generated/refprobe.
CHAPEL_PROBE_AT :: [3]f32{0, 1.7, -11} // model space: mid-nave, eye height
CHAPEL_PROBE_FADE :: f32(0.3)

chapel_refprobe :: proc(g: ^Game, r: ^ve.GL3D_Renderer, env: ^ve.R3D_Bake_Env, lighting: u64, bounce: ^ve.R3D_Irradiance_Volume) {
    c := &g.chapel
    bmin, bmax := chapel_nave_box(c)
    key := ve.r3d_refprobe_source_hash(lighting, bounce, CHAPEL_PROBE_AT, bmin, bmax)
    dir := GENERATED + "/refprobe"
    path := fmt.tprintf("%s/church-%016x.bin", dir, key)
    t0 := time.tick_now()
    p, ok := ve.r3d_refprobe_load(path, key)
    if !ok {
        if !g.jobs.started { ve.jobs_init(&g.jobs) }
        p = ve.r3d_refprobe_bake(&g.jobs, &c.mesh, env, bounce, CHAPEL_PROBE_AT, bmin, bmax)
        os.make_directory(dir)
        if !ve.r3d_refprobe_save(&p, key, path) { fmt.eprintln("templar_valley: cannot write", path) }
    }
    defer ve.r3d_refprobe_destroy(&p)
    ve.gl3d_env_set_reflection_probe(r, &g.env, 0, &p, c.mat, CHAPEL_PROBE_FADE)
    fmt.printfln("templar_valley: chapel reflection probe %d^2, box [%.1f %.1f %.1f]..[%.1f %.1f %.1f], coverage %.2f, %s in %.0f ms",
        p.size, bmin.x, bmin.y, bmin.z, bmax.x, bmax.y, bmax.z, ve.r3d_refprobe_coverage(&p), ok ? "cached" : "baked",
        time.duration_milliseconds(time.tick_since(t0)))
}

// The nave's inner box (model space): per axis direction, the median distance
// to the first surface over a 3 x 3 fan of rays around the probe point (the
// door and windows let single rays out).
chapel_nave_box :: proc(c: ^Chapel) -> (bmin, bmax: [3]f32) {
    o := CHAPEL_PROBE_AT
    dist :: proc(m: ^ve.R3D_Tri_Mesh, o: [3]f32, axis: int, sign: f32) -> f32 {
        u, v := (axis + 1) % 3, (axis + 2) % 3
        ds: [dynamic]f32
        defer delete(ds)
        for a in -1 ..= 1 {
            for b in -1 ..= 1 {
                p := o
                p[u] += f32(a) * 1.2
                p[v] += f32(b) * 1.2
                d: [3]f32
                d[axis] = sign
                if t, _, _, hit := ve.r3d_tri_mesh_raycast(m, p, d, 60); hit { append(&ds, t) }
            }
        }
        if len(ds) == 0 { return 30 }
        for i in 1 ..< len(ds) { for j := i; j > 0 && ds[j] < ds[j - 1]; j -= 1 { ds[j], ds[j - 1] = ds[j - 1], ds[j] } }
        return ds[len(ds) / 2]
    }
    for axis in 0 ..< 3 {
        bmin[axis] = o[axis] - dist(&c.mesh, o, axis, -1)
        bmax[axis] = o[axis] + dist(&c.mesh, o, axis, 1)
    }
    return
}

// Candles and sconces, lit in every look while the camera is near.
CHAPEL_LIGHT_RANGE :: f32(90)
CHAPEL_SCONCE_COLOR :: [3]f32{4.0, 1.9, 0.62}
CHAPEL_SCONCE_RADIUS :: f32(11)
CHAPEL_CANDLE_COLOR :: [3]f32{1.6, 0.85, 0.32}
CHAPEL_CANDLE_RADIUS :: f32(6)

chapel_lights :: proc(g: ^Game, eye: [3]f32) {
    c := &g.chapel
    if !c.on || len(c.lights) == 0 { return }
    if linalg.length([2]f32{eye.x, eye.z} - c.site) > CHAPEL_LIGHT_RANGE { return }
    tm := g.pbr.wind_time
    for l, i in c.lights {
        fi := f32(i)
        f := 0.9 + 0.06 * math.sin(tm * 11.3 + fi * 2.3) + 0.04 * math.sin(tm * 27.1 + fi * 5.7)
        if l.sconce {
            ve.gl3d_env_light_add(&g.env, {position = l.pos, radius = CHAPEL_SCONCE_RADIUS, color = CHAPEL_SCONCE_COLOR * f, cast_shadows = true})
        } else {
            ve.gl3d_env_light_add(&g.env, {position = l.pos, radius = CHAPEL_CANDLE_RADIUS, color = CHAPEL_CANDLE_COLOR * f})
        }
    }
}

// A chapel-relative look shot in world terms (the site is chosen at load).
chapel_shot :: proc(g: ^Game, s: Look_Shot) -> Look_Shot {
    c := &g.chapel
    out := s
    if !c.on { out.at = CHAPEL_VILLAGE; return out }
    w := ve.r3d_mat4_transform_point(c.mat, {s.at.x, 0, s.at.y})
    out.at = {w.x, w.z}
    out.heading = s.heading - c.yaw
    out.yaw_deg = s.yaw_deg + math.to_degrees(c.yaw)
    return out
}
