package voidengine

// ============================================================================
// gl3d_voxel: the GL view of a Vox_World (voxel.odin). Each loaded chunk's
// greedy mesh becomes one GL3D_Model on the PBR path (a primitive per block
// kind, the corner occlusion in the vertex colour), re-uploaded when the
// chunk's mesh version changes and freed when the chunk streams out. Block
// kinds are PBR materials made once from Vox_Block (colour, roughness,
// metallic, emission; surface > 0 adds a generated tileable texture set from
// r3d_texgen, one tile per voxel) and shared by every chunk: the chunk models
// borrow the palette's textures, they never upload their own.
//
//   gv: GL3D_Voxels
//   gl3d_voxels_init(&gv, &vw)
//   each frame: vox_world_remesh(&vw, &jobs); gl3d_voxels_sync(&gv, &vw)
//   gl3d_voxels_draw(r, &gv, &vw, &pbr, &cam, aspect) / _draw_shadow(...)
// ============================================================================

import "core:math/linalg"
import "core:slice"
import "core:time"

GL3D_Vox_Chunk :: struct {
    key:     [3]i32,
    model:   R3D_Model,
    gm:      GL3D_Model,
    version: u32,
    empty:   bool,
    bytes:   int, // GPU bytes of the vertex, colour and index buffers
}

GL3D_Voxels :: struct {
    palette:   R3D_Model, // one material per block kind (and their textures)
    pal_gm:    GL3D_Model,
    material:  [256]int,  // block id -> material index
    chunks:    map[[3]i32]^GL3D_Vox_Chunk,
    max_uploads: int,     // chunk uploads a frame (0 = all)
    stats:     struct {
        chunks, drawn, uploads, uploads_total: int,
        gpu_bytes:  int,
        upload_us:  f64, // the last sync's uploads
        upload_us_max: f64,
    },
}

// Builds the block materials (texture_size: the generated textures' side).
gl3d_voxels_init :: proc(gv: ^GL3D_Voxels, vw: ^Vox_World, texture_size := 64) -> bool {
    for b, i in vw.blocks {
        if i == 0 { gv.material[0] = -1; continue }
        mi: int
        if b.surface > 0 && b.surface - 1 <= int(max(R3D_Surface_Kind)) {
            mi = r3d_model_add_surface(&gv.palette, R3D_Surface_Kind(b.surface - 1), texture_size, u32(i) * 977, b.color, b.metallic)
            gv.palette.materials[mi].roughness = 1
        } else {
            mt := r3d_default_material()
            mt.base_color = {b.color.r, b.color.g, b.color.b, 1}
            mt.roughness = b.roughness
            mt.metallic = b.metallic
            append(&gv.palette.materials, mt)
            mi = len(gv.palette.materials) - 1
        }
        gv.palette.materials[mi].emissive = b.emissive
        gv.material[i] = mi
    }
    gv.pal_gm = gl3d_model_upload(&gv.palette)
    return true
}

@(private="file")
vox_gl_free :: proc(gc: ^GL3D_Vox_Chunk) {
    // the textures are the palette's: hand back empty lists before the destroy
    clear(&gc.gm.tex_srgb); clear(&gc.gm.tex_linear); clear(&gc.gm.tex_rg)
    gl3d_model_destroy(&gc.gm)
    r3d_model_destroy(&gc.model)
}

gl3d_voxels_destroy :: proc(gv: ^GL3D_Voxels) {
    for _, gc in gv.chunks { vox_gl_free(gc); free(gc) }
    delete(gv.chunks)
    gl3d_model_destroy(&gv.pal_gm)
    r3d_model_destroy(&gv.palette)
    gv^ = {}
}

// Forget every chunk (a new round, a reloaded world): they re-upload.
gl3d_voxels_forget :: proc(gv: ^GL3D_Voxels) {
    for _, gc in gv.chunks { vox_gl_free(gc); free(gc) }
    clear(&gv.chunks)
}

@(private="file")
vox_gl_build :: proc(gv: ^GL3D_Voxels, gc: ^GL3D_Vox_Chunk, c: ^Vox_Chunk) {
    vox_gl_free(gc)
    gc.model = {}
    gc.gm = {}
    gc.version = c.version
    gc.empty = len(c.mesh.parts) == 0
    gc.bytes = 0
    if gc.empty { return }
    // the palette's materials, texture indices included
    append(&gc.model.materials, ..gv.palette.materials[:])
    for &p in c.mesh.parts {
        md := R3D_Mesh_Data{vertices = p.vertices, indices = p.indices} // borrowed: copied by add_mesh
        pi := r3d_model_add_mesh(&gc.model, "vox", &md, gv.material[p.block])
        prim := &gc.model.prims[pi]
        append(&prim.colors, ..p.colors[:])
        gc.bytes += len(p.vertices) * R3D_SKIN_VERTEX_STRIDE + len(p.colors) * 16 + len(p.indices) * 4
    }
    gc.gm = gl3d_model_upload(&gc.model)
    // borrow the palette's textures
    resize(&gc.gm.tex_srgb, len(gv.pal_gm.tex_srgb)); copy(gc.gm.tex_srgb[:], gv.pal_gm.tex_srgb[:])
    resize(&gc.gm.tex_linear, len(gv.pal_gm.tex_linear)); copy(gc.gm.tex_linear[:], gv.pal_gm.tex_linear[:])
    resize(&gc.gm.tex_rg, len(gv.pal_gm.tex_rg)); copy(gc.gm.tex_rg[:], gv.pal_gm.tex_rg[:])
}

