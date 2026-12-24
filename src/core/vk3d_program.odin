package voidengine

// ============================================================================
// Ported gl3d programs on Vulkan (docs/VULKAN-PORT.md, M1).
//
// A VK3D_Program is one gl3d program (vertex + fragment GLSL, as gl3d builds
// it) ported, compiled to SPIR-V through the cache (vk3d_spirv.odin) and
// wrapped so it is used the way the GL one is: set uniforms and textures by
// name, then draw.
//
//   p := vk3d_program_create(r, {name = "env_sky", vert = ..., frag = ...})
//   vk3d_program_set(p, "u_inv_vp", inv)
//   vk3d_program_texture(p, "u_scene", view, sampler)
//   vk3d_program_draw(r, cmd, p, state, blocks, 3)
//
// The port's layout: uniform blocks in set 0 (bound per draw to ranges of
// the frame's ring), samplers in set 1, the former loose uniforms in the
// VeDraw block of set 3 (kept on the CPU in p.draw and pushed to the ring at
// each draw). Pipelines are created on first use and kept per state.
//
// Conventions (the shaders are GL's and must not notice):
//   - offscreen targets are rendered with a positive-height viewport, so a
//     target holds the image the way a GL texture does (uv, gl_FragCoord and
//     texelFetch agree with GL); the last step to the swapchain flips it;
//   - that viewport mirrors the winding, so GL's counter-clockwise front
//     faces are CLOCKWISE here.
//
// Samplers nothing was bound to read black (shadow samplers: fully lit).
//
// Compute programs run with vk3d_program_dispatch; vk3d_program_image binds
// the storage images they read and write.
// ============================================================================

import "core:fmt"
import "core:hash"
import "core:mem"
import "core:strings"
import vk "vendor:vulkan"

// An image with its memory, view and tracked layout.
VK3D_Image :: struct {
    image:  vk.Image,
    memory: vk.DeviceMemory,
    view:   vk.ImageView,
    layout: vk.ImageLayout,
    format: vk.Format,
    w, h, d: u32,
    layers: u32,
    mips:   u32,
    aspect: vk.ImageAspectFlags,
}

VK3D_Image_Kind :: enum u8 {
    Plain,      // 2D, or 3D when d > 1
    Array,      // 2D array of `layers`
    Cube,       // six faces
    Cube_Array, // `layers` cubes
}

// d > 1 makes a 3D image; `kind` and `layers` make arrays and cubes. With
// `mips` > 1 (usage needs .TRANSFER_SRC) vk3d_image_upload builds
// the chain from the base level (vk3d_mip_count gives the full chain).
vk3d_image_create :: proc(
    r: ^VK3D_Renderer, w, h, d: u32, format: vk.Format, usage: vk.ImageUsageFlags, aspect: vk.ImageAspectFlags = {.COLOR},
    kind := VK3D_Image_Kind.Plain, layers: u32 = 1, mips: u32 = 1,
) -> (img: VK3D_Image, ok: bool) {
    img.format = format
    img.mips = max(mips, 1)
    img.aspect = aspect
    img.w, img.h, img.d = w, h, max(d, 1)
    view_type := vk.ImageViewType.D2
    flags: vk.ImageCreateFlags
    switch kind {
    case .Plain:
        img.layers = 1
        if img.d > 1 { view_type = .D3 }
    case .Array:
        img.layers = max(layers, 1)
        view_type = .D2_ARRAY
    case .Cube:
        img.layers = 6
        view_type = .CUBE
        flags = {.CUBE_COMPATIBLE}
    case .Cube_Array:
        img.layers = 6 * max(layers, 1)
        view_type = .CUBE_ARRAY
        flags = {.CUBE_COMPATIBLE}
    }
    ici := vk.ImageCreateInfo{
        sType         = .IMAGE_CREATE_INFO,
        flags         = flags,
        imageType     = img.d > 1 ? .D3 : .D2,
        format        = format,
        extent        = {width = w, height = h, depth = img.d},
        mipLevels     = img.mips,
        arrayLayers   = img.layers,
        samples       = {._1},
        tiling        = .OPTIMAL,
        usage         = usage,
        sharingMode   = .EXCLUSIVE,
        initialLayout = .UNDEFINED,
    }
    if vk.CreateImage(r.device, &ici, nil, &img.image) != .SUCCESS { return img, false }
    req: vk.MemoryRequirements
    vk.GetImageMemoryRequirements(r.device, img.image, &req)
    mai := vk.MemoryAllocateInfo{
        sType           = .MEMORY_ALLOCATE_INFO,
        allocationSize  = req.size,
        memoryTypeIndex = vk3d_find_memory_type(r, req.memoryTypeBits, {.DEVICE_LOCAL}),
    }
    if vk.AllocateMemory(r.device, &mai, nil, &img.memory) != .SUCCESS { return img, false }
    vk.BindImageMemory(r.device, img.image, img.memory, 0)
    vci := vk.ImageViewCreateInfo{
        sType            = .IMAGE_VIEW_CREATE_INFO,
        image            = img.image,
        viewType         = view_type,
        format           = format,
        subresourceRange = {aspectMask = aspect, levelCount = img.mips, layerCount = img.layers},
    }
    if vk.CreateImageView(r.device, &vci, nil, &img.view) != .SUCCESS { return img, false }
    return img, true
}

// Levels of a full mip chain: floor(log2(max(w, h))) + 1.
vk3d_mip_count :: proc "contextless" (w, h: u32) -> u32 {
    n: u32 = 1
    for m := max(w, h); m > 1; m >>= 1 { n += 1 }
    return n
}

vk3d_image_destroy :: proc(r: ^VK3D_Renderer, img: ^VK3D_Image) {
    if img.view != 0 { vk3d_descriptors_invalidate(r) }
    if img.view != 0 { vk.DestroyImageView(r.device, img.view, nil) }
    if img.image != 0 { vk.DestroyImage(r.device, img.image, nil) }
    if img.memory != 0 { vk.FreeMemory(r.device, img.memory, nil) }
    img^ = {}
}

// Fill the whole image from tightly packed texels and leave it readable by
// shaders (layers follow each other in `data`). Waits for the copy.
vk3d_image_upload :: proc(r: ^VK3D_Renderer, img: ^VK3D_Image, data: []u8) -> bool {
    if len(data) == 0 { return false }
    staging, staging_mem := vk3d_create_buffer(r, vk.DeviceSize(len(data)), {.TRANSFER_SRC}, {.HOST_VISIBLE, .HOST_COHERENT})
    if staging == 0 || staging_mem == 0 { return false }
    defer {
        vk.DestroyBuffer(r.device, staging, nil)
        vk.FreeMemory(r.device, staging_mem, nil)
    }
    mapped: rawptr
    if vk.MapMemory(r.device, staging_mem, 0, vk.DeviceSize(len(data)), {}, &mapped) != .SUCCESS { return false }
    mem.copy_non_overlapping(mapped, raw_data(data), len(data))
    vk.UnmapMemory(r.device, staging_mem)
    cmd := vk3d_begin_one_shot(r)
    aspect := img.aspect == {} ? vk.ImageAspectFlags{.COLOR} : img.aspect
    readable: vk.ImageLayout = .DEPTH in aspect ? .DEPTH_STENCIL_READ_ONLY_OPTIMAL : .SHADER_READ_ONLY_OPTIMAL
    vk3d_transition(cmd, img.image, &img.layout, .TRANSFER_DST_OPTIMAL, aspect, discard = true)
    region := vk.BufferImageCopy{
        imageSubresource = {aspectMask = aspect, layerCount = max(img.layers, 1)},
        imageExtent      = {width = img.w, height = img.h, depth = img.d},
    }
    vk.CmdCopyBufferToImage(cmd, staging, img.image, .TRANSFER_DST_OPTIMAL, 1, &region)
    if img.mips > 1 {
        // each level from the one above it, as GL's GenerateMipmap; every
        // level ends readable, which is what img.layout then says
        mw, mh, md := i32(img.w), i32(img.h), i32(img.d)
        for level in 1 ..< img.mips {
            above := vk.ImageLayout.TRANSFER_DST_OPTIMAL
            vk3d_transition(cmd, img.image, &above, .TRANSFER_SRC_OPTIMAL, aspect, base_level = level - 1, levels = 1)
            nw, nh, nd := max(mw / 2, 1), max(mh / 2, 1), max(md / 2, 1)
            blit := vk.ImageBlit{
                srcSubresource = {aspectMask = aspect, mipLevel = level - 1, layerCount = max(img.layers, 1)},
                srcOffsets     = {{0, 0, 0}, {mw, mh, md}},
                dstSubresource = {aspectMask = aspect, mipLevel = level, layerCount = max(img.layers, 1)},
                dstOffsets     = {{0, 0, 0}, {nw, nh, nd}},
            }
            vk.CmdBlitImage(cmd, img.image, .TRANSFER_SRC_OPTIMAL, img.image, .TRANSFER_DST_OPTIMAL, 1, &blit, .LINEAR)
            vk3d_transition(cmd, img.image, &above, readable, aspect, base_level = level - 1, levels = 1)
            mw, mh, md = nw, nh, nd
        }
        last := vk.ImageLayout.TRANSFER_DST_OPTIMAL
        vk3d_transition(cmd, img.image, &last, readable, aspect, base_level = img.mips - 1, levels = 1)
        img.layout = readable
    } else {
        vk3d_transition(cmd, img.image, &img.layout, readable, aspect)
    }
    vk3d_end_one_shot(r, cmd)
    return true
}

