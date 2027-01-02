package world_lab

// --stream-frame FILE.ppm [--backend gl|vk] [--at METRES]: the streamed world
// (ground cells, props near and as impostors) from the ground view with the
// post passes off, on OpenGL (gl3d_world) or Vulkan (vk3d_stream): the two
// pictures are compared by `make vk-parity`.

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "../../src/core"

FRAME_FRAMES :: 8 // drawn before the capture, on both backends

Frame :: struct {
    path:    string,
    vulkan:  bool,
    seed:    u64,
    at:      f64,
    ok:      bool,
    done:    bool,
    desc:    ve.World_Desc,
    ws:      ve.World_Stream,
    cam:     ve.R3D_Camera,
    player:  [3]f32,
    look:    ve.R3D_Look,
    // OpenGL
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    gw:      ve.GL3D_World,
    // Vulkan
    vkr:     ^ve.VK3D_Renderer,
    vkw:     ^ve.VK3D_World,
    vs:      ve.VK3D_Stream,
}

run_frame :: proc(path: string, vulkan: bool, seed: u64, at: f64) -> bool {
    f := new(Frame)
    defer free(f)
    f.path, f.vulkan, f.seed, f.at = path, vulkan, seed, at
    e := ve.engine_init(ve.EngineConfig{title = "world_lab", width = SW, height = SH, target_fps = 1000, use_opengl = !vulkan, use_vulkan = vulkan, gl_prefer_46 = true, gl_vsync = 0, app_id = "world_lab"})
    defer ve.engine_shutdown(e)
    e.user_data = f
    e.game_api = ve.GameAPI{init = frame_init, update = proc(e: ^ve.Engine, dt: f64) {}, render = frame_render, shutdown = frame_shutdown, handle_event = proc(e: ^ve.Engine, ev: ^SDL.Event) -> bool { return false }}
    ve.engine_run(e)
    return f.ok
}

frame_init :: proc(e: ^ve.Engine) {
    f := cast(^Frame)e.user_data
    look, _ := ve.r3d_look_by_name("clear_day")
    look.env.fog_density = 0.0009
    look.env.fog_start = 120
    // what the Vulkan frame has no port of
    look.env.cloud_coverage, look.env.vol_density, look.env.ssr, look.env.gi, look.env.ibl_blend = 0, 0, 0, 0, 0
    look.grain, look.auto_exposure, look.ssao_strength, look.contact_strength = 0, {}, 0, 0
    f.look = look
    f.desc = world_desc()
    f.desc.seed ~= f.seed * 0x9E3779B97F4A7C15
    if !ve.world_stream_init(&f.ws, f.desc) { os.exit(1) }
    shapes := [4]ve.R3D_World_Prop_Shape{.Conifer, .Broadleaf, .Boulder, .Bush}
    shadow_res := ve.r3d_quality_settings(.Medium).shadow_res
    if f.vulkan {
        f.vkr = ve.vk3d_init(e.window, e.config.width, e.config.height, "")
        if f.vkr != nil { f.vkw = ve.vk3d_world_init(f.vkr, int(shadow_res)) }
        if f.vkw == nil { fmt.eprintln("world_lab: the Vulkan renderer could not start"); os.exit(1) }
        ve.vk3d_world_look_apply(f.vkw, look, .Medium)
        f.vkw.bloom, f.vkw.fxaa, f.vkw.grain = false, false, 0
        f.vkw.taa = false
        f.vkw.stagger.on = false
        if !ve.vk3d_stream_init(f.vkr, &f.vs, &f.ws) { os.exit(1) }
        for s, i in shapes {
            m := ve.r3d_world_prop_model(s)
            if !ve.vk3d_stream_kind_build(&f.vs, i, &m, s != .Bush) { os.exit(1) }
        }
    } else {
        f.r = ve.gl3d_init(e.config.width, e.config.height)
        if f.r == nil { fmt.eprintln("world_lab: renderer init failed"); os.exit(1) }
        ok: bool
        f.pbr, ok = ve.gl3d_pbr_init()
        if !ok || !ve.gl3d_env_init(&f.env, shadow_res) { os.exit(1) }
        ve.gl3d_pbr_use_env(&f.pbr, &f.env)
        ve.gl3d_look_apply(f.r, &f.env, look, .Medium)
        f.env.stagger.on = false
        f.r.bloom, f.r.fxaa, f.r.grain = false, false, 0
        ve.gl3d_set_taa(f.r, false)
        if !ve.gl3d_world_init(&f.gw, &f.ws) { os.exit(1) }
        for s, i in shapes {
            m := ve.r3d_world_prop_model(s)
            ve.gl3d_world_kind_build(&f.gw, &f.pbr, i, &m, s != .Bush)
        }
    }
    f.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(60)), near_z = 0.3, far_z = 2500}
    wp, heading := trip_at(f.at >= 0 ? f.at : 300)
    f.player = ve.world_stream_local_pos(&f.ws, {wp.x, 0, wp.y})
    if !ve.world_stream_prime(&f.ws, f.player) { fmt.eprintln("world_lab: prime timed out") }
    f.player.y = ve.world_stream_height(&f.ws, f.player.x, f.player.z)
    fwd := [3]f32{math.sin(heading), 0, -math.cos(heading)}
    from := f.player - fwd * 14 + {0, 7, 0}
    from.y = max(from.y, ve.world_stream_height(&f.ws, from.x, from.z) + 3)
    look_at(&f.cam, from, f.player + fwd * 40 + {0, 2, 0})
}

