package voidengine

// Vulkan port, M2: draws an R3D_Terrain, the Vulkan side of gl3d_terrain.odin.
// The same two programs, the same shared chunk grid and per-LOD index
// buffers, heights in an R32F image, the ground layers in three array images
// mixed by the splat map. A chunk is one indexed draw.
//
//   vt, ok := vk3d_terrain_init(r, &ter)
//   vk3d_terrain_set_splat(r, &vt, ...)   vk3d_terrain_set_layers(r, &vt, ...)
//   vk3d_world_draw_terrain(world, &vt, &ter)   // each frame; the world frame
//                                               // culls and draws it

import "core:math/linalg"
import "core:mem"
import vk "vendor:vulkan"

VK3D_Terrain :: struct {
    prog, shadow_prog: ^VK3D_Program,
    vbo:         vk.Buffer,
    vbo_mem:     vk.DeviceMemory,
    ibo:         [8]vk.Buffer,
    ibo_mem:     [8]vk.DeviceMemory,
    index_count: [8]u32,
    lods:        int,
    height, splat:       VK3D_Image,
    albedo, normal, orm: VK3D_Image, // arrays, one layer per ground layer
    normal_rg:   bool, // the normal array is BC5 (gl3d_tex_compression)
    // the settings of GL3D_Terrain, same meanings and defaults
    layers:          int,
    uv_scale:        [4]f32,
    layer_tint:      [4][4]f32,
    splat_rect:      [4]f32,
    macro:           f32,
    normal_strength: f32,
    detail_normal:   f32,
    cliff_layer:     int,
    cliff_slope:     [2]f32,
    pom_depth:       f32,
    pom_distance:    f32,
    hf_params:       [4]f32,
}

@(private="file")
terrain_buffer :: proc(r: ^VK3D_Renderer, data: rawptr, size: int, usage: vk.BufferUsageFlags) -> (buf: vk.Buffer, memory: vk.DeviceMemory, ok: bool) {
    if size <= 0 { return }
    buf, memory = vk3d_create_buffer(r, vk.DeviceSize(size), usage, {.HOST_VISIBLE, .HOST_COHERENT})
    if buf == 0 || memory == 0 { return }
    mapped: rawptr
    if vk.MapMemory(r.device, memory, 0, vk.DeviceSize(size), {}, &mapped) != .SUCCESS { return }
    mem.copy_non_overlapping(mapped, data, size)
    vk.UnmapMemory(r.device, memory)
    return buf, memory, true
}

// The programs, the shared chunk grid and its LOD index buffers, without a
// heightfield: for many terrains drawn through one VK3D_Terrain (the streamed
// world's cells, vk3d_stream.odin, queued with vk3d_world_draw_terrain_cell).
vk3d_terrain_init_grid :: proc(r: ^VK3D_Renderer, chunk_quads, lod_count: int) -> (vt: VK3D_Terrain, ok: bool) {
    defer if !ok { vk3d_terrain_destroy(r, &vt) }
    vt.prog = vk3d_program_create(r, {name = "terrain", vert = GL3D_TERRAIN_VERT, frag = GL3D_TERRAIN_FRAG})
    vt.shadow_prog = vk3d_program_create(r, {name = "terrain_shadow", vert = GL3D_TERRAIN_VERT, frag = GL3D_TERRAIN_SHADOW_FRAG})
    if vt.prog == nil || vt.shadow_prog == nil { report_eprintln("vk3d_terrain: program failed"); return }
    n := chunk_quads
    verts := r3d_terrain_grid_vertices(n, context.temp_allocator)
    vt.vbo, vt.vbo_mem = terrain_buffer(r, raw_data(verts), len(verts) * size_of([3]f32), {.VERTEX_BUFFER}) or_return
    vt.lods = min(lod_count, len(vt.ibo))
    for lod in 0 ..< vt.lods {
        idx := r3d_terrain_lod_indices(n, lod, context.temp_allocator)
        vt.ibo[lod], vt.ibo_mem[lod] = terrain_buffer(r, raw_data(idx), len(idx) * size_of(u32), {.INDEX_BUFFER}) or_return
        vt.index_count[lod] = u32(len(idx))
    }
    vt.macro = 0.5
    vt.normal_strength = 1
    for i in 0 ..< 4 { vt.layer_tint[i] = {1, 1, 1, 1}; vt.uv_scale[i] = 0.2 }
    return vt, true
}

