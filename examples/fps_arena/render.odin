package fps_arena

// Window, input, drawing and HUD (gl3d: PBR surfaces generated in code,
// cascaded shadows, sky and grade from a look). The arena (game.odin) only
// changes through step(); menus.odin runs the menus and the round.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

LOOK :: "clear_day"
QUALITY :: ve.R3D_Quality.Medium

BOT_TINT := [FIGHTERS][3]f32{{0.75, 0.16, 0.12}, {0.15, 0.36, 0.85}, {0.92, 0.62, 0.12}, {0.2, 0.68, 0.24}}
BOT_INK := [FIGHTERS]ve.Ui_Color{{255, 120, 110, 255}, {120, 170, 255, 255}, {255, 200, 90, 255}, {140, 230, 140, 255}}

Game :: struct {
    e:       ^ve.Engine,
    r:       ^ve.GL3D_Renderer,
    pbr:     ve.GL3D_Pbr,
    env:     ve.GL3D_Env,
    look:    ve.R3D_Look,
    ui:      ve.Ui,
    play:    Play,
    level, tracer, my_tracer, gun: ve.R3D_Model,
    level_gl, tracer_gl, my_tracer_gl, gun_gl: ve.GL3D_Model,
    fighter:    [FIGHTERS]ve.R3D_Model,
    fighter_gl: [FIGHTERS]ve.GL3D_Model,
    cam:     ve.R3D_Camera,
    acc:     f32,
    pending: Player_Input, // input gathered over render frames, given to the next arena step
    hit_t, hurt_t, flash_t, recoil_t, frag_t: f32, // HUD and view kick timers
    title_t: f32, // the title camera's drift
    shot:    string,
    shot_menu: int,
    shot_result: ve.Game_Outcome,
    frames:  int,
    relative: bool,
}

run_window :: proc(width, height: i32, seed: u64, shot: string, shot_menu: int, shot_result: ve.Game_Outcome) -> bool {
    g := new(Game)
    defer free(g)
    g.shot, g.shot_menu, g.shot_result = shot, shot_menu, shot_result
    e := ve.engine_init(ve.EngineConfig{title = TITLE, width = width, height = height, target_fps = 240, use_opengl = true, gl_prefer_46 = true, gl_vsync = 1, app_id = "fps_arena"})
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    g.play.seed = seed
    e.game_api = ve.GameAPI{init = game_init, update = proc(e: ^ve.Engine, dt: f64) {}, render = game_render, shutdown = game_shutdown, handle_event = game_handle_event}
    ve.engine_run(e)
    return true
}

basis_matrix :: proc(x, y, z, t: [3]f32) -> matrix[4, 4]f32 {
    return matrix[4, 4]f32{
        x.x, y.x, z.x, t.x,
        x.y, y.y, z.y, t.y,
        x.z, y.z, z.z, t.z,
        0, 0, 0, 1,
    }
}

