package templar_valley

// --empty-frame PATH [--backend gl|vk] [--look NAME] [--size WxH]
// --mesh-frame  PATH ...   the same frame with three lit shapes in it
// --skin-frame  PATH ...   the same plus a skinned figure (EMPTY_FRAME_FIGURE, read from the working directory)
//
// The frame with nothing in it: the look's analytic sky into the HDR target,
// then the composite (exposure, tonemap, grade, vignette), saved as a PNG.
// It needs no assets and runs the same on both backends, which makes it the
// first parity check of the Vulkan port (docs/VULKAN-PORT.md, M1): the two
// PNGs must agree within 2/255 per channel (tools/vk-parity.py).
//
// --mesh-frame adds a cube, a capsule and a ground slab built in code
// (a textured slab and two plain materials), drawn by the lit program with the look's sun
// and sky light, with the sun's cascaded shadows: the second parity check (M2).
//
// The passes Vulkan does not have yet are off on both sides: atmosphere LUTs,
// clouds, bloom, auto exposure, TAA, FXAA, SSAO, contact shadows, grain.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import SDL "vendor:sdl2"
import IMG "vendor:sdl2/image"
import ve "../../src/core"

EMPTY_FRAME_SHOT_AT :: 8 // frames drawn before the capture

Empty_Frame :: struct {
    vulkan:  bool,
    look:    ve.R3D_Look,
    quality: ve.R3D_Quality,
    path:    string,
    cam:     ve.R3D_Camera,
    gl:      ^ve.GL3D_Renderer,
    env:     ve.GL3D_Env,
    vk:      ^ve.VK3D_Renderer,
    world:   ^ve.VK3D_World,
    frame:   int,
    code:    int,
    // --mesh-frame
    mesh:     bool,
    model:    ve.R3D_Model,
    at:       matrix[4, 4]f32,
    gl_pbr:   ve.GL3D_Pbr,
    gl_model: ve.GL3D_Model,
    vk_model: ve.VK3D_Model,
    post:     ve.R3D_Model, // drawn instanced: a row of posts
    posts:    [7]matrix[4, 4]f32,
    gl_post:  ve.GL3D_Model,
    vk_post:  ve.VK3D_Model,
    // --skin-frame
    skin:      bool,
    figure:    ve.R3D_Model,
    pose:      ve.R3D_Model_Pose,
    figure_at: matrix[4, 4]f32,
    gl_figure: ve.GL3D_Model,
    vk_figure: ve.VK3D_Model,
}

// A small sky to light the mesh scenes from: a gradient with a hot sun, a
// warm ground and three coloured walls, so reflections have something to show.
empty_frame_hdri :: proc() -> ve.R3D_Hdr_Image {
    W :: 256
    H :: 128
    img := ve.R3D_Hdr_Image{width = W, height = H, pixels = make([]f32, W * H * 3)}
    for y in 0 ..< H {
        v := (f32(y) + 0.5) / H // 0 = straight up
        for x in 0 ..< W {
            u := (f32(x) + 0.5) / W
            c: [3]f32
            if v < 0.5 {
                t := v * 2
                c = linalg.lerp([3]f32{0.25, 0.45, 1.1}, [3]f32{1.2, 1.1, 0.95}, t * t)
            } else {
                c = linalg.lerp([3]f32{0.35, 0.28, 0.2}, [3]f32{0.12, 0.1, 0.08}, (v - 0.5) * 2)
            }
            if v > 0.38 && v < 0.5 {
                if u > 0.05 && u < 0.2 { c = {1.6, 0.25, 0.2} }
                if u > 0.4 && u < 0.55 { c = {0.2, 1.4, 0.3} }
                if u > 0.7 && u < 0.85 { c = {0.25, 0.3, 1.8} }
            }
            du, dv := u - 0.3, (v - 0.3) * 0.5
            if du * du + dv * dv < 0.0004 { c = {900, 820, 700} }
            img.pixels[(y * W + x) * 3 + 0] = c.x
            img.pixels[(y * W + x) * 3 + 1] = c.y
            img.pixels[(y * W + x) * 3 + 2] = c.z
        }
    }
    return img
}

