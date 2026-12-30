package voidengine

// ============================================================================
// gltf.odin — static glTF mesh loading (v1) via vendor:cgltf.
//
// Scope: .gltf/.glb, triangle primitives, POSITION/NORMAL/TEXCOORD_0 +
// indices. Materials reduce to baseColorFactor tints. Node transforms ARE
// flattened into world space (Blender exports every object as a node with
// TRS — without this, parts collapse onto the origin). Texture paths and
// skins/animations come later. glTF is right-handed Y-up like the engine.
// ============================================================================

import "core:strings"
import "core:math"
import "core:math/linalg"
import "vendor:cgltf"

R3D_Gltf_Mesh :: struct {
    name: string,
    data: R3D_Mesh_Data,
    tint: linalg.Vector4f32, // material baseColorFactor (white if absent)
}

R3D_Gltf_Model :: struct {
    meshes: [dynamic]R3D_Gltf_Mesh,
}

// Load a glTF file into engine mesh data. Caller destroys with
// r3d_gltf_destroy (and uploads via gl3d/vk3d_upload_mesh first if desired).
r3d_gltf_load :: proc(path: string, allocator := context.allocator) -> (model: R3D_Gltf_Model, ok: bool) {
    context.allocator = allocator
    model.meshes = make([dynamic]R3D_Gltf_Mesh)

    opts: cgltf.options
    opts.file = asset_cgltf_file_options()
    data, res := cgltf.parse_file(opts, strings.clone_to_cstring(path, context.temp_allocator))
    if res != .success { return model, false }
    defer cgltf.free(data)

    if cgltf.load_buffers(opts, data, strings.clone_to_cstring(path, context.temp_allocator)) != .success {
        return model, false
    }
    if cgltf.validate(data) != .success { return model, false }

    if data.scene != nil {
        for n in data.scene.nodes {
            gltf_walk_node(&model, n, linalg.MATRIX4F32_IDENTITY)
        }
    } else if len(data.scenes) > 0 {
        for n in data.scenes[0].nodes {
            gltf_walk_node(&model, n, linalg.MATRIX4F32_IDENTITY)
        }
    } else {
        // no scene graph: every mesh at identity
        for m in data.meshes {
            for &p in m.primitives {
                if p.type != .triangles { continue }
                name := m.name != nil ? string(m.name) : ""
                gm := gltf_load_primitive(name, &p)
                if len(gm.data.vertices) == 0 { continue }
                append(&model.meshes, gm)
            }
        }
    }
    if len(model.meshes) == 0 { return model, false }
    return model, true
}

r3d_gltf_destroy :: proc(model: ^R3D_Gltf_Model) {
    for &m in model.meshes {
        r3d_mesh_data_destroy(&m.data)
        delete(m.name)
    }
    delete(model.meshes)
    model.meshes = nil
}

// ----------------------------------------------------------------------------
// animations (v2): per-node rotation/translation keyframe channels.
// Rigid-part (node) animation — the parts stay solid, the joints rotate.
// ----------------------------------------------------------------------------

R3D_Gltf_Anim_Channel :: struct {
    node_name:   string,
    is_rotation: bool,    // true = quaternion keys, false = vec3 translation keys
    times:       []f32,
    values:      []f32,   // 4 floats/key (rotation) or 3/key (translation)
    step:        bool,    // hold each key until the next one (STEP) instead of blending
}

R3D_Gltf_Anim :: struct {
    name:     string,
    duration: f32,
    channels: [dynamic]R3D_Gltf_Anim_Channel,
}

