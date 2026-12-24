package voidengine

// Vulkan port, M2: the probe grid on the GPU, the Vulkan side of
// gl3d_env_set_probe_grid (gl3d_probegrid.odin has the two texture layouts
// and packs them). The grid's texels go up inside the frame, from the frame's
// ring, whenever the grid's version moved: an incremental grid that retraces a
// few probes a frame costs one buffer copy and no wait.
//
//   vk3d_world_set_probe_grid(world, &grid)   // the grid must stay alive while it is set
//   vk3d_world_set_probe_grid(world, nil)     // off (the images are freed)

import "base:runtime"
import vk "vendor:vulkan"

VK3D_Probegrid :: struct {
    grid:      ^R3D_Probe_Grid,
    strength:  f32,
    edge_fade: f32,
    tex:       VK3D_Image, // 2D RGBA16F: six texels per probe (the mode with the visibility test)
    tex3:      VK3D_Image, // 3D RGBA16F: the SH slabs (the filtered mode)
    version:   u64,        // the grid version the bound image holds
    ready:     bool,       // an image holds this grid's data
}

vk3d_probegrid_free :: proc(r: ^VK3D_Renderer, PG: ^VK3D_Probegrid) {
    vk3d_image_destroy(r, &PG.tex)
    vk3d_image_destroy(r, &PG.tex3)
    PG^ = {}
}

// Light the world from a probe grid (nil: off). strength 1 replaces the sky
// ambient and the bounce volume inside the grid; edge_fade (m; 0: one
// spacing) fades it out toward the grid's faces. Turning it off waits for the GPU.
vk3d_world_set_probe_grid :: proc(w: ^VK3D_World, g: ^R3D_Probe_Grid, strength: f32 = 1, edge_fade: f32 = 0) {
    PG := &w.probegrid
    if g == nil || r3d_probegrid_count(g) == 0 {
        if PG.tex.image != 0 || PG.tex3.image != 0 { vk.DeviceWaitIdle(w.r.device) }
        vk3d_probegrid_free(w.r, PG)
        return
    }
    if PG.grid != g { PG.ready = false }
    PG.grid, PG.strength, PG.edge_fade = g, strength, edge_fade
}

// Inside a frame, outside a rendering pass: bring the image up to the grid's
// version. Returns whether an image holds the grid (false: the lit programs
// read the fallback and the block says there is no grid).
vk3d_probegrid_update :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer, PG: ^VK3D_Probegrid) -> bool {
    g := PG.grid
    if g == nil || r3d_probegrid_count(g) == 0 { return false }
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // the packed texels, every update
    filtered := g.no_visibility
    w, h, d: u32
    if filtered {
        w, h, d = u32(g.res.x), u32(g.res.y), u32(g.res.z * 3)
    } else {
        w, h, d = u32(g.res.x * GL3D_PROBEGRID_TEXELS), u32(g.res.y * g.res.z), 1
    }
    img, other := filtered ? &PG.tex3 : &PG.tex, filtered ? &PG.tex : &PG.tex3
    if other.image != 0 || (img.image != 0 && (img.w != w || img.h != h || img.d != d)) {
        // the mode or the size changed: rare, so wait out the frames that sample the old image
        vk.DeviceWaitIdle(r.device)
        vk3d_image_destroy(r, other)
        vk3d_image_destroy(r, img)
        PG.ready = false
    }
    if img.image == 0 {
        ok: bool
        img^, ok = vk3d_image_create(r, w, h, d, .R16G16B16A16_SFLOAT, {.SAMPLED, .TRANSFER_DST})
        if !ok { return false }
        PG.ready = false
    }
    if PG.ready && PG.version == g.version { return true }
    data: []f32
    if filtered {
        data = r3d_probegrid_pack_filtered(g, context.temp_allocator)
    } else {
        data, _, _ = r3d_probegrid_pack(g, context.temp_allocator)
    }
    half := make([]f16, len(data), context.temp_allocator)
    for v, i in data { half[i] = f16(v) } // GL stores it as RGBA16F too
    ring := &r.frames[r.frame_index].ring
    offset, pushed := vk3d_ring_push(ring, raw_data(half), len(half) * size_of(f16))
    if !pushed { return PG.ready } // the ring grows for the next frame; until then the last upload stands
    vk3d_transition(cmd, img.image, &img.layout, .TRANSFER_DST_OPTIMAL, discard = true)
    region := vk.BufferImageCopy{
        bufferOffset     = vk.DeviceSize(offset),
        imageSubresource = {aspectMask = {.COLOR}, layerCount = 1},
        imageExtent      = {width = w, height = h, depth = d},
    }
    vk.CmdCopyBufferToImage(cmd, ring.buf, img.image, .TRANSFER_DST_OPTIMAL, 1, &region)
    vk3d_transition(cmd, img.image, &img.layout, .SHADER_READ_ONLY_OPTIMAL)
    PG.version, PG.ready = g.version, true
    return true
}
