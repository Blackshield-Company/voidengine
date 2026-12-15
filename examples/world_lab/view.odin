package world_lab

// The GL side: an offscreen window drawing the streamed world through
// gl3d_world (terrain cells with LOD, props full and as impostors), the
// stream map (ui_world_map), the shots and the drawn trip of --bench.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:time"
import SDL "vendor:sdl2"
import ve "voidengine:core"

SW :: 1280
SH :: 720

Lab_Mode :: enum { Shot, Bench }

Lab :: struct {
    mode:    Lab_Mode,
    shot:    string,
    view:    string,
    seed:    u64,
    at:      f64,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    ui:      ve.Ui,
    desc:    ve.World_Desc,
    ws:      ve.World_Stream,
    gw:      ve.GL3D_World,
    marker:  ve.R3D_Model,
    marker_gl: ve.GL3D_Model,
    cam:     ve.R3D_Camera,
    player:  [3]f32,
    heading: f32,
    walked:  f64,
    frames:  int,
    ok:      bool,
    times:   [dynamic]f64,
    t_last:  time.Tick,
    uploads: int,
    upload_max_us: f64,
}

run_window :: proc(mode: Lab_Mode, shot, view: string, seed: u64, at: f64) -> bool {
    g := new(Lab)
    defer free(g)
    g.mode, g.shot, g.view, g.seed, g.at = mode, shot, view, seed, at
    e := ve.engine_init(ve.EngineConfig{title = "world_lab", width = SW, height = SH, target_fps = 1000, use_opengl = true, gl_prefer_46 = true, gl_vsync = 0, app_id = "world_lab"})
    defer ve.engine_shutdown(e)
    e.user_data = g
    e.game_api = ve.GameAPI{init = lab_init, update = proc(e: ^ve.Engine, dt: f64) {}, render = lab_render, shutdown = lab_shutdown, handle_event = proc(e: ^ve.Engine, ev: ^SDL.Event) -> bool { return true }}
    ve.engine_run(e)
    return g.ok
}

lab_init :: proc(e: ^ve.Engine) {
    g := cast(^Lab)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("world_lab: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok || !ve.gl3d_env_init(&g.env, ve.r3d_quality_settings(.Medium).shadow_res) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    look, _ := ve.r3d_look_by_name("clear_day")
    look.env.fog_density = 0.0009
    look.env.fog_start = 120
    ve.gl3d_look_apply(g.r, &g.env, look, .Medium)
    ve.ui_init(&g.ui)
    g.desc = world_desc()
    g.desc.seed ~= g.seed * 0x9E3779B97F4A7C15
    if !ve.world_stream_init(&g.ws, g.desc) { os.exit(1) }
    if !ve.gl3d_world_init(&g.gw, &g.ws) { os.exit(1) }
    shapes := [4]ve.R3D_World_Prop_Shape{.Conifer, .Broadleaf, .Boulder, .Bush}
    for s, i in shapes {
        m := ve.r3d_world_prop_model(s)
        ve.gl3d_world_kind_build(&g.gw, &g.pbr, i, &m, s != .Bush)
    }
    // the player: a red post
    mt := ve.r3d_default_material()
    mt.base_color = {0.9, 0.12, 0.2, 1}
    mt.emissive = {1.5, 0.1, 0.2}
    append(&g.marker.materials, mt)
    cap := ve.r3d_mesh_capsule(0.6, 1.2, 12, 6)
    ve.r3d_model_add_mesh(&g.marker, "player", &cap, 0)
    ve.r3d_mesh_data_destroy(&cap)
    g.marker_gl = ve.gl3d_model_upload(&g.marker)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(60)), near_z = 0.3, far_z = 2500}
    // the start: a point along the trip (shots), or its beginning (bench)
    g.walked = g.at >= 0 ? g.at : (g.view == "streaming" ? 5200 : 300)
    if g.mode == .Bench { g.walked = 0 }
    wp, h := trip_at(g.walked)
    g.heading = h
    g.player = ve.world_stream_local_pos(&g.ws, {wp.x, 0, wp.y})
    if !ve.world_stream_prime(&g.ws, g.player) { fmt.eprintln("world_lab: prime timed out") }
    g.player = g.ws.focus
    g.player.y = ve.world_stream_height(&g.ws, g.player.x, g.player.z)
    g.ok = true
    g.t_last = time.tick_now()
}

look_at :: proc(cam: ^ve.R3D_Camera, from, at: [3]f32) {
    d := linalg.normalize(at - from)
    cam.position = from
    cam.yaw = math.atan2(d.x, -d.z)
    cam.pitch = math.asin(clamp(d.y, -1, 1))
}

place_camera :: proc(g: ^Lab) {
    fwd := [3]f32{math.sin(g.heading), 0, -math.cos(g.heading)}
    p := g.player
    if g.view == "streaming" {
        from := p - fwd * 160 + {0, 150, 0}
        look_at(&g.cam, from, p + fwd * 160)
    } else {
        from := p - fwd * 14 + {0, 7, 0}
        from.y = max(from.y, ve.world_stream_height(&g.ws, from.x, from.z) + 3)
        look_at(&g.cam, from, p + fwd * 40 + {0, 2, 0})
    }
}