// Fill a 2D image or array whose mip chain comes ready-made (block-compressed
// textures): `levels` holds each level's bytes (an array's layers one after
// another), base level first, and the
// image must have been created with that many mips. Waits for the copy.
vk3d_image_upload_levels :: proc(r: ^VK3D_Renderer, img: ^VK3D_Image, levels: [][]u8) -> bool {
    if len(levels) == 0 || u32(len(levels)) != img.mips { return false }
    total := 0
    for l in levels { total += len(l) }
    if total == 0 { return false }
    staging, staging_mem := vk3d_create_buffer(r, vk.DeviceSize(total), {.TRANSFER_SRC}, {.HOST_VISIBLE, .HOST_COHERENT})
    if staging == 0 || staging_mem == 0 { return false }
    defer {
        vk.DestroyBuffer(r.device, staging, nil)
        vk.FreeMemory(r.device, staging_mem, nil)
    }
    mapped: rawptr
    if vk.MapMemory(r.device, staging_mem, 0, vk.DeviceSize(total), {}, &mapped) != .SUCCESS { return false }
    regions := make([]vk.BufferImageCopy, len(levels), context.temp_allocator)
    at := 0
    for l, i in levels {
        mem.copy_non_overlapping(rawptr(uintptr(mapped) + uintptr(at)), raw_data(l), len(l))
        regions[i] = {
            bufferOffset     = vk.DeviceSize(at),
            imageSubresource = {aspectMask = {.COLOR}, mipLevel = u32(i), layerCount = max(img.layers, 1)},
            imageExtent      = {width = max(img.w >> u32(i), 1), height = max(img.h >> u32(i), 1), depth = 1},
        }
        at += len(l)
    }
    vk.UnmapMemory(r.device, staging_mem)
    cmd := vk3d_begin_one_shot(r)
    vk3d_transition(cmd, img.image, &img.layout, .TRANSFER_DST_OPTIMAL, discard = true)
    vk.CmdCopyBufferToImage(cmd, staging, img.image, .TRANSFER_DST_OPTIMAL, u32(len(regions)), raw_data(regions))
    vk3d_transition(cmd, img.image, &img.layout, .SHADER_READ_ONLY_OPTIMAL)
    vk3d_end_one_shot(r, cmd)
    return true
}

// What every program shares: fallback textures for samplers nothing was
// bound to (GL samples an unbound unit as black) and the fullscreen quad.
VK3D_Program_Shared :: struct {
    ready:    bool,
    black_2d: VK3D_Image,
    black_3d: VK3D_Image,
    black_cube:  VK3D_Image,
    black_array: VK3D_Image,
    // shadow samplers nothing was bound to read "lit": depth 1 everywhere
    far_array:      VK3D_Image, // sampler2DArrayShadow
    far_cube_array: VK3D_Image, // samplerCubeArrayShadow
    quad:     vk.Buffer, // 6 vertices: x, y, u, v (gl3d's fullscreen quad)
    quad_mem: vk.DeviceMemory,
    // what a mesh draw reads when the mesh has no such attribute
    // (VK3D_Vertex_Constants, bound with stride 0)
    constants:     vk.Buffer,
    constants_mem: vk.DeviceMemory,
    // samplerBuffer and storage buffers nothing was bound to: zeros
    zero:      vk.Buffer,
    zero_mem:  vk.DeviceMemory,
    zero_view: vk.BufferView, // RGBA32F texels
}

// GL's constant vertex attributes: Vulkan has none, so a mesh draw binds this
// one record with stride 0 for the attributes its buffers do not carry.
VK3D_Vertex_Constants :: struct {
    color: [4]f32,              // location 10: white
    inst:  matrix[4, 4]f32,     // 6..9: identity
    tint:  [4]f32,              // 11: white
    anim:  [4]f32,              // 12: zero
}

VK3D_ZERO_BYTES :: 1024

@(private)
vk3d_program_shared_init :: proc(r: ^VK3D_Renderer) -> bool {
    s := &r.prog
    if s.ready { return true }
    black := [4]u8{0, 0, 0, 255}
    ok2, ok3: bool
    s.black_2d, ok2 = vk3d_image_create(r, 1, 1, 1, .R8G8B8A8_UNORM, {.SAMPLED, .TRANSFER_DST})
    s.black_3d, ok3 = vk3d_image_create(r, 2, 2, 2, .R8G8B8A8_UNORM, {.SAMPLED, .TRANSFER_DST})
    if !ok2 || !ok3 { return false }
    black8: [32]u8
    for i in 0 ..< 8 { black8[i * 4 + 3] = 255 }
    if !vk3d_image_upload(r, &s.black_2d, black[:]) || !vk3d_image_upload(r, &s.black_3d, black8[:]) { return false }
    okc, oka, okf, okq: bool
    s.black_cube, okc = vk3d_image_create(r, 1, 1, 1, .R8G8B8A8_UNORM, {.SAMPLED, .TRANSFER_DST}, kind = .Cube)
    s.black_array, oka = vk3d_image_create(r, 1, 1, 1, .R8G8B8A8_UNORM, {.SAMPLED, .TRANSFER_DST}, kind = .Array)
    s.far_array, okf = vk3d_image_create(r, 1, 1, 1, .D32_SFLOAT, {.SAMPLED, .TRANSFER_DST, .DEPTH_STENCIL_ATTACHMENT}, {.DEPTH}, .Array)
    s.far_cube_array, okq = vk3d_image_create(r, 1, 1, 1, .D32_SFLOAT, {.SAMPLED, .TRANSFER_DST, .DEPTH_STENCIL_ATTACHMENT}, {.DEPTH}, .Cube_Array)
    if !okc || !oka || !okf || !okq { return false }
    far := [6]f32{1, 1, 1, 1, 1, 1}
    far_bytes := (cast([^]u8)&far[0])[:size_of(far)]
    if !vk3d_image_upload(r, &s.black_cube, black8[:24]) || !vk3d_image_upload(r, &s.black_array, black[:]) ||
       !vk3d_image_upload(r, &s.far_array, far_bytes[:4]) || !vk3d_image_upload(r, &s.far_cube_array, far_bytes) {
        return false
    }
    quad := [24]f32{
        -1, -1, 0, 0,
         1, -1, 1, 0,
         1,  1, 1, 1,
        -1, -1, 0, 0,
         1,  1, 1, 1,
        -1,  1, 0, 1,
    }
    s.quad, s.quad_mem = vk3d_create_buffer(r, size_of(quad), {.VERTEX_BUFFER}, {.HOST_VISIBLE, .HOST_COHERENT})
    if s.quad == 0 || s.quad_mem == 0 { return false }
    mapped: rawptr
    if vk.MapMemory(r.device, s.quad_mem, 0, size_of(quad), {}, &mapped) != .SUCCESS { return false }
    mem.copy_non_overlapping(mapped, &quad[0], size_of(quad))
    vk.UnmapMemory(r.device, s.quad_mem)

    consts := VK3D_Vertex_Constants{color = {1, 1, 1, 1}, inst = 1, tint = {1, 1, 1, 1}}
    s.constants, s.constants_mem = vk3d_create_buffer(r, size_of(consts), {.VERTEX_BUFFER}, {.HOST_VISIBLE, .HOST_COHERENT})
    if s.constants == 0 || s.constants_mem == 0 { return false }
    if vk.MapMemory(r.device, s.constants_mem, 0, size_of(consts), {}, &mapped) != .SUCCESS { return false }
    mem.copy_non_overlapping(mapped, &consts, size_of(consts))
    vk.UnmapMemory(r.device, s.constants_mem)

    s.zero, s.zero_mem = vk3d_create_buffer(r, VK3D_ZERO_BYTES, {.UNIFORM_TEXEL_BUFFER, .STORAGE_BUFFER}, {.HOST_VISIBLE, .HOST_COHERENT})
    if s.zero == 0 || s.zero_mem == 0 { return false }
    if vk.MapMemory(r.device, s.zero_mem, 0, VK3D_ZERO_BYTES, {}, &mapped) != .SUCCESS { return false }
    mem.zero(mapped, VK3D_ZERO_BYTES)
    vk.UnmapMemory(r.device, s.zero_mem)
    bvi := vk.BufferViewCreateInfo{
        sType = .BUFFER_VIEW_CREATE_INFO, buffer = s.zero, format = .R32G32B32A32_SFLOAT, range = vk.DeviceSize(vk.WHOLE_SIZE),
    }
    if vk.CreateBufferView(r.device, &bvi, nil, &s.zero_view) != .SUCCESS { return false }
    s.ready = true
    return true
}

