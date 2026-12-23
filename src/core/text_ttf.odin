package voidengine

// ============================================================================
// text_ttf: a small TrueType reader and glyph rasterizer written for the
// engine (no C library, so it builds wherever Odin does, the Windows cross
// build included). It reads the tables a left-to-right UI needs: cmap
// (formats 4 and 12), head, hhea, hmtx, maxp, OS/2 (cap height), loca/glyf
// (simple and composite glyphs, quadratic outlines), kerning from `kern`
// (format 0) and from GPOS pair adjustment (lookup type 2, formats 1 and 2,
// also inside extension lookups). Hinting, CFF outlines, variable fonts and
// GSUB shaping are not read (docs/TEXT.md).
//
// Every read is bounds-checked: a damaged or hostile font gives empty glyphs
// and ok = false from ttf_init, never a crash. Rasterization is coverage
// accumulation of the flattened outline (non-zero filling of TrueType's
// consistent winding), deterministic: the same font, glyph and size give the
// same bytes on every machine.
//
//   f: ve.Ttf_Font
//   if ve.ttf_init(&f, data) {
//       g := ve.ttf_glyph_index(&f, 'Ж')
//       adv := ve.ttf_advance(&f, g) * scale // font units -> px
//   }
// ============================================================================

import "core:math"

Ttf_Font :: struct {
    data:         []u8,
    ok:           bool,
    err:          string,
    units_per_em: f32,
    ascent, descent, line_gap: f32, // hhea, font units (descent negative)
    cap_height:   f32,              // OS/2 sCapHeight, else 0.7 em
    num_glyphs:   int,
    loca_long:    bool,
    num_hmetrics: int,
    cmap:         int, // offset of the chosen cmap subtable (0: none)
    cmap_format:  int,
    loca, glyf, hmtx, kern, gpos: int, // table offsets (0: missing)
    glyf_len:     int,
    kern_pairs:   int, // GPOS PairPos subtables found under the kern feature
    gpos_pairs:   [TTF_MAX_PAIR_TABLES]int,
}

TTF_MAX_PAIR_TABLES :: 16

// A point of a flattened outline in pixels (y down), as pairs of segments.
Ttf_Seg :: struct { a, b: [2]f32 }

@(private = "file")
ttf_u8 :: #force_inline proc "contextless" (d: []u8, o: int) -> int {
    if o < 0 || o >= len(d) { return 0 }
    return int(d[o])
}
@(private = "file")
ttf_u16 :: #force_inline proc "contextless" (d: []u8, o: int) -> int {
    if o < 0 || o + 2 > len(d) { return 0 }
    return int(d[o]) << 8 | int(d[o + 1])
}
@(private = "file")
ttf_i16 :: #force_inline proc "contextless" (d: []u8, o: int) -> int {
    return int(i16(u16(ttf_u16(d, o))))
}
@(private = "file")
ttf_u32 :: #force_inline proc "contextless" (d: []u8, o: int) -> int {
    if o < 0 || o + 4 > len(d) { return 0 }
    return int(u32(d[o]) << 24 | u32(d[o + 1]) << 16 | u32(d[o + 2]) << 8 | u32(d[o + 3]))
}

@(private = "file")
ttf_table :: proc "contextless" (d: []u8, tag: string) -> (off, length: int) {
    n := ttf_u16(d, 4)
    for i in 0 ..< n {
        rec := 12 + 16 * i
        if rec + 16 > len(d) { break }
        if d[rec] == tag[0] && d[rec + 1] == tag[1] && d[rec + 2] == tag[2] && d[rec + 3] == tag[3] {
            o, l := ttf_u32(d, rec + 8), ttf_u32(d, rec + 12)
            if o <= 0 || o + l > len(d) { return 0, 0 }
            return o, l
        }
    }
    return 0, 0
}