add_box :: proc(m: ^ve.R3D_Model, centre, half: [3]f32, mat: int, tiling: f32 = 0.5) {
    mesh := ve.r3d_box_world_uv(centre, half, 0, tiling)
    ve.r3d_model_add_mesh(m, "box", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

add_capsule :: proc(m: ^ve.R3D_Model, centre: [3]f32, radius, half_h: f32, mat: int) {
    mesh := ve.r3d_mesh_capsule(radius, half_h, 20, 6)
    for &v in mesh.vertices { v.pos += centre }
    ve.r3d_model_add_mesh(m, "capsule", &mesh, mat)
    ve.r3d_mesh_data_destroy(&mesh)
}

plain :: proc(m: ^ve.R3D_Model, color: [3]f32, rough: f32, metal: f32 = 0, glow: [3]f32 = {}) -> int {
    mt := ve.r3d_default_material()
    mt.base_color = {color.r, color.g, color.b, 1}
    mt.roughness, mt.metallic, mt.emissive = rough, metal, glow
    append(&m.materials, mt)
    return len(m.materials) - 1
}

build_level :: proc(g: ^Game) {
    m := &g.level
    floor := ve.r3d_model_add_surface(m, .Flagstones, 256, 11, {0.62, 0.6, 0.56})
    outer := ve.r3d_model_add_surface(m, .Plaster, 256, 12, {0.78, 0.74, 0.66})
    wall := ve.r3d_model_add_surface(m, .Rock, 256, 13, {0.55, 0.53, 0.5})
    crate := ve.r3d_model_add_surface(m, .Planks, 256, 14, {0.66, 0.48, 0.3})
    for b, i in g.play.arena.boxes {
        c, h := (b.lo + b.hi) / 2, (b.hi - b.lo) / 2
        mat := i == 0 ? floor : i < 5 ? outer : b.hi.y > 2 ? wall : crate
        add_box(m, c, h, mat, i == 0 ? 0.25 : 0.5)
    }
    g.level_gl = ve.gl3d_model_upload(m)
    // fighters: a capsule body, a visor facing +x (forward at yaw 0) and a gun
    for t in 0 ..< FIGHTERS {
        f := &g.fighter[t]
        body := plain(f, BOT_TINT[t], 0.55)
        visor := plain(f, {0.08, 0.09, 0.1}, 0.2, 0.6, {0.4, 0.9, 1.0})
        metal := plain(f, {0.12, 0.12, 0.13}, 0.35, 0.9)
        add_capsule(f, {0, 0.9, 0}, 0.38, 0.5, body)
        add_box(f, {0.3, 1.5, 0}, {0.1, 0.07, 0.2}, visor)
        add_box(f, {0.5, 1.15, 0.2}, {0.32, 0.05, 0.05}, metal)
        g.fighter_gl[t] = ve.gl3d_model_upload(f)
    }
    // tracers: a unit cube stretched along the shot, glowing
    cube := ve.r3d_mesh_cube()
    t1 := plain(&g.tracer, {1, 0.85, 0.5}, 1, 0, {6, 4.5, 1.6})
    ve.r3d_model_add_mesh(&g.tracer, "tracer", &cube, t1)
    ve.r3d_mesh_data_destroy(&cube)
    g.tracer_gl = ve.gl3d_model_upload(&g.tracer)
    mine := &g.my_tracer
    cube2 := ve.r3d_mesh_cube()
    t2 := plain(mine, {0.6, 0.95, 1}, 1, 0, {2.5, 5, 6})
    ve.r3d_model_add_mesh(mine, "tracer", &cube2, t2)
    ve.r3d_mesh_data_destroy(&cube2)
    g.my_tracer_gl = ve.gl3d_model_upload(mine)
    // the gun in view (camera space: x right, y up, -z ahead)
    gm := &g.gun
    dark := plain(gm, {0.32, 0.33, 0.35}, 0.35, 0.9)
    grip := plain(gm, {0.24, 0.18, 0.13}, 0.75)
    trim := plain(gm, {0.75, 0.22, 0.14}, 0.5)
    sight := plain(gm, {0.1, 0.1, 0.1}, 0.3, 0.5, {0.2, 1.4, 0.5})
    add_box(gm, {0, 0, -0.1}, {0.022, 0.03, 0.15}, dark)       // receiver
    add_box(gm, {0, 0.004, -0.3}, {0.01, 0.01, 0.06}, dark)    // barrel
    add_box(gm, {0, -0.012, -0.2}, {0.024, 0.006, 0.05}, trim) // a stripe in the player colour
    add_box(gm, {0, -0.06, 0.0}, {0.018, 0.045, 0.022}, grip)  // grip
    add_box(gm, {0, 0.036, -0.16}, {0.005, 0.006, 0.008}, sight)
    g.gun_gl = ve.gl3d_model_upload(gm)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("fps_arena: renderer init failed"); os.exit(1) }
    ok: bool
    if g.pbr, ok = ve.gl3d_pbr_init(); !ok { os.exit(1) }
    if !ve.gl3d_env_init(&g.env, ve.r3d_quality_settings(QUALITY).shadow_res) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    g.look, _ = ve.r3d_look_by_name(LOOK)
    ve.gl3d_look_apply(g.r, &g.env, g.look, QUALITY)
    ve.ui_init(&g.ui)
    shooting := len(g.shot) > 0
    if !shooting { sound_init(e) } // audio.odin
    play_init(&g.play, g.play.seed, !shooting, FRAG_TARGET, ROUND_S, &sfx.mixer, e.window)
    if !shooting { arena_audio_init(&arena_audio, g.play.arena, &e.audio) } // audio3d.odin (the arena is reused every round)
    build_level(g)
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(f32(70)), near_z = 0.04, far_z = 200}
    if !shooting {
        ve.game_menu_open(&g.play.menu, .Title)
        return
    }
    // shots: stage the moment with the scripted pilots (check.odin)
    p := &g.play
    switch {
    case g.shot_result != .None:
        stage(p, g.shot_result == .Win, 0, true)
        g.hit_t = 0
    case g.shot_menu >= 0 && ve.Game_Menu_Page(g.shot_menu) != .Pause:
        ve.game_menu_open(&p.menu, ve.Game_Menu_Page(g.shot_menu)) // the Title's arena overview
        g.title_t = 2
    case:
        stage(p, true, 9)
        g.hit_t = 0.15
        if g.shot_menu >= 0 { ve.game_menu_open(&p.menu, .Pause) }
    }
}

