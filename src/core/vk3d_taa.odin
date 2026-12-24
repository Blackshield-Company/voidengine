package voidengine

// Vulkan port, M3: temporal antialiasing and the motion vectors it reads, the
// counterpart of the TAA resolve in gl3d_end_frame and of gl3d_motion.odin,
// with the same shaders, jitter and history rules.
//
//   w.taa = true                                              // vk3d_world_look_apply sets it from the quality
//   vk3d_world_motion(w, &horse_vm, &horse_pose, m, &track)   // each frame, per moving model
//   vk3d_world_motion_foliage(w, &tree_vm, nil, instances)    // each frame, per swaying batch
//   vk3d_world_taa_reset(w)                                   // on camera cuts
//
// The queues are drawn over the finished scene, against its depth. A model's
// track is brought up to date every frame, also while TAA is off.

import "core:math"
import "core:math/linalg"
import vk "vendor:vulkan"

VK3D_Motion_Draw :: struct {
    model:     ^VK3D_Model,
    pose:      ^R3D_Model_Pose,
    matrix_:   linalg.Matrix4f32,
    track:     ^R3D_Motion_Track,   // nil: foliage
    instances: []linalg.Matrix4f32, // foliage; nil: one copy at matrix_
    lod:       u8,
}

VK3D_Taa :: struct {
    prog:        ^VK3D_Program,
    history:     [2]VK3D_Image, // rgb resolved scene, a view depth
    cur:         int,           // the one the coming frame writes
    index:       int,           // frames resolved: the jitter's phase
    valid:       bool,
    blend:       f32,           // weight of the current frame; 0: 0.1
    prev_vp:     linalg.Matrix4f32, // last frame, unjittered
    prev_pos:    [3]f32,
    failed:      bool,
    // motion vectors
    motion_prog, wind_prog:     ^VK3D_Program,
    motion_failed, wind_failed: bool,
    motion:      VK3D_Image,    // xy motion in uv, a: present
    queue:       [dynamic]VK3D_Motion_Draw,
    wind_last, wind_prev: R3D_Wind_State,
}

// Drop the history on a camera cut (teleports are also detected); auto
// exposure adapts at once too, as gl3d_taa_reset.
vk3d_world_taa_reset :: proc(w: ^VK3D_World) {
    w.temporal.valid = false
    w.post.ae_snap = true
    w.clouds.valid = false
}

// Queue a moving model's motion for this frame. The track keeps last frame's
// transform and pose: one per drawn object, and it must outlive the frame.
vk3d_world_motion :: proc(w: ^VK3D_World, vm: ^VK3D_Model, pose: ^R3D_Model_Pose, model: linalg.Matrix4f32, track: ^R3D_Motion_Track) {
    append(&w.temporal.queue, VK3D_Motion_Draw{model = vm, pose = pose, matrix_ = model, track = track, lod = vm.lod})
}

// Queue the wind sway of a model's wind primitives (materials with wind > 0):
// instances, or one copy at the origin's matrix when there are none.
vk3d_world_motion_foliage :: proc(w: ^VK3D_World, vm: ^VK3D_Model, pose: ^R3D_Model_Pose, instances: []linalg.Matrix4f32, model := linalg.MATRIX4F32_IDENTITY) {
    if instances != nil && len(instances) == 0 { return }
    append(&w.temporal.queue, VK3D_Motion_Draw{model = vm, pose = pose, matrix_ = model, instances = instances, lod = vm.lod})
}

@(private)
vk3d_taa_targets_free :: proc(r: ^VK3D_Renderer, T: ^VK3D_Taa) {
    for &h in T.history { vk3d_image_destroy(r, &h) }
    vk3d_image_destroy(r, &T.motion)
    T.valid = false
}

