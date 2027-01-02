package voidengine

// Vulkan port, M2: a model's buffers and the lit ("pbr") draw of it, the
// Vulkan side of GL3D_Model and gl3d_pbr_draw_model.
//
// As built so far: vertices, indices and the colour stream; static and skinned
// primitives; every material value; the model's textures (RGBA8 with a mip
// chain, trilinear, 8x anisotropic, repeating: gl3d_upload_texture's state).
// Instanced draws take one matrix per instance (static primitives; baked
// pose palettes are not ported). Textures are block-compressed as on GL while
// gl3d_tex_compression is on. Blend shapes read their deltas from a texel
// buffer, as on GL. Not yet: per-instance tint, meshlets and GPU culling, the
// detail maps.

import "core:math/linalg"
import "core:mem"
import vk "vendor:vulkan"

VK3D_Model_Prim :: struct {
    vbo, ibo, colors:             vk.Buffer,
    vbo_mem, ibo_mem, colors_mem: vk.DeviceMemory,
    index_count:                  u32,
    // blend shapes: the deltas of every target (r3d_morph_texels), RGBA32F texels
    morph:       vk.Buffer,
    morph_mem:   vk.DeviceMemory,
    morph_view:  vk.BufferView,
    morph_verts: i32,
    blas:        VK3D_Accel, // for ray queries, built when first needed (vk3d_rt.odin)
    average:     [4]f32, // base colour with its texture's average, linear; w: 1 once known
}

// The blend shapes of one primitive draw, as gl3d_pbr_prim_morph: the pose's
// weights (the mesh defaults without a pose), nothing for instanced draws.
@(private)
prim_morph :: proc(p: ^VK3D_Program, vm: ^VK3D_Model, pi: int, pose: ^R3D_Model_Pose, instanced: bool) {
    g := &vm.prims[pi]
    n := 0
    if g.morph_view != 0 && !instanced {
        sp := &vm.src.prims[pi]
        weights := sp.weights[:]
        if pose != nil && pi < len(pose.weights) && len(pose.weights[pi]) == len(sp.targets) { weights = pose.weights[pi][:] }
        idx, w, k := r3d_morph_active(weights)
        n = k
        if n > 0 {
            vk3d_program_set(p, "u_morph_verts", g.morph_verts)
            vk3d_program_set_raw(p, "u_morph_i", "ivec4", &idx[0], size_of([4]i32), 2)
            vk3d_program_set_raw(p, "u_morph_w", "vec4", &w[0], size_of([4]f32), 2)
            vk3d_program_texels(p, "u_morph_tex", g.morph_view)
        }
    }
    vk3d_program_set(p, "u_morph_n", i32(n))
}

VK3D_Model :: struct {
    src:    ^R3D_Model,
    prims:  [dynamic]VK3D_Model_Prim,
    hidden: [dynamic]bool, // per primitive
    lod:    u8,            // draw only primitives of this LOD level
    tex_srgb:   [dynamic]VK3D_Image, // per image (no view = not uploaded in this space)
    tex_linear: [dynamic]VK3D_Image,
    meshlets:   [dynamic]VK3D_Model_Meshlets, // per primitive, empty until vk3d_model_build_meshlets
    tex_rg:     [dynamic]bool, // per image: its linear texture is BC5 (normal map x, y)
}

