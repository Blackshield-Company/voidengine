package voidengine

// Headless device query for the Vulkan port (docs/VULKAN-PORT.md): loads the
// Vulkan loader directly (no SDL video, no window, no surface), creates a
// bare instance and reads the features R3D_Vk_Caps lists from each physical
// device. Pass the result to r3d_vk_caps_verdict.

import "core:dynlib"
import "core:strings"
import vk "vendor:vulkan"

@(private="file")
caps_gipa: vk.ProcGetInstanceProcAddr

@(private="file")
caps_set_proc :: proc(p: rawptr, name: cstring) {
    (cast(^rawptr)p)^ = cast(rawptr)caps_gipa(nil, name)
}

// One R3D_Vk_Caps per physical device (device_name is allocated). ok is
// false when there is no loader or no instance; then the slice is empty.
vk3d_query_caps :: proc(allocator := context.allocator) -> (devices: []R3D_Vk_Caps, ok: bool) {
    lib, loaded := dynlib.load_library("libvulkan.so.1")
    if !loaded { lib, loaded = dynlib.load_library("libvulkan.so") }
    if !loaded { return nil, false }
    defer dynlib.unload_library(lib)
    sym, found := dynlib.symbol_address(lib, "vkGetInstanceProcAddr")
    if !found { return nil, false }
    caps_gipa = cast(vk.ProcGetInstanceProcAddr)sym
    vk.load_proc_addresses_custom(caps_set_proc)

    api: u32 = vk.API_VERSION_1_0
    if vk.EnumerateInstanceVersion != nil { vk.EnumerateInstanceVersion(&api) }
    app := vk.ApplicationInfo{
        sType = .APPLICATION_INFO, pApplicationName = "voidengine-caps", pEngineName = "voidengine",
        apiVersion = api >= vk.API_VERSION_1_3 ? vk.API_VERSION_1_3 : api,
    }
    ici := vk.InstanceCreateInfo{sType = .INSTANCE_CREATE_INFO, pApplicationInfo = &app}
    inst: vk.Instance
    if vk.CreateInstance(&ici, nil, &inst) != .SUCCESS { return nil, false }
    vk.load_proc_addresses_instance(inst)
    defer vk.DestroyInstance(inst, nil)

    n: u32
    vk.EnumeratePhysicalDevices(inst, &n, nil)
    pds := make([]vk.PhysicalDevice, int(n), context.temp_allocator)
    vk.EnumeratePhysicalDevices(inst, &n, raw_data(pds))
    out := make([]R3D_Vk_Caps, int(n), allocator)
    for pd, i in pds { vk3d_fill_caps(pd, &out[i], allocator) }
    return out, true
}

// What one physical device offers (the instance procs must be loaded).
// device_name is allocated with `allocator`.
@(private)
vk3d_fill_caps :: proc(pd: vk.PhysicalDevice, c: ^R3D_Vk_Caps, allocator := context.allocator) {
    props: vk.PhysicalDeviceProperties
    vk.GetPhysicalDeviceProperties(pd, &props)
    c.api_major = props.apiVersion >> 22
    c.api_minor = (props.apiVersion >> 12) & 0x3ff
    name := props.deviceName
    c.device_name = strings.clone(string(cstring(&name[0])), allocator)
    c.max_bound_sets = props.limits.maxBoundDescriptorSets
    c.max_push_constants = props.limits.maxPushConstantsSize
    c.max_sampled_images_stage = props.limits.maxPerStageDescriptorSampledImages

    mesh := vk.PhysicalDeviceMeshShaderFeaturesEXT{sType = .PHYSICAL_DEVICE_MESH_SHADER_FEATURES_EXT}
    rq := vk.PhysicalDeviceRayQueryFeaturesKHR{sType = .PHYSICAL_DEVICE_RAY_QUERY_FEATURES_KHR, pNext = &mesh}
    accel := vk.PhysicalDeviceAccelerationStructureFeaturesKHR{sType = .PHYSICAL_DEVICE_ACCELERATION_STRUCTURE_FEATURES_KHR, pNext = &rq}
    f13 := vk.PhysicalDeviceVulkan13Features{sType = .PHYSICAL_DEVICE_VULKAN_1_3_FEATURES, pNext = &accel}
    f12 := vk.PhysicalDeviceVulkan12Features{sType = .PHYSICAL_DEVICE_VULKAN_1_2_FEATURES, pNext = &f13}
    f11 := vk.PhysicalDeviceVulkan11Features{sType = .PHYSICAL_DEVICE_VULKAN_1_1_FEATURES, pNext = &f12}
    f2 := vk.PhysicalDeviceFeatures2{sType = .PHYSICAL_DEVICE_FEATURES_2, pNext = &f11}
    // the extension structs may only be chained when the device has them
    mesh_ext := vk3d_device_has_extension(pd, "VK_EXT_mesh_shader")
    rq_ext := vk3d_device_has_extension(pd, "VK_KHR_ray_query")
    accel_ext := vk3d_device_has_extension(pd, "VK_KHR_acceleration_structure")
    if !mesh_ext { rq.pNext = nil }
    if !rq_ext { accel.pNext = rq.pNext }
    if !accel_ext { f13.pNext = accel.pNext }
    if c.api_major == 1 && c.api_minor < 3 { f12.pNext = f13.pNext }
    if c.api_major == 1 && c.api_minor < 2 { f11.pNext = nil }
    if c.api_major == 1 && c.api_minor < 1 { f2.pNext = nil }
    if vk.GetPhysicalDeviceFeatures2 != nil { vk.GetPhysicalDeviceFeatures2(pd, &f2) } else { vk.GetPhysicalDeviceFeatures(pd, &f2.features) }

    f := f2.features
    c.multi_draw_indirect = bool(f.multiDrawIndirect)
    c.indirect_first_instance = bool(f.drawIndirectFirstInstance)
    c.sampler_anisotropy = bool(f.samplerAnisotropy)
    c.texture_compression_bc = bool(f.textureCompressionBC)
    c.image_cube_array = bool(f.imageCubeArray)
    c.storage_image_formats = bool(f.shaderStorageImageExtendedFormats)
    c.shader_draw_parameters = bool(f11.shaderDrawParameters)
    c.descriptor_indexing = bool(f12.descriptorIndexing) && bool(f12.runtimeDescriptorArray) &&
        bool(f12.descriptorBindingPartiallyBound) && bool(f12.shaderSampledImageArrayNonUniformIndexing)
    c.timeline_semaphore = bool(f12.timelineSemaphore)
    c.draw_indirect_count = bool(f12.drawIndirectCount)
    c.buffer_device_address = bool(f12.bufferDeviceAddress)
    c.dynamic_rendering = bool(f13.dynamicRendering)
    c.synchronization2 = bool(f13.synchronization2)
    c.mesh_shader = mesh_ext && bool(mesh.meshShader) && bool(mesh.taskShader)
    c.ray_query = rq_ext && bool(rq.rayQuery)
    c.acceleration_structure = accel_ext && bool(accel.accelerationStructure)
}