@(private)
vk3d_program_shared_destroy :: proc(r: ^VK3D_Renderer) {
    s := &r.prog
    vk3d_image_destroy(r, &s.black_2d)
    vk3d_image_destroy(r, &s.black_3d)
    vk3d_image_destroy(r, &s.black_cube)
    vk3d_image_destroy(r, &s.black_array)
    vk3d_image_destroy(r, &s.far_array)
    vk3d_image_destroy(r, &s.far_cube_array)
    if s.quad != 0 { vk.DestroyBuffer(r.device, s.quad, nil) }
    if s.quad_mem != 0 { vk.FreeMemory(r.device, s.quad_mem, nil) }
    if s.constants != 0 { vk.DestroyBuffer(r.device, s.constants, nil) }
    if s.constants_mem != 0 { vk.FreeMemory(r.device, s.constants_mem, nil) }
    if s.zero_view != 0 { vk.DestroyBufferView(r.device, s.zero_view, nil) }
    if s.zero != 0 { vk.DestroyBuffer(r.device, s.zero, nil) }
    if s.zero_mem != 0 { vk.FreeMemory(r.device, s.zero_mem, nil) }
    s^ = {}
}

VK3D_Sampler_Dim :: enum u8 { D2, D3, Other, Cube, Array, Array_Shadow, Cube_Array_Shadow, Texel_Buffer }

// The fallback a sampler of this GLSL type can take (.Other: none).
// samplerBuffer is a texel buffer, not an image: it binds a buffer view.
vk3d_sampler_dim :: proc "contextless" (glsl_type: string) -> VK3D_Sampler_Dim {
    switch glsl_type {
    case "sampler2D": return .D2
    case "sampler3D": return .D3
    case "samplerCube": return .Cube
    case "sampler2DArray": return .Array
    case "sampler2DArrayShadow": return .Array_Shadow
    case "samplerCubeArrayShadow": return .Cube_Array_Shadow
    case "samplerBuffer", "isamplerBuffer", "usamplerBuffer": return .Texel_Buffer
    }
    return .Other
}

VK3D_Program_Sampler :: struct {
    name:    string, // owned by the program's report
    binding: u32,
    dim:     VK3D_Sampler_Dim,
    view:    vk.ImageView, // 0: the fallback
    sampler: vk.Sampler,
    layout:  vk.ImageLayout, // the layout the image is in when sampled
    texels:  vk.BufferView,  // .Texel_Buffer: 0 reads zeros
}

VK3D_Program_Storage :: struct {
    name:    string,
    binding: u32,
    buffer:  vk.Buffer, // 0: zeros (VK3D_ZERO_BYTES of them)
    offset:  vk.DeviceSize,
    size:    vk.DeviceSize,
}

// A storage image, bound in .GENERAL.
VK3D_Program_Image :: struct {
    name:    string,
    binding: u32,
    view:    vk.ImageView, // one level; there is no fallback
}

VK3D_Program_Block :: struct {
    name:    string,
    binding: u32,
}

VK3D_Program :: struct {
    name:        string,
    vert, frag:  vk.ShaderModule,
    comp:        vk.ShaderModule, // a compute program has only this stage
    compute:     vk.Pipeline,
    set_layouts: [4]vk.DescriptorSetLayout,
    set_used:    [4]bool,
    layout:      vk.PipelineLayout,
    report:      R3D_Vk_Port_Report, // owns the names below
    blocks:      [dynamic]VK3D_Program_Block,
    samplers:    [dynamic]VK3D_Program_Sampler,
    storage:     [dynamic]VK3D_Program_Storage, // the storage buffers its code reaches
    images:      [dynamic]VK3D_Program_Image,   // the storage images its code reaches
    draw:        []u8, // VeDraw, std140 (report.members)
    pipelines:   map[u64]vk.Pipeline,
    live:        map[[2]u32]bool, // (set, binding) the compiled code reaches (vk3d_spirv_bindings)
    vertex_inputs: map[u32]bool,  // input locations of the compiled vertex stage
    warned:      map[string]bool, // one message per missing input
    cache:       [3]map[u64]vk.DescriptorSet, // this frame's block, texture and storage sets by what they hold
    cache_epoch: u64, // r.desc_epoch the cache belongs to
}

VK3D_Vertex_Layout :: enum u8 {
    None, // the shader builds positions from gl_VertexIndex
    Post, // vec2 position, vec2 uv (the fullscreen quad)
    Skin,       // R3D_Skin_Vertex at 0..5; colour, instance matrix, tint and pose row constant
    Skin_Color, // the same with a [4]f32 colour stream at location 10
    Grid,       // one vec3 at location 0, indexed (the terrain's chunk grid)
    Instances,  // no vertex stream: one mat4 per instance at 6..9 (mesh.instances), positions from gl_VertexIndex
}

// The buffers of an indexed mesh draw (vk3d_program_draw).
VK3D_Draw_Mesh :: struct {
    vbo:         vk.Buffer, // R3D_Skin_Vertex (.Grid: [3]f32)
    ibo:         vk.Buffer, // u32
    colors:      vk.Buffer, // .Skin_Color
    index_count: u32,
    // instanced draws (state.instanced): one mat4 per instance, read at
    // locations 6..9 in place of the constant identity
    instances:       vk.Buffer,
    instance_offset: vk.DeviceSize,
    instance_count:  u32,
    // with `indirect`, the draw is one VkDrawIndexedIndirectCommand read from
    // it at indirect_offset (index_count and instance_count are then unused)
    indirect:        vk.Buffer,
    indirect_offset: vk.DeviceSize,
    // with `counts` too, up to max_draws commands, as many as the u32 at count_offset says
    counts:          vk.Buffer,
    count_offset:    vk.DeviceSize,
    max_draws:       u32,
}