// A buffer for data that does not change, in video memory: the GPU reading
// geometry over the bus every frame costs more than drawing it. Written
// directly where the CPU can reach all of video memory, else through a
// staging copy (which waits for the queue, like the texture uploads).
@(private)
vk3d_static_buffer :: proc(r: ^VK3D_Renderer, data: rawptr, size: int, usage: vk.BufferUsageFlags) -> (buf: vk.Buffer, memory: vk.DeviceMemory, ok: bool) {
    if size <= 0 { return }
    defer if !ok {
        if buf != 0 { vk.DestroyBuffer(r.device, buf, nil) }
        if memory != 0 { vk.FreeMemory(r.device, memory, nil) }
        buf, memory = 0, 0
    }
    n := vk.DeviceSize(size)
    bci := vk.BufferCreateInfo{sType = .BUFFER_CREATE_INFO, size = n, usage = usage + {.TRANSFER_DST}, sharingMode = .EXCLUSIVE}
    traced := r.ray_query && usage & {.VERTEX_BUFFER, .INDEX_BUFFER} != {} // an acceleration structure may be built from it
    if traced { bci.usage += {.SHADER_DEVICE_ADDRESS, .ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_KHR, .STORAGE_BUFFER} } // storage: posed by RT_SKIN_COMP
    if vk.CreateBuffer(r.device, &bci, nil, &buf) != .SUCCESS { return }
    req: vk.MemoryRequirements
    vk.GetBufferMemoryRequirements(r.device, buf, &req)
    props: vk.PhysicalDeviceMemoryProperties
    vk.GetPhysicalDeviceMemoryProperties(r.physical_device, &props)
    type, direct, found := vk3d_static_memory_type(&props, req.memoryTypeBits)
    if !found { report_eprintln("vk3d: no video memory type for a static buffer"); return }
    mai := vk.MemoryAllocateInfo{sType = .MEMORY_ALLOCATE_INFO, allocationSize = req.size, memoryTypeIndex = type}
    flags := vk.MemoryAllocateFlagsInfo{sType = .MEMORY_ALLOCATE_FLAGS_INFO, flags = {.DEVICE_ADDRESS}}
    if traced { mai.pNext = &flags }
    if vk.AllocateMemory(r.device, &mai, nil, &memory) != .SUCCESS { report_eprintln("vk3d: out of video memory for a static buffer"); return }
    if vk.BindBufferMemory(r.device, buf, memory, 0) != .SUCCESS { return }

    target := memory
    staging: vk.Buffer
    staging_mem: vk.DeviceMemory
    if !direct {
        staging, staging_mem = vk3d_create_buffer(r, n, {.TRANSFER_SRC}, {.HOST_VISIBLE, .HOST_COHERENT})
        target = staging_mem
    }
    defer if !direct {
        if staging != 0 { vk.DestroyBuffer(r.device, staging, nil) }
        if staging_mem != 0 { vk.FreeMemory(r.device, staging_mem, nil) }
    }
    if target == 0 { return }
    mapped: rawptr
    if vk.MapMemory(r.device, target, 0, n, {}, &mapped) != .SUCCESS { return }
    mem.copy_non_overlapping(mapped, data, size)
    vk.UnmapMemory(r.device, target)
    if !direct {
        cmd := vk3d_begin_one_shot(r)
        region := vk.BufferCopy{size = n}
        vk.CmdCopyBuffer(cmd, staging, buf, 1, &region)
        b := vk.MemoryBarrier2{
            sType = .MEMORY_BARRIER_2,
            srcStageMask = {.ALL_TRANSFER}, srcAccessMask = {.TRANSFER_WRITE},
            dstStageMask = {.ALL_COMMANDS}, dstAccessMask = {.MEMORY_READ},
        }
        dep := vk.DependencyInfo{sType = .DEPENDENCY_INFO, memoryBarrierCount = 1, pMemoryBarriers = &b}
        vk.CmdPipelineBarrier2(cmd, &dep)
        vk3d_end_one_shot(r, cmd)
    }
    return buf, memory, true
}

// Video memory for a static buffer; direct: the CPU can write it. Only when
// that reaches a whole heap: the usual 256 MB window is left to the driver.
vk3d_static_memory_type :: proc "contextless" (props: ^vk.PhysicalDeviceMemoryProperties, type_bits: u32) -> (type: u32, direct, ok: bool) {
    WINDOW :: 256 << 20
    for i in 0 ..< props.memoryTypeCount {
        t := props.memoryTypes[i]
        if type_bits & (1 << i) == 0 || !(t.propertyFlags >= {.DEVICE_LOCAL, .HOST_VISIBLE, .HOST_COHERENT}) { continue }
        if props.memoryHeaps[t.heapIndex].size > WINDOW { return i, true, true }
    }
    for i in 0 ..< props.memoryTypeCount {
        if type_bits & (1 << i) != 0 && .DEVICE_LOCAL in props.memoryTypes[i].propertyFlags { return i, false, true }
    }
    return 0, false, false
}

