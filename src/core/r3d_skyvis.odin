package voidengine

// Sky-visibility volume (rendering roadmap Phase 9d): how much of the sky a
// point inside or around a building sees, baked on the CPU from its
// triangles and sampled by the env lighting to scale the sky ambient and the
// image-based light. Without it an interior gets the full sky ambient of an
// open field (the forward renderer has no other large-scale occlusion).
//
// Per voxel the bake stores the first two spherical-harmonic bands (L0, L1)
// of the escape function v(w) (1 where a ray leaves the geometry, 0 where it
// hits): s0 = mean v, s1 = mean v * w. The cosine-weighted visibility seen by
// a surface with normal n is then E(n) = s0 + 2 * dot(s1, n) (1 for an
// unoccluded upward hemisphere, clamped to [0, 1]): directional, so a wall
// facing out of a doorway stays lit while the wall facing in goes dark.
// Terrain is not part of the bake (the sky term already folds in the ground).

import "core:hash"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"

R3D_SKYVIS_RAYS :: 192
R3D_SKYVIS_BAKE_MAGIC :: u32(0x56534556) // "VESV"
R3D_SKYVIS_BAKE_VERSION :: u32(1)

R3D_Sky_Vis :: struct {
    res:    [3]int,
    voxel:  f32,    // voxel edge (m)
    origin: [3]f32, // volume-space min corner; voxel (i, j, k) centre = origin + ({i, j, k} + 0.5) * voxel
    data:   []u8,   // RGBA8 per voxel, x fastest: s0, s1.xyz + 0.5
}

r3d_skyvis_destroy :: proc(sv: ^R3D_Sky_Vis) {
    delete(sv.data)
    sv^ = {}
}

// Size of the volume (m) per axis.
r3d_skyvis_extent :: proc(sv: ^R3D_Sky_Vis) -> [3]f32 {
    return {f32(sv.res.x), f32(sv.res.y), f32(sv.res.z)} * sv.voxel
}

// Where a baked volume sits (sky visibility, irradiance): `to_uvw` takes a
// world position to the volume's 0..1 coordinates, `rot` a world direction
// into volume space. origin and extent are in volume space; `model` places
// the volume in the world (rigid).
r3d_volume_placement :: proc "contextless" (origin, extent: [3]f32, model: linalg.Matrix4f32) -> (to_uvw, rot: linalg.Matrix4f32) {
    inv := linalg.matrix4_inverse(model)
    to_uvw = linalg.matrix4_scale(1 / extent) * linalg.matrix4_translate(-origin) * inv
    rot = inv
    rot[0, 3], rot[1, 3], rot[2, 3] = 0, 0, 0
    return
}

// Closest hit of the ray o + dir * t, t in [0, max_t], through the mesh BVH.
// back: the hit triangle faces away from the ray (its normal along dir).
r3d_tri_mesh_raycast :: proc "contextless" (m: ^R3D_Tri_Mesh, o, dir: [3]f32, max_t: f32) -> (t: f32, tri: int, back: bool, hit: bool) {
    if len(m.nodes) == 0 { return }
    inv := [3]f32{1 / dir.x, 1 / dir.y, 1 / dir.z}
    t = max_t
    stack: [64]i32
    sp := 1
    stack[0] = 0
    for sp > 0 {
        sp -= 1
        ni := stack[sp]
        nd := &m.nodes[ni]
        t0 := (nd.bmin - o) * inv
        t1 := (nd.bmax - o) * inv
        lo := linalg.min(t0, t1); hi := linalg.max(t0, t1)
        tn := max(lo.x, lo.y, lo.z, 0)
        tf := min(hi.x, hi.y, hi.z, t)
        if tn > tf { continue }
        if nd.count > 0 {
            for i in nd.first ..< nd.first + nd.count {
                if tt, ok := r3d_ray_tri(o, dir, &m.tris[i]); ok && tt <= t {
                    t, tri, hit = tt, int(i), true
                }
            }
            continue
        }
        if sp + 2 > len(stack) { continue }
        stack[sp] = ni + 1; stack[sp + 1] = nd.first
        sp += 2
    }
    if hit { back = linalg.dot(m.tris[tri].n, dir) > 0 }
    return
}

// Evenly spread unit directions over the sphere (Fibonacci lattice).
r3d_sphere_dirs :: proc(n: int, allocator := context.allocator) -> [][3]f32 {
    out := make([][3]f32, n, allocator)
    ga := f32(math.PI * (3 - math.sqrt(f64(5))))
    for i in 0 ..< n {
        y := 1 - (f32(i) + 0.5) / f32(n) * 2
        r := math.sqrt(max(1 - y * y, 0))
        a := ga * f32(i)
        out[i] = {math.cos(a) * r, y, math.sin(a) * r}
    }
    return out
}