VK3D_Blend :: enum u8 { Opaque, Alpha, Additive, Multiply, Over } // Multiply: GL's BlendFunc(DST_COLOR, ZERO); Over: (ONE, SRC_ALPHA), alpha = what shows through
VK3D_Cull :: enum u8 { None, Back, Front }

// Everything a pipeline is baked for. Viewport and scissor are dynamic.
VK3D_Pipeline_State :: struct {
    color_formats: [VK3D_MAX_COLOR_ATTACHMENTS]vk.Format,
    color_count:   int,
    depth_format:  vk.Format, // .UNDEFINED: no depth attachment
    depth_test:    bool,
    depth_write:   bool,
    depth_compare: vk.CompareOp,
    vertex:        VK3D_Vertex_Layout,
    blend:         VK3D_Blend,
    cull:          VK3D_Cull,
    depth_bias:    bool, // shadow casters: GL's glPolygonOffset(1.5, 2.0)
    depth_bias_pull: bool, // with depth_bias, towards the camera: glPolygonOffset(-1, -4) (the motion pass)
    depth_bias_point: bool, // with depth_bias, a local light's cube: glPolygonOffset(1.5, 4.0)
    instanced:     bool, // mesh draws: locations 6..9 from a per-instance mat4 stream
    no_color:      bool, // depth only: nothing is written to the colour attachments (GL's ColorMask off)
    strip:         bool, // a triangle strip (the default is a list)
}

// Equal states give equal keys (field by field: struct padding is not hashed).
vk3d_pipeline_state_key :: proc(s: VK3D_Pipeline_State) -> u64 {
    v := [VK3D_MAX_COLOR_ATTACHMENTS + 14]u32{}
    n := max(min(s.color_count, VK3D_MAX_COLOR_ATTACHMENTS), 0)
    for i in 0 ..< n { v[i] = u32(s.color_formats[i]) }
    k := VK3D_MAX_COLOR_ATTACHMENTS
    v[k + 0] = u32(n)
    v[k + 1] = u32(s.depth_format)
    v[k + 2] = u32(s.depth_test)
    v[k + 3] = u32(s.depth_write)
    v[k + 4] = u32(s.depth_compare)
    v[k + 5] = u32(s.vertex)
    v[k + 6] = u32(s.blend)
    v[k + 7] = u32(s.cull)
    v[k + 8] = u32(s.depth_bias)
    v[k + 9] = u32(s.instanced)
    v[k + 10] = u32(s.depth_bias_point)
    v[k + 11] = u32(s.no_color)
    v[k + 12] = u32(s.strip)
    v[k + 13] = u32(s.depth_bias_pull)
    return hash.fnv64a(mem.slice_to_bytes(v[:]))
}

// A block of set 0 for one draw: `size` bytes at `offset` in the frame's ring.
VK3D_Block_Bind :: struct {
    name:   string,
    offset: u32,
    size:   u32,
}

@(private="file")
warn_once :: proc(p: ^VK3D_Program, what, name: string) {
    key := fmt.tprintf("%s %s", what, name)
    if key in p.warned { return }
    p.warned[strings.clone(key)] = true
    report_eprintln("vk3d: program", p.name, what, name)
}

// Port, compile and wrap one gl3d program. nil when it cannot be built (the
// reason is reported).
vk3d_program_create :: proc(r: ^VK3D_Renderer, src: GL3D_Shader_Source) -> ^VK3D_Program {
    is_compute := len(src.comp) > 0
    if is_compute ? (len(src.vert) > 0 || len(src.frag) > 0) : (len(src.vert) == 0 || len(src.frag) == 0) {
        report_eprintln("vk3d: program", src.name, "needs a vertex and a fragment stage, or a compute stage alone")
        return nil
    }
    if !vk3d_program_shared_init(r) {
        report_eprintln("vk3d: shared program resources failed")
        return nil
    }
    src := src
    if r.ray_query {
        if r.rt_shadows { src.rt += {.Shadows} }
        if r.rt_reflections { src.rt += {.Reflections} }
    }
    p := new(VK3D_Program)
    p.name = strings.clone(src.name)
    ported: [R3D_Shader_Stage]string
    ported, p.report = r3d_glsl_vk_port_program(src)
    defer for s in ported { delete(s) }
    fail :: proc(r: ^VK3D_Renderer, p: ^VK3D_Program) -> ^VK3D_Program {
        vk3d_program_destroy(r, p)
        return nil
    }
    modules := [R3D_Shader_Stage]^vk.ShaderModule{.Vertex = &p.vert, .Fragment = &p.frag, .Compute = &p.comp}
    visible: vk.ShaderStageFlags = is_compute ? {.COMPUTE} : {.VERTEX, .FRAGMENT}
    for stage in R3D_Shader_Stage {
        if (stage == .Compute) != is_compute { continue }
        words, ok := vk3d_spirv_get(src.name, ported[stage], stage, context.temp_allocator)
        if !ok { return fail(r, p) }
        vk3d_spirv_bindings(words, &p.live)
        if stage == .Vertex { vk3d_spirv_inputs(words, &p.vertex_inputs) }
        ci := vk.ShaderModuleCreateInfo{
            sType    = .SHADER_MODULE_CREATE_INFO,
            codeSize = len(words) * 4,
            pCode    = raw_data(words),
        }
        if vk.CreateShaderModule(r.device, &ci, nil, modules[stage]) != .SUCCESS {
            report_eprintln("vk3d: shader module creation failed for", src.name)
            return fail(r, p)
        }
    }

    set_bindings: [4][dynamic]vk.DescriptorSetLayoutBinding
    for &b in set_bindings { b = make([dynamic]vk.DescriptorSetLayoutBinding, context.temp_allocator) }
    for b in p.report.bindings {
        switch b.set {
        case VK_PORT_SET_FRAME:
            append(&p.blocks, VK3D_Program_Block{name = b.name, binding = u32(b.binding)})
            append(&set_bindings[b.set], vk.DescriptorSetLayoutBinding{
                binding = u32(b.binding), descriptorType = .UNIFORM_BUFFER, descriptorCount = 1, stageFlags = visible,
            })
        case VK_PORT_SET_TEXTURES:
            dim := vk3d_sampler_dim(b.type)
            append(&p.samplers, VK3D_Program_Sampler{name = b.name, binding = u32(b.binding), dim = dim})
            append(&set_bindings[b.set], vk.DescriptorSetLayoutBinding{
                binding = u32(b.binding), descriptorType = dim == .Texel_Buffer ? .UNIFORM_TEXEL_BUFFER : .COMBINED_IMAGE_SAMPLER,
                descriptorCount = 1, stageFlags = visible,
            })
        case VK_PORT_SET_STORAGE:
            // declared so the layout matches the shader. A buffer the code
            // reaches is bound (zeros until vk3d_program_storage gives one);
            // one it does not reach may stay unbound.
            if ([2]u32{u32(b.set), u32(b.binding)}) in p.live {
                if b.type == "buffer" {
                    append(&p.storage, VK3D_Program_Storage{name = b.name, binding = u32(b.binding)})
                } else {
                    append(&p.images, VK3D_Program_Image{name = b.name, binding = u32(b.binding)})
                }
            }
            append(&set_bindings[b.set], vk.DescriptorSetLayoutBinding{
                binding = u32(b.binding), descriptorType = b.type == "buffer" ? .STORAGE_BUFFER : .STORAGE_IMAGE,
                descriptorCount = 1, stageFlags = visible,
            })
        }
    }
    if p.report.draw_bytes > 0 {
        p.draw = make([]u8, p.report.draw_bytes)
        append(&set_bindings[VK_PORT_SET_DRAW], vk.DescriptorSetLayoutBinding{
            binding = 0, descriptorType = .UNIFORM_BUFFER, descriptorCount = 1, stageFlags = visible,
        })
    }
    for &b, i in set_bindings {
        p.set_used[i] = len(b) > 0 && (i != VK_PORT_SET_STORAGE || len(p.storage) + len(p.images) > 0)
        ci := vk.DescriptorSetLayoutCreateInfo{
            sType        = .DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
            bindingCount = u32(len(b)),
            pBindings    = len(b) > 0 ? raw_data(b) : nil,
        }
        if vk.CreateDescriptorSetLayout(r.device, &ci, nil, &p.set_layouts[i]) != .SUCCESS { return fail(r, p) }
    }
    lci := vk.PipelineLayoutCreateInfo{
        sType          = .PIPELINE_LAYOUT_CREATE_INFO,
        setLayoutCount = 4,
        pSetLayouts    = &p.set_layouts[0],
    }
    if vk.CreatePipelineLayout(r.device, &lci, nil, &p.layout) != .SUCCESS { return fail(r, p) }
    if is_compute {
        cci := vk.ComputePipelineCreateInfo{
            sType  = .COMPUTE_PIPELINE_CREATE_INFO,
            stage  = {sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.COMPUTE}, module = p.comp, pName = "main"},
            layout = p.layout,
        }
        if vk.CreateComputePipelines(r.device, 0, 1, &cci, nil, &p.compute) != .SUCCESS {
            report_eprintln("vk3d: compute pipeline creation failed for", src.name)
            return fail(r, p)
        }
    }
    return p
}

