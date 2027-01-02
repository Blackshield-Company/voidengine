package voidengine

// Local reflection probes (box probes) for interiors: a small cube map of the
// radiance around a capture point, traced on the CPU against a building's
// triangles with the same lighting as the baked bounce volume
// (r3d_bake_radiance: sun through the openings, sky ambient occluded by the
// sky visibility, the building's own lights, the bounce volume). Rays that
// leave the building (door, windows) store coverage 0, so after the GPU
// prefilter (gl3d_env_set_reflection_probe) a texel's alpha is the share of
// the lobe that hit a surface and the shader lets the global sky reflection
// through for the rest:
//
//   spec = probe.rgb * intensity + (1 - probe.a) * sky_spec
//
// Each probe has a box in its own (model) space: the influence (weight 1
// inside, fading to 0 over `fade` metres outside the faces, so the walls on
// them get the full probe) and the parallax proxy. A reflection ray from a shaded point is intersected with the box and
// the probe is sampled toward that hit from the capture point (Lagarde and
// Zanuttini 2012), so the walls reflect where they are, not as if at
// infinity. All directions and positions are in the probe's space: place it
// in the world with a rigid model matrix.
//
// Faces follow the GL cube-map layout: face f, texel (i, j) looks along
// r3d_cube_dir(f, (i + 0.5) / size, (j + 0.5) / size), row j uploaded j-th.

import "core:hash"
import "core:math/linalg"
import "core:os"
import "core:slice"

R3D_REFPROBE_SIZE :: 64
R3D_REFPROBE_MAGIC :: u32(0x50464552) // "REFP"
R3D_REFPROBE_VERSION :: u32(2)

R3D_Reflection_Probe :: struct {
    size:    int,
    center:  [3]f32,   // capture point (probe space)
    box_min: [3]f32,   // influence and parallax box (probe space)
    box_max: [3]f32,
    data:    [6][]f32, // per face, size * size RGBA: rgb radiance (renderer units), a = surface coverage (0 = sky)
}

r3d_refprobe_destroy :: proc(p: ^R3D_Reflection_Probe) {
    for f in 0 ..< 6 { delete(p.data[f]) }
    p^ = {}
}

// Direction (not normalised) of cube face `face` at (s, t) in [0, 1]^2, the
// GL convention (+x, -x, +y, -y, +z, -z).
r3d_cube_dir :: proc "contextless" (face: int, s, t: f32) -> [3]f32 {
    sc, tc := s * 2 - 1, t * 2 - 1
    switch face {
    case 0: return {1, -tc, -sc}
    case 1: return {-1, -tc, sc}
    case 2: return {sc, 1, tc}
    case 3: return {sc, -1, -tc}
    case 4: return {sc, -tc, 1}
    }
    return {-sc, -tc, -1}
}

// Influence weight of a point p (probe space): 1 inside the box (the walls
// on its faces included), falling to 0 at `fade` metres outside it.
r3d_refprobe_weight :: proc "contextless" (p, bmin, bmax: [3]f32, fade: f32) -> f32 {
    inside := linalg.min(p - bmin, bmax - p)
    m := min(inside.x, inside.y, inside.z)
    return min(max(1 + m / max(fade, 1e-3), 0), 1)
}

// Parallax-corrected lookup direction for a reflection ray from p along d
// (probe space): where the ray leaves the box, seen from the capture point.
// The CPU mirror of env_refprobe (gl3d_env.odin).
r3d_refprobe_box_dir :: proc "contextless" (p, d, bmin, bmax, center: [3]f32) -> [3]f32 {
    far := [3]f32{
        d.x > 0 ? (bmax.x - p.x) / d.x : (d.x < 0 ? (bmin.x - p.x) / d.x : 1e30),
        d.y > 0 ? (bmax.y - p.y) / d.y : (d.y < 0 ? (bmin.y - p.y) / d.y : 1e30),
        d.z > 0 ? (bmax.z - p.z) / d.z : (d.z < 0 ? (bmin.z - p.z) / d.z : 1e30),
    }
    t := max(min(far.x, far.y, far.z), 0)
    return p + d * t - center
}

@(private="file")
Refprobe_Job :: struct {
    mesh:    ^R3D_Tri_Mesh,
    env:     ^R3D_Bake_Env,
    bounce:  ^R3D_Irradiance_Volume,
    probe:   ^R3D_Reflection_Probe,
    samples: int, // per axis per texel
    far:     f32,
}