// Reads the font's tables. The data is borrowed (keep it alive). ok = false
// with f.err set when something the reader needs is missing or out of range.
ttf_init :: proc(f: ^Ttf_Font, data: []u8) -> bool {
    f^ = {data = data}
    d := data
    if len(d) < 12 { f.err = "not a font (too short)"; return false }
    sig := ttf_u32(d, 0)
    if sig != 0x00010000 && sig != 0x74727565 { // 1.0 or 'true'
        f.err = sig == 0x4F54544F ? "CFF outlines (OTTO) are not supported" : "not a TrueType font"
        return false
    }
    head, _ := ttf_table(d, "head")
    hhea, _ := ttf_table(d, "hhea")
    maxp, _ := ttf_table(d, "maxp")
    cmap, _ := ttf_table(d, "cmap")
    f.loca, _ = ttf_table(d, "loca")
    f.glyf, f.glyf_len = ttf_table(d, "glyf")
    f.hmtx, _ = ttf_table(d, "hmtx")
    f.kern, _ = ttf_table(d, "kern")
    f.gpos, _ = ttf_table(d, "GPOS")
    if head == 0 || hhea == 0 || maxp == 0 || cmap == 0 || f.loca == 0 || f.glyf == 0 || f.hmtx == 0 {
        f.err = "missing a required table (head, hhea, maxp, cmap, loca, glyf, hmtx)"
        return false
    }
    f.units_per_em = f32(ttf_u16(d, head + 18))
    if f.units_per_em <= 0 { f.err = "bad unitsPerEm"; return false }
    f.loca_long = ttf_i16(d, head + 50) != 0
    f.ascent = f32(ttf_i16(d, hhea + 4))
    f.descent = f32(ttf_i16(d, hhea + 6))
    f.line_gap = f32(ttf_i16(d, hhea + 8))
    f.num_hmetrics = ttf_u16(d, hhea + 34)
    f.num_glyphs = ttf_u16(d, maxp + 4)
    if f.num_hmetrics == 0 || f.num_glyphs == 0 { f.err = "no glyphs"; return false }
    f.cap_height = 0.7 * f.units_per_em
    if os2, l := ttf_table(d, "OS/2"); os2 != 0 && l >= 90 && ttf_u16(d, os2) >= 2 {
        if ch := ttf_i16(d, os2 + 88); ch > 0 { f.cap_height = f32(ch) }
    }
    // cmap: prefer a full-repertoire format 12, else a BMP format 4
    best, best_rank := 0, 0
    for i in 0 ..< ttf_u16(d, cmap + 2) {
        rec := cmap + 4 + 8 * i
        pid, eid, off := ttf_u16(d, rec), ttf_u16(d, rec + 2), ttf_u32(d, rec + 4)
        sub := cmap + off
        fmt := ttf_u16(d, sub)
        rank := 0
        unicode := pid == 0 || (pid == 3 && (eid == 1 || eid == 10))
        if unicode && fmt == 12 { rank = 2 }
        if unicode && fmt == 4 { rank = 1 }
        if rank > best_rank { best, best_rank = sub, rank }
    }
    if best == 0 { f.err = "no Unicode cmap (format 4 or 12)"; return false }
    f.cmap, f.cmap_format = best, ttf_u16(d, best)
    ttf_find_gpos_pairs(f)
    f.ok = true
    return true
}

