package voidengine

// ============================================================================
// vk3d_capture — read back one presented frame on the Vulkan path (shots and
// image checks; the GL path has gl3d_read_screen). Request it before a frame,
// take the pixels after its vk3d_end_frame:
//
//   ve.vk3d_capture_request(r)
//   ... draw, ve.vk3d_end_frame(r)
//   if px, w, h, ok := ve.vk3d_capture_take(r); ok { ... } // RGBA8, rows top first
//
// The swapchain image is copied to a host buffer after the composite (and UI)
// pass, before it goes to PRESENT_SRC; that frame waits for the queue, so
// capture only when needed.
// ============================================================================

import vk "vendor:vulkan"

VK3D_Capture :: struct {
    requested: bool,
    ready:     bool,
    buf:       vk.Buffer,
    mem:       vk.DeviceMemory,
    pixels:    [dynamic]u8,
    w, h:      int,
}

vk3d_capture_request :: proc(r: ^VK3D_Renderer) {
    r.capture.requested = true
    r.capture.ready = false
}

// RGBA8 pixels of the captured frame (owned by the renderer, valid until the
// next capture); ok false when none is ready or the device cannot copy from
// its swapchain.
vk3d_capture_take :: proc(r: ^VK3D_Renderer) -> (pixels: []u8, w, h: int, ok: bool) {
    if !r.capture.ready { return nil, 0, 0, false }
    r.capture.ready = false
    return r.capture.pixels[:], r.capture.w, r.capture.h, true
}

@(private)
vk3d_capture_record :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer) -> bool {
    c := &r.capture
    if !c.requested { return false }
    c.requested = false
    if !r.can_capture { return false }
    w, h := int(r.swap_extent.width), int(r.swap_extent.height)
    c.buf, c.mem = vk3d_create_buffer(r, vk.DeviceSize(w * h * 4), {.TRANSFER_DST}, {.HOST_VISIBLE, .HOST_COHERENT})
    c.w, c.h = w, h
    image := r.swap_images[r.swap_image_index]
    layout := &r.swap_layouts[r.swap_image_index]
    vk3d_transition(cmd, image, layout, .TRANSFER_SRC_OPTIMAL)
    region := vk.BufferImageCopy{
        imageSubresource = {aspectMask = {.COLOR}, layerCount = 1},
        imageExtent      = {width = u32(w), height = u32(h), depth = 1},
    }
    vk.CmdCopyImageToBuffer(cmd, image, .TRANSFER_SRC_OPTIMAL, c.buf, 1, &region)
    return true
}

@(private)
vk3d_capture_finish :: proc(r: ^VK3D_Renderer) {
    c := &r.capture
    vk.QueueWaitIdle(r.queue)
    n := c.w * c.h * 4
    resize(&c.pixels, n)
    mapped: rawptr
    vk.MapMemory(r.device, c.mem, 0, vk.DeviceSize(n), {}, &mapped)
    src := ([^]u8)(mapped)[:n]
    bgra := r.swap_format == .B8G8R8A8_UNORM || r.swap_format == .B8G8R8A8_SRGB
    for i := 0; i < n; i += 4 {
        if bgra {
            c.pixels[i], c.pixels[i + 1], c.pixels[i + 2] = src[i + 2], src[i + 1], src[i]
        } else {
            c.pixels[i], c.pixels[i + 1], c.pixels[i + 2] = src[i], src[i + 1], src[i + 2]
        }
        c.pixels[i + 3] = 255
    }
    vk.UnmapMemory(r.device, c.mem)
    vk.DestroyBuffer(r.device, c.buf, nil)
    vk.FreeMemory(r.device, c.mem, nil)
    c.buf, c.mem = 0, 0
    c.ready = true
}
