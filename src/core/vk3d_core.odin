package voidengine

// ============================================================================
// vk3d_core: the Vulkan 1.3 base under vk3d (docs/VULKAN-PORT.md, M1).
//
//   validation   VK_LAYER_KHRONOS_validation and a debug messenger in debug
//                builds (or VE_VK_VALIDATION=1; =0 turns it off), counted so
//                a run can be gated on zero messages
//   device       the features the port requires, enabled as one chain
//   barriers     synchronization2 image transitions from tracked layouts
//   rendering    dynamic rendering (no render passes or framebuffers)
//   frames       one timeline semaphore per frame in flight
//   samplers     a cache keyed by filter, wrap, compare and anisotropy
//   ring         a per-frame bump allocator for uniform blocks (the per-frame
//                blocks and each draw's VeDraw), bound with dynamic offsets
//
// The pieces that are plain arithmetic (key packing, ring offsets, the
// layout table) take no device, so tests/test_vk3d_core.odin covers them.
// ============================================================================

import "base:runtime"
import "core:fmt"
import "core:os"
import vk "vendor:vulkan"

VK3D_VALIDATION_LAYER :: "VK_LAYER_KHRONOS_validation"

// ----------------------------------------------------------------------------
// Validation
// ----------------------------------------------------------------------------

VK3D_Validation :: struct {
    enabled:   bool,
    messenger: vk.DebugUtilsMessengerEXT,
    errors:    int, // messages of severity ERROR since init
    warnings:  int,
}

// Whether a run asks for validation: VE_VK_VALIDATION=1 / 0, else debug builds.
vk3d_validation_wanted :: proc() -> bool {
    v := os.get_env("VE_VK_VALIDATION", context.temp_allocator)
    if v == "1" { return true }
    if v == "0" { return false }
    return ODIN_DEBUG
}

// Whether the validation layer is installed (needs the global procs loaded).
@(private)
vk3d_validation_available :: proc() -> bool {
    if vk.EnumerateInstanceLayerProperties == nil { return false }
    n: u32
    vk.EnumerateInstanceLayerProperties(&n, nil)
    if n == 0 { return false }
    layers := make([]vk.LayerProperties, int(n), context.temp_allocator)
    vk.EnumerateInstanceLayerProperties(&n, raw_data(layers))
    for &l in layers {
        if string(cstring(&l.layerName[0])) == VK3D_VALIDATION_LAYER { return true }
    }
    return false
}

@(private)
vk3d_validation_callback :: proc "system" (
    severity: vk.DebugUtilsMessageSeverityFlagsEXT,
    types:    vk.DebugUtilsMessageTypeFlagsEXT,
    data:     ^vk.DebugUtilsMessengerCallbackDataEXT,
    user:     rawptr,
) -> b32 {
    context = runtime.default_context()
    v := (^VK3D_Validation)(user)
    is_error := .ERROR in severity
    if v != nil {
        if is_error { v.errors += 1 } else { v.warnings += 1 }
    }
    fmt.eprintfln("vk3d validation %s: %s", is_error ? "error" : "warning", data.pMessage)
    return false
}

@(private)
vk3d_validation_messenger_info :: proc(v: ^VK3D_Validation) -> vk.DebugUtilsMessengerCreateInfoEXT {
    return {
        sType           = .DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT,
        messageSeverity = {.WARNING, .ERROR},
        messageType     = {.GENERAL, .VALIDATION, .PERFORMANCE},
        pfnUserCallback = vk3d_validation_callback,
        pUserData       = v,
    }
}

// Error and warning counts since vk3d_init (0, 0 when validation is off).
vk3d_validation_counts :: proc(r: ^VK3D_Renderer) -> (errors, warnings: int) {
    if r == nil { return 0, 0 }
    return r.validation.errors, r.validation.warnings
}

vk3d_validation_enabled :: proc(r: ^VK3D_Renderer) -> bool {
    return r != nil && r.validation.enabled
}

