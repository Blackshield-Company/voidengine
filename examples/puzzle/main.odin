package puzzle

import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import SDL "vendor:sdl2"
import engine "voidengine:core"

TITLE :: "VoidEngine — Puzzle"

// Puzzle example — match-3 style game. Starter: tools/new-game.sh --kind puzzle.
//
//   puzzle                          play in a window (click two adjacent gems to swap; on a touch screen tap, swipe
//                                   or drag a gem into its neighbour, long press for a hint; Esc / pad Start pauses)
//   puzzle --seed N                 headless: a seeded board, an autopilot takes the best swap for MOVES moves;
//                                   checks every board settles with no matches and no holes, every accepted
//                                   swap made a match, a board with no move left is reshuffled into one that
//                                   has one, the score only grows, and a rerun is hash-identical
//                                   and the TOUCH line: the same game played with synthetic fingers (touch.odin)
//   puzzle --seed N --shot out.bmp [--moves N] [--touch] [--menu title|pause|settings|controls]
//                                   render the board after N autopilot moves, offscreen (--touch: a finger
//                                   swiping the next move and its hint)
// Prints one PUZZLE summary line; exit code 1 if an invariant broke.
//
// Gems come from a seeded generator (`rng`), so a seed always deals the same
// board and the same refills.
rng: engine.Rng
puzzle_game :: struct {
    grid: [8][8]Gem,
    selected: Maybe(Vec2i),
    score: i32,
    combo: i32,
    animating: bool,
    particles: [dynamic]Particle,
    pending_clears: [dynamic]Vec2i,
    swap_a: Maybe(Vec2i),
    swap_b: Maybe(Vec2i),
    swap_progress: f32,
    clear_flash: f32,
    // touch (touch.odin)
    hint:        [2]Vec2i, // a long press shows the best swap for hint_t seconds
    hint_t:      f32,
    finger_on:   bool,     // a finger is on the board (drawn as a ring and a trail)
    finger_from: [2]f32,
    finger_at:   [2]f32,
    touch_help:  bool,     // a touch screen (or the mouse as a finger) is in use: say how to play by touch
}

Gem :: struct {
    color: GemColor,
    x: f32,  // Animated pixel position
    y: f32,
    target_x: i32,
    target_y: i32,
    matched: bool,
    falling: bool,
}

GemColor :: enum {
    red,
    green,
    blue,
    yellow,
    purple,
    orange,
    empty,
}

Vec2i :: struct {
    x: i32,
    y: i32,
}

Particle :: struct {
    x: f32,
    y: f32,
    vx: f32,
    vy: f32,
    life: f32,
    max_life: f32,
    color: SDL.Color,
    size: f32,
}

GRID_SIZE :: 8
CELL_SIZE :: 64
GRID_OFFSET_X :: 32
GRID_OFFSET_Y :: 100

GEM_COLORS := [GemColor]SDL.Color{
    .red     = {230, 80, 80, 255},
    .green   = {80, 230, 120, 255},
    .blue    = {80, 150, 230, 255},
    .yellow  = {230, 210, 80, 255},
    .purple  = {180, 80, 230, 255},
    .orange  = {230, 150, 60, 255},
    .empty   = {0, 0, 0, 0},
}

