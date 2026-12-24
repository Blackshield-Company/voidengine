package voidengine

// Vulkan port, M2: live reflection probes, the Vulkan side of
// GL3D_Refprobe_Live (gl3d_refprobe.odin). One cube face per due frame: the
// world's queued models and terrains are drawn from the probe's centre into a
// face target, resampled into the probe's capture cube, and after the sixth
// face the cube is prefiltered into the env slot. All of it is recorded in the
// frame's command buffer, between the shadow passes and the lit pass.
//
//   vk3d_world_live_probe_add(world, 0, center, box_min, box_max)
//   vk3d_world_live_probes_set_quality(world, face_size, interval)   // 0 stops and clears

import "core:math/linalg"
import vk "vendor:vulkan"

VK3D_Live_Probe :: struct {
    on:               bool,
    center:           [3]f32, // capture point, world
    box_min, box_max: [3]f32, // influence and parallax box, world
    fade, intensity:  f32,
    capture:          VK3D_Image, // the raw capture: a cube with a full mip chain
    capture_faces:    [6]vk.ImageView, // its level 0, one face each
    slot_views:       [GL3D_REFPROBE_MIPS * 6]vk.ImageView, // the slot's prefiltered cube, per level and face
    mips:             int,
    ready:            bool, // a full cube has been prefiltered into the slot
}

VK3D_Refprobe_Live :: struct {
    probes:   [GL3D_ENV_REFPROBES]VK3D_Live_Probe, // index = the env slot
    sched:    R3D_Refprobe_Schedule,
    size:     i32, // face size (0: no capture)
    far_z:    f32, // capture camera far plane (m; 0: 200)
    color:    VK3D_Image, // the face being drawn
    depth:    VK3D_Image,
    resolve:  ^VK3D_Program,
    failed:   bool,
    faces:    int, // faces captured (stats)
    cubes:    int, // cubes completed
}

@(private="file")
live_probe_free :: proc(r: ^VK3D_Renderer, p: ^VK3D_Live_Probe) {
    for &v in p.capture_faces { if v != 0 { vk.DestroyImageView(r.device, v, nil); v = 0 } }
    for &v in p.slot_views { if v != 0 { vk.DestroyImageView(r.device, v, nil); v = 0 } }
    vk3d_image_destroy(r, &p.capture)
    p.ready = false
}

vk3d_refprobe_live_free :: proc(r: ^VK3D_Renderer, live: ^VK3D_Refprobe_Live) {
    for &p in live.probes { live_probe_free(r, &p) }
    vk3d_image_destroy(r, &live.color)
    vk3d_image_destroy(r, &live.depth)
    vk3d_program_destroy(r, live.resolve)
    live^ = {}
}

// Put a live probe in env slot `slot` (world-space box, unrotated). Slots
// from 0 up are captured in turn.
vk3d_world_live_probe_add :: proc(w: ^VK3D_World, slot: int, center, box_min, box_max: [3]f32, fade: f32 = 0.5, intensity: f32 = 1) -> bool {
    if slot < 0 || slot >= GL3D_ENV_REFPROBES { return false }
    p := &w.live.probes[slot]
    p.on, p.center, p.box_min, p.box_max, p.fade, p.intensity = true, center, box_min, box_max, fade, intensity
    w.live.sched.count = max(w.live.sched.count, slot + 1)
    return true
}

// The tier: face size and frames between faces. A new size restarts the
// cubes; size 0 frees the capture targets and clears the live probes' slots.
// Waits for the GPU when the size changes.
vk3d_world_live_probes_set_quality :: proc(w: ^VK3D_World, size, interval: int) {
    r, live := w.r, &w.live
    n := i32(max(size, 0))
    live.sched.interval = n > 0 ? max(interval, 1) : 0
    if n == live.size { return }
    vk.DeviceWaitIdle(r.device)
    live.size = n
    live.sched.slot, live.sched.face = 0, 0
    vk3d_image_destroy(r, &live.color)
    vk3d_image_destroy(r, &live.depth)
    for &p, slot in live.probes {
        if p.capture.image == 0 { continue }
        live_probe_free(r, &p)
        vk3d_image_destroy(r, &w.refprobes.cube[slot])
        w.refprobes.box_min[slot] = {}
    }
}

@(private="file")
face_view :: proc(r: ^VK3D_Renderer, img: ^VK3D_Image, level, face: u32) -> (v: vk.ImageView, ok: bool) {
    vci := vk.ImageViewCreateInfo{
        sType            = .IMAGE_VIEW_CREATE_INFO,
        image            = img.image,
        viewType         = .D2,
        format           = img.format,
        subresourceRange = {aspectMask = {.COLOR}, baseMipLevel = level, levelCount = 1, baseArrayLayer = face, layerCount = 1},
    }
    ok = vk.CreateImageView(r.device, &vci, nil, &v) == .SUCCESS
    return
}