// ----------------------------------------------------------------------------
// Device features: what r3d_vk_caps_verdict requires, as one enable chain.
// ----------------------------------------------------------------------------

VK3D_Feature_Chain :: struct {
    f2:  vk.PhysicalDeviceFeatures2,
    f11: vk.PhysicalDeviceVulkan11Features,
    f12: vk.PhysicalDeviceVulkan12Features,
    f13: vk.PhysicalDeviceVulkan13Features,
    // chained only on a device that has them (ray_query)
    accel:     vk.PhysicalDeviceAccelerationStructureFeaturesKHR,
    ray_query: vk.PhysicalDeviceRayQueryFeaturesKHR,
}

// Fills `chain` (which must not move afterwards: the structs point at each
// other) with the required features; pass &chain.f2 as DeviceCreateInfo.pNext.
@(private)
vk3d_required_features :: proc(chain: ^VK3D_Feature_Chain, ray_query := false) {
    chain^ = {}
    chain.f13 = {
        sType            = .PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
        dynamicRendering = true,
        synchronization2 = true,
        shaderDemoteToHelperInvocation = true, // `discard` in the ported shaders; required of every 1.3 device
    }
    chain.f12 = {
        sType                                     = .PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
        pNext                                     = &chain.f13,
        timelineSemaphore                         = true,
        drawIndirectCount                         = true,
        descriptorIndexing                        = true,
        runtimeDescriptorArray                    = true,
        descriptorBindingPartiallyBound           = true,
        shaderSampledImageArrayNonUniformIndexing = true,
    }
    chain.f11 = {
        sType                = .PHYSICAL_DEVICE_VULKAN_1_1_FEATURES,
        pNext                = &chain.f12,
        shaderDrawParameters = true,
    }
    chain.f2 = {
        sType = .PHYSICAL_DEVICE_FEATURES_2,
        pNext = &chain.f11,
        features = {
            samplerAnisotropy    = true,
            multiDrawIndirect    = true,
            drawIndirectFirstInstance = true, // a meshlet's command names its instance
            textureCompressionBC = true,
            imageCubeArray       = true,
            shaderStorageImageExtendedFormats = true, // the depth pyramid's rg32f
        },
    }
    if ray_query { // vk3d_rt.odin
        chain.ray_query = {sType = .PHYSICAL_DEVICE_RAY_QUERY_FEATURES_KHR, rayQuery = true}
        chain.accel = {sType = .PHYSICAL_DEVICE_ACCELERATION_STRUCTURE_FEATURES_KHR, pNext = &chain.ray_query, accelerationStructure = true}
        chain.f13.pNext = &chain.accel
        chain.f12.bufferDeviceAddress = true
    }
}

// ----------------------------------------------------------------------------
// Barriers: what a layout is used for, so a transition needs only old and new.
// ----------------------------------------------------------------------------

// The stages and accesses an image in `layout` can be touched by. Wide on
// purpose (a sampled image may be read by fragment and compute work): the
// transition is correct for every use the layout allows.
vk3d_layout_use :: proc "contextless" (layout: vk.ImageLayout) -> (stage: vk.PipelineStageFlags2, access: vk.AccessFlags2) {
    #partial switch layout {
    case .UNDEFINED, .PRESENT_SRC_KHR:
        return {}, {}
    case .COLOR_ATTACHMENT_OPTIMAL:
        return {.COLOR_ATTACHMENT_OUTPUT}, {.COLOR_ATTACHMENT_READ, .COLOR_ATTACHMENT_WRITE}
    case .DEPTH_STENCIL_ATTACHMENT_OPTIMAL:
        return {.EARLY_FRAGMENT_TESTS, .LATE_FRAGMENT_TESTS}, {.DEPTH_STENCIL_ATTACHMENT_READ, .DEPTH_STENCIL_ATTACHMENT_WRITE}
    case .DEPTH_STENCIL_READ_ONLY_OPTIMAL:
        return {.FRAGMENT_SHADER, .COMPUTE_SHADER, .EARLY_FRAGMENT_TESTS, .LATE_FRAGMENT_TESTS}, {.SHADER_SAMPLED_READ, .DEPTH_STENCIL_ATTACHMENT_READ}
    case .SHADER_READ_ONLY_OPTIMAL:
        return {.FRAGMENT_SHADER, .COMPUTE_SHADER}, {.SHADER_SAMPLED_READ}
    case .TRANSFER_SRC_OPTIMAL:
        return {.ALL_TRANSFER}, {.TRANSFER_READ}
    case .TRANSFER_DST_OPTIMAL:
        return {.ALL_TRANSFER}, {.TRANSFER_WRITE}
    }
    // GENERAL and anything not listed: every command may read or write it
    return {.ALL_COMMANDS}, {.MEMORY_READ, .MEMORY_WRITE}
}

