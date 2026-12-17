package templar3d

// ============================================================================
// templar3d — Void Engine 3D-1 demo: a realistic plate-armoured knight
// (INKXO, CC-BY 4.0, with CMU motion-capture clips; ASSETS.md) idles, walks
// and runs a loop on a textured ground (CC0 Poly Haven, from Templar Valley's
// terrain pass) under a shadowing sun with fog. The CC0 Quaternius King it
// replaced (--king assets/quaternius_king.glb) and the chibi KayKit knight
// 3D-1 shipped with stay in assets/ for comparison and the tests.
//
// Exercises: textured glTF (base color / normal / ORM, sRGB correct), GPU
// skinning (multi-mesh character), clip crossfades with phase sync, the
// orbit and free-fly cameras, skinned sun shadows. OpenGL backend.
//
// Usage:
//   templar3d [--size WxH] [--shots DIR] [--bench N] [--strafe] [--king FILE.glb]
//   --shots DIR  deterministic sim (1/60 s per frame); writes PPM shots of
//                idle, crossfade, walk, run and a wide view into DIR, then exits
//   --strafe     the knight circles a post facing it, both ways, then backs off
//                and returns: r3d_humanoid3d strafing, a 2D blend space over
//                local velocity of idle / walk / run / Run_Back / Run_Left /
//                Run_Right (with --shots: strafe shots)
//   --bench N    run N frames (deterministic sim), print FPS stats, exit
//   --ragdoll    the ragdoll script (ragdoll.odin): arm hits while walking, a
//                shove the knight catches, death mid-run; with --shots the
//                ragdoll shots; prints a RAGDOLL line, exits 1 on a failed check
//   --frames DIR save every frame from --from S to --to S (PPM, for clips)
//   --king FILE  another knight with the King's joint and clip names, e.g. the
//                Quaternius King (examples/templar3d/assets/quaternius_king.glb)
//                or one edited in Blender and exported again
//                (tools/gltf-roundtrip.sh, docs/BLENDER.md)
// Authored LOD meshes (LOD0_/LOD1_/LOD2_ node names) switch by screen size.
// Controls: mouse drag = orbit, Z/X = zoom, F = toggle free-fly camera
//           (WASD + Q/E, Shift = fast), 1/2/3 = idle/walk/run override,
//           0 = back to the scripted loop, H/J = hit left arm / right forearm,
//           G = shove, K = kill, U = get up, R = back on the loop, Esc = quit
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import SDL "vendor:sdl2"
import gl "vendor:OpenGL"
import ve "../../src/core"

ASSETS :: "examples/templar3d/assets"

// Templar tuning (wt-m1-terrain onfoot_check.py: WALK, RUN m/s)
WALK_SPEED :: f32(1.6)
RUN_SPEED  :: f32(4.5)
KNIGHT_HEIGHT :: f32(1.85)
KNIGHT_FILE :: "knight_k2.glb" // realistic knight (ASSETS.md); quaternius_king.glb is the old one
// LOD switch: projected size (bounding radius / distance) below 0.035 (~28 m
// for the knight) drops to LOD1, below 0.015 (~65 m) to LOD2
KNIGHT_LOD_SIZES := [2]f32{0.035, 0.015}
LOOP_RADIUS :: f32(6)
FADE_S :: f32(0.25)

Gait :: enum { Idle, Walk, Run }

Shot :: struct {
    t:     f32,     // sim time
    name:  string,
    yaw:   f32,     // orbit yaw relative to the knight's heading (0 = behind)
    pitch: f32,     // degrees
    dist:  f32,
}

SHOTS := [?]Shot{
    {t = 1.20, name = "01-idle-front",       yaw = 200, pitch = 12, dist = 4.2},
    {t = 2.125, name = "02-crossfade-idle-walk", yaw = 110, pitch = 10, dist = 4.5},
    {t = 4.00, name = "03-walk-side",        yaw = 90,  pitch = 8,  dist = 4.5},
    {t = 9.40, name = "04-run-three-quarter", yaw = 145, pitch = 14, dist = 5.5},
    {t = 6.00, name = "05-wide-sun-shadow-fog", yaw = 160, pitch = 24, dist = 16},
    {t = 14.5, name = "06-closeup-armor-ground", yaw = 215, pitch = 28, dist = 2.6},
}