MOVES :: 60

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = engine.report_assertion_failure
    if engine.report_start("") { return }
    seed := u64(0)
    shot := ""
    moves := 12
    shot_menu := -1
    shot_touch := false
    headless := false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--touch": shot_touch = true
        case args[i] == "--moves" && i + 1 < len(args): i += 1; moves, _ = strconv.parse_int(args[i])
        case args[i] == "--menu" && i + 1 < len(args):
            i += 1
            page, parsed := engine.game_menu_page_from_string(args[i])
            if !parsed { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case:
            fmt.eprintln("usage: puzzle [--seed N] [--shot FILE.bmp [--moves N] [--touch] [--menu title|pause|settings|controls]]")
            os.exit(2)
        }
    }
    if headless || len(shot) > 0 {
        ok := true
        if headless { ok = run_headless(seed) }
        if len(shot) > 0 { ok = render_shot(shot, seed, moves, shot_menu, shot_touch) && ok }
        os.exit(ok ? 0 : 1)
    }
    rng = engine.rng_make(u64(engine.rand_int_range(1, 1 << 30)))
    config := engine.EngineConfig{
        title = TITLE,
        width = 600,
        height = 720,
        target_fps = 60.0,
        enable_hot_reload = false,
        asset_path = "assets",
        app_id = "voidengine-puzzle",
    }

    e := engine.engine_init(config)
    defer engine.engine_shutdown(e)

    game := new(puzzle_game)
    game.particles = make([dynamic]Particle)
    game.pending_clears = make([dynamic]Vec2i)
    new_board(game)

    e.user_data = game

    e.game_api = engine.GameAPI{
        init = proc(e: ^engine.Engine) {
            fmt.println("🧩 Puzzle example initialized")
            fmt.println("Click adjacent gems to swap and match 3+")
            sound_init(e) // audio.odin
            puzzle_menu_setup(e, true, .Title)
        },
        update = proc(e: ^engine.Engine, dt: f64) {
            game := cast(^puzzle_game)e.user_data
            puzzle_update(game, e, dt)
            sound_step(game, f32(dt)) // audio.odin
        },
        render = proc(e: ^engine.Engine, renderer: ^SDL.Renderer) {
            game := cast(^puzzle_game)e.user_data
            polish_render(game, e, renderer) // polish.odin
        },
        shutdown = proc(e: ^engine.Engine) {
            puzzle_menu_shutdown()
            fmt.println("🧩 Puzzle example shutdown")
        },
        handle_event = proc(e: ^engine.Engine, event: ^SDL.Event) -> bool {
            return true
        },
    }

    engine.engine_run(e)
}

// A fresh board with no matches on it and at least one move.
new_board :: proc(game: ^puzzle_game) {
    init_grid(game)
    settle_quiet(game)
    for !has_move(game) { reshuffle(game) }
}

// Clear matches without scoring until the board is still (deals, reshuffles).
settle_quiet :: proc(game: ^puzzle_game) {
    for find_matches(game) > 0 {
        clear_matches(game, false)
        apply_gravity(game)
        fill_grid(game)
    }
}

// Is there a swap that makes a match?
has_move :: proc(game: ^puzzle_game) -> bool {
    m, _ := best_move(game)
    return m > 0
}

// The swap that clears the most gems at once (0 when there is none).
best_move :: proc(game: ^puzzle_game) -> (cleared: i32, move: [2]Vec2i) {
    for y in 0..<GRID_SIZE {
        for x in 0..<GRID_SIZE {
            for d in ([2]Vec2i{{1, 0}, {0, 1}}) {
                a := Vec2i{i32(x), i32(y)}
                b := Vec2i{a.x + d.x, a.y + d.y}
                if b.x >= GRID_SIZE || b.y >= GRID_SIZE { continue }
                swap_gems(game, a, b)
                n := find_matches(game)
                for yy in 0..<GRID_SIZE { for xx in 0..<GRID_SIZE { game.grid[yy][xx].matched = false } }
                swap_gems(game, a, b)
                if n > cleared { cleared, move = n, {a, b} }
            }
        }
    }
    return
}

// Deal the same gems in a new order (seeded) until the board is still and has a move.
reshuffle :: proc(game: ^puzzle_game) {
    for tries := 0; tries < 100; tries += 1 {
        for i := GRID_SIZE * GRID_SIZE - 1; i > 0; i -= 1 {
            j := engine.rng_range_i(&rng, 0, i)
            a := &game.grid[i / GRID_SIZE][i % GRID_SIZE]
            b := &game.grid[j / GRID_SIZE][j % GRID_SIZE]
            a.color, b.color = b.color, a.color
        }
        if find_matches(game) == 0 && has_move(game) { return }
        for yy in 0..<GRID_SIZE { for xx in 0..<GRID_SIZE { game.grid[yy][xx].matched = false } }
    }
    init_grid(game) // a hopeless multiset: deal fresh gems
    settle_quiet(game)
}