// Move an image to `new` and record it in `layout`. `discard` drops the old
// contents (cheaper; right before a pass that clears or fully overwrites).
// A no-op when the image is already there and its contents are kept.
@(private)
vk3d_transition :: proc(
    cmd:     vk.CommandBuffer,
    image:   vk.Image,
    layout:  ^vk.ImageLayout,
    new:     vk.ImageLayout,
    aspect:  vk.ImageAspectFlags = {.COLOR},
    discard := false,
    base_level: u32 = 0,
    levels:  u32 = vk.REMAINING_MIP_LEVELS,
    src_stage: vk.PipelineStageFlags2 = {},
) {
    old := layout^
    if old == new && !discard { return }
    old_stage, src_access := vk3d_layout_use(old)
    // src_stage: for a swapchain image's first use in a frame, the stage the
    // submit waits for the acquire at, so the transition comes after it
    src_stage := src_stage == {} ? old_stage : src_stage
    if discard { src_access = {} }
    dst_stage, dst_access := vk3d_layout_use(new)
    barrier := vk.ImageMemoryBarrier2{
        sType               = .IMAGE_MEMORY_BARRIER_2,
        srcStageMask        = src_stage,
        srcAccessMask       = src_access,
        dstStageMask        = dst_stage,
        dstAccessMask       = dst_access,
        oldLayout           = discard ? .UNDEFINED : old,
        newLayout           = new,
        srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
        dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
        image               = image,
        subresourceRange    = {aspectMask = aspect, baseMipLevel = base_level, levelCount = levels, layerCount = vk.REMAINING_ARRAY_LAYERS},
    }
    dep := vk.DependencyInfo{
        sType                   = .DEPENDENCY_INFO,
        imageMemoryBarrierCount = 1,
        pImageMemoryBarriers    = &barrier,
    }
    vk.CmdPipelineBarrier2(cmd, &dep)
    layout^ = new
}

// ----------------------------------------------------------------------------
// Dynamic rendering
// ----------------------------------------------------------------------------

VK3D_Attachment :: struct {
    view:  vk.ImageView,
    load:  vk.AttachmentLoadOp,
    store: vk.AttachmentStoreOp,
    clear: vk.ClearValue,
}

VK3D_MAX_COLOR_ATTACHMENTS :: 4

