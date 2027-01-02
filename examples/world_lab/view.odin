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
    // water (the water / underwater views)
    ww:      ve.Water_World,
    gwt:     ve.GL3D_Water,
    bodies:  ve.R3D_Body_World,
    col:     ve.R3D_Collision_World,
    boat:    ve.Water_Boat,
    boat_m:  ve.R3D_Model,
    boat_gl: ve.GL3D_Model,
    shore:   [3]f32, // local: the waterline the water views look from
    out_dir: [3]f32, // from the shore out to sea
    water_us: f64,   // buoyancy + boat + bodies step, last frame
    water_sum, water_max: f64, // over every frame of the view, for the shot line
    water_n: int,
    // probe GI and the following reflections (the gi view)
    hour:    f32,
    jobs:    ve.Job_System,
    gi:      ^ve.World_Gi,
    live:    ve.GL3D_Refprobe_Live,
    refl:    ve.World_Refl,
    ball:    ve.R3D_Model,
    ball_gl: ve.GL3D_Model,
    gi_bake_ms: f64,
    cap_ms:  f64,
}

run_window :: proc(mode: Lab_Mode, shot, view: string, seed: u64, at: f64, hour: f32 = 10) -> bool {
    g := new(Lab)
    defer free(g)
    g.mode, g.shot, g.view, g.seed, g.at, g.hour = mode, shot, view, seed, at, hour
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
    if g.view == "map" { // the whole map at once
        g.desc.load_radius = g.desc.heightmap.size.x * 0.75
        g.desc.unload_radius = g.desc.load_radius + 200
        g.desc.integrate_per_frame = 16
    }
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
    // the sea, its view and the boat's physics (the collision world holds the streamed ground)
    ve.water_add_ocean(&g.ww, g.desc.water_level)
    if !ve.gl3d_water_init(&g.gwt) { os.exit(1) }
    ve.r3d_bodies_init(&g.bodies)
    g.ws.col = &g.col
    ve.world_origin_add_hook(&g.ws.origin, ve.water_origin_hook, &g.ww)
    ve.world_origin_add_hook(&g.ws.origin, ve.r3d_bodies_origin_hook, &g.bodies)
    boat_model(g)
    // the start: a point along the trip (shots), or its beginning (bench)
    g.walked = g.at >= 0 ? g.at : (g.view == "streaming" ? 5200 : 300)
    if g.mode == .Bench { g.walked = 0 }
    wp, h := trip_at(g.walked)
    g.heading = h
    water := g.view == "water" || g.view == "underwater"
    if water { wp, g.heading = {180, 260}, 0 } // the harbour
    if g.view == "map" { wp, g.heading = {}, math.to_radians(f32(-35)) }
    g.player = ve.world_stream_local_pos(&g.ws, {wp.x, 0, wp.y})
    if !ve.world_stream_prime(&g.ws, g.player) { fmt.eprintln("world_lab: prime timed out") }
    g.player = g.ws.focus
    g.player.y = ve.world_stream_height(&g.ws, g.player.x, g.player.z)
    if water { water_setup(g) }
    if g.view == "gi" { gi_setup(g) }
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
    if g.view == "map" {
        s := g.desc.heightmap.size.x
        look_at(&g.cam, {p.x, g.desc.heightmap.low, p.z} - fwd * s * 0.62 + {0, s * 0.42, 0}, {p.x, g.desc.heightmap.low, p.z})
    } else if g.view == "streaming" {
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
    if g.view == "water" || g.view == "underwater" {
        t0 := time.tick_now()
        water_frame(g)
        g.water_us = f64(time.duration_microseconds(time.tick_since(t0)))
        g.water_sum += g.water_us; g.water_n += 1; g.water_max = max(g.water_max, g.water_us)
    }
    ve.gl3d_world_sync(&g.gw, &g.ws)
    g.uploads += g.gw.stats.uploads
    g.upload_max_us = max(g.upload_max_us, g.gw.stats.upload_us)
    if g.view == "water" || g.view == "underwater" { water_camera(g) } else { place_camera(g) }
    aspect := f32(r.width) / f32(r.height)
    ve.gl3d_env_lights_clear(&g.env)
    ve.gl3d_env_update(r, &g.env, &g.cam)
    if g.gi != nil { gi_frame(g) }
    for cc in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, cc) { continue }
        ve.gl3d_env_shadow_begin(&g.env, cc)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[cc])
        ve.gl3d_world_draw_shadow(r, &g.gw, &g.ws, &g.pbr, g.env.csm.light_vp[cc], g.cam.position)
        if g.gi != nil { ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.ball_gl, nil, linalg.matrix4_translate_f32(ball_pos(g))) }
        if g.boat_gl.src != nil && g.boat.body < len(g.bodies.bodies) { ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.boat_gl, nil, boat_matrix(g)) }
    }
    ve.gl3d_env_shadow_end(r)
    if g.gi != nil {
        // the live reflection face of the frame: the world from the probe, culled for its camera
        t0 := time.tick_now()
        ve.world_refl_update(&g.refl, &g.live, g.cam.position)
        if ve.gl3d_refprobe_live_begin(r, &g.env, &g.live) {
            ve.gl3d_world_prepare(&g.gw, &g.ws, &r.camera, 1)
            ve.gl3d_world_draw(r, &g.gw, &g.ws, &g.pbr, &g.env)
            ve.gl3d_refprobe_live_end(r, &g.env, &g.live)
        }
        g.cap_ms = time.duration_milliseconds(time.tick_since(t0))
    }
    ve.gl3d_world_prepare(&g.gw, &g.ws, &g.cam, aspect)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.gl3d_world_draw(r, &g.gw, &g.ws, &g.pbr, &g.env)
    if g.view == "water" || g.view == "underwater" {
        ve.gl3d_pbr_draw_model(r, &g.pbr, &g.boat_gl, nil, boat_matrix(g))
        ve.gl3d_water_draw(r, &g.gwt, &g.ww, &g.env)
        s := ve.water_sample(&g.ww, g.cam.position.x, g.cam.position.z)
        if s.ok && g.cam.position.y < s.height { ve.gl3d_water_underwater(r, &g.gwt, &g.ww, s.body, s.height - g.cam.position.y) }
    } else {
        if g.gi != nil { ve.gl3d_pbr_draw_model(r, &g.pbr, &g.ball_gl, nil, linalg.matrix4_translate_f32(ball_pos(g))) }
        ve.gl3d_pbr_draw_model(r, &g.pbr, &g.marker_gl, nil, linalg.matrix4_translate_f32(g.player + {0, 1.8, 0}) * linalg.matrix4_scale_f32(g.view == "streaming" ? [3]f32{5, 5, 5} : [3]f32{1, 1, 1}))
    }
    draw_hud(g)
    ve.gl3d_end_frame(r)
    g.frames += 1
    if g.mode == .Shot && g.frames >= 60 {
        g.ok = save_ppm(g, r, g.shot)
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
    if g.view == "map" { title = fmt.tprintf("Painted height map: %.0f m across, %.0f to %.0f m", g.desc.heightmap.size.x, g.desc.heightmap.low, g.desc.heightmap.high) }
    if g.view == "water" { title = "Water: shoreline, depth tint, reflections, a floating boat" }
    if g.view == "underwater" { title = "Underwater: tint and fog over the clarity distance, the surface from below" }
    if g.view == "gi" { title = fmt.tprintf("Probe GI over streamed cells at %02d:%02d, reflections that follow the camera", int(g.hour), int((g.hour - f32(int(g.hour))) * 60)) }
    ve.ui_text_scaled(ui, 20 * k, 16 * k, title, ve.UI_HUD_INK, 1.7 * k, ve.UI_HUD_SHADOW)
    w := ve.world_stream_world_pos(&g.ws, g.player)
    ve.ui_text_scaled(ui, 20 * k, 46 * k, fmt.tprintf("player at %.0f, %.0f (world)   local %.0f, %.0f", w.x, w.z, g.player.x, g.player.z), ve.UI_HUD_INK, 1.2 * k, ve.UI_HUD_SHADOW)
    if g.view == "water" || g.view == "underwater" {
        b := &g.bodies.bodies[g.boat.body]
        s := ve.water_sample(&g.ww, b.pos.x, b.pos.z)
        _ = s
        area := 4 * g.boat.half.x * g.boat.half.z
        ve.ui_text_scaled(ui, 20 * k, 70 * k, fmt.tprintf("boat: mean draft %.2f m (%.2f m^3 under, %d / %d columns wet)  heading %.0f deg  speed %.1f m/s  water step %.0f us",
            g.boat.buoy.submerged / area, g.boat.buoy.submerged, g.boat.buoy.in_water, len(g.boat.buoy.columns), math.to_degrees(g.boat.heading), g.boat.speed, g.water_us), ve.UI_HUD_INK, 1.2 * k, ve.UI_HUD_SHADOW)
    } else if g.gi != nil {
        gs := &g.gi.stats
        gr := &g.gi.grid
        ve.ui_text_scaled(ui, 20 * k, 70 * k, fmt.tprintf("probe grid %dx%dx%d every %.0f m (%d probes, %d rays), traced from %d streamed cells (%d tris), bake %.0f ms",
            gr.res.x, gr.res.y, gr.res.z, gr.spacing, ve.r3d_probegrid_count(gr), gr.rays, gs.cells, gs.tris, g.gi_bake_ms), ve.UI_HUD_INK, 1.2 * k, ve.UI_HUD_SHADOW)
        ve.ui_text_scaled(ui, 20 * k, 92 * k, fmt.tprintf("update %.2f ms (%d probes traced, %d pending)  cells relit %d  sun relights %d  reflections: %d moves, %d cubes, capture %.2f ms",
            gs.update_us / 1000, gs.traced, gs.pending_dirty, gs.cell_relights, gs.sun_relights, g.refl.moves, g.live.cubes, g.cap_ms), ve.UI_HUD_INK, 1.2 * k, ve.UI_HUD_SHADOW)
    } else if g.view == "streaming" {
        ve.ui_world_map(ui, &g.ws, {f32(g.r.width) - 520 * k, 14 * k, 400 * k, 520 * k}, k, &g.gw)
    } else {
        gs := &g.gw.stats
        ve.ui_text_scaled(ui, 20 * k, 70 * k, fmt.tprintf("cells drawn %d  chunks %d  LOD %d/%d/%d/%d/%d  props %d full + %d impostor", gs.drawn, gs.chunks,
            gs.chunk_lod[0], gs.chunk_lod[1], gs.chunk_lod[2], gs.chunk_lod[3], gs.chunk_lod[4], gs.near, gs.far), ve.UI_HUD_INK, 1.2 * k, ve.UI_HUD_SHADOW)
    }
}

