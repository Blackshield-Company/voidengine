package art_lab

// Art lab: one textured courtyard to judge materials, people and light in.
//
//   art_lab --shot FILE.ppm [--view yard|wall|roof|people|face] [--look NAME] [--quality low|medium|high|epic]
//           [--person FILE.glb]... [--clip NAME] [--wall PREFIX] [--size WxH] [--no-parallax] [--no-torch] [--frames N]
//   art_lab --bench N [same options]      frame times of the view, no picture
//
// The floor, walls and door carry generated surfaces with height maps
// (r3d_texgen.odin), the roof and the posts detail maps (r3d_detail.odin): the
// two ways a model gets parallax. --wall uses a scanned set instead for the
// back wall: PREFIX_diff, _nor_gl, _rough and _disp_1k.jpg (Poly Haven names).
// Four balls show the metal and roughness maps' range. --person stands a rigged
// glTF in the yard (repeatable), in its Idle clip if it has one; MakeHuman people
// (docs/MAKEHUMAN.md) have none and borrow the CC0 King's (or --clip NAME of
// his) through the Mixamo tables. Without any --person, everyone built into
// assets/people. Run from the repository root.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import SDL "vendor:sdl2"
import gl "vendor:OpenGL"
import ve "voidengine:core"

TORCH :: [3]f32{-1.9, 2.15, -3.55}
LAMP :: [3]f32{2.3, 1.75, 0.2} // on a post before the people: the torch only lights their backs
PEOPLE :: [?]string{"man_heavy", "woman_slim", "man_strong", "woman_strong", "man_slim", "woman_heavy"}
KING :: "examples/templar3d/assets/quaternius_king.glb"
PERSON_HEIGHT :: f32(1.78) // for models not already of human size

Person :: struct {
    model: ve.R3D_Model,
    gl:    ve.GL3D_Model,
    pose:  ve.R3D_Model_Pose,
    clip:  int,
    at:    linalg.Matrix4f32,
    eye:   [3]f32, // roughly between the eyes, world
}

Lab :: struct {
    shot, view, look, wall, move: string,
    king:     ve.R3D_Model, // whose clips people without any borrow; his bones under their Mixamo names
    king_ref: []ve.R3D_Trs, // the pose he was made in; his file rests in a frame of Idle
    quality:  ve.R3D_Quality,
    files:    [dynamic]string,
    no_parallax, no_torch: bool,
    bench, settle: int,
    r:        ^ve.GL3D_Renderer,
    pbr:      ve.GL3D_Pbr,
    env:      ve.GL3D_Env,
    yard:     ve.R3D_Model,
    yard_gl:  ve.GL3D_Model,
    people:   [dynamic]Person,
    cam:      ve.R3D_Camera,
    frame:    int,
    t_last:   time.Tick,
    ms:       [dynamic]f64,
    ok:       bool,
}

main :: proc() {
    g := new(Lab)
    g.view, g.look, g.quality, g.settle, g.move = "yard", "neutral_day", .High, 90, "Idle"
    w, h := i32(1600), i32(900)
    args := os.args[1:]
    for i := 0; i < len(args); i += 1 {
        a := args[i]
        val := ""
        if i + 1 < len(args) { val = args[i + 1] }
        ok := true
        switch a {
        case "--no-parallax": g.no_parallax = true; continue
        case "--no-torch":    g.no_torch = true; continue
        case "--shot":    g.shot = val
        case "--view":    g.view = val
        case "--look":    g.look = val; _, ok = ve.r3d_look_by_name(val)
        case "--quality": g.quality, ok = ve.r3d_quality_from_name(val)
        case "--person":  append(&g.files, val)
        case "--wall":    g.wall = val
        case "--clip":    g.move = val
        case "--bench":   g.bench, ok = strconv.parse_int(val)
        case "--frames":  g.settle, ok = strconv.parse_int(val)
        case "--size":
            k := strings.index_byte(val, 'x')
            ok = k > 0
            if ok {
                sw, ok1 := strconv.parse_int(val[:k])
                sh, ok2 := strconv.parse_int(val[k + 1:])
                ok = ok1 && ok2 && sw > 0 && sh > 0
                w, h = i32(sw), i32(sh)
            }
        case: ok = false
        }
        if !ok || val == "" { fmt.eprintln("art_lab: bad argument", a, val); os.exit(2) }
        i += 1
    }
    switch g.view {
    case "yard", "wall", "roof", "people", "face":
    case: fmt.eprintln("art_lab: --view yard|wall|roof|people|face"); os.exit(2)
    }
    if g.shot == "" && g.bench <= 0 { fmt.eprintln("art_lab: --shot FILE.ppm or --bench N"); os.exit(2) }
    if len(g.files) == 0 { // built, not committed: whoever is there
        for n in PEOPLE {
            f := fmt.aprintf("examples/art_lab/assets/people/%s.glb", n)
            if os.exists(f) { append(&g.files, f) } else { delete(f) }
        }
        if len(g.files) == 0 { fmt.eprintln("art_lab: no people yet, tools/makehuman-people.sh builds them (docs/MAKEHUMAN.md)") }
    }
    e := ve.engine_init(ve.EngineConfig{title = "art_lab", width = w, height = h, target_fps = 1000, use_opengl = true, gl_prefer_46 = true, gl_vsync = 0, app_id = "art_lab"})
    e.user_data = g
    e.game_api = ve.GameAPI{init = lab_init, update = proc(e: ^ve.Engine, dt: f64) {}, render = lab_render, shutdown = lab_shutdown, handle_event = proc(e: ^ve.Engine, ev: ^SDL.Event) -> bool { return true }}
    ve.engine_run(e)
    ve.engine_shutdown(e)
    if !g.ok { os.exit(1) }
}

