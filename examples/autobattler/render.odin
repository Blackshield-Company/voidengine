package autobattler

// Window, drawing and HUD on the SDL 2D renderer: the arena (seven columns,
// your three rows at the bottom), your formation in the shop phase and the
// replayed battle in the battle phase (units sliding cell to cell, attack
// lines, health bars), the bench, the shop cards, the players' health and
// places, the traits on the board, and the network panel on F3. Shots draw
// the same frame onto a software renderer over an SDL surface: no window.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

SW, SH :: 1280, 720
CELL :: f32(64)
ARENA_X :: f32(SW / 2) - CELL * BOARD_W / 2
ARENA_Y :: f32(56)
BENCH_Y :: ARENA_Y + CELL * 2 * BOARD_D + 14
SHOP_Y :: f32(SH - 154)

INK :: ve.Ui_Color{240, 236, 222, 255}
DIM :: ve.Ui_Color{160, 156, 146, 255}
GOLD :: ve.Ui_Color{255, 214, 96, 255}
RED :: ve.Ui_Color{255, 120, 100, 255}
GREEN :: ve.Ui_Color{130, 230, 120, 255}
SHADOW :: ve.Ui_Color{0, 0, 0, 200}
SEAT_NAME := [PLAYERS]string{"Bot client", "Bot client", "Brass bot", "Copper bot"}
TIER_RING := [4][3]u8{{0, 0, 0}, {176, 120, 70}, {196, 200, 210}, {250, 206, 90}}

Game :: struct {
    e:        ^ve.Engine,
    p:        Session,
    ui:       ve.Ui,
    time:     f32,
    post:     ve.Post2D,
    ok:       bool,
    shots_seen, falls_seen: int,
}

run_window :: proc(seed: u64) {
    g := new(Game)
    config := ve.EngineConfig{title = TITLE, width = SW, height = SH, target_fps = 60, app_id = "autobattler"}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    g.e = e
    g.p.seed = seed
    e.user_data = g
    e.game_api = ve.GameAPI{
        init = proc(e: ^ve.Engine) {
            g := cast(^Game)e.user_data
            SDL.RenderSetLogicalSize(e.renderer, SW, SH)
            sound_init(e)
            if !game_setup(g, g.p.seed, true, &sfx.mixer, e.window) { e.running = false; return }
            ve.game_settings_apply_audio(g.p.menu.settings, &sfx.mixer)
        },
        update = proc(e: ^ve.Engine, dt: f64) {
            g := cast(^Game)e.user_data
            if !g.ok { e.running = false; return }
            fr := session_update(&g.p, &e.input, e.window)
            if g.p.quit { e.running = false }
            hits, falls := battle_news(g)
            sound_step(me(&g.p), fr, f32(dt), hits, falls)
            g.time += f32(dt)
            free_all(context.temp_allocator)
        },
        render = proc(e: ^ve.Engine, ren: ^SDL.Renderer) {
            g := cast(^Game)e.user_data
            if g.ok { draw(g, ren) }
        },
        shutdown = proc(e: ^ve.Engine) { game_teardown(cast(^Game)e.user_data) },
    }
    ve.engine_run(e)
}

game_setup :: proc(g: ^Game, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) -> bool {
    g.ok = session_init(&g.p, seed, load_settings, mixer, window)
    ve.ui_init(&g.ui)
    g.post.settings, _ = ve.post2d_from_look_name("neutral_day")
    g.post.settings.bloom_threshold = max(g.post.settings.bloom_threshold, 0.8)
    return g.ok
}

game_teardown :: proc(g: ^Game) {
    ve.post2d_destroy(&g.post)
    ve.ui_destroy(&g.ui)
    session_destroy(&g.p)
}

// The battle's step now, and the attacks and falls since the last frame (sound).
battle_step_now :: proc(c: ^Ab_Client) -> (k: int, frac: f32) {
    if !c.have_battle || len(c.battle.frames) == 0 { return }
    s := c.battle_t / BATTLE_STEP
    k = clamp(int(s), 0, len(c.battle.frames) - 1)
    frac = k + 1 < len(c.battle.frames) ? s - f32(k) : 0
    return
}

