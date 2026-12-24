package voidengine

// Vulkan port, M2: the Vulkan view of a World_Stream, the counterpart of
// gl3d_world.odin. One VK3D_Terrain (the programs, the shared chunk grid, the
// four ground layers) draws every cell; each cell keeps its own height and
// splat images. Props go through the PBR path, near and far, as on GL.
//
//   vs: VK3D_Stream
//   vk3d_stream_init(r, &vs, &ws)                      // after world_stream_init
//   vk3d_stream_kind_build(&vs, kind, &model, true)    // per prop kind (bakes an impostor level)
//   each frame, after world_stream_update:
//   vk3d_stream_sync(&vs, &ws)                         // uploads, frees, gpu bytes for the budget
//   vk3d_world_prepare(world)                          // the frame's cascades
//   vk3d_stream_queue(world, &vs, &ws)                 // ground and props, per pass
//   vk3d_world_frame(world)

import "core:math/linalg"
import "core:slice"
import "core:time"
import vk "vendor:vulkan"

VK3D_Stream_Cell :: struct {
    height, splat: VK3D_Image,
    version:       u64,
    size:          int,
}

VK3D_Stream_Kind :: struct {
    model:   ^R3D_Model, // the caller's (or vk3d_stream_kind_build's) model, kept alive
    vm:      VK3D_Model,
    far_lod: u8,         // drawn beyond full_radius (0: LOD 0 everywhere)
    owned:   bool,
    near:    [dynamic]linalg.Matrix4f32,
    far:     [dynamic]linalg.Matrix4f32,
}

VK3D_Stream :: struct {
    r:     ^VK3D_Renderer,
    ter:   VK3D_Terrain,
    cells: map[Stream_Key]VK3D_Stream_Cell,
    kinds: [dynamic]VK3D_Stream_Kind,
    ready: bool,
    stats: GL3D_World_Stats, // the same counters as the GL view
}

// The ground layers come from r3d_world_ground_layers, as on GL.
vk3d_stream_init :: proc(r: ^VK3D_Renderer, vs: ^VK3D_Stream, ws: ^World_Stream, layer_res := 256) -> bool {
    vs^ = {}
    vs.r = r
    d := &ws.desc
    if !d.no_terrain {
        lods := 0
        for q := d.chunk_quads; q >= 1 && lods < 8; q /= 2 { lods += 1 }
        ok: bool
        vs.ter, ok = vk3d_terrain_init_grid(r, d.chunk_quads, lods)
        if !ok { return false }
        albedo, normal, orm, layers := r3d_world_ground_layers(layer_res, context.temp_allocator)
        if !vk3d_terrain_set_layers(r, &vs.ter, albedo, normal, orm, layer_res, layer_res, layers) { return false }
        vs.ter.uv_scale = {0.25, 0.12, 0.3, 0.2}
        vs.ter.macro = 0.5
        vs.ter.normal_strength = 1.1
        vs.ter.cliff_layer = 2
    }
    vs.ready = true
    return true
}

@(private="file")
stream_cell_free :: proc(r: ^VK3D_Renderer, c: ^VK3D_Stream_Cell) {
    vk3d_image_destroy(r, &c.height)
    vk3d_image_destroy(r, &c.splat)
    c^ = {}
}

vk3d_stream_destroy :: proc(vs: ^VK3D_Stream) {
    if !vs.ready { return }
    r := vs.r
    vk.DeviceWaitIdle(r.device)
    for _, &c in vs.cells { stream_cell_free(r, &c) }
    delete(vs.cells)
    for &k in vs.kinds {
        delete(k.near)
        delete(k.far)
        if k.owned {
            vk3d_model_destroy(r, &k.vm)
            r3d_model_destroy(k.model)
            free(k.model)
        }
    }
    delete(vs.kinds)
    if vs.ter.prog != nil { vk3d_terrain_destroy(r, &vs.ter) }
    vs^ = {}
}

// Drop every cell's images (the kinds and the ground layers stay): for a new
// World_Stream of the same description, as gl3d_world_forget.
vk3d_stream_forget :: proc(vs: ^VK3D_Stream) {
    if len(vs.cells) > 0 { vk.DeviceWaitIdle(vs.r.device) }
    for _, &c in vs.cells { stream_cell_free(vs.r, &c) }
    clear(&vs.cells)
    vs.stats.gpu_bytes = 0
}