@(private="file")
refprobe_body :: proc(user: rawptr, start, end: int) {
    j := (^Refprobe_Job)(user)
    p := j.probe
    n := p.size
    S := j.samples
    inv := 1 / f32(S * S)
    for row in start ..< end {
        f := row / n
        jj := row % n
        for i in 0 ..< n {
            sum: [4]f32
            for sy in 0 ..< S {
                for sx in 0 ..< S {
                    s := (f32(i) + (f32(sx) + 0.5) / f32(S)) / f32(n)
                    t := (f32(jj) + (f32(sy) + 0.5) / f32(S)) / f32(n)
                    d := linalg.normalize(r3d_cube_dir(f, s, t))
                    th, tri, back, hit := r3d_tri_mesh_raycast(j.mesh, p.center, d, j.far)
                    if !hit { continue } // out through the door or a window: the sky shows
                    tr := &j.mesh.tris[tri]
                    // single-sided surfaces seen from behind (a roof modelled
                    // facing out) still block the sky: shade their inner side
                    n := back ? -tr.n : tr.n
                    rad := r3d_bake_radiance(j.mesh, j.env, j.bounce, j.far, p.center + d * th, n, tr.mask)
                    sum += {rad.x, rad.y, rad.z, 1}
                }
            }
            k := (jj * n + i) * 4
            for c in 0 ..< 4 { p.data[f][k + c] = sum[c] * inv }
        }
    }
}

// Trace a probe at `center` (the mesh's space) with the bake lighting `env`
// and optional bounce volume; samples x samples rays per texel. js spreads the
// rows over the job workers (nil: serial).
r3d_refprobe_bake :: proc(js: ^Job_System, m: ^R3D_Tri_Mesh, env: ^R3D_Bake_Env, bounce: ^R3D_Irradiance_Volume, center, box_min, box_max: [3]f32, size := R3D_REFPROBE_SIZE, samples := 2) -> (p: R3D_Reflection_Probe) {
    p.size = max(size, 1)
    p.center = center
    p.box_min = box_min
    p.box_max = box_max
    for f in 0 ..< 6 { p.data[f] = make([]f32, p.size * p.size * 4) }
    job := Refprobe_Job{mesh = m, env = env, bounce = bounce, probe = &p, samples = max(samples, 1),
        far = linalg.length(m.bmax - m.bmin) + linalg.length(box_max - box_min) + 1}
    jobs_parallel_for(js, 6 * p.size, 4, &job, refprobe_body)
    return
}

// Bake key: the irradiance key of the lighting (r3d_irradiance_source_hash,
// which covers the mesh, materials and lights), the bounce volume and the
// probe's own parameters.
r3d_refprobe_source_hash :: proc(lighting: u64, bounce: ^R3D_Irradiance_Volume, center, box_min, box_max: [3]f32, size := R3D_REFPROBE_SIZE, samples := 2) -> u64 {
    params := [?]f32{center.x, center.y, center.z, box_min.x, box_min.y, box_min.z, box_max.x, box_max.y, box_max.z, f32(size), f32(samples)}
    h := hash.fnv64a(slice.to_bytes(params[:]), u64(R3D_REFPROBE_VERSION) * 0x100000001b3 ~ lighting)
    if bounce != nil {
        for c in 0 ..< 3 { h = hash.fnv64a(slice.to_bytes(bounce.data[c]), h) }
    }
    return h
}

r3d_refprobe_save :: proc(p: ^R3D_Reflection_Probe, source: u64, path: string) -> bool {
    buf := make([dynamic]u8, context.temp_allocator)
    hd := [3]u32{R3D_REFPROBE_MAGIC, R3D_REFPROBE_VERSION, u32(p.size)}
    fl := [9]f32{p.center.x, p.center.y, p.center.z, p.box_min.x, p.box_min.y, p.box_min.z, p.box_max.x, p.box_max.y, p.box_max.z}
    src := source
    append(&buf, ..slice.to_bytes(hd[:]))
    append(&buf, ..slice.to_bytes(fl[:]))
    append(&buf, ..slice.bytes_from_ptr(&src, 8))
    for f in 0 ..< 6 { append(&buf, ..slice.to_bytes(p.data[f])) }
    return os.write_entire_file(path, buf[:]) == nil
}

