package ui_demo

// Renders a settings panel built with src/core/ui.odin through SDL's software
// renderer into a BMP (no window, no GPU): `ui_demo out.bmp`. It drives a few
// frames of scripted input (keyboard focus to the slider, nudge it, toggle the
// checkbox) so the shot shows focus, hover and filled states.

import "core:fmt"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import ve "../../src/core"

main :: proc() {
    out := len(os.args) > 1 ? os.args[1] : "ui_demo.bmp"
    W, H :: 480, 520
    surf := SDL.CreateRGBSurfaceWithFormat(0, W, H, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { fmt.eprintln("ui_demo: no surface:", SDL.GetError()); os.exit(1) }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { fmt.eprintln("ui_demo: no renderer:", SDL.GetError()); os.exit(1) }
    defer SDL.DestroyRenderer(ren)

    ui: ve.Ui
    ve.ui_init(&ui)
    defer ve.ui_destroy(&ui)
    fog, shadows := false, true
    volume: f32 = 0.4
    clicks := 0
    name := make([dynamic]u8)
    defer delete(name)
    for c in "Brother Aldric" { append(&name, u8(c)) }
    scroll: f32 = 30
    notes := make([dynamic]u8)
    defer delete(notes)
    for c in "Day 3: the ford is held.\nScouts saw riders on the hill." { append(&notes, u8(c)) }
    caret := len(notes)
    script := []ve.Ui_Input{{}, {nav_down = true}, {nav_down = true}, {nav_accept = true}, {nav_down = true}, {nav_down = true},
                            {nav_right = true}, {nav_right = true}, {mouse = {60, 60}}}
    cmds: []ve.Ui_Cmd
    for input in script {
        ve.ui_begin(&ui, input, 20, 20, 440)
        ve.ui_label(&ui, "VoidEngine settings")
        if ve.ui_button(&ui, "Apply") { clicks += 1 }
        ve.ui_checkbox(&ui, "Volumetric fog", &fog)
        ve.ui_checkbox(&ui, "Soft shadows", &shadows)
        ve.ui_slider(&ui, "Music volume", &volume, 0, 1, 0.1)
        ve.ui_text_input(&ui, "Name", &name)
        ve.ui_text_area(&ui, "Journal", &notes, &caret, 3)
        ve.ui_scroll_begin(&ui, "saves", 96, &scroll)
        for s in ([]string{"Save 1 - Acre gate", "Save 2 - Templar valley", "Save 3 - River ford", "Save 4 - Hill fort", "Save 5 - Monastery"}) { ve.ui_button(&ui, s) }
        ve.ui_scroll_end(&ui)
        ve.ui_row_begin(&ui)
        ve.ui_button(&ui, "Back")
        ve.ui_button(&ui, "Quit")
        ve.ui_row_end(&ui)
        cmds = ve.ui_end(&ui)
    }
    SDL.SetRenderDrawColor(ren, 40, 70, 90, 255)
    SDL.RenderClear(ren)
    ve.ui_draw_sdl(cmds, ren)
    SDL.RenderPresent(ren)
    cpath := strings.clone_to_cstring(out, context.temp_allocator)
    if SDL.SaveBMP(surf, cpath) != 0 { fmt.eprintln("ui_demo: save failed:", SDL.GetError()); os.exit(1) }
    fmt.printfln("ui_demo: %d draw rects, fog=%v volume=%.1f -> %s", len(cmds), fog, volume, out)
}