// Waits for the GPU: a frame in flight may still use the program.
vk3d_program_destroy :: proc(r: ^VK3D_Renderer, p: ^VK3D_Program) {
    if p == nil { return }
    vk.DeviceWaitIdle(r.device)
    for _, pipe in p.pipelines { vk.DestroyPipeline(r.device, pipe, nil) }
    delete(p.pipelines)
    if p.layout != 0 { vk.DestroyPipelineLayout(r.device, p.layout, nil) }
    for l in p.set_layouts { if l != 0 { vk.DestroyDescriptorSetLayout(r.device, l, nil) } }
    if p.vert != 0 { vk.DestroyShaderModule(r.device, p.vert, nil) }
    if p.frag != 0 { vk.DestroyShaderModule(r.device, p.frag, nil) }
    if p.comp != 0 { vk.DestroyShaderModule(r.device, p.comp, nil) }
    if p.compute != 0 { vk.DestroyPipeline(r.device, p.compute, nil) }
    for k in p.warned { delete(k) }
    delete(p.warned)
    for c in p.cache { delete(c) }
    delete(p.live)
    delete(p.vertex_inputs)
    delete(p.blocks)
    delete(p.samplers)
    delete(p.storage)
    delete(p.images)
    delete(p.draw)
    r3d_vk_port_report_destroy(&p.report)
    delete(p.name)
    free(p)
}

// Where a loose uniform lives in p.draw.
vk3d_program_member :: proc(p: ^VK3D_Program, name: string) -> (m: R3D_Vk_Port_Member, ok: bool) {
    for x in p.report.members { if x.name == name { return x, true } }
    return {}, false
}

// Set a loose uniform from raw std140 bytes of its type (one element, or
// `count` elements `elem` bytes each for an array). False when the program
// has no such uniform (as glUniform with location -1: nothing happens).
vk3d_program_set_raw :: proc(p: ^VK3D_Program, name: string, type: string, data: rawptr, elem: int, count := 1) -> bool {
    m, ok := vk3d_program_member(p, name)
    if !ok { return false }
    if m.type != type {
        warn_once(p, fmt.tprintf("uniform set as %s but declared %s:", type, m.type), name)
        return false
    }
    n := min(count, m.count)
    for i in 0 ..< n {
        mem.copy(&p.draw[m.offset + i * m.stride], rawptr(uintptr(data) + uintptr(i * elem)), elem)
    }
    return true
}

vk3d_program_set_f32 :: proc(p: ^VK3D_Program, name: string, v: f32) -> bool {
    v := v
    return vk3d_program_set_raw(p, name, "float", &v, 4)
}
vk3d_program_set_i32 :: proc(p: ^VK3D_Program, name: string, v: i32) -> bool {
    v := v
    return vk3d_program_set_raw(p, name, "int", &v, 4)
}
vk3d_program_set_vec2 :: proc(p: ^VK3D_Program, name: string, v: [2]f32) -> bool {
    v := v
    return vk3d_program_set_raw(p, name, "vec2", &v, 8)
}
vk3d_program_set_vec3 :: proc(p: ^VK3D_Program, name: string, v: [3]f32) -> bool {
    v := v
    return vk3d_program_set_raw(p, name, "vec3", &v, 12)
}
vk3d_program_set_vec4 :: proc(p: ^VK3D_Program, name: string, v: [4]f32) -> bool {
    v := v
    return vk3d_program_set_raw(p, name, "vec4", &v, 16)
}
vk3d_program_set_mat4 :: proc(p: ^VK3D_Program, name: string, v: matrix[4, 4]f32) -> bool {
    v := v
    return vk3d_program_set_raw(p, name, "mat4", &v, 64)
}
vk3d_program_set :: proc{
    vk3d_program_set_f32, vk3d_program_set_i32, vk3d_program_set_vec2,
    vk3d_program_set_vec3, vk3d_program_set_vec4, vk3d_program_set_mat4,
}

// The texture a sampler reads from the next draw on (view 0: the fallback).
// Depth images are sampled in .DEPTH_STENCIL_READ_ONLY_OPTIMAL: pass it.
vk3d_program_texture :: proc(p: ^VK3D_Program, name: string, view: vk.ImageView, sampler: vk.Sampler, layout: vk.ImageLayout = .SHADER_READ_ONLY_OPTIMAL) -> bool {
    for &s in p.samplers {
        if s.name == name {
            s.view, s.sampler, s.layout = view, sampler, layout
            return true
        }
    }
    return false
}

// The buffer view a samplerBuffer reads (0: zeros).
vk3d_program_texels :: proc(p: ^VK3D_Program, name: string, view: vk.BufferView) -> bool {
    for &s in p.samplers {
        if s.name == name && s.dim == .Texel_Buffer {
            s.texels = view
            return true
        }
    }
    return false
}

// The image level a storage image reads or writes; it must be in .GENERAL.
vk3d_program_image :: proc(p: ^VK3D_Program, name: string, view: vk.ImageView) -> bool {
    for &m in p.images { if m.name == name { m.view = view; return true } }
    return false
}

// The buffer a storage block reads (0: zeros).
vk3d_program_storage :: proc(p: ^VK3D_Program, name: string, buffer: vk.Buffer, offset, size: vk.DeviceSize) -> bool {
    for &s in p.storage {
        if s.name == name {
            s.buffer, s.offset, s.size = buffer, offset, size
            return true
        }
    }
    return false
}

