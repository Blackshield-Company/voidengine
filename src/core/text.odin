package voidengine

// ============================================================================
// text: Unicode text for the UI. UTF-8 is decoded everywhere text is drawn
// (an invalid byte becomes U+FFFD, never a crash), text is measured and
// wrapped by codepoint, consecutive TrueType glyphs are kerned, and a base
// letter followed by a combining mark is drawn as its precomposed letter
// when the chain has one (e + U+0301 -> é, И + U+0306 -> Й). Left to right
// only: right-to-left and complex scripts are not shaped (docs/TEXT.md).
//
// Fonts and the fallback chain. A codepoint is drawn by the first font that
// has it:
//   Ui_Font.Text (opt in: ui.hud_font = .Text):
//       primary TTF (text_font_load + text_set_primary) -> the bundled font
//       -> the engine-drawn HUD sans -> a visible replacement box
//   Ui_Font.Sans (the default HUD font; ASCII looks as before):
//       the engine-drawn HUD sans -> primary TTF -> the bundled font -> box
// The bundled font is a subset of Noto Sans Regular (SIL Open Font License
// 1.1, src/core/fonts/OFL.txt): Latin-1, Latin Extended-A, Greek, Cyrillic,
// combining marks, general punctuation and arrows. It is compiled into the
// engine (#load), so no starter has to copy a font file.
//
// Glyphs of every font share the HUD font atlas (ui_font.odin): a glyph
// command carries its font slot in Ui_Cmd.font, so ui_draw_sdl, gl3d_ui and
// vk3d_ui draw TrueType text with no code of their own.
//
//   slot, ok, err := ve.text_font_load("assets/fonts/MyFont.ttf") // optional primary
//   if ok { ve.text_set_primary(slot) }
//   ui.hud_font = .Text
//   ve.ui_text_scaled(&ui, 20, 20, "Привет · Γειά σου · Žluťoučký kůň", ve.UI_HUD_INK, 2)
//   lines := ve.text_wrap(long_text, 24, 300, .Text)
// ============================================================================

import "core:os"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

TEXT_MAX_FONTS :: 8 // font slots; slot 0 is the engine-drawn HUD sans
TEXT_FONT_SANS :: u8(0)
TEXT_FONT_BUNDLED :: u8(1)
TEXT_REPLACEMENT :: rune(0xFFFD)

// The bundled TrueType font (see the header): a Noto Sans subset.
TEXT_BUNDLED_TTF := #load("fonts/NotoSans-Subset.ttf")

// Where a codepoint is drawn from: font 0 = the HUD sans (glyph = its
// index), else a TTF slot (glyph = that font's glyph index; 0 = its box).
Text_Glyph_Ref :: struct {
    font:  u8,
    glyph: int,
}

Text_Font_Slot :: struct {
    ttf:      Ttf_Font,
    owned:    []u8, // file data read by text_font_load (freed by text_fonts_reset)
    name:     [96]u8,
    name_len: int,
}

@(private = "file")
text_state: struct {
    once:    sync.Once,
    fonts:   [TEXT_MAX_FONTS]Text_Font_Slot,
    count:   int, // slots in use, the sans (0) and the bundled font (1) included
    primary: u8,  // 0: none (the bundled font leads the Text chain)
}

@(private = "file")
text_init :: proc() { sync.once_do(&text_state.once, text_init_once) }

@(private = "file")
text_init_once :: proc() {
    st := &text_state
    st.count = 2
    ttf_init(&st.fonts[TEXT_FONT_BUNDLED].ttf, TEXT_BUNDLED_TTF)
    st.fonts[TEXT_FONT_BUNDLED].name_len = copy(st.fonts[TEXT_FONT_BUNDLED].name[:], "Noto Sans (bundled subset)")
}