fail :: proc(args: ..any) {
    fmt.eprint("art_lab: ")
    fmt.eprintln(..args)
    os.exit(1)
}

plain :: proc(m: ^ve.R3D_Model, color: [3]f32, rough: f32, metal: f32 = 0, glow: [3]f32 = {}, detail := ve.R3D_Detail.None) -> int {
    mt := ve.r3d_default_material()
    mt.base_color = {color.r, color.g, color.b, 1}
    mt.roughness, mt.metallic, mt.emissive, mt.detail = rough, metal, glow, detail
    append(&m.materials, mt)
    return len(m.materials) - 1
}

box :: proc(m: ^ve.R3D_Model, centre, half: [3]f32, mat: int, tiling: f32 = 0.5) {
    mesh := ve.r3d_box_world_uv(centre, half, 0, tiling)
    ve.r3d_model_add_mesh(m, "box", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

// A slab tilted about x (a roof side); its pitch in radians.
slab :: proc(m: ^ve.R3D_Model, centre, half: [3]f32, pitch: f32, mat: int) {
    mesh := ve.r3d_box_world_uv({}, half)
    c, s := math.cos(pitch), math.sin(pitch)
    for &v in mesh.vertices {
        v.pos = centre + {v.pos.x, v.pos.y * c - v.pos.z * s, v.pos.y * s + v.pos.z * c}
        v.normal = {v.normal.x, v.normal.y * c - v.normal.z * s, v.normal.y * s + v.normal.z * c}
    }
    ve.r3d_model_add_mesh(m, "roof", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

// A scanned wall: PREFIX_diff_1k.jpg and its companions.
scanned :: proc(m: ^ve.R3D_Model, prefix: string, relief: f32) -> int {
    img :: proc(m: ^ve.R3D_Model, prefix, kind: string) -> int {
        i := ve.r3d_model_add_image_file(m, fmt.tprintf("%s_%s_1k.jpg", prefix, kind))
        if i < 0 { fail("cannot read", prefix, kind) }
        return i
    }
    mt := ve.r3d_default_material()
    mt.base_color_tex = img(m, prefix, "diff")
    mt.normal_tex = img(m, prefix, "nor_gl")
    mt.metal_rough_tex = img(m, prefix, "rough") // grey: G is the roughness, metallic stays 0
    mt.height_tex = img(m, prefix, "disp")
    mt.parallax = relief
    append(&m.materials, mt)
    return len(m.materials) - 1
}

build_yard :: proc(g: ^Lab) {
    m := &g.yard
    floor := ve.r3d_model_add_surface(m, .Flagstones, 512, 21, {0.42, 0.40, 0.37}, relief = 0.05)
    stone := g.wall != "" ? scanned(m, g.wall, 0.08) : ve.r3d_model_add_surface(m, .Flagstones, 512, 5, {0.50, 0.45, 0.38}, relief = 0.06)
    lime := ve.r3d_model_add_surface(m, .Plaster, 512, 23, {0.66, 0.60, 0.50}, relief = 0.02)
    door := ve.r3d_model_add_surface(m, .Planks, 512, 25, {0.36, 0.24, 0.14}, relief = 0.02)
    tiles := plain(m, {0.36, 0.13, 0.08}, 0.8, detail = .Tiles)
    beam := plain(m, {0.17, 0.11, 0.07}, 0.8, detail = .Wood)
    iron := plain(m, {0.10, 0.10, 0.11}, 0.55, 1)
    flame := plain(m, {1, 0.6, 0.2}, 1, 0, g.no_torch ? [3]f32{} : [3]f32{22, 9, 2.2})
    box(m, {0, -0.25, 0}, {9, 0.25, 9}, floor, 0.4)
    box(m, {0, 1.6, -4}, {4.5, 1.6, 0.25}, stone, 0.5) // the house front
    box(m, {-4.25, 1.6, -0.5}, {0.25, 1.6, 3.25}, lime, 0.5) // the yard's side
    box(m, {1.9, 1.05, -3.74}, {0.55, 1.05, 0.05}, door, 0.6)
    for x in ([2]f32{1.25, 2.55}) { box(m, {x, 1.15, -3.68}, {0.1, 1.15, 0.12}, beam) }
    box(m, {1.9, 2.35, -3.68}, {0.8, 0.1, 0.14}, beam)
    slab(m, {0, 4.05, -4.45}, {4.8, 0.07, 1.5}, math.to_radians(f32(42)), tiles)
    // the torch: bracket, bowl, flame
    box(m, {TORCH.x, TORCH.y - 0.22, -3.67}, {0.025, 0.025, 0.13}, iron)
    box(m, {TORCH.x, TORCH.y - 0.17, TORCH.z}, {0.06, 0.05, 0.06}, iron)
    box(m, {TORCH.x, TORCH.y - 0.03, TORCH.z}, {0.03, 0.08, 0.03}, flame)
    box(m, {LAMP.x, 0.78, LAMP.z}, {0.035, 0.78, 0.035}, beam)
    box(m, {LAMP.x, LAMP.y - 0.17, LAMP.z}, {0.06, 0.03, 0.06}, iron)
    box(m, {LAMP.x, LAMP.y - 0.05, LAMP.z}, {0.03, 0.09, 0.03}, flame)
    // metal and roughness: polished steel, brushed iron, gold, a plain dielectric
    balls := [4]int{plain(m, {0.77, 0.78, 0.78}, 0.08, 1), plain(m, {0.56, 0.57, 0.58}, 0.45, 1), plain(m, {1.0, 0.77, 0.34}, 0.25, 1), plain(m, {0.5, 0.5, 0.5}, 0.4)}
    for mat, i in balls {
        s := ve.r3d_mesh_capsule(0.2, 0, 48, 24)
        for &v in s.vertices { v.pos += {-3.4 + 0.55 * f32(i), 0.2, -2.9} }
        ve.r3d_model_add_mesh(m, "ball", &s, mat)
        ve.r3d_mesh_data_destroy(&s)
    }
    g.yard_gl = ve.gl3d_model_upload(m)
}

// A clip of the King on another body: his bones get the Mixamo names they
// stand for, then the way is a Mixamo clip's (docs/MIXAMO.md).
borrow_clip :: proc(g: ^Lab, p: ^Person) {
    if len(g.king.clips) == 0 {
        ok: bool
        g.king, ok = ve.r3d_model_load(KING)
        if !ok { fail("cannot load", KING) }
        g.king_ref = ve.r3d_model_bind_pose(&g.king)
        for &n in g.king.skeleton.names {
            for pair in ve.R3D_RETARGET_MIXAMO_QUATERNIUS { if pair.dst == n { delete(n); n = strings.clone(pair.src); break } }
        }
    }
    ci := ve.r3d_anim_find_clip(g.king.clips[:], g.move)
    if ci < 0 { fail("the King has no clip", g.move) }
    clip := ve.r3d_retarget_clip(&g.king.skeleton, &g.king.clips[ci], &p.model.skeleton, ve.r3d_retarget_mixamo_pairs(&p.model.skeleton), aim = ve.R3D_RETARGET_MIXAMO_AIM[:], src_ref = g.king_ref)
    append(&p.model.clips, clip)
    p.clip = len(p.model.clips) - 1
}

add_person :: proc(g: ^Lab, file: string, index, count: int) {
    append(&g.people, Person{clip = -1})
    p := &g.people[len(g.people) - 1]
    ok: bool
    p.model, ok = ve.r3d_model_load(file)
    if !ok { fail("cannot load", file) }
    if len(p.model.skins) > 0 && len(p.model.skins[0].joints) > ve.GL3D_PBR_MAX_JOINTS { fmt.eprintfln("art_lab: %s has %d joints, the renderer takes %d", file, len(p.model.skins[0].joints), ve.GL3D_PBR_MAX_JOINTS) }
    for &mt in p.model.materials {
        if strings.contains(strings.to_lower(mt.name, context.temp_allocator), "skin") { mt.wrap, mt.subsurface = 0.35, 0.5 }
    }
    lo, hi := [3]f32{1e9, 1e9, 1e9}, [3]f32{-1e9, -1e9, -1e9}
    for q in p.model.prims { lo, hi = linalg.min(lo, q.bounds_min), linalg.max(hi, q.bounds_max) }
    tall := hi.y - lo.y
    k := tall > 1.4 && tall < 2.2 ? f32(1) : PERSON_HEIGHT / max(tall, 0.01)
    x := (f32(index) - f32(count - 1) / 2) * min(0.95, 4.6 / f32(count)) - 0.2
    p.at = linalg.matrix4_translate_f32({x, -lo.y * k, -1.6}) * linalg.matrix4_rotate_f32(math.to_radians(f32(8 - 6 * index)), {0, 1, 0}) * linalg.matrix4_scale_f32({k, k, k})
    p.eye = {x, tall * k * 0.935, -1.5}
    p.gl = ve.gl3d_model_upload(&p.model)
    ve.r3d_model_pose_init(&p.pose, &p.model)
    p.clip = ve.r3d_anim_find_clip(p.model.clips[:], g.move)
    if p.clip < 0 && len(p.model.clips) == 0 { borrow_clip(g, p) }
    fmt.printfln("ART person=%s joints=%d materials=%d clips=%d height=%.2f", file, len(p.model.skins) > 0 ? len(p.model.skins[0].joints) : 0, len(p.model.materials), len(p.model.clips), tall * k)
}

look_at :: proc(cam: ^ve.R3D_Camera, from, at: [3]f32, fov: f32) {
    d := linalg.normalize(at - from)
    cam.position = from
    cam.yaw = math.atan2(d.x, -d.z)
    cam.pitch = math.asin(clamp(d.y, -1, 1))
    cam.fov_y = math.to_radians(fov)
}

lab_init :: proc(e: ^ve.Engine) {
    g := cast(^Lab)e.user_data
    q := ve.r3d_quality_settings(g.quality)
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fail("no renderer") }
    ok: bool
    if g.pbr, ok = ve.gl3d_pbr_init(); !ok { fail("no PBR program") }
    if !ve.gl3d_env_init(&g.env, q.shadow_res) { fail("no environment") }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    look, _ := ve.r3d_look_by_name(g.look)
    ve.gl3d_look_apply(g.r, &g.env, look, g.quality)
    g.pbr.detail_normal = q.detail_normal
    g.pbr.parallax = g.no_parallax ? 0 : q.parallax
    if q.detail_normal > 0 { ve.gl3d_pbr_detail_maps_init(&g.pbr) }
    build_yard(g)
    for f, i in g.files { add_person(g, f, i, len(g.files)) }
    g.cam = {near_z = 0.05, far_z = 400}
    switch g.view {
    case "yard":   look_at(&g.cam, {3.4, 1.9, 3.4}, {-0.6, 1.35, -3}, 50)
    case "wall":   look_at(&g.cam, {-3.3, 1.5, -2.6}, {-0.4, 0.9, -4}, 55)
    case "roof":   look_at(&g.cam, {-2.6, 3.0, -1.0}, {0.2, 3.9, -4.2}, 45)
    case "people": look_at(&g.cam, {0.3, 1.45, 1.6 + 0.35 * f32(max(len(g.files) - 3, 0))}, {-0.2, 0.95, -1.6}, 42)
    case "face":
        if len(g.people) == 0 { fail("--view face needs a person") }
        eye := g.people[0].eye
        look_at(&g.cam, eye + {0.28, 0.02, 0.85}, eye - {0, 0.05, 0}, 28)
    }
    g.t_last = time.tick_now()
}

draw_all :: proc(g: ^Lab, shadow: bool) {
    if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.yard_gl, nil, linalg.MATRIX4F32_IDENTITY) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.yard_gl, nil, linalg.MATRIX4F32_IDENTITY) }
    for &p in g.people {
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &p.gl, &p.pose, p.at) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, &p.gl, &p.pose, p.at) }
    }
}