@(private)
vk3d_taa_free :: proc(r: ^VK3D_Renderer, T: ^VK3D_Taa) {
    vk3d_taa_targets_free(r, T)
    vk3d_program_destroy(r, T.prog)
    vk3d_program_destroy(r, T.motion_prog)
    vk3d_program_destroy(r, T.wind_prog)
    delete(T.queue)
    T^ = {}
}

// The projection's offset for this frame (0 when TAA is off).
@(private)
vk3d_taa_jitter :: proc(w: ^VK3D_World) -> [2]f32 {
    if !w.taa || w.temporal.failed { return {0, 0} }
    if vk3d_taau_on(w) { // more phases to cover each output pixel (about 8 x the area ratio)
        ratio := f32(w.out_w * w.out_h) / f32(max(w.w * w.h, 1))
        return r3d_taa_jitter_phases(w.temporal.index, w.w, w.h, min(max(int(math.ceil(8 * ratio)), 8), 32))
    }
    return r3d_taa_jitter(w.temporal.index, w.w, w.h)
}

@(private="file")
taa_view_proj :: proc(w: ^VK3D_World, cam: ^R3D_Camera, jittered: bool) -> linalg.Matrix4f32 {
    c := cam^
    if !jittered { c.jitter = {0, 0} }
    return r3d_camera_view_proj(&c, f32(w.w) / f32(max(w.h, 1)), false)
}

// End of a drawn frame: the tracks take this frame's transforms.
@(private)
vk3d_motion_finish :: proc(w: ^VK3D_World) {
    for d in w.temporal.queue { if d.track != nil { r3d_motion_track_remember(d.track, d.pose, d.matrix_) } }
    clear(&w.temporal.queue)
}

// The queued motion into temporal.motion, tested against the scene depth
// (which must be a depth attachment). False: nothing drawn.
@(private)
vk3d_motion_draw :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, cam: ^R3D_Camera) -> bool {
    r, T := w.r, &w.temporal
    T.wind_prev = r3d_wind_state_advance(&T.wind_last, w.pbr.wind_time, w.pbr.push)
    if !w.taa || T.failed || !T.valid || T.motion_failed || len(T.queue) == 0 { return false }
    if T.motion_prog == nil {
        T.motion_prog = vk3d_program_create(r, {name = "motion", vert = GL3D_MOTION_VERT, frag = GL3D_MOTION_FRAG})
        if T.motion_prog == nil { report_eprintln("vk3d: motion vectors failed to start"); T.motion_failed = true; return false }
    }
    if T.motion.image == 0 {
        ok: bool
        T.motion, ok = vk3d_image_create(r, u32(w.w), u32(w.h), 1, .R16G16B16A16_SFLOAT, {.COLOR_ATTACHMENT, .SAMPLED})
        if !ok { T.motion_failed = true; return false }
    }
    vk3d_transition(cmd, T.motion.image, &T.motion.layout, .COLOR_ATTACHMENT_OPTIMAL, discard = true)
    color := [1]VK3D_Attachment{{view = T.motion.view, load = .CLEAR, store = .STORE}}
    depth := VK3D_Attachment{view = w.depth.view, load = .LOAD, store = .STORE}
    vk3d_begin_rendering(cmd, w.w, w.h, color[:], &depth)
    vk3d_set_viewport(cmd, w.w, w.h)
    // the same surfaces as the scene pass, pulled a hair forward (GL: PolygonOffset(-1, -4))
    state := VK3D_Pipeline_State{
        color_count = 1, depth_format = w.depth.format, depth_test = true, depth_compare = .LESS_OR_EQUAL, depth_bias = true, depth_bias_pull = true,
    }
    state.color_formats[0] = T.motion.format
    vp_jit, vp := taa_view_proj(w, cam, true), taa_view_proj(w, cam, false)
    for pass in 0 ..< 2 { // the objects, then the foliage
        for d in T.queue {
            if (d.track == nil) != (pass == 1) { continue }
            lod := d.model.lod
            d.model.lod = d.lod
            if pass == 0 { motion_object(w, cmd, d, state, vp_jit, vp) } else { motion_foliage(w, cmd, d, state, vp_jit, vp) }
            d.model.lod = lod
        }
    }
    vk.CmdEndRendering(cmd)
    vk3d_transition(cmd, T.motion.image, &T.motion.layout, .SHADER_READ_ONLY_OPTIMAL)
    return true
}

