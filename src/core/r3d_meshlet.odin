package voidengine

// ============================================================================
// r3d_meshlet: deterministic, spatially coherent meshlet packing (roadmap
// Phase 8e). A primitive's source vertices and triangle order are untouched;
// the packed mesh owns a source-vertex remap and local triangle indices for
// the later GPU frustum / occlusion culling and indirect-draw path.
//
//   mesh, ok := r3d_meshlets_build(prim.vertices[:], prim.indices[:])
//   defer r3d_meshlets_destroy(&mesh)
//
// Every source triangle occurs exactly once. Bounds include all packed
// vertices. The area-weighted geometric normal cone is conservative: a
// negative cutoff (or zero axis for degenerate/mixed geometry) disables
// backface-cone culling. No external mesh-processing dependency is needed.
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:slice"

R3D_MESHLET_MAX_VERTICES :: 64
R3D_MESHLET_MAX_TRIANGLES :: 124

R3D_Meshlet :: struct {
    vertex_offset: u32, // first source index in R3D_Meshlet_Mesh.vertex_remap
    vertex_count:  u32,
    index_offset:  u32, // first local index in R3D_Meshlet_Mesh.indices
    triangle_count: u32,
    center:        [3]f32,
    radius:        f32,
    cone_axis:     [3]f32,
    cone_cutoff:   f32, // min dot(cone_axis, triangle_normal); negative disables cone culling
}

R3D_Meshlet_Mesh :: struct {
    meshlets:     [dynamic]R3D_Meshlet,
    vertex_remap: [dynamic]u32, // meshlet-local vertex -> source vertex
    indices:      [dynamic]u32, // meshlet-local triangle indices
}

@(private="file")
R3D_Meshlet_Sort_Tri :: struct {
    code:   u32,
    offset: u32,
}

@(private="file")
R3D_Meshlet_Build :: struct {
    desc:      R3D_Meshlet,
    remap:     map[u32]u32,
    bmin, bmax: [3]f32,
}

@(private="file")
r3d_meshlet_part1by2 :: proc "contextless" (v: u32) -> u32 {
    x := v & 0x3ff
    x = (x | (x << 16)) & 0x030000ff
    x = (x | (x << 8)) & 0x0300f00f
    x = (x | (x << 4)) & 0x030c30c3
    x = (x | (x << 2)) & 0x09249249
    return x
}

@(private="file")
r3d_meshlet_morton :: proc "contextless" (p, bmin, inv_extent: [3]f32) -> u32 {
    s := (p - bmin) * inv_extent * 1023
    x := u32(min(max(int(s.x), 0), 1023))
    y := u32(min(max(int(s.y), 0), 1023))
    z := u32(min(max(int(s.z), 0), 1023))
    return r3d_meshlet_part1by2(x) | (r3d_meshlet_part1by2(y) << 1) | (r3d_meshlet_part1by2(z) << 2)
}

@(private="file")
r3d_meshlet_start :: proc(mesh: ^R3D_Meshlet_Mesh, b: ^R3D_Meshlet_Build) {
    b.desc = R3D_Meshlet{
        vertex_offset = u32(len(mesh.vertex_remap)),
        index_offset = u32(len(mesh.indices)),
    }
    b.bmin = {max(f32), max(f32), max(f32)}
    b.bmax = -b.bmin
    clear(&b.remap)
}

@(private="file")
r3d_meshlet_flush :: proc(mesh: ^R3D_Meshlet_Mesh, b: ^R3D_Meshlet_Build, vertices: []$T) {
    if b.desc.triangle_count == 0 { return }
    b.desc.center = (b.bmin + b.bmax) * 0.5
    for source in mesh.vertex_remap[b.desc.vertex_offset:][:b.desc.vertex_count] {
        b.desc.radius = max(b.desc.radius, linalg.length(vertices[source].pos - b.desc.center))
    }

    // Revisit this meshlet's triangles now that the area-weighted axis is
    // known; the minimum angle against every non-degenerate face is exact.
    cone_sum: [3]f32
    normals: [R3D_MESHLET_MAX_TRIANGLES][3]f32
    normal_count := 0
    for t in 0 ..< int(b.desc.triangle_count) {
        source: [3]u32
        for c in 0 ..< 3 {
            local := mesh.indices[int(b.desc.index_offset) + t * 3 + c]
            source[c] = mesh.vertex_remap[int(b.desc.vertex_offset + local)]
        }
        p0 := vertices[source[0]].pos
        p1 := vertices[source[1]].pos
        p2 := vertices[source[2]].pos
        cross := linalg.cross(p1 - p0, p2 - p0)
        l := linalg.length(cross)
        if l < 1e-12 { continue }
        cone_sum += cross
        normals[normal_count] = cross / l
        normal_count += 1
    }
    axis_len := linalg.length(cone_sum)
    if normal_count == 0 || axis_len < 1e-12 {
        b.desc.cone_axis = {}
        b.desc.cone_cutoff = -1
    } else {
        b.desc.cone_axis = cone_sum / axis_len
        b.desc.cone_cutoff = 1
        for n in normals[:normal_count] {
            b.desc.cone_cutoff = min(b.desc.cone_cutoff, linalg.dot(b.desc.cone_axis, n))
        }
    }
    append(&mesh.meshlets, b.desc)
}