battle_news :: proc(g: ^Game) -> (hits, falls: int) {
    c := me(&g.p)
    if !c.have_battle { g.shots_seen, g.falls_seen = 0, 0; return }
    k, _ := battle_step_now(c)
    n := 0
    for sh in c.battle.shots { if sh.step <= k { n += 1 } }
    if n < g.shots_seen { g.shots_seen = 0 }
    hits = n - g.shots_seen
    g.shots_seen = n
    dead := 0
    for f in c.battle.frames[k] { if f.hp <= 0 { dead += 1 } }
    if dead < g.falls_seen { g.falls_seen = 0 }
    falls = dead - g.falls_seen
    g.falls_seen = dead
    return
}

@(private = "file")
rect :: proc(ren: ^SDL.Renderer, x, y, w, h: f32, c: [4]u8) {
    SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], c[3])
    r := SDL.FRect{x, y, w, h}
    SDL.RenderFillRectF(ren, &r)
}

@(private = "file")
disc :: proc(ren: ^SDL.Renderer, c: [2]f32, r: f32, col: [4]u8) {
    SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], col[3])
    for dy := -r; dy <= r; dy += 1 {
        hw := math.sqrt(max(r * r - dy * dy, 0))
        rr := SDL.FRect{c.x - hw, c.y + dy, 2 * hw, 1}
        SDL.RenderFillRectF(ren, &rr)
    }
}

@(private = "file")
thick :: proc(ren: ^SDL.Renderer, a, b: [2]f32, w: f32, col: [4]u8) {
    SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], col[3])
    d := b - a
    l := math.sqrt(d.x * d.x + d.y * d.y)
    if l < 1e-3 { return }
    n := [2]f32{-d.y / l, d.x / l}
    for k := -w * 0.5; k <= w * 0.5; k += 0.7 {
        SDL.RenderDrawLineF(ren, a.x + n.x * k, a.y + n.y * k, b.x + n.x * k, b.y + n.y * k)
    }
}

@(private = "file")
shade :: proc(c: [3]u8, f: f32) -> [4]u8 {
    return {u8(min(f32(c[0]) * f, 255)), u8(min(f32(c[1]) * f, 255)), u8(min(f32(c[2]) * f, 255)), 255}
}

// A cell of the arena (column, row 0 at the top) to its centre in pixels.
cell_px :: proc(c: [2]f32) -> [2]f32 { return {ARENA_X + (c.x + 0.5) * CELL, ARENA_Y + (c.y + 0.5) * CELL} }

draw_piece :: proc(ren: ^SDL.Renderer, at: [2]f32, pc: Piece, r: f32, hpf: f32 = -1, enemy := false) {
    d := UNITS[pc.kind]
    disc(ren, at + {3, 5}, r, {10, 8, 12, 180})
    disc(ren, at, r + 3, shade(TIER_RING[d.tier], 1))
    disc(ren, at, r, shade(TRAIT_COL[d.trait], enemy ? 0.6 : 0.85))
    if d.range > 1 { disc(ren, at - {0, r * 0.25}, r * 0.32, {250, 240, 210, 255}) } else { rect(ren, at.x - r * 0.45, at.y - r * 0.12, r * 0.9, r * 0.24, {240, 236, 222, 255}) }
    for s in 0 ..< int(pc.star) { disc(ren, at + {(f32(s) - f32(pc.star - 1) / 2) * 10, r * 0.62}, 3.5, {255, 226, 120, 255}) }
    if hpf >= 0 {
        rect(ren, at.x - r, at.y - r - 10, 2 * r, 5, {20, 10, 10, 220})
        rect(ren, at.x - r, at.y - r - 10, 2 * r * clamp(hpf, 0, 1), 5, enemy ? [4]u8{240, 100, 80, 255} : [4]u8{120, 230, 90, 255})
    }
}

