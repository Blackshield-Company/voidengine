package templar_valley

// --scene-frame NAME PATH [--backend gl|vk]: one of the look shots (LOOK_SHOTS)
// as a PNG with the post passes off, on OpenGL or Vulkan: the Vulkan port's
// M2 acceptance scenes (docs/VULKAN-PORT.md, `make vk-scenes`). OpenGL draws
// the game's own frame (draw_world); Vulkan queues the same instances, casters
// and characters into a VK3D_World (scene_vk_frame). Off on both backends,
// because Vulkan has no port of them yet: the baked impostor level of the
// scanned trees, the chapel.

import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:slice"
import gl "vendor:OpenGL"
import "core:time"
import ve "../../src/core"

SCENE_BENCH_WARMUP :: 60
SCENE_FRAMES :: 12 // frames drawn before the capture, on both backends (LOD hysteresis, the Vulkan ring's growth)

SCENE_HISTORY_AT :: 4 // both backends start their TAA history here: Vulkan's first frames are incomplete while its ring grows

// After the arguments: pick the shot and switch off what the port lacks.
scene_setup :: proc(g: ^Game, vulkan: bool) {
    idx := -1
    for s, i in LOOK_SHOTS { if s.name == g.scene_name { idx = i } }
    if idx < 0 {
        fmt.eprintfln("templar_valley: --scene-frame: no look shot named %q", g.scene_name)
        os.exit(2)
    }
    g.look_shots = LOOK_SHOTS[idx:idx + 1]
    g.scene_on, g.use_vk, g.deterministic = true, vulkan, true
    look := g.preset
    g.preset = empty_frame_look(look)
    if g.scene_post { // --scene-post: the look's own post passes, fog, clouds and TAA (no grain: its noise differs per compiler)
        g.preset.auto_exposure = look.auto_exposure
        g.preset.env.vol_density, g.preset.env.cloud_coverage = look.env.vol_density, look.env.cloud_coverage
        if g.wet { g.preset.env.wetness = 0.9 }
        g.preset.env.ssr, g.preset.env.gi = look.env.ssr, look.env.gi // from --quality high and epic on
        g.preset.ssao_strength, g.preset.contact_strength = look.ssao_strength, look.contact_strength
    }
    g.no_motion, g.no_church, g.no_stagger = true, true, true
    g.render_scale, g.ssaa, g.hud = 1, 1, false
}

// OpenGL: the post passes the Vulkan composite does not have.
scene_gl_post_off :: proc(g: ^Game) {
    g.r.grain = 0
    if g.scene_post { ve.gl3d_set_taa(g.r, true); return }
    g.r.bloom = false
    g.r.fxaa = false
    ve.gl3d_set_taa(g.r, false)
}

scene_vk_init :: proc(g: ^Game, e: ^ve.Engine) {
    g.vkr = ve.vk3d_init(e.window, e.config.width, e.config.height, "")
    if g.vkr != nil { g.vkr.rt_shadows, g.vkr.rt_reflections = g.rt_shadows, g.rt_reflections }
    if g.vkr != nil { g.vkw = ve.vk3d_world_init(g.vkr, int(ve.r3d_quality_settings(g.quality).shadow_res)) }
    if g.vkw == nil {
        fmt.eprintln("templar_valley: the Vulkan renderer could not start")
        os.exit(1)
    }
    if !g.no_ibl && !ve.vk3d_world_load_hdri(g.vkw, HDRI_PATH, g.preset.sun_direction) {
        fmt.eprintln("templar_valley: no HDRI (tools/fetch_assets.py); analytic sky probe only")
    }
    g.vkw.stagger.on = !g.no_stagger
    g.pbr.detail_normal = ve.r3d_quality_settings(g.quality).detail_normal
    g.vkw.pbr.detail_normal = g.pbr.detail_normal
    g.pbr.parallax = g.no_model_pom ? 0 : ve.r3d_quality_settings(g.quality).parallax
    g.vkw.pbr.parallax = g.pbr.parallax
}