@(private="file")
stream_kind_slot :: proc(vs: ^VK3D_Stream, kind: int) -> ^VK3D_Stream_Kind {
    for len(vs.kinds) <= kind { append(&vs.kinds, VK3D_Stream_Kind{}) }
    return &vs.kinds[kind]
}

// Use an uploaded model for a prop kind (the caller keeps model and vm
// alive); far_lod is the level drawn beyond full_radius (0 = none).
vk3d_stream_set_kind :: proc(vs: ^VK3D_Stream, kind: int, model: ^R3D_Model, vm: VK3D_Model, far_lod: u8 = 0) {
    k := stream_kind_slot(vs, kind)
    k.model, k.vm, k.far_lod, k.owned = model, vm, far_lod, false
}

// Takes `model` over (moved into the view: do not destroy it), bakes an
// impostor level when asked and uploads it.
vk3d_stream_kind_build :: proc(vs: ^VK3D_Stream, kind: int, model: ^R3D_Model, impostor := true, views := 3, tile := 128) -> bool {
    k := stream_kind_slot(vs, kind)
    k.model = new_clone(model^)
    model^ = {}
    k.owned = true
    k.far_lod = 0
    if impostor {
        lod := u8(r3d_model_lod_count(k.model) + 1) // the next level after the model's own
        if vk3d_impostor_bake(vs.r, k.model, views, tile, lod) { k.far_lod = lod }
    }
    ok: bool
    k.vm, ok = vk3d_model_upload(vs.r, k.model)
    return ok
}

// Uploads cells that streamed in or changed, frees the ones that left, and
// reports each cell's GPU bytes to the stream (its budget counts them).
// Freeing waits for the GPU: a frame in flight may still read the images.
vk3d_stream_sync :: proc(vs: ^VK3D_Stream, ws: ^World_Stream) {
    r := vs.r
    vs.stats.uploads = 0
    vs.stats.upload_us = 0
    gone := make([dynamic]Stream_Key, context.temp_allocator)
    for k in vs.cells { if _, ok := ws.cells[k]; !ok { append(&gone, k) } }
    if len(gone) > 0 { vk.DeviceWaitIdle(r.device) }
    for k in gone {
        stream_cell_free(r, &vs.cells[k])
        delete_key(&vs.cells, k)
    }
    if ws.desc.no_terrain { return }
    t0 := time.tick_now()
    gpu := 0
    for k, c in ws.cells {
        if len(c.hf.heights) == 0 { continue }
        g, have := &vs.cells[k]
        if !have {
            vs.cells[k] = {}
            g = &vs.cells[k]
        }
        if g.height.image == 0 || g.version != c.version {
            size := c.hf.size
            if g.height.image == 0 || g.size != size {
                if g.height.image != 0 {
                    vk.DeviceWaitIdle(r.device)
                    vk3d_image_destroy(r, &g.height)
                }
                ok: bool
                g.height, ok = vk3d_image_create(r, u32(size), u32(size), 1, .R32_SFLOAT, {.SAMPLED, .TRANSFER_DST})
                if !ok { continue }
                g.size = size
            } else {
                vk.DeviceWaitIdle(r.device) // an edit: the image may be in use
            }
            bytes := (cast([^]u8)raw_data(c.hf.heights))[:size * size * size_of(f32)]
            if !vk3d_image_upload(r, &g.height, bytes) { continue }
            if g.splat.image == 0 {
                ok: bool
                g.splat, ok = vk3d_image_create(
                    r, WORLD_SPLAT_RES, WORLD_SPLAT_RES, 1, .R8G8B8A8_UNORM, {.SAMPLED, .TRANSFER_DST, .TRANSFER_SRC},
                    mips = vk3d_mip_count(WORLD_SPLAT_RES, WORLD_SPLAT_RES),
                )
                if !ok { continue }
            }
            if !vk3d_image_upload(r, &g.splat, c.splat[:WORLD_SPLAT_RES * WORLD_SPLAT_RES * 4]) { continue }
            g.version = c.version
            vs.stats.uploads += 1
        }
        c.gpu_bytes = g.size * g.size * 4 + WORLD_SPLAT_RES * WORLD_SPLAT_RES * 4 * 4 / 3
        gpu += c.gpu_bytes
    }
    vs.stats.cells = len(vs.cells)
    vs.stats.gpu_bytes = gpu
    if vs.stats.uploads > 0 { vs.stats.upload_us = time.duration_microseconds(time.tick_since(t0)) }
}

