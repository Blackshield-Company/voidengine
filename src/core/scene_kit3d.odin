package voidengine

// Small helpers a 3D game needs to turn fetched assets into a level:
//
//   - r3d_model_static_tris: a loaded model's static geometry as collision
//     triangles (a building, a wall kit) in world space.
//   - r3d_ground_layer_pack / r3d_ground_layers_load: Poly Haven style texture
//     sets (diff, nor_gl, rough, disp) packed into the terrain layer layout
//     gl3d_terrain_set_layers takes (albedo+height, normal, ORM), in Odin, so
//     a game does not need a separate packing step:
//
//   albedo, normal, orm, ok := ve.r3d_ground_layers_load(
//       {"assets/sparse_grass", "assets/rocky_trail"}, "_1k.jpg", 1024)
//   ve.gl3d_terrain_set_layers(&gter, albedo, normal, orm, 1024, 1024, 2)

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"

// World-space triangles of the model's static, full-detail primitives
// (skinned and LOD copies skipped) under `world`. Node transforms come from
// `pose` (r3d_model_pose_init); with a nil pose primitives are taken in their
// own mesh space. Returns the number of triangles appended.
r3d_model_static_tris :: proc(m: ^R3D_Model, pose: ^R3D_Model_Pose, world: linalg.Matrix4f32, mask: u32, out: ^[dynamic]R3D_Tri) -> int {
    n := 0
    for &prim in m.prims {
        if prim.skin >= 0 || prim.lod != 0 { continue }
        mat := world
        if pose != nil && prim.node >= 0 && prim.node < len(pose.global) { mat = world * pose.global[prim.node] }
        for i := 0; i + 2 < len(prim.indices); i += 3 {
            p0 := r3d_mat4_transform_point(mat, prim.vertices[prim.indices[i]].pos)
            p1 := r3d_mat4_transform_point(mat, prim.vertices[prim.indices[i + 1]].pos)
            p2 := r3d_mat4_transform_point(mat, prim.vertices[prim.indices[i + 2]].pos)
            if linalg.length2(linalg.cross(p1 - p0, p2 - p0)) < 1e-14 { continue }
            append(out, r3d_tri_make(p0, p1, p2, mask))
            n += 1
        }
    }
    return n
}

// Bilinear resample of RGBA8 to size x size (a copy when already that size).
@(private="file")
resample_rgba :: proc(px: []u8, w, h, size: int, allocator := context.allocator) -> []u8 {
    out := make([]u8, size * size * 4, allocator)
    if w == size && h == size { copy(out, px); return out }
    for y in 0 ..< size {
        fy := (f32(y) + 0.5) * f32(h) / f32(size) - 0.5
        y0 := max(min(int(math.floor(fy)), h - 1), 0); y1 := min(y0 + 1, h - 1)
        ty := clamp(fy - f32(y0), 0, 1)
        for x in 0 ..< size {
            fx := (f32(x) + 0.5) * f32(w) / f32(size) - 0.5
            x0 := max(min(int(math.floor(fx)), w - 1), 0); x1 := min(x0 + 1, w - 1)
            tx := clamp(fx - f32(x0), 0, 1)
            for c in 0 ..< 4 {
                a := f32(px[(y0 * w + x0) * 4 + c]); b := f32(px[(y0 * w + x1) * 4 + c])
                d := f32(px[(y1 * w + x0) * 4 + c]); e := f32(px[(y1 * w + x1) * 4 + c])
                v := (a + (b - a) * tx) * (1 - ty) + (d + (e - d) * tx) * ty
                out[(y * size + x) * 4 + c] = u8(clamp(v + 0.5, 0, 255))
            }
        }
    }
    return out
}

// Wrapping box blur of one channel, three passes (close to a Gaussian).
@(private="file")
blur_wrap :: proc(src: []f32, size, radius: int) -> []f32 {
    a := make([]f32, len(src), context.temp_allocator)
    b := make([]f32, len(src), context.temp_allocator)
    copy(a, src)
    if radius <= 0 { return a }
    inv := 1 / f32(2 * radius + 1)
    for _ in 0 ..< 3 {
        for y in 0 ..< size { // horizontal a -> b
            row := y * size
            s: f32
            for k in -radius ..= radius { s += a[row + (k % size + size) % size] }
            for x in 0 ..< size {
                b[row + x] = s * inv
                s += a[row + (x + radius + 1) % size] - a[row + ((x - radius) % size + size) % size]
            }
        }
        for x in 0 ..< size { // vertical b -> a
            s: f32
            for k in -radius ..= radius { s += b[((k % size + size) % size) * size + x] }
            for y in 0 ..< size {
                a[y * size + x] = s * inv
                s += b[((y + radius + 1) % size) * size + x] - b[(((y - radius) % size + size) % size) * size + x]
            }
        }
    }
    return a
}