// The model must outlive what this returns (as with gl3d_model_upload).
vk3d_model_upload :: proc(r: ^VK3D_Renderer, m: ^R3D_Model) -> (vm: VK3D_Model, ok: bool) {
    vm.src = m
    resize(&vm.tex_srgb, len(m.images))
    resize(&vm.tex_linear, len(m.images))
    resize(&vm.tex_rg, len(m.images))
    up :: proc(r: ^VK3D_Renderer, m: ^R3D_Model, vm: ^VK3D_Model, list: ^[dynamic]VK3D_Image, idx: int, srgb: bool, normal := false) -> bool {
        if idx < 0 || idx >= len(m.images) || list[idx].view != 0 { return true }
        im := &m.images[idx]
        if im.pixels == nil || im.width <= 0 || im.height <= 0 { return true }
        w, h := u32(im.width), u32(im.height)
        // the same blocks GL uploads (and the same cache files): BC7 for
        // colour and data maps, BC5 for normal maps
        if gl3d_tex_compression && w >= 4 && h >= 4 {
            ct := gl3d_tex_compress_cached(im.pixels, i32(w), i32(h), normal ? .BC5 : .BC7, srgb)
            defer r3d_compressed_tex_destroy(&ct)
            if len(ct.levels) > 0 {
                format: vk.Format = ct.format == .BC5 ? .BC5_UNORM_BLOCK : (srgb ? .BC7_SRGB_BLOCK : .BC7_UNORM_BLOCK)
                img, ok := vk3d_image_create(r, w, h, 1, format, {.SAMPLED, .TRANSFER_DST}, mips = u32(len(ct.levels)))
                levels := make([][]u8, len(ct.levels), context.temp_allocator)
                for &l, i in ct.levels { levels[i] = l.data[:] }
                if ok { ok = vk3d_image_upload_levels(r, &img, levels) }
                if !ok {
                    vk3d_image_destroy(r, &img)
                    return false
                }
                list[idx] = img
                if normal { vm.tex_rg[idx] = true }
                return true
            }
        }
        img, ok := vk3d_image_create(
            r, w, h, 1, srgb ? .R8G8B8A8_SRGB : .R8G8B8A8_UNORM, {.SAMPLED, .TRANSFER_DST, .TRANSFER_SRC}, mips = vk3d_mip_count(w, h),
        )
        if ok { ok = vk3d_image_upload(r, &img, im.pixels) }
        if !ok {
            vk3d_image_destroy(r, &img)
            return false
        }
        list[idx] = img
        return true
    }
    tex_ok := true
    for &mt in m.materials {
        tex_ok &&= up(r, m, &vm, &vm.tex_srgb, mt.base_color_tex, true)
        tex_ok &&= up(r, m, &vm, &vm.tex_srgb, mt.emissive_tex, true)
        tex_ok &&= up(r, m, &vm, &vm.tex_linear, mt.metal_rough_tex, false)
        tex_ok &&= up(r, m, &vm, &vm.tex_linear, mt.normal_tex, false, true)
        tex_ok &&= up(r, m, &vm, &vm.tex_linear, mt.occlusion_tex, false)
        if mt.parallax > 0 { tex_ok &&= up(r, m, &vm, &vm.tex_linear, mt.height_tex, false) }
    }
    if !tex_ok {
        report_eprintln("vk3d: model textures could not be created")
        vk3d_model_destroy(r, &vm)
        return {}, false
    }
    for &p in m.prims {
        g: VK3D_Model_Prim
        g.index_count = u32(len(p.indices))
        if len(p.vertices) > 0 && len(p.indices) > 0 {
            ok_v, ok_i: bool
            g.vbo, g.vbo_mem, ok_v = vk3d_static_buffer(r, raw_data(p.vertices), len(p.vertices) * R3D_SKIN_VERTEX_STRIDE, {.VERTEX_BUFFER})
            g.ibo, g.ibo_mem, ok_i = vk3d_static_buffer(r, raw_data(p.indices), len(p.indices) * size_of(u32), {.INDEX_BUFFER})
            ok_c := true
            if len(p.colors) == len(p.vertices) {
                g.colors, g.colors_mem, ok_c = vk3d_static_buffer(r, raw_data(p.colors), len(p.colors) * size_of([4]f32), {.VERTEX_BUFFER})
            }
            ok_m := true
            if len(p.targets) > 0 {
                texels := r3d_morph_texels(&p, context.temp_allocator)
                if u32(len(texels)) > r.limits.maxTexelBufferElements {
                    report_eprintln("vk3d: a primitive's blend shapes exceed the device's texel buffer size; drawn without them")
                } else {
                    g.morph, g.morph_mem, ok_m = vk3d_static_buffer(r, raw_data(texels), len(texels) * size_of([4]f32), {.UNIFORM_TEXEL_BUFFER})
                    if ok_m {
                        bvi := vk.BufferViewCreateInfo{sType = .BUFFER_VIEW_CREATE_INFO, buffer = g.morph, format = .R32G32B32A32_SFLOAT, range = vk.DeviceSize(vk.WHOLE_SIZE)}
                        ok_m = vk.CreateBufferView(r.device, &bvi, nil, &g.morph_view) == .SUCCESS
                        g.morph_verts = i32(len(p.vertices))
                    }
                }
            }
            append(&vm.prims, g)
            append(&vm.hidden, false)
            if !ok_v || !ok_i || !ok_c || !ok_m {
                report_eprintln("vk3d: model buffers could not be created")
                vk3d_model_destroy(r, &vm)
                return {}, false
            }
            continue
        }
        append(&vm.prims, g)
        append(&vm.hidden, false)
    }
    return vm, true
}