// Load all animation clips from a glTF file. Independent of r3d_gltf_load so
// animation-only files work. Caller frees with r3d_gltf_anims_destroy.
r3d_gltf_load_anims :: proc(path: string, allocator := context.allocator) -> (anims: []R3D_Gltf_Anim, ok: bool) {
    context.allocator = allocator

    opts: cgltf.options
    opts.file = asset_cgltf_file_options()
    data, res := cgltf.parse_file(opts, strings.clone_to_cstring(path, context.temp_allocator))
    if res != .success { return nil, false }
    defer cgltf.free(data)
    if cgltf.load_buffers(opts, data, strings.clone_to_cstring(path, context.temp_allocator)) != .success {
        return nil, false
    }
    if cgltf.validate(data) != .success { return nil, false } // accessors stay inside their buffers
    if len(data.animations) == 0 { return nil, false }

    out := make([dynamic]R3D_Gltf_Anim)
    for &a in data.animations {
        anim := R3D_Gltf_Anim{
            name = a.name != nil ? strings.clone(string(a.name)) : "anim",
            channels = make([dynamic]R3D_Gltf_Anim_Channel),
        }
        for &ch in a.channels {
            if ch.target_node == nil || ch.sampler == nil { continue }
            if ch.target_path != .rotation && ch.target_path != .translation { continue }
            is_rot := ch.target_path == .rotation
            nkey := int(ch.sampler.input.count)
            stride := is_rot ? 4 : 3
            cubic := ch.sampler.interpolation == .cubic_spline
            per_key := cubic ? 3 : 1 // in-tangent, value, out-tangent
            if nkey == 0 || int(ch.sampler.output.count) < nkey * per_key { continue }

            c := R3D_Gltf_Anim_Channel{
                node_name   = ch.target_node.name != nil ? strings.clone(string(ch.target_node.name)) : "",
                is_rotation = is_rot,
                times       = make([]f32, nkey),
                values      = make([]f32, nkey * per_key * stride),
                step        = ch.sampler.interpolation == .step,
            }
            if cgltf.accessor_unpack_floats(ch.sampler.input, raw_data(c.times), uint(nkey)) == 0 {
                delete(c.times); delete(c.values); delete(c.node_name)
                continue
            }
            if cgltf.accessor_unpack_floats(ch.sampler.output, raw_data(c.values), uint(len(c.values))) == 0 {
                delete(c.times); delete(c.values); delete(c.node_name)
                continue
            }
            if cubic { // the keys themselves, blended linearly; the tangents are not used
                keys := make([]f32, nkey * stride)
                for k in 0 ..< nkey { copy(keys[k * stride:][:stride], c.values[(k * 3 + 1) * stride:][:stride]) }
                delete(c.values)
                c.values = keys
            }
            if nkey > 0 && c.times[nkey - 1] > anim.duration {
                anim.duration = c.times[nkey - 1]
            }
            append(&anim.channels, c)
        }
        append(&out, anim)
    }
    if len(out) == 0 { delete(out); return nil, false }
    return out[:], true
}

r3d_gltf_anims_destroy :: proc(anims: []R3D_Gltf_Anim) {
    for &a in anims {
        for &c in a.channels {
            delete(c.node_name)
            delete(c.times)
            delete(c.values)
        }
        delete(a.channels)
        delete(a.name)
    }
    delete(anims)
}

// Sample a channel at time t (seconds, clamped to the clip). Linear interp, or
// held keys (`step`); rotations are nlerp'd quaternions (rigid parts, no slerp
// needed at 24+fps keys).
r3d_gltf_channel_sample :: proc(c: ^R3D_Gltf_Anim_Channel, t: f32) -> (v: [4]f32) {
    n := len(c.times)
    if n == 0 { return {0, 0, 0, 1} }
    stride := c.is_rotation ? 4 : 3
    tt := clamp(t, c.times[0], c.times[n - 1])
    // find the keyframe window
    i := 0
    for i < n - 2 && c.times[i + 1] < tt { i += 1 }
    j := min(i + 1, n - 1) // one key: held
    t0, t1 := c.times[i], c.times[j]
    span := max(t1 - t0, 1e-6)
    f := clamp((tt - t0) / span, 0, 1)
    if c.step { f = f < 1 ? 0 : 1 }
    a, b := c.values[i * stride:][:stride], c.values[j * stride:][:stride]
    side: f32 = 1
    if c.is_rotation && a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3] < 0 { side = -1 } // q and -q are one rotation: the short way
    for k in 0 ..< stride { v[k] = a[k] + (b[k] * side - a[k]) * f }
    if c.is_rotation {
        // nlerp: normalize the blend
        q := linalg.Vector4f32{v[0], v[1], v[2], v[3]}
        if linalg.length2(q) < 1e-12 { return {0, 0, 0, 1} }
        q = linalg.normalize(q)
        v = {q.x, q.y, q.z, q.w}
    }
    return v
}

@(private)
gltf_walk_node :: proc(model: ^R3D_Gltf_Model, n: ^cgltf.node, parent: linalg.Matrix4f32) {
    local16: [16]f32
    cgltf.node_transform_local(n, raw_data(local16[:]))
    local := transmute(linalg.Matrix4f32)local16
    world := parent * local

    if n.mesh != nil {
        for &p in n.mesh.primitives {
            if p.type != .triangles { continue }
            name: string
            if n.name != nil {
                name = string(n.name)
            } else if n.mesh.name != nil {
                name = string(n.mesh.name)
            }
            gm := gltf_load_primitive(name, &p)
            if len(gm.data.vertices) == 0 { delete(gm.name); continue }
            gltf_apply_transform(&gm.data, world)
            append(&model.meshes, gm)
        }
    }
    for c in n.children {
        gltf_walk_node(model, c, world)
    }
}

@(private)
gltf_apply_transform :: proc(d: ^R3D_Mesh_Data, m: linalg.Matrix4f32) {
    nm := gltf_normal_matrix(linalg.Matrix3f32(m))
    for &v in d.vertices {
        p := m * linalg.Vector4f32{v.pos.x, v.pos.y, v.pos.z, 1}
        v.pos = p.xyz / p.w
        v.normal = r3d_normal_or_up(nm * v.normal)
    }
}