// Glyph index of a codepoint; 0 (.notdef) when the font has none.
ttf_glyph_index :: proc "contextless" (f: ^Ttf_Font, r: rune) -> int {
    if !f.ok || r < 0 { return 0 }
    d := f.data
    c := int(r)
    switch f.cmap_format {
    case 12:
        n := ttf_u32(d, f.cmap + 12)
        lo, hi := 0, n - 1
        for lo <= hi { // groups are sorted by start code
            mid := (lo + hi) / 2
            g := f.cmap + 16 + 12 * mid
            start, end := ttf_u32(d, g), ttf_u32(d, g + 4)
            if c < start { hi = mid - 1 } else if c > end { lo = mid + 1 } else {
                gi := ttf_u32(d, g + 8) + c - start
                return gi < f.num_glyphs ? gi : 0
            }
        }
    case 4:
        if c > 0xFFFF { return 0 }
        segx2 := ttf_u16(d, f.cmap + 6)
        ends := f.cmap + 14
        starts := ends + segx2 + 2
        deltas := starts + segx2
        ranges := deltas + segx2
        lo, hi := 0, segx2 / 2 - 1
        for lo <= hi {
            mid := (lo + hi) / 2
            end := ttf_u16(d, ends + 2 * mid)
            start := ttf_u16(d, starts + 2 * mid)
            if c > end { lo = mid + 1; continue }
            if c < start { hi = mid - 1; continue }
            ro := ttf_u16(d, ranges + 2 * mid)
            delta := ttf_u16(d, deltas + 2 * mid)
            gi: int
            if ro == 0 {
                gi = (c + delta) & 0xFFFF
            } else {
                at := ranges + 2 * mid + ro + 2 * (c - start)
                gi = ttf_u16(d, at)
                if gi != 0 { gi = (gi + delta) & 0xFFFF }
            }
            return gi < f.num_glyphs ? gi : 0
        }
    }
    return 0
}

// Advance width of a glyph, font units.
ttf_advance :: proc "contextless" (f: ^Ttf_Font, g: int) -> f32 {
    if !f.ok || g < 0 || g >= f.num_glyphs { return 0 }
    i := min(g, f.num_hmetrics - 1)
    return f32(ttf_u16(f.data, f.hmtx + 4 * i))
}

@(private = "file")
ttf_glyph_range :: proc "contextless" (f: ^Ttf_Font, g: int) -> (off, length: int) {
    if g < 0 || g >= f.num_glyphs { return 0, 0 }
    a, b: int
    if f.loca_long {
        a, b = ttf_u32(f.data, f.loca + 4 * g), ttf_u32(f.data, f.loca + 4 * g + 4)
    } else {
        a, b = 2 * ttf_u16(f.data, f.loca + 2 * g), 2 * ttf_u16(f.data, f.loca + 2 * g + 2)
    }
    if b <= a || b > f.glyf_len { return 0, 0 }
    return f.glyf + a, b - a
}

// True when the glyph has an outline (space and missing glyphs have none).
ttf_glyph_has_outline :: proc "contextless" (f: ^Ttf_Font, g: int) -> bool {
    _, l := ttf_glyph_range(f, g)
    return l > 0
}

// Kerning between two glyphs, font units (negative pulls them together):
// GPOS pair adjustment when the font has it, else the `kern` table.
ttf_kern :: proc "contextless" (f: ^Ttf_Font, a, b: int) -> f32 {
    if !f.ok { return 0 }
    if f.kern_pairs > 0 {
        for i in 0 ..< f.kern_pairs {
            if v, found := ttf_gpos_pair(f, f.gpos_pairs[i], a, b); found { return f32(v) }
        }
        return 0
    }
    if f.kern == 0 { return 0 }
    d := f.data
    // kern version 0, first subtable format 0 (horizontal)
    if ttf_u16(d, f.kern) != 0 || ttf_u16(d, f.kern + 2) == 0 { return 0 }
    sub := f.kern + 4
    cov := ttf_u16(d, sub + 4)
    if cov & 1 == 0 || cov >> 8 != 0 { return 0 }
    n := ttf_u16(d, sub + 6)
    key := a << 16 | b
    lo, hi := 0, n - 1
    for lo <= hi {
        mid := (lo + hi) / 2
        p := sub + 14 + 6 * mid
        k := ttf_u16(d, p) << 16 | ttf_u16(d, p + 2)
        if k < key { lo = mid + 1 } else if k > key { hi = mid - 1 } else { return f32(ttf_i16(d, p + 4)) }
    }
    return 0
}

