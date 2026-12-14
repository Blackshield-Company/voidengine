package voidengine

// ============================================================================
// ui_font: the HUD font (Ui_Font.Sans, the default for ui_text_scaled and the
// other ui_hud helpers). Glyphs come from ui_font_sans.odin (centreline paths,
// drawn for the engine); this file flattens them once, bakes anti-aliased
// coverage bitmaps at exact pixel sizes (stroke distance, so every size is
// rasterized fresh rather than scaled) and keeps them in one shared atlas.
//
// The draw list stays renderer agnostic: a glyph is a Ui_Cmd with `glyph` set
// (font glyph index + 1) and `glyph_px` (the size in UI pixels). ui_draw_sdl
// and gl3d_ui look the glyph up in the atlas at the size they render at
// (SDL: times the renderer's scale, so logical-size games get crisp text), so
// text stays sharp at any HUD scale. The old stroke font stays available:
// set `ui.hud_font = .Stroke`, or call ui_text.
//
//   ve.ui_text_scaled(&ui, 24, 24, "Objective: reach the gate", ve.UI_HUD_INK, 2, ve.UI_HUD_SHADOW)
//   w := ve.ui_font_text_width("Score 1200", 24)        // px at size 24
// ============================================================================

import "core:math"
import "core:sync"

Ui_Font :: enum u8 {
    Sans,   // the engine's HUD font (default); runes it lacks come from the TrueType chain (text.odin)
    Stroke, // the built-in stroke font (vendor:stb/easy_font), as ui_text draws (ASCII only)
    Text,   // TrueType first: the primary font, the bundled font, then the HUD sans (text.odin)
}

UI_FONT_LINE   :: f32(17)   // units per line: a size of N px is a line N px high
UI_FONT_ASC    :: f32(13)   // line top to baseline, units
UI_FONT_STROKE :: f32(1.5)  // stroke width, units
UI_FONT_TRACK  :: f32(3.0)  // space between glyph bodies, units
UI_FONT_DOT    :: f32(0.3)  // extra radius of dots, units

// Neutral HUD colours: light ink with a dark drop shadow.
UI_HUD_INK    :: Ui_Color{236, 238, 242, 255}
UI_HUD_SHADOW :: Ui_Color{0, 0, 0, 170}

UI_FONT_MIN_PX :: 6
UI_FONT_MAX_PX :: 160

Ui_Font_Seg :: struct {
    a, b:  [2]f32,
    extra: f32, // added radius (dots)
}

Ui_Font_Glyph :: struct {
    r:          rune,
    adv:        f32, // pen advance, units
    first, n:   int, // segments
    lo, hi:     [2]f32, // centreline bounds, units (pen-relative, track offset included)
}

// A baked glyph: where its bitmap is in the atlas and where it sits relative
// to the pen (x) and the line top (y), in pixels of the baked size.
Ui_Font_Atlas_Entry :: struct {
    key:          u32,
    x, y, w, h:   i32,
    ox, oy:       i32,
}

UI_FONT_ATLAS_SIZE :: 1024
UI_FONT_ATLAS_SLOTS :: 4096

Ui_Font_Atlas :: struct {
    pixels:  [UI_FONT_ATLAS_SIZE * UI_FONT_ATLAS_SIZE]u8, // coverage, row-major
    slots:   [UI_FONT_ATLAS_SLOTS]Ui_Font_Atlas_Entry,
    used:    [UI_FONT_ATLAS_SLOTS]u32, // clock of each slot's last lookup (eviction keeps the recent ones)
    clock:   u32,
    evictions: int, // times a full atlas kept its recently used glyphs and dropped the rest
    count:   int,
    shelf_x, shelf_y, shelf_h: i32,
    version: u32, // bumps whenever pixels change (renderers re-upload)
    resets:  int,
}

@(private="file")
UI_FONT_MAX_SEGS :: 8192

@(private="file")
ui_font_state: struct {
    once:   sync.Once,
    glyphs: [len(UI_FONT_SANS)]Ui_Font_Glyph,
    segs:   [UI_FONT_MAX_SEGS]Ui_Font_Seg,
    nsegs:  int,
    ascii:  [128]i16,
    bad:    string, // first glyph that failed to parse (tests)
}