// Pack an existing primitive into meshlets of at most 64 vertices and 124
// triangles. A Morton sort of triangle centroids gives spatially local groups
// without changing any source data. Malformed indices return ok = false.
r3d_meshlets_build :: proc(vertices: []$T, indices: []u32, allocator := context.allocator) -> (mesh: R3D_Meshlet_Mesh, ok: bool) {
    if len(indices) % 3 != 0 { return }
    for index in indices {
        if int(index) >= len(vertices) { return }
        p := vertices[index].pos
        for component in p {
            if math.is_nan(component) || math.is_inf(component) { return }
        }
    }
    mesh.meshlets = make([dynamic]R3D_Meshlet, allocator)
    mesh.vertex_remap = make([dynamic]u32, allocator)
    mesh.indices = make([dynamic]u32, allocator)
    if len(indices) == 0 { return mesh, true }

    bmin := vertices[indices[0]].pos
    bmax := bmin
    for index in indices {
        p := vertices[index].pos
        bmin = linalg.min(bmin, p)
        bmax = linalg.max(bmax, p)
    }
    extent := bmax - bmin
    inv_extent := [3]f32{
        1 / max(extent.x, 1e-12),
        1 / max(extent.y, 1e-12),
        1 / max(extent.z, 1e-12),
    }
    order := make([]R3D_Meshlet_Sort_Tri, len(indices) / 3, context.temp_allocator)
    for &tri, t in order {
        base := t * 3
        p0 := vertices[indices[base]].pos
        p1 := vertices[indices[base + 1]].pos
        p2 := vertices[indices[base + 2]].pos
        tri.code = r3d_meshlet_morton((p0 + p1 + p2) / 3, bmin, inv_extent)
        tri.offset = u32(base)
    }
    slice.sort_by(order, proc(a, b: R3D_Meshlet_Sort_Tri) -> bool {
        if a.code == b.code { return a.offset < b.offset }
        return a.code < b.code
    })

    b: R3D_Meshlet_Build
    b.remap = make(map[u32]u32, context.temp_allocator)
    r3d_meshlet_start(&mesh, &b)
    for tri in order {
        source := [3]u32{indices[tri.offset], indices[tri.offset + 1], indices[tri.offset + 2]}
        missing := 0
        for c in 0 ..< 3 {
            duplicate := false
            for d in 0 ..< c { duplicate |= source[c] == source[d] }
            if duplicate { continue }
            if _, found := b.remap[source[c]]; !found { missing += 1 }
        }
        if b.desc.triangle_count > 0 && (int(b.desc.vertex_count) + missing > R3D_MESHLET_MAX_VERTICES || b.desc.triangle_count >= R3D_MESHLET_MAX_TRIANGLES) {
            r3d_meshlet_flush(&mesh, &b, vertices)
            r3d_meshlet_start(&mesh, &b)
        }
        for c in 0 ..< 3 {
            s := source[c]
            local: u32
            if existing, found := b.remap[s]; found {
                local = existing
            } else {
                local = b.desc.vertex_count
                b.remap[s] = local
                append(&mesh.vertex_remap, s)
                b.desc.vertex_count += 1
            }
            append(&mesh.indices, local)
            p := vertices[s].pos
            b.bmin = linalg.min(b.bmin, p)
            b.bmax = linalg.max(b.bmax, p)
        }
        b.desc.triangle_count += 1
    }
    r3d_meshlet_flush(&mesh, &b, vertices)
    return mesh, true
}

// Model-space backface-cone test. A negative cutoff, a zero axis, or a camera
// inside the bounding sphere keeps the meshlet. cone_cutoff stores cos(half
// angle); the view direction from any point of the sphere differs from the
// one from its centre by up to asin(radius / distance), which widens the cone.
r3d_meshlet_cone_visible :: proc "contextless" (m: ^R3D_Meshlet, camera_pos: [3]f32) -> bool {
    return r3d_cone_visible(m.cone_axis, m.cone_cutoff, m.center, m.radius, camera_pos)
}

// The same test for any space (the GPU pass runs it in world space after the
// instance transform): false only when every triangle with a normal inside
// the cone faces away from the camera at every point of the sphere.
r3d_cone_visible :: proc "contextless" (axis: [3]f32, cutoff: f32, center: [3]f32, radius: f32, camera_pos: [3]f32) -> bool {
    if cutoff <= 0 || linalg.length(axis) < 0.999 { return true }
    to_camera := camera_pos - center
    distance := linalg.length(to_camera)
    if distance <= radius || distance < 1e-8 { return true }
    spread := math.acos(min(cutoff, 1)) + math.asin(min(radius / distance, 1))
    if spread >= math.PI / 2 { return true }
    return linalg.dot(axis, to_camera / distance) >= -math.sin(spread)
}

// The meshlets' triangles as source-vertex indices, meshlet after meshlet
// (meshlet k's triangles start at its index_offset): an index buffer that
// draws any subset of meshlets with first = index_offset, count = 3 x triangles.
r3d_meshlets_source_indices :: proc(mesh: ^R3D_Meshlet_Mesh, allocator := context.allocator) -> []u32 {
    out := make([]u32, len(mesh.indices), allocator)
    for &ml in mesh.meshlets {
        for t in 0 ..< ml.triangle_count * 3 {
            j := ml.index_offset + t
            out[j] = mesh.vertex_remap[ml.vertex_offset + mesh.indices[j]]
        }
    }
    return out
}

// Conservative visibility when meshlet, frustum and camera share one space.
// A nil frustum performs only the cone test. Instance transforms, double-sided
// materials and skinned deformation belong to the caller / future GPU pass.
r3d_meshlet_visible :: proc "contextless" (m: ^R3D_Meshlet, frustum: ^R3D_Frustum, camera_pos: [3]f32, use_cone := true) -> bool {
    if frustum != nil && !r3d_frustum_sphere(frustum, m.center, m.radius) { return false }
    return !use_cone || r3d_meshlet_cone_visible(m, camera_pos)
}

r3d_meshlets_destroy :: proc(mesh: ^R3D_Meshlet_Mesh) {
    delete(mesh.meshlets)
    delete(mesh.vertex_remap)
    delete(mesh.indices)
    mesh^ = {}
}