draw_scene :: proc(g: ^Game, ren: ^SDL.Renderer) {
    p := &g.p
    c := me(p)
    v := c.view
    SDL.SetRenderDrawColor(ren, 34, 30, 40, 255)
    SDL.RenderClear(ren)
    // the arena
    for y in 0 ..< 2 * BOARD_D {
        for x in 0 ..< BOARD_W {
            o := [2]f32{ARENA_X + f32(x) * CELL, ARENA_Y + f32(y) * CELL}
            mine := y >= BOARD_D
            base: [3]u8 = mine ? {74, 86, 104} : {98, 74, 74}
            rect(ren, o.x + 1, o.y + 1, CELL - 2, CELL - 2, shade(base, (x + y) % 2 == 0 ? 1 : 0.9))
        }
    }
    rect(ren, ARENA_X, ARENA_Y + CELL * BOARD_D - 1, CELL * BOARD_W, 2, {220, 200, 150, 255})
    if c.me < 0 { return }
    pl := &v.players[c.me]
    if v.phase == .Battle && c.have_battle {
        b := &c.battle
        k, frac := battle_step_now(c)
        flip := c.battle_side == 1
        pos :: proc(cl: [2]int, flip: bool) -> [2]f32 {
            if flip { return {f32(BOARD_W - 1 - cl.x), f32(2 * BOARD_D - 1 - cl.y)} }
            return {f32(cl.x), f32(cl.y)}
        }
        fr := b.frames[k]
        nx := k + 1 < len(b.frames) ? b.frames[k + 1] : fr
        for f, i in b.f {
            if fr[i].hp <= 0 { continue }
            a := pos(fr[i].cell, flip)
            bb := pos(nx[i].cell, flip)
            at := cell_px(a + (bb - a) * frac)
            enemy := f.side != c.battle_side
            draw_piece(ren, at, {f.kind, f.star}, CELL * 0.32, fr[i].hp / f.max, enemy)
        }
        for sh in b.shots {
            if sh.step < k - 1 || sh.step > k { continue }
            a := cell_px(pos(fr[sh.from].cell, flip))
            t := cell_px(pos(fr[sh.to].cell, flip))
            col := b.f[sh.from].side == c.battle_side ? [4]u8{255, 236, 150, 255} : [4]u8{255, 140, 110, 255}
            thick(ren, a, t, UNITS[b.f[sh.from].kind].range > 1 ? 2 : 4, col)
        }
    } else {
        // the formation the board will fight in
        cells: [dynamic][2]int
        defer delete(cells)
        formation(pl.board[:], &cells)
        for pc, i in pl.board {
            r := cells[i]
            draw_piece(ren, cell_px({f32(r.x), f32(BOARD_D + r.y)}), pc, CELL * 0.32)
        }
    }
    // the bench
    for b in 0 ..< BENCH {
        o := [2]f32{ARENA_X + CELL * 0.5 + f32(b) * CELL, BENCH_Y}
        rect(ren, o.x + 2, o.y, CELL - 4, CELL - 4, {50, 46, 58, 255})
        if pl.bench[b].star > 0 { draw_piece(ren, o + {CELL / 2 - 2, CELL / 2 - 2}, pl.bench[b], CELL * 0.28) }
    }
    // the cursor (the board pieces sit in formation; the cursor marks the roster entry)
    if v.phase == .Shop {
        cur := clamp(p.cursor, 0, roster_len(pl) - 1)
        o: [2]f32
        if cur < len(pl.board) {
            cells: [dynamic][2]int
            defer delete(cells)
            formation(pl.board[:], &cells)
            r := cells[cur]
            o = cell_px({f32(r.x), f32(BOARD_D + r.y)}) - {CELL / 2, CELL / 2}
        } else {
            o = {ARENA_X + CELL * 0.5 + f32(cur - len(pl.board)) * CELL, BENCH_Y - 2}
        }
        SDL.SetRenderDrawColor(ren, 255, 226, 120, 255)
        for k in 0 ..< 3 {
            r := SDL.FRect{o.x + f32(k), o.y + f32(k), CELL - 2 * f32(k), CELL - 2 * f32(k)}
            SDL.RenderDrawRectF(ren, &r)
        }
    }
    // the shop cards (shut in a battle)
    if v.phase != .Shop { return }
    for s in 0 ..< SHOP_SLOTS {
        x := f32(SW / 2) - 2.5 * 150 + f32(s) * 150
        k := pl.shop[s]
        rect(ren, x + 4, SHOP_Y, 142, 120, k >= 0 ? [4]u8{56, 50, 64, 255} : [4]u8{36, 34, 42, 255})
        if s == p.shop_at { rect(ren, x + 4, SHOP_Y - 4, 142, 3, {255, 226, 120, 255}) }
        if k >= 0 { draw_piece(ren, {x + 36, SHOP_Y + 40}, Piece{u8(k), 1}, 20) }
    }
}

