package physics3d

// Rigid bodies sample (engine rigid3d + rigid3d_shapes): a tower of eight
// crates, a pyramid of ten, a pile of logs (capsules) and loose stones on a
// floor that is a triangle mesh, as level geometry is. Two seconds in, a
// heavy ball is thrown into the tower.
//
//   physics3d --check            headless: the stacks stand and sleep before
//                                the throw, the tower falls after it, nothing
//                                sinks or explodes, and a second run ends bit
//                                for bit the same. Prints one PHYSICS3D line.
//   physics3d                    a window: watch it; Space throws another ball
//                                from the camera, R restarts, Q/E orbit.
//   physics3d --shot out.ppm [--at SECONDS] [--size WxH]
//                                the scene at that time, rendered to a PPM.

import "core:fmt"
import "core:hash"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import SDL "vendor:sdl2"
import ve "../../src/core"

STEP :: f32(1) / 60
THROW_AT :: 2.0 // seconds
CRATE :: f32(0.25) // half size
LOG_R, LOG_H :: f32(0.14), f32(0.9)
BALL_R :: f32(0.3)

Kind :: enum { Crate, Log, Ball, Stone }

Scene :: struct {
    world:  ve.R3D_Collision_World,
    bodies: ve.R3D_Body_World,
    kinds:  [dynamic]Kind,
    tower:  [8]int,
    time:   f32,
    thrown: bool,
}

scene_init :: proc(s: ^Scene) {
    // the floor: a 40 x 40 m grid of triangles
    tris: [dynamic]ve.R3D_Tri
    // (the collision world owns the triangles)
    for x := f32(-20); x < 20; x += 4 {
        for z := f32(-20); z < 20; z += 4 {
            append(&tris, ve.r3d_tri_make({x, 0, z}, {x, 0, z + 4}, {x + 4, 0, z + 4}, 1),
                          ve.r3d_tri_make({x, 0, z}, {x + 4, 0, z + 4}, {x + 4, 0, z}, 1))
        }
    }
    ve.r3d_world_add_mesh(&s.world, tris)
    ve.r3d_bodies_init(&s.bodies)
    add :: proc(s: ^Scene, k: Kind, i: int) -> int { append(&s.kinds, k); return i }
    for i in 0 ..< 8 {
        s.tower[i] = add(s, .Crate, ve.r3d_body_add_box(&s.bodies, {-1.5, CRATE + f32(i) * 2 * CRATE, 0}, {CRATE, CRATE, CRATE}, 6))
    }
    for row in 0 ..< 4 {
        for k in 0 ..< 4 - row {
            x := 1.2 + f32(k) * 2.04 * CRATE + f32(row) * 1.02 * CRATE
            add(s, .Crate, ve.r3d_body_add_box(&s.bodies, {x, CRATE + f32(row) * 2 * CRATE, -1.6}, {CRATE, CRATE, CRATE}, 6))
        }
    }
    along_x := ve.r3d_quat_axis_angle({0, 0, 1}, math.PI / 2)
    for i in 0 ..< 3 {
        add(s, .Log, ve.r3d_body_add_capsule(&s.bodies, {1.6, LOG_R, 1.2 + f32(i) * 2.02 * LOG_R}, LOG_R, LOG_H, 25, rot = along_x))
    }
    for i in 0 ..< 2 {
        add(s, .Log, ve.r3d_body_add_capsule(&s.bodies, {1.6, LOG_R * 2.75, 1.2 + LOG_R * 1.01 + f32(i) * 2.02 * LOG_R}, LOG_R, LOG_H, 25, rot = along_x))
    }
    for i in 0 ..< 4 {
        a := f32(i) * 1.7
        add(s, .Stone, ve.r3d_body_add(&s.bodies, {-3.5 + math.cos(a) * 0.8, 0.6 + f32(i) * 0.5, 1.8 + math.sin(a) * 0.8}, 0.12, 3))
    }
}

scene_destroy :: proc(s: ^Scene) {
    ve.r3d_bodies_destroy(&s.bodies)
    ve.r3d_world_destroy(&s.world)
    delete(s.kinds)
}

throw_ball :: proc(s: ^Scene, from, vel: [3]f32) {
    i := ve.r3d_body_add(&s.bodies, from, BALL_R, 40, vel = vel)
    s.bodies.bodies[i].restitution = 0.2
    append(&s.kinds, Kind.Ball)
}

scene_step :: proc(s: ^Scene) {
    if !s.thrown && s.time >= THROW_AT {
        // at the tower's upper half, from the left
        throw_ball(s, {-8, 1.5, 0.05}, {13, 2.2, 0})
        s.thrown = true
    }
    ve.r3d_bodies_step(&s.bodies, &s.world, STEP)
    s.time += STEP
}

