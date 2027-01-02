package voidengine

// Baked irradiance volume (rendering roadmap Phase 4 deferred item, done for
// static interiors in Phase 9): the light that bounces off a building's
// surfaces, per voxel, traced on the CPU against its triangles. The env
// lighting adds it to the sky ambient (which the sky-visibility volume
// occludes), so a nave picks up the sunlight that falls through its windows
// and door and the glow around its candles, the way a baked volumetric
// lightmap does.
//
// Each ray from a probe that hits a front face returns the radiance leaving
// that surface in the renderer's units (lit = albedo * (sun * ndl * shadow +
// ambient(n) * sky visibility + point lights), the diffuse terms of
// env_light); misses add nothing (the sky itself is the ambient term). The
// volume stores per colour channel b0 = mean L and b1 = 2 * mean(L * w), so
// the bounce seen by a surface facing n is b0 + dot(b1, n) (L0 + L1 of the
// cosine-convolved radiance, already divided by pi like the ambient term).
// Later passes add the previous pass's bounce at each hit: multi-bounce.

import "core:math"
import "core:math/linalg"
import "core:hash"
import "core:os"
import "core:slice"

R3D_IRRADIANCE_RAYS :: 128
R3D_IRRADIANCE_BAKE_MAGIC :: u32(0x52494556) // "VEIR"
R3D_IRRADIANCE_BAKE_VERSION :: u32(1)

R3D_Bake_Light :: struct {
    pos:    [3]f32,
    color:  [3]f32, // as given to gl3d_env_light_add
    radius: f32,
}

// Lighting of a bake, in the volume's (model) space and the renderer's units.
R3D_Bake_Env :: struct {
    sun_dir:     [3]f32, // direction the sunlight travels
    sun_color:   [3]f32,
    amb_up:      [3]f32, // sky ambient seen by a surface facing up / down (linear in n.y between)
    amb_down:    [3]f32,
    albedo:      [][3]f32, // linear albedo per material, indexed by R3D_Tri.mask
    skyvis:      ^R3D_Sky_Vis, // occludes the ambient at hit points (optional)
    lights:      []R3D_Bake_Light,
    emissive:    [][3]f32, // emitted radiance per material (optional; renderer units), added to what leaves a hit
}

R3D_Irradiance_Volume :: struct {
    res:    [3]int,
    voxel:  f32,
    origin: [3]f32,
    data:   [3][]f32, // per colour channel, 4 floats per voxel (x fastest): b0, b1.xyz
}

r3d_irradiance_destroy :: proc(v: ^R3D_Irradiance_Volume) {
    for c in 0 ..< 3 { delete(v.data[c]) }
    v^ = {}
}

// Bounce light (radiance units of the ambient term) at p for a surface facing n.
r3d_irradiance_eval :: proc(v: ^R3D_Irradiance_Volume, p, n: [3]f32) -> [3]f32 {
    g := (p - v.origin) / v.voxel - 0.5
    if g.x < -0.5 || g.y < -0.5 || g.z < -0.5 || g.x > f32(v.res.x) - 0.5 || g.y > f32(v.res.y) - 0.5 || g.z > f32(v.res.z) - 0.5 { return {} }
    i0 := [3]int{int(math.floor(g.x)), int(math.floor(g.y)), int(math.floor(g.z))}
    f := g - {f32(i0.x), f32(i0.y), f32(i0.z)}
    out: [3]f32
    for c in 0 ..< 8 {
        o := [3]int{c & 1, (c >> 1) & 1, (c >> 2) & 1}
        q := linalg.clamp(i0 + o, [3]int{0, 0, 0}, v.res - 1)
        w := (o.x == 1 ? f.x : 1 - f.x) * (o.y == 1 ? f.y : 1 - f.y) * (o.z == 1 ? f.z : 1 - f.z)
        k := ((q.z * v.res.y + q.y) * v.res.x + q.x) * 4
        for ch in 0 ..< 3 {
            d := v.data[ch]
            out[ch] += w * (d[k] + d[k + 1] * n.x + d[k + 2] * n.y + d[k + 3] * n.z)
        }
    }
    return linalg.max(out, [3]f32{0, 0, 0})
}