// Open a rendering scope. The attachments must already be in
// COLOR_ATTACHMENT_OPTIMAL / DEPTH_STENCIL_ATTACHMENT_OPTIMAL (vk3d_transition).
@(private)
vk3d_begin_rendering :: proc(cmd: vk.CommandBuffer, w, h: i32, colors: []VK3D_Attachment, depth: ^VK3D_Attachment = nil) {
    infos: [VK3D_MAX_COLOR_ATTACHMENTS]vk.RenderingAttachmentInfo
    n := min(len(colors), VK3D_MAX_COLOR_ATTACHMENTS)
    for i in 0 ..< n {
        infos[i] = {
            sType       = .RENDERING_ATTACHMENT_INFO,
            imageView   = colors[i].view,
            imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
            loadOp      = colors[i].load,
            storeOp     = colors[i].store,
            clearValue  = colors[i].clear,
        }
    }
    depth_info: vk.RenderingAttachmentInfo
    ri := vk.RenderingInfo{
        sType                = .RENDERING_INFO,
        renderArea           = {extent = {width = u32(max(w, 1)), height = u32(max(h, 1))}},
        layerCount           = 1,
        colorAttachmentCount = u32(n),
        pColorAttachments    = n > 0 ? &infos[0] : nil,
    }
    if depth != nil {
        depth_info = {
            sType       = .RENDERING_ATTACHMENT_INFO,
            imageView   = depth.view,
            imageLayout = .DEPTH_STENCIL_ATTACHMENT_OPTIMAL,
            loadOp      = depth.load,
            storeOp     = depth.store,
            clearValue  = depth.clear,
        }
        ri.pDepthAttachment = &depth_info
    }
    vk.CmdBeginRendering(cmd, &ri)
}

// What a pipeline renders into; chained into GraphicsPipelineCreateInfo.pNext
// in place of a render pass. `formats` must outlive pipeline creation.
@(private)
vk3d_rendering_info :: proc "contextless" (formats: []vk.Format, depth: vk.Format = .UNDEFINED) -> vk.PipelineRenderingCreateInfo {
    return {
        sType                   = .PIPELINE_RENDERING_CREATE_INFO,
        colorAttachmentCount    = u32(len(formats)),
        pColorAttachmentFormats = len(formats) > 0 ? raw_data(formats) : nil,
        depthAttachmentFormat   = depth,
    }
}

// ----------------------------------------------------------------------------
// Timeline semaphores: one per frame in flight. A submit signals value + 1;
// the frame is free again once the semaphore reaches the submitted value.
// ----------------------------------------------------------------------------

@(private)
vk3d_create_timeline :: proc(device: vk.Device) -> (sem: vk.Semaphore, ok: bool) {
    type_info := vk.SemaphoreTypeCreateInfo{
        sType         = .SEMAPHORE_TYPE_CREATE_INFO,
        semaphoreType = .TIMELINE,
        initialValue  = 0,
    }
    ci := vk.SemaphoreCreateInfo{sType = .SEMAPHORE_CREATE_INFO, pNext = &type_info}
    ok = vk.CreateSemaphore(device, &ci, nil, &sem) == .SUCCESS
    return
}

@(private)
vk3d_wait_timeline :: proc(device: vk.Device, sem: vk.Semaphore, value: u64) {
    if value == 0 { return }
    sem, value := sem, value
    wi := vk.SemaphoreWaitInfo{
        sType          = .SEMAPHORE_WAIT_INFO,
        semaphoreCount = 1,
        pSemaphores    = &sem,
        pValues        = &value,
    }
    vk.WaitSemaphores(device, &wi, ~u64(0))
}

// ----------------------------------------------------------------------------
// Sampler cache
// ----------------------------------------------------------------------------

VK3D_Sampler_Desc :: struct {
    mag, min:   vk.Filter,
    mip:        vk.SamplerMipmapMode,
    wrap_u:     vk.SamplerAddressMode,
    wrap_v:     vk.SamplerAddressMode,
    wrap_w:     vk.SamplerAddressMode,
    compare:    bool,         // depth comparison (shadow samplers)
    compare_op: vk.CompareOp,
    anisotropy: u8,           // 0 or 1 = off; clamped to the device limit
    max_lod:    u8,           // mip levels to use; 0 = base level only
    border:     vk.BorderColor,
}

// Trilinear, 8x anisotropic: the engine's default for scene textures.
vk3d_sampler_desc_linear :: proc "contextless" (wrap: vk.SamplerAddressMode) -> VK3D_Sampler_Desc {
    return {mag = .LINEAR, min = .LINEAR, mip = .LINEAR, wrap_u = wrap, wrap_v = wrap, wrap_w = wrap, anisotropy = 8, max_lod = 16}
}