lab_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Lab)e.user_data
    r := g.r
    t := f32(g.frame) / 60
    for &p in g.people {
        if p.clip >= 0 { ve.r3d_anim_clip_sample(&p.model.skeleton, &p.model.clips[p.clip], t, true, p.pose.local[:]) }
        ve.r3d_model_pose_finish(&p.pose, &p.model)
    }
    look, _ := ve.r3d_look_by_name(g.look)
    ve.gl3d_env_lights_clear(&g.env)
    if !g.no_torch {
        flicker := 1 + 0.06 * math.sin(t * 11) + 0.04 * math.sin(t * 23 + 1)
        k := max(look.accent_light, 1.2) * flicker
        ve.gl3d_env_light_add(&g.env, {position = TORCH + {0, 0.08, 0.05}, radius = 9, color = [3]f32{1.0, 0.52, 0.2} * k, cast_shadows = true})
        ve.gl3d_env_light_add(&g.env, {position = LAMP + {0, 0.08, 0}, radius = 7, color = [3]f32{1.0, 0.56, 0.24} * k * 0.6, cast_shadows = true})
        n := ve.gl3d_env_point_shadows_pick(&g.env, g.cam.position)
        for slot in 0 ..< n {
            for face in 0 ..< 6 {
                vp, _, _ := ve.gl3d_env_point_shadow_face(&g.env, slot, face)
                ve.gl3d_pbr_shadow_begin_vp(&g.pbr, vp)
                draw_all(g, true)
            }
        }
        if n > 0 { ve.gl3d_env_shadow_end(r) }
    }
    ve.gl3d_env_update(r, &g.env, &g.cam)
    for cc in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, cc) { continue }
        ve.gl3d_env_shadow_begin(&g.env, cc)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[cc])
        draw_all(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    draw_all(g, false)
    ve.gl3d_end_frame(r)
    g.frame += 1
    if g.bench > 0 {
        gl.Finish() // the GPU's time, not only the submission's
        now := time.tick_now()
        if g.frame > g.settle { append(&g.ms, time.duration_milliseconds(time.tick_diff(g.t_last, now))) }
        g.t_last = now
        if len(g.ms) < g.bench { return }
        slice.sort(g.ms[:])
        n := len(g.ms)
        fmt.printfln("ART bench view=%s look=%s quality=%v size=%dx%d parallax=%v frames=%d ms p50=%.2f p95=%.2f p99=%.2f",
            g.view, g.look, g.quality, r.width, r.height, !g.no_parallax, n, g.ms[n / 2], g.ms[n * 95 / 100], g.ms[n * 99 / 100])
        g.ok = true
        e.running = false
    } else if g.frame >= g.settle { // auto exposure and TAA have settled
        g.ok = save_ppm(r, g.shot)
        fmt.printfln("ART shot=%s view=%s look=%s", g.shot, g.view, g.look)
        e.running = false
    }
}