STRAFE_SHOTS := [?]Shot{
    {t = 3.0, name = "strafe-circle-left", yaw = 90, pitch = 14, dist = 5.0},
    {t = 7.0, name = "strafe-circle-right", yaw = 300, pitch = 16, dist = 5.5},
    {t = 10.0, name = "strafe-back-off", yaw = 25, pitch = 18, dist = 5.5},
}
STRAFE_RADIUS :: f32(4)

Game :: struct {
    e:          ^ve.Engine,
    r:          ^ve.GL3D_Renderer,
    pbr:        ve.GL3D_Pbr,
    knight:     ve.R3D_Model,
    knight_gl:  ve.GL3D_Model,
    pose:       ve.R3D_Model_Pose,
    player:     ve.R3D_Anim_Player,
    clip_idle, clip_walk, clip_run: int,
    knight_scale: f32,
    knight_lods:  int, // authored LOD levels beyond 0 (LOD1_, LOD2_ meshes)
    knight_radius: f32,
    ground:     ve.R3D_Model,
    ground_gl:  ve.GL3D_Model,

    // knight motion
    sim_t:      f32,
    angle:      f32, // position on the loop (radians)
    pos:        [3]f32,
    heading:    f32, // radians, 0 = facing +Z
    gait:       Gait,
    override:   int, // 0 = scripted loop, 1..3 = idle/walk/run

    // cameras
    orbit:      ve.R3D_Orbit_Camera,
    fly:        ve.R3D_Fly_Camera,
    use_fly:    bool,
    cam:        ve.R3D_Camera,

    // modes
    shots_dir:  string,
    king_path:  string, // --king (default ASSETS/quaternius_king.glb)
    shots:      []Shot,
    shot_order: [len(SHOTS)]int,
    // --strafe: the humanoid controller with strafing, on a scripted velocity
    strafe:     bool,
    hero:       ve.R3D_Humanoid3d,
    kcc:        ve.R3D_Kcc,
    vel:        [3]f32,
    next_shot:  int,
    bench:      int,
    max_shots:  int,
    frame:      int,
    deterministic: bool,
    last_ns:    i64,
    bench_start: time.Tick,
    // ragdoll.odin
    rag:        Knight_Rag,
    parked:     bool, // down or standing where it got up: off the loop
    frames_dir: string,
    frames_from, frames_to: f32,
    frames_saved: int,
    failed:     bool,
}

scripted_gait :: proc(t: f32) -> Gait {
    lt := math.mod(t, 16)
    switch {
    case lt < 2:  return .Idle
    case lt < 8:  return .Walk
    case lt < 11: return .Run
    case lt < 13: return .Walk
    }
    return .Idle
}

