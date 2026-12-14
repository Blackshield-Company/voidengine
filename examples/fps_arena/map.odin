package fps_arena

// --map FILE.bmp: the arena from above (software renderer, no window): cover,
// sight cones, tracers and the scoreboard. A debugging view of the AI.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

MAP_COLORS := [FIGHTERS][3]u8{{240, 80, 70}, {80, 150, 250}, {250, 210, 70}, {110, 220, 110}}

render_map :: proc(a: ^Arena, rerun_ok: bool, path: string) -> bool {
    C :: 14
    PANEL :: 300
    SW, SH :: SIZE * C + PANEL, SIZE * C
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    defer ve.ui_draw_sdl_release()
    SDL.SetRenderDrawColor(ren, 52, 54, 58, 255)
    SDL.RenderClear(ren)
    px :: proc(p: [3]f32) -> [2]i32 { return {i32(p.x * C), i32(p.z * C)} }
    border := SDL.Rect{0, 0, SIZE * C, SIZE * C}
    SDL.SetRenderDrawColor(ren, 150, 140, 125, 255)
    SDL.RenderDrawRect(ren, &border)
    for b in a.boxes[5:] { // cover only (0 = floor, 1-4 = outer walls)
        c: u8 = b.hi.y > 2 ? 150 : 115
        SDL.SetRenderDrawColor(ren, c, c - 10, c - 25, 255)
        lo, hi := px(b.lo), px(b.hi)
        r := SDL.Rect{lo.x, lo.y, max(hi.x - lo.x, 1), max(hi.y - lo.y, 1)}
        SDL.RenderFillRect(ren, &r)
    }
    for tr in a.tracers {
        p, q := px(tr.a), px(tr.b)
        SDL.SetRenderDrawColor(ren, 255, tr.hit ? 90 : 240, 90, 255)
        SDL.RenderDrawLine(ren, p.x, p.y, q.x, q.y)
    }
    for &b, i in a.bots {
        if b.dead_s > 0 { continue }
        c := MAP_COLORS[i]
        p := px(b.k.pos)
        SDL.SetRenderDrawColor(ren, c[0] / 2, c[1] / 2, c[2] / 2, 255)
        for s in ([2]f32{-1, 1}) {
            e := px(b.k.pos + fwd_of(b.yaw + s * math.to_radians(f32(50))) * 6)
            SDL.RenderDrawLine(ren, p.x, p.y, e.x, e.y)
        }
        SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], 255)
        r := SDL.Rect{p.x - 6, p.y - 6, 12, 12}
        SDL.RenderFillRect(ren, &r)
        f := px(b.k.pos + fwd_of(b.yaw) * 1.2)
        SDL.RenderDrawLine(ren, p.x, p.y, f.x, f.y)
    }
    ui: ve.Ui
    th := ve.UI_THEME_DEFAULT
    th.text_scale = 1.5
    ve.ui_init(&ui, th)
    defer ve.ui_destroy(&ui)
    ve.ui_begin(&ui, {}, f32(SIZE * C + 8), 8, PANEL - 16)
    ve.ui_label(&ui, "Arena (free for all)")
    ve.ui_label(&ui, fmt.tprintf("time %.0f s", a.t))
    ve.ui_label(&ui, "who  frags deaths acc state")
    for &b, i in a.bots {
        ve.ui_rect(&ui, {f32(SIZE * C + 14), ui.cursor.y + 3, 10, 10}, {MAP_COLORS[i][0], MAP_COLORS[i][1], MAP_COLORS[i][2], 255})
        ui.cursor.x += 18
        acc := b.shots > 0 ? 100 * b.hits / b.shots : 0
        ve.ui_label(&ui, fmt.tprintf("%-5s %3d  %3d  %2d%%  %s", a.human ? NAMES[i] : AI_NAMES[i], b.frags, b.deaths, acc, b.dead_s > 0 ? "dead" : b.state))
        ui.cursor.x -= 18
    }
    ve.ui_label(&ui, fmt.tprintf("shots stopped by cover %d", a.wall_blocked))
    ve.ui_label(&ui, fmt.tprintf("rerun identical: %v", rerun_ok))
    ve.ui_draw_sdl(ve.ui_end(&ui), ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