@(private="file")
MOTION_JOINT_BYTES :: GL3D_PBR_MAX_JOINTS * size_of(linalg.Matrix4f32)

@(private="file")
motion_joints :: proc(r: ^VK3D_Renderer, name: string, mats: []linalg.Matrix4f32) -> (VK3D_Block_Bind, bool) {
    block := make([]linalg.Matrix4f32, GL3D_PBR_MAX_JOINTS, context.temp_allocator)
    copy(block, mats)
    return vk3d_block_push(r, name, raw_data(block), MOTION_JOINT_BYTES)
}

@(private="file")
motion_object :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, d: VK3D_Motion_Draw, state: VK3D_Pipeline_State, vp_jit, vp: linalg.Matrix4f32) {
    r, p, vm := w.r, w.temporal.motion_prog, d.model
    if vm.src == nil { return }
    vk3d_program_set(p, "u_vp_jit", vp_jit)
    vk3d_program_set(p, "u_vp", vp)
    vk3d_program_set(p, "u_prev_vp", w.temporal.prev_vp)
    prev_model := r3d_motion_track_prev_model(d.track, d.matrix_)
    snap := prev_model == d.matrix_ && d.track.valid // as gl3d_motion_draw: a teleport gives no motion this frame
    for pi in 0 ..< len(vm.prims) {
        g, sp := &vm.prims[pi], &vm.src.prims[pi]
        if vm.hidden[pi] || g.index_count == 0 || g.vbo == 0 || sp.lod != vm.lod { continue }
        blocks: [2]VK3D_Block_Bind
        ok_c, ok_p: bool
        m, pm := d.matrix_, prev_model
        if sp.skin >= 0 && d.pose != nil && sp.skin < len(d.pose.joints) {
            cur := d.pose.joints[sp.skin][:]
            n := min(len(cur), GL3D_PBR_MAX_JOINTS)
            prev := cur[:n]
            if d.track.valid && !snap && sp.skin < len(d.track.joints) && len(d.track.joints[sp.skin]) >= n { prev = d.track.joints[sp.skin][:n] }
            blocks[0], ok_c = motion_joints(r, "Joints", cur[:n])
            blocks[1], ok_p = motion_joints(r, "PrevJoints", prev)
            vk3d_program_set(p, "u_skinned", i32(1))
        } else {
            if d.pose != nil && sp.node >= 0 && sp.node < len(d.pose.global) {
                m = m * d.pose.global[sp.node]
                pm = pm * d.pose.global[sp.node]
            }
            blocks[0], ok_c = motion_joints(r, "Joints", nil)
            blocks[1], ok_p = motion_joints(r, "PrevJoints", nil)
            vk3d_program_set(p, "u_skinned", i32(0))
        }
        if !ok_c || !ok_p { continue } // the ring grows for the next frame
        vk3d_program_set(p, "u_model", m)
        vk3d_program_set(p, "u_prev_model", pm)
        s := state
        s.vertex = g.colors != 0 ? .Skin_Color : .Skin
        mesh := VK3D_Draw_Mesh{vbo = g.vbo, ibo = g.ibo, colors = g.colors, index_count = g.index_count}
        vk3d_program_draw(r, cmd, p, s, blocks[:], 0, mesh = &mesh)
    }
}

