package futsal

// The sample's top-down picture of a match (--map FILE.bmp): software
// renderer on an SDL surface, no window.

import "core:fmt"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

render_map :: proc(m: ^Match, rerun_ok: bool, path: string) -> bool {
    S :: f32(20)
    SW, SH :: i32((L + 4) * S), i32((Wd + 4) * S) + 60
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    defer ve.ui_draw_sdl_release()
    px :: proc(x, z: f32) -> [2]i32 { return {i32((x + 2) * S), i32((z + 2) * S) + 60} }
    SDL.SetRenderDrawColor(ren, 28, 30, 36, 255)
    SDL.RenderClear(ren)
    a, b := px(0, 0), px(L, Wd)
    pitch := SDL.Rect{a.x, a.y, b.x - a.x, b.y - a.y}
    SDL.SetRenderDrawColor(ren, 60, 110, 170, 255)
    SDL.RenderFillRect(ren, &pitch)
    SDL.SetRenderDrawColor(ren, 230, 230, 235, 255)
    SDL.RenderDrawRect(ren, &pitch)
    c0, c1 := px(L / 2, 0), px(L / 2, Wd)
    SDL.RenderDrawLine(ren, c0.x, c0.y, c1.x, c1.y)
    for side in 0 ..< 2 {
        x0 := side == 0 ? -GOAL_D : L
        g0 := px(x0, Wd / 2 - GOAL_W / 2)
        g1 := px(x0 + GOAL_D, Wd / 2 + GOAL_W / 2)
        r := SDL.Rect{g0.x, g0.y, g1.x - g0.x, g1.y - g0.y}
        SDL.RenderDrawRect(ren, &r)
    }
    colors := [2][3]u8{{235, 80, 60}, {250, 220, 70}}
    for &p in m.players {
        q := m.crowd.agents[p.agent].pos
        s := px(q.x, q.y)
        c := colors[p.team]
        if p.keeper { c = c / 2 + 60 }
        SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], 255)
        r := SDL.Rect{s.x - 7, s.y - 7, 14, 14}
        SDL.RenderFillRect(ren, &r)
    }
    bp := m.bodies.bodies[m.ball].pos
    bs := px(bp.x, bp.z)
    SDL.SetRenderDrawColor(ren, 255, 255, 255, 255)
    br := SDL.Rect{bs.x - 4, bs.y - 4 - i32(bp.y * 6), 8, 8}
    SDL.RenderFillRect(ren, &br)
    ui: ve.Ui
    th := ve.UI_THEME_DEFAULT
    th.text_scale = 1.5
    ve.ui_init(&ui, th)
    defer ve.ui_destroy(&ui)
    ve.ui_begin(&ui, {}, 10, 6, f32(SW - 20))
    tot := max(m.poss[0] + m.poss[1], 1e-3)
    ve.ui_label(&ui, fmt.tprintf("RED %d - %d GOLD    %02d:%02d    possession %d%% / %d%%    shots %d / %d    passes %d / %d    rerun identical: %v",
        m.score[0], m.score[1], int(m.t) / 60, int(m.t) % 60, int(100 * m.poss[0] / tot), int(100 * m.poss[1] / tot), m.shots[0], m.shots[1], m.passes[0], m.passes[1], rerun_ok))
    ve.ui_draw_sdl(ve.ui_end(&ui), ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