init_grid :: proc(game: ^puzzle_game) {
    for y in 0..<GRID_SIZE {
        for x in 0..<GRID_SIZE {
            game.grid[y][x] = Gem{
                color = GemColor(engine.rng_range_i(&rng, 0, 5)),
                x = f32(x * CELL_SIZE + GRID_OFFSET_X),
                y = f32(y * CELL_SIZE + GRID_OFFSET_Y),
                target_x = i32(x),
                target_y = i32(y),
            }
        }
    }
}

fill_grid :: proc(game: ^puzzle_game) {
    for y in 0..<GRID_SIZE {
        for x in 0..<GRID_SIZE {
            if game.grid[y][x].color == .empty {
                game.grid[y][x].color = GemColor(engine.rng_range_i(&rng, 0, 5))
                game.grid[y][x].matched = false
                game.grid[y][x].falling = false
            }
        }
    }
}

puzzle_update :: proc(game: ^puzzle_game, e: ^engine.Engine, dt: f64) {
    if puzzle_menu_update(e) { return }
    dt_f32 := f32(dt)

    // Input: a click picks a gem (two neighbours swap); touch gestures
    // (touch.odin) tap, swipe or drag a gem into its neighbour, a long press
    // shows a hint. Clicks SDL makes from touches are left to the gestures.
    puzzle_touch_screen(e)
    game.touch_help = e.input.touch.any_touch || e.input.touch.from_mouse
    if !game.animating {
        if engine.input_action_pressed(&puzzle_controls, &e.input, "select") && !engine.input_mouse_is_touch(&e.input) {
            if cell, ok := cell_at({f32(e.input.mouse_x), f32(e.input.mouse_y)}); ok { board_pick(game, cell) }
        }
        for it in puzzle_touch_intents(game, &e.input.touch) { board_intent(game, it) }
    }
    puzzle_touch_follow(game, &e.input.touch)
    if game.hint_t > 0 { game.hint_t -= dt_f32 }

    // Process swap animation
    if game.animating && game.swap_a != nil && game.swap_b != nil {
        game.swap_progress += dt_f32 * 12.0
        if game.swap_progress >= 1.0 {
            a := game.swap_a.?
            b := game.swap_b.?
            swap_gems(game, a, b)
            matches := find_matches(game)
            if matches == 0 {
                // Revert invalid swap
                swap_gems(game, a, b)
            } else {
                game.combo = 1
                game.clear_flash = 0.3
            }
            game.swap_a = nil
            game.swap_b = nil
            game.animating = false
            game.swap_progress = 0.0
        }
    }

    // Clear matches and cascade
    if !game.animating && game.swap_a == nil {
        matches := find_matches(game)
        if matches > 0 {
            game.clear_flash = max(game.clear_flash, 0.2)
            game.score += matches * 10 * game.combo
            game.combo += 1
            clear_matches(game, true)
            apply_gravity(game)
            fill_grid(game)
            // Keep cascading if new matches formed
        } else {
            game.combo = 1
            if !has_move(game) { reshuffle(game) } // no move left: shuffle instead of a dead board
        }
    }

    // Animate gem positions toward targets
    speed := 10.0 * dt_f32
    for y in 0..<GRID_SIZE {
        for x in 0..<GRID_SIZE {
            gem := &game.grid[y][x]
            target_px := f32(x * CELL_SIZE + GRID_OFFSET_X)
            target_py := f32(y * CELL_SIZE + GRID_OFFSET_Y)
            gem.x = engine.lerp(gem.x, target_px, speed)
            gem.y = engine.lerp(gem.y, target_py, speed)
        }
    }

    // Flash decay
    if game.clear_flash > 0 {
        game.clear_flash -= dt_f32
        if game.clear_flash < 0 {
            game.clear_flash = 0
        }
    }

    // Update particles
    for i := len(game.particles) - 1; i >= 0; i -= 1 {
        p := &game.particles[i]
        p.x += p.vx * dt_f32
        p.y += p.vy * dt_f32
        p.life -= dt_f32
        if p.life <= 0 {
            unordered_remove(&game.particles, i)
        }
    }
}

