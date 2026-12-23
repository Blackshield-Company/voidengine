package topdown_rpg

// Window, input, drawing, lights, particles, sound and HUD on the SDL 2D
// renderer. Menus (title, pause, settings, controls) are in menus.odin; the
// ability bar, bag, journal, tracker and tweens in kit_ui.odin.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
left: A LEFT PAD_DPAD_LEFT
right: D RIGHT PAD_DPAD_RIGHT
up: W UP PAD_DPAD_UP
down: S DOWN PAD_DPAD_DOWN
attack: J F PAD_X
dash: SPACE PAD_A
talk: E PAD_Y
ability_1: NUM1 PAD_LEFTSHOULDER
ability_2: NUM2 PAD_RIGHTSHOULDER
ability_3: NUM3 Q
drink: R PAD_B
inventory: TAB PAD_BACK
journal: L
save: F5
load: F9
post: F7
lights: F8
pause: ESCAPE PAD_START
axis move_x: -left +right PAD_LEFTX
axis move_y: -up +down PAD_LEFTY
# menus (ve.ui_menu_nav_actions): confirm is Enter / pad A, not Space (dash) or J (attack)
menu_up: UP W PAD_DPAD_UP PAD_LEFTY-
menu_down: DOWN S PAD_DPAD_DOWN PAD_LEFTY+
menu_left: LEFT A PAD_DPAD_LEFT PAD_LEFTX-
menu_right: RIGHT D PAD_DPAD_RIGHT PAD_LEFTX+
menu_confirm: RETURN KP_ENTER PAD_A
menu_back: ESCAPE BACKSPACE PAD_B
# the bag: confirm picks up / places, inv_half picks up half / places one
inv_half: LSHIFT RSHIFT PAD_Y
`

Game :: struct {
    e:        ^ve.Engine,
    sim:      Sim,
    seed:     u64,
    cam:      ve.Camera2D,
    controls: ve.Input_Action_Map,
    ui:       ve.Ui,
    time:     f32,
    talk_t:   f32, // > 0: the warden's line is on screen
    notices:  ve.Ui_Notices,
    post:     ve.Post2D,
    lights:   ve.Light2D_Map,
    sparks, dust: ve.ParticleEmitter,
    tex:      Sprites,
    data_dir: string,
    mixer:    ve.Audio_Mixer, // buses: Music (the adaptive music), Sfx, Ui; every sound is generated at start
    menu:     ve.Game_Menu,   // title / pause / settings / controls (menus.odin)
    kit:      Kit_Ui,         // ability bar, bag, journal, damage numbers, tweens (kit_ui.odin)
    music:    Music,          // adaptive music on the audio stream (music.odin)
    touch:    ve.Touch_Controls, // on-screen stick and buttons (touch.odin)
    play:     ve.Playtest_Run,   // the last ten seconds, replayable (playtest.odin)
    bag_seen: [dynamic]u8,       // the bag and tracked quest after the last tick (playtest.odin)
}

Sprites :: struct { hero, slime, warden, key: ^SDL.Texture }

PAL := [?]ve.Pixel_Color{
    {'k', {20, 18, 24, 255}}, {'s', {196, 200, 212, 255}}, {'S', {136, 142, 160, 255}}, {'r', {170, 28, 36, 255}},
    {'f', {230, 196, 160, 255}}, {'g', {96, 190, 88, 255}}, {'G', {52, 120, 60, 255}}, {'w', {236, 250, 230, 255}},
    {'b', {84, 60, 40, 255}}, {'y', {236, 196, 72, 255}}, {'Y', {170, 120, 30, 255}}, {'c', {58, 72, 120, 255}},
}

HERO_ROWS := [?]string{
    "....kkkk....",
    "...kssssk...",
    "..kssSSssk..",
    "..ksSkkSsk..",
    "..kssssssk..",
    "...kssssk...",
    "..krrsSrrk..",
    ".ksrrrrrrsk.",
    ".ksrrssrrsk.",
    "..krrrrrrk..",
    "..kSSkkSSk..",
    "..kkk..kkk..",
}
SLIME_ROWS := [?]string{
    "....kkkk....",
    "..kkggggkk..",
    ".kggwgggggk.",
    ".kgwwggggGk.",
    "kggggkggkgGk",
    "kggggkggkgGk",
    "kgggggggggGk",
    "kGgggggggGGk",
    ".kGGGGGGGGk.",
    "..kkkkkkkk..",
}
WARDEN_ROWS := [?]string{
    "....kkkk....",
    "...kffffk...",
    "...kfkkfk...",
    "...kffffk...",
    "..kbbbbbbk..",
    ".kbccccccbk.",
    ".kbccyyccbk.",
    ".kbccccccbk.",
    "..kccccccbk.",
    "..kbbbbbbk..",
    "..kcck.kcck.",
    "..kkk...kkk.",
    "............",
    "............",
}
KEY_ROWS := [?]string{
    ".kkk.......",
    "kyYyk......",
    "kY.Ykkkkkkk",
    "kyYyyyyyyyk",
    ".kkk.kYk.Yk",
    ".....k.k.k.",
}

run_window :: proc(seed: u64) {
    g := new(Game)
    g.seed = seed
    config := ve.EngineConfig{title = TITLE, width = VIEW_W * 3, height = VIEW_H * 3, target_fps = 60, app_id = APP_ID}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, update = game_update, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

game_setup :: proc(g: ^Game, ren: ^SDL.Renderer) {
    sim_init(&g.sim, g.seed)
    if ok, line := ve.input_action_map_load_text(&g.controls, CONTROLS); !ok { fmt.eprintfln("%s: CONTROLS line %d does not parse", APP_ID, line) }
    g.cam = ve.camera2d_make(VIEW_W, VIEW_H)
    ve.camera2d_set_bounds(&g.cam, ve.Rect2{0, 0, f32(g.sim.grid.width) * TILE, f32(g.sim.grid.height) * TILE})
    ve.camera2d_snap_to(&g.cam, ve.topdown_centre(g.sim.hero.body))
    ve.ui_init(&g.ui)
    if post_look != "off" { g.post.settings, _ = ve.post2d_from_look_name(post_look) }
    ve.light2d_occluders_from_grid(&g.lights, &g.sim.grid)
    g.sparks = ve.particle_preset_sparks()
    g.dust = ve.particle_preset_dust({120, 116, 110})
    ve.particle_emitter_seed(&g.sparks, g.seed)
    ve.particle_emitter_seed(&g.dust, g.seed + 1)
    kit_ui_init(&g.kit)
    touch_setup(&g.touch)
    playtest_setup(g)
    if ren == nil { return } // the scripted input check: no drawing
    g.tex = {
        hero = ve.pixel_sprite_texture(ren, HERO_ROWS[:], PAL[:]),
        slime = ve.pixel_sprite_texture(ren, SLIME_ROWS[:], PAL[:]),
        warden = ve.pixel_sprite_texture(ren, WARDEN_ROWS[:], PAL[:]),
        key = ve.pixel_sprite_texture(ren, KEY_ROWS[:], PAL[:]),
    }
}

game_teardown :: proc(g: ^Game) {
    for t in ([]^SDL.Texture{g.tex.hero, g.tex.slime, g.tex.warden, g.tex.key}) { if t != nil { SDL.DestroyTexture(t) } }
    ve.post2d_destroy(&g.post)
    ve.light2d_destroy(&g.lights)
    ve.particle_emitter_destroy(&g.sparks)
    ve.particle_emitter_destroy(&g.dust)
    kit_ui_destroy(&g.kit)
    ve.ui_destroy(&g.ui)
    ve.input_action_map_destroy(&g.controls)
    music_teardown(&g.music)
    playtest_teardown(g)
    sim_destroy(&g.sim)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    SDL.RenderSetLogicalSize(e.renderer, VIEW_W, VIEW_H)
    game_setup(g, e.renderer)
    sounds_register(g)
    settings_load(g) // volumes, window mode and rebound controls (settings.cfg, controls.cfg)
    menu_open(g, .Title)
}

// Sound, all generated in code (nothing to license; swap in files with
// ve.audio_load_sound): engine effect kinds and two recipes; the
// music is adaptive (music.odin). Without audio (no device, headless) registering does
// nothing and playing is silent.
sounds_register :: proc(g: ^Game) {
    a := &g.e.audio
    g.mixer = ve.audio_mixer_make()
    g.mixer.bus[.Music] = 0.5
    ve.audio_sfx_register(a, "swing", .Swing, 3)
    ve.audio_sfx_register(a, "hit", .Hit, 3)
    ve.audio_sfx_register(a, "hurt", .Hurt, 2)
    ve.audio_sfx_register(a, "death", .Death, 2)
    ve.audio_sfx_register(a, "pickup", .Pickup, 1)
    ve.audio_sfx_register(a, "click", .Click, 1)
    ve.audio_sfx_register(a, "drop", .Power_Up, 1)
    ve.audio_sfx_register(a, "talk", .Beep, 1)
    // the iron door: a low grinding saw under rumbling noise
    ve.audio_sfx_register_recipe(a, "door", {length = 0.9, attack = 0.02, tone_gain = 0.35, tone_wave = .Saw, tone_hz = {95, 62}, tone_decay = 2.2,
        noise_gain = 0.5, noise_hz = {420, 160}, noise_q = 0.7, noise_decay = 2.5, spread = 0.04}, 1)
    // dash: a short airy whoosh
    ve.audio_sfx_register_recipe(a, "dash", {length = 0.2, attack = 0.01, noise_gain = 0.55, noise_hz = {900, 2600}, noise_q = 0.4, noise_decay = 14, spread = 0.1}, 2)
    music_setup(&g.music, a, &g.mixer)
}

// Play a generated sound (no-op without a window / audio, e.g. in shots).
sound :: proc(g: ^Game, name: string, bus: ve.Audio_Bus = .Sfx, gain: f32 = 1) {
    if g.e == nil { return }
    ve.audio_mixer_play(&g.e.audio, &g.mixer, name, bus, gain)
}

game_update :: proc(e: ^ve.Engine, dt: f64) {
    g := cast(^Game)e.user_data
    pressed :: proc(g: ^Game, a: string) -> bool { return ve.input_action_pressed(&g.controls, &g.e.input, a) }
    touch_step(g) // the on-screen controls claim their fingers and feed the actions (touch.odin)
    // menus first: while one is open (and on the frame it closes) the simulation waits
    ve.tweens_step(&g.kit.tw_ui, STEP)
    abilities_watch(g, STEP)
    // an open bag or journal comes first (its Esc closes it, not the game);
    // then the menus, then the keys that open a panel; all of them pause
    handled := g.kit.panel != .None && panel_update(g)
    if !handled { handled = menu_update(g, 1) }
    if g.menu.open && !g.kit.menu_seen { kit_ui_open_anim(&g.kit, true) }
    g.kit.menu_seen = g.menu.open
    if handled || panel_update(g) {
        music_step(&g.music, &g.sim, &g.mixer, paused = g.menu.open)
        ve.audio_mixer_step(&g.mixer, STEP)
        ve.audio_mixer_apply(&e.audio, &g.mixer)
        return
    }
    if pressed(g, "post") { g.post.settings.enabled = !g.post.settings.enabled && post_look != "off" }
    if pressed(g, "lights") { lights_on = !lights_on }
    quick_save_load(g)
    in_ := Sim_Input{
        move = ve.input_axis_vector(&g.controls, &e.input, "move_x", "move_y"),
        attack = pressed(g, "attack"),
        dash = pressed(g, "dash"),
        talk = pressed(g, "talk"),
        drink = pressed(g, "drink"),
    }
    for i in 1 ..= 3 { if pressed(g, fmt.tprintf("ability_%d", i)) { in_.ability = i } }
    playtest_tick(g, in_) // records the tick and runs sim_step and view_step
    react(g)
    tick(g, STEP)
    music_step(&g.music, &g.sim, &g.mixer)
    ve.audio_mixer_step(&g.mixer, STEP)
    ve.audio_mixer_apply(&e.audio, &g.mixer)
}

tick :: proc(g: ^Game, dt: f32) {
    g.time += dt
    g.talk_t = max(g.talk_t - dt, 0)
    ve.ui_notices_tick(&g.notices, dt)
    ve.tweens_step(&g.kit.tw, dt)
    ve.particle_emitter_step(&g.sparks, dt)
    ve.particle_emitter_step(&g.dust, dt)
}

// The camera's tick: shake from what happened, then follow the hero. Stepped
// with the simulation so a replay sees through the same camera.
view_step :: proc(g: ^Game) {
    ev := g.sim.events
    if .Hit_Slime in ev { ve.camera2d_add_trauma(&g.cam, 0.2) }
    if .Hero_Hurt in ev { ve.camera2d_add_trauma(&g.cam, 0.35) }
    if .Battle_Cry in ev { ve.camera2d_add_trauma(&g.cam, 0.15) }
    ve.camera2d_update(&g.cam, ve.topdown_centre(g.sim.hero.body), 0, STEP)
}

Event_Sound :: struct { name: string, bus: ve.Audio_Bus, gain: f32 }

// The sound of an event (played by react, listed in the playtest trace); the
// step picks the variant. None of them has a place: they are heard anywhere.
event_sound :: proc(e: Sim_Event, step: int) -> (snd: Event_Sound, ok: bool) {
    #partial switch e {
    case .Talk:            return {"talk_0", .Ui, 0.6}, true
    case .Swing:           return {fmt.tprintf("swing_%d", step % 3), .Sfx, 0.7}, true
    case .Hit_Slime:       return {fmt.tprintf("hit_%d", step % 3), .Sfx, 1}, true
    case .Hero_Hurt:       return {fmt.tprintf("hurt_%d", step % 2), .Sfx, 1}, true
    case .Dash:            return {fmt.tprintf("dash_%d", step % 2), .Sfx, 0.6}, true
    case .Slime_Died:      return {fmt.tprintf("death_%d", step % 2), .Sfx, 0.8}, true
    case .Key_Drop:        return {"drop_0", .Sfx, 0.6}, true
    case .Key_Taken:       return {"pickup_0", .Sfx, 1}, true
    case .Door_Open:       return {"door_0", .Sfx, 1}, true
    case .Exit:            return {"pickup_0", .Sfx, 0.8}, true
    case .Mend:            return {"pickup_0", .Sfx, 0.5}, true
    case .Battle_Cry:      return {"drop_0", .Sfx, 0.6}, true
    case .Ember:           return {"dash_0", .Sfx, 0.6}, true
    case .Ability_Refused: return {"click_0", .Ui, 0.4}, true
    case .Drink:           return {"pickup_0", .Sfx, 0.5}, true
    }
    return
}

react :: proc(g: ^Game) {
    s := &g.sim
    ev := s.events
    hc := ve.topdown_centre(s.hero.body)
    for e in ev { if snd, ok := event_sound(e, s.steps); ok { sound(g, snd.name, snd.bus, snd.gain) } }
    if .Talk in ev { g.talk_t = 3 }
    if .Hit_Slime in ev {
        f := s.hero.mover.facing
        at := hc + f * 14
        ve.particle_burst_dir(&g.sparks, at, 12, math.atan2(f.y, f.x), 1.8)
    }
    if .Dash in ev { ve.particle_burst_dir(&g.dust, {hc.x, s.hero.body.y + s.hero.body.h}, 8, -math.PI / 2, 2.6) }
    if .Slime_Died in ev { ve.particle_burst_dir(&g.dust, hc + s.hero.mover.facing * 16, 10, -math.PI / 2, 3) }
    if .Key_Drop in ev { ve.ui_notice_push(&g.notices, "The last slime dropped a key", 3) }
    if .Key_Taken in ev { ve.ui_notice_push(&g.notices, "Cellar key", 2) }
    if .Door_Open in ev { ve.ui_notice_push(&g.notices, "The iron door opens", 2.5) }
    if .Exit in ev { ve.ui_notice_push(&g.notices, "Out of the cellar", 4) }
    kit_react(g)
}

hash01 :: proc(x, y: int) -> f32 { h := u32(x * 73856093 ~ y * 19349663); h ~= h >> 13; h *= 0x5bd1e995; h ~= h >> 15; return f32(h & 0xffff) / 65535 }

fill :: proc(ren: ^SDL.Renderer, x, y, w, h: f32, c: [3]u8, a: u8 = 255) {
    SDL.SetRenderDrawColor(ren, c.r, c.g, c.b, a)
    r := SDL.FRect{x, y, w, h}
    SDL.RenderFillRectF(ren, &r)
}

tile_at :: proc(x, y: int) -> u8 {
    if y < 0 || y >= len(LEVEL) || x < 0 || x >= len(LEVEL[y]) { return '#' }
    return LEVEL[y][x]
}

draw_world :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.sim
    o := ve.camera2d_view_origin(&g.cam)
    o = {math.floor(o.x), math.floor(o.y)}
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    fill(ren, 0, 0, VIEW_W, VIEW_H, {12, 11, 14})
    x0, y0 := int(o.x / TILE), int(o.y / TILE)
    for ty in y0 ..= y0 + VIEW_H / int(TILE) + 1 {
        for tx in x0 ..= x0 + VIEW_W / int(TILE) + 1 {
            c := tile_at(tx, ty)
            px, py := f32(tx) * TILE - o.x, f32(ty) * TILE - o.y
            v := hash01(tx, ty)
            switch c {
            case '#':
                // wall top, with a brick face where the floor is below
                k := u8(8 * v)
                fill(ren, px, py, TILE, TILE, {32 + k, 30 + k, 38 + k})
                if tile_at(tx, ty + 1) != '#' {
                    fill(ren, px, py + 8, TILE, 8, {88 + k, 78 + k, 74 + k})
                    fill(ren, px, py + 11, TILE, 1, {60, 52, 50})
                    fill(ren, px + (ty % 2 == 0 ? 4 : 11), py + 8, 1, 3, {60, 52, 50})
                    fill(ren, px + (ty % 2 == 0 ? 11 : 4), py + 12, 1, 4, {60, 52, 50})
                }
            case 'D':
                if s.key_state == 3 { fill(ren, px, py, TILE, TILE, {70, 64, 60}); break }
                fill(ren, px, py, TILE, TILE, {60, 44, 34})
                for i in 0 ..< 4 { fill(ren, px + 1 + f32(i) * 4, py, 2, TILE, {140, 140, 150}) }
            case 'w':
                fill(ren, px, py, TILE, TILE, {40, 70, 96})
                if math.sin(g.time * 2 + f32(tx) * 1.7 + f32(ty)) > 0.6 { fill(ren, px + 3, py + 6, 6, 1, {120, 170, 200}) }
            case:
                k := u8(10 * v)
                fill(ren, px, py, TILE, TILE, {78 + k, 72 + k, 68 + k})
                fill(ren, px, py, TILE, 1, {64, 58, 56}); fill(ren, px, py, 1, TILE, {64, 58, 56})
                if c == 'X' { for i in 0 ..< 4 { fill(ren, px + 1, py + 2 + f32(i) * 4, 14, 2, {40 - u8(i) * 8, 36 - u8(i) * 8, 34 - u8(i) * 8}) } }
            }
            if c == 'T' { // torch on the wall above
                fill(ren, px + 7, py - 6, 2, 5, {90, 60, 30})
                fl := 1 + 0.4 * math.sin(g.time * 13 + f32(tx))
                fill(ren, px + 6, py - 9 - fl, 4, 3 + fl, {255, 190, 80})
            }
        }
    }
    // key on the floor (bobbing)
    if s.key_state == 1 {
        b := math.sin(g.time * 4) * 1.5
        ve.pixel_sprite_draw(ren, g.tex.key, i32(s.key_pos.x - 5 - o.x), i32(s.key_pos.y - 3 - o.y + b), 1)
    }
    ve.particle_emitter_draw(&g.dust, ren, o)
    // actors, sorted by y (warden, slimes, hero)
    ve.pixel_sprite_draw(ren, g.tex.warden, i32(s.warden.x - o.x), i32(s.warden.y - o.y), 1)
    for &a, i in s.slimes {
        if a.hp.dead { continue }
        // idle wobble on top of the tweened hit squash
        fx := i < len(g.kit.slime_fx) ? g.kit.slime_fx[i] : FX_REST
        wob := math.sin(g.time * 6 + a.home.x) * 0.06
        fx.scale *= [2]f32{1 + wob, 1 - wob}
        fill(ren, a.body.x - o.x + 1, a.body.y - o.y + a.body.h - 2, a.body.w - 2, 3, {0, 0, 0}, 90)
        sprite_fx(ren, g.tex.slime, math.round(a.body.x - o.x), math.round(a.body.y - o.y - 1), fx)
    }
    h := &s.hero
    flash := h.hurt_s < 0.5 && int(h.hurt_s * 20) % 2 == 0
    if !flash {
        fill(ren, h.body.x - o.x + 1, h.body.y - o.y + h.body.h - 2, h.body.w - 2, 3, {0, 0, 0}, 90)
        sprite_fx(ren, g.tex.hero, math.round(h.body.x - o.x), math.round(h.body.y - o.y - 1 + g.kit.bob), g.kit.hero_fx, h.mover.facing.x < 0)
    }
    if h.atk.phase == .Active || h.atk.phase == .Recovery { // the blade's arc
        hb := ve.topdown_melee_rect(h.body, h.mover.facing, HERO_SWING.reach, 16)
        fill(ren, hb.x - o.x, hb.y - o.y, hb.w, hb.h, {230, 236, 255}, h.atk.phase == .Active ? 110 : 40)
    }
    // lights: torches (walls cast shadows), the key's glint, the hero's lantern
    if lights_on {
        ve.light2d_begin(&g.lights, {112, 110, 126})
        for row, y in LEVEL {
            for c, x in row {
                if c != 'T' { continue }
                f := 0.88 + 0.08 * math.sin(g.time * 9 + f32(x)) + 0.04 * math.sin(g.time * 23 + f32(y))
                ve.light2d_add(&g.lights, {pos = {f32(x) * TILE + 8, f32(y) * TILE + 2}, radius = 160, color = {255, 178, 104}, intensity = f, glow = 0.35 * f, glow_radius = 22})
            }
        }
        ve.light2d_add(&g.lights, {pos = ve.topdown_centre(h.body), radius = 96, color = {210, 196, 170}, intensity = 0.7})
        if s.key_state == 1 { ve.light2d_add(&g.lights, {pos = s.key_pos, radius = 30, color = {255, 220, 120}, intensity = 0.8, glow = 0.4}) }
        ve.light2d_apply(&g.lights, ren, VIEW_W, VIEW_H, o)
    }
    ve.particle_emitter_draw(&g.sparks, ren, o)
}

// The objective hint reads the live action map, so rebinding Talk updates it.
warden_hint :: proc(controls: ^ve.Input_Action_Map) -> string {
    return fmt.tprintf("Talk to the warden (%s)", ve.input_action_key_text(controls, "talk"))
}

draw_hud :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.sim
    ui := &g.ui
    INK :: ve.Ui_Color{236, 232, 222, 255}
    SH :: ve.Ui_Color{0, 0, 0, 170}
    ve.ui_hud_begin(ui)
    title := g.menu.open && ve.game_menu_page(&g.menu) == .Title
    if title { // the title page alone over the level
        menu_draw(g, ui, {VIEW_W, VIEW_H}, 1)
        ve.ui_draw_sdl(ve.ui_end(ui), ren)
        return
    }
    for i in 0 ..< int(s.hero.hp.max_hp) {
        tint := f32(i) < s.hero.hp.hp ? ve.Ui_Color{226, 60, 64, 255} : ve.Ui_Color{70, 60, 66, 200}
        ve.ui_image(ui, {8 + f32(i) * 13, 6, 12, 12}, ve.ui_icon(.Heart), tint)
    }
    if s.key_state == 2 { ve.ui_image(ui, {8 + f32(int(s.hero.hp.max_hp)) * 13 + 4, 6, 12, 12}, ve.ui_icon(.Key), {240, 210, 110, 255}) }
    // the tracked quest (the journal, L, picks which), then the kit's HUD
    quest_texts(g)
    if g.kit.panel == .None { ve.ui_quest_tracker(ui, &s.quests, {VIEW_W - 6, 6}, 0.8, .Top_Right, 170) }
    kit_hud(g, ui)
    if g.talk_t > 0 && !g.menu.open {
        r := ve.Ui_Rect{40, VIEW_H - 96, VIEW_W - 80, 50} // above the ability bar
        ve.ui_rect(ui, r, {14, 14, 22, 220})
        ve.ui_rect(ui, {r.x, r.y, r.w, 1}, {200, 170, 110, 255})
        ve.ui_text_scaled(ui, r.x + 8, r.y + 6, "Warden", {240, 200, 120, 255}, 1, SH)
        ve.ui_text_scaled(ui, r.x + 8, r.y + 22, "Slimes got into the cellar. Clear them out;", INK, 1, SH)
        ve.ui_text_scaled(ui, r.x + 8, r.y + 34, "one of them swallowed the key to the iron door.", INK, 1, SH)
    }
    if !g.menu.open && g.kit.panel == .None { ve.ui_notices_draw(ui, &g.notices, .Top, {VIEW_W, VIEW_H}, 24, 1) }
    if music_debug { music_draw_debug(&g.music, ui) }
    touch_draw(g, ui)
    panel_draw(g, ui)
    menu_draw(g, ui, {VIEW_W, VIEW_H}, 1)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    ve.post2d_begin(&g.post, ren, VIEW_W, VIEW_H)
    draw_world(g, ren)
    ve.post2d_end(&g.post, ren)
    draw_hud(g, ren)
}

game_render :: proc(e: ^ve.Engine, ren: ^SDL.Renderer) { draw(cast(^Game)e.user_data, ren) }

game_shutdown :: proc(e: ^ve.Engine) { game_teardown(cast(^Game)e.user_data) }

// The autopilot plays up to a moment, then one frame to a BMP through SDL's
// software renderer (no window, no GPU), at window size (3x) like the game.
// menu: a Page (menus.odin) drawn over the frame, or -1 (the title page is
// shown over the first frame).
Shot_Opts :: struct {
    panel:    string, // "", inventory, journal, text
    tween_at: f32,    // seconds of menu / panel animation before the frame (< 0: settled)
    lang:     ve.Game_Lang,
    touch:    bool,   // show the on-screen controls in use
}

render_shot :: proc(path, at: string, seed: u64, menu := -1, opts := Shot_Opts{tween_at = -1}) -> bool {
    surf := SDL.CreateRGBSurfaceWithFormat(0, VIEW_W * 3, VIEW_H * 3, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    defer ve.ui_draw_sdl_release()
    SDL.RenderSetLogicalSize(ren, VIEW_W, VIEW_H)
    g := new(Game)
    defer free(g)
    g.seed = seed
    game_setup(g, ren)
    defer game_teardown(g)
    if menu >= 0 {
        menu_init(g)
        g.menu.settings.language = opts.lang
        ve.game_menu_enable_language(&g.menu)
        menu_open(g, Page(menu))
    }
    stop := proc(s: ^Sim, at: string) -> bool {
        switch at {
        case "start": return s.talked
        case "door": return s.key_state == 3
        }
        return s.kills >= 2 && s.hero.atk.phase == .Active // fight: mid-swing after the second kill
    }
    if music_debug { music_setup(&g.music, nil, nil) } // a virtual stream, played along
    for i := 0; i < 60 * 120 && !g.sim.done && menu != int(Page.Title); i += 1 {
        sim_step(&g.sim, autopilot(&g.sim))
        view_step(g)
        react(g)
        tick(g, STEP)
        music_step(&g.music, &g.sim, nil)
        if at == "hit" { if hit_moment(g) { g.talk_t = 0; break } } else if stop(&g.sim, at) { break } // hit: the sprites, not the dialogue
    }
    shot_kit(g, menu, opts)
    if opts.touch && menu < 0 { // the controls as a thumb walks right and another holds Attack
        g.touch.visible = true
        st := &g.touch.stick
        st.active, st.base, st.value = true, st.centre + {6, -4}, {0.8, -0.35}
        g.touch.buttons[0].held = true
    }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

// F5 / F9: quick save and load in the per-user data directory.
quick_save_load :: proc(g: ^Game) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", APP_ID) }
    if ve.input_action_pressed(&g.controls, &g.e.input, "save") {
        w: ve.Ser_Writer
        defer ve.ser_writer_destroy(&w)
        sim_save(&g.sim, &w)
        err := ve.save_write(g.data_dir, "quick", SAVE_MAGIC, SAVE_VERSION, fmt.tprintf("%d slimes left", alive_slimes(&g.sim)), w.buf[:])
        ve.ui_notice_push(&g.notices, err == .None ? "Saved" : "Save failed", 2)
    }
    if ve.input_action_pressed(&g.controls, &g.e.input, "load") {
        slot, err := ve.save_read(g.data_dir, "quick", SAVE_MAGIC)
        if err != .None { ve.ui_notice_push(&g.notices, err == .Not_Found ? fmt.tprintf("No save yet (%s)", ve.input_action_key_text(&g.controls, "save")) : "Save damaged", 2); return }
        defer ve.save_slot_destroy(&slot)
        // rebuild the level, then load the moving parts into it
        sim_destroy(&g.sim)
        sim_init(&g.sim, g.seed)
        ok := slot.version == SAVE_VERSION && sim_load(&g.sim, slot.payload)
        ve.light2d_occluders_from_grid(&g.lights, &g.sim.grid)
        playtest_cut(g)
        ve.ui_notice_push(&g.notices, ok ? "Loaded" : "That save is from another version", 2)
    }
}
