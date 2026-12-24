package voidengine

// Vulkan port, M3: the post passes between the lit scene and the composite,
// as gl3d_end_frame runs them: auto exposure (gl3d_auto_exposure), bloom (the
// level chain, or the threshold bloom when bloom_mix is 0) and SSAO with its
// blur (gl3d_ssao_pass). The same shaders, sizes and rows as GL; FXAA, contact
// shadows and grain are in the composite itself.
//
// Settings live on VK3D_World under GL3D_Renderer's names and are set by
// vk3d_world_look_apply. A frame that has to meter at once (the first, or
// after vk3d_world_exposure_reset) submits what it has recorded and waits for
// the GPU, as GL's synchronous read does; the others use the metering of the
// frame that last had this frame's slot.

import "core:math"
import "core:mem"
import "core:time"
import vk "vendor:vulkan"

VK3D_Post :: struct {
    // auto exposure: a GL3D_AE_W x GL3D_AE_H log-luminance target, read back
    ae_prog:    ^VK3D_Program,
    ae:         VK3D_Image,
    ae_buf:     [VK3D_FRAMES_IN_FLIGHT]vk.Buffer,
    ae_mem:     [VK3D_FRAMES_IN_FLIGHT]vk.DeviceMemory,
    ae_map:     [VK3D_FRAMES_IN_FLIGHT][^]f32,
    ae_pending: [VK3D_FRAMES_IN_FLIGHT]bool, // the slot's buffer holds an unread metering
    ae_snap:    bool,
    ae_valid:   bool,
    ae_log_avg: f32, // adapted log2 average luminance (engine units)
    ae_tick:    time.Tick,
    ae_failed:  bool,
    exposure_eff: f32, // the exposure the last composite used
    // bloom
    down, up, bright, blur: ^VK3D_Program,
    chain:        [GL3D_BLOOM_LEVELS]VK3D_Image,
    levels:       int,
    half:         [3]VK3D_Image, // the threshold bloom: bright, and the blur's two
    bloom_failed: bool,
    // SSAO: ao, view depth
    ssao, ssao_blur: ^VK3D_Program,
    ao:           [2]VK3D_Image,
    ao_half:      bool,
    ssao_failed:  bool,
    w, h:         i32, // the frame size the targets were made for
}

// Fullscreen draw of a post program into one image, left ready to sample.
// Any blend but .Opaque draws over what the image holds.
@(private)
vk3d_post_draw :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer, p: ^VK3D_Program, dst: ^VK3D_Image, blend := VK3D_Blend.Opaque, blocks: []VK3D_Block_Bind = nil) -> bool {
    vk3d_transition(cmd, dst.image, &dst.layout, .COLOR_ATTACHMENT_OPTIMAL, discard = blend == .Opaque)
    color := [1]VK3D_Attachment{{view = dst.view, load = blend == .Opaque ? .DONT_CARE : .LOAD, store = .STORE}}
    vk3d_begin_rendering(cmd, i32(dst.w), i32(dst.h), color[:])
    vk3d_set_viewport(cmd, i32(dst.w), i32(dst.h))
    state := VK3D_Pipeline_State{color_count = 1, vertex = .Post, blend = blend}
    state.color_formats[0] = dst.format
    ok := vk3d_program_draw(r, cmd, p, state, blocks, 6)
    vk.CmdEndRendering(cmd)
    vk3d_transition(cmd, dst.image, &dst.layout, .SHADER_READ_ONLY_OPTIMAL)
    return ok
}

@(private="file")
post_program :: proc(r: ^VK3D_Renderer, p: ^^VK3D_Program, name, frag: string) -> bool {
    if p^ == nil { p^ = vk3d_program_create(r, {name = name, vert = GL3D_POST_VERT, frag = frag}) }
    return p^ != nil
}

@(private="file")
post_target :: proc(r: ^VK3D_Renderer, w, h: i32, format: vk.Format, extra: vk.ImageUsageFlags = {}) -> (img: VK3D_Image, ok: bool) {
    return vk3d_image_create(r, u32(w), u32(h), 1, format, {.COLOR_ATTACHMENT, .SAMPLED} + extra)
}

// The frame's targets follow its size: drop them when it changed.
@(private="file")
post_targets_free :: proc(r: ^VK3D_Renderer, P: ^VK3D_Post) {
    vk.DeviceWaitIdle(r.device)
    for &i in P.chain { vk3d_image_destroy(r, &i) }
    for &i in P.half { vk3d_image_destroy(r, &i) }
    for &i in P.ao { vk3d_image_destroy(r, &i) }
    P.levels = 0
}