// Waits for the GPU: a frame in flight may still draw the model.
vk3d_model_destroy :: proc(r: ^VK3D_Renderer, vm: ^VK3D_Model) {
    if r == nil { return }
    if len(vm.prims) > 0 || len(vm.tex_srgb) > 0 { vk.DeviceWaitIdle(r.device) }
    for &t in vm.tex_srgb { vk3d_image_destroy(r, &t) }
    for &t in vm.tex_linear { vk3d_image_destroy(r, &t) }
    delete(vm.tex_srgb)
    delete(vm.tex_linear)
    delete(vm.tex_rg)
    for &g in vm.prims {
        vk3d_accel_free(r, &g.blas)
        if g.morph_view != 0 { vk.DestroyBufferView(r.device, g.morph_view, nil); vk3d_descriptors_invalidate(r) }
        for buf in ([4]vk.Buffer{g.vbo, g.ibo, g.colors, g.morph}) {
            if buf != 0 { vk.DestroyBuffer(r.device, buf, nil) }
        }
        for m in ([4]vk.DeviceMemory{g.vbo_mem, g.ibo_mem, g.colors_mem, g.morph_mem}) {
            if m != 0 { vk.FreeMemory(r.device, m, nil) }
        }
    }
    vk3d_model_free_meshlets(r, vm)
    delete(vm.prims)
    delete(vm.hidden)
    vm^ = {}
}

VK3D_Pbr :: struct {
    prog:        ^VK3D_Program,
    shadow_prog: ^VK3D_Program, // depth-only caster ("pbr_shadow")
    white:       VK3D_Image, // base colour, metal-rough, occlusion, emissive without a texture
    flat_normal: VK3D_Image,
    // as on GL3D_Pbr
    wind_time:   f32,
    wind_dir:    [2]f32,
    push:        [2][4]f32,
    fade:        f32,
    detail:      VK3D_Image, // authored detail maps: one layer per R3D_Detail kind after None (vk3d_pbr_detail_maps_init)
    detail_normal: f32, // procedural detail normal strength on static outdoor meshes (0: off), as GL3D_Pbr's
    depth_only:  bool, // the depth pre-pass: lit draws write depth alone and skip blended materials
    depth_in:    bool, // the pre-pass has these draws' depth: not writing it again lets the depth test run before a shader that can discard
    indirect:    VK3D_Pbr_Indirect, // set by vk3d_pbr_draw_culled around its draw
    parallax:          f32, // as on GL3D_Pbr
    parallax_distance: f32,
}

// An instanced draw whose instances and counts the GPU wrote (vk3d_cull.odin).
VK3D_Pbr_Indirect :: struct {
    on:              bool,
    instances:       vk.Buffer, // mat4 per surviving instance
    instance_offset: vk.DeviceSize,
    commands:        vk.Buffer, // one VkDrawIndexedIndirectCommand per primitive of the model
    command_offset:  vk.DeviceSize,
    // a meshlet batch: `commands` holds each primitive's runs of visible
    // meshlets, `counts` how many (u32 per primitive from count_offset)
    mprims:          []GL3D_Cull_Mprim, // per primitive; nil: instance-level
    counts:          vk.Buffer,
    count_offset:    vk.DeviceSize,
}

vk3d_pbr_init :: proc(r: ^VK3D_Renderer) -> (p: VK3D_Pbr, ok: bool) {
    p.prog = vk3d_program_create(r, {name = "pbr", vert = GL3D_PBR_VERT, frag = GL3D_PBR_FRAG})
    p.shadow_prog = vk3d_program_create(r, {name = "pbr_shadow", vert = GL3D_PBR_SHADOW_VERT, frag = GL3D_PBR_SHADOW_FRAG})
    if p.prog == nil || p.shadow_prog == nil {
        vk3d_pbr_destroy(r, &p)
        return {}, false
    }
    ok_w, ok_n: bool
    p.white, ok_w = vk3d_image_create(r, 1, 1, 1, .R8G8B8A8_UNORM, {.SAMPLED, .TRANSFER_DST})
    p.flat_normal, ok_n = vk3d_image_create(r, 1, 1, 1, .R8G8B8A8_UNORM, {.SAMPLED, .TRANSFER_DST})
    white := [4]u8{255, 255, 255, 255}
    flat := [4]u8{128, 128, 255, 255}
    if !ok_w || !ok_n || !vk3d_image_upload(r, &p.white, white[:]) || !vk3d_image_upload(r, &p.flat_normal, flat[:]) {
        vk3d_pbr_destroy(r, &p)
        return {}, false
    }
    p.wind_dir = {0.8, 0.6} // GL3D_Pbr's default
    return p, true
}

