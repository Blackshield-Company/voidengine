package card_battle

// Window, input, the table (enemies, intents, hand, piles, energy), the
// reward screen, hit sparks and numbers, save / load and offscreen shots.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
pointer: MOUSE_LEFT
confirm: RETURN KP_ENTER PAD_A
end_turn: E PAD_Y
target_next: TAB PAD_X
skip_reward: S PAD_B
save: F5
load: F9
card_1: NUM1
card_2: NUM2
card_3: NUM3
card_4: NUM4
card_5: NUM5
card_6: NUM6
card_7: NUM7
card_8: NUM8
card_9: NUM9
pause: ESCAPE PAD_START
` + ve.UI_MENU_CONTROLS_DEFAULT

CARD_W :: 64
CARD_H :: 88
CARD_GAP :: 4
HAND_Y :: VIEW_H - 74

Popup :: struct { pos: [2]f32, text: string, t: f32, color: ve.Ui_Color }

Game :: struct {
    e:        ^ve.Engine,
    seed:     u64,
    sim:      Sim,
    controls: ve.Input_Action_Map,
    ui:       ve.Ui,
    post:     ve.Post2D,
    lights:   ve.Light2D_Map,
    sparks:   ve.ParticleEmitter,
    popups:   [dynamic]Popup,
    notices:  ve.Ui_Notices,
    time:     f32,
    shake:    f32,
    hover:    int, // hand index under the mouse, -1 none
    selected: int, // hand index waiting for a target, -1 none
    target:   int, // highlighted enemy
    hover_end: bool,
    data_dir: string,
    menu:     ve.Game_Menu,
}

run_window :: proc(seed: u64) {
    g := new(Game)
    g.seed = seed
    config := ve.EngineConfig{title = TITLE, width = VIEW_W * 3, height = VIEW_H * 3, target_fps = 60, app_id = "card_battle"}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, update = game_update, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

game_setup :: proc(g: ^Game) {
    sim_init(&g.sim, g.seed)
    ve.input_action_map_load_text(&g.controls, CONTROLS)
    ve.ui_init(&g.ui)
    g.sparks = ve.particle_preset_sparks()
    ve.particle_emitter_seed(&g.sparks, g.seed + 7)
    g.hover, g.selected = -1, -1
    g.target = first_alive(&g.sim)
    if post_look != "off" { g.post.settings, _ = ve.post2d_from_look_name(post_look) }
}

game_teardown :: proc(g: ^Game) {
    sim_destroy(&g.sim)
    ve.particle_emitter_destroy(&g.sparks)
    for p in g.popups { delete(p.text) }
    delete(g.popups)
    ve.post2d_destroy(&g.post)
    ve.light2d_destroy(&g.lights)
    ve.ui_destroy(&g.ui)
    ve.input_action_map_destroy(&g.controls)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    SDL.RenderSetLogicalSize(e.renderer, VIEW_W, VIEW_H)
    game_setup(g)
    sound_init(e) // audio.odin
    menu_setup(g, true, .Title)
}

first_alive :: proc(s: ^Sim) -> int {
    for &e, i in s.enemies[:s.n_enemies] { if e.alive { return i } }
    return -1
}

enemy_pos :: proc(s: ^Sim, i: int) -> [2]f32 {
    n := f32(s.n_enemies)
    return {300 + (f32(i) - (n - 1) / 2) * 92, 122}
}

PLAYER_POS :: [2]f32{96, 122}

// Every action goes through here so hits get sparks and numbers.
Act :: enum { Play, End, Reward }

act :: proc(g: ^Game, kind: Act, a: int = -1, b: int = -1) -> bool {
    s := &g.sim
    before: [MAX_ENEMIES]int
    for e, i in s.enemies { before[i] = e.hp }
    hp, fight := s.hp, s.fight
    ok := false
    switch kind {
    case .Play: ok = play(s, a, b)
    case .End: ok = end_turn(s)
    case .Reward: ok = take_reward(s, a)
    }
    if !ok { return false }
    if s.fight == fight {
        for e, i in s.enemies[:s.n_enemies] {
            if d := before[i] - e.hp; d > 0 {
                p := enemy_pos(s, i)
                ve.particle_burst_dir(&g.sparks, {p.x, p.y - 20}, 10 + d, math.PI, 2.2)
                append(&g.popups, Popup{pos = {p.x, p.y - 50}, text = fmt.aprintf("%d", d), color = {255, 214, 120, 255}})
                g.shake = max(g.shake, f32(min(d, 14)) / 14)
            }
        }
    }
    if d := hp - s.hp; d > 0 {
        ve.particle_burst_dir(&g.sparks, {PLAYER_POS.x, PLAYER_POS.y - 20}, 10 + d, 0, 2.2)
        append(&g.popups, Popup{pos = {PLAYER_POS.x, PLAYER_POS.y - 50}, text = fmt.aprintf("%d", d), color = {255, 110, 90, 255}})
        g.shake = max(g.shake, 0.8)
    }
    if g.target < 0 || g.target >= s.n_enemies || !s.enemies[g.target].alive { g.target = first_alive(s) }
    g.selected = -1
    return true
}

hand_rect :: proc(s: ^Sim, i: int) -> ve.Ui_Rect {
    n := ve.card_count(&s.deck, .Hand)
    w := f32(n) * (CARD_W + CARD_GAP) - CARD_GAP
    return {(VIEW_W - w) / 2 + f32(i) * (CARD_W + CARD_GAP), HAND_Y, CARD_W, CARD_H}
}

reward_rect :: proc(i: int) -> ve.Ui_Rect { return {VIEW_W / 2 - 1.5 * 84 + f32(i) * 84 + 10, 80, CARD_W, CARD_H} }
END_RECT :: ve.Ui_Rect{VIEW_W - 70, HAND_Y - 26, 60, 18}
SKIP_RECT :: ve.Ui_Rect{VIEW_W / 2 - 30, 190, 60, 18}

inside :: proc(r: ve.Ui_Rect, x, y: f32) -> bool { return x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h }

pressed :: proc(g: ^Game, action: string) -> bool { return ve.input_action_pressed(&g.controls, &g.e.input, action) }

try_card :: proc(g: ^Game, hi: int) {
    s := &g.sim
    if hi < 0 || hi >= ve.card_count(&s.deck, .Hand) { return }
    id := s.deck.piles[.Hand][hi]
    if card_def(id).cost > s.energy.cur { ve.ui_notice_push(&g.notices, "Not enough energy", 1); return }
    if card_targets(id) && alive_count(s) > 1 && g.selected != hi { g.selected = hi; return }
    act(g, .Play, hi, card_targets(id) ? (g.target >= 0 ? g.target : first_alive(s)) : -1)
}

game_update :: proc(e: ^ve.Engine, dt: f64) {
    g := cast(^Game)e.user_data
    if menu_update(g) { return }
    s := &g.sim
    if pressed(g, "save") { quick_save(g) }
    if pressed(g, "load") { quick_load(g) }
    tick(g, f32(dt))
    sound_step(g, f32(dt)) // audio.odin
    mx, my := f32(e.input.mouse_x), f32(e.input.mouse_y)
    click := pressed(g, "pointer")
    confirm := pressed(g, "confirm")
    #partial switch s.phase {
    case .Player:
        g.hover = -1
        for i in 0 ..< ve.card_count(&s.deck, .Hand) { r := hand_rect(s, i); r.y -= 14; r.h += 14; if inside(r, mx, my) { g.hover = i } }
        for i in 0 ..< s.n_enemies {
            p := enemy_pos(s, i)
            if s.enemies[i].alive && inside({p.x - 36, p.y - 70, 72, 90}, mx, my) {
                g.target = i
                if click && g.selected >= 0 { act(g, .Play, g.selected, i); return }
            }
        }
        g.hover_end = inside(END_RECT, mx, my)
        if click && g.hover >= 0 { try_card(g, g.hover); return }
        if click && g.hover_end || pressed(g, "end_turn") { act(g, .End); return }
        for i in 0 ..< 9 { if pressed(g, fmt.tprintf("card_%d", i + 1)) { try_card(g, i); return } }
        if pressed(g, "target_next") && alive_count(s) > 0 {
            for k in 1 ..= s.n_enemies { j := (g.target + k) % s.n_enemies; if s.enemies[j].alive { g.target = j; break } }
        }
        if confirm && g.selected >= 0 { act(g, .Play, g.selected, g.target) }
    case .Reward:
        for i in 0 ..< 3 { if click && inside(reward_rect(i), mx, my) || pressed(g, fmt.tprintf("card_%d", i + 1)) { act(g, .Reward, i); return } }
        if click && inside(SKIP_RECT, mx, my) || pressed(g, "skip_reward") { act(g, .Reward, -1) }
    case:
        if confirm || click { sim_destroy(&g.sim); g.seed += 1; sim_init(&g.sim, g.seed); g.target = first_alive(&g.sim) }
    }
}

tick :: proc(g: ^Game, dt: f32) {
    g.time += dt
    g.shake = max(g.shake - dt * 3, 0)
    ve.particle_emitter_step(&g.sparks, dt)
    ve.ui_notices_tick(&g.notices, dt)
    for i := len(g.popups) - 1; i >= 0; i -= 1 {
        g.popups[i].t += dt
        g.popups[i].pos.y -= dt * 20
        if g.popups[i].t > 0.9 { delete(g.popups[i].text); ordered_remove(&g.popups, i) }
    }
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

fill :: proc(ren: ^SDL.Renderer, x, y, w, h: f32, c: [3]u8, a: u8 = 255) {
    SDL.SetRenderDrawColor(ren, c.r, c.g, c.b, a)
    r := SDL.FRect{x, y, w, h}
    SDL.RenderFillRectF(ren, &r)
}

mix :: proc(a, b: [3]u8, t: f32) -> [3]u8 {
    k := clamp(t, 0, 1)
    return {u8(f32(a.r) + (f32(b.r) - f32(a.r)) * k), u8(f32(a.g) + (f32(b.g) - f32(a.g)) * k), u8(f32(a.b) + (f32(b.b) - f32(a.b)) * k)}
}

disc :: proc(ren: ^SDL.Renderer, cx, cy, rx, ry: f32, c: [3]u8, a: u8 = 255) {
    for dy := -ry; dy <= ry; dy += 1 {
        hw := rx * math.sqrt(max(1 - (dy / ry) * (dy / ry), 0))
        if hw >= 0.5 { fill(ren, cx - hw, cy + dy, 2 * hw, 1, mix(c, {0, 0, 0}, 0.25 * (dy / ry + 1) / 2), a) }
    }
}

draw_table :: proc(g: ^Game, ren: ^SDL.Renderer, o: [2]f32) {
    for y in 0 ..< 120 { fill(ren, 0, f32(y), VIEW_W, 1, mix({22, 18, 34}, {70, 36, 30}, f32(y) / 120)) }
    // far kilns on the horizon
    for i in 0 ..< 7 {
        x := f32(i) * 76 + 14 + o.x
        h := f32(22 + (i * 37) % 30)
        fill(ren, x, 120 - h, 26, h, {26, 20, 24})
        fill(ren, x + 9, 120 - h - 10, 8, 10, {30, 22, 26})
        fill(ren, x + 8, 112 - h / 2, 10, 6, {200, 90, 40})
    }
    for y in 120 ..< VIEW_H { fill(ren, 0, f32(y), VIEW_W, 1, mix({48, 36, 30}, {18, 14, 14}, f32(y - 120) / 150)) }
    for i in 0 ..< 40 { fill(ren, f32((i * 97) % VIEW_W) + o.x, 124 + f32((i * 31) % 60) + o.y, 10, 1, {64, 50, 40}) }
    // braziers
    for bx in ([2]f32{24, VIEW_W - 30}) {
        fill(ren, bx - 6 + o.x, 104 + o.y, 12, 30, {40, 34, 32})
        fl := 3 * math.sin(g.time * 9 + bx)
        disc(ren, bx + o.x, 98 + o.y, 7, 9 + fl, {255, 150, 60})
        disc(ren, bx + o.x, 100 + o.y, 4, 5, {255, 230, 150})
    }
}

draw_player :: proc(g: ^Game, ren: ^SDL.Renderer, o: [2]f32) {
    p := PLAYER_POS + o
    disc(ren, p.x, p.y + 22, 24, 5, {14, 10, 10}, 160)
    fill(ren, p.x - 12, p.y - 26, 24, 44, {70, 60, 84})         // coat
    fill(ren, p.x - 12, p.y - 2, 24, 4, {150, 110, 60})         // belt
    fill(ren, p.x - 10, p.y + 18, 8, 6, {40, 30, 30}); fill(ren, p.x + 2, p.y + 18, 8, 6, {40, 30, 30})
    disc(ren, p.x, p.y - 36, 10, 11, {214, 170, 140})            // head
    fill(ren, p.x - 11, p.y - 49, 22, 8, {60, 40, 36})          // hair
    fill(ren, p.x + 3, p.y - 38, 3, 3, {30, 24, 24})
    fill(ren, p.x + 14, p.y - 40, 3, 46, {190, 190, 200})       // blade
    fill(ren, p.x + 10, p.y + 2, 11, 3, {150, 110, 60})
}

draw_enemy :: proc(g: ^Game, ren: ^SDL.Renderer, e: ^Enemy, p: [2]f32, hot: bool) {
    bob := 2 * math.sin(g.time * 3 + p.x)
    disc(ren, p.x, p.y + 22, 30, 6, {14, 10, 10}, 160)
    if hot { disc(ren, p.x, p.y + 22, 34, 8, {255, 210, 120}, 90) }
    switch e.foe {
    case .Slime:
        disc(ren, p.x, p.y + 4 + bob / 2, 26, 18 - bob / 2, {80, 150, 70})
        disc(ren, p.x - 8, p.y - 4, 7, 5, {140, 200, 120}, 140)
        fill(ren, p.x - 8, p.y + 2, 4, 5, {20, 30, 20}); fill(ren, p.x + 5, p.y + 2, 4, 5, {20, 30, 20})
    case .Cultist:
        for i in 0 ..< 56 { w := 10 + f32(i) * 0.55; fill(ren, p.x - w / 2, p.y - 36 + f32(i) + bob, w, 1, mix({110, 40, 40}, {60, 20, 24}, f32(i) / 56)) }
        disc(ren, p.x, p.y - 30 + bob, 9, 10, {40, 16, 18})
        fill(ren, p.x - 4, p.y - 30 + bob, 3, 2, {255, 160, 80}); fill(ren, p.x + 2, p.y - 30 + bob, 3, 2, {255, 160, 80})
    case .Brute:
        fill(ren, p.x - 28, p.y - 40 + bob, 56, 58, {96, 84, 78})
        fill(ren, p.x - 36, p.y - 34 + bob, 10, 40, {86, 74, 70}); fill(ren, p.x + 26, p.y - 34 + bob, 10, 40, {86, 74, 70})
        fill(ren, p.x - 14, p.y - 56 + bob, 28, 18, {110, 96, 88})
        fill(ren, p.x - 8, p.y - 50 + bob, 5, 3, {255, 120, 40}); fill(ren, p.x + 3, p.y - 50 + bob, 5, 3, {255, 120, 40})
        fill(ren, p.x - 20, p.y - 20 + bob, 40, 6, {200, 90, 40}, 200) // kiln glow in the chest
    }
}

INK :: ve.Ui_Color{240, 234, 222, 255}
SH :: ve.Ui_Color{0, 0, 0, 200}

wrap :: proc(ui: ^ve.Ui, text: string, width, scale: f32) -> []string {
    out := make([dynamic]string, context.temp_allocator)
    start, last_space := 0, -1
    for i := 0; i <= len(text); i += 1 {
        if i == len(text) || text[i] == ' ' {
            if ve.ui_text_size(ui, text[start:i], scale).x > width && last_space > start {
                append(&out, text[start:last_space])
                start = last_space + 1
            }
            last_space = i
        }
    }
    if start < len(text) { append(&out, text[start:]) }
    return out[:]
}

draw_card :: proc(ui: ^ve.Ui, id: u16, r: ve.Ui_Rect, playable: bool, glow: bool) {
    d := card_def(id)
    attack := d.dmg > 0
    frame := attack ? ve.Ui_Color{150, 64, 46, 255} : ve.Ui_Color{56, 92, 130, 255}
    if d.exhaust { frame = {110, 84, 150, 255} }
    if glow { ve.ui_rect(ui, {r.x - 2, r.y - 2, r.w + 4, r.h + 4}, {255, 214, 120, 255}) }
    ve.ui_rect(ui, r, frame)
    ve.ui_rect(ui, {r.x + 3, r.y + 14, r.w - 6, 30}, {28, 24, 30, 255})                    // art window
    // a small emblem in the art window
    cx, cy := r.x + r.w / 2, r.y + 29
    if attack {
        ve.ui_rect(ui, {cx - 1, cy - 11, 3, 18}, {210, 210, 220, 255}); ve.ui_rect(ui, {cx - 5, cy + 4, 11, 3}, {170, 120, 60, 255})
        if d.all { ve.ui_rect(ui, {cx - 12, cy - 6, 3, 13}, {210, 210, 220, 200}); ve.ui_rect(ui, {cx + 10, cy - 6, 3, 13}, {210, 210, 220, 200}) }
    } else if d.block > 0 {
        ve.ui_rect(ui, {cx - 8, cy - 9, 16, 14}, {140, 170, 200, 255}); ve.ui_rect(ui, {cx - 5, cy + 5, 10, 4}, {140, 170, 200, 255})
    } else if d.heal > 0 {
        ve.ui_rect(ui, {cx - 2, cy - 8, 5, 16}, {120, 220, 120, 255}); ve.ui_rect(ui, {cx - 8, cy - 2, 17, 5}, {120, 220, 120, 255})
    } else {
        ve.ui_rect(ui, {cx - 7, cy - 7, 14, 14}, {200, 170, 230, 255})
    }
    ve.ui_rect(ui, {r.x + 3, r.y + 46, r.w - 6, r.h - 49}, {236, 226, 206, 255})            // text panel
    ve.ui_text_scaled(ui, r.x + 15, r.y + 2, d.name, INK, 0.75, SH)
    for line, i in wrap(ui, d.text, r.w - 10, 0.66) { ve.ui_text_scaled(ui, r.x + 5, r.y + 49 + f32(i) * 9, line, {40, 32, 28, 255}, 0.66) }
    // cost gem
    ve.ui_rect(ui, {r.x - 3, r.y - 3, 14, 14}, playable ? ve.Ui_Color{255, 190, 80, 255} : ve.Ui_Color{90, 90, 96, 255})
    ve.ui_text_scaled(ui, r.x + 1, r.y - 2, fmt.tprintf("%d", d.cost), {30, 20, 10, 255}, 0.85)
    if !playable { ve.ui_rect(ui, r, {0, 0, 0, 90}) }
}

draw_status :: proc(ui: ^ve.Ui, x, y: f32, label: string, n: int, c: ve.Ui_Color) -> f32 {
    if n == 0 { return x }
    t := fmt.tprintf("%s %d", label, n)
    w := ve.ui_text_size(ui, t, 0.7).x + 6
    ve.ui_rect(ui, {x, y, w, 11}, c)
    ve.ui_text_scaled(ui, x + 3, y + 1, t, INK, 0.7, SH)
    return x + w + 2
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.sim
    o := [2]f32{}
    if g.shake > 0 { o = {math.sin(g.time * 71) * 3 * g.shake, math.cos(g.time * 57) * 2 * g.shake} }
    ve.post2d_begin(&g.post, ren, VIEW_W, VIEW_H)
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    draw_table(g, ren, o)
    draw_player(g, ren, o)
    for &e, i in s.enemies[:s.n_enemies] {
        if e.alive { draw_enemy(g, ren, &e, enemy_pos(s, i) + o, s.phase == .Player && g.selected >= 0 && i == g.target) }
    }
    // braziers and the brute's kiln light the table
    ve.light2d_begin(&g.lights, {120, 110, 140})
    for bx in ([2]f32{24, VIEW_W - 30}) {
        ve.light2d_add(&g.lights, {pos = {bx, 98}, radius = 200, color = {255, 170, 90}, intensity = 0.9 + 0.08 * math.sin(g.time * 9 + bx), glow = 0.6, glow_radius = 22})
    }
    for &e, i in s.enemies[:s.n_enemies] {
        if e.alive && e.foe == .Brute { p := enemy_pos(s, i); ve.light2d_add(&g.lights, {pos = {p.x, p.y - 17}, radius = 90, color = {255, 120, 50}, intensity = 0.7, glow = 0.4, glow_radius = 20}) }
    }
    ve.light2d_apply(&g.lights, ren, VIEW_W, VIEW_H, {})
    ve.particle_emitter_draw(&g.sparks, ren)
    ve.post2d_end(&g.post, ren)

    ui := &g.ui
    ve.ui_hud_begin(ui)
    // player
    pp := PLAYER_POS
    ve.ui_bar(ui, {pp.x - 30, pp.y + 30, 60, 7}, f32(s.hp) / f32(s.max))
    ve.ui_text_scaled(ui, pp.x - 30, pp.y + 38, fmt.tprintf("%d/%d", s.hp, s.max), INK, 0.7, SH)
    if s.block > 0 { ve.ui_icon_label(ui, pp.x + 6, pp.y + 37, ve.ui_icon(.Shield), fmt.tprintf("%d", s.block), 0.8, INK) }
    // enemies: intent, hp, statuses
    for &e, i in s.enemies[:s.n_enemies] {
        if !e.alive { continue }
        p := enemy_pos(s, i)
        it := intent_of(&e)
        iy := p.y - 84
        switch it.kind {
        case .Attack:
            t := it.hits > 1 ? fmt.tprintf("%dx%d", intent_damage(&e), it.hits) : fmt.tprintf("%d", intent_damage(&e))
            ve.ui_icon_label(ui, p.x - 12, iy, ve.ui_icon(.Sword), t, 0.9, {255, 140, 120, 255})
        case .Block: ve.ui_icon_label(ui, p.x - 12, iy, ve.ui_icon(.Shield), fmt.tprintf("%d", it.value), 0.9, {150, 190, 255, 255})
        case .Buff: ve.ui_icon_label(ui, p.x - 12, iy, ve.ui_icon(.Star), fmt.tprintf("+%d", it.value), 0.9, {220, 170, 255, 255})
        }
        ve.ui_bar(ui, {p.x - 30, p.y + 30, 60, 7}, f32(e.hp) / f32(e.max))
        nm := FOES[e.foe].name
        ve.ui_text_scaled(ui, p.x - ve.ui_text_size(ui, nm, 0.7).x / 2, p.y + 38, nm, INK, 0.7, SH)
        x := p.x - 30
        x = draw_status(ui, x, p.y + 50, "block", e.block, {60, 90, 140, 230})
        x = draw_status(ui, x, p.y + 50, "burn", e.burn, {170, 80, 30, 230})
        x = draw_status(ui, x, p.y + 50, "weak", e.weak, {90, 90, 110, 230})
        x = draw_status(ui, x, p.y + 50, "str", e.strength, {130, 50, 120, 230})
    }
    // energy, piles, end turn
    ve.ui_rect(ui, {8, HAND_Y - 4, 30, 30}, {60, 30, 20, 230})
    ve.ui_rect(ui, {11, HAND_Y - 1, 24, 24}, {255, 170, 70, 255})
    ve.ui_text_scaled(ui, 13, HAND_Y + 4, fmt.tprintf("%d/%d", s.energy.cur, s.energy.max), {40, 20, 10, 255}, 0.85)
    ve.ui_text_scaled(ui, 8, HAND_Y + 34, fmt.tprintf("draw %d", ve.card_count(&s.deck, .Draw)), INK, 0.7, SH)
    ve.ui_text_scaled(ui, 8, HAND_Y + 46, fmt.tprintf("discard %d", ve.card_count(&s.deck, .Discard)), INK, 0.7, SH)
    if n := ve.card_count(&s.deck, .Exhaust); n > 0 { ve.ui_text_scaled(ui, 8, HAND_Y + 58, fmt.tprintf("exhaust %d", n), INK, 0.7, SH) }
    ve.ui_text_scaled(ui, 8, 6, fmt.tprintf("Fight %d/%d  turn %d", s.fight + 1, len(FIGHTS), s.turn), INK, 0.85, SH)
    if s.phase == .Player {
        ve.ui_rect(ui, END_RECT, g.hover_end ? ve.Ui_Color{255, 200, 110, 255} : ve.Ui_Color{120, 80, 50, 240})
        ve.ui_text_scaled(ui, END_RECT.x + 8, END_RECT.y + 3, "End turn", g.hover_end ? ve.Ui_Color{30, 20, 10, 255} : INK, 0.8)
        for id, i in s.deck.piles[.Hand] {
            r := hand_rect(s, i)
            if i == g.hover || i == g.selected { r.y -= 14 }
            draw_card(ui, id, r, card_def(id).cost <= s.energy.cur, i == g.selected)
        }
        if g.selected >= 0 && g.target >= 0 {
            // aim line from the card to the target, as dots
            a := hand_rect(s, g.selected)
            from := [2]f32{a.x + a.w / 2, a.y - 14}
            to := enemy_pos(s, g.target) - {0, 20}
            for k in 0 ..< 14 {
                t := f32(k) / 13
                q := from + (to - from) * t - {0, math.sin(t * math.PI) * 30}
                ve.ui_rect(ui, {q.x - 1.5, q.y - 1.5, 3, 3}, {255, 214, 120, 255})
            }
        }
    }
    for &p in g.popups {
        a := u8(255 * (1 - p.t / 0.9))
        ve.ui_text_scaled(ui, p.pos.x - 6, p.pos.y, p.text, {p.color[0], p.color[1], p.color[2], a}, 1.3, {0, 0, 0, a})
    }
    switch s.phase {
    case .Reward:
        ve.ui_rect(ui, {0, 0, VIEW_W, VIEW_H}, {8, 6, 10, 200})
        msg := "Victory. Take a card for the deck:"
        ve.ui_text_scaled(ui, (VIEW_W - ve.ui_text_size(ui, msg, 1).x) / 2, 50, msg, INK, 1, SH)
        for id, i in s.offer { draw_card(ui, id, reward_rect(i), true, false) }
        ve.ui_rect(ui, SKIP_RECT, {90, 70, 60, 240})
        ve.ui_text_scaled(ui, SKIP_RECT.x + 18, SKIP_RECT.y + 3, "Skip", INK, 0.8)
    case .Won, .Lost:
        msg := s.phase == .Won ? "The road is clear." : "The kilns take you."
        ve.ui_rect(ui, {0, 0, VIEW_W, VIEW_H}, {8, 6, 10, 190})
        ve.ui_text_scaled(ui, (VIEW_W - ve.ui_text_size(ui, msg, 1.6).x) / 2, 110, msg, INK, 1.6, SH)
    case .Player:
    }
    ve.ui_notices_draw(ui, &g.notices, .Top, {VIEW_W, VIEW_H}, 10, 1)
    ve.game_menu_draw(&g.menu, ui, {VIEW_W, VIEW_H}, 1)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

game_render :: proc(e: ^ve.Engine, ren: ^SDL.Renderer) { draw(cast(^Game)e.user_data, ren) }
game_shutdown :: proc(e: ^ve.Engine) { game_teardown(cast(^Game)e.user_data) }

SAVE_MAGIC :: u32(0x44524143) // "CARD"
SAVE_VERSION :: u32(1)

quick_save :: proc(g: ^Game) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "card_battle") }
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_save(&g.sim, &w)
    err := ve.save_write(g.data_dir, "quick", SAVE_MAGIC, SAVE_VERSION, fmt.tprintf("fight %d turn %d", g.sim.fight + 1, g.sim.turn), w.buf[:])
    ve.ui_notice_push(&g.notices, err == .None ? "Saved" : "Save failed", 1.5)
}

quick_load :: proc(g: ^Game) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "card_battle") }
    slot, err := ve.save_read(g.data_dir, "quick", SAVE_MAGIC)
    if err != .None { ve.ui_notice_push(&g.notices, err == .Not_Found ? fmt.tprintf("No save yet (%s)", ve.input_action_key_text(&g.controls, "save")) : "Save damaged", 1.5); return }
    defer ve.save_slot_destroy(&slot)
    ok := slot.version == SAVE_VERSION && sim_load(&g.sim, slot.payload)
    g.selected = -1
    g.target = first_alive(&g.sim)
    ve.ui_notice_push(&g.notices, ok ? "Loaded" : "Save from another version", 1.5)
}

// After `actions` autopilot actions with the next card aimed (or at the first
// reward screen), offscreen.
render_shot :: proc(path: string, actions: int, reward: bool, seed: u64, shot_menu: int) -> bool {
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
    game_setup(g)
    defer game_teardown(g)
    if shot_menu >= 0 { menu_setup(g, false, ve.Game_Menu_Page(shot_menu)) }
    s := &g.sim
    for s.phase == .Player || s.phase == .Reward {
        if reward && s.phase == .Reward { break }
        if !reward && s.actions >= actions && s.phase == .Player {
            p := ai_plan(s)
            if !p.end {
                g.hover = p.hand
                if p.target >= 0 { g.selected, g.target = p.hand, p.target }
                break
            }
        }
        p := ai_plan(s)
        switch s.phase {
        case .Reward: act(g, .Reward, p.reward)
        case .Player: if p.end { act(g, .End) } else { act(g, .Play, p.hand, p.target) }
        case .Won, .Lost:
        }
        tick(g, 0.12)
    }
    tick(g, 0.05)
    g.time = 1.1
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