// The view: first person in play; a slow drift over the yard behind the Title.
camera :: proc(g: ^Game) {
    p := &g.play
    if p.flow.state == .Title {
        t := g.title_t * 0.05
        c := [3]f32{SIZE / 2, 0, SIZE / 2}
        pos := c + [3]f32{math.cos(t) * 24, 11, math.sin(t) * 24}
        d := linalg.normalize(c + {0, 1, 0} - pos)
        g.cam.position = pos
        g.cam.yaw = math.atan2(d.x, -d.z)
        g.cam.pitch = math.asin(d.y)
        return
    }
    me := &p.arena.bots[0]
    eye := eye_of(me)
    pitch := me.pitch
    if me.dead_s > 0 { // fallen: the view drops to the floor and tilts
        k := 1 - me.dead_s / RESPAWN_S
        eye.y -= 1.2 * min(k * 3, 1)
        pitch -= 0.3 * min(k * 3, 1)
    }
    f := fwd_of(me.yaw)
    g.cam.position = eye
    g.cam.yaw = math.atan2(f.x, -f.z) // the camera's yaw 0 looks down -z
    g.cam.pitch = pitch + g.recoil_t * 0.25
}

fighter_matrix :: proc(b: ^Fighter) -> matrix[4, 4]f32 {
    return linalg.matrix4_translate_f32(b.k.pos) * linalg.matrix4_rotate_f32(-b.yaw, {0, 1, 0})
}

draw_scene :: proc(g: ^Game, shadow: bool) {
    r := g.r
    a := g.play.arena
    draw :: proc(g: ^Game, m: ^ve.GL3D_Model, mat: matrix[4, 4]f32, shadow: bool) {
        if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, m, nil, mat) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, m, nil, mat) }
    }
    draw(g, &g.level_gl, linalg.MATRIX4F32_IDENTITY, shadow)
    first_person := g.play.flow.state != .Title
    for &b, i in a.bots {
        if b.dead_s > 0 || (i == 0 && first_person) { continue }
        draw(g, &g.fighter_gl[i], fighter_matrix(&b), shadow)
    }
    if shadow { return }
    for tr in a.tracers {
        d := tr.b - tr.a
        l := linalg.length(d)
        if l < 0.05 { continue }
        x := d / l
        up := abs(x.y) > 0.9 ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0}
        y := linalg.normalize(linalg.cross(up, x))
        z := linalg.cross(x, y)
        w := f32(0.014) * (1 - tr.age / 0.4) + 0.006
        // the near part of a tracer is a streak toward the hit
        from := tr.a + d * min(tr.age * 2.5, 0.8)
        mid := (from + tr.b) / 2
        draw(g, tr.mine ? &g.my_tracer_gl : &g.tracer_gl, basis_matrix(x * linalg.length(tr.b - from), y * w, z * w, mid), false)
    }
    _ = r
}

draw_gun :: proc(g: ^Game) {
    me := &g.play.arena.bots[0]
    if g.play.flow.state == .Title || me.dead_s > 0 { return }
    right, up, fwd := ve.r3d_camera_basis(&g.cam)
    kick := g.recoil_t * 0.06
    bob := f32(0)
    if me.k.on_floor { bob = math.sin(g.play.arena.t * 9) * 0.006 * ve.r3d_kcc_horizontal_speed(&me.k) / me.k.run_speed }
    lower := me.reload_s > 0 ? math.sin(me.reload_s / RELOAD_S * math.PI) * 0.12 : 0
    pos := g.cam.position + right * 0.15 + up * (-0.14 + bob - lower) + fwd * (0.34 - kick)
    ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.gun_gl, nil, basis_matrix(right, up, -fwd, pos))
}