scene_hash :: proc(s: ^Scene) -> u64 {
    h: u64 = 0
    for &b in s.bodies.bodies {
        h = hash.fnv64a(mem.ptr_to_bytes(&b.pos), h)
        h = hash.fnv64a(mem.ptr_to_bytes(&b.rot), h)
    }
    return h
}

Check :: struct {
    asleep_before, bodies_before: int,
    tower_drift:                 f32,
    toppled, asleep_end, sunk:   int,
    finite:                      bool,
    hash:                        u64,
    total:                       int,
}

run_check :: proc() -> (c: Check) {
    s: Scene
    scene_init(&s)
    defer scene_destroy(&s)
    c.finite = true
    for s.time < 8 {
        if !s.thrown && s.time + STEP >= THROW_AT && c.bodies_before == 0 {
            // the stacks (crates and logs) stand still and sleep; loose stones may still roll
            for &b, i in s.bodies.bodies {
                if s.kinds[i] != .Crate && s.kinds[i] != .Log { continue }
                c.bodies_before += 1
                if b.sleeping { c.asleep_before += 1 }
            }
            top := s.bodies.bodies[s.tower[7]].pos
            c.tower_drift = linalg.length(top.xz - {-1.5, 0})
        }
        scene_step(&s)
        for &b in s.bodies.bodies {
            if !(abs(b.pos.x) < 1e6 && abs(b.pos.y) < 1e6 && abs(b.pos.z) < 1e6) { c.finite = false }
        }
    }
    for i in s.tower {
        b := &s.bodies.bodies[i]
        if linalg.length(b.pos.xz - {-1.5, 0}) > 0.5 { c.toppled += 1 }
    }
    for &b, i in s.bodies.bodies {
        if b.sleeping { c.asleep_end += 1 }
        floor := s.kinds[i] == .Crate ? CRATE * 0.9 : b.radius * 0.9
        if b.pos.y < floor * 0.5 { c.sunk += 1 }
    }
    c.hash = scene_hash(&s)
    c.total = len(s.bodies.bodies)
    return
}

main :: proc() {
    check := false
    shot := ""
    at: f32 = 6
    width, height: i32 = 1280, 720
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--check": check = true
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args): i += 1; v, _ := strconv.parse_f32(args[i]); at = v
        case args[i] == "--size" && i + 1 < len(args):
            i += 1
            parts := strings.split(args[i], "x", context.temp_allocator)
            if len(parts) == 2 {
                w, _ := strconv.parse_int(parts[0]); h, _ := strconv.parse_int(parts[1])
                width, height = i32(w), i32(h)
            }
        case:
            fmt.eprintln("usage: physics3d [--check] [--shot FILE.ppm [--at SECONDS]] [--size WxH]")
            os.exit(2)
        }
    }
    if check {
        a := run_check()
        b := run_check()
        ok := a.finite && a.asleep_before == a.bodies_before && a.tower_drift < 0.02 && a.toppled >= 3 && a.sunk == 0 && a.hash == b.hash
        fmt.printfln("PHYSICS3D bodies=%d stacks_asleep_before_throw=%d/%d tower_drift=%.1f mm toppled=%d/8 asleep_at_8s=%d sunk=%d deterministic=%v %s",
            a.total, a.asleep_before, a.bodies_before, a.tower_drift * 1000, a.toppled, a.asleep_end, a.sunk, a.hash == b.hash, ok ? "OK" : "FAIL")
        os.exit(ok ? 0 : 1)
    }
    run_window(width, height, shot, at)
}

// ---- window ----

Game :: struct {
    e:      ^ve.Engine,
    r:      ^ve.GL3D_Renderer,
    pbr:    ve.GL3D_Pbr,
    env:    ve.GL3D_Env,
    look:   ve.R3D_Look,
    models: [Kind]ve.R3D_Model,
    gls:    [Kind]ve.GL3D_Model,
    floor:  ve.R3D_Model,
    floor_gl: ve.GL3D_Model,
    cam:    ve.R3D_Camera,
    yaw:    f32,
    scene:  Scene,
    acc:    f64,
    shot:   string,
    at:     f32,
    frames: int,
}