vk3d_pbr_destroy :: proc(r: ^VK3D_Renderer, p: ^VK3D_Pbr) {
    vk3d_program_destroy(r, p.prog)
    vk3d_program_destroy(r, p.shadow_prog)
    vk3d_image_destroy(r, &p.white)
    vk3d_image_destroy(r, &p.flat_normal)
    vk3d_image_destroy(r, &p.detail)
    p^ = {}
}

// Build the authored detail map array (r3d_detail.odin), as
// gl3d_pbr_detail_maps_init does: materials with `detail != .None` sample it.
// Opt-in: CPU generation takes a few tens of ms.
vk3d_pbr_detail_maps_init :: proc(r: ^VK3D_Renderer, p: ^VK3D_Pbr, size: int = R3D_DETAIL_SIZE) -> bool {
    if p.detail.image != 0 { return true }
    layers := len(R3D_Detail) - 1
    px := make([dynamic]u8, 0, size * size * 4 * layers)
    defer delete(px)
    for k in R3D_Detail {
        if k == .None { continue }
        one := r3d_detail_generate(k, size)
        append(&px, ..one)
        delete(one)
    }
    ok: bool
    p.detail, ok = vk3d_image_create(
        r, u32(size), u32(size), 1, .R8G8B8A8_UNORM, {.SAMPLED, .TRANSFER_DST, .TRANSFER_SRC},
        kind = .Array, layers = u32(layers), mips = vk3d_mip_count(u32(size), u32(size)),
    )
    if ok { ok = vk3d_image_upload(r, &p.detail, px[:]) }
    if !ok { vk3d_image_destroy(r, &p.detail) }
    return ok
}

// The instance matrices of one instanced draw, in the frame's ring.
@(private="file")
pbr_push_instances :: proc(r: ^VK3D_Renderer, instances: []linalg.Matrix4f32) -> (offset: u32, ok: bool) {
    if len(instances) == 0 { return 0, false }
    return vk3d_ring_push(&r.frames[r.frame_index].ring, raw_data(instances), len(instances) * size_of(linalg.Matrix4f32))
}