draw_hud :: proc(g: ^Game, ren: ^SDL.Renderer) {
    p := &g.p
    c := me(p)
    v := c.view
    ui := &g.ui
    ve.ui_hud_begin(ui)
    ve.ui_rect(ui, {0, 0, SW, 42}, {20, 18, 26, 240})
    ve.ui_text_scaled(ui, 14, 10, TITLE, INK, 1.6, SHADOW)
    phase := v.phase == .Shop ? fmt.tprintf("Round %d · shop %.0f s", v.round, v.timer) : (v.phase == .Battle ? fmt.tprintf("Round %d · battle", v.round) : fmt.tprintf("Round %d · over", v.round))
    ve.ui_text_scaled(ui, 300, 12, phase, INK, 1.4, SHADOW)
    if c.me >= 0 {
        pl := &v.players[c.me]
        ve.ui_text_scaled(ui, 560, 12, fmt.tprintf("Gold %d", pl.gold), GOLD, 1.4, SHADOW)
        ve.ui_text_scaled(ui, 690, 12, fmt.tprintf("Health %d", pl.hp), pl.hp <= 6 ? RED : INK, 1.4, SHADOW)
        ve.ui_text_scaled(ui, 850, 14, fmt.tprintf("Board %d / %d", len(pl.board), board_cap(v.round)), DIM, 1.1, SHADOW)
        // the players
        ve.ui_rect(ui, {14, 56, 250, 26 + 30 * PLAYERS}, {16, 14, 22, 210})
        ve.ui_text_scaled(ui, 24, 62, "Players", DIM, 1.0)
        for &q, i in v.players {
            y := f32(86 + 30 * i)
            name := i == c.me ? "You" : SEAT_NAME[i]
            col := q.alive ? INK : DIM
            if c.have_battle && v.phase == .Battle && i == c.battle_opp { col = RED }
            ve.ui_text_scaled(ui, 24, y, name, col, 1.05, SHADOW)
            ve.ui_rect(ui, {110, y + 4, 100, 10}, {40, 20, 20, 255})
            ve.ui_rect(ui, {110, y + 4, 100 * f32(max(q.hp, 0)) / START_HP, 10}, q.alive ? ve.Ui_Color{120, 220, 90, 255} : ve.Ui_Color{90, 90, 90, 255})
            tag := q.alive ? fmt.tprintf("%d", q.hp) : fmt.tprintf("#%d", q.place)
            ve.ui_text_scaled(ui, 218, y, tag, col, 1.0)
        }
        // traits on the board
        tr := traits_of(pl.board[:])
        ve.ui_rect(ui, {14, 220, 250, 110}, {16, 14, 22, 210})
        ve.ui_text_scaled(ui, 24, 226, "Traits (2 different units turn on)", DIM, 0.95)
        blurbs := [Trait]string{.Iron = "+3 armour", .Ember = "attacks burn", .Wild = "attack faster"}
        for t, k in Trait {
            on := tr[t] >= 2
            tc := TRAIT_COL[t]
            ve.ui_text_scaled(ui, 24, 250 + f32(k) * 24, fmt.tprintf("%s %d · %s", TRAIT_NAME[t], tr[t], blurbs[t]), on ? ve.Ui_Color{tc[0], tc[1], tc[2], 255} : DIM, 1.0)
        }
        // shop card text
        if v.phase == .Battle {
            line := "The shop opens again after the battle"
            ls := ve.ui_text_size(ui, line, 1.2)
            ve.ui_text_scaled(ui, (SW - ls.x) / 2, SHOP_Y + 50, line, DIM, 1.2, SHADOW)
        }
        for s in 0 ..< SHOP_SLOTS {
            if v.phase != .Shop { break }
            x := f32(SW / 2) - 2.5 * 150 + f32(s) * 150
            k := pl.shop[s]
            ve.ui_text_scaled(ui, x + 12, SHOP_Y + 6, ve.input_action_key_text(&p.controls, BUY_ACTIONS[s]), GOLD, 1.0)
            if k < 0 { ve.ui_text_scaled(ui, x + 50, SHOP_Y + 50, "sold", DIM, 1.0); continue }
            d := UNITS[k]
            tc := TRAIT_COL[d.trait]
            ve.ui_text_scaled(ui, x + 64, SHOP_Y + 8, fmt.tprintf("%d gold", d.tier), d.tier <= pl.gold ? GOLD : DIM, 1.0)
            ve.ui_text_scaled(ui, x + 64, SHOP_Y + 30, TRAIT_NAME[d.trait], {tc[0], tc[1], tc[2], 255}, 0.95)
            ve.ui_text_scaled(ui, x + 12, SHOP_Y + 70, d.name, INK, 1.05, SHADOW)
            ve.ui_text_scaled(ui, x + 12, SHOP_Y + 94, fmt.tprintf("%.0f hp · %.0f atk · r%d", d.hp, d.atk, d.range), DIM, 0.85)
        }
        // the piece under the cursor
        ve.ui_rect(ui, {SW - 290, 56, 276, 120}, {16, 14, 22, 210})
        if v.phase == .Battle && c.have_battle {
            ve.ui_text_scaled(ui, SW - 280, 64, fmt.tprintf("Battle against %s", SEAT_NAME[c.battle_opp]), RED, 1.1, SHADOW)
            mine, theirs := 0, 0
            k, _ := battle_step_now(c)
            for f, i in c.battle.f { if c.battle.frames[k][i].hp > 0 { if f.side == c.battle_side { mine += 1 } else { theirs += 1 } } }
            ve.ui_text_scaled(ui, SW - 280, 92, fmt.tprintf("Yours standing %d · theirs %d", mine, theirs), INK, 1.0)
            ve.ui_text_scaled(ui, SW - 280, 116, fmt.tprintf("Replayed here · %d mismatches", c.mismatches), DIM, 0.9)
        } else if pc := roster_at(pl, clamp(p.cursor, 0, roster_len(pl) - 1)); pc != nil {
            d := UNITS[pc.kind]
            ve.ui_text_scaled(ui, SW - 280, 64, fmt.tprintf("%s %s", d.name, strings.repeat("*", int(pc.star), context.temp_allocator)), INK, 1.2, SHADOW)
            ve.ui_text_scaled(ui, SW - 280, 92, fmt.tprintf("tier %d · %s · sells %d", d.tier, TRAIT_NAME[d.trait], piece_cost(pc^)), DIM, 1.0)
            where_ := p.cursor < len(pl.board) ? "on the board" : "on the bench"
            ve.ui_text_scaled(ui, SW - 280, 116, where_, DIM, 1.0)
        } else {
            ve.ui_text_scaled(ui, SW - 280, 64, "An empty bench slot", DIM, 1.0)
        }
        if pl.last_won != 0 || v.round > 1 {
            res := pl.last_won > 0 ? "Last battle: won" : (pl.last_won < 0 ? "Last battle: lost" : "Last battle: draw")
            ve.ui_text_scaled(ui, SW - 280, 148, res, pl.last_won > 0 ? GREEN : (pl.last_won < 0 ? RED : DIM), 1.0)
        }
    }
    key :: proc(p: ^Session, a: string) -> string { return ve.input_action_key_text(&p.controls, a) }
    help := fmt.tprintf("1-5 buy · %s %s cursor · %s bench / board · %s sell · %s reroll (%d) · %s ready · %s pause", key(p, "cursor_left"), key(p, "cursor_right"), key(p, "toggle"), key(p, "sell"), key(p, "reroll"), REROLL_COST, key(p, "ready"), key(p, "pause"))
    ve.ui_text_scaled(ui, 14, SH - 22, help, DIM, 0.95, SHADOW)
    if p.flow.state == .Title && ve.game_menu_page(&p.menu) == .Title {
        line := "Online on 127.0.0.1: a listen server, you and a bot client, two server bots"
        ls := ve.ui_text_size(ui, line, 1.3)
        ve.ui_text_scaled(ui, (SW - ls.x) / 2, SH * 0.2, line, {225, 230, 238, 255}, 1.3, SHADOW)
    }
    if net_stats_on { ve.net_overlay_draw(ui, online_overlay(p.o, 0), SW - 290, 190, 1, "Network (your client)") }
    ve.game_result_draw(&p.result, ui, {SW, SH}, 2)
    ve.game_menu_draw(&p.menu, ui, {SW, SH}, 2)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    ve.post2d_begin(&g.post, ren, SW, SH)
    draw_scene(g, ren)
    ve.post2d_end(&g.post, ren)
    draw_hud(g, ren)
}