frame_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    f := cast(^Frame)e.user_data
    if f.done { return }
    f.done = true
    e.running = false
    if f.vulkan {
        drawn := 0
        for _ in 0 ..< FRAME_FRAMES * 4 {
            if frame_vk(f, drawn == FRAME_FRAMES - 1) { drawn += 1 } // false: the swapchain was rebuilt
            if drawn == FRAME_FRAMES { break }
        }
        if drawn < FRAME_FRAMES { return }
        pixels, w, h, ok := ve.vk3d_capture_take(f.vkr)
        if !ok { fmt.eprintln("world_lab: no captured frame"); return }
        f.ok = frame_save(f, pixels, w, h, false)
        fmt.printfln("WORLD vk cells=%d chunks=%d props=%d+%d", f.vs.stats.drawn, f.vs.stats.chunks, f.vs.stats.near, f.vs.stats.far)
        return
    }
    for _ in 0 ..< FRAME_FRAMES { frame_gl(f) }
    w, h := int(f.r.width), int(f.r.height)
    pixels := make([]u8, w * h * 4, context.temp_allocator)
    ve.gl3d_read_screen(f.r, pixels)
    f.ok = frame_save(f, pixels, w, h, true)
    fmt.printfln("WORLD gl cells=%d chunks=%d props=%d+%d", f.gw.stats.drawn, f.gw.stats.chunks, f.gw.stats.near, f.gw.stats.far)
}

frame_gl :: proc(f: ^Frame) {
    r := f.r
    ve.world_stream_update(&f.ws, f.player)
    ve.gl3d_world_sync(&f.gw, &f.ws)
    aspect := f32(r.width) / f32(r.height)
    ve.gl3d_env_lights_clear(&f.env)
    ve.gl3d_env_update(r, &f.env, &f.cam)
    for cc in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&f.env, cc) { continue }
        ve.gl3d_env_shadow_begin(&f.env, cc)
        ve.gl3d_pbr_shadow_begin_vp(&f.pbr, f.env.csm.light_vp[cc])
        ve.gl3d_world_draw_shadow(r, &f.gw, &f.ws, &f.pbr, f.env.csm.light_vp[cc], f.cam.position)
    }
    ve.gl3d_env_shadow_end(r)
    ve.gl3d_world_prepare(&f.gw, &f.ws, &f.cam, aspect)
    ve.gl3d_set_camera(r, &f.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &f.env)
    ve.gl3d_world_draw(r, &f.gw, &f.ws, &f.pbr, &f.env)
    ve.gl3d_end_frame(r)
}

frame_vk :: proc(f: ^Frame, capture: bool) -> bool {
    w := f.vkw
    ve.world_stream_update(&f.ws, f.player)
    ve.vk3d_stream_sync(&f.vs, &f.ws)
    w.camera = f.cam
    ve.vk3d_world_prepare(w)
    ve.vk3d_stream_queue(w, &f.vs, &f.ws)
    if capture { ve.vk3d_capture_request(f.vkr) }
    return ve.vk3d_world_frame(w)
}

frame_save :: proc(f: ^Frame, pixels: []u8, w, h: int, bottom_up: bool) -> bool {
    sb := strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&sb, "P6\n%d %d\n255\n", w, h)
    for y in 0 ..< h {
        row := (bottom_up ? h - 1 - y : y) * w
        for x in 0 ..< w {
            i := (row + x) * 4
            strings.write_byte(&sb, pixels[i]); strings.write_byte(&sb, pixels[i + 1]); strings.write_byte(&sb, pixels[i + 2])
        }
    }
    if os.write_entire_file(f.path, strings.to_string(sb)) != nil { fmt.eprintln("world_lab: cannot write", f.path); return false }
    return true
}

frame_shutdown :: proc(e: ^ve.Engine) {
    f := cast(^Frame)e.user_data
    if f.vulkan {
        ve.vk3d_stream_destroy(&f.vs)
        ve.vk3d_world_shutdown(f.vkw)
        errors, warnings := ve.vk3d_validation_counts(f.vkr)
        if ve.vk3d_validation_enabled(f.vkr) {
            fmt.printfln("world_lab: Vulkan validation: %d errors, %d warnings", errors, warnings)
            if errors > 0 || warnings > 0 { f.ok = false }
        }
        ve.vk3d_shutdown(f.vkr)
    } else {
        ve.gl3d_world_destroy(&f.gw)
    }
    ve.world_stream_destroy(&f.ws)
}
