package voidengine

// ============================================================================
// morph3d — blend shapes (glTF morph targets) on R3D_Model primitives.
//
// A primitive may carry morph targets: per-vertex position deltas and
// (optionally) normal deltas, named from the mesh's extras.targetNames when
// the file has them. The morphed vertex is
//
//     pos    = base.pos    + sum_i w_i * target_i.pos[v]
//     normal = normalize(base.normal + sum_i w_i * target_i.normal[v])
//
// and skinning runs on the morphed vertex (glTF order: morph, then skin).
// Weights live on the pose (R3D_Model_Pose.weights, one list per primitive,
// filled from the mesh's default weights), so many characters can share
// one model and one upload. Clips carry "weights" channels as
// R3D_Morph_Track (one value per target per key), sampled by
// r3d_model_sample_weights into the pose.
//
// The GL path (gl3d_pbr.odin) uploads the deltas into a float texture
// buffer and applies up to R3D_MORPH_MAX_ACTIVE targets per draw in the
// vertex shader; r3d_morph_apply is the CPU reference of that shader code.
// ============================================================================

import "core:math/linalg"
import "core:strings"

// Targets the GPU path applies per draw: the largest weights win.
R3D_MORPH_MAX_ACTIVE :: 8

R3D_Morph_Target :: struct {
    name:   string,
    pos:    [][3]f32, // one delta per vertex
    normal: [][3]f32, // empty when the target moves positions only
}

// One glTF "weights" channel: `count` values per key (one per target of the
// node's mesh); cubic keys hold {in_tangent, value, out_tangent} blocks.
R3D_Morph_Track :: struct {
    node:   int,
    interp: R3D_Anim_Interp,
    count:  int,
    times:  []f32,
    values: []f32,
}

r3d_morph_target_destroy :: proc(t: ^R3D_Morph_Target) {
    delete(t.name)
    delete(t.pos)
    delete(t.normal)
    t^ = {}
}

// Index of the target called `name` on primitive p (-1 = none).
r3d_morph_target_index :: proc(p: ^R3D_Model_Prim, name: string) -> int {
    for &t, i in p.targets { if t.name == name { return i } }
    return -1
}

// Add a target to a primitive (procedural meshes; the loader fills them from
// files). Copies the deltas; normal may be nil. Returns its index.
r3d_morph_add_target :: proc(p: ^R3D_Model_Prim, name: string, pos: [][3]f32, normal: [][3]f32 = nil) -> int {
    assert(len(pos) == len(p.vertices))
    t := R3D_Morph_Target{name = strings.clone(name)}
    t.pos = make([][3]f32, len(pos))
    copy(t.pos, pos)
    if normal != nil {
        assert(len(normal) == len(p.vertices))
        t.normal = make([][3]f32, len(normal))
        copy(t.normal, normal)
    }
    append(&p.targets, t)
    append(&p.weights, 0)
    return len(p.targets) - 1
}

// CPU reference of the shader: write the morphed vertices of p with `weights`
// (one per target; missing ones count as 0) into out (len = vertex count).
// Skin data, uvs and tangents are copied unchanged.
r3d_morph_apply :: proc(p: ^R3D_Model_Prim, weights: []f32, out: []R3D_Skin_Vertex) {
    n := len(p.vertices)
    assert(len(out) >= n)
    copy(out[:n], p.vertices[:])
    for &t, i in p.targets {
        if i >= len(weights) { break }
        w := weights[i]
        if w == 0 { continue }
        for v in 0 ..< n { out[v].pos += w * t.pos[v] }
        if len(t.normal) == n {
            for v in 0 ..< n { out[v].normal += w * t.normal[v] }
        }
    }
    for v in 0 ..< n {
        l := linalg.length(out[v].normal)
        if l > 1e-8 { out[v].normal /= l }
    }
}

// The targets one draw applies: the up to R3D_MORPH_MAX_ACTIVE largest
// non-zero weights (|w| > 1e-4), largest first.
r3d_morph_active :: proc(weights: []f32) -> (idx: [R3D_MORPH_MAX_ACTIVE]i32, w: [R3D_MORPH_MAX_ACTIVE]f32, n: int) {
    for wi, i in weights {
        if abs(wi) <= 1e-4 { continue }
        // insertion into the sorted list (by |w|, descending)
        k := n
        if n == R3D_MORPH_MAX_ACTIVE {
            if abs(wi) <= abs(w[n - 1]) { continue }
            k = n - 1
        } else {
            n += 1
        }
        for k > 0 && abs(w[k - 1]) < abs(wi) {
            w[k], idx[k] = w[k - 1], idx[k - 1]
            k -= 1
        }
        w[k], idx[k] = wi, i32(i)
    }
    return
}

r3d_morph_track_destroy :: proc(tr: ^R3D_Morph_Track) {
    delete(tr.times)
    delete(tr.values)
    tr^ = {}
}