// The targets of slot's probe at the current size (made once per size).
@(private="file")
live_targets :: proc(w: ^VK3D_World, slot: int) -> bool {
    r, live := w.r, &w.live
    p := &live.probes[slot]
    n := u32(live.size)
    if live.failed { return false }
    ok := true
    if live.color.image == 0 {
        live.color, ok = vk3d_image_create(r, n, n, 1, .R16G16B16A16_SFLOAT, {.COLOR_ATTACHMENT, .SAMPLED})
        if ok { live.depth, ok = vk3d_image_create(r, n, n, 1, .D32_SFLOAT, {.DEPTH_STENCIL_ATTACHMENT}, {.DEPTH}) }
    }
    if ok && live.resolve == nil {
        live.resolve = vk3d_program_create(r, {name = "refprobe_resolve", vert = GL3D_POST_VERT, frag = GL3D_REFPROBE_RESOLVE_FRAG})
        ok = live.resolve != nil
    }
    if ok && w.refprobes.prog == nil {
        w.refprobes.prog = vk3d_program_create(r, {name = "refprobe_prefilter", vert = GL3D_POST_VERT, frag = GL3D_REFPROBE_PREFILTER_FRAG})
        ok = w.refprobes.prog != nil
    }
    if ok && p.capture.image == 0 {
        // a baked probe may hold the slot: its cube goes (frames in flight may still read it)
        if w.refprobes.cube[slot].image != 0 { vk.DeviceWaitIdle(r.device) }
        vk3d_image_destroy(r, &w.refprobes.cube[slot])
        w.refprobes.box_min[slot] = {}
        p.mips = GL3D_REFPROBE_MIPS
        for (int(n) >> uint(p.mips - 1)) < 4 && p.mips > 1 { p.mips -= 1 }
        p.capture, ok = vk3d_image_create(
            r, n, n, 1, .R16G16B16A16_SFLOAT, {.COLOR_ATTACHMENT, .SAMPLED, .TRANSFER_SRC, .TRANSFER_DST}, kind = .Cube, mips = vk3d_mip_count(n, n),
        )
        if ok { w.refprobes.cube[slot], ok = vk3d_image_create(r, n, n, 1, .R16G16B16A16_SFLOAT, {.SAMPLED, .COLOR_ATTACHMENT}, kind = .Cube, mips = u32(p.mips)) }
        for f in 0 ..< 6 {
            if ok { p.capture_faces[f], ok = face_view(r, &p.capture, 0, u32(f)) }
            for m in 0 ..< p.mips {
                if ok { p.slot_views[m * 6 + f], ok = face_view(r, &w.refprobes.cube[slot], u32(m), u32(f)) }
            }
        }
    }
    if !ok {
        report_eprintln("vk3d_refprobe: live capture targets failed; live probes are off")
        live.failed = true
    }
    return ok
}

