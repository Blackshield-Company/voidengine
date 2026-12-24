package templar_valley

// --rt-gi-check: the bounce light traced on the GPU (vk3d_ddgi.odin) against
// the engine's CPU tracer (r3d_probegrid_bake) in the same grid, over a small
// scene: a white floor, a red and a green wall, half a roof and a box. Prints
// the difference of the light on its surfaces; fails when it is too large.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import SDL "vendor:sdl2"
import ve "../../src/core"

GI_CHECK_FRAMES :: 160

@(private="file")
Gi_Box :: struct { lo, hi, color: [3]f32 }

@(private="file")
GI_BOXES := [?]Gi_Box{
    {{-7, -1, -7}, {7, 0, 7}, {0.8, 0.8, 0.8}},
    {{-7, 0, -5}, {-5.5, 5, 5}, {0.8, 0.08, 0.05}},
    {{5.5, 0, -5}, {7, 5, 5}, {0.06, 0.6, 0.08}},
    {{-7, 5, -5}, {0.5, 6, 5}, {0.7, 0.7, 0.7}},
    {{1.2, 0, -2.4}, {3.1, 2.2, -0.6}, {0.75, 0.6, 0.2}},
}

@(private="file")
Gi_Check :: struct {
    vk:    ^ve.VK3D_Renderer,
    world: ^ve.VK3D_World,
    look:  ve.R3D_Look,
    model: ve.R3D_Model,
    gpu:   ve.VK3D_Model,
    tris:  [dynamic]ve.R3D_Tri,
    frame: int,
    code:  int,
}

@(private="file")
gi_box_add :: proc(s: ^Gi_Check, b: Gi_Box) {
    mt := ve.r3d_default_material()
    mt.base_color = {b.color.x, b.color.y, b.color.z, 1}
    p := ve.R3D_Model_Prim{node = -1, skin = -1, material = len(s.model.materials), bounds_min = b.lo, bounds_max = b.hi}
    for axis in 0 ..< 3 {
        for side in 0 ..< 2 {
            n: [3]f32
            n[axis] = side == 1 ? 1 : -1
            u, v := (axis + 1) % 3, (axis + 2) % 3
            q: [4][3]f32
            for k in 0 ..< 4 {
                q[k][axis] = side == 1 ? b.hi[axis] : b.lo[axis]
                hu, hv := k == 1 || k == 2, k >= 2
                if side == 0 { hu, hv = hv, hu } // counter-clockwise from outside
                q[k][u], q[k][v] = hu ? b.hi[u] : b.lo[u], hv ? b.hi[v] : b.lo[v]
            }
            base := u32(len(p.vertices))
            for c in q { append(&p.vertices, ve.R3D_Skin_Vertex{pos = c, normal = n, tangent = {1, 0, 0, 1}, weights = {1, 0, 0, 0}}) }
            for t in ([2][3]u32{{0, 1, 2}, {0, 2, 3}}) {
                append(&p.indices, base + t[0], base + t[1], base + t[2])
                append(&s.tris, ve.R3D_Tri{a = q[t[0]], b = q[t[1]], c = q[t[2]], n = n, mask = u32(p.material)})
            }
        }
    }
    append(&s.model.materials, mt)
    append(&s.model.prims, p)
}

// Returns the process exit code.
gi_check_run :: proc(look: ve.R3D_Look) -> int {
    s := new(Gi_Check)
    defer free(s)
    s.look = look
    s.look.env.cloud_coverage, s.look.env.wetness, s.look.env.ssr = 0, 0, 0
    e := ve.engine_init(ve.EngineConfig{title = "gi check", width = 320, height = 180, use_vulkan = true})
    defer ve.engine_shutdown(e)
    e.user_data = s
    e.game_api = ve.GameAPI{
        init = proc(e: ^ve.Engine) {
            s := cast(^Gi_Check)e.user_data
            s.vk = ve.vk3d_init(e.window, e.config.width, e.config.height, "")
            if s.vk != nil { s.world = ve.vk3d_world_init(s.vk, 1024) }
            if s.world == nil { fmt.eprintln("templar_valley: the Vulkan renderer could not start"); s.code = 1; e.running = false; return }
            if !s.vk.ray_query { fmt.println("vk3d_ddgi: no ray queries on this device, nothing to check"); e.running = false; return }
            ve.vk3d_world_look_apply(s.world, s.look, .High)
            s.world.env.ibl_blend, s.world.env.cloud_coverage = 0, 0
            s.world.ddgi.on = true
            for b in GI_BOXES { gi_box_add(s, b) }
            ok: bool
            s.gpu, ok = ve.vk3d_model_upload(s.vk, &s.model)
            if !ok { s.code = 1; e.running = false }
        },
        update = proc(e: ^ve.Engine, dt: f64) {},
        render = gi_check_render,
        shutdown = proc(e: ^ve.Engine) {
            s := cast(^Gi_Check)e.user_data
            if s.vk != nil {
                ve.vk3d_model_destroy(s.vk, &s.gpu)
                if s.world != nil { ve.vk3d_world_shutdown(s.world) }
                errors, warnings := ve.vk3d_validation_counts(s.vk)
                if ve.vk3d_validation_enabled(s.vk) {
                    fmt.printfln("templar_valley: Vulkan validation: %d errors, %d warnings", errors, warnings)
                    if errors > 0 && s.code == 0 { s.code = 3 }
                }
                ve.vk3d_shutdown(s.vk)
            }
            ve.r3d_model_destroy(&s.model)
        },
    }
    ve.engine_run(e)
    return s.code
}