// The cell under a window position.
cell_at :: proc(p: [2]f32) -> (Vec2i, bool) {
    mx, my := p.x - GRID_OFFSET_X, p.y - GRID_OFFSET_Y
    if mx < 0 || my < 0 { return {}, false }
    gx, gy := i32(mx) / CELL_SIZE, i32(my) / CELL_SIZE
    if gx >= GRID_SIZE || gy >= GRID_SIZE { return {}, false }
    return {gx, gy}, true
}

// The centre of a cell in window pixels.
cell_centre :: proc(c: Vec2i) -> [2]f32 {
    return {f32(c.x * CELL_SIZE + GRID_OFFSET_X + CELL_SIZE / 2), f32(c.y * CELL_SIZE + GRID_OFFSET_Y + CELL_SIZE / 2)}
}

// A click or a tap on a gem: select it, or swap it with the selected neighbour.
board_pick :: proc(game: ^puzzle_game, pos: Vec2i) {
    if sel, ok := game.selected.?; ok {
        if sel == pos {
            game.selected = nil
        } else if is_adjacent(sel, pos) {
            board_swap(game, sel, pos)
        } else {
            game.selected = pos
        }
    } else {
        game.selected = pos
    }
}

// Start the swap animation (it reverts at the end when it makes no match).
board_swap :: proc(game: ^puzzle_game, a, b: Vec2i) {
    if !is_adjacent(a, b) { return }
    game.swap_a, game.swap_b = a, b
    game.animating = true
    game.swap_progress = 0.0
    game.selected = nil
    game.hint_t = 0
}

board_intent :: proc(game: ^puzzle_game, it: Touch_Intent) {
    switch it.kind {
    case .Pick: board_pick(game, it.a)
    case .Swap: board_swap(game, it.a, it.b)
    case .Select: game.selected = it.a
    case .Hint:
        game.hint, game.hint_t = [2]Vec2i{it.a, it.b}, 2
        game.selected = nil
    }
}

is_adjacent :: proc(a, b: Vec2i) -> bool {
    dx := abs(a.x - b.x)
    dy := abs(a.y - b.y)
    return (dx == 1 && dy == 0) || (dx == 0 && dy == 1)
}

swap_gems :: proc(game: ^puzzle_game, a, b: Vec2i) {
    temp := game.grid[a.y][a.x]
    game.grid[a.y][a.x] = game.grid[b.y][b.x]
    game.grid[b.y][b.x] = temp

    // Update target positions
    game.grid[a.y][a.x].target_x = a.x
    game.grid[a.y][a.x].target_y = a.y
    game.grid[b.y][b.x].target_x = b.x
    game.grid[b.y][b.x].target_y = b.y
}

find_matches :: proc(game: ^puzzle_game) -> i32 {
    count: i32 = 0

    // Horizontal
    for y in 0..<GRID_SIZE {
        x := 0
        for x < GRID_SIZE {
            color := game.grid[y][x].color
            if color == .empty {
                x += 1
                continue
            }
            run := 1
            for x + run < GRID_SIZE && game.grid[y][x + run].color == color {
                run += 1
            }
            if run >= 3 {
                for i in 0..<run {
                    game.grid[y][x + i].matched = true
                }
                count += i32(run)
            }
            x += run
        }
    }

    // Vertical
    for x in 0..<GRID_SIZE {
        y := 0
        for y < GRID_SIZE {
            color := game.grid[y][x].color
            if color == .empty {
                y += 1
                continue
            }
            run := 1
            for y + run < GRID_SIZE && game.grid[y + run][x].color == color {
                run += 1
            }
            if run >= 3 {
                for i in 0..<run {
                    game.grid[y + i][x].matched = true
                }
                count += i32(run)
            }
            y += run
        }
    }

    return count
}

