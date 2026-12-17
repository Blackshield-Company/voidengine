package voidengine_test

import "core:sync"
import "core:testing"
import engine "../src/core"

// The test runner is parallel, while the engine's image atlas is shared state.
// Inventory widget drawing also creates icons and takes this same lock.
ui_image_test_mutex: sync.Mutex

@(test)
test_ui_images_and_icons :: proc(t: ^testing.T) {
    sync.mutex_lock(&ui_image_test_mutex)
    defer sync.mutex_unlock(&ui_image_test_mutex)
    engine.ui_images_clear()
    defer engine.ui_images_clear()
    a := engine.ui_image_atlas()

    // a 3x2 image lands in the atlas with its padding repeated from the edges
    px: [3 * 2 * 4]u8
    for i in 0 ..< 6 { px[i * 4] = u8(10 * (i + 1)); px[i * 4 + 1] = 7; px[i * 4 + 2] = 9; px[i * 4 + 3] = 255 }
    v0 := a.version
    img, ok := engine.ui_image_add(px[:], 3, 2)
    testing.expect(t, ok && img == 1)
    testing.expect(t, a.version != v0)
    e, eok := engine.ui_image_entry(img)
    testing.expect(t, eok)
    testing.expect_value(t, e, engine.Ui_Image_Entry{engine.UI_IMAGE_PAD, engine.UI_IMAGE_PAD, 3, 2})
    at :: proc(a: ^engine.Ui_Image_Atlas, x, y: i32) -> u8 { return a.pixels[(int(y) * engine.UI_IMAGE_ATLAS_SIZE + int(x)) * 4] }
    testing.expect_value(t, at(a, e.x, e.y), 10)           // top-left texel
    testing.expect_value(t, at(a, e.x + 2, e.y + 1), 60)   // bottom-right texel
    testing.expect_value(t, at(a, 0, 0), 10)               // padding corner copies the nearest texel
    testing.expect_value(t, at(a, e.x + 2 + engine.UI_IMAGE_PAD, e.y + 1 + engine.UI_IMAGE_PAD), 60)
    testing.expect_value(t, engine.ui_image_size(img), [2]f32{3, 2})

    // bad input and an image too large for the atlas fail
    _, bad := engine.ui_image_add(px[:4], 3, 2)
    testing.expect(t, !bad)
    big := make([]u8, 1100 * 4)
    defer delete(big)
    _, too_big := engine.ui_image_add(big, 1100, 1)
    testing.expect(t, !too_big)

    // icons: rasterised once (cached handle), opaque inside, clear in the corners, rim darker than the body
    heart := engine.ui_icon(.Heart)
    testing.expect(t, heart != 0)
    testing.expect_value(t, engine.ui_icon(.Heart), heart)
    he, _ := engine.ui_image_entry(heart)
    testing.expect_value(t, he.w, engine.UI_ICON_PX)
    alpha :: proc(a: ^engine.Ui_Image_Atlas, e: engine.Ui_Image_Entry, x, y: i32) -> u8 { return a.pixels[(int(e.y + y) * engine.UI_IMAGE_ATLAS_SIZE + int(e.x + x)) * 4 + 3] }
    testing.expect_value(t, alpha(a, he, 32, 40), 255)
    testing.expect_value(t, alpha(a, he, 1, 1), 0)
    testing.expect_value(t, alpha(a, he, 32, 62), 0)
    body := a.pixels[(int(he.y + 40) * engine.UI_IMAGE_ATLAS_SIZE + int(he.x + 32)) * 4]
    rim_x := i32(-1)
    for x in i32(0) ..< 32 { if alpha(a, he, x, 30) > 128 { rim_x = x; break } }
    testing.expect(t, rim_x > 0)
    rim := a.pixels[(int(he.y + 30) * engine.UI_IMAGE_ATLAS_SIZE + int(he.x + rim_x)) * 4]
    testing.expect(t, rim < 80 && body > 180)
    for i in engine.Ui_Icon {
        ic := engine.ui_icon(i)
        ie, iok := engine.ui_image_entry(ic)
        testing.expect(t, iok)
        covered := 0
        for y in i32(0) ..< ie.h { for x in i32(0) ..< ie.w { if alpha(a, ie, x, y) > 128 { covered += 1 } } }
        frac := f32(covered) / f32(ie.w * ie.h)
        testing.expectf(t, frac > 0.12 && frac < 0.8, "icon %v covers %.2f of its square", i, frac)
    }
    name, nok := engine.ui_icon_from_name("potion")
    testing.expect(t, nok && name == .Potion)
    _, unknown := engine.ui_icon_from_name("dragon")
    testing.expect(t, !unknown)

    // draw commands: the whole image, a region, clipping shrinks rect and region together
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    engine.ui_hud_begin(&ui)
    engine.ui_image(&ui, {10, 10, 30, 20}, img)
    engine.ui_image(&ui, {0, 0, 16, 16}, heart, {255, 0, 0, 255}, {0, 0, 32, 64})
    engine.ui_image(&ui, {0, 0, 0, 10}, heart) // empty: nothing
    engine.ui_image(&ui, {0, 0, 10, 10}, 0)    // no image: nothing
    ui.clipping = true
    ui.clip = {20, 0, 100, 100}
    engine.ui_image(&ui, {10, 10, 20, 20}, heart) // left half clipped away
    engine.ui_image(&ui, {200, 10, 20, 20}, heart) // fully outside
    ui.clipping = false
    cmds := engine.ui_end(&ui)
    imgs := make([dynamic]engine.Ui_Cmd, context.temp_allocator)
    for c in cmds { if c.image != 0 { append(&imgs, c) } }
    testing.expect_value(t, len(imgs), 3)
    if len(imgs) == 3 {
        testing.expect_value(t, imgs[0].src, engine.Ui_Rect{0, 0, 3, 2})
        testing.expect_value(t, imgs[0].color, engine.Ui_Color{255, 255, 255, 255})
        tx, ty, tw, th, tok := engine.ui_image_cmd_texels(imgs[1])
        testing.expect(t, tok)
        testing.expect_value(t, [4]f32{tx, ty, tw, th}, [4]f32{f32(he.x), f32(he.y), 32, 64})
        testing.expect_value(t, imgs[2].rect, engine.Ui_Rect{20, 10, 10, 20})
        testing.expect_value(t, imgs[2].src, engine.Ui_Rect{32, 0, 32, 64})
    }

    // icon label: an image one line tall, then the text
    engine.ui_hud_begin(&ui)
    w := engine.ui_icon_label(&ui, 5, 5, heart, "3", 2, {200, 40, 40, 255})
    cmds = engine.ui_end(&ui)
    n_img, n_text := 0, 0
    for c in cmds { if c.image != 0 { n_img += 1; testing.expect(t, abs(c.rect.h - 28.8) < 0.01) } else if c.glyph > 0 || c.rect.w > 0 { n_text += 1 } }
    testing.expect_value(t, n_img, 1)
    testing.expect(t, n_text >= 2) // glyph + its shadow
    testing.expect(t, w > 12 * 2 * 1.2)

    // clearing drops every handle; icons come back on demand
    engine.ui_images_clear()
    _, gone := engine.ui_image_entry(img)
    testing.expect(t, !gone)
    testing.expect(t, engine.ui_icon(.Coin) == 1)
}