run_window :: proc(width, height: i32, shot: string, at: f32) {
    g := new(Game)
    defer free(g)
    g.shot, g.at = shot, at
    e := ve.engine_init(ve.EngineConfig{
        title = "Rigid bodies", width = width, height = height,
        target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "physics3d",
    })
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

material :: proc(color: [3]f32, rough: f32, metal: f32 = 0) -> ve.R3D_Material {
    m := ve.r3d_default_material()
    m.base_color = {color.r, color.g, color.b, 1}
    m.roughness = rough
    m.metallic = metal
    return m
}

mesh_model :: proc(m: ^ve.R3D_Model, mesh: ^ve.R3D_Mesh_Data, mat: ve.R3D_Material, scale: [3]f32 = {1, 1, 1}) {
    for &v in mesh.vertices { v.pos *= scale }
    append(&m.materials, mat)
    ve.r3d_model_add_mesh(m, "mesh", mesh, 0)
    ve.r3d_mesh_data_destroy(mesh)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("physics3d: renderer init failed"); os.exit(1) }
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok || !ve.gl3d_env_init(&g.env, ve.r3d_quality_settings(.Medium).shadow_res) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.look, _ = ve.r3d_look_by_name("neutral_day")
    ve.gl3d_look_apply(g.r, &g.env, g.look, .Medium)
    // crates: weathered pine; logs: bark; the ball: cast iron; stones: grey granite
    crate := ve.r3d_mesh_cube()
    mesh_model(&g.models[.Crate], &crate, material({0.46, 0.33, 0.2}, 0.78), 2 * CRATE)
    log := ve.r3d_mesh_capsule(LOG_R, LOG_H, 20, 6)
    mesh_model(&g.models[.Log], &log, material({0.27, 0.19, 0.13}, 0.9))
    ball := ve.r3d_mesh_capsule(BALL_R, 0, 28, 10)
    mesh_model(&g.models[.Ball], &ball, material({0.18, 0.18, 0.19}, 0.4, 0.9))
    stone := ve.r3d_mesh_capsule(0.12, 0, 16, 6)
    mesh_model(&g.models[.Stone], &stone, material({0.42, 0.41, 0.39}, 0.85))
    for k in Kind { g.gls[k] = ve.gl3d_model_upload(&g.models[k]) }
    ground := ve.r3d_mesh_cube()
    for &v in ground.vertices { v.pos = v.pos * [3]f32{40, 0.2, 40} - {0, 0.1, 0} }
    append(&g.floor.materials, material({0.36, 0.35, 0.33}, 0.92))
    ve.r3d_model_add_mesh(&g.floor, "floor", &ground, 0)
    ve.r3d_mesh_data_destroy(&ground)
    g.floor_gl = ve.gl3d_model_upload(&g.floor)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(50)), near_z = 0.1, far_z = 300}
    g.yaw = math.to_radians(f32(-28))
    scene_init(&g.scene)
    if len(g.shot) > 0 { for g.scene.time < g.at { scene_step(&g.scene) } }
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    s := &g.scene
    if len(g.shot) == 0 {
        if ve.input_is_key_held(&e.input, .Q) { g.yaw -= f32(e.delta_time) }
        if ve.input_is_key_held(&e.input, .E) { g.yaw += f32(e.delta_time) }
        if ve.input_is_key_pressed(&e.input, .R) { scene_destroy(s); s^ = {}; scene_init(s) }
        if ve.input_is_key_pressed(&e.input, .ESCAPE) { e.running = false }
        if ve.input_is_key_pressed(&e.input, .SPACE) {
            _, _, fwd := ve.r3d_camera_basis(&g.cam)
            throw_ball(s, g.cam.position + fwd, fwd * 14)
        }
        g.acc += e.delta_time
        for g.acc >= f64(STEP) { scene_step(s); g.acc -= f64(STEP) }
    }
    // orbit around the scene
    target := [3]f32{0, 0.9, 0}
    dist: f32 = 9
    pitch := math.to_radians(f32(16))
    g.cam.position = target + [3]f32{math.sin(g.yaw) * math.cos(pitch), math.sin(pitch), math.cos(g.yaw) * math.cos(pitch)} * dist
    g.cam.yaw = -g.yaw // looking back at the target (yaw 0 looks down -z)
    g.cam.pitch = -pitch
    r := g.r
    ve.gl3d_env_lights_clear(&g.env)
    ve.gl3d_env_update(r, &g.env, &g.cam)
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        for &b, i in s.bodies.bodies { ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.gls[s.kinds[i]], nil, ve.r3d_body_matrix(&b)) }
    }
    ve.gl3d_env_shadow_end(r)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.floor_gl, nil, linalg.MATRIX4F32_IDENTITY)
    for &b, i in s.bodies.bodies { ve.gl3d_pbr_draw_model(r, &g.pbr, &g.gls[s.kinds[i]], nil, ve.r3d_body_matrix(&b)) }
    ve.gl3d_end_frame(r)
    g.frames += 1
    if len(g.shot) > 0 && g.frames >= 60 { // let auto exposure settle
        save_ppm(r, g.shot)
        e.running = false
    }
}

save_ppm :: proc(r: ^ve.GL3D_Renderer, path: string) {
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("physics3d: cannot write", path) }
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    scene_destroy(&g.scene)
    for k in Kind { ve.gl3d_model_destroy(&g.gls[k]); ve.r3d_model_destroy(&g.models[k]) }
    ve.gl3d_model_destroy(&g.floor_gl)
    ve.r3d_model_destroy(&g.floor)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_shutdown(g.r)
}