// The local client driven by a bot (shots).
shot_step :: proc(p: ^Session, skill: Skill, wait: ^int, hold_round := 0) {
    c := me(p)
    if c.me >= 0 && !c.waiting && c.view.round > 0 {
        wait^ -= 1
        if wait^ <= 0 {
            cmd := bot_cmd(c.view, c.me, skill)
            if c.view.round == hold_round { cmd = {} } // the shop as it opens, kept open for the shot
            if cmd.kind != .None { ab_client_send(c, cmd); wait^ = BOT_EVERY }
        }
    }
    online_step(p.o)
    free_all(context.temp_allocator)
}

// One frame without a window: round R's shop or battle (halfway), a menu
// page over it (title: round 2's shop), or the result screen after the
// first match the good pilot wins (win) or the bad pilot's (lose).
render_shot :: proc(path: string, seed: u64, round: int, battle: bool, shot_menu: int, outcome: ve.Game_Outcome) -> bool {
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    defer ve.ui_draw_sdl_release()
    g := new(Game)
    defer free(g)
    defer game_teardown(g)
    if !game_setup(g, seed, false) { return false }
    p := &g.p
    wait := 0
    LIMIT :: 3600 * HZ
    if outcome != .None {
        ve.game_menu_close(&p.menu)
        for _ in 0 ..< 4 {
            session_new_round(p)
            for k := 0; k < LIMIT && !client_done(me(p)); k += 1 { shot_step(p, outcome == .Win ? .Good : .Idle, &wait) }
            if outcome == .Lose || client_won(me(p)) { break }
        }
        if !client_done(me(p)) { return false }
        session_finish(p)
    } else {
        title := shot_menu == int(ve.Game_Menu_Page.Title)
        if !title { ve.game_menu_close(&p.menu); session_new_round(p) }
        want := title ? 2 : round
        c := me(p)
        for k := 0; k < LIMIT; k += 1 {
            v := c.view
            if v.round > want || v.phase == .Over { return false }
            if v.round == want {
                if (title || !battle) && v.phase == .Shop && v.timer < SHOP_TIME - 1 { break }
                if !title && battle && v.phase == .Battle && c.have_battle && c.battle_t > f32(len(c.battle.frames)) * BATTLE_STEP * 0.35 { break }
            }
            shot_step(p, .Good, &wait, title || !battle ? want : 0)
        }
        if shot_menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(shot_menu)) }
    }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
