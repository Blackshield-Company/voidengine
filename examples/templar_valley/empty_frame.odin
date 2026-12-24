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
// The passes Vulkan does not have yet are off on both sides:
// clouds, bloom, auto exposure, TAA, FXAA, SSAO, contact shadows, grain.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import SDL "vendor:sdl2"
import IMG "vendor:sdl2/image"
import ve "../../src/core"

EMPTY_FRAME_SHOT_AT :: 12 // frames drawn before the capture
EMPTY_FRAME_LIVE_AT :: 4  // the frame the live reflection probe starts capturing

Empty_Frame :: struct {
    vulkan:  bool,
    post_on: bool, // --frame-post: bloom, FXAA, SSAO, contact shadows and auto exposure
    taa_on:  bool, // --frame-taa: TAA with a drifting camera, moving shapes and swaying posts
    upscale: int, // --frame-upscale: 1 spatial, 2 temporal, from two thirds of the size
    cine_on: bool, // --frame-cine: depth of field, motion blur, flare and chromatic aberration
    cam0:    ve.R3D_Camera, // where the camera starts
    model_at: matrix[4, 4]f32,
    figure_at0: matrix[4, 4]f32,
    model_track, figure_track: ve.R3D_Motion_Track,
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
    posts:    [12]matrix[4, 4]f32, // seven in view, five behind the camera (the GPU cull drops those)
    gl_post:  ve.GL3D_Model,
    vk_post:  ve.VK3D_Model,
    pane:     ve.R3D_Model, // a sheet of tinted glass, drawn last: an alpha-blended material
    gl_pane:  ve.GL3D_Model,
    vk_pane:  ve.VK3D_Model,
    // --skin-frame
    skin:      bool,
    figure:    ve.R3D_Model,
    pose:      ve.R3D_Model_Pose,
    figure_at: matrix[4, 4]f32,
    gl_figure: ve.GL3D_Model,
    vk_figure: ve.VK3D_Model,
    // --terrain-frame
    terrain: bool,
    hf:      ve.R3D_Heightfield,
    ter:     ve.R3D_Terrain,
    gl_ter:  ve.GL3D_Terrain,
    vk_ter:  ve.VK3D_Terrain,
    grid:    ve.R3D_Probe_Grid, // the scenes with shapes: a probe grid filled by formula
    gl_culled: [2]int, // instances the GPU cull kept, and was given (OpenGL)
    gl_live: ve.GL3D_Refprobe_Live, // ... and a live reflection probe in slot 0 (the baked one sits in slot 1), a face a frame
}

// Two small baked-style volumes around the shapes, filled by formula so both
// backends get the same bytes: the sky dims toward the slab's middle, and a
// warm bounce glows off the red cube. Placed with the shapes' own matrix, so
// the volume is rotated in the world.
empty_frame_volumes :: proc() -> (sv: ve.R3D_Sky_Vis, irr: ve.R3D_Irradiance_Volume) {
    RES :: [3]int{14, 6, 14}
    origin := [3]f32{-7, -1, -7}
    n := RES.x * RES.y * RES.z
    sv = {res = RES, voxel = 1, origin = origin, data = make([]u8, n * 4)}
    irr = {res = RES, voxel = 1, origin = origin}
    for c in 0 ..< 3 { irr.data[c] = make([]f32, n * 4) }
    warm := [3]f32{0.9, 0.28, 0.16}
    for k in 0 ..< RES.z {
        for j in 0 ..< RES.y {
            for i in 0 ..< RES.x {
                p := origin + [3]f32{f32(i) + 0.5, f32(j) + 0.5, f32(k) + 0.5}
                at := (k * RES.y + j) * RES.x + i
                open := math.smoothstep(f32(1.5), f32(6.5), math.sqrt(p.x * p.x + p.z * p.z)) // 0 at the middle
                vis := math.lerp(f32(0.45), f32(1), max(open, math.smoothstep(f32(1), f32(4), p.y)))
                sv.data[at * 4 + 0] = u8(255 * vis)
                sv.data[at * 4 + 1] = 128
                sv.data[at * 4 + 2] = u8(128 + 60 * (1 - vis)) // the open sky is overhead
                sv.data[at * 4 + 3] = 128
                d := p - [3]f32{-2.2, 0.8, 0}
                glow := 0.6 / (1 + linalg.dot(d, d))
                away := linalg.normalize0(d)
                for c in 0 ..< 3 {
                    irr.data[c][at * 4 + 0] = warm[c] * glow
                    irr.data[c][at * 4 + 1] = -warm[c] * glow * 0.5 * away.x // brighter facing the cube
                    irr.data[c][at * 4 + 2] = -warm[c] * glow * 0.5 * away.y
                    irr.data[c][at * 4 + 3] = -warm[c] * glow * 0.5 * away.z
                }
            }
        }
    }
    return
}

