package roguelike

// Roguelike genre sample (GENRES.md G8): a seeded dungeon (grid_dungeon),
// symmetric shadowcasting FOV and fog of war (grid_fov), an energy turn
// scheduler with fast rats, goblins and slow zombies (grid_fov turn_*),
// monsters that chase what they see with A* (pathfind) and remember the last
// known position, melee combat, and a side panel + message log drawn with the
// engine UI (ui.odin). Runs headless: the hero explores on its own, the frame
// is rendered with SDL's software renderer to a BMP, and the run checks its
// invariants (no one inside walls or stacked, fog consistent with sight).
// Potions (drink at low health) and a blade (+2 attack) lie in some rooms.
//   roguelike                        play in a window (arrows / numpad / hjklyubn move and attack, . wait,
//                                    q drink a potion, F5 / F9 save / load, Esc / pad Start pauses)
//   roguelike --seed N [--turns N]   headless autopilot; also checks a save taken at turn SAVE_AT loads into a
//                                    fresh game and replays to the same end (hash)
//   roguelike --seed N --shot out.bmp [--menu title|pause|settings|controls]
//                                    render the end of the run, offscreen
// Prints one ROGUELIKE summary line; exit code 1 if an invariant broke.
// Starter: tools/new-game.sh --kind roguelike.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

TITLE :: "Void Engine roguelike"

W, H :: 64, 40
CELL :: 10
PANEL :: 300
SIGHT :: 8

Kind :: enum { Hero, Rat, Goblin, Zombie }

Actor :: struct {
    id:        u32,
    kind:      Kind,
    pos:       [2]int,
    hp, max_hp, atk: int,
    alive:     bool,
    last_seen: [2]int, // monsters: where the hero was last seen
    hunting:   bool,
}

Game :: struct {
    d:       ve.Dungeon,
    nav:     ve.Nav_Grid,
    fog:     ve.Fog_Map,
    vis:     []bool, // the hero's FOV this turn
    actors:  [dynamic]Actor,
    sched:   ve.Turn_Scheduler,
    rng:     ve.Rng,
    log:     [dynamic]string,
    kills:   int,
    turns:   int,
    hero_turns: int,
    seed:    u64,
    items:   [dynamic]Item,
    potions: int,
    quaffs:  int,
    cleared: bool,
}

Item_Kind :: enum u8 { Potion, Blade }
Item :: struct { kind: Item_Kind, pos: [2]int, taken: bool }
ITEM_COLORS := [Item_Kind][3]u8{.Potion = {220, 60, 90}, .Blade = {120, 200, 240}}
POTION_HEAL :: 12

item_at :: proc(g: ^Game, p: [2]int) -> int {
    for it, i in g.items { if !it.taken && it.pos == p { return i } }
    return -1
}

// The hero steps on an item: pick it up.
pick_up :: proc(g: ^Game) {
    hero := &g.actors[0]
    i := item_at(g, hero.pos)
    if i < 0 { return }
    g.items[i].taken = true
    switch g.items[i].kind {
    case .Potion: g.potions += 1; say(g, "you pick up a potion")
    case .Blade: hero.atk += 2; say(g, "you take the blade (+2 attack)")
    }
}

quaff :: proc(g: ^Game) -> bool {
    if g.potions == 0 { return false }
    hero := &g.actors[0]
    g.potions -= 1
    g.quaffs += 1
    hero.hp = min(hero.hp + POTION_HEAL, hero.max_hp)
    say(g, fmt.tprintf("you drink a potion (%d hp)", hero.hp))
    return true
}

STATS := [Kind]struct { hp, atk, speed: int, name: string, color: [3]u8 }{
    .Hero   = {40, 4, 100, "you", {240, 230, 200}},
    .Rat    = {3, 1, 150, "rat", {170, 120, 70}},
    .Goblin = {7, 2, 100, "goblin", {90, 190, 70}},
    .Zombie = {12, 3, 60, "zombie", {160, 90, 190}},
}

say :: proc(g: ^Game, msg: string) {
    append(&g.log, strings.clone(msg))
}

actor_at :: proc(g: ^Game, p: [2]int) -> int {
    for a, i in g.actors { if a.alive && a.pos == p { return i } }
    return -1
}