// The PairPos subtables of the lookups under the GPOS `kern` feature.
@(private = "file")
ttf_find_gpos_pairs :: proc "contextless" (f: ^Ttf_Font) {
    if f.gpos == 0 { return }
    d := f.data
    g := f.gpos
    features := g + ttf_u16(d, g + 6)
    lookups := g + ttf_u16(d, g + 8)
    for i in 0 ..< ttf_u16(d, features) {
        rec := features + 2 + 6 * i
        if !(ttf_u8(d, rec) == 'k' && ttf_u8(d, rec + 1) == 'e' && ttf_u8(d, rec + 2) == 'r' && ttf_u8(d, rec + 3) == 'n') { continue }
        feat := features + ttf_u16(d, rec + 4)
        for j in 0 ..< ttf_u16(d, feat + 2) {
            li := ttf_u16(d, feat + 4 + 2 * j)
            lk := lookups + ttf_u16(d, lookups + 2 + 2 * li)
            kind := ttf_u16(d, lk)
            for s in 0 ..< ttf_u16(d, lk + 4) {
                sub := lk + ttf_u16(d, lk + 6 + 2 * s)
                if kind == 9 { // extension: the real type and a 32-bit offset
                    if ttf_u16(d, sub + 2) != 2 { continue }
                    sub += ttf_u32(d, sub + 4)
                } else if kind != 2 { continue }
                dup := false
                for k in 0 ..< f.kern_pairs { if f.gpos_pairs[k] == sub { dup = true } }
                if !dup && f.kern_pairs < TTF_MAX_PAIR_TABLES {
                    f.gpos_pairs[f.kern_pairs] = sub
                    f.kern_pairs += 1
                }
            }
        }
    }
}

@(private = "file")
ttf_coverage :: proc "contextless" (d: []u8, cov: int, g: int) -> int {
    switch ttf_u16(d, cov) {
    case 1:
        n := ttf_u16(d, cov + 2)
        lo, hi := 0, n - 1
        for lo <= hi {
            mid := (lo + hi) / 2
            v := ttf_u16(d, cov + 4 + 2 * mid)
            if v < g { lo = mid + 1 } else if v > g { hi = mid - 1 } else { return mid }
        }
    case 2:
        n := ttf_u16(d, cov + 2)
        lo, hi := 0, n - 1
        for lo <= hi {
            mid := (lo + hi) / 2
            r := cov + 4 + 6 * mid
            start, end := ttf_u16(d, r), ttf_u16(d, r + 2)
            if g < start { hi = mid - 1 } else if g > end { lo = mid + 1 } else { return ttf_u16(d, r + 4) + g - start }
        }
    }
    return -1
}

@(private = "file")
ttf_class :: proc "contextless" (d: []u8, cd: int, g: int) -> int {
    switch ttf_u16(d, cd) {
    case 1:
        start := ttf_u16(d, cd + 2)
        n := ttf_u16(d, cd + 4)
        if g >= start && g < start + n { return ttf_u16(d, cd + 6 + 2 * (g - start)) }
    case 2:
        n := ttf_u16(d, cd + 2)
        lo, hi := 0, n - 1
        for lo <= hi {
            mid := (lo + hi) / 2
            r := cd + 4 + 6 * mid
            start, end := ttf_u16(d, r), ttf_u16(d, r + 2)
            if g < start { hi = mid - 1 } else if g > end { lo = mid + 1 } else { return ttf_u16(d, r + 4) }
        }
    }
    return 0
}

@(private = "file")
ttf_value_size :: proc "contextless" (fmt: int) -> int {
    n := 0
    for b in 0 ..< 8 { if fmt & (1 << uint(b)) != 0 { n += 2 } }
    return n
}