@(private="file")
Irr_Job :: struct {
    mesh:  ^R3D_Tri_Mesh,
    env:   ^R3D_Bake_Env,
    prev:  ^R3D_Irradiance_Volume, // last pass (nil on the first)
    out:   ^R3D_Irradiance_Volume,
    valid: []bool,
    dirs:  [][3]f32,
    far:   f32,
}

// Radiance leaving the surface hit at x (normal n, material mat), renderer units.
@(private="file")
irr_surface :: proc(j: ^Irr_Job, x, n: [3]f32, mat: u32) -> [3]f32 {
    return r3d_bake_radiance(j.mesh, j.env, j.prev, j.far, x, n, mat)
}

// Diffuse radiance (renderer units) leaving a baked surface at x facing n with
// material mat: sun (shadowed by the mesh), sky ambient (occluded by the sky
// visibility), the bake's lights and the bounce volume (optional). Shared by
// the irradiance volume and the reflection probes (r3d_refprobe.odin).
r3d_bake_radiance :: proc(mesh: ^R3D_Tri_Mesh, env: ^R3D_Bake_Env, bounce: ^R3D_Irradiance_Volume, far: f32, x, n: [3]f32, mat: u32) -> [3]f32 {
    o := x + n * 0.01
    extra: [3]f32
    if bounce != nil { extra = r3d_irradiance_eval(bounce, o + n * bounce.voxel * 0.6, n) }
    return bake_radiance_core(mesh, env, far, x, n, mat, true, extra)
}

// Like r3d_bake_radiance, but `indirect` (radiance units of the ambient term:
// the sky and the bounce a surface facing n receives, already occluded)
// replaces the sky ambient and the bounce volume. The probe grid
// (r3d_probegrid.odin) passes its own last pass here for multi-bounce.
r3d_bake_radiance_indirect :: proc(mesh: ^R3D_Tri_Mesh, env: ^R3D_Bake_Env, far: f32, x, n: [3]f32, mat: u32, indirect: [3]f32) -> [3]f32 {
    return bake_radiance_core(mesh, env, far, x, n, mat, false, indirect)
}

// Sky ambient seen by a surface facing n (the bake's hemisphere: amb_down
// below, amb_up above, linear in n.y).
r3d_bake_ambient :: proc "contextless" (env: ^R3D_Bake_Env, n: [3]f32) -> [3]f32 {
    return linalg.lerp(env.amb_down, env.amb_up, n.y * 0.5 + 0.5)
}

@(private="file")
bake_radiance_core :: proc(mesh: ^R3D_Tri_Mesh, env: ^R3D_Bake_Env, far: f32, x, n: [3]f32, mat: u32, with_ambient: bool, extra: [3]f32) -> [3]f32 {
    alb := int(mat) < len(env.albedo) ? env.albedo[mat] : [3]f32{0.5, 0.5, 0.5}
    o := x + n * 0.01
    e: [3]f32
    L := -linalg.normalize(env.sun_dir)
    if ndl := linalg.dot(n, L); ndl > 0 {
        if _, _, _, hit := r3d_tri_mesh_raycast(mesh, o, L, far); !hit { e += env.sun_color * ndl }
    }
    if with_ambient {
        amb := r3d_bake_ambient(env, n)
        vis := env.skyvis != nil ? r3d_skyvis_eval(env.skyvis, o + n * env.skyvis.voxel * 0.6, n) : 1
        e += amb * vis
    }
    for &l in env.lights {
        lv := l.pos - o
        d2 := linalg.dot(lv, lv)
        if d2 >= l.radius * l.radius { continue }
        d := math.sqrt(d2)
        ldir := lv / max(d, 1e-5)
        ndl := linalg.dot(n, ldir)
        if ndl <= 0 { continue }
        if _, _, _, hit := r3d_tri_mesh_raycast(mesh, o, ldir, max(d - 0.05, 0)); hit { continue }
        w := math.clamp(1 - (d2 * d2) / (l.radius * l.radius * l.radius * l.radius), 0, 1)
        e += l.color * (w * w / (d2 + 1)) * ndl
    }
    e += extra
    out := alb * e
    if int(mat) < len(env.emissive) { out += env.emissive[mat] }
    return out
}