save_ppm :: proc(r: ^ve.GL3D_Renderer, path: string) -> bool {
    w, h := int(r.width), int(r.height)
    px := make([]u8, w * h * 4)
    defer delete(px)
    ve.gl3d_read_screen(r, px)
    head := fmt.tprintf("P6\n%d %d\n255\n", w, h)
    out := make([]u8, len(head) + w * h * 3)
    defer delete(out)
    copy(out, head)
    for y in 0 ..< h {
        for x in 0 ..< w {
            s, d := ((h - 1 - y) * w + x) * 4, len(head) + (y * w + x) * 3
            out[d], out[d + 1], out[d + 2] = px[s], px[s + 1], px[s + 2]
        }
    }
    if os.write_entire_file(path, out) != nil { fmt.eprintln("art_lab: cannot write", path); return false }
    return true
}

lab_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Lab)e.user_data
    for &p in g.people {
        ve.gl3d_model_destroy(&p.gl)
        ve.r3d_model_pose_destroy(&p.pose)
        ve.r3d_model_destroy(&p.model)
    }
    delete(g.king_ref)
    ve.r3d_model_destroy(&g.king)
    ve.gl3d_model_destroy(&g.yard_gl)
    ve.r3d_model_destroy(&g.yard)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_shutdown(g.r)
}