// Two lamps low over the slab: a point light and a spot. at is the slab's middle.
empty_frame_lights :: proc(at: [3]f32) -> [2]ve.R3D_Point_Light {
    return {
        {position = at + {-0.2, 0.7, 1.7}, radius = 7, color = {7, 2.8, 0.8}, cast_shadows = true}, // behind the shapes: their shadows fall towards the camera
        {position = at + {1.2, 2.2, -0.5}, radius = 7, color = {0.8, 2.2, 7}, spot_dir = {-0.35, -1, 0.1}, spot_outer = 0.55, spot_inner = 0.35, cast_shadows = true},
    }
}

EMPTY_FRAME_FIGURE :: "examples/templar3d/assets/quaternius_king.glb" // CC0 (examples/templar3d/ASSETS.md)

// The figure, half a second into its first clip, standing between the shapes.
empty_frame_figure :: proc(s: ^Empty_Frame) -> bool {
    ok: bool
    s.figure, ok = ve.r3d_model_load(EMPTY_FRAME_FIGURE)
    if !ok {
        fmt.eprintln("templar_valley: --skin-frame needs", EMPTY_FRAME_FIGURE, "(run from the engine's folder)")
        return false
    }
    ve.r3d_model_pose_init(&s.pose, &s.figure)
    if len(s.figure.clips) > 0 {
        player: ve.R3D_Anim_Player
        ve.r3d_anim_play(&player, s.figure.clips[:], 0, 0)
        ve.r3d_anim_update(&player, 0.5)
        ve.r3d_anim_evaluate(&player, &s.figure.skeleton, s.figure.clips[:], s.pose.local[:])
    }
    ve.r3d_model_pose_finish(&s.pose, &s.figure)
    s.figure_at = s.at * linalg.matrix4_translate_f32({0, 0, 1.2}) * linalg.matrix4_rotate_f32(2.6, {0, 1, 0})
    return true
}

// Three shapes on a slab, a few metres in front of the camera.
empty_frame_scene :: proc(s: ^Empty_Frame) {
    m := &s.model
    mat :: proc(m: ^ve.R3D_Model, color: [4]f32, metallic, roughness: f32) -> int {
        mt := ve.r3d_default_material()
        mt.base_color, mt.metallic, mt.roughness = color, metallic, roughness
        append(&m.materials, mt)
        return len(m.materials) - 1
    }
    place :: proc(d: ^ve.R3D_Mesh_Data, scale, offset: [3]f32) {
        for &v in d.vertices { v.pos = v.pos * scale + offset }
    }
    slab := ve.r3d_mesh_cube()
    place(&slab, {9, 0.3, 9}, {0, -0.15, 0})
    cube := ve.r3d_mesh_cube()
    place(&cube, {1.6, 1.6, 1.6}, {-2.2, 0.8, 0.0})
    capsule := ve.r3d_mesh_capsule(0.6, 0.7)
    place(&capsule, {1, 1, 1}, {1.8, 1.3, 0.0})
    ve.r3d_model_add_mesh(m, "slab", &slab, ve.r3d_model_add_surface(m, .Flagstones, 256, 7, {0.62, 0.60, 0.56}))
    ve.r3d_model_add_mesh(m, "cube", &cube, mat(m, {0.80, 0.25, 0.18, 1}, 0, 0.55))
    ve.r3d_model_add_mesh(m, "capsule", &capsule, mat(m, {0.85, 0.80, 0.70, 1}, 1, 0.35))
    ve.r3d_mesh_data_destroy(&slab)
    ve.r3d_mesh_data_destroy(&cube)
    ve.r3d_mesh_data_destroy(&capsule)
    _, _, forward := ve.r3d_camera_basis(&s.cam)
    p := s.cam.position + forward * 9
    p.y = s.cam.position.y - 2.6
    right, _, _ := ve.r3d_camera_basis(&s.cam)
    yaw := math.atan2(right.z, right.x) // the shapes' x axis along the camera's right
    s.at = linalg.matrix4_translate_f32(p) * linalg.matrix4_rotate_f32(-yaw + 0.35, {0, 1, 0})
    post := ve.r3d_mesh_cube()
    place(&post, {0.25, 1.1, 0.25}, {0, 0.55, 0})
    ve.r3d_model_add_mesh(&s.post, "post", &post, mat(&s.post, {0.25, 0.45, 0.75, 1}, 0, 0.6))
    ve.r3d_mesh_data_destroy(&post)
    for &m, i in s.posts {
        m = s.at * linalg.matrix4_translate_f32({f32(i) * 1.1 - 3.3, 0, -3.0}) * linalg.matrix4_rotate_f32(f32(i) * 0.4, {0, 1, 0})
    }
}