@(private="file")
Skyvis_Job :: struct {
    mesh:  ^R3D_Tri_Mesh,
    sv:    ^R3D_Sky_Vis,
    dirs:  [][3]f32,
    far:   f32,
    vals:  [][4]f32,
    valid: []bool,
}

@(private="file")
skyvis_body :: proc(user: rawptr, start, end: int) {
    j := (^Skyvis_Job)(user)
    sv := j.sv
    rays := f32(len(j.dirs))
    for k in start ..< end {
        for jj in 0 ..< sv.res.y {
            for i in 0 ..< sv.res.x {
                p := sv.origin + ([3]f32{f32(i), f32(jj), f32(k)} + 0.5) * sv.voxel
                esc, back: int
                s1: [3]f32
                for d in j.dirs {
                    _, _, bk, hit := r3d_tri_mesh_raycast(j.mesh, p, d, j.far)
                    if !hit { esc += 1; s1 += d } else if bk { back += 1 }
                }
                v := (k * sv.res.y + jj) * sv.res.x + i
                j.vals[v] = {f32(esc) / rays, s1.x / rays, s1.y / rays, s1.z / rays}
                j.valid[v] = f32(back) < 0.25 * rays
            }
        }
    }
}

// Bake over [bmin, bmax] (volume space, the mesh's space) at `voxel` metres
// (js spreads the slices over the job workers; nil: serial).
// Voxels inside solid geometry (most rays leave through back faces) take the
// average of their valid neighbours so trilinear sampling at a wall surface
// does not pull in the black of the wall's core.
r3d_skyvis_bake :: proc(m: ^R3D_Tri_Mesh, bmin, bmax: [3]f32, voxel: f32, rays := R3D_SKYVIS_RAYS, js: ^Job_System = nil) -> (sv: R3D_Sky_Vis) {
    ext := bmax - bmin
    sv.voxel = voxel
    sv.res = {max(int(math.ceil(ext.x / voxel)), 1), max(int(math.ceil(ext.y / voxel)), 1), max(int(math.ceil(ext.z / voxel)), 1)}
    sv.origin = bmin
    n := sv.res.x * sv.res.y * sv.res.z
    sv.data = make([]u8, n * 4)
    job := Skyvis_Job{mesh = m, sv = &sv, dirs = r3d_sphere_dirs(rays, context.temp_allocator),
        far = linalg.length(m.bmax - m.bmin) + linalg.length(ext) + 1,
        vals = make([][4]f32, n, context.temp_allocator), valid = make([]bool, n, context.temp_allocator)}
    jobs_parallel_for(js, sv.res.z, 1, &job, skyvis_body) // slices are independent: same result threaded or not
    vals, valid := job.vals, job.valid
    // dilate valid voxels into the solid ones (a few passes; the rest stays dark)
    next := make([]bool, n, context.temp_allocator)
    for _ in 0 ..< 4 {
        copy(next, valid)
        changed := false
        for k in 0 ..< sv.res.z {
            for j in 0 ..< sv.res.y {
                for i in 0 ..< sv.res.x {
                    v := (k * sv.res.y + j) * sv.res.x + i
                    if valid[v] { continue }
                    sum: [4]f32
                    cnt := 0
                    for dk in -1 ..= 1 {
                        for dj in -1 ..= 1 {
                            for di in -1 ..= 1 {
                                ii, jj, kk := i + di, j + dj, k + dk
                                if ii < 0 || jj < 0 || kk < 0 || ii >= sv.res.x || jj >= sv.res.y || kk >= sv.res.z { continue }
                                u := (kk * sv.res.y + jj) * sv.res.x + ii
                                if valid[u] { sum += vals[u]; cnt += 1 }
                            }
                        }
                    }
                    if cnt > 0 { vals[v] = sum / f32(cnt); next[v] = true; changed = true }
                }
            }
        }
        copy(valid, next)
        if !changed { break }
    }
    for v in 0 ..< n {
        x := valid[v] ? vals[v] : [4]f32{0, 0, 0, 0}
        sv.data[v * 4 + 0] = u8(math.clamp(x[0], 0, 1) * 255 + 0.5)
        for c in 1 ..< 4 { sv.data[v * 4 + c] = u8(math.clamp(x[c] + 0.5, 0, 1) * 255 + 0.5) }
    }
    return
}