// Uploads changed chunk meshes (nearest the world's focus first, at most
// max_uploads when set) and frees the chunks that streamed out.
gl3d_voxels_sync :: proc(gv: ^GL3D_Voxels, vw: ^Vox_World) {
    t0 := time.tick_now()
    gv.stats.uploads = 0
    gone := make([dynamic][3]i32, context.temp_allocator)
    for k in gv.chunks { if _, ok := vw.chunks[k]; !ok { append(&gone, k) } }
    for k in gone {
        gc := gv.chunks[k]
        vox_gl_free(gc)
        free(gc)
        delete_key(&gv.chunks, k)
    }
    todo := make([dynamic]^Vox_Chunk, context.temp_allocator)
    for k, c in vw.chunks {
        if c.version == 0 { continue } // never meshed yet
        gc, ok := gv.chunks[k]
        if !ok || gc.version != c.version { append(&todo, c) }
    }
    fc := vox_chunk_key_of(vox_voxel_at(vw, vw.focus))
    context.user_ptr = &fc
    slice.sort_by(todo[:], proc(a, b: ^Vox_Chunk) -> bool {
        f := (^[3]i32)(context.user_ptr)^
        da, db := a.key - f, b.key - f
        la, lb := da.x * da.x + da.y * da.y + da.z * da.z, db.x * db.x + db.y * db.y + db.z * db.z
        if la != lb { return la < lb }
        if a.key.y != b.key.y { return a.key.y < b.key.y }
        if a.key.z != b.key.z { return a.key.z < b.key.z }
        return a.key.x < b.key.x
    })
    n := len(todo)
    if gv.max_uploads > 0 { n = min(n, gv.max_uploads) }
    for c in todo[:n] {
        gc, ok := gv.chunks[c.key]
        if !ok {
            gc = new(GL3D_Vox_Chunk)
            gc.key = c.key
            gv.chunks[c.key] = gc
        }
        vox_gl_build(gv, gc, c)
        gv.stats.uploads += 1
    }
    gv.stats.uploads_total += gv.stats.uploads
    gv.stats.chunks = len(gv.chunks)
    gv.stats.gpu_bytes = 0
    for _, gc in gv.chunks { gv.stats.gpu_bytes += gc.bytes }
    if gv.stats.uploads > 0 {
        gv.stats.upload_us = time.duration_microseconds(time.tick_since(t0))
        gv.stats.upload_us_max = max(gv.stats.upload_us_max, gv.stats.upload_us)
    }
}

@(private="file")
vox_chunk_box :: proc(vw: ^Vox_World, k: [3]i32) -> (lo, hi: [3]f32) {
    side := f32(VOX_N) * vw.desc.voxel_size
    lo = vw.origin + [3]f32{f32(k.x), f32(k.y), f32(k.z)} * side
    return lo, lo + side
}

// Draws the chunks inside the camera's frustum.
gl3d_voxels_draw :: proc(r: ^GL3D_Renderer, gv: ^GL3D_Voxels, vw: ^Vox_World, pbr: ^GL3D_Pbr, cam: ^R3D_Camera, aspect: f32) {
    vp := r3d_camera_view_proj(cam, aspect, false)
    fr := r3d_frustum_from_matrix(vp, true)
    gv.stats.drawn = 0
    for k, gc in gv.chunks {
        if gc.empty { continue }
        lo, hi := vox_chunk_box(vw, k)
        if !r3d_frustum_aabb(&fr, lo, hi) { continue }
        gl3d_pbr_draw_model(r, pbr, &gc.gm, nil, linalg.matrix4_translate_f32(lo))
        gv.stats.drawn += 1
    }
}

// Draws the chunks within radius (metres) of centre into the shadow map
// (between gl3d_pbr_shadow_begin_vp and the cascade's end).
gl3d_voxels_draw_shadow :: proc(r: ^GL3D_Renderer, gv: ^GL3D_Voxels, vw: ^Vox_World, pbr: ^GL3D_Pbr, light_vp: linalg.Matrix4f32, centre: [3]f32, radius: f32 = 160) {
    fr := r3d_frustum_from_matrix(light_vp, true)
    for k, gc in gv.chunks {
        if gc.empty { continue }
        lo, hi := vox_chunk_box(vw, k)
        mid := (lo + hi) / 2
        if linalg.length((mid - centre).xz) > radius { continue }
        if !r3d_frustum_aabb(&fr, lo, hi) { continue }
        gl3d_pbr_draw_model_shadow(r, pbr, &gc.gm, nil, linalg.matrix4_translate_f32(lo))
    }
}