// Turns normals along with a surface that moves by `m`: m itself for a rotation
// with one scale, else its inverse transpose (up to a positive factor), which
// keeps them square to the surface under uneven scale and shear.
@(private="file")
gltf_normal_matrix :: proc(m: linalg.Matrix3f32) -> linalg.Matrix3f32 {
    x, y, z := m[0], m[1], m[2]
    xx, yy, zz := linalg.dot(x, x), linalg.dot(y, y), linalg.dot(z, z)
    big := max(xx, yy, zz)
    skew := max(abs(linalg.dot(x, y)), abs(linalg.dot(y, z)), abs(linalg.dot(z, x)))
    if big - min(xx, yy, zz) <= 1e-5 * big && skew <= 1e-5 * big { return m }
    s := 1 / math.sqrt(big) // so that the products stay in range
    x, y, z = x * s, y * s, z * s
    a, b, c := linalg.cross(y, z), linalg.cross(z, x), linalg.cross(x, y)
    if linalg.dot(x, a) < 0 { a, b, c = -a, -b, -c } // mirrored
    return {
        a.x, b.x, c.x,
        a.y, b.y, c.y,
        a.z, b.z, c.z,
    }
}

@(private)
gltf_load_primitive :: proc(mesh_name: string, p: ^cgltf.primitive) -> (gm: R3D_Gltf_Mesh) {
    gm.name = strings.clone(mesh_name)
    gm.tint = {1, 1, 1, 1}
    if p.material != nil && p.material.has_pbr_metallic_roughness {
        c := p.material.pbr_metallic_roughness.base_color_factor
        gm.tint = {c[0], c[1], c[2], c[3]}
    }

    // locate attribute accessors
    pos_acc, nrm_acc, uv_acc: ^cgltf.accessor
    for a in p.attributes {
        #partial switch a.type {
        case .position: pos_acc = a.data
        case .normal:   nrm_acc = a.data
        case .texcoord: if a.index == 0 { uv_acc = a.data }
        }
    }
    if pos_acc == nil { return }
    n := int(pos_acc.count)

    positions := make([]f32, n * 3)
    defer delete(positions)
    if cgltf.accessor_unpack_floats(pos_acc, raw_data(positions), uint(n * 3)) == 0 { return }

    normals: []f32
    if nrm_acc != nil {
        normals = make([]f32, n * 3)
        _ = cgltf.accessor_unpack_floats(nrm_acc, raw_data(normals), uint(n * 3))
    }
    defer if normals != nil { delete(normals) }

    uvs: []f32
    if uv_acc != nil {
        uvs = make([]f32, n * 2)
        _ = cgltf.accessor_unpack_floats(uv_acc, raw_data(uvs), uint(n * 2))
    }
    defer if uvs != nil { delete(uvs) }

    gm.data.vertices = make([dynamic]R3D_Vertex, 0, n)
    for i in 0 ..< n {
        v := R3D_Vertex{
            pos    = {positions[i * 3], positions[i * 3 + 1], positions[i * 3 + 2]},
            normal = {0, 1, 0},
            uv     = {0, 0},
        }
        if normals != nil {
            v.normal = {normals[i * 3], normals[i * 3 + 1], normals[i * 3 + 2]}
        }
        if uvs != nil {
            // glTF uv origin is top-left; engine textures (stb) are top-left too,
            // so v passes through unflipped.
            v.uv = {uvs[i * 2], uvs[i * 2 + 1]}
        }
        append(&gm.data.vertices, v)
    }

    // indices (unpack to u32 regardless of source component size)
    if p.indices != nil {
        count := int(p.indices.count)
        gm.data.indices = make([dynamic]u32, 0, count)
        raw := make([]u32, count)
        defer delete(raw)
        got := cgltf.accessor_unpack_indices(p.indices, raw_data(raw), 4, uint(count))
        for i in 0 ..< int(got) { append(&gm.data.indices, raw[i]) }
    } else {
        // non-indexed: sequential
        gm.data.indices = make([dynamic]u32, 0, n)
        for i in 0 ..< n { append(&gm.data.indices, u32(i)) }
    }

    // fallback: flat-shade compute normals when the file ships none
    if normals == nil {
        gltf_compute_flat_normals(&gm.data)
    }
    return
}

@(private)
gltf_compute_flat_normals :: proc(d: ^R3D_Mesh_Data) {
    for &v in d.vertices { v.normal = {} }
    // accumulate face normals onto vertices (smooth where indices are shared)
    for i := 0; i + 2 < len(d.indices); i += 3 {
        i0 := d.indices[i]
        i1 := d.indices[i + 1]
        i2 := d.indices[i + 2]
        a := d.vertices[i0].pos
        b := d.vertices[i1].pos
        c := d.vertices[i2].pos
        n := linalg.normalize0(linalg.cross(b - a, c - a)) // zero for a face without area
        d.vertices[i0].normal += n
        d.vertices[i1].normal += n
        d.vertices[i2].normal += n
    }
    for &v in d.vertices {
        v.normal = r3d_normal_or_up(v.normal)
    }
}