@(private="file")
motion_foliage :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, d: VK3D_Motion_Draw, state: VK3D_Pipeline_State, vp_jit, vp: linalg.Matrix4f32) {
    r, T, vm := w.r, &w.temporal, d.model
    if vm.src == nil || T.wind_failed { return }
    if T.wind_prog == nil {
        T.wind_prog = vk3d_program_create(r, {name = "motion_wind", vert = GL3D_MOTION_WIND_VERT, frag = GL3D_MOTION_WIND_FRAG})
        if T.wind_prog == nil { report_eprintln("vk3d: foliage motion failed to start"); T.wind_failed = true; return }
    }
    p := T.wind_prog
    offset: u32
    instanced := d.instances != nil
    if instanced {
        ok: bool
        offset, ok = vk3d_ring_push(&r.frames[r.frame_index].ring, raw_data(d.instances), len(d.instances) * size_of(linalg.Matrix4f32))
        if !ok { return }
    }
    vk3d_program_set(p, "u_vp_jit", vp_jit)
    vk3d_program_set(p, "u_vp", vp)
    vk3d_program_set(p, "u_prev_vp", T.prev_vp)
    vk3d_program_set(p, "u_wind_prev_t", T.wind_prev.time)
    push, push_prev := w.pbr.push, T.wind_prev.push
    vk3d_program_set_raw(p, "u_push", "vec4", &push[0], size_of([4]f32), 2)
    vk3d_program_set_raw(p, "u_push_prev", "vec4", &push_prev[0], size_of([4]f32), 2)
    vk3d_program_set(p, "u_wind_dir", w.pbr.wind_dir)
    vk3d_program_set(p, "u_instanced", i32(instanced ? 1 : 0))
    vk3d_program_set(p, "u_inst_ext", i32(0))
    vk3d_program_set(p, "u_morph_n", i32(0))
    sampler := vk3d_sampler(r, vk3d_sampler_desc_linear(.REPEAT))
    def := r3d_default_material()
    for pi in 0 ..< len(vm.prims) {
        g, sp := &vm.prims[pi], &vm.src.prims[pi]
        if vm.hidden[pi] || g.index_count == 0 || g.vbo == 0 || sp.lod != vm.lod { continue }
        mt := &def
        if sp.material >= 0 && sp.material < len(vm.src.materials) { mt = &vm.src.materials[sp.material] }
        if mt.wind <= 0 || mt.alpha_mode == .Blend { continue }
        joints: [1]VK3D_Block_Bind
        ok: bool
        m := instanced ? linalg.MATRIX4F32_IDENTITY : d.matrix_
        if !instanced && sp.skin >= 0 && d.pose != nil && sp.skin < len(d.pose.joints) {
            mats := d.pose.joints[sp.skin][:]
            joints[0], ok = motion_joints(r, "Joints", mats[:min(len(mats), GL3D_PBR_MAX_JOINTS)])
            vk3d_program_set(p, "u_skinned", i32(1))
        } else {
            if d.pose != nil && sp.node >= 0 && sp.node < len(d.pose.global) { m = m * d.pose.global[sp.node] }
            joints[0], ok = motion_joints(r, "Joints", nil)
            vk3d_program_set(p, "u_skinned", i32(0))
        }
        if !ok { continue }
        vk3d_program_set(p, "u_model", m)
        vk3d_program_set(p, "u_uv_scale", [2]f32{mt.uv_scale.x, mt.uv_scale.y})
        vk3d_program_set(p, "u_base_color", [4]f32{mt.base_color.x, mt.base_color.y, mt.base_color.z, mt.base_color.w})
        vk3d_program_set(p, "u_alpha_cutoff", f32(mt.alpha_mode == .Mask ? mt.alpha_cutoff : -1))
        vk3d_program_set(p, "u_wind", [4]f32{mt.wind, mt.wind_height, w.pbr.wind_time, 0})
        vk3d_program_set(p, "u_vertex_color", i32(mt.vertex_color && g.colors != 0 ? 1 : 0))
        base := w.pbr.white.view
        if mt.base_color_tex >= 0 && mt.base_color_tex < len(vm.tex_srgb) && vm.tex_srgb[mt.base_color_tex].view != 0 { base = vm.tex_srgb[mt.base_color_tex].view }
        vk3d_program_texture(p, "u_base_tex", base, sampler)
        s := state
        s.vertex = g.colors != 0 ? .Skin_Color : .Skin
        s.instanced = instanced
        mesh := VK3D_Draw_Mesh{vbo = g.vbo, ibo = g.ibo, colors = g.colors, index_count = g.index_count}
        if instanced {
            mesh.instances = r.frames[r.frame_index].ring.buf
            mesh.instance_offset, mesh.instance_count = vk.DeviceSize(offset), u32(len(d.instances))
        }
        vk3d_program_draw(r, cmd, p, s, joints[:], 0, mesh = &mesh)
    }
}