// Pack one ground layer from decoded RGBA8 maps (any sizes) into `size`^2:
// albedo = diff.rgb + disp in alpha (height blend), normal = nor_gl.rgb,
// orm = (cavity AO from the displacement, roughness, 0). Pixels allocated.
r3d_ground_layer_pack :: proc(diff: []u8, dw, dh: int, nor: []u8, nw, nh: int, rough: []u8, rw, rh: int, disp: []u8, pw, ph: int, size: int, allocator := context.allocator) -> (albedo, normal, orm: []u8) {
    albedo = resample_rgba(diff, dw, dh, size, allocator)
    normal = resample_rgba(nor, nw, nh, size, allocator)
    r := resample_rgba(rough, rw, rh, size, context.temp_allocator)
    d := resample_rgba(disp, pw, ph, size, context.temp_allocator)
    h := make([]f32, size * size, context.temp_allocator)
    for i in 0 ..< size * size {
        albedo[i * 4 + 3] = d[i * 4]
        normal[i * 4 + 3] = 255
        h[i] = f32(d[i * 4])
    }
    blur := blur_wrap(h, size, max(8 * size / 1024, 1)) // three box passes of radius 8: sigma ~8.5 px at 1k
    orm = make([]u8, size * size * 4, allocator)
    for i in 0 ..< size * size {
        cavity := max(blur[i] - h[i], 0)
        orm[i * 4 + 0] = u8(255 - min(cavity * 3, 255))
        orm[i * 4 + 1] = r[i * 4]
        orm[i * 4 + 2] = 0
        orm[i * 4 + 3] = 255
    }
    return
}

// Load and pack up to 4 layers: for each prefix P, P_diff<suffix>,
// P_nor_gl<suffix>, P_rough<suffix> and P_disp<suffix>. The three outputs are
// the layers back to back, ready for gl3d_terrain_set_layers(.., size, size,
// len(prefixes)). ok = false (and nothing allocated) when a file is missing.
r3d_ground_layers_load :: proc(prefixes: []string, suffix: string, size: int, allocator := context.allocator) -> (albedo, normal, orm: []u8, ok: bool) {
    n := min(len(prefixes), 4)
    if n == 0 || size <= 0 { return }
    layer := size * size * 4
    albedo = make([]u8, layer * n, allocator)
    normal = make([]u8, layer * n, allocator)
    orm = make([]u8, layer * n, allocator)
    for i in 0 ..< n {
        runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // the decoded maps go away per layer
        maps: [4][]u8
        dims: [4][2]int
        for kind, k in ([4]string{"diff", "nor_gl", "rough", "disp"}) {
            path := fmt.tprintf("%s_%s%s", prefixes[i], kind, suffix)
            bytes, err := os.read_entire_file(path, context.temp_allocator)
            if err != nil {
                fmt.eprintln("voidengine: ground layer missing", path)
                delete(albedo, allocator); delete(normal, allocator); delete(orm, allocator)
                return nil, nil, nil, false
            }
            px, w, h := r3d_decode_rgba8(bytes, context.temp_allocator)
            if w == 0 {
                fmt.eprintln("voidengine: cannot decode", path)
                delete(albedo, allocator); delete(normal, allocator); delete(orm, allocator)
                return nil, nil, nil, false
            }
            maps[k], dims[k] = px, {w, h}
        }
        a, nm, o := r3d_ground_layer_pack(maps[0], dims[0].x, dims[0].y, maps[1], dims[1].x, dims[1].y,
            maps[2], dims[2].x, dims[2].y, maps[3], dims[3].x, dims[3].y, size, context.temp_allocator)
        copy(albedo[i * layer:], a)
        copy(normal[i * layer:], nm)
        copy(orm[i * layer:], o)
    }
    return albedo, normal, orm, true
}