@(private="file")
program_pipeline :: proc(r: ^VK3D_Renderer, p: ^VK3D_Program, s: VK3D_Pipeline_State) -> (vk.Pipeline, bool) {
    key := vk3d_pipeline_state_key(s)
    if pipe, ok := p.pipelines[key]; ok { return pipe, pipe != 0 }
    stages := [2]vk.PipelineShaderStageCreateInfo{
        {sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.VERTEX}, module = p.vert, pName = "main"},
        {sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.FRAGMENT}, module = p.frag, pName = "main"},
    }
    vbind := vk.VertexInputBindingDescription{binding = 0, stride = 16, inputRate = .VERTEX}
    vattr := [2]vk.VertexInputAttributeDescription{
        {location = 0, binding = 0, format = .R32G32_SFLOAT, offset = 0},
        {location = 1, binding = 0, format = .R32G32_SFLOAT, offset = 8},
    }
    vertex := vk.PipelineVertexInputStateCreateInfo{sType = .PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO}
    // mesh draws: binding 0 the vertices, 1 the constants (stride 0: every
    // vertex and instance reads the same record), 2 the colour stream
    C :: VK3D_Vertex_Constants
    // binding 2 is the colour stream when there is one (the constants again
    // otherwise, so the binding numbers stay put), 3 the instance matrices
    mbind := [4]vk.VertexInputBindingDescription{
        {binding = 0, stride = R3D_SKIN_VERTEX_STRIDE, inputRate = .VERTEX},
        {binding = 1, stride = 0, inputRate = .VERTEX},
        {binding = 2, stride = s.vertex == .Skin_Color ? size_of([4]f32) : 0, inputRate = .VERTEX},
        {binding = 3, stride = size_of(matrix[4, 4]f32), inputRate = .INSTANCE},
    }
    ib: u32 = s.instanced ? 3 : 1
    io: u32 = s.instanced ? 0 : u32(offset_of(C, inst))
    colored := s.vertex == .Skin_Color
    mattr := [13]vk.VertexInputAttributeDescription{
        {location = 0, binding = 0, format = .R32G32B32_SFLOAT, offset = u32(offset_of(R3D_Skin_Vertex, pos))},
        {location = 1, binding = 0, format = .R32G32B32_SFLOAT, offset = u32(offset_of(R3D_Skin_Vertex, normal))},
        {location = 2, binding = 0, format = .R32G32_SFLOAT, offset = u32(offset_of(R3D_Skin_Vertex, uv))},
        {location = 3, binding = 0, format = .R32G32B32A32_SFLOAT, offset = u32(offset_of(R3D_Skin_Vertex, tangent))},
        {location = 4, binding = 0, format = .R16G16B16A16_UINT, offset = u32(offset_of(R3D_Skin_Vertex, joints))},
        {location = 5, binding = 0, format = .R32G32B32A32_SFLOAT, offset = u32(offset_of(R3D_Skin_Vertex, weights))},
        {location = 6, binding = ib, format = .R32G32B32A32_SFLOAT, offset = io},
        {location = 7, binding = ib, format = .R32G32B32A32_SFLOAT, offset = io + 16},
        {location = 8, binding = ib, format = .R32G32B32A32_SFLOAT, offset = io + 32},
        {location = 9, binding = ib, format = .R32G32B32A32_SFLOAT, offset = io + 48},
        {location = 10, binding = colored ? 2 : 1, format = .R32G32B32A32_SFLOAT, offset = colored ? 0 : u32(offset_of(C, color))},
        {location = 11, binding = 1, format = .R32G32B32A32_SFLOAT, offset = u32(offset_of(C, tint))},
        {location = 12, binding = 1, format = .R32G32B32A32_SFLOAT, offset = u32(offset_of(C, anim))},
    }
    gbind := vk.VertexInputBindingDescription{binding = 0, stride = size_of([3]f32), inputRate = .VERTEX}
    gattr := vk.VertexInputAttributeDescription{location = 0, binding = 0, format = .R32G32B32_SFLOAT, offset = 0}
    ibind := vk.VertexInputBindingDescription{binding = 0, stride = size_of(matrix[4, 4]f32), inputRate = .INSTANCE}
    iattr := [4]vk.VertexInputAttributeDescription{
        {location = 6, binding = 0, format = .R32G32B32A32_SFLOAT, offset = 0},
        {location = 7, binding = 0, format = .R32G32B32A32_SFLOAT, offset = 16},
        {location = 8, binding = 0, format = .R32G32B32A32_SFLOAT, offset = 32},
        {location = 9, binding = 0, format = .R32G32B32A32_SFLOAT, offset = 48},
    }
    switch s.vertex {
    case .None:
    case .Instances:
        vertex.vertexBindingDescriptionCount = 1
        vertex.pVertexBindingDescriptions = &ibind
        vertex.vertexAttributeDescriptionCount = 4
        vertex.pVertexAttributeDescriptions = &iattr[0]
    case .Grid:
        vertex.vertexBindingDescriptionCount = 1
        vertex.pVertexBindingDescriptions = &gbind
        vertex.vertexAttributeDescriptionCount = 1
        vertex.pVertexAttributeDescriptions = &gattr
    case .Post:
        vertex.vertexBindingDescriptionCount = 1
        vertex.pVertexBindingDescriptions = &vbind
        vertex.vertexAttributeDescriptionCount = 2
        vertex.pVertexAttributeDescriptions = &vattr[0]
    case .Skin, .Skin_Color:
        // only the attributes the vertex stage declares (the shadow caster
        // reads fewer than the lit program)
        n := 0
        for a in mattr {
            if a.location in p.vertex_inputs {
                mattr[n] = a
                n += 1
            }
        }
        vertex.vertexBindingDescriptionCount = s.instanced ? 4 : 3
        vertex.pVertexBindingDescriptions = &mbind[0]
        vertex.vertexAttributeDescriptionCount = u32(n)
        vertex.pVertexAttributeDescriptions = &mattr[0]
    }
    assembly := vk.PipelineInputAssemblyStateCreateInfo{sType = .PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, topology = s.strip ? .TRIANGLE_STRIP : .TRIANGLE_LIST}
    viewport := vk.PipelineViewportStateCreateInfo{sType = .PIPELINE_VIEWPORT_STATE_CREATE_INFO, viewportCount = 1, scissorCount = 1}
    cull: vk.CullModeFlags
    switch s.cull {
    case .None:
    case .Back:  cull = {.BACK}
    case .Front: cull = {.FRONT}
    }
    raster := vk.PipelineRasterizationStateCreateInfo{
        sType       = .PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
        polygonMode = .FILL,
        cullMode    = cull,
        frontFace   = .CLOCKWISE, // GL's counter-clockwise (see the file comment)
        lineWidth   = 1,
        depthBiasEnable         = b32(s.depth_bias),
        depthBiasConstantFactor = s.depth_bias_pull ? -4.0 : s.depth_bias_point ? 4.0 : 2.0,
        depthBiasSlopeFactor    = s.depth_bias_pull ? -1.0 : 1.5,
    }
    multisample := vk.PipelineMultisampleStateCreateInfo{sType = .PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, rasterizationSamples = {._1}}
    depth := vk.PipelineDepthStencilStateCreateInfo{
        sType            = .PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
        depthTestEnable  = b32(s.depth_test),
        depthWriteEnable = b32(s.depth_write),
        depthCompareOp   = s.depth_compare,
    }
    n := max(min(s.color_count, VK3D_MAX_COLOR_ATTACHMENTS), 0)
    blends: [VK3D_MAX_COLOR_ATTACHMENTS]vk.PipelineColorBlendAttachmentState
    for i in 0 ..< n {
        b := &blends[i]
        b.colorWriteMask = s.no_color ? {} : {.R, .G, .B, .A}
        switch s.blend {
        case .Opaque:
        case .Alpha:
            b.blendEnable = true
            b.srcColorBlendFactor, b.dstColorBlendFactor, b.colorBlendOp = .SRC_ALPHA, .ONE_MINUS_SRC_ALPHA, .ADD
            b.srcAlphaBlendFactor, b.dstAlphaBlendFactor, b.alphaBlendOp = .SRC_ALPHA, .ONE_MINUS_SRC_ALPHA, .ADD // GL's one BlendFunc
        case .Additive:
            b.blendEnable = true
            b.srcColorBlendFactor, b.dstColorBlendFactor, b.colorBlendOp = .ONE, .ONE, .ADD
            b.srcAlphaBlendFactor, b.dstAlphaBlendFactor, b.alphaBlendOp = .ONE, .ONE, .ADD
        case .Over:
            b.blendEnable = true
            b.srcColorBlendFactor, b.dstColorBlendFactor, b.colorBlendOp = .ONE, .SRC_ALPHA, .ADD
            b.srcAlphaBlendFactor, b.dstAlphaBlendFactor, b.alphaBlendOp = .ONE, .SRC_ALPHA, .ADD
        case .Multiply:
            b.blendEnable = true
            b.srcColorBlendFactor, b.dstColorBlendFactor, b.colorBlendOp = .DST_COLOR, .ZERO, .ADD
            b.srcAlphaBlendFactor, b.dstAlphaBlendFactor, b.alphaBlendOp = .DST_ALPHA, .ZERO, .ADD
        }
    }
    blend := vk.PipelineColorBlendStateCreateInfo{
        sType           = .PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        attachmentCount = u32(n),
        pAttachments    = n > 0 ? &blends[0] : nil,
    }
    dyn := [2]vk.DynamicState{.VIEWPORT, .SCISSOR}
    dynamic_state := vk.PipelineDynamicStateCreateInfo{sType = .PIPELINE_DYNAMIC_STATE_CREATE_INFO, dynamicStateCount = 2, pDynamicStates = &dyn[0]}
    formats := s.color_formats
    rendering := vk3d_rendering_info(formats[:n], s.depth_format)
    ci := vk.GraphicsPipelineCreateInfo{
        sType               = .GRAPHICS_PIPELINE_CREATE_INFO,
        pNext               = &rendering,
        stageCount          = 2,
        pStages             = &stages[0],
        pVertexInputState   = &vertex,
        pInputAssemblyState = &assembly,
        pViewportState      = &viewport,
        pRasterizationState = &raster,
        pMultisampleState   = &multisample,
        pDepthStencilState  = &depth,
        pColorBlendState    = &blend,
        pDynamicState       = &dynamic_state,
        layout              = p.layout,
    }
    pipe: vk.Pipeline
    if vk.CreateGraphicsPipelines(r.device, 0, 1, &ci, nil, &pipe) != .SUCCESS {
        report_eprintln("vk3d: pipeline creation failed for program", p.name)
        pipe = 0
    }
    p.pipelines[key] = pipe // a failure is remembered too: one message, not one per frame
    return pipe, pipe != 0
}