@(private="file")
ui_font_atlas_data: Ui_Font_Atlas

// The shared atlas (renderers read pixels/version; tests inspect it).
ui_font_atlas :: proc() -> ^Ui_Font_Atlas { return &ui_font_atlas_data }

@(private="file")
ui_font_parse_num :: proc(s: string, i: ^int) -> (v: f32, ok: bool) {
    for i^ < len(s) && s[i^] == ' ' { i^ += 1 }
    start := i^
    for i^ < len(s) && (s[i^] == '-' || s[i^] == '.' || (s[i^] >= '0' && s[i^] <= '9')) { i^ += 1 }
    if i^ == start { return 0, false }
    neg := s[start] == '-'
    j := neg ? start + 1 : start
    whole, frac, scale: f64 = 0, 0, 1
    seen_dot := false
    for ; j < i^; j += 1 {
        c := s[j]
        if c == '.' { if seen_dot { return 0, false }; seen_dot = true; continue }
        if c == '-' { return 0, false }
        if seen_dot { scale *= 10; frac = frac * 10 + f64(c - '0') } else { whole = whole * 10 + f64(c - '0') }
    }
    r := whole + frac / scale
    return f32(neg ? -r : r), true
}

@(private="file")
ui_font_add_seg :: proc(a, b: [2]f32, extra: f32 = 0) -> bool {
    st := &ui_font_state
    if st.nsegs >= UI_FONT_MAX_SEGS { return false }
    st.segs[st.nsegs] = {a, b, extra}
    st.nsegs += 1
    return true
}

// Flattens one glyph path into segments (fixed subdivision: deterministic).
@(private="file")
ui_font_flatten :: proc(path: string) -> bool {
    pen: [2]f32
    i := 0
    for {
        for i < len(path) && path[i] == ' ' { i += 1 }
        if i >= len(path) { return true }
        cmd := path[i]
        i += 1
        n := 0
        switch cmd {
        case 'M', 'L', 'D': n = 2
        case 'Q': n = 4
        case 'C': n = 6
        case 'A': n = 6
        case: return false
        }
        v: [6]f32
        for k in 0 ..< n {
            ok: bool
            v[k], ok = ui_font_parse_num(path, &i)
            if !ok { return false }
        }
        switch cmd {
        case 'M': pen = {v[0], v[1]}
        case 'L':
            if !ui_font_add_seg(pen, {v[0], v[1]}) { return false }
            pen = {v[0], v[1]}
        case 'D':
            p := [2]f32{v[0], v[1]}
            if !ui_font_add_seg(p, p, UI_FONT_DOT) { return false }
            pen = p
        case 'Q':
            steps :: 10
            p0, c, p2 := pen, [2]f32{v[0], v[1]}, [2]f32{v[2], v[3]}
            prev := p0
            for s in 1 ..= steps {
                t := f32(s) / steps
                u := 1 - t
                q := u * u * p0 + 2 * u * t * c + t * t * p2
                if !ui_font_add_seg(prev, q) { return false }
                prev = q
            }
            pen = p2
        case 'C':
            steps :: 14
            p0, c1, c2, p3 := pen, [2]f32{v[0], v[1]}, [2]f32{v[2], v[3]}, [2]f32{v[4], v[5]}
            prev := p0
            for s in 1 ..= steps {
                t := f32(s) / steps
                u := 1 - t
                q := u * u * u * p0 + 3 * u * u * t * c1 + 3 * u * t * t * c2 + t * t * t * p3
                if !ui_font_add_seg(prev, q) { return false }
                prev = q
            }
            pen = p3
        case 'A':
            cx, cy, rx, ry, a0, a1 := v[0], v[1], v[2], v[3], v[4], v[5]
            steps := max(6, int(math.ceil(abs(a1 - a0) / 9)))
            point :: proc(cx, cy, rx, ry, deg: f32) -> [2]f32 {
                r := deg * math.PI / 180
                return {cx + rx * math.cos(r), cy + ry * math.sin(r)}
            }
            prev := point(cx, cy, rx, ry, a0)
            for s in 1 ..= steps {
                q := point(cx, cy, rx, ry, a0 + (a1 - a0) * f32(s) / f32(steps))
                if !ui_font_add_seg(prev, q) { return false }
                prev = q
            }
            pen = prev
        }
    }
}

