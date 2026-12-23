package voidengine_test

import "core:hash"
import "core:testing"
import engine "../src/core"
import testutil "./testutil"

// Every printable ASCII character and the extra punctuation has its own
// glyph; every path parses and stays inside the line.
@(test)
test_ui_font_coverage :: proc(t: ^testing.T) {
    testing.expect_value(t, engine.ui_font_parse_error(), "")
    for c in 32 ..= 126 {
        testing.expectf(t, engine.ui_font_has_rune(rune(c)), "no glyph for %q", rune(c))
    }
    for r in "°–—…‘’“”·•×±←→↑↓" { testing.expectf(t, engine.ui_font_has_rune(r), "no glyph for %q", r) }
    q := engine.ui_font_glyph_index('?')
    testing.expect_value(t, engine.ui_font_glyph_index('é'), q) // unknown → '?'
    testing.expect_value(t, engine.ui_font_glyph_index(0x7f), q)
    for i in 0 ..< engine.ui_font_glyph_count() {
        g := engine.ui_font_glyph_info(i)
        if g.r == ' ' { testing.expect_value(t, g.n, 0); continue }
        testing.expectf(t, g.n > 0, "%q has no strokes", g.r)
        testing.expectf(t, g.lo.x >= -1.2 && g.hi.x <= g.adv + 1.2, "%q spills sideways: %v..%v adv %v", g.r, g.lo.x, g.hi.x, g.adv)
        testing.expectf(t, g.lo.y >= -3.6 && g.hi.y <= 11.6, "%q spills vertically: %v..%v", g.r, g.lo.y, g.hi.y)
    }
}

// Metrics: widths add up, digits are tabular, the cap height lands where the
// units say, and ui_text_size matches the HUD font.
@(test)
test_ui_font_metrics :: proc(t: ^testing.T) {
    px := f32(34)
    w0 := engine.ui_font_advance(engine.ui_font_glyph_index('0'), px)
    for d in '1' ..= '9' {
        testing.expect_value(t, engine.ui_font_advance(engine.ui_font_glyph_index(d), px), w0)
    }
    sum := engine.ui_font_advance(engine.ui_font_glyph_index('H'), px) + engine.ui_font_advance(engine.ui_font_glyph_index('i'), px)
    testing.expect_value(t, engine.ui_font_text_width("Hi", px), sum)
    testing.expect_value(t, engine.ui_font_text_width("Hi\nH", px), sum) // widest line
    testing.expect(t, engine.ui_font_text_width("WWW", px) > engine.ui_font_text_width("iii", px))

    // 'H' at 34 px: ink from the cap line to the baseline (13 and 3 units below the line top)
    g := engine.ui_font_glyph_index('H')
    ox, oy, w, h := engine.ui_font_glyph_box(g, 34)
    pix := make([]u8, int(w * h), context.temp_allocator)
    engine.ui_font_bake_glyph(g, 34, pix, int(w))
    top, bottom := -1, -1
    for j in 0 ..< int(h) {
        ink := false
        for i in 0 ..< int(w) { if pix[j * int(w) + i] > 128 { ink = true } }
        if ink { if top < 0 { top = j }; bottom = j }
    }
    _ = ox
    k := f32(34) / engine.UI_FONT_LINE
    cap_top := (engine.UI_FONT_ASC - 10) * k
    base := engine.UI_FONT_ASC * k
    testing.expectf(t, abs(f32(top + int(oy)) - (cap_top - engine.UI_FONT_STROKE * k * 0.5)) <= 1.5, "cap top row %v", top + int(oy))
    testing.expectf(t, abs(f32(bottom + int(oy)) - (base + engine.UI_FONT_STROKE * k * 0.5)) <= 1.5, "baseline row %v", bottom + int(oy))

    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    sz := engine.ui_text_size(&ui, "Score 120\nWave 3", 2)
    testing.expect_value(t, sz, [2]f32{engine.ui_font_text_width("Score 120\nWave 3", 24), 48})
}