// A reflection probe filled by formula: a room of coloured walls around the
// shapes, open to the sky above (coverage 0 there, so the sky shows through).
empty_frame_probe :: proc() -> (p: ve.R3D_Reflection_Probe) {
    N :: 32
    p = {size = N, center = {0, 1.2, 0}, box_min = {-5, -0.5, -5}, box_max = {5, 4, 5}}
    for f in 0 ..< 6 {
        p.data[f] = make([]f32, N * N * 4)
        for t in 0 ..< N {
            for s in 0 ..< N {
                d := linalg.normalize0(ve.r3d_cube_dir(f, (f32(s) + 0.5) / N, (f32(t) + 0.5) / N))
                wall := [3]f32{0.9, 0.5, 0.2} * max(d.x, 0) + [3]f32{0.2, 0.6, 0.9} * max(-d.x, 0) + [3]f32{0.3, 0.8, 0.3} * abs(d.z)
                stripe: f32 = math.sin(d.y * 24) > 0 ? 1.0 : 0.45
                px := p.data[f][(t * N + s) * 4:]
                px[0], px[1], px[2] = wall.x * stripe, wall.y * stripe, wall.z * stripe
                px[3] = 1 - math.smoothstep(f32(0.35), f32(0.7), d.y)
            }
        }
    }
    return
}

// A probe grid around the shapes, filled by formula: cool light from one
// side, warm from the other, brighter from above, and every probe sees about
// three metres. `filtered`: the cheap layout without the visibility test.
empty_frame_grid :: proc(g: ^ve.R3D_Probe_Grid, centre: [3]f32, filtered: bool) {
    ve.r3d_probegrid_init(g, centre + {-6, -0.5, -6}, centre + {6, 3.5, 6}, 2)
    g.no_visibility = filtered
    for &p, id in g.probes {
        c := ve.r3d_probegrid_cell(g, id)
        t := f32(c.x) / f32(max(g.res.x - 1, 1))
        col := linalg.lerp([3]f32{0.10, 0.22, 0.55}, [3]f32{0.55, 0.30, 0.10}, t)
        for ch in 0 ..< 3 {
            p.sh[ch] = {col[ch] * 1.4, col[ch] * (t - 0.5) * 0.6, col[ch] * 0.5, 0}
        }
        for &v in p.vis { v = {3, 9.6} }
        g.state[id] = ve.R3D_PROBE_HAS_DATA | ve.R3D_PROBE_TRACED
    }
    // one probe inside the cube: skipped by the shader
    g.state[ve.r3d_probegrid_index(g, g.res.x / 2 - 1, 0, g.res.z / 2)] |= ve.R3D_PROBE_INSIDE
    g.version = 1
}

EMPTY_FRAME_LAYERS :: 3
EMPTY_FRAME_LAYER_SIZE :: 256
EMPTY_FRAME_SPLAT :: 64