chebyshev :: proc(a, b: [2]int) -> int { return max(abs(a.x - b.x), abs(a.y - b.y)) }

update_sight :: proc(g: ^Game) {
    hero := g.actors[0]
    ve.fog_begin(&g.fog)
    ve.fog_reveal(&g.fog, g.d.wall, hero.pos.x, hero.pos.y, SIGHT)
    ve.grid_fov_compute(g.d.wall, W, H, hero.pos.x, hero.pos.y, SIGHT, g.vis)
}

attack :: proc(g: ^Game, a, t: int) {
    att, tgt := &g.actors[a], &g.actors[t]
    tgt.hp -= att.atk
    if tgt.hp <= 0 {
        tgt.alive = false
        ve.turn_remove(&g.sched, tgt.id)
        if tgt.kind == .Hero { say(g, "you die") } else { g.kills += 1; say(g, fmt.tprintf("%s the %s", att.kind == .Hero ? "you kill" : fmt.tprintf("the %s kills", STATS[att.kind].name), STATS[tgt.kind].name)) }
    } else if att.kind == .Hero {
        say(g, fmt.tprintf("you hit the %s", STATS[tgt.kind].name))
    } else {
        say(g, fmt.tprintf("the %s hits you (%d hp)", STATS[att.kind].name, tgt.hp))
    }
}

// One step toward goal along an A* path; false if blocked or no path.
step_toward :: proc(g: ^Game, i: int, goal: [2]int) -> bool {
    a := &g.actors[i]
    path, ok := ve.nav_find_path(&g.nav, a.pos, goal, 4000, context.temp_allocator)
    if !ok || len(path) < 2 { return false }
    next := path[1]
    if actor_at(g, next) >= 0 { return false }
    a.pos = next
    return true
}

// The hero's own brain: fight what is adjacent, close in on what is seen,
// otherwise walk to the nearest unexplored floor (BFS over the real map).
hero_act :: proc(g: ^Game) -> bool {
    hero := &g.actors[0]
    best, best_d := -1, 999
    for a, i in g.actors {
        if i == 0 || !a.alive || !g.vis[a.pos.y * W + a.pos.x] { continue }
        if d := chebyshev(a.pos, hero.pos); d < best_d { best, best_d = i, d }
    }
    if hero.hp <= 16 && g.potions > 0 && best >= 0 && best_d <= 2 { return quaff(g) }
    if best >= 0 && best_d == 1 { attack(g, 0, best); return true }
    // an item in sight and nothing close: fetch it
    if best < 0 || best_d > 3 {
        near, near_d := -1, 999
        for it, i in g.items {
            if it.taken || !g.vis[it.pos.y * W + it.pos.x] { continue }
            if d := chebyshev(it.pos, hero.pos); d < near_d { near, near_d = i, d }
        }
        if near >= 0 && near_d <= 7 && step_toward(g, 0, g.items[near].pos) { pick_up(g); return true }
    }
    if best >= 0 && best_d <= 5 && step_toward(g, 0, g.actors[best].pos) { return true }
    // explore
    prev := make([]i32, W * H, context.temp_allocator)
    for &p in prev { p = -2 }
    queue := make([dynamic][2]int, context.temp_allocator)
    append(&queue, hero.pos)
    prev[hero.pos.y * W + hero.pos.x] = -1
    target := [2]int{-1, -1}
    for head := 0; head < len(queue); head += 1 {
        c := queue[head]
        if ve.fog_at(&g.fog, c.x, c.y) == .Unexplored { target = c; break }
        for o in ([8][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {1, -1}, {-1, 1}, {-1, -1}}) {
            q := c + o
            if ve.dungeon_is_wall(&g.d, q.x, q.y) || prev[q.y * W + q.x] != -2 || !step_ok(&g.nav, c, o) { continue }
            prev[q.y * W + q.x] = i32(c.y * W + c.x)
            append(&queue, q)
        }
    }
    if target.x < 0 { return false } // all explored
    // walk back to the first step
    cur := target
    for {
        p := prev[cur.y * W + cur.x]
        if p < 0 || int(p) == hero.pos.y * W + hero.pos.x { break }
        cur = {int(p) % W, int(p) / W}
    }
    if actor_at(g, cur) < 0 { hero.pos = cur; pick_up(g) }
    return true
}