@(private="file")
ui_font_init :: proc() { sync.once_do(&ui_font_state.once, ui_font_build) }

@(private="file")
ui_font_build :: proc() {
    st := &ui_font_state
    for &a in st.ascii { a = -1 }
    for src, gi in UI_FONT_SANS {
        g := &st.glyphs[gi]
        g.r = src.r
        g.adv = src.w + UI_FONT_TRACK
        g.first = st.nsegs
        if !ui_font_flatten(src.path) && len(st.bad) == 0 { st.bad = src.path }
        g.n = st.nsegs - g.first
        off := UI_FONT_TRACK * 0.5
        g.lo, g.hi = {1e9, 1e9}, {-1e9, -1e9}
        for s in st.segs[g.first:][:g.n] {
            for p in ([2][2]f32{s.a, s.b}) {
                q := [2]f32{p.x + off, p.y}
                g.lo = {min(g.lo.x, q.x - s.extra), min(g.lo.y, q.y - s.extra)}
                g.hi = {max(g.hi.x, q.x + s.extra), max(g.hi.y, q.y + s.extra)}
            }
        }
        if g.n == 0 { g.lo, g.hi = {}, {} }
        if src.r < 128 { st.ascii[src.r] = i16(gi) }
    }
}

// Number of glyphs in the HUD font.
ui_font_glyph_count :: proc() -> int { return len(UI_FONT_SANS) }

// Glyph index for a rune: unknown runes map to '?'.
ui_font_glyph_index :: proc(r: rune) -> int {
    ui_font_init()
    st := &ui_font_state
    if r >= 0 && r < 128 && st.ascii[r] >= 0 { return int(st.ascii[r]) }
    if r >= 128 { for g, i in st.glyphs { if g.r == r { return i } } }
    return int(st.ascii['?'])
}

// True when the font draws this rune itself (not as '?').
ui_font_has_rune :: proc(r: rune) -> bool {
    ui_font_init()
    for g in ui_font_state.glyphs { if g.r == r { return true } }
    return false
}

ui_font_glyph_info :: proc(g: int) -> Ui_Font_Glyph {
    ui_font_init()
    return ui_font_state.glyphs[g]
}

// Path that failed to parse, "" when the whole font is fine.
ui_font_parse_error :: proc() -> string { ui_font_init(); return ui_font_state.bad }

// Advance of a glyph at a pixel size (px = line height).
ui_font_advance :: proc(g: int, px: f32) -> f32 {
    ui_font_init()
    return ui_font_state.glyphs[g].adv * px / UI_FONT_LINE
}

// Width of a text at a pixel size: the widest line, in px. UTF-8 is
// decoded; a rune the sans lacks is measured in the font that draws it.
ui_font_text_width :: proc(text: string, px: f32, mode: Ui_Font = .Sans) -> f32 {
    ui_font_init()
    return text_width(text, px, mode == .Text ? .Text : .Sans)
}

// Bitmap box of a glyph baked at `px`: offset from (pen x, line top) and size.
ui_font_glyph_box :: proc(g, px: int) -> (ox, oy, w, h: i32) {
    ui_font_init()
    gl := ui_font_state.glyphs[g]
    if gl.n == 0 { return 0, 0, 0, 0 }
    k := f32(px) / UI_FONT_LINE
    hw := max(UI_FONT_STROKE * k * 0.5, 0.55)
    base := math.round(UI_FONT_ASC * k)
    x0 := i32(math.floor(gl.lo.x * k - hw)) - 1
    x1 := i32(math.ceil(gl.hi.x * k + hw)) + 1
    y0 := i32(math.floor(base - gl.hi.y * k - hw)) - 1
    y1 := i32(math.ceil(base - gl.lo.y * k + hw)) + 1
    return x0, y0, x1 - x0, y1 - y0
}