// Draw `vertex_count` vertices with the program inside the current rendering
// scope (vk3d_begin_rendering; viewport and scissor set by the caller).
// `blocks` gives this draw's uniform blocks; `vbo` is bound at binding 0 when
// the state's vertex layout needs one (0: the fullscreen quad). With `mesh`
// (the .Skin layouts) the draw is indexed and `vertex_count` is ignored.
vk3d_program_draw :: proc(
    r: ^VK3D_Renderer, cmd: vk.CommandBuffer, p: ^VK3D_Program, state: VK3D_Pipeline_State,
    blocks: []VK3D_Block_Bind, vertex_count: u32, vbo: vk.Buffer = 0, mesh: ^VK3D_Draw_Mesh = nil,
) -> bool {
    skin := state.vertex == .Skin || state.vertex == .Skin_Color
    if skin && (mesh == nil || mesh.vbo == 0 || mesh.ibo == 0 || (state.vertex == .Skin_Color && mesh.colors == 0)) { return false }
    if skin && state.instanced && (mesh.instances == 0 || (mesh.instance_count == 0 && mesh.indirect == 0)) { return false }
    if state.vertex == .Grid && (mesh == nil || mesh.vbo == 0 || mesh.ibo == 0) { return false }
    if state.vertex == .Instances && (mesh == nil || mesh.instances == 0 || mesh.instance_count == 0) { return false }
    pipe, ok := program_pipeline(r, p, state)
    if !ok || !program_bind(r, cmd, p, blocks, .GRAPHICS) { return false }
    vk.CmdBindPipeline(cmd, .GRAPHICS, pipe)
    if skin {
        bufs := [4]vk.Buffer{mesh.vbo, r.prog.constants, state.vertex == .Skin_Color ? mesh.colors : r.prog.constants, mesh.instances}
        offsets := [4]vk.DeviceSize{0, 0, 0, mesh.instance_offset}
        vk.CmdBindVertexBuffers(cmd, 0, state.instanced ? 4 : 3, &bufs[0], &offsets[0])
        vk.CmdBindIndexBuffer(cmd, mesh.ibo, 0, .UINT32)
        if mesh.indirect != 0 && mesh.counts != 0 {
            vk.CmdDrawIndexedIndirectCount(cmd, mesh.indirect, mesh.indirect_offset, mesh.counts, mesh.count_offset, mesh.max_draws, size_of(vk.DrawIndexedIndirectCommand))
            return true
        }
        if mesh.indirect != 0 {
            vk.CmdDrawIndexedIndirect(cmd, mesh.indirect, mesh.indirect_offset, 1, size_of(vk.DrawIndexedIndirectCommand))
            return true
        }
        vk.CmdDrawIndexed(cmd, mesh.index_count, state.instanced ? mesh.instance_count : 1, 0, 0, 0)
        return true
    }
    if state.vertex == .Instances {
        vk.CmdBindVertexBuffers(cmd, 0, 1, &mesh.instances, &mesh.instance_offset)
        vk.CmdDraw(cmd, vertex_count, mesh.instance_count, 0, 0)
        return true
    }
    if state.vertex == .Grid {
        zero: vk.DeviceSize
        vk.CmdBindVertexBuffers(cmd, 0, 1, &mesh.vbo, &zero)
        vk.CmdBindIndexBuffer(cmd, mesh.ibo, 0, .UINT32)
        vk.CmdDrawIndexed(cmd, mesh.index_count, 1, 0, 0, 0)
        return true
    }
    if state.vertex != .None {
        buf := vbo != 0 ? vbo : r.prog.quad
        zero: vk.DeviceSize
        vk.CmdBindVertexBuffers(cmd, 0, 1, &buf, &zero)
    }
    vk.CmdDraw(cmd, vertex_count, 1, 0, 0)
    return true
}

// Run a compute program over x * y * z groups. Every storage buffer its code
// reaches must be bound (vk3d_program_storage): the shared zero buffer is not
// something to write into. The caller places the barriers.
vk3d_program_dispatch :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer, p: ^VK3D_Program, blocks: []VK3D_Block_Bind, x, y, z: u32) -> bool {
    if p == nil || p.compute == 0 { return false }
    for st in p.storage {
        if st.buffer == 0 {
            warn_once(p, "has no buffer for storage block", st.name)
            return false
        }
    }
    for m in p.images {
        if m.view == 0 {
            warn_once(p, "has no image for", m.name)
            return false
        }
    }
    if !program_bind(r, cmd, p, blocks, .COMPUTE) { return false }
    vk.CmdBindPipeline(cmd, .COMPUTE, p.compute)
    vk.CmdDispatch(cmd, x, y, z)
    return true
}