// A player command in the window: move / attack in a direction, wait, drink.
Cmd :: struct { dir: [2]int, wait, quaff: bool }

hero_cmd :: proc(g: ^Game, c: Cmd) -> bool {
    hero := &g.actors[0]
    if c.quaff { return quaff(g) }
    if c.wait { return true }
    q := hero.pos + c.dir
    if t := actor_at(g, q); t > 0 { attack(g, 0, t); return true }
    if !step_ok(&g.nav, hero.pos, c.dir) { return false }
    hero.pos = q
    pick_up(g)
    return true
}

monster_act :: proc(g: ^Game, i: int) {
    m := &g.actors[i]
    hero := g.actors[0]
    // symmetric FOV: the monster sees the hero exactly when the hero sees it
    sees := hero.alive && g.vis[m.pos.y * W + m.pos.x] && chebyshev(m.pos, hero.pos) <= SIGHT
    if sees { m.last_seen = hero.pos; m.hunting = true }
    if sees && chebyshev(m.pos, hero.pos) == 1 { attack(g, i, 0); return }
    if m.hunting {
        if m.pos == m.last_seen || !step_toward(g, i, m.last_seen) { m.hunting = sees }
        return
    }
    // wander
    o := [2]int{ve.rng_range_i(&g.rng, -1, 1), ve.rng_range_i(&g.rng, -1, 1)}
    q := m.pos + o
    if o != {} && step_ok(&g.nav, m.pos, o) && actor_at(g, q) < 0 { m.pos = q }
}

spawn :: proc(g: ^Game, kind: Kind, pos: [2]int) {
    s := STATS[kind]
    id := u32(len(g.actors) + 1)
    append(&g.actors, Actor{id = id, kind = kind, pos = pos, hp = s.hp, max_hp = s.hp, atk = s.atk, alive = true})
    ve.turn_add(&g.sched, id, s.speed)
}

SW, SH :: W * CELL + PANEL, H * CELL

render :: proc(g: ^Game, path: string, shot_menu: int = -1) -> bool {
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    draw(g, ren, shot_menu)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer, shot_menu: int = -1) {
    SDL.SetRenderDrawColor(ren, 8, 8, 10, 255)
    SDL.RenderClear(ren)
    for y in 0 ..< H {
        for x in 0 ..< W {
            st := ve.fog_at(&g.fog, x, y)
            if st == .Unexplored { continue }
            wall := ve.dungeon_is_wall(&g.d, x, y)
            c: [3]u8 = wall ? {120, 108, 92} : {58, 54, 50}
            if st == .Explored { c = wall ? {48, 44, 42} : {24, 23, 24} }
            SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], 255)
            r := SDL.Rect{i32(x * CELL), i32(y * CELL), CELL - (wall ? 0 : 1), CELL - (wall ? 0 : 1)}
            SDL.RenderFillRect(ren, &r)
        }
    }
    for it in g.items {
        if it.taken || ve.fog_at(&g.fog, it.pos.x, it.pos.y) == .Unexplored { continue }
        c := ITEM_COLORS[it.kind]
        SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], 255)
        r := it.kind == .Potion ? SDL.Rect{i32(it.pos.x * CELL + 3), i32(it.pos.y * CELL + 2), CELL - 6, CELL - 4} : SDL.Rect{i32(it.pos.x * CELL + 4), i32(it.pos.y * CELL + 1), 2, CELL - 2}
        SDL.RenderFillRect(ren, &r)
    }
    for a in g.actors {
        if !a.alive || !g.vis[a.pos.y * W + a.pos.x] { continue }
        c := STATS[a.kind].color
        SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], 255)
        r := SDL.Rect{i32(a.pos.x * CELL + 1), i32(a.pos.y * CELL + 1), CELL - 2, CELL - 2}
        SDL.RenderFillRect(ren, &r)
    }
    // side panel through the engine UI
    ui: ve.Ui
    th := ve.UI_THEME_DEFAULT
    th.text_scale = 1.5
    ve.ui_init(&ui, th)
    defer ve.ui_destroy(&ui)
    hero := g.actors[0]
    explored := 0
    floor := 0
    for wv, i in g.d.wall { if !wv { floor += 1; if g.fog.state[i] != .Unexplored { explored += 1 } } }
    ve.ui_begin(&ui, {}, f32(W * CELL + 8), 8, PANEL - 16)
    ve.ui_label(&ui, "VoidEngine roguelike")
    ve.ui_label(&ui, fmt.tprintf("turn %d  kills %d", g.turns, g.kills))
    ve.ui_label(&ui, fmt.tprintf("hp %d / %d", max(hero.hp, 0), hero.max_hp))
    ve.ui_rect(&ui, {f32(W * CELL + 14), ui.cursor.y, f32(PANEL - 28) * f32(max(hero.hp, 0)) / f32(hero.max_hp), 8}, {200, 60, 50, 255})
    ui.cursor.y += 14
    ve.ui_label(&ui, fmt.tprintf("explored %d%%", explored * 100 / max(floor, 1)))
    ve.ui_label(&ui, fmt.tprintf("potions %d  attack %d", g.potions, hero.atk))
    ve.ui_label(&ui, "log:")
    for line in g.log[max(len(g.log) - 12, 0):] { ve.ui_label(&ui, line) }
    ve.ui_draw_sdl(ve.ui_end(&ui), ren)
    if shot_menu >= 0 { shot_menu_draw(ren, ve.Game_Menu_Page(shot_menu)) }
}

