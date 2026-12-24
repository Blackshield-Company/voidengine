package voidengine

// Vulkan port, M4: what the lit programs read of last frame's TAA resolve.
// Screen-space reflections (env_ssr, marching the depth pyramid) and one
// bounce of screen-space diffuse GI, gl3d_ssgi.odin's trace and blur at a
// quarter of the size. Both need TAA and a valid history.

import "core:math/linalg"
import vk "vendor:vulkan"

VK3D_Ssgi :: struct {
    trace, blur: ^VK3D_Program,
    image:       [2]VK3D_Image, // trace; blurred (sampled by env_light)
    failed:      bool,
}

// The caller has waited for the GPU.
@(private)
vk3d_ssgi_targets_free :: proc(r: ^VK3D_Renderer, G: ^VK3D_Ssgi) {
    for &i in G.image { vk3d_image_destroy(r, &i) }
}

@(private)
vk3d_ssgi_free :: proc(r: ^VK3D_Renderer, G: ^VK3D_Ssgi) {
    vk3d_program_destroy(r, G.trace)
    vk3d_program_destroy(r, G.blur)
    vk3d_ssgi_targets_free(r, G)
    G^ = {}
}

// Trace and blur this frame's bounce; false when off or not possible.
@(private="file")
ssgi_update :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer) -> bool {
    r, G, H := w.r, &w.ssgi, &w.temporal
    if G.failed { return false }
    if G.trace == nil {
        G.trace = vk3d_program_create(r, {name = "ssgi_trace", vert = GL3D_POST_VERT, frag = GL3D_SSGI_TRACE_FRAG})
        G.blur = vk3d_program_create(r, {name = "ssgi_blur", vert = GL3D_POST_VERT, frag = GL3D_SSGI_BLUR_FRAG})
        if G.trace == nil || G.blur == nil {
            report_eprintln("vk3d: the screen-space GI programs failed; no GI")
            G.failed = true
            return false
        }
    }
    if G.image[0].image == 0 {
        for &i in G.image {
            ok: bool
            i, ok = vk3d_image_create(r, u32(max(w.w / 4, 1)), u32(max(w.h / 4, 1)), 1, .R16G16B16A16_SFLOAT, {.COLOR_ATTACHMENT, .SAMPLED})
            if !ok { G.failed = true; return false }
        }
    }
    inv := linalg.inverse(H.prev_vp)
    // previous camera forward from the inverse view-proj (centre of the far plane)
    fc := inv * linalg.Vector4f32{0, 0, 1, 1}
    nc := inv * linalg.Vector4f32{0, 0, -1, 1}
    linear := vk3d_sampler(r, vk3d_sampler_desc_target())
    p := G.trace
    vk3d_program_set(p, "u_prev_vp", H.prev_vp)
    vk3d_program_set(p, "u_prev_inv_vp", inv)
    vk3d_program_set(p, "u_prev_cam", H.prev_pos)
    vk3d_program_set(p, "u_prev_fwd", linalg.normalize(fc.xyz / fc.w - nc.xyz / nc.w))
    vk3d_program_set(p, "u_rot", fract_f32(f32(H.index) * 0.381966))
    vk3d_program_texture(p, "u_prev", H.history[1 - H.cur].view, linear)
    if !vk3d_post_draw(r, cmd, p, &G.image[0]) { return false }
    vk3d_program_texture(G.blur, "u_src", G.image[0].view, linear)
    return vk3d_post_draw(r, cmd, G.blur, &G.image[1])
}

// Fill the Env block's reflection and GI settings and bind their images, as
// gl3d_env_update does. Call outside a rendering pass, before the block goes up.
@(private)
vk3d_ssr_gi_update :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, u: ^GL3D_Env_Uniforms, lit: []^VK3D_Program) {
    r, s, H, Z := w.r, &w.env, &w.temporal, &w.hiz
    history := w.taa && H.valid && H.history[0].image != 0
    ssr_on := s.ssr > 0 && history
    u.prev_vp = H.prev_vp
    u.ssr = {ssr_on ? s.ssr : 0, 40, fract_f32(f32(H.index) * 0.618034), 0.3} // foliage (rough >= 0.3) never traces
    Z.ssr = s.ssr > 0 && w.taa // the pyramid is built at the end of every frame that wants it
    hiz_on := ssr_on && Z.valid && Z.image.image != 0
    u.hiz_p = {}
    if hiz_on {
        u.hiz_vp = Z.vp
        u.hiz_p = {f32(Z.size.x), f32(Z.size.y), f32(Z.levels), 1}
    }
    traced := w.ddgi.on && !w.ddgi.failed && w.rt.ready // its bounce light replaces this one
    gi_on := s.gi > 0 && history && !traced && ssgi_update(w, cmd)
    u.gi = {gi_on ? s.gi : 0, 0, 0, 0}
    linear, nearest := vk3d_sampler(r, vk3d_sampler_desc_target()), vk3d_sampler(r, vk3d_sampler_desc_nearest())
    for lp in lit {
        vk3d_program_texture(lp, "u_ssr_color", ssr_on ? H.history[1 - H.cur].view : 0, ssr_on ? linear : 0)
        vk3d_program_texture(lp, "u_hiz", hiz_on ? Z.image.view : 0, hiz_on ? nearest : 0)
        vk3d_program_texture(lp, "u_gi", gi_on ? w.ssgi.image[1].view : 0, gi_on ? linear : 0)
    }
}