clear_matches :: proc(game: ^puzzle_game, spawn_particles: bool) {
    for y in 0..<GRID_SIZE {
        for x in 0..<GRID_SIZE {
            if game.grid[y][x].matched {
                if spawn_particles {
                    spawn_gem_particles(game, i32(x), i32(y), game.grid[y][x].color)
                }
                game.grid[y][x].color = .empty
                game.grid[y][x].matched = false
            }
        }
    }
}

apply_gravity :: proc(game: ^puzzle_game) {
    for x in 0..<GRID_SIZE {
        write_y := GRID_SIZE - 1
        for y := GRID_SIZE - 1; y >= 0; y -= 1 {
            if game.grid[y][x].color != .empty {
                if write_y != y {
                    game.grid[write_y][x] = game.grid[y][x]
                    game.grid[write_y][x].target_x = i32(x)
                    game.grid[write_y][x].target_y = i32(write_y)
                    game.grid[y][x].color = .empty
                }
                write_y -= 1
            }
        }
    }
}

spawn_gem_particles :: proc(game: ^puzzle_game, x, y: i32, color: GemColor) {
    px := f32(x * CELL_SIZE + GRID_OFFSET_X + CELL_SIZE / 2)
    py := f32(y * CELL_SIZE + GRID_OFFSET_Y + CELL_SIZE / 2)
    col := GEM_COLORS[color]
    for i in 0..<8 {
        angle := f32(i) * 0.785
        speed := 80.0 + f32(engine.rand_int_range(0, 80))
        p := Particle{
            x = px,
            y = py,
            vx = math.cos(angle) * speed,
            vy = math.sin(angle) * speed,
            life = 0.4 + f32(engine.rand_int_range(0, 40)) / 100.0,
            max_life = 0.8,
            color = col,
            size = 2.0 + f32(engine.rand_int_range(0, 5)),
        }
        append(&game.particles, p)
    }
}

puzzle_render :: proc(game: ^puzzle_game, e: ^engine.Engine, renderer: ^SDL.Renderer) {
    // Background
    engine.draw_rect(renderer, 0, 0, e.config.width, e.config.height, engine.color(30, 20, 40, 255))

    // Grid background
    engine.draw_rect(renderer, GRID_OFFSET_X - 4, GRID_OFFSET_Y - 4,
        GRID_SIZE * CELL_SIZE + 8, GRID_SIZE * CELL_SIZE + 8, engine.color(20, 15, 30, 255))

    // Selection flash
    if game.clear_flash > 0 {
        flash := u8(50 + i32(game.clear_flash * 400.0))
        engine.draw_rect(renderer, 0, 0, e.config.width, e.config.height, engine.color(flash, flash, flash, 30))
    }

    // Draw grid cells
    for y in 0..<GRID_SIZE {
        for x in 0..<GRID_SIZE {
            gem := game.grid[y][x]
            if gem.color == .empty {
                continue
            }
            draw_gem(renderer, gem, i32(x), i32(y))
        }
    }

    // Selection highlight
    if sel, ok := game.selected.?; ok {
        sx := sel.x * CELL_SIZE + GRID_OFFSET_X - 4
        sy := sel.y * CELL_SIZE + GRID_OFFSET_Y - 4
        engine.draw_rect_outline(renderer, sx, sy, CELL_SIZE + 8, CELL_SIZE + 8, engine.color(255, 255, 255, 200))
    }

    // Draw particles
    for p in game.particles {
        alpha := u8(255 * (p.life / p.max_life))
        c := p.color
        c.a = alpha
        engine.draw_rect(renderer, i32(p.x), i32(p.y), i32(p.size), i32(p.size), c)
    }

    // HUD
    draw_puzzle_hud(renderer, game, e.config.width, e.config.height)
}

