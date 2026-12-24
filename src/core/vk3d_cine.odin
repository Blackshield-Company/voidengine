package voidengine

// Vulkan port, M3: the cinematic pass, the counterpart of gl3d_cine.odin
// with its shaders: depth of field (circle of confusion at half size, bokeh,
// blend) and motion blur on the resolved scene, before exposure and bloom.
// Lens flare and chromatic aberration are in the composite.
//
//   vk3d_world_set_cinematic(w, {enabled = true, focus_distance = 8, shutter = 0.5})

import "core:math/linalg"
import vk "vendor:vulkan"

VK3D_Cine :: struct {
    settings:  R3D_Cinematic,
    coc, bokeh, blend, blur: ^VK3D_Program,
    half:      [2]VK3D_Image, // colour + CoC, bokeh
    full:      [2]VK3D_Image, // after depth of field, after motion blur
    prev_vp:   linalg.Matrix4f32,
    have_prev: bool,
    failed:    bool,
    frame:     u32,
}

// Turn the cinematic post on or off and set its lens; call per frame to move
// the focus.
vk3d_world_set_cinematic :: proc(w: ^VK3D_World, c: R3D_Cinematic) {
    w.cine.settings = c
    if !c.enabled { w.cine.have_prev = false }
}

// The composite's u_lens, as gl3d_end_frame sets it.
@(private)
vk3d_cine_lens :: proc(w: ^VK3D_World) -> [4]f32 {
    s := w.cine.settings
    if !s.enabled { return {0, 0, 0, 0} }
    return {s.chromatic, s.flare, s.focus_distance > 0 ? 1 : 0, 0}
}

@(private)
vk3d_cine_targets_free :: proc(r: ^VK3D_Renderer, C: ^VK3D_Cine) {
    for &i in C.half { vk3d_image_destroy(r, &i) }
    for &i in C.full { vk3d_image_destroy(r, &i) }
}

@(private)
vk3d_cine_free :: proc(r: ^VK3D_Renderer, C: ^VK3D_Cine) {
    vk3d_cine_targets_free(r, C)
    for p in ([]^VK3D_Program{C.coc, C.bokeh, C.blend, C.blur}) { vk3d_program_destroy(r, p) }
    C^ = {}
}

@(private="file")
cine_ready :: proc(w: ^VK3D_World) -> bool {
    r, C := w.r, &w.cine
    if C.failed { return false }
    if C.coc == nil {
        C.coc = vk3d_program_create(r, {name = "cine_coc", vert = GL3D_POST_VERT, frag = GL3D_CINE_COC_FRAG})
        C.bokeh = vk3d_program_create(r, {name = "cine_bokeh", vert = GL3D_POST_VERT, frag = GL3D_CINE_BOKEH_FRAG})
        C.blend = vk3d_program_create(r, {name = "cine_blend", vert = GL3D_POST_VERT, frag = GL3D_CINE_BLEND_FRAG})
        C.blur = vk3d_program_create(r, {name = "cine_mb", vert = GL3D_POST_VERT, frag = GL3D_CINE_MB_FRAG})
        if C.coc == nil || C.bokeh == nil || C.blend == nil || C.blur == nil {
            report_eprintln("vk3d_cine: programs failed")
            C.failed = true
            return false
        }
    }
    if C.full[0].image == 0 {
        for i in 0 ..< 2 {
            ok_h, ok_f: bool
            C.half[i], ok_h = vk3d_image_create(r, u32(max(w.w / 2, 1)), u32(max(w.h / 2, 1)), 1, .R16G16B16A16_SFLOAT, {.COLOR_ATTACHMENT, .SAMPLED})
            C.full[i], ok_f = vk3d_image_create(r, u32(w.w), u32(w.h), 1, .R16G16B16A16_SFLOAT, {.COLOR_ATTACHMENT, .SAMPLED})
            if !ok_h || !ok_f { C.failed = true; return false }
        }
    }
    return true
}

// Depth of field and motion blur on `src`; the image later passes read (src
// itself when off). The scene depth must be readable.
@(private)
vk3d_cine_pass :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, src: vk.ImageView, has_motion: bool) -> vk.ImageView {
    r, C := w.r, &w.cine
    s := C.settings
    cam := w.camera
    cam.jitter = {0, 0}
    vp := r3d_camera_view_proj(&cam, f32(w.w) / f32(max(w.h, 1)), false)
    defer { C.prev_vp = vp; C.have_prev = true }
    dof := s.enabled && s.focus_distance > 0 && cam.ortho_height <= 0
    mb := s.enabled && s.shutter > 0 && C.have_prev
    if !dof && !mb { return src }
    if !cine_ready(w) { return src }
    C.frame += 1
    target, nearest := vk3d_sampler(r, vk3d_sampler_desc_target()), vk3d_sampler(r, vk3d_sampler_desc_nearest())
    out := src
    if dof {
        focal := s.focal_mm > 0 ? s.focal_mm : r3d_focal_from_fov(cam.fov_y)
        fstop := s.f_stop > 0 ? s.f_stop : 2
        maxc := s.max_coc_px > 0 ? s.max_coc_px : 24
        // CoC radius in output pixels = k * (z - s) / z with k from the thin lens
        k := (focal / fstop) * focal / max(s.focus_distance * 1000 - focal, 1e-3) / 24 * f32(w.h) * 0.5
        lens := [4]f32{cam.near_z, cam.far_z, k, s.focus_distance}
        for p in ([]^VK3D_Program{C.coc, C.blend}) {
            vk3d_program_set(p, "u_lens", lens)
            vk3d_program_set(p, "u_max_coc", maxc)
            vk3d_program_texture(p, "u_src", src, target)
            vk3d_program_texture(p, "u_depth", w.depth.view, nearest, .DEPTH_STENCIL_READ_ONLY_OPTIMAL)
        }
        vk3d_program_set(C.bokeh, "u_max_coc", maxc * 0.5)
        vk3d_program_texture(C.bokeh, "u_half", C.half[0].view, target)
        vk3d_program_texture(C.blend, "u_bokeh", C.half[1].view, target)
        if vk3d_post_draw(r, cmd, C.coc, &C.half[0]) && vk3d_post_draw(r, cmd, C.bokeh, &C.half[1]) && vk3d_post_draw(r, cmd, C.blend, &C.full[0]) {
            out = C.full[0].view
        }
    }
    if mb {
        p := C.blur
        vk3d_program_set(p, "u_reproj", C.prev_vp * linalg.inverse(vp))
        vk3d_program_set(p, "u_shutter", s.shutter)
        vk3d_program_set(p, "u_frame", f32(C.frame & 255))
        vk3d_program_set(p, "u_has_motion", f32(has_motion ? 1 : 0))
        vk3d_program_texture(p, "u_src", out, target)
        vk3d_program_texture(p, "u_depth", w.depth.view, nearest, .DEPTH_STENCIL_READ_ONLY_OPTIMAL)
        vk3d_program_texture(p, "u_motion", has_motion ? w.temporal.motion.view : 0, nearest)
        if vk3d_post_draw(r, cmd, p, &C.full[1]) { out = C.full[1].view }
    }
    return out
}