// XAdvance of the first glyph's value record (font units), when present.
@(private = "file")
ttf_value_xadv :: proc "contextless" (d: []u8, rec, fmt: int) -> int {
    if fmt & 4 == 0 { return 0 }
    o := rec
    if fmt & 1 != 0 { o += 2 }
    if fmt & 2 != 0 { o += 2 }
    return ttf_i16(d, o)
}

@(private = "file")
ttf_gpos_pair :: proc "contextless" (f: ^Ttf_Font, sub, a, b: int) -> (v: int, found: bool) {
    d := f.data
    format := ttf_u16(d, sub)
    ci := ttf_coverage(d, sub + ttf_u16(d, sub + 2), a)
    if ci < 0 { return 0, false }
    vf1, vf2 := ttf_u16(d, sub + 4), ttf_u16(d, sub + 6)
    s1, s2 := ttf_value_size(vf1), ttf_value_size(vf2)
    switch format {
    case 1:
        if ci >= ttf_u16(d, sub + 8) { return 0, false }
        set := sub + ttf_u16(d, sub + 10 + 2 * ci)
        n := ttf_u16(d, set)
        rec := 2 + s1 + s2
        lo, hi := 0, n - 1
        for lo <= hi {
            mid := (lo + hi) / 2
            p := set + 2 + rec * mid
            g2 := ttf_u16(d, p)
            if g2 < b { lo = mid + 1 } else if g2 > b { hi = mid - 1 } else { return ttf_value_xadv(d, p + 2, vf1), true }
        }
    case 2:
        c1 := ttf_class(d, sub + ttf_u16(d, sub + 8), a)
        c2 := ttf_class(d, sub + ttf_u16(d, sub + 10), b)
        n1, n2 := ttf_u16(d, sub + 12), ttf_u16(d, sub + 14)
        if c1 >= n1 || c2 >= n2 { return 0, false }
        p := sub + 16 + (c1 * n2 + c2) * (s1 + s2)
        return ttf_value_xadv(d, p, vf1), true
    }
    return 0, false
}

// ---------------------------------------------------------------------------
// Outlines
// ---------------------------------------------------------------------------

// The glyph's outline as line segments in pixels: font units times `scale`,
// y flipped (y down), shifted by `shift` (px). Quadratic curves are split
// into a fixed number of pieces from their size, so the result is
// deterministic. Composite glyphs recurse (depth-limited).
ttf_glyph_segments :: proc(f: ^Ttf_Font, g: int, scale: f32, shift: [2]f32, out: ^[dynamic]Ttf_Seg) {
    m := [6]f32{1, 0, 0, 1, 0, 0}
    ttf_glyph_segments_x(f, g, scale, shift, m, out, 0)
}