// What both backends draw: the look without the passes listed above.
empty_frame_look :: proc(look: ve.R3D_Look) -> ve.R3D_Look {
    l := look
    l.env.atmo_blend = 0
    l.env.cloud_coverage = 0
    l.env.vol_density = 0
    l.env.ssr = 0
    l.env.gi = 0
    l.env.ibl_blend = 0
    l.grain = 0
    l.auto_exposure = {}
    l.ssao_strength = 0
    l.contact_strength = 0
    return l
}

// A camera that has the sun, the horizon and some ground in view.
empty_frame_camera :: proc(look: ve.R3D_Look) -> ve.R3D_Camera {
    to_sun := -look.sun_direction
    return {
        position = {0, 30, 0},
        yaw = math.atan2(to_sun.x, -to_sun.z) + 0.35,
        pitch = 0.12,
        fov_y = math.to_radians(f32(60)),
        near_z = 0.1,
        far_z = 4000,
    }
}

empty_frame_init :: proc(e: ^ve.Engine) {
    s := cast(^Empty_Frame)e.user_data
    s.cam = empty_frame_camera(s.look)
    if s.vulkan {
        s.vk = ve.vk3d_init(e.window, e.config.width, e.config.height, "")
        if s.vk != nil { s.world = ve.vk3d_world_init(s.vk, 1024) }
        if s.world == nil {
            fmt.eprintln("templar_valley: the Vulkan renderer could not start")
            s.code = 1
            e.running = false
            return
        }
        ve.vk3d_world_look_apply(s.world, s.look, s.quality)
        s.world.shadows = s.mesh
        if s.mesh {
            empty_frame_scene(s)
            sky := empty_frame_hdri()
            ok := ve.vk3d_world_set_hdri(s.world, &sky, s.look.sun_direction)
            ve.r3d_hdr_destroy(&sky)
            s.world.env.ibl_blend = 0.75
            for l in empty_frame_lights(s.at[3].xyz) { ve.vk3d_world_light_add(s.world, l) }
            if !ok { s.code = 1; e.running = false; return }
            s.vk_model, ok = ve.vk3d_model_upload(s.vk, &s.model)
            if ok { s.vk_post, ok = ve.vk3d_model_upload(s.vk, &s.post) }
            if ok && s.skin {
                ve.gl3d_tex_compression = true // the figure's textures go up as BC7 / BC5 on both backends
                ok = empty_frame_figure(s)
                if ok { s.vk_figure, ok = ve.vk3d_model_upload(s.vk, &s.figure) }
            }
            if !ok { s.code = 1; e.running = false }
        }
        return
    }
    s.gl = ve.gl3d_init(e.config.width, e.config.height)
    if s.gl == nil || !ve.gl3d_env_init(&s.env, 1024) {
        fmt.eprintln("templar_valley: the GL renderer could not start")
        s.code = 1
        e.running = false
        return
    }
    ve.gl3d_look_apply(s.gl, &s.env, s.look, s.quality)
    s.env.shadows = s.mesh
    s.gl.bloom = false
    s.gl.fxaa = false
    s.gl.grain = 0
    ve.gl3d_set_taa(s.gl, false)
    if s.mesh {
        empty_frame_scene(s)
        sky := empty_frame_hdri()
        ok := ve.gl3d_env_set_hdri(s.gl, &s.env, &sky, s.look.sun_direction)
        ve.r3d_hdr_destroy(&sky)
        s.env.settings.ibl_blend = 0.75
        for l in empty_frame_lights(s.at[3].xyz) { ve.gl3d_env_light_add(&s.env, l) }
        if !ok { s.code = 1; e.running = false; return }
        s.gl_pbr, ok = ve.gl3d_pbr_init()
        if !ok { s.code = 1; e.running = false; return }
        s.gl_model = ve.gl3d_model_upload(&s.model)
        s.gl_post = ve.gl3d_model_upload(&s.post)
        ve.gl3d_model_enable_instancing(&s.gl_pbr, &s.gl_post)
        if s.skin {
            ve.gl3d_tex_compression = true
            if !empty_frame_figure(s) { s.code = 1; e.running = false; return }
            s.gl_figure = ve.gl3d_model_upload(&s.figure)
        }
        ve.gl3d_pbr_use_env(&s.gl_pbr, &s.env)
    }
}