ink :: ve.UI_HUD_INK
shade :: ve.UI_HUD_SHADOW

draw_hud :: proc(g: ^Game) {
    ui := &g.ui
    p := &g.play
    a := p.arena
    sw, sh := f32(g.r.width), f32(g.r.height)
    k := sh / 720
    ve.ui_hud_begin(ui)
    defer g.r.ui_cmds = ve.ui_end(ui)
    if p.flow.state == .Title {
        ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
        if ve.game_menu_page(&p.menu) == .Title {
            rule := fmt.tprintf("Free for all against three bots  ·  first to %d frags  ·  4:00 on the clock", FRAG_TARGET)
            rs := ve.ui_text_size(ui, rule, 1.3 * k)
            ve.ui_text_scaled(ui, (sw - rs.x) / 2, sh * 0.22, rule, {225, 230, 238, 255}, 1.3 * k, shade)
        }
        return
    }
    me := &a.bots[0]
    // damage flash
    if g.hurt_t > 0 { ve.ui_rect(ui, {0, 0, sw, sh}, {200, 20, 10, u8(min(g.hurt_t * 300, 110))}) }
    // crosshair and hit marker
    cx, cy := math.round(sw / 2), math.round(sh / 2)
    if me.dead_s == 0 {
        gap, len_, th := math.round(6 * k), math.round(9 * k), max(math.round(2 * k), 2)
        ch := ve.Ui_Color{240, 250, 255, 230}
        ve.ui_rect(ui, {cx - gap - len_, cy - th / 2, len_, th}, ch)
        ve.ui_rect(ui, {cx + gap, cy - th / 2, len_, th}, ch)
        ve.ui_rect(ui, {cx - th / 2, cy - gap - len_, th, len_}, ch)
        ve.ui_rect(ui, {cx - th / 2, cy + gap, th, len_}, ch)
        if g.hit_t > 0 {
            hc := g.frag_t > 0 ? ve.Ui_Color{255, 90, 70, 255} : ve.Ui_Color{255, 255, 255, 255}
            for s in ([4][2]f32{{-1, -1}, {1, -1}, {-1, 1}, {1, 1}}) {
                for j in 0 ..< 4 {
                    d := (14 + f32(j) * 2.5) * k
                    ve.ui_rect(ui, {cx + s.x * d - th / 2, cy + s.y * d - th / 2, th + 1, th + 1}, hc)
                }
            }
        }
    }
    // top: the clock, your frags and the leader
    left := max(a.time_limit - a.t, 0)
    tc := clock(left)
    ts := ve.ui_text_size(ui, tc, 2.4 * k)
    ve.ui_text_scaled(ui, (sw - ts.x) / 2, 14 * k, tc, left < 30 ? ve.Ui_Color{255, 150, 120, 255} : ink, 2.4 * k, shade)
    goal := fmt.tprintf("first to %d", a.frag_target)
    gs := ve.ui_text_size(ui, goal, 1.1 * k)
    ve.ui_text_scaled(ui, (sw - gs.x) / 2, 14 * k + ts.y + 2 * k, goal, {200, 206, 216, 220}, 1.1 * k, shade)
    // scoreboard, top right
    order := [FIGHTERS]int{0, 1, 2, 3}
    for i in 1 ..< FIGHTERS { for j := i; j > 0 && a.bots[order[j]].frags > a.bots[order[j - 1]].frags; j -= 1 { order[j], order[j - 1] = order[j - 1], order[j] } }
    bx, by := sw - 230 * k, 18 * k
    ve.ui_rect(ui, {bx - 12 * k, by - 8 * k, 222 * k, (24 * FIGHTERS + 12) * k}, {10, 12, 16, 150})
    for idx, row in order {
        b := &a.bots[idx]
        ry := by + f32(row) * 24 * k
        ve.ui_rect(ui, {bx, ry + 5 * k, 10 * k, 10 * k}, BOT_INK[idx])
        col := idx == 0 ? ve.Ui_Color{255, 255, 255, 255} : ve.Ui_Color{210, 214, 222, 235}
        ve.ui_text_scaled(ui, bx + 18 * k, ry, NAMES[idx], col, 1.45 * k, shade)
        n := fmt.tprintf("%d", b.frags)
        ns := ve.ui_text_size(ui, n, 1.45 * k)
        ve.ui_text_scaled(ui, bx + 120 * k - ns.x, ry, n, col, 1.45 * k, shade)
        if b.dead_s > 0 { ve.ui_text_scaled(ui, bx + 140 * k, ry + 3 * k, "down", {170, 170, 170, 220}, 1.1 * k, shade) }
    }
    // bottom left: health; bottom right: ammo
    ve.ui_text_scaled(ui, 28 * k, sh - 74 * k, fmt.tprintf("%d", me.hp), me.hp > 35 ? ink : ve.Ui_Color{255, 120, 100, 255}, 2.6 * k, shade)
    ve.ui_text_scaled(ui, 28 * k + 70 * k, sh - 64 * k, "health", {200, 204, 212, 220}, 1.2 * k, shade)
    ve.ui_bar(ui, {28 * k, sh - 34 * k, 220 * k, 10 * k}, f32(me.hp) / 100)
    ammo := me.reload_s > 0 ? "reloading" : fmt.tprintf("%d / %d", me.ammo, MAG)
    as := ve.ui_text_size(ui, ammo, 2.4 * k)
    ve.ui_text_scaled(ui, sw - as.x - 28 * k, sh - 70 * k, ammo, me.ammo == 0 && me.reload_s == 0 ? ve.Ui_Color{255, 120, 100, 255} : ink, 2.4 * k, shade)
    if me.reload_s > 0 { ve.ui_bar(ui, {sw - 188 * k, sh - 34 * k, 160 * k, 8 * k}, 1 - me.reload_s / RELOAD_S) }
    // your frags under the health
    fs := fmt.tprintf("Frags %d", me.frags)
    ve.ui_text_scaled(ui, 28 * k, sh - 110 * k, fs, ink, 1.6 * k, shade)
    // fallen / countdown
    if me.dead_s > 0 && p.flow.state == .Play {
        who := a.killer >= 0 ? fmt.tprintf("Fragged by %s", NAMES[a.killer]) : "Fragged"
        ws := ve.ui_text_size(ui, who, 2.2 * k)
        ve.ui_text_scaled(ui, (sw - ws.x) / 2, sh * 0.36, who, BOT_INK[max(a.killer, 0)], 2.2 * k, shade)
        rs := fmt.tprintf("respawning in %.1f", me.dead_s)
        r2 := ve.ui_text_size(ui, rs, 1.4 * k)
        ve.ui_text_scaled(ui, (sw - r2.x) / 2, sh * 0.36 + ws.y + 6 * k, rs, ink, 1.4 * k, shade)
    }
    if n := ve.game_flow_countdown_number(&p.flow); n > 0 {
        t := fmt.tprintf("%d", n)
        s := ve.ui_text_size(ui, t, 6 * k)
        ve.ui_text_scaled(ui, (sw - s.x) / 2, sh * 0.3, t, ink, 6 * k, shade)
        h := fmt.tprintf("First to %d frags wins", a.frag_target)
        hs := ve.ui_text_size(ui, h, 1.6 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh * 0.3 + s.y + 10 * k, h, ink, 1.6 * k, shade)
    }
    if !p.menu.open && !p.result.open {
        key :: proc(p: ^Play, a: string) -> string { return ve.input_action_key_text(&p.controls, a) } // follows rebinding
        hint := fmt.tprintf("%s%s%s%s move  ·  mouse look  ·  left click / %s fire  ·  %s reload  ·  %s jump  ·  %s pause",
            key(p, "forward"), key(p, "left"), key(p, "back"), key(p, "right"), key(p, "fire"), key(p, "reload"), key(p, "jump"), key(p, "pause"))
        hs := ve.ui_text_size(ui, hint, 1.05 * k)
        ve.ui_text_scaled(ui, (sw - hs.x) / 2, sh - hs.y - 8 * k, hint, {200, 204, 212, 200}, 1.05 * k, shade)
    }
    ve.game_result_draw(&p.result, ui, {sw, sh}, 2.25 * k)
    ve.game_menu_draw(&p.menu, ui, {sw, sh}, 2.25 * k)
}

