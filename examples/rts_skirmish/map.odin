package rts_skirmish

// The AI-vs-AI end as a top-down map from team 0's view (fog applied), on
// the software renderer: no window, no GPU (--map FILE.bmp).

import "core:fmt"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

render_map :: proc(w: ^World, hash_ok: bool, path: string) -> bool {
    C :: 12
    PANEL :: 260
    SW, SH :: W * C + PANEL, H * C
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    SDL.SetRenderDrawColor(ren, 6, 6, 8, 255)
    SDL.RenderClear(ren)
    fog := &w.teams[0].fog
    for y in 0 ..< H {
        for x in 0 ..< W {
            st := ve.fog_at(fog, x, y)
            if st == .Unexplored { continue }
            col: [3]u8 = {64, 92, 48}
            if w.opaque[y * W + x] { col = {110, 104, 96} } else if w.nav.cost[y * W + x] == ve.NAV_BLOCKED { col = {40, 70, 130} }
            if st == .Explored { col = col / 2 }
            SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], 255)
            r := SDL.Rect{i32(x * C), i32(y * C), C, C}
            SDL.RenderFillRect(ren, &r)
        }
    }
    team_col := [2][3]u8{{90, 160, 255}, {255, 100, 70}}
    for t, ti in w.teams {
        if ti == 1 && ve.fog_at(fog, t.base.x, t.base.y) == .Unexplored { continue }
        c := team_col[ti] / 2
        SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], 255)
        r := SDL.Rect{i32((t.base.x - 1) * C), i32((t.base.y - 1) * C), 3 * C, 3 * C}
        SDL.RenderFillRect(ren, &r)
    }
    for u, i in w.units {
        p := w.crowd.agents[i].pos
        if u.team == 1 && !team_sees(w, 0, p) { continue }
        c := team_col[u.team]
        SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], 255)
        s := i32(u.kind == .Archer ? 6 : 8)
        r := SDL.Rect{i32(p.x * C) - s / 2, i32(p.y * C) - s / 2, s, s}
        SDL.RenderFillRect(ren, &r)
    }
    ui: ve.Ui
    th := ve.UI_THEME_DEFAULT
    th.text_scale = 1.5
    ve.ui_init(&ui, th)
    defer ve.ui_destroy(&ui)
    ve.ui_begin(&ui, {}, f32(W * C + 8), 8, PANEL - 16)
    ve.ui_label(&ui, TITLE)
    ve.ui_label(&ui, fmt.tprintf("time %d s", int(w.t)))
    names := [2]string{"blue (you)", "red"}
    for t, ti in w.teams {
        n := 0
        for u in w.units { if int(u.team) == ti { n += 1 } }
        ve.ui_label(&ui, names[ti])
        ve.ui_label(&ui, fmt.tprintf("  base %d  units %d", max(t.base_hp, 0), n))
        ve.ui_label(&ui, fmt.tprintf("  kills %d  order %v", t.kills, t.order))
    }
    ve.ui_label(&ui, w.winner < 0 ? "no winner yet" : fmt.tprintf("winner: %s", names[w.winner]))
    ve.ui_label(&ui, fmt.tprintf("rerun identical: %v", hash_ok))
    ve.ui_draw_sdl(ve.ui_end(&ui), ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