gait_speed :: proc(g: Gait) -> f32 {
    switch g {
    case .Idle: return 0
    case .Walk: return WALK_SPEED
    case .Run:  return RUN_SPEED
    }
    return 0
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("templar3d: gl3d_init failed"); os.exit(1) }
    fmt.printfln("templar3d: GL renderer %s | %s", gl.GetString(gl.RENDERER), gl.GetString(gl.VERSION))
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok { os.exit(1) }

    // --- knight ---
    g.knight, ok = ve.r3d_model_load(len(g.king_path) > 0 ? g.king_path : ASSETS + "/" + KNIGHT_FILE)
    if !ok { fmt.eprintln("templar3d: cannot load knight"); os.exit(1) }
    g.knight_lods = ve.r3d_model_tag_authored_lods(&g.knight)
    g.knight_radius = ve.r3d_model_lod_radius(&g.knight)
    g.knight_gl = ve.gl3d_model_upload(&g.knight)
    // debug: TEMPLAR3D_HIDE=name,name hides more primitives
    if hide := os.get_env("TEMPLAR3D_HIDE", context.temp_allocator); len(hide) > 0 {
        for name in strings.split(hide, ",", context.temp_allocator) { ve.gl3d_model_set_visible(&g.knight_gl, name, false) }
    }
    // one sword and the round shield; hide the pack's spare gear
    for name in ([]string{"1H_Sword_Offhand", "Badge_Shield", "Rectangle_Shield", "Spike_Shield", "2H_Sword"}) {
        ve.gl3d_model_set_visible(&g.knight_gl, name, false)
    }
    g.clip_idle = ve.r3d_anim_find_clip(g.knight.clips[:], "Idle")
    g.clip_walk = ve.r3d_anim_find_clip(g.knight.clips[:], "Walk")
    g.clip_run  = ve.r3d_anim_find_clip(g.knight.clips[:], "Run")
    ve.r3d_model_pose_init(&g.pose, &g.knight)
    ve.r3d_anim_player_init(&g.player, g.clip_idle)
    g.player.sync_phase = true
    top: f32 = 0
    for &p in g.knight.prims { if p.skin >= 0 && p.lod == 0 { top = max(top, p.bounds_max.y) } }
    g.knight_scale = top > 0 ? KNIGHT_HEIGHT / top : 1
    fmt.printfln("templar3d: knight %d prims, %d joints, %d clips, height %.2f -> scale %.3f",
        len(g.knight.prims), len(g.knight.skins[0].joints), len(g.knight.clips), top, g.knight_scale)
    knight_rag_init(g)

    if g.strafe {
        g.kcc = ve.r3d_kcc_default()
        g.kcc.on_floor = true
        g.kcc.floor_n = {0, 1, 0}
        if !ve.r3d_humanoid3d_init(&g.hero, &g.knight, &g.kcc, g.knight_scale) || g.hero.graph_strafe < 0 {
            fmt.eprintln("templar3d: --strafe needs Idle, Walk, Run, Run_Back, Run_Left and Run_Right clips"); os.exit(1)
        }
        ve.r3d_humanoid3d_use_median_strides(&g.hero, &g.knight) // mocap clips (see ONFOOT.md)
        g.pos = {0, 0, STRAFE_RADIUS}
        pts := g.hero.graph.states[g.hero.graph_strafe].points
        for p in pts { fmt.printfln("templar3d: strafe point %-10s at (%.2f, %.2f) m/s, phase offset %.2f", g.knight.clips[p.clip].name, p.pos.x, p.pos.y, p.phase_offset) }
    }

    // --- ground: grass field + dirt road (CC0 Poly Haven via Templar) ---
    grass_mat := ve.r3d_default_material()
    grass_mat.base_color_tex  = ve.r3d_model_add_image_file(&g.ground, ASSETS + "/ground_grass_albedo.png")
    grass_mat.normal_tex      = ve.r3d_model_add_image_file(&g.ground, ASSETS + "/ground_grass_normal.png")
    grass_mat.metal_rough_tex = ve.r3d_model_add_image_file(&g.ground, ASSETS + "/ground_grass_orm.png")
    grass_mat.occlusion_tex   = grass_mat.metal_rough_tex
    grass_mat.uv_scale = {40, 40} // 160 m plane: 4 m per tile
    dirt_mat := grass_mat
    dirt_mat.base_color_tex  = ve.r3d_model_add_image_file(&g.ground, ASSETS + "/ground_dirt_albedo.png")
    dirt_mat.normal_tex      = ve.r3d_model_add_image_file(&g.ground, ASSETS + "/ground_dirt_normal.png")
    dirt_mat.metal_rough_tex = ve.r3d_model_add_image_file(&g.ground, ASSETS + "/ground_dirt_orm.png")
    dirt_mat.occlusion_tex   = dirt_mat.metal_rough_tex
    dirt_mat.uv_scale = {1, 1}
    append(&g.ground.materials, grass_mat, dirt_mat)
    plane := ve.r3d_mesh_plane(160, 32)
    ve.r3d_model_add_mesh(&g.ground, "grass", &plane, 0)
    ve.r3d_mesh_data_destroy(&plane)
    road := road_ring(LOOP_RADIUS, 1.6, 96)
    ve.r3d_model_add_mesh(&g.ground, "road", &road, 1)
    ve.r3d_mesh_data_destroy(&road)
    if g.strafe { // a weathered post at the centre to circle
        wood := ve.r3d_default_material()
        wood.base_color = {0.24, 0.17, 0.11, 1}
        wood.roughness = 0.85
        append(&g.ground.materials, wood)
        post := ve.r3d_mesh_capsule(0.13, 1.25, 20, 6)
        ve.r3d_model_add_mesh(&g.ground, "post", &post, len(g.ground.materials) - 1)
        ve.r3d_mesh_data_destroy(&post)
    }
    g.ground_gl = ve.gl3d_model_upload(&g.ground)

    // --- light, sky, post ---
    ve.gl3d_set_sun(g.r, ve.R3D_Sun{
        direction = linalg.normalize([3]f32{-0.55, -0.62, -0.42}),
        color = {3.3, 2.9, 2.35},
        enabled = true, cast_shadows = true,
        shadow_radius = 9, shadow_bias = 0.0012,
    })
    ve.gl3d_set_atmosphere(g.r, ve.R3D_Atmosphere{
        sky_zenith = {0.22, 0.40, 0.78, 1},
        sky_horizon = {0.78, 0.80, 0.82, 1},
        fog_color = {0.66, 0.70, 0.74, 1},
        fog_density = 0.011,
        sun_halo = 1.0,
    })
    g.r.ambient = {0.42, 0.46, 0.55}
    g.r.bloom_threshold = 1.2
    g.r.bloom_strength = 0.25
    g.r.exposure = 1.0
    g.r.vignette = 0.25
    g.r.saturation = 1.05
    if os.get_env("TEMPLAR3D_NOBLOOM", context.temp_allocator) == "1" { g.r.bloom = false }

    // --- cameras ---
    g.orbit = ve.r3d_orbit_camera_default()
    g.orbit.ground_y = 0
    g.orbit.want_dist = 5
    g.orbit.want_pitch = math.to_radians(f32(15))
    g.fly = ve.r3d_fly_camera_default()
    g.fly.position = {0, 2, 10}
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(55)), near_z = 0.1, far_z = 400}

    // shots in time order
    for i in 0 ..< len(g.shots) { g.shot_order[i] = i }
    for i in 1 ..< len(g.shots) {
        j := i
        for j > 0 && g.shots[g.shot_order[j - 1]].t > g.shots[g.shot_order[j]].t {
            g.shot_order[j - 1], g.shot_order[j] = g.shot_order[j], g.shot_order[j - 1]
            j -= 1
        }
    }
    g.bench_start = time.tick_now()
}