@(private = "file")
ttf_glyph_segments_x :: proc(f: ^Ttf_Font, g: int, scale: f32, shift: [2]f32, m: [6]f32, out: ^[dynamic]Ttf_Seg, depth: int) {
    if depth > 8 { return }
    d := f.data
    off, length := ttf_glyph_range(f, g)
    if length < 10 { return }
    end := off + length
    nc := ttf_i16(d, off)
    xf :: proc "contextless" (m: [6]f32, scale: f32, shift: [2]f32, p: [2]f32) -> [2]f32 {
        x := m[0] * p.x + m[2] * p.y + m[4]
        y := m[1] * p.x + m[3] * p.y + m[5]
        return {x * scale + shift.x, -y * scale + shift.y}
    }
    if nc < 0 { // composite
        p := off + 10
        for {
            if p + 4 > end { return }
            flags := ttf_u16(d, p)
            sub := ttf_u16(d, p + 2)
            p += 4
            dx, dy: f32
            if flags & 1 != 0 { dx, dy = f32(ttf_i16(d, p)), f32(ttf_i16(d, p + 2)); p += 4 } else {
                dx, dy = f32(i8(u8(ttf_u8(d, p)))), f32(i8(u8(ttf_u8(d, p + 1)))); p += 2
            }
            if flags & 2 == 0 { dx, dy = 0, 0 } // point matching: not supported, placed at the origin
            a, b, c, e: f32 = 1, 0, 0, 1
            F2 :: proc "contextless" (d: []u8, o: int) -> f32 { return f32(ttf_i16(d, o)) / 16384 }
            if flags & 0x8 != 0 { a = F2(d, p); e = a; p += 2 } else if flags & 0x40 != 0 { a = F2(d, p); e = F2(d, p + 2); p += 4 } else if flags & 0x80 != 0 {
                a, b, c, e = F2(d, p), F2(d, p + 2), F2(d, p + 4), F2(d, p + 6); p += 8
            }
            // child transform, then this glyph's
            cm := [6]f32{
                m[0] * a + m[2] * b, m[1] * a + m[3] * b,
                m[0] * c + m[2] * e, m[1] * c + m[3] * e,
                m[0] * dx + m[2] * dy + m[4], m[1] * dx + m[3] * dy + m[5],
            }
            ttf_glyph_segments_x(f, sub, scale, shift, cm, out, depth + 1)
            if flags & 0x20 == 0 { return }
        }
    }
    if nc == 0 { return }
    ends := off + 10
    npts := ttf_u16(d, ends + 2 * (nc - 1)) + 1
    if npts > 4096 { return }
    ins := ttf_u16(d, ends + 2 * nc)
    p := ends + 2 * nc + 2 + ins
    Pt :: struct { p: [2]f32, on: bool }
    pts := make([]Pt, npts, context.temp_allocator)
    flags := make([]u8, npts, context.temp_allocator)
    if len(pts) != npts || len(flags) != npts { return } // out of memory: an empty glyph
    for i := 0; i < npts; {
        if p >= end { return }
        fl := u8(ttf_u8(d, p)); p += 1
        flags[i] = fl
        i += 1
        if fl & 8 != 0 {
            rep := ttf_u8(d, p); p += 1
            for _ in 0 ..< rep { if i < npts { flags[i] = fl; i += 1 } }
        }
    }
    x := 0
    for i in 0 ..< npts {
        fl := flags[i]
        if fl & 2 != 0 { v := ttf_u8(d, p); p += 1; x += fl & 16 != 0 ? v : -v } else if fl & 16 == 0 { x += ttf_i16(d, p); p += 2 }
        pts[i].p.x = f32(x)
        pts[i].on = fl & 1 != 0
    }
    y := 0
    for i in 0 ..< npts {
        fl := flags[i]
        if fl & 4 != 0 { v := ttf_u8(d, p); p += 1; y += fl & 32 != 0 ? v : -v } else if fl & 32 == 0 { y += ttf_i16(d, p); p += 2 }
        pts[i].p.y = f32(y)
    }
    if p > end { return }
    for i in 0 ..< npts { pts[i].p = xf(m, scale, shift, pts[i].p) }
    line :: proc(out: ^[dynamic]Ttf_Seg, a, b: [2]f32) { if a != b { append(out, Ttf_Seg{a, b}) } }
    quad :: proc(out: ^[dynamic]Ttf_Seg, a, c, b: [2]f32) {
        dev := a - 2 * c + b
        n := 1 + int(math.sqrt(math.sqrt(dev.x * dev.x + dev.y * dev.y) * 2))
        n = min(n, 16)
        prev := a
        for s in 1 ..= n {
            t := f32(s) / f32(n)
            u := 1 - t
            q := u * u * a + 2 * u * t * c + t * t * b
            line(out, prev, q)
            prev = q
        }
    }
    first := 0
    for ci in 0 ..< nc {
        last := ttf_u16(d, ends + 2 * ci)
        if last < first || last >= npts { return }
        n := last - first + 1
        // start on an on-curve point (or the midpoint of two off points)
        start: [2]f32
        si := -1
        for k in 0 ..< n { if pts[first + k].on { si = k; break } }
        if si < 0 {
            start = (pts[first].p + pts[first + 1 % n].p) * 0.5
            si = 0
        } else {
            start = pts[first + si].p
        }
        cur := start
        ctrl: [2]f32
        has_ctrl := false
        for k in 1 ..= n {
            pt := pts[first + (si + k) % n]
            if pt.on {
                if has_ctrl { quad(out, cur, ctrl, pt.p) } else { line(out, cur, pt.p) }
                cur = pt.p
                has_ctrl = false
            } else {
                if has_ctrl {
                    mid := (ctrl + pt.p) * 0.5
                    quad(out, cur, ctrl, mid)
                    cur = mid
                }
                ctrl = pt.p
                has_ctrl = true
            }
        }
        if has_ctrl { quad(out, cur, ctrl, start) } else { line(out, cur, start) }
        first = last + 1
    }
}

