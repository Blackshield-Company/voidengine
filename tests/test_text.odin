package voidengine_test

import "core:hash"
import "core:strings"
import "core:sync"
import "core:testing"
import engine "../src/core"
import testutil "./testutil"

// The glyph atlas is one per process (renderers use it from one thread) and
// tests run in parallel: every test that bakes into it holds this lock.
ui_font_atlas_test_mutex: sync.Mutex

// The bundled font reads, maps Latin, Greek and Cyrillic and has kerning.
@(test)
test_text_bundled_font :: proc(t: ^testing.T) {
    f := engine.text_font(engine.TEXT_FONT_BUNDLED)
    testing.expect(t, f != nil)
    if f == nil { return }
    testing.expect(t, f.num_glyphs > 700)
    testing.expect(t, f.cmap_format == 4 || f.cmap_format == 12)
    for r in "AzЖжΩωčŽ€�" { testing.expectf(t, engine.ttf_glyph_index(f, r) != 0, "no glyph for %q", r) }
    testing.expect_value(t, engine.ttf_glyph_index(f, 0x4E00), 0) // CJK is not in the subset
    testing.expect(t, f.kern_pairs > 0)
    a, v := engine.ttf_glyph_index(f, 'A'), engine.ttf_glyph_index(f, 'V')
    testing.expect(t, engine.ttf_kern(f, a, v) < 0)
    testing.expect(t, engine.text_width("AV", 40) < engine.text_width("A", 40) + engine.text_width("V", 40))
    testing.expect(t, engine.ttf_advance(f, engine.ttf_glyph_index(f, 'W')) > engine.ttf_advance(f, engine.ttf_glyph_index(f, 'i')))
}

// Bad input never crashes: invalid UTF-8 decodes to U+FFFD one byte at a
// time, damaged fonts are refused or give empty glyphs.
@(test)
test_text_utf8_and_damage :: proc(t: ^testing.T) {
    r, w := engine.text_decode("\xffa", 0)
    testing.expect_value(t, r, engine.TEXT_REPLACEMENT)
    testing.expect_value(t, w, 1)
    testing.expect_value(t, engine.text_rune_count("a\xffб\xe2\x82"), 5) // a, bad, б, two bytes of a cut sequence
    testing.expect_value(t, engine.text_rune_count("Ελληνικά"), 8)
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    engine.ui_hud_begin(&ui)
    engine.ui_text_scaled(&ui, 0, 0, "ok \xff\xfe\xc3", engine.UI_HUD_INK, 1)
    engine.ui_label(&ui, "é \xff") // the stroke font: one '?' per codepoint
    cmds := engine.ui_end(&ui)
    glyphs := 0
    for c in cmds { if c.glyph > 0 { glyphs += 1 } }
    testing.expect_value(t, glyphs, 5) // o k and three replacement characters
    testing.expect_value(t, engine.ui_text_width(&ui, "é"), engine.ui_text_width(&ui, "?"))

    bad: engine.Ttf_Font
    testing.expect(t, !engine.ttf_init(&bad, transmute([]u8)string("not a font at all")))
    testing.expect(t, len(bad.err) > 0)
    testing.expect(t, !engine.ttf_init(&bad, engine.TEXT_BUNDLED_TTF[:40]))
    // flip bytes all through a copy of the font: every glyph still bakes or is empty
    data := make([]u8, len(engine.TEXT_BUNDLED_TTF))
    defer delete(data)
    copy(data, engine.TEXT_BUNDLED_TTF[:])
    for i := 400; i < len(data); i += 97 { data[i] ~= 0x5a }
    dam: engine.Ttf_Font
    if engine.ttf_init(&dam, data) {
        segs: [dynamic]engine.Ttf_Seg
        defer delete(segs)
        bm := make([]u8, 64 * 64)
        defer delete(bm)
        for g in 0 ..< min(dam.num_glyphs, 400) {
            clear(&segs)
            engine.ttf_glyph_segments(&dam, g, 0.03, {8, 40}, &segs)
            engine.ttf_rasterize(segs[:], 64, 64, bm, 64)
            _ = engine.ttf_kern(&dam, g, g + 1)
        }
        free_all(context.temp_allocator)
    }
    _, ok, err := engine.text_font_add(transmute([]u8)string("OTTOxxxxxxxxxxxxxxxxxx"))
    testing.expect(t, !ok)
    testing.expect(t, strings.contains(err, "CFF"))
}