// Record this frame's capture, if a face is due: call inside the frame,
// outside a rendering pass, after the shadow maps are drawn and bound.
// env_u is the frame's Env block as the lit pass will see it.
vk3d_refprobe_live_capture :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, env_u: ^GL3D_Env_Uniforms) {
    r, live := w.r, &w.live
    if live.size <= 0 { return }
    slot, face, due := r3d_refprobe_schedule_next(&live.sched)
    if !due { return }
    p := &live.probes[slot]
    if !p.on || !live_targets(w, slot) { return }
    n := live.size

    // the face camera's blocks: no screen-space terms, no clustered lights (as GL)
    cam := gl3d_refprobe_face_camera(p.center, face, live.far_z > 0 ? live.far_z : 200)
    face_vp := r3d_camera_view_proj(&cam, 1, false)
    frame_u := r3d_make_frame_uniforms(&cam, 1, false, w.ambient, nil, &w.sun, &w.atmosphere)
    eu := env_u^
    eu.ssr.x, eu.gi.x, eu.cluster.x, eu.hiz_p.w = 0, 0, 0, 0
    eu.gi.w = 0 // no traced reflections in a probe
    eu.cluster_screen = {f32(n), f32(n), 0, 0}
    frame_bind, ok_f := vk3d_block_push(r, "Frame", &frame_u, size_of(frame_u))
    env_bind, ok_e := vk3d_block_push(r, "Env", &eu, size_of(eu))
    if !ok_f || !ok_e {
        live.sched.face = face // the ring grows for the next frame: take this face again
        live.sched.slot = slot
        return
    }
    blocks := [2]VK3D_Block_Bind{frame_bind, env_bind}

    // the scene from the centre -> the face target (alpha 0 where nothing is drawn: coverage)
    vk3d_transition(cmd, live.color.image, &live.color.layout, .COLOR_ATTACHMENT_OPTIMAL, discard = true)
    vk3d_transition(cmd, live.depth.image, &live.depth.layout, .DEPTH_ATTACHMENT_OPTIMAL, {.DEPTH}, discard = true)
    {
        color := [1]VK3D_Attachment{{view = live.color.view, load = .CLEAR, store = .STORE, clear = {color = {float32 = {0, 0, 0, 0}}}}}
        depth := VK3D_Attachment{view = live.depth.view, load = .CLEAR, store = .DONT_CARE, clear = {depthStencil = {depth = 1}}}
        vk3d_begin_rendering(cmd, n, n, color[:], &depth)
        vk3d_set_viewport(cmd, n, n)
        lit := VK3D_Pipeline_State{color_count = 1, depth_format = live.depth.format, depth_test = true, depth_write = true, depth_compare = .LESS}
        lit.color_formats[0] = live.color.format
        for d in w.draws {
            if !world_draw_in(d, .Main) { continue }
            d.model.lod = d.lod
            vk3d_pbr_draw_model(r, cmd, &w.pbr, d.model, d.pose, d.matrix_, lit, blocks[:], true, d.instances)
        }
        frustum := r3d_frustum_from_matrix(face_vp, true)
        for t in w.terrains {
            r3d_terrain_update(t.terrain, p.center, &frustum)
            if t.terrain.drawn == 0 { continue }
            vk3d_world_terrain_bind(t)
            vk3d_terrain_draw(r, cmd, t.gpu, t.terrain, lit, blocks[:])
        }
        vk.CmdEndRendering(cmd)
    }
    vk3d_transition(cmd, live.color.image, &live.color.layout, .SHADER_READ_ONLY_OPTIMAL)
    if ring := &r.frames[r.frame_index].ring; ring.wanted > ring.capacity {
        // the frame's ring ran out, so a draw of this face may be missing (the
        // main view shows that for one frame; a cube would keep it for a whole
        // cycle): take the face again next frame, when the ring has grown
        live.sched.face, live.sched.slot = face, slot
        return
    }

    // resample it into the capture cube's face
    target := vk3d_sampler(r, vk3d_sampler_desc_target())
    post := VK3D_Pipeline_State{color_count = 1, vertex = .Post}
    post.color_formats[0] = p.capture.format
    vk3d_transition(cmd, p.capture.image, &p.capture.layout, .COLOR_ATTACHMENT_OPTIMAL, discard = p.capture.layout == .UNDEFINED)
    {
        rp := live.resolve
        vk3d_program_texture(rp, "u_src", live.color.view, target)
        vk3d_program_set(rp, "u_face", i32(face))
        vk3d_program_set(rp, "u_center", p.center)
        vk3d_program_set(rp, "u_vp", face_vp)
        color := [1]VK3D_Attachment{{view = p.capture_faces[face], load = .DONT_CARE, store = .STORE}}
        vk3d_begin_rendering(cmd, n, n, color[:])
        vk3d_set_viewport(cmd, n, n)
        vk3d_program_draw(r, cmd, rp, post, nil, 6)
        vk.CmdEndRendering(cmd)
    }
    vk3d_transition(cmd, p.capture.image, &p.capture.layout, .SHADER_READ_ONLY_OPTIMAL)
    live.faces += 1
    if face != 5 { return }

    // the cube is complete: its mip chain (GL's GenerateMipmap), then the GGX prefilter into the slot
    mw := n
    for level in 1 ..< p.capture.mips {
        above, below := vk.ImageLayout.SHADER_READ_ONLY_OPTIMAL, vk.ImageLayout.SHADER_READ_ONLY_OPTIMAL
        vk3d_transition(cmd, p.capture.image, &above, .TRANSFER_SRC_OPTIMAL, base_level = level - 1, levels = 1)
        vk3d_transition(cmd, p.capture.image, &below, .TRANSFER_DST_OPTIMAL, discard = true, base_level = level, levels = 1)
        nw := max(mw / 2, 1)
        blit := vk.ImageBlit{
            srcSubresource = {aspectMask = {.COLOR}, mipLevel = level - 1, layerCount = 6},
            srcOffsets     = {{0, 0, 0}, {mw, mw, 1}},
            dstSubresource = {aspectMask = {.COLOR}, mipLevel = level, layerCount = 6},
            dstOffsets     = {{0, 0, 0}, {nw, nw, 1}},
        }
        vk.CmdBlitImage(cmd, p.capture.image, .TRANSFER_SRC_OPTIMAL, p.capture.image, .TRANSFER_DST_OPTIMAL, 1, &blit, .LINEAR)
        vk3d_transition(cmd, p.capture.image, &above, .SHADER_READ_ONLY_OPTIMAL, base_level = level - 1, levels = 1)
        vk3d_transition(cmd, p.capture.image, &below, .SHADER_READ_ONLY_OPTIMAL, base_level = level, levels = 1)
        mw = nw
    }
    P := &w.refprobes
    cube := &P.cube[slot]
    if !vk3d_refprobe_prefilter(r, cmd, P.prog, p.capture.view, cube, p.slot_views[:p.mips * 6], int(n), p.mips) { return }
    // the block of the frames after this one binds the probe (GL: this frame's later draws)
    P.inv[slot] = linalg.MATRIX4F32_IDENTITY
    P.box_min[slot] = {p.box_min.x, p.box_min.y, p.box_min.z, 1}
    P.box_max[slot] = {p.box_max.x, p.box_max.y, p.box_max.z, p.fade}
    P.center[slot] = {p.center.x, p.center.y, p.center.z, p.intensity}
    P.max_mip = f32(p.mips - 1)
    p.ready = true
    live.cubes += 1
}