// Coverage (0..255) of a closed outline into a w x h bitmap (row stride
// `stride`): signed-area accumulation per pixel, then a running sum.
ttf_rasterize :: proc(segs: []Ttf_Seg, w, h: int, dst: []u8, stride: int) {
    if w <= 0 || h <= 0 || stride < w || (h - 1) * stride + w > len(dst) { return }
    acc := make([]f32, w * h + 2, context.temp_allocator)
    if len(acc) != w * h + 2 { return } // out of memory: dst stays as it is
    add :: #force_inline proc "contextless" (acc: []f32, i: int, v: f32) { if i >= 0 && i < len(acc) { acc[i] += v } }
    for s in segs {
        p0, p1 := s.a, s.b
        if p0.y == p1.y { continue }
        dir := f32(1)
        if p0.y > p1.y { dir = -1; p0, p1 = p1, p0 }
        dxdy := (p1.x - p0.x) / (p1.y - p0.y)
        x := p0.x
        if p0.y < 0 { x -= p0.y * dxdy }
        ys := max(int(math.floor(max(p0.y, 0))), 0)
        ye := min(int(math.ceil(p1.y)), h)
        for yi in ys ..< ye {
            ls := yi * w
            dy := min(f32(yi + 1), p1.y) - max(f32(yi), p0.y)
            xnext := x + dxdy * dy
            dd := dy * dir
            x0, x1 := x, xnext
            if x0 > x1 { x0, x1 = x1, x0 }
            x0 = clamp(x0, 0, f32(w) - 0.001)
            x1 = clamp(x1, 0, f32(w) - 0.001)
            x0f := math.floor(x0)
            x0i := int(x0f)
            x1c := math.ceil(x1)
            x1i := int(x1c)
            if x1i <= x0i + 1 {
                xmf := 0.5 * (x0 + x1) - x0f
                add(acc, ls + x0i, dd - dd * xmf)
                add(acc, ls + x0i + 1, dd * xmf)
            } else {
                sl := 1 / (x1 - x0)
                xf0 := x0 - x0f
                a0 := 0.5 * sl * (1 - xf0) * (1 - xf0)
                xf1 := x1 - x1c + 1
                am := 0.5 * sl * xf1 * xf1
                add(acc, ls + x0i, dd * a0)
                if x1i == x0i + 2 {
                    add(acc, ls + x0i + 1, dd * (1 - a0 - am))
                } else {
                    a1 := sl * (1.5 - xf0)
                    add(acc, ls + x0i + 1, dd * (a1 - a0))
                    for xi in x0i + 2 ..< x1i - 1 { add(acc, ls + xi, dd * sl) }
                    a2 := a1 + f32(x1i - x0i - 3) * sl
                    add(acc, ls + x1i - 1, dd * (1 - a2 - am))
                }
                add(acc, ls + x1i, dd * am)
            }
            x = xnext
        }
    }
    sum: f32
    for j in 0 ..< h {
        for i in 0 ..< w {
            sum += acc[j * w + i]
            c := min(abs(sum), 1)
            dst[j * stride + i] = u8(c * 255 + 0.5)
        }
    }
}