save_ppm :: proc(g: ^Lab, r: ^ve.GL3D_Renderer, path: string) -> bool {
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
    if g.water_n > 0 {
        fmt.printfln("WORLD water frames=%d step_us avg=%.1f max=%.1f columns=%d", g.water_n, g.water_sum / f64(g.water_n), g.water_max, len(g.boat.buoy.columns))
    }
    return true
}

lab_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Lab)e.user_data
    if g.gi != nil {
        ve.world_gi_destroy(g.gi)
        free(g.gi)
        ve.jobs_destroy(&g.jobs)
        ve.gl3d_refprobe_live_destroy(&g.live)
        ve.gl3d_model_destroy(&g.ball_gl)
        ve.r3d_model_destroy(&g.ball)
    }
    ve.gl3d_water_destroy(&g.gwt)
    ve.water_destroy(&g.ww)
    ve.water_boat_destroy(&g.boat)
    ve.r3d_bodies_destroy(&g.bodies)
    ve.gl3d_model_destroy(&g.boat_gl)
    ve.r3d_model_destroy(&g.boat_m)
    ve.gl3d_world_destroy(&g.gw)
    ve.world_stream_destroy(&g.ws)
    ve.r3d_world_destroy(&g.col)
    ve.world_desc_destroy(&g.desc)
    delete(g.times)
    ve.gl3d_model_destroy(&g.marker_gl)
    ve.r3d_model_destroy(&g.marker)
    ve.ui_destroy(&g.ui)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}

