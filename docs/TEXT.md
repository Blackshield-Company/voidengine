# Text: Unicode UI text (TXT)

`src/core/text.odin`, `src/core/text_ttf.odin`, `src/core/text_compose.odin`, `src/core/game_text.odin`,
`src/core/fonts/`. Genre Phase 1. It extends the existing HUD text (ui_font.odin, ui_font_sans.odin, one glyph
atlas, one draw list) rather than adding a second text system.

## What it does

- **UTF-8 everywhere text is drawn.** `text_decode` turns an invalid or truncated sequence into U+FFFD (one per
  bad byte, never a crash); `ui_safe_text` (the old ASCII path) maps each codepoint, not each byte, to one `?`.
- **Measure and wrap by codepoint.** `text_width`, `text_fit` (bytes that fit), `text_wrap` (lines at spaces,
  long words split between codepoints), `text_rune_count`; `text_iter` lays text out glyph by glyph without
  allocating.
- **Kerning** between consecutive TrueType glyphs (GPOS pair adjustment formats 1 and 2, else the `kern` table).
- **Combining marks by precomposition.** A base letter followed by a combining mark is drawn as its
  precomposed letter when the font has one (e + U+0301 -> é, И + U+0306 -> Й; a 572-entry table from the
  Unicode canonical compositions for Latin, Greek and Cyrillic). A mark with nothing to compose is drawn
  centred over the letter with no advance.
- **TrueType rendering** with our own reader and rasterizer (text_ttf.odin): cmap formats 4 and 12, glyf simple
  and composite glyphs (depth-limited), quadratic outlines flattened and filled by coverage accumulation
  (antialiased, non-zero winding). Every read is bounds-checked, so a damaged font cannot crash the engine. The
  pinned Odin has no Linux build of stb_truetype, which is why the engine reads fonts itself.
- **One glyph atlas** with the HUD sans: a glyph is keyed by codepoint, pixel size and font slot; when the atlas is
  full the least recently used glyphs are evicted (the most recent half stays) instead of failing. `Ui_Cmd.font`
  tells the renderers which slot a glyph came from, so `ui_draw_sdl`, `gl3d_ui` and `vk3d_ui` draw TrueType text
  with no code of their own.
- **Left to right only.** Right-to-left scripts (Arabic, Hebrew) and scripts that need shaping (Indic, Thai) are
  not supported; see the gaps.

## The fallback chain

A codepoint is drawn by the first font in the chain that has it:

| Font mode | Chain |
|---|---|
| `Ui_Font.Text` (opt in: `ui.hud_font = .Text`) | primary TTF (`text_font_load` + `text_set_primary`) -> the bundled font -> the HUD sans -> a visible box |
| `Ui_Font.Sans` (the default HUD font) | the HUD sans -> primary TTF -> the bundled font -> box |

So every starter gets Unicode without opting in: ASCII looks exactly as before (the HUD sans) and anything the
sans lacks comes from the TrueType chain. `Game_Menu` and `Game_Result` draw a language other than English in
the `.Text` chain for whole strings, so a word never mixes the two designs. The TrueType size is chosen so the
cap height matches the HUD sans (10 of its 17 units) and both share a baseline; fonts can mix on one line.

```odin
slot, ok, err := ve.text_font_load("assets/fonts/MyFont.ttf") // optional primary font
if ok { ve.text_set_primary(slot) }
ui.hud_font = .Text
ve.ui_text_scaled(&ui, 20, 20, "Привет · Γειά σου · Žluťoučký kůň", ve.UI_HUD_INK, 2)
lines := ve.text_wrap(long_text, 24, 300, .Text)
if !ve.text_has_rune('ß', .Text) { ... }
```

## The bundled font and its licence

`src/core/fonts/NotoSans-Subset.ttf` (about 80 KB, compiled into the engine with `#load`, so no game has to copy
it) is a subset of **Noto Sans Regular**, Copyright 2022 The Noto Project Authors
(https://github.com/notofonts/latin-greek-cyrillic), under the **SIL Open Font License 1.1**; the licence text is
next to it in `src/core/fonts/OFL.txt`. The subset keeps U+0020-007E, U+00A0-017F (Latin-1, Latin Extended-A),
U+0300-036F (combining marks), U+0370-03FF (Greek), U+0400-04FF (Cyrillic), general punctuation (U+2010-2027,
U+2030-203A), €, ™, arrows U+2190-2193 and U+FFFD, with kerning (`GPOS` kern feature) and without hinting. It
was made with fontTools' `pyftsubset` from the distribution's NotoSans-Regular.ttf; the name table and the
licence are unchanged (the OFL lets a subset keep the name only with the licence attached, which it is).

## Localised menus

`game_text.odin`: `Game_Lang` (English, Russian, Greek, Czech) and `game_text(lang, key)` for every string of
`Game_Menu` and `Game_Result`. `game_menu_enable_language(&menu)` adds a **Language** row and a disabled **Text
sample** row (a pangram in the chosen language) to Settings; the choice is saved in settings.cfg
(`language ru`). The topdown starter turns it on; `--lang en|ru|el|cs` picks it for shots.

## Tests and shots

tests/test_text.odin: the bundled font parses and has every range above; UTF-8 decoding of every kind of damage
(lone continuation bytes, truncated sequences, overlongs, surrogates, > U+10FFFF); precomposition and mark
placement; kerning; the fallback chain in both modes; **no tofu**: every string of every menu page, the
Settings choices and the result screen in every language, plus a Latin-1 / Latin Extended-A / Greek / Cyrillic
sample, resolves to a real glyph; wrapping by codepoint; rasterising into the atlas; LRU eviction.
tests/test_ui_kit.odin: the menu draws another language in the TrueType chain and English in the HUD sans.

Shots (topdown): `--menu settings --lang ru` (Russian Settings with the Language and sample rows), `--lang el`,
`--menu title --lang cs`, and `--panel text` (sample strings: Russian, Greek, Czech, Polish, German, French,
kerning pairs, combining marks, symbols, invalid bytes).

## Gaps

- Right-to-left text and complex shaping (Arabic, Hebrew, Indic, Thai) are not supported; CJK is not in the
  bundled font (load a primary font that has it; there is no vertical layout).
- No SDF / MSDF text: glyphs are baked per pixel size into the atlas (crisp at their size, scaled when a 2D
  game scales its whole view).
- Small sizes on a low-resolution logical view (the 2D starters draw at 480 x 270 and scale up) place glyphs on
  whole pixels, so spacing can look uneven by a pixel.
- No hinting; cubic (CFF / OTF) outlines and colour fonts are not read.
- Marks without a precomposed letter are placed by a simple centring rule, not by GPOS mark attachment.
