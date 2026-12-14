package tactics

// Window, mouse input, drawing (terrain, ranges, units) and the side panel.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
select: MOUSE_LEFT
end_phase: E
pause: ESCAPE PAD_START
` + ve.UI_MENU_CONTROLS_DEFAULT

TS :: 24      // tile size in view pixels
OY :: 3       // map offset from the top
PANEL_X :: MAP_W * TS + 4

BLUE :: [3]u8{70, 130, 230}
RED :: [3]u8{214, 60, 54}

Game :: struct {
    e:        ^ve.Engine,
    sim:      Sim,
    seed:     u64,
    controls: ve.Input_Action_Map,
    ui:       ve.Ui,
    post:     ve.Post2D,
    time:     f32,
    selected: int,    // blue unit picked in the window, -1 none
    moved_to: [2]int, // where the selected unit moved (-1: not moved yet)
    ai_wait:  f32,
    log:      [4]string,
    plan:     Action, // the next AI action (shown in shots)
    show_plan: bool,
    menu:     ve.Game_Menu,
}

run_window :: proc(seed: u64) {
    g := new(Game)
    g.seed = seed
    config := ve.EngineConfig{title = TITLE, width = VIEW_W * 3, height = VIEW_H * 3, target_fps = 60, app_id = "tactics"}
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
    if post_look != "off" { g.post.settings, _ = ve.post2d_from_look_name(post_look) }
    g.selected = -1
    g.moved_to = {-1, -1}
}

game_teardown :: proc(g: ^Game) {
    ve.post2d_destroy(&g.post)
    ve.ui_destroy(&g.ui)
    ve.input_action_map_destroy(&g.controls)
    sim_destroy(&g.sim)
    for l in g.log { delete(l) }
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    SDL.RenderSetLogicalSize(e.renderer, VIEW_W, VIEW_H)
    game_setup(g)
    sound_init(e) // audio.odin
    menu_setup(g, true, .Title)
}

log_push :: proc(g: ^Game, text: string) {
    delete(g.log[len(g.log) - 1])
    for i := len(g.log) - 1; i > 0; i -= 1 { g.log[i] = g.log[i - 1] }
    g.log[0] = strings.clone(text)
}

describe :: proc(g: ^Game) {
    s := &g.sim
    if .Attack not_in s.events { return }
    a, t := &s.units[s.last.unit], &s.units[s.last.target]
    text := fmt.tprintf("%s hits %s: %d", CLASSES[a.class].name, CLASSES[t.class].name, s.last_dmg)
    if .Counter in s.events { text = fmt.tprintf("%s, back %d", text, s.last_counter) }
    log_push(g, text)
    if .Unit_Down in s.events { log_push(g, "A unit falls") }
    if .Victory in s.events { log_push(g, s.winner == 0 ? "Blue holds the ford" : "Red takes the ford") }
}

mouse_tile :: proc(e: ^ve.Engine) -> [2]int {
    x, y := int(e.input.mouse_x), int(e.input.mouse_y) - OY
    if x < 0 || y < 0 { return {-1, -1} }
    return {x / TS, y / TS}
}

game_update :: proc(e: ^ve.Engine, dt: f64) {
    g := cast(^Game)e.user_data
    sound_step(g, f32(dt)) // audio.odin
    if menu_update(g) { return }
    s := &g.sim
    g.time += f32(dt)
    if s.winner >= 0 { return }
    if s.turn.team == 1 { // red: the AI, one action every 0.4 s
        g.ai_wait -= f32(dt)
        if g.ai_wait <= 0 { g.ai_wait = 0.4; sim_ai_step(s); describe(g) }
        return
    }
    if ve.input_action_pressed(&g.controls, &e.input, "end_phase") { // end the blue phase
        for &u, i in s.units { if u.team == 0 { s.turn.acted[i] = true } }
        sim_ai_step(s)
        g.selected = -1
        return
    }
    if !ve.input_action_pressed(&g.controls, &e.input, "select") { return }
    t := mouse_tile(e)
    if !ve.tactics_in_map(&s.tmap, t) { return }
    occ := s.tmap.occupant[ve.tactics_index(&s.tmap, t)]
    if g.selected < 0 {
        if occ >= 0 && s.units[occ].team == 0 && !s.turn.acted[occ] { g.selected = occ; g.moved_to = {-1, -1} }
        return
    }
    u := &s.units[g.selected]
    if occ >= 0 && s.units[occ].team == 1 { // attack from where it stands (or the tile it was sent to)
        to := g.moved_to.x >= 0 ? g.moved_to : u.pos
        saved := u.pos
        u.pos = to
        ok := can_hit(s, u, to, s.units[occ].pos)
        u.pos = saved
        if ok { sim_act(s, {unit = g.selected, to = to, target = occ}); describe(g); g.selected = -1 }
        return
    }
    if occ == g.selected || t == g.moved_to { // wait here
        sim_act(s, {unit = g.selected, to = g.moved_to.x >= 0 ? g.moved_to : u.pos, target = -1})
        g.selected = -1
        return
    }
    r := ve.tactics_reach(&s.tmap, u.pos, CLASSES[u.class].move, s.team[:], context.temp_allocator)
    if r.can_stop[ve.tactics_index(&s.tmap, t)] { g.moved_to = t }
}

fill :: proc(ren: ^SDL.Renderer, x, y, w, h: f32, c: [3]u8, a: u8 = 255) {
    SDL.SetRenderDrawColor(ren, c.r, c.g, c.b, a)
    r := SDL.FRect{x, y, w, h}
    SDL.RenderFillRectF(ren, &r)
}

disc :: proc(ren: ^SDL.Renderer, cx, cy, r: f32, c: [3]u8, a: u8 = 255) {
    SDL.SetRenderDrawColor(ren, c.r, c.g, c.b, a)
    for dy := -r; dy <= r; dy += 1 {
        hw := math.sqrt(max(r * r - dy * dy, 0))
        rr := SDL.FRect{cx - hw, cy + dy, 2 * hw, 1}
        SDL.RenderFillRectF(ren, &rr)
    }
}

hash01 :: proc(x, y: int) -> f32 { h := u32(x * 73856093 ~ y * 19349663); h ~= h >> 13; h *= 0x5bd1e995; h ~= h >> 15; return f32(h & 0xffff) / 65535 }

draw_terrain :: proc(g: ^Game, ren: ^SDL.Renderer) {
    for row, y in MAP {
        for x in 0 ..< len(row) {
            px, py := f32(x * TS), f32(y * TS + OY)
            v := hash01(x, y)
            k := u8(v * 14)
            grass := [3]u8{78 + k, 104 + k, 58 + k / 2}
            switch row[x] {
            case '~':
                fill(ren, px, py, TS, TS, {42, 86, 128})
                w := math.sin(g.time * 1.5 + f32(x) * 0.9 + f32(y) * 1.3)
                fill(ren, px + 4 + w * 2, py + 8, 10, 1, {110, 160, 200})
                fill(ren, px + 10 - w * 2, py + 16, 8, 1, {90, 140, 186})
            case '#':
                fill(ren, px, py, TS, TS, {104, 100, 96})
                for j in 0 ..< 3 { fill(ren, px, py + f32(j * 8 + 7), TS, 1, {70, 66, 64}) }
                fill(ren, px + (y % 2 == 0 ? 8 : 16), py, 1, TS, {70, 66, 64})
            case 'b':
                fill(ren, px, py, TS, TS, {42, 86, 128})
                fill(ren, px + 2, py, TS - 4, TS, {130, 96, 60})
                for j in 0 ..< 4 { fill(ren, px + 2, py + f32(j * 6), TS - 4, 1, {90, 64, 40}) }
            case 'm':
                fill(ren, px, py, TS, TS, grass)
                for j in 0 ..< 10 {
                    w := f32(20 - 2 * j)
                    fill(ren, px + TS / 2 - w / 2, py + 4 + f32(j) * 1.8, w, 2, {128 - u8(j) * 3, 108 - u8(j) * 3, 76})
                }
                fill(ren, px + 10, py + 4, 4, 2, {200, 196, 186})
            case 'f':
                fill(ren, px, py, TS, TS, grass)
                for t in 0 ..< 3 {
                    cx := px + 6 + f32(t) * 6 + v * 3
                    cy := py + 9 + f32(t % 2) * 7
                    fill(ren, cx - 1, cy + 3, 2, 4, {80, 56, 34})
                    disc(ren, cx, cy, 4, {38, 82 + u8(t) * 6, 44})
                }
            case:
                fill(ren, px, py, TS, TS, grass)
                if v > 0.7 { fill(ren, px + v * 14, py + 6 + v * 8, 2, 2, {120, 150, 80}) }
            }
            fill(ren, px, py, TS, 1, {0, 0, 0}, 28)
            fill(ren, px, py, 1, TS, {0, 0, 0}, 28)
        }
    }
}

// Move tiles (blue), attackable enemies (red frames) and the chosen path.
draw_ranges :: proc(g: ^Game, ren: ^SDL.Renderer, ui_unit: int, to: [2]int, target: int) {
    s := &g.sim
    if ui_unit < 0 { return }
    u := &s.units[ui_unit]
    c := CLASSES[u.class]
    r := ve.tactics_reach(&s.tmap, u.pos, c.move, s.team[:], context.temp_allocator)
    for i in 0 ..< MAP_W * MAP_H {
        if !r.can_stop[i] { continue }
        p := ve.tactics_tile(&s.tmap, i)
        fill(ren, f32(p.x * TS) + 1, f32(p.y * TS + OY) + 1, TS - 2, TS - 2, {80, 150, 255}, 70)
    }
    // tiles it could hit from where it ends up
    from := to.x >= 0 ? to : u.pos
    for y in 0 ..< MAP_H {
        for x in 0 ..< MAP_W {
            p := [2]int{x, y}
            if !ve.tactics_in_range(&s.tmap, from, p, c.min_r, c.max_r, c.los) { continue }
            fill(ren, f32(x * TS) + 6, f32(y * TS + OY) + 6, TS - 12, TS - 12, {255, 90, 70}, 60)
        }
    }
    if to.x >= 0 {
        path := ve.tactics_path(&s.tmap, &r, to, context.temp_allocator)
        SDL.SetRenderDrawColor(ren, 255, 255, 255, 230)
        for i in 1 ..< len(path) {
            a, b := path[i - 1], path[i]
            for o in 0 ..< 2 {
                SDL.RenderDrawLineF(ren, f32(a.x * TS + TS / 2 + o), f32(a.y * TS + OY + TS / 2 + o), f32(b.x * TS + TS / 2 + o), f32(b.y * TS + OY + TS / 2 + o))
            }
        }
        fill(ren, f32(to.x * TS) + 1, f32(to.y * TS + OY) + 1, TS - 2, 2, {255, 255, 255})
        fill(ren, f32(to.x * TS) + 1, f32(to.y * TS + OY) + TS - 3, TS - 2, 2, {255, 255, 255})
    }
    if target >= 0 {
        t := s.units[target].pos
        for k in 0 ..< 2 {
            f := f32(k)
            fill(ren, f32(t.x * TS) + f, f32(t.y * TS + OY) + f, TS - 2 * f, 1, {255, 60, 40})
            fill(ren, f32(t.x * TS) + f, f32(t.y * TS + OY) + TS - 1 - f, TS - 2 * f, 1, {255, 60, 40})
            fill(ren, f32(t.x * TS) + f, f32(t.y * TS + OY) + f, 1, TS - 2 * f, {255, 60, 40})
            fill(ren, f32(t.x * TS) + TS - 1 - f, f32(t.y * TS + OY) + f, 1, TS - 2 * f, {255, 60, 40})
        }
    }
}

GLYPH := [Class]string{.Knight = "K", .Archer = "A", .Mage = "M", .Lancer = "L", .Brute = "B", .Bandit = "T", .Crossbow = "X", .Shaman = "S"}

draw_units :: proc(g: ^Game, ren: ^SDL.Renderer, ui: ^ve.Ui) {
    s := &g.sim
    for &u, i in s.units {
        if !u.alive { continue }
        cx, cy := f32(u.pos.x * TS + TS / 2), f32(u.pos.y * TS + OY + TS / 2)
        col := u.team == 0 ? BLUE : RED
        done := s.turn.acted[i] && int(u.team) == s.turn.team
        if done { col = {col.r / 2 + 40, col.g / 2 + 40, col.b / 2 + 40} }
        disc(ren, cx, cy + 5, 8, {0, 0, 0}, 70)
        disc(ren, cx, cy, 9, {20, 20, 26})
        disc(ren, cx, cy, 8, col)
        disc(ren, cx - 2, cy - 3, 3, {255, 255, 255}, 50)
        frac := f32(u.hp) / f32(CLASSES[u.class].hp)
        fill(ren, cx - 9, cy + 10, 18, 3, {20, 20, 20})
        fill(ren, cx - 9, cy + 10, 18 * frac, 3, frac > 0.5 ? [3]u8{110, 220, 90} : frac > 0.25 ? [3]u8{240, 200, 60} : [3]u8{240, 70, 50})
        gw := ve.ui_text_size(ui, GLYPH[u.class], 1)
        ve.ui_text_scaled(ui, cx - gw.x / 2, cy - gw.y / 2 - 1, GLYPH[u.class], {255, 255, 255, 255}, 1, {0, 0, 0, 160})
    }
}

draw_panel :: proc(g: ^Game, ui: ^ve.Ui, focus: int) {
    s := &g.sim
    INK :: ve.Ui_Color{232, 228, 216, 255}
    SH :: ve.Ui_Color{0, 0, 0, 160}
    x := f32(PANEL_X + 4)
    ve.ui_rect(ui, {f32(PANEL_X), 0, VIEW_W - f32(PANEL_X), VIEW_H}, {24, 24, 30, 255})
    ve.ui_text_scaled(ui, x, 6, TITLE, {240, 210, 140, 255}, 1, SH)
    ve.ui_text_scaled(ui, x, 22, fmt.tprintf("Round %d", s.turn.round), INK, 1, SH)
    phase := s.winner >= 0 ? (s.winner == 0 ? "Blue wins" : "Red wins") : s.turn.team == 0 ? "Blue phase" : "Red phase"
    ve.ui_text_scaled(ui, x, 36, phase, s.turn.team == 0 ? ve.Ui_Color{120, 170, 255, 255} : ve.Ui_Color{255, 110, 100, 255}, 1, SH)
    if focus >= 0 {
        u := &s.units[focus]
        c := CLASSES[u.class]
        ve.ui_text_scaled(ui, x, 58, c.name, INK, 1, SH)
        ve.ui_text_scaled(ui, x, 72, fmt.tprintf("HP %d/%d", u.hp, c.hp), INK, 0.9, SH)
        ve.ui_text_scaled(ui, x, 84, fmt.tprintf("Atk %d Def %d", c.atk, c.def), INK, 0.9, SH)
        ve.ui_text_scaled(ui, x, 96, fmt.tprintf("Move %d", c.move), INK, 0.9, SH)
        ve.ui_text_scaled(ui, x, 108, c.min_r == c.max_r ? fmt.tprintf("Range %d", c.max_r) : fmt.tprintf("Range %d-%d", c.min_r, c.max_r), INK, 0.9, SH)
        cover := terrain_def(tile_char(u.pos))
        if cover > 0 { ve.ui_text_scaled(ui, x, 120, fmt.tprintf("Cover +%d", cover), {150, 220, 140, 255}, 0.9, SH) }
    }
    for l, i in g.log {
        if len(l) == 0 { continue }
        ve.ui_text_scaled(ui, x, VIEW_H - 16 - f32(i) * 26, l, {210, 206, 196, u8(255 - i * 50)}, 0.75, SH)
    }
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.sim
    ve.post2d_begin(&g.post, ren, VIEW_W, VIEW_H)
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    fill(ren, 0, 0, VIEW_W, VIEW_H, {18, 18, 22})
    draw_terrain(g, ren)
    focus, to, target := g.selected, g.moved_to, -1
    if g.show_plan { focus, to, target = g.plan.unit, g.plan.to, g.plan.target }
    draw_ranges(g, ren, focus, to, target)
    ve.post2d_end(&g.post, ren)
    ui := &g.ui
    ve.ui_hud_begin(ui)
    draw_units(g, ren, ui)
    draw_panel(g, ui, focus)
    ve.game_menu_draw(&g.menu, ui, {VIEW_W, VIEW_H}, 1)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

game_render :: proc(e: ^ve.Engine, ren: ^SDL.Renderer) { draw(cast(^Game)e.user_data, ren) }
game_shutdown :: proc(e: ^ve.Engine) { game_teardown(cast(^Game)e.user_data) }

// The AI plays `actions` actions, then the frame shows the next unit's move
// range, attack reach, its chosen path and target.
render_shot :: proc(path: string, actions: int, seed: u64, shot_menu: int) -> bool {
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
    for g.sim.actions < actions && g.sim.winner < 0 && g.sim.turn.round <= MAX_ROUNDS {
        sim_ai_step(&g.sim)
        describe(g)
    }
    if g.sim.winner < 0 {
        if ui := ve.tactics_turn_next_unit(&g.sim.turn, g.sim.team[:], g.sim.alive[:]); ui >= 0 {
            g.plan = ai_action(&g.sim, ui)
            g.show_plan = true
        }
    }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