game_init :: proc(g: ^Game, seed: u64) {
    g.seed = seed
    g.d = ve.dungeon_generate(W, H, seed)
    g.nav = ve.nav_grid_make(W, H)
    for wv, i in g.d.wall { g.nav.cost[i] = wv ? ve.NAV_BLOCKED : 1 }
    ve.fog_init(&g.fog, W, H)
    g.vis = make([]bool, W * H)
    g.rng = ve.rng_make(seed ~ 0x5eed)
    spawn(g, .Hero, ve.dungeon_room_center(g.d.rooms[0]))
    for r, ri in g.d.rooms[1:] {
        n := 1 + ve.rng_range_i(&g.rng, 0, 1)
        for k in 0 ..< n {
            p := [2]int{r.x + ve.rng_range_i(&g.rng, 0, r.w - 1), r.y + ve.rng_range_i(&g.rng, 0, r.h - 1)}
            if actor_at(g, p) >= 0 { continue }
            kinds := [3]Kind{.Rat, .Goblin, .Zombie}
            spawn(g, kinds[(ri + k) % 3], p)
        }
    }
    // items: a potion in about every other room, one blade in a far room
    for r, ri in g.d.rooms[1:] {
        p := [2]int{r.x + ve.rng_range_i(&g.rng, 0, r.w - 1), r.y + ve.rng_range_i(&g.rng, 0, r.h - 1)}
        if actor_at(g, p) >= 0 || item_at(g, p) >= 0 { continue }
        if ri == len(g.d.rooms) / 2 { append(&g.items, Item{kind = .Blade, pos = p}) } else if ve.rng_chance(&g.rng, 0.5) { append(&g.items, Item{kind = .Potion, pos = p}) }
    }
    update_sight(g)
    say(g, fmt.tprintf("seed %d: %d rooms, %d monsters, %d items", seed, len(g.d.rooms), len(g.actors) - 1, len(g.items)))
}

game_destroy :: proc(g: ^Game) {
    ve.dungeon_destroy(&g.d)
    ve.nav_grid_destroy(&g.nav)
    ve.fog_destroy(&g.fog)
    delete(g.vis)
    ve.turn_destroy(&g.sched)
    delete(g.actors)
    delete(g.items)
    for l in g.log { delete(l) }
    delete(g.log)
}