// The terrain must outlive what this returns.
vk3d_terrain_init :: proc(r: ^VK3D_Renderer, ter: ^R3D_Terrain) -> (vt: VK3D_Terrain, ok: bool) {
    vt = vk3d_terrain_init_grid(r, ter.chunk_quads, ter.lod_count) or_return
    defer if !ok { vk3d_terrain_destroy(r, &vt) }
    hf := ter.hf
    size := u32(hf.size)
    vt.height = vk3d_image_create(r, size, size, 1, .R32_SFLOAT, {.SAMPLED, .TRANSFER_DST}) or_return
    bytes := (cast([^]u8)raw_data(hf.heights))[:int(size * size) * size_of(f32)]
    if !vk3d_image_upload(r, &vt.height, bytes) { return }
    vt.hf_params = {hf.origin[0], hf.origin[1], hf.spacing, f32(hf.size)}
    return vt, true
}

// Waits for the GPU: a frame in flight may still draw it.
vk3d_terrain_destroy :: proc(r: ^VK3D_Renderer, vt: ^VK3D_Terrain) {
    vk.DeviceWaitIdle(r.device)
    vk3d_program_destroy(r, vt.prog)
    vk3d_program_destroy(r, vt.shadow_prog)
    if vt.vbo != 0 { vk.DestroyBuffer(r.device, vt.vbo, nil) }
    if vt.vbo_mem != 0 { vk.FreeMemory(r.device, vt.vbo_mem, nil) }
    for b in vt.ibo { if b != 0 { vk.DestroyBuffer(r.device, b, nil) } }
    for m in vt.ibo_mem { if m != 0 { vk.FreeMemory(r.device, m, nil) } }
    for img in ([5]^VK3D_Image{&vt.height, &vt.splat, &vt.albedo, &vt.normal, &vt.orm}) { vk3d_image_destroy(r, img) }
    vt^ = {}
}

// RGBA8 splat map (one weight per layer) covering the world rectangle
// starting at origin with the given size in metres.
vk3d_terrain_set_splat :: proc(r: ^VK3D_Renderer, vt: ^VK3D_Terrain, pixels: []u8, w, h: int, origin: [2]f32, size: [2]f32) -> bool {
    if vt.splat.image != 0 {
        vk.DeviceWaitIdle(r.device)
        vk3d_image_destroy(r, &vt.splat)
    }
    ok: bool
    vt.splat, ok = vk3d_image_create(r, u32(w), u32(h), 1, .R8G8B8A8_UNORM, {.SAMPLED, .TRANSFER_DST, .TRANSFER_SRC}, mips = vk3d_mip_count(u32(w), u32(h)))
    if !ok || !vk3d_image_upload(r, &vt.splat, pixels[:w * h * 4]) { return false }
    vt.splat_rect = {origin[0], origin[1], 1 / size[0], 1 / size[1]}
    return true
}