// Rasterizes glyph `g` at pixel size `px` into dst (row stride `stride`),
// coverage 0..255. The box is ui_font_glyph_box's; deterministic.
ui_font_bake_glyph :: proc(g, px: int, dst: []u8, stride: int) {
    ui_font_init()
    st := &ui_font_state
    gl := st.glyphs[g]
    ox, oy, w, h := ui_font_glyph_box(g, px)
    if w == 0 { return }
    k := f32(px) / UI_FONT_LINE
    hw := max(UI_FONT_STROKE * k * 0.5, 0.55)
    base := math.round(UI_FONT_ASC * k)
    off := UI_FONT_TRACK * 0.5
    segs := st.segs[gl.first:][:gl.n]
    for j in 0 ..< int(h) {
        py := f32(oy) + f32(j) + 0.5
        uy := (base - py) / k
        for i in 0 ..< int(w) {
            ux := (f32(ox) + f32(i) + 0.5) / k - off
            best := f32(1e9)
            for s in segs {
                d := ui_font_seg_dist({ux, uy}, s.a, s.b) - s.extra
                best = min(best, d)
            }
            cov := hw + 0.5 - best * k
            cov = cov < 0 ? 0 : (cov > 1 ? 1 : cov)
            dst[j * stride + i] = u8(cov * 255 + 0.5)
        }
    }
}

@(private="file")
ui_font_seg_dist :: proc "contextless" (p, a, b: [2]f32) -> f32 {
    ab := b - a
    ap := p - a
    l2 := ab.x * ab.x + ab.y * ab.y
    t: f32 = 0
    if l2 > 1e-12 { t = (ap.x * ab.x + ap.y * ab.y) / l2; t = t < 0 ? 0 : (t > 1 ? 1 : t) }
    q := ap - ab * t
    return math.sqrt(q.x * q.x + q.y * q.y)
}

// Empties the atlas (every glyph is baked again on use).
ui_font_atlas_reset :: proc() {
    a := &ui_font_atlas_data
    a.slots = {}
    a.used = {}
    a.count = 0
    a.shelf_x, a.shelf_y, a.shelf_h = 0, 0, 0
    a.pixels = {}
    a.version += 1
    a.resets += 1
}

// The atlas entry of glyph `g` at `px` pixels of a font (0: the HUD sans,
// else a TrueType slot of text.odin), baking it on first use. ok = false for
// an empty glyph (space). When the atlas is full the least recently used
// glyphs go: the ones looked up most recently are baked again into the
// emptied atlas (up to half of it), the rest are dropped. Entries returned
// before that are invalid (`resets` tells), as with a plain reset.
ui_font_atlas_glyph :: proc(g, px: int, font: u8 = 0) -> (e: Ui_Font_Atlas_Entry, ok: bool) {
    p := max(UI_FONT_MIN_PX, min(px, UI_FONT_MAX_PX))
    a := &ui_font_atlas_data
    if g < 0 || g > 0xFFFE { return {}, false }
    key := u32(g + 1) | u32(p) << 16 | u32(font) << 24
    a.clock += 1
    slot := ui_font_atlas_find(key)
    if a.slots[slot].key == key {
        a.used[slot] = a.clock
        return a.slots[slot], a.slots[slot].w > 0
    }
    return ui_font_atlas_insert(key, g, p, font, true)
}

@(private="file")
ui_font_atlas_find :: proc(key: u32) -> int {
    a := &ui_font_atlas_data
    slot := int((key * 2654435761) >> 20) % UI_FONT_ATLAS_SLOTS
    for a.slots[slot].key != 0 && a.slots[slot].key != key { slot = (slot + 1) % UI_FONT_ATLAS_SLOTS }
    return slot
}

@(private="file")
ui_font_glyph_box_of :: proc(g, p: int, font: u8) -> (ox, oy, w, h: i32) {
    if font == 0 { return ui_font_glyph_box(g, p) }
    return text_ttf_glyph_box(font, g, p)
}