// The TrueType font in a slot (nil for slot 0, the sans, or an empty slot).
text_font :: proc(slot: u8) -> ^Ttf_Font {
    text_init()
    if slot == 0 || int(slot) >= text_state.count { return nil }
    f := &text_state.fonts[slot].ttf
    return f.ok ? f : nil
}

text_font_name :: proc(slot: u8) -> string {
    text_init()
    if slot == 0 { return "HUD sans (engine)" }
    if int(slot) >= text_state.count { return "" }
    s := &text_state.fonts[slot]
    return string(s.name[:s.name_len])
}

// Adds a TrueType font from memory (borrowed: keep data alive). ok = false
// with a reason when the data is not a font the reader supports, or all
// slots are taken.
text_font_add :: proc(data: []u8, name := "") -> (slot: u8, ok: bool, err: string) {
    text_init()
    st := &text_state
    if st.count >= TEXT_MAX_FONTS { return 0, false, "all font slots are in use" }
    s := &st.fonts[st.count]
    if !ttf_init(&s.ttf, data) { e := s.ttf.err; s^ = {}; return 0, false, e }
    s.name_len = copy(s.name[:], name)
    slot = u8(st.count)
    st.count += 1
    return slot, true, ""
}

// Reads a .ttf file and adds it (text_font_add); the slot owns the data.
text_font_load :: proc(path: string) -> (slot: u8, ok: bool, err: string) {
    data, rerr := os.read_entire_file(path, context.allocator)
    if rerr != nil { return 0, false, "cannot read the file" }
    slot, ok, err = text_font_add(data, path)
    if !ok { delete(data); return }
    text_state.fonts[slot].owned = data
    return
}

// The primary font of the .Text chain (0 = none: the bundled font leads).
text_set_primary :: proc(slot: u8) {
    text_init()
    text_state.primary = text_font(slot) != nil ? slot : 0
}

text_primary :: proc() -> u8 { text_init(); return text_state.primary }

// Drops every loaded font (the bundled one stays) and empties the atlas.
text_fonts_reset :: proc() {
    text_init()
    st := &text_state
    for i in 2 ..< st.count { delete(st.fonts[i].owned); st.fonts[i] = {} }
    st.count = 2
    st.primary = 0
    ui_font_atlas_reset()
}

// Pixels per font unit of a TTF at line height px: its cap height matches
// the HUD sans (10 of 17 units), so fonts mix on one line.
text_ttf_scale :: proc "contextless" (f: ^Ttf_Font, px: f32) -> f32 {
    return px * (10.0 / UI_FONT_LINE) / max(f.cap_height, 1)
}

// Baseline below the line top, px (13 of the sans' 17 units).
text_baseline :: proc "contextless" (px: f32) -> f32 { return px * UI_FONT_ASC / UI_FONT_LINE }

@(private = "file")
text_try_ttf :: proc(slot: u8, r: rune) -> (Text_Glyph_Ref, bool) {
    f := text_font(slot)
    if f == nil { return {}, false }
    g := ttf_glyph_index(f, r)
    if g == 0 || g > 0xFFFE { return {}, false }
    return {slot, g}, true
}

// The sans draws r itself (not as its "?").
@(private = "file")
text_try_sans :: proc(r: rune) -> (Text_Glyph_Ref, bool) {
    if r < 128 {
        if r < 32 || r == 127 { return {}, false }
        return {0, ui_font_glyph_index(r)}, true
    }
    if !ui_font_has_rune(r) { return {}, false }
    return {0, ui_font_glyph_index(r)}, true
}

// The glyph that draws r in a font mode (the chains are in the header).
// found = false: no font has it, and ref is the replacement box (the
// bundled font's .notdef box).
text_resolve :: proc(r: rune, mode: Ui_Font) -> (ref: Text_Glyph_Ref, found: bool) {
    text_init()
    p := text_state.primary
    if mode == .Text {
        if p != 0 { if g, ok := text_try_ttf(p, r); ok { return g, true } }
        if g, ok := text_try_ttf(TEXT_FONT_BUNDLED, r); ok { return g, true }
        if g, ok := text_try_sans(r); ok { return g, true }
    } else {
        if g, ok := text_try_sans(r); ok { return g, true }
        if p != 0 { if g, ok := text_try_ttf(p, r); ok { return g, true } }
        if g, ok := text_try_ttf(TEXT_FONT_BUNDLED, r); ok { return g, true }
    }
    return {TEXT_FONT_BUNDLED, 0}, false
}