draw_gem :: proc(renderer: ^SDL.Renderer, gem: Gem, x, y: i32) {
    pad: i32 = 4
    size := i32(CELL_SIZE - pad * 2)
    col := GEM_COLORS[gem.color]

    // Shadow
    engine.draw_rect(renderer, i32(gem.x) + pad + 2, i32(gem.y) + pad + 2, size, size, engine.color(0, 0, 0, 80))
    // Gem
    engine.draw_rect(renderer, i32(gem.x) + pad, i32(gem.y) + pad, size, size, col)
    // Highlight
    engine.draw_rect(renderer, i32(gem.x) + pad + 4, i32(gem.y) + pad + 4, size / 3, size / 6, engine.color(255, 255, 255, 60))
}

hud_ui: engine.Ui
hud_ready: bool

draw_puzzle_hud :: proc(renderer: ^SDL.Renderer, game: ^puzzle_game, screen_w, screen_h: i32) {
    // Score bar
    engine.draw_rect(renderer, 20, 20, screen_w - 40, 50, engine.color(20, 15, 30, 255))
    if !hud_ready { engine.ui_init(&hud_ui); hud_ready = true }
    ui := &hud_ui
    engine.ui_hud_begin(ui)
    engine.ui_text_scaled(ui, 36, 30, fmt.tprintf("Score %d", game.score), {255, 236, 200, 255}, 2, {0, 0, 0, 160})
    hint := "swap two neighbours to line up 3"
    engine.ui_text_scaled(ui, f32(screen_w) - 36 - engine.ui_text_size(ui, hint, 1).x, 40, hint, {170, 160, 190, 255}, 1)
    if game.combo > 1 { engine.ui_text_scaled(ui, f32(screen_w) - 160, 78, fmt.tprintf("combo x%d", game.combo), {255, 200, 80, 255}, 1) }
    if !puzzle_menu.open { puzzle_touch_draw(ui, game, f32(screen_w), f32(screen_h)) } // touch.odin
    engine.game_menu_draw(&puzzle_menu, ui, {f32(screen_w), f32(screen_h)}, 2)
    engine.ui_draw_sdl(engine.ui_end(ui), renderer)

    // Combo indicator
    if game.combo > 1 && !puzzle_menu.open {
        for i in 0..<min(game.combo, 10) {
            engine.draw_rect(renderer, screen_w - 30 - i * 12, 96, 8, 16, engine.color(255, 200, 80, 255))
        }
    }
}

abs :: proc(x: i32) -> i32 {
    if x < 0 {
        return -x
    }
    return x
}

min :: proc(a, b: i32) -> i32 {
    if a < b {
        return a
    }
    return b
}

max :: proc(a, b: f32) -> f32 {
    if a > b {
        return a
    }
    return b
}

// ---------------------------------------------------------------------------
// Headless: the autopilot and the invariants
// ---------------------------------------------------------------------------

Play_Stats :: struct { moves, cascades, reshuffles: int, score: i32, why: string }

// One move: swap, then clear / fall / refill until still, scoring like the window.
play_move :: proc(game: ^puzzle_game, st: ^Play_Stats) {
    n, mv := best_move(game)
    if n == 0 { st.why = "no move on a board that should have one"; return }
    play_swap(game, st, mv)
}

// Swap a and b and settle, as the window does once the swap animation ends.
play_swap :: proc(game: ^puzzle_game, st: ^Play_Stats, mv: [2]Vec2i) {
    before := game.score
    swap_gems(game, mv[0], mv[1])
    game.combo = 1
    first := true
    for {
        m := find_matches(game)
        if m == 0 { break }
        if !first { st.cascades += 1 }
        first = false
        game.score += m * 10 * game.combo
        game.combo += 1
        clear_matches(game, false)
        apply_gravity(game)
        fill_grid(game)
    }
    if first { st.why = "an accepted swap made no match" }
    if game.score < before + 30 { st.why = "a move scored less than one match" }
    if !has_move(game) { reshuffle(game); st.reshuffles += 1 }
    st.moves += 1
    st.score = game.score
}