@(private)
vk3d_post_size :: proc(w: ^VK3D_World) {
    P := &w.post
    if P.w == w.w && P.h == w.h { return }
    if P.w != 0 { post_targets_free(w.r, P) }
    P.w, P.h = w.w, w.h
}

@(private)
vk3d_post_free :: proc(r: ^VK3D_Renderer, P: ^VK3D_Post) {
    post_targets_free(r, P)
    vk3d_image_destroy(r, &P.ae)
    for b in P.ae_buf { if b != 0 { vk.DestroyBuffer(r.device, b, nil) } }
    for m in P.ae_mem { if m != 0 { vk.FreeMemory(r.device, m, nil) } }
    for p in ([]^VK3D_Program{P.ae_prog, P.down, P.up, P.bright, P.blur, P.ssao, P.ssao_blur}) { vk3d_program_destroy(r, p) }
    P^ = {}
}

// Adapt instantly on the next frame (camera cuts, shots), as gl3d_exposure_reset.
vk3d_world_exposure_reset :: proc(w: ^VK3D_World) {
    w.post.ae_snap = true
}

// Submit what this frame has recorded so far, wait for it and go on recording
// into the same command buffer. The swapchain image must be untouched so far.
@(private="file")
post_frame_flush :: proc(r: ^VK3D_Renderer) -> bool {
    frame := &r.frames[r.frame_index]
    vk.EndCommandBuffer(frame.cmd)
    frame.timeline_value += 1
    signal := vk.SemaphoreSubmitInfo{sType = .SEMAPHORE_SUBMIT_INFO, semaphore = frame.timeline, value = frame.timeline_value, stageMask = {.ALL_COMMANDS}}
    info := vk.CommandBufferSubmitInfo{sType = .COMMAND_BUFFER_SUBMIT_INFO, commandBuffer = frame.cmd}
    submit := vk.SubmitInfo2{
        sType = .SUBMIT_INFO_2, commandBufferInfoCount = 1, pCommandBufferInfos = &info,
        signalSemaphoreInfoCount = 1, pSignalSemaphoreInfos = &signal,
    }
    ok := vk.QueueSubmit2(r.queue, 1, &submit, 0) == .SUCCESS
    if ok { vk3d_wait_timeline(r.device, frame.timeline, frame.timeline_value) } else { frame.timeline_value -= 1 }
    vk.ResetCommandBuffer(frame.cmd, {})
    bi := vk.CommandBufferBeginInfo{sType = .COMMAND_BUFFER_BEGIN_INFO, flags = {.ONE_TIME_SUBMIT}}
    vk.BeginCommandBuffer(frame.cmd, &bi)
    return ok
}

@(private="file")
post_ae_init :: proc(r: ^VK3D_Renderer, P: ^VK3D_Post) -> bool {
    if P.ae_prog != nil { return true }
    SIZE :: vk.DeviceSize(GL3D_AE_W * GL3D_AE_H * size_of(f32))
    ok: bool
    P.ae, ok = post_target(r, GL3D_AE_W, GL3D_AE_H, .R32_SFLOAT, {.TRANSFER_SRC})
    if !ok { return false }
    for i in 0 ..< VK3D_FRAMES_IN_FLIGHT {
        P.ae_buf[i], P.ae_mem[i] = vk3d_create_buffer(r, SIZE, {.TRANSFER_DST}, {.HOST_VISIBLE, .HOST_COHERENT})
        if P.ae_buf[i] == 0 || P.ae_mem[i] == 0 { return false }
        mapped: rawptr
        if vk.MapMemory(r.device, P.ae_mem[i], 0, SIZE, {}, &mapped) != .SUCCESS { return false }
        P.ae_map[i] = cast([^]f32)mapped
    }
    P.ae_snap = true
    return post_program(r, &P.ae_prog, "auto_exposure", GL3D_AE_FRAG)
}