// Sample a weights track at time t (clamped to its keys) into out[:count].
r3d_morph_track_sample :: proc(tr: ^R3D_Morph_Track, t: f32, out: []f32) {
    c := min(tr.count, len(out))
    nk := len(tr.times)
    if nk == 0 || c == 0 { return }
    stride := tr.interp == .Cubic ? tr.count * 3 : tr.count
    val :: proc(tr: ^R3D_Morph_Track, k, i, stride: int) -> f32 {
        base := k * stride + (tr.interp == .Cubic ? tr.count : 0)
        return tr.values[base + i]
    }
    if nk == 1 || t <= tr.times[0] {
        for i in 0 ..< c { out[i] = val(tr, 0, i, stride) }
        return
    }
    if t >= tr.times[nk - 1] {
        for i in 0 ..< c { out[i] = val(tr, nk - 1, i, stride) }
        return
    }
    lo, hi := 0, nk - 1
    for hi - lo > 1 {
        mid := (lo + hi) / 2
        if tr.times[mid] <= t { lo = mid } else { hi = mid }
    }
    t0, t1 := tr.times[lo], tr.times[hi]
    dt := t1 - t0
    u := dt > 0 ? (t - t0) / dt : 0
    switch tr.interp {
    case .Step:
        for i in 0 ..< c { out[i] = val(tr, lo, i, stride) }
    case .Linear:
        for i in 0 ..< c {
            a, b := val(tr, lo, i, stride), val(tr, hi, i, stride)
            out[i] = a + (b - a) * u
        }
    case .Cubic:
        // Hermite with the glTF tangents (out of key lo, in of key hi), scaled by dt
        u2 := u * u
        u3 := u2 * u
        h00 := 2 * u3 - 3 * u2 + 1
        h10 := u3 - 2 * u2 + u
        h01 := -2 * u3 + 3 * u2
        h11 := u3 - u2
        for i in 0 ..< c {
            p0 := tr.values[lo * stride + tr.count + i]
            m0 := tr.values[lo * stride + 2 * tr.count + i] * dt
            p1 := tr.values[hi * stride + tr.count + i]
            m1 := tr.values[hi * stride + i] * dt
            out[i] = h00 * p0 + h10 * m0 + h01 * p1 + h11 * m1
        }
    }
}

// Sample every weights track of `clip` at time t into the pose's weights
// (each track drives every primitive hanging off its node). Returns how many
// primitives were written.
r3d_model_sample_weights :: proc(m: ^R3D_Model, clip: ^R3D_Anim_Clip, t: f32, pose: ^R3D_Model_Pose) -> int {
    written := 0
    for &tr in clip.morphs {
        for &p, pi in m.prims {
            if p.node != tr.node || len(p.targets) == 0 || pi >= len(pose.weights) { continue }
            r3d_morph_track_sample(&tr, t, pose.weights[pi][:])
            written += 1
        }
    }
    return written
}

// Set one target's weight by name on every primitive of the pose that has it
// (prim = -1) or on one primitive. Returns how many weights changed.
r3d_model_set_weight :: proc(m: ^R3D_Model, pose: ^R3D_Model_Pose, name: string, w: f32, prim := -1) -> int {
    n := 0
    for &p, pi in m.prims {
        if prim >= 0 && pi != prim { continue }
        if pi >= len(pose.weights) { break }
        k := r3d_morph_target_index(&p, name)
        if k < 0 || k >= len(pose.weights[pi]) { continue }
        pose.weights[pi][k] = w
        n += 1
    }
    return n
}

// Weight of a named target on primitive `prim` of the pose (0 when absent).
r3d_model_get_weight :: proc(m: ^R3D_Model, pose: ^R3D_Model_Pose, name: string, prim: int) -> f32 {
    if prim < 0 || prim >= len(m.prims) || prim >= len(pose.weights) { return 0 }
    k := r3d_morph_target_index(&m.prims[prim], name)
    if k < 0 || k >= len(pose.weights[prim]) { return 0 }
    return pose.weights[prim][k]
}

// Reset the pose's weights to the meshes' default weights.
r3d_model_reset_weights :: proc(m: ^R3D_Model, pose: ^R3D_Model_Pose) {
    for &p, pi in m.prims {
        if pi >= len(pose.weights) { break }
        for i in 0 ..< len(pose.weights[pi]) { pose.weights[pi][i] = i < len(p.weights) ? p.weights[i] : 0 }
    }
}

// Interleaved delta texels the GPU path uploads for p: for target t and
// vertex v, texel (t * verts + v) * 2 is the position delta and the next one
// the normal delta (w = 0). Caller deletes.
r3d_morph_texels :: proc(p: ^R3D_Model_Prim, allocator := context.allocator) -> [][4]f32 {
    n := len(p.vertices)
    out := make([][4]f32, len(p.targets) * n * 2, allocator)
    for &t, ti in p.targets {
        for v in 0 ..< n {
            base := (ti * n + v) * 2
            d := t.pos[v]
            out[base] = {d.x, d.y, d.z, 0}
            if len(t.normal) == n {
                dn := t.normal[v]
                out[base + 1] = {dn.x, dn.y, dn.z, 0}
            }
        }
    }
    return out
}