scene_vk_look :: proc(g: ^Game) {
    ve.vk3d_world_look_apply(g.vkw, g.preset, g.quality)
    g.vkw.grain = 0 // as scene_gl_post_off
    g.vkw.taa = g.scene_post
    if !g.scene_post { g.vkw.bloom, g.vkw.fxaa = false, false }
    if g.no_atmo { g.vkw.env.atmo_blend = 0 }
}

scene_vk_terrain :: proc(g: ^Game) {
    ok: bool
    g.vk_ter, ok = ve.vk3d_terrain_init(g.vkr, &g.ter)
    if !ok { os.exit(1) }
}

terrain_set_layers :: proc(g: ^Game, albedo, normal, orm: []u8, size: int) {
    if g.use_vk {
        if !ve.vk3d_terrain_set_layers(g.vkr, &g.vk_ter, albedo, normal, orm, size, size, 4) { os.exit(1) }
        return
    }
    ve.gl3d_terrain_set_layers(&g.gter, albedo, normal, orm, size, size, 4)
}

lights_clear :: proc(g: ^Game) {
    if g.use_vk { ve.vk3d_world_lights_clear(g.vkw) } else { ve.gl3d_env_lights_clear(&g.env) }
}

light_add :: proc(g: ^Game, l: ve.R3D_Point_Light) {
    if g.use_vk { ve.vk3d_world_light_add(g.vkw, l) } else { ve.gl3d_env_light_add(&g.env, l) }
}

// --scene-bench N: N frames of the shot as fast as they go, CPU and GPU work
// both done before the clock stops. After a warm-up that fills the histories
// and grows the buffers.
scene_bench :: proc(g: ^Game) {
    frame :: proc(g: ^Game) { if g.use_vk { scene_vk_frame(g, false) } else { draw_world(g) } }
    drain :: proc(g: ^Game) { if g.use_vk { ve.vk3d_wait_idle(g.vkr) } else { gl.Finish() } }
    if g.use_vk { g.vkw.gputime.on = g.scene_gpu_time }
    for _ in 0 ..< SCENE_BENCH_WARMUP { frame(g); free_all(context.temp_allocator) }
    drain(g)
    if g.use_vk { ve.vk3d_gputime_reset(g.vkw) }
    t0 := time.tick_now()
    for _ in 0 ..< g.scene_bench { frame(g); free_all(context.temp_allocator) }
    submitted := time.duration_milliseconds(time.tick_since(t0))
    drain(g)
    total := time.duration_milliseconds(time.tick_since(t0))
    n := f64(g.scene_bench)
    fmt.printfln("templar_valley: scene bench %s %s: %.3f ms a frame (%.3f ms until the last submit), %d frames", g.scene_name, g.use_vk ? "vk" : "gl", total / n, submitted / n, g.scene_bench)
    if g.use_vk { ve.vk3d_gputime_print(g.vkw) }
}

// The shot: SCENE_FRAMES frames of the settled pose, the last one captured.
scene_draw :: proc(g: ^Game) -> bool {
    if g.scene_bench > 0 { scene_bench(g) }
    if !g.use_vk {
        // composite offscreen, as Vulkan does: drivers draw the window's rows upside down, which gives the
        // composite's dFdx and dFdy the other row of each 2x2 block, and contact shadows other normals at edges
        if g.scene_post { ve.gl3d_set_present(g.r, g.r.width, g.r.height + 1) }
        for i in 0 ..< SCENE_FRAMES {
            if i == SCENE_HISTORY_AT { ve.gl3d_taa_reset(g.r) }
            if i == SCENE_FRAMES - 1 { ve.gl3d_exposure_reset(g.r) } // adaptation follows real time: the shot meters afresh
            draw_world(g)
        }
        return true
    }
    drawn := 0
    for _ in 0 ..< SCENE_FRAMES * 4 {
        if drawn == SCENE_HISTORY_AT { ve.vk3d_world_taa_reset(g.vkw) }
        if scene_vk_frame(g, drawn == SCENE_FRAMES - 1) { drawn += 1 } // false: the swapchain was rebuilt
        if drawn == SCENE_FRAMES { return true }
    }
    return false
}

