package __NAME__

// The pictures: sprites as pixel rows with a palette and tiles as a few
// rectangles, so the game ships with no image files. Change a letter in a row
// to change a pixel, or load your own images instead (engine docs/TUTORIAL.md).
// Nothing here changes the simulation.

import "core:math"
import SDL "vendor:sdl2"
import ve "voidengine:core"

PALETTE := [?]ve.Pixel_Color{
    {'h', {122, 66, 48, 255}}, {'s', {244, 196, 152, 255}}, {'e', {40, 28, 44, 255}},   // hair, skin, eye
    {'r', {232, 78, 66, 255}}, {'t', {62, 150, 190, 255}}, {'u', {44, 112, 156, 255}},  // scarf, coat, its shade
    {'p', {58, 56, 92, 255}}, {'o', {150, 92, 56, 255}},                                // trousers, boots
    {'g', {255, 206, 72, 255}}, {'w', {255, 244, 190, 255}}, {'d', {206, 136, 36, 255}}, // coin: gold, shine, edge
}

// The hero facing right: one upper body, and legs for each frame of the walk.
HERO_W, HERO_TOP_H, HERO_LEGS_H :: 12, 12, 4
HERO_TOP := [HERO_TOP_H]string{
    "...hhhhhh...",
    "..hhhhhhhh..",
    "..hhhhhssh..",
    "..hhsssesh..",
    "..hhsssess..",
    "...hssssss..",
    "....ssss....",
    "rrrrrrrrr...",
    "rr.tttttt...",
    "...tutttts..",
    "..suutttts..",
    "...uuuuuu...",
}
Hero_Frame :: enum { Stand, Step_A, Pass, Step_B, Jump }
HERO_LEGS := [Hero_Frame][HERO_LEGS_H]string{
    .Stand  = {"...pppppp...", "...pp..pp...", "...pp..pp...", "...ooo.ooo.."},
    .Step_A = {"...pppppp...", "..ppp..ppp..", ".opp....pp..", ".oo.....ooo."},
    .Pass   = {"...pppppp...", "....pppp....", "...oopp.....", "....ooo....."},
    .Step_B = {"...pppppp...", "...ppppp....", "..oo..pp....", "......ooo..."},
    .Jump   = {"..ppppppp...", ".ppp...pppo.", ".oo.....ooo.", "............"},
}
WALK := [?]Hero_Frame{.Step_A, .Pass, .Step_B, .Pass}

// A coin turning: full face, half turned, edge on.
COIN := [3][8]string{
    {"..gggg..", ".gwwggd.", "gwwggggd", "gwgggggd", "gwgggggd", "ggggggdd", ".ggggdd.", "..dddd.."},
    {"...gg...", "..gwgd..", "..gwgd..", "..gwgd..", "..gwgd..", "..gggd..", "..gggd..", "...dd..."},
    {"...gd...", "...gd...", "...gd...", "...gd...", "...gd...", "...gd...", "...gd...", "...gd..."},
}
COIN_TURN := [?]int{0, 0, 1, 2, 1}

Art :: struct {
    ready: bool,
    hero:  [Hero_Frame]^SDL.Texture,
    coin:  [len(COIN)]^SDL.Texture,
}

// Textures belong to the renderer, which frees them with itself.
art_load :: proc(a: ^Art, ren: ^SDL.Renderer) {
    if a.ready { return }
    a.ready = true
    for &legs, frame in HERO_LEGS {
        rows: [HERO_TOP_H + HERO_LEGS_H]string
        copy(rows[:], HERO_TOP[:])
        copy(rows[HERO_TOP_H:], legs[:])
        a.hero[frame] = ve.pixel_sprite_texture(ren, rows[:], PALETTE[:])
    }
    for &rows, i in COIN { a.coin[i] = ve.pixel_sprite_texture(ren, rows[:], PALETTE[:]) }
}

// A rectangle in world pixels, seen from the camera origin `o`.
world_rect :: proc(ren: ^SDL.Renderer, o: [2]f32, x, y, w, h: f32, col: SDL.Color) {
    ve.draw_rect(ren, i32((x - o.x) * ZOOM), i32((y - o.y) * ZOOM), i32(w * ZOOM), i32(h * ZOOM), col)
}

world_sprite :: proc(ren: ^SDL.Renderer, o: [2]f32, tex: ^SDL.Texture, x, y: f32, flip := false) {
    ve.pixel_sprite_draw(ren, tex, i32(math.floor((x - o.x) * ZOOM)), i32(math.floor((y - o.y) * ZOOM)), ZOOM, flip)
}