board_check :: proc(game: ^puzzle_game) -> string {
    for y in 0..<GRID_SIZE {
        for x in 0..<GRID_SIZE { if game.grid[y][x].color == .empty { return "a hole in the board" } }
    }
    if find_matches(game) > 0 { return "matches left on a settled board" }
    if !has_move(game) { return "a dead board was not reshuffled" }
    return ""
}

board_hash :: proc(game: ^puzzle_game) -> u64 {
    h := u64(0xcbf29ce484222325)
    for y in 0..<GRID_SIZE { for x in 0..<GRID_SIZE { h = (h ~ u64(game.grid[y][x].color)) * 0x100000001b3 } }
    return (h ~ u64(game.score)) * 0x100000001b3
}

play :: proc(seed: u64, moves: int) -> (game: ^puzzle_game, st: Play_Stats) {
    rng = engine.rng_make(seed)
    game = new(puzzle_game)
    new_board(game)
    if w := board_check(game); w != "" { st.why = w; return }
    for st.moves < moves && st.why == "" {
        play_move(game, &st)
        if w := board_check(game); w != "" && st.why == "" { st.why = w }
    }
    return
}

run_headless :: proc(seed: u64) -> bool {
    a, st := play(seed, MOVES)
    defer free(a)
    b, _ := play(seed, MOVES)
    defer free(b)
    ok := st.why == ""
    // a dead board (no swap makes a match) must reshuffle into a live, still one
    dead := new(puzzle_game)
    defer free(dead)
    found := false
    for k1 in 1 ..< 6 {
        for k2 in 1 ..< 6 {
            for y in 0..<GRID_SIZE { for x in 0..<GRID_SIZE { dead.grid[y][x].color = GemColor((k1 * x + k2 * y) % 6) } }
            if find_matches(dead) == 0 && !has_move(dead) { found = true; break }
        }
        if found { break }
    }
    if ok && !found { ok = false; st.why = "could not build a dead board to test the reshuffle" }
    if ok {
        reshuffle(dead)
        if w := board_check(dead); w != "" { ok = false; st.why = "reshuffle left a bad board" }
    }
    ha := board_hash(a)
    if ok && ha != board_hash(b) { ok = false; st.why = "rerun differs" }
    fmt.printfln("PUZZLE seed=%d moves=%d score=%d cascades=%d reshuffles=%d hash=%16x %s%s",
        seed, st.moves, st.score, st.cascades, st.reshuffles, ha, ok ? "OK" : "FAIL ", st.why)
    return touch_check(seed) && ok // touch.odin: the same game played with fingers
}

render_shot :: proc(path: string, seed: u64, moves: int, shot_menu: int = -1, touch := false) -> bool {
    W, H :: 600, 720
    surf := SDL.CreateRGBSurfaceWithFormat(0, W, H, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    game, st := play(seed, moves)
    defer free(game)
    // show the next swap the autopilot would take, mid-way, with a little spark
    if n, mv := best_move(game); n > 0 {
        game.selected = mv[0]
        if touch { // a finger swiping the gem into its neighbour, and the hint a long press shows
            game.finger_on, game.finger_from = true, cell_centre(mv[0])
            game.finger_at = game.finger_from + (cell_centre(mv[1]) - game.finger_from) * 0.7
            game.hint, game.hint_t = mv, 1
            game.touch_help = true
        }
    }
    for y in 0..<GRID_SIZE { for x in 0..<GRID_SIZE { game.grid[y][x].x = f32(x * CELL_SIZE + GRID_OFFSET_X); game.grid[y][x].y = f32(y * CELL_SIZE + GRID_OFFSET_Y) } }
    game.combo = i32(min(i32(st.cascades), 6)) + 1
    e := new(engine.Engine)
    defer free(e)
    e.config.width, e.config.height = W, H
    if shot_menu >= 0 { puzzle_menu_setup(e, false, engine.Game_Menu_Page(shot_menu)) }
    defer puzzle_menu_shutdown()
    defer engine.ui_draw_sdl_release()
    polish_render(game, e, ren) // polish.odin
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