// Decomposed letters draw as their precomposed glyph; a lone mark has no
// advance; kerning moves the pen.
@(test)
test_text_compose_and_layout :: proc(t: ^testing.T) {
    testing.expect_value(t, engine.text_compose('e', 0x0301), 'é')
    testing.expect_value(t, engine.text_compose(0x0418, 0x0306), 0x0419) // И + breve -> Й
    testing.expect_value(t, engine.text_compose(0x03B1, 0x0301), 0x03AC) // α + acute -> ά
    testing.expect_value(t, engine.text_compose('q', 0x0301), 0)
    it := engine.text_iter("éЙ", 20, .Text)
    got: [dynamic]rune
    defer delete(got)
    for item in engine.text_iter_next(&it) { append(&got, item.r) }
    testing.expect_value(t, len(got), 2)
    if len(got) == 2 { testing.expect(t, got[0] == 'é' && got[1] == 'Й') }
    testing.expect_value(t, engine.text_width("é", 30), engine.text_width("é", 30))
    // a mark with no precomposed letter: drawn with no advance
    testing.expect_value(t, engine.text_width("q́", 30), engine.text_width("q", 30))
    // newlines: the widest line
    testing.expect_value(t, engine.text_width("ab\nabc", 30), engine.text_width("abc", 30))
}

// The chain: the sans leads in .Sans mode (ASCII looks as before), the
// bundled TTF fills in what it lacks; .Text puts TrueType first; nothing
// any font has becomes the box.
@(test)
test_text_fallback_chain :: proc(t: ^testing.T) {
    a, found := engine.text_resolve('A', .Sans)
    testing.expect(t, found && a.font == engine.TEXT_FONT_SANS)
    zh, f2 := engine.text_resolve('Ж', .Sans)
    testing.expect(t, f2 && zh.font != engine.TEXT_FONT_SANS)
    ta, f3 := engine.text_resolve('A', .Text)
    testing.expect(t, f3 && ta.font != engine.TEXT_FONT_SANS)
    arrow, f4 := engine.text_resolve('↑', .Sans)
    testing.expect(t, f4 && arrow.font == engine.TEXT_FONT_SANS) // the sans draws its own arrows
    box, f5 := engine.text_resolve(0x4E00, .Text)
    testing.expect(t, !f5 && box.glyph == 0)
    testing.expect(t, engine.text_glyph_advance(box, 20) > 0) // the box is visible
    // a box bakes as an outline
    ox, oy, w, h := engine.text_ttf_glyph_box(box.font, 0, 24)
    testing.expect(t, w > 2 && h > 4)
    _, _ = ox, oy
}

// No tofu in the menus: every codepoint of every shared menu string in
// every language, and a sample set (Latin-1, Latin Extended-A, Greek and
// Cyrillic letters), resolves to a real glyph in both chains.
@(test)
test_text_no_tofu :: proc(t: ^testing.T) {
    check :: proc(t: ^testing.T, s: string) {
        for r in s {
            if r == '\n' || r == ' ' { continue }
            for mode in ([]engine.Ui_Font{.Sans, .Text}) {
                testing.expectf(t, engine.text_has_rune(r, mode), "%v: no glyph for %q (U+%04X) in %q", mode, r, r, s)
            }
        }
    }
    for lang in engine.Game_Lang {
        for key in engine.Game_Text_Key { check(t, engine.game_text(lang, key)) }
    }
    for n in engine.GAME_LANG_NAMES { check(t, n) }
    for c in engine.R3D_QUALITY_CHOICES { check(t, c) }
    check(t, "↑  3 more ↓ ← → · … – — “quotes” ‘single’ © ® ° ± × ÷ € ™")
    sb := strings.builder_make(context.temp_allocator)
    for r in rune(0x00A1) ..= 0x017F { if r != 0x00AD { strings.write_rune(&sb, r) } }  // Latin-1 + Latin Extended-A (soft hyphen is invisible)
    for r in rune(0x0391) ..= 0x03C9 { if r != 0x03A2 { strings.write_rune(&sb, r) } }  // Greek letters
    for r in "ΆΈΉΊΌΎΏάέήίόύώϊϋΐΰ" { strings.write_rune(&sb, r) }
    for r in rune(0x0400) ..= 0x045F { strings.write_rune(&sb, r) }                    // Cyrillic
    check(t, strings.to_string(sb))
}

// Wrapping by codepoint: lines fit, words stay whole when they can, long
// words break between letters, nothing is lost.
@(test)
test_text_wrap :: proc(t: ^testing.T) {
    s := "Съешь же ещё этих мягких французских булок, да выпей чаю"
    lines := engine.text_wrap(s, 20, 160, .Text)
    testing.expect(t, len(lines) >= 3)
    for l in lines { testing.expectf(t, engine.text_width(l, 20, .Text) <= 160, "%q is too wide", l) }
    joined := strings.join(lines, " ", context.temp_allocator)
    testing.expect_value(t, joined, s)
    long := engine.text_wrap("Ξεσκεπάζωτηνψυχοφθόραβδελυγμία", 20, 80, .Text)
    testing.expect(t, len(long) >= 2)
    for l in long { testing.expect(t, engine.text_width(l, 20, .Text) <= 80) }
    testing.expect_value(t, strings.concatenate(long, context.temp_allocator), "Ξεσκεπάζωτηνψυχοφθόραβδελυγμία")
    kept := engine.text_wrap("one\n\ntwo", 20, 400)
    testing.expect_value(t, len(kept), 3)
}