// Effects and sound for what the last arena step reported.
react :: proc(g: ^Game, ev: bit_set[Event], sound: bool) {
    if .Fire in ev { g.recoil_t = 1; g.flash_t = 0.05 }
    if .Hit in ev { g.hit_t = 0.18 }
    if .Frag in ev { g.frag_t = 0.4; g.hit_t = 0.4 }
    if .Hurt in ev { g.hurt_t = 0.35 }
    if sound { sound_events(ev) }
}

tick :: proc(g: ^Game, dt: f32) {
    g.hit_t = max(g.hit_t - dt, 0)
    g.frag_t = max(g.frag_t - dt, 0)
    g.hurt_t = max(g.hurt_t - dt, 0)
    g.flash_t = max(g.flash_t - dt, 0)
    g.recoil_t = max(g.recoil_t - dt * 9, 0)
    g.title_t += dt
}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    dt := f32(e.delta_time)
    p := &g.play
    if len(g.shot) == 0 {
        was := p.flow.state
        fr := play_frame(p, &e.input, dt, &sfx.mixer, e.window)
        if fr.changed { ve.audio_mixer_apply(sfx.audio, &sfx.mixer) }
        if fr.click { ve.game_sfx_play(&sfx, "click") }
        if fr.began { ve.game_sfx_play(&sfx, "go") }
        if p.quit { e.running = false }
        if was != .Countdown && p.flow.state == .Countdown { g.acc = 0; g.pending = {} }
        // mouse look: the pointer is captured only while playing
        want := fr.step && !p.menu.open && !p.result.open
        if want != g.relative { SDL.SetRelativeMouseMode(want ? true : false); g.relative = want }
        if fr.step {
            in_ := player_input(&p.controls, &e.input, dt)
            g.pending.move, g.pending.fire = in_.move, in_.fire
            g.pending.look += in_.look
            g.pending.jump |= in_.jump
            g.pending.reload |= in_.reload
            g.acc += dt
            for g.acc >= DT && ve.game_flow_playing(&p.flow) {
                step(p.arena, g.pending)
                g.pending.look, g.pending.jump, g.pending.reload = {}, false, false
                react(g, p.arena.events, true)
                play_rumble(p, &e.input, p.arena.events) // menus.odin
                if o := play_after_step(p); o != .None {
                    ve.game_sfx_play(&sfx, o == .Win ? "win" : "died")
                }
                g.acc -= DT
            }
        } else {
            g.acc = 0
            g.pending = {}
        }
        sound_step(dt)
        arena_audio_step(&arena_audio, arena_listener(&p.arena.bots[0]), dt, p.menu.open, &sfx.mixer)
        tick(g, dt)
    }
    camera(g)
    r := g.r
    ve.gl3d_env_lights_clear(&g.env)
    if g.flash_t > 0 { // the muzzle flash
        right, up, fwd := ve.r3d_camera_basis(&g.cam)
        ve.gl3d_env_light_add(&g.env, {position = g.cam.position + fwd * 0.8 + right * 0.2 - up * 0.1, color = {6, 4.5, 2}, radius = 6})
    }
    ve.gl3d_env_update(r, &g.env, &g.cam)
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue }
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, g.env.csm.light_vp[c])
        draw_scene(g, true)
    }
    ve.gl3d_env_shadow_end(r)
    ve.gl3d_set_camera(r, &g.cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    draw_scene(g, false)
    draw_gun(g)
    draw_hud(g)
    ve.gl3d_end_frame(r)
    g.frames += 1
    if len(g.shot) > 0 && g.frames >= 90 { // let auto exposure settle
        save_ppm(g, g.shot)
        e.running = false
    }
}

save_ppm :: proc(g: ^Game, path: string) {
    r := g.r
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
    if os.write_entire_file(path, strings.to_string(sb)) != nil { fmt.eprintln("fps_arena: cannot write", path); return }
    fmt.printfln("ARENA shot=%s", path)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    if g.relative { SDL.SetRelativeMouseMode(false) }
    arena_audio_destroy(&arena_audio)
    ve.ui_destroy(&g.ui)
    for &m in ([]^ve.GL3D_Model{&g.level_gl, &g.tracer_gl, &g.my_tracer_gl, &g.gun_gl}) { ve.gl3d_model_destroy(m) }
    for &m in ([]^ve.R3D_Model{&g.level, &g.tracer, &g.my_tracer, &g.gun}) { ve.r3d_model_destroy(m) }
    for i in 0 ..< FIGHTERS { ve.gl3d_model_destroy(&g.fighter_gl[i]); ve.r3d_model_destroy(&g.fighter[i]) }
    play_destroy(&g.play)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_env_destroy(&g.env)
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