// The prop instance lists for one frustum (gl3d_world's world_prepare_lists).
@(private="file")
stream_lists :: proc(vs: ^VK3D_Stream, ws: ^World_Stream, fr: ^R3D_Frustum, eye: [3]f32, count: bool) {
    for &k in vs.kinds { clear(&k.near); clear(&k.far) }
    for _, c in ws.cells {
        if !r3d_world_cell_in_prop_range(ws, c, eye) { continue }
        for &p in c.props {
            if int(p.kind) >= len(vs.kinds) { continue }
            k := &vs.kinds[p.kind]
            if k.model == nil { continue }
            m, near, ok := r3d_world_prop_place(ws, c, &p, fr, eye)
            if !ok { continue }
            if near || k.far_lod == 0 {
                append(&k.near, m)
                if count { vs.stats.near += 1 }
            } else {
                append(&k.far, m)
                if count { vs.stats.far += 1 }
            }
        }
    }
}

// Queue the ground and the props for the frame being built: the main view,
// and each sun cascade that is due. Call after vk3d_world_prepare.
vk3d_stream_queue :: proc(w: ^VK3D_World, vs: ^VK3D_Stream, ws: ^World_Stream) {
    eye := w.camera.position
    aspect := f32(w.w) / f32(max(w.h, 1))
    fr := r3d_frustum_from_matrix(r3d_camera_view_proj(&w.camera, aspect, false), true)
    vs.stats.near, vs.stats.far = 0, 0
    vs.stats.drawn, vs.stats.chunks, vs.stats.chunk_lod = 0, 0, {}
    if !ws.desc.no_terrain {
        s := ws.desc.cell_size
        for k, c in ws.cells {
            g, have := &vs.cells[k]
            if !have || g.height.image == 0 { continue }
            // the counters, for the camera (the frame culls again per pass)
            if n := r3d_terrain_update(&c.terrain, eye, &fr); n > 0 {
                vs.stats.drawn += 1
                vs.stats.chunks += n
                for l in 0 ..< 8 { vs.stats.chunk_lod[l] += c.terrain.drawn_lod[l] }
            }
            vk3d_world_draw_terrain_cell(
                w, &vs.ter, &c.terrain, &g.height, &g.splat,
                {c.hf.origin[0], c.hf.origin[1], c.hf.spacing, f32(c.hf.size)}, {c.hf.origin[0], c.hf.origin[1], 1 / s, 1 / s},
            )
        }
    }
    queue :: proc(w: ^VK3D_World, vs: ^VK3D_Stream, cascade: int) {
        for &k in vs.kinds {
            if k.model == nil { continue }
            for far in ([2]bool{false, true}) {
                list := far ? k.far[:] : k.near[:]
                if len(list) == 0 { continue }
                k.vm.lod = far ? k.far_lod : 0
                copy_ := slice.clone(list, context.temp_allocator) // the lists are refilled per pass
                if cascade < 0 { vk3d_world_draw_main(w, &k.vm, nil, linalg.MATRIX4F32_IDENTITY, copy_) } else { vk3d_world_draw_caster(w, &k.vm, nil, linalg.MATRIX4F32_IDENTITY, copy_, cascade) }
            }
            k.vm.lod = 0
        }
    }
    for c in 0 ..< R3D_CSM_CASCADES {
        if !vk3d_world_cascade_due(w, c) { continue }
        lf := r3d_frustum_from_matrix(w.csm.light_vp[c], true)
        stream_lists(vs, ws, &lf, eye, false)
        queue(w, vs, c)
    }
    stream_lists(vs, ws, &fr, eye, true)
    queue(w, vs, -1)
}