// Meters the scene; returns the exposure for this frame's composite.
@(private)
vk3d_post_exposure :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, scene: vk.ImageView) -> f32 {
    r, P := w.r, &w.post
    P.exposure_eff = w.exposure
    a := w.auto_exposure
    if !a.enabled { P.ae_valid = false; return P.exposure_eff } // turned on again: it meters at once
    if P.ae_failed { return P.exposure_eff }
    if !post_ae_init(r, P) {
        report_eprintln("vk3d: auto exposure failed to start; fixed exposure")
        P.ae_failed = true
        return P.exposure_eff
    }
    a = r3d_auto_exposure_resolved(a)
    now := time.tick_now()
    dt := P.ae_tick == {} ? f32(0) : f32(time.duration_seconds(time.tick_diff(P.ae_tick, now)))
    P.ae_tick = now
    dt = math.clamp(dt, 0, 0.1)

    slot := r.frame_index
    samples: [GL3D_AE_W * GL3D_AE_H]f32
    snap := P.ae_snap || !P.ae_valid
    have := false
    if snap {
        P.ae_pending = {} // meterings from before the cut
    } else if P.ae_pending[slot] { // the frame that wrote it has finished: its slot was waited for
        mem.copy_non_overlapping(&samples[0], P.ae_map[slot], size_of(samples))
        P.ae_pending[slot] = false
        have = true
    }
    vk3d_program_set(P.ae_prog, "u_cell", [2]f32{1.0 / GL3D_AE_W, 1.0 / GL3D_AE_H})
    vk3d_program_texture(P.ae_prog, "u_scene", scene, vk3d_sampler(r, vk3d_sampler_desc_target()))
    if vk3d_post_draw(r, cmd, P.ae_prog, &P.ae) {
        vk3d_transition(cmd, P.ae.image, &P.ae.layout, .TRANSFER_SRC_OPTIMAL)
        region := vk.BufferImageCopy{
            imageSubresource = {aspectMask = {.COLOR}, layerCount = 1},
            imageExtent      = {width = GL3D_AE_W, height = GL3D_AE_H, depth = 1},
        }
        vk.CmdCopyImageToBuffer(cmd, P.ae.image, .TRANSFER_SRC_OPTIMAL, P.ae_buf[slot], 1, &region)
        host := vk.MemoryBarrier2{
            sType = .MEMORY_BARRIER_2, srcStageMask = {.COPY}, srcAccessMask = {.TRANSFER_WRITE}, dstStageMask = {.HOST}, dstAccessMask = {.HOST_READ},
        }
        dep := vk.DependencyInfo{sType = .DEPENDENCY_INFO, memoryBarrierCount = 1, pMemoryBarriers = &host}
        vk.CmdPipelineBarrier2(cmd, &dep)
        if snap {
            if post_frame_flush(r) {
                mem.copy_non_overlapping(&samples[0], P.ae_map[slot], size_of(samples))
                have = true
            }
        } else {
            P.ae_pending[slot] = true
        }
    }
    if have {
        target := r3d_ae_meter(samples[:], GL3D_AE_W, GL3D_AE_H, a)
        P.ae_log_avg = snap ? target : r3d_ae_adapt(P.ae_log_avg, target, dt, a)
        P.ae_valid, P.ae_snap = true, false
    }
    if P.ae_valid { P.exposure_eff = r3d_ae_exposure(P.ae_log_avg, a) * w.exposure }
    return P.exposure_eff
}

// Bloom of the scene (gl3d_bloom_chain, or the threshold bloom): the image to
// mix in, the chain's normalisation, and which of the two ran. View 0: none.
@(private)
vk3d_post_bloom :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, scene: vk.ImageView) -> (view: vk.ImageView, norm: f32, chain: bool) {
    r, P := w.r, &w.post
    norm = 1
    if !w.bloom || P.bloom_failed { return }
    sampler := vk3d_sampler(r, vk3d_sampler_desc_target())
    pw, ph := max(w.w / 2, 1), max(w.h / 2, 1)
    fail :: proc(P: ^VK3D_Post) { report_eprintln("vk3d: bloom failed to start; it is off"); P.bloom_failed = true }
    if w.bloom_mix > 0 {
        if !post_program(r, &P.down, "bloom_down", GL3D_BLOOM_DOWN_FRAG) || !post_program(r, &P.up, "bloom_up", GL3D_BLOOM_UP_FRAG) { fail(P); return }
        if P.levels == 0 {
            lw, lh := pw, ph
            for i in 0 ..< GL3D_BLOOM_LEVELS {
                if lw < 2 || lh < 2 { break }
                ok: bool
                P.chain[i], ok = post_target(r, lw, lh, .B10G11R11_UFLOAT_PACK32)
                if !ok { fail(P); return }
                P.levels = i + 1
                lw, lh = max(lw / 2, 1), max(lh / 2, 1)
            }
        }
        if P.levels > 0 {
            src, sw, sh := scene, u32(w.w), u32(w.h)
            for i in 0 ..< P.levels {
                vk3d_program_set(P.down, "u_texel", [2]f32{1 / f32(sw), 1 / f32(sh)})
                vk3d_program_set(P.down, "u_karis", f32(i == 0 ? 1 : 0))
                vk3d_program_texture(P.down, "u_tex", src, sampler)
                if !vk3d_post_draw(r, cmd, P.down, &P.chain[i]) { return }
                src, sw, sh = P.chain[i].view, P.chain[i].w, P.chain[i].h
            }
            for i := P.levels - 2; i >= 0; i -= 1 {
                s := &P.chain[i + 1]
                vk3d_program_set(P.up, "u_texel", [2]f32{1 / f32(s.w), 1 / f32(s.h)})
                vk3d_program_texture(P.up, "u_tex", s.view, sampler)
                if !vk3d_post_draw(r, cmd, P.up, &P.chain[i], .Additive) { return }
            }
            return P.chain[0].view, 1 / f32(P.levels), true
        }
    }
    if !post_program(r, &P.bright, "bright", GL3D_BRIGHT_FRAG) || !post_program(r, &P.blur, "blur", GL3D_BLUR_FRAG) { fail(P); return }
    if P.half[0].image == 0 {
        for &t in P.half {
            ok: bool
            t, ok = post_target(r, pw, ph, .R16G16B16A16_SFLOAT)
            if !ok { fail(P); return }
        }
    }
    vk3d_program_set(P.bright, "u_threshold", w.bloom_threshold)
    vk3d_program_texture(P.bright, "u_tex", scene, sampler)
    if !vk3d_post_draw(r, cmd, P.bright, &P.half[0]) { return }
    src := P.half[0].view
    for i in 0 ..< 4 { // two rounds of a separable blur
        dst := &P.half[1 + i % 2]
        vk3d_program_set(P.blur, "u_dir", i % 2 == 0 ? [2]f32{1.5 / f32(pw), 0} : [2]f32{0, 1.5 / f32(ph)})
        vk3d_program_texture(P.blur, "u_tex", src, sampler)
        if !vk3d_post_draw(r, cmd, P.blur, dst) { return }
        src = dst.view
    }
    return src, 1, false
}