lab_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Lab)e.user_data
    r := g.r
    if g.mode == .Bench {
        now := time.tick_now()
        if g.frames > 0 { append(&g.times, time.duration_milliseconds(time.tick_diff(g.t_last, now))) }
        g.t_last = now
        g.walked += f64(SPEED * STEP)
        wp, h := trip_at(g.walked)
        g.heading = h
        g.player = ve.world_stream_local_pos(&g.ws, {wp.x, 0, wp.y})
    }
    ve.world_stream_update(&g.ws, g.player)
    g.player -= g.ws.shift
    g.player.y = ve.world_stream_height(&g.ws, g.player.x, g.player.z)
    if g.player.y < g.desc.water_level { g.player.y = g.desc.water_level }
    ve.gl3d_world_sync(&g.gw, &g.ws)
    g.uploads += g.gw.stats.uploads
    g.upload_max_us = max(g.upload_max_us, g.gw.stats.upload_us)
    place_camera(g)
    aspect := f32(r.width) / f32(r.height)
    ve.gl3d_env_lights_clear(&g.env)
    ve.gl3d_env_update(r, &g.env, &g.cam)
    for cc in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, cc) { continue }
        ve.gl3d_env_shadow_begin(&g.env, cc)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[cc])
        ve.gl3d_world_draw_shadow(r, &g.gw, &g.ws, &g.pbr, g.env.csm.light_vp[cc], g.cam.position)
    }
    ve.gl3d_env_shadow_end(r)
    ve.gl3d_world_prepare(&g.gw, &g.ws, &g.cam, aspect)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.gl3d_world_draw(r, &g.gw, &g.ws, &g.pbr, &g.env)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.marker_gl, nil, linalg.matrix4_translate_f32(g.player + {0, 1.8, 0}) * linalg.matrix4_scale_f32(g.view == "streaming" ? [3]f32{5, 5, 5} : [3]f32{1, 1, 1}))
    draw_hud(g)
    ve.gl3d_end_frame(r)
    g.frames += 1
    if g.mode == .Shot && g.frames >= 60 {
        g.ok = save_ppm(r, g.shot)
        e.running = false
    }
    if g.mode == .Bench && g.walked >= trip_length() {
        p50, p95, pmax := percentile(g.times[:], 0.5), percentile(g.times[:], 0.95), percentile(g.times[:], 1)
        st := &g.ws.stats
        fmt.printfln("WORLD gl trip=%.1fkm frames=%d frame_ms p50=%.2f p95=%.2f max=%.2f uploads=%d upload_us_max=%.0f cells=%d gpu=%.2fMB rebases=%d drawn_props=%d+%d",
            g.walked / 1000, g.frames, p50, p95, pmax, g.uploads, g.upload_max_us, st.cells, f64(g.gw.stats.gpu_bytes) / 1048576, st.rebases, g.gw.stats.near, g.gw.stats.far)
        e.running = false
    }
}

draw_hud :: proc(g: ^Lab) {
    ui := &g.ui
    k := f32(g.r.height) / 720
    ve.ui_hud_begin(ui)
    defer g.r.ui_cmds = ve.ui_end(ui)
    title := g.view == "streaming" ? "Open world: streamed cells, LOD rings, budget" : "Open world: terrain LOD, props full and as impostors"
    ve.ui_text_scaled(ui, 20 * k, 16 * k, title, ve.UI_HUD_INK, 1.7 * k, ve.UI_HUD_SHADOW)
    w := ve.world_stream_world_pos(&g.ws, g.player)
    ve.ui_text_scaled(ui, 20 * k, 46 * k, fmt.tprintf("player at %.0f, %.0f (world)   local %.0f, %.0f", w.x, w.z, g.player.x, g.player.z), ve.UI_HUD_INK, 1.2 * k, ve.UI_HUD_SHADOW)
    if g.view == "streaming" {
        ve.ui_world_map(ui, &g.ws, {f32(g.r.width) - 520 * k, 14 * k, 400 * k, 520 * k}, k, &g.gw)
    } else {
        gs := &g.gw.stats
        ve.ui_text_scaled(ui, 20 * k, 70 * k, fmt.tprintf("cells drawn %d  chunks %d  LOD %d/%d/%d/%d/%d  props %d full + %d impostor", gs.drawn, gs.chunks,
            gs.chunk_lod[0], gs.chunk_lod[1], gs.chunk_lod[2], gs.chunk_lod[3], gs.chunk_lod[4], gs.near, gs.far), ve.UI_HUD_INK, 1.2 * k, ve.UI_HUD_SHADOW)
    }
}

save_ppm :: proc(r: ^ve.GL3D_Renderer, path: string) -> bool {
    w, h := int(r.width), int(r.height)
    pixels := make([]u8, w * h * 4, context.temp_allocator)
    ve.gl3d_read_screen(r, pixels)
    sb := strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&sb, "P6\n%d %d\n255\n", w, h)
    for y in 0 ..< h {
        row := (h - 1 - y) * w
        for x in 0 ..< w {
            i := (row + x) * 4
            strings.write_byte(&sb, pixels[i]); strings.write_byte(&sb, pixels[i + 1]); strings.write_byte(&sb, pixels[i + 2])
        }
    }
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("world_lab: cannot write", path); return false }
    fmt.printfln("WORLD shot=%s", path)
    return true
}

lab_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Lab)e.user_data
    ve.gl3d_world_destroy(&g.gw)
    ve.world_stream_destroy(&g.ws)
    ve.world_desc_destroy(&g.desc)
    delete(g.times)
    ve.gl3d_model_destroy(&g.marker_gl)
    ve.r3d_model_destroy(&g.marker)
    ve.ui_destroy(&g.ui)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}