// Draw a model at `model` inside the current rendering scope, as
// gl3d_pbr_draw_model does: `state` gives the targets (its vertex layout and
// culling are set per primitive), `blocks` the frame's Frame and Env blocks,
// `env_on` whether the outdoor lighting of the Env block applies. With
// `instances` it is gl3d_pbr_draw_model_instanced: one copy per matrix, and
// `model` is ignored.
vk3d_pbr_draw_model :: proc(
    r: ^VK3D_Renderer, cmd: vk.CommandBuffer, pbr: ^VK3D_Pbr, vm: ^VK3D_Model, pose: ^R3D_Model_Pose,
    model: linalg.Matrix4f32, state: VK3D_Pipeline_State, blocks: []VK3D_Block_Bind, env_on: bool,
    instances: []linalg.Matrix4f32 = nil,
) {
    if pbr.prog == nil || vm.src == nil { return }
    p := pbr.prog
    ind := pbr.indirect
    inst_offset: u32
    instanced: bool
    if ind.on { instanced = true } else { inst_offset, instanced = pbr_push_instances(r, instances) }
    if instances != nil && !instanced { return } // the ring grows for the next frame
    sampler := vk3d_sampler(r, vk3d_sampler_desc_linear(.REPEAT))
    tex :: proc(list: []VK3D_Image, idx: int, fallback: ^VK3D_Image) -> vk.ImageView {
        if idx >= 0 && idx < len(list) && list[idx].view != 0 { return list[idx].view }
        return fallback.view
    }

    vk3d_program_set(p, "u_env", i32(env_on ? 1 : 0))
    vk3d_program_set(p, "u_detail", env_on ? pbr.detail_normal : 0)
    vk3d_program_set(p, "u_instanced", i32(instanced ? 1 : 0))
    vk3d_program_set(p, "u_inst_ext", i32(0))
    vk3d_program_set(p, "u_depth_only", i32(pbr.depth_only ? 1 : 0))
    vk3d_program_set(p, "u_fade", [3]f32{pbr.fade > 0 && pbr.fade < 1 ? pbr.fade : 1, 0, 0})

    // every draw binds a Joints block: the stage declares it whether or not
    // this primitive is skinned
    JOINT_BYTES :: GL3D_PBR_MAX_JOINTS * size_of(linalg.Matrix4f32)
    all := make([]VK3D_Block_Bind, len(blocks) + 1, context.temp_allocator)
    copy(all, blocks)
    rest: VK3D_Block_Bind
    have_rest := false

    def := r3d_default_material()
    for pi in 0 ..< len(vm.prims) {
        g := &vm.prims[pi]
        if vm.hidden[pi] || g.index_count == 0 || g.vbo == 0 || vm.src.prims[pi].lod != vm.lod { continue }
        sp := &vm.src.prims[pi]
        mt := &def
        if sp.material >= 0 && sp.material < len(vm.src.materials) { mt = &vm.src.materials[sp.material] }
        prim_morph(p, vm, pi, pose, instanced)

        joints: VK3D_Block_Bind
        if instanced {
            // as GL: the instance matrix places the copy, u_model the primitive within the model
            if !have_rest {
                block := make([]linalg.Matrix4f32, GL3D_PBR_MAX_JOINTS, context.temp_allocator)
                rest, have_rest = vk3d_block_push(r, "Joints", raw_data(block), JOINT_BYTES)
                if !have_rest { continue }
            }
            joints = rest
            m := linalg.MATRIX4F32_IDENTITY
            if pose != nil && sp.node >= 0 && sp.node < len(pose.global) { m = pose.global[sp.node] }
            vk3d_program_set(p, "u_model", m)
            vk3d_program_set(p, "u_skinned", i32(0))
        } else if sp.skin >= 0 && pose != nil && sp.skin < len(pose.joints) {
            mats := pose.joints[sp.skin][:]
            n := min(len(mats), GL3D_PBR_MAX_JOINTS)
            block := make([]linalg.Matrix4f32, GL3D_PBR_MAX_JOINTS, context.temp_allocator)
            copy(block, mats[:n])
            ok: bool
            joints, ok = vk3d_block_push(r, "Joints", raw_data(block), JOINT_BYTES)
            if !ok { continue } // the ring grows for the next frame
            vk3d_program_set(p, "u_model", model)
            vk3d_program_set(p, "u_skinned", i32(1))
        } else {
            if !have_rest {
                block := make([]linalg.Matrix4f32, GL3D_PBR_MAX_JOINTS, context.temp_allocator)
                rest, have_rest = vk3d_block_push(r, "Joints", raw_data(block), JOINT_BYTES)
                if !have_rest { continue }
            }
            joints = rest
            m := model
            if pose != nil && sp.node >= 0 && sp.node < len(pose.global) { m = model * pose.global[sp.node] }
            vk3d_program_set(p, "u_model", m)
            vk3d_program_set(p, "u_skinned", i32(0))
        }
        all[len(blocks)] = joints

        vk3d_program_set(p, "u_uv_scale", [2]f32{mt.uv_scale.x, mt.uv_scale.y})
        vk3d_program_set(p, "u_base_color", [4]f32{mt.base_color.x, mt.base_color.y, mt.base_color.z, mt.base_color.w})
        vk3d_program_set(p, "u_mat", [4]f32{mt.metallic, mt.roughness, mt.normal_scale, mt.occlusion_tex >= 0 ? mt.occlusion_strength : 0})
        vk3d_program_texture(p, "u_base_tex", tex(vm.tex_srgb[:], mt.base_color_tex, &pbr.white), sampler)
        vk3d_program_texture(p, "u_mr_tex", tex(vm.tex_linear[:], mt.metal_rough_tex, &pbr.white), sampler)
        vk3d_program_texture(p, "u_normal_tex", tex(vm.tex_linear[:], mt.normal_tex, &pbr.flat_normal), sampler)
        vk3d_program_texture(p, "u_occ_tex", tex(vm.tex_linear[:], mt.occlusion_tex, &pbr.white), sampler)
        vk3d_program_texture(p, "u_emis_tex", tex(vm.tex_srgb[:], mt.emissive_tex, &pbr.white), sampler)
        vk3d_program_set(p, "u_emissive", [3]f32{mt.emissive.x, mt.emissive.y, mt.emissive.z})
        vk3d_program_set(p, "u_alpha_cutoff", f32(mt.alpha_mode == .Mask ? mt.alpha_cutoff : -1))
        vk3d_program_set(p, "u_double_sided", i32(mt.double_sided ? 1 : 0))
        vk3d_program_set(p, "u_blend", i32(mt.alpha_mode == .Blend ? 1 : 0))
        vk3d_program_set(p, "u_wind", [4]f32{mt.wind, mt.wind_height, pbr.wind_time, 0})
        push := pbr.push
        vk3d_program_set_raw(p, "u_push", "vec4", &push[0], size_of([4]f32), 2)
        vk3d_program_set(p, "u_wind_dir", pbr.wind_dir)
        vk3d_program_set(p, "u_cloth", [4]f32{mt.sheen, mt.wrap, mt.subsurface, mt.sheen_roughness > 0 ? mt.sheen_roughness : 0.5})
        vk3d_program_set(p, "u_coat", [2]f32{mt.clearcoat, mt.clearcoat_roughness > 0 ? mt.clearcoat_roughness : 0.08})
        vk3d_program_set(p, "u_aniso", mt.anisotropy)
        vk3d_program_set(p, "u_weather", [2]f32{mt.weathering, mt.weather_base})
        {
            ds, dstr := r3d_detail_defaults(mt.detail)
            if mt.detail_scale > 0 { ds = mt.detail_scale }
            if mt.detail_strength > 0 { dstr = mt.detail_strength }
            layer: f32 = mt.detail != .None && pbr.detail.view != 0 ? f32(int(mt.detail) - 1) : -1
            vk3d_program_set(p, "u_detail_mat", [4]f32{layer, ds, dstr, 0})
            vk3d_program_texture(p, "u_detail_map", pbr.detail.view, pbr.detail.view != 0 ? sampler : 0)
            has_height := mt.height_tex >= 0 && mt.height_tex < len(vm.tex_linear) && vm.tex_linear[mt.height_tex].view != 0
            par := r3d_parallax_uniform(mt, env_on ? pbr.parallax : 0, pbr.parallax_distance, layer >= 0, has_height)
            vk3d_program_set(p, "u_parallax", par)
            vk3d_program_texture(p, "u_height_tex", par.y > 0 ? vm.tex_linear[mt.height_tex].view : pbr.white.view, sampler)
        }
        colored := mt.vertex_color && g.colors != 0
        vk3d_program_set(p, "u_vertex_color", i32(colored ? 1 : 0))
        normal_rg := mt.normal_tex >= 0 && mt.normal_tex < len(vm.tex_rg) && vm.tex_rg[mt.normal_tex]
        vk3d_program_set(p, "u_normal_rg", i32(normal_rg ? 1 : 0))

        s := state
        s.vertex = g.colors != 0 ? .Skin_Color : .Skin
        s.cull = mt.double_sided ? .None : .Back
        s.blend = mt.alpha_mode == .Blend ? .Alpha : .Opaque // in draw order, as GL: the caller sorts
        if pbr.depth_only {
            if mt.alpha_mode == .Blend { continue } // blended surfaces never write depth
            s.no_color = true
        } else if pbr.depth_in && mt.alpha_mode != .Blend {
            s.depth_write = false
        }
        s.instanced = instanced
        mesh := VK3D_Draw_Mesh{vbo = g.vbo, ibo = g.ibo, colors = g.colors, index_count = g.index_count}
        if ind.on {
            mesh.instances, mesh.instance_offset = ind.instances, ind.instance_offset
            mesh.indirect = ind.commands
            mesh.indirect_offset = ind.command_offset + vk.DeviceSize(pi * size_of(vk.DrawIndexedIndirectCommand))
            if ind.mprims != nil {
                mp := ind.mprims[pi]
                if mp.max == 0 { continue }
                mesh.ibo = vm.meshlets[pi].ibo
                mesh.indirect_offset = vk.DeviceSize(mp.cmd_first * size_of(vk.DrawIndexedIndirectCommand))
                mesh.counts, mesh.count_offset, mesh.max_draws = ind.counts, ind.count_offset + vk.DeviceSize(pi * size_of(u32)), u32(mp.max)
            }
        } else if instanced {
            mesh.instances = r.frames[r.frame_index].ring.buf
            mesh.instance_offset, mesh.instance_count = vk.DeviceSize(inst_offset), u32(len(instances))
        }
        vk3d_program_draw(r, cmd, p, s, all, 0, mesh = &mesh)
    }
}

