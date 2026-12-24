package voidengine

// Vulkan port, M2: the two baked light volumes of the environment, the Vulkan
// side of gl3d_env_set_sky_vis and gl3d_env_set_irradiance. One of each at a
// time; the lit programs sample them through GL's own lighting code.
//
//   vk3d_world_set_sky_vis(world, &sky_vis, model)        // nil clears it
//   vk3d_world_set_irradiance(world, &volume, model)

import "core:math/linalg"
import vk "vendor:vulkan"

VK3D_Volumes :: struct {
    skyvis:      VK3D_Image,    // RGBA8, 3D
    irr:         [3]VK3D_Image, // RGBA16F, 3D: one per colour channel
    // what the Env block takes, as gl3d fills it
    skyvis_m, skyvis_rot: linalg.Matrix4f32,
    skyvis_p, skyvis_size: [4]f32,
    irr_m, irr_rot: linalg.Matrix4f32,
    irr_p, irr_size: [4]f32,
}

vk3d_volumes_free :: proc(r: ^VK3D_Renderer, V: ^VK3D_Volumes) {
    vk3d_image_destroy(r, &V.skyvis)
    for &img in V.irr { vk3d_image_destroy(r, &img) }
    V^ = {}
}

// Upload a baked sky-visibility volume placed in the world by `model`
// (volume space -> world, rigid); nil clears it. Waits for the GPU.
vk3d_world_set_sky_vis :: proc(w: ^VK3D_World, sv: ^R3D_Sky_Vis, model := linalg.MATRIX4F32_IDENTITY, normal_offset: f32 = 0, edge_fade: f32 = 1) -> bool {
    r, V := w.r, &w.volumes
    vk.DeviceWaitIdle(r.device)
    vk3d_image_destroy(r, &V.skyvis)
    V.skyvis_p = {}
    if sv == nil || len(sv.data) == 0 { return true }
    ok: bool
    V.skyvis, ok = vk3d_image_create(r, u32(sv.res.x), u32(sv.res.y), u32(sv.res.z), .R8G8B8A8_UNORM, {.SAMPLED, .TRANSFER_DST})
    if !ok || !vk3d_image_upload(r, &V.skyvis, sv.data) {
        vk3d_image_destroy(r, &V.skyvis)
        return false
    }
    ext := r3d_skyvis_extent(sv)
    V.skyvis_m, V.skyvis_rot = r3d_volume_placement(sv.origin, ext, model)
    V.skyvis_p = {1, normal_offset > 0 ? normal_offset : sv.voxel * 0.6, edge_fade, 0}
    V.skyvis_size = {ext.x, ext.y, ext.z, 0}
    return true
}

// Upload a baked irradiance volume the same way; nil clears it.
vk3d_world_set_irradiance :: proc(
    w: ^VK3D_World, v: ^R3D_Irradiance_Volume, model := linalg.MATRIX4F32_IDENTITY, strength: f32 = 1, normal_offset: f32 = 0, edge_fade: f32 = 1,
) -> bool {
    r, V := w.r, &w.volumes
    vk.DeviceWaitIdle(r.device)
    for &img in V.irr { vk3d_image_destroy(r, &img) }
    V.irr_p = {}
    if v == nil || len(v.data[0]) == 0 { return true }
    n := v.res.x * v.res.y * v.res.z * 4
    half := make([]f16, n)
    defer delete(half)
    for c in 0 ..< 3 {
        if len(v.data[c]) < n { return false }
        for i in 0 ..< n { half[i] = f16(v.data[c][i]) } // GL stores it as RGBA16F too
        ok: bool
        V.irr[c], ok = vk3d_image_create(r, u32(v.res.x), u32(v.res.y), u32(v.res.z), .R16G16B16A16_SFLOAT, {.SAMPLED, .TRANSFER_DST})
        if !ok || !vk3d_image_upload(r, &V.irr[c], (cast([^]u8)raw_data(half))[:n * size_of(f16)]) {
            for &img in V.irr { vk3d_image_destroy(r, &img) }
            return false
        }
    }
    ext := [3]f32{f32(v.res.x), f32(v.res.y), f32(v.res.z)} * v.voxel
    V.irr_m, V.irr_rot = r3d_volume_placement(v.origin, ext, model)
    V.irr_p = {1, normal_offset > 0 ? normal_offset : v.voxel * 0.6, edge_fade, strength}
    V.irr_size = {ext.x, ext.y, ext.z, 0}
    return true
}