// Flat ring strip (the dirt path the knight walks), uv u across, v along.
road_ring :: proc(radius, width: f32, segs: int) -> (m: ve.R3D_Mesh_Data) {
    for i in 0 ..= segs {
        a := f32(i) / f32(segs) * math.TAU
        c, s := math.cos(a), math.sin(a)
        v := f32(i) / f32(segs) * (math.TAU * radius / 2.5) // 2.5 m per texture repeat
        r0, r1 := radius - width / 2, radius + width / 2
        append(&m.vertices,
            ve.R3D_Vertex{pos = {r0 * s, 0.015, r0 * c}, normal = {0, 1, 0}, uv = {0, v}},
            ve.R3D_Vertex{pos = {r1 * s, 0.015, r1 * c}, normal = {0, 1, 0}, uv = {width / 2.5, v}},
        )
    }
    for i in 0 ..< segs {
        b := u32(i * 2)
        append(&m.indices, b, b + 1, b + 3, b, b + 3, b + 2)
    }
    return
}

// --strafe: circle the post facing it (left, then right), back off, return.
strafe_step :: proc(g: ^Game, dt: f32) {
    lt := math.mod(g.sim_t, 12)
    to_post := -g.pos.xz
    dist := linalg.length(to_post)
    face := dist > 1e-4 ? to_post / dist : [2]f32{0, -1}
    left := [2]f32{face.y, -face.x} // the knight's left, looking at the post (right = cross(forward, up))
    want: [2]f32
    SPEED :: f32(2.6)
    switch {
    case lt < 1:    want = {}
    case lt < 5:    want = left * SPEED + face * (dist - STRAFE_RADIUS) // circle, holding the radius
    case lt < 9:    want = -left * SPEED + face * (dist - STRAFE_RADIUS)
    case lt < 10.5: want = -face * 2.2
    case lt < 12:   want = face * 2.2 * 0.9
    }
    // accelerate like a character controller (no velocity snaps)
    cur := g.vel.xz
    d := want - cur
    step := 9 * dt
    if l := linalg.length(d); l > step { d = d / l * step }
    cur += d
    g.vel = {cur.x, 0, cur.y}
    g.pos += g.vel * dt
    to_post = -g.pos.xz
    if l := linalg.length(to_post); l > 1e-4 { face = to_post / l }
    g.heading = math.atan2(face.x, face.y)
    g.kcc.vel = g.vel
    ve.r3d_humanoid3d_set_strafe(&g.hero, true, face)
    ve.r3d_humanoid3d_update(&g.hero, &g.knight, &g.kcc, dt, 0)
    ve.r3d_anim3d_evaluate(&g.hero.graph, &g.knight.skeleton, g.knight.clips[:], g.pose.local[:])
    ve.r3d_model_pose_finish(&g.pose, &g.knight)
}