// Draw a model into a shadow map with the caster program, as
// gl3d_pbr_draw_model_shadow does after gl3d_pbr_shadow_begin_vp(light_vp).
// `state` gives the depth target; the layout is set per primitive.
vk3d_pbr_draw_model_shadow :: proc(
    r: ^VK3D_Renderer, cmd: vk.CommandBuffer, pbr: ^VK3D_Pbr, vm: ^VK3D_Model, pose: ^R3D_Model_Pose,
    model, light_vp: linalg.Matrix4f32, state: VK3D_Pipeline_State, instances: []linalg.Matrix4f32 = nil,
    untraced := false, // only what ray-traced shadows leave out
) {
    if untraced && !vk3d_rt_leaves(vm) { return }
    if pbr.shadow_prog == nil || vm.src == nil { return }
    p := pbr.shadow_prog
    inst_offset, instanced := pbr_push_instances(r, instances)
    if instances != nil && !instanced { return }
    sampler := vk3d_sampler(r, vk3d_sampler_desc_linear(.REPEAT))
    vk3d_program_set(p, "u_light_vp", light_vp)
    vk3d_program_set(p, "u_instanced", i32(instanced ? 1 : 0))
    vk3d_program_set(p, "u_inst_ext", i32(0))
    JOINT_BYTES :: GL3D_PBR_MAX_JOINTS * size_of(linalg.Matrix4f32)
    rest: VK3D_Block_Bind
    have_rest := false
    def := r3d_default_material()
    for pi in 0 ..< len(vm.prims) {
        g := &vm.prims[pi]
        if vm.hidden[pi] || g.index_count == 0 || g.vbo == 0 || vm.src.prims[pi].lod != vm.lod { continue }
        if untraced && vk3d_rt_casts(vm, pi) { continue }
        sp := &vm.src.prims[pi]
        mt := &def
        if sp.material >= 0 && sp.material < len(vm.src.materials) { mt = &vm.src.materials[sp.material] }
        prim_morph(p, vm, pi, pose, instanced)
        joints: [1]VK3D_Block_Bind
        if instanced {
            if !have_rest {
                block := make([]linalg.Matrix4f32, GL3D_PBR_MAX_JOINTS, context.temp_allocator)
                rest, have_rest = vk3d_block_push(r, "Joints", raw_data(block), JOINT_BYTES)
                if !have_rest { continue }
            }
            joints[0] = rest
            m := linalg.MATRIX4F32_IDENTITY
            if pose != nil && sp.node >= 0 && sp.node < len(pose.global) { m = pose.global[sp.node] }
            vk3d_program_set(p, "u_model", m)
            vk3d_program_set(p, "u_skinned", i32(0))
        } else if sp.skin >= 0 && pose != nil && sp.skin < len(pose.joints) {
            mats := pose.joints[sp.skin][:]
            n := min(len(mats), GL3D_PBR_MAX_JOINTS)
            block := make([]linalg.Matrix4f32, GL3D_PBR_MAX_JOINTS, context.temp_allocator)
            copy(block, mats[:n])
            ok: bool
            joints[0], ok = vk3d_block_push(r, "Joints", raw_data(block), JOINT_BYTES)
            if !ok { continue }
            vk3d_program_set(p, "u_model", model)
            vk3d_program_set(p, "u_skinned", i32(1))
        } else {
            if !have_rest {
                block := make([]linalg.Matrix4f32, GL3D_PBR_MAX_JOINTS, context.temp_allocator)
                rest, have_rest = vk3d_block_push(r, "Joints", raw_data(block), JOINT_BYTES)
                if !have_rest { continue }
            }
            joints[0] = rest
            m := model
            if pose != nil && sp.node >= 0 && sp.node < len(pose.global) { m = model * pose.global[sp.node] }
            vk3d_program_set(p, "u_model", m)
            vk3d_program_set(p, "u_skinned", i32(0))
        }
        base: vk.ImageView
        if mt.alpha_mode == .Mask && mt.base_color_tex >= 0 && mt.base_color_tex < len(vm.tex_srgb) {
            base = vm.tex_srgb[mt.base_color_tex].view
        }
        masked := base != 0
        vk3d_program_set(p, "u_alpha_cutoff", f32(masked ? mt.alpha_cutoff : -1))
        vk3d_program_set(p, "u_uv_scale", [2]f32{mt.uv_scale.x, mt.uv_scale.y})
        vk3d_program_set(p, "u_base_color", [4]f32{mt.base_color.x, mt.base_color.y, mt.base_color.z, mt.base_color.w})
        vk3d_program_set(p, "u_wind", [4]f32{mt.wind, mt.wind_height, pbr.wind_time, 0})
        push := pbr.push
        vk3d_program_set_raw(p, "u_push", "vec4", &push[0], size_of([4]f32), 2)
        vk3d_program_set(p, "u_wind_dir", pbr.wind_dir)
        vk3d_program_texture(p, "u_base_tex", masked ? base : pbr.white.view, sampler)
        s := state
        s.vertex = g.colors != 0 ? .Skin_Color : .Skin
        s.cull = .None
        s.instanced = instanced
        mesh := VK3D_Draw_Mesh{vbo = g.vbo, ibo = g.ibo, colors = g.colors, index_count = g.index_count}
        if instanced {
            mesh.instances = r.frames[r.frame_index].ring.buf
            mesh.instance_offset, mesh.instance_count = vk.DeviceSize(inst_offset), u32(len(instances))
        }
        vk3d_program_draw(r, cmd, p, s, joints[:], 0, mesh = &mesh)
    }
}