@(private="file")
irr_body :: proc(user: rawptr, start, end: int) {
    j := (^Irr_Job)(user)
    v := j.out
    nr := f32(len(j.dirs))
    for k in start ..< end {
        for jj in 0 ..< v.res.y {
            for i in 0 ..< v.res.x {
                p := v.origin + ([3]f32{f32(i), f32(jj), f32(k)} + 0.5) * v.voxel
                b0: [3]f32
                b1: [3][3]f32
                back := 0
                for d in j.dirs {
                    t, tri, bk, hit := r3d_tri_mesh_raycast(j.mesh, p, d, j.far)
                    if !hit { continue }
                    if bk { back += 1; continue }
                    tr := &j.mesh.tris[tri]
                    rad := irr_surface(j, p + d * t, tr.n, tr.mask)
                    b0 += rad
                    for c in 0 ..< 3 { b1[c] += rad[c] * d }
                }
                idx := (k * v.res.y + jj) * v.res.x + i
                j.valid[idx] = f32(back) < 0.25 * nr
                for c in 0 ..< 3 {
                    v.data[c][idx * 4 + 0] = b0[c] / nr
                    v.data[c][idx * 4 + 1] = 2 * b1[c].x / nr
                    v.data[c][idx * 4 + 2] = 2 * b1[c].y / nr
                    v.data[c][idx * 4 + 3] = 2 * b1[c].z / nr
                }
            }
        }
    }
}

// Bake over [bmin, bmax] (the mesh's space) at `voxel` metres with `bounces`
// passes; js spreads the slices over the job workers (nil: serial). Voxels
// inside solid geometry take the average of their valid neighbours.
r3d_irradiance_bake :: proc(js: ^Job_System, m: ^R3D_Tri_Mesh, bmin, bmax: [3]f32, voxel: f32, env: ^R3D_Bake_Env, rays := R3D_IRRADIANCE_RAYS, bounces := 2) -> (v: R3D_Irradiance_Volume) {
    ext := bmax - bmin
    res := [3]int{max(int(math.ceil(ext.x / voxel)), 1), max(int(math.ceil(ext.y / voxel)), 1), max(int(math.ceil(ext.z / voxel)), 1)}
    n := res.x * res.y * res.z
    dirs := r3d_sphere_dirs(rays, context.temp_allocator)
    valid := make([]bool, n, context.temp_allocator)
    prev: R3D_Irradiance_Volume
    for pass in 0 ..< max(bounces, 1) {
        cur := R3D_Irradiance_Volume{res = res, voxel = voxel, origin = bmin}
        for c in 0 ..< 3 { cur.data[c] = make([]f32, n * 4) }
        job := Irr_Job{mesh = m, env = env, prev = pass > 0 ? &prev : nil, out = &cur, valid = valid, dirs = dirs,
            far = linalg.length(m.bmax - m.bmin) + linalg.length(ext) + 1}
        jobs_parallel_for(js, res.z, 1, &job, irr_body)
        irr_dilate(&cur, valid)
        if pass > 0 { r3d_irradiance_destroy(&prev) }
        prev = cur
    }
    return prev
}

@(private="file")
irr_dilate :: proc(v: ^R3D_Irradiance_Volume, valid_in: []bool) {
    n := len(valid_in)
    valid := make([]bool, n, context.temp_allocator)
    next := make([]bool, n, context.temp_allocator)
    copy(valid, valid_in)
    for _ in 0 ..< 4 {
        copy(next, valid)
        changed := false
        for k in 0 ..< v.res.z {
            for j in 0 ..< v.res.y {
                for i in 0 ..< v.res.x {
                    idx := (k * v.res.y + j) * v.res.x + i
                    if valid[idx] { continue }
                    sum: [3][4]f32
                    cnt := 0
                    for dk in -1 ..= 1 {
                        for dj in -1 ..= 1 {
                            for di in -1 ..= 1 {
                                ii, jj, kk := i + di, j + dj, k + dk
                                if ii < 0 || jj < 0 || kk < 0 || ii >= v.res.x || jj >= v.res.y || kk >= v.res.z { continue }
                                u := (kk * v.res.y + jj) * v.res.x + ii
                                if !valid[u] { continue }
                                for c in 0 ..< 3 { for q in 0 ..< 4 { sum[c][q] += v.data[c][u * 4 + q] } }
                                cnt += 1
                            }
                        }
                    }
                    if cnt == 0 { continue }
                    for c in 0 ..< 3 { for q in 0 ..< 4 { v.data[c][idx * 4 + q] = sum[c][q] / f32(cnt) } }
                    next[idx] = true
                    changed = true
                }
            }
        }
        copy(valid, next)
        if !changed { break }
    }
    for idx in 0 ..< n {
        if valid[idx] { continue }
        for c in 0 ..< 3 { for q in 0 ..< 4 { v.data[c][idx * 4 + q] = 0 } }
    }
}