// --terrain-frame: rolling ground around the shapes, flat under the slab, in
// three layers (dirt and grass, rock on the slopes, flagstones near the slab).
// Returns the layer images back to back and the splat map; the caller frees them.
empty_frame_terrain :: proc(s: ^Empty_Frame) -> (albedo, normal, orm, splat: []u8, origin: [2]f32, extent: f32, ok: bool) {
    SIZE :: 129
    centre := s.at[3].xyz
    s.hf = ve.r3d_heightfield_make(SIZE, 1, {centre.x - 64, centre.z - 64})
    height :: proc(x, z, base: f32) -> f32 {
        d := math.sqrt(x * x + z * z)
        rise := math.smoothstep(f32(8), f32(26), d)
        hills := 3.2 * math.sin(x * 0.11 + 0.7) * math.cos(z * 0.09) + 1.4 * math.sin(x * 0.31 + z * 0.23) + 0.05 * d
        return base - 0.5 + rise * (hills + 1.5)
    }
    for j in 0 ..< SIZE {
        for i in 0 ..< SIZE {
            s.hf.heights[j * SIZE + i] = height(f32(i) - 64, f32(j) - 64, centre.y)
        }
    }
    if !ve.r3d_terrain_init(&s.ter, &s.hf, 32, 20) { return }
    kinds := [EMPTY_FRAME_LAYERS]ve.R3D_Surface_Kind{.Ground, .Rock, .Flagstones}
    tints := [EMPTY_FRAME_LAYERS][3]f32{{0.42, 0.44, 0.30}, {0.50, 0.48, 0.45}, {0.60, 0.58, 0.54}}
    n := EMPTY_FRAME_LAYER_SIZE * EMPTY_FRAME_LAYER_SIZE * 4
    albedo = make([]u8, n * EMPTY_FRAME_LAYERS)
    normal = make([]u8, n * EMPTY_FRAME_LAYERS)
    orm = make([]u8, n * EMPTY_FRAME_LAYERS)
    for k, i in kinds {
        a, nr, o := ve.r3d_surface_images(k, EMPTY_FRAME_LAYER_SIZE, u32(11 + i), tints[i])
        copy(albedo[i * n:], a); copy(normal[i * n:], nr); copy(orm[i * n:], o)
        delete(a); delete(nr); delete(o)
    }
    splat = make([]u8, EMPTY_FRAME_SPLAT * EMPTY_FRAME_SPLAT * 4)
    extent = ve.r3d_hf_extent(&s.hf)
    for j in 0 ..< EMPTY_FRAME_SPLAT {
        for i in 0 ..< EMPTY_FRAME_SPLAT {
            x := s.hf.origin[0] + (f32(i) + 0.5) / EMPTY_FRAME_SPLAT * extent
            z := s.hf.origin[1] + (f32(j) + 0.5) / EMPTY_FRAME_SPLAT * extent
            d := math.sqrt((x - centre.x) * (x - centre.x) + (z - centre.z) * (z - centre.z))
            stone := 1 - math.smoothstep(f32(7), f32(13), d)
            rock := math.smoothstep(f32(8), f32(22), ve.r3d_hf_slope_deg(&s.hf, x, z)) * (1 - stone)
            px := splat[(j * EMPTY_FRAME_SPLAT + i) * 4:]
            px[0] = u8(255 * (1 - stone) * (1 - rock))
            px[1] = u8(255 * rock)
            px[2] = u8(255 * stone)
            px[3] = 0
        }
    }
    return albedo, normal, orm, splat, s.hf.origin, extent, true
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
    s.figure_at0 = s.figure_at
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
    // two blend shapes on the capsule, drawn at their default weights: a
    // swollen middle and a lean to one side
    {
        cp := &m.prims[len(m.prims) - 1]
        bulge := make([][3]f32, len(cp.vertices), context.temp_allocator)
        lean := make([][3]f32, len(cp.vertices), context.temp_allocator)
        tilt := make([][3]f32, len(cp.vertices), context.temp_allocator)
        for v, i in cp.vertices {
            up := v.pos.y - 1.3
            out := [3]f32{v.pos.x - 1.8, 0, v.pos.z}
            bulge[i] = out * (0.5 * max(1 - up * up, 0))
            lean[i] = {0.35 * (up + 1.3) * (up + 1.3) * 0.3, 0, 0}
            tilt[i] = {-0.25 * (up + 1.3), 0, 0} // the surface turns with the lean
        }
        bi := ve.r3d_morph_add_target(cp, "bulge", bulge)
        li := ve.r3d_morph_add_target(cp, "lean", lean, tilt)
        cp.weights[bi], cp.weights[li] = 0.8, 0.6
    }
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
    if s.taa_on { s.post.materials[0].wind, s.post.materials[0].wind_height = 0.15, 1.1 }
    glass := ve.r3d_mesh_cube()
    place(&glass, {2.2, 1.3, 0.06}, {-0.3, 0.65, 1.9})
    gm := mat(&s.pane, {0.35, 0.85, 0.65, 0.45}, 0, 0.15)
    s.pane.materials[gm].alpha_mode = .Blend
    ve.r3d_model_add_mesh(&s.pane, "glass", &glass, gm)
    ve.r3d_mesh_data_destroy(&glass)
    ve.r3d_mesh_data_destroy(&post)
    for &m, i in s.posts {
        m = s.at * linalg.matrix4_translate_f32({f32(i) * 1.1 - 3.3, 0, -3.0}) * linalg.matrix4_rotate_f32(f32(i) * 0.4, {0, 1, 0})
        if i >= 7 {
            back := s.cam.position - forward * (14 + f32(i - 7) * 2)
            m = linalg.matrix4_translate_f32({back.x, s.at[3].y, back.z})
        }
    }
}