@(private="file")
gi_check_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    s := cast(^Gi_Check)e.user_data
    if !e.running { return }
    w := s.world
    w.camera = {position = {0, 2.5, 9}, fov_y = 1, near_z = 0.1, far_z = 200}
    if s.frame > GI_CHECK_FRAMES / 2 { w.camera.position.x = 2.5 } // the grid moves on once
    ve.vk3d_world_draw_model(w, &s.gpu, nil, 1)
    if !ve.vk3d_world_frame(w) { return }
    s.frame += 1
    if s.frame < GI_CHECK_FRAMES { return }
    e.running = false
    if !gi_check_compare(s) { s.code = 1 }
}

@(private="file")
gi_check_compare :: proc(s: ^Gi_Check) -> bool {
    gpu, cpu: ve.R3D_Probe_Grid
    defer { ve.r3d_probegrid_destroy(&gpu); ve.r3d_probegrid_destroy(&cpu) }
    if !ve.vk3d_ddgi_read(s.world, &gpu) { fmt.println("vk3d_ddgi: nothing was traced"); return false }
    env := ve.vk3d_ddgi_bake_env(s.world)
    albedo: [len(GI_BOXES)][3]f32
    for b, i in GI_BOXES { albedo[i] = b.color }
    env.albedo = albedo[:]
    mesh := ve.r3d_tri_mesh_build(s.tris)
    defer ve.r3d_tri_mesh_destroy(&mesh)
    ve.r3d_probegrid_init(&cpu, gpu.origin, gpu.origin + gpu.extent, gpu.spacing, 192)
    jobs: ve.Job_System
    ve.jobs_init(&jobs, 2)
    defer ve.jobs_destroy(&jobs)
    ve.r3d_probegrid_bake(&jobs, &cpu, &mesh, &env, 5)

    // the light on the surfaces, where shading reads it
    sum_gpu, sum_cpu, sum_diff: [3]f32
    worst: f32
    n := 0
    for b in GI_BOXES {
        for axis in 0 ..< 3 { for side in 0 ..< 2 { for i in 0 ..< 6 { for j in 0 ..< 6 {
            nrm, p: [3]f32
            nrm[axis] = side == 1 ? 1 : -1
            u, v := (axis + 1) % 3, (axis + 2) % 3
            p[axis] = side == 1 ? b.hi[axis] : b.lo[axis]
            p[u] = math.lerp(b.lo[u], b.hi[u], (f32(i) + 0.5) / 6)
            p[v] = math.lerp(b.lo[v], b.hi[v], (f32(j) + 0.5) / 6)
            eg, okg := ve.r3d_probegrid_eval(&gpu, p, nrm)
            ec, okc := ve.r3d_probegrid_eval(&cpu, p, nrm)
            if !okg || !okc { continue }
            sum_gpu += eg
            sum_cpu += ec
            d := linalg.abs(eg - ec)
            sum_diff += d
            worst = max(worst, max(d.x, d.y, d.z))
            n += 1
        } } } }
    }
    if n == 0 { fmt.println("vk3d_ddgi: no surface lies in the grid"); return false }
    flips := 0 // probes only one of them finds inside something
    for st, id in gpu.state { if (st ~ cpu.state[id]) & ve.R3D_PROBE_INSIDE != 0 { flips += 1 } }
    bias := (sum_gpu - sum_cpu) / sum_cpu
    err := sum_diff / sum_cpu
    fmt.printfln("vk3d_ddgi: %d points: light GPU %.4f, CPU %.4f; bias %.1f%% %.1f%% %.1f%%, mean difference %.1f%% %.1f%% %.1f%%, largest %.4f; %d of %d probes differ on being inside",
        n, sum_gpu / f32(n), sum_cpu / f32(n), bias.x * 100, bias.y * 100, bias.z * 100, err.x * 100, err.y * 100, err.z * 100, worst, flips, len(gpu.state))
    return max(abs(bias.x), abs(bias.y), abs(bias.z)) < 0.05 && max(err.x, err.y, err.z) < 0.10
}