WALL, WALL_JOINT   :: SDL.Color{44, 40, 66, 255}, SDL.Color{37, 33, 56, 255}
STONE, STONE_JOINT :: SDL.Color{104, 96, 132, 255}, SDL.Color{74, 66, 100, 255}
STONE_LIGHT        :: SDL.Color{126, 118, 154, 255}
MOSS, MOSS_LIGHT   :: SDL.Color{84, 160, 92, 255}, SDL.Color{138, 206, 112, 255}
WOOD, WOOD_LIGHT, WOOD_DARK :: SDL.Color{164, 110, 66, 255}, SDL.Color{208, 152, 94, 255}, SDL.Color{102, 64, 44, 255}

draw_room :: proc(ren: ^SDL.Renderer, o: [2]f32) {
    for row, ty in LEVEL {
        for c, tx in row {
            x, y := f32(tx) * TILE, f32(ty) * TILE
            if x + TILE < o.x || y + TILE < o.y || x > o.x + VIEW_W / ZOOM || y > o.y + VIEW_H / ZOOM { continue } // off screen
            if c != '#' { draw_bricks(ren, o, x, y, WALL, WALL_JOINT, WALL) }
            switch c {
            case '#':
                draw_bricks(ren, o, x, y, STONE, STONE_JOINT, STONE_LIGHT)
                above := ty > 0 ? LEVEL[ty - 1][tx] : '#'
                if above != '#' && above != '/' && above != '\\' { // moss where the hero can stand
                    world_rect(ren, o, x, y, TILE, 3, MOSS)
                    world_rect(ren, o, x, y, TILE, 1, MOSS_LIGHT)
                    world_rect(ren, o, x + f32(tx * 5 % 11), y + 3, 3, 2, MOSS)
                }
            case '/', '\\':
                for i in 0 ..< int(TILE) {
                    h := c == '/' ? f32(i + 1) : TILE - f32(i)
                    world_rect(ren, o, x + f32(i), y + TILE - h, 1, h, STONE)
                    world_rect(ren, o, x + f32(i), y + TILE - h, 1, min(h, 3), MOSS)
                    world_rect(ren, o, x + f32(i), y + TILE - h, 1, 1, MOSS_LIGHT)
                }
            case '=':
                world_rect(ren, o, x, y, TILE, 5, WOOD)
                world_rect(ren, o, x, y, TILE, 1, WOOD_LIGHT)
                world_rect(ren, o, x, y + 4, TILE, 1, WOOD_DARK)
                world_rect(ren, o, x + TILE - 1, y, 1, 5, WOOD_DARK)
            case 'W': // a window onto the night
                world_rect(ren, o, x, y - 2, 16, 24, STONE_JOINT)
                world_rect(ren, o, x + 2, y, 12, 20, {72, 92, 160, 255})
                world_rect(ren, o, x + 2, y + 12, 12, 8, {104, 128, 190, 255})
                world_rect(ren, o, x + 9, y + 3, 3, 3, {250, 244, 214, 255})
                world_rect(ren, o, x + 7, y, 1, 20, STONE_JOINT)
                world_rect(ren, o, x, y + 22, 16, 2, STONE)
            }
        }
    }
}

// Two courses of bricks in one tile, joints staggered, a lit edge on top.
draw_bricks :: proc(ren: ^SDL.Renderer, o: [2]f32, x, y: f32, col, joint, light: SDL.Color) {
    world_rect(ren, o, x, y, TILE, TILE, col)
    for course in 0 ..< 2 {
        cy := y + f32(course) * 8
        world_rect(ren, o, x, cy, TILE, 1, light)
        world_rect(ren, o, x, cy + 7, TILE, 1, joint)
        world_rect(ren, o, x + (course == 0 ? 15 : 7), cy, 1, 8, joint)
    }
}

// Barred until every coin is taken, then open and lit from outside.
draw_door :: proc(ren: ^SDL.Renderer, o: [2]f32, d: ve.AABB, open: bool, time: f32) {
    world_rect(ren, o, d.x - 2, d.y - 2, d.w + 4, d.h + 2, STONE_LIGHT)
    if open {
        glow := u8(20 * math.sin(time * 5))
        world_rect(ren, o, d.x, d.y, d.w, d.h, {235, 200, 110 + glow, 255})
        world_rect(ren, o, d.x + 3, d.y + 4, d.w - 6, d.h - 4, {255, 238, 180, 255})
        return
    }
    world_rect(ren, o, d.x, d.y, d.w, d.h, WOOD)
    for i in 1 ..< 4 { world_rect(ren, o, d.x + f32(i) * 4, d.y, 1, d.h, WOOD_DARK) }
    for y in ([2]f32{5, 23}) { world_rect(ren, o, d.x, d.y + y, d.w, 3, {92, 88, 112, 255}) }
    world_rect(ren, o, d.x + 5, d.y + 12, 6, 6, {255, 206, 72, 255}) // the lock
    world_rect(ren, o, d.x + 7, d.y + 14, 2, 3, {60, 40, 30, 255})
}