// Run the scheduler: monsters act until it is the hero's turn; then the hero
// acts (the autopilot when cmd is nil, else the player's command). Returns
// false when the hero waits for input (cmd rejected) or the run is over.
advance :: proc(g: ^Game, cmd: ^Cmd) -> bool {
    for g.actors[0].alive {
        id, ok := ve.turn_next(&g.sched)
        if !ok { return false }
        i := int(id) - 1
        if i == 0 {
            acted := cmd != nil ? hero_cmd(g, cmd^) : hero_act(g)
            if !acted { if cmd == nil { g.cleared = true }; return false }
            g.hero_turns += 1
            if g.hero_turns % 12 == 0 { g.actors[0].hp = min(g.actors[0].hp + 1, g.actors[0].max_hp) }
            update_sight(g)
            g.turns += 1
            ve.turn_spend(&g.sched, id)
            return true
        }
        if g.actors[i].alive { monster_act(g, i) }
        ve.turn_spend(&g.sched, id)
    }
    return false
}

invariants :: proc(g: ^Game) -> int {
    bad := 0
    for a, i in g.actors {
        if !a.alive { continue }
        if ve.dungeon_is_wall(&g.d, a.pos.x, a.pos.y) { bad += 1; fmt.eprintfln("actor %d inside a wall at %v", i, a.pos) }
        for b, j in g.actors { if j > i && b.alive && b.pos == a.pos { bad += 1; fmt.eprintfln("actors %d and %d stacked", i, j) } }
        if a.hp > a.max_hp { bad += 1 }
    }
    for v, k in g.vis { if v && g.fog.state[k] != .Visible { bad += 1 } }
    for it in g.items { if ve.dungeon_is_wall(&g.d, it.pos.x, it.pos.y) { bad += 1 } }
    if g.potions < 0 { bad += 1 }
    return bad
}

// Everything that changes after game_init (the dungeon comes back from the seed).
game_save :: proc(g: ^Game, w: ^ve.Ser_Writer) {
    ve.ser_write_u64(w, g.seed)
    for v in ([?]int{g.turns, g.hero_turns, g.kills, g.potions, g.quaffs, len(g.actors), len(g.items), len(g.sched.actors)}) { ve.ser_write_i32(w, i32(v)) }
    for a in g.actors {
        ve.ser_write_u32(w, a.id); ve.ser_write_u8(w, u8(a.kind))
        for v in ([?]int{a.pos.x, a.pos.y, a.hp, a.max_hp, a.atk, a.last_seen.x, a.last_seen.y}) { ve.ser_write_i32(w, i32(v)) }
        ve.ser_write_bool(w, a.alive); ve.ser_write_bool(w, a.hunting)
    }
    for it in g.items { ve.ser_write_bool(w, it.taken) }
    for t in g.sched.actors { ve.ser_write_u32(w, t.id); ve.ser_write_i32(w, i32(t.speed)); ve.ser_write_i32(w, i32(t.energy)) }
    ve.ser_write_u64(w, g.sched.ticks)
    for v in g.rng.s { ve.ser_write_u64(w, v) }
    for f in g.fog.state { ve.ser_write_u8(w, u8(f)) }
}

// Load into a game made by game_init with the same seed.
game_load :: proc(g: ^Game, data: []u8) -> bool {
    r := ve.ser_reader(data)
    if ve.ser_read_u64(&r) != g.seed { return false }
    n: [8]int
    for &v in n { v = int(ve.ser_read_i32(&r)) }
    if n[5] != len(g.actors) || n[6] != len(g.items) || n[7] > len(g.actors) { return false }
    g.turns, g.hero_turns, g.kills, g.potions, g.quaffs = n[0], n[1], n[2], n[3], n[4]
    for &a in g.actors {
        a.id = ve.ser_read_u32(&r); a.kind = Kind(ve.ser_read_u8(&r))
        v: [7]int
        for &x in v { x = int(ve.ser_read_i32(&r)) }
        a.pos, a.hp, a.max_hp, a.atk, a.last_seen = {v[0], v[1]}, v[2], v[3], v[4], {v[5], v[6]}
        a.alive = ve.ser_read_bool(&r); a.hunting = ve.ser_read_bool(&r)
    }
    for &it in g.items { it.taken = ve.ser_read_bool(&r) }
    clear(&g.sched.actors)
    for _ in 0 ..< n[7] {
        id := ve.ser_read_u32(&r)
        sp := int(ve.ser_read_i32(&r))
        en := int(ve.ser_read_i32(&r))
        ve.turn_add(&g.sched, id, sp, en)
    }
    g.sched.ticks = ve.ser_read_u64(&r)
    for &v in g.rng.s { v = ve.ser_read_u64(&r) }
    for &f in g.fog.state { f = ve.Fog_State(ve.ser_read_u8(&r)) }
    if r.err || r.pos != len(r.data) { return false }
    ve.grid_fov_compute(g.d.wall, W, H, g.actors[0].pos.x, g.actors[0].pos.y, SIGHT, g.vis)
    say(g, "loaded")
    return true
}