// Baking is deterministic and anti-aliased (soft edges, solid stems).
@(test)
test_ui_font_bake_deterministic :: proc(t: ^testing.T) {
    g := engine.ui_font_glyph_index('R')
    _, _, w, h := engine.ui_font_glyph_box(g, 24)
    a := make([]u8, int(w * h), context.temp_allocator)
    b := make([]u8, int(w * h), context.temp_allocator)
    engine.ui_font_bake_glyph(g, 24, a, int(w))
    engine.ui_font_bake_glyph(g, 24, b, int(w))
    testing.expect_value(t, hash.fnv64a(a), hash.fnv64a(b))
    full, soft := 0, 0
    for v in a { if v == 255 { full += 1 } else if v > 0 { soft += 1 } }
    testing.expect(t, full > 20)
    testing.expect(t, soft > 20)
    // the glyph source is fixed, so the bake is too (this changes only when the font is redrawn)
    testing.expect_value(t, hash.fnv64a(a), RUNE_R_24_HASH)
}

RUNE_R_24_HASH :: u64(3070964694020439287)

// The shared atlas: glyphs are baked once per size, spaces take no room, and
// filling it up resets it cleanly.
@(test)
test_ui_font_atlas :: proc(t: ^testing.T) {
    testutil.shared_lock(t, &ui_font_atlas_test_mutex)
    g := engine.ui_font_glyph_index('A')
    e1, ok1 := engine.ui_font_atlas_glyph(g, 20)
    testing.expect(t, ok1)
    v := engine.ui_font_atlas().version
    e2, ok2 := engine.ui_font_atlas_glyph(g, 20)
    testing.expect(t, ok2)
    testing.expect_value(t, e1, e2)
    testing.expect_value(t, engine.ui_font_atlas().version, v) // cached: nothing re-baked
    _, ok3 := engine.ui_font_atlas_glyph(engine.ui_font_glyph_index(' '), 20)
    testing.expect(t, !ok3)
    resets := engine.ui_font_atlas().resets
    for px in 60 ..= 160 { for r in "WM@&" { engine.ui_font_atlas_glyph(engine.ui_font_glyph_index(r), px) } }
    testing.expect(t, engine.ui_font_atlas().resets > resets)
    e4, ok4 := engine.ui_font_atlas_glyph(g, 20)
    testing.expect(t, ok4)
    testing.expect_value(t, e4.w, e1.w)
    testing.expect_value(t, e4.h, e1.h)
    a := engine.ui_font_atlas()
    ink := 0
    for j in 0 ..< int(e4.h) { for i in 0 ..< int(e4.w) { if a.pixels[(int(e4.y) + j) * engine.UI_FONT_ATLAS_SIZE + int(e4.x) + i] > 0 { ink += 1 } } }
    testing.expect(t, ink > 30)
}

// HUD helpers draw glyph commands in the HUD font (shadow first), and the
// stroke font stays available.
@(test)
test_ui_font_hud_text :: proc(t: ^testing.T) {
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    engine.ui_hud_begin(&ui)
    engine.ui_text_scaled(&ui, 10, 20, "Hi !", engine.UI_HUD_INK, 2, engine.UI_HUD_SHADOW)
    cmds := engine.ui_end(&ui)
    glyphs := 0
    for c in cmds[1:] {
        testing.expect(t, c.glyph > 0)
        testing.expect_value(t, c.glyph_px, f32(24))
        glyphs += 1
    }
    testing.expect_value(t, glyphs, 6) // H i ! twice, the space draws nothing
    testing.expect_value(t, cmds[1].color, engine.UI_HUD_SHADOW)
    testing.expect_value(t, cmds[1].rect.x, f32(11))
    testing.expect_value(t, cmds[4].color, engine.UI_HUD_INK)
    testing.expect_value(t, cmds[4].rect.x, f32(10))
    testing.expect_value(t, cmds[4].rect.y, f32(20))

    ui.hud_font = .Stroke
    engine.ui_hud_begin(&ui)
    engine.ui_text_scaled(&ui, 10, 20, "Hi", engine.UI_HUD_INK, 2)
    cmds = engine.ui_end(&ui)
    testing.expect(t, len(cmds) > 3)
    for c in cmds { testing.expect_value(t, c.glyph, u16(0)) }
}