// ---------------------------------------------------------------------------
// The water views

boat_model :: proc(g: ^Lab) {
    part :: proc(m: ^ve.R3D_Model, col: [3]f32, rough: f32, centre, size: [3]f32) {
        mt := ve.r3d_default_material()
        mt.base_color = {col.r, col.g, col.b, 1}
        mt.roughness = rough
        append(&m.materials, mt)
        c := ve.r3d_mesh_cube()
        for &v in c.vertices { v.pos = v.pos * size + centre }
        ve.r3d_model_add_mesh(m, "part", &c, len(m.materials) - 1)
        ve.r3d_mesh_data_destroy(&c)
    }
    // hull 2.4 x 1.2 x 6 (the buoyant box), a deck, a cabin, a mast
    part(&g.boat_m, {0.42, 0.2, 0.1}, 0.7, {0, 0, 0}, {2.4, 1.2, 6})
    part(&g.boat_m, {0.75, 0.66, 0.5}, 0.8, {0, 0.62, 0}, {2.3, 0.06, 5.9})
    part(&g.boat_m, {0.92, 0.92, 0.9}, 0.5, {0, 1.25, -0.8}, {1.6, 1.2, 2.0})
    part(&g.boat_m, {0.15, 0.35, 0.65}, 0.4, {0, 1.9, -0.8}, {1.7, 0.1, 2.1})
    part(&g.boat_m, {0.85, 0.82, 0.75}, 0.6, {0, 3.0, 1.0}, {0.12, 4.2, 0.12})
    g.boat_gl = ve.gl3d_model_upload(&g.boat_m)
}