empty_frame_save :: proc(pixels: []u8, w, h: int, bottom_up: bool, path: string) -> bool {
    rows := make([]u8, w * h * 4)
    defer delete(rows)
    for y in 0 ..< h {
        src := bottom_up ? h - 1 - y : y
        copy(rows[y * w * 4:][:w * 4], pixels[src * w * 4:][:w * 4])
    }
    for i := 3; i < len(rows); i += 4 { rows[i] = 255 }
    surface := SDL.CreateRGBSurfaceWithFormatFrom(raw_data(rows), i32(w), i32(h), 32, i32(w * 4), u32(SDL.PixelFormatEnum.RGBA32))
    if surface == nil { return false }
    defer SDL.FreeSurface(surface)
    return IMG.SavePNG(surface, fmt.ctprintf("%s", path)) == 0
}

empty_frame_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    s := cast(^Empty_Frame)e.user_data
    if s.code != 0 { return }
    s.frame += 1
    saved, done := false, false
    if s.vulkan {
        s.world.camera = s.cam
        if s.mesh {
            ve.vk3d_world_draw_model(s.world, &s.vk_model, nil, s.at)
            ve.vk3d_world_draw_model_instanced(s.world, &s.vk_post, nil, s.posts[:])
        }
        if s.skin { ve.vk3d_world_draw_model(s.world, &s.vk_figure, &s.pose, s.figure_at) }
        if s.frame == EMPTY_FRAME_SHOT_AT { ve.vk3d_capture_request(s.vk) }
        if !ve.vk3d_world_frame(s.world) { s.frame -= 1; return } // swapchain rebuilt: draw it again
        if s.frame == EMPTY_FRAME_SHOT_AT {
            pixels, w, h, ok := ve.vk3d_capture_take(s.vk)
            saved = ok && empty_frame_save(pixels, w, h, false, s.path)
            done = true
        }
    } else {
        r := s.gl
        ve.gl3d_set_camera(r, &s.cam)
        point_shadows := s.mesh ? ve.gl3d_env_point_shadows_pick(&s.env, s.cam.position) : 0 // before the upload
        ve.gl3d_env_update(r, &s.env, &s.cam)
        for slot in 0 ..< point_shadows {
            for face in 0 ..< 6 {
                vp, _, _ := ve.gl3d_env_point_shadow_face(&s.env, slot, face)
                ve.gl3d_pbr_shadow_begin_vp(&s.gl_pbr, vp)
                ve.gl3d_pbr_draw_model_shadow(r, &s.gl_pbr, &s.gl_model, nil, s.at)
                ve.gl3d_pbr_draw_model_shadow_instanced(&s.gl_pbr, &s.gl_post, nil, s.posts[:])
                if s.skin { ve.gl3d_pbr_draw_model_shadow(r, &s.gl_pbr, &s.gl_figure, &s.pose, s.figure_at) }
            }
        }
        if point_shadows > 0 { ve.gl3d_env_shadow_end(r) }
        if s.mesh {
            for c in 0 ..< ve.R3D_CSM_CASCADES {
                ve.gl3d_env_shadow_begin(&s.env, c)
                ve.gl3d_pbr_shadow_begin_vp(&s.gl_pbr, s.env.csm.light_vp[c])
                ve.gl3d_pbr_draw_model_shadow(r, &s.gl_pbr, &s.gl_model, nil, s.at)
                ve.gl3d_pbr_draw_model_shadow_instanced(&s.gl_pbr, &s.gl_post, nil, s.posts[:])
                if s.skin { ve.gl3d_pbr_draw_model_shadow(r, &s.gl_pbr, &s.gl_figure, &s.pose, s.figure_at) }
                ve.gl3d_env_shadow_end(r)
            }
        }
        ve.gl3d_begin_frame(r)
        ve.gl3d_env_draw_sky(r, &s.env)
        if s.mesh {
            ve.gl3d_pbr_draw_model(r, &s.gl_pbr, &s.gl_model, nil, s.at)
            ve.gl3d_pbr_draw_model_instanced(r, &s.gl_pbr, &s.gl_post, nil, s.posts[:])
        }
        if s.skin { ve.gl3d_pbr_draw_model(r, &s.gl_pbr, &s.gl_figure, &s.pose, s.figure_at) }
        ve.gl3d_end_frame(r)
        if s.frame == EMPTY_FRAME_SHOT_AT {
            w, h := int(r.width), int(r.height)
            pixels := make([]u8, w * h * 4)
            defer delete(pixels)
            ve.gl3d_read_screen(r, pixels)
            saved = empty_frame_save(pixels, w, h, true, s.path)
            done = true
        }
    }
    if done {
        if saved {
            fmt.printfln("templar_valley: %s frame (%s) -> %s", s.skin ? "skin" : s.mesh ? "mesh" : "empty", s.vulkan ? "Vulkan" : "GL", s.path)
        } else {
            fmt.eprintln("templar_valley: the empty frame could not be saved to", s.path)
            s.code = 1
        }
        e.running = false
    }
}