// What both backends draw: the look without the passes listed above.
empty_frame_look :: proc(look: ve.R3D_Look) -> ve.R3D_Look {
    l := look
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
    s.cam0 = s.cam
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
        if !s.post_on { s.world.bloom, s.world.fxaa, s.world.grain = false, false, 0 }
        s.world.taa = s.taa_on
        if s.upscale > 0 { ve.vk3d_world_set_upscale(s.world, ve.R3D_UPSCALE_QUALITY, EMPTY_FRAME_SHARPNESS, s.upscale == 2) }
        if s.cine_on { ve.vk3d_world_set_cinematic(s.world, EMPTY_FRAME_CINE) }
        s.world.shadows = s.mesh
        s.world.depth_prepass = s.skin // the figure scene draws depth first
        s.world.gpu_cull, s.world.cull.stats = true, true
        s.world.stagger.on = s.terrain // the far cascade every other frame: the shot's frame reuses the one before
        if s.mesh {
            empty_frame_scene(s)
            sky := empty_frame_hdri()
            ok := ve.vk3d_world_set_hdri(s.world, &sky, s.look.sun_direction)
            ve.r3d_hdr_destroy(&sky)
            s.world.env.ibl_blend = 0.75
            for l in empty_frame_lights(s.at[3].xyz) { ve.vk3d_world_light_add(s.world, l) }
            {
                sv, irr := empty_frame_volumes()
                ok = ve.vk3d_world_set_sky_vis(s.world, &sv, s.at) && ve.vk3d_world_set_irradiance(s.world, &irr, s.at) && ok
                empty_frame_grid(&s.grid, s.at[3].xyz, s.terrain)
                ve.vk3d_world_set_probe_grid(s.world, &s.grid, 0.6)
                lc := s.at[3].xyz + {0.4, 1.2, 0.6}
                ve.vk3d_world_live_probe_add(s.world, 0, lc, lc - {4, 1.7, 4}, lc + {4, 3, 4})
                probe := empty_frame_probe()
                ok = ve.vk3d_world_set_reflection_probe(s.world, 1, &probe, s.at, 0.5) && ok
                ve.r3d_refprobe_destroy(&probe)
                ve.r3d_skyvis_destroy(&sv)
                ve.r3d_irradiance_destroy(&irr)
            }
            if !ok { s.code = 1; e.running = false; return }
            s.vk_model, ok = ve.vk3d_model_upload(s.vk, &s.model)
            if ok { s.vk_post, ok = ve.vk3d_model_upload(s.vk, &s.post) }
            if ok { s.vk_pane, ok = ve.vk3d_model_upload(s.vk, &s.pane) }
            if ok && s.skin {
                ve.gl3d_tex_compression = true // the figure's textures go up as BC7 / BC5 on both backends
                ok = empty_frame_figure(s)
                if ok { s.vk_figure, ok = ve.vk3d_model_upload(s.vk, &s.figure) }
            }
            if ok && s.terrain {
                albedo, normal, orm, splat, origin, extent, made := empty_frame_terrain(s)
                defer { delete(albedo); delete(normal); delete(orm); delete(splat) }
                ok = made
                if ok { s.vk_ter, ok = ve.vk3d_terrain_init(s.vk, &s.ter) }
                if ok { ok = ve.vk3d_terrain_set_layers(s.vk, &s.vk_ter, albedo, normal, orm, EMPTY_FRAME_LAYER_SIZE, EMPTY_FRAME_LAYER_SIZE, EMPTY_FRAME_LAYERS) }
                if ok { ok = ve.vk3d_terrain_set_splat(s.vk, &s.vk_ter, splat, EMPTY_FRAME_SPLAT, EMPTY_FRAME_SPLAT, origin, {extent, extent}) }
                s.vk_ter.cliff_layer, s.vk_ter.detail_normal, s.vk_ter.pom_depth = 2, 0.5, 0.04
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
    s.env.stagger.on = s.terrain
    if !s.post_on { s.gl.bloom, s.gl.fxaa, s.gl.grain = false, false, 0 }
    ve.gl3d_set_taa(s.gl, s.taa_on)
    if s.upscale > 0 {
        w, h := e.config.width, e.config.height
        ve.gl3d_resize(s.gl, i32(math.round(f32(w) * ve.R3D_UPSCALE_QUALITY)), i32(math.round(f32(h) * ve.R3D_UPSCALE_QUALITY)))
        ve.gl3d_set_upscale(s.gl, w, h, EMPTY_FRAME_SHARPNESS)
        ve.gl3d_set_upscale_temporal(s.gl, s.upscale == 2)
    }
    if s.cine_on { ve.gl3d_set_cinematic(s.gl, EMPTY_FRAME_CINE) }
    if s.mesh {
        empty_frame_scene(s)
        sky := empty_frame_hdri()
        ok := ve.gl3d_env_set_hdri(s.gl, &s.env, &sky, s.look.sun_direction)
        ve.r3d_hdr_destroy(&sky)
        s.env.settings.ibl_blend = 0.75
        for l in empty_frame_lights(s.at[3].xyz) { ve.gl3d_env_light_add(&s.env, l) }
        {
            sv, irr := empty_frame_volumes()
            ve.gl3d_env_set_sky_vis(&s.env, &sv, s.at)
            ve.gl3d_env_set_irradiance(&s.env, &irr, s.at)
            empty_frame_grid(&s.grid, s.at[3].xyz, s.terrain)
            ok = ve.gl3d_env_set_probe_grid(&s.env, &s.grid, 0.6) && ok
            lc := s.at[3].xyz + {0.4, 1.2, 0.6}
            ve.gl3d_refprobe_live_add(&s.gl_live, 0, lc, lc - {4, 1.7, 4}, lc + {4, 3, 4})
            probe := empty_frame_probe()
            ok = ve.gl3d_env_set_reflection_probe(s.gl, &s.env, 1, &probe, s.at, 0.5) && ok
            ve.r3d_refprobe_destroy(&probe)
            ve.r3d_skyvis_destroy(&sv)
            ve.r3d_irradiance_destroy(&irr)
        }
        if !ok { s.code = 1; e.running = false; return }
        s.gl_pbr, ok = ve.gl3d_pbr_init()
        if !ok { s.code = 1; e.running = false; return }
        s.gl_model = ve.gl3d_model_upload(&s.model)
        s.gl_post = ve.gl3d_model_upload(&s.post)
        s.gl_pane = ve.gl3d_model_upload(&s.pane)
        ve.gl3d_model_enable_instancing(&s.gl_pbr, &s.gl_post)
        if s.skin {
            ve.gl3d_tex_compression = true
            if !empty_frame_figure(s) { s.code = 1; e.running = false; return }
            s.gl_figure = ve.gl3d_model_upload(&s.figure)
        }
        ve.gl3d_pbr_use_env(&s.gl_pbr, &s.env)
        if s.terrain {
            albedo, normal, orm, splat, origin, extent, made := empty_frame_terrain(s)
            defer { delete(albedo); delete(normal); delete(orm); delete(splat) }
            if !made || !ve.gl3d_terrain_init(&s.gl_ter, &s.ter) { s.code = 1; e.running = false; return }
            ve.gl3d_terrain_set_layers(&s.gl_ter, albedo, normal, orm, EMPTY_FRAME_LAYER_SIZE, EMPTY_FRAME_LAYER_SIZE, EMPTY_FRAME_LAYERS)
            ve.gl3d_terrain_set_splat(&s.gl_ter, splat, EMPTY_FRAME_SPLAT, EMPTY_FRAME_SPLAT, origin, {extent, extent})
            s.gl_ter.cliff_layer, s.gl_ter.detail_normal, s.gl_ter.pom_depth = 2, 0.5, 0.04
        }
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

// Stops: next to no sharpening. At full strength it multiplies the backends'
// one-step rounding differences by up to four.
EMPTY_FRAME_SHARPNESS :: f32(6)

// Focused on the far edge of the slab, so the front and the sky are soft.
EMPTY_FRAME_CINE :: ve.R3D_Cinematic{enabled = true, focus_distance = 11, f_stop = 1.4, focal_mm = 85, shutter = 0.5, chromatic = 2, flare = 0.4}

// Where everything is on this frame: still, or for --frame-taa on the move.
empty_frame_move :: proc(s: ^Empty_Frame) {
    s.model_at = s.at
    if !s.taa_on { return }
    t := f32(s.frame) / 60
    s.cam = s.cam0
    s.cam.yaw += t * 0.15
    s.cam.position.x += t * 0.4
    s.model_at = s.at * linalg.matrix4_translate_f32({t * 1.2, 0, 0})
    if s.skin {
        s.figure_at = s.figure_at0 * linalg.matrix4_translate_f32({t * 0.9, 0, 0})
        if len(s.figure.clips) > 0 {
            player: ve.R3D_Anim_Player
            ve.r3d_anim_play(&player, s.figure.clips[:], 0, 0)
            ve.r3d_anim_update(&player, 0.5 + t)
            ve.r3d_anim_evaluate(&player, &s.figure.skeleton, s.figure.clips[:], s.pose.local[:])
        }
        ve.r3d_model_pose_finish(&s.pose, &s.figure)
    }
    // both start their history over once the Vulkan frame's ring has grown to the scene
    if s.frame == EMPTY_FRAME_LIVE_AT { if s.vulkan { ve.vk3d_world_taa_reset(s.world) } else { ve.gl3d_taa_reset(s.gl) } }
    if s.vulkan { s.world.pbr.wind_time = 1 + t } else { s.gl_pbr.wind_time = 1 + t }
}

empty_frame_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    s := cast(^Empty_Frame)e.user_data
    if s.code != 0 { return }
    s.frame += 1
    empty_frame_move(s)
    saved, done := false, false
    // the live probe starts a few frames in, when the Vulkan frame's ring has
    // grown to the scene (a face is retaken while it grows): one full cube is
    // then in on both backends by the shot, and no second one
    live_start := s.mesh && s.frame == EMPTY_FRAME_LIVE_AT
    if s.post_on && s.frame == EMPTY_FRAME_SHOT_AT { // adaptation follows real time: the shot meters afresh
        if s.vulkan { ve.vk3d_world_exposure_reset(s.world) } else { ve.gl3d_exposure_reset(s.gl) }
    }
    if s.vulkan {
        if live_start { ve.vk3d_world_live_probes_set_quality(s.world, 64, 1) }
        s.world.camera = s.cam
        if s.mesh {
            ve.vk3d_world_draw_model(s.world, &s.vk_model, nil, s.model_at)
            ve.vk3d_world_draw_model_instanced(s.world, &s.vk_post, nil, s.posts[:])
        }
        if s.skin { ve.vk3d_world_draw_model(s.world, &s.vk_figure, &s.pose, s.figure_at) }
        if s.mesh { ve.vk3d_world_draw_model(s.world, &s.vk_pane, nil, s.at) }
        if s.terrain { ve.vk3d_world_draw_terrain(s.world, &s.vk_ter, &s.ter) }
        if s.taa_on && s.mesh {
            ve.vk3d_world_motion(s.world, &s.vk_model, nil, s.model_at, &s.model_track)
            if s.skin { ve.vk3d_world_motion(s.world, &s.vk_figure, &s.pose, s.figure_at, &s.figure_track) }
            ve.vk3d_world_motion_foliage(s.world, &s.vk_post, nil, s.posts[:])
        }
        if s.frame == EMPTY_FRAME_SHOT_AT { ve.vk3d_capture_request(s.vk) }
        if !ve.vk3d_world_frame(s.world) { s.frame -= 1; return } // swapchain rebuilt: draw it again
        if s.frame == EMPTY_FRAME_SHOT_AT {
            if s.terrain { fmt.printfln("templar_valley: far cascade skipped %d of %d frames", s.world.stagger.skipped, s.frame) }
            fmt.printfln("templar_valley: GPU cull: %d of %d instances drawn", s.world.cull.stats_survived, s.world.cull.stats_submitted)
            fmt.printfln("templar_valley: live probe: %d faces, %d cubes", s.world.live.faces, s.world.live.cubes)
            fmt.printfln("templar_valley: descriptor sets over %d frames: %d allocated, %d reused", s.frame, s.vk.desc_allocated, s.vk.desc_reused)
            pixels, w, h, ok := ve.vk3d_capture_take(s.vk)
            saved = ok && empty_frame_save(pixels, w, h, false, s.path)
            done = true
        }
    } else {
        r := s.gl
        if live_start { ve.gl3d_refprobe_live_set_quality(&s.gl_live, 64, 1) }
        ve.gl3d_set_camera(r, &s.cam)
        point_shadows := s.mesh ? ve.gl3d_env_point_shadows_pick(&s.env, s.cam.position) : 0 // before the upload
        ve.gl3d_env_update(r, &s.env, &s.cam)
        for slot in 0 ..< point_shadows {
            for face in 0 ..< 6 {
                vp, _, _ := ve.gl3d_env_point_shadow_face(&s.env, slot, face)
                ve.gl3d_pbr_shadow_begin_vp(&s.gl_pbr, vp)
                ve.gl3d_pbr_draw_model_shadow(r, &s.gl_pbr, &s.gl_model, nil, s.model_at)
                ve.gl3d_pbr_draw_model_shadow_instanced(&s.gl_pbr, &s.gl_post, nil, s.posts[:])
                if s.skin { ve.gl3d_pbr_draw_model_shadow(r, &s.gl_pbr, &s.gl_figure, &s.pose, s.figure_at) }
                ve.gl3d_pbr_draw_model_shadow(r, &s.gl_pbr, &s.gl_pane, nil, s.at)
            }
        }
        if point_shadows > 0 { ve.gl3d_env_shadow_end(r) }
        if s.mesh {
            for c in 0 ..< ve.R3D_CSM_CASCADES {
                if !ve.gl3d_env_cascade_due(&s.env, c) { continue }
                ve.gl3d_env_shadow_begin(&s.env, c)
                ve.gl3d_pbr_shadow_begin_vp(&s.gl_pbr, s.env.csm.light_vp[c])
                ve.gl3d_pbr_draw_model_shadow(r, &s.gl_pbr, &s.gl_model, nil, s.model_at)
                ve.gl3d_pbr_draw_model_shadow_instanced(&s.gl_pbr, &s.gl_post, nil, s.posts[:])
                if s.skin { ve.gl3d_pbr_draw_model_shadow(r, &s.gl_pbr, &s.gl_figure, &s.pose, s.figure_at) }
                ve.gl3d_pbr_draw_model_shadow(r, &s.gl_pbr, &s.gl_pane, nil, s.at)
                if s.terrain { ve.gl3d_terrain_draw_shadow(&s.gl_ter, &s.ter, s.env.csm.light_vp[c], s.cam.position) }
                ve.gl3d_env_shadow_end(r)
            }
        }
        if s.mesh && ve.gl3d_refprobe_live_begin(r, &s.env, &s.gl_live) {
            // what the Vulkan world queues, in its order
            ve.gl3d_pbr_draw_model(r, &s.gl_pbr, &s.gl_model, nil, s.model_at)
            ve.gl3d_pbr_draw_model_instanced(r, &s.gl_pbr, &s.gl_post, nil, s.posts[:])
            if s.skin { ve.gl3d_pbr_draw_model(r, &s.gl_pbr, &s.gl_figure, &s.pose, s.figure_at) }
            ve.gl3d_pbr_draw_model(r, &s.gl_pbr, &s.gl_pane, nil, s.at)
            if s.terrain {
                fr := ve.r3d_frustum_from_matrix(ve.r3d_camera_view_proj(&r.camera, 1, false), true)
                ve.r3d_terrain_update(&s.ter, r.camera.position, &fr)
                ve.gl3d_terrain_draw(r, &s.gl_ter, &s.ter, &s.env)
            }
            ve.gl3d_refprobe_live_end(r, &s.env, &s.gl_live)
        }
        ve.gl3d_begin_frame(r)
        ve.gl3d_env_draw_sky(r, &s.env)
        if s.skin {
            ve.gl3d_pbr_depth_prepass_begin(&s.gl_pbr)
            ve.gl3d_pbr_draw_model(r, &s.gl_pbr, &s.gl_model, nil, s.model_at)
            ve.gl3d_pbr_draw_model_instanced_culled(r, &s.gl_pbr, &s.gl_post, nil, s.posts[:])
            ve.gl3d_pbr_draw_model(r, &s.gl_pbr, &s.gl_figure, &s.pose, s.figure_at)
            ve.gl3d_pbr_draw_model(r, &s.gl_pbr, &s.gl_pane, nil, s.at) // blended: skipped by the pass
            ve.gl3d_pbr_depth_prepass_end(&s.gl_pbr)
        }
        if s.mesh {
            ve.gl3d_pbr_draw_model(r, &s.gl_pbr, &s.gl_model, nil, s.model_at)
            s.gl_pbr.cull.stats = true
            ve.gl3d_pbr_draw_model_instanced_culled(r, &s.gl_pbr, &s.gl_post, nil, s.posts[:])
            s.gl_culled = {s.gl_pbr.cull.survived, s.gl_pbr.cull.submitted}
        }
        if s.skin { ve.gl3d_pbr_draw_model(r, &s.gl_pbr, &s.gl_figure, &s.pose, s.figure_at) }
        if s.mesh { ve.gl3d_pbr_draw_model(r, &s.gl_pbr, &s.gl_pane, nil, s.at) }
        if s.terrain {
            fr := ve.r3d_frustum_from_matrix(ve.r3d_camera_view_proj(&s.cam, f32(r.width) / f32(r.height), false), true)
            ve.r3d_terrain_update(&s.ter, s.cam.position, &fr)
            ve.gl3d_terrain_draw(r, &s.gl_ter, &s.ter, &s.env)
        }
        if s.taa_on && s.mesh {
            on := ve.gl3d_motion_begin(r, &s.gl_pbr)
            ve.gl3d_motion_draw(r, &s.gl_pbr, &s.gl_model, nil, s.model_at, &s.model_track)
            if s.skin { ve.gl3d_motion_draw(r, &s.gl_pbr, &s.gl_figure, &s.pose, s.figure_at, &s.figure_track) }
            if on {
                if ve.gl3d_motion_foliage_begin(r, &s.gl_pbr) {
                    ve.gl3d_pbr_draw_model_instanced(r, &s.gl_pbr, &s.gl_post, nil, s.posts[:])
                    ve.gl3d_motion_foliage_end(r, &s.gl_pbr)
                }
                ve.gl3d_motion_end(r)
            }
        }
        ve.gl3d_end_frame(r)
        if s.frame == EMPTY_FRAME_SHOT_AT {
            ow, oh := ve.gl3d_output_size(r)
            w, h := int(ow), int(oh)
            pixels := make([]u8, w * h * 4)
            defer delete(pixels)
            if s.upscale > 0 { ve.gl3d_read_output(r, pixels) } else { ve.gl3d_read_screen(r, pixels) }
            if s.mesh { fmt.printfln("templar_valley: GPU cull: %d of %d instances drawn", s.gl_culled[0], s.gl_culled[1]) }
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
    ve.r3d_motion_track_destroy(&s.model_track)
    ve.r3d_motion_track_destroy(&s.figure_track)
    if s.vulkan {
        if s.vk != nil && s.mesh {
            ve.vk3d_model_destroy(s.vk, &s.vk_model)
            ve.vk3d_model_destroy(s.vk, &s.vk_post)
            ve.vk3d_model_destroy(s.vk, &s.vk_pane)
        }
        if s.vk != nil && s.skin { ve.vk3d_model_destroy(s.vk, &s.vk_figure) }
        if s.vk != nil && s.terrain { ve.vk3d_terrain_destroy(s.vk, &s.vk_ter) }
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
        if s.terrain { ve.gl3d_terrain_destroy(&s.gl_ter) }
        ve.gl3d_refprobe_live_destroy(&s.gl_live)
        if s.skin { ve.gl3d_model_destroy(&s.gl_figure) }
        if s.mesh {
            ve.gl3d_model_destroy(&s.gl_post)
            ve.gl3d_model_destroy(&s.gl_pane)
            ve.gl3d_model_destroy(&s.gl_model)
            ve.gl3d_pbr_destroy(&s.gl_pbr)
        }
        ve.gl3d_shutdown(s.gl)
    }
    if s.mesh {
        ve.r3d_probegrid_destroy(&s.grid)
        ve.r3d_model_destroy(&s.model)
        ve.r3d_model_destroy(&s.post)
        ve.r3d_model_destroy(&s.pane)
    }
    if s.skin {
        ve.r3d_model_pose_destroy(&s.pose)
        ve.r3d_model_destroy(&s.figure)
    }
}

// Returns the process exit code.
empty_frame_run :: proc(vulkan: bool, look: ve.R3D_Look, quality: ve.R3D_Quality, width, height: i32, path: string, mesh := false, skin := false, terrain := false, post_on := false, taa_on := false, cine_on := false, upscale := 0, fog_on := false, clouds_on := false, ssr_on := false) -> int {
    s := new(Empty_Frame)
    defer free(s)
    s.vulkan, s.quality, s.path, s.mesh, s.skin, s.terrain = vulkan, quality, path, mesh, skin, terrain
    s.look = empty_frame_look(look)
    if ssr_on { // reflections and GI come with the top tier; wet ground for the reflections
        s.quality = .Epic
        s.look.env.ssr, s.look.env.gi, s.look.env.wetness = 1, 1.5, 0.8
    }
    if clouds_on { s.look.env.cloud_coverage = 0.5 }
    if fog_on { s.look.env.vol_density, s.look.env.vol_light = 0.02, 2 } // thick enough to see the shafts and the lamps' glow
    s.post_on, s.taa_on, s.cine_on, s.upscale = post_on, taa_on, cine_on, upscale
    if post_on {
        // every pass on; the ground scene uses the bloom chain, the others the threshold bloom
        s.look.bloom_mix = terrain ? 0.08 : 0
        s.look.bloom_threshold, s.look.bloom_strength = 0.8, 0.35
        s.look.ssao_strength, s.look.ssao_radius = 1, 0.8
        s.look.contact_strength, s.look.contact_length = 0.6, 0.5
        s.look.auto_exposure = {enabled = true, center = 0.5}
        s.look.grain = 0 // its hash turns the compilers' last-bit differences into other noise
    }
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
