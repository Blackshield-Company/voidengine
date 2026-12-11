package roguelike

// Roguelike genre sample (GENRES.md G8): a seeded dungeon (grid_dungeon),
// symmetric shadowcasting FOV and fog of war (grid_fov), an energy turn
// scheduler with fast rats, goblins and slow zombies (grid_fov turn_*),
// monsters that chase what they see with A* (pathfind) and remember the last
// known position, melee combat, and a side panel + message log drawn with the
// engine UI (ui.odin). Runs headless: the hero explores on its own, the frame
// is rendered with SDL's software renderer to a BMP, and the run checks its
// invariants (no one inside walls or stacked, fog consistent with sight).
//   roguelike [--seed N] [--turns N] [--shot out.bmp]
// Prints one ROGUELIKE summary line; exit code 1 if an invariant broke.
// Keyboard play in a window is a later step (the systems are all here).

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import SDL "vendor:sdl2"
import ve "../../src/core"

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
    if best >= 0 && best_d == 1 { attack(g, 0, best); return true }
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
    if actor_at(g, cur) < 0 { hero.pos = cur }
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

render :: proc(g: ^Game, path: string) -> bool {
    SW, SH :: W * CELL + PANEL, H * CELL
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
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
    ve.ui_label(&ui, "log:")
    for line in g.log[max(len(g.log) - 12, 0):] { ve.ui_label(&ui, line) }
    ve.ui_draw_sdl(ve.ui_end(&ui), ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

main :: proc() {
    seed: u64 = 7
    max_turns := 600
    shot := "roguelike.bmp"
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v
        case args[i] == "--turns" && i + 1 < len(args): i += 1; v, _ := strconv.parse_int(args[i]); max_turns = v
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        }
    }
    g: Game
    g.d = ve.dungeon_generate(W, H, seed)
    defer ve.dungeon_destroy(&g.d)
    g.nav = ve.nav_grid_make(W, H)
    defer ve.nav_grid_destroy(&g.nav)
    for wv, i in g.d.wall { g.nav.cost[i] = wv ? ve.NAV_BLOCKED : 1 }
    ve.fog_init(&g.fog, W, H)
    defer ve.fog_destroy(&g.fog)
    g.vis = make([]bool, W * H)
    defer delete(g.vis)
    g.rng = ve.rng_make(seed ~ 0x5eed)
    defer ve.turn_destroy(&g.sched)
    defer delete(g.actors)
    defer { for l in g.log { delete(l) }; delete(g.log) }

    spawn(&g, .Hero, ve.dungeon_room_center(g.d.rooms[0]))
    for r, ri in g.d.rooms[1:] {
        n := 1 + ve.rng_range_i(&g.rng, 0, 1)
        for k in 0 ..< n {
            p := [2]int{r.x + ve.rng_range_i(&g.rng, 0, r.w - 1), r.y + ve.rng_range_i(&g.rng, 0, r.h - 1)}
            if actor_at(&g, p) >= 0 { continue }
            kinds := [3]Kind{.Rat, .Goblin, .Zombie}
            spawn(&g, kinds[(ri + k) % 3], p)
        }
    }
    update_sight(&g)
    say(&g, fmt.tprintf("seed %d: %d rooms, %d monsters", seed, len(g.d.rooms), len(g.actors) - 1))
    cleared := false
    for g.turns < max_turns && g.actors[0].alive {
        id, ok := ve.turn_next(&g.sched)
        if !ok { break }
        i := int(id) - 1
        if i == 0 {
            if !hero_act(&g) { cleared = true; break }
            g.hero_turns += 1
            if g.hero_turns % 5 == 0 { g.actors[0].hp = min(g.actors[0].hp + 1, g.actors[0].max_hp) }
            update_sight(&g)
            g.turns += 1
        } else if g.actors[i].alive {
            monster_act(&g, i)
        }
        ve.turn_spend(&g.sched, id)
        free_all(context.temp_allocator)
    }
    // invariants
    bad := 0
    for a, i in g.actors {
        if !a.alive { continue }
        if ve.dungeon_is_wall(&g.d, a.pos.x, a.pos.y) { bad += 1; fmt.eprintfln("actor %d inside a wall at %v", i, a.pos) }
        for b, j in g.actors { if j > i && b.alive && b.pos == a.pos { bad += 1; fmt.eprintfln("actors %d and %d stacked", i, j) } }
        if a.hp > a.max_hp { bad += 1 }
    }
    for v, k in g.vis { if v && g.fog.state[k] != .Visible { bad += 1 } }
    explored, floor := 0, 0
    for wv, k in g.d.wall { if !wv { floor += 1; if g.fog.state[k] != .Unexplored { explored += 1 } } }
    saved := render(&g, shot)
    fmt.printfln("ROGUELIKE seed=%d turns=%d hero_hp=%d kills=%d/%d explored=%d%% cleared=%v invariants_broken=%d shot=%s%s",
        seed, g.turns, max(g.actors[0].hp, 0), g.kills, len(g.actors) - 1, explored * 100 / max(floor, 1), cleared, bad, shot, saved ? "" : " (not saved)")
    if bad > 0 { os.exit(1) }
}

// Same rule as the A* in pathfind.odin: no squeezing diagonally past corners.
step_ok :: proc(g: ^ve.Nav_Grid, c, d: [2]int) -> bool {
    if ve.nav_cost(g, c + d) == ve.NAV_BLOCKED { return false }
    if d.x != 0 && d.y != 0 && (ve.nav_cost(g, {c.x + d.x, c.y}) == ve.NAV_BLOCKED || ve.nav_cost(g, {c.x, c.y + d.y}) == ve.NAV_BLOCKED) { return false }
    return true
}