// Visibility of the sky from point p (volume space) for a surface facing n,
// trilinear like the GPU sampler (1 outside the volume).
r3d_skyvis_eval :: proc(sv: ^R3D_Sky_Vis, p, n: [3]f32) -> f32 {
    g := (p - sv.origin) / sv.voxel - 0.5
    if g.x < -0.5 || g.y < -0.5 || g.z < -0.5 || g.x > f32(sv.res.x) - 0.5 || g.y > f32(sv.res.y) - 0.5 || g.z > f32(sv.res.z) - 0.5 { return 1 }
    i0 := [3]int{int(math.floor(g.x)), int(math.floor(g.y)), int(math.floor(g.z))}
    f := g - {f32(i0.x), f32(i0.y), f32(i0.z)}
    s: [4]f32
    for c in 0 ..< 8 {
        o := [3]int{c & 1, (c >> 1) & 1, (c >> 2) & 1}
        q := linalg.clamp(i0 + o, [3]int{0, 0, 0}, sv.res - 1)
        w := (o.x == 1 ? f.x : 1 - f.x) * (o.y == 1 ? f.y : 1 - f.y) * (o.z == 1 ? f.z : 1 - f.z)
        v := ((q.z * sv.res.y + q.y) * sv.res.x + q.x) * 4
        s += w * [4]f32{f32(sv.data[v]), f32(sv.data[v + 1]), f32(sv.data[v + 2]), f32(sv.data[v + 3])} / 255
    }
    s1 := [3]f32{s[1], s[2], s[3]} - 0.5
    return math.clamp(s[0] + 2 * linalg.dot(s1, n), 0, 1)
}

// Bake key: the triangles, bounds, voxel size and ray count.
r3d_skyvis_source_hash :: proc(m: ^R3D_Tri_Mesh, bmin, bmax: [3]f32, voxel: f32, rays := R3D_SKYVIS_RAYS) -> u64 {
    params := [8]f32{bmin.x, bmin.y, bmin.z, bmax.x, bmax.y, bmax.z, voxel, f32(rays)}
    h := hash.fnv64a(slice.to_bytes(params[:]), u64(R3D_SKYVIS_BAKE_VERSION) * 0x100000001b3)
    // the BVH build reorders triangles; hash them in a stable order (sum of
    // per-triangle hashes) so the key does not depend on the build
    acc: u64
    for &t in m.tris {
        p := [9]f32{t.a.x, t.a.y, t.a.z, t.b.x, t.b.y, t.b.z, t.c.x, t.c.y, t.c.z}
        acc += hash.fnv64a(slice.to_bytes(p[:]))
    }
    return h ~ acc
}

r3d_skyvis_save :: proc(sv: ^R3D_Sky_Vis, source: u64, path: string) -> bool {
    buf := make([dynamic]u8, context.temp_allocator)
    hd := [5]u32{R3D_SKYVIS_BAKE_MAGIC, R3D_SKYVIS_BAKE_VERSION, u32(sv.res.x), u32(sv.res.y), u32(sv.res.z)}
    fl := [4]f32{sv.voxel, sv.origin.x, sv.origin.y, sv.origin.z}
    src := source
    append(&buf, ..slice.to_bytes(hd[:]))
    append(&buf, ..slice.to_bytes(fl[:]))
    append(&buf, ..slice.bytes_from_ptr(&src, 8))
    append(&buf, ..sv.data)
    return os.write_entire_file(path, buf[:]) == nil
}

r3d_skyvis_load :: proc(path: string, source: u64) -> (sv: R3D_Sky_Vis, ok: bool) {
    data, err := os.read_entire_file_from_path(path, context.temp_allocator)
    HEAD :: 20 + 16 + 8
    if err != nil || len(data) < HEAD { return }
    hd := (^[5]u32)(raw_data(data))^
    fl := (^[4]f32)(raw_data(data[20:]))^
    src := (^u64)(raw_data(data[36:]))^
    if hd[0] != R3D_SKYVIS_BAKE_MAGIC || hd[1] != R3D_SKYVIS_BAKE_VERSION || src != source { return }
    sv.res = {int(hd[2]), int(hd[3]), int(hd[4])}
    n := sv.res.x * sv.res.y * sv.res.z * 4
    if n <= 0 || len(data) != HEAD + n { return {}, false }
    sv.voxel = fl[0]
    sv.origin = {fl[1], fl[2], fl[3]}
    sv.data = make([]u8, n)
    copy(sv.data, data[HEAD:])
    return sv, true
}
