package templar_valley

// --empty-frame PATH [--backend gl|vk] [--look NAME] [--size WxH]
//
// The frame with nothing in it: the look's analytic sky into the HDR target,
// then the composite (exposure, tonemap, grade, vignette), saved as a PNG.
// It needs no assets and runs the same on both backends, which makes it the
// first parity check of the Vulkan port (docs/VULKAN-PORT.md, M1): the two
// PNGs must agree within 2/255 per channel (tools/vk-parity.py).
//
// The passes Vulkan does not have yet are off on both sides: atmosphere LUTs,
// clouds, bloom, auto exposure, TAA, FXAA, SSAO, contact shadows, grain.

import "core:fmt"
import "core:math"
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
        if s.vk != nil { s.world = ve.vk3d_world_init(s.vk) }
        if s.world == nil {
            fmt.eprintln("templar_valley: the Vulkan renderer could not start")
            s.code = 1
            e.running = false
            return
        }
        ve.vk3d_world_look_apply(s.world, s.look, s.quality)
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
    s.env.shadows = false
    s.gl.bloom = false
    s.gl.fxaa = false
    s.gl.grain = 0
    ve.gl3d_set_taa(s.gl, false)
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
        ve.gl3d_env_update(r, &s.env, &s.cam)
        ve.gl3d_begin_frame(r)
        ve.gl3d_env_draw_sky(r, &s.env)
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
            fmt.printfln("templar_valley: empty frame (%s) -> %s", s.vulkan ? "Vulkan" : "GL", s.path)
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
        ve.gl3d_shutdown(s.gl)
    }
}

// Returns the process exit code.
empty_frame_run :: proc(vulkan: bool, look: ve.R3D_Look, quality: ve.R3D_Quality, width, height: i32, path: string) -> int {
    s := new(Empty_Frame)
    defer free(s)
    s.vulkan, s.quality, s.path = vulkan, quality, path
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
