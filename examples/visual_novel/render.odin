package visual_novel

// Window, input, backgrounds, portraits (drawn from shapes, no image files),
// the dialogue box with a typewriter, choices, backlog, save / load.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
advance: SPACE RETURN PAD_A
select: MOUSE_LEFT
choice_up: UP PAD_DPAD_UP PAD_LEFTY-
choice_down: DOWN PAD_DPAD_DOWN PAD_LEFTY+
choice_1: NUM1
choice_2: NUM2
choice_3: NUM3
choice_4: NUM4
backlog: L PAD_BACK
save: F5
load: F9
pause: ESCAPE PAD_START
` + ve.UI_MENU_CONTROLS_DEFAULT

CPS :: 40 // typewriter characters per second

Game :: struct {
    e:        ^ve.Engine,
    seed:     u64,
    script:   ve.Dialogue_Script,
    run:      ve.Dialogue_Runner,
    controls: ve.Input_Action_Map,
    ui:       ve.Ui,
    post:     ve.Post2D,
    lights:   ve.Light2D_Map,
    time:     f32,
    flash:    f32,
    pick:     int,  // highlighted choice
    backlog:  bool,
    notices:  ve.Ui_Notices,
    data_dir: string,
    busts:    [ve.DIALOGUE_SLOTS]Bust_Cache,
    menu:     ve.Game_Menu,
}

Bust_Cache :: struct { tex: ^SDL.Texture, key: string }

BUST_W :: 140
BUST_H :: 150
BUST_SCALE :: 1.6

// Busts are drawn once per (name, expression, dimmed) into a small target
// and scaled up, so the shapes read as a portrait rather than a sprite.
bust_texture :: proc(g: ^Game, ren: ^SDL.Renderer, slot: int, name, expr: string, dim: bool) -> ^SDL.Texture {
    c := &g.busts[slot]
    key := fmt.tprintf("%s/%s/%v", name, expr, dim)
    if c.tex != nil && c.key == key { return c.tex }
    if c.tex == nil {
        c.tex = SDL.CreateTexture(ren, .ARGB8888, .TARGET, BUST_W, BUST_H)
        SDL.SetTextureBlendMode(c.tex, .BLEND)
    }
    delete(c.key)
    c.key = strings.clone(key)
    prev := SDL.GetRenderTarget(ren)
    SDL.SetRenderTarget(ren, c.tex)
    SDL.SetRenderDrawColor(ren, 0, 0, 0, 0)
    SDL.RenderClear(ren)
    SDL.SetRenderDrawBlendMode(ren, .NONE)
    draw_bust(ren, BUST_W / 2, BUST_H, name, expr, dim)
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    SDL.SetRenderTarget(ren, prev)
    return c.tex
}

run_window :: proc(seed: u64) {
    g := new(Game)
    g.seed = seed
    config := ve.EngineConfig{title = TITLE, width = VIEW_W * 3, height = VIEW_H * 3, target_fps = 60, app_id = "visual_novel"}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, update = game_update, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

game_setup :: proc(g: ^Game) {
    errs: [dynamic]string
    g.script, errs = ve.dialogue_parse(STORY)
    for e in errs { fmt.eprintln("story:", e); delete(e) }
    delete(errs)
    ve.dialogue_start(&g.run, &g.script, "start")
    ve.input_action_map_load_text(&g.controls, CONTROLS)
    ve.ui_init(&g.ui)
    if post_look != "off" { g.post.settings, _ = ve.post2d_from_look_name(post_look) }
}

game_teardown :: proc(g: ^Game) {
    for &c in g.busts { if c.tex != nil { SDL.DestroyTexture(c.tex) }; delete(c.key) }
    ve.dialogue_runner_destroy(&g.run)
    ve.dialogue_script_destroy(&g.script)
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

pressed :: proc(g: ^Game, action: string) -> bool {
    return ve.input_action_pressed(&g.controls, &g.e.input, action)
}

game_update :: proc(e: ^ve.Engine, dt: f64) {
    g := cast(^Game)e.user_data
    if menu_update(g) { return }
    r := &g.run
    if pressed(g, "backlog") { g.backlog = !g.backlog }
    if pressed(g, "save") { quick_save(g) }
    if pressed(g, "load") { quick_load(g) }
    tick(g, f32(dt))
    sound_step(g, f32(dt)) // audio.odin
    if g.backlog { return }
    advance := pressed(g, "advance")
    click := pressed(g, "select")
    switch ve.dialogue_state(r) {
    case .Line:
        if advance || click { ve.dialogue_advance(r); g.pick = 0 }
    case .Choice:
        n := len(r.choices)
        if pressed(g, "choice_down") { g.pick = (g.pick + 1) % n }
        if pressed(g, "choice_up") { g.pick = (g.pick + n - 1) % n }
        for i in 0 ..< min(n, 4) {
            if pressed(g, fmt.tprintf("choice_%d", i + 1)) { g.pick = i; ve.dialogue_choose(r, i); return }
        }
        my := f32(e.input.mouse_y)
        for i in 0 ..< n {
            y0 := choice_y(n, i)
            if my >= y0 && my < y0 + 20 { g.pick = i; if click { ve.dialogue_choose(r, i); g.pick = 0; return } }
        }
        if advance { ve.dialogue_choose(r, g.pick); g.pick = 0 }
    case .End:
        if advance || click { e.running = false }
    }
}

tick :: proc(g: ^Game, dt: f32) {
    g.time += dt
    g.flash = max(g.flash - dt * 2.5, 0)
    ve.ui_notices_tick(&g.notices, dt)
    if ve.dialogue_state(&g.run) == .Line { ve.dialogue_reveal(&g.run, dt, CPS) }
    for c in ve.dialogue_take_cmds(&g.run) {
        switch c {
        case "thunder": g.flash = 1
        case "flash": g.flash = 0.6
        }
    }
}

// ---------------------------------------------------------------------------
// Drawing helpers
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

// Ellipse by scanlines, lit from the left (lighter) to the right (darker).
ellipse :: proc(ren: ^SDL.Renderer, cx, cy, rx, ry: f32, c: [3]u8, shade: f32 = 0.25, a: u8 = 255) {
    for dy := -ry; dy <= ry; dy += 1 {
        hw := rx * math.sqrt(max(1 - (dy / ry) * (dy / ry), 0))
        if hw < 0.5 { continue }
        bands :: 4
        for b in 0 ..< bands {
            x0 := cx - hw + 2 * hw * f32(b) / bands
            k := 1 + shade * (0.5 - f32(b) / (bands - 1)) - shade * 0.3 * dy / ry
            fill(ren, x0, cy + dy, 2 * hw / bands + 1, 1, {u8(min(f32(c.r) * k, 255)), u8(min(f32(c.g) * k, 255)), u8(min(f32(c.b) * k, 255))}, a)
        }
    }
}

Look :: struct { skin, hair, cloth, trim: [3]u8, long_hair, beard: bool }

look_of :: proc(name: string) -> (Look, bool) {
    switch name {
    case "ines": return {skin = {222, 180, 150}, hair = {92, 44, 30}, cloth = {34, 50, 88}, trim = {222, 176, 60}, long_hair = true}, true
    case "tomas": return {skin = {196, 150, 118}, hair = {150, 146, 140}, cloth = {48, 72, 54}, trim = {120, 110, 90}, beard = true}, true
    }
    return {}, false
}

// A bust from shapes: shoulders, neck, head, hair, face by expression.
draw_bust :: proc(ren: ^SDL.Renderer, cx, base: f32, name, expr: string, dim: bool) {
    l, ok := look_of(name)
    if !ok { return }
    a := u8(255)
    k := dim ? f32(0.55) : f32(1)
    tint :: proc(c: [3]u8, k: f32) -> [3]u8 { return {u8(f32(c.r) * k), u8(f32(c.g) * k), u8(f32(c.b) * k)} }
    skin, hair, cloth := tint(l.skin, k), tint(l.hair, k), tint(l.cloth, k)
    // shoulders
    for i in 0 ..< 46 {
        w := 64 + f32(i) * 1.1
        fill(ren, cx - w / 2, base - 46 + f32(i), w, 1, mix(cloth, {0, 0, 0}, f32(i) / 120), a)
    }
    for i in 0 ..< 10 { fill(ren, cx - 12 + f32(i) * 1.2, base - 46 + f32(i) * 1.4, 2, 2, tint(l.trim, k), a); fill(ren, cx + 10 - f32(i) * 1.2, base - 46 + f32(i) * 1.4, 2, 2, tint(l.trim, k), a) } // collar
    fill(ren, cx - 9, base - 60, 18, 16, mix(skin, {0, 0, 0}, 0.2), a) // neck
    hy := base - 92
    if l.long_hair { ellipse(ren, cx, hy + 14, 30, 40, hair, 0.2, a) }
    ellipse(ren, cx, hy, 23, 29, skin, 0.3, a)
    // hair cap
    for dy := f32(-30); dy < -8; dy += 1 {
        hw := 25 * math.sqrt(max(1 - ((dy + 6) / 28) * ((dy + 6) / 28), 0))
        fill(ren, cx - hw, hy + dy, 2 * hw, 1, hair, a)
    }
    if l.long_hair { fill(ren, cx - 24, hy - 10, 6, 34, hair, a); fill(ren, cx + 18, hy - 10, 6, 34, hair, a) }
    if l.beard {
        for dy := f32(6); dy < 30; dy += 1 {
            hw := 21 * math.sqrt(max(1 - ((dy - 8) / 24) * ((dy - 8) / 24), 0))
            fill(ren, cx - hw, hy + dy, 2 * hw, 1, mix(hair, skin, 0.15), a)
        }
    }
    // eyes, brows, mouth
    ink := tint({40, 30, 30}, k)
    fill(ren, cx - 11, hy - 2, 5, 3, ink, a)
    fill(ren, cx + 6, hy - 2, 5, 3, ink, a)
    brow := hair
    switch expr {
    case "worried":
        for i in 0 ..< 7 { fill(ren, cx - 13 + f32(i), hy - 7 - f32(i) * 0.4, 1, 2, brow, a); fill(ren, cx + 12 - f32(i), hy - 7 - f32(i) * 0.4, 1, 2, brow, a) }
    case "stern":
        for i in 0 ..< 7 { fill(ren, cx - 13 + f32(i), hy - 9 + f32(i) * 0.5, 1, 2, brow, a); fill(ren, cx + 12 - f32(i), hy - 9 + f32(i) * 0.5, 1, 2, brow, a) }
    case:
        fill(ren, cx - 13, hy - 8, 8, 2, brow, a); fill(ren, cx + 5, hy - 8, 8, 2, brow, a)
    }
    mouth := tint({120, 50, 50}, k)
    my := hy + 13
    switch expr {
    case "smile":
        for i in 0 ..< 12 { d := f32(i) - 5.5; fill(ren, cx - 6 + f32(i), my - (1 - d * d / 30) * 2 + 1, 1, 2, mouth, a) }
    case "worried":
        for i in 0 ..< 10 { d := f32(i) - 4.5; fill(ren, cx - 5 + f32(i), my + (1 - d * d / 20) * -1.5 + 1, 1, 1, mouth, a) }
    case:
        fill(ren, cx - 5, my, 10, 2, mouth, a)
    }
    fill(ren, cx - 1, hy + 4, 2, 5, mix(skin, {0, 0, 0}, 0.18), a) // nose shade
}

draw_bg :: proc(g: ^Game, ren: ^SDL.Renderer, name: string) {
    t := g.time
    switch name {
    case "lamp_room":
        for y in 0 ..< VIEW_H { fill(ren, 0, f32(y), VIEW_W, 1, mix({70, 46, 32}, {30, 20, 16}, f32(y) / VIEW_H)) }
        // window with the storm outside
        fill(ren, 300, 40, 140, 100, {16, 22, 34})
        for i in 0 ..< 18 { x := 300 + f32((i * 37 + int(t * 300)) % 140); fill(ren, x, 40 + f32((i * 23) % 80), 1, 14, {90, 110, 140}, 140) }
        fill(ren, 300, 88, 140, 3, {54, 38, 28}); fill(ren, 368, 40, 3, 100, {54, 38, 28})
        // the great lens
        for r := f32(54); r > 6; r -= 6 { ellipse(ren, 150, 110, r, r * 1.2, mix({120, 100, 60}, {255, 230, 170}, 1 - r / 54), 0.1) }
        fill(ren, 0, 200, VIEW_W, 70, {40, 28, 22})
    case "cliff":
        for y in 0 ..< VIEW_H { fill(ren, 0, f32(y), VIEW_W, 1, mix({10, 14, 26}, {30, 38, 56}, f32(y) / 170)) }
        fill(ren, 0, 150, VIEW_W, 120, {14, 22, 36})
        for i in 0 ..< 30 { fill(ren, f32((i * 53) % VIEW_W), 156 + f32((i * 17) % 40), 18, 1, {40, 60, 84}) }
        for x in 0 ..< 200 { h := 60 + 20 * math.sin(f32(x) * 0.05) + f32(x) * 0.3; fill(ren, f32(x), VIEW_H - h, 1, h, {20, 18, 22}) }
        if int(t * 3) % 2 == 0 { fill(ren, 380, 160, 3, 3, {255, 240, 200}) } // the boat's signal
    case:
        // shore at stormy dusk, the lighthouse on the right
        for y in 0 ..< 150 { fill(ren, 0, f32(y), VIEW_W, 1, mix({44, 52, 76}, {196, 120, 80}, (f32(y) - 60) / 90)) }
        fill(ren, 0, 150, VIEW_W, 120, {30, 48, 66})
        for i in 0 ..< 40 { fill(ren, f32((i * 47 + int(t * 20)) % VIEW_W), 154 + f32((i * 13) % 60), 14, 1, {80, 104, 120}) }
        fill(ren, 360, 50, 18, 100, {40, 36, 40}); fill(ren, 356, 40, 26, 12, {60, 54, 50}); fill(ren, 362, 42, 14, 8, {255, 226, 150})
        fill(ren, 330, 150, 150, 120, {26, 24, 28})
        for i in 0 ..< 60 { x := f32((i * 31 + int(t * 260)) % VIEW_W); fill(ren, x, f32((i * 41 + int(t * 400)) % 200), 1, 10, {170, 180, 200}, 90) }
    }
}

// Word-wrapped text; returns the lines (temp).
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

choice_y :: proc(n, i: int) -> f32 { return 70 + f32(i) * 26 - f32(n) * 6 }

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    r := &g.run
    ve.post2d_begin(&g.post, ren, VIEW_W, VIEW_H)
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    draw_bg(g, ren, r.bg)
    for sl, i in r.slots {
        if len(sl.name) == 0 { continue }
        SLOT_X := [3]f32{90, 240, 390}
        cx := SLOT_X[i]
        speaking := ve.dialogue_state(r) != .Line || len(r.speaker) == 0 || strings.equal_fold(r.speaker, sl.name)
        tex := bust_texture(g, ren, i, sl.name, sl.expr, !speaking)
        dst := SDL.FRect{cx - BUST_W * BUST_SCALE / 2, VIEW_H - BUST_H * BUST_SCALE, BUST_W * BUST_SCALE, BUST_H * BUST_SCALE}
        SDL.RenderCopyF(ren, tex, nil, &dst)
    }
    // light: the lamp room's lens, the lighthouse lamp on the shore
    switch r.bg {
    case "lamp_room":
        ve.light2d_begin(&g.lights, {150, 130, 120})
        ve.light2d_add(&g.lights, {pos = {150, 110}, radius = 220, color = {255, 210, 150}, intensity = 0.95, glow = 0.5, glow_radius = 50})
        ve.light2d_apply(&g.lights, ren, VIEW_W, VIEW_H, {})
    case "cliff":
        ve.light2d_begin(&g.lights, {150, 156, 196})
        ve.light2d_add(&g.lights, {pos = {381, 161}, radius = 60, color = {255, 236, 200}, intensity = int(g.time * 3) % 2 == 0 ? 0.8 : 0.2, glow = 0.7, glow_radius = 8})
        ve.light2d_apply(&g.lights, ren, VIEW_W, VIEW_H, {})
    case "shore", "":
        ve.light2d_begin(&g.lights, {200, 196, 206})
        ve.light2d_add(&g.lights, {pos = {369, 46}, radius = 80, color = {255, 220, 150}, intensity = 0.6, glow = 0.6, glow_radius = 14})
        ve.light2d_apply(&g.lights, ren, VIEW_W, VIEW_H, {})
    }
    if g.flash > 0 { fill(ren, 0, 0, VIEW_W, VIEW_H, {230, 236, 255}, u8(g.flash * 160)) }
    ve.post2d_end(&g.post, ren)
    // UI
    ui := &g.ui
    INK :: ve.Ui_Color{240, 236, 226, 255}
    SH :: ve.Ui_Color{0, 0, 0, 180}
    ve.ui_hud_begin(ui)
    switch ve.dialogue_state(r) {
    case .Line:
        box := ve.Ui_Rect{16, 196, VIEW_W - 32, 66}
        ve.ui_rect(ui, box, {12, 12, 20, 215})
        ve.ui_rect(ui, {box.x, box.y, box.w, 1}, {226, 190, 120, 255})
        if len(r.speaker) > 0 {
            nw := ve.ui_text_size(ui, r.speaker, 1).x
            ve.ui_rect(ui, {box.x + 8, box.y - 13, nw + 14, 14}, {226, 190, 120, 255})
            ve.ui_text_scaled(ui, box.x + 15, box.y - 12, r.speaker, {30, 20, 14, 255}, 1, {})
        }
        shown := ve.dialogue_reveal(r, 0, CPS)
        for line, i in wrap(ui, shown, box.w - 24, 1) {
            ve.ui_text_scaled(ui, box.x + 12, box.y + 9 + f32(i) * 14, line, len(r.speaker) == 0 ? ve.Ui_Color{210, 214, 226, 255} : INK, 1, SH)
        }
        if ve.dialogue_revealed(r) && int(g.time * 2) % 2 == 0 { ve.ui_rect(ui, {box.x + box.w - 14, box.y + box.h - 10, 6, 4}, {226, 190, 120, 255}) }
    case .Choice:
        texts := ve.dialogue_choices(r)
        for t, i in texts {
            y := choice_y(len(texts), i)
            w := ve.ui_text_size(ui, t, 1).x + 30
            hot := i == g.pick
            ve.ui_rect(ui, {(VIEW_W - w) / 2, y, w, 20}, hot ? ve.Ui_Color{226, 190, 120, 235} : ve.Ui_Color{14, 14, 22, 215})
            ve.ui_text_scaled(ui, (VIEW_W - w) / 2 + 15, y + 4, t, hot ? ve.Ui_Color{30, 20, 14, 255} : INK, 1, hot ? {} : SH)
        }
    case .End:
        msg := "The End"
        mw := ve.ui_text_size(ui, msg, 2).x
        ve.ui_text_scaled(ui, (VIEW_W - mw) / 2, 110, msg, INK, 2, SH)
    }
    if g.backlog {
        ve.ui_rect(ui, {0, 0, VIEW_W, VIEW_H}, {6, 6, 10, 225})
        ve.ui_text_scaled(ui, 16, 8, "Backlog (L to close)", {226, 190, 120, 255}, 1, SH)
        y := f32(30)
        first := max(len(r.history) - 9, 0)
        for h in r.history[first:] {
            line := len(h.speaker) > 0 ? fmt.tprintf("%s: %s", h.speaker, h.text) : h.text
            for l in wrap(ui, line, VIEW_W - 40, 0.85) { ve.ui_text_scaled(ui, 20, y, l, INK, 0.85, SH); y += 11 }
            y += 4
        }
    }
    ve.ui_notices_draw(ui, &g.notices, .Top, {VIEW_W, VIEW_H}, 10, 1)
    ve.game_menu_draw(&g.menu, ui, {VIEW_W, VIEW_H}, 1)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

game_render :: proc(e: ^ve.Engine, ren: ^SDL.Renderer) { draw(cast(^Game)e.user_data, ren) }
game_shutdown :: proc(e: ^ve.Engine) { game_teardown(cast(^Game)e.user_data) }

SAVE_MAGIC :: u32(0x4e565644) // "DVVN"
SAVE_VERSION :: u32(1)

quick_save :: proc(g: ^Game) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "visual_novel") }
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    ve.dialogue_save(&g.run, &w)
    err := ve.save_write(g.data_dir, "quick", SAVE_MAGIC, SAVE_VERSION, fmt.tprintf("%d lines", g.run.lines), w.buf[:])
    ve.ui_notice_push(&g.notices, err == .None ? "Saved" : "Save failed", 1.5)
}

quick_load :: proc(g: ^Game) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "visual_novel") }
    slot, err := ve.save_read(g.data_dir, "quick", SAVE_MAGIC)
    if err != .None { ve.ui_notice_push(&g.notices, err == .Not_Found ? fmt.tprintf("No save yet (%s)", ve.input_action_key_text(&g.controls, "save")) : "Save damaged", 1.5); return }
    defer ve.save_slot_destroy(&slot)
    ok := slot.version == SAVE_VERSION && ve.dialogue_load(&g.run, &g.script, slot.payload)
    ve.ui_notice_push(&g.notices, ok ? "Loaded" : "That save is from another version of the story", 1.5)
}

// After `lines` lines (picking choices by the seed), or at the first menu
// with --choice; the current line is half revealed.
render_shot :: proc(path: string, lines: int, at_choice: bool, seed: u64, shot_menu: int) -> bool {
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
    rng := ve.rng_make(seed)
    r := &g.run
    for guard := 0; guard < 2000; guard += 1 {
        st := ve.dialogue_state(r)
        if st == .End { break }
        if at_choice && st == .Choice { g.pick = 1; break }
        if !at_choice && st == .Line && r.lines >= lines { break }
        if st == .Choice { ve.dialogue_choose(r, ve.rng_range_i(&rng, 0, len(r.choices) - 1)) } else { ve.dialogue_advance(r); ve.dialogue_advance(r) }
        tick(g, 0)
    }
    g.time = 1.3
    g.flash = 0
    if ve.dialogue_state(r) == .Line { r.shown = 0; ve.dialogue_reveal(r, 0.9, CPS) }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