// albedo (sRGB, height in A), normal (OpenGL), orm: each `layers` RGBA8
// images of w x h, concatenated. Block-compressed while gl3d_tex_compression
// is on, from the same cache files as GL (gl3d_terrain_set_layers).
vk3d_terrain_set_layers :: proc(r: ^VK3D_Renderer, vt: ^VK3D_Terrain, albedo, normal, orm: []u8, w, h, layers: int) -> bool {
    vk.DeviceWaitIdle(r.device)
    for img in ([3]^VK3D_Image{&vt.albedo, &vt.normal, &vt.orm}) { vk3d_image_destroy(r, img) }
    vt.layers = min(layers, 4)
    compressed := gl3d_tex_compression && w % 4 == 0 && h % 4 == 0
    plain :: proc(r: ^VK3D_Renderer, px: []u8, w, h, layers: int, srgb: bool) -> (img: VK3D_Image, ok: bool) {
        img = vk3d_image_create(
            r, u32(w), u32(h), 1, srgb ? .R8G8B8A8_SRGB : .R8G8B8A8_UNORM, {.SAMPLED, .TRANSFER_DST, .TRANSFER_SRC},
            kind = .Array, layers = u32(layers), mips = vk3d_mip_count(u32(w), u32(h)),
        ) or_return
        return img, vk3d_image_upload(r, &img, px[:w * h * 4 * layers])
    }
    packed :: proc(r: ^VK3D_Renderer, px: []u8, w, h, layers: int, format: R3D_Tex_Format, srgb: bool) -> (img: VK3D_Image, ok: bool) {
        cts := make([]R3D_Compressed_Tex, layers, context.temp_allocator)
        defer for &ct in cts { r3d_compressed_tex_destroy(&ct) }
        n := w * h * 4
        for i in 0 ..< layers { cts[i] = gl3d_tex_compress_cached(px[i * n:][:n], i32(w), i32(h), format, srgb) }
        if len(cts[0].levels) == 0 { return }
        // every layer of a level side by side, as GL's CompressedTexImage3D takes them
        levels := make([][]u8, len(cts[0].levels), context.temp_allocator)
        for li in 0 ..< len(levels) {
            buf := make([dynamic]u8, context.temp_allocator)
            for &ct in cts {
                if li >= len(ct.levels) { return }
                append(&buf, ..ct.levels[li].data[:])
            }
            levels[li] = buf[:]
        }
        vf: vk.Format = format == .BC5 ? .BC5_UNORM_BLOCK : (srgb ? .BC7_SRGB_BLOCK : .BC7_UNORM_BLOCK)
        img = vk3d_image_create(r, u32(w), u32(h), 1, vf, {.SAMPLED, .TRANSFER_DST}, kind = .Array, layers = u32(layers), mips = u32(len(levels))) or_return
        return img, vk3d_image_upload_levels(r, &img, levels)
    }
    ok1, ok2, ok3: bool
    if compressed {
        vt.albedo, ok1 = packed(r, albedo, w, h, layers, .BC7, true)
        vt.normal, ok2 = packed(r, normal, w, h, layers, .BC5, false)
        vt.orm, ok3 = packed(r, orm, w, h, layers, .BC7, false)
    } else {
        vt.albedo, ok1 = plain(r, albedo, w, h, layers, true)
        vt.normal, ok2 = plain(r, normal, w, h, layers, false)
        vt.orm, ok3 = plain(r, orm, w, h, layers, false)
    }
    vt.normal_rg = compressed
    return ok1 && ok2 && ok3
}

@(private="file")
terrain_draw_chunks :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer, vt: ^VK3D_Terrain, ter: ^R3D_Terrain, p: ^VK3D_Program, state: VK3D_Pipeline_State, blocks: []VK3D_Block_Bind) {
    vk3d_program_set(p, "u_hf", vt.hf_params)
    vk3d_program_texture(p, "u_height", vt.height.view, vk3d_sampler(r, vk3d_sampler_desc_target()))
    for &c in ter.chunks {
        if !c.visible || c.lod >= vt.lods { continue }
        chunk := [2]i32{i32(c.i0), i32(c.j0)}
        vk3d_program_set_raw(p, "u_chunk", "ivec2", &chunk, size_of(chunk))
        vk3d_program_set(p, "u_skirt", ter.skirt * f32(int(1) << uint(c.lod)))
        mesh := VK3D_Draw_Mesh{vbo = vt.vbo, ibo = vt.ibo[c.lod], index_count = vt.index_count[c.lod]}
        vk3d_program_draw(r, cmd, p, state, blocks, 0, mesh = &mesh)
    }
}