// Bilinear clamp without mips: render targets and LUTs.
vk3d_sampler_desc_target :: proc "contextless" () -> VK3D_Sampler_Desc {
    return {mag = .LINEAR, min = .LINEAR, mip = .NEAREST, wrap_u = .CLAMP_TO_EDGE, wrap_v = .CLAMP_TO_EDGE, wrap_w = .CLAMP_TO_EDGE}
}

// Nearest clamp without mips.
vk3d_sampler_desc_nearest :: proc "contextless" () -> VK3D_Sampler_Desc {
    return {mag = .NEAREST, min = .NEAREST, mip = .NEAREST, wrap_u = .CLAMP_TO_EDGE, wrap_v = .CLAMP_TO_EDGE, wrap_w = .CLAMP_TO_EDGE}
}

// Every field packed into one word: equal descriptions give equal keys and
// different ones different keys (each field has its own bit range).
vk3d_sampler_key :: proc "contextless" (d: VK3D_Sampler_Desc) -> u64 {
    k: u64
    k |= u64(d.mag) & 0x1
    k |= (u64(d.min) & 0x1) << 1
    k |= (u64(d.mip) & 0x1) << 2
    k |= (u64(d.wrap_u) & 0x7) << 3
    k |= (u64(d.wrap_v) & 0x7) << 6
    k |= (u64(d.wrap_w) & 0x7) << 9
    k |= (d.compare ? u64(1) : 0) << 12
    k |= (u64(d.compare_op) & 0x7) << 13
    k |= u64(d.anisotropy) << 16
    k |= u64(d.max_lod) << 24
    k |= (u64(d.border) & 0x7) << 32
    return k
}

VK3D_Sampler_Cache :: struct {
    samplers:  map[u64]vk.Sampler,
    max_aniso: f32, // device limit
}

// The sampler for a description, created on first use and owned by the cache.
vk3d_sampler :: proc(r: ^VK3D_Renderer, d: VK3D_Sampler_Desc) -> vk.Sampler {
    key := vk3d_sampler_key(d)
    if s, ok := r.sampler_cache.samplers[key]; ok { return s }
    aniso := min(f32(d.anisotropy), r.sampler_cache.max_aniso)
    sci := vk.SamplerCreateInfo{
        sType            = .SAMPLER_CREATE_INFO,
        magFilter        = d.mag,
        minFilter        = d.min,
        mipmapMode       = d.mip,
        addressModeU     = d.wrap_u,
        addressModeV     = d.wrap_v,
        addressModeW     = d.wrap_w,
        anisotropyEnable = aniso > 1,
        maxAnisotropy    = max(aniso, 1),
        compareEnable    = b32(d.compare),
        compareOp        = d.compare_op,
        minLod           = 0,
        maxLod           = f32(d.max_lod),
        borderColor      = d.border,
    }
    s: vk.Sampler
    if vk.CreateSampler(r.device, &sci, nil, &s) != .SUCCESS {
        report_eprintln("vk3d: sampler creation failed")
        return 0
    }
    r.sampler_cache.samplers[key] = s
    return s
}

@(private)
vk3d_sampler_cache_destroy :: proc(r: ^VK3D_Renderer) {
    for _, s in r.sampler_cache.samplers { vk.DestroySampler(r.device, s, nil) }
    delete(r.sampler_cache.samplers)
    r.sampler_cache.samplers = nil
}

// ----------------------------------------------------------------------------
// Ring allocator: per-frame uniform data (Frame, Env, each draw's VeDraw).
// One buffer per frame in flight, reset when the frame starts; blocks are
// bound through UNIFORM_BUFFER_DYNAMIC descriptors with their ring offset.
// ----------------------------------------------------------------------------

VK3D_RING_INITIAL :: 1 << 20 // 1 MiB: about 3000 PBR draws (VeDraw 320 bytes)

