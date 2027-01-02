package voidengine

// Vulkan port, M4: volumetric clouds, gl3d_clouds.odin's march and apply
// passes with the same noise, weather map and temporal accumulation. On when
// the look has cloud_coverage; the weather map also shades the lit programs
// (env_cloud_shadow). Runs after the lit scene, before the fog and the TAA
// resolve.

import "core:math/linalg"
import vk "vendor:vulkan"

VK3D_Clouds :: struct {
    prog, apply:    ^VK3D_Program,
    noise, weather: VK3D_Image,
    hist:           [2]VK3D_Image, // rgb in-scatter, a transmittance; half the frame's size
    cur:            int,
    valid, failed:  bool,
    frame:          u32, // drives the wind and the jitter: every frame with clouds, drawn or not
    prev_vp:        linalg.Matrix4f32,
}

// The caller has waited for the GPU.
@(private)
vk3d_clouds_targets_free :: proc(r: ^VK3D_Renderer, C: ^VK3D_Clouds) {
    for &h in C.hist { vk3d_image_destroy(r, &h) }
    C.valid = false
}

@(private)
vk3d_clouds_free :: proc(r: ^VK3D_Renderer, C: ^VK3D_Clouds) {
    vk3d_program_destroy(r, C.prog)
    vk3d_program_destroy(r, C.apply)
    vk3d_clouds_targets_free(r, C)
    vk3d_image_destroy(r, &C.noise)
    vk3d_image_destroy(r, &C.weather)
    C^ = {}
}

// Whether the look has clouds and they can be drawn. The noise is built on
// first use: call before the frame's command buffer, it uploads with its own.
@(private)
vk3d_clouds_on :: proc(w: ^VK3D_World) -> bool {
    r, C := w.r, &w.clouds
    if w.env.cloud_coverage <= 0 || C.failed { return false }
    if C.prog != nil { return true }
    C.prog = vk3d_program_create(r, {name = "clouds", vert = GL3D_POST_VERT, frag = GL3D_CLOUD_FRAG})
    C.apply = vk3d_program_create(r, {name = "clouds_apply", vert = GL3D_POST_VERT, frag = GL3D_CLOUD_APPLY_FRAG})
    N, W :: GL3D_CLOUD_NOISE, GL3D_CLOUD_WEATHER
    ok_n, ok_w: bool
    use := vk.ImageUsageFlags{.SAMPLED, .TRANSFER_DST, .TRANSFER_SRC}
    C.noise, ok_n = vk3d_image_create(r, N, N, N, .R8G8_UNORM, use, mips = vk3d_mip_count(N, N))
    if ok_n { ok_n = vk3d_image_upload(r, &C.noise, gl3d_cloud_noise_bytes(context.temp_allocator)) }
    C.weather, ok_w = vk3d_image_create(r, W, W, 1, .R8_UNORM, use, mips = vk3d_mip_count(W, W))
    if ok_w { ok_w = vk3d_image_upload(r, &C.weather, gl3d_cloud_weather_bytes(context.temp_allocator)) }
    if C.prog == nil || C.apply == nil || !ok_n || !ok_w {
        report_eprintln("vk3d: clouds failed to start; the sky is clear")
        vk3d_clouds_free(r, C)
        C.failed = true
        return false
    }
    return true
}

// The Env block's cloud settings, as gl3d_env_update fills them.
@(private)
vk3d_clouds_uniforms :: proc(w: ^VK3D_World, u: ^GL3D_Env_Uniforms, on: bool) {
    s := &w.env
    u.cloud2 = {0, 0, s.cloud_shadow, s.cloud_sun > 0 ? s.cloud_sun : 1}
    if !on { return }
    tsec := f32(w.clouds.frame) / 60
    u.cloud = {s.cloud_coverage, s.cloud_density > 0 ? s.cloud_density : 1, s.cloud_base > 0 ? s.cloud_base : 1500, s.cloud_thickness > 0 ? s.cloud_thickness : 1200}
    u.cloud2.x, u.cloud2.y = s.cloud_wind.x * tsec, s.cloud_wind.y * tsec
}

// March the clouds and lay them over the lit scene's sky pixels; the depth
// must be readable. `drawn` false: the frame is skipped, the wind moves on.
@(private)
vk3d_clouds_pass :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, blocks: []VK3D_Block_Bind, drawn: bool) {
    r, C, cam := w.r, &w.clouds, &w.camera
    if cam.ortho_height > 0 { return }
    C.frame += 1
    if !drawn { C.valid = false; return }
    if C.hist[0].image == 0 {
        for &h in C.hist {
            ok: bool
            h, ok = vk3d_image_create(r, u32(max(w.w / 2, 1)), u32(max(w.h / 2, 1)), 1, .R16G16B16A16_SFLOAT, {.COLOR_ATTACHMENT, .SAMPLED})
            if !ok {
                report_eprintln("vk3d: no memory for the clouds; the sky is clear")
                C.failed = true
                return
            }
        }
        C.valid = false
    }
    linear := vk3d_sampler(r, vk3d_sampler_desc_target())
    vp := r3d_camera_view_proj(cam, f32(w.w) / f32(max(w.h, 1)), false)
    tsec := f32(C.frame) / 60
    p := C.prog
    vk3d_program_set(p, "u_inv_vp", linalg.inverse(vp))
    vk3d_program_set(p, "u_prev_vp", C.prev_vp)
    vk3d_program_set(p, "u_hist_w", f32(C.valid && w.taa ? 0.85 : 0))
    vk3d_program_set(p, "u_jitter", w.taa ? fract_f32(f32(C.frame) * 0.618034) : 0.5)
    vk3d_program_set(p, "u_wind3", [3]f32{w.env.cloud_wind.x * tsec, 0, w.env.cloud_wind.y * tsec})
    vk3d_program_texture(p, "u_cloud_noise", C.noise.view, vk3d_sampler(r, cloud_sampler()))
    vk3d_program_texture(p, "u_hist", C.valid ? C.hist[C.cur].view : 0, C.valid ? linear : 0)
    next := &C.hist[1 - C.cur]
    if !vk3d_post_draw(r, cmd, p, next, blocks = blocks) { C.valid = false; return } // the ring grows for the next frame
    C.cur = 1 - C.cur
    C.valid = true
    C.prev_vp = vp

    a := C.apply
    vk3d_program_texture(a, "u_cloud", next.view, linear)
    vk3d_program_texture(a, "u_depth", w.depth.view, vk3d_sampler(r, vk3d_sampler_desc_nearest()), .DEPTH_STENCIL_READ_ONLY_OPTIMAL)
    vk3d_post_draw(r, cmd, a, &w.hdr, .Over)
}

// GL's trilinear, repeating, without anisotropy.
@(private="file")
cloud_sampler :: proc() -> VK3D_Sampler_Desc {
    return {mag = .LINEAR, min = .LINEAR, mip = .LINEAR, wrap_u = .REPEAT, wrap_v = .REPEAT, wrap_w = .REPEAT, max_lod = 16}
}

// Bind the weather map (none: the fallback, which the zeroed coverage keeps unread).
@(private)
vk3d_clouds_bind :: proc(w: ^VK3D_World, lit: []^VK3D_Program, on: bool) {
    s := on ? vk3d_sampler(w.r, cloud_sampler()) : 0
    for lp in lit { vk3d_program_texture(lp, "u_cloud_weather", on ? w.clouds.weather.view : 0, s) }
}