empty_frame_shutdown :: proc(e: ^ve.Engine) {
    s := cast(^Empty_Frame)e.user_data
    if s.vulkan {
        if s.vk != nil && s.mesh {
            ve.vk3d_model_destroy(s.vk, &s.vk_model)
            ve.vk3d_model_destroy(s.vk, &s.vk_post)
        }
        if s.vk != nil && s.skin { ve.vk3d_model_destroy(s.vk, &s.vk_figure) }
        if s.world != nil { ve.vk3d_world_shutdown(s.world) }
        if s.vk != nil {
            errors, warnings := ve.vk3d_validation_counts(s.vk)
            if ve.vk3d_validation_enabled(s.vk) {
                fmt.printfln("templar_valley: Vulkan validation: %d errors, %d warnings", errors, warnings)
                if errors > 0 && s.code == 0 { s.code = 3 }
            }
            ve.vk3d_shutdown(s.vk)
        }
    } else if s.gl != nil {
        if s.skin { ve.gl3d_model_destroy(&s.gl_figure) }
        if s.mesh {
            ve.gl3d_model_destroy(&s.gl_post)
            ve.gl3d_model_destroy(&s.gl_model)
            ve.gl3d_pbr_destroy(&s.gl_pbr)
        }
        ve.gl3d_shutdown(s.gl)
    }
    if s.mesh {
        ve.r3d_model_destroy(&s.model)
        ve.r3d_model_destroy(&s.post)
    }
    if s.skin {
        ve.r3d_model_pose_destroy(&s.pose)
        ve.r3d_model_destroy(&s.figure)
    }
}

// Returns the process exit code.
empty_frame_run :: proc(vulkan: bool, look: ve.R3D_Look, quality: ve.R3D_Quality, width, height: i32, path: string, mesh := false, skin := false) -> int {
    s := new(Empty_Frame)
    defer free(s)
    s.vulkan, s.quality, s.path, s.mesh, s.skin = vulkan, quality, path, mesh, skin
    s.look = empty_frame_look(look)
    config := ve.EngineConfig{
        title = "templar_valley — empty frame",
        width = width, height = height,
        target_fps = 1000,
        asset_path = "assets",
        app_id = "voidengine-templar-valley",
        use_opengl = !vulkan,
        use_vulkan = vulkan,
        gl_prefer_46 = true,
        gl_vsync = 0,
    }
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    e.user_data = s
    e.game_api = ve.GameAPI{
        init = empty_frame_init,
        update = proc(e: ^ve.Engine, dt: f64) {},
        render = empty_frame_render,
        shutdown = empty_frame_shutdown,
    }
    ve.engine_run(e)
    return s.code
}