// Whether depth reconstruction works for this camera (a perspective one).
@(private)
vk3d_post_depth_cam :: proc(c: ^R3D_Camera) -> bool {
    return c.ortho_height <= 0 && c.fov_y > 0 && c.far_z > c.near_z && c.near_z > 0
}

// SSAO and its blur into post.ao[0]; the scene depth must be readable. False when off.
@(private)
vk3d_post_ssao :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer) -> bool {
    r, P, cam := w.r, &w.post, &w.camera
    if w.ssao_strength <= 0 || w.ssao_samples <= 0 || P.ssao_failed || !vk3d_post_depth_cam(cam) { return false }
    if !post_program(r, &P.ssao, "ssao", GL3D_SSAO_FRAG) || !post_program(r, &P.ssao_blur, "ssao_blur", GL3D_SSAO_BLUR_FRAG) {
        report_eprintln("vk3d: SSAO failed to start; it is off")
        P.ssao_failed = true
        return false
    }
    if P.ao[0].image == 0 || P.ao_half != w.ssao_half {
        if P.ao[0].image != 0 { vk.DeviceWaitIdle(r.device) }
        P.ao_half = w.ssao_half
        aw, ah := w.ssao_half ? max(w.w / 2, 1) : w.w, w.ssao_half ? max(w.h / 2, 1) : w.h
        for &t in P.ao {
            vk3d_image_destroy(r, &t)
            ok: bool
            t, ok = post_target(r, aw, ah, .R16G16_SFLOAT)
            if !ok { P.ssao_failed = true; return false }
        }
    }
    nearest := vk3d_sampler(r, vk3d_sampler_desc_nearest())
    tan_half := math.tan(cam.fov_y * 0.5)
    vk3d_program_set(P.ssao, "u_ssao", [4]f32{w.ssao_strength, w.ssao_radius, f32(w.ssao_samples), f32(w.h) / (2 * max(tan_half, 1e-4))})
    vk3d_program_set(P.ssao, "u_ssao_cam", [4]f32{cam.near_z, cam.far_z, tan_half, f32(w.w) / f32(max(w.h, 1))})
    vk3d_program_texture(P.ssao, "u_depth", w.depth.view, nearest, .DEPTH_STENCIL_READ_ONLY_OPTIMAL)
    if !vk3d_post_draw(r, cmd, P.ssao, &P.ao[0]) { return false }
    for i in 0 ..< 2 {
        vk3d_program_set(P.ssao_blur, "u_dir", i == 0 ? [2]f32{1 / f32(P.ao[0].w), 0} : [2]f32{0, 1 / f32(P.ao[0].h)})
        vk3d_program_texture(P.ssao_blur, "u_ao", P.ao[i].view, nearest)
        if !vk3d_post_draw(r, cmd, P.ssao_blur, &P.ao[1 - i]) { return false }
    }
    return true
}