step_sim :: proc(g: ^Game, dt: f32) {
    g.sim_t += dt
    if g.strafe { strafe_step(g, dt); return }
    knight_rag_script(g)
    if g.parked || g.rag.dead {
        // down, getting up or standing where it got up: no loop walk
        g.parked = true
        if !g.rag.dead && g.rag.c.state == .Animated && !g.player.cur.loop && g.player.cur.clip >= 0 && g.player.cur.time >= g.knight.clips[g.player.cur.clip].duration {
            knight_reroot(g) // the get-up travelled: stand the idle where the hips ended, facing their way
            ve.r3d_anim_play(&g.player, g.knight.clips[:], g.clip_idle, 0) // up: idle on the spot
        }
        if !g.rag.frozen { ve.r3d_anim_update(&g.player, dt) }
        ve.r3d_anim_evaluate(&g.player, &g.knight.skeleton, g.knight.clips[:], g.pose.local[:])
        knight_rag_step(g, dt)
        ve.r3d_model_pose_finish(&g.pose, &g.knight)
        return
    }
    want := scripted_gait(g.sim_t)
    if g.override > 0 { want = Gait(g.override - 1) }
    if want != g.gait {
        g.gait = want
        clip := g.clip_idle
        switch want {
        case .Idle: clip = g.clip_idle
        case .Walk: clip = g.clip_walk
        case .Run:  clip = g.clip_run
        }
        ve.r3d_anim_play(&g.player, g.knight.clips[:], clip, FADE_S)
    }
    // ground speed eases with the crossfade so the feet don't skate
    speed := gait_speed(g.gait)
    if g.player.fading && g.player.prev.clip >= 0 {
        prev := g.player.prev.clip == g.clip_run ? RUN_SPEED : (g.player.prev.clip == g.clip_walk ? WALK_SPEED : 0)
        w := ve.r3d_anim_fade_weight(&g.player)
        speed = prev + (speed - prev) * w
    }
    g.angle += speed * dt / LOOP_RADIUS
    g.pos = {LOOP_RADIUS * math.sin(g.angle), 0, LOOP_RADIUS * math.cos(g.angle)}
    g.heading = g.angle + math.PI / 2 // tangent of the loop (counter-clockwise seen from above)

    ve.r3d_anim_update(&g.player, dt)
    ve.r3d_anim_evaluate(&g.player, &g.knight.skeleton, g.knight.clips[:], g.pose.local[:])
    knight_rag_step(g, dt)
    ve.r3d_model_pose_finish(&g.pose, &g.knight)
}

knight_matrix :: proc(g: ^Game) -> linalg.Matrix4f32 {
    x := ve.R3D_Trs{
        t = g.pos,
        r = ve.r3d_quat_axis_angle({0, 1, 0}, g.heading),
        s = {g.knight_scale, g.knight_scale, g.knight_scale},
    }
    return ve.r3d_trs_matrix(x)
}