// Draw the chunks r3d_terrain_update left visible. `state` names the targets;
// this sets the grid layout, depth and culling (gl3d_terrain_draw).
vk3d_terrain_draw :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer, vt: ^VK3D_Terrain, ter: ^R3D_Terrain, state: VK3D_Pipeline_State, blocks: []VK3D_Block_Bind) {
    p := vt.prog
    if p == nil { return }
    vk3d_program_set(p, "u_use_override", i32(0))
    vk3d_program_set(p, "u_vp_override", linalg.MATRIX4F32_IDENTITY)
    vk3d_program_set(p, "u_splat_rect", vt.splat_rect)
    vk3d_program_set(p, "u_uv_scale", vt.uv_scale)
    vk3d_program_set_raw(p, "u_layer_tint", "vec4", &vt.layer_tint[0], size_of([4]f32), 4)
    vk3d_program_set(p, "u_layers", i32(vt.layers))
    vk3d_program_set(p, "u_macro", vt.macro)
    vk3d_program_set(p, "u_normal_strength", vt.normal_strength)
    vk3d_program_set(p, "u_normal_rg", i32(vt.normal_rg ? 1 : 0))
    vk3d_program_set(p, "u_detail_normal", vt.detail_normal)
    cs := vt.cliff_slope
    if cs == {0, 0} { cs = {0.82, 0.62} }
    cliff_on := vt.cliff_layer > 0 && vt.cliff_layer <= vt.layers
    vk3d_program_set(p, "u_cliff", [4]f32{cliff_on ? f32(vt.cliff_layer - 1) : -1, cs[0], cs[1], 4})
    vk3d_program_set(p, "u_pom", [2]f32{vt.pom_depth, vt.pom_distance > 0 ? vt.pom_distance : 25})
    layer := vk3d_sampler_desc_linear(.REPEAT) // GL: trilinear, repeating, 16x anisotropic
    layer.anisotropy = 16
    ls := vk3d_sampler(r, layer)
    if vt.albedo.view != 0 { vk3d_program_texture(p, "u_albedo", vt.albedo.view, ls) }
    if vt.normal.view != 0 { vk3d_program_texture(p, "u_normal", vt.normal.view, ls) }
    if vt.orm.view != 0 { vk3d_program_texture(p, "u_orm", vt.orm.view, ls) }
    splat := VK3D_Sampler_Desc{mag = .LINEAR, min = .LINEAR, mip = .LINEAR, wrap_u = .CLAMP_TO_EDGE, wrap_v = .CLAMP_TO_EDGE, wrap_w = .CLAMP_TO_EDGE, max_lod = 16}
    if vt.splat.view != 0 { vk3d_program_texture(p, "u_splat", vt.splat.view, vk3d_sampler(r, splat)) }
    s := state
    s.vertex = .Grid
    s.depth_test, s.depth_write, s.depth_compare = true, true, state.depth_test ? state.depth_compare : .LESS // GL: whatever the pass left
    s.cull = .Back
    s.blend = .Opaque
    terrain_draw_chunks(r, cmd, vt, ter, p, s, blocks)
}

// Shadow casters for one light matrix. The chunks' visibility and LOD are
// recomputed for the light's box (gl3d_terrain_draw_shadow), so call
// r3d_terrain_update for the camera again before vk3d_terrain_draw.
vk3d_terrain_draw_shadow :: proc(
    r: ^VK3D_Renderer, cmd: vk.CommandBuffer, vt: ^VK3D_Terrain, ter: ^R3D_Terrain, light_vp: linalg.Matrix4f32, eye: linalg.Vector3f32,
    state: VK3D_Pipeline_State, blocks: []VK3D_Block_Bind, lod_bias := 1,
) {
    p := vt.shadow_prog
    if p == nil { return }
    f := r3d_frustum_from_matrix(light_vp, true)
    r3d_terrain_update(ter, eye, &f, lod_bias)
    if ter.drawn == 0 { return }
    vk3d_program_set(p, "u_vp_override", light_vp)
    vk3d_program_set(p, "u_use_override", i32(1))
    s := state
    s.vertex = .Grid
    terrain_draw_chunks(r, cmd, vt, ter, p, s, blocks) // the shared vertex stage declares the frame block
}