r3d_refprobe_load :: proc(path: string, source: u64) -> (p: R3D_Reflection_Probe, ok: bool) {
    data, err := os.read_entire_file_from_path(path, context.temp_allocator)
    HEAD :: 12 + 36 + 8
    if err != nil || len(data) < HEAD { return }
    hd := (^[3]u32)(raw_data(data))^
    fl := (^[9]f32)(raw_data(data[12:]))^
    src := (^u64)(raw_data(data[48:]))^
    if hd[0] != R3D_REFPROBE_MAGIC || hd[1] != R3D_REFPROBE_VERSION || src != source { return }
    p.size = int(hd[2])
    n := p.size * p.size * 4
    if n <= 0 || len(data) != HEAD + 6 * n * 4 { return {}, false }
    p.center = {fl[0], fl[1], fl[2]}
    p.box_min = {fl[3], fl[4], fl[5]}
    p.box_max = {fl[6], fl[7], fl[8]}
    for f in 0 ..< 6 {
        p.data[f] = make([]f32, n)
        copy(slice.to_bytes(p.data[f]), data[HEAD + f * n * 4:][:n * 4])
    }
    return p, true
}

// Mean coverage of a probe (share of directions that hit a surface): 0 for an
// open field, near 1 in a closed room.
r3d_refprobe_coverage :: proc(p: ^R3D_Reflection_Probe) -> f32 {
    sum: f64
    cnt := 0
    for f in 0 ..< 6 {
        for k := 3; k < len(p.data[f]); k += 4 { sum += f64(p.data[f][k]); cnt += 1 }
    }
    return cnt > 0 ? f32(sum / f64(cnt)) : 0
}

// ---------------------------------------------------------------------------
// Live probes and blending (gl3d_refprobe.odin captures them on the GPU)

// Influence box of a probe, world space (live probes are placed unrotated).
R3D_Refprobe_Box :: struct {
    box_min, box_max: [3]f32,
    fade:             f32,
}

// Time-sliced capture order for live probes: one cube face per due frame,
// faces 0..5 of a slot, then the next slot. interval: frames between faces
// (1: every frame, a full cube in 6 frames); 0 stops capturing.
R3D_Refprobe_Schedule :: struct {
    count:    int, // live slots (0 ..< count)
    interval: int,
    frame:    int,
    slot:     int,
    face:     int,
}

// Advance one frame: the slot and face to capture, due false when none is.
r3d_refprobe_schedule_next :: proc "contextless" (s: ^R3D_Refprobe_Schedule) -> (slot, face: int, due: bool) {
    s.frame += 1
    if s.count <= 0 || s.interval <= 0 { return }
    if (s.frame - 1) % s.interval != 0 { return }
    if s.slot >= s.count { s.slot, s.face = 0, 0 }
    slot, face, due = s.slot, s.face, true
    s.face += 1
    if s.face == 6 { s.face = 0; s.slot = (s.slot + 1) % s.count }
    return
}


// How the env lighting blends the probes at world point p (the CPU mirror of
// env_light): each probe weighs its influence; when they add up past 1 they
// are normalised, otherwise the rest is the global sky reflection.
// weights[k] gets the share of probe k; returns the share of the sky.
r3d_refprobe_blend :: proc "contextless" (p: [3]f32, boxes: []R3D_Refprobe_Box, weights: []f32) -> (sky: f32) {
    sum: f32
    for b, k in boxes {
        w := r3d_refprobe_weight(p, b.box_min, b.box_max, b.fade)
        if k < len(weights) { weights[k] = w }
        sum += w
    }
    if sum > 1 {
        for k in 0 ..< min(len(boxes), len(weights)) { weights[k] /= sum }
        return 0
    }
    return 1 - sum
}

// Pick up to len(out) probes for the GPU slots at point p (the camera):
// highest influence first, then the nearest box centre, then the lowest
// index. Returns how many were picked.
r3d_refprobe_select :: proc(boxes: []R3D_Refprobe_Box, p: [3]f32, out: []int) -> int {
    Cand :: struct { k: int, w, d: f32 }
    c := make([]Cand, len(boxes), context.temp_allocator)
    for b, k in boxes {
        c[k] = {k, r3d_refprobe_weight(p, b.box_min, b.box_max, b.fade), linalg.length((b.box_min + b.box_max) * 0.5 - p)}
    }
    slice.sort_by(c, proc(a, b: Cand) -> bool {
        if a.w != b.w { return a.w > b.w }
        if a.d != b.d { return a.d < b.d }
        return a.k < b.k
    })
    n := min(len(out), len(c))
    for i in 0 ..< n { out[i] = c[i].k }
    return n
}