// True when some font of the chain draws r (no replacement box).
text_has_rune :: proc(r: rune, mode: Ui_Font = .Text) -> bool {
    _, found := text_resolve(r, mode)
    return found
}

// Advance of a resolved glyph at line height px.
text_glyph_advance :: proc(ref: Text_Glyph_Ref, px: f32) -> f32 {
    if ref.font == 0 { return ui_font_advance(ref.glyph, px) }
    f := text_font(ref.font)
    if f == nil { return 0 }
    if ref.glyph == 0 { // the box (text_box_rect) and a margin either side
        return f32(i32(max(f.cap_height * text_ttf_scale(f, px) * 0.62, 3))) + 2 * f32(i32(max(px * 0.06, 1)))
    }
    return ttf_advance(f, ref.glyph) * text_ttf_scale(f, px)
}

text_is_combining :: proc "contextless" (r: rune) -> bool {
    return (r >= 0x0300 && r <= 0x036F) || (r >= 0x1AB0 && r <= 0x1AFF) || (r >= 0x1DC0 && r <= 0x1DFF) ||
           (r >= 0x20D0 && r <= 0x20FF) || (r >= 0xFE20 && r <= 0xFE2F)
}

// The precomposed letter of base + combining mark (canonical composition
// for Latin, Greek and Cyrillic), or 0.
text_compose :: proc "contextless" (base, mark: rune) -> rune {
    lo, hi := 0, len(TEXT_COMPOSE) - 1
    for lo <= hi {
        mid := (lo + hi) / 2
        e := TEXT_COMPOSE[mid]
        if e[0] < base || (e[0] == base && e[1] < mark) { lo = mid + 1 } else if e[0] > base || e[1] > mark { hi = mid - 1 } else { return e[2] }
    }
    return 0
}

// Decodes the rune at byte i: invalid or truncated UTF-8 gives U+FFFD with
// a width of 1, so every byte is consumed and nothing crashes.
text_decode :: proc "contextless" (s: string, i: int) -> (r: rune, width: int) {
    if i >= len(s) { return 0, 0 }
    r, width = utf8.decode_rune_in_string(s[i:])
    if r == utf8.RUNE_ERROR { width = max(width, 1); r = TEXT_REPLACEMENT }
    return
}

// Codepoints in s (each invalid byte counts as one).
text_rune_count :: proc "contextless" (s: string) -> int {
    n, i := 0, 0
    for i < len(s) { _, w := text_decode(s, i); i += w; n += 1 }
    return n
}

// One positioned glyph of laid-out text.
Text_Item :: struct {
    ref:        Text_Glyph_Ref,
    r:          rune,  // the codepoint drawn (after composition)
    x:          f32,   // pen x of the glyph, px from the line start (kerning applied)
    adv:        f32,   // advance, px (0 for a combining mark)
    newline:    bool,  // a line break (no glyph)
    found:      bool,  // false: the replacement box
    start, end: int,   // byte range of the source text
}

// Lays text out glyph by glyph without allocating: call text_iter_next
// until it returns false. x restarts at 0 after each newline item.
Text_Iter :: struct {
    text:     string,
    i:        int,
    mode:     Ui_Font,
    px:       f32,
    pen:      f32,
    prev:     Text_Glyph_Ref,
    has_prev: bool,
    last_x:   f32, // pen x of the previous base glyph (a lone combining mark sits on it)
    last_adv: f32,
}

text_iter :: proc "contextless" (text: string, px: f32, mode: Ui_Font) -> Text_Iter {
    return {text = text, mode = mode, px = px}
}