// TrueType glyphs rasterize deterministically, fill with the non-zero rule
// (an O has a hole) and land in the shared atlas with their font slot.
@(test)
test_text_raster_and_atlas :: proc(t: ^testing.T) {
    testutil.shared_lock(t, &ui_font_atlas_test_mutex)
    f := engine.text_font(engine.TEXT_FONT_BUNDLED)
    if f == nil { testing.fail(t); return }
    o := engine.ttf_glyph_index(f, 'O')
    ox, oy, w, h := engine.text_ttf_glyph_box(engine.TEXT_FONT_BUNDLED, o, 48)
    testing.expect(t, w > 10 && h > 10)
    bm1 := make([]u8, int(w * h)); defer delete(bm1)
    bm2 := make([]u8, int(w * h)); defer delete(bm2)
    engine.text_ttf_bake_glyph(engine.TEXT_FONT_BUNDLED, o, 48, bm1, int(w))
    engine.text_ttf_bake_glyph(engine.TEXT_FONT_BUNDLED, o, 48, bm2, int(w))
    testing.expect_value(t, hash.fnv64a(bm1), hash.fnv64a(bm2))
    testing.expect_value(t, bm1[int(h / 2) * int(w) + int(w / 2)], 0) // the counter of the O is empty
    ink := 0
    for v in bm1 { if v > 200 { ink += 1 } }
    testing.expect(t, ink > 60)
    _, _ = ox, oy
    // in the atlas: keyed by font, cached
    e1, ok1 := engine.ui_font_atlas_glyph(o, 30, engine.TEXT_FONT_BUNDLED)
    testing.expect(t, ok1)
    e2, _ := engine.ui_font_atlas_glyph(o, 30, engine.TEXT_FONT_BUNDLED)
    testing.expect_value(t, e1, e2)
    s, _ := engine.ui_font_atlas_glyph(engine.ui_font_glyph_index('O'), 30) // the sans' O is a different entry
    testing.expect(t, s.key != e1.key)
    // glyph commands carry the font slot
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    engine.ui_hud_begin(&ui)
    engine.ui_text_scaled(&ui, 0, 0, "AЖ", engine.UI_HUD_INK, 2)
    cmds := engine.ui_end(&ui)
    fonts: [2]u8
    n := 0
    for c in cmds { if c.glyph > 0 && n < 2 { fonts[n] = c.font; n += 1 } }
    testing.expect_value(t, n, 2)
    testing.expect(t, fonts[0] == engine.TEXT_FONT_SANS && fonts[1] == engine.TEXT_FONT_BUNDLED)
}

// A full atlas drops its least recently used glyphs and keeps the ones in use.
@(test)
test_text_atlas_lru :: proc(t: ^testing.T) {
    testutil.shared_lock(t, &ui_font_atlas_test_mutex)
    a := engine.ui_font_atlas()
    f := engine.text_font(engine.TEXT_FONT_BUNDLED)
    if f == nil { testing.fail(t); return }
    keep := engine.ttf_glyph_index(f, 'Ж')
    ev := a.evictions
    for px in 40 ..= 160 {
        for r in "WMЖШЩΩ@" { engine.ui_font_atlas_glyph(engine.ttf_glyph_index(f, r), px, engine.TEXT_FONT_BUNDLED) }
        engine.ui_font_atlas_glyph(keep, 22, engine.TEXT_FONT_BUNDLED) // in use every "frame"
        free_all(context.temp_allocator)
        if a.evictions > ev { break }
    }
    testing.expect(t, a.evictions > ev)
    testing.expect(t, a.count > 0) // the recent glyphs came back
    v := a.version
    _, ok := engine.ui_font_atlas_glyph(keep, 22, engine.TEXT_FONT_BUNDLED)
    testing.expect(t, ok)
    testing.expect_value(t, a.version, v) // still there: nothing baked
}

// Out of memory while a glyph is baked: an empty glyph, not an index into a
// buffer that was never allocated.
@(test)
test_text_bake_out_of_memory :: proc(t: ^testing.T) {
    f := engine.text_font(engine.TEXT_FONT_BUNDLED)
    if f == nil { testing.fail(t); return }
    g := engine.ttf_glyph_index(f, 'Ж')
    _, _, w, h := engine.text_ttf_glyph_box(engine.TEXT_FONT_BUNDLED, g, 48)
    dst := make([]u8, int(w * h)); defer delete(dst)
    want := make([]u8, int(w * h)); defer delete(want)
    engine.text_ttf_bake_glyph(engine.TEXT_FONT_BUNDLED, g, 48, want, int(w))
    real_temp := context.temp_allocator
    for once in ([]bool{false, true}) {
        done := false
        for fail_at in 0 ..< 1000 {
            n := 0
            temp := Failing_Allocator{real_temp, &n, fail_at, once}
            context.temp_allocator = failing_allocator(&temp)
            for &v in dst { v = 0 }
            engine.text_ttf_bake_glyph(engine.TEXT_FONT_BUNDLED, g, 48, dst, int(w))
            if n <= fail_at { done = true; break }
        }
        testing.expect(t, done, "walked past the last allocation")
        testing.expect_value(t, hash.fnv64a(dst), hash.fnv64a(want))
    }
}