@(private="file")
ui_font_atlas_insert :: proc(key: u32, g, p: int, font: u8, may_evict: bool) -> (e: Ui_Font_Atlas_Entry, ok: bool) {
    a := &ui_font_atlas_data
    ox, oy, w, h := ui_font_glyph_box_of(g, p, font)
    if w > 0 {
        full := a.count >= UI_FONT_ATLAS_SLOTS * 3 / 4
        if !full && a.shelf_x + w + 1 > UI_FONT_ATLAS_SIZE { a.shelf_x = 0; a.shelf_y += a.shelf_h + 1; a.shelf_h = 0 }
        if full || a.shelf_y + h > UI_FONT_ATLAS_SIZE || w + 1 > UI_FONT_ATLAS_SIZE {
            if a.count == 0 || !may_evict { return {}, false } // larger than the atlas, or no room while refilling
            ui_font_atlas_evict()
            return ui_font_atlas_insert(key, g, p, font, false)
        }
        e = {key = key, x = a.shelf_x, y = a.shelf_y, w = w, h = h, ox = ox, oy = oy}
        dst := a.pixels[int(e.y) * UI_FONT_ATLAS_SIZE + int(e.x):]
        if font == 0 { ui_font_bake_glyph(g, p, dst, UI_FONT_ATLAS_SIZE) } else { text_ttf_bake_glyph(font, g, p, dst, UI_FONT_ATLAS_SIZE) }
        a.shelf_x += w + 1
        a.shelf_h = max(a.shelf_h, h)
        a.version += 1
    } else {
        e = {key = key}
    }
    slot := ui_font_atlas_find(key)
    a.slots[slot] = e
    a.used[slot] = a.clock
    a.count += 1
    return e, e.w > 0
}

// A full atlas keeps its most recently used glyphs (baked again into the
// emptied atlas, up to half of it) and drops the rest.
@(private="file")
ui_font_atlas_evict :: proc() {
    a := &ui_font_atlas_data
    Keep :: struct { key, used: u32 }
    keep := make([dynamic]Keep, 0, a.count, context.temp_allocator)
    for s, i in a.slots { if s.key != 0 && s.w > 0 { append(&keep, Keep{s.key, a.used[i]}) } }
    // newest first (insertion sort: a few thousand entries, rarely)
    for i in 1 ..< len(keep) {
        k := keep[i]
        j := i
        for j > 0 && keep[j - 1].used < k.used { keep[j] = keep[j - 1]; j -= 1 }
        keep[j] = k
    }
    clock := a.clock
    ui_font_atlas_reset()
    a.evictions += 1
    for k in keep {
        if a.shelf_y > UI_FONT_ATLAS_SIZE / 2 || a.count >= UI_FONT_ATLAS_SLOTS * 3 / 8 { break }
        a.clock = k.used
        g, p, font := int(k.key & 0xFFFF) - 1, int(k.key >> 16 & 0xFF), u8(k.key >> 24)
        if _, ok := ui_font_atlas_insert(k.key, g, p, font, false); !ok { break }
    }
    a.clock = clock
}

// Physical pixel size for a glyph command drawn at a renderer scale.
ui_font_px_at :: proc "contextless" (glyph_px, scale: f32) -> int {
    return int(math.round(glyph_px * scale))
}

// Text in the HUD font at a pixel size (line height `px`), top-left at (x,
// y). UTF-8 is decoded (invalid bytes draw U+FFFD); a rune the first font
// lacks comes from the next font of the chain (text.odin), so nothing draws
// as tofu. mode .Text puts the TrueType fonts first.
ui_font_text :: proc(ui: ^Ui, x, y: f32, text: string, color: Ui_Color, px: f32, mode: Ui_Font = .Sans) {
    it := text_iter(text, px, mode == .Text ? .Text : .Sans)
    line_y := y
    for item in text_iter_next(&it) {
        if item.newline { line_y += px; continue }
        if item.r == ' ' { continue }
        if item.ref.font == 0 && ui_font_state.glyphs[item.ref.glyph].n == 0 { continue }
        rect := Ui_Rect{x + item.x, line_y, max(item.adv, 1), px}
        visible := !ui.clipping || (rect.x < ui.clip.x + ui.clip.w && rect.x + rect.w > ui.clip.x &&
                                    rect.y < ui.clip.y + ui.clip.h && rect.y + rect.h > ui.clip.y)
        if visible { append(&ui.cmds, Ui_Cmd{rect = rect, color = color, glyph = u16(item.ref.glyph + 1), glyph_px = px, font = item.ref.font}) }
    }
}