boat_matrix :: proc(g: ^Lab) -> linalg.Matrix4f32 {
    b := &g.bodies.bodies[g.boat.body]
    return ve.r3d_trs_matrix({t = b.pos, r = b.rot, s = {1, 1, 1}})
}

// The open sea: out from the island's middle along a fixed bearing until the
// ground is 3 m under the sea for 120 m; the shore is the last dry step
// before it, the boat floats 30 m out, its bow along the coast.
water_setup :: proc(g: ^Lab) {
    dir := linalg.normalize([3]f32{0.35, 0, 1})
    g.out_dir = dir
    centre := ve.world_stream_local_pos(&g.ws, {0, 0, 0})
    shore := centre + dir * 1000
    wet := 0
    for step in 0 ..< 1200 {
        q := centre + dir * (1000 + f32(step) * 2)
        h := ve.world_stream_height(&g.ws, q.x, q.z)
        if h < g.desc.water_level - 3 { wet += 1 } else { wet = 0 }
        if h >= g.desc.water_level + 0.3 { shore = q }
        if wet * 2 >= 120 { break }
    }
    g.shore = shore
    // stream the shore in (the prime was at the harbour)
    g.player = shore
    if !ve.world_stream_prime(&g.ws, g.player) { fmt.eprintln("world_lab: prime timed out") }
    g.player = g.ws.focus
    g.shore = g.player
    g.shore.y = ve.world_stream_height(&g.ws, g.shore.x, g.shore.z)
    at := g.shore + dir * 34
    yaw := math.atan2(-dir.z, dir.x) // along the coast
    g.boat = ve.water_boat_make(&g.bodies, {at.x, g.desc.water_level + 0.4, at.z}, yaw)
    // settle on the swell (fixed steps: the same frame every time)
    for _ in 0 ..< 240 { water_frame(g) }
}