VK3D_Ring :: struct {
    buf:        vk.Buffer,
    mem:        vk.DeviceMemory,
    mapped:     [^]u8,
    capacity:   int,
    head:       int,
    align:      int, // the larger of the uniform and storage buffer offset alignments
    wanted:     int, // bytes asked for this frame, including what did not fit
    generation: u32, // bumped when the buffer is replaced (descriptor sets go stale)
}

// Where `size` bytes go in a ring of `capacity` whose next free byte is
// `head`: the offset (aligned up to `align`, a power of two) and the new
// head. ok is false when it does not fit; the head then stays where it was.
vk3d_ring_take :: proc "contextless" (head, size, align, capacity: int) -> (offset, new_head: int, ok: bool) {
    a := max(align, 1)
    offset = (head + a - 1) & ~(a - 1)
    if size < 0 || offset + size > capacity { return 0, head, false }
    return offset, offset + size, true
}

// The capacity a ring should grow to so `wanted` bytes fit (doubling).
vk3d_ring_grown :: proc "contextless" (capacity, wanted: int) -> int {
    c := max(capacity, 4096)
    for c < wanted { c *= 2 }
    return c
}

@(private)
vk3d_ring_create :: proc(r: ^VK3D_Renderer, ring: ^VK3D_Ring, capacity: int) -> bool {
    // uniform blocks, the instance matrices of instanced draws, the light list
    ring.buf, ring.mem = vk3d_create_buffer(r, vk.DeviceSize(capacity), {.UNIFORM_BUFFER, .VERTEX_BUFFER, .STORAGE_BUFFER, .TRANSFER_SRC}, {.HOST_VISIBLE, .HOST_COHERENT})
    if ring.buf == 0 || ring.mem == 0 { return false }
    mapped: rawptr
    if vk.MapMemory(r.device, ring.mem, 0, vk.DeviceSize(capacity), {}, &mapped) != .SUCCESS { return false }
    ring.mapped = ([^]u8)(mapped)
    ring.capacity = capacity
    ring.head = 0
    ring.wanted = 0
    ring.align = max(int(r.limits.minUniformBufferOffsetAlignment), int(r.limits.minStorageBufferOffsetAlignment), 16)
    return true
}

@(private)
vk3d_ring_destroy :: proc(r: ^VK3D_Renderer, ring: ^VK3D_Ring) {
    if ring.buf != 0 { vk.DestroyBuffer(r.device, ring.buf, nil) }
    if ring.mem != 0 { vk.FreeMemory(r.device, ring.mem, nil) }
    ring^ = {}
}

// Start of a frame whose previous use has finished on the GPU: grow if the
// last use ran out, then rewind.
@(private)
vk3d_ring_reset :: proc(r: ^VK3D_Renderer, ring: ^VK3D_Ring) {
    if ring.wanted > ring.capacity {
        grown := vk3d_ring_grown(ring.capacity, ring.wanted)
        gen := ring.generation
        vk3d_ring_destroy(r, ring)
        if !vk3d_ring_create(r, ring, grown) {
            report_eprintln("vk3d: uniform ring could not grow to", grown, "bytes")
        }
        ring.generation = gen + 1
    }
    ring.head = 0
    ring.wanted = 0
}

// Copy `data` into the ring; the offset is what the dynamic descriptor takes.
// ok is false when the ring is full this frame (it grows for the next one).
@(private)
vk3d_ring_push :: proc(ring: ^VK3D_Ring, data: rawptr, size: int) -> (offset: u32, ok: bool) {
    off, head, fits := vk3d_ring_take(ring.head, size, ring.align, ring.capacity)
    aligned := (ring.wanted + ring.align - 1) & ~(ring.align - 1)
    ring.wanted = aligned + size
    if !fits || ring.mapped == nil { return 0, false }
    runtime.mem_copy_non_overlapping(&ring.mapped[off], data, size)
    ring.head = head
    return u32(off), true
}