scene_save :: proc(g: ^Game) -> bool {
    if !g.use_vk { return save_png(g, g.scene_path) }
    pixels, w, h, ok := ve.vk3d_capture_take(g.vkr)
    if ok { ok = empty_frame_save(pixels, w, h, false, g.scene_path) }
    if g.vkw.rt.check && !ve.vk3d_rt_check_print(g.vkw) { ok = false }
    fmt.printfln("templar_valley: decals drawn: %d", g.vkw.decals.drawn)
    fmt.printfln("templar_valley: GPU cull: %d of %d instances drawn", g.vkw.cull.stats_survived, g.vkw.cull.stats_submitted)
    if g.gpu_meshlets { fmt.printfln("templar_valley: GPU meshlets: %d draws (merged runs) for %d instance meshlets", g.vkw.cull.stats_mesh_survived, g.vkw.cull.stats_mesh_submitted) }
    return ok
}

// draw_world on Vulkan: the same lists, queued per pass.
scene_vk_frame :: proc(g: ^Game, capture: bool) -> bool {
    w, r := g.vkw, g.vkr
    ID :: linalg.MATRIX4F32_IDENTITY
    cam := &g.cam
    aspect := f32(r.width) / f32(max(r.height, 1))
    fr := ve.r3d_frustum_from_matrix(ve.r3d_camera_view_proj(cam, aspect, false), true)
    update_grass(g, ground_pos(g, g.pos))
    g.pbr.wind_time = 1.7 // the deterministic phase (draw_world)
    w.pbr.wind_time = g.pbr.wind_time
    clear(&g.of.faded)
    eye := cam.position
    gather_instances(g, &fr, eye)
    update_torches(g, eye)
    w.camera = cam^
    point_shadows := ve.vk3d_world_prepare(w)
    hm := horse_matrix(g)
    rm := rider_matrix(g)
    char_lods(g, eye, hm, rm)
    w.pbr.push = {}
    if !g.no_push {
        if horse_visible(g) { w.pbr.push[0] = {hm[3].x, hm[3].y, hm[3].z, 1.6} }
        w.pbr.push[1] = {rm[3].x, rm[3].y, rm[3].z, 0.7}
    }
    horse, king := g.assets[g.horse], g.assets[g.king]
    if len(g.shadow_lists) != len(g.assets) * (LOD_MAX + 1) { resize(&g.shadow_lists, len(g.assets) * (LOD_MAX + 1)) }

    // the lists are reused per map, so each queued one is copied for the frame
    queue_lists :: proc(g: ^Game, cascade, slot, face: int) {
        for ai in 0 ..< len(g.assets) {
            if ai == g.king || ai == g.horse { continue }
            a := g.assets[ai]
            for lev in 0 ..= a.lods {
                list := g.shadow_lists[ai * (LOD_MAX + 1) + lev][:]
                if len(list) == 0 { continue }
                a.vk.lod = u8(lev)
                ve.vk3d_world_draw_caster(g.vkw, &a.vk, &a.pose, linalg.MATRIX4F32_IDENTITY, slice.clone(list, context.temp_allocator), cascade, slot, face)
            }
            a.vk.lod = 0
        }
    }

    // the local lights' cube maps (draw_point_shadows)
    for slot in 0 ..< point_shadows {
        _, lp, lr := ve.vk3d_world_point_shadow_face(w, slot, 0)
        Caster :: struct { asset: int, lod: int, mat: linalg.Matrix4f32, center: [3]f32, radius: f32 }
        casters := make([dynamic]Caster, 0, 256, context.temp_allocator)
        for &cell in g.cells {
            if len(cell.props) == 0 || aabb_distance(lp, cell.bmin, cell.bmax) > lr { continue }
            for pi in cell.props {
                p := &g.props[pi]
                if linalg.length(p.center - lp) - p.radius > lr { continue }
                a := g.assets[p.asset]
                append(&casters, Caster{p.asset, min(int(prop_lod(g, p, eye)) + 1, a.lods), p.mat, p.center, p.radius})
            }
        }
        chars := linalg.length(ground_pos(g, g.pos) - lp) < lr + 3
        for face in 0 ..< 6 {
            vp, _, _ := ve.vk3d_world_point_shadow_face(w, slot, face)
            lf := ve.r3d_frustum_from_matrix(vp, true)
            for &l in g.shadow_lists { clear(&l) }
            for c in casters {
                if ve.r3d_frustum_sphere(&lf, c.center, c.radius) { append(&g.shadow_lists[c.asset * (LOD_MAX + 1) + c.lod], c.mat) }
            }
            queue_lists(g, -1, slot, face)
            if chars {
                if horse_visible(g) { ve.vk3d_world_draw_caster(w, &horse.vk, &g.horse_pose, hm, nil, -1, slot, face) }
                ve.vk3d_world_draw_caster(w, &king.vk, &g.king_pose, rm, nil, -1, slot, face)
            }
        }
    }

    // the sun's cascades
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.vk3d_world_cascade_due(w, c) { continue }
        lf := ve.r3d_frustum_from_matrix(w.csm.light_vp[c], true)
        cascade_casters(g, &lf, w.csm.splits[c + 1] + 40, c, eye)
        queue_lists(g, c, 0, 0)
        if horse_visible(g) { ve.vk3d_world_draw_caster(w, &horse.vk, &g.horse_pose, hm, nil, c) }
        ve.vk3d_world_draw_caster(w, &king.vk, &g.king_pose, rm, nil, c)
    }

    // the main view: ground, props, horse and rider
    vt, gt := &g.vk_ter, &g.gter
    vt.uv_scale, vt.layer_tint, vt.macro, vt.normal_strength = gt.uv_scale, gt.layer_tint, gt.macro, gt.normal_strength
    vt.detail_normal, vt.pom_depth, vt.cliff_layer, vt.cliff_slope = gt.detail_normal, gt.pom_depth, gt.cliff_layer, gt.cliff_slope
    ve.vk3d_world_draw_terrain(w, vt, &g.ter)
    w.gpu_cull, w.cull.stats, w.hiz.enabled = g.gpu_cull, g.scene_bench == 0, g.gpu_cull // --gpu-cull: frustum and Hi-Z
    w.cull.meshlets = g.gpu_meshlets
    w.ddgi.on = g.rt_gi
    w.rt.on, w.rt.check = g.rt_check, g.rt_check && g.scene_bench == 0
    props_build_meshlets(g)
    w.depth_prepass = !g.no_prepass && g.quality != .Low
    for ai in 0 ..< len(g.assets) {
        if ai == g.king || ai == g.horse { continue }
        a := g.assets[ai]
        for lev in 0 ..= a.lods {
            list := asset_list(a, u8(lev))[:]
            if len(list) == 0 { continue }
            if lev == a.lods && a.vk_oct.albedo.view != 0 { // octahedral billboards draw their own way
                ve.vk3d_world_draw_octimp(w, &a.vk_oct, list)
                continue
            }
            a.vk.lod = u8(lev)
            ve.vk3d_world_draw_main(w, &a.vk, &a.pose, ID, list)
        }
        a.vk.lod = 0
    }
    submit_decals(g, nil, eye) // on the ground and walls; the characters come after
    if horse_visible(g) { ve.vk3d_world_draw_main(w, &horse.vk, &g.horse_pose, hm, nil, true) }
    ve.vk3d_world_draw_main(w, &king.vk, &g.king_pose, rm, nil, true)
    if capture { ve.vk3d_capture_request(r); ve.vk3d_world_exposure_reset(w) }
    return ve.vk3d_world_frame(w)
}

scene_vk_shutdown :: proc(g: ^Game) {
    for a in g.assets { ve.vk3d_octimp_destroy(g.vkr, &a.vk_oct) }
    for a in g.assets { ve.vk3d_model_destroy(g.vkr, &a.vk) }
    ve.vk3d_terrain_destroy(g.vkr, &g.vk_ter)
    ve.vk3d_world_shutdown(g.vkw)
    errors, warnings := ve.vk3d_validation_counts(g.vkr)
    if ve.vk3d_validation_enabled(g.vkr) {
        fmt.printfln("templar_valley: Vulkan validation: %d errors, %d warnings", errors, warnings)
        if errors > 0 || warnings > 0 { g.exit_code = 1 }
    }
    ve.vk3d_shutdown(g.vkr)
}