// orbit yaw that puts the camera `rel` degrees around the knight from behind
camera_yaw_for :: proc(g: ^Game, rel_deg: f32) -> f32 {
    // knight forward in world: (sin h, 0, cos h). Camera yaw y looks along
    // (sin y, 0, -cos y); "behind" means looking along the knight's forward.
    behind := math.atan2(math.sin(g.heading), -math.cos(g.heading))
    return behind + math.to_radians(rel_deg)
}

game_update :: proc(e: ^ve.Engine, dt: f64) {}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    in_ := &e.input
    dt: f32 = 1.0 / 60
    if !g.deterministic {
        now := time.tick_now()._nsec
        if g.last_ns != 0 { dt = clamp(f32(now - g.last_ns) / 1e9, 0, 0.1) }
        g.last_ns = now
    }

    // input (interactive only)
    if !g.deterministic {
        if ve.input_is_key_pressed(in_, .ESCAPE) { e.running = false }
        if ve.input_is_key_pressed(in_, .F) { g.use_fly = !g.use_fly
            if g.use_fly { g.fly.position = g.cam.position; g.fly.yaw = g.cam.yaw; g.fly.pitch = g.cam.pitch } }
        for k, i in ([]SDL.Scancode{.NUM0, .NUM1, .NUM2, .NUM3}) {
            if ve.input_is_key_pressed(in_, k) { g.override = i }
        }
        if ve.input_is_key_pressed(in_, .H) { knight_hit(g, "UpperArm.L", -knight_left(g) * 9 + {0, 1, 0}) }
        if ve.input_is_key_pressed(in_, .J) { knight_hit(g, "LowerArm.R", -knight_forward(g) * 6 + {0, 2, 0}) }
        if ve.input_is_key_pressed(in_, .G) { ve.r3d_char_ragdoll_stumble(&g.rag.c, -knight_left(g) * 28, knight_bone(g, "Chest")) }
        if ve.input_is_key_pressed(in_, .K) { knight_kill(g, -knight_forward(g) * 55 + {0, 6, 0}, "Chest") }
        if ve.input_is_key_pressed(in_, .U) { knight_get_up(g) }
        if ve.input_is_key_pressed(in_, .R) { knight_revive(g); g.parked = false }
        drag := in_.mouse_buttons[1] || in_.mouse_buttons[3]
        if g.use_fly {
            mv: [3]f32
            if ve.input_is_key_held(in_, .W) { mv.z += 1 }
            if ve.input_is_key_held(in_, .S) { mv.z -= 1 }
            if ve.input_is_key_held(in_, .D) { mv.x += 1 }
            if ve.input_is_key_held(in_, .A) { mv.x -= 1 }
            if ve.input_is_key_held(in_, .E) { mv.y += 1 }
            if ve.input_is_key_held(in_, .Q) { mv.y -= 1 }
            look := drag ? [2]f32{f32(in_.mouse_dx), f32(in_.mouse_dy)} : {}
            ve.r3d_fly_camera_update(&g.fly, mv, look, ve.input_is_key_held(in_, .LSHIFT), dt)
        } else {
            if drag { ve.r3d_orbit_camera_input(&g.orbit, f32(in_.mouse_dx) * 0.005, f32(in_.mouse_dy) * 0.004, 0) }
            if ve.input_is_key_held(in_, .Z) { ve.r3d_orbit_camera_input(&g.orbit, 0, 0, -6 * dt) }
            if ve.input_is_key_held(in_, .X) { ve.r3d_orbit_camera_input(&g.orbit, 0, 0, 6 * dt) }
        }
    }

    step_sim(g, dt)

    // camera
    shot_idx := -1
    if len(g.shots_dir) > 0 && g.next_shot < len(g.shots) {
        si := g.shot_order[g.next_shot]
        if g.sim_t + 1e-4 >= g.shots[si].t { shot_idx = si }
    }
    g.orbit.target = knight_focus(g)
    if shot_idx >= 0 {
        s := g.shots[shot_idx]
        g.orbit.damping = 0
        g.orbit.want_yaw = camera_yaw_for(g, s.yaw)
        g.orbit.want_pitch = math.to_radians(s.pitch)
        g.orbit.want_dist = s.dist
        if s.dist > 10 { g.orbit.target = g.pos + {0, 0.9, 0} }
        if g.rag.on && g.rag.dead { g.orbit.want_yaw = math.to_radians(s.yaw) } // a fixed side of the fallen body
    } else if g.deterministic && g.rag.on {
        // the ragdoll script, framed close on the struck side (clips)
        rel, dist := f32(135), f32(5)
        switch {
        case g.sim_t < 4.1: rel, dist = 245, 2.9  // left arm
        case g.sim_t < 6.0: rel, dist = 120, 2.9  // right forearm
        case g.sim_t < 8.5: rel, dist = 100, 3.8  // the shove
        case: rel, dist = 140, 4.4
        }
        g.orbit.damping = 0
        if g.rag.died_at <= 0 { g.orbit.want_yaw = camera_yaw_for(g, rel) } // held from the death on, through the get-up
        g.orbit.want_pitch = math.to_radians(f32(9))
        g.orbit.want_dist = dist
    } else if g.deterministic {
        g.orbit.damping = 0
        g.orbit.want_yaw = camera_yaw_for(g, 135)
        g.orbit.want_pitch = math.to_radians(f32(15))
        g.orbit.want_dist = 5
    }
    ve.r3d_orbit_camera_update(&g.orbit, dt)
    if g.use_fly { ve.r3d_fly_camera_apply(&g.fly, &g.cam) } else { ve.r3d_orbit_camera_apply(&g.orbit, &g.cam) }

    // draw
    r := g.r
    ve.gl3d_set_camera(r, &g.cam)
    km := knight_matrix(g)
    if g.knight_lods > 0 {
        d := max(linalg.length(g.cam.position - (g.pos + {0, 1, 0})), 0.1)
        g.knight_gl.lod = ve.r3d_lod_select(g.knight_gl.lod, g.knight_radius * g.knight_scale / d, KNIGHT_LOD_SIZES[:], g.knight_lods)
    }
    ve.gl3d_shadow_pass_begin(r, g.pos + {0, 1, 0})
    ve.gl3d_pbr_shadow_begin(r, &g.pbr)
    ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.knight_gl, &g.pose, km)
    ve.gl3d_shadow_pass_end(r)
    ve.gl3d_begin_frame(r)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.ground_gl, nil, linalg.MATRIX4F32_IDENTITY)
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.knight_gl, &g.pose, km)
    ve.gl3d_end_frame(r)
    g.frame += 1

    if len(g.frames_dir) > 0 && g.sim_t >= g.frames_from - 1e-4 {
        if g.sim_t <= g.frames_to + 1e-4 {
            save_ppm(r, fmt.tprintf("%s/f_%05d.ppm", g.frames_dir, g.frames_saved), quiet = true)
            g.frames_saved += 1
        } else { e.running = false }
    }
    if g.rag.on && len(g.shots_dir) == 0 && len(g.frames_dir) == 0 && g.sim_t >= 18 { e.running = false }
    if shot_idx >= 0 {
        path := fmt.tprintf("%s/%s.ppm", g.shots_dir, g.shots[shot_idx].name)
        save_ppm(r, path)
        g.next_shot += 1
        if g.next_shot >= min(len(g.shots), g.max_shots) { e.running = false }
    }
    if g.bench > 0 && g.frame >= g.bench {
        secs := time.duration_seconds(time.tick_since(g.bench_start))
        fmt.printfln("BENCH templar3d frames=%d seconds=%.2f avg_fps=%.1f", g.frame, secs, f64(g.frame) / secs)
        e.running = false
    }
}