water_frame :: proc(g: ^Lab) {
    ve.water_step(&g.ww, STEP)
    ve.water_boat_step(&g.ww, &g.bodies, &g.boat, STEP)
    ve.r3d_bodies_step(&g.bodies, &g.col, STEP)
}

water_camera :: proc(g: ^Lab) {
    b := g.bodies.bodies[g.boat.body].pos
    if g.view == "underwater" {
        // under the boat, a little to the side, looking up at the hull and the surface
        side := linalg.cross(g.out_dir, [3]f32{0, 1, 0})
        from := b + side * 9 - g.out_dir * 4 + {0, -4.5, 0}
        look_at(&g.cam, from, b + {0, -0.5, 0} + g.out_dir * 3)
        return
    }
    from := g.shore - g.out_dir * 10 + {0, 4.5, 0}
    from.y = max(from.y, ve.world_stream_height(&g.ws, from.x, from.z) + 3)
    look_at(&g.cam, from, b + {0, 1, 0})
}

// ---------------------------------------------------------------------------
// The gi view

ball_pos :: proc(g: ^Lab) -> [3]f32 {
    fwd := [3]f32{math.sin(g.heading), 0, -math.cos(g.heading)}
    side := [3]f32{-fwd.z, 0, fwd.x}
    p := g.player + fwd * 4 + side * 3
    p.y = ve.world_stream_height(&g.ws, p.x, p.z) + 1.4
    return p
}

gi_sun :: proc(g: ^Lab) {
    g.r.sun.direction, g.r.sun.color = sun_at(g.hour)
}

gi_setup :: proc(g: ^Lab) {
    gi_sun(g)
    // a chrome ball next to the player shows the reflections
    mt := ve.r3d_default_material()
    mt.base_color = {0.95, 0.95, 0.95, 1}
    mt.metallic, mt.roughness = 1, 0.06
    append(&g.ball.materials, mt)
    sph := ve.r3d_mesh_capsule(1.2, 0.01, 32, 16)
    ve.r3d_model_add_mesh(&g.ball, "ball", &sph, 0)
    ve.r3d_mesh_data_destroy(&sph)
    g.ball_gl = ve.gl3d_model_upload(&g.ball)
    ve.jobs_init(&g.jobs, 4)
    g.gi = new(ve.World_Gi)
    ve.world_gi_init(g.gi, &g.ws, &g.jobs, 4, {128, 32, 128})
    g.gi.grid.budget = 128
    tints := [4][3]f32{{0.07, 0.16, 0.06}, {0.14, 0.24, 0.08}, {0.4, 0.38, 0.35}, {0.12, 0.2, 0.07}}
    for t, i in tints { ve.world_gi_set_prop_albedo(g.gi, i, t) }
    place_camera(g)
    t0 := time.tick_now()
    ve.gl3d_env_update(g.r, &g.env, &g.cam)
    ve.world_gi_bake(g.gi, &g.ws, g.cam.position, g.r.sun.direction, g.r.sun.color,
        ve.gl3d_env_ambient(g.r, &g.env, {0, 1, 0}), ve.gl3d_env_ambient(g.r, &g.env, {0, -1, 0}))
    g.gi_bake_ms = time.duration_milliseconds(time.tick_since(t0))
    g.refl = {half = {70, 30, 70}, lift = 3}
    ve.gl3d_refprobe_live_set_quality(&g.live, 128, 1, &g.env)
}

gi_frame :: proc(g: ^Lab) {
    gi_sun(g)
    ve.world_gi_update(g.gi, &g.ws, g.cam.position, g.r.sun.direction, g.r.sun.color,
        ve.gl3d_env_ambient(g.r, &g.env, {0, 1, 0}), ve.gl3d_env_ambient(g.r, &g.env, {0, -1, 0}))
    ve.gl3d_env_set_probe_grid(&g.env, &g.gi.grid)
    ve.gl3d_env_upload_uniforms(&g.env)
}