game_hash :: proc(g: ^Game) -> u64 {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    game_save(g, &w)
    return ve.ser_hash(w.buf[:])
}

SAVE_AT :: 150

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed: u64 = 7
    max_turns := 600
    shot := ""
    shot_menu := -1
    headless := false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--turns" && i + 1 < len(args): i += 1; v, _ := strconv.parse_int(args[i]); max_turns = v; headless = true
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]; headless = true
        case args[i] == "--menu" && i + 1 < len(args):
            i += 1
            page, parsed := ve.game_menu_page_from_string(args[i])
            if !parsed { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case:
            fmt.eprintln("usage: roguelike [--seed N] [--turns N] [--shot FILE.bmp [--menu title|pause|settings|controls]]")
            os.exit(2)
        }
    }
    if !headless { run_window(seed); return }
    run :: proc(seed: u64, max_turns: int, save: ^[dynamic]u8) -> (g: ^Game) {
        g = new(Game)
        game_init(g, seed)
        for g.turns < max_turns && g.actors[0].alive && !g.cleared {
            if save != nil && len(save) == 0 && g.turns == SAVE_AT {
                w: ve.Ser_Writer
                game_save(g, &w)
                append(save, ..w.buf[:])
                ve.ser_writer_destroy(&w)
            }
            if !advance(g, nil) { break }
            free_all(context.temp_allocator)
        }
        return
    }
    saved: [dynamic]u8
    defer delete(saved)
    g := run(seed, max_turns, &saved)
    defer { game_destroy(g); free(g) }
    bad := invariants(g)
    h := game_hash(g)
    why := ""
    if len(saved) > 0 {
        c := new(Game)
        defer { game_destroy(c); free(c) }
        game_init(c, seed)
        if !game_load(c, saved[:]) { bad += 1; why = " save did not load" } else {
            for c.turns < max_turns && c.actors[0].alive && !c.cleared { if !advance(c, nil) { break }; free_all(context.temp_allocator) }
            if game_hash(c) != h { bad += 1; why = " save/load replay differs" }
        }
    }
    explored, floor := 0, 0
    for wv, k in g.d.wall { if !wv { floor += 1; if g.fog.state[k] != .Unexplored { explored += 1 } } }
    saved_shot := len(shot) == 0 || render(g, shot, shot_menu)
    taken := 0
    for it in g.items { if it.taken { taken += 1 } }
    fmt.printfln("ROGUELIKE seed=%d turns=%d hero_hp=%d kills=%d/%d items=%d/%d potions_drunk=%d explored=%d%% cleared=%v save=%s invariants_broken=%d shot=%s%s%s",
        seed, g.turns, max(g.actors[0].hp, 0), g.kills, len(g.actors) - 1, taken, len(g.items), g.quaffs, explored * 100 / max(floor, 1), g.cleared,
        len(saved) > 0 ? "replayed" : "none", bad, shot, saved_shot ? "" : " (not saved)", why)
    if bad > 0 { os.exit(1) }
}

// Same rule as the A* in pathfind.odin: no squeezing diagonally past corners.
step_ok :: proc(g: ^ve.Nav_Grid, c, d: [2]int) -> bool {
    if ve.nav_cost(g, c + d) == ve.NAV_BLOCKED { return false }
    if d.x != 0 && d.y != 0 && (ve.nav_cost(g, {c.x + d.x, c.y}) == ve.NAV_BLOCKED || ve.nav_cost(g, {c.x, c.y + d.y}) == ve.NAV_BLOCKED) { return false }
    return true
}