save_ppm :: proc(r: ^ve.GL3D_Renderer, path: string, quiet := false) {
    w, h := int(r.width), int(r.height)
    pixels := make([]u8, w * h * 4)
    defer delete(pixels)
    ve.gl3d_read_screen(r, pixels)
    sb := strings.builder_make()
    defer strings.builder_destroy(&sb)
    fmt.sbprintf(&sb, "P6\n%d %d\n255\n", w, h)
    out := make([dynamic]u8, 0, w * h * 3 + 32)
    defer delete(out)
    append(&out, ..transmute([]u8)strings.to_string(sb))
    for y in 0 ..< h {
        sy := h - 1 - y
        for x in 0 ..< w {
            i := (sy * w + x) * 4
            append(&out, pixels[i], pixels[i + 1], pixels[i + 2])
        }
    }
    if os.write_entire_file(path, out[:]) != nil {
        fmt.eprintln("templar3d: cannot write", path)
        return
    }
    if !quiet { fmt.println("templar3d: shot ->", path) }
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    if g.rag.on && len(g.frames_dir) == 0 && len(g.shots_dir) == 0 { g.failed = !knight_rag_report(g) }
    knight_rag_destroy(g)
    ve.gl3d_model_destroy(&g.knight_gl)
    ve.gl3d_model_destroy(&g.ground_gl)
    ve.r3d_model_pose_destroy(&g.pose)
    ve.r3d_anim_player_destroy(&g.player)
    if g.strafe { ve.r3d_humanoid3d_destroy(&g.hero) }
    ve.r3d_model_destroy(&g.knight)
    ve.r3d_model_destroy(&g.ground)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_shutdown(g.r)
}