// Resolve the scene against the history; the image later passes read, or 0
// when TAA is off. The scene depth must be readable.
@(private)
vk3d_taa_resolve :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, cam: ^R3D_Camera, has_motion: bool) -> vk.ImageView {
    r, T := w.r, &w.temporal
    if !w.taa || T.failed { T.valid = false; return 0 }
    if T.prog == nil {
        T.prog = vk3d_program_create(r, {name = "taa", vert = GL3D_POST_VERT, frag = GL3D_TAA_FRAG})
        if T.prog == nil { report_eprintln("vk3d: the TAA program failed; TAA off"); T.failed = true; return 0 }
    }
    taau := vk3d_taau_on(w) // the resolve reconstructs the output size
    if T.history[0].image == 0 {
        hw, hh := taau ? w.out_w : w.w, taau ? w.out_h : w.h
        for &h in T.history {
            ok: bool
            h, ok = vk3d_image_create(r, u32(hw), u32(hh), 1, .R16G16B16A16_SFLOAT, {.COLOR_ATTACHMENT, .SAMPLED})
            if !ok { T.failed = true; return 0 }
        }
        T.valid = false
    }
    if linalg.length(cam.position - T.prev_pos) > 6 { T.valid = false; w.post.ae_snap = true } // a cut, a teleport
    p := T.prog
    cur, prev := &T.history[T.cur], &T.history[1 - T.cur]
    target, nearest := vk3d_sampler(r, vk3d_sampler_desc_target()), vk3d_sampler(r, vk3d_sampler_desc_nearest())
    vk3d_program_set(p, "u_upscale", f32(taau ? 1 : 0))
    vk3d_program_set(p, "u_jitter_uv", taau ? cam.jitter * 0.5 : [2]f32{0, 0})
    vk3d_program_set(p, "u_reproj", T.prev_vp * linalg.inverse(taa_view_proj(w, cam, true)))
    vk3d_program_set(p, "u_valid", f32(T.valid ? 1 : 0))
    vk3d_program_set(p, "u_blend", T.blend > 0 ? T.blend : 0.1)
    vk3d_program_set(p, "u_near_far", [2]f32{cam.near_z, cam.far_z})
    vk3d_program_set(p, "u_has_motion", f32(has_motion ? 1 : 0))
    vk3d_program_texture(p, "u_scene", w.hdr.view, target)
    vk3d_program_texture(p, "u_history", T.valid ? prev.view : 0, target)
    vk3d_program_texture(p, "u_depth", w.depth.view, nearest, .DEPTH_STENCIL_READ_ONLY_OPTIMAL)
    vk3d_program_texture(p, "u_motion", has_motion ? T.motion.view : 0, nearest)
    if !vk3d_post_draw(r, cmd, p, cur) { // the frame's ring is full and grows for the next one
        T.valid = false
        T.index += 1 // the jitter's phase follows the frames, resolved or not
        return 0
    }
    T.cur = 1 - T.cur
    T.prev_vp = taa_view_proj(w, cam, false)
    T.prev_pos = cam.position
    T.valid = true
    T.index += 1
    return cur.view
}