// Bind descriptor sets holding what the program has been given. The block,
// texture and storage sets are reused within a frame when a draw's inputs
// equal an earlier draw's (the chunks of a terrain, the primitives of one
// material, the cascades of a caster); only VeDraw gets a fresh set per draw.
// False when the frame ran out of descriptors or ring space.
@(private="file")
program_bind :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer, p: ^VK3D_Program, blocks: []VK3D_Block_Bind, point: vk.PipelineBindPoint) -> bool {
    frame := &r.frames[r.frame_index]
    if p.cache_epoch != r.desc_epoch {
        // the frame's pool was reset, or something a set could point at went away
        for &c in p.cache { clear(&c) }
        p.cache_epoch = r.desc_epoch
    }
    // what each of the three shared sets would hold: its writes, and a key of
    // every handle and range in them
    writes: [3][dynamic]vk.WriteDescriptorSet
    keys: [3][dynamic]u64
    for i in 0 ..< 3 {
        writes[i] = make([dynamic]vk.WriteDescriptorSet, 0, len(p.blocks) + len(p.samplers) + len(p.storage), context.temp_allocator)
        keys[i] = make([dynamic]u64, 0, 4 * (len(p.blocks) + len(p.samplers) + len(p.storage)), context.temp_allocator)
    }
    buffers := make([]vk.DescriptorBufferInfo, len(p.blocks) + 1, context.temp_allocator)
    stores := make([]vk.DescriptorBufferInfo, len(p.storage), context.temp_allocator)
    for &st, i in p.storage {
        stores[i] = {buffer = st.buffer, offset = st.offset, range = st.size}
        if st.buffer == 0 { stores[i] = {buffer = r.prog.zero, offset = 0, range = VK3D_ZERO_BYTES} }
        append(&writes[VK_PORT_SET_STORAGE], vk.WriteDescriptorSet{
            sType = .WRITE_DESCRIPTOR_SET, dstBinding = st.binding,
            descriptorCount = 1, descriptorType = .STORAGE_BUFFER, pBufferInfo = &stores[i],
        })
        append(&keys[VK_PORT_SET_STORAGE], u64(st.binding), u64(stores[i].buffer), u64(stores[i].offset), u64(stores[i].range))
    }
    targets := make([]vk.DescriptorImageInfo, len(p.images), context.temp_allocator)
    for m, i in p.images {
        if m.view == 0 { warn_once(p, "has no image for", m.name); return false } // a graphics stage may write images too
        targets[i] = {imageView = m.view, imageLayout = .GENERAL}
        append(&writes[VK_PORT_SET_STORAGE], vk.WriteDescriptorSet{
            sType = .WRITE_DESCRIPTOR_SET, dstBinding = m.binding,
            descriptorCount = 1, descriptorType = .STORAGE_IMAGE, pImageInfo = &targets[i],
        })
        append(&keys[VK_PORT_SET_STORAGE], u64(m.binding), u64(m.view), 0, 0)
    }
    images := make([]vk.DescriptorImageInfo, len(p.samplers), context.temp_allocator)
    for b, i in p.blocks {
        if ([2]u32{VK_PORT_SET_FRAME, b.binding}) not_in p.live { continue }
        found := false
        for bind in blocks {
            if bind.name != b.name { continue }
            buffers[i] = {buffer = frame.ring.buf, offset = vk.DeviceSize(bind.offset), range = vk.DeviceSize(bind.size)}
            found = true
            break
        }
        if !found {
            warn_once(p, "draws without uniform block", b.name)
            continue
        }
        append(&writes[VK_PORT_SET_FRAME], vk.WriteDescriptorSet{
            sType = .WRITE_DESCRIPTOR_SET, dstBinding = b.binding,
            descriptorCount = 1, descriptorType = .UNIFORM_BUFFER, pBufferInfo = &buffers[i],
        })
        append(&keys[VK_PORT_SET_FRAME], u64(b.binding), u64(buffers[i].buffer), u64(buffers[i].offset), u64(buffers[i].range))
    }
    fallback := vk3d_sampler(r, vk3d_sampler_desc_nearest())
    for &s, i in p.samplers {
        if ([2]u32{VK_PORT_SET_TEXTURES, s.binding}) not_in p.live { continue }
        if s.dim == .Texel_Buffer {
            // the write points at the program's own field, which outlives the update below
            if s.texels == 0 { s.texels = r.prog.zero_view }
            append(&writes[VK_PORT_SET_TEXTURES], vk.WriteDescriptorSet{
                sType = .WRITE_DESCRIPTOR_SET, dstBinding = s.binding,
                descriptorCount = 1, descriptorType = .UNIFORM_TEXEL_BUFFER, pTexelBufferView = &s.texels,
            })
            append(&keys[VK_PORT_SET_TEXTURES], u64(s.binding), u64(s.texels), 0, 0)
            continue
        }
        view, sampler := s.view, s.sampler
        if view == 0 {
            sampler = fallback
            layout: vk.ImageLayout = .SHADER_READ_ONLY_OPTIMAL
            switch s.dim {
            case .D2: view = r.prog.black_2d.view
            case .D3: view = r.prog.black_3d.view
            case .Cube: view = r.prog.black_cube.view
            case .Array: view = r.prog.black_array.view
            case .Array_Shadow, .Cube_Array_Shadow:
                view = s.dim == .Array_Shadow ? r.prog.far_array.view : r.prog.far_cube_array.view
                layout = .DEPTH_STENCIL_READ_ONLY_OPTIMAL
                compare := vk3d_sampler_desc_nearest()
                compare.compare = true
                compare.compare_op = .LESS_OR_EQUAL
                sampler = vk3d_sampler(r, compare)
            case .Texel_Buffer: // handled above
            case .Other:
                warn_once(p, "has no texture for sampler", s.name)
                continue
            }
            images[i] = {sampler = sampler, imageView = view, imageLayout = layout}
        } else {
            images[i] = {sampler = sampler, imageView = view, imageLayout = s.layout}
        }
        append(&writes[VK_PORT_SET_TEXTURES], vk.WriteDescriptorSet{
            sType = .WRITE_DESCRIPTOR_SET, dstBinding = s.binding,
            descriptorCount = 1, descriptorType = .COMBINED_IMAGE_SAMPLER, pImageInfo = &images[i],
        })
        append(&keys[VK_PORT_SET_TEXTURES], u64(s.binding), u64(images[i].imageView), u64(images[i].sampler), u64(images[i].imageLayout))
    }

    fresh :: proc(r: ^VK3D_Renderer, p: ^VK3D_Program, i: int) -> (set: vk.DescriptorSet, ok: bool) {
        ai := vk.DescriptorSetAllocateInfo{
            sType              = .DESCRIPTOR_SET_ALLOCATE_INFO,
            descriptorPool     = r.frames[r.frame_index].desc_pool,
            descriptorSetCount = 1,
            pSetLayouts        = &p.set_layouts[i],
        }
        if vk.AllocateDescriptorSets(r.device, &ai, &set) != .SUCCESS {
            warn_once(p, "ran out of per-frame descriptors: draw skipped", "")
            return 0, false
        }
        r.desc_allocated += 1
        return set, true
    }
    sets: [4]vk.DescriptorSet
    todo := make([dynamic]vk.WriteDescriptorSet, 0, len(writes[0]) + len(writes[1]) + len(writes[2]) + 1, context.temp_allocator)
    for i in 0 ..< 3 {
        if !p.set_used[i] { continue }
        key := hash.fnv64a(mem.slice_to_bytes(keys[i][:]))
        if set, hit := p.cache[i][key]; hit {
            sets[i] = set
            r.desc_reused += 1
            continue
        }
        sets[i] = fresh(r, p, i) or_return
        for w in writes[i] {
            w := w
            w.dstSet = sets[i]
            append(&todo, w)
        }
        p.cache[i][key] = sets[i]
    }
    if p.set_used[VK_PORT_SET_DRAW] {
        sets[VK_PORT_SET_DRAW] = fresh(r, p, VK_PORT_SET_DRAW) or_return
        if len(p.draw) > 0 {
            offset, pushed := vk3d_ring_push(&frame.ring, raw_data(p.draw), len(p.draw))
            if !pushed { return false } // the ring grows for the next frame
            last := len(p.blocks)
            buffers[last] = {buffer = frame.ring.buf, offset = vk.DeviceSize(offset), range = vk.DeviceSize(len(p.draw))}
            append(&todo, vk.WriteDescriptorSet{
                sType = .WRITE_DESCRIPTOR_SET, dstSet = sets[VK_PORT_SET_DRAW], dstBinding = 0,
                descriptorCount = 1, descriptorType = .UNIFORM_BUFFER, pBufferInfo = &buffers[last],
            })
        }
    }
    if len(todo) > 0 { vk.UpdateDescriptorSets(r.device, u32(len(todo)), raw_data(todo), 0, nil) }
    for used, i in p.set_used {
        if used { vk.CmdBindDescriptorSets(cmd, point, p.layout, u32(i), 1, &sets[i], 0, nil) }
    }
    return true
}

// Forget every cached descriptor set: call when something a set may point at
// (an image view, a buffer view, a buffer) is destroyed, so a later object
// that gets the same handle is not mistaken for it.
vk3d_descriptors_invalidate :: proc "contextless" (r: ^VK3D_Renderer) {
    r.desc_epoch += 1
}

// Copy a uniform block into the frame's ring for vk3d_program_draw.
vk3d_block_push :: proc(r: ^VK3D_Renderer, name: string, data: rawptr, size: int) -> (bind: VK3D_Block_Bind, ok: bool) {
    offset: u32
    offset, ok = vk3d_ring_push(&r.frames[r.frame_index].ring, data, size)
    return {name = name, offset = offset, size = u32(size)}, ok
}