game_handle_event :: proc(e: ^ve.Engine, event: ^SDL.Event) -> bool {
    g := cast(^Game)e.user_data
    if event.type == .WINDOWEVENT && event.window.event == .RESIZED && g.r != nil {
        w, h := event.window.data1, event.window.data2
        if w > 0 && h > 0 { ve.gl3d_resize(g.r, w, h) }
    }
    return true
}

main :: proc() {
    g := new(Game)
    g.max_shots = len(SHOTS)
    g.shots = SHOTS[:]
    width, height: i32 = 1280, 720
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--strafe":
            g.strafe = true; g.shots = STRAFE_SHOTS[:]; g.max_shots = len(STRAFE_SHOTS)
        case args[i] == "--ragdoll":
            g.rag.on = true; g.shots = RAG_SHOTS[:]; g.max_shots = len(RAG_SHOTS); g.deterministic = true
        case args[i] == "--frames" && i + 1 < len(args):
            i += 1; g.frames_dir = args[i]; g.deterministic = true
        case args[i] == "--from" && i + 1 < len(args):
            i += 1; v, _ := strconv.parse_f32(args[i]); g.frames_from = v
        case args[i] == "--to" && i + 1 < len(args):
            i += 1; v, _ := strconv.parse_f32(args[i]); g.frames_to = v
        case args[i] == "--king" && i + 1 < len(args):
            i += 1; g.king_path = args[i]
        case args[i] == "--shots" && i + 1 < len(args):
            i += 1; g.shots_dir = args[i]; g.deterministic = true
        case args[i] == "--max-shots" && i + 1 < len(args):
            i += 1; g.max_shots, _ = strconv.parse_int(args[i])
        case args[i] == "--bench" && i + 1 < len(args):
            i += 1; g.bench, _ = strconv.parse_int(args[i]); g.deterministic = true
        case args[i] == "--size" && i + 1 < len(args):
            i += 1
            parts := strings.split(args[i], "x", context.temp_allocator)
            if len(parts) == 2 {
                w, _ := strconv.parse_int(parts[0]); h, _ := strconv.parse_int(parts[1])
                width, height = i32(w), i32(h)
            }
        }
    }
    if len(g.shots_dir) > 0 { os.make_directory(g.shots_dir) }
    if len(g.frames_dir) > 0 { os.make_directory(g.frames_dir); if g.frames_to <= 0 { g.frames_to = 15 } }

    config := ve.EngineConfig{
        title = "templar3d — Void Engine 3D-1 (knight, PBR, skinning)",
        width = width, height = height,
        target_fps = g.deterministic ? 1000.0 : 240.0,
        enable_hot_reload = false,
        asset_path = "assets",
        app_id = "voidengine-templar3d",
        use_opengl = true,
        gl_vsync = g.deterministic ? 0 : 1,
    }
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{
        init = game_init, update = game_update, render = game_render,
        shutdown = game_shutdown, handle_event = game_handle_event,
    }
    ve.engine_run(e)
    if g.failed { os.exit(1) }
}