// Bake key: the triangles (order-free), materials, bounds and lighting.
r3d_irradiance_source_hash :: proc(m: ^R3D_Tri_Mesh, bmin, bmax: [3]f32, voxel: f32, env: ^R3D_Bake_Env, rays := R3D_IRRADIANCE_RAYS, bounces := 2) -> u64 {
    params := [?]f32{bmin.x, bmin.y, bmin.z, bmax.x, bmax.y, bmax.z, voxel, f32(rays), f32(bounces),
        env.sun_dir.x, env.sun_dir.y, env.sun_dir.z, env.sun_color.x, env.sun_color.y, env.sun_color.z,
        env.amb_up.x, env.amb_up.y, env.amb_up.z, env.amb_down.x, env.amb_down.y, env.amb_down.z}
    h := hash.fnv64a(slice.to_bytes(params[:]), u64(R3D_IRRADIANCE_BAKE_VERSION) * 0x100000001b3)
    if len(env.albedo) > 0 { h = hash.fnv64a(slice.to_bytes(env.albedo), h) }
    if len(env.lights) > 0 { h = hash.fnv64a(slice.to_bytes(env.lights), h) }
    if env.skyvis != nil { h = hash.fnv64a(env.skyvis.data, h) }
    if len(env.emissive) > 0 { h = hash.fnv64a(slice.to_bytes(env.emissive), h) }
    acc: u64
    for &t in m.tris {
        p := [10]f32{t.a.x, t.a.y, t.a.z, t.b.x, t.b.y, t.b.z, t.c.x, t.c.y, t.c.z, f32(t.mask)}
        acc += hash.fnv64a(slice.to_bytes(p[:]))
    }
    return h ~ acc
}

r3d_irradiance_save :: proc(v: ^R3D_Irradiance_Volume, source: u64, path: string) -> bool {
    buf := make([dynamic]u8, context.temp_allocator)
    hd := [5]u32{R3D_IRRADIANCE_BAKE_MAGIC, R3D_IRRADIANCE_BAKE_VERSION, u32(v.res.x), u32(v.res.y), u32(v.res.z)}
    fl := [4]f32{v.voxel, v.origin.x, v.origin.y, v.origin.z}
    src := source
    append(&buf, ..slice.to_bytes(hd[:]))
    append(&buf, ..slice.to_bytes(fl[:]))
    append(&buf, ..slice.bytes_from_ptr(&src, 8))
    for c in 0 ..< 3 { append(&buf, ..slice.to_bytes(v.data[c])) }
    return os.write_entire_file(path, buf[:]) == nil
}

r3d_irradiance_load :: proc(path: string, source: u64) -> (v: R3D_Irradiance_Volume, ok: bool) {
    data, err := os.read_entire_file_from_path(path, context.temp_allocator)
    HEAD :: 20 + 16 + 8
    if err != nil || len(data) < HEAD { return }
    hd := (^[5]u32)(raw_data(data))^
    fl := (^[4]f32)(raw_data(data[20:]))^
    src := (^u64)(raw_data(data[36:]))^
    if hd[0] != R3D_IRRADIANCE_BAKE_MAGIC || hd[1] != R3D_IRRADIANCE_BAKE_VERSION || src != source { return }
    v.res = {int(hd[2]), int(hd[3]), int(hd[4])}
    n := v.res.x * v.res.y * v.res.z * 4
    if n <= 0 || len(data) != HEAD + 3 * n * 4 { return {}, false }
    v.voxel = fl[0]
    v.origin = {fl[1], fl[2], fl[3]}
    for c in 0 ..< 3 {
        v.data[c] = make([]f32, n)
        copy(slice.to_bytes(v.data[c]), data[HEAD + c * n * 4:][:n * 4])
    }
    return v, true
}