text_iter_next :: proc(it: ^Text_Iter) -> (item: Text_Item, ok: bool) {
    for it.i < len(it.text) {
        start := it.i
        r, w := text_decode(it.text, it.i)
        it.i += w
        if r == '\n' {
            it.pen, it.has_prev = 0, false
            return {newline = true, start = start, end = it.i}, true
        }
        if r == '\t' { r = ' ' }
        if r < 32 || r == 127 { continue } // other control characters draw nothing
        // precompose with the marks that follow while the chain has the result
        for it.i < len(it.text) {
            m, mw := text_decode(it.text, it.i)
            if !text_is_combining(m) { break }
            c := text_compose(r, m)
            if c == 0 || !text_has_rune(c, it.mode) { break }
            r = c
            it.i += mw
        }
        ref, found := text_resolve(r, it.mode)
        if text_is_combining(r) {
            // a mark with no precomposed form: centred over the previous
            // glyph when a TrueType font has it, else dropped (no box)
            if !found || ref.font == 0 { continue }
            f := text_font(ref.font)
            k := text_ttf_scale(f, it.px)
            adv := ttf_advance(f, ref.glyph) * k
            x := it.pen
            if adv == 0 && it.has_prev { x = it.last_x + it.last_adv * 0.5 - text_mark_centre(f, ref.glyph, k) }
            it.pen += adv
            return {ref = ref, r = r, x = x, adv = adv, found = true, start = start, end = it.i}, true
        }
        adv := text_glyph_advance(ref, it.px)
        if it.has_prev && ref.font != 0 && ref.font == it.prev.font {
            if f := text_font(ref.font); f != nil { it.pen += ttf_kern(f, it.prev.glyph, ref.glyph) * text_ttf_scale(f, it.px) }
        }
        item = {ref = ref, r = r, x = it.pen, adv = adv, found = found, start = start, end = it.i}
        it.last_x, it.last_adv = it.pen, adv
        it.pen += adv
        it.prev, it.has_prev = ref, true
        return item, true
    }
    return {}, false
}

// Centre of a mark glyph's ink relative to its pen, px.
@(private = "file")
text_mark_centre :: proc(f: ^Ttf_Font, g: int, k: f32) -> f32 {
    segs := make([dynamic]Ttf_Seg, context.temp_allocator)
    ttf_glyph_segments(f, g, k, {}, &segs)
    if len(segs) == 0 { return 0 }
    lo, hi := f32(1e9), f32(-1e9)
    for s in segs { lo = min(lo, s.a.x, s.b.x); hi = max(hi, s.a.x, s.b.x) }
    return (lo + hi) * 0.5
}

// Width of text at line height px: the widest line.
text_width :: proc(text: string, px: f32, mode: Ui_Font = .Text) -> f32 {
    it := text_iter(text, px, mode)
    best, w: f32
    for item in text_iter_next(&it) {
        if item.newline { best = max(best, w); w = 0; continue }
        w = max(w, item.x + item.adv)
    }
    return max(best, w)
}

// Bytes of s that fit in max_w px on one line: up to the last space that
// fits, else as many codepoints as fit (at least one).
text_fit :: proc(s: string, px, max_w: f32, mode: Ui_Font = .Text) -> int {
    it := text_iter(s, px, mode)
    last_space := -1
    for item in text_iter_next(&it) {
        if item.newline { return item.start }
        if item.r == ' ' { last_space = item.start; continue }
        if item.x + item.adv > max_w {
            if last_space > 0 { return last_space }
            return item.start > 0 ? item.start : item.end
        }
    }
    return len(s)
}

// Greedy word wrap into lines no wider than max_w px, by codepoint: breaks
// at spaces, a word wider than the line breaks between letters, and the
// text's own line breaks are kept. The lines borrow from text.
text_wrap :: proc(text: string, px, max_w: f32, mode: Ui_Font = .Text, allocator := context.temp_allocator) -> []string {
    out := make([dynamic]string, allocator)
    rest := text
    for para in strings.split_lines_iterator(&rest) {
        start := 0
        if len(para) == 0 { append(&out, ""); continue }
        for start < len(para) {
            n := text_fit(para[start:], px, max_w, mode)
            if start + n >= len(para) { append(&out, para[start:]); break }
            append(&out, strings.trim_right_space(para[start:start + n]))
            start += n
            for start < len(para) && para[start] == ' ' { start += 1 }
        }
    }
    return out[:]
}

// Glyph bitmap box of a TTF glyph at line height px: offset from (pen x,
// line top) and size, with a one pixel margin (0 size: no outline).
text_ttf_glyph_box :: proc(slot: u8, g, px: int) -> (ox, oy, w, h: i32) {
    f := text_font(slot)
    if f == nil { return }
    if g == 0 { return text_box_rect(f, px) }
    segs := make([dynamic]Ttf_Seg, context.temp_allocator)
    ttf_glyph_segments(f, g, text_ttf_scale(f, f32(px)), {0, text_baseline(f32(px))}, &segs)
    if len(segs) == 0 { return }
    lo, hi := [2]f32{1e9, 1e9}, [2]f32{-1e9, -1e9}
    for s in segs { lo = {min(lo.x, s.a.x, s.b.x), min(lo.y, s.a.y, s.b.y)}; hi = {max(hi.x, s.a.x, s.b.x), max(hi.y, s.a.y, s.b.y)} }
    // a damaged glyph far off its line is not baked (it would fill the atlas)
    lim := f32(px) * 4
    if lo.x < -lim || lo.y < -lim || hi.x > lim || hi.y > lim { return }
    x0, y0 := i32(floor_f(lo.x)) - 1, i32(floor_f(lo.y)) - 1
    x1, y1 := i32(ceil_f(hi.x)) + 1, i32(ceil_f(hi.y)) + 1
    return x0, y0, x1 - x0, y1 - y0
}

// The replacement box: an outlined rectangle the size of a capital.
@(private = "file")
text_box_rect :: proc(f: ^Ttf_Font, px: int) -> (ox, oy, w, h: i32) {
    k := text_ttf_scale(f, f32(px))
    cap := f.cap_height * k
    bw := i32(max(cap * 0.62, 3))
    bh := i32(max(cap, 4))
    base := i32(text_baseline(f32(px)))
    return i32(max(f32(px) * 0.06, 1)), base - bh, bw, bh
}

@(private = "file")
floor_f :: proc "contextless" (v: f32) -> f32 { i := f32(int(v)); return i > v ? i - 1 : i }
@(private = "file")
ceil_f :: proc "contextless" (v: f32) -> f32 { i := f32(int(v)); return i < v ? i + 1 : i }

// Rasterizes a TTF glyph into its box (text_ttf_glyph_box), coverage 0..255.
text_ttf_bake_glyph :: proc(slot: u8, g, px: int, dst: []u8, stride: int) {
    f := text_font(slot)
    if f == nil { return }
    ox, oy, w, h := text_ttf_glyph_box(slot, g, px)
    if w <= 0 || h <= 0 { return }
    if g == 0 { // the box: a one or two pixel outline
        t := int(max(f32(px) / 14, 1))
        for j in 0 ..< int(h) {
            for i in 0 ..< int(w) {
                edge := i < t || j < t || i >= int(w) - t || j >= int(h) - t
                dst[j * stride + i] = edge ? 255 : 0
            }
        }
        return
    }
    segs := make([dynamic]Ttf_Seg, context.temp_allocator)
    ttf_glyph_segments(f, g, text_ttf_scale(f, f32(px)), {-f32(ox), text_baseline(f32(px)) - f32(oy)}, &segs)
    ttf_rasterize(segs[:], int(w), int(h), dst, stride)
}
